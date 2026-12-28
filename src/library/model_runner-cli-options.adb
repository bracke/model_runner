with Ada.Command_Line;
with Ada.Unchecked_Deallocation;

package body Model_Runner.CLI.Options is

   use type Model_Runner.Backend.Backend_Kind;

   --  Every option, the commands that take it, and the help line that
   --  documents it.
   --
   --  Three answers to one question used to be given separately: what the
   --  parser accepts, what a command may be given, and what the help screens
   --  list. The parser accepted everything for every command -- `inspect
   --  m.gguf --temperature 0.5 --interactive` ran the inspection and said
   --  nothing -- and the help lists were written out beside it, so `inspect`
   --  documented five options while thirty-seven were reachable, and --quiet
   --  and --verbose worked there while appearing only under run.
   type Entry_Text is access constant String;

   type Registry_Row is record
      Name  : Entry_Text;
      Where : Command_Set;
      Help  : Entry_Text;
   end record;

   --  A literal on the heap, so the table can be written flat. Allocated at
   --  elaboration and never released, which is what a table of constants is.
   function Text (Value : String) return Entry_Text
   is (new String'(Value));

   Registry : constant array (1 .. 156) of Registry_Row :=
     [
      (Text ("--prompt"),
       [Command_Run | Command_Embed | Command_Image => True, others => False], Text ("prompt")),
      (Text ("--out"), [Command_Image => True, others => False], Text ("out")),
      (Text ("--size"), [Command_Image => True, others => False], Text ("size")),
      (Text ("--steps"), [Command_Image => True, others => False], Text ("steps")),
      (Text ("--text-encoder"), [Command_Image => True, others => False], Text ("text_encoder")),
      (Text ("--vae"), [Command_Image => True, others => False], Text ("vae")),
      (Text ("--turbo"), [Command_Image => True, others => False], Text ("turbo")),
      (Text ("--negative"), [Command_Image => True, others => False], Text ("negative")),
      (Text ("--cfg"), [Command_Image => True, others => False], Text ("cfg")),
      (Text ("--count"), [Command_Image => True, others => False], Text ("count")),
      (Text ("--init-image"), [Command_Image => True, others => False], Text ("init_image")),
      (Text ("--strength"), [Command_Image => True, others => False], Text ("strength")),
      (Text ("--ref-image"), [Command_Image => True, others => False], Text ("ref_image")),
      (Text ("--prompt-file"),
       [Command_Run | Command_Embed => True, others => False], Text ("prompt_file")),
      (Text ("--prompt-parts"), [Command_Run => True, others => False],
       Text ("prompt_parts")),
      (Text ("--interactive"), [Command_Run => True, others => False], Text ("interactive")),
      (Text ("--agent"), [Command_Run => True, others => False], Text ("agent")),
      (Text ("--max-steps"), [Command_Run => True, others => False], Text ("max_steps")),
      (Text ("--max-retries"), [Command_Run => True, others => False],
       Text ("max_retries")),
      (Text ("--max-total-tokens"), [Command_Run => True, others => False],
       Text ("max_total_tokens")),
      (Text ("--max-parallel"), [Command_Run => True, others => False],
       Text ("max_parallel")),
      (Text ("--delegate-depth"), [Command_Run => True, others => False],
       Text ("delegate_depth")),
      (Text ("--confirm-tools"), [Command_Run => True, others => False],
       Text ("confirm_tools")),
      (Text ("--deny-tool"), [Command_Run => True, others => False],
       Text ("deny_tool")),
      (Text ("--deny-arg"), [Command_Run => True, others => False],
       Text ("deny_arg")),
      (Text ("--compact"), [Command_Run => True, others => False],
       Text ("compact")),
      (Text ("--continue"), [Command_Run => True, others => False],
       Text ("continue")),
      (Text ("--resume"), [Command_Run => True, others => False],
       Text ("resume")),
      (Text ("--output-json"), [Command_Run => True, others => False],
       Text ("output_json")),
      (Text ("--raw"), [Command_Run => True, others => False], Text ("raw")),
      (Text ("--think"), [Command_Run => True, others => False],
       Text ("think")),
      (Text ("--no-think"), [Command_Run => True, others => False],
       Text ("no_think")),
      (Text ("--reasoning-effort"), [Command_Run => True, others => False],
       Text ("reasoning_effort")),
      (Text ("--policy-file"), [Command_Run => True, others => False],
       Text ("policy_file")),
      (Text ("--hide-reasoning"), [Command_Run => True, others => False],
       Text ("hide_reasoning")),
      (Text ("--repack"),
       [Command_Run | Command_Embed => True, others => False],
       Text ("repack")),
      (Text ("--kv-cache"),
       [Command_Run | Command_Embed | Command_Inspect => True,
        others => False],
       Text ("kv_cache")),
      (Text ("--kv-values"),
       [Command_Run | Command_Embed | Command_Inspect => True,
        others => False],
       Text ("kv_values")),
      (Text ("--paged"), [Command_Run => True, others => False],
       Text ("paged")),
      (Text ("--no-paged"), [Command_Run => True, others => False],
       Text ("no_paged")),
      (Text ("--no-cache"), [Command_Run | Command_Image => True, others => False],
       Text ("no_cache")),
      (Text ("--arith"),
       [Command_Run | Command_Embed => True, others => False],
       Text ("arith")),
      (Text ("--pooling"), [Command_Embed => True, others => False],
       Text ("pooling")),
      (Text ("--load-session"), [Command_Run => True, others => False],
       Text ("load_session")),
      (Text ("--save-session"), [Command_Run => True, others => False],
       Text ("save_session")),
      (Text ("--lora"), [Command_Run => True, others => False],
       Text ("lora")),
      (Text ("--lora-scale"), [Command_Run => True, others => False],
       Text ("lora_scale")),
      (Text ("--lora-mode"), [Command_Run => True, others => False], Text ("lora_mode")),
      (Text ("--shard"), [Command_Run => True, others => False],
       Text ("shard")),
      (Text ("--ple"), [Command_Run => True, others => False],
       Text ("ple")),
      (Text ("--json-schema"), [Command_Run => True, others => False],
       Text ("json_schema")),
      (Text ("--json-schema-file"), [Command_Run => True, others => False],
       Text ("json_schema_file")),
      (Text ("--grammar"), [Command_Run => True, others => False],
       Text ("grammar")),
      (Text ("--grammar-file"), [Command_Run => True, others => False],
       Text ("grammar_file")),
      (Text ("--tools"), [Command_Run => True, others => False],
       Text ("tools")),
      (Text ("--tools-file"), [Command_Run => True, others => False],
       Text ("tools_file")),
      (Text ("--tool-command"), [Command_Run => True, others => False],
       Text ("tool_command")),
      (Text ("--assistant"), [Command_Run => True, others => False],
       Text ("assistant")),
      (Text ("--assistant-file"), [Command_Run => True, others => False],
       Text ("assistant_file")),
      (Text ("--tool-result"), [Command_Run => True, others => False],
       Text ("tool_result")),
      (Text ("--tool-result-file"), [Command_Run => True, others => False],
       Text ("tool_result_file")),
      (Text ("--assistant-parts"), [Command_Run => True, others => False],
       Text ("assistant_parts")),
      (Text ("--tool-result-parts"), [Command_Run => True, others => False],
       Text ("tool_result_parts")),
      (Text ("--no-normalize"), [Command_Embed => True, others => False],
       Text ("no_normalize")),
      (Text ("--normalize"), [Command_Embed => True, others => False],
       Text ("normalize")),
      (Text ("--truncate"), [Command_Embed => True, others => False],
       Text ("truncate")),
      (Text ("--query"), [Command_Embed => True, others => False],
       Text ("query")),
      (Text ("--system"), [Command_Run => True, others => False], Text ("system")),
      (Text ("--system-file"), [Command_Run => True, others => False], Text ("system_file")),
      (Text ("--developer"), [Command_Run => True, others => False], Text ("developer")),
      (Text ("--max-tokens"), [Command_Run => True, others => False], Text ("max_tokens")),
      (Text ("--context-size"),
       [Command_Run | Command_Embed => True, others => False], Text ("context_size")),
      (Text ("--rope-scaling"),
       [Command_Run | Command_Embed => True, others => False],
       Text ("rope_scaling")),
      (Text ("--rope-scale"),
       [Command_Run | Command_Embed => True, others => False],
       Text ("rope_scale")),
      (Text ("--rope-freq-base"),
       [Command_Run | Command_Embed => True, others => False],
       Text ("rope_freq_base")),
      (Text ("--yarn-orig-context"),
       [Command_Run | Command_Embed => True, others => False],
       Text ("yarn_orig_context")),
      (Text ("--yarn-attn-factor"),
       [Command_Run | Command_Embed => True, others => False],
       Text ("yarn_attn_factor")),
      (Text ("--yarn-beta-fast"),
       [Command_Run | Command_Embed => True, others => False],
       Text ("yarn_beta_fast")),
      (Text ("--yarn-beta-slow"),
       [Command_Run | Command_Embed => True, others => False],
       Text ("yarn_beta_slow")),
      (Text ("--threads"),
       [Command_Run | Command_Embed | Command_Image | Command_Transcribe | Command_Inspect => True,
        others => False],
       Text ("threads")),
      (Text ("--backend"),
       [Command_Run | Command_Embed | Command_Image | Command_Transcribe | Command_Inspect => True,
        others => False],
       Text ("backend")),
      (Text ("--batch-size"),
       [Command_Run | Command_Embed => True, others => False],
       Text ("batch_size")),
      (Text ("--temperature"), [Command_Run => True, others => False], Text ("temperature")),
      (Text ("--top-k"), [Command_Run => True, others => False], Text ("top_k")),
      (Text ("--top-p"), [Command_Run => True, others => False], Text ("top_p")),
      (Text ("--min-p"), [Command_Run => True, others => False], Text ("min_p")),
      (Text ("--top-a"), [Command_Run => True, others => False], Text ("top_a")),
      (Text ("--typical"), [Command_Run => True, others => False], Text ("typical")),
      (Text ("--tail-free"), [Command_Run => True, others => False], Text ("tail_free")),
      (Text ("--xtc-probability"), [Command_Run => True, others => False], Text ("xtc_probability")),
      (Text ("--xtc-threshold"), [Command_Run => True, others => False], Text ("xtc_threshold")),
      (Text ("--dry-multiplier"), [Command_Run => True, others => False], Text ("dry_multiplier")),
      (Text ("--dry-base"), [Command_Run => True, others => False], Text ("dry_base")),
      (Text ("--dry-allowed-length"), [Command_Run => True, others => False], Text ("dry_allowed_length")),
      (Text ("--mirostat"), [Command_Run => True, others => False], Text ("mirostat")),
      (Text ("--mirostat-tau"), [Command_Run => True, others => False], Text ("mirostat_tau")),
      (Text ("--mirostat-eta"), [Command_Run => True, others => False], Text ("mirostat_eta")),
      (Text ("--chat-template"), [Command_Run => True, others => False], Text ("chat_template")),
      (Text ("--chat-template-file"), [Command_Run => True, others => False], Text ("chat_template_file")),
      (Text ("--delegate-system-file"), [Command_Run => True, others => False], Text ("delegate_system_file")),
      (Text ("--repeat-penalty"), [Command_Run => True, others => False], Text ("repeat_penalty")),
      (Text ("--frequency-penalty"), [Command_Run => True, others => False], Text ("frequency_penalty")),
      (Text ("--presence-penalty"), [Command_Run => True, others => False], Text ("presence_penalty")),
      (Text ("--repeat-window"), [Command_Run => True, others => False], Text ("repeat_window")),
      (Text ("--seed"), [Command_Run | Command_Image => True, others => False], Text ("seed")),
      (Text ("--stop"), [Command_Run => True, others => False], Text ("stop")),
      (Text ("--stop-token"), [Command_Run => True, others => False], Text ("stop_token")),
      (Text ("--logit-bias"),
       [Command_Run => True, others => False], Text ("logit_bias")),
      (Text ("--context-shift"),
       [Command_Run => True, others => False], Text ("context_shift")),
      (Text ("--context-keep"),
       [Command_Run => True, others => False], Text ("context_keep")),
      (Text ("--logprobs"),
       [Command_Run => True, others => False], Text ("logprobs")),
      (Text ("--logprobs-file"),
       [Command_Run => True, others => False], Text ("logprobs_file")),
      (Text ("--draft-model"),
       [Command_Run => True, others => False], Text ("draft_model")),
      (Text ("--mmproj"),
       [Command_Run | Command_Image => True, others => False], Text ("mmproj")),
      (Text ("--speech-model"),
       [Command_Run | Command_Transcribe => True, others => False], Text ("speech_model")),
      (Text ("--speech-language"),
       [Command_Run | Command_Transcribe => True, others => False], Text ("speech_language")),
      (Text ("--speech-device"),
       [Command_Run => True, others => False], Text ("speech_device")),
      (Text ("--speech-max-seconds"),
       [Command_Run | Command_Transcribe => True, others => False], Text ("speech_max_seconds")),
      (Text ("--speech-keep-loaded"),
       [Command_Run => True, others => False], Text ("speech_keep_loaded")),
      (Text ("--no-speech-keep-loaded"),
       [Command_Run => True, others => False], Text ("no_speech_keep_loaded")),
      (Text ("--speech-initial-prompt"),
       [Command_Run | Command_Transcribe => True, others => False], Text ("speech_initial_prompt")),
      (Text ("--speech-enabled"),
       [Command_Run => True, others => False], Text ("speech_enabled")),
      (Text ("--no-speech-enabled"),
       [Command_Run => True, others => False], Text ("no_speech_enabled")),
      (Text ("--speech-shortcut"),
       [Command_Run => True, others => False], Text ("speech_shortcut")),
      (Text ("--speech-word-timestamps"),
       [Command_Transcribe => True, others => False], Text ("speech_word_timestamps")),
      (Text ("--speech-detect-from-window"),
       [Command_Transcribe => True, others => False], Text ("speech_detect_from_window")),
      (Text ("--speech-translate"),
       [Command_Run | Command_Transcribe => True, others => False], Text ("speech_translate")),
      (Text ("--speech-timestamps"),
       [Command_Transcribe => True, others => False], Text ("speech_timestamps")),
      (Text ("--pan-and-scan"),
       [Command_Run => True, others => False], Text ("pan_and_scan")),
      (Text ("--embed-model"),
       [Command_Run => True, others => False], Text ("embed_model")),
      (Text ("--memory-file"),
       [Command_Run => True, others => False], Text ("memory_file")),
      (Text ("--trace-file"),
       [Command_Run => True, others => False], Text ("trace_file")),
      (Text ("--checkpoint-file"),
       [Command_Run => True, others => False], Text ("checkpoint_file")),
      (Text ("--loop-retry"),
       [Command_Run => True, others => False], Text ("loop_retry")),
      (Text ("--draft-tokens"),
       [Command_Run => True, others => False], Text ("draft_tokens")),
      (Text ("--draft-ngram"),
       [Command_Run => True, others => False], Text ("draft_ngram")),
      (Text ("--draft-lookup"),
       [Command_Run => True, others => False], Text ("draft_lookup")),
      (Text ("--memory-limit"),
       [Command_Run | Command_Embed => True, others => False], Text ("memory_limit")),
      (Text ("--device-memory"),
       [Command_Run | Command_Embed => True, others => False],
       Text ("device_memory")),
      (Text ("--expert-cache"),
       [Command_Run => True, others => False],
       Text ("expert_cache")),
      (Text ("--device-patience"),
       [Command_Run | Command_Embed => True, others => False],
       Text ("device_patience")),
      (Text ("--device"),
       [Command_Run | Command_Embed | Command_Image | Command_Transcribe => True, others => False],
       Text ("device")),
      (Text ("--device-tuning"),
       [Command_Run | Command_Embed | Command_Image | Command_Transcribe => True, others => False],
       Text ("device_tuning")),
      (Text ("--mmap"),
       [Command_Run | Command_Embed => True, others => False], Text ("mmap")),
      (Text ("--no-mmap"), [Command_Run | Command_Embed => True, others => False], Text ("no_mmap")),
      (Text ("--show-stats"), [Command_Run | Command_Embed => True, others => False], Text ("show_stats")),
      (Text ("--no-stats"), [Command_Run | Command_Embed => True, others => False], Text ("no_stats")),
      (Text ("--metadata"), [Command_Inspect => True, others => False], Text ("metadata")),
      (Text ("--tensors"), [Command_Inspect => True, others => False], Text ("tensors")),
      (Text ("--validate"), [Command_Inspect => True, others => False], Text ("validate")),
      (Text ("--quiet"), [others => True], Text ("quiet")),
      (Text ("--verbose"), [others => True], Text ("verbose")),
      (Text ("--locale"), [others => True], Text ("locale")),
      (Text ("--color"), [others => True], Text ("color")),
      (Text ("--help"), [others => True], Text ("")),
      (Text ("--version"), [others => True], Text (""))];

   ------------------
   -- Option_Count --
   ------------------

   function Option_Count return Natural is (Registry'Length);

   -----------------
   -- Option_Name --
   -----------------

   function Option_Name (Index : Positive) return String
   is (Registry (Index).Name.all);

   ---------------------
   -- Option_Commands --
   ---------------------

   function Option_Commands (Index : Positive) return Command_Set
   is (Registry (Index).Where);

   -----------------
   -- Option_Help --
   -----------------

   function Option_Help (Index : Positive) return String
   is (Registry (Index).Help.all);

   ------------------
   -- Command_Word --
   ------------------

   function Command_Word (Kind : Command_Kind) return String
   is (case Kind is
         when Command_None    => "",
         when Command_Run     => "run",
         when Command_Embed   => "embed",
         when Command_Image   => "image",
         when Command_Transcribe => "transcribe",
         when Command_Inspect => "inspect",
         when Command_Models  => "models",
         when Command_Help    => "help",
         when Command_Version => "version");

   -------------------
   -- Repack_Names --
   -------------------

   function Repack_Names return String is
      Room : String (1 .. 64) := [others => ' '];
      Used : Natural := 0;

      procedure Add (Value : String) is
      begin
         if Used > 0 then
            Room (Used + 1 .. Used + 2) := ", ";
            Used := Used + 2;
         end if;
         Room (Used + 1 .. Used + Value'Length) := Value;
         Used := Used + Value'Length;
      end Add;
   begin
      for Mode in Model_Runner.Llama.Repack_Mode loop
         Add (Model_Runner.Llama.Repack_Name (Mode));
      end loop;
      return Room (1 .. Used);
   end Repack_Names;

   -----------------
   -- Cache_Names --
   -----------------

   --  The --kv-cache value that chooses between two of the storages, a
   --  run's alone: what it weighs is the device's room for the run.
   Fit_Name : constant String := "fit";

   function Cache_Names return String is
      Room : String (1 .. 64) := [others => ' '];
      Used : Natural := 0;

      procedure Add (Value : String) is
      begin
         if Used > 0 then
            Room (Used + 1 .. Used + 2) := ", ";
            Used := Used + 2;
         end if;
         Room (Used + 1 .. Used + Value'Length) := Value;
         Used := Used + Value'Length;
      end Add;
   begin
      for Mode in Model_Runner.Llama.Cache_Precision loop
         Add (Model_Runner.Llama.Cache_Name (Mode));
      end loop;
      return Room (1 .. Used);
   end Cache_Names;

   -----------------
   -- Value_Names --
   -----------------

   function Value_Names return String
   is (Model_Runner.Llama.Cache_Name (Model_Runner.Llama.Eighth) & ", "
       & Model_Runner.Llama.Cache_Name (Model_Runner.Llama.Fourth));

   -----------------------
   -- Arithmetic_Names --
   -----------------------

   function Arithmetic_Names return String is
      Room : String (1 .. 64) := [others => ' '];
      Used : Natural := 0;

      procedure Add (Value : String) is
      begin
         if Used > 0 then
            Room (Used + 1 .. Used + 2) := ", ";
            Used := Used + 2;
         end if;
         Room (Used + 1 .. Used + Value'Length) := Value;
         Used := Used + Value'Length;
      end Add;
   begin
      for Mode in Model_Runner.Llama.Arithmetic_Mode loop
         Add (Model_Runner.Llama.Arithmetic_Name (Mode));
      end loop;
      return Room (1 .. Used);
   end Arithmetic_Names;

   -------------------
   -- Pooling_Names --
   -------------------

   function Pooling_Names return String is
      Room : String (1 .. 64) := [others => ' '];
      Used : Natural := 0;

      procedure Add (Value : String) is
      begin
         if Used > 0 then
            Room (Used + 1 .. Used + 2) := ", ";
            Used := Used + 2;
         end if;
         Room (Used + 1 .. Used + Value'Length) := Value;
         Used := Used + Value'Length;
      end Add;
   begin
      for Kind in Pooling_Kind loop
         Add (Pooling_Word (Kind));
      end loop;
      return Room (1 .. Used);
   end Pooling_Names;

   ----------------
   -- Command_Of --
   ----------------

   function Command_Of (Word : String) return Command_Kind is
   begin
      for Kind in Command_Kind loop
         if Kind /= Command_None and then Command_Word (Kind) = Word then
            return Kind;
         end if;
      end loop;
      return Command_None;
   end Command_Of;

   -------------
   -- Accepts --
   -------------

   function Accepts (Kind : Command_Kind; Name : String) return Boolean is
   begin
      for Row of Registry loop
         if Row.Name.all = Name then
            return Row.Where (Kind);
         end if;
      end loop;

      --  A name no row holds is not an option this program has, which the
      --  parser reports for itself.
      return False;
   end Accepts;

   use type Interfaces.Unsigned_64;
   use type Model_Runner.Numerics.Real;

   package E renames Model_Runner.Errors;
   package Files renames Model_Runner.Byte_Sources.Files;
   package T renames Model_Runner.Text;

   procedure Free_Text is new Ada.Unchecked_Deallocation (String, Text_Access);

   -------------
   -- Count --
   -------------

   overriding function Count (Self : Process_Arguments) return Natural is
      pragma Unreferenced (Self);
   begin
      return Ada.Command_Line.Argument_Count;
   end Count;

   -------------
   -- Value --
   -------------

   overriding function Value
     (Self : Process_Arguments; Index : Positive) return String
   is
      pragma Unreferenced (Self);
   begin
      return Ada.Command_Line.Argument (Index);
   end Value;

   -------------
   -- Release --
   -------------

   -----------------
   -- Color_Names --
   -----------------

   function Color_Names return String is
      Room : String (1 .. 128);
      Used : Natural := 0;

      procedure Add (Text : String) is
      begin
         if Used + Text'Length <= Room'Length then
            Room (Used + 1 .. Used + Text'Length) := Text;
            Used := Used + Text'Length;
         end if;
      end Add;
   begin
      for Mode in Color_Mode loop
         if Used > 0 then
            Add (", ");
         end if;
         Add (Color_Name (Mode));
      end loop;
      return Room (1 .. Used);
   end Color_Names;

   procedure Release (Item : in out Command) is
   begin
      --  Prompt text may be sensitive; clear it before releasing. The first
      --  prompt is the same object Prompt_Text names, so that one is
      --  released here and the name is only cleared.
      if Item.Schema_Text /= null then
         Item.Schema_Text.all := [others => ' '];
         Free_Text (Item.Schema_Text);
      end if;

      if Item.Tools_Text /= null then
         Item.Tools_Text.all := [others => ' '];
         Free_Text (Item.Tools_Text);
      end if;

      for Index in 1 .. Item.Prompt_Count loop
         if Item.Prompts (Index) /= null then
            Item.Prompts (Index).all := [others => ' '];
            Free_Text (Item.Prompts (Index));
         end if;
      end loop;
      Item.Prompt_Count := 0;

      --  A turn is conversation text and is cleared for the reason a prompt
      --  is.
      for Index in 1 .. Item.Turn_Count loop
         if Item.Turn_Texts (Index) /= null then
            Item.Turn_Texts (Index).all := [others => ' '];
            Free_Text (Item.Turn_Texts (Index));
         end if;
      end loop;
      Item.Turn_Count := 0;

      if Item.Prompt_Text /= null and then Item.Prompt_Kind /= Prompt_Inline
      then
         Item.Prompt_Text.all := [others => ' '];
         Free_Text (Item.Prompt_Text);
      elsif Item.Prompt_Text /= null then
         Item.Prompt_Text := null;
      end if;
      if Item.System_Text /= null then
         Item.System_Text.all := [others => ' '];
         Free_Text (Item.System_Text);
      end if;
      if Item.Developer_Text /= null then
         Item.Developer_Text.all := [others => ' '];
         Free_Text (Item.Developer_Text);
      end if;
      if Item.Query_Text /= null then
         Item.Query_Text.all := [others => ' '];
         Free_Text (Item.Query_Text);
      end if;
      if Item.Prompt_Parts_Text /= null then
         Item.Prompt_Parts_Text.all := [others => ' '];
         Free_Text (Item.Prompt_Parts_Text);
      end if;
   end Release;

   --  Split "--name=value" into its parts. Value_Present is False for a bare
   --  "--name".
   procedure Split
     (Argument      : String;
      Name_Last     : out Natural;
      Value_First   : out Natural;
      Value_Present : out Boolean) is
   begin
      Name_Last := Argument'Last;
      Value_First := Argument'Last + 1;
      Value_Present := False;

      for Index in Argument'Range loop
         if Argument (Index) = '=' then
            Name_Last := Index - 1;
            Value_First := Index + 1;
            Value_Present := True;
            return;
         end if;
      end loop;
   end Split;

   --  Parse a non-negative integer, rejecting anything else.
   procedure To_Number
     (Text  : String;
      Value : out Long_Long_Integer;
      Ok    : out Boolean)
   is
      Result   : Long_Long_Integer := 0;
      Negative : Boolean := False;
      First    : Natural := Text'First;
   begin
      Value := 0;
      Ok := False;

      if Text'Length = 0 then
         return;
      end if;

      if Text (First) = '-' then
         Negative := True;
         First := First + 1;
      elsif Text (First) = '+' then
         First := First + 1;
      end if;

      if First > Text'Last then
         return;
      end if;

      for Index in First .. Text'Last loop
         if Text (Index) not in '0' .. '9' then
            return;
         end if;
         if Result > (Long_Long_Integer'Last - 9) / 10 then
            return;
         end if;
         Result :=
           Result * 10
           + Long_Long_Integer (Character'Pos (Text (Index)) - Character'Pos ('0'));
      end loop;

      Value := (if Negative then -Result else Result);
      Ok := True;
   end To_Number;

   --  Parse an unsigned decimal number covering the whole 64-bit range.
   --
   --  A seed is an unsigned 64-bit value and the program generates one across
   --  that whole range. Parsing it into a signed type rejected every seed
   --  above Long_Long_Integer'Last, so a run whose seed came out of the upper
   --  half could not be reproduced with --seed -- which is the one thing the
   --  option is for.
   procedure To_Unsigned
     (Text  : String;
      Value : out Interfaces.Unsigned_64;
      Ok    : out Boolean)
   is
      Limit  : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64'Last;
      Result : Interfaces.Unsigned_64 := 0;
      Digit  : Interfaces.Unsigned_64;
      First  : Natural := Text'First;
   begin
      Value := 0;
      Ok := False;

      if Text'Length = 0 then
         return;
      end if;

      if Text (First) = '+' then
         First := First + 1;
      end if;

      if First > Text'Last then
         return;
      end if;

      for Index in First .. Text'Last loop
         if Text (Index) not in '0' .. '9' then
            return;
         end if;

         Digit :=
           Interfaces.Unsigned_64
             (Character'Pos (Text (Index)) - Character'Pos ('0'));

         --  Checked before multiplying rather than after: the type wraps
         --  silently, so an overflowed value would look like a valid seed.
         if Result > (Limit - Digit) / 10 then
            return;
         end if;

         Result := Result * 10 + Digit;
      end loop;

      Value := Result;
      Ok := True;
   end To_Unsigned;

   --  Parse a decimal number. Deliberately not locale-aware: an option value
   --  is protocol, not presentation.
   procedure To_Real
     (Text  : String;
      Value : out Model_Runner.Numerics.Real;
      Ok    : out Boolean)
   is
      Whole      : Long_Long_Integer := 0;
      Fraction   : Long_Long_Integer := 0;
      Divisor    : Long_Long_Integer := 1;
      Negative   : Boolean := False;
      Seen_Digit : Boolean := False;
      Seen_Point : Boolean := False;
      Index      : Natural := Text'First;
   begin
      Value := 0.0;
      Ok := False;

      if Text'Length = 0 then
         return;
      end if;

      if Text (Index) = '-' then
         Negative := True;
         Index := Index + 1;
      elsif Text (Index) = '+' then
         Index := Index + 1;
      end if;

      while Index <= Text'Last loop
         if Text (Index) = '.' then
            if Seen_Point then
               return;
            end if;
            Seen_Point := True;
         elsif Text (Index) in '0' .. '9' then
            Seen_Digit := True;
            declare
               Digit : constant Long_Long_Integer :=
                 Long_Long_Integer
                   (Character'Pos (Text (Index)) - Character'Pos ('0'));
            begin
               if Seen_Point then
                  if Divisor <= Long_Long_Integer'Last / 10 then
                     Fraction := Fraction * 10 + Digit;
                     Divisor := Divisor * 10;
                  end if;
               else
                  if Whole > (Long_Long_Integer'Last - 9) / 10 then
                     return;
                  end if;
                  Whole := Whole * 10 + Digit;
               end if;
            end;
         else
            return;
         end if;
         Index := Index + 1;
      end loop;

      if not Seen_Digit then
         return;
      end if;

      Value := Model_Runner.Numerics.Real (Whole)
        + Model_Runner.Numerics.Real (Fraction)
          / Model_Runner.Numerics.Real (Divisor);
      if Negative then
         Value := -Value;
      end if;
      Ok := True;
   end To_Real;

   --  Parse a byte size with an optional K, M or G suffix.
   procedure To_Bytes
     (Text  : String;
      Value : out Interfaces.Unsigned_64;
      Ok    : out Boolean)
   is
      Multiplier : Interfaces.Unsigned_64 := 1;
      Last       : Natural := Text'Last;
      Number     : Long_Long_Integer;
   begin
      Value := 0;
      Ok := False;

      if Text'Length = 0 then
         return;
      end if;

      case Text (Last) is
         when 'k' | 'K' => Multiplier := 1024;             Last := Last - 1;
         when 'm' | 'M' => Multiplier := 1024 ** 2;        Last := Last - 1;
         when 'g' | 'G' => Multiplier := 1024 ** 3;        Last := Last - 1;
         when others    => null;
      end case;

      To_Number (Text (Text'First .. Last), Number, Ok);
      if not Ok or else Number < 0 then
         Ok := False;
         return;
      end if;

      if Interfaces.Unsigned_64 (Number) > Interfaces.Unsigned_64'Last / Multiplier
      then
         Ok := False;
         return;
      end if;

      Value := Interfaces.Unsigned_64 (Number) * Multiplier;
   end To_Bytes;

   -------------------------
   -- Preliminary_Locale --
   -------------------------

   function Preliminary_Locale (Source : Arguments'Class) return String is
      Index : Positive := 1;
   begin
      while Index <= Source.Count loop
         declare
            Argument : constant String := Source.Value (Index);
         begin
            exit when Argument = "--";

            if Argument = "--locale" and then Index < Source.Count then
               return Source.Value (Index + 1);
            elsif T.Starts_With (Argument, "--locale=") then
               return Argument (Argument'First + 9 .. Argument'Last);
            end if;
         end;
         Index := Index + 1;
      end loop;

      return "";
   end Preliminary_Locale;

   ------------------------
   -- Preliminary_Color --
   ------------------------

   function Preliminary_Color
     (Source : Arguments'Class;
      Found  : out Boolean) return Color_Mode
   is
      Index : Positive := 1;

      function Decode (Text : String; Ok : out Boolean) return Color_Mode is
      begin
         for Mode in Color_Mode loop
            if Color_Name (Mode) = Text then
               Ok := True;
               return Mode;
            end if;
         end loop;
         Ok := False;
         return Color_Auto;
      end Decode;

   begin
      Found := False;

      while Index <= Source.Count loop
         declare
            Argument : constant String := Source.Value (Index);
            Ok       : Boolean;
         begin
            exit when Argument = "--";

            if T.Starts_With (Argument, "--color=") then
               declare
                  Mode : constant Color_Mode :=
                    Decode (Argument (Argument'First + 8 .. Argument'Last), Ok);
               begin
                  if Ok then
                     Found := True;
                     return Mode;
                  end if;
               end;
            elsif Argument = "--color" and then Index < Source.Count then
               declare
                  Mode : constant Color_Mode :=
                    Decode (Source.Value (Index + 1), Ok);
               begin
                  if Ok then
                     Found := True;
                     return Mode;
                  end if;
               end;
            end if;
         end;
         Index := Index + 1;
      end loop;

      return Color_Auto;
   end Preliminary_Color;

   -----------
   -- Parse --
   -----------

   procedure Parse
     (Source : Arguments'Class;
      Result : in out Command;
      Status : out E.Error_Info)
   is
      Index         : Positive := 1;
      Options_Ended : Boolean := False;
      Operands      : Natural := 0;

      --  Which options were seen, so that each can be judged against the
      --  command once there is one: an option may be typed before the
      --  command word, so this cannot be decided where it is read.
      --
      --  A set over the registry rather than a list of names. A list needed
      --  a bound, and a bound needs an answer for what happens past it --
      --  the first version of this recorded sixty-four and silently stopped
      --  validating after that, which is the kind of cap this repository
      --  refuses elsewhere. It also allocated a string per option and freed
      --  none. A set has room for every option that exists, by
      --  construction, and holds nothing that needs releasing.
      Typed : array (Registry'Range) of Boolean := [others => False];

      --  Track which options were seen so that a repeat is a usage error
      --  rather than a silent last-wins.
      type Option_Flag is
        (Flag_Prompt_File, Flag_Prompt_Parts, Flag_System, Flag_System_File,
         Flag_Developer, Flag_Query,
         Flag_Max_Tokens, Flag_Max_Steps, Flag_Context, Flag_Batch,
         Flag_Temperature,
         Flag_Rope_Scaling, Flag_Rope_Scale, Flag_Rope_Base,
         Flag_Yarn_Original, Flag_Yarn_Attention,
         Flag_Yarn_Beta_Fast, Flag_Yarn_Beta_Slow,
         Flag_Top_K, Flag_Top_P, Flag_Min_P, Flag_Top_A, Flag_Repeat_Penalty,
         Flag_Repeat_Window, Flag_Frequency_Penalty, Flag_Presence_Penalty,
         Flag_Chat_Template, Flag_Chat_Template_File, Flag_Logprobs_File,
         Flag_Delegate_System_File,
         Flag_Typical, Flag_Tail_Free,
         Flag_XTC_Probability, Flag_XTC_Threshold,
         Flag_DRY_Multiplier, Flag_DRY_Base, Flag_DRY_Allowed,
         Flag_Mirostat, Flag_Mirostat_Tau, Flag_Mirostat_Eta,
         Flag_Seed, Flag_Memory, Flag_Device_Memory, Flag_Expert_Cache,
         Flag_Device_Patience,
         Flag_Device_Index, Flag_Device_Tuning,
         Flag_Logprobs,
         Flag_Picture_Out, Flag_Picture_Size, Flag_Picture_Steps, Flag_Text_Encoder, Flag_VAE, Flag_Turbo,
         Flag_Negative, Flag_Guidance, Flag_Picture_Count, Flag_Init_Image, Flag_Strength,
         Flag_Draft_Model, Flag_Projector, Flag_Draft_Tokens, Flag_Embed_Model,
         Flag_Loop_Retry,
         Flag_Speech_Model, Flag_Speech_Language, Flag_Speech_Device, Flag_Speech_Max_Seconds,
         Flag_Speech_Keep_Loaded, Flag_Speech_Prompt, Flag_Speech_Enabled, Flag_Speech_Shortcut,
         Flag_Speech_Timestamps, Flag_Speech_Translate, Flag_Speech_Words, Flag_Speech_Detect,
         Flag_Memory_File, Flag_Trace_File, Flag_Checkpoint_File,
         Flag_Locale,
         Flag_Color, Flag_Mapping, Flag_Stats, Flag_Verbosity,
         Flag_Repack,
         Flag_Cache,
         Flag_Values,
         Flag_Arithmetic,
         Flag_Pooling,
         Flag_Normalize,
         Flag_Load_Session,
         Flag_Save_Session,

         Flag_Grammar,
         Flag_Grammar_File,
         Flag_Schema, Flag_Schema_File,
         Flag_Tools, Flag_Tools_File, Flag_Tool_Command,
         Flag_Max_Retries, Flag_Max_Total_Tokens, Flag_Max_Parallel, Flag_Delegate_Depth,
         Flag_Context_Shift, Flag_Context_Keep,
         Flag_Threads, Flag_Backend,
         --  Each pair one setting said two ways: the second is refused as
         --  a repeat, not taken over the first.
         Flag_Thinking, Flag_Paging,
         Flag_Effort, Flag_Policy_File);
      Seen : array (Option_Flag) of Boolean := [others => False];

      procedure Fail (Code : E.Error_Code; Name : String; Detail : String := "")
      is
      begin
         Status := E.Make (Code);
         if Name /= "" then
            E.Add_Text (Status, "option", Name, E.Param_Identifier);
         end if;
         if Detail /= "" then
            E.Add_Text (Status, "value", Detail);
         end if;
      end Fail;

      --  A value kept in a bounded field, and the first option whose value
      --  was longer than one holds: a path cut at 512 characters was
      --  written or read somewhere else than named.
      Too_Long : T.Bounded := T.Empty;
      Too_Long_Seen : Boolean := False;

      function Kept (Name : String; Value : String) return T.Bounded is
      begin
         if Value'Length > T.Max_Length and then not Too_Long_Seen then
            Too_Long_Seen := True;
            Too_Long := T.To_Bounded (if Name = "" then "the model" else Name);
         end if;
         return T.To_Bounded (Value);
      end Kept;

      --  Mark an option as seen, rejecting a repeat.
      procedure Mark (Flag : Option_Flag; Name : String; Ok : out Boolean) is
      begin
         if Seen (Flag) then
            Fail (E.CLI_Repeated_Option, Name);
            Ok := False;
         else
            Seen (Flag) := True;
            Ok := True;
         end if;
      end Mark;

      --  Refuse a value on an option that does not take one.
      --
      --  "--verbose=5" is a mistake, not a request: the value was dropped and
      --  the reader left believing it had been applied. The diagnostic for it
      --  has existed from the start with nothing producing it.
      procedure No_Value
        (Name          : String;
         Value_Present : Boolean;
         Value         : String;
         Ok            : out Boolean) is
      begin
         Ok := not Value_Present;
         if not Ok then
            Fail (E.CLI_Unexpected_Option_Value, Name, Value);
         end if;
      end No_Value;

      --  Read the value of an option, whether it was given as --name=value or
      --  as two arguments.
      procedure Take_Value
        (Name          : String;
         Value_Present : Boolean;
         Value_First   : Natural;
         Argument      : String;
         Target        : out Text_Access;
         Ok            : out Boolean) is
      begin
         Target := null;
         Ok := False;

         if Value_Present then
            Target := new String'(Argument (Value_First .. Argument'Last));
            Ok := True;
         elsif Index < Source.Count then
            Index := Index + 1;
            Target := new String'(Source.Value (Index));
            Ok := True;
         else
            Fail (E.CLI_Missing_Option_Value, Name);
         end if;
      end Take_Value;

   begin
      Release (Result);
      Result := (others => <>);
      Status := E.Success;

      while Index <= Source.Count loop
         declare
            Argument      : constant String := Source.Value (Index);
            Name_Last     : Natural;
            Value_First   : Natural;
            Value_Present : Boolean;
            Held          : Text_Access := null;
         begin
            if not Options_Ended and then Argument = "--" then
               Options_Ended := True;

            elsif not Options_Ended
              and then Argument'Length >= 2
              and then Argument (Argument'First .. Argument'First + 1) = "--"
            then
               Split (Argument, Name_Last, Value_First, Value_Present);

               declare
                  Name : constant String := Argument (Argument'First .. Name_Last);

                  --  Read a value and store it in a bounded field.
                  procedure Bounded_Value
                    (Flag   : Option_Flag;
                     Target : out T.Bounded;
                     Good   : out Boolean) is
                  begin
                     Target := T.Empty;
                     Mark (Flag, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Held, Good);
                     if Good then
                        Target := Kept (Name, Held.all);
                        Free_Text (Held);
                     end if;
                  end Bounded_Value;

                  --  Take one turn of the conversation, in the order it was
                  --  written. Written once because four options differ only
                  --  in which role the turn carries and whether its text is
                  --  the value or the path to read it from.
                  procedure Turn_Value
                    (Carried   : Turn_Kind;
                     From_File : Boolean;
                     Good      : out Boolean) is
                  begin
                     if Result.Turn_Count = Max_Turns then
                        Fail (E.CLI_Option_Out_Of_Range, Name);
                        Good := False;
                        return;
                     end if;

                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Held, Good);
                     if not Good then
                        return;
                     end if;

                     Result.Turn_Count := Result.Turn_Count + 1;
                     Result.Turn_Kinds (Result.Turn_Count) := Carried;

                     if From_File then
                        Result.Turn_Paths (Result.Turn_Count) :=
                          Kept (Name, Held.all);
                        Free_Text (Held);
                     else
                        Result.Turn_Texts (Result.Turn_Count) := Held;
                        Held := null;
                     end if;
                  end Turn_Value;

                  --  Read a value and store it as a natural number in range.
                  procedure Natural_Value
                    (Flag    : Option_Flag;
                     Minimum : Long_Long_Integer;
                     Maximum : Long_Long_Integer;
                     Target  : out Natural;
                     Good    : out Boolean)
                  is
                     Number : Long_Long_Integer;
                     Parsed : Boolean;
                  begin
                     Target := 0;
                     Mark (Flag, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Held, Good);
                     if not Good then
                        return;
                     end if;

                     if Flag = Flag_Draft_Tokens and then Held.all = "adaptive" then
                        Result.Adaptive_Draft := True;
                        Target := 4;  --  Same request as an omitted length.
                        Free_Text (Held);
                        return;
                     end if;
                     To_Number (Held.all, Number, Parsed);
                     if not Parsed then
                        Fail (E.CLI_Invalid_Option_Value, Name, Held.all);
                        Free_Text (Held);
                        Good := False;
                        return;
                     end if;
                     if Number < Minimum or else Number > Maximum then
                        Fail (E.CLI_Option_Out_Of_Range, Name, Held.all);
                        E.Add_Integer (Status, "minimum", Minimum);
                        E.Add_Integer (Status, "maximum", Maximum);
                        Free_Text (Held);
                        Good := False;
                        return;
                     end if;

                     Target := Natural (Number);
                     Free_Text (Held);
                  end Natural_Value;

                  --  Read a value and store it as a real number.
                  procedure Real_Value
                    (Flag   : Option_Flag;
                     Target : out Model_Runner.Numerics.Real;
                     Good   : out Boolean)
                  is
                     Parsed : Boolean;
                  begin
                     Target := 0.0;
                     Mark (Flag, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Held, Good);
                     if not Good then
                        return;
                     end if;

                     To_Real (Held.all, Target, Parsed);
                     if not Parsed then
                        Fail (E.CLI_Invalid_Option_Value, Name, Held.all);
                        Free_Text (Held);
                        Good := False;
                        return;
                     end if;
                     Free_Text (Held);
                  end Real_Value;

                  Good : Boolean;
               begin
                  --  A name no row holds is not an option this program
                  --  has, and the chain below reports that for itself.
                  for Row in Registry'Range loop
                     if Registry (Row).Name.all = Name then
                        Typed (Row) := True;
                     end if;
                  end loop;

                  if Name = "--help" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;

                     --  The command it was typed against becomes the topic,
                     --  so that 'run --help' answers the question 'help run'
                     --  answers rather than the one bare 'help' answers.
                     --  It used to discard the command and print the
                     --  top-level screen, byte for byte, which is the less
                     --  useful of the two answers and was nobody's decision:
                     --  no test named the option at all.
                     if Result.Kind /= Command_None
                       and then Result.Kind /= Command_Help
                       and then T.To_String (Result.Help_Topic) = ""
                     then
                        Result.Help_Topic :=
                          T.To_Bounded (Command_Word (Result.Kind));
                     end if;

                     Result.Kind := Command_Help;

                  elsif Name = "--version" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Result.Kind := Command_Version;

                  elsif Name = "--prompt" then
                     --  Repeatable, unlike every other source of a prompt:
                     --  several inline prompts are several sequences from
                     --  one loaded model, which is what a model held in
                     --  memory is for. A second --prompt-file or a prompt on
                     --  standard input is still a conflict, because those
                     --  name one text between them.
                     if Result.Prompt_Kind /= Prompt_Unset
                       and then Result.Prompt_Kind /= Prompt_Inline
                     then
                        Fail (E.CLI_Conflicting_Prompt_Sources, Name);
                        return;
                     end if;

                     if Result.Prompt_Count = Max_Prompts then
                        Fail (E.CLI_Option_Out_Of_Range, Name);
                        return;
                     end if;

                     declare
                        Held : Text_Access := null;
                     begin
                        Take_Value (Name, Value_Present, Value_First,
                                    Argument, Held, Good);
                        if not Good then
                           return;
                        end if;

                        Result.Prompt_Count := Result.Prompt_Count + 1;
                        Result.Prompts (Result.Prompt_Count) := Held;
                        if Result.Prompt_Count = 1 then
                           Result.Prompt_Text := Held;
                        end if;
                     end;

                     Result.Prompt_Kind := Prompt_Inline;

                  elsif Name = "--load-session" then
                     Bounded_Value
                       (Flag_Load_Session, Result.Load_Session, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--save-session" then
                     Bounded_Value
                       (Flag_Save_Session, Result.Save_Session, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--shard" or else Name = "--ple" then
                     --  Both spellings are repeatable, and one occurrence
                     --  may name several exact files a comma apart.
                     Take_Value
                       (Name, Value_Present, Value_First, Argument,
                        Held, Good);
                     if not Good then
                        return;
                     end if;

                     declare
                        First : Positive := Held.all'First;
                     begin
                        for Place in Held.all'Range loop
                           if Held.all (Place) = ',' then
                              if Place = First
                                or else Result.Auxiliary_Count
                                  = Max_Auxiliary_Shards
                              then
                                 Fail
                                   ((if Place = First
                                     then E.CLI_Invalid_Option_Value
                                     else E.CLI_Option_Out_Of_Range),
                                    Name, Held.all);
                                 Free_Text (Held);
                                 return;
                              end if;
                              Result.Auxiliary_Count :=
                                Result.Auxiliary_Count + 1;
                              Result.Auxiliary_Shards
                                (Result.Auxiliary_Count) :=
                                  Kept
                                    (Name, Held.all (First .. Place - 1));
                              First := Place + 1;
                           end if;
                        end loop;

                        if First > Held.all'Last
                          or else Result.Auxiliary_Count
                            = Max_Auxiliary_Shards
                        then
                           Fail
                             ((if First > Held.all'Last
                               then E.CLI_Invalid_Option_Value
                               else E.CLI_Option_Out_Of_Range),
                              Name, Held.all);
                           Free_Text (Held);
                           return;
                        end if;
                        Result.Auxiliary_Count := Result.Auxiliary_Count + 1;
                        Result.Auxiliary_Shards (Result.Auxiliary_Count) :=
                          Kept (Name, Held.all (First .. Held.all'Last));
                     end;
                     Free_Text (Held);

                  elsif Name = "--lora" then
                     --  Repeatable: adapters stack, in the order given.
                     if Result.Adapter_Count = Max_Adapters then
                        Fail (E.CLI_Option_Out_Of_Range, Name);
                        return;
                     end if;

                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Held, Good);
                     if not Good then
                        return;
                     end if;

                     Result.Adapter_Count := Result.Adapter_Count + 1;
                     Result.Adapters (Result.Adapter_Count) :=
                       Kept (Name, Held.all);
                     if Result.Adapter_Count = 1 then
                        Result.Adapter_Path :=
                          Result.Adapters (1);
                     end if;
                     Free_Text (Held);

                  elsif Name = "--lora-mode" then
                     Take_Value (Name, Value_Present, Value_First, Argument, Held, Good);
                     if not Good then
                        return;
                     end if;
                     if Held.all not in "merge" | "runtime" or else Result.Adapter_Mode_Set then
                        Fail (E.CLI_Invalid_Option_Value, Name, Held.all);
                        Free_Text (Held);
                        return;
                     end if;
                     Result.Adapter_Runtime := Held.all = "runtime";
                     Result.Adapter_Mode_Set := True;
                     Free_Text (Held);

                  elsif Name = "--lora-scale" then
                     --  The Nth scale belongs to the Nth adapter. One scale
                     --  and one adapter is the common case and reads the
                     --  same either way.
                     if Result.Scale_Count = Max_Adapters then
                        Fail (E.CLI_Option_Out_Of_Range, Name);
                        return;
                     end if;

                     declare
                        Value  : Model_Runner.Numerics.Real;
                        Parsed : Boolean;
                     begin
                        Take_Value (Name, Value_Present, Value_First,
                                    Argument, Held, Good);
                        if not Good then
                           return;
                        end if;

                        To_Real (Held.all, Value, Parsed);
                        if not Parsed then
                           Fail (E.CLI_Invalid_Option_Value, Name, Held.all);
                           Free_Text (Held);
                           return;
                        end if;
                        Free_Text (Held);

                        Result.Scale_Count := Result.Scale_Count + 1;
                        Result.Adapter_Scales (Result.Scale_Count) := Value;
                        if Result.Scale_Count = 1 then
                           Result.Adapter_Scale := Value;
                        end if;
                     end;

                  elsif Name = "--json-schema" then
                     Mark (Flag_Schema, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Result.Schema_Text, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--json-schema-file" then
                     Bounded_Value
                       (Flag_Schema_File, Result.Schema_Path, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--tools" then
                     Mark (Flag_Tools, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Result.Tools_Text, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--tools-file" then
                     Bounded_Value (Flag_Tools_File, Result.Tools_Path, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--tool-command" then
                     Mark (Flag_Tool_Command, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Result.Tool_Command, Good);
                     if not Good then
                        return;
                     end if;

                  --  The turns that follow the prompt, kept in the order
                  --  they were written: which reply a tool's answer follows
                  --  is the whole shape of a tool loop, and an option list
                  --  read out of order would lose it.
                  elsif Name = "--assistant" then
                     Turn_Value (Turn_Assistant, False, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--assistant-file" then
                     Turn_Value (Turn_Assistant, True, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--tool-result" then
                     Turn_Value (Turn_Tool, False, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--tool-result-file" then
                     Turn_Value (Turn_Tool, True, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--assistant-parts" then
                     Turn_Value (Turn_Assistant_Parts, False, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--tool-result-parts" then
                     Turn_Value (Turn_Tool_Parts, False, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--grammar" then
                     Mark (Flag_Grammar, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Result.Grammar_Text, Good);
                     if not Good then
                        return;
                     end if;
                     if not T.Is_Empty (Result.Grammar_Path) then
                        Fail (E.CLI_Conflicting_Prompt_Sources, Name);
                        return;
                     end if;

                  elsif Name = "--grammar-file" then
                     Bounded_Value
                       (Flag_Grammar_File, Result.Grammar_Path, Good);
                     if not Good then
                        return;
                     end if;
                     if Result.Grammar_Text /= null then
                        Fail (E.CLI_Conflicting_Prompt_Sources, Name);
                        return;
                     end if;

                  elsif Name = "--prompt-file" then
                     Bounded_Value (Flag_Prompt_File, Result.Prompt_Path, Good);
                     if not Good then
                        return;
                     end if;
                     if Result.Prompt_Kind /= Prompt_Unset then
                        Fail (E.CLI_Conflicting_Prompt_Sources, Name);
                        return;
                     end if;
                     Result.Prompt_Kind := Prompt_File;

                  elsif Name = "--prompt-parts" then
                     Mark (Flag_Prompt_Parts, Name, Good);
                     if not Good then
                        return;
                     end if;
                     if Result.Prompt_Kind /= Prompt_Unset then
                        Fail (E.CLI_Conflicting_Prompt_Sources, Name);
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Result.Prompt_Parts_Text, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Prompt_Kind := Prompt_Parts;

                  elsif Name = "--interactive" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     if Result.Prompt_Kind not in Prompt_Unset | Prompt_Interactive
                     then
                        Fail (E.CLI_Conflicting_Prompt_Sources, Name);
                        return;
                     end if;
                     Result.Prompt_Kind := Prompt_Interactive;

                  elsif Name = "--agent" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Result.Agent := True;

                  elsif Name = "--max-steps" then
                     Natural_Value (Flag_Max_Steps, 1, 1_000,
                                    Result.Max_Steps, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--max-retries" then
                     Natural_Value (Flag_Max_Retries, 0, 1_000,
                                    Result.Max_Retries, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--max-total-tokens" then
                     Natural_Value (Flag_Max_Total_Tokens, 0, 100_000_000,
                                    Result.Max_Total_Tokens, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--delegate-depth" then
                     Natural_Value (Flag_Delegate_Depth, 0, 8,
                                    Result.Delegate_Depth, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--max-parallel" then
                     Natural_Value (Flag_Max_Parallel, 1, 64,
                                    Result.Max_Parallel, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--confirm-tools" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Result.Confirm_Tools := True;

                  elsif Name = "--deny-tool" then
                     --  Repeatable: each names a tool the run refuses.
                     if Result.Deny_Tool_Count = Max_Guards then
                        Fail (E.CLI_Option_Out_Of_Range, Name);
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Held, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Deny_Tool_Count := Result.Deny_Tool_Count + 1;
                     Result.Deny_Tools (Result.Deny_Tool_Count) :=
                       Kept (Name, Held.all);
                     Free_Text (Held);

                  elsif Name = "--deny-arg" then
                     --  Repeatable: a call whose arguments contain one of
                     --  these is refused.
                     if Result.Deny_Arg_Count = Max_Guards then
                        Fail (E.CLI_Option_Out_Of_Range, Name);
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Held, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Deny_Arg_Count := Result.Deny_Arg_Count + 1;
                     Result.Deny_Args (Result.Deny_Arg_Count) :=
                       Kept (Name, Held.all);
                     Free_Text (Held);

                  elsif Name = "--compact" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Result.Compact := True;

                  elsif Name = "--continue" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Result.Continue_Last := True;

                  elsif Name = "--output-json" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Result.Output_Json := True;

                  elsif Name = "--resume" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Result.Resume := True;

                  elsif Name = "--repack" then
                     declare
                        Asked : T.Bounded;
                        Found : Boolean := False;
                     begin
                        Bounded_Value (Flag_Repack, Asked, Good);
                        if not Good then
                           return;
                        end if;

                        for Mode in Model_Runner.Llama.Repack_Mode loop
                           if Model_Runner.Llama.Repack_Name (Mode)
                             = T.To_String (Asked)
                           then
                              Result.Repack := Mode;
                              Result.Repack_Asked := True;
                              Found := True;
                           end if;
                        end loop;

                        --  Named against the modes this build has, and
                        --  refused by name otherwise, which is the answer
                        --  --backend and --chat-template already give.
                        if not Found then
                           Fail (E.CLI_Invalid_Option_Value, Name,
                                 T.To_String (Asked));
                           return;
                        end if;
                     end;

                  elsif Name = "--arith" then
                     declare
                        Asked : T.Bounded;
                        Found : Boolean := False;
                     begin
                        Bounded_Value (Flag_Arithmetic, Asked, Good);
                        if not Good then
                           return;
                        end if;

                        for Mode in Model_Runner.Llama.Arithmetic_Mode loop
                           if Model_Runner.Llama.Arithmetic_Name (Mode)
                             = T.To_String (Asked)
                           then
                              Result.Arithmetic := Mode;
                              Result.Arithmetic_Set := True;
                              Found := True;
                           end if;
                        end loop;

                        if not Found then
                           Fail (E.CLI_Invalid_Option_Value, Name,
                                 T.To_String (Asked));
                           return;
                        end if;
                     end;

                  elsif Name = "--kv-cache" then
                     declare
                        Asked : T.Bounded;
                        Found : Boolean := False;
                     begin
                        Bounded_Value (Flag_Cache, Asked, Good);
                        if not Good then
                           return;
                        end if;

                        for Mode in Model_Runner.Llama.Cache_Precision loop
                           if Model_Runner.Llama.Cache_Name (Mode)
                             = T.To_String (Asked)
                           then
                              Result.Cache := Mode;
                              Result.Cache_Asked := True;
                              Found := True;
                           end if;
                        end loop;

                        if T.To_String (Asked) = Fit_Name
                          and then Result.Kind = Command_Run
                        then
                           Result.Cache := Model_Runner.Llama.Halved;
                           Result.Cache_Asked := True;
                           Result.Cache_Fit := True;
                           Found := True;
                        end if;

                        if not Found then
                           Fail (E.CLI_Invalid_Option_Value, Name,
                                 T.To_String (Asked));
                           return;
                        end if;
                     end;

                  elsif Name = "--kv-values" then
                     declare
                        Asked : T.Bounded;
                     begin
                        Bounded_Value (Flag_Values, Asked, Good);
                        if not Good then
                           return;
                        end if;

                        if T.To_String (Asked)
                             = Model_Runner.Llama.Cache_Name (Model_Runner.Llama.Eighth)
                        then
                           Result.Values := Model_Runner.Llama.Value_Eighth;
                        elsif T.To_String (Asked)
                             = Model_Runner.Llama.Cache_Name (Model_Runner.Llama.Fourth)
                        then
                           Result.Values := Model_Runner.Llama.Value_Fourth;
                        else
                           Fail (E.CLI_Invalid_Option_Value, Name,
                                 T.To_String (Asked));
                           return;
                        end if;
                     end;

                  elsif Name = "--pooling" then
                     declare
                        Asked : T.Bounded;
                        Found : Boolean := False;
                     begin
                        Bounded_Value (Flag_Pooling, Asked, Good);
                        if not Good then
                           return;
                        end if;

                        for Kind in Pooling_Kind loop
                           if Pooling_Word (Kind) = T.To_String (Asked) then
                              Result.Pooling := Kind;
                              Result.Pooling_Named := True;
                              Found := True;
                           end if;
                        end loop;

                        if not Found then
                           Fail (E.CLI_Invalid_Option_Value, Name,
                                 T.To_String (Asked));
                           return;
                        end if;
                     end;

                  elsif Name = "--paged" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Mark (Flag_Paging, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Paged := True;
                     Result.Paged_Named := True;

                  elsif Name = "--no-paged" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Mark (Flag_Paging, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Paged := False;
                     Result.Paged_Named := True;

                  elsif Name = "--no-cache" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Result.No_Cache := True;

                  elsif Name = "--no-normalize" then
                     --  One setting with --normalize: the second of the
                     --  two is refused as a repeat.
                     Mark (Flag_Normalize, Name, Good);
                     if not Good then
                        return;
                     end if;
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Result.Normalize := False;

                  elsif Name = "--normalize" then
                     --  The norm a vector is divided by, as the other
                     --  runtime's --embd-normalize names it: nought the
                     --  largest magnitude scaled to sixteen-bit integers,
                     --  two the Euclidean length, any other the p-norm.
                     Natural_Value (Flag_Normalize, 0, 16,
                                    Result.Norm_Power, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Normalize := True;
                  elsif Name = "--truncate" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Result.Truncate := True;

                  elsif Name = "--hide-reasoning" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Result.Hide_Reasoning := True;

                  elsif Name = "--raw" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Result.Raw := True;

                  --  What a model that reasons before it answers is told.
                  --  Saying neither is a third answer: the model does what
                  --  it was trained to do, which is what its template's own
                  --  test for the name being given a value is there for.
                  elsif Name = "--think" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Mark (Flag_Thinking, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Thinking := Model_Runner.Templates.Thinking_On;

                  elsif Name = "--no-think" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Mark (Flag_Thinking, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Thinking := Model_Runner.Templates.Thinking_Off;

                  --  How much it reasons, where its template takes a level:
                  --  named, and refused where the template takes none.
                  elsif Name = "--reasoning-effort" then
                     declare
                        Asked : T.Bounded;
                        Found : Boolean := False;
                     begin
                        Bounded_Value (Flag_Effort, Asked, Good);
                        if not Good then
                           return;
                        end if;
                        for Level in Model_Runner.Templates.Effort_Minimal .. Model_Runner.Templates.Effort_High loop
                           if Model_Runner.Templates.Effort_Word (Level) = T.To_String (Asked) then
                              Result.Effort := Level;
                              Found := True;
                           end if;
                        end loop;
                        if not Found then
                           Fail (E.CLI_Invalid_Option_Value, Name, T.To_String (Asked));
                           return;
                        end if;
                     end;

                  --  The inference policy a harness resolved for an agent it
                  --  runs as a process of its own.
                  elsif Name = "--policy-file" then
                     Bounded_Value (Flag_Policy_File, Result.Policy_File, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--system" then
                     Mark (Flag_System, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Result.System_Text, Good);
                     if not Good then
                        return;
                     end if;
                     if Result.Has_System then
                        Fail (E.CLI_Conflicting_System_Sources, Name);
                        return;
                     end if;
                     Result.Has_System := True;

                  elsif Name = "--developer" then
                     Mark (Flag_Developer, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Result.Developer_Text, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--query" then
                     Mark (Flag_Query, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Result.Query_Text, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--system-file" then
                     Bounded_Value (Flag_System_File, Result.System_Path, Good);
                     if not Good then
                        return;
                     end if;
                     if Result.Has_System then
                        Fail (E.CLI_Conflicting_System_Sources, Name);
                        return;
                     end if;
                     Result.Has_System := True;

                  elsif Name = "--max-tokens" then
                     Natural_Value (Flag_Max_Tokens, 0, 1_000_000,
                                    Result.Max_Tokens, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Max_Tokens_Set := True;

                  elsif Name = "--context-size" then
                     Natural_Value (Flag_Context, 1, 1_048_576,
                                    Result.Context_Size, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--rope-scaling" then
                     declare
                        Chosen : Model_Runner.Text.Bounded;
                     begin
                        Bounded_Value (Flag_Rope_Scaling, Chosen, Good);
                        if not Good then
                           return;
                        end if;

                        declare
                           Named : constant String :=
                             Model_Runner.Text.To_String (Chosen);
                        begin
                           if Named /= "none"
                             and then Named /= "linear"
                             and then Named /= "yarn"
                           then
                              Fail (E.CLI_Invalid_Option_Value, Name, Named);
                              Good := False;
                              return;
                           end if;

                           Result.Rope_Scaling := Chosen;
                        end;
                     end;

                  elsif Name = "--rope-scale" then
                     Real_Value (Flag_Rope_Scale, Result.Rope_Scale, Good);
                     if not Good then
                        return;
                     end if;
                     if Result.Rope_Scale <= 0.0 then
                        Fail (E.CLI_Invalid_Option_Value, Name, "");
                        Good := False;
                        return;
                     end if;

                  elsif Name = "--rope-freq-base" then
                     Real_Value (Flag_Rope_Base, Result.Rope_Base, Good);
                     if not Good then
                        return;
                     end if;
                     if Result.Rope_Base <= 0.0 then
                        Fail (E.CLI_Invalid_Option_Value, Name, "");
                        Good := False;
                        return;
                     end if;

                  elsif Name = "--yarn-orig-context" then
                     Natural_Value (Flag_Yarn_Original, 1, 1_048_576,
                                    Result.Yarn_Original, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--yarn-attn-factor" then
                     Real_Value
                       (Flag_Yarn_Attention, Result.Yarn_Attention, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--yarn-beta-fast" then
                     Real_Value
                       (Flag_Yarn_Beta_Fast, Result.Yarn_Beta_Fast, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--yarn-beta-slow" then
                     Real_Value
                       (Flag_Yarn_Beta_Slow, Result.Yarn_Beta_Slow, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--backend" then
                     declare
                        Chosen : Model_Runner.Text.Bounded;
                        Found  : Boolean := False;
                     begin
                        Bounded_Value (Flag_Backend, Chosen, Good);
                        if not Good then
                           return;
                        end if;

                        --  Matched against the backends this build has,
                        --  rather than a list written here that would go
                        --  stale the first time one was added.
                        for Kind in Model_Runner.Backend.Backend_Kind loop
                           if Model_Runner.Backend.Backend_Name (Kind)
                             = Model_Runner.Text.To_String (Chosen)
                           then
                              Result.Backend := Kind;
                              Result.Backend_Set := True;
                              Found := True;
                           end if;
                        end loop;

                        if Found and then not Has_Backend (Result.Kind, Result.Backend) then
                           Fail (E.CLI_Invalid_Option_Value, Name, Model_Runner.Text.To_String (Chosen));
                           return;
                        end if;

                        if not Found then
                           Status := E.Make (E.Backend_Unknown);
                           E.Add_Text
                             (Status, "value",
                              Model_Runner.Text.To_String (Chosen),
                              E.Param_Identifier);
                           Good := False;
                           return;
                        end if;
                     end;

                  elsif Name = "--threads" then
                     Natural_Value (Flag_Threads, 0, 64, Result.Threads, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--batch-size" then
                     Natural_Value (Flag_Batch, 1, 4096,
                                    Result.Batch_Size, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--temperature" then
                     Result.Sampling_Given (Model_Runner.Sampling.Temp) := True;
                     Real_Value (Flag_Temperature, Result.Sampling.Temperature,
                                 Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--top-k" then
                     Result.Sampling_Given (Model_Runner.Sampling.Top_K) := True;
                     Natural_Value (Flag_Top_K, 0, 1_000_000,
                                    Result.Sampling.Top_K, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--top-p" then
                     Result.Sampling_Given (Model_Runner.Sampling.Top_P) := True;
                     Real_Value (Flag_Top_P, Result.Sampling.Top_P, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--min-p" then
                     Result.Sampling_Given (Model_Runner.Sampling.Min_P) := True;
                     Real_Value (Flag_Min_P, Result.Sampling.Min_P, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--top-a" then
                     Real_Value (Flag_Top_A, Result.Sampling.Top_A, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--typical" then
                     Real_Value (Flag_Typical, Result.Sampling.Typical_P,
                                 Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--tail-free" then
                     Real_Value (Flag_Tail_Free, Result.Sampling.Tail_Free,
                                 Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--xtc-probability" then
                     Result.Sampling_Given (Model_Runner.Sampling.XTC_Probability) := True;
                     Real_Value (Flag_XTC_Probability,
                                 Result.Sampling.XTC_Probability, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--xtc-threshold" then
                     Result.Sampling_Given (Model_Runner.Sampling.XTC_Threshold) := True;
                     Real_Value (Flag_XTC_Threshold,
                                 Result.Sampling.XTC_Threshold, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--dry-multiplier" then
                     Real_Value (Flag_DRY_Multiplier,
                                 Result.Sampling.DRY_Multiplier, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--dry-base" then
                     Real_Value (Flag_DRY_Base, Result.Sampling.DRY_Base,
                                 Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--dry-allowed-length" then
                     Natural_Value (Flag_DRY_Allowed, 0, 64,
                                    Result.Sampling.DRY_Allowed_Length, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--mirostat" then
                     Result.Sampling_Given (Model_Runner.Sampling.Mirostat) := True;
                     Natural_Value (Flag_Mirostat, 0, 2,
                                    Result.Sampling.Mirostat, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--mirostat-tau" then
                     Result.Sampling_Given (Model_Runner.Sampling.Mirostat_Tau) := True;
                     Real_Value (Flag_Mirostat_Tau,
                                 Result.Sampling.Mirostat_Tau, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--mirostat-eta" then
                     Result.Sampling_Given (Model_Runner.Sampling.Mirostat_Eta) := True;
                     Real_Value (Flag_Mirostat_Eta,
                                 Result.Sampling.Mirostat_Eta, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--chat-template" then
                     Bounded_Value
                       (Flag_Chat_Template, Result.Chat_Template, Good);
                     if not Good then
                        return;
                     end if;

                     --  Matched against the formats this build carries,
                     --  and refused by name when it has none -- the same
                     --  answer --backend gives, for the same question. It
                     --  said "invalid value for --chat-template" before,
                     --  which is true of any bad value and tells a reader
                     --  nothing about what this build has.
                     declare
                        Asked : constant String :=
                          Model_Runner.Text.To_String (Result.Chat_Template);
                        Found : Boolean := False;
                     begin
                        for Format in Model_Runner.Templates.Chat_Format loop
                           if Model_Runner.Templates.Format_Name (Format)
                             = Asked
                           then
                              Found := True;
                           end if;
                        end loop;

                        if not Found then
                           Status := E.Make (E.Template_Unknown_Format);
                           E.Add_Text
                             (Status, "value", Asked, E.Param_Identifier);
                           Good := False;
                           return;
                        end if;
                     end;

                  elsif Name = "--logprobs-file" then
                     Bounded_Value
                       (Flag_Logprobs_File, Result.Logprobs_Path, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--chat-template-file" then
                     Bounded_Value
                       (Flag_Chat_Template_File, Result.Chat_Template_Path,
                        Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--delegate-system-file" then
                     Bounded_Value
                       (Flag_Delegate_System_File,
                        Result.Delegate_System_Path, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--repeat-penalty" then
                     Result.Sampling_Given (Model_Runner.Sampling.Penalty_Repeat) := True;
                     Real_Value (Flag_Repeat_Penalty,
                                 Result.Sampling.Repeat_Penalty, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--frequency-penalty" then
                     Real_Value (Flag_Frequency_Penalty,
                                 Result.Sampling.Frequency_Penalty, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--presence-penalty" then
                     Real_Value (Flag_Presence_Penalty,
                                 Result.Sampling.Presence_Penalty, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--repeat-window" then
                     Result.Sampling_Given (Model_Runner.Sampling.Penalty_Last_N) := True;
                     Natural_Value (Flag_Repeat_Window, 0, 1_000_000,
                                    Result.Sampling.Repeat_Window, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--seed" then
                     declare
                        Number : Interfaces.Unsigned_64;
                        Parsed : Boolean;
                     begin
                        Mark (Flag_Seed, Name, Good);
                        if not Good then
                           return;
                        end if;
                        Take_Value (Name, Value_Present, Value_First, Argument,
                                    Held, Good);
                        if not Good then
                           return;
                        end if;
                        To_Unsigned (Held.all, Number, Parsed);
                        if not Parsed then
                           Fail (E.CLI_Invalid_Option_Value, Name, Held.all);
                           Free_Text (Held);
                           return;
                        end if;
                        Result.Seed := Number;
                        Result.Has_Seed := True;
                        Free_Text (Held);
                     end;

                  elsif Name = "--stop" then
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Held, Good);
                     if not Good then
                        return;
                     end if;
                     if Result.Stop_Count >= Result.Stop_Strings'Length then
                        Fail (E.CLI_Option_Out_Of_Range, Name);
                        Free_Text (Held);
                        return;
                     end if;
                     Result.Stop_Count := Result.Stop_Count + 1;
                     Result.Stop_Strings (Result.Stop_Count) :=
                       Kept (Name, Held.all);
                     Free_Text (Held);

                  elsif Name = "--stop-token" then
                     declare
                        Number : Long_Long_Integer;
                        Parsed : Boolean;
                     begin
                        Take_Value (Name, Value_Present, Value_First, Argument,
                                    Held, Good);
                        if not Good then
                           return;
                        end if;
                        To_Number (Held.all, Number, Parsed);
                        --  A token is an identifier a vocabulary can hold:
                        --  past that, the run ended on a conversion error.
                        if not Parsed or else Number < 0
                          or else Number > Long_Long_Integer (Integer'Last)
                        then
                           Fail (E.CLI_Invalid_Option_Value, Name, Held.all);
                           Free_Text (Held);
                           return;
                        end if;
                        if Result.Stop_Token_Count >= Result.Stop_Tokens'Length
                        then
                           Fail (E.CLI_Option_Out_Of_Range, Name);
                           Free_Text (Held);
                           return;
                        end if;
                        Result.Stop_Token_Count := Result.Stop_Token_Count + 1;
                        Result.Stop_Tokens (Result.Stop_Token_Count) := Number;
                        Free_Text (Held);
                     end;

                  elsif Name = "--draft-model" then
                     Mark (Flag_Draft_Model, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Held, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Draft_Path := Kept (Name, Held.all);
                     Free_Text (Held);

                  elsif Name = "--out" then
                     Mark (Flag_Picture_Out, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument, Held, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Image_Out := Kept (Name, Held.all);
                     Free_Text (Held);

                  elsif Name = "--text-encoder" then
                     Mark (Flag_Text_Encoder, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument, Held, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Text_Encoder_Path := Kept (Name, Held.all);
                     Free_Text (Held);

                  elsif Name = "--negative" then
                     Mark (Flag_Negative, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument, Held, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Image_Negative := Kept (Name, Held.all);
                     Free_Text (Held);

                  elsif Name = "--cfg" then
                     declare
                        Scale : Model_Runner.Numerics.Real;
                     begin
                        Real_Value (Flag_Guidance, Scale, Good);
                        if not Good then
                           return;
                        end if;
                        if Scale < 1.0 or else Scale > 30.0 then
                           Fail (E.CLI_Option_Out_Of_Range, Name);
                           return;
                        end if;
                        Result.Image_Guidance := Scale;
                     end;

                  elsif Name = "--init-image" then
                     Mark (Flag_Init_Image, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument, Held, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Image_Init := Kept (Name, Held.all);
                     Free_Text (Held);

                  elsif Name = "--ref-image" then
                     --  Several, in order: an edit beside each.
                     if Result.Image_Ref_Count = Max_References then
                        Fail (E.CLI_Option_Out_Of_Range, Name);
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument, Held, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Image_Ref_Count := Result.Image_Ref_Count + 1;
                     Result.Image_Refs (Result.Image_Ref_Count) := Kept (Name, Held.all);
                     Free_Text (Held);

                  elsif Name = "--strength" then
                     declare
                        Share : Model_Runner.Numerics.Real;
                     begin
                        Real_Value (Flag_Strength, Share, Good);
                        if not Good then
                           return;
                        end if;
                        if Share <= 0.0 or else Share > 1.0 then
                           Fail (E.CLI_Option_Out_Of_Range, Name);
                           return;
                        end if;
                        Result.Image_Strength := Share;
                        Result.Image_Strength_Set := True;
                     end;

                  elsif Name = "--turbo" then
                     No_Value (Name, Value_Present, Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Mark (Flag_Turbo, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Image_Turbo := True;

                  elsif Name = "--vae" then
                     Mark (Flag_VAE, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument, Held, Good);
                     if not Good then
                        return;
                     end if;
                     Result.VAE_Path := Kept (Name, Held.all);
                     Free_Text (Held);

                  elsif Name = "--count" then
                     declare
                        Count : Natural;
                     begin
                        Natural_Value (Flag_Picture_Count, 1, 100, Count, Good);
                        if not Good then
                           return;
                        end if;
                        Result.Image_Count := Count;
                     end;

                  elsif Name = "--steps" then
                     declare
                        Count : Natural;
                     begin
                        Natural_Value (Flag_Picture_Steps, 1, 1_000, Count, Good);
                        if not Good then
                           return;
                        end if;
                        Result.Image_Steps := Count;
                        Result.Image_Steps_Set := True;
                     end;

                  elsif Name = "--size" then
                     --  WIDTHxHEIGHT, each a whole number of the latent's
                     --  sixteen pixels.
                     Mark (Flag_Picture_Size, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument, Held, Good);
                     if not Good then
                        return;
                     end if;
                     declare
                        Value : constant String := Held.all;
                        Cross : Natural := 0;
                        Wide, High : Interfaces.Unsigned_64;
                        Wide_Read, High_Read : Boolean := False;
                     begin
                        for Index in Value'Range loop
                           if Value (Index) = 'x' and then Cross = 0 then
                              Cross := Index;
                           end if;
                        end loop;
                        if Cross > Value'First and then Cross < Value'Last then
                           To_Unsigned (Value (Value'First .. Cross - 1), Wide, Wide_Read);
                           To_Unsigned (Value (Cross + 1 .. Value'Last), High, High_Read);
                        end if;
                        if not Wide_Read or else not High_Read then
                           Fail (E.CLI_Invalid_Option_Value, Name, Value);
                           Free_Text (Held);
                           return;
                        end if;
                        if Wide < 16 or else High < 16 or else Wide > 4096 or else High > 4096
                          or else Wide mod 16 /= 0 or else High mod 16 /= 0
                        then
                           Fail (E.CLI_Option_Out_Of_Range, Name, Value);
                           Free_Text (Held);
                           return;
                        end if;
                        Result.Image_Width := Positive (Wide);
                        Result.Image_Height := Positive (High);
                        Result.Picture_Size_Set := True;
                     end;
                     Free_Text (Held);

                  elsif Name = "--mmproj" then
                     Mark (Flag_Projector, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Held, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Projector_Path := Kept (Name, Held.all);
                     Free_Text (Held);

                  elsif Name = "--speech-model" then
                     Mark (Flag_Speech_Model, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument, Held, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Speech_Model_Path := Kept (Name, Held.all);
                     Free_Text (Held);

                  elsif Name = "--speech-language" then
                     Mark (Flag_Speech_Language, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument, Held, Good);
                     if not Good then
                        return;
                     end if;
                     --  "auto", or a language's code as Whisper writes
                     --  it: two or three letters. Whether the model has
                     --  it is asked of the model.
                     if Held.all /= "auto"
                       and then (Held.all'Length not in 2 .. 3
                                 or else (for some C of Held.all => C not in 'a' .. 'z'))
                     then
                        Fail (E.CLI_Invalid_Option_Value, Name, Held.all);
                        Free_Text (Held);
                        return;
                     end if;
                     Result.Speech_Language := Kept (Name, (if Held.all = "auto" then "" else Held.all));
                     Free_Text (Held);

                  elsif Name = "--speech-device" then
                     Mark (Flag_Speech_Device, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument, Held, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Speech_Device := Kept (Name, (if Held.all = "default" then "" else Held.all));
                     Free_Text (Held);

                  elsif Name = "--speech-max-seconds" then
                     Natural_Value (Flag_Speech_Max_Seconds, 1, 3_600, Result.Speech_Max_Seconds, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Speech_Max_Seconds_Set := True;

                  elsif Name = "--speech-keep-loaded" or else Name = "--no-speech-keep-loaded" then
                     No_Value (Name, Value_Present, Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Mark (Flag_Speech_Keep_Loaded, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Speech_Keep_Loaded := Name (Name'First .. Name'First + 4) /= "--no-";

                  elsif Name = "--speech-enabled" or else Name = "--no-speech-enabled" then
                     No_Value (Name, Value_Present, Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Mark (Flag_Speech_Enabled, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Speech_Enabled := Name (Name'First .. Name'First + 4) /= "--no-";

                  elsif Name = "--speech-timestamps" then
                     No_Value (Name, Value_Present, Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Mark (Flag_Speech_Timestamps, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Speech_Timestamps := True;

                  elsif Name = "--speech-word-timestamps" then
                     No_Value (Name, Value_Present, Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Mark (Flag_Speech_Words, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Speech_Word_Timestamps := True;

                  elsif Name = "--speech-detect-from-window" then
                     No_Value (Name, Value_Present, Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Mark (Flag_Speech_Detect, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Speech_Detect_From_Window := True;

                  elsif Name = "--speech-translate" then
                     No_Value (Name, Value_Present, Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Mark (Flag_Speech_Translate, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Speech_Translate := True;

                  elsif Name = "--speech-initial-prompt" then
                     Mark (Flag_Speech_Prompt, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument, Held, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Speech_Initial_Prompt := Kept (Name, Held.all);
                     Free_Text (Held);

                  elsif Name = "--speech-shortcut" then
                     Mark (Flag_Speech_Shortcut, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument, Held, Good);
                     if not Good then
                        return;
                     end if;
                     --  Ctrl and a letter the line editor does not already
                     --  take: not a, b, c, d, e, f, k, l, n, p, u, w, nor
                     --  h, i, j, m (backspace, tab, the two line ends), nor
                     --  q and s, which a terminal may keep for flow control.
                     if Held.all'Length = 6
                       and then Held.all (Held.all'First .. Held.all'First + 4) = "ctrl-"
                       and then Held.all (Held.all'Last) in 'g' | 'o' | 'r' | 't' | 'v' | 'x' | 'y' | 'z'
                     then
                        Result.Speech_Shortcut := Character'Val
                          (Character'Pos (Held.all (Held.all'Last)) - Character'Pos ('a') + 1);
                     else
                        Fail (E.CLI_Invalid_Option_Value, Name, Held.all);
                        Free_Text (Held);
                        return;
                     end if;
                     Free_Text (Held);

                  elsif Name = "--pan-and-scan" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Result.Pan_And_Scan := True;

                  elsif Name = "--embed-model" then
                     Mark (Flag_Embed_Model, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Held, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Embed_Model_Path := Kept (Name, Held.all);
                     Free_Text (Held);

                  elsif Name = "--memory-file" then
                     Mark (Flag_Memory_File, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Held, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Memory_File_Path := Kept (Name, Held.all);
                     Free_Text (Held);

                  elsif Name = "--trace-file" then
                     Mark (Flag_Trace_File, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Held, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Trace_File_Path := Kept (Name, Held.all);
                     Free_Text (Held);

                  elsif Name = "--checkpoint-file" then
                     Mark (Flag_Checkpoint_File, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Held, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Checkpoint_File_Path := Kept (Name, Held.all);
                     Free_Text (Held);

                  elsif Name = "--draft-lookup" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Result.Draft_Lookup := True;

                  elsif Name = "--draft-ngram" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Result.Draft_Ngram := True;
                     Result.Draft_Lookup := True;

                  elsif Name = "--loop-retry" then
                     Mark (Flag_Loop_Retry, Name, Good);
                     if not Good then
                        return;
                     end if;
                     No_Value (Name, Value_Present, Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Result.Loop_Retry := True;

                  elsif Name = "--draft-tokens" then
                     Natural_Value (Flag_Draft_Tokens, 0, 64,
                                    Result.Draft_Tokens, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Draft_Tokens_Set := not Result.Adaptive_Draft;

                  elsif Name = "--context-shift" then
                     Natural_Value (Flag_Context_Shift, 0, 100_000,
                                    Result.Context_Shift, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--context-keep" then
                     Natural_Value (Flag_Context_Keep, 0, 100_000,
                                    Result.Context_Keep, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--logprobs" then
                     declare
                        Number : Long_Long_Integer;
                        Parsed : Boolean;
                     begin
                        Mark (Flag_Logprobs, Name, Good);
                        if not Good then
                           return;
                        end if;
                        Take_Value (Name, Value_Present, Value_First, Argument,
                                    Held, Good);
                        if not Good then
                           return;
                        end if;
                        To_Number (Held.all, Number, Parsed);
                        if not Parsed or else Number < 0
                          or else Number
                                  > Long_Long_Integer
                                      (Model_Runner.Sampling.Max_Alternatives)
                        then
                           Fail (E.CLI_Invalid_Option_Value, Name, Held.all);
                           Free_Text (Held);
                           return;
                        end if;
                        Result.Logprobs := Natural (Number);
                        Free_Text (Held);
                     end;

                  elsif Name = "--logit-bias" then
                     --  TOKEN=AMOUNT, repeatable. One argument rather than
                     --  two, because the pair is one statement: a token
                     --  without its amount and an amount without its token
                     --  are both nothing, and two options would let a caller
                     --  write one of each.
                     declare
                        Number : Long_Long_Integer;
                        Amount : Model_Runner.Numerics.Real;
                        Parsed : Boolean;
                     begin
                        Take_Value (Name, Value_Present, Value_First, Argument,
                                    Held, Good);
                        if not Good then
                           return;
                        end if;

                        declare
                           Text_Held : constant String := Held.all;
                           Split     : Natural := 0;
                        begin
                           for Index in Text_Held'Range loop
                              if Text_Held (Index) = '=' then
                                 Split := Index;
                                 exit;
                              end if;
                           end loop;

                           if Split = 0
                             or else Split = Text_Held'First
                             or else Split = Text_Held'Last
                           then
                              Fail (E.CLI_Invalid_Option_Value, Name,
                                    Text_Held);
                              Free_Text (Held);
                              return;
                           end if;

                           To_Number
                             (Text_Held (Text_Held'First .. Split - 1),
                              Number, Parsed);
                           if not Parsed or else Number < 0
                             or else Number > Long_Long_Integer (Integer'Last)
                           then
                              Fail (E.CLI_Invalid_Option_Value, Name,
                                    Text_Held);
                              Free_Text (Held);
                              return;
                           end if;

                           To_Real
                             (Text_Held (Split + 1 .. Text_Held'Last),
                              Amount, Parsed);
                           if not Parsed then
                              Fail (E.CLI_Invalid_Option_Value, Name,
                                    Text_Held);
                              Free_Text (Held);
                              return;
                           end if;
                        end;

                        if Result.Bias_Count >= Result.Bias_Tokens'Length then
                           Fail (E.CLI_Option_Out_Of_Range, Name);
                           Free_Text (Held);
                           return;
                        end if;

                        Result.Bias_Count := Result.Bias_Count + 1;
                        Result.Bias_Tokens (Result.Bias_Count) := Number;
                        Result.Bias_Amounts (Result.Bias_Count) := Amount;
                        Free_Text (Held);
                     end;

                  elsif Name = "--memory-limit" then
                     declare
                        Parsed : Boolean;
                     begin
                        Mark (Flag_Memory, Name, Good);
                        if not Good then
                           return;
                        end if;
                        Take_Value (Name, Value_Present, Value_First, Argument,
                                    Held, Good);
                        if not Good then
                           return;
                        end if;
                        To_Bytes (Held.all, Result.Memory_Limit, Parsed);
                        if not Parsed then
                           Fail (E.CLI_Invalid_Option_Value, Name, Held.all);
                           Free_Text (Held);
                           return;
                        end if;
                        Free_Text (Held);
                     end;

                  elsif Name = "--device-memory" then
                     declare
                        Parsed : Boolean;
                     begin
                        Mark (Flag_Device_Memory, Name, Good);
                        if not Good then
                           return;
                        end if;
                        Take_Value (Name, Value_Present, Value_First, Argument,
                                    Held, Good);
                        if not Good then
                           return;
                        end if;
                        To_Bytes (Held.all, Result.Device_Memory, Parsed);
                        if not Parsed then
                           Fail (E.CLI_Invalid_Option_Value, Name, Held.all);
                           Free_Text (Held);
                           return;
                        end if;

                        --  None of the device's own memory for the weights,
                        --  which is not a refusal but an instruction: read
                        --  them where they lie. It holds the model once
                        --  instead of twice and runs slower, and both halves
                        --  of that are measured in the README.
                        Result.Device_Share := Result.Device_Memory = 0;
                        Result.Device_Memory_Set := True;
                        Free_Text (Held);
                     end;

                  elsif Name = "--expert-cache" then
                     declare
                        Parsed : Boolean;
                     begin
                        Mark (Flag_Expert_Cache, Name, Good);
                        if not Good then
                           return;
                        end if;
                        Take_Value (Name, Value_Present, Value_First, Argument,
                                    Held, Good);
                        if not Good then
                           return;
                        end if;
                        To_Bytes (Held.all, Result.Expert_Cache, Parsed);
                        if not Parsed then
                           Fail (E.CLI_Invalid_Option_Value, Name, Held.all);
                           Free_Text (Held);
                           return;
                        end if;
                        Result.Expert_Cache_Set := True;
                        Free_Text (Held);
                     end;

                  elsif Name = "--device" then
                     declare
                        Chosen : Long_Long_Integer;
                        Parsed : Boolean;
                     begin
                        Mark (Flag_Device_Index, Name, Good);
                        if not Good then
                           return;
                        end if;
                        Take_Value (Name, Value_Present, Value_First, Argument,
                                    Held, Good);
                        if not Good then
                           return;
                        end if;

                        To_Number (Held.all, Chosen, Parsed);

                        --  Counting from one, and no further than the most
                        --  devices this build will enumerate. A number past
                        --  that is refused here rather than at the device,
                        --  where the answer would be "no device" and the
                        --  reason would be lost.
                        if not Parsed or else Chosen < 1
                          or else Chosen > 8
                        then
                           Fail (E.CLI_Invalid_Option_Value, Name, Held.all);
                           Free_Text (Held);
                           return;
                        end if;

                        Result.Device_Index := Positive (Chosen);
                        Result.Device_Index_Set := True;
                        Free_Text (Held);
                     end;

                  elsif Name = "--device-tuning" then
                     Mark (Flag_Device_Tuning, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Held, Good);
                     if not Good then
                        return;
                     end if;
                     if Held.all'Length = 0 then
                        Fail (E.CLI_Invalid_Option_Value, Name, Held.all);
                        Free_Text (Held);
                        return;
                     end if;
                     Result.Device_Tuning := Kept (Name, Held.all);
                     Result.Device_Tuning_Set := True;
                     Free_Text (Held);

                  elsif Name = "--device-patience" then
                     declare
                        Seconds : Long_Long_Integer;
                        Parsed  : Boolean;
                     begin
                        Mark (Flag_Device_Patience, Name, Good);
                        if not Good then
                           return;
                        end if;
                        Take_Value (Name, Value_Present, Value_First, Argument,
                                    Held, Good);
                        if not Good then
                           return;
                        end if;

                        To_Number (Held.all, Seconds, Parsed);

                        --  A whole number of seconds, and at least one. Zero
                        --  would be a device given up on before it began,
                        --  which is a thing the engine can do and not a
                        --  thing anybody wants from a command line.
                        if not Parsed or else Seconds < 1
                          or else Seconds > 3_600
                        then
                           Fail (E.CLI_Invalid_Option_Value, Name, Held.all);
                           Free_Text (Held);
                           return;
                        end if;

                        Result.Device_Patience := Duration (Seconds);
                        Result.Device_Patience_Set := True;
                        Free_Text (Held);
                     end;

                  elsif Name = "--mmap" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Mark (Flag_Mapping, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Mapping := Files.Mapping_Required;

                  elsif Name = "--no-mmap" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Mark (Flag_Mapping, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Mapping := Files.Mapping_Disabled;

                  elsif Name = "--quiet" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Mark (Flag_Verbosity, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Level := Quiet;

                  elsif Name = "--verbose" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Mark (Flag_Verbosity, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Level := Verbose;

                  elsif Name = "--show-stats" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Mark (Flag_Stats, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Show_Stats := True;
                     Result.Stats_Set := True;

                  elsif Name = "--no-stats" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Mark (Flag_Stats, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Result.Show_Stats := False;
                     Result.Stats_Set := True;

                  elsif Name = "--locale" then
                     Bounded_Value (Flag_Locale, Result.Locale, Good);
                     if not Good then
                        return;
                     end if;

                  elsif Name = "--color" then
                     Mark (Flag_Color, Name, Good);
                     if not Good then
                        return;
                     end if;
                     Take_Value (Name, Value_Present, Value_First, Argument,
                                 Held, Good);
                     if not Good then
                        return;
                     end if;
                     --  Matched against the modes this build has. The list
                     --  the message offers comes from the same place, so a
                     --  mode added is offered and one removed is not.
                     declare
                        Found : Boolean := False;
                     begin
                        for Mode in Color_Mode loop
                           if Color_Name (Mode) = Held.all then
                              Result.Color := Mode;
                              Found := True;
                           end if;
                        end loop;

                        if not Found then
                           Fail (E.CLI_Invalid_Color_Mode, Name, Held.all);
                           E.Add_Text
                             (Status, "expected", Color_Names,
                              E.Param_Identifier);
                           Free_Text (Held);
                           return;
                        end if;
                     end;
                     Free_Text (Held);

                  elsif Name = "--metadata" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Result.Show_Metadata := True;

                  elsif Name = "--tensors" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Result.Show_Tensors := True;

                  elsif Name = "--validate" then
                     No_Value (Name, Value_Present,
                               Argument (Value_First .. Argument'Last), Good);
                     if not Good then
                        return;
                     end if;
                     Result.Validate_Only := True;

                  else
                     Fail (E.CLI_Unknown_Option, Name);
                     return;
                  end if;
               end;

            else
               --  Operands: the command name, then the model path or the help
               --  topic.
               Operands := Operands + 1;

               if Operands = 1 and then Result.Kind = Command_None then
                  if Argument = "run" then
                     Result.Kind := Command_Run;
                  elsif Argument = "embed" then
                     Result.Kind := Command_Embed;
                  elsif Argument = "image" then
                     Result.Kind := Command_Image;
                  elsif Argument = "transcribe" then
                     Result.Kind := Command_Transcribe;
                  elsif Argument = "inspect" then
                     Result.Kind := Command_Inspect;
                  elsif Argument = "models" then
                     Result.Kind := Command_Models;
                  elsif Argument = "help" then
                     Result.Kind := Command_Help;
                  elsif Argument = "version" then
                     Result.Kind := Command_Version;
                  else
                     Fail (E.CLI_Unknown_Command, "", Argument);
                     return;
                  end if;

               elsif Operands = 2 and then Result.Kind = Command_Models then
                  if Argument = "remove" or else Argument = "rm" then
                     Result.Models_Remove := True;
                  elsif Argument = "list" then
                     null;
                  else
                     Fail (E.CLI_Unexpected_Operand, "", Argument);
                     return;
                  end if;

               elsif Operands = 3
                 and then Result.Kind = Command_Models
                 and then Result.Models_Remove
               then
                  --  models remove NAME: the model to delete.
                  Result.Model_Path := Kept ("", Argument);

               elsif Operands = 2 then
                  case Result.Kind is
                     when Command_Run | Command_Embed | Command_Image | Command_Inspect =>
                        Result.Model_Path := Kept ("", Argument);
                     when Command_Transcribe =>
                        --  The recording, not a model: the model is
                        --  --speech-model's.
                        Result.Audio_Path := Kept ("", Argument);
                     when Command_Help =>
                        --  A topic is a command name. `help inspekt` used
                        --  to print the general help and exit successfully,
                        --  so a reader who mistyped a topic was answered a
                        --  question they had not asked and told nothing --
                        --  while the same word as a command was refused by
                        --  name.
                        if Command_Of (Argument) = Command_None then
                           Fail (E.CLI_Unknown_Command, "", Argument);
                           return;
                        end if;
                        Result.Help_Topic := Kept ("", Argument);
                     when others =>
                        Fail (E.CLI_Unexpected_Operand, "", Argument);
                        return;
                  end case;

               else
                  Fail (E.CLI_Unexpected_Operand, "", Argument);
                  return;
               end if;
            end if;
         end;

         Index := Index + 1;
      end loop;

      if Result.Loop_Retry
        and then (not Result.Output_Json or else Result.Prompt_Kind in Prompt_Unset | Prompt_Interactive
                  or else Result.Logprobs > 0 or else not T.Is_Empty (Result.Logprobs_Path))
      then
         Status := E.Make (E.CLI_Option_Combination);
         E.Add_Text (Status, "option", "--loop-retry", E.Param_Identifier);
         E.Add_Text (Status, "other", "requires --output-json with a prompt and no logprobs", E.Param_Identifier);
         return;
      end if;
      --  One JSON object a reply is a single run's; the agent's loop says
      --  its calls as it goes, and is not one reply.
      if Result.Output_Json and then Result.Agent then
         Status := E.Make (E.CLI_Option_Combination);
         E.Add_Text (Status, "option", "--output-json", E.Param_Identifier);
         E.Add_Text (Status, "other", "--agent", E.Param_Identifier);
         return;
      end if;

      --  Taking up a kept conversation is a session, with no word for it:
      --  model_runner --continue.
      if Result.Kind = Command_None and then (Result.Continue_Last or else Result.Resume) then
         Result.Kind := Command_Run;
      end if;

      if Result.Kind = Command_None then
         Status := E.Make (E.CLI_Missing_Command);
         return;
      end if;

      --  An option this command does not take is a usage error, not a
      --  setting to ignore. Every option used to reach every command:
      --  `inspect m.gguf --temperature 0.5 --interactive` ran the inspection
      --  and said nothing, so on a command documenting five options and
      --  accepting thirty-seven a typo and a setting looked alike.
      for Index in Registry'Range loop
         --  Asked through Accepts rather than read off the row, so that
         --  the question a caller can ask and the question the parser asks
         --  are the same question.
         if Typed (Index)
           and then not Accepts (Result.Kind, Registry (Index).Name.all)
         then
            Status := E.Make (E.CLI_Option_Not_For_Command);
            E.Add_Text
              (Status, "option", Registry (Index).Name.all,
               E.Param_Identifier);
            E.Add_Text
              (Status, "value", Command_Word (Result.Kind),
               E.Param_Identifier);
            return;
         end if;
      end loop;

      --  Inspect must name a model; run may be given none and offer a
      --  choice of the models on hand at execution instead.
      if Result.Kind = Command_Inspect
        and then T.Is_Empty (Result.Model_Path)
      then
         Status := E.Make (E.CLI_Missing_Model_Path);
         return;
      end if;

      --  models remove needs the model to remove named.
      if Result.Kind = Command_Models
        and then Result.Models_Remove
        and then T.Is_Empty (Result.Model_Path)
      then
         Status := E.Make (E.CLI_Missing_Model_Path);
         return;
      end if;

      --  A schema and a grammar are two answers to one question. Refused
      --  rather than resolved by precedence: a schema becomes a grammar, so
      --  a caller naming both has written two constraints and can only have
      --  meant one.
      if (Result.Schema_Text /= null
          or else not T.Is_Empty (Result.Schema_Path))
        and then (Result.Grammar_Text /= null
                  or else not T.Is_Empty (Result.Grammar_Path))
      then
         Status := E.Make (E.CLI_Option_Combination);
         E.Add_Text (Status, "option", "--json-schema", E.Param_Identifier);
         E.Add_Text (Status, "other", "--grammar", E.Param_Identifier);
         return;
      end if;

      if Result.Schema_Text /= null
        and then not T.Is_Empty (Result.Schema_Path)
      then
         Status := E.Make (E.CLI_Option_Combination);
         E.Add_Text (Status, "option", "--json-schema", E.Param_Identifier);
         E.Add_Text
           (Status, "other", "--json-schema-file", E.Param_Identifier);
         return;
      end if;

      --  Several prompts are several conversations, and a saved context is
      --  one. Refused rather than resolved by taking the last: a caller who
      --  asked for both has a belief about which conversation is saved, and
      --  there is no answer that makes it right.
      if Result.Prompt_Count > 1
        and then (not T.Is_Empty (Result.Save_Session)
                  or else not T.Is_Empty (Result.Load_Session))
      then
         Status := E.Make (E.CLI_Option_Combination);
         E.Add_Text (Status, "option", "--prompt more than once",
                     E.Param_Identifier);
         E.Add_Text
           (Status, "other",
            (if not T.Is_Empty (Result.Save_Session)
             then "--save-session" else "--load-session"),
            E.Param_Identifier);
         return;
      end if;

      if Result.Tools_Text /= null
        and then not T.Is_Empty (Result.Tools_Path)
      then
         Status := E.Make (E.CLI_Option_Combination);
         E.Add_Text (Status, "option", "--tools", E.Param_Identifier);
         E.Add_Text (Status, "other", "--tools-file", E.Param_Identifier);
         return;
      end if;

      --  The values stored apart from the keys, only beside a packed
      --  storage for the keys: the exact and halved storages hold both
      --  sides alike, and a session with one side exact and the other
      --  packed is not one the engine stores.
      if Model_Runner.Llama."/=" (Result.Values, Model_Runner.Llama.Same_As_Keys)
        and then not Model_Runner.Llama.Stores_Pair (Result.Cache, Result.Values)
      then
         Status := E.Make (E.CLI_Option_Combination);
         E.Add_Text (Status, "option", "--kv-values", E.Param_Identifier);
         E.Add_Text (Status, "other", "--kv-cache", E.Param_Identifier);
         return;
      end if;

      --  Raw mode has no conversation, so a system message has nowhere to go.
      --  Accepting it silently would change what the model sees without
      --  saying so.
      if Result.Raw and then Result.Has_System then
         Status := E.Make (E.CLI_Raw_Mode_Conflict);
         E.Add_Text (Status, "option", "--system", E.Param_Identifier);
         return;
      end if;

      --  Nor a template to walk the parts of a prompt given as parts:
      --  raw mode tokenizes text, and a picture is not text.
      if Result.Raw and then Result.Prompt_Kind = Prompt_Parts then
         Status := E.Make (E.CLI_Raw_Mode_Conflict);
         E.Add_Text (Status, "option", "--prompt-parts", E.Param_Identifier);
         return;
      end if;

      --  Nor a template to write a picture's marker where it stands.
      if Result.Raw and then not T.Is_Empty (Result.Projector_Path) then
         Status := E.Make (E.CLI_Raw_Mode_Conflict);
         E.Add_Text (Status, "option", "--mmproj", E.Param_Identifier);
         return;
      end if;

      --  Crops are of a picture, and a picture needs the projector.
      if Result.Pan_And_Scan and then T.Is_Empty (Result.Projector_Path) then
         Status := E.Make (E.CLI_Picture_Needs_Projector);
         E.Add_Text (Status, "option", "--pan-and-scan", E.Param_Identifier);
         E.Add_Text (Status, "other", "--mmproj", E.Param_Identifier);
         return;
      end if;

      --  And no conversation for a turn to be part of. A reply and a tool's
      --  answer are turns of a conversation; raw mode has none.
      if Result.Raw and then Result.Turn_Count > 0 then
         Status := E.Make (E.CLI_Raw_Mode_Conflict);
         E.Add_Text
           (Status, "option",
            (case Result.Turn_Kinds (1) is
                when Turn_Tool => "--tool-result",
                when Turn_Tool_Parts => "--tool-result-parts",
                when Turn_Assistant_Parts => "--assistant-parts",
                when Turn_Assistant => "--assistant"),
            E.Param_Identifier);
         return;
      end if;

      --  Two sources of proposals, and a round takes one. Choosing for the
      --  caller would mean silently ignoring a model they loaded or a flag
      --  they set, and either is worse than saying so.
      if Result.Draft_Ngram then
         if not Result.Draft_Tokens_Set then
            Result.Draft_Tokens := 64;
            Result.Draft_Tokens_Set := True;
         end if;
         if Result.Draft_Tokens not in 48 .. 64 then
            Status := E.Make (E.CLI_Option_Combination);
            E.Add_Text (Status, "option", "--draft-ngram", E.Param_Identifier);
            E.Add_Text (Status, "other", "--draft-tokens (48 .. 64)", E.Param_Identifier);
            return;
         end if;
      end if;
      if Result.Draft_Lookup and then not T.Is_Empty (Result.Draft_Path) then
         Status := E.Make (E.CLI_Option_Combination);
         E.Add_Text (Status, "option", "--draft-lookup", E.Param_Identifier);
         E.Add_Text (Status, "other", "--draft-model", E.Param_Identifier);
         return;
      end if;

      --  A conversation typed at the program is the one it holds. Turns
      --  given on the command line would be dropped where the interactive
      --  history begins, and a dropped turn is a call the model made and
      --  never sees again.
      if Result.Prompt_Kind = Prompt_Interactive
        and then Result.Turn_Count > 0
      then
         Status := E.Make (E.CLI_Option_Combination);
         E.Add_Text
           (Status, "option",
            (case Result.Turn_Kinds (1) is
                when Turn_Tool => "--tool-result",
                when Turn_Tool_Parts => "--tool-result-parts",
                when Turn_Assistant_Parts => "--assistant-parts",
                when Turn_Assistant => "--assistant"),
            E.Param_Identifier);
         E.Add_Text (Status, "other", "--interactive", E.Param_Identifier);
         return;
      end if;

      --  Modes that end before what another option asks of them: an
      --  interactive session is not the agent's loop, and neither saves a
      --  session file -- the option was taken and did nothing.
      if Result.Prompt_Kind = Prompt_Interactive and then Result.Agent then
         Status := E.Make (E.CLI_Option_Combination);
         E.Add_Text (Status, "option", "--agent", E.Param_Identifier);
         E.Add_Text (Status, "other", "--interactive", E.Param_Identifier);
         return;
      end if;
      --  An interactive session makes room by compacting the conversation,
      --  not by dropping its oldest positions: --context-shift was taken
      --  there and never read.
      if Result.Prompt_Kind = Prompt_Interactive and then Result.Context_Shift /= 0
      then
         Status := E.Make (E.CLI_Option_Combination);
         E.Add_Text (Status, "option", "--context-shift", E.Param_Identifier);
         E.Add_Text (Status, "other", "--interactive", E.Param_Identifier);
         return;
      end if;
      if not T.Is_Empty (Result.Save_Session)
        and then (Result.Prompt_Kind = Prompt_Interactive or else Result.Agent)
      then
         Status := E.Make (E.CLI_Option_Combination);
         E.Add_Text (Status, "option", "--save-session", E.Param_Identifier);
         E.Add_Text (Status, "other", (if Result.Agent then "--agent" else "--interactive"), E.Param_Identifier);
         return;
      end if;

      --  And what only the agent's loop reads, given to a run that is not
      --  one: it would be read by nothing.
      if not Result.Agent then
         declare
            Unread : constant String :=
              (if not T.Is_Empty (Result.Checkpoint_File_Path) then "--checkpoint-file"
               elsif not T.Is_Empty (Result.Memory_File_Path) then "--memory-file"
               elsif not T.Is_Empty (Result.Trace_File_Path) then "--trace-file"
               elsif Result.Confirm_Tools then "--confirm-tools"
               elsif Result.Deny_Tool_Count > 0 then "--deny-tool"
               elsif Result.Deny_Arg_Count > 0 then "--deny-arg"
               elsif Result.Max_Steps /= 8 then "--max-steps"
               elsif Result.Max_Retries /= 0 then "--max-retries"
               elsif Result.Max_Total_Tokens /= 0 then "--max-total-tokens"
               elsif Result.Max_Parallel /= 1 then "--max-parallel"
               elsif Result.Delegate_Depth /= 1 then "--delegate-depth"
               elsif not T.Is_Empty (Result.Delegate_System_Path) then "--delegate-system-file"
               elsif Result.Compact then "--compact"
               elsif Result.Tool_Command /= null then "--tool-command"
               elsif not T.Is_Empty (Result.Embed_Model_Path) then "--embed-model"
               else "");
         begin
            if Unread /= "" then
               Status := E.Make (E.CLI_Option_Combination);
               E.Add_Text (Status, "option", Unread, E.Param_Identifier);
               E.Add_Text (Status, "other", "a run without --agent", E.Param_Identifier);
               return;
            end if;
         end;
      end if;

      if Too_Long_Seen then
         Status := E.Make (E.CLI_Option_Out_Of_Range);
         E.Add_Text (Status, "option", T.To_String (Too_Long), E.Param_Identifier);
         E.Add_Text (Status, "value", "longer than" & Natural'Image (T.Max_Length) & " characters");
         E.Add_Integer (Status, "minimum", 0);
         E.Add_Integer (Status, "maximum", Long_Long_Integer (T.Max_Length));
         return;
      end if;

      --  Two options that set one thing, both given: one would be dropped
      --  without a word.
      if Result.Adapter_Runtime then
         if not Result.Backend_Set then
            Result.Backend := Model_Runner.Backend.Backend_CPU;
            Result.Backend_Set := True;
         end if;
         if not Result.Draft_Tokens_Set then
            Result.Draft_Tokens := 0;
            Result.Draft_Tokens_Set := True;
         end if;
         if Result.Adapter_Count = 0
           or else Result.Backend = Model_Runner.Backend.Backend_Device
           or else Result.Draft_Tokens /= 0 or else Result.Draft_Lookup or else not T.Is_Empty (Result.Draft_Path)
         then
            Status := E.Make (E.CLI_Option_Combination);
            E.Add_Text (Status, "option", "--lora-mode runtime", E.Param_Identifier);
            E.Add_Text (Status, "other",
                        (if Result.Adapter_Count = 0 then "a run without --lora"
                         elsif Result.Backend = Model_Runner.Backend.Backend_Device then "--backend device"
                         else "drafting"), E.Param_Identifier);
            return;
         end if;
      elsif Result.Adapter_Mode_Set and then Result.Adapter_Count = 0 then
         Status := E.Make (E.CLI_Option_Combination);
         E.Add_Text (Status, "option", "--lora-mode", E.Param_Identifier);
         E.Add_Text (Status, "other", "a run without --lora", E.Param_Identifier);
         return;
      end if;
      declare
         First, Second : Model_Runner.Text.Bounded;
      begin
         if not T.Is_Empty (Result.Chat_Template)
           and then not T.Is_Empty (Result.Chat_Template_Path)
         then
            First := T.To_Bounded ("--chat-template");
            Second := T.To_Bounded ("--chat-template-file");
         elsif Result.Scale_Count > Result.Adapter_Count then
            --  A scale is the Nth adapter's; one past the adapters is
            --  nobody's.
            First := T.To_Bounded ("--lora-scale");
            Second := T.To_Bounded ("--lora");
         elsif Result.Image_Turbo and then Result.Image_Steps_Set and then Result.Image_Steps /= 8 then
            --  The distilled model is drawn through its own eight levels.
            First := T.To_Bounded ("--steps");
            Second := T.To_Bounded ("--turbo");
         elsif Result.Image_Strength_Set and then T.Is_Empty (Result.Image_Init) then
            --  How much of a picture is drawn anew, with no picture.
            First := T.To_Bounded ("--strength");
            Second := T.To_Bounded ("--init-image");
         elsif Result.Kind in Command_Embed | Command_Image and then Result.Prompt_Count > 1 then
            --  embed reads one text, and image draws one; the second was
            --  read by nobody.
            First := T.To_Bounded ("--prompt");
            Second := T.To_Bounded (Command_Word (Result.Kind));
         end if;
         if not T.Is_Empty (First) then
            Status := E.Make (E.CLI_Option_Combination);
            E.Add_Text (Status, "option", T.To_String (First), E.Param_Identifier);
            E.Add_Text (Status, "other", T.To_String (Second), E.Param_Identifier);
            return;
         end if;
      end;

      --  A picture needs what to draw and where to put it; neither has a
      --  default that would not surprise somebody.
      if Result.Kind = Command_Image
        and then (Result.Prompt_Count = 0 or else T.Is_Empty (Result.Image_Out))
      then
         Status := E.Make (E.CLI_Option_Required);
         E.Add_Text (Status, "option", (if Result.Prompt_Count = 0 then "--prompt" else "--out"), E.Param_Identifier);
         E.Add_Text (Status, "other", "image", E.Param_Identifier);
         return;
      end if;

      --  Raw text is the prompt as given: no template renders it, so what
      --  a template would have written -- a developer turn, thinking on or
      --  off, the template itself -- is refused as --tools is.
      if Result.Raw then
         declare
            Unread : constant String :=
              (if Result.Developer_Text /= null then "--developer"
               elsif Model_Runner.Templates."/=" (Result.Thinking,
                                                  Model_Runner.Templates.Thinking_Unstated)
               then "--think"
               elsif Model_Runner.Templates."/=" (Result.Effort, Model_Runner.Templates.Effort_Unstated)
               then "--reasoning-effort"
               elsif not T.Is_Empty (Result.Policy_File) then "--policy-file"
               elsif not T.Is_Empty (Result.Chat_Template) then "--chat-template"
               elsif not T.Is_Empty (Result.Chat_Template_Path) then "--chat-template-file"
               else "");
         begin
            if Unread /= "" then
               Status := E.Make (E.CLI_Raw_Mode_Conflict);
               E.Add_Text (Status, "option", Unread, E.Param_Identifier);
               return;
            end if;
         end;
      end if;

      --  And what the agent's loop does not read, given to it: it would be
      --  taken and do nothing -- a grammar compiled and never applied, a
      --  stop never looked for, a draft model loaded and never asked.
      if Result.Agent then
         declare
            Unread : constant String :=
              (if Result.Grammar_Text /= null or else not T.Is_Empty (Result.Grammar_Path)
               then "--grammar"
               elsif Result.Stop_Count > 0 then "--stop"
               elsif Result.Stop_Token_Count > 0 then "--stop-token"
               elsif Result.Bias_Count > 0 then "--logit-bias"
               elsif Result.Logprobs > 0 then "--logprobs"
               elsif not T.Is_Empty (Result.Logprobs_Path) then "--logprobs-file"
               elsif Result.Context_Shift > 0 then "--context-shift"
               elsif Result.Context_Keep /= 1 then "--context-keep"
               elsif Result.Developer_Text /= null then "--developer"
               elsif Result.Turn_Count > 0 then "--assistant"
               elsif Result.Prompt_Count > 1 then "--prompt"
               elsif not T.Is_Empty (Result.Draft_Path) then "--draft-model"
               else "");
         begin
            if Unread /= "" then
               Status := E.Make (E.CLI_Option_Combination);
               E.Add_Text (Status, "option", Unread, E.Param_Identifier);
               E.Add_Text (Status, "other", "--agent", E.Param_Identifier);
               return;
            end if;
         end;
      end if;

      --  And no template either, which is where the tools would have been
      --  written. A model given tools it was never told about answers as
      --  though there were none, which is an answer and not an error, so
      --  this is the point at which to say so.
      if Result.Raw
        and then (Result.Tools_Text /= null
                  or else not T.Is_Empty (Result.Tools_Path))
      then
         Status := E.Make (E.CLI_Raw_Mode_Conflict);
         E.Add_Text (Status, "option", "--tools", E.Param_Identifier);
         return;
      end if;

      Model_Runner.Sampling.Validate (Result.Sampling, Status);
   end Parse;

   ------------------
   -- Sampling_For --
   ------------------

   function Sampling_For
     (Item : Command; Prepared : Model_Runner.Llama.Model) return Model_Runner.Sampling.Configuration
   is
      package Sm renames Model_Runner.Sampling;
      Found  : constant Sm.Key_Set := Model_Runner.Llama.File_Sampling_Keys (Prepared);
      --  Without the file's mirostat, which is what a filter named on the
      --  command line refuses beside it: the file's other settings stand.
      Bare   : constant Sm.Key_Set :=
        [for Key in Sm.Model_Key => Found (Key) and then Key not in Sm.Mirostat .. Sm.Mirostat_Eta];
      Taken  : constant Sm.Configuration :=
        Sm.Taking (Item.Sampling, Item.Sampling_Given, Model_Runner.Llama.File_Sampling (Prepared), Found);
      Plain  : constant Sm.Configuration :=
        Sm.Taking (Item.Sampling, Item.Sampling_Given, Model_Runner.Llama.File_Sampling (Prepared), Bare);
      Status : Model_Runner.Errors.Error_Info;
   begin
      Sm.Validate (Taken, Status);
      if Model_Runner.Errors.Is_Ok (Status) then
         return Taken;
      end if;
      Sm.Validate (Plain, Status);
      return (if Model_Runner.Errors.Is_Ok (Status) then Plain else Item.Sampling);
   end Sampling_For;

end Model_Runner.CLI.Options;
