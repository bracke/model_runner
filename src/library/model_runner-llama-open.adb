separate (Model_Runner.Llama)
procedure Open
  (Item           : in out Session;
   Source         : in out Model'Class;
   Context        : Natural := 0;
   Session_Bounds : Model_Runner.Limits.Session_Limits :=
     Model_Runner.Limits.Default_Session_Limits;
   Workers        : Workers_CPU.Pool_Reference := null;
   Cache          : Cache_Precision := Exact;
   Status         : out E.Error_Info;
   Values         : Value_Precision := Same_As_Keys;
   Paged          : Boolean := False;
   Query_Rows     : Positive)
is
   Settings : Configuration;
   Capacity : Natural;
   Host_Cache : Cache_Precision := Exact;
   On_Device  : Boolean;
   Will_Page  : Boolean;
begin
   Close (Item);
   Status := E.Success;

   if not Source.Ready then
      Status := E.Make (E.Lifecycle_Model_Not_Ready);
      return;
   end if;

   Settings := Source.Settings;
   Capacity := (if Context = 0 then Settings.Context_Length else Context);

   --  Twice the active route is deliberately small: enough to distinguish
   --  repeated choices from one-offs without claiming that every expert
   --  seen in a prompt should occupy device memory.
   Model_Runner.Expert_Cache.Configure
     (Item.Expert_Policy,
      Layers   => Settings.Layers,
      Experts  => Settings.Experts,
      Capacity => Natural'Min (Settings.Experts, 2 * Settings.Experts_Used));
   Item.Expert_Cache_Used := 0;
   Item.Expert_Cache_Admissions := 0;
   Item.Expert_Cache_Device_Runs := 0;
   if Source.Expert_Cache_Room > 0 and then Source.Layers /= null then
      for Current of Source.Layers.all loop
         if Current.Experts /= null and then not Current.Mixture_Held then
            for Which in Current.Experts.all'Range loop
               declare
                  Gate, Up, Down : T.View;
                  Trouble        : E.Error_Info;
               begin
                  Device_Expert_Views
                    (Current, Which,
                     Element_Count (Settings.Expert_Feed),
                     Element_Count (Settings.Embedding),
                     Gate, Up, Down, Trouble);
                  if E.Is_Error (Trouble) then
                     Status := Trouble;
                     return;
                  end if;
                  if Model_Runner.Backend.Device.Expert_Held
                       (Gate, Up, Down)
                  then
                     Item.Expert_Cache_Used :=
                       Item.Expert_Cache_Used
                       + Interfaces.Unsigned_64 (Gate.Rows)
                         * Interfaces.Unsigned_64 (T.Row_Bytes (Gate))
                       + Interfaces.Unsigned_64 (Up.Rows)
                         * Interfaces.Unsigned_64 (T.Row_Bytes (Up))
                       + Interfaces.Unsigned_64 (Down.Rows)
                         * Interfaces.Unsigned_64 (T.Row_Bytes (Down));
                  end if;
               end;
            end loop;
         end if;
      end loop;
      Item.Expert_Cache_Used :=
        Interfaces.Unsigned_64'Min
          (Item.Expert_Cache_Used, Source.Expert_Cache_Room);
   end if;

   --  And no more than the device's room was counted for, where Prepare
   --  counted it: the context grows on the device beside the matrices, and
   --  one let grow past what was set aside for it ran the part out of
   --  memory in the middle of a conversation.
   if Context = 0 and then Source.Device_Context > 0 then
      Capacity := Natural'Min (Capacity, Source.Device_Context);
   end if;

   --  Past the context the model was trained on only where the rotation
   --  was stretched for it, and never past what this session may hold.
   --
   --  A stretched rotation turns by a smaller angle a position, so more
   --  positions fit in the span of angles the model was trained over.
   --  Whether the answers past the trained length are worth having is a
   --  measurement and not a rule -- `### Past the context it was trained
   --  on` has the curve -- so this refuses the case where there is no
   --  mechanism at all and permits the case where there is one.
   if Capacity = 0
     or else (Capacity > Settings.Context_Length
              and then not Settings.Stretched)
     or else Capacity > Session_Bounds.Max_Context
   then
      Status := E.Make (E.Arch_Context_Too_Large);
      E.Add_Integer (Status, "requested", Long_Long_Integer (Capacity));
      E.Add_Integer
        (Status, "maximum", Long_Long_Integer (Settings.Context_Length));
      return;
   end if;

   --  A context nobody named is the model's own where the session can
   --  hold it, and otherwise the largest halving of it that fits. A
   --  declared context is a training fact and not a sizing one: qwen3-8b
   --  declares 40,960 positions, eighteen gigabytes of cache on a device,
   --  and a run that named none was refused where it could have run.
   --  A context that was named is held to, and refused as it was.
   --  Planned at what the host will hold: a paged session on the device
   --  asking for halves holds them (see the storage below), and was
   --  planned at binary32 -- Steelman-14B at its own 32,768 refused for
   --  20 GB it would not have taken.
   --  And what the host holds is what Held will say below: off the device
   --  the precision asked -- halves, or packed -- where it was planned at
   --  binary32 and a processor session at the default halves was counted
   --  at twice what it took.
   On_Device := Model_Runner.Backend."="
                  (Source.Able.Kind, Model_Runner.Backend.Backend_Device)
                  and then Settings.Kind /= Inkling2_Loop;
   Will_Page := Paged and then On_Device and then Settings.Kind /= Inkling2_Loop
                and then Cache in Exact | Halved | Eighth | Fourth
                                      | Float_Eighth;
   Host_Cache := (if On_Device and then Cache in Exact | Halved
                  then (if Cache = Halved and then Will_Page then Halved else Exact)
                  else Cache);

   if Context = 0 and then Session_Bounds.Max_Session_Bytes /= 0 then
      loop
         Plan_Session (Model (Source), Capacity, Item.Plan, Status,
                       Cache => Host_Cache, Values => Values, Query_Rows => Query_Rows);
         if E.Is_Error (Status) then
            return;
         end if;

         exit when Session_Needs (Source, Item.Plan, Capacity, Host_Cache, Will_Page)
                     <= Session_Bounds.Max_Session_Bytes
           or else Capacity <= Least_Context;

         Capacity := Natural'Max (Least_Context, Capacity / 2);
      end loop;
   end if;

   Plan_Session (Model (Source), Capacity, Item.Plan, Status,
                 Cache => Host_Cache, Values => Values, Query_Rows => Query_Rows);
   if E.Is_Error (Status) then
      return;
   end if;

   --  What the plan says, recorded where a report can find it. Every
   --  figure here was already computed and then thrown away, so the
   --  account read zero for the KV cache while the session held it.
   Mem.Initialize
     (Item.Accounting, Model_Runner.Limits.Default_Model_Limits,
      Session_Bounds.Max_Session_Bytes);
   Mem.Record_Allocation
     (Item.Accounting, Mem.KV_Cache, Item.Plan.KV_Cache_Bytes);
   Mem.Record_Allocation
     (Item.Accounting, Mem.Activations,
      Item.Plan.Activation_Bytes + Item.Plan.Batch_Bytes);
   Item.Adapter_Charged := 4 * Interfaces.Unsigned_64 (Runtime_Tile)
     * (Interfaces.Unsigned_64 (Source.Runtime_Rank)
                               + Interfaces.Unsigned_64 (Source.Runtime_Rows));
   Mem.Record_Allocation
     (Item.Accounting, Mem.Logits, Item.Plan.Logits_Bytes);
   Mem.Record_Allocation
     (Item.Accounting, Mem.Sampling_Workspace, Item.Plan.Sampling_Bytes);
   Mem.Record_Allocation
     (Item.Accounting, Mem.Token_Buffers,
      Item.Plan.Token_History_Bytes + Item.Plan.Decoder_Bytes);
   Mem.Record_Allocation
     (Item.Accounting, Mem.Template_Buffers,
      Item.Plan.Rendering_Bytes + Item.Plan.Stop_Bytes);

   --  What the session holds, against what it may.
   declare
      Needed : constant Interfaces.Unsigned_64 :=
        Session_Needs (Source, Item.Plan, Capacity, Host_Cache, Will_Page);
   begin
      if Session_Bounds.Max_Session_Bytes /= 0
        and then Needed > Session_Bounds.Max_Session_Bytes
      then
         if Source.Runtime_Pairs /= null then
            Close (Item);
         end if;
         Status := E.Make (E.Memory_Limit_Exceeded);
         E.Add_Text (Status, "category", "kv_cache", E.Param_Identifier);
         E.Add_Integer
           (Status, "requested", Long_Long_Integer (Needed),
            E.Param_Bytes);
         E.Add_Integer
           (Status, "limit",
            Long_Long_Integer (Session_Bounds.Max_Session_Bytes),
            E.Param_Bytes);
         return;
      end if;
   end;

   --  How the cache is cut up, before anything is allocated.
   --
   --  A layer that slides a window can never read further back than the
   --  window, so it is given the window and a margin rather than the
   --  whole context: the margin is what lets a batch be written and a
   --  run of tokens generated before the layer has to slide, and sliding
   --  moves only what the window still needs. A layer that attends to
   --  everything is given everything, which is what every layer had.
   --
   --  THE DEVICE KEEPS ITS OWN COPY OF THE CACHE AND WRITES IT A
   --  POSITION AT A TIME, so a host that slid its rows underneath would
   --  leave that copy describing positions that have moved. A session
   --  opened on a device holds the whole context for every layer, as it
   --  did, and the saving is the processor's for now.
   declare
      Layers : constant Natural := Runtime_Layers (Settings);
      Room   : Element_Count := 0;
      Keys   : Element_Count := 0;
      Vals   : Element_Count := 0;
   begin
      --  One entry a layer of the stack, and one more for each block
      --  past it, which attends in full over the same context and
      --  keeps its keys and values here like a layer of the stack.
      Item.Cells := new Cell_Counts (0 .. Layers + Settings.Next_Layers - 1);
      Item.At_Keys := new Cell_Counts (0 .. Layers + Settings.Next_Layers - 1);
      Item.At_Values := new Cell_Counts (0 .. Layers + Settings.Next_Layers - 1);
      Item.At_Rows := new Cell_Counts (0 .. Layers + Settings.Next_Layers - 1);
      Item.Origin := new Cell_Counts (0 .. Layers + Settings.Next_Layers - 1);

      for Layer in 0 .. Layers + Settings.Next_Layers - 1 loop
         --  A linear layer keeps a state instead, below.
         Item.Cells.all (Layer) :=
           Element_Count (Layer_Cells (Settings, Capacity, Layer));

         Item.At_Rows.all (Layer) := Room;
         Item.At_Keys.all (Layer) := Keys;
         Item.At_Values.all (Layer) := Vals;
         Item.Origin.all (Layer) := 0;

         Room := Room + Item.Cells.all (Layer);
         Keys := Keys
           + Item.Cells.all (Layer)
             * Element_Count (Key_Row_Width (Settings));
         Vals := Vals
           + Item.Cells.all (Layer)
             * Element_Count (Value_Row_Width (Settings));
      end loop;

      --  A session dealt its cache in pages rather than one block: how
      --  many pages each layer will hold, which is its cells rounded up
      --  to the page, and where each layer's pages begin in the flat
      --  Pages array. The bases themselves are set when the pages are
      --  taken, one slot at a time; here is only the shape. Pages are
      --  the device's, so a session on any other backend is dealt none
      --  and Paged stays false. Halves are paged as exact is: on the
      --  device they are its copy of an exact cache, read through the
      --  same tables. Left out, a session asking for them reserved its
      --  whole context as one block, which past one storage buffer
      --  left the device -- qwen3-8b at 32,768 positions read 3.55
      --  tokens a second where paged it reads 13.3.
      if Paged
        and then On_Device
        and then Cache in Exact | Halved | Eighth | Fourth | Float_Eighth
                              | Transformed_Fourth
      then
         Item.Paged := True;
         Item.Page_First :=
           new Cell_Counts (0 .. Layers + Settings.Next_Layers);
         Item.Page_Count :=
           new Cell_Counts (0 .. Layers + Settings.Next_Layers - 1);
         Item.Page_Count.all := [others => 0];
         Item.Page_Table_At :=
           new Cell_Counts (0 .. Layers + Settings.Next_Layers - 1);
         Item.Page_Table_At.all := [others => 0];

         declare
            Total : Element_Count := 0;
         begin
            for Layer in 0 .. Layers + Settings.Next_Layers - 1 loop
               Item.Page_First.all (Layer) := Total;
               Total := Total
                 + (Item.Cells.all (Layer)
                    + Element_Count (Page_Positions) - 1)
                   / Element_Count (Page_Positions);
            end loop;

            Item.Page_First.all (Layers + Settings.Next_Layers) := Total;
            Item.Pages := new Cell_Counts (0 .. Natural'Max (Natural (Total), 1) - 1);
            Item.Pages.all := [others => 0];
         end;
      end if;
   end;

   declare
      Width : constant Element_Count :=
        Element_Count (Settings.Embedding);
      Feed  : constant Element_Count :=
        Element_Count (Feed_Width (Settings));
      Wide  : constant Element_Count :=
        Element_Count (Settings.Heads * Settings.Head_Size);
      Blend : constant Element_Count :=
        Element_Count (Settings.Heads * Settings.Value_Size);
      KV    : constant Element_Count :=
        Element_Count (Key_Row_Width (Settings));
      KV_Out : constant Element_Count :=
        Element_Count (Value_Row_Width (Settings));
      --  What the geometry above added up to: the positions every layer
      --  holds between them, which is the whole context a layer only
      --  where no layer slides a window.
      Rows  : constant Element_Count :=
        Item.At_Rows.all (Item.At_Rows.all'Last)
        + Item.Cells.all (Item.Cells.all'Last);
   begin
      --  One storage or the other, never both.
      --
      --  On the device, half precision is the device's: it keeps every
      --  position in both precisions and a token's attention reads the
      --  copy when asked, which is what a session asking for halves
      --  gets there, while the host's copy of record stays exact --
      --  the host reads it back only to save or roll a context, and a
      --  session that later runs on the processor runs exact. The
      --  device is told for the process, so the last session opened
      --  says; every session of a run asks for the same.
      if On_Device and then Cache in Exact | Halved
      then
         Model_Runner.Backend.Device.Attend_In_Halves (Cache = Halved);
         --  A paged session asking for halves keeps its host copy in
         --  halves as well: the device's copy is halves, the host's is
         --  read back from it, and in binary32 it was twice the memory
         --  for the same numbers -- 13 GB of Steelman-14B's at 32,768,
         --  more than a session may plan for.
         Item.Held := (if Cache = Halved and then Item.Paged then Halved
                       else Exact);
         Item.Device_Halves :=
           Cache = Halved
           and then Model_Runner.Backend.Device.Attends_In_Halves;
      else
         Item.Held := Cache;
      end if;
      Item.Held_Values := Values_Held (Item.Held, Values);
      if not Stores_Pair (Item.Held, Values) then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         E.Add_Text (Status, "detail", "values stored apart from keys "
                     & "that are not packed", E.Param_Identifier);
         return;
      end if;

      --  A latent read absorbed keeps its values in its keys' rows: each
      --  layer's values begin past the rotated slice of its keys, and the
      --  values' arrays are the keys'. See Values_In_Keys.
      Item.Values_In_Keys := Values_In_Keys (Settings, Item.Held, Values);
      if Item.Values_In_Keys then
         for Layer in Item.At_Values.all'Range loop
            Item.At_Values.all (Layer) :=
              Item.At_Keys.all (Layer)
              + Element_Count (Settings.Head_Size - Settings.Value_Size);
         end loop;
      end if;

      case Item.Held is
         when Exact =>
            T.Allocate (Rows * KV, Item.Keys);
            if Item.Values_In_Keys then
               Item.Values := Item.Keys;
            else
               T.Allocate (Rows * KV_Out, Item.Values);
            end if;

         when Halved =>
            T.Allocate (Rows * KV, Item.Half_Keys);
            if Item.Values_In_Keys then
               Item.Half_Values := Item.Half_Keys;
            else
               T.Allocate (Rows * KV_Out, Item.Half_Values);
            end if;

         when Eighth | Fourth | Float_Eighth | Transformed_Fourth =>
            --  The bytes, and the scales: one a row a position a layer
            --  for the byte cache, one a block of thirty-two for the
            --  nibble cache, for the keys and again for the values.
            Item.Byte_Keys :=
              new B.Byte_Array
                (0 .. B.Byte_Count (Rows) * Row_Bytes (Item.Held, KV) - 1);
            Item.Byte_Values :=
              new B.Byte_Array
                (0 .. B.Byte_Count (Rows)
                      * Row_Bytes (Item.Held_Values, KV_Out) - 1);
            T.Allocate (Rows * Blocks_Of (Item.Held, KV), Item.Key_Scales);
            T.Allocate
              (Rows * Blocks_Of (Item.Held_Values, KV_Out), Item.Value_Scales);
      end case;

      --  The block past the stack keeps its own in full where the stack's
      --  are not: it drafts from them with the exact kernel, at any cache.
      if Settings.Next_Layers > 0 and then Item.Held /= Exact then
         T.Allocate (Item.Cells.all (Settings.Layers) * KV, Item.Next_Keys);
         T.Allocate (Item.Cells.all (Settings.Layers) * KV_Out, Item.Next_Values);
      end if;

      --  The cache in large pages where the host gives them: it is
      --  written a position at a time, and in ordinary pages a generated
      --  token's rows faulted in a page or two a layer.
      declare
         use System.Storage_Elements;

         procedure Advise (Start : System.Address; Length : Storage_Count)
         is
         begin
            if Length > 0 then
               Model_Runner.Zeroed_Storage.Prefer_Large (Start, Length);
            end if;
         end Advise;
      begin
         if Item.Keys /= null and then Item.Keys.all'Length > 0 then
            Advise (Item.Keys.all (Item.Keys.all'First)'Address,
                    Storage_Count (Item.Keys.all'Length) * 4);
         end if;
         if Item.Values /= null and then Item.Values.all'Length > 0
           and then not Item.Values_In_Keys
         then
            Advise (Item.Values.all (Item.Values.all'First)'Address,
                    Storage_Count (Item.Values.all'Length) * 4);
         end if;
         if Item.Half_Keys /= null and then Item.Half_Keys.all'Length > 0
         then
            Advise (Item.Half_Keys.all (Item.Half_Keys.all'First)'Address,
                    Storage_Count (Item.Half_Keys.all'Length) * 2);
         end if;
         if Item.Half_Values /= null
           and then Item.Half_Values.all'Length > 0
           and then not Item.Values_In_Keys
         then
            Advise
              (Item.Half_Values.all (Item.Half_Values.all'First)'Address,
               Storage_Count (Item.Half_Values.all'Length) * 2);
         end if;
      end;
      T.Allocate (Width, Item.Activation);
      T.Allocate (Width, Item.Normalized);
      if Settings.Kind = Inkling2_Loop then
         T.Allocate (Inkling_Conv_Room (Settings), Item.Conv_State);
         T.Allocate (Inkling_Conv_Room (Settings), Item.Inkling_Conv_Backup);
         T.Allocate (Inkling_Work_Room (Settings), Item.Inkling_Workspace);
         if Item.Conv_State = null or else Item.Inkling_Conv_Backup = null or else Item.Inkling_Workspace = null then
            Status := E.Make (E.Memory_Allocation_Failed);
            Close (Item);
            return;
         end if;
         Item.Inkling_Plans := new Inkling_Route_Plans'(0 .. Settings.Inkling.Runtime_Layers - 1 => <>);
         Item.Inkling_Decoded := new Inkling_Decoded_Array'
           (0 .. Settings.Layers * (Inkling_Weight_Role'Pos (Inkling_Weight_Role'Last) + 1) - 1 => null);
         Item.Inkling_Scale_Data := new Inkling_Decoded_Array'
           (0 .. Settings.Layers * (Inkling_Weight_Role'Pos (Inkling_Weight_Role'Last) + 1)
              + Settings.Layers * Settings.Experts * 3 - 1 => null);
         Item.Inkling_Scale_Priorities := new Inkling_Scale_Totals'
           (Item.Inkling_Scale_Data.all'Range => 0);
         Item.Inkling_Layer_Scale_Bytes := new Inkling_Scale_Totals'
           (0 .. Settings.Layers - 1 => 0);
         Item.Conv_State.all := [others => 0.0];
      end if;

      --  Room for a normalization taken out of the way. Gemma2 and
      --  Gemma3 normalize what a sublayer produced; Falcon keeps what the
      --  block normalized on the way in, because both of its sublayers
      --  read it. Different uses, one buffer, and both want it as wide as
      --  the embedding.
      --  Asked partly of the arrangement rather than wholly of a list,
      --  because a list is what an architecture gets left off. Nomic_Bert
      --  was: Join_Residual normalizes only where it has room to do it
      --  in, so a missing buffer is not a refusal but a residual that is
      --  never normalized, and the values grew until layer five could
      --  not hold them.
      if Source.Settings.Kind
           in Gemma2 | Gemma3 | Falcon | Phi2 | Olmo2 | Glm4 | Command_R
        or else Normalizes_After (Source.Settings.Kind)
        --  And wherever a layer carries a normalization after either
        --  sublayer, which LFM3 was left off the list for.
        or else (for some L of Source.Layers.all =>
                   L.Post_Attention_Norm /= null
                   or else L.Post_Feed_Norm /= null)
      then
         T.Allocate (Width, Item.Post_Room);
      end if;

      if Source.Settings.Parallel_Residual
        or else (for some L of Source.Layers.all =>
                   L.Second_Attention_Norm /= null)
      then
         T.Allocate (Width, Item.Kept_Input);
      end if;

      --  Gemma4's mixture's two rows beside the dense one's.
      if Source.Settings.Kind = Gemma4 and then Source.Settings.Experts > 0 then
         T.Allocate (Width, Item.Shared_Answer);
         T.Allocate (Width, Item.Expert_Input);
      end if;

      --  Gemma4's embedding a layer, its room and a layer's gate.
      if Source.Settings.Layer_Input > 0 then
         T.Allocate
           (Element_Count (Source.Settings.Layer_Input * Source.Settings.Layers),
            Item.Layer_Inputs);
         T.Allocate
           (Element_Count (Source.Settings.Layer_Input * Source.Settings.Layers),
            Item.Layer_Room);
         T.Allocate (Element_Count (Source.Settings.Layer_Input), Item.Layer_Gate);
      end if;

      T.Allocate (Wide, Item.Query);
      T.Allocate (KV, Item.Key_Row);
      T.Allocate (KV_Out, Item.Value_Row);
      T.Allocate (Blend, Item.Attention);

      --  DeepSeek's latent scratch, where the model attends through one.
      if Is_MLA (Settings.Kind) then
         T.Allocate
           (Element_Count (Natural'Max (1, Settings.Q_Lora_Rank)),
            Item.MLA_Q_Lat);
         T.Allocate
           (Element_Count (Settings.KV_Lora_Rank + Settings.Rotary),
            Item.MLA_KV_Lat);
         T.Allocate
           (Element_Count (Settings.KV_Lora_Rank), Item.MLA_C_Norm);
         T.Allocate
           (Element_Count
              (Settings.Heads
               * (Head_Query_Width (Settings) - Settings.Rotary
                  + Head_Blend_Width (Settings))),
            Item.MLA_KV);
         if Settings.Latent_Attention then
            T.Allocate
              (Element_Count (Settings.Heads * Head_Query_Width (Settings)),
               Item.MLA_Q_Heads);
            T.Allocate
              (Element_Count (Settings.Heads * Head_Blend_Width (Settings)),
               Item.MLA_Blend);
         end if;
      end if;
      Item.Inkling_Query_Tile := Query_Rows;
      Item.Score_Room := Element_Count (Capacity);
      T.Allocate
        (Element_Count (Natural'Max (1, Settings.Heads))
         * Item.Score_Room * (if Settings.Kind = Inkling2_Loop then Element_Count (Item.Inkling_Query_Tile) else 1),
         Item.Scores);
      T.Allocate (Feed, Item.Gate);
      T.Allocate (Feed, Item.Up);

      --  A mixture's chosen experts all read the same input, so their
      --  gate and up matrices go over as one group. A group's targets
      --  are separate arrays, and they are the same shape every layer,
      --  so they are taken once here rather than a layer.
      if Settings.Experts > 0 and then Settings.Experts_Used > 0 then
         Item.Expert_Arms :=
           new T.Group_Room (1 .. 2 * Settings.Experts_Used);

         for Index in Item.Expert_Arms.all'Range loop
            T.Allocate
              (Element_Count (Settings.Expert_Feed),
               Item.Expert_Arms.all (Index));
         end loop;

         --  And the down projections as one group, which only the
         --  device takes: a group laid end to end wants a backend that
         --  can give each matrix its own stretch of one activation, and
         --  what it saves is a submission, which the processor does not
         --  pay.
         if Model_Runner.Backend."="
              (Source.Able.Kind, Model_Runner.Backend.Backend_Device)
         then
            T.Allocate
              (Element_Count (Settings.Experts_Used)
               * Element_Count (Settings.Expert_Feed),
               Item.Expert_Feeds);

            Item.Expert_Outs :=
              new T.Group_Room (1 .. Settings.Experts_Used);

            for Index in Item.Expert_Outs.all'Range loop
               T.Allocate (Width, Item.Expert_Outs.all (Index));
            end loop;
         end if;
      end if;
      T.Allocate (Element_Count (Settings.Vocabulary), Item.Logit_Row);
      Item.History := new Token_History (0 .. Capacity - 1);
      Item.Notes := new Row_Notes'(0 .. Capacity - 1 => 0);

      --  And what the block past the stack takes in and what it is
      --  given, on any architecture that carries one: the last
      --  position's final state, and the two normalized halves side by
      --  side. Only the hybrids had these, and a block on any other
      --  model -- Mellum's, trained for it -- never drafted.
      if Settings.Next_Layers > 0 then
         T.Allocate (Width, Item.Last_Final);
         T.Allocate (2 * Width, Item.Next_Input);
      end if;
      if Settings.Sections /= K.No_Sections then
         Item.Marks := new Rope_Marks (0 .. Capacity - 1);
         Item.Marked := 0;
      end if;

      --  What a hybrid's layers keep and pass through: the gate beside
      --  the heads, a linear layer's rows on the way through, its
      --  convolution's memory and its state, and a mixture's shared
      --  expert's arms.
      if Hybrid (Settings.Kind) then
         declare
            Linears : Natural := 0;
         begin
            for Layer in 0 .. Settings.Layers - 1 loop
               if Linear (Settings, Layer) then
                  Linears := Linears + 1;
               end if;
            end loop;

            --  The query projection's whole answer, twice as wide as
            --  the queries: each head's queries and then its gate,
            --  split out from here into the two rows the rest reads.
            T.Allocate (2 * Wide, Item.Query_Full);

            T.Allocate (Wide, Item.Head_Gate);
            T.Allocate (Element_Count (Mix_Width (Settings)), Item.Mix_Row);
            T.Allocate (Element_Count (Value_Width (Settings)), Item.Z_Row);
            T.Allocate (Element_Count (Settings.Value_Heads), Item.Alpha_Row);
            T.Allocate (Element_Count (Settings.Value_Heads), Item.Beta_Row);
            T.Allocate
              (Element_Count (Value_Width (Settings)), Item.Blend_Row);
            T.Allocate (Conv_Room (Settings), Item.Conv_State);
            T.Allocate (State_Room (Settings), Item.Delta_State);
            Item.Kept_States := 0;
            Item.Kept_Newest := 0;
            Item.Ring_Floor := 0;
            Item.Record_Of := [others => 0];
            Item.Made_At := 0;

            if Settings.Shared_Feed > 0 then
               T.Allocate
                 (Element_Count (Settings.Shared_Feed), Item.Shared_Row);
               T.Allocate
                 (Element_Count (Settings.Shared_Feed), Item.Shared_Up_Row);
               T.Allocate (Width, Item.Shared_Out_Row);
            end if;

            if Item.Head_Gate = null or else Item.Query_Full = null
              or else Item.Mix_Row = null
              or else Item.Z_Row = null or else Item.Alpha_Row = null
              or else Item.Beta_Row = null or else Item.Blend_Row = null
              or else Item.Conv_State = null or else Item.Delta_State = null
              or else (Settings.Shared_Feed > 0
                       and then (Item.Shared_Row = null
                                 or else Item.Shared_Up_Row = null
                                 or else Item.Shared_Out_Row = null))
            then
               Close (Item);
               Status := E.Make (E.Memory_Allocation_Failed);
               return;
            end if;

            Item.Conv_State.all := [others => 0.0];
            Item.Delta_State.all := [others => 0.0];
         end;
      end if;

      --  The shared expert's rows, for a mixture that has one and is not
      --  the hybrid, which makes them with the rest of its own above:
      --  DeepSeek2's two shared experts run on every mixture layer.
      if Settings.Shared_Feed > 0 and then Item.Shared_Row = null then
         T.Allocate
           (Element_Count (Settings.Shared_Feed), Item.Shared_Row);
         T.Allocate
           (Element_Count (Settings.Shared_Feed), Item.Shared_Up_Row);
         T.Allocate (Width, Item.Shared_Out_Row);
         if Item.Shared_Row = null or else Item.Shared_Up_Row = null
           or else Item.Shared_Out_Row = null
         then
            Close (Item);
            Status := E.Make (E.Memory_Allocation_Failed);
            return;
         end if;
      end if;

      --  LFM3's convolution layers keep the last few positions' B times x
      --  a layer, one slot, cleared -- a memory and no state. The state is
      --  given one number anyway: a session with linear layers is told by
      --  having one, and a rewind clears it as it clears the memory.
      if Is_Lfm3 (Settings.Kind) then
         T.Allocate (Conv_Room (Settings), Item.Conv_State);
         T.Allocate
           (Element_Count'Max (State_Room (Settings), 1), Item.Delta_State);
         if Item.Conv_State = null or else Item.Delta_State = null then
            Close (Item);
            Status := E.Make (E.Memory_Allocation_Failed);
            return;
         end if;
         Item.Conv_State.all := [others => 0.0];
         Item.Delta_State.all := [others => 0.0];
         Item.Kept_States := 0;
         Item.Kept_Newest := 0;
         Item.Ring_Floor := 0;
         Item.Record_Of := [others => 0];
         Item.Made_At := 0;
      end if;

      --  Mamba keeps a state a session as a hybrid's linear layers do:
      --  the convolution's last positions and the scan's state, one slot,
      --  cleared. It does not draft or rewind, so the ring never grows
      --  past the one slot. Beside them the scratch one position needs.
      --  Jamba keeps the same, for its Mamba layers alone -- the rooms
      --  count only those, through Linear.
      if Pure_SSM (Settings.Kind) or else Is_Jamba (Settings.Kind) then
         declare
            Inner : constant Element_Count :=
              Element_Count (Settings.Inner_Size);
            State : constant Element_Count :=
              Element_Count (Settings.State_Size);
            DBC   : constant Element_Count :=
              Element_Count (Settings.Time_Rank) + 2 * State;

            --  Mamba2's convolution block and its one projection in: the
            --  gate, that block and a step a head laid end to end.
            DXBC   : constant Element_Count :=
              Inner + 2 * Element_Count (Settings.Groups) * State;
            In_Out : constant Element_Count :=
              Inner + DXBC + Element_Count (Settings.Ssm_Heads);
         begin
            T.Allocate (Conv_Room (Settings), Item.Conv_State);
            T.Allocate (State_Room (Settings), Item.Delta_State);
            Item.Kept_States := 0;
            Item.Kept_Newest := 0;
            Item.Ring_Floor := 0;
            Item.Record_Of := [others => 0];
            Item.Made_At := 0;
            if Item.Conv_State /= null then
               Item.Conv_State.all := [others => 0.0];
            end if;
            if Item.Delta_State /= null then
               Item.Delta_State.all := [others => 0.0];
            end if;

            if Is_Mamba2 (Settings.Kind) then
               --  XZ holds the whole projection in (z, x, B, C, dt); X
               --  the convolution block (x, B, C); DT a step a head; Y
               --  the scan's answer. DBC and DTR are Mamba's alone.
               T.Allocate (In_Out, Item.Mamba_XZ);
               T.Allocate (DXBC, Item.Mamba_X);
               T.Allocate (Element_Count (Settings.Ssm_Heads), Item.Mamba_DT);
               T.Allocate (Inner, Item.Mamba_Y);
            else
               T.Allocate (2 * Inner, Item.Mamba_XZ);
               T.Allocate (Inner, Item.Mamba_X);
               T.Allocate (DBC, Item.Mamba_DBC);
               T.Allocate
                 (Element_Count (Settings.Time_Rank), Item.Mamba_DTR);
               T.Allocate (Inner, Item.Mamba_DT);
               T.Allocate (Inner, Item.Mamba_Y);
               T.Allocate (Inner, Item.Mamba_Steps);
               T.Allocate (Inner * State, Item.Mamba_Decays);
            end if;
         end;
      end if;

      --  RWKV6 keeps a state a session as Mamba does: the two token-shift
      --  slots in the convolution memory and the linear-attention state
      --  in the delta state, one slot, cleared, no draft or rewind.
      --  Beside them the scratch one position through the block needs.
      if Is_RWKV (Settings.Kind) then
         declare
            RW   : constant Element_Count :=
              Element_Count (Settings.Embedding);
            Feed : constant Element_Count :=
              Element_Count (Settings.Feed_Forward);
         begin
            T.Allocate (Conv_Room (Settings), Item.Conv_State);
            T.Allocate (State_Room (Settings), Item.Delta_State);
            Item.Kept_States := 0;
            Item.Kept_Newest := 0;
            Item.Ring_Floor := 0;
            Item.Record_Of := [others => 0];
            Item.Made_At := 0;
            if Item.Conv_State /= null then
               Item.Conv_State.all := [others => 0.0];
            end if;
            if Item.Delta_State /= null then
               Item.Delta_State.all := [others => 0.0];
            end if;

            T.Allocate (RW, Item.Rwkv_N1);
            T.Allocate (RW, Item.Rwkv_Inp);
            T.Allocate (RW, Item.Rwkv_N2);
            T.Allocate (RW, Item.Rwkv_Mix);
            T.Allocate (5 * RW, Item.Rwkv_Lora);
            T.Allocate
              (5 * Element_Count (Settings.Mix_Extra), Item.Rwkv_WLora);
            T.Allocate (RW, Item.Rwkv_Rr);
            T.Allocate (RW, Item.Rwkv_Kk);
            T.Allocate (RW, Item.Rwkv_Vv);
            T.Allocate (RW, Item.Rwkv_Gg);
            T.Allocate (RW, Item.Rwkv_Ww);
            T.Allocate (RW, Item.Rwkv_Y);
            T.Allocate (Feed, Item.Rwkv_CK);
         end;
      end if;

      --  An architecture that normalizes its heads needs room for one,
      --  whether the plain way (Query_Norm) or Command-R+'s centred way
      --  (Query_Head_Norm).
      if Settings.Head_Size > 0
        and then Source.Layers /= null
        and then (for some L of Source.Layers.all =>
                    L.Query_Norm /= null or else L.Query_Head_Norm /= null)
      then
         T.Allocate (Element_Count (Settings.Head_Size), Item.Head_Row);
         if Item.Head_Row = null then
            Close (Item);
            Status := E.Make (E.Memory_Allocation_Failed);
            return;
         end if;
      end if;

      --  A mixture of experts needs three more, and a dense model needs
      --  none of them: allocating them anyway would charge every model
      --  for a feature almost none of them have.
      if Settings.Experts > 0 then
         T.Allocate (Element_Count (Settings.Experts), Item.Routing);
         T.Allocate (Width, Item.Mixture);
         T.Allocate (Width, Item.Expert_Row);

         if Item.Routing = null or else Item.Mixture = null
           or else Item.Expert_Row = null
         then
            Close (Item);
            Status := E.Make (E.Memory_Allocation_Failed);
            return;
         end if;
      end if;

      if (Item.Held = Exact
          and then (Item.Keys = null or else Item.Values = null))
        or else (Item.Held = Halved
                 and then (Item.Half_Keys = null
                           or else Item.Half_Values = null))
        or else (Item.Held in Eighth | Fourth | Float_Eighth | Transformed_Fourth
                 and then (Item.Byte_Keys = null
                           or else Item.Byte_Values = null
                           or else Item.Key_Scales = null
                           or else Item.Value_Scales = null))
        or else Item.Activation = null or else Item.Normalized = null
        or else Item.Query = null or else Item.Key_Row = null
        or else Item.Value_Row = null or else Item.Attention = null
        or else Item.Scores = null or else Item.Gate = null
        or else Item.Up = null or else Item.Logit_Row = null
      then
         Close (Item);
         Status := E.Make (E.Memory_Allocation_Failed);
         return;
      end if;
   end;

   if Settings.Kind = Qwen4_Exp then
      Open_Qwen4 (Item, Settings, Capacity, Status);
      if E.Is_Error (Status) then
         Close (Item);
         return;
      end if;
   end if;

   if Settings.Kind = DFlash then
      T.Allocate (Element_Count (Settings.Embedding) * 2048, Item.Draft_Features);
      T.Allocate (DSpark_Work_Room (Settings, Capacity), Item.Draft_Work);
      T.Allocate (Element_Count (Settings.Embedding) * Element_Count (Capacity), Item.Draft_Context);
      if Item.Draft_Features = null or else Item.Draft_Work = null or else Item.Draft_Context = null then
         Close (Item);
         Status := E.Make (E.Memory_Allocation_Failed);
         return;
      end if;
   end if;
   Item.Owner := Source'Unchecked_Access;
   if Source.Runtime_Pairs /= null then
      T.Allocate (Runtime_Tile * Source.Runtime_Rank, Item.Adapter_Rank);
      T.Allocate (Runtime_Tile * Source.Runtime_Rows, Item.Adapter_Output);
      if Item.Adapter_Rank = null or else Item.Adapter_Output = null then
         Close (Item);
         Status := E.Make (E.Memory_Allocation_Failed);
         return;
      end if;
   end if;
   Item.Team := Workers;

   --  LongRoPE's table, chosen by how far this session is opened rather
   --  than by how far the file says the model reaches: the short one for a
   --  session within the context the model was trained on, the long one
   --  past it, as the reference runtime chooses. Chosen by the file's
   --  reach, a four-thousand-token session of a Phi-3.5 turned every
   --  position by the long table its 128k context asks for.
   --  The session's own choice: the model's tables are left as they are,
   --  so a second session opened to another reach changes nothing here.
   declare
      Trained : constant Natural :=
        (if Settings.Rope_Original > 0 then Settings.Rope_Original
         else Settings.Context_Length);
   begin
      Item.Long_Rope := Capacity > Trained;
   end;

   --  And the token's table of angles made again: one kept from a session
   --  this one replaced, turned by the other table or another model's
   --  factors, matched this one's base, stretch and position all the same.
   Item.Turned := False;

   --  And no checkpoint slot past the ring until this session asks for
   --  one (Hold_Checkpoints): a session object opened again kept the one
   --  the closed session asked for, and its seat a slot larger.
   Item.Check_Slot := False;

   --  The arithmetic, fixed for the session's life: the backend's
   --  default as it stands now, read once here and never again while
   --  the session runs.
   Item.Arithmetic := Workers_CPU.Integer_Activation_Roles;
   Item.Context := Capacity;
   Item.Skipped_Count := 0;
   Item.Committed := 0;
   Item.Current := Ready;
   Source.Sessions := Source.Sessions + 1;
exception
   when others =>
      Close (Item);
      Status := E.Make (E.Memory_Allocation_Failed);
end Open;
