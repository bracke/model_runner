with Model_Runner.Output.Repetition;
with Model_Runner.CLI.MCP;
with Model_Runner.CLI.Options.Rooms;
with Model_Runner.CLI.Run_Settings;
with Model_Runner.CLI.Language_Server;
with Model_Runner.CLI.Tool_Turns;
with Model_Runner.Code_Health.Ada;
with Model_Runner.Code_Health.Ada_Profiles;
with Model_Runner.Code_Health.Config;
with Model_Runner.Code_Health.Engine;
with Model_Runner.Code_Health.Profiles;
with Model_Runner.Code_Health.Providers;
with Model_Runner.Code_Health.Remediation;
with Model_Runner.Config;
with Model_Runner.Sampling;
with Model_Runner.Conversation.Rooms;

separate (Model_Runner.CLI.Execute.Run_Command.Do_Run)
procedure Run_With (Team : Workers_CPU.Pool_Reference) is
   --  Whether the last reply began inside a think block its prompt opened:
   --  its answer, for --output-json, is what follows the block's close.
   Reply_Opened_Thought : Boolean := False;
   Discarded_Tokens : Natural := 0;
   Discarded_Time : Model_Runner.Clocks.Nanoseconds := 0;

   use type Model_Runner.Clocks.Nanoseconds;

   --  Why the first layer that did not go over whole did not, as a
   --  message key, or the empty string where every layer did.
   function Handed_Key return String is
   begin
      case Model_Runner.Backend.Device.First_Handing is
         when Model_Runner.Backend.Device.Not_Handed =>
            return "";
         when Model_Runner.Backend.Device.Shape_Handed =>
            return "statistics.handed.shape";
         when Model_Runner.Backend.Device.Packed_Handed =>
            return "statistics.handed.packed";
         when Model_Runner.Backend.Device.Cache_Handed =>
            return "statistics.handed.cache";
         when Model_Runner.Backend.Device.Blocks_Handed =>
            return "statistics.handed.blocks";
         when Model_Runner.Backend.Device.Room_Handed =>
            return "statistics.handed.room";
         when Model_Runner.Backend.Device.Refused_Handed =>
            return "statistics.handed.refused";
      end case;
   end Handed_Key;

   --  The draft model's session, kept beside a prefill cache file. A hit
   --  had the draft read the last 1,024 tokens of the prompt again --
   --  0.45 s on qwen3-8b's 3.3k-token prompt drafted by Qwen3-0.6B --
   --  because only the target's session was kept. Its eight leading bytes
   --  are a mark and how much of the text's front the draft never read
   --  (L.Skipped), which a snapshot does not hold. The generation keeps
   --  of it only what agrees with the prompt, as it does the target's.
   Draft_Mark : constant Model_Runner.Bytes.Byte_Array (0 .. 3) :=
     [16#4D#, 16#52#, 16#44#, 16#31#];   --  "MRD1"

   --  Read the draft's kept session, where there is one and it fits the
   --  draft model. Any trouble leaves the draft empty, which reads the
   --  end of the prompt as it did before there was one.
   procedure Load_Draft (Path : String) is
      use type Model_Runner.Bytes.Byte_Count;
      use type Model_Runner.Bytes.Byte_Array;
      Kept  : Files.File_Source;
      Room  : Model_Runner.Bytes.Byte_Array_Access;
      Local : E.Error_Info;
   begin
      if not Ada.Directories.Exists (Path) then
         return;
      end if;
      Files.Open (Kept, Path, Status => Local);
      if E.Is_Error (Local) then
         return;
      end if;
      if Files.Size (Kept) > 8 then
         Model_Runner.Bytes.Allocate (Files.Size (Kept), Room, Zeroed => False);
      end if;
      if Room /= null then
         Files.Read (Kept, 0, Room.all, Local);
      end if;
      Files.Close (Kept);
      if Room = null then
         return;
      end if;
      if E.Is_Ok (Local)
        and then Room (Room'First .. Room'First + 3) = Draft_Mark
      then
         L.Adopt
           (Draft_Session, Draft_Model, Room (Room'First + 8 .. Room'Last),
            Local);
         if E.Is_Ok (Local) then
            declare
               function At_Byte (Place : Model_Runner.Bytes.Byte_Count)
                 return Natural is (Natural (Room (Room'First + Place)));
            begin
               Model_Runner.Platform.Mark_Used (Path);
               L.Set_Skipped
                 (Draft_Session,
                  At_Byte (4) + 2 ** 8 * At_Byte (5) + 2 ** 16 * At_Byte (6)
                  + 2 ** 24 * (At_Byte (7) mod 128));
            end;
         end if;
      end if;
      Model_Runner.Bytes.Free (Room);
   exception
      when others =>
         Model_Runner.Bytes.Free (Room);
         L.Reset (Draft_Session);
   end Load_Draft;

   --  Keep the draft's session beside the cache file just written, or
   --  delete the one an earlier run left there when this run has none.
   procedure Save_Draft (Path : String) is
      use type Model_Runner.Bytes.Byte_Count;
      Room  : Model_Runner.Bytes.Byte_Array_Access;
      Whole : Model_Runner.Bytes.Byte_Array_Access;
      Local : E.Error_Info := E.Make (E.Lifecycle_Cache_Unreadable);
   begin
      if Draft_Ready and then L.Position (Draft_Session) > 0 then
         L.Snapshot (Draft_Session, Draft_Model, Room, Local);
         if E.Is_Ok (Local) and then Room /= null then
            Model_Runner.Bytes.Allocate
              (Room'Length + 8, Whole, Zeroed => False);
            if Whole = null then
               Local := E.Make (E.Memory_Allocation_Failed);
            else
               declare
                  Skip : constant Natural := L.Skipped (Draft_Session);
               begin
                  Whole (Whole'First .. Whole'First + 3) := Draft_Mark;
                  for Place in 0 .. 3 loop
                     Whole (Whole'First + 4
                            + Model_Runner.Bytes.Byte_Count (Place)) :=
                       Model_Runner.Bytes.Byte
                         ((Skip / 2 ** (8 * Place)) mod 256);
                  end loop;
               end;
               Whole (Whole'First + 8 .. Whole'Last) := Room.all;
               Write_File (Path, Whole.all, Local, Durable => False);
               Model_Runner.Bytes.Free (Whole);
            end if;
         end if;
         Model_Runner.Bytes.Free (Room);
      end if;
      if E.Is_Error (Local) and then Ada.Directories.Exists (Path) then
         Ada.Directories.Delete_File (Path);
      end if;
   exception
      when others =>
         Model_Runner.Bytes.Free (Room);
         Model_Runner.Bytes.Free (Whole);
   end Save_Draft;

   --  Which model runs, and with what -- each setting as the run has it,
   --  decided: the backend that answers, the context the session holds,
   --  the reply's length and the sampling, the model's own where none was
   --  named. Said at a terminal once the session is open.
   procedure Say_Running is
      Path : constant String := T.To_String (Item.Model_Path);
      Cut  : constant Natural := Ada.Strings.Fixed.Index (Path, "/", Ada.Strings.Backward);
      Used : constant Model_Runner.Sampling.Configuration := Opt.Sampling_For (Item, Prepared);

      --  A setting's number as it was likely typed: 0.4, not 0.400.
      function Number (Value : Model_Runner.Numerics.Real) return String is
         Shown : constant String := T.Image (Long_Float (Value), Decimals => 3);
         Last  : Natural := Shown'Last;
      begin
         if Ada.Strings.Fixed.Index (Shown, ".") = 0 then
            return Shown;
         end if;
         while Last > Shown'First and then Shown (Last) = '0' loop
            Last := Last - 1;
         end loop;
         if Shown (Last) = '.' then
            Last := Last - 1;
         end if;
         return Shown (Shown'First .. Last);
      end Number;

      function Part (Key, Value : String) return String
      is (Loc.Text (Catalog, Key, [Loc.Named ("value", Value)]));
   begin
      Pres.Put_Note
        (Screen, "cli.run.starting",
         [Loc.Named ("model", Path (Cut + 1 .. Path'Last)),
          Loc.Named ("backend", Model_Runner.Backend.Backend_Name (Item.Backend)),
          Loc.Named ("size", T.Image (Long_Long_Integer (L.Capacity (Session)))),
          Loc.Named
            ("count",
             --  A conversation's turn has no limit unless one was named;
             --  a run's reply has --max-tokens or the default.
             (if Opt."=" (Item.Prompt_Kind, Opt.Prompt_Interactive) and then not Item.Max_Tokens_Set
              then Loc.Text (Catalog, "cli.run.starting.reply_open")
              else Loc.Text (Catalog, "cli.run.starting.reply_limit",
                             [Loc.Named ("value", T.Image (Long_Long_Integer (Opt.Run_Reply_Tokens (Item))))]))),
          Loc.Named
            ("detail",
             Part ("cli.run.starting.temperature", Number (Used.Temperature))
             & ", " & Part ("cli.run.starting.top_k", T.Image (Long_Long_Integer (Used.Top_K)))
             & ", " & Part ("cli.run.starting.top_p", Number (Used.Top_P))
             & ", " & Part ("cli.run.starting.min_p", Number (Used.Min_P)))]);
   end Say_Running;

begin
   Status := E.Exit_Success;

   --  Route an interrupt to a clean cancellation for the duration of the
   --  run. Loading and generation both observe it at bounded intervals.
   Model_Runner.Platform.Signals.Install (Cancel'Unchecked_Access, Attached);

   --  A command the harness runs for the session -- a check, a build --
   --  is stopped by the same interrupt.
   Model_Runner.Framework.Execution.Watch (Cancel'Unchecked_Access);

   --  Brain floats and an adapter are refused together rather than
   --  merged and rounded: what a merge adds is a small difference to
   --  every weight it touches, and eight mantissa bits is where a
   --  small difference goes.
   if not T.Is_Empty (Item.Adapter_Path)
     and then not Item.Adapter_Runtime
     and then Item.Repack = L.To_BF16
   then
      Condition := E.Make (E.CLI_Option_Combination);
      E.Add_Text (Condition, "option", "--lora", E.Param_Identifier);
      E.Add_Text (Condition, "other", "--repack bf16", E.Param_Identifier);
      Fail (Condition);
      return;
   end if;

   Load
     (Item, Screen, Source, Container, Prepared, True,
      Reporter'Unchecked_Access, Cancel'Unchecked_Access, Condition);

   --  A device the run chose itself, without a device option asked for,
   --  that will not hold the model: said by the caller and run again on
   --  the processor (Retry_On_CPU), not refused.
   if E."=" (Condition.Code, E.Memory_Limit_Exceeded)
     and then Model_Runner.Backend."="
                (Item.Backend, Model_Runner.Backend.Backend_Device)
     and then not Item.Backend_Set
     and then not Item.Device_Memory_Set
     and then not Item.Device_Index_Set
     and then not Item.Device_Patience_Set
   then
      Cleanup;
      Retry_On_CPU := True;
      return;
   end if;

   if E.Is_Error (Condition) then
      Fail (Condition);
      return;
   end if;

   --  The adapter, merged into the weights before anything is
   --  generated. A merge is not a second set of weights carried
   --  alongside: what it costs is the load, and evaluation costs what
   --  it cost before.
   --  Every adapter, in the order it was given. A merge is an
   --  addition, so they stack; a scale of minus one subtracts, which
   --  is how one comes off again.
   for Which in 1 .. Item.Adapter_Count loop
      declare
         From   : Files.File_Source;
         Second : Containers.Container;

         --  The Nth scale belongs to the Nth adapter, and an adapter
         --  named without one is the adapter as it was trained.
         Scale : constant Model_Runner.Numerics.Real :=
           (if Which <= Item.Scale_Count
            then Item.Adapter_Scales (Which)
            else 1.0);
      begin
         Files.Open
           (From, T.To_String (Item.Adapters (Which)),
            Status => Condition);
         if E.Is_Error (Condition) then
            Fail (Condition);
            return;
         end if;

         Containers.Reader.Parse (Second, From, Status => Condition);
         if E.Is_Error (Condition) then
            Files.Close (From);
            Fail (Condition);
            return;
         end if;

         if Item.Adapter_Runtime then
            L.Attach_Adapter (Prepared, Second, From, Scale, Condition, Cancel => Cancel'Unchecked_Access);
         else
            L.Merge_Adapter (Prepared, Second, From, Scale, Condition);
         end if;

         Containers.Close (Second);
         Files.Close (From);

         if E.Is_Error (Condition) then
            Fail (Condition);
            return;
         end if;
      end;
   end loop;

   --  A model that cannot say what comes next cannot be run. Refused
   --  here rather than at the first evaluation, so that a caller who
   --  asked the wrong command of the right model is told before a
   --  session, a cache and a worker pool are built for a generation
   --  that is not going to happen. `embed` is what such a model is
   --  for, and saying so is more use than the code alone.
   if not L.Config (Prepared).Has_Head then
      declare
         Refusal : E.Error_Info := E.Make (E.Arch_No_Output_Head);
      begin
         E.Add_Text
           (Refusal, "architecture",
            L.Architecture_Name (L.Config (Prepared).Kind),
            E.Param_Identifier);
         Fail (Refusal);
         return;
      end;
   end if;

   --  The arithmetic, told to the backend before the session opens
   --  and therefore before anything is dispatched. The backend states
   --  that it must be told once and not part way through a run, which
   --  is why this is here and not a parameter of every product.
   Use_Arithmetic (Chosen_Arithmetic (Item, Prepared));

   L.Open
     (Session, Prepared, Item.Context_Size,
      Session_Bounds => Session_Bounds (Item),
      Workers => Team, Cache => Item.Cache, Status => Condition,
      Values => Item.Values, Paged => Session_Paging (Item));
   if E.Is_Error (Condition) then
      Fail (Condition);
      return;
   end if;

   Say_Device_Room (Screen, Session);

   if Pres.Error_Is_Terminal (Screen) then
      Say_Running;
   end if;

   --  A context nobody named, held to what the device's room was counted
   --  for rather than the model's own: said, because a conversation that
   --  ends there would otherwise end without a reason anybody was given.
   if Item.Context_Size = 0
     and then L.Device_Context (Prepared) > 0
     and then L.Capacity (Session) = L.Device_Context (Prepared)
     and then L.Capacity (Session) < L.Config (Prepared).Context_Length
   then
      Pres.Put_Note
        (Screen, "cli.note.context_held",
         [Loc.Named
            ("value", T.Image (Long_Long_Integer (L.Capacity (Session)))),
          Loc.Named
            ("total",
             T.Image
               (Long_Long_Integer (L.Config (Prepared).Context_Length)))]);
   end if;

   --  An option that cannot do anything here says so rather than
   --  being accepted and forgotten -- and whether it can is known only
   --  now, once the model has said whether it carries a next-token
   --  block that drafts on its own.
   if Item.Draft_Tokens_Set
     and then not Item.Adapter_Runtime
     and then T.Is_Empty (Item.Draft_Path)
     and then not Item.Draft_Lookup
     and then not L.Drafts_Next (Session)
   then
      Pres.Put_Note (Screen, "cli.note.draft_tokens_unused");
   end if;

   --  A draft model, when one was named: a second, smaller model that
   --  proposes what it would say next so that this one can check
   --  several tokens in a single pass over its weights.
   --
   --  Loaded exactly as the model was, with the same limits and the
   --  same refusals. What is checked here is the one thing that makes
   --  two models comparable at all: a proposal is a token identifier,
   --  so two models that number their tokens differently would be
   --  agreeing about numbers rather than about text.
   --  And where none was named and nothing else would draft -- a
   --  dense model of Next_Draft_Bytes a token or more, with no block
   --  past its stack -- a draft out of the model store or the
   --  model's own folder, when one there numbers its tokens as this
   --  one does; see Drafts.Find. Found, it is said so
   --  and loaded as a named one is; one that will not load or open
   --  leaves the run to draft as it would have without it, since
   --  nobody asked for it.
   --  A draft the model names beside itself comes first, whatever
   --  the rest says: someone chose it. See Drafts.Paired.
   if Model_Runner.Draft_Policy.Seeks_Paired_Draft (Prepared, Asked_Drafting (Item))
   then
      Auto_Draft :=
        T.To_Bounded
          (Model_Runner.Drafts.Paired
             (Model_Runner.Platform.Resolve_Model_Path
                (Resolve_Alias (T.To_String (Item.Model_Path))),
              Model_Runner.Platform.Models_Directory, Model_Runner.Platform.Other_Models_Directory));
   end if;

   if T.Is_Empty (Auto_Draft)
     and then Model_Runner.Draft_Policy.Seeks_Store_Draft
                (Prepared, Session, Asked_Drafting (Item))
   then
      --  In both folders of models, and beside the model: a folder of
      --  models kept by hand is where the small one of a family usually is.
      Auto_Draft :=
        T.To_Bounded
          (Model_Runner.Drafts.Find_Around
             (Model_Runner.Platform.Resolve_Model_Path (Resolve_Alias (T.To_String (Item.Model_Path))),
              Container, L.Vocabulary (Prepared).all,
              Model_Runner.Platform.Models_Directory, Model_Runner.Platform.Other_Models_Directory));
   end if;

   --  How much to reason, where the command line named it: refused for a
   --  model whose template reads no such level, by the rule /work's
   --  calls are fitted by.
   if Model_Runner.Templates."/=" (Item.Effort, Model_Runner.Templates.Effort_Unstated) then
      declare
         Fitted : Model_Runner.Framework.Inference_Policy.Effective;
      begin
         Model_Runner.Framework.Inference_Policy.Fit
           ((others => <>),
            (Base     => Opt.Sampling_For (Item, Prepared),
             Given    => Item.Sampling_Given,
             Thinking => Item.Thinking,
             Effort   => Item.Effort,
             others   => <>),
            Model_Runner.Templates.Controls_Of (L.Template (Prepared).all), Fitted, Condition);
         if E.Is_Error (Condition) then
            Fail (Condition);
            return;
         end if;
      end;
   end if;

   if not T.Is_Empty (Item.Draft_Path)
     or else not T.Is_Empty (Auto_Draft)
   then
      declare
         Asked : constant Boolean := not T.Is_Empty (Item.Draft_Path);
      begin
         Load (Item, Screen, Draft_Source, Draft_Container, Draft_Model,
               True, null, Cancel'Unchecked_Access, Condition,
               Target => Prepared'Unchecked_Access,
               Instead =>
                 (if Asked then T.To_String (Item.Draft_Path)
                  else T.To_String (Auto_Draft)));

         if Asked and then E.Is_Error (Condition) then
            Fail (Condition);
            return;
         end if;

         --  A draft's head at four bits and its eight-bit layers at
         --  five: what it proposes is checked token by token, so this
         --  changes how many are taken and never what the run writes.
         --  What will not go is left as the file has it.
         if E.Is_Ok (Condition) then
            declare
               Lighter : E.Error_Info;
            begin
               L.Lighten_Draft
                 (Draft_Model,
                  Model_Runner.Platform.Core_Count, Lighter);
            end;
         end if;

         if Asked and then not Numbers_Alike (Draft_Model, Prepared)
         then
            Fail (Draft_Mismatch (L.Config (Draft_Model).Vocabulary,
                                  L.Config (Prepared).Vocabulary));
            return;
         end if;

         --  The same worker pool. A draft that runs serial while the
         --  model it drafts for runs across seven workers is a draft
         --  paying seven times what it should for every proposal, and
         --  the run measures as though drafting were hopeless when
         --  what was hopeless was the arrangement. The two never
         --  evaluate at once -- a round proposes, then checks -- so
         --  one pool serves both.
         if E.Is_Ok (Condition)
           and then (Asked or else Numbers_Alike (Draft_Model, Prepared))
         then
            L.Open
              (Draft_Session, Draft_Model,
               (if L."=" (L.Config (Draft_Model).Kind, L.DFlash) then L.Capacity (Session) else Item.Context_Size),
               Session_Bounds => Session_Bounds (Item),
               Workers => Team,
               Cache => (if L."=" (L.Config (Draft_Model).Kind, L.DFlash) then L.Exact else Item.Cache),
               Status => Condition,
               Values => (if L."=" (L.Config (Draft_Model).Kind, L.DFlash)
                          then L.Same_As_Keys else Item.Values), Paged => Session_Paging (Item));
            if E.Is_Error (Condition) and then Asked then
               Fail (Condition);
               return;
            end if;

            Draft_Ready := E.Is_Ok (Condition);
         end if;

         if not Asked then
            Condition := E.Success;
            Auto_Drafted := Draft_Ready;
            if Draft_Ready then
               Pres.Put_Note
                 (Screen, "cli.note.draft_from_store",
                  [Loc.Named
                     ("model",
                      Ada.Directories.Simple_Name
                        (T.To_String (Auto_Draft)))]);
            end if;
         end if;
      end;
   end if;

   --  A model to embed with for the agent's retrieve tool, loaded like
   --  any other and used on its own session. It need not number its
   --  tokens like the model being run -- it only reads text and reports
   --  a vector -- so, unlike the draft, no vocabulary check is due.
   if Item.Agent and then not T.Is_Empty (Item.Embed_Model_Path) then
      Load (Item, Screen, Embed_Source, Embed_Container, Embed_Model,
            True, null, Cancel'Unchecked_Access, Condition,
            Instead => T.To_String (Item.Embed_Model_Path));
      if E.Is_Error (Condition) then
         Fail (Condition);
         return;
      end if;
      Embed_Model_Ready := True;
   end if;

   --  A schema is a grammar written in another notation, so it
   --  becomes one here and everything below treats it as one. The
   --  parser has already refused a caller who named both.
   if Item.Schema_Text /= null
     or else not T.Is_Empty (Item.Schema_Path)
   then
      declare
         Text : Opt.Text_Access := null;
         Written : Opt.Text_Access := null;
         Last    : Natural;
      begin
         if Item.Schema_Text /= null then
            Text := new String'(Item.Schema_Text.all);
         else
            Read_File
              (T.To_String (Item.Schema_Path),
               Model_Runner.Schema.Max_Schema_Bytes, Text, Condition);
            if E.Is_Error (Condition) then
               Free_Text (Text);
               Fail (Condition);
               return;
            end if;
         end if;

         --  A schema may expand to 64 KiB of grammar. Holding that maximum
         --  beside the command's other fixed rooms contributed to a 283 KiB
         --  frame for every run, including one without a schema.
         Written := new String (1 .. Model_Runner.Schema.Max_Grammar_Bytes);
         Model_Runner.Schema.To_Grammar
           (Text.all, Written.all, Last, Condition);
         Free_Text (Text);

         if E.Is_Error (Condition) then
            Free_Text (Written);
            Fail (Condition);
            return;
         end if;

         Model_Runner.Grammar.Compile
           (Rules, Written.all (1 .. Last), Condition);
         Free_Text (Written);
         if E.Is_Error (Condition) then
            Fail (Condition);
            return;
         end if;

         Rules_Ready := True;
      exception
         when others =>
            Free_Text (Text);
            Free_Text (Written);
            raise;
      end;
   end if;

   --  The grammar, before anything is generated. A grammar that will
   --  not compile is the caller's mistake and is worth finding before
   --  a model is asked to produce anything under it.
   if Item.Grammar_Text /= null
     or else not T.Is_Empty (Item.Grammar_Path)
   then
      declare
         Text : Opt.Text_Access := null;
      begin
         if Item.Grammar_Text /= null then
            Text := new String'(Item.Grammar_Text.all);
         else
            Read_File
              (T.To_String (Item.Grammar_Path),
               Model_Runner.Limits.Default_Session_Limits
                 .Max_Prompt_Bytes,
               Text, Condition);
            if E.Is_Error (Condition) then
               Fail (Condition);
               return;
            end if;
         end if;

         Model_Runner.Grammar.Compile (Rules, Text.all, Condition);
         Free_Text (Text);

         if E.Is_Error (Condition) then
            Fail (Condition);
            return;
         end if;

         Rules_Ready := True;
      end;
   end if;

   --  The tools, and the one question worth asking about them: does
   --  this model's template have anywhere to put them. A model told
   --  about no tools answers as though there were none, which looks
   --  from the outside like a model that chose not to call one.
   if Item.Tools_Text /= null
     or else not T.Is_Empty (Item.Tools_Path)
   then
      declare
         Text : Opt.Text_Access := null;
      begin
         if Item.Tools_Text /= null then
            Text := new String'(Item.Tools_Text.all);
         else
            Read_File
              (T.To_String (Item.Tools_Path),
               Model_Runner.Tools.Max_Definition_Bytes, Text,
               Condition);
            if E.Is_Error (Condition) then
               Fail (Condition);
               return;
            end if;
         end if;

         Model_Runner.Tools.Read (Offered, Text.all, Condition);
         Free_Text (Text);

         if E.Is_Error (Condition) then
            Fail (Condition);
            return;
         end if;

         if not L.Template_Ready (Prepared) then
            Fail (L.Template_Condition (Prepared));
            return;
         end if;

         if not Model_Runner.Templates.Reads_Tools
                  (L.Template (Prepared).all)
         then
            Condition := E.Make (E.Tools_Not_In_Template);
            Fail (Condition);
            return;
         end if;

         Tools_Ready := True;
      end;
   end if;

   --  A saved session, before the prompt is looked at. What it fills
   --  is the cache and the history, which is exactly what the prompt
   --  would otherwise have to be read to produce; the generation then
   --  keeps whatever of it the prompt agrees with and re-reads only
   --  the rest.
   --
   --  A restore that fails ends the run. It was asked for, and going
   --  on without it would silently do the slow thing after being told
   --  to do the fast one.
   if Load_Path /= "" then
      declare
         --  The auto cache is tolerant: a stale or unreadable one is
         --  no failure, only a prompt read in full. An explicit
         --  session was asked for and its failure ends the run.
         Auto : constant Boolean := Cache_Path /= "";
         Kept : Files.File_Source;
      begin
         Files.Open (Kept, Load_Path, Status => Condition);
         if Auto and then not E.Is_Error (Condition) then
            Model_Runner.Platform.Mark_Used (Load_Path);
         end if;
         if E.Is_Error (Condition) then
            if not Auto then
               Fail (Condition);
               return;
            end if;
         elsif Auto and then Files.Is_Mapped (Kept)
           and then Model_Runner.Bytes.">" (Files.Size (Kept), 0)
         then
            --  The prefill cache read where it is mapped rather than
            --  copied first: allocating and filling a copy was half of
            --  what adopting a 0.5 GB one took. Only the cache's own
            --  file, which is only ever replaced by a rename and never
            --  written in place, so the pages under the map stay whole; a
            --  session the caller names could be cut short under it.
            declare
               use type Model_Runner.Bytes.Byte_Count;
               Mapped : constant Model_Runner.Bytes.Byte_Array
                          (0 .. Files.Size (Kept) - 1)
                 with Import, Address => Files.Base (Kept);
            begin
               L.Adopt (Session, Prepared, Mapped, Condition);
               Files.Close (Kept);
               Prefix_Reused := not E.Is_Error (Condition);
            end;
         else
            declare
               Length : constant Model_Runner.Bytes.Byte_Count :=
                 Files.Size (Kept);
               Room   : Model_Runner.Bytes.Byte_Array_Access;
            begin
               Model_Runner.Bytes.Allocate (Length, Room);
               if Room = null then
                  Files.Close (Kept);
                  if not Auto then
                     Fail (E.Make (E.Memory_Allocation_Failed));
                     return;
                  end if;
               else
                  Files.Read (Kept, 0, Room.all, Condition);
                  Files.Close (Kept);

                  if E.Is_Ok (Condition) then
                     L.Adopt (Session, Prepared, Room.all, Condition);
                  end if;

                  Model_Runner.Bytes.Free (Room);

                  if E.Is_Error (Condition) then
                     if not Auto then
                        Fail (Condition);
                        return;
                     end if;
                  else
                     Prefix_Reused := True;
                  end if;
               end if;
            end;
         end if;
      exception
         when others =>
            --  A cache that raised while being adopted is no failure
            --  either: the prompt is read in full. An explicit
            --  --load-session still faults.
            if not Auto then
               raise;
            end if;
            Prefix_Reused := False;
      end;
   end if;

   if Prefix_Reused and then Draft_Ready and then Cache_Path /= "" then
      Load_Draft (Model_Runner.CLI.Prefill_Slots.Draft_Path (Load_Path));
   end if;

   --  Interactive mode owns its own loop; it needs the same prepared model
   --  and session, so it is entered here rather than earlier.
   if Item.Prompt_Kind = Opt.Prompt_Interactive then
      declare
         --  A turn of the conversation with the built-in tools: the agent
         --  loop on the conversation's own history, each call shown as it
         --  is made, one that changes something asked of the user first.
         Talk_Runner  : aliased Model_Runner.CLI.Tool_Turns.Hooked_Instance;
         Talk_Health  : aliased Model_Runner.Code_Health.Engine.Instance;
         Talk_Gate    : aliased Model_Runner.Code_Health.Remediation.Completion_Gate;
         Talk_Gate_Ready : Boolean := False;
         Talk_Asker   : aliased Console_Inquirer (Screen'Unchecked_Access);
         Talk_Approve : aliased Model_Runner.CLI.Tool_Turns.Conversation_Approver (Screen'Unchecked_Access);
         Talk_Watch   : aliased Agent_Watch (Screen'Unchecked_Access, Trace => False, Log => null);
         Talk_Tools   : Model_Runner.Tools.Definitions;
         Talk_Ready   : Boolean := False;

         --  The most steps a turn takes: a conversation's task is read,
         --  changed and checked in more than a single prompt's few.
         Talk_Steps : constant Positive := Positive'Max (Item.Max_Steps, 32);

         --  Helpers: delegate hands a part of the work to one that starts
         --  with nothing of the conversation and reports back only its
         --  result, so what it read does not fill the conversation's
         --  context. Its session is opened when the first is wanted and
         --  closed when the turn ends -- no memory held for a helper never
         --  made, nor one for a model /model let go -- its context the
         --  conversation's, up to 8,192 tokens. Its calls are shown and
         --  asked about as the conversation's own are.
         Talk_Request  : aliased Gen.Request;
         Helper_Room   : constant Natural :=
           (if Item.Context_Size = 0 then 8192 else Natural'Min (Item.Context_Size, 8192));
         Talk_Delegate : aliased Model_Delegator
           (Src    => Prepared'Access,
            Req    => Talk_Request'Access,
            Stops  => Stop_Set'Access,
            Time   => Clock'Unchecked_Access,
            Seed   => Seeds'Unchecked_Access,
            Steps  => Talk_Steps,
            Budget => Item.Max_Total_Tokens,
            Count  => 1);

         procedure Open_Helper is
            Opened : E.Error_Info;
         begin
            Talk_Delegate.Draft := (if Draft_Ready then Draft_Model'Unchecked_Access else null);
            Talk_Delegate.Bounds := Session_Bounds (Item);
            L.Open
              (Talk_Delegate.Sessions (1), Prepared, Helper_Room,
               Session_Bounds => Session_Bounds (Item),
               Workers => Team, Cache => Item.Cache,
               Values => Item.Values,
               Status => Opened);
            if E.Is_Ok (Opened) then
               Talk_Delegate.Ready := 1;
               Talk_Delegate.Leases.Open (1);
            end if;
         end Open_Helper;

         procedure Close_Helper is
         begin
            if Talk_Delegate.Ready > 0 then
               L.Close (Talk_Delegate.Draft_Sessions (1));
               L.Close (Talk_Delegate.Sessions (1));
               Talk_Delegate.Ready := 0;
               Talk_Delegate.Leases.Open (0);
            end if;
         end Close_Helper;

         procedure Configure_Code_Health (Condition : out E.Error_Info) is
            package Health_Config renames Model_Runner.Code_Health.Config;
            Settings : Health_Config.Settings := Health_Config.Defaults;
            Registry : Model_Runner.Code_Health.Providers.Registry;
            Profiles : Model_Runner.Code_Health.Profiles.Profile_Set;
            Native   : aliased Model_Runner.Code_Health.Ada.Instance;
            Policy   : Model_Runner.Framework.Execution.Policy;
         begin
            for Index in 1 .. Model_Runner.Config.Count loop
               declare
                  Key : constant String := Model_Runner.Config.Key_At (Index);
               begin
                  if Key'Length >= 12 and then Key (Key'First .. Key'First + 11) = "code-health." then
                     Health_Config.Set
                       (Settings, Key, Model_Runner.Config.Value_At (Index), Condition);
                     if E.Is_Error (Condition) then
                        return;
                     end if;
                  end if;
               end;
            end loop;
            Model_Runner.Code_Health.Providers.Register
              (Registry, Native'Unchecked_Access, Condition);
            if E.Is_Error (Condition) then
               return;
            end if;
            Model_Runner.Code_Health.Ada_Profiles.Add_Defaults (Profiles);
            Health_Config.Validate (Settings, Profiles, Registry, Condition);
            if E.Is_Error (Condition) or else not Settings.Enabled then
               return;
            end if;
            Policy.Allowed.Append ("gnatmake");
            Policy.Allowed.Append ("gprbuild");
            Policy.Allowed.Append ("alr");
            Policy.Allowed.Append ("gnatprove");
            Policy.Timeout := Positive (Settings.Focused_Deadline);
            Policy.Output_Limit := Positive (Settings.Feedback_Limit);
            Policy.Network := True;
            Model_Runner.Code_Health.Engine.Initialize
              (Talk_Health, Ada.Directories.Current_Directory, Condition,
               Execution_Policy => Policy,
               Cancel         => Cancel'Unchecked_Access,
               Profile        => Ada.Strings.Unbounded.To_String (Settings.Fast_Profile),
               Focused_Profile => Ada.Strings.Unbounded.To_String (Settings.Focused_Profile),
               Configuration  => Health_Config.Fingerprint (Settings, Profiles),
               Deadline       => Positive (Settings.Fast_Deadline),
               Focused_Deadline => Positive (Settings.Focused_Deadline),
               Fallback_Test  => Ada.Strings.Unbounded.To_String (Settings.Focused_Test),
               Feedback_Limit => Positive (Settings.Feedback_Limit));
            if E.Is_Ok (Condition) then
               Model_Runner.Code_Health.Engine.Use_Profiles
                 (Talk_Health, Profiles, Condition);
            end if;
            if E.Is_Ok (Condition) and then Model_Runner.CLI.Language_Server.Configured then
               Model_Runner.Code_Health.Engine.Use_Language_Server
                 (Talk_Health, Model_Runner.CLI.Language_Server.Problems_In'Access);
            end if;
            if E.Is_Ok (Condition) then
               Model_Runner.Code_Health.Engine.Capture_Baseline (Talk_Health, Condition);
            end if;
            if E.Is_Ok (Condition) and then Settings.On_Edit then
               Model_Runner.CLI.Tool_Turns.Enable_Code_Health
                 (Talk_Runner, Talk_Health'Unchecked_Access,
                  Ada.Directories.Current_Directory, Condition);
            end if;
            if E.Is_Ok (Condition) then
               Model_Runner.Code_Health.Remediation.Initialize
                 (Talk_Gate, Talk_Health'Unchecked_Access,
                  (Max_Stagnant    => Positive (Settings.Maximum_Stagnant),
                   Max_Assessments => Positive (Settings.Maximum_Assessments),
                   Threshold       => Model_Runner.Code_Health.Error,
                   Feedback_Limit  => Positive (Settings.Feedback_Limit)));
               Talk_Gate_Ready := True;
            end if;
         end Configure_Code_Health;

         procedure Converse
           (Messages : in out Conv.History;
            Request  : Gen.Request;
            Stops_In : Model_Runner.Stops.Set;
            Reason   : out Model_Runner.Agent.Stop_Reason)
         is
            Loop_Out : Model_Runner.Agent.Outcome;
            Read     : E.Error_Info;
         begin
            --  Wired once, on the first turn: the questions it may put, the
            --  tree its file tools are held to, and the tools that wiring
            --  can carry out.
            if not Talk_Ready then
               Talk_Runner.Use_Inquirer (Talk_Asker'Unchecked_Access);
               Talk_Delegate.Opener   := Open_Helper'Unrestricted_Access;
               Talk_Delegate.Approve  := Talk_Approve'Unchecked_Access;
               Talk_Delegate.Watcher  := Talk_Watch'Unchecked_Access;
               Talk_Delegate.Thinking := Item.Thinking;
               Talk_Delegate.Effort   := Item.Effort;
               Talk_Runner.Use_Delegator (Talk_Delegate'Unchecked_Access);
               Talk_Runner.Set_Base (Ada.Directories.Current_Directory);
               --  And /undo's files where the tools' are.
               Model_Runner.CLI.Tool_Turns.Set_Base (Ada.Directories.Current_Directory);
               --  Of those, the ones a conversation has use for: not the
               --  demonstrations -- a calculator, a fact table, text turned
               --  round or into base64 -- nor a scratchpad, which the
               --  conversation itself is. A model offered a fact table
               --  answered the capital of France from it.
               declare
                  Can         : Model_Runner.Tools.Definitions;
                  Kept        : Ada.Strings.Unbounded.Unbounded_String;
                  Builtins    : Ada.Strings.Unbounded.Unbounded_String;
                  Notes       : Ada.Strings.Unbounded.Unbounded_String;
                  Built_Count : Natural := 0;
                  Built_Bytes : Natural := 0;
               begin
                  Model_Runner.Tools.Read (Can, Talk_Runner.Offered_Text, Read);
                  for Index in 1 .. Model_Runner.Tools.Count (Can) loop
                     declare
                        Named : constant String := Model_Runner.Tools.Tool_Name (Can, Index);
                     begin
                        if not Model_Runner.CLI.Tool_Turns.Left_Out_Of_Talk (Named) then
                           declare
                              Defined : constant String := Model_Runner.Tools.Definition (Can, Index);
                           begin
                              Ada.Strings.Unbounded.Append
                                (Kept, (if Ada.Strings.Unbounded.Length (Kept) = 0 then "" else ", ")
                                       & Defined);
                              Built_Count := Built_Count + 1;
                              Built_Bytes := Built_Bytes + Defined'Length + Named'Length;
                           end;
                        end if;
                     end;
                  end loop;
                  Model_Runner.Tools.Close (Can);
                  Builtins := Kept;
                  --  And the tools of the user's servers, those started: one
                  --  that would not start said, and the rest go on. They are
                  --  admitted only while the common definition pool has room:
                  --  one large server cannot make the reader discard every
                  --  built-in tool.
                  if Model_Runner.CLI.MCP.Configured then
                     declare
                        Added         : Ada.Strings.Unbounded.Unbounded_String;
                        Added_Count   : Natural;
                        Added_Bytes   : Natural;
                        Omitted       : Natural;
                     begin
                        Model_Runner.CLI.MCP.Start_All (Notes);
                        Model_Runner.CLI.MCP.Bounded_Definitions
                          (Max_Count => Model_Runner.Tools.Max_Definitions - Built_Count,
                           Max_Bytes => Model_Runner.Tools.Max_Definition_Bytes - Built_Bytes,
                           Result    => Added,
                           Count     => Added_Count,
                           Bytes     => Added_Bytes,
                           Omitted   => Omitted);
                        if Omitted > 0 then
                           Ada.Strings.Unbounded.Append
                             (Notes, (if Ada.Strings.Unbounded.Length (Notes) = 0 then "" else [1 => ASCII.LF])
                              & T.Image (Long_Long_Integer (Omitted))
                              & (if Omitted = 1 then " tool does" else " tools do")
                              & " not fit in the conversation's tool limit and were omitted");
                        end if;
                        if Ada.Strings.Unbounded.Length (Added) > 0 then
                           Ada.Strings.Unbounded.Append
                             (Kept, (if Ada.Strings.Unbounded.Length (Kept) = 0 then "" else ", "));
                           Ada.Strings.Unbounded.Append (Kept, Added);
                        end if;
                     end;
                  end if;
                  Model_Runner.Tools.Read
                    (Talk_Tools, "[" & Ada.Strings.Unbounded.To_String (Kept) & "]", Read);
                  if E.Is_Error (Read)
                    and then Ada.Strings.Unbounded.Length (Kept) > Ada.Strings.Unbounded.Length (Builtins)
                  then
                     --  The bounds and canonical spellings above make this a
                     --  last-resort guard. Keep the built-ins usable even if
                     --  a server definition still surprises the reader.
                     Model_Runner.Tools.Read
                       (Talk_Tools, "[" & Ada.Strings.Unbounded.To_String (Builtins) & "]", Read);
                     Ada.Strings.Unbounded.Append
                       (Notes, (if Ada.Strings.Unbounded.Length (Notes) = 0 then "" else [1 => ASCII.LF])
                        & "the server tool definitions could not be combined and were omitted");
                  end if;
                  if Ada.Strings.Unbounded.Length (Notes) > 0 then
                     Pres.Put_Note
                       (Screen, "cli.interactive.mcp_failed",
                        [Loc.Named ("detail", Ada.Strings.Unbounded.To_String (Notes))]);
                  end if;
               end;
               Talk_Ready := True;
            end if;
            Talk_Watch.Text := Agent_Sink'Unchecked_Access;
            Agent_Sink.Screen := Screen'Unchecked_Access;
            Talk_Request := Request;
            Model_Runner.Agent.Run
              (Source     => Prepared,
               Session    => Session,
               Draft      => (if Draft_Ready then Draft_Model'Unchecked_Access else null),
               Draft_Session => (if Draft_Ready then Draft_Session'Unchecked_Access else null),
               Bounds     => Session_Bounds (Item),
               Messages   => Messages,
               Offered    => Talk_Tools,
               Executor   => Talk_Runner,
               Generation => Request,
               Stop_Set   => Stops_In,
               Capture    => Model_Runner.CLI.Run_Settings.Capture
                 (Item, Prepared, Session, Request, Item.Thinking, Item.Effort),
               Sink       => Agent_Sink'Unchecked_Access,
               Time       => Clock'Unchecked_Access,
               Seeds      => Seeds'Unchecked_Access,
               Cancel     => Cancel'Unchecked_Access,
               Max_Steps  => Talk_Steps,
               Thinking   => Item.Thinking,
               Effort     => Item.Effort,
               Hide_Reasoning => Item.Hide_Reasoning,
               Watch      => Talk_Watch'Unchecked_Access,
               Approve    => Talk_Approve'Unchecked_Access,
               Tool_Syntax =>
                 Model_Runner.Templates.Reading_Syntax (L.Template_Format (Prepared)),
               Compact    => True,
               Gate       =>
                 (if Talk_Gate_Ready then Talk_Gate'Unchecked_Access else null),
               Result     => Loop_Out);
            Model_Runner.CLI.Run_Settings.Report_Capture (Screen, Loop_Out);
            Close_Helper;
            Model_Runner.CLI.Held_Output.Release_Held (Agent_Sink);
            --  The answer's last line ended, so that what is said under it
            --  -- the status line -- is not put on the end of it.
            Pres.End_Line (Pres.Standard_Output_Sink (Agent_Sink));
            Reason := Loop_Out.Reason;
         end Converse;
      begin
         declare
            Health_Status : E.Error_Info;
         begin
            Configure_Code_Health (Health_Status);
            if E.Is_Error (Health_Status) then
               Fail (Health_Status);
            else
               Model_Runner.CLI.Interactive.Run
                 (Item, Screen, Prepared, Session,
                  (if Rules_Ready then Rules'Unchecked_Access else null),
                  (if Tools_Ready then Offered'Unchecked_Access else null),
                  Status, Cancel'Unchecked_Access,
                  Agent_Turn => Converse'Access,
                  Draft => (if Draft_Ready then Draft_Model'Unchecked_Access else null),
                  Draft_Session => (if Draft_Ready then Draft_Session'Unchecked_Access else null),
                  Auto_Drafted => Auto_Drafted);
            end if;
         end;
         Model_Runner.Tools.Close (Talk_Tools);
         --  The language server and the user's servers, where started,
         --  let go of.
         Model_Runner.CLI.Language_Server.Stop;
         Model_Runner.CLI.MCP.Stop_All;
      end;
      Cleanup;
      return;
   end if;

   --  Agent mode owns its loop too. It closes the tool loop the
   --  single run leaves open: the model's calls are run and the
   --  answers fed back until it answers. Without --tool-command the
   --  tools are the built-in ones and any --tools is ignored; with
   --  --tool-command the tools are the caller's, offered through
   --  --tools or --tools-file and run by handing each call to that
   --  program.
   if Item.Agent then
      if Item.Raw then
         Condition := E.Make (E.CLI_Option_Combination);
         E.Add_Text (Condition, "option", "--raw", E.Param_Identifier);
         E.Add_Text (Condition, "other", "--agent", E.Param_Identifier);
         Fail (Condition);
         return;
      end if;
      if not L.Template_Ready (Prepared) then
         Fail (L.Template_Condition (Prepared));
         return;
      end if;

      declare
         Messages_Room : Model_Runner.Conversation.Rooms.Holder;
         Messages     : Conv.History renames Messages_Room.Data.all;
         Agent_Tools  : aliased Model_Runner.Tools.Definitions;
         Built_Runner : aliased Model_Runner.Tools.Builtin.Instance;
         Cmd_Runner   : aliased Command_Runner (Item.Tool_Command);
         Request      : aliased Gen.Request;
         Watcher      : aliased Agent_Watch
           (Screen'Unchecked_Access,
            Trace => not T.Is_Empty (Item.Trace_File_Path),
            Log   => Messages'Access);
         --  An aliased copy so the approver can point at the guardrail
         --  rules; only their values are read, never the shared prompts.
         --  Command carries large fixed option rooms, so keep the copy off
         --  the run's stack as the other command copies are.
         Rules_Room   : Model_Runner.CLI.Options.Rooms.Holder;
         Rules_Copy   : Opt.Command renames Rules_Room.Data.all;
         Confirmer    : aliased Policy_Approver
                          (Screen'Unchecked_Access,
                           Rules_Copy'Unchecked_Access);
         --  Asks the user a question for the ask_user tool.
         Asker        : aliased Console_Inquirer
                          (Screen'Unchecked_Access);
         --  Embed with the dedicated model when one was loaded, else
         --  with the model being run.
         Embedder     : aliased Model_Embedder
           ((if Embed_Model_Ready then Embed_Model'Access
             else Prepared'Access),
            Embed_Session'Access);
         Embed_Open   : Boolean := False;

         --  Sessions apart from the run's own, on which delegated
         --  subtasks run their sub-agents, so the run's loop is
         --  undisturbed. Their context is the run's, or a bounded
         --  default when the run left the context to the model, so a
         --  second session does not double an unbounded one. One when
         --  the loop runs calls one at a time or the backend evaluates
         --  one session at a time (the device backend); otherwise a
         --  small pool, so several subtasks may run at once.
         Sub_Ready    : Natural := 0;
         Sub_Context  : constant Natural :=
           (if Item.Context_Size = 0 then 8192 else Item.Context_Size);
         Sub_Count    : constant Positive :=
           (if Item.Max_Parallel > 1
              and then Model_Runner.Backend."/="
                         (Item.Backend,
                          Model_Runner.Backend.Backend_Device)
            then Positive'Min (Item.Max_Parallel, 4)
            else 1);
         --  A shared pool is safe only when one session evaluates at a
         --  time; when several run at once each session computes on its
         --  own worker task instead (null), which the processor backends
         --  allow.
         Sub_Workers  : constant Model_Runner.Backend.CPU.Pool_Reference :=
           (if Sub_Count > 1 then null else Team);
         Delegate_Runner : aliased Model_Delegator
           (Src    => Prepared'Access,
            Req    => Request'Access,
            Stops  => Stop_Set'Access,
            Time   => Clock'Unchecked_Access,
            Seed   => Seeds'Unchecked_Access,
            Steps  => Positive'Max (1, Item.Max_Steps),
            Budget => Item.Max_Total_Tokens,
            Count  => Sub_Count);

         --  The schema the final answer must match, from --json-schema
         --  or --json-schema-file, or null for a free-text answer.
         Answer : Opt.Text_Access := null;

         --  Whether and how much the agent reasons: as the command line
         --  says, or as the policy a harness resolved for it is fitted to
         --  this model (--policy-file); and that fitting, for its trace.
         Agent_Thinking : Model_Runner.Templates.Thinking_Choice := Item.Thinking;
         Agent_Effort   : Model_Runner.Templates.Reasoning_Effort := Item.Effort;
         Agent_Settings : US.Unbounded_String;

         Using_Command : constant Boolean :=
           Item.Tool_Command /= null
           and then Item.Tool_Command.all /= "";

         --  One place the loop runs from, whichever tools and runner
         --  it was given.
         procedure Drive
           (Off  : Model_Runner.Tools.Definitions;
            Exec : in out Model_Runner.Tools.Runner.Instance'Class)
         is
            Loop_Out : Model_Runner.Agent.Outcome;
            Harnessed : constant Boolean := Ada.Environment_Variables.Exists
              (Model_Runner.Framework.Permissions.Agent_Root_Variable);
         begin
            --  Checkpoint at the close of each step, when one was asked
            --  for, so an interrupted run is resumable too.
            Watcher.Checkpoint :=
              US.To_Unbounded_String
                (T.To_String (Item.Checkpoint_File_Path));
            Watcher.Text := Agent_Sink'Unchecked_Access;
            Agent_Sink.Screen := Screen'Unchecked_Access;

            Model_Runner.CLI.Run_Settings.Set_Drafting
              (Item, Prepared, Session, Request, Draft_Ready => Draft_Ready,
               Auto_Drafted => Auto_Drafted,
               Feature_Draft => Draft_Ready and then L."=" (L.Config (Draft_Model).Kind, L.DFlash));
            --  In groups, as /work is: the run, then how it came out.
            Pres.Put_Heading (Screen, "cli.work.section.run", Pres.Diagnostic);
            Model_Runner.Agent.Run
              (Source     => Prepared,
               Session    => Session,
               Draft      => (if Draft_Ready then Draft_Model'Unchecked_Access else null),
               Draft_Session => (if Draft_Ready then Draft_Session'Unchecked_Access else null),
               Bounds     => Session_Bounds (Item),
               Messages   => Messages,
               Offered    => Off,
               Executor   => Exec,
               Generation => Request,
               Pictures   => Pictures,
               Capture    => Model_Runner.CLI.Run_Settings.Capture
                 (Item, Prepared, Session, Request, Agent_Thinking, Agent_Effort),
               Stop_Set   => Stop_Set,
               Sink       => Agent_Sink'Unchecked_Access,
               Time       => Clock'Unchecked_Access,
               Seeds      => Seeds'Unchecked_Access,
               Max_Steps  => Positive'Max (1, Item.Max_Steps),
               Thinking   => Agent_Thinking,
               Effort     => Agent_Effort,
               Hide_Reasoning => Item.Hide_Reasoning,
               Watch      => Watcher'Unchecked_Access,
               Approve    =>
                 (if Item.Confirm_Tools
                    or else Item.Deny_Tool_Count > 0
                    or else Item.Deny_Arg_Count > 0
                  then Confirmer'Unchecked_Access
                  else null),
               Max_Retries => Item.Max_Retries,
               Max_Total_Tokens => Item.Max_Total_Tokens,
               Max_Parallel => Positive'Max (1, Item.Max_Parallel),
               --  The loop reads calls in the shape the format the
               --  model renders with writes them -- the one named on
               --  the command line, or the one that stood in for a
               --  template that would not compile.
               --  Where that is the JSON envelope, the bare or fenced
               --  object too, as a session's /work reads it: models
               --  asked for a call often write it without the envelope.
               Tool_Syntax =>
                 Model_Runner.Templates.Reading_Syntax
                   (L.Template_Format (Prepared)),
               Compact     => Item.Compact,
               Work_Claim  => Harnessed,
               Answer_Schema =>
                 (if Answer /= null then Answer.all else ""),
               Result     => Loop_Out);
            Model_Runner.CLI.Run_Settings.Report_Capture (Screen, Loop_Out);
            --  Held back and never a call: the reply's own text, written.
            if Harnessed and then Loop_Out.Reason /= Model_Runner.Agent.Answered then
               Model_Runner.CLI.Held_Output.Drop_Held (Agent_Sink);
            else
               Model_Runner.CLI.Held_Output.Release_Held (Agent_Sink);
            end if;
            Ada.Text_IO.New_Line (Ada.Text_IO.Standard_Output);
            Pres.Put_Heading (Screen, "cli.work.section.outcome", Pres.Diagnostic, Gap => True);

            --  The calls and their results were shown as they happened
            --  by the watcher; here only the outcome is left to note --
            --  a clean answer, a stop short of one, or a failure.
            Pres.Put_Agent_Outcome
              (Screen,
               State => Model_Runner.Agent.Stop_Reason'Image
                          (Loop_Out.Reason),
               Steps => Loop_Out.Steps,
               Calls => Loop_Out.Calls,
               Result =>
                 (case Loop_Out.Reason is
                    when Model_Runner.Agent.Answered =>
                      Pres.Answered_Well,
                    when Model_Runner.Agent.Step_Limit
                       | Model_Runner.Agent.Timed_Out
                       | Model_Runner.Agent.Token_Limit
                       | Model_Runner.Agent.Repeating
                       | Model_Runner.Agent.Completion_Blocked
                       | Model_Runner.Agent.Declined =>
                      Pres.Stopped_Short,
                    when others => Pres.Failed));

            Status := E.Exit_Success;
            if Loop_Out.Reason /= Model_Runner.Agent.Answered
              and then E.Is_Error (Loop_Out.Error)
            then
               Pres.Report (Screen, Loop_Out.Error);
               Status := E.Exit_Status (Loop_Out.Error);
            elsif Loop_Out.Reason = Model_Runner.Agent.Cancelled then
               --  Interrupted is not finished, as a plain run says it is
               --  not: the table's status for a cancelled generation.
               Pres.Report (Screen, E.Make (E.Generation_Cancelled));
               Status := E.Exit_Status (E.Make (E.Generation_Cancelled));
            elsif Loop_Out.Reason = Model_Runner.Agent.Completion_Blocked then
               declare
                  Blocked : E.Error_Info :=
                    (if E.Is_Error (Loop_Out.Error)
                     then Loop_Out.Error else E.Make (E.Framework_Task_Not_Ready));
               begin
                  if E.Is_Ok (Loop_Out.Error) then
                     E.Add_Text (Blocked, "name", "code health");
                     E.Add_Text
                       (Blocked, "detail",
                        (if US.Length (Loop_Out.Completion_Feedback) = 0
                         then "mandatory completion checks remain unresolved"
                         else US.To_String (Loop_Out.Completion_Feedback)));
                  end if;
                  Pres.Report (Screen, Blocked);
                  Status := E.Exit_Status (Blocked);
               end;
            end if;

            --  Write the run's trace, if one was asked for: the calls
            --  and results the watcher recorded, wrapped in the run's
            --  tally. A trace that will not write does not fail the run,
            --  but is said.
            if Watcher.Trace then
               declare
                  File : Ada.Text_IO.File_Type;
                  function N (V : Natural) return String
                  is (T.Image (Long_Long_Integer (V)));
               begin
                  Ada.Text_IO.Create
                    (File, Ada.Text_IO.Out_File,
                     T.To_String (Item.Trace_File_Path), Form => "shared=no");
                  Ada.Text_IO.Put (File,
                     "{""model"":""" & JSON_Escape
                       (T.To_String (Item.Model_Path))
                     & """,""reason"":"""
                     & Model_Runner.Agent.Stop_Reason'Image
                         (Loop_Out.Reason)
                     & """,""steps"":" & N (Loop_Out.Steps)
                     & ",""calls"":" & N (Loop_Out.Calls)
                     & ",""retries"":" & N (Loop_Out.Retries)
                     & ",""generated_tokens"":"
                     & N (Loop_Out.Generated_Tokens)
                     & ",""prompt_tokens"":" & N (Loop_Out.Prompt_Tokens)
                     & ",""prompt_read_tokens"":" & N (Loop_Out.Read_Tokens)
                     & ",""prompt_reused_tokens"":" & N (Loop_Out.Reused_Tokens)
                     & ",""prompt_milliseconds"":"
                     & N (Natural (Loop_Out.Prompt_Ns / 1_000_000))
                     & ",""prompt_first_cache_event"":"""
                     & Model_Runner.Generation.Prefix_Cache_Event'Image
                         (Loop_Out.First_Cache_Event) & """"
                     & ",""prompt_last_cache_event"":"""
                     & Model_Runner.Generation.Prefix_Cache_Event'Image
                         (Loop_Out.Last_Cache_Event) & """"
                     & ",""compactions"":" & N (Loop_Out.Compactions)
                     & (if US.Length (Agent_Settings) = 0 then ""
                        else ",""settings"":""" & JSON_Escape (US.To_String (Agent_Settings)) & """")
                     & ",""elapsed_ms"":" & Elapsed_Ms (Watcher)
                     & ",""events"":[" & US.To_String (Watcher.Events)
                     & "]}");
                  Ada.Text_IO.Close (File);
               exception
                  --  The run's answer stands; the trace asked for and not
                  --  written is said, not passed over.
                  when others =>
                     if Ada.Text_IO.Is_Open (File) then
                        Ada.Text_IO.Close (File);
                     end if;
                     declare
                        Unwritten : E.Error_Info := E.Make (E.IO_Write_Failed);
                     begin
                        E.Add_Text (Unwritten, "path", T.To_String (Item.Trace_File_Path),
                                    E.Param_Path);
                        Pres.Report (Screen, Unwritten);
                     end;
               end;
            end if;
         end Drive;
      begin
         Rules_Copy := Item;

         --  The sessions run at once, said where fewer than asked.
         if Item.Max_Parallel > Sub_Count then
            Pres.Put_Note
              (Screen, "cli.run.capped",
               [Loc.Named ("name", "--max-parallel"),
                Loc.Named ("value", T.Image (Long_Long_Integer (Item.Max_Parallel))),
                Loc.Named ("count", T.Image (Long_Long_Integer (Sub_Count)))]);
         end if;

         if not Model_Runner.Templates.Reads_Tools
                  (L.Template (Prepared).all)
         then
            Fail (E.Make (E.Tools_Not_In_Template));
            return;
         end if;

         --  A tool command with nothing to describe is a program the
         --  model was never told about; the definitions come from
         --  --tools or --tools-file.
         if Using_Command and then not Tools_Ready then
            declare
               Reason : E.Error_Info := E.Make (E.CLI_Option_Combination);
            begin
               E.Add_Text
                 (Reason, "option", "--tool-command",
                  E.Param_Identifier);
               E.Add_Text
                 (Reason, "other", "--tools or --tools-file",
                  E.Param_Identifier);
               Fail (Reason);
            end;
            return;
         end if;

         --  The prompt: the first one given, resolved as the run path
         --  resolves it.
         case Item.Prompt_Kind is
            when Opt.Prompt_Inline =>
               Prompt := new String'(Item.Prompts (1).all);

            when Opt.Prompt_Parts =>
               Prompt := new String'
                 (Conv.Text_Of_Parts (Item.Prompt_Parts_Text.all));

            when Opt.Prompt_File =>
               Read_File
                 (T.To_String (Item.Prompt_Path),
                  Model_Runner.Limits.Default_Session_Limits
                    .Max_Prompt_Bytes,
                  Prompt, Condition);
               if E.Is_Error (Condition) then
                  Fail (Condition);
                  return;
               end if;

            when others =>
               Read_Standard_Input
                 (Pres.Message_Value (Screen, "cli.label.standard_input"),
                  Model_Runner.Limits.Default_Session_Limits
                    .Max_Prompt_Bytes,
                  Prompt, Condition);
               if E.Is_Error (Condition) then
                  Fail (Condition);
                  return;
               end if;
         end case;

         --  A prompt of parts may be all picture and no words; the
         --  parts are its content, and their list is checked where
         --  it is appended.
         if Prompt = null
           or else (Prompt.all'Length = 0
                    and then Item.Prompt_Kind /= Opt.Prompt_Parts)
         then
            Fail (E.Make (E.CLI_No_Prompt_Available));
            return;
         end if;
         if not Model_Runner.UTF8.Is_Valid (Prompt.all) then
            Fail (E.Make (E.IO_Invalid_UTF8));
            return;
         end if;

         Conv.Open (Messages, Status => Condition);
         if E.Is_Error (Condition) then
            Fail (Condition);
            return;
         end if;

         --  Resume from a checkpoint that holds a conversation, else
         --  start fresh with the system message; either way the prompt
         --  is the next user turn -- the task on a fresh run, a
         --  follow-up on a resumed one.
         declare
            Ckpt     : constant String :=
              T.To_String (Item.Checkpoint_File_Path);
            Resuming : constant Boolean :=
              Ckpt /= "" and then Ada.Directories.Exists (Ckpt);
            Loaded   : Boolean := False;
         begin
            if Resuming then
               Model_Runner.CLI.Checkpoint.Load
                 (Ckpt, Messages, Loaded, Condition);
               if E.Is_Error (Condition) then
                  Conv.Close (Messages);
                  Fail (Condition);
                  return;
               end if;
            end if;
            --  The system text as given, or the file named for it, which
            --  the agent's run read nothing of.
            if not Loaded and then Item.Has_System then
               declare
                  System_Text : Opt.Text_Access := null;
               begin
                  if Item.System_Text /= null then
                     System_Text := new String'(Item.System_Text.all);
                  else
                     Read_File
                       (T.To_String (Item.System_Path),
                        Model_Runner.Limits.Default_Session_Limits
                          .Max_Prompt_Bytes,
                        System_Text, Condition);
                  end if;
                  if E.Is_Ok (Condition) then
                     Conv.Set_System (Messages, System_Text.all, Condition);
                  end if;
                  Free_Text (System_Text);
                  if E.Is_Error (Condition) then
                     Conv.Close (Messages);
                     Fail (Condition);
                     return;
                  end if;
               end;
            end if;
            if Item.Prompt_Kind = Opt.Prompt_Parts then
               Conv.Append_Parts
                 (Messages, Conv.User_Role,
                  Item.Prompt_Parts_Text.all, Condition);
            else
               Conv.Append
                 (Messages, Conv.User_Role, Prompt.all, Condition);
            end if;
            if E.Is_Ok (Condition) then
               Gather_Pictures (Messages, Team, Condition);
            end if;
            if E.Is_Error (Condition) then
               Conv.Close (Messages);
               Fail (Condition);
               return;
            end if;
         end;

         Request.Sampling := Opt.Sampling_For (Item, Prepared);
         --  An agent's reply holds its reasoning and its call: a reasoning
         --  model spent the plain run's 256 tokens reasoning and was cut off
         --  inside the call it was writing. As every turn of a conversation
         --  is given room; see Options.Reply_Tokens.
         Request.Max_Tokens :=
           Model_Runner.CLI.Options.Reply_Tokens (Item, L.Capacity (Session));
         Request.Seed := Item.Seed;
         Request.Has_Seed := Item.Has_Seed;
         Request.Batch_Size := Item.Batch_Size;

         --  The policy a harness resolved for this agent, fitted here, where
         --  the model and what the command line said are known: what it
         --  named stands over the policy, and the reply keeps to its room.
         if not T.Is_Empty (Item.Policy_File) then
            declare
               package Ip renames Model_Runner.Framework.Inference_Policy;
               Text   : Opt.Text_Access := null;
               Asked  : Ip.Request;
               Fitted : Ip.Effective;
            begin
               Read_File (T.To_String (Item.Policy_File), 65_536, Text, Condition);
               if E.Is_Ok (Condition) then
                  declare
                     Said : constant String := Ip.Read_Request (Text.all, Asked);
                  begin
                     if Said /= "" then
                        Condition := E.Make (E.CLI_Invalid_Option_Value);
                        E.Add_Text (Condition, "option", "--policy-file", E.Param_Identifier);
                        E.Add_Text (Condition, "value", Said);
                     end if;
                  end;
               end if;
               Free_Text (Text);
               if E.Is_Ok (Condition) then
                  Ip.Fit
                    (Asked,
                     (Base         => Request.Sampling,
                      Given        => Item.Sampling_Given,
                      Thinking     => Item.Thinking,
                      Effort       => Item.Effort,
                      Output_Room  => Positive'Max (1, Request.Max_Tokens),
                      Output_Given => Item.Max_Tokens_Set,
                      others       => <>),
                     Model_Runner.Templates.Controls_Of (L.Template (Prepared).all), Fitted, Condition);
               end if;
               if E.Is_Error (Condition) then
                  Conv.Close (Messages);
                  Fail (Condition);
                  return;
               end if;
               Request.Sampling := Fitted.Sampling;
               Request.Max_Tokens := Fitted.Output_Limit;
               Agent_Thinking := Fitted.Thinking;
               Agent_Effort := Fitted.Effort;
               Agent_Settings := US.To_Unbounded_String (Ip.Line_Of (Fitted));
            end;
         end if;

         --  A JSON schema, if one was named, becomes the shape the
         --  final answer must take: --json-schema means the whole
         --  output on a plain run, and the answer of an agent run.
         if Item.Schema_Text /= null then
            Answer := new String'(Item.Schema_Text.all);
         elsif not T.Is_Empty (Item.Schema_Path) then
            Read_File
              (T.To_String (Item.Schema_Path),
               Model_Runner.Schema.Max_Schema_Bytes, Answer, Condition);
            if E.Is_Error (Condition) then
               Conv.Close (Messages);
               Fail (Condition);
               return;
            end if;
         end if;

         --  A system prompt for the sub-agents a delegate spawns, read
         --  from a file where one was named; the built-in one stands
         --  otherwise. Set on the runner before the loop, so every
         --  sub-agent it opens is opened with it.
         if not T.Is_Empty (Item.Delegate_System_Path) then
            Read_File
              (T.To_String (Item.Delegate_System_Path),
               Model_Runner.Limits.Default_Session_Limits
                 .Max_Prompt_Bytes,
               Delegate_Runner.System_Text, Condition);
            if E.Is_Error (Condition) then
               Conv.Close (Messages);
               Fail (Condition);
               return;
            end if;
         end if;

         --  The caller's tools run by the named program, or the
         --  built-in ones. Either way the loop is the same; only what
         --  it offers and what runs a call differ.
         if Using_Command then
            Drive (Offered, Cmd_Runner);
         else
            Model_Runner.Tools.Read
              (Agent_Tools,
               Model_Runner.Tools.Builtin.All_Definitions_Text,
               Condition);
            if E.Is_Error (Condition) then
               Conv.Close (Messages);
               Fail (Condition);
               return;
            end if;

            --  Offered only what can run: a denied tool is not
            --  advertised, and an agent the harness started is given
            --  its file tools and, where it may, the network -- not a
            --  program, a memory or a calculator it never needs.
            declare
               Harnessed : constant Boolean :=
                 Ada.Environment_Variables.Exists
                   (Model_Runner.Framework.Permissions.Agent_Root_Variable);
               Named_Grants : constant String :=
                 Model_Runner.Framework.Permissions.Agent_Permissions_Variable;
               Granted   : constant String :=
                 (if Ada.Environment_Variables.Exists (Named_Grants)
                  then Ada.Environment_Variables.Value (Named_Grants)
                  else "");
               Kept      : Ada.Strings.Unbounded.Unbounded_String;
               Dropped   : Boolean := False;

               function Offered_Here (Named : String) return Boolean is
               begin
                  for I in 1 .. Item.Deny_Tool_Count loop
                     if Named = T.To_String (Item.Deny_Tools (I)) then
                        return False;
                     end if;
                  end loop;
                  --  Under a harness: the file tools, and the network's
                  --  where the harness grants it -- by what each needs.
                  return not Harnessed
                    or else (Model_Runner.Tools.Registry.Known (Named)
                             and then Model_Runner.Tools.Registry.Needs (Named)
                                      in Model_Runner.Tools.Registry.Read_Files
                                       | Model_Runner.Tools.Registry.Write_Files)
                    or else (Model_Runner.Tools.Registry.Known (Named)
                             and then Model_Runner.Tools.Registry."="
                                        (Model_Runner.Tools.Registry.Needs (Named),
                                         Model_Runner.Tools.Registry.Network)
                             and then Ada.Strings.Fixed.Index (Granted, "use_network") > 0);
               end Offered_Here;
            begin
               for Index in 1 .. Model_Runner.Tools.Count (Agent_Tools) loop
                  if Offered_Here (Model_Runner.Tools.Tool_Name (Agent_Tools, Index)) then
                     Ada.Strings.Unbounded.Append
                       (Kept, (if Ada.Strings.Unbounded.Length (Kept) = 0 then "" else ", ")
                              & Model_Runner.Tools.Definition (Agent_Tools, Index));
                  else
                     Dropped := True;
                  end if;
               end loop;
               if Dropped then
                  Model_Runner.Tools.Close (Agent_Tools);
                  Model_Runner.Tools.Read
                    (Agent_Tools, "[" & Ada.Strings.Unbounded.To_String (Kept) & "]", Condition);
                  if E.Is_Error (Condition) then
                     Conv.Close (Messages);
                     Fail (Condition);
                     return;
                  end if;
               end if;
            end;

            --  Open the embedding session -- on the dedicated model
            --  when one was loaded, else on the model being run -- and
            --  give it to retrieve, so it ranks a folder's passages by
            --  meaning. If it will not open, retrieve stays lexical --
            --  the run goes on either way. A small context is enough:
            --  one short text at a time.
            if Embed_Model_Ready then
               L.Open
                 (Embed_Session, Embed_Model, 512,
                  Session_Bounds => Session_Bounds (Item),
                  Workers => Team, Cache => Item.Cache,
                  Values => Item.Values,
                  Status => Condition);
            else
               L.Open
                 (Embed_Session, Prepared, 512,
                  Session_Bounds => Session_Bounds (Item),
                  Workers => Team, Cache => Item.Cache,
                  Values => Item.Values,
                  Status => Condition);
            end if;
            if E.Is_Ok (Condition) then
               Embed_Open := True;
               Built_Runner.Use_Embedder (Embedder'Unchecked_Access);
            end if;

            --  Open the sub-agent sessions and give the delegate tool a
            --  delegator. Open as many as will -- a second session most
            --  often fails for want of memory -- and stop at the first
            --  that does not; the ones that opened are leasable. With
            --  none, delegate declines and the run goes on with the
            --  other tools; with one, delegation runs one subtask at a
            --  time; with more, subtasks overlap.
            for I in 1 .. Sub_Count loop
               L.Open
                 (Delegate_Runner.Sessions (I), Prepared, Sub_Context,
                  Session_Bounds => Session_Bounds (Item),
                  Workers => Sub_Workers, Cache => Item.Cache,
                  Values => Item.Values,
                  Status => Condition);
               exit when E.Is_Error (Condition);
               Sub_Ready := Sub_Ready + 1;
            end loop;
            Delegate_Runner.Leases.Open (Sub_Ready);
            Delegate_Runner.Ready := Sub_Ready;
            Delegate_Runner.Draft := (if Draft_Ready then Draft_Model'Unchecked_Access else null);
            Delegate_Runner.Bounds := Session_Bounds (Item);
            Delegate_Runner.Max_Depth := Item.Delegate_Depth;
            Delegate_Runner.Thinking := Agent_Thinking;
            Delegate_Runner.Effort := Agent_Effort;
            Delegate_Runner.Watcher := Watcher'Unchecked_Access;
            if Sub_Ready >= 1 and then Item.Delegate_Depth >= 1 then
               Built_Runner.Use_Delegator
                 (Delegate_Runner'Unchecked_Access);
            end if;

            --  The run has a console, so ask_user can put a question to
            --  the user; an end of input is answered as no answer.
            Built_Runner.Use_Inquirer (Asker'Unchecked_Access);

            --  The tree its file tools are held to: the project the harness
            --  named, else where the run is. With none, a link inside it was
            --  replaced by a file of its own, and what it named kept the old.
            Built_Runner.Set_Base
              (if Ada.Environment_Variables.Exists (Model_Runner.Framework.Permissions.Agent_Root_Variable)
               then Ada.Environment_Variables.Value (Model_Runner.Framework.Permissions.Agent_Root_Variable)
               else Ada.Directories.Current_Directory);

            --  Back memory with a file when one was named, so what the
            --  run writes with memory_put is there for a later run.
            if not T.Is_Empty (Item.Memory_File_Path) then
               declare
                  Opened : E.Error_Info;
               begin
                  Built_Runner.Use_Memory_File
                    (T.To_String (Item.Memory_File_Path), Opened);
                  --  Notes asked to be kept that cannot be found again end
                  --  the run, said, rather than go on as an empty memory.
                  if E.Is_Error (Opened) then
                     Fail (Opened);
                     return;
                  end if;
               end;
            end if;

            --  And of those, only what the runner as wired can carry
            --  out: delegate where a sub-agent session opened, ask_user
            --  where there is someone to ask.
            declare
               Can     : Model_Runner.Tools.Definitions;
               Kept    : Ada.Strings.Unbounded.Unbounded_String;
               Dropped : Boolean := False;

               function Runs (Named : String) return Boolean is
               begin
                  for Index in 1 .. Model_Runner.Tools.Count (Can) loop
                     if Model_Runner.Tools.Tool_Name (Can, Index) = Named then
                        return True;
                     end if;
                  end loop;
                  return False;
               end Runs;
            begin
               Model_Runner.Tools.Read (Can, Built_Runner.Offered_Text, Condition);
               if E.Is_Ok (Condition) then
                  for Index in 1 .. Model_Runner.Tools.Count (Agent_Tools) loop
                     if Runs (Model_Runner.Tools.Tool_Name (Agent_Tools, Index)) then
                        Ada.Strings.Unbounded.Append
                          (Kept, (if Ada.Strings.Unbounded.Length (Kept) = 0 then "" else ", ")
                                 & Model_Runner.Tools.Definition (Agent_Tools, Index));
                     else
                        Dropped := True;
                     end if;
                  end loop;
                  Model_Runner.Tools.Close (Can);
                  --  The kept definitions are the ones just read, so they
                  --  read again; were they not, the whole set stands.
                  if Dropped then
                     declare
                        Fewer : Model_Runner.Tools.Definitions;
                     begin
                        Model_Runner.Tools.Read
                          (Fewer, "[" & Ada.Strings.Unbounded.To_String (Kept) & "]", Condition);
                        if E.Is_Ok (Condition) then
                           Model_Runner.Tools.Close (Agent_Tools);
                           Model_Runner.Tools.Read
                             (Agent_Tools, "[" & Ada.Strings.Unbounded.To_String (Kept) & "]", Condition);
                        end if;
                        Model_Runner.Tools.Close (Fewer);
                     end;
                  end if;
               end if;
            end;

            Drive (Agent_Tools, Built_Runner);

            if Embed_Open then
               L.Close (Embed_Session);
            end if;
            for I in 1 .. Sub_Ready loop
               L.Close (Delegate_Runner.Draft_Sessions (I));
               L.Close (Delegate_Runner.Sessions (I));
            end loop;
         end if;

         --  Checkpoint the conversation so a later run can take it up.
         if not T.Is_Empty (Item.Checkpoint_File_Path) then
            declare
               Saved : E.Error_Info;
            begin
               Model_Runner.CLI.Checkpoint.Save
                 (T.To_String (Item.Checkpoint_File_Path), Messages, Saved);
               if E.Is_Error (Saved) then
                  Pres.Report (Screen, Saved);
               end if;
            end;
         end if;

         Free_Text (Answer);
         Conv.Close (Messages);
      end;

      Cleanup;
      return;
   end if;

   --  One sequence per prompt, from the one loaded model. Between
   --  them the session goes back to nothing: each prompt is its own
   --  conversation, and a second prompt continuing the first would be
   --  a different program.
   for Which in 1 .. Natural'Max (1, Item.Prompt_Count) loop

      if Which > 1 then
         L.Reset (Session);

         --  Which prompt this is, on standard error, so that a reader of
         --  the generated text can tell where one answer ends. Nothing
         --  goes to standard output but what the model produced.
         Pres.Put_Note
           (Screen, "cli.note.next_prompt",
            [Loc.Named ("index", T.Image (Long_Long_Integer (Which))),
             Loc.Named
               ("total",
                T.Image (Long_Long_Integer (Item.Prompt_Count)))]);
      end if;

      --  Resolve the prompt.
      case Item.Prompt_Kind is
         when Opt.Prompt_Inline =>
            Prompt := new String'(Item.Prompts (Which).all);

         when Opt.Prompt_Parts =>
            Prompt := new String'
              (Conv.Text_Of_Parts (Item.Prompt_Parts_Text.all));

         when Opt.Prompt_File =>
            Read_File
              (T.To_String (Item.Prompt_Path),
               Model_Runner.Limits.Default_Session_Limits.Max_Prompt_Bytes,
               Prompt, Condition);
            if E.Is_Error (Condition) then
               Fail (Condition);
               return;
            end if;

         when others =>
            Read_Standard_Input
              (Pres.Message_Value (Screen, "cli.label.standard_input"),
               Model_Runner.Limits.Default_Session_Limits.Max_Prompt_Bytes,
               Prompt, Condition);
            if E.Is_Error (Condition) then
               Fail (Condition);
               return;
            end if;
      end case;

      --  A prompt of parts may be all picture and no words; the parts
      --  are its content, and their list is checked where it is
      --  appended.
      if Prompt = null
        or else (Prompt.all'Length = 0
                 and then Item.Prompt_Kind /= Opt.Prompt_Parts)
      then
         Fail (E.Make (E.CLI_No_Prompt_Available));
         return;
      end if;

      if not Model_Runner.UTF8.Is_Valid (Prompt.all) then
         Fail (E.Make (E.IO_Invalid_UTF8));
         return;
      end if;

      --  Build the text that will actually be tokenized. Raw mode sends the
      --  prompt unchanged; conversation mode renders it through the model's
      --  own template and fails rather than guessing when that is unusable.
      declare
         Rendered : Opt.Text_Access := null;
         --  See Templates.Opening; nought where no template was used.
         Hold_Back : Natural := 0;

         procedure Release_Rendered is
         begin
            Free_Text (Rendered);
         end Release_Rendered;
      begin
         if Item.Raw then
            Rendered := new String'(Prompt.all);
         else
            if not L.Template_Ready (Prepared) then
               Fail (L.Template_Condition (Prepared));
               return;
            end if;

            declare
               Messages_Room : Model_Runner.Conversation.Rooms.Holder;
               Messages      : Conv.History renames Messages_Room.Data.all;
               --  The render buffer is bounded by the session limit and is
               --  allocated rather than declared: the limit is large enough
               --  that a stack object of that size would not fit.
               Buffer   : Opt.Text_Access :=
                 new String
                   (1 .. Model_Runner.Limits.Default_Session_Limits
                           .Max_Rendered_Bytes);
               Last     : Natural;
               Words    : constant access constant Vocab.Vocabulary :=
                 L.Vocabulary (Prepared);

               --  A message's content as the template is to see it: a control
               --  marker someone wrote in it is text, not a turn, and a
               --  picture's token is no picture.
               function Content_Text (Text : String) return String
               is (Vocab.Defused
                     (Words.all, Text, Model_Runner.CLI.Pictures.Picture_Tokens (Seer)));
            begin
               Conv.Open (Messages, Status => Condition);
               if E.Is_Error (Condition) then
                  Fail (Condition);
                  return;
               end if;

               if Item.Has_System then
                  declare
                     System_Text : Opt.Text_Access := null;
                  begin
                     null;
                     if Item.System_Text /= null then
                        System_Text := new String'(Item.System_Text.all);
                     else
                        Read_File
                          (T.To_String (Item.System_Path),
                           Model_Runner.Limits.Default_Session_Limits
                             .Max_Prompt_Bytes,
                           System_Text, Condition);
                        if E.Is_Error (Condition) then
                           Conv.Close (Messages);
                           Fail (Condition);
                           return;
                        end if;
                     end if;

                     Conv.Append
                       (Messages, Conv.System_Role, System_Text.all, Condition);
                     Free_Text (System_Text);
                     if E.Is_Error (Condition) then
                        Free_Text (Buffer);
                        Conv.Close (Messages);
                        Fail (Condition);
                        return;
                     end if;
                  end;
               end if;

               if Item.Developer_Text /= null then
                  Conv.Append
                    (Messages, Conv.Developer_Role,
                     Item.Developer_Text.all, Condition);
                  if E.Is_Error (Condition) then
                     Free_Text (Buffer);
                     Conv.Close (Messages);
                     Fail (Condition);
                     return;
                  end if;
               end if;

               if Item.Prompt_Kind = Opt.Prompt_Parts then
                  Conv.Append_Parts
                    (Messages, Conv.User_Role,
                     Item.Prompt_Parts_Text.all, Condition);
               else
                  Conv.Append
                    (Messages, Conv.User_Role, Prompt.all, Condition);
               end if;
               if E.Is_Error (Condition) then
                  Free_Text (Buffer);
                  Conv.Close (Messages);
                  Fail (Condition);
                  return;
               end if;

               --  And the turns that follow it, in the order they
               --  were given: this is how one run closes the loop
               --  another opened. A reply is taken apart into what
               --  the model said and what it asked for, so a caller
               --  hands back the reply it was printed and this reads
               --  the calls out of it -- rather than the caller
               --  taking the reply apart and this trusting the
               --  pieces.
               for Turn in 1 .. Item.Turn_Count loop
                  declare
                     Spoken  : Opt.Text_Access := null;
                     Reading : E.Error_Info;
                  begin
                     if Item.Turn_Texts (Turn) /= null then
                        Spoken :=
                          new String'(Item.Turn_Texts (Turn).all);
                     else
                        Read_File
                          (T.To_String (Item.Turn_Paths (Turn)),
                           Model_Runner.Limits.Default_Session_Limits
                             .Max_Prompt_Bytes,
                           Spoken, Condition);
                     end if;

                     if E.Is_Ok (Condition) then
                        if Opt."=" (Item.Turn_Kinds (Turn),
                                    Opt.Turn_Tool)
                        then
                           Conv.Append
                             (Messages, Conv.Tool_Role, Spoken.all,
                              Condition);
                        elsif Opt."=" (Item.Turn_Kinds (Turn),
                                       Opt.Turn_Tool_Parts)
                        then
                           Conv.Append_Parts
                             (Messages, Conv.Tool_Role, Spoken.all,
                              Condition);
                        elsif Opt."=" (Item.Turn_Kinds (Turn),
                                       Opt.Turn_Assistant_Parts)
                        then
                           Conv.Append_Parts
                             (Messages, Conv.Assistant_Role, Spoken.all,
                              Condition);
                        elsif Tools_Ready then
                           --  Read in the shape the model's own format writes
                           --  calls, against the tools it was offered, as the
                           --  agent reads them.
                           Conv.Append_Reply
                             (Messages, Spoken.all, Condition, Reading,
                              Syntax  => Model_Runner.Templates.Syntax_Of
                                           (L.Template_Format (Prepared)),
                              Offered => Offered'Unchecked_Access);
                           if E.Is_Error (Reading) then
                              Pres.Report (Screen, Reading);
                           end if;
                        else
                           Conv.Append
                             (Messages, Conv.Assistant_Role, Spoken.all,
                              Condition);
                        end if;
                     end if;

                     Free_Text (Spoken);

                     if E.Is_Error (Condition) then
                        Free_Text (Buffer);
                        Conv.Close (Messages);
                        Fail (Condition);
                        return;
                     end if;
                  end;
               end loop;

               Gather_Pictures (Messages, Team, Condition);
               if E.Is_Error (Condition) then
                  Free_Text (Buffer);
                  Conv.Close (Messages);
                  Fail (Condition);
                  return;
               end if;

               Model_Runner.Templates.Render
                 (L.Template (Prepared).all, Messages,
                  Vocab.Token_Text (Words.all, Vocab.Beginning_Token (Words.all)),
                  Vocab.Token_Text (Words.all, Vocab.End_Token (Words.all)),
                  True, Buffer.all, Last, Condition,
                  Thinking => Item.Thinking,
                  Tools =>
                    (if Tools_Ready
                     then Offered'Unchecked_Access else null),
                  Image_Marker =>
                    Model_Runner.CLI.Pictures.Picture_Marker (Seer),
                  Video_Marker =>
                    Model_Runner.CLI.Pictures.Video_Marker (Seer),
                  Literal => Content_Text'Access,
                  Effort => Item.Effort);

               if E.Is_Error (Condition) then
                  Conv.Close (Messages);
                  Free_Text (Buffer);
                  Fail (Condition);
                  return;
               end if;

               Rendered := new String'(Buffer.all (1 .. Last));
               Free_Text (Buffer);

               --  Where a later run on the saved session picks up.
               Hold_Back :=
                 Model_Runner.Templates.Opening
                   (L.Template (Prepared).all, Messages,
                    Vocab.Token_Text
                      (Words.all, Vocab.Beginning_Token (Words.all)),
                    Vocab.Token_Text (Words.all, Vocab.End_Token (Words.all)),
                    Rendered.all,
                    Thinking => Item.Thinking,
                    Tools =>
                      (if Tools_Ready
                       then Offered'Unchecked_Access else null),
                    Image_Marker =>
                      Model_Runner.CLI.Pictures.Picture_Marker (Seer),
                    Video_Marker =>
                      Model_Runner.CLI.Pictures.Video_Marker (Seer),
                    Literal => Content_Text'Access,
                    Effort => Item.Effort);
               Conv.Close (Messages);

               --  Said here because here is where it happens. Generation is
               --  handed a prompt that is already rendered and never sees
               --  the conversation it came from, so the stage it declares
               --  for this could only ever be published by its caller --
               --  and was published by nobody.
               Model_Runner.Progress.Publish
                 (Reporter'Unchecked_Access,
                  Model_Runner.Progress.Generation_Progress
                    (Model_Runner.Progress.Prompt_Rendered,
                     Interfaces.Unsigned_64 (Last)));
            end;
         end if;

         --  Stop conditions.
         Model_Runner.Stops.Open (Stop_Set);
         for Index in 1 .. Item.Stop_Count loop
            Model_Runner.Stops.Add_String
              (Stop_Set, T.To_String (Item.Stop_Strings (Index)), Condition);
            if E.Is_Error (Condition) then
               Release_Rendered;
               Fail (Condition);
               return;
            end if;
         end loop;

         for Index in 1 .. Item.Stop_Token_Count loop
            --  A token the vocabulary has not got is a stop never met: said,
            --  not run to the limit.
            if Item.Stop_Tokens (Index)
               >= Long_Long_Integer (Vocab.Size (L.Vocabulary (Prepared).all))
            then
               Condition := E.Make (E.CLI_Option_Out_Of_Range);
               E.Add_Text (Condition, "option", "--stop-token", E.Param_Identifier);
               E.Add_Text (Condition, "value", Long_Long_Integer'Image (Item.Stop_Tokens (Index)));
               E.Add_Integer (Condition, "minimum", 0);
               E.Add_Integer
                 (Condition, "maximum",
                  Long_Long_Integer (Vocab.Size (L.Vocabulary (Prepared).all)) - 1);
               Release_Rendered;
               Fail (Condition);
               return;
            end if;
            Model_Runner.Stops.Add_Token
              (Stop_Set, Vocab.Token_Id (Item.Stop_Tokens (Index)), Condition);
            if E.Is_Error (Condition) then
               Release_Rendered;
               Fail (Condition);
               return;
            end if;
         end loop;

         --  The file the reports go to, made once a run: every prompt's
         --  tokens one after another in it.
         if not T.Is_Empty (Item.Logprobs_Path)
           and then not Ada.Text_IO.Is_Open (Told_File.File)
         then
            declare
               Made : Boolean;
            begin
               Pres.Open (Told_File, T.To_String (Item.Logprobs_Path),
                          Made);
               if not Made then
                  Condition := E.Make (E.IO_Open_Failed);
                  E.Add_Text
                    (Condition, "path", T.To_String (Item.Logprobs_Path),
                     E.Param_Path);
                  Release_Rendered;
                  Fail (Condition);
                  return;
               end if;
            end;
         end if;

         --  A rendered conversation already carries the beginning token, so
         --  the tokenizer must not add a second one.
         declare
            Request : Gen.Request;
            Watch : aliased Model_Runner.Output.Repetition.Watch (null);
         begin
            --  --max-tokens, or the default, which the context's end may
            --  cut shorter: a reply no length was named for runs on until
            --  the context is full rather than being refused before it
            --  starts.
            Request.Max_Tokens := Opt.Run_Reply_Tokens (Item);
            Request.Fill_Context := not Item.Max_Tokens_Set;
            for Index in 1 .. Item.Bias_Count loop
               Request.Bias_Tokens (Index) :=
                 Model_Runner.Tokenizer.Token_Id
                   (Item.Bias_Tokens (Index));
               Request.Bias_Amounts (Index) := Item.Bias_Amounts (Index);
            end loop;

            Request.Bias_Count := Item.Bias_Count;
            --  A file of reports asked for without a count gets twenty
            --  a token: what a draft is taught from wants more than a
            --  reader does.
            Request.Logprobs :=
              (if Item.Logprobs = 0
                 and then not T.Is_Empty (Item.Logprobs_Path)
               then 20 else Item.Logprobs);
            Request.Context_Shift := Item.Context_Shift;
            Request.Context_Keep := Item.Context_Keep;
            --  Without a draft model or a lookup, a model that carries
            --  a next-token block drafts from that, asked or not, where
            --  a draft is cheap enough of a token to pay; else, where
            --  nothing drafts, a large model drafts out of its context.
            --  --draft-tokens 0 turns drafting off; generation leaves
            --  it unused under any sampling but greedy and under a
            --  grammar. The figures behind each rule are in
            --  Model_Runner.Draft_Policy.
            --  How it drafts, decided as Draft_Policy decides it for
            --  anything measuring this run.
            Model_Runner.CLI.Run_Settings.Set_Drafting
              (Item, Prepared, Session, Request, Draft_Ready => Draft_Ready,
               Auto_Drafted => Auto_Drafted,
               Feature_Draft => Draft_Ready and then L."=" (L.Config (Draft_Model).Kind, L.DFlash));
            Request.Sampling := Opt.Sampling_For (Item, Prepared);
            Request.Seed := Item.Seed;
            Request.Has_Seed := Item.Has_Seed;
            --  A backend that does not batch is asked for one token at
            --  a time rather than refused. The capability decides the
            --  request instead of failing it, which is what a capability
            --  is for; --batch-size is a performance control and this is
            --  the performance the chosen backend has.
            Request.Batch_Size :=
              (if L.Capability (Prepared).Supports_Batched
               then Item.Batch_Size
               else 1);

            if not L.Capability (Prepared).Supports_Batched
              and then Item.Batch_Size /= 1
              and then Item.Level = Opt.Verbose
            then
               Pres.Warn
                 (Screen, "warning.backend_no_batching",
                  [Loc.Named
                     ("value",
                      Model_Runner.Backend.Backend_Name
                        (L.Capability (Prepared).Kind))]);
            end if;
            --  What was generated is kept only where something here
            --  reads it back: the calls a reply asks for are read out
            --  of the reply, and a run that offered no tools has
            --  nothing to read.
            Request.Retain_Text := Tools_Ready or else Item.Output_Json;

            --  Who puts the beginning token in front.
            --
            --  With --raw there is no template, so nothing else can: the
            --  request asks for one and the vocabulary decides whether it
            --  wants one, which Generation checks.
            --
            --  With a template the template does it. It is handed the
            --  beginning token's own text and writes it where the model
            --  expects it, which for some models is not the front -- and
            --  the tokenizer turns that spelling back into the one token
            --  it stands for. Asking here as well would put two in front
            --  of a model that wants one, and a marker that model did not
            --  ask for moves a logit by nearly two.
            --
            --  What follows from that: a model whose template writes no
            --  beginning token gets none, whatever its add_bos_token
            --  says. That is the template's answer and this defers to it,
            --  because the template is the part that knows where in the
            --  rendered text the token belongs.
            Request.Add_Beginning := Item.Raw;

            --  Keep what the restored cache and the prompt agree on. The
            --  session already holds a conversation; this is what makes
            --  restoring it worth anything, and where they diverge the
            --  engine resets and reads the prompt as it would have.
            --  And a run that writes the prefill cache asks for it too,
            --  for the turn checkpoints it takes: an Inkling file saved
            --  without them was replayed whole by the run that read it.
            Request.Reuse_Committed_Prefix :=
              Prefix_Reused or else Cache_Path /= "";
            Request.Hold_Back := Hold_Back;

            --  What the last prompt retained goes before this one
            --  begins: Generate starts from an empty result and would
            --  otherwise leave the previous run's text behind, once
            --  per prompt, for as many prompts as were given.
            Gen.Release (Outcome);
            --  Whether the reply begins in a think block its prompt
            --  opened, for --hide-reasoning to leave out from its start.
            Unthought.Start_Reply
              (Inside => Model_Runner.Agent.Thought_Open ("", Rendered.all));
            Reply_Opened_Thought := Model_Runner.Agent.Thought_Open ("", Rendered.all);
            --  At a terminal the think block is shown without its markers,
            --  in italics where answers are styled; written elsewhere, the
            --  text is the model's as it wrote it.
            Unthought.Show_Reasoning (not Item.Hide_Reasoning);
            Sink.Use_Styles (Pres.Styles_Answers (Screen));
            Tidied.Inkling_Blocks
              (Model_Runner.Tools."="
                 (Model_Runner.Templates.Reading_Syntax (L.Template_Format (Prepared)),
                  Model_Runner.Tools.Inkling_Call));
            Tidied.Answer_Only (Item.Hide_Reasoning);
            Discarded_Tokens := 0;
            Discarded_Time := 0;
            if Item.Loop_Retry then
               Watch.Keep_To ((Watching => True, Limit => 4, Free_Length => 512));
               Watch.Start_Reply (Reply_Opened_Thought);
            end if;
            for Attempt in 1 .. 2 loop
               Gen.Generate
                 (Source   => Prepared,
                  Session  => Session,
                  Prompt   => Rendered.all,
                  Item     => Request,
                  Stop_Set => Stop_Set,
                  Rules    =>
                    (if Rules_Ready then Rules'Unchecked_Access else null),
                  Sink     =>
                    (if Model_Runner.Templates.Reading_Syntax (L.Template_Format (Prepared))
                         in Model_Runner.Tools.Harmony_Call | Model_Runner.Tools.Inkling_Call
                       and then not Item.Output_Json
                     then Tidied'Unchecked_Access
                     --  For a program: nothing as it comes, the object after.
                     elsif Item.Loop_Retry and then Attempt = 1 then Watch'Unchecked_Access
                     elsif Item.Output_Json then null
                     elsif Item.Hide_Reasoning or else Model_Runner.Platform.Is_Terminal (1)
                     then Unthought'Unchecked_Access
                     else Sink'Unchecked_Access),
                  Observer => Reporter'Unchecked_Access,
                  Time     => Clock'Unchecked_Access,
                  Seeds    => Seeds'Unchecked_Access,
                  Cancel   => Cancel'Unchecked_Access,
                  Draft    =>
                    (if Draft_Ready then Draft_Model'Unchecked_Access
                     else null),
                  Draft_Session =>
                    (if Draft_Ready then Draft_Session'Unchecked_Access
                     else null),
                  Reporter =>
                    (if not T.Is_Empty (Item.Logprobs_Path)
                     then Told_File'Unchecked_Access
                     elsif Item.Logprobs > 0
                     then Told'Unchecked_Access
                     else null),
                  Pictures => Pictures,
                  Outcome  => Outcome);

               exit when not Item.Loop_Retry or else Attempt = 2 or else not Watch.Looped
                 or else Outcome.Reason /= Gen.Output_Closed or else Outcome.Generated_Tokens = 0;

               --  The internal watcher closed on the last allowed token.
               --  The JSON output is still open and no retry is possible.
               if Outcome.Generated_Tokens >= Request.Max_Tokens then
                  Outcome.Reason := Gen.Maximum_Tokens;
                  exit;
               end if;

               --  No output has escaped the JSON buffer. Discard both
               --  sessions so a partially verified draft cannot survive.
               Discarded_Tokens := Outcome.Generated_Tokens;
               Discarded_Time := Outcome.Prefill_Ns + Outcome.Decode_Ns;
               Gen.Release (Outcome);
               L.Reset (Session);
               if Draft_Ready then
                  L.Reset (Draft_Session);
               end if;
               Request.Reuse_Committed_Prefix := False;
               Request.Max_Tokens := Request.Max_Tokens - Discarded_Tokens;
               Request.Sampling.Repeat_Window := Natural'Max (128, Request.Sampling.Repeat_Window);
               Request.Sampling.DRY_Multiplier := N.Real'Max (1.0, Request.Sampling.DRY_Multiplier);
               Request.Sampling.Presence_Penalty := N.Real'Max (1.0, Request.Sampling.Presence_Penalty);
            end loop;
         end;

         Release_Rendered;
      end;

      if Outcome.Reason = Gen.Runtime_Error then
         Fail (Outcome.Error);
         return;
      end if;

      --  For a program: the reply as one JSON object, a line of its own --
      --  the model, the text and the answer in it (its reasoning left out),
      --  why it ended, and what it took.
      if Item.Output_Json then
         declare
            Said : Opt.Text_Access := new String (1 .. Outcome.Text_Length);
            Seconds_Of : constant Long_Float := 1.0E-9;

            --  The answer: the reply less its reasoning -- where the prompt
            --  opened the block, what follows its close, and nothing where
            --  the reply never closed it.
            function Answer_Text return String is
               Close : constant Natural := Ada.Strings.Fixed.Index (Said.all, "</think>");
            begin
               if not Reply_Opened_Thought then
                  return Model_Runner.Agent.Answer_Of (Said.all);
               elsif Close = 0 then
                  return "";
               else
                  return Ada.Strings.Fixed.Trim (Said.all (Close + 8 .. Said.all'Last), Ada.Strings.Both);
               end if;
            end Answer_Text;
            function Number (Value : Long_Float) return String is (T.Image (Value, 3));
         begin
            if Outcome.Text /= null then
               for Index in Said.all'Range loop
                  Said (Index) :=
                    Character'Val
                      (Outcome.Text (Model_Runner.Bytes."+" (Outcome.Text'First,
                                                             Model_Runner.Bytes.Byte_Count (Index - 1))));
               end loop;
            end if;
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Output,
               "{""model"": " & T.JSON_Quoted (T.To_String (Item.Model_Path))
               & ", ""text"": " & T.JSON_Quoted (Said.all)
               & ", ""answer"": " & T.JSON_Quoted (Answer_Text)
               & ", ""stop"": " & T.JSON_Quoted (T.To_Lower (Gen.Completion_Reason'Image (Outcome.Reason)))
               & ", ""prompt_tokens"": " & T.Image (Long_Long_Integer (Outcome.Prompt_Tokens))
               & ", ""generated_tokens"": " & T.Image (Long_Long_Integer (Outcome.Generated_Tokens))
               & ", ""prompt_seconds"": " & Number (Long_Float (Outcome.Prefill_Ns) * Seconds_Of)
               & ", ""reply_seconds"": " & Number (Long_Float (Outcome.Decode_Ns) * Seconds_Of)
               & (if not Item.Loop_Retry then "" else
                    ", ""discarded_tokens"": " & T.Image (Long_Long_Integer (Discarded_Tokens))
                    & ", ""discarded_seconds"": " & Number (Long_Float (Discarded_Time) * Seconds_Of))
               & "}");
            Ada.Text_IO.Flush (Ada.Text_IO.Standard_Output);
            Free_Text (Said);
         exception
            when others =>
               Free_Text (Said);
               raise;
         end;
      end if;

      --  A run the reader interrupted did not succeed, and said so with
      --  a zero. Cancelled is not Runtime_Error, so it fell through to
      --  Exit_Success and a script around this program was told the
      --  generation had finished normally -- while `help` promises "7
      --  cancelled" and the error table maps MR-GEN-0006 to seven.
      --
      --  Reported through the same path as any other refusal, so the
      --  status is the table's answer rather than a second one written
      --  here. Cancellation during loading already came out this way;
      --  only cancellation during generation did not.
      if Outcome.Reason = Gen.Cancelled then
         Fail (E.Make (E.Generation_Cancelled));
         return;
      end if;

      --  With the reasoning left out, a reply the limit stopped before its
      --  answer showed nothing at all; that is said rather than left as an
      --  empty answer.
      if Item.Hide_Reasoning
        and then Outcome.Reason = Gen.Maximum_Tokens
        and then (if Model_Runner.Templates.Reading_Syntax (L.Template_Format (Prepared))
                      in Model_Runner.Tools.Harmony_Call | Model_Runner.Tools.Inkling_Call
                  then Tidied.Showed_Nothing
                  else Unthought.Showed_Nothing)
      then
         Pres.Put_Note
           (Screen, "cli.run.reasoning_cut",
            [Loc.Named ("value", T.Image (Long_Long_Integer (Opt.Run_Reply_Tokens (Item))))]);
      end if;

      --  A reply that ran to the context's end: said, as a reply cut at
      --  its limit is, with what gives it more room.
      if Outcome.Reason = Gen.Context_Full then
         Pres.Put_Note (Screen, "cli.run.reply_context_full");
      end if;

      --  What the reply asked for, read out of it and shown. The
      --  reply itself has already gone to standard output; this goes
      --  to standard error with the rest of the diagnostics, so a
      --  redirected run still holds only what the model wrote -- and
      --  the caller who has to hand an answer back is told what was
      --  asked rather than left to find it in the text.
      if Tools_Ready then
         declare
            Asked   : Model_Runner.Tools.Calls;
            Reading : E.Error_Info;
         begin
            --  In the shape the model's own format writes calls, against
            --  the tools it was offered, as the agent and the chat read
            --  them: read as JSON only, a Gemma, Qwen3-Coder, MiniCPM or
            --  Functionary model's calls were never reported.
            Model_Runner.Tools.Read_Calls
              (Asked, Gen.Generated_Text (Outcome), Reading,
               Syntax  =>
                 Model_Runner.Templates.Reading_Syntax
                   (L.Template_Format (Prepared)),
               Offered => Offered'Unchecked_Access);
            if E.Is_Error (Reading) then
               Pres.Report (Screen, Reading);
            end if;

            for Index in 1 .. Model_Runner.Tools.Count (Asked) loop
               declare
                  Named : constant String :=
                    Model_Runner.Tools.Called (Asked, Index);
               begin
                  Pres.Put_Note
                    (Screen, "cli.run.tool_call",
                     [Loc.Named ("name", Named),
                      Loc.Named
                        ("arguments",
                         Model_Runner.Tools.Arguments (Asked, Index))]);

                  if not Model_Runner.Tools.Offers (Offered, Named) then
                     Pres.Put_Note
                       (Screen, "cli.run.tool_unknown",
                        [Loc.Named ("name", Named)]);
                  end if;
               end;
            end loop;
            Model_Runner.Tools.Close (Asked);
         end;
      end if;

      --  And the context out, when it was asked for. After the run
      --  rather than before it, because what is worth saving is the
      --  prompt and the reply together: the next run continues from
      --  where this one stopped.
      if Save_Path /= "" then
         declare
            --  Writing the auto cache is tolerant: the run already
            --  produced its answer, so a snapshot or write that fails
            --  costs the next run a cache, not this run its output.
            Auto : constant Boolean := Cache_Path /= "";
            Room : Model_Runner.Bytes.Byte_Array_Access;
         begin
            L.Snapshot (Session, Prepared, Room, Condition);
            if E.Is_Error (Condition) then
               if not Auto then
                  Fail (Condition);
                  return;
               end if;
            else
               Model_Runner.Platform.Ensure_Parent_Directory (Save_Path);
               Write_File (Save_Path, Room.all, Condition, Durable => not Auto);
               Model_Runner.Bytes.Free (Room);

               --  The cache kept to its bound, the file just written
               --  whatever its size.
               if Auto and then not E.Is_Error (Condition) then
                  --  What this run was asked, beside its file, so a later
                  --  one can choose it; and the file it read gone where
                  --  this one holds all of it -- its run was asked the
                  --  beginning of what this one was.
                  if Asked /= "" then
                     Model_Runner.CLI.Prefill_Slots.Record_Asked
                       (Save_Path, Asked);
                     if Load_Path /= "" and then Load_Path /= Save_Path
                       and then Model_Runner.CLI.Prefill_Slots.Covered
                                  (Load_Path, Asked)
                     then
                        Model_Runner.CLI.Prefill_Slots.Forget (Load_Path);
                     end if;
                  end if;
                  Save_Draft
                    (Model_Runner.CLI.Prefill_Slots.Draft_Path (Save_Path));
                  Model_Runner.Platform.Trim_Directory
                    (Model_Runner.Platform.Cache_Directory, "*.kv",
                     Model_Runner.Platform.Prefill_Cache_Most,
                     Keep => Save_Path);
                  --  And what a write killed part way left beside one --
                  --  not one another run is writing now, which is a
                  --  partial too: only those left a while. Each write's
                  --  own name (Partials.Beside), and the one name all
                  --  shared once.
                  Model_Runner.Platform.Trim_Directory
                    (Model_Runner.Platform.Cache_Directory, "*.kv*.partial", 0,
                     Keep => Save_Path, Settled => 600.0);
                  Model_Runner.CLI.Prefill_Slots.Drop_Orphans
                    (Model_Runner.Platform.Cache_Directory);
               end if;

               if E.Is_Error (Condition) and then not Auto then
                  Fail (Condition);
                  return;
               end if;
            end if;
         exception
            when others =>
               --  The auto cache breaks nothing: a snapshot or write
               --  that raised costs the next run a cache, not this one
               --  its answer. An explicit --save-session still faults.
               if not Auto then
                  raise;
               end if;
         end;
      end if;

      --  Statistics go to standard error, so a redirected standard output
      --  still contains only generated text.
      if Item.Show_Stats
        or else (not Item.Stats_Set and then Item.Level = Opt.Verbose)
      then
         --  With what the device did, when a device did it.
         if Model_Runner.Backend."=" (Item.Backend,
                                       Model_Runner.Backend.Backend_Device)
         then
            Pres.Put_Statistics
              (Screen, Outcome,
               Device         => Model_Runner.Backend.Device.Name,
               Resident       => Model_Runner.Backend.Device.Resident,
               Resident_Limit =>
                 Model_Runner.Backend.Device.Resident_Limit,
               Imported       => Model_Runner.Backend.Device.Imported,
               Resident_Bytes =>
                 Model_Runner.Backend.Device.Resident_Bytes,
               Given_Back     => Model_Runner.Backend.Device.Given_Back,
               Moved_Over     => Model_Runner.Backend.Device.Moved_Over,
               Cached_Bytes   =>
                 Model_Runner.Backend.Device.Cached_Bytes,
               State_Bytes    =>
                 Model_Runner.Backend.Device.State_Room_Bytes,
               Layers_Whole   =>
                 Model_Runner.Backend.Device.Layers_Whole,
               Layers_Handed  =>
                 Model_Runner.Backend.Device.Layers_Handed,
               Layers_Split   =>
                 Model_Runner.Backend.Device.Layers_Split,
               Handed_Why     => Handed_Key,
               Blocks_Moved   =>
                 Model_Runner.Backend.Device.Blocks_Moved,
               Rings_Moved    =>
                 Model_Runner.Backend.Device.Rings_Moved);
         else
            Pres.Put_Statistics (Screen, Outcome);
         end if;
         declare
            Index : constant L.QSA_Statistics := L.QSA_Usage (Session);
         begin
            if Index.Host_Bytes > 0 then
               Pres.Put_Note (Screen, "cli.run.qsa_bytes",
                              [Loc.Named ("host", T.Image (Long_Long_Integer (Index.Host_Bytes))),
                               Loc.Named ("peak", T.Image (Long_Long_Integer (Index.Peak_Device_Bytes))),
                               Loc.Named ("sent", T.Image (Long_Long_Integer (Index.Uploaded))),
                               Loc.Named ("got", T.Image (Long_Long_Integer (Index.Downloaded)))]);
            end if;
         end;
         --  Rows a product read out of their panels, a kernel missing:
         --  said where there were any, as a cost a token should not pay.
         if Model_Runner.Tensors.Fallback_Rows > 0 then
            Pres.Put_Note (Screen, "cli.run.fallback_rows",
                           [Loc.Named ("count", T.Image (Long_Long_Integer
                                                           (Model_Runner.Tensors.Fallback_Rows)))]);
         end if;

         --  And products that missed the fast kernel for their
         --  shape: a quantized share the integer kernels refused,
         --  or a batch the device's tile did not take. Each is a
         --  model running several times slower than it could in that
         --  product, which no rate above says by itself.
         declare
            Floated : constant Long_Long_Integer :=
              Model_Runner.Backend.CPU.Float_Shares;
            Integer_Taken : constant Long_Long_Integer :=
              Model_Runner.Backend.CPU.Integer_Shares;
            Rowed : constant Natural :=
              Model_Runner.Backend.Device.Untiled_Products;
            Tiled_Taken : constant Natural :=
              Model_Runner.Backend.Device.Tiled_Products;
         begin
            if Floated > 0 then
               Pres.Put_Note
                 (Screen, "cli.run.float_shares",
                  [Loc.Named ("count",
                              T.Image (Floated)),
                   Loc.Named ("total",
                              T.Image (Floated + Integer_Taken))]);
            end if;

            if Rowed > 0 then
               Pres.Put_Note
                 (Screen, "cli.run.untiled_products",
                  [Loc.Named ("count",
                              T.Image (Long_Long_Integer (Rowed))),
                   Loc.Named ("total",
                              T.Image (Long_Long_Integer
                                         (Rowed + Tiled_Taken)))]);
            end if;
         end;
      end if;

      Free_Text (Prompt);
   end loop;

   Status := E.Exit_Success;
   Cleanup;
end Run_With;
