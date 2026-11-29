separate (Model_Runner.Llama)
procedure Mixture_Body
  (Item    : in out Session;
   Current : Layer;
   Input   : T.Real_Array_Access;
   Result  : T.Real_Array_Access;
   Status  : out E.Error_Info;
   Trace   : Mixture_Observer := null)
is
   Settings : Configuration renames Item.Owner.Settings;
   Used     : constant Natural := Settings.Experts_Used;

   Chosen : array (0 .. Used - 1) of Natural := [others => 0];
   Share  : array (0 .. Used - 1) of Real := [others => 0.0];
   Taken  : Expert_Flags (0 .. Settings.Experts - 1) :=
     [others => False];

   Total  : Real := 0.0;
   Usable : Boolean;

   procedure Note_Shares (Which : String) is
      Values : Real_Array (0 .. Element_Count (Used) - 1);
   begin
      if Trace /= null then
         for Slot in Share'Range loop
            Values (Element_Count (Slot)) := Share (Slot);
         end loop;
         Trace (Which, Values);
      end if;
   end Note_Shares;

   --  Whether this position's experts are read gathered out of the
   --  stacks the device holds, which is also where it is routed: the
   --  same kernel a batch and a token's whole layer choose through, so
   --  that every road through a mixture on the device chooses alike.
   Gathered : constant Boolean :=
     (Item.Owner.all.Stacked or else Current.Mixture_Held)
     and then (Current.Expert_Gate_Bias = null)
              = (Current.Expert_Up_Bias = null)
     and then Used <= Model_Runner.Backend.Device.Max_Route

     --  The route kernel softmaxes the scores, and renormalizes the
     --  chosen or leaves them as the model asks (Keep_Route_Shares); a
     --  sigmoid-gated mixture is routed on the host instead.
     and then not Settings.Sigmoid_Gate
     and then Current.Select_Bias = null
     and then not Grouped (Settings)
     and then T.Is_Present (Current.Gate_Stack)
     and then T.Is_Present (Current.Up_Stack)
     and then T.Is_Present (Current.Down_Stack)

     --  A watched run goes the plain road below, whose products tell each
     --  expert what it was given, the gated activation for its down
     --  projection among them; the gathered sequence tells nothing.
     and then Item.Seen = null;
begin
   --  On the pool, one position goes the way a batch does: an expert to
   --  a worker, whole, and the pool woken once a layer. Cut across the
   --  pool a row at a time, the eight experts of a generated token were
   --  twenty-four products of a few hundred rows each, with a wake and
   --  a settle around every one -- and a 35B-A3B token spent 31 ms of
   --  its 73 in them, reading the experts at 22 GB/s where the dense
   --  products read at 30. Dealt whole, a worker walks an expert's
   --  three matrices at its own rate and nine of them together are
   --  bound by the memory again. The same kernels on the same rows in
   --  the same order, so the bits are the bits; and the sum is still
   --  best expert first, which is what Mixture_Batch keeps Ranked for.
   if (Item.Host_Feed
       or else Model_Runner.Backend."="
                 (Item.Owner.Able.Kind, Model_Runner.Backend.Backend_CPU)
       or else (Settings.Kind = Inkling2_Loop
                and then (Item.Owner.Stacked or else Current.Mixture_Held)
                and then Item.Arithmetic (T.Role_Feed_Forward)
                and then Item.Owner.Runtime_Pairs = null
                and then Model_Runner.Backend.Device.Takes_Reference_Mixture))
     and then Workers_CPU."/=" (Item.Team, null)
     and then Input /= Result
     and then Result.all'Length = Input.all'Length
     and then Item.Seen = null
   then
      declare
         Grouped : Boolean;
      begin
         Result.all := Input.all;
         Mixture_Batch (Item, Current, Result, 1, Grouped, Status);
         if E.Is_Error (Status) or else Grouped then
            return;
         end if;
      end;
   end if;

   if Gathered then
      declare
         Choice : Model_Runner.Backend.Device.Choice_Array
           (0 .. Used - 1);
         Shares : Real_Array (0 .. Element_Count (Used) - 1);
      begin

         Model_Runner.Backend.Device.Dispatch_Route
           (Current.Router, Current.Router_Bias, Settings.Experts, Used,
            Input, 1, Choice, Shares, Status, Item.Stopping);
         if E.Is_Error (Status) then
            return;
         end if;

         for Slot in Chosen'Range loop
            Chosen (Slot) := Choice (Slot);
            Share (Slot) := Shares (Element_Count (Slot));
         end loop;
      end;

      goto Routed;
   end if;

   Product (Item, Current.Router, Input, Item.Routing, Status);
   if E.Is_Error (Status) then
      return;
   end if;

   --  What the router adds before it chooses, where an architecture
   --  states one. It changes which experts are picked and not only their
   --  weights, so it belongs before the softmax rather than after.
   if Current.Router_Bias /= null then
      K.Add
        (Item.Routing.all
           (Item.Routing.all'First
            .. Item.Routing.all'First
               + Element_Count (Settings.Experts) - 1),
         Current.Router_Bias.all);
   end if;

   if Trace /= null then
      Trace ("ffn_moe_logits", Item.Routing.all);
   end if;
   if Settings.Sigmoid_Gate then
      if Settings.Kind = Inkling2_Loop and then (for some Role of Item.Arithmetic => Role) then
         for Value of Item.Routing.all loop Value := Reference_Sigmoid (Value); end loop;
      else
         K.Sigmoid (Item.Routing.all);
      end if;
   else
      K.Softmax (Item.Routing.all, Usable);
      if not Usable then
         Status := E.Make (E.Tensor_Non_Finite_Value);
         return;
      end if;
   end if;

   if Trace /= null then
      Trace ("ffn_moe_probs", Item.Routing.all);
      declare
         Biased : Real_Array := Item.Routing.all;
      begin
         if Current.Select_Bias /= null then
            K.Add (Biased, Current.Select_Bias.all);
         end if;
         Trace ("ffn_moe_probs_biased", Biased);
      end;
   end if;

   --  What an expert is chosen by: its score, and the selection bias
   --  beside it where the layer carries one.
   declare
      function Pick (Which : Natural) return Real
      is (Item.Routing (Element_Count (Which))
          + (if Current.Select_Bias = null then 0.0
             else Current.Select_Bias
                    (Current.Select_Bias'First + Element_Count (Which))));
   begin
      --  The best few groups' experts alone, where the model chooses so.
      if Grouped (Settings) then
         declare
            Picks : Real_Array (0 .. Element_Count (Settings.Experts) - 1);
         begin
            for Which in Taken'Range loop
               Picks (Element_Count (Which)) := Pick (Which);
            end loop;
            Keep_Groups (Settings, Picks, Taken);
         end;
      end if;
   end;

   for Slot in Chosen'Range loop
      declare
         Best : Integer := -1;

         --  What an expert is chosen by: its score, and the selection
         --  bias beside it where the layer carries one.
         function Pick (Which : Natural) return Real
         is (Item.Routing (Element_Count (Which))
             + (if Current.Select_Bias = null then 0.0
                else Current.Select_Bias
                       (Current.Select_Bias'First + Element_Count (Which))));
      begin
         for Which in Taken'Range loop
            if not Taken (Which)
              and then (Best < 0 or else Pick (Which) > Pick (Best))
            then
               Best := Which;
            end if;
         end loop;

         Taken (Best) := True;
         Chosen (Slot) := Best;
         Share (Slot) := Item.Routing (Element_Count (Best));
         Total := Total + Share (Slot);
      end;
   end loop;

   if Settings.Kind = Inkling2_Loop and then (for some Role of Item.Arithmetic => Role) then
      declare
         Wide_Total : N.Wide_Real := 0.0;
      begin
         for Value of Share loop Wide_Total := Wide_Total + N.Wide_Real (Value); end loop;
         Total := Real (Wide_Total);
      end;
   end if;

   if Trace /= null then
      declare
         Ids : Real_Array (0 .. Element_Count (Used) - 1);
      begin
         for Slot in Chosen'Range loop
            Ids (Element_Count (Slot)) := Real (Chosen (Slot));
         end loop;
         Trace ("ffn_moe_topk", Ids);
      end;
      Note_Shares ("ffn_moe_weights");
   end if;

   --  The shares came out of a softmax, so they are positive and sum to
   --  one over every expert; over the chosen few they sum to less, and
   --  this puts them back on a scale where the sum below is a weighted
   --  average rather than an arbitrarily shrunken one -- unless the file
   --  says its weights are not renormalized, when the chosen few weight
   --  the sum by their own gate and the shares are left as they came.
   if Settings.Renormalize_Experts then
      if not (Total > 0.0) then
         Status := E.Make (E.Tensor_Non_Finite_Value);
         return;
      end if;

      for Slot in Share'Range loop
         Share (Slot) := Share (Slot) / (Total + (if Settings.Kind = Inkling2_Loop then 1.0E-20 else 0.0));
      end loop;
   end if;

   Note_Shares ("ffn_moe_weights_norm");

   <<Routed>>

   --  Routing is the evidence an adaptive device cache needs. Recording it
   --  here covers both host and device routing while leaving placement and
   --  execution unchanged until the measured hit rate justifies them.
   for Slot in Chosen'Range loop
      declare
         Ignored : Model_Runner.Expert_Cache.Observation_Outcome;
      begin
         Model_Runner.Expert_Cache.Observe
           (Item.Expert_Policy, Current.Number, Chosen (Slot), Ignored);
      end;
   end loop;

   --  GraniteMoE multiplies the renormalized weights by a scalar it
   --  carries; every other mixture here leaves it at one. Applied where
   --  the host and the device gather rejoin, before the weights reach any
   --  of the sums below, so both backends scale once.
   if Settings.Expert_Scale /= 1.0 then
      for Slot in Share'Range loop
         Share (Slot) := Share (Slot) * Settings.Expert_Scale;
      end loop;
   end if;

   Note_Shares ("ffn_moe_weights_scaled");

   --  Gemma4's scale an expert, on its share, as Mixture_Batch takes it.
   if Current.Expert_Down_Scale /= null then
      for Slot in Share'Range loop
         Share (Slot) := Share (Slot)
           * Current.Expert_Down_Scale.all
               (Current.Expert_Down_Scale.all'First + Element_Count (Chosen (Slot)));
      end loop;
   end if;

   Result.all := [others => 0.0];

   --  Gathered, where the device holds the stacks: the chosen experts'
   --  three projections and the gate between them as one submission of
   --  four dispatches, where a slice at a time was two submissions of
   --  twenty-four. What comes back is each expert's projection down,
   --  and the shares and the sum are applied here in the order they
   --  always were, so the answer is the same sum of the same terms.
   --
   --  Biases and the clamped gate are what the sequence does not do,
   --  so an architecture carrying them takes the road below.
   if Gathered then
      declare
         Width : constant Element_Count :=
           Element_Count (Settings.Embedding);
         Feed  : constant Element_Count :=
           Element_Count (Settings.Expert_Feed);

         --  The gather reads at most Max_Members experts at once, so a
         --  mixture that chose more is read in chunks of that many, each
         --  summed before the next: the shares were renormalized over the
         --  whole chosen set above, so a chunk's partial sum adds to the
         --  same weighted average one gather of them all would give.
         Span : constant Natural :=
           Model_Runner.Backend.Device.Max_Members;
      begin
         if Item.Mixed = null
           or else Item.Mixed.all'Length < Element_Count (Used) * Width
         then
            T.Free (Item.Mixed);
            T.Allocate (Element_Count (Used) * Width, Item.Mixed);
            if Item.Mixed = null then
               Status := E.Make (E.Memory_Allocation_Failed);
               return;
            end if;
         end if;

         declare
            Done : Natural := 0;
         begin
            while Done < Used loop
               declare
                  Reach   : constant Natural :=
                    Natural'Min (Span, Used - Done);
                  Members : Model_Runner.Backend.Device.Member_List :=
                    [others => 0];
               begin
                  for J in 0 .. Reach - 1 loop
                     Members (J + 1) := Chosen (Done + J);
                  end loop;

                  Model_Runner.Backend.Device.Dispatch_Mixture
                    (Current.Gate_Stack, Current.Up_Stack,
                     Current.Down_Stack, Feed, Width, Members, Reach,
                     Gate_Unit (Item.Owner.all), Input, Item.Mixed, Status,
                     Item.Stopping,
                     Alpha => Item.Owner.all.Settings.Gate_Alpha,
                     Limit => Item.Owner.all.Settings.Gate_Limit,
                     Gate_Bias => Current.Expert_Gate_Bias,
                     Up_Bias   => Current.Expert_Up_Bias,
                     Down_Bias => Current.Expert_Down_Bias);
                  if E.Is_Error (Status) then
                     return;
                  end if;

                  for J in 0 .. Reach - 1 loop
                     declare
                        From : constant Element_Count :=
                          Item.Mixed.all'First + Element_Count (J) * Width;
                     begin
                        Item.Expert_Row.all
                          (Item.Expert_Row.all'First
                           .. Item.Expert_Row.all'First + Width - 1) :=
                          Item.Mixed.all (From .. From + Width - 1);
                     end;

                     K.Scale (Item.Expert_Row.all, Share (Done + J));
                     K.Add (Result.all, Item.Expert_Row.all);
                  end loop;

                  Done := Done + Reach;
               end;
            end loop;
         end;

         --  On to the shared expert, not out: this road returned
         --  here, and a hybrid mixture's one position on the device
         --  went without its shared expert -- the batch had it, and
         --  the sweep's device pass never built the mixture shape.
         goto Summed;
      end;
   end if;

   --  Every chosen expert's two arms at once.
   --
   --  They all read the same input, so they are a group and a group is
   --  one submission. Two a expert over eight experts and forty-eight
   --  layers is one thousand five hundred and thirty-six submissions a
   --  token, each paying a call this file measured at 64.3 microseconds
   --  before it computes anything -- against one a layer for the dense
   --  path, which was fused for exactly this reason and left the mixture
   --  behind. See the README's `### A mixture, in one submission a
   --  layer`.
   --  One submission holds two arms for at most Max_Members experts --
   --  the device's product sequence is that long -- so a route wider
   --  than that, seventeen experts where the sum reads sixteen and one
   --  more, is spilled into rounds of Max_Members, each its own group.
   --  Every round writes its arms to the same per-expert rooms the sum
   --  below reads, indexed by the true slot, so the spill changes the
   --  number of submissions and nothing else.
   if not Item.Host_Feed and then T."/=" (Item.Expert_Arms, null) then
      declare
         Done : Natural := 0;
      begin
         while Done < Used loop
            declare
               Reach : constant Natural :=
                 Natural'Min
                   (Model_Runner.Backend.Device.Max_Members, Used - Done);
               Pairs : T.View_Group (1 .. 2 * Reach);
               Rooms : T.Target_Group (1 .. 2 * Reach);
            begin
               for J in 0 .. Reach - 1 loop
                  Pairs (2 * J + 1) :=
                    Current.Experts.all (Chosen (Done + J)).Gate;
                  Pairs (2 * J + 2) :=
                    Current.Experts.all (Chosen (Done + J)).Up;
                  Rooms (2 * J + 1) :=
                    Item.Expert_Arms.all (2 * (Done + J) + 1);
                  Rooms (2 * J + 2) :=
                    Item.Expert_Arms.all (2 * (Done + J) + 2);
               end loop;

               Product_Group (Item, Pairs, Input, Rooms, Status);
               if E.Is_Error (Status) then
                  return;
               end if;

               Done := Done + Reach;
            end;
         end loop;
      end;
   end if;

   for Slot in Chosen'Range loop
      declare
         Which : Expert renames Current.Experts.all (Chosen (Slot));

         --  This expert's two arms, out of what the group wrote, or the
         --  session's single pair where there is no group.
         Gate_Room : constant T.Real_Array_Access :=
           (if not Item.Host_Feed and then T."/=" (Item.Expert_Arms, null)
            then Item.Expert_Arms.all (2 * Slot + 1) else Item.Gate);
         Up_Room   : constant T.Real_Array_Access :=
           (if not Item.Host_Feed and then T."/=" (Item.Expert_Arms, null)
            then Item.Expert_Arms.all (2 * Slot + 2) else Item.Up);

         Expert_Feed : constant Element_Count :=
           Element_Count (Item.Owner.all.Settings.Expert_Feed);

         At_Feed : constant Element_Count :=
           Element_Count (Chosen (Slot)) * Expert_Feed;

         At_Wide : constant Element_Count :=
           Element_Count (Chosen (Slot))
           * Element_Count (Item.Owner.all.Settings.Embedding);
      begin
         if Item.Host_Feed or else T."=" (Item.Expert_Arms, null) then
            Product (Item, Which.Gate, Input, Gate_Room, Status);
            if E.Is_Error (Status) then
               return;
            end if;

            Product (Item, Which.Up, Input, Up_Room, Status);
            if E.Is_Error (Status) then
               return;
            end if;
         end if;

         --  The biases, where the architecture carries them. One
         --  expert's are the run of Expert_Feed at its own index of an
         --  array holding every expert's, so what is added is a slice
         --  rather than a whole.
         if Current.Expert_Gate_Bias /= null then
            K.Add
              (Gate_Room.all (Gate_Room.all'First
                              .. Gate_Room.all'First + Expert_Feed - 1),
               Current.Expert_Gate_Bias.all
                 (Current.Expert_Gate_Bias.all'First + At_Feed
                  .. Current.Expert_Gate_Bias.all'First + At_Feed
                     + Expert_Feed - 1));
            K.Add
              (Up_Room.all (Up_Room.all'First
                            .. Up_Room.all'First + Expert_Feed - 1),
               Current.Expert_Up_Bias.all
                 (Current.Expert_Up_Bias.all'First + At_Feed
                  .. Current.Expert_Up_Bias.all'First + At_Feed
                     + Expert_Feed - 1));
         end if;

         if Trace /= null then
            Trace ("expert_gate_" & Ada.Strings.Fixed.Trim (Slot'Image, Ada.Strings.Both), Gate_Room.all);
            Trace ("expert_up_" & Ada.Strings.Fixed.Trim (Slot'Image, Ada.Strings.Both), Up_Room.all);
         end if;

         --  The gate this architecture states. A mixture used to be
         --  Qwen3_MoE only, which is the plain logistic gate; the
         --  clamped one below reaches the up projection as well as the
         --  gate, so it cannot be an activation followed by a multiply.
         Expert_Activation (Item.Owner.all, Gate_Room.all, Up_Room.all,
                            Reference_Arithmetic => (for some Role of Item.Arithmetic => Role));

         if Trace /= null then
            Trace ("expert_situ_" & Ada.Strings.Fixed.Trim (Slot'Image, Ada.Strings.Both), Gate_Room.all);
         end if;

         --  Grouped, the gated vector is laid into the one activation
         --  the group reads and the products follow together below.
         if not Item.Host_Feed and then T."/=" (Item.Expert_Outs, null) then
            Item.Expert_Feeds.all
              (Item.Expert_Feeds.all'First
                 + Element_Count (Slot) * Expert_Feed
               .. Item.Expert_Feeds.all'First
                  + Element_Count (Slot) * Expert_Feed + Expert_Feed - 1)
              := Gate_Room.all
                   (Gate_Room.all'First
                    .. Gate_Room.all'First + Expert_Feed - 1);

            goto Next_Expert;
         end if;

         Product (Item, Which.Down, Gate_Room, Item.Expert_Row, Status);
         if E.Is_Error (Status) then
            return;
         end if;
         if Trace /= null then
            Trace ("expert_down_" & Ada.Strings.Fixed.Trim (Slot'Image, Ada.Strings.Both), Item.Expert_Row.all);
         end if;

         if Current.Expert_Down_Bias /= null then
            declare
               Wide : constant Element_Count :=
                 Element_Count (Item.Owner.all.Settings.Embedding);
            begin
               K.Add
                 (Item.Expert_Row.all
                    (Item.Expert_Row.all'First
                     .. Item.Expert_Row.all'First + Wide - 1),
                  Current.Expert_Down_Bias.all
                    (Current.Expert_Down_Bias.all'First + At_Wide
                     .. Current.Expert_Down_Bias.all'First + At_Wide
                        + Wide - 1));
            end;
         end if;

         K.Scale (Item.Expert_Row.all, Share (Slot));
         K.Add (Result.all, Item.Expert_Row.all);

         <<Next_Expert>>
         null;
      end;
   end loop;

   --  And every chosen expert's down projection at once. Each reads its
   --  own stretch of the one activation, which is what the stride on a
   --  group is for, so eight submissions a layer become one.
   --
   --  The bias, the share and the sum stay where they were and in the
   --  order they were in: the products are the same products, batched.
   if not Item.Host_Feed and then T."/=" (Item.Expert_Outs, null) then
      declare
         Downs : T.View_Group (1 .. Used);
         Rooms : T.Target_Group (1 .. Used);

         Wide : constant Element_Count :=
           Element_Count (Settings.Embedding);
      begin
         for Slot in Chosen'Range loop
            Downs (Slot + 1) := Current.Experts.all (Chosen (Slot)).Down;
            Rooms (Slot + 1) := Item.Expert_Outs.all (Slot + 1);
         end loop;

         Product_Group
           (Item, Downs, Item.Expert_Feeds, Rooms, Status,
            Apart => Element_Count (Settings.Expert_Feed));
         if E.Is_Error (Status) then
            return;
         end if;

         for Slot in Chosen'Range loop
            declare
               Mine : T.Real_Array_Access renames
                 Item.Expert_Outs.all (Slot + 1);

               At_Wide : constant Element_Count :=
                 Element_Count (Chosen (Slot)) * Wide;
            begin
               if Current.Expert_Down_Bias /= null then
                  K.Add
                    (Mine.all (Mine.all'First
                               .. Mine.all'First + Wide - 1),
                     Current.Expert_Down_Bias.all
                       (Current.Expert_Down_Bias.all'First + At_Wide
                        .. Current.Expert_Down_Bias.all'First + At_Wide
                           + Wide - 1));
               end if;

               K.Scale (Mine.all, Share (Slot));
               K.Add (Result.all, Mine.all);
            end;
         end loop;
      end;
   end if;

   <<Summed>>
   if T.Is_Present (Current.Shared_Gate) then
      Shared_Expert (Item, Current, Input, Result.all, Status);
   end if;
end Mixture_Body;
