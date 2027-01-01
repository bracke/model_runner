with Model_Runner.Agent;
with Model_Runner.CLI.Tool_Turns;
with Hostkit.Parent_Watch;
with Model_Runner.CLI.Execute;
with Ada.IO_Exceptions;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded;
with Ada.Synchronous_Task_Control;
with Model_Runner.CLI.Options;
with Model_Runner.CLI.Choosers;
with Model_Runner.Presentation;
with Model_Runner.Localization;
with Model_Runner.CLI.Project_Commands;
with Model_Runner.Framework;
with Ada.Calendar;
--  SIGINT is reserved by the GNAT runtime unless a partition says otherwise.
--  model_runner attaches its own handler so that an interrupt requests a clean
--  cancellation -- releasing every resource and committing no cache position --
--  instead of terminating the process mid-token. This is a configuration
--  pragma and therefore belongs to the main unit of the partition.
pragma Unreserve_All_Interrupts;

with Ada.Command_Line;
with Ada.Containers.Indefinite_Vectors;
with Ada.Directories;
with Interfaces;
with Ada.Text_IO;
with Ada.Text_IO.Text_Streams;

with AUnit;
with AUnit.Reporter.Text;
with AUnit.Test_Results;
with Suite_Filter;
with Case_Timing;
with Device_Bench;
with Device_Tune;
with Ada.Environment_Variables;
with AUnit.Options;
with AUnit.Run;
with AUnit.Test_Filters;
with AUnit.Simple_Test_Cases;
with AUnit.Tests;

with Tests.Suite;
with Checks;
with Agent_Trial;
with Agent_Campaign;
with Trajectory_Export;
with Campaign_Probe;
with Adapter_Inspection;
with Adapter_Fixture;
with Adapter_Benchmark;
with Knowledge_Bench;
with Retrieval_Bench;
with Conformance;
with Conformance.Parts;
with Fixture_Mutation;
with External_Model;
with Fixture_Likeness;
with Docs_Generation;
with Restamping;
with Shader_Generation;
with Benchmarks;
with GNAT.OS_Lib;

with Model_Runner.Byte_Sources.Files;
with Model_Runner.Byte_Sources.Memory;
with Model_Runner.Bytes;
with BPE_Vocabulary;
with Model_Runner.GGUF.Containers.Reader;
with Model_Runner.Tokenizer;
with Model_Runner.Templates;
with Model_Runner.Conversation;
with Model_Runner.Limits;
with Model_Runner.Text;
with Model_Runner.Errors;
with Model_Runner.Durable_Syncs;
with Model_Runner.Backend;
with Model_Runner.Backend.CPU;
with Model_Runner.Backend.Device;
with Model_Runner.Numerics;
with Model_Runner.Llama;
with Model_Runner.Generation;
with Model_Runner.Sampling;
with Model_Runner.Schema;
with Model_Runner.Tools;
with Model_Runner.Images;
with Model_Runner.Video;
with Model_Runner.Vision;
with Model_Runner.Tensors;
with Hostkit.Descriptors;
with Hostkit.Host;
with Hostkit.Terminal_Control;
with Model_Runner.Cancellation;
with Model_Runner.Platform;
with Model_Runner.Race_Points;
with Model_Runner.Platform.Signals;
with Project_Tools.Files;
with Project_Tools.Text;
with Packaging;
with Pristine;
with Host_Load;
with Imatrix_Run;
with Agent_Eval;
with Perplexity_Run;
with State_Dump;
with Tokenizer_Cross;
with Quantize_Run;
with Speed_Guard;
with Speed_Run;
with Cache_Regression;
with Crossing;
with Image_Crossing;
with Tool_Commands;
with Speech_Corpus;
with Speech_Hear;
with Whisper_Convert;
with Fuzzing;
with Text_Fuzzing;
with Tiny_Model;

--  Entry point of the model_runner test and tooling executable.
--
--  The first argument selects a command. "test" runs every mandatory
--  deterministic suite and is the default.
procedure Tests_Main is
   package E renames Model_Runner.Errors;
   use type AUnit.Status;
   use type Hostkit.Host.Kind;

   type Probe_Dictation_Mode is
     (Normal, Begin_Error, Self_End, Take_Cancel, Take_Error, Take_Empty,
      Take_Limit, Take_Too_Long, Hearing_Cancel);

   type Probe_Dictation is new Model_Runner.CLI.Choosers.Dictation with record
      Mode : Probe_Dictation_Mode := Normal;
      Done : Boolean := False;
   end record;

   overriding procedure Begin_Dictation
     (Item : in out Probe_Dictation; Status : out E.Error_Info);
   overriding function Seconds (Item : Probe_Dictation) return Natural;
   overriding function Ended_Itself (Item : Probe_Dictation) return Boolean;
   overriding procedure End_Dictation (Item : in out Probe_Dictation);
   overriding procedure Abandon (Item : in out Probe_Dictation);
   overriding function Is_Done (Item : Probe_Dictation) return Boolean;
   overriding procedure Take
     (Item          : in out Probe_Dictation;
      Text          : out Ada.Strings.Unbounded.Unbounded_String;
      Status        : out E.Error_Info;
      Limit_Reached : out Boolean);

   overriding procedure Begin_Dictation
     (Item : in out Probe_Dictation; Status : out E.Error_Info) is
   begin
      Item.Done := False;
      Status :=
        (if Item.Mode = Begin_Error
         then E.Make (E.Framework_Input_Invalid)
         else E.Success);
   end Begin_Dictation;

   overriding function Seconds (Item : Probe_Dictation) return Natural is
     (if Item.Done then 3 else 2);

   overriding function Ended_Itself (Item : Probe_Dictation) return Boolean is
     (Item.Mode = Self_End);

   overriding procedure End_Dictation (Item : in out Probe_Dictation) is
   begin
      Item.Done := Item.Mode /= Hearing_Cancel;
   end End_Dictation;

   overriding procedure Abandon (Item : in out Probe_Dictation) is
   begin
      Item.Done := True;
   end Abandon;

   overriding function Is_Done (Item : Probe_Dictation) return Boolean is
     (Item.Done);

   overriding procedure Take
     (Item          : in out Probe_Dictation;
      Text          : out Ada.Strings.Unbounded.Unbounded_String;
      Status        : out E.Error_Info;
      Limit_Reached : out Boolean) is
   begin
      Item.Done := False;
      Text :=
        (if Item.Mode = Take_Empty then Ada.Strings.Unbounded.Null_Unbounded_String
         elsif Item.Mode = Take_Too_Long
         then Ada.Strings.Unbounded.To_Unbounded_String (String'(1 .. 1_048_577 => 'x'))
         else Ada.Strings.Unbounded.To_Unbounded_String ("spoken words"));
      Status :=
        (if Item.Mode in Take_Cancel | Hearing_Cancel
         then E.Make (E.Generation_Cancelled)
         elsif Item.Mode = Take_Error
         then E.Make (E.Framework_Input_Invalid)
         else E.Success);
      Limit_Reached := Item.Mode = Take_Limit;
   end Take;

   function Run_Suite is
     new AUnit.Run.Test_Runner_With_Status (Tests.Suite.Suite);

   procedure Run_Counted is
     new AUnit.Run.Test_Runner_With_Results (Tests.Suite.Suite);

   Reporter : AUnit.Reporter.Text.Text_Reporter;

   --  What the suite runs under, by `tests test` and by the gate alike --
   --  set in the first only, the gate's suite still cost 260 s of the
   --  machine's against the 101 the other took.
   --
   --  The driver's compiled shaders kept where they were found: cases that
   --  point XDG_CACHE_HOME at a fresh folder took Mesa's cache with it, and
   --  each device open there compiled every shader again -- three minutes
   --  of a case of 0.3 s. And syncs taken as done: the suite's files are
   --  thrown away, and put on the device they cost a tenth of its time.
   procedure Ready_For_The_Suite is
   begin
      if not Ada.Environment_Variables.Exists ("MESA_SHADER_CACHE_DIR") then
         if Ada.Environment_Variables.Exists ("XDG_CACHE_HOME") then
            Ada.Environment_Variables.Set
              ("MESA_SHADER_CACHE_DIR", Ada.Environment_Variables.Value ("XDG_CACHE_HOME"));
         elsif Ada.Environment_Variables.Exists ("HOME") then
            Ada.Environment_Variables.Set
              ("MESA_SHADER_CACHE_DIR", Ada.Environment_Variables.Value ("HOME") & "/.cache");
         end if;
      end if;
      Model_Runner.Durable_Syncs.Skip_Syncs (True);
      --  Tests opt in through their own private fixtures, never the caller's capture directory.
      Ada.Environment_Variables.Set ("MODEL_RUNNER_CAPTURE_DIR", "");
      --  Nor the project the checkout itself may be: a session started in
      --  the suite's folders looks for one no higher than the suite.
      Ada.Environment_Variables.Set
        ("MODEL_RUNNER_CEILING", Ada.Directories.Current_Directory);
      Ada.Environment_Variables.Set ("MODEL_RUNNER_CAPTURE_MAX_BYTES", "");
      Ada.Environment_Variables.Set ("MODEL_RUNNER_CAPTURE_MAX_EPISODES", "");
      --  The suite's sessions keep their conversations in its own folder,
      --  not among the user's: every conversation is kept as it goes.
      Ada.Environment_Variables.Set
        ("MODEL_RUNNER_CONVERSATIONS", Ada.Directories.Full_Name ("obj/conversations"));
      --  And none of the user's settings or standing instructions: a default
      --  model, a hidden model, an AGENTS.md of theirs changed what the suite
      --  saw. Its own settings file, empty, and the instructions off.
      declare
         Settings : constant String := Ada.Directories.Full_Name ("obj/suite-config");
         File     : Ada.Text_IO.File_Type;
      begin
         if not Ada.Directories.Exists (Settings) then
            Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Settings);
            Ada.Text_IO.Put_Line (File, "# the suite's own settings: none");
            Ada.Text_IO.Close (File);
         end if;
         Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Settings);
      end;
      Ada.Environment_Variables.Set ("MODEL_RUNNER_INSTRUCTIONS", "off");
   end Ready_For_The_Suite;

   --  The token the probe's interrupt handling is bound to: here, as the
   --  handler outlives the call that installed it.
   Probe_Token : aliased Model_Runner.Cancellation.Token;

   procedure Probe_Aborted_Program_Stamp is
      package STC renames Ada.Synchronous_Task_Control;

      Claimed : STC.Suspension_Object;
      Release : STC.Suspension_Object;

      procedure Hold_Claim is
      begin
         STC.Set_True (Claimed);
         STC.Suspend_Until_True (Release);
      end Hold_Claim;

      task Worker is
         entry Start;
      end Worker;

      task body Worker is
      begin
         accept Start;
         declare
            Stamp : constant String := Model_Runner.Platform.Program_Stamp;
         begin
            pragma Unreferenced (Stamp);
         end;
      end Worker;
   begin
      Model_Runner.Race_Points.Arm
        (Model_Runner.Race_Points.Program_Stamp_Claimed,
         Hold_Claim'Unrestricted_Access);
      Worker.Start;
      STC.Suspend_Until_True (Claimed);
      abort Worker;
      STC.Set_True (Release);
      while not Worker'Terminated loop
         delay 0.001;
      end loop;

      declare
         Stamp : constant String := Model_Runner.Platform.Program_Stamp;
      begin
         if Stamp'Length = 64 then
            Ada.Text_IO.Put_Line ("recovered " & Stamp);
         else
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "the program stamp did not recover after its claimant ended");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;
   exception
      when others =>
         Model_Runner.Race_Points.Disarm
           (Model_Runner.Race_Points.Program_Stamp_Claimed);
         STC.Set_True (Release);
         abort Worker;
         raise;
   end Probe_Aborted_Program_Stamp;

   --  A backend named the way --backend names it. An unknown name is the
   --  processor rather than a refusal: these are measuring and validating
   --  tools, and every one of them reports which backend it used, so a name
   --  that missed cannot be mistaken for one that took.
   --
   --  One copy, because two commands take this option and two copies of a
   --  lookup is one place for them to disagree about what "device" means.
   --  A real number as the options give it, falling back to the default
   --  when it is not one.
   function Real_Of (Word : String) return Model_Runner.Numerics.Real is
   begin
      return Model_Runner.Numerics.Real'Value (Word);
   exception
      when others =>
         return 1.1;
   end Real_Of;

   function Backend_Of (Word : String)
     return Model_Runner.Backend.Backend_Kind is
   begin
      for Kind in Model_Runner.Backend.Backend_Kind loop
         if Model_Runner.Backend.Backend_Name (Kind) = Word then
            return Kind;
         end if;
      end loop;
      return Model_Runner.Backend.Backend_CPU;
   end Backend_Of;

   --  The roles --arith names, as run names them: f32, int8 or mixed. A
   --  word that names none is int8, which is what run does unasked.
   function Roles_Named (Word : String)
     return Model_Runner.Backend.CPU.Role_Set is
   begin
      for Mode in Model_Runner.Llama.Arithmetic_Mode loop
         if Model_Runner.Llama.Arithmetic_Name (Mode) = Word then
            return Model_Runner.Llama.Quantized_Roles (Mode);
         end if;
      end loop;
      return Model_Runner.Backend.CPU.Every_Role;
   end Roles_Named;

   --  How many turn files a --turns directory holds, at least one so that
   --  an empty one is a run that says what is wrong with it.
   function Turn_Count (Directory : String) return Positive is
      Search : Ada.Directories.Search_Type;
      Item   : Ada.Directories.Directory_Entry_Type;
      Count  : Natural := 0;
   begin
      if not Ada.Directories.Exists (Directory) then
         return 1;
      end if;
      Ada.Directories.Start_Search
        (Search, Directory, "",
         [Ada.Directories.Ordinary_File => True, others => False]);
      while Ada.Directories.More_Entries (Search) loop
         Ada.Directories.Get_Next_Entry (Search, Item);
         Count := Count + 1;
      end loop;
      Ada.Directories.End_Search (Search);
      return Positive'Max (1, Natural'Min (Count, 256));
   end Turn_Count;

   --  The layout `run` takes when none is named: the panels on the
   --  processor where they fit, the file's rows otherwise -- run's own
   --  decision, asked. This was a copy of it that weighed a sharded model
   --  by its first file and ignored a memory limit, and chose panels for a
   --  model run kept in rows.
   function Unasked_Layout
     (Model        : String;
      Backend      : Model_Runner.Backend.Backend_Kind;
      Memory_Limit : Interfaces.Unsigned_64 := 0;
      Exact        : Boolean := False)
      return Model_Runner.Llama.Repack_Mode
   is (Model_Runner.CLI.Execute.Unasked_Layout
         (Model, Backend, Memory_Limit,
          (if Exact then Model_Runner.Llama.Float_Activations
           else Model_Runner.Llama.Integer_Activations)));

   --  Selected command, defaulting to the mandatory suite.
   function Command return String is
   begin
      if Ada.Command_Line.Argument_Count = 0 then
         return "test";
      else
         return Ada.Command_Line.Argument (1);
      end if;
   end Command;

   --  This executable stands in for model_runner when a library test asks
   --  /work to start the program again.  A uniquely named four-byte model
   --  selects a deterministic successful child: the parent still exercises
   --  its real process, trace-accounting and answer-handling paths.
   procedure Simulate_Model_Agent is
      function Option_Value (Name : String) return String is
      begin
         for Index in 3 .. Ada.Command_Line.Argument_Count - 1 loop
            if Ada.Command_Line.Argument (Index) = Name then
               return Ada.Command_Line.Argument (Index + 1);
            end if;
         end loop;
         return "";
      end Option_Value;

      Trace_Path : constant String := Option_Value ("--trace-file");
      Mode : constant String := Ada.Directories.Simple_Name (Ada.Command_Line.Argument (2));
      Trace      : Ada.Text_IO.File_Type;
   begin
      if Trace_Path = "" then
         Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, "error: the fixture trace path is missing");
         Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         return;
      end if;
      if Mode = "simulated-work-missing-trace.gguf" then
         Ada.Text_IO.Put_Line ("status: done");
         Ada.Text_IO.Put_Line ("summary: the missing trace must not imply zero usage");
         Ada.Text_IO.Put_Line ("findings: no source change");
         return;
      elsif Mode = "simulated-work-empty-trace.gguf" then
         Ada.Text_IO.Create (Trace, Ada.Text_IO.Out_File, Trace_Path);
         Ada.Text_IO.Close (Trace);
         Ada.Text_IO.Put_Line ("status: done");
         Ada.Text_IO.Put_Line ("summary: an empty trace must not imply zero usage");
         return;
      elsif Mode = "simulated-work-incomplete-trace.gguf" then
         Ada.Text_IO.Create (Trace, Ada.Text_IO.Out_File, Trace_Path);
         Ada.Text_IO.Put_Line (Trace, "{""prompt_tokens"":12}");
         Ada.Text_IO.Close (Trace);
         Ada.Text_IO.Put_Line ("status: done");
         Ada.Text_IO.Put_Line ("summary: incomplete accounting must not complete work");
         return;
      end if;
      Ada.Text_IO.Create (Trace, Ada.Text_IO.Out_File, Trace_Path);
      Ada.Text_IO.Put_Line
        (Trace,
         "{""prompt_tokens"":12,""prompt_read_tokens"":10,""prompt_reused_tokens"":2,"
         & """prompt_milliseconds"":5,""generated_tokens"":4,"
         & """prompt_first_cache_event"":""miss"",""prompt_last_cache_event"":""hit"","
         & """settings"":""temperature=0"",""events"":["
         & "{""t_ms"":1,""event"":""call"",""name"":""read"","
         & """arguments"":""src/hello.adb\n""},"
         & "{""t_ms"":2,""event"":""result"",""name"":""read"",""result"":""ok""}]}");
      Ada.Text_IO.Close (Trace);
      if Mode = "simulated-work-error.gguf" then
         Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, "fixture preparation");
         Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, "error: fixture exceeds the declared context room");
         Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         return;
      elsif Mode = "simulated-work-silent.gguf" then
         Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         return;
      elsif Mode = "simulated-work-lines.gguf" then
         Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, "first line excluded from the three-line tail");
         Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, "tail-one");
         Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, "tail-two");
         Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, "tail-three");
         Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         return;
      elsif Mode = "simulated-work-long.gguf" then
         Ada.Text_IO.Put (Ada.Text_IO.Standard_Error, String'(1 .. 500 => 'x'));
         Ada.Text_IO.Put (Ada.Text_IO.Standard_Error, "fixture-tail");
         Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         return;
      end if;
      --  Match a reasoning model whose closing tag touches its report.
      --  The real CLI keeps that reasoning out when the harness asks it to.
      if Mode = "simulated-work-model.gguf"
        and then (for all Index in 3 .. Ada.Command_Line.Argument_Count =>
                    Ada.Command_Line.Argument (Index) /= "--hide-reasoning")
      then
         Ada.Text_IO.Put ("<think>Consider the review.</think>");
      end if;
      Ada.Text_IO.Put_Line ("status: done");
      Ada.Text_IO.Put_Line ("summary: The simulated model completed its review.");
      Ada.Text_IO.Put_Line ("findings: The fixture retained its implementation.");
      Ada.Text_IO.Put_Line ("changed_files: none");
   end Simulate_Model_Agent;

   --  The README beside this crate, or the empty string when there is none.
   function Readme_Text return String is
      Path : constant String := "../README.md";
   begin
      if Project_Tools.Files.File_Exists (Path) then
         return Project_Tools.Files.Read_Raw_File (Path);
      end if;
      return "";
   exception
      when others =>
         return "";
   end Readme_Text;

   type Field_Text is access constant String;
   type Field_List is array (Positive range <>) of Field_Text;

   --  Every number the conformance summary prints, as it prints it.
   function Conformance_Fields (Item : Conformance.Report) return Field_List
   is ([new String'("sequences" & Natural'Image (Item.Sequences)),

        --  The shape behind the totals, held to the README as the totals
        --  are: a published count of architectures that no longer matches
        --  what ran is the same kind of stale as a published tolerance,
        --  and it was stale once already.
        new String'("crossed" & Natural'Image (Item.Architectures)
                    & " architectures"),
        new String'("in" & Natural'Image (Item.Formats) & " formats"),
        new String'("and" & Natural'Image (Item.Shapes) & " shapes"),
        new String'("of which" & Natural'Image (Item.On_Device)
                    & " ran on a device"),
        new String'("logits compared" & Natural'Image (Item.Compared)),
        new String'("worst absolute" & Long_Float'Image (Item.Worst_Abs)),
        new String'("worst relative" & Long_Float'Image (Item.Worst_Rel)),
        new String'("rounded logits compared"
                    & Natural'Image (Item.Lossy_Compared)),
        new String'("rounded worst absolute"
                    & Long_Float'Image (Item.Lossy_Worst_Abs)),
        new String'("rounded worst relative"
                    & Long_Float'Image (Item.Lossy_Worst_Rel)),
        new String'("cached logits compared"
                    & Natural'Image (Item.Cached_Compared)),
        new String'("cached worst absolute"
                    & Long_Float'Image (Item.Cached_Worst_Abs)),
        new String'("cached worst relative"
                    & Long_Float'Image (Item.Cached_Worst_Rel)),
        new String'("tiled logits compared"
                    & Natural'Image (Item.Tiled_Compared)),
        new String'("tiled worst absolute"
                    & Long_Float'Image (Item.Tiled_Worst_Abs)),
        new String'("tiled worst relative"
                    & Long_Float'Image (Item.Tiled_Worst_Rel)),
        new String'("quantized logits compared"
                    & Natural'Image (Item.Integer_Compared)),
        new String'("quantized worst absolute"
                    & Long_Float'Image (Item.Integer_Worst_Abs)),
        new String'("quantized worst relative"
                    & Long_Float'Image (Item.Integer_Worst_Rel)),
        new String'("outside tolerance" & Natural'Image (Item.Failures)),

        --  The count's own accounting, which is what the verdict turns on
        --  and what nothing printed for the week it was wrong.
        new String'("refused" & Natural'Image (Item.Refused)),
        new String'("not applicable" & Natural'Image (Item.Not_Applicable)),
        new String'("wanted" & Natural'Image (Item.Wanted))]);

   --  Refuse an option this command does not take.
   --
   --  These commands read their arguments by looking for the ones they know
   --  and ignoring the rest, which reads as tolerant and is not: asking
   --  tokenize for --text when it takes --prompt tokenized the default
   --  prompt and printed it with no complaint, so the same answer came back
   --  for every input while a real defect was being chased with it.
   function Unknown_Option (Known : String) return Boolean is
      Index : Positive := 2;
   begin
      while Index <= Ada.Command_Line.Argument_Count loop
         declare
            Argument : constant String := Ada.Command_Line.Argument (Index);
         begin
            --  A bare "--" ends this command's options and begins somebody
            --  else's. Only `outside` has any, and its whole purpose is to
            --  hand a tool of its own arguments through -- which this check
            --  would otherwise refuse on that tool's behalf.
            exit when Argument = "--";

            --  An option's name has no space in it, and a value that has
            --  one is no name: agent-trial's --options "--top-k 0 --min-p
            --  0.05" was refused as an option of its own.
            if Argument'Length > 2
              and then Argument (Argument'First .. Argument'First + 1) = "--"
              and then Ada.Strings.Fixed.Index (Argument, " ") = 0
              and then not Project_Tools.Text.Contains
                             (Known, " " & Argument & " ")
            then
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error,
                  "unknown option: " & Argument
                  & (if Known = " " or else Known = ""
                     then "; this command takes no options"
                     else "; this command takes" & Known));
               Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
               return True;
            end if;
         end;
         Index := Index + 1;
      end loop;
      return False;
   end Unknown_Option;

   Require_Device : constant Boolean :=
     (for some Index in 2 .. Ada.Command_Line.Argument_Count =>
        Ada.Command_Line.Argument (Index) = "--require-device");

begin
   if Command = "run"
     and then Ada.Command_Line.Argument_Count >= 2
     and then Ada.Directories.Simple_Name (Ada.Command_Line.Argument (2))
       in "simulated-work-model.gguf" | "simulated-work-missing-trace.gguf" | "simulated-work-empty-trace.gguf"
        | "simulated-work-incomplete-trace.gguf" | "simulated-work-error.gguf" | "simulated-work-silent.gguf"
        | "simulated-work-lines.gguf" | "simulated-work-long.gguf"
   then
      Simulate_Model_Agent;
      return;
   end if;

   --  Every command's options are checked in one place, from the registry,
   --  before anything is dispatched. Five commands used to check their own
   --  and six did not: `tests check --nonsense` ran the whole gate without a
   --  word, `tests docs --nonsense` read the typo as a directory and failed
   --  at writing it, and `tests fixtures --nonsense` died with a stack
   --  trace. A command cannot forget to look now, because looking is not
   --  something a command does.
   if Unknown_Option (Tool_Commands.Options_Of (Command)) then
      return;
   end if;

   if Command = "test" then
      --  The whole suite, or the cases whose name begins with --only,
      --  run --times over: how a case that fails one run in three is
      --  cornered.
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         Only   : constant String := Option ("--only", "");
         Times  : constant Positive :=
           Positive'Value (Option ("--times", "1"));
         Filter : aliased AUnit.Test_Filters.Name_Filter;
         --  The private coverage runner has no render node or nested
         --  namespaces. The interactive case runs in a fresh process.
         --  Neither the release suite nor ordinary test runs use this filter.
         type Sandbox_Filter is new AUnit.Test_Filters.Test_Filter with null record;
         overriding function Is_Active
           (Selection : Sandbox_Filter; Item : AUnit.Tests.Test'Class) return Boolean
         is
            pragma Unreferenced (Selection);
            use type AUnit.Message_String;
         begin
            if Item not in AUnit.Simple_Test_Cases.Test_Case'Class then
               return True;
            end if;
            declare
               Routine : constant AUnit.Message_String :=
                 AUnit.Simple_Test_Cases.Test_Case'Class (Item).Routine_Name;
            begin
               return Routine = null or else Routine.all not in
                 "custom source scopes use protected independent tests" |
                 "hidden workspaces expose only declared runtime resources" |
                 "qualified integration requires independent authority at every native entry" |
                 "only what the policy allows is run, directly, and its output kept" |
                 "device refusals preserve structured errors and borrowed buffers" |
                 "a full interactive command preserves tool and plain turns and refuses invalid Code Health";
            end;
         end Is_Active;
         Sandbox : aliased Sandbox_Filter;
         Chosen : AUnit.Options.AUnit_Options := AUnit.Options.Default_Options;
         Suite_Failed : Boolean := False;
         None_Matched : Boolean := False;
      begin
         Ready_For_The_Suite;
         if (for some J in 2 .. Ada.Command_Line.Argument_Count =>
               Ada.Command_Line.Argument (J) = "--sandbox-coverage")
         then
            if Only /= "" then
               Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, "choose --only or --sandbox-coverage");
               Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
               return;
            end if;
            Chosen.Filter := Sandbox'Unchecked_Access;
         elsif Only /= "" then
            AUnit.Test_Filters.Set_Name (Filter, Only);
            Chosen.Filter := Filter'Unchecked_Access;
         end if;
         --  Each case's time beside its name: the suite had grown from 140
         --  to 500 s of the machine's, and nothing said which cases.
         for Index in 2 .. Ada.Command_Line.Argument_Count loop
            if Ada.Command_Line.Argument (Index) = "--timed" then
               Chosen.Test_Case_Timer := True;
            end if;
         end loop;
         for Turn in 1 .. Times loop
            declare
               Results : AUnit.Test_Results.Result;
            begin
               AUnit.Test_Results.Clear (Results);
               Run_Counted (Reporter, Results, Chosen);
               case Suite_Filter.Judge
                      (Natural (AUnit.Test_Results.Test_Count (Results)),
                       AUnit.Test_Results.Successful (Results), Only)
               is
                  when Suite_Filter.Passed =>
                     null;
                  when Suite_Filter.Failed =>
                     Suite_Failed := True;
                  when Suite_Filter.Matched_None =>
                     Suite_Failed := True;
                     None_Matched := True;
               end case;
            end;
         end loop;
         if Suite_Failed then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;

         --  One line at the end saying which, because a test that raised
         --  prints ERROR where a test that asserted prints FAIL, and a
         --  reader looking for the one has missed the other. And a name
         --  no test begins with ran none, which is not a pass: "backend"
         --  for "cpu backend" said passed over nothing.
         Ada.Text_IO.Put_Line
           (Ada.Text_IO.Standard_Error,
            (if None_Matched
             then "suite: FAILED -- no test's name begins with """ & Only
                  & """; a name is the suite's, as ""cpu backend"", or "
                  & "the suite's and a routine's after "" : """
             elsif Suite_Failed
             then "suite: FAILED -- look for FAIL and ERROR lines above"
             else "suite: passed"));
      end;
   elsif Command = "cross" then
      if Crossing.Run /= 0 then
         Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
      end if;
   elsif Command = "records" then
      --  The records the suite compares the five fixtures' renders
      --  against, written afresh: each is `tests cross --record` over the
      --  fixture with the tokens the records are made with, and the
      --  reasoning models three times over, once a thinking choice. Kept
      --  here rather than in a reader's shell history, so that a fifteenth
      --  conversation is one command to record.
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         Model : constant String := Option ("--model", "");

         type Recording is record
            Fixture : access constant String;
            Thinks  : access constant String;
         end record;
         Qwen3_Coder : aliased constant String := "qwen3-coder";
         MiniCPM     : aliased constant String := "minicpm";
         Gemma3      : aliased constant String := "gemma3";
         Qwen36      : aliased constant String := "qwen36";
         GPT_OSS     : aliased constant String := "gpt-oss";
         Unstated    : aliased constant String := "";
         Think       : aliased constant String := "--think";
         No_Think    : aliased constant String := "--no-think";
         Plan : constant array (1 .. 9) of Recording :=
           [(Qwen3_Coder'Access, Unstated'Access),
            (MiniCPM'Access, Unstated'Access),
            (MiniCPM'Access, Think'Access),
            (MiniCPM'Access, No_Think'Access),
            (Gemma3'Access, Unstated'Access),
            (Qwen36'Access, Unstated'Access),
            (Qwen36'Access, Think'Access),
            (Qwen36'Access, No_Think'Access),
            (GPT_OSS'Access, Unstated'Access)];
         Self  : constant String := Ada.Command_Line.Command_Name;
         Failed : Boolean := False;
      begin
         if Model = "" then
            Ada.Text_IO.Put_Line ("records: --model PATH is required");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            return;
         end if;

         --  Every record is removed first: a record is appended to, so a
         --  stale one would carry its cases twice.
         for Item of Plan loop
            declare
               Record_File : constant String :=
                 "fixtures/" & Item.Fixture.all & "-own.render";
            begin
               if Ada.Directories.Exists (Record_File) then
                  Ada.Directories.Delete_File (Record_File);
               end if;
            end;
         end loop;

         for Item of Plan loop
            declare
               Fixture : constant String :=
                 "fixtures/" & Item.Fixture.all & "-own.jinja";
               Record_File : constant String :=
                 "fixtures/" & Item.Fixture.all & "-own.render";
               Args : GNAT.OS_Lib.Argument_List (1 .. 11) :=
                 [new String'("cross"),
                  new String'("--model"), new String'(Model),
                  new String'("--template"), new String'(Fixture),
                  new String'("--bos"), new String'("<s>"),
                  new String'("--eos"), new String'("</s>"),
                  new String'("--record"), new String'(Record_File)];
               Status : Integer;
            begin
               if Item.Thinks.all = "" then
                  Status := GNAT.OS_Lib.Spawn (Self, Args);
               else
                  declare
                     use type GNAT.OS_Lib.Argument_List;
                     More : GNAT.OS_Lib.Argument_List :=
                       Args & [new String'(Item.Thinks.all)];
                  begin
                     Status := GNAT.OS_Lib.Spawn (Self, More);
                     GNAT.OS_Lib.Free (More (More'Last));
                  end;
               end if;
               for Index in Args'Range loop
                  GNAT.OS_Lib.Free (Args (Index));
               end loop;
               Ada.Text_IO.Put_Line
                 (Item.Fixture.all
                  & (if Item.Thinks.all = "" then "" else " " & Item.Thinks.all)
                  & (if Status = 0 then ": recorded" else ": FAILED"));
               Failed := Failed or else Status /= 0;
            end;
         end loop;

         if Failed then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;
   elsif Command = "hear" then
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

      begin
         if Option ("--model", "") = "" or else Option ("--audio", "") = "" then
            Ada.Text_IO.Put_Line ("hear: --model PATH --audio FILE are required");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         elsif Speech_Hear.Run
           (Option ("--model", ""), Option ("--audio", ""), Option ("--language", ""), Option ("--reference", ""),
            Natural'Value (Option ("--threads", "0")), Positive'Value (Option ("--repeats", "1")),
            Fast_Detect => (for some Index in 2 .. Ada.Command_Line.Argument_Count =>
                              Ada.Command_Line.Argument (Index) = "--detect-from-window"),
            Words => (for some Index in 2 .. Ada.Command_Line.Argument_Count =>
                        Ada.Command_Line.Argument (Index) = "--word-timestamps"),
            Device => (for some Index in 2 .. Ada.Command_Line.Argument_Count =>
                         Ada.Command_Line.Argument (Index) = "--device")) /= 0
         then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "speech-corpus" then
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;
      begin
         if Option ("--model", "") = "" then
            Ada.Text_IO.Put_Line ("speech-corpus: --model PATH is required");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         elsif Speech_Corpus.Run (Option ("--model", ""), Option ("--corpus", ""),
                                  Natural'Value (Option ("--threads", "0")),
                                  Device => (for some Index in 2 .. Ada.Command_Line.Argument_Count =>
                                               Ada.Command_Line.Argument (Index) = "--device")) /= 0
         then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "whisper-convert" then
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         From : constant String := Option ("--from", "");
         Into : constant String := Option ("--out", "");
         Kind : constant String := Option ("--type", "f16");
      begin
         if From = "" or else Into = "" or else (Kind /= "f16" and then Kind /= "f32" and then Kind /= "q8_0") then
            Ada.Text_IO.Put_Line ("whisper-convert: --from DIR --out FILE [--type f32|f16|q8_0]");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         elsif Whisper_Convert.Run
           (From, Into,
            (if Kind = "f16" then Model_Runner.GGUF.Type_F16 elsif Kind = "q8_0" then Model_Runner.GGUF.Type_Q8_0
             else Model_Runner.GGUF.Type_F32)) /= 0
         then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "see" then
      --  A picture through a vision projector: how long it takes and what
      --  comes out, for a reader checking the encoder against a reference
      --  or timing it.
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         Projector : constant String := Option ("--mmproj", "");
         Image     : constant String := Option ("--image", "");

         --  Or a video: a directory of frames, or a file, whose frames go
         --  through the encoder in pairs, the rows of every pair laid end
         --  to end; and the frames a second, the directory's own or the
         --  rate to sample a file at.
         Frames    : constant String := Option ("--frames", "");
         Fps       : constant String := Option ("--fps", "2");
         Threads   : constant Natural :=
           Natural'Value (Option ("--threads", "0"));
         Dump      : constant String := Option ("--dump", "");
         Expect    : constant String := Option ("--expect", "");

         --  A picture encoded this many times over, each pass timed: the
         --  first carries the weights' upload, the later ones are warm.
         Repeats   : constant Positive :=
           Positive'Value (Option ("--repeats", "1"));
         On_Device : Boolean := False;
         Eyes      : Model_Runner.Vision.Encoder;
         Picture   : Model_Runner.Images.Raster;
         Rows      : Model_Runner.Tensors.Real_Array_Access;
         Grid_Rows, Grid_Columns : Natural;
         Slots     : Natural := 0;
         Status    : Model_Runner.Errors.Error_Info;
         Started   : Ada.Calendar.Time;
         use type Ada.Calendar.Time;
         use type Model_Runner.Numerics.Real;

         --  The frames of a video -- a directory of pictures, or a file
         --  decoded and sampled -- through the encoder in pairs: what
         --  CLI.Pictures does for a video part, done here on the encoder
         --  alone so the rows can be dumped and set beside the reference's.
         procedure See_Frames
           (Pool : Model_Runner.Backend.CPU.Pool_Reference)
         is
            Kept  : Model_Runner.Video.Raster_List_Access;
            Times : Model_Runner.Video.Seconds_List_Access;
            Fit_Width, Fit_Height : Positive;
            use type Model_Runner.Numerics.Element_Count;
            use type Model_Runner.Tensors.Real_Array_Access;
         begin
            Model_Runner.Video.Fetch
              (Frames, Long_Float'Value (Fps), Eyes, Kept, Times, Fit_Width,
               Fit_Height, Status);
            if Model_Runner.Errors.Is_Error (Status) then
               return;
            end if;
            Ada.Text_IO.Put_Line
              ("frames:" & Kept.all'Length'Image & ", fit:" & Fit_Width'Image
               & " x" & Fit_Height'Image);
            declare
               Count : constant Natural := Kept.all'Length;
               At_Frame : Positive := 1;
            begin
               while At_Frame <= Count loop
                  declare
                     Next : constant Positive := Positive'Min (At_Frame + 1, Count);
                     Pair : Model_Runner.Tensors.Real_Array_Access;
                  begin
                     Model_Runner.Vision.Encode_Frames
                       (Eyes, Kept.all (At_Frame), Kept.all (Next), Fit_Width,
                        Fit_Height, Pool, Pair, Grid_Rows, Grid_Columns,
                        Status => Status);
                     exit when Model_Runner.Errors.Is_Error (Status);
                     Ada.Text_IO.Put_Line
                       ("slot" & Natural'Image (Slots) & " at "
                        & Model_Runner.Generation.Seconds_Text
                            ((Times.all (At_Frame) + Times.all (Next)) / 2.0)
                        & " seconds");
                     declare
                        Was : constant Model_Runner.Numerics.Element_Count :=
                          (if Rows = null then 0 else Rows.all'Length);
                        Grown : Model_Runner.Tensors.Real_Array_Access;
                     begin
                        Model_Runner.Tensors.Allocate (Was + Pair.all'Length, Grown);
                        if Was > 0 then
                           Grown (0 .. Was - 1) := Rows.all;
                        end if;
                        Grown (Was .. Was + Pair.all'Length - 1) := Pair.all;
                        Model_Runner.Tensors.Free (Rows);
                        Model_Runner.Tensors.Free (Pair);
                        Rows := Grown;
                     end;
                     Slots := Slots + 1;
                     At_Frame := At_Frame + 2;
                  end;
               end loop;
            end;
            Model_Runner.Video.Release (Kept, Times);
         end See_Frames;
      begin
         if Projector = "" or else (Image = "" and then Frames = "") then
            Ada.Text_IO.Put_Line
              ("see: --mmproj PATH and --image FILE or --frames DIR are required");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            return;
         end if;

         --  A projector that is not there is a skip, as an external model
         --  that is not there is: nothing is downloaded, and a gate on a
         --  machine without the file may say this line and go on.
         if not Ada.Directories.Exists (Projector) then
            Ada.Text_IO.Put_Line ("see: skipped (no projector at " & Projector & ")");
            return;
         end if;

         if Image /= "" then
            Model_Runner.Images.Load (Image, Picture, Status);
            if Model_Runner.Errors.Is_Error (Status) then
               declare
                  Found : Boolean;
                  Held  : Model_Runner.Errors.Parameter;
               begin
                  Model_Runner.Errors.Find_Parameter (Status, "detail", Found, Held);
                  Ada.Text_IO.Put_Line
                    ("see: " & Model_Runner.Errors.Error_Code'Image (Status.Code)
                     & (if Found
                        then " " & Model_Runner.Text.To_String (Held.Text_Value)
                        else ""));
               end;
               Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
               return;
            end if;
            Ada.Text_IO.Put_Line
              ("picture:" & Picture.Width'Image & " x" & Picture.Height'Image);
         end if;
         Model_Runner.Vision.Open (Eyes, Projector, Status);
         if Model_Runner.Errors.Is_Error (Status) then
            Ada.Text_IO.Put_Line
              ("see: " & Model_Runner.Errors.Error_Code'Image (Status.Code));
            Model_Runner.Images.Free (Picture);
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            return;
         end if;
         Ada.Text_IO.Put_Line
           ("projector: " & Model_Runner.Vision.Projector (Eyes)
            & "," & Model_Runner.Vision.Image_Size (Eyes)'Image & " a side,"
            & Model_Runner.Vision.Rows_Per_Picture (Eyes)'Image & " rows of"
            & Model_Runner.Vision.Row_Width (Eyes)'Image);
         for Index in 2 .. Ada.Command_Line.Argument_Count loop
            if Ada.Command_Line.Argument (Index) = "--device" then
               Model_Runner.Backend.Device.Open (On_Device);
               Ada.Text_IO.Put_Line
                 ("device: " & (if On_Device then "open" else "none"));
            end if;
         end loop;
         Started := Ada.Calendar.Clock;
         declare
            Count : constant Natural :=
              (if Threads > 0 then Threads
               else Model_Runner.Backend.CPU.Default_Workers
                      (Model_Runner.Platform.Core_Count));
            Pool : aliased Model_Runner.Backend.CPU.Pool
              (Model_Runner.Backend.CPU.Worker_Count
                 (Natural'Min (Natural'Max (1, Count),
                               Model_Runner.Backend.CPU.Max_Workers)));
         begin
            Model_Runner.Backend.CPU.Open (Pool);
            if Image /= "" then
               for Pass in 1 .. Repeats loop
                  if Pass > 1 then
                     Ada.Text_IO.Put_Line
                       ("pass" & Natural'Image (Pass - 1) & ":"
                        & Duration'Image (Ada.Calendar.Clock - Started)
                        & " s");
                     Model_Runner.Tensors.Free (Rows);
                     Started := Ada.Calendar.Clock;
                  end if;
                  Model_Runner.Vision.Encode
                    (Eyes, Picture, Pool'Unchecked_Access, Rows, Grid_Rows,
                     Grid_Columns, Status => Status);
                  exit when Model_Runner.Errors.Is_Error (Status);
               end loop;
            else
               See_Frames (Pool'Unchecked_Access);
            end if;
            Model_Runner.Backend.CPU.Close (Pool);
         exception
            --  Closed on the way out as well: a pool left open by an
            --  exception kept its workers waiting, and leaving the block
            --  waited on them for ever instead of saying what went wrong.
            when others =>
               Model_Runner.Backend.CPU.Close (Pool);
               raise;
         end;
         Ada.Text_IO.Put_Line
           ("encoded in" & Duration'Image (Ada.Calendar.Clock - Started) & " s"
            & " as a grid of" & Natural'Image (Grid_Rows) & " by"
            & Natural'Image (Grid_Columns)
            & (if Slots > 0 then "," & Slots'Image & " slots" else ""));
         if Model_Runner.Errors.Is_Error (Status) then
            Ada.Text_IO.Put_Line
              ("see: " & Model_Runner.Errors.Error_Code'Image (Status.Code));
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         else
            declare
               --  A row and the deepstack rows beside it, where it has them.
               Width : constant Model_Runner.Numerics.Element_Count :=
                 Model_Runner.Numerics.Element_Count
                   (Model_Runner.Vision.Row_Width (Eyes) * (1 + Model_Runner.Vision.Stacked_Rows (Eyes)));
               Sum : Model_Runner.Numerics.Wide_Real := 0.0;
               use type Model_Runner.Numerics.Wide_Real;
               use type Model_Runner.Numerics.Element_Count;
            begin
               for Value of Rows.all loop
                  Sum := Sum + Model_Runner.Numerics.Wide_Real (Value * Value);
               end loop;
               Ada.Text_IO.Put_Line
                 ("row 0:" & Rows (0)'Image & Rows (1)'Image & Rows (2)'Image
                  & Rows (3)'Image);
               Ada.Text_IO.Put_Line
                 ("row 1:" & Rows (Width)'Image & Rows (Width + 1)'Image
                  & Rows (Width + 2)'Image);
               Ada.Text_IO.Put_Line ("sum of squares:" & Sum'Image);
               if Dump /= "" then
                  declare
                     File : Ada.Text_IO.File_Type;
                  begin
                     Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Dump);
                     for Value of Rows.all loop
                        Ada.Text_IO.Put_Line (File, Value'Image);
                     end loop;
                     Ada.Text_IO.Close (File);
                  end;
               end if;

               --  Against what the reference runtime made of the same
               --  picture, recorded: the grid, the row count, and the rows
               --  recorded in full, each within the tolerance of its own
               --  norm.
               if Expect /= "" then
                  declare
                     File : Ada.Text_IO.File_Type;
                     Tolerance : Model_Runner.Numerics.Wide_Real := 0.01;
                     Failed : Boolean := False;
                     Checked : Natural := 0;

                     procedure Fail (Why : String) is
                     begin
                        Failed := True;
                        Ada.Text_IO.Put_Line ("see: expectation not met: " & Why);
                     end Fail;

                     --  The words of a line, one at a time.
                     function Word (Line : String; Which : Positive) return String is
                        Start : Natural := Line'First;
                        Count : Natural := 0;
                     begin
                        while Start <= Line'Last loop
                           while Start <= Line'Last and then Line (Start) = ' ' loop
                              Start := Start + 1;
                           end loop;
                           exit when Start > Line'Last;
                           declare
                              Stop : Natural := Start;
                           begin
                              while Stop <= Line'Last and then Line (Stop) /= ' ' loop
                                 Stop := Stop + 1;
                              end loop;
                              Count := Count + 1;
                              if Count = Which then
                                 return Line (Start .. Stop - 1);
                              end if;
                              Start := Stop;
                           end;
                        end loop;
                        return "";
                     end Word;
                  begin
                     Ada.Text_IO.Open (File, Ada.Text_IO.In_File, Expect);
                     while not Ada.Text_IO.End_Of_File (File) loop
                        declare
                           Line : constant String := Ada.Text_IO.Get_Line (File);
                           Key  : constant String := Word (Line, 1);
                        begin
                           if Key = "tolerance" then
                              Tolerance :=
                                Model_Runner.Numerics.Wide_Real'Value (Word (Line, 2));
                           elsif Key = "grid" then
                              if Natural'Value (Word (Line, 2)) /= Grid_Rows
                                or else Natural'Value (Word (Line, 3)) /= Grid_Columns
                              then
                                 Fail ("the grid is" & Grid_Rows'Image & " by"
                                       & Grid_Columns'Image & ", not "
                                       & Word (Line, 2) & " by " & Word (Line, 3));
                              end if;
                           elsif Key = "slots" then
                              if Natural'Value (Word (Line, 2)) /= Slots then
                                 Fail ("the slots are" & Slots'Image
                                       & ", not " & Word (Line, 2));
                              end if;
                           elsif Key = "rows" then
                              if Model_Runner.Numerics.Element_Count'Value (Word (Line, 2))
                                /= Rows.all'Length / Width
                              then
                                 Fail ("the rows are"
                                       & Model_Runner.Numerics.Element_Count'Image
                                           (Rows.all'Length / Width)
                                       & ", not " & Word (Line, 2));
                              end if;
                           elsif Key = "width" then
                              if Model_Runner.Numerics.Element_Count'Value (Word (Line, 2))
                                /= Width
                              then
                                 Fail ("the width is" & Width'Image & ", not " & Word (Line, 2));
                              end if;
                           elsif Key = "row" then
                              declare
                                 Index : constant Model_Runner.Numerics.Element_Count :=
                                   Model_Runner.Numerics.Element_Count'Value (Word (Line, 2));
                                 Apart, Norm : Model_Runner.Numerics.Wide_Real := 0.0;
                              begin
                                 if (Index + 1) * Width > Rows.all'Length then
                                    Fail ("row" & Index'Image & " is past the rows");
                                 else
                                    for D in 0 .. Width - 1 loop
                                       declare
                                          Wanted : constant Model_Runner.Numerics.Wide_Real :=
                                            Model_Runner.Numerics.Wide_Real'Value
                                              (Word (Line, 3 + Natural (D)));
                                          Got : constant Model_Runner.Numerics.Wide_Real :=
                                            Model_Runner.Numerics.Wide_Real
                                              (Rows (Index * Width + D));
                                       begin
                                          Apart := Apart + (Got - Wanted) ** 2;
                                          Norm := Norm + Wanted ** 2;
                                       end;
                                    end loop;
                                    Checked := Checked + 1;
                                    Ada.Text_IO.Put_Line
                                      ("row" & Index'Image & " apart by"
                                       & Model_Runner.Numerics.Wide_Real'Image
                                           (Model_Runner.Numerics.Sqrt (Apart)
                                            / Model_Runner.Numerics.Sqrt (Norm))
                                       & " of its norm");
                                    if Model_Runner.Numerics.Sqrt (Apart)
                                      > Tolerance * Model_Runner.Numerics.Sqrt (Norm)
                                    then
                                       Fail ("row" & Index'Image & " is further from the "
                                             & "reference's than the tolerance");
                                    end if;
                                 end if;
                              end;
                           end if;
                        end;
                     end loop;
                     Ada.Text_IO.Close (File);
                     if Checked = 0 then
                        Fail ("the expectation records no row");
                     end if;
                     if Failed then
                        Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
                     else
                        Ada.Text_IO.Put_Line
                          ("see: the expectation is met," & Checked'Image
                           & " rows within the tolerance");
                     end if;
                  end;
               end if;
            end;
            Model_Runner.Tensors.Free (Rows);
         end if;
         Model_Runner.Vision.Close (Eyes);
         Model_Runner.Images.Free (Picture);
         if On_Device then
            Model_Runner.Backend.Device.Close;
         end if;
      end;
   elsif Command = "image" then
      --  Qwen-Image 2.1's rows and first steps against the reference's;
      --  see Image_Crossing.
      declare
         function Option (Name : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return "";
         end Option;

         use Ada.Strings.Unbounded;
         Expect : constant String := Option ("--expect");
         Device : Boolean := False;
      begin
         for Index in 2 .. Ada.Command_Line.Argument_Count loop
            Device := Device or else Ada.Command_Line.Argument (Index) = "--device";
         end loop;
         if Expect = "" then
            Ada.Text_IO.Put_Line ("image: --expect FILE is required");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         elsif Image_Crossing.Run
                 ((Expect => To_Unbounded_String (Expect), On_Device => Device,
                   Model => To_Unbounded_String (Option ("--model")),
                   Text_Encoder => To_Unbounded_String (Option ("--text-encoder")),
                   VAE => To_Unbounded_String (Option ("--vae")),
                   Projector => To_Unbounded_String (Option ("--mmproj")),
                   Reference => To_Unbounded_String (Option ("--reference")),
                   Stripe_Bytes =>
                     (if Option ("--stripe-bytes") = "" then 0
                      else Long_Long_Integer'Value (Option ("--stripe-bytes"))),
                   Timeline => (for some Index in 2 .. Ada.Command_Line.Argument_Count =>
                                  Ada.Command_Line.Argument (Index) = "--device-timeline"))) /= 0
         then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;
   elsif Command = "fuzz" then
      --  Mutation fuzzing over the GGUF parser. Every case is derived from the
      --  seed and the case number, so a failure replays exactly.
      declare

         --  Read a named option with a default.
         function Option (Name : String; Default : Natural) return Natural is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Natural'Value (Ada.Command_Line.Argument (Index + 1));
               end if;
            end loop;
            return Default;
         exception
            when others =>
               return Default;
         end Option;

         Seed   : constant Natural := Option ("--seed", 1);
         Cases  : constant Natural := Natural'Max (Option ("--cases", 500), 1);
         Result : Fuzzing.Report;
         Text_Only : constant Boolean :=
           (for some J in 2 .. Ada.Command_Line.Argument_Count => Ada.Command_Line.Argument (J) = "--text-only");
         Container_Only : constant Boolean :=
           (for some J in 2 .. Ada.Command_Line.Argument_Count => Ada.Command_Line.Argument (J) = "--container-only");
      begin
         if (Text_Only and then Container_Only) or else (Require_Device and then (Text_Only or Container_Only)) then
            Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, "incompatible fuzz feedback options");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            return;
         end if;
         if not Text_Only then
            Fuzzing.Run (Interfaces.Unsigned_64 (Seed), Cases, Result);

            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "fuzz seed" & Natural'Image (Seed)
               & " cases" & Natural'Image (Result.Cases)
               & ": accepted" & Natural'Image (Result.Accepted)
               & ", rejected" & Natural'Image (Result.Rejected)
               & ", bounded" & Natural'Image (Result.Bounded)
               & ", escaped" & Natural'Image (Result.Escaped)
               & ", invalid" & Natural'Image (Result.Invalid)
               & ", slow" & Natural'Image (Result.Slow)
               & ", internal" & Natural'Image (Result.Internal)
               & ", prepared" & Natural'Image (Result.Prepared)
               & ", ran" & Natural'Image (Result.Ran)
               & ", on a device" & Natural'Image (Result.On_Device));
         end if;

         if not Container_Only then
            declare
               Text : Text_Fuzzing.Report;
            begin
               Text_Fuzzing.Run (Interfaces.Unsigned_64 (Seed), Cases, Text);
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error,
                  "text fuzz seed" & Natural'Image (Seed)
                  & " cases" & Natural'Image (Text.Cases)
                  & ": encoded" & Natural'Image (Text.Encoded)
                  & ", refused" & Natural'Image (Text.Refused)
                  & ", escaped" & Natural'Image (Text.Escaped)
                  & ", undocumented" & Natural'Image (Text.Undocumented)
                  & ", out of range" & Natural'Image (Text.Out_Of_Range)
                  & ", slow" & Natural'Image (Text.Slow)
                  & ", worst" & Natural'Image (Text.Worst) & " ms at case"
                  & Natural'Image (Text.Worst_Case));

               if not Text_Fuzzing.Is_Clean (Text)
                 or else not Text_Fuzzing.Reached_The_Merges (Text)
               then
                  Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
               end if;
            end;
         end if;
         if Text_Only then
            return;
         end if;

         if Require_Device and then Result.On_Device = 0 then
            Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, "fuzz: no case reached the required device");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
         if not Fuzzing.Is_Clean (Result) then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "first offending case:" & Natural'Image (Result.First_Bad));
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;

         --  A campaign whose files all stopped at the parser would report
         --  the same clean totals as one that drove the whole engine, and
         --  everything past the parser would be untested rather than
         --  satisfied. Failing here says which it was.
         if not Fuzzing.Reached_The_Engine (Result) then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "no mutated file reached the engine: prepared"
               & Natural'Image (Result.Prepared)
               & ", ran" & Natural'Image (Result.Ran));
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "check" then
      --  Repository and dependency-boundary checks.
      declare
         --  The first operand that is not an option: `check --short` is a
         --  gate over "..", not over a tree named --short.
         Root   : constant String :=
           (if Ada.Command_Line.Argument_Count >= 2
              and then (Ada.Command_Line.Argument (2)'Length < 2
                        or else Ada.Command_Line.Argument (2)
                                  (Ada.Command_Line.Argument (2)'First
                                   .. Ada.Command_Line.Argument (2)'First + 1)
                                /= "--")
            then Ada.Command_Line.Argument (2)
            else "..");
         Result : Checks.Report;
         Agreed : Conformance.Report;
         Moved  : Fixture_Mutation.Report;

         Failed : Boolean := False;

         --  When the gate began, against a bound on the whole of it. Four
         --  stages each inside their own bound can still add to a run
         --  nobody notices growing, which is how a half-hour gate became an
         --  hour without any one part of it looking wrong.
         Whole  : constant Ada.Calendar.Time := Ada.Calendar.Clock;

         --  And what the machine spends on the whole of it, which is what
         --  the bound is held against for the same reason the stages' are.
         Whole_Burned : constant Long_Float := Host_Load.Processor_Seconds;
         Bound  : constant Duration := 4_800.0;

         --  The suite ceiling is a regression bound for the suite that
         --  exists, not a permanent allowance for an earlier inventory.
         --  The last quiet complete 1,099-case suite used 264.09 processor
         --  seconds.  The current 1,183 cases are 7.6% more tests; scaling
         --  that measured baseline gives 284.28 seconds.  Three hundred
         --  keeps modest measurement headroom while still catching a
         --  material aggregate regression.  Re-measure this constant when
         --  the suite inventory deliberately changes again.
         Suite_CPU_Budget : constant Duration := 300.0;

         --  When the stage now running began, and how to say what it took.
         --
         --  Ada.Calendar rather than Host_Load.Now: that one is the host's
         --  load average and not a clock, which the first version of this
         --  subtracted from itself and reported a stage as taking minus
         --  eight hundredths of a second.
         Started : Ada.Calendar.Time := Ada.Calendar.Clock;

         --  And what the machine spent on it, which is the figure the bounds
         --  are held against. A wall clock measures what else the host was
         --  doing as much as what the stage did: two quiet readings of
         --  conformance differed by 2.3 times on this host, which is more
         --  than the doubling a bound exists to catch. Processor seconds
         --  barely move when something else runs, so a bound against them
         --  says something about the stage and not about the afternoon.
         Burned : Long_Float := Host_Load.Processor_Seconds;

         --  What each stage cost the machine when it was last measured on
         --  the host the figures name, and roughly twice that as the bound.
         --  Twice, because a stage that doubles has had something added to
         --  it rather than been unlucky, and the gate grew from half an hour
         --  to an hour once with nothing saying so.
         --
         --  Against processor seconds and not the wall. These are what the
         --  five read on 2026-08-20:
         --
         --    suite 3.94 and 6.28; repository checks 9.00, 11.81, 13.03
         --    and 19.39; conformance 1757.39 and 1945.01; fixtures 199.92
         --    and 211.37; fuzzing 0.28 and 0.30; about 2180 for the whole
         --
         --  The wall said 1741.85 for conformance in that run and 962 in
         --  the one before it, for the same work; the machine's own figure
         --  moved by a tenth of that. A bound wants holding against the
         --  number that describes the stage.
         --
         --  Twice the worst reading, and three times it for the two short
         --  stages. The first pass at these took one reading each and set
         --  ten seconds for a suite that read 3.94; it read 6.28 next run.
         --  The repository checks then read 9.00, 11.81, 13.03 and 19.39
         --  across four -- better than two to one, on the figure that was
         --  supposed to be the steady one.
         --
         --  A short stage is mostly the machine's other business: reading
         --  five thousand files takes what the page cache and the scheduler
         --  give it that minute. The long ones are arithmetic and hold
         --  still. So the short two get three times their worst and the
         --  long ones twice, and a bound set from a single reading is a
         --  bound set from the best of them.
         --
         --  Read again on 2026-10-03, the two short ones having outgrown
         --  theirs unnoticed -- they failed only on a quiet machine, and the
         --  machine running them was seldom quiet: the suite 45.95 and
         --  44.77 (531 tests, from the hundred-odd of August; it read 150
         --  until Device_Product_Matches_The_Processor stopped compiling
         --  every kernel on the software rasterizer listed beside the real
         --  device), the repository checks 61.56, 61.57, 61.93 and 64.46.
         --
         --  Where a host reports no processor time none of this is held at
         --  all. Host_Load reads /proc/self/stat, so that is every host but
         --  one family of them. Asking the system instead -- getrusage is
         --  POSIX and answers the same question everywhere this is built --
         --  belongs in the platform layer with a body per host, not in the
         --  tests crate, which is one directory for every host and has a
         --  check that says so. It caught this being done the wrong way.
         procedure Report_Stage (Named : String; Budget : Duration) is
            use type Ada.Calendar.Time;
            Ended : constant Ada.Calendar.Time := Ada.Calendar.Clock;
            Took  : constant Duration := Ended - Started;

            --  Zero where the host does not say, and then there is nothing
            --  to hold a bound against and the wall has to do.
            Now_Burned : constant Long_Float := Host_Load.Processor_Seconds;
            --  A start reading of zero is not a host that keeps no such
            --  number; it is a process that has barely run yet, and for the
            --  first stage the difference is the whole of it either way.
            --  What says the host keeps none is a reading of zero after the
            --  work, which no stage of this gate can honestly produce.
            Told : constant Boolean := Now_Burned > 0.0;

            Spent_On : constant Duration :=
              (if Told then Duration (Now_Burned - Burned) else Took);
         begin
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "  took: " & Named & Duration'Image (Took) & " s"
               & (if Told
                  then "," & Duration'Image (Spent_On) & " s of it the"
                       & " machine's"
                  else ""));

            if not Told then
               --  No processor time from this host, so there is nothing to
               --  hold a bound against. Saying the wall time exceeded it
               --  would be saying something about the afternoon, which is
               --  what this stopped doing; so it is said and not counted.
               if Took > Budget then
                  Ada.Text_IO.Put_Line
                    (Ada.Text_IO.Standard_Error,
                     "  note: " & Named & " took" & Duration'Image (Took)
                     & " s against a bound of" & Duration'Image (Budget)
                     & " s of the machine's time, which this host does not"
                     & " report; the bound is not held here");
               end if;

            elsif Spent_On > Budget then
               --  "Either the machine was busy or the stage grew" is what
               --  this used to say, and it could not tell which. It can:
               --  Host_Load.Publishable is the rule this repository already
               --  applies to every figure it prints, and a stage's time is a
               --  figure. The average and not Quiet_Enough here on purpose:
               --  the question is whether the machine was busy over the
               --  minute this stage ran in, which is the window the average
               --  covers and the window a sample taken now does not. Above that load the number says nothing about the
               --  stage, so it is reported and not counted -- conformance
               --  read 648, 992, 1505 and 1794 s in one day against a bound
               --  of 1250, and the difference was the machine every time.
               --
               --  A bound that fails half the time is a bound people learn
               --  to ignore, which is how a suite of twenty-eight minutes
               --  went unnoticed for months.
               if not Host_Load.Publishable (Host_Load.Now) then
                  Ada.Text_IO.Put_Line
                    (Ada.Text_IO.Standard_Error,
                     "  note: " & Named & " cost" & Duration'Image (Spent_On)
                     & " s against a bound of" & Duration'Image (Budget)
                     & " s, at a load of" & Long_Float'Image (Host_Load.Now)
                     & "; too busy for that to say anything about the "
                     & "stage, so it is not counted against it");
               else
                  Ada.Text_IO.Put_Line
                    (Ada.Text_IO.Standard_Error,
                     "  fail: " & Named & " cost" & Duration'Image (Spent_On)
                     & " s against a bound of" & Duration'Image (Budget)
                     & " s, at a load of" & Long_Float'Image (Host_Load.Now)
                     & "; the machine was quiet enough for that to mean the "
                     & "stage grew, and the bound is in tests_main beside "
                     & "this message");
                  Failed := True;
               end if;
            end if;

            Started := Ended;
            Burned := Now_Burned;
         end Report_Stage;
         Fuzzed : Fuzzing.Report;

         --  What the fixture check says about each tensor nothing read. The
         --  package reports counts and hands the naming back here, because
         --  where a line goes is this program's business rather than its.
         --  Not called "fail": what the check says about a tensor is a
         --  note, and whether the run failed is decided by the counts it
         --  returns. An allowance printed as a failure teaches the reader to
         --  skip the word.
         procedure Complain (Line : String) is
         begin
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error, "  fixtures: " & Line);
         end Complain;

         --  Whether to run only the part that asks about this host.
         --
         --  The gate is one gate and stays one: on the host that releases,
         --  'tests check' runs the suite, the checks, the conformance
         --  comparison and two fuzzing campaigns, and any of them failing
         --  fails it. What this adds is a way for another host to ask the
         --  half that is about hosts -- whether every platform body
         --  compiles, whether a path or a line ending was written one host's
         --  way -- without repeating the arithmetic, which is the same
         --  everywhere and takes the time.
         --
         --  Measured before it existed: adding the whole gate to the two
         --  native jobs took Windows from 397 seconds to 668 and macOS from
         --  521 to 844, nearly all of it a suite that had just run in the
         --  step above and a conformance sweep that had run on Linux.
         Repository_Only : Boolean := False;
         After_AUnit : Boolean := False;

         --  Write the pinned crates' warning counts down instead of
         --  comparing against them. A maintenance action rather than a
         --  check, so it runs the repository checks and nothing else: a
         --  conformance sweep is not what a caller who wants a file
         --  rewritten is asking for.
         Recording : Boolean := False;

         --  Conformance over binary32 weights alone: the hosted runner has
         --  two cores and six hours, and the whole sweep did not finish in
         --  them. The release checklist runs it whole.
         Short : Boolean := False;

         procedure Stop_After (Stage : String) is
         begin
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error, "check: failed at " & Stage & ", remaining stages unrun");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end Stop_After;
      begin
         for Index in 2 .. Ada.Command_Line.Argument_Count loop
            if Ada.Command_Line.Argument (Index) = "--repository" then
               Repository_Only := True;
            elsif Ada.Command_Line.Argument (Index) = "--after-aunit" then
               After_AUnit := True;
            elsif Ada.Command_Line.Argument (Index) = "--short" then
               Short := True;
            elsif Ada.Command_Line.Argument (Index) = "--record-warnings" then
               Recording := True;
               Repository_Only := True;
            end if;
         end loop;

         if Require_Device and then Repository_Only then
            Stop_After ("incompatible device and repository options");
            return;
         end if;
         --  Reject structural violations before launching the suite.
         if not Ada.Directories.Exists (Root & "/model_runner.gpr") then
            Stop_After ("repository (missing model_runner.gpr)");
            return;
         end if;
         Checks.Run (Root, Result, Record_Warnings => Recording);
         Report_Stage ("repository checks", 195.0);
         Failed := Failed or else not Checks.Is_Clean (Result);
         if Failed then
            Stop_After ("repository");
            return;
         end if;

         if not Repository_Only then
            if Require_Device then
               declare
                  Ready : Boolean;
               begin
                  Model_Runner.Backend.Device.Open (Ready);
                  if not Ready then
                     Stop_After ("required device unavailable");
                     return;
                  end if;
                  Model_Runner.Backend.Device.Close;
               end;
            end if;
            Ready_For_The_Suite;
         end if;
         if not Repository_Only and then not After_AUnit
           and then Run_Suite (Reporter) /= AUnit.Success
         then
            Failed := True;
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "suite: FAILED -- look for FAIL and ERROR lines above");
         elsif not Repository_Only and then not After_AUnit then
            Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, "suite: passed");
         end if;

         --  What the suite cost, which nothing said until now. Four stages
         --  reported their time and the first one did not, so a suite that
         --  had grown to twenty-four minutes was invisible in the gate's own
         --  accounting -- and a day was spent reading its silence as a hang,
         --  because AUnit prints nothing until it is finished and a timeout
         --  shorter than the stage looks exactly like one.
         --
         --  It was twenty-eight minutes until the conformance sweep stopped
         --  being run from inside it as well as beside it; the bound, set
         --  from its readings above, says loudly if anything of that size
         --  is put back.
         if not Repository_Only and then not After_AUnit then
            Report_Stage ("suite", Suite_CPU_Budget);
            if Failed then
               Stop_After ("suite");
               return;
            end if;
         end if;

         if not Repository_Only then
            --  Exercise both parsers before paying for the numeric sweep.
            Fuzzing.Run (1, 200, Fuzzed);
            Report_Stage ("fuzzing", 5.0);
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "  fuzz: cases" & Natural'Image (Fuzzed.Cases)
               & ", prepared" & Natural'Image (Fuzzed.Prepared)
               & ", ran" & Natural'Image (Fuzzed.Ran)
               & ", on a device" & Natural'Image (Fuzzed.On_Device)
               & ", escaped" & Natural'Image (Fuzzed.Escaped)
               & ", internal" & Natural'Image (Fuzzed.Internal));

            --  Clean totals and nothing reaching the engine is a campaign that
            --  proved nothing: every case stopping at the parser leaves the
            --  checks past it untested rather than satisfied. Fuzzing says so
            --  itself, and the first version of this gate did not ask -- which
            --  is why no mutation of mine could make the fuzz half fail. I was
            --  trying to make it catch a parser regression when what it was
            --  failing to check was whether the campaign did anything at all.
            if not Fuzzing.Is_Clean (Fuzzed) then
               Failed := True;
            end if;

            --  A device that was there and never asked is coverage that
            --  went away quietly, which is what the clean totals above
            --  would otherwise be read as.
            if not Fuzzing.Reached_A_Device (Fuzzed)
              or else (Require_Device and then Fuzzed.On_Device = 0)
            then
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error,
                  "  fuzz: no case was prepared for the expected device"
                  & ", so nothing malformed reached a shader");
               Failed := True;
            end if;

            if not Fuzzing.Reached_The_Engine (Fuzzed) then
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error,
                  "  fail: no mutated file reached the engine, so the fuzz "
                  & "campaign checked only the parser");
               Failed := True;
            end if;

            if Failed then
               Stop_After ("container fuzzing");
               return;
            end if;
            --  The same gate over text, which is the other untrusted input and
            --  the one nothing fuzzed. It watches the clock as well as the
            --  outcome: what it was written for was a scan whose cost grew with
            --  the text times a constant from the file format, which no
            --  correctness check could have seen.
            declare
               Texted : Text_Fuzzing.Report;
            begin
               Text_Fuzzing.Run (1, 150, Texted);
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error,
                  "  text fuzz: cases" & Natural'Image (Texted.Cases)
                  & ", encoded" & Natural'Image (Texted.Encoded)
                  & ", refused" & Natural'Image (Texted.Refused)
                  & ", escaped" & Natural'Image (Texted.Escaped)
                  & ", slow" & Natural'Image (Texted.Slow)
                  & ", worst" & Natural'Image (Texted.Worst) & " ms");

               if not Text_Fuzzing.Is_Clean (Texted) then
                  Failed := True;
               end if;

               if not Text_Fuzzing.Reached_The_Merges (Texted) then
                  Ada.Text_IO.Put_Line
                    (Ada.Text_IO.Standard_Error,
                     "  fail: no text case encoded, so the text campaign "
                     & "checked only the refusals");
                  Failed := True;
               end if;
            end;
            if Failed then
               Stop_After ("text fuzzing");
               return;
            end if;
            Started := Ada.Calendar.Clock;
            Burned := Host_Load.Processor_Seconds;
            --  In parts, side by side, each a process of its own; added up.
            Conformance.Parts.Run
              (Agreed, Short_Sweep => Short, Program => Ada.Command_Line.Command_Name,
               Integers => Conformance.Wanted_Integers, Require_Device => Require_Device);
            Report_Stage ("conformance", 4000.0);
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "  of which: fixtures built" & Duration'Image (Agreed.Built)
               & " s, reference" & Duration'Image (Agreed.Learned)
               & " s, the rest is the engine");
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "  the sweep crossed" & Natural'Image (Agreed.Architectures)
               & " architectures," & Natural'Image (Agreed.Formats)
               & " formats and" & Natural'Image (Agreed.Shapes)
               & " shapes;" & Natural'Image (Agreed.On_Device)
               & " sequences ran on a device");
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "  the reference: decoding" & Duration'Image (Agreed.Decoded)
               & " s, computing" & Duration'Image (Agreed.Computed) & " s");
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "  conformance: sequences" & Natural'Image (Agreed.Sequences)
               & ", outside tolerance" & Natural'Image (Agreed.Failures)
               & ", refused" & Natural'Image (Agreed.Refused));
            if not Conformance.Is_Clean (Agreed) then
               --  Is_Clean already asks whether the comparison ran, so a
               --  reference that compared nothing fails here. Saying which of
               --  the two it was costs a line and saves the reader guessing
               --  from a count of zero.
               if not Agreed.Ran then
                  Ada.Text_IO.Put_Line
                    (Ada.Text_IO.Standard_Error,
                     "  fail: the conformance run ran"
                     & Natural'Image (Agreed.Sequences)
                     & " sequences where its own arithmetic expects"
                     & Natural'Image (Agreed.Wanted)
                     & ", so what it did not compare is unaccounted for");
               end if;
               Failed := True;
            end if;

            if Failed then
               Stop_After ("conformance");
               return;
            end if;
            --  And whether the fixtures those comparisons run on can fail
            --  at all. A tensor nothing reads makes every comparison over
            --  that fixture weaker than its count suggests, and nothing here
            --  asked until a fixture wrote one projection twice and the two
            --  readers took different halves of it.
            Fixture_Mutation.Run (Moved, Say => Complain'Access);
            Report_Stage ("fixtures", 450.0);
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "  fixtures: tensors moved" & Natural'Image (Moved.Examined)
               & ", unread" & Natural'Image (Moved.Unread)
               & ", quiet" & Natural'Image (Moved.Quiet)
               & ", unwanted" & Natural'Image (Moved.Unwanted)
               & ", declared" & Natural'Image (Moved.Declared)
               & ", faint" & Natural'Image (Moved.Faint)
               & ", unasked" & Natural'Image (Moved.Unasked)
               & ", refused" & Natural'Image (Moved.Refused));
            if not Fixture_Mutation.Is_Clean (Moved) then
               Failed := True;
            end if;

            if Failed then
               Stop_After ("fixtures");
               return;
            end if;
            declare
               use type Ada.Calendar.Time;
               Spent : constant Duration := Ada.Calendar.Clock - Whole;
            begin
               declare
                  Ended_Burned : constant Long_Float :=
                    Host_Load.Processor_Seconds;

                  Gate_Told : constant Boolean := Ended_Burned > 0.0;

                  Gate_Spent : constant Duration :=
                    (if Gate_Told
                     then Duration (Ended_Burned - Whole_Burned)
                     else Spent);
               begin
                  if not Gate_Told then
                     if Spent > Bound then
                        Ada.Text_IO.Put_Line
                          (Ada.Text_IO.Standard_Error,
                           "  note: the gate took" & Duration'Image (Spent)
                           & " s against a bound of" & Duration'Image (Bound)
                           & " s of the machine's time, which this host does"
                           & " not report; the bound is not held here");
                     end if;

                  elsif Gate_Spent > Bound then
                     --  Same rule, same reason: a whole-run time taken on a
                     --  busy machine is not a fact about the gate.
                     if not Host_Load.Publishable (Host_Load.Now) then
                        Ada.Text_IO.Put_Line
                          (Ada.Text_IO.Standard_Error,
                           "  note: the gate cost" & Duration'Image (Gate_Spent)
                           & " s against a bound of" & Duration'Image (Bound)
                           & " s, at a load of" & Long_Float'Image
                                                    (Host_Load.Now)
                           & "; too busy to count against it");
                     else
                        Ada.Text_IO.Put_Line
                          (Ada.Text_IO.Standard_Error,
                           "  fail: the gate cost" & Duration'Image (Gate_Spent)
                           & " s against a bound of" & Duration'Image (Bound)
                           & " s, though every stage was inside its own");
                        Failed := True;
                     end if;
                  end if;
               end;
            end;

            if Failed then
               Stop_After ("gate budget");
               return;
            end if;

         end if;

         if Failed then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "fixture-check" then
      --  The fixture check on its own, for looking at one architecture's
      --  file rather than passing the gate.
      declare
         Moved : Fixture_Mutation.Report;

         procedure Complain (Line : String) is
         begin
            Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, Line);
         end Complain;
      begin
         Fixture_Mutation.Run (Moved, Say => Complain'Access);

         Ada.Text_IO.Put_Line
           (Ada.Text_IO.Standard_Error,
            "fixtures: tensors moved" & Natural'Image (Moved.Examined)
            & ", unread" & Natural'Image (Moved.Unread)
            & ", quiet" & Natural'Image (Moved.Quiet)
            & ", unwanted" & Natural'Image (Moved.Unwanted)
            & ", declared" & Natural'Image (Moved.Declared)
            & ", faint" & Natural'Image (Moved.Faint)
            & ", refused" & Natural'Image (Moved.Refused));

         if not Fixture_Mutation.Is_Clean (Moved) then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "conformance-inventory" then
      for Arch in 1 .. Conformance.Architecture_Count loop
         for Format in Tiny_Model.Weight_Format loop
            Ada.Text_IO.Put_Line (Conformance.Case_Name (Arch, Format));
         end loop;
      end loop;

   elsif Command = "conformance-case" then
      --  Feedback only. Never print the release summary for a selected host case.
      declare
         Item : Conformance.Report;
      begin
         if Ada.Command_Line.Argument_Count not in 2 | 4
           or else Ada.Command_Line.Argument (2) = ""
           or else (Ada.Command_Line.Argument_Count = 4
                    and then (Ada.Command_Line.Argument (3) /= "--arith"
                              or else Ada.Command_Line.Argument (4) /= "int8"))
         then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            return;
         end if;
         Conformance.Run (Item, Selection => Ada.Command_Line.Argument (2));
         if not Conformance.Is_Clean (Item) or else Item.Sequences = 0 then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         else
            Ada.Text_IO.Put_Line
              ("host case " & Ada.Command_Line.Argument (2)
               & (if Conformance.Wanted_Integers then " int8" else "") & " sequences" & Item.Sequences'Image);
         end if;
      end;

   elsif Command = "conformance" then
      --  Compare the engine against the independent reference implementation
      --  on the synthetic model. Needs no external model and no network.
      declare
         Result : Conformance.Report;

         --  The word after an option, or the default.
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         Short : constant Boolean :=
           (for some Index in 2 .. Ada.Command_Line.Argument_Count =>
              Ada.Command_Line.Argument (Index) = "--short");
      begin
         --  The arithmetic the sweep holds to its tolerance. Told here
         --  rather than swept as a third axis, so that reading what
         --  quantized activations cost is one command and the gate keeps
         --  its own cross product at the tight bound.
         Model_Runner.Backend.CPU.Use_Integer_Activations
           (Option ("--arith", "f32") = "int8");

         --  One part, as a process the whole sweep started: run, its report
         --  printed as its line, and nothing else -- the whole is the
         --  parent's to judge and to hold to the README.
         if Option ("--part", "") /= "" then
            if Require_Device then
               Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, "--require-device needs a complete sweep");
               Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
               return;
            end if;
            declare
               Given : constant String := Option ("--part", "");
               Slash : constant Natural := Ada.Strings.Fixed.Index (Given, "/");
               --  A part ends with the sweep that started it. Stopped once
               --  its summary was read, the check left its parts adopted by
               --  the system, and they ran an hour of every core on.
               Watched : constant Boolean := Hostkit.Parent_Watch.End_With_Parent;
               pragma Unreferenced (Watched);

               procedure Record_Case (Name : String) is
               begin
                  Ada.Text_IO.Put_Line ("host-v1 " & Name);
               end Record_Case;

               procedure Record_Device (Name : String) is
               begin
                  Ada.Text_IO.Put_Line ("device-v1 " & Name);
               end Record_Device;
            begin
               Conformance.Run
                 (Result,
                  Short_Sweep => Short,
                  Part        => Positive'Value (Given (Given'First .. Slash - 1)),
                  Parts       => Positive'Value (Given (Slash + 1 .. Given'Last)),
                  Completed   => Record_Case'Access, Device_Done => Record_Device'Access);
               Ada.Text_IO.Put_Line (Conformance.Parts.Line_Of (Result));
               if not Conformance.Is_Clean (Result) then
                  Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
               end if;
               return;
            end;
         end if;

         --  The whole, in parts side by side.
         Conformance.Parts.Run
           (Result, Short_Sweep => Short, Program => Ada.Command_Line.Command_Name,
            Integers => Option ("--arith", "f32") = "int8", Require_Device => Require_Device);

         Ada.Text_IO.Put_Line
           (Ada.Text_IO.Standard_Error,
            "conformance: sequences" & Natural'Image (Result.Sequences)
            & ", on a device" & Natural'Image (Result.On_Device)
            & ", logits compared" & Natural'Image (Result.Compared)
            & ", worst absolute" & Long_Float'Image (Result.Worst_Abs)
            & ", worst relative" & Long_Float'Image (Result.Worst_Rel)
            & ", rounded logits compared"
            & Natural'Image (Result.Lossy_Compared)
            & ", rounded worst absolute"
            & Long_Float'Image (Result.Lossy_Worst_Abs)
            & ", rounded worst relative"
            & Long_Float'Image (Result.Lossy_Worst_Rel)
            & ", cached logits compared"
            & Natural'Image (Result.Cached_Compared)
            & ", cached worst absolute"
            & Long_Float'Image (Result.Cached_Worst_Abs)
            & ", cached worst relative"
            & Long_Float'Image (Result.Cached_Worst_Rel)
            & ", tiled logits compared"
            & Natural'Image (Result.Tiled_Compared)
            & ", tiled worst absolute"
            & Long_Float'Image (Result.Tiled_Worst_Abs)
            & ", tiled worst relative"
            & Long_Float'Image (Result.Tiled_Worst_Rel)
            & ", quantized logits compared"
            & Natural'Image (Result.Integer_Compared)
            & ", quantized worst absolute"
            & Long_Float'Image (Result.Integer_Worst_Abs)
            & ", quantized worst relative"
            & Long_Float'Image (Result.Integer_Worst_Rel)
            & ", byte logits compared"
            & Natural'Image (Result.Eighth_Compared)
            & ", byte worst absolute"
            & Long_Float'Image (Result.Eighth_Worst_Abs)
            & ", byte worst relative"
            & Long_Float'Image (Result.Eighth_Worst_Rel)
            & ", nibble logits compared"
            & Natural'Image (Result.Fourth_Compared)
            & ", nibble worst absolute"
            & Long_Float'Image (Result.Fourth_Worst_Abs)
            & ", nibble worst relative"
            & Long_Float'Image (Result.Fourth_Worst_Rel)
            & ", mixed logits compared"
            & Natural'Image (Result.Mixed_Compared)
            & ", mixed worst absolute"
            & Long_Float'Image (Result.Mixed_Worst_Abs)
            & ", mixed worst relative"
            & Long_Float'Image (Result.Mixed_Worst_Rel)
            & ", outside tolerance" & Natural'Image (Result.Failures)
            & ", unlearned" & Natural'Image (Result.Unlearned)
            & ", refused" & Natural'Image (Result.Refused)
            & ", not applicable" & Natural'Image (Result.Not_Applicable)
            & ", wanted" & Natural'Image (Result.Wanted));

         if not Conformance.Is_Clean (Result) then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;

         --  The README publishes these numbers, and the support matrix names
         --  it as their only home. That made keeping them current a duty
         --  somebody had to remember, and twice nobody did: the counts there
         --  said 4 and 64 after the run had grown to 8 and 128, and the worst
         --  divergence was quoted six times smaller than it had become.
         --
         --  So the run checks the file. Every field it prints must appear
         --  there, which fails the moment the arithmetic changes -- and the
         --  moment the arithmetic changes is exactly when someone should look
         --  at what is published about it rather than find out later.
         if not Short then
            declare
               Published : constant String := Readme_Text;
            begin
               if Published'Length = 0 then
                  Ada.Text_IO.Put_Line
                    (Ada.Text_IO.Standard_Error,
                     "conformance: no README beside this crate, figures not"
                     & " checked");
               else
                  for Number of Conformance_Fields (Result) loop
                     if not Project_Tools.Text.Contains
                              (Published, Number.all)
                     then
                        Ada.Text_IO.Put_Line
                          (Ada.Text_IO.Standard_Error,
                           "conformance: the README does not say """
                           & Number.all & """, so what it publishes about "
                           & "this run is out of date");
                        Ada.Command_Line.Set_Exit_Status
                          (Ada.Command_Line.Failure);
                     end if;
                  end loop;
               end if;
            end;
         end if;
      end;

   elsif Command = "cut" then
      --  Cut text by a named pre-tokenizer rule and print each piece's
      --  length in bytes, which is what makes the cutter comparable with
      --  the other runtime's: a harness around llama.cpp's own
      --  unicode_regex_split prints the same list for the same rule. The
      --  texts come one a line, hex-encoded, so that a line end inside one
      --  is a byte and not a line.
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         Pre   : constant String := Option ("--pre", "gpt-2");
         Path  : constant String := Option ("--texts", "");

         Image  : Model_Runner.Bytes.Byte_Array_Access;
         Words  : Model_Runner.Tokenizer.Vocabulary;
         Status : E.Error_Info;
         File   : Ada.Text_IO.File_Type;

         function Unhex (Line : String) return String is
            Result : String (1 .. Line'Length / 2);
            function Digit (C : Character) return Natural
            is (if C in '0' .. '9' then Character'Pos (C) - 48
                elsif C in 'a' .. 'f' then Character'Pos (C) - 87
                else Character'Pos (C) - 55);
         begin
            for Index in Result'Range loop
               Result (Index) := Character'Val
                 (Digit (Line (Line'First + 2 * Index - 2)) * 16
                  + Digit (Line (Line'First + 2 * Index - 1)));
            end loop;
            return Result;
         end Unhex;
      begin
         if Path = "" then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error, "cut: --texts is required");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         else
            BPE_Vocabulary.Build (Pre, Image);
            declare
               Held   : aliased constant Model_Runner.Bytes.Byte_Array :=
                 Image.all;
               Source : Model_Runner.Byte_Sources.Memory.Buffer_Source
                 (Held'Access);
               Item   : Model_Runner.GGUF.Containers.Container;
            begin
               Model_Runner.GGUF.Containers.Reader.Parse
                 (Item, Source, Status => Status);
               Model_Runner.Tokenizer.Load (Words, Item, Status => Status);
               if E.Is_Error (Status) then
                  Ada.Text_IO.Put_Line
                    (Ada.Text_IO.Standard_Error,
                     "cut: " & E.Diagnostic_Code (Status.Code));
                  Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
               else
                  Ada.Text_IO.Open (File, Ada.Text_IO.In_File, Path);
                  while not Ada.Text_IO.End_Of_File (File) loop
                     declare
                        Text  : constant String :=
                          Unhex (Ada.Text_IO.Get_Line (File));
                        Ends  : Model_Runner.Tokenizer.Piece_Ends
                          (1 .. Text'Length + 1);
                        Count : Natural;
                        From  : Natural := Text'First;
                     begin
                        Model_Runner.Tokenizer.Cut
                          (Words, Text, Ends, Count, Status);
                        for Piece in 1 .. Count loop
                           if Piece > 1 then
                              Ada.Text_IO.Put (" ");
                           end if;
                           Ada.Text_IO.Put
                             (Model_Runner.Text.Trim
                                (Natural'Image (Ends (Piece) - From + 1)));
                           From := Ends (Piece) + 1;
                        end loop;
                        Ada.Text_IO.New_Line;
                     end;
                  end loop;
                  Ada.Text_IO.Close (File);
                  Model_Runner.Tokenizer.Close (Words);
               end if;
               Model_Runner.GGUF.Containers.Close (Item);
            end;
            Model_Runner.Bytes.Free (Image);
         end if;
      end;

   elsif Command = "render" then
      --  Render a conversation through a model's own chat template and print
      --  what comes out, which is what makes a template comparable with
      --  another implementation. The templates models ship are written for
      --  one, and the way to know this engine agrees with it is to set the
      --  two answers beside each other rather than to read the template
      --  twice.
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         function Given (Name : String) return Boolean is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return True;
               end if;
            end loop;
            return False;
         end Given;

         Path   : constant String := Option ("--model", "");
         System : constant String := Option ("--system", "");
         Offer  : constant String := Option ("--tools", "");
         Instead : constant String := Option ("--template", "");
         Carried : constant String := Option ("--format", "");
         Opened : constant Boolean := Given ("--generation-prompt");

         --  What the caller said about reasoning, or nothing: the three
         --  answers a template's enable_thinking may find.
         Thinking : constant Model_Runner.Templates.Thinking_Choice :=
           (if Given ("--think") then Model_Runner.Templates.Thinking_On
            elsif Given ("--no-think") then Model_Runner.Templates.Thinking_Off
            else Model_Runner.Templates.Thinking_Unstated);

         Source   : Model_Runner.Byte_Sources.Files.File_Source;
         Item     : Model_Runner.GGUF.Containers.Container;
         Words    : Model_Runner.Tokenizer.Vocabulary;
         Template : Model_Runner.Templates.Compiled;
         Talk     : Model_Runner.Conversation.History;
         Offered  : aliased Model_Runner.Tools.Definitions;
         Status   : E.Error_Info;

         --  File-backed prompts can exceed the command-line argument limit.
         --  Keep this test-tool buffer bounded while admitting 32K code prompts.
         Room : String (1 .. 1_048_576);
         Used : Natural;

         --  A template from a file rather than the model's own. The model
         --  is still read, because the beginning and end tokens a template
         --  writes are the model's; what changes is which template writes
         --  them. Without this, telling a divergence between this engine
         --  and another implementation from a divergence in one branch of
         --  a four-kilobyte template means editing the model file.
         function Template_Text return String is
            Held : Ada.Text_IO.File_Type;
            Room : String (1 .. 65_536);
            Used : Natural := 0;
         begin
            --  A carried format by name, which is how one is set beside
            --  jinja2 reading the model's own template: the model still
            --  lends its tokens, the format lends its text.
            if Carried /= "" then
               return Model_Runner.Templates.Built_In (Carried);
            end if;

            if Instead = "" then
               return Model_Runner.GGUF.Containers.String_Value
                 (Item, "tokenizer.chat_template");
            end if;

            Ada.Text_IO.Open (Held, Ada.Text_IO.In_File, Instead);
            while not Ada.Text_IO.End_Of_File (Held) loop
               declare
                  Line : constant String := Ada.Text_IO.Get_Line (Held);
               begin
                  exit when Used + Line'Length + 1 > Room'Length;
                  Room (Used + 1 .. Used + Line'Length) := Line;
                  Used := Used + Line'Length + 1;
                  Room (Used) := Character'Val (10);
               end;
            end loop;
            Ada.Text_IO.Close (Held);

            --  A file ends with a newline and a template that was written
            --  as one line does not: the last one is dropped so that what
            --  is compiled is what the file says.
            return (if Used > 0 then Room (1 .. Used - 1) else "");
         end Template_Text;
      begin
         if Path = "" then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error, "render: --model is required");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         else
            Model_Runner.Byte_Sources.Files.Open
              (Source, Path, Status => Status);
            if E.Is_Error (Status) then
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error,
                  "render: " & E.Diagnostic_Code (Status.Code));
               Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
               return;
            end if;

            Model_Runner.GGUF.Containers.Reader.Parse
              (Item, Source, Status => Status);

            --  The template's own text, and nothing else: what a crossing
            --  against another implementation hands that implementation.
            if E.Is_Ok (Status) and then Given ("--show-template") then
               declare
                  Text : constant String := Template_Text;
               begin
                  String'Write
                    (Ada.Text_IO.Text_Streams.Stream
                       (Ada.Text_IO.Standard_Output),
                     Text);
               end;
               return;
            end if;

            if E.Is_Ok (Status) then
               Model_Runner.Tokenizer.Load (Words, Item, Status => Status);
            end if;

            --  The two tokens a template names, as the crossing needs
            --  them to hand jinja2 the same text this render was given.
            if E.Is_Ok (Status) and then Given ("--show-tokens") then
               Ada.Text_IO.Put_Line
                 (Model_Runner.Tokenizer.Token_Text
                    (Words, Model_Runner.Tokenizer.Beginning_Token (Words)));
               Ada.Text_IO.Put_Line
                 (Model_Runner.Tokenizer.Token_Text
                    (Words, Model_Runner.Tokenizer.End_Token (Words)));
               return;
            end if;

            if E.Is_Ok (Status) then
               Model_Runner.Templates.Compile
                 (Template, Template_Text, Status => Status);
            end if;

            if E.Is_Ok (Status) then
               Model_Runner.Conversation.Open (Talk, Status => Status);
            end if;

            if E.Is_Ok (Status) and then System /= "" then
               Model_Runner.Conversation.Set_System (Talk, System, Status);
            end if;

            --  The turns, in the order they were written rather than in
            --  an order this program decides: a conversation is a sequence
            --  and a comparison against another implementation has to be
            --  able to say which sequence. --prompt is a user turn,
            --  --assistant a reply, --calls the calls that reply asked for,
            --  and --tool an answer handed back -- which is a turn of its
            --  own and not the person speaking, because a template that
            --  reads tools writes it differently from both other roles.
            declare
               Index : Natural := 2;

               --  Where the first --system stands, which Set_System took.
               function First_System_At return Natural is
               begin
                  for At_Word in 2 .. Ada.Command_Line.Argument_Count loop
                     if Ada.Command_Line.Argument (At_Word) = "--system" then
                        return At_Word;
                     end if;
                  end loop;
                  return 0;
               end First_System_At;
               First_System : constant Natural := First_System_At;
            begin
               while E.Is_Ok (Status)
                 and then Index < Ada.Command_Line.Argument_Count
               loop
                  declare
                     Name  : constant String :=
                       Ada.Command_Line.Argument (Index);
                     Value : constant String :=
                       Ada.Command_Line.Argument (Index + 1);
                  begin
                     if Name = "--prompt" then
                        Model_Runner.Conversation.Append
                          (Talk, Model_Runner.Conversation.User_Role, Value,
                           Status);
                        Index := Index + 2;
                     elsif Name = "--prompt-file" then
                        Model_Runner.Conversation.Append
                          (Talk, Model_Runner.Conversation.User_Role,
                           Project_Tools.Files.Read_Raw_File (Value), Status);
                        Index := Index + 2;
                     elsif Name = "--tool-file" then
                        Model_Runner.Conversation.Append
                          (Talk, Model_Runner.Conversation.Tool_Role,
                           Project_Tools.Files.Read_Raw_File (Value), Status);
                        Index := Index + 2;
                     elsif Name = "--developer" then
                        Model_Runner.Conversation.Append
                          (Talk, Model_Runner.Conversation.Developer_Role,
                           Value, Status);
                        Index := Index + 2;
                     elsif Name = "--prompt-parts" then
                        --  A user turn whose content is a list of parts.
                        Model_Runner.Conversation.Append_Parts
                          (Talk, Model_Runner.Conversation.User_Role, Value,
                           Status);
                        Index := Index + 2;
                     elsif Name = "--system" and then Index > First_System
                     then
                        --  A second system turn, appended where it stands:
                        --  the first was set before the loop.
                        Model_Runner.Conversation.Append
                          (Talk, Model_Runner.Conversation.System_Role, Value,
                           Status);
                        Index := Index + 2;
                     elsif Name = "--assistant" then
                        Model_Runner.Conversation.Append_Asking
                          (Talk, Value, Status);
                        Index := Index + 2;
                     elsif Name = "--calls" then
                        declare
                           Asked : Model_Runner.Tools.Calls;
                        begin
                           --  Read the way a reply's calls are read, so
                           --  that what the comparison renders is what a
                           --  conversation would hold and not a second
                           --  spelling written for the test.
                           Model_Runner.Tools.Read_Calls
                             (Asked, "<tool_call>" & Value & "</tool_call>",
                              Status);
                           for Which in 1 ..
                             Model_Runner.Tools.Count (Asked)
                           loop
                              exit when E.Is_Error (Status);
                              Model_Runner.Conversation.Append_Call
                                (Talk,
                                 Model_Runner.Tools.Called (Asked, Which),
                                 Model_Runner.Tools.Arguments (Asked, Which),
                                 Status);
                           end loop;
                           Model_Runner.Tools.Close (Asked);
                        end;
                        Index := Index + 2;
                     elsif Name = "--tool" then
                        Model_Runner.Conversation.Append
                          (Talk, Model_Runner.Conversation.Tool_Role, Value,
                           Status);
                        Index := Index + 2;
                     elsif Name = "--assistant-parts" then
                        Model_Runner.Conversation.Append_Parts
                          (Talk, Model_Runner.Conversation.Assistant_Role,
                           Value, Status);
                        Index := Index + 2;
                     elsif Name = "--tool-parts" then
                        Model_Runner.Conversation.Append_Parts
                          (Talk, Model_Runner.Conversation.Tool_Role, Value,
                           Status);
                        Index := Index + 2;
                     else
                        Index := Index + 1;
                     end if;
                  end;
               end loop;
            end;

            if E.Is_Ok (Status) and then Offer /= "" then
               Model_Runner.Tools.Read (Offered, Offer, Status);
            end if;

            if E.Is_Ok (Status) then
               Model_Runner.Templates.Render
                 (Template, Talk,
                  Model_Runner.Tokenizer.Token_Text
                    (Words, Model_Runner.Tokenizer.Beginning_Token (Words)),
                  Model_Runner.Tokenizer.Token_Text
                    (Words, Model_Runner.Tokenizer.End_Token (Words)),
                  Opened, Room, Used, Status,
                  Thinking => Thinking,
                  Tools => Offered'Access);
            end if;

            if E.Is_Error (Status) then
               Ada.Text_IO.Put
                 (Ada.Text_IO.Standard_Error,
                  "render: " & E.Diagnostic_Code (Status.Code));
               --  And what the engine named beside the code: the construct
               --  refused, a path, the message a template raised.
               for P in 1 .. Status.Parameter_Total loop
                  if E."=" (Status.Parameters (P).Kind, E.Param_Text)
                    or else E."=" (Status.Parameters (P).Kind,
                                   E.Param_Identifier)
                    or else E."=" (Status.Parameters (P).Kind, E.Param_Path)
                  then
                     Ada.Text_IO.Put
                       (Ada.Text_IO.Standard_Error,
                        " " & Model_Runner.Text.To_String
                                (Status.Parameters (P).Name)
                        & "=" & Model_Runner.Text.To_String
                                  (Status.Parameters (P).Text_Value));
                  end if;
               end loop;
               --  And where it was, for an error the engine did not expect.
               for F in 1 .. Status.Frame_Total loop
                  Ada.Text_IO.Put
                    (Ada.Text_IO.Standard_Error,
                     " at " & Model_Runner.Text.To_String (Status.Frames (F)));
               end loop;
               Ada.Text_IO.New_Line (Ada.Text_IO.Standard_Error);
               Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            else
               --  Through the stream rather than through Put, because
               --  Text_IO ends an unterminated line when it closes and a
               --  rendered prompt is exactly what must not gain a newline
               --  it did not have.
               String'Write
                 (Ada.Text_IO.Text_Streams.Stream (Ada.Text_IO.Standard_Output),
                  Room (1 .. Used));
            end if;

            Model_Runner.Tools.Close (Offered);
            Model_Runner.Conversation.Close (Talk);
            Model_Runner.Templates.Close (Template);
            Model_Runner.Tokenizer.Close (Words);
            Model_Runner.GGUF.Containers.Close (Item);
            Model_Runner.Byte_Sources.Files.Close (Source);
         end if;
      end;

   elsif Command = "imatrix" then
      --  Collect an importance matrix by running a corpus through the
      --  model, which is the other half of --imatrix above.
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         function Number (Name : String; Default : Natural) return Natural is
            Said : constant String := Option (Name, "");
         begin
            if Said = "" then
               return Default;
            end if;
            return Natural'Value (Said);
         exception
            when others =>
               return Default;
         end Number;

         Result : Imatrix_Run.Report;
      begin
         if Option ("--model", "") = "" or else Option ("--out", "") = "" then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "imatrix: --model and --out are required");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            return;
         end if;

         Imatrix_Run.Run
           (Path    => Option ("--model", ""),
            Text    =>
              Option ("--text", "../tests/fixtures/perplexity-corpus.txt"),
            Chunk   => Positive'Max (2, Number ("--chunk", 512)),
            Chunks  => Number ("--chunks", 0),
            Threads => Number ("--threads",
                               Model_Runner.Platform.Core_Count - 1),
            Into    => Option ("--out", ""),
            Result  => Result,
            Backend => Backend_Of (Option ("--backend", "cpu")),
            Process_Output =>
              (for some Index in 2 .. Ada.Command_Line.Argument_Count =>
                 Ada.Command_Line.Argument (Index) = "--process-output"));

         Ada.Text_IO.Put_Line
           (Ada.Text_IO.Standard_Error, Imatrix_Run.Summary (Result));

         if not Result.Ran then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "quantize" then
      --  Write a model out again in another format, and say whether the
      --  bytes are the ones another implementation writes.
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         Result : Quantize_Run.Report;
      begin
         if Option ("--model", "") = "" or else Option ("--format", "") = ""
         then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "quantize: --model and --format are required");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            return;
         end if;

         Quantize_Run.Run
           (Path    => Option ("--model", ""),
            Format  => Option ("--format", ""),
            Into    => Option ("--out", ""),
            Against => Option ("--against", ""),
            Matrix  => Option ("--imatrix", ""),
            Result  => Result);

         Ada.Text_IO.Put_Line
           (Ada.Text_IO.Standard_Error, Quantize_Run.Summary (Result));

         if not Result.Ran then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "tokenizer-cross" then
      --  The engine's tokenizer against llama-tokenize over real files;
      --  see Tokenizer_Cross.
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         Result : Tokenizer_Cross.Report;
      begin
         if Option ("--models", "") = "" then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "tokenizer-cross: --models is required");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            return;
         end if;
         Tokenizer_Cross.Run
           (Llama   =>
              Option ("--llama",
                      "llama-tokenize"),
            Models  => Option ("--models", ""),
            Corpus  => Option ("--corpus", "fixtures/tokenizer-cross.txt"),
            Scratch => "obj/tokenizer-cross",
            Result  => Result);
         Ada.Text_IO.Put_Line
           ("models" & Natural'Image (Result.Models) & ", cases"
            & Natural'Image (Result.Cases) & ", agree"
            & Natural'Image (Result.Agreed) & ", differ"
            & Natural'Image (Result.Differed) & ", failed"
            & Natural'Image (Result.Failed));
         if Result.Differed > 0 or else Result.Failed > 0
           or else Result.Models = 0
         then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "dump-states" then
      --  The stack's final states and the model's own likeliest next
      --  tokens over a list of texts, for training a block past it
      --  outside the program; see State_Dump.
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         Result : State_Dump.Report;
      begin
         if Option ("--model", "") = "" or else Option ("--texts", "") = ""
           or else Option ("--out", "") = ""
         then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "dump-states: --model, --texts and --out are required");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            return;
         end if;
         State_Dump.Run
           (Model   => Option ("--model", ""),
            Texts   => Option ("--texts", ""),
            Into    => Option ("--out", ""),
            Backend => Backend_Of (Option ("--backend", "device")),
            Top     => Positive'Value (Option ("--top", "8")),
            Most    => Positive'Value (Option ("--most", "4096")),
            Result  => Result,
            Round   => Option ("--arith", "int8") = "int8",
            Check   =>
              (for some Index in 2 .. Ada.Command_Line.Argument_Count =>
                 Ada.Command_Line.Argument (Index) = "--check-block"));
         if Result.Failed or else Result.Texts = 0 then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "perplexity" then
      --  What a quantization costs the model's predictions, which is the
      --  half of the format table this repository has always asserted and
      --  never measured.
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         function Number (Name : String; Default : Natural) return Natural is
            Said : constant String := Option (Name, "");
         begin
            if Said = "" then
               return Default;
            end if;
            return Natural'Value (Said);
         exception
            when others =>
               return Default;
         end Number;

         function Given (Name : String) return Boolean is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return True;
               end if;
            end loop;
            return False;
         end Given;

         function Cache_Of
           (Word : String) return Model_Runner.Llama.Cache_Precision
         is
         begin
            for Mode in Model_Runner.Llama.Cache_Precision loop
               if Model_Runner.Llama.Cache_Name (Mode) = Word then
                  return Mode;
               end if;
            end loop;
            return Model_Runner.Llama.Exact;
         end Cache_Of;

         function Cache_Is_Named (Word : String) return Boolean is
         begin
            for Mode in Model_Runner.Llama.Cache_Precision loop
               if Model_Runner.Llama.Cache_Name (Mode) = Word then
                  return True;
               end if;
            end loop;
            return False;
         end Cache_Is_Named;

         function Values_Of
           (Word : String) return Model_Runner.Llama.Value_Precision
         is
         begin
            if Word = Model_Runner.Llama.Cache_Name
                        (Model_Runner.Llama.Eighth)
            then
               return Model_Runner.Llama.Value_Eighth;
            elsif Word = Model_Runner.Llama.Cache_Name
                           (Model_Runner.Llama.Fourth)
            then
               return Model_Runner.Llama.Value_Fourth;
            else
               return Model_Runner.Llama.Same_As_Keys;
            end if;
         end Values_Of;

         function Values_Are_Named (Word : String) return Boolean
         is (Word = ""
             or else Word = Model_Runner.Llama.Cache_Name
                              (Model_Runner.Llama.Eighth)
             or else Word = Model_Runner.Llama.Cache_Name
                              (Model_Runner.Llama.Fourth));

         Result : Perplexity_Run.Report;

         --  The rotation's factor, a real number: read as a whole one, 1.5
         --  was refused, read as nothing, and the run took the unasked
         --  factor without a word.
         Scale_Text : constant String := Option ("--rope-scale", "");
         Scale      : Model_Runner.Numerics.Wide_Real := 0.0;

         Cache_Text : constant String := Option ("--kv-cache", "f32");
         Value_Text : constant String := Option ("--kv-values", "");
         Against_Cache_Text : constant String :=
           Option ("--against-kv-cache", "f32");
         Against_Value_Text : constant String :=
           Option ("--against-kv-values", "");
         Comparing_Caches : constant Boolean :=
           Given ("--against-kv-cache") or else
           Given ("--against-kv-values");
         use type Model_Runner.Numerics.Wide_Real;
      begin
         if Option ("--model", "") = "" then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error, "perplexity: --model is required");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            return;
         end if;

         if not Cache_Is_Named (Cache_Text)
           or else not Cache_Is_Named (Against_Cache_Text)
         then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "perplexity: cache modes are f32, f16, q8, q4, f8_e4m3, or q4t");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            return;
         end if;

         if not Values_Are_Named (Value_Text)
           or else not Values_Are_Named (Against_Value_Text)
         then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "perplexity: --kv-values modes are q8 or q4");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            return;
         end if;

         if Scale_Text /= "" then
            begin
               Scale := Model_Runner.Numerics.Wide_Real'Value (Scale_Text);
            exception
               when Constraint_Error =>
                  Scale := -1.0;
            end;
            if Scale <= 0.0 then
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error,
                  "perplexity: --rope-scale takes a positive number, not "
                  & Scale_Text);
               Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
               return;
            end if;
         end if;

         --  The arithmetic, as --arith names it: binary32 unasked, which is
         --  what the format table in the README was measured with -- the
         --  weights' price alone -- and int8 as `run` multiplies and as
         --  llama-perplexity does, twenty times quicker on the processor.
         Model_Runner.Backend.CPU.Use_Integer_Activations
           (Roles_Named (Option ("--arith", "f32")));

         Perplexity_Run.Run
           (Path    => Option ("--model", ""),
            Against => Option ("--against", ""),
            Text    =>
              Option ("--text", "../tests/fixtures/speed-prompt-long.txt"),
            Chunk   => Positive'Max (2, Number ("--chunk", 512)),
            Chunks  => Number ("--chunks", 0),
            Threads => Number ("--threads",
                               Model_Runner.Platform.Core_Count - 1),
            Backend => Backend_Of (Option ("--backend", "cpu")),
            Anyway  => Given ("--anyway"),
            Waiting => Number ("--wait", 0),
            Result  => Result,
            Repack  => Unasked_Layout
                         (Option ("--model", ""),
                          Backend_Of (Option ("--backend", "cpu"))),
            Stretch => Option ("--rope-scaling", ""),
            Factor  => Scale,
            Cache   => Cache_Of (Cache_Text),
            Values  => Values_Of (Value_Text),
            Compare_Cache => Comparing_Caches,
            Against_Cache => Cache_Of (Against_Cache_Text),
            Against_Values => Values_Of (Against_Value_Text));

         Ada.Text_IO.Put_Line
           (Ada.Text_IO.Standard_Error, Perplexity_Run.Summary (Result));

         --  A run that measured nothing is a failure, for the reason every
         --  other campaign here gives: an "I did nothing" that exits with a
         --  success is indistinguishable from an "I did".
         if not Result.Ran then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "agent-eval" then
      --  The agent loop closed against a real model: a task posed, a call
      --  the grammar shaped, a tool's answer, and the reply it makes true.
      --  Gated like the other model campaigns, and out of the default gate.
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         function Number (Name : String; Default : Natural) return Natural is
            Said : constant String := Option (Name, "");
         begin
            if Said = "" then
               return Default;
            end if;
            return Natural'Value (Said);
         exception
            when others =>
               return Default;
         end Number;

         function Given (Name : String) return Boolean is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return True;
               end if;
            end loop;
            return False;
         end Given;

         Result : Agent_Eval.Report;
      begin
         if Option ("--model", "") = "" then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error, "agent-eval: --model is required");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            return;
         end if;

         Agent_Eval.Run
           (Path    => Option ("--model", ""),
            Threads => Number ("--threads",
                               Model_Runner.Platform.Core_Count - 1),
            Backend => Backend_Of (Option ("--backend", "cpu")),
            Anyway      => Given ("--anyway"),
            Waiting     => Number ("--wait", 0),
            Trace       => Given ("--trace"),
            Report_Path => Option ("--report", ""),
            Format      => Option ("--chat-template", ""),
            Context     => Number ("--context-size", 8_192),
            Arithmetic  => Option ("--arith", ""),
            Result      => Result);

         Ada.Text_IO.Put_Line
           (Ada.Text_IO.Standard_Error, Agent_Eval.Summary (Result));

         --  A run that scored nothing is a failure, the same reason every
         --  campaign here gives: a "did nothing" that exits with a success
         --  cannot be told from a "did".
         if not Result.Ran then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "tokenize" then
      --  Encode a prompt with a model's own vocabulary and print the
      --  identifiers, which is what makes a tokenizer comparable with
      --  another implementation. The counterpart in llama.cpp prints the
      --  same list, so the two can be set beside each other.
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         --  A flag rather than a value, so it is looked for over the whole
         --  argument list and not only where a value would follow.
         function Given (Name : String) return Boolean is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return True;
               end if;
            end loop;
            return False;
         end Given;

         Path    : constant String := Option ("--model", "");
         Prompt  : constant String :=
           (if Given ("--prompt-file") then Project_Tools.Files.Read_Raw_File (Option ("--prompt-file", ""))
            else Option ("--prompt", "Hello"));
         Special : constant Boolean := Given ("--special");

         Source : Model_Runner.Byte_Sources.Files.File_Source;
         Item   : Model_Runner.GGUF.Containers.Container;
         Words  : Model_Runner.Tokenizer.Vocabulary;
         Status : E.Error_Info;
         --  A token is at least a byte, so the prompt's length and the two
         --  markers are room enough; a fixed four thousand refused a prompt
         --  of a few pages.
         Tokens : Model_Runner.Tokenizer.Token_Array
           (1 .. Prompt'Length + 2);
         Used   : Natural;
      begin
         if Path = "" then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error, "tokenize: --model is required");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         else
            Model_Runner.Byte_Sources.Files.Open (Source, Path, Status => Status);
            if E.Is_Error (Status) then
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error, "tokenize: cannot open " & Path);
               Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            else
               Model_Runner.GGUF.Containers.Reader.Parse
                 (Item, Source, Model_Runner.Limits.Default_Model_Limits,
                  null, null, Status);

               if E.Is_Error (Status) then
                  Ada.Text_IO.Put_Line
                    (Ada.Text_IO.Standard_Error,
                     "tokenize: " & E.Diagnostic_Code (Status.Code));
                  Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
               else
                  Model_Runner.Tokenizer.Load
                    (Words, Item, Model_Runner.Limits.Default_Model_Limits,
                     Status);

                  if E.Is_Error (Status) then
                     Ada.Text_IO.Put_Line
                       (Ada.Text_IO.Standard_Error,
                        "tokenize: " & E.Diagnostic_Code (Status.Code));
                     Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
                  else
                     --  --special asks for the markers the vocabulary's own
                     --  policy adds, which is what the counterpart in
                     --  llama.cpp does by default. Without it the two differ
                     --  by those markers and the difference is the tool's
                     --  rather than the engine's; with it, a vocabulary that
                     --  wraps its text in two pieces and an engine that does
                     --  not can be told apart. A published jina-bert-v2 was
                     --  such a case.
                     Model_Runner.Tokenizer.Encode
                       (Words, Prompt,
                        Special
                          and then Model_Runner.Tokenizer.Adds_Beginning
                                     (Words),
                        Special
                          and then Model_Runner.Tokenizer.Adds_End (Words),
                        Tokens, Used, Status);

                     if E.Is_Error (Status) then
                        Ada.Text_IO.Put_Line
                          (Ada.Text_IO.Standard_Error,
                           "tokenize: " & E.Diagnostic_Code (Status.Code));
                        Ada.Command_Line.Set_Exit_Status
                          (Ada.Command_Line.Failure);
                     else
                        Ada.Text_IO.Put ("[");
                        for Index in 1 .. Used loop
                           if Index > 1 then
                              Ada.Text_IO.Put (", ");
                           end if;
                           Ada.Text_IO.Put
                             (Model_Runner.Text.Image
                                (Long_Long_Integer (Tokens (Index))));
                        end loop;
                        Ada.Text_IO.Put_Line ("]");
                     end if;
                  end if;

                  Model_Runner.Tokenizer.Close (Words);
                  Model_Runner.GGUF.Containers.Close (Item);
               end if;

               Model_Runner.Byte_Sources.Files.Close (Source);
            end if;
         end if;
      end;

   elsif Command = "outside" then
      --  Run somebody else's measuring tool through this repository's own
      --  load gate.
      --
      --  Every comparison the README publishes has two sides, and until now
      --  only one of them passed a bound. `tests speed` and `tests
      --  benchmark` refuse a busy machine; llama-bench is run by hand, and a
      --  reading of it taken straight after a build read half what a settled
      --  one did -- which was noticed, discarded and written down, but only
      --  because the number was absurd. A reading that is merely ten per
      --  cent wrong would have been published.
      --
      --  So: wait for the machine the same way, say what the load was before
      --  and after, and hand the command whatever it wants. The output is
      --  the other tool's own; nothing here reads or reformats it, because
      --  what is being gated is when it runs and not what it says.
      declare
         function Given (Name : String) return Boolean is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return True;
               end if;
            end loop;
            return False;
         end Given;

         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         function Minutes return Natural is
         begin
            return Natural'Value (Option ("--wait", ""));
         exception
            when others =>
               return 0;
         end Minutes;

         --  Where the command begins: everything after a bare "--", so the
         --  other tool's own options cannot be mistaken for these.
         Marker : Natural := 0;
      begin
         for Index in 2 .. Ada.Command_Line.Argument_Count loop
            if Ada.Command_Line.Argument (Index) = "--" then
               Marker := Index;
               exit;
            end if;
         end loop;

         if Marker = 0 or else Marker = Ada.Command_Line.Argument_Count then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "usage: tests outside [--wait MINUTES] [--anyway] "
               & "-- COMMAND [ARGUMENT ...]");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            return;
         end if;

         if not Host_Load.Settle (Minutes, Given ("--anyway")) then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            return;
         end if;

         declare
            Before : constant Long_Float := Host_Load.Now;

            Named : constant String := Ada.Command_Line.Argument (Marker + 1);

            --  Spawned rather than run through the process helper this
            --  repository uses elsewhere, because that one collects the
            --  child's output to inspect it and here the child's output is
            --  the whole point: it goes to the reader's terminal untouched.
            Args : GNAT.OS_Lib.Argument_List
                     (1 .. Ada.Command_Line.Argument_Count - Marker - 1);

            Program : GNAT.OS_Lib.String_Access :=
              GNAT.OS_Lib.Locate_Exec_On_Path (Named);

            Status : Integer;
         begin
            if not GNAT.OS_Lib."/=" (Program, null) then
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error,
                  "no such command: " & Named);
               Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
               return;
            end if;

            for Index in Args'Range loop
               Args (Index) :=
                 new String'(Ada.Command_Line.Argument (Marker + 1 + Index));
            end loop;

            Status := GNAT.OS_Lib.Spawn (Program.all, Args);

            for Index in Args'Range loop
               GNAT.OS_Lib.Free (Args (Index));
            end loop;
            GNAT.OS_Lib.Free (Program);

            --  Both ends, as every figure this repository publishes carries
            --  them: the one before says the run began on a quiet machine
            --  and the one after says whether it stayed that way.
            Ada.Text_IO.Put_Line
              ("load " & Model_Runner.Text.Image (Before, 2)
               & " to " & Model_Runner.Text.Image (Host_Load.Now, 2));

            if Status /= 0 then
               Ada.Command_Line.Set_Exit_Status
                 (Ada.Command_Line.Exit_Status (Status));
            end if;
         end;
      end;

   elsif Command = "external-model" then
      --  Validate a model the user already has. Nothing is downloaded, and a
      --  missing file is a skip rather than a failure.
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         function Number (Name : String; Default : Positive) return Positive is
         begin
            return Positive'Value (Option (Name, ""));
         exception
            when others =>
               return Default;
         end Number;

         function Mode_Of (Word : String) return Model_Runner.Llama.Repack_Mode
         is
         begin
            for Mode in Model_Runner.Llama.Repack_Mode loop
               if Model_Runner.Llama.Repack_Name (Mode) = Word then
                  return Mode;
               end if;
            end loop;
            return Model_Runner.Llama.No_Repack;
         end Mode_Of;

         function Cache_Of
           (Word : String) return Model_Runner.Llama.Cache_Precision
         is
         begin
            for Mode in Model_Runner.Llama.Cache_Precision loop
               if Model_Runner.Llama.Cache_Name (Mode) = Word then
                  return Mode;
               end if;
            end loop;
            return Model_Runner.Llama.Exact;
         end Cache_Of;

         function Bytes (Name : String) return Interfaces.Unsigned_64 is
         begin
            return Interfaces.Unsigned_64'Value (Option (Name, "0"));
         exception
            when others =>
               return 0;
         end Bytes;

         function Present (Name : String) return Boolean is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return True;
               end if;
            end loop;
            return False;
         end Present;

         function Auxiliary_Count return Natural is
            Count : Natural := 0;
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) in "--shard" | "--ple"
               then
                  Count := Count + 1;
               end if;
            end loop;
            return Count;
         end Auxiliary_Count;

         Path   : constant String := Option ("--model", "");
         Result : External_Model.Report;
         Count  : constant Natural := Auxiliary_Count;
         Auxiliary : Model_Runner.Text.Bounded_List (1 .. Count);
         Added  : Natural := 0;
      begin
         for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
            if Ada.Command_Line.Argument (Index) in "--shard" | "--ple"
            then
               Added := Added + 1;
               Auxiliary (Added) := Model_Runner.Text.To_Bounded
                 (Ada.Command_Line.Argument (Index + 1));
            end if;
         end loop;

         External_Model.Run
           (Path    => Path,
            Prompt  => Option ("--prompt", "Hello"),
            Tokens  => Number ("--max-tokens", 16),
            Threads => Number ("--threads", 4),
            Expect  => Option ("--expect", ""),
            Backend => Backend_Of (Option ("--backend", "cpu")),
            Draft   => Option ("--draft-model", ""),
            Draft_Tokens => Number ("--draft-tokens", 4),
            Repack  => Mode_Of (Option ("--repack", "none")),
            Auxiliary => Auxiliary,
            Require_External_PLE => Present ("--require-external-ple"),
            Cache => Cache_Of (Option ("--kv-cache", "f32")),
            Expert_Cache => Bytes ("--expert-cache"),
            Panel_Cache => Option ("--panel-cache", ""),
            Result  => Result);

         Ada.Text_IO.Put_Line
           (Ada.Text_IO.Standard_Error, External_Model.Summary (Result));

         if Result.Result in External_Model.Rejected | External_Model.Failed
         then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "docs" then
      --  Regenerate the documentation that is derived from the Ada registries.
      declare
         Root    : constant String :=
           (if Ada.Command_Line.Argument_Count >= 2
            then Ada.Command_Line.Argument (2)
            else "..");
         Written : Boolean;
      begin
         Docs_Generation.Write_Error_Reference (Root, Written);
         if Written then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "wrote " & Root & "/docs/error-codes.md");
         else
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "could not write the error-code reference");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "editor-probe" then
      --  The line editor at this process's own terminal.  Pseudo-terminal
      --  cases start this command so its raw-mode paths are exercised in the
      --  instrumented test partition, rather than in a separately built
      --  model_runner executable.
      declare
         package Ch renames Model_Runner.CLI.Choosers;
         package Names renames Model_Runner.Framework.Name_Lists;
         use type Ch.Line_End;

         Catalog : aliased Model_Runner.Localization.Catalog;
         Screen  : Model_Runner.Presentation.Console;

         function Complete (Before : String) return Names.Vector is
            Result : Names.Vector;
         begin
            if Before = "/t" or else Before = "/ta" or else Before = "/task" then
               Result.Append ("/task");
               Result.Append ("/tasks");
            elsif Ada.Strings.Fixed.Index (Before, "REQ-", Ada.Strings.Backward) > 0 then
               Result.Append ("REQ-001");
               Result.Append ("REQ-002");
            elsif Before'Length >= 3
              and then Before (Before'Last - 2 .. Before'Last) = "uni"
            then
               Result.Append ("unique");
            elsif Before = "wrong" then
               Result.Append ("unique");
            elsif Before = "sha" or else Before = "shared-" then
               Result.Append ("shared-one");
               Result.Append ("shared-two");
            elsif Before = "map" or else Before = "permission." then
               Result.Append ("permission.alpha");
               Result.Append ("permission.beta");
            elsif Before = "/h" then
               Result.Append ("/help");
               Result.Append ("/history");
            elsif Before'Length >= 4
              and then Before (Before'First .. Before'First + 3) = "grid"
            then
               for Index in 1 .. 205 loop
                  Result.Append ("grid-" & Ada.Strings.Fixed.Trim (Index'Image, Ada.Strings.Both));
               end loop;
            elsif Before = "path=ab" then
               Result.Append ("path=abc");
               Result.Append ("path=abd");
            elsif Before = "say ""my dir/x" then
               Result.Append ("""my dir/xray");
            end if;
            return Result;
         end Complete;

         function Describe (Word : String) return String is
           (if Word'Length >= 4 and then Word (Word'First .. Word'First + 3) = "REQ-"
            then Word & " requirement" else "");

         Notice_Pending : Boolean := True;
         function Notice return String is
         begin
            if Notice_Pending then
               Notice_Pending := False;
               return "editor background notice";
            end if;
            return "";
         end Notice;
      begin
         declare
            Program : constant String :=
              Ada.Directories.Full_Name (Model_Runner.Platform.Executable_Directory);
            Beside  : constant String :=
              Ada.Directories.Containing_Directory (Ada.Directories.Containing_Directory (Program))
              & "/resources/messages/catalog.txt";
         begin
            Model_Runner.Localization.Open
              (Catalog, (if Ada.Directories.Exists (Beside) then Beside
                         else Model_Runner.Platform.Catalog_Path), "en");
         end;
         Model_Runner.Presentation.Open
           (Screen, Catalog'Unchecked_Access, Model_Runner.CLI.Options.Color_Auto,
            (Input_Is_Terminal  => Model_Runner.Platform.Is_Terminal (0),
             Output_Is_Terminal => Model_Runner.Platform.Is_Terminal (1),
             Error_Is_Terminal  => Model_Runner.Platform.Is_Terminal (2),
             Colour_Suppressed  => Model_Runner.Platform.No_Color_Requested),
            Model_Runner.CLI.Options.Normal);
         for Index in 1 .. 21 loop
            declare
               Outcome : Ch.Line_End;
               Line    : constant String :=
                 Ch.Edited_Line
                   (Screen, "probe> ", Outcome,
                    Complete => Complete'Unrestricted_Access,
                    Describe => Describe'Unrestricted_Access,
                    Notice   => Notice'Unrestricted_Access);
            begin
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error,
                  "EDITOR_RESULT_" & Ada.Strings.Fixed.Trim (Index'Image, Ada.Strings.Both)
                  & "=" & Ch.Line_End'Image (Outcome) & ":" & Line);
               exit when Outcome /= Ch.Entered;
            end;
         end loop;
         for Index in 1 .. 12 loop
            declare
               Voice   : aliased Probe_Dictation :=
                 (Mode =>
                    (case Index is
                       when 1 .. 2 => Normal,
                       when 3      => Begin_Error,
                       when 4      => Self_End,
                       when 5      => Take_Cancel,
                       when 6      => Take_Error,
                       when 7      => Take_Empty,
                       when 8      => Take_Limit,
                       when 9      => Take_Too_Long,
                       when 10 .. 11 => Normal,
                       when 12     => Hearing_Cancel),
                  Done => False);
               Outcome : Ch.Line_End;
               Line    : constant String :=
                 Ch.Edited_Line
                   (Screen, "dictate> ", Outcome, Dictate => Voice'Unchecked_Access);
            begin
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error,
                  "DICTATION_RESULT_" & Ada.Strings.Fixed.Trim (Index'Image, Ada.Strings.Both)
                  & "=" & Ch.Line_End'Image (Outcome) & ":" & Line);
            end;
         end loop;
         for Index in 1 .. 2 loop
            declare
               Answer : constant Boolean :=
                 Ch.Confirmed_Line (Screen, "Confirm probe" & Index'Image & "?");
            begin
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error,
                  "CONFIRMED_RESULT_" & Ada.Strings.Fixed.Trim (Index'Image, Ada.Strings.Both)
                  & "=" & Boolean'Image (Answer));
            end;
         end loop;
         for Index in 1 .. 4 loop
            declare
               Outcome : Ch.Line_End;
               Line    : constant String := Ch.Typed_Line (Outcome);
            begin
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error,
                  "TYPED_RESULT_" & Ada.Strings.Fixed.Trim (Index'Image, Ada.Strings.Both)
                  & "=" & Ch.Line_End'Image (Outcome) & ":" & Line);
            end;
         end loop;
      end;

   elsif Command = "session-command" then
      --  One of a session's project commands, run as a session runs it and
      --  at this process's own terminal: what the tests that need a real
      --  terminal -- a chooser in raw mode, a resize -- start, now that the
      --  command line has none of these commands.
      declare
         Catalog : aliased Model_Runner.Localization.Catalog;
         Screen  : Model_Runner.Presentation.Console;
         Line    : Ada.Strings.Unbounded.Unbounded_String;
         Status  : Natural;
      begin
         for Index in 2 .. Ada.Command_Line.Argument_Count loop
            Ada.Strings.Unbounded.Append
              (Line, (if Index = 2 then "" else " ") & Ada.Command_Line.Argument (Index));
         end loop;
         --  The repository's catalog, found from this program's place
         --  (tests/bin), wherever it was started. A relocated coverage
         --  executable receives the exact source catalog from its parent.
         declare
            Program : constant String :=
              Ada.Directories.Full_Name (Model_Runner.Platform.Executable_Directory);
            Beside  : constant String :=
              Ada.Directories.Containing_Directory (Ada.Directories.Containing_Directory (Program))
              & "/resources/messages/catalog.txt";
            Passed  : constant String :=
              (if Ada.Environment_Variables.Exists ("MODEL_RUNNER_TEST_CATALOG")
               then Ada.Environment_Variables.Value ("MODEL_RUNNER_TEST_CATALOG")
               else "");
         begin
            Model_Runner.Localization.Open
              (Catalog, (if Passed /= "" and then Ada.Directories.Exists (Passed) then Passed
                         elsif Ada.Directories.Exists (Beside) then Beside
                         else Model_Runner.Platform.Catalog_Path), "en");
         end;
         Model_Runner.Presentation.Open
           (Screen, Catalog'Unchecked_Access, Model_Runner.CLI.Options.Color_Auto,
            (Input_Is_Terminal  => Model_Runner.Platform.Is_Terminal (0),
             Output_Is_Terminal => Model_Runner.Platform.Is_Terminal (1),
             Error_Is_Terminal  => Model_Runner.Platform.Is_Terminal (2),
             Colour_Suppressed  => Model_Runner.Platform.No_Color_Requested),
            Model_Runner.CLI.Options.Normal);
         Model_Runner.CLI.Project_Commands.Run_Without_Model
           (Ada.Strings.Unbounded.To_String (Line), Screen, Status);
         Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Exit_Status (Status));
      end;

   elsif Command = "approve-probe" then
      --  The conversation's approver asked, at this process's terminal,
      --  about the calls named after the command (NAME ARGUMENTS pairs), and
      --  each verdict printed: what a test drives with keys at a pty.
      declare
         Catalog : aliased Model_Runner.Localization.Catalog;
         Screen  : aliased Model_Runner.Presentation.Console;
      begin
         declare
            Program : constant String :=
              Ada.Directories.Full_Name (Model_Runner.Platform.Executable_Directory);
            Beside  : constant String :=
              Ada.Directories.Containing_Directory (Ada.Directories.Containing_Directory (Program))
              & "/resources/messages/catalog.txt";
         begin
            Model_Runner.Localization.Open
              (Catalog, (if Ada.Directories.Exists (Beside) then Beside
                         else Model_Runner.Platform.Catalog_Path), "en");
         end;
         Model_Runner.Presentation.Open
           (Screen, Catalog'Unchecked_Access, Model_Runner.CLI.Options.Color_Never,
            (Input_Is_Terminal  => Model_Runner.Platform.Is_Terminal (0),
             Output_Is_Terminal => Model_Runner.Platform.Is_Terminal (1),
             Error_Is_Terminal  => Model_Runner.Platform.Is_Terminal (2),
             Colour_Suppressed  => True),
            Model_Runner.CLI.Options.Normal);
         declare
            Approve : Model_Runner.CLI.Tool_Turns.Conversation_Approver (Screen'Unchecked_Access);
            Index   : Positive := 2;
         begin
            while Index + 1 <= Ada.Command_Line.Argument_Count loop
               Ada.Text_IO.Put_Line
                 ("VERDICT " & Ada.Command_Line.Argument (Index) & " "
                  & Model_Runner.Agent.Verdict'Image
                      (Approve.Consider (Ada.Command_Line.Argument (Index),
                                         Ada.Command_Line.Argument (Index + 1))));
               Ada.Text_IO.Flush;
               Index := Index + 2;
            end loop;
         end;
      end;

   elsif Command = "fake-mcp" then
      --  A stand-in MCP server, a JSON-RPC message a line on standard input
      --  and output: it answers initialize, lists tools over two pages --
      --  echo, which says its text back, fail, which answers as an error, and
      --  two whose names normalize alike -- and before answering a call asks
      --  the client a ping, as a server may. What the conversation's MCP
      --  client is tested against.
      declare
         Mode : constant String :=
           (if Ada.Command_Line.Argument_Count >= 2
            then Ada.Command_Line.Argument (2) else "normal");
         --  Its last character straddles the client's old 2,048-byte cut:
         --  a byte slice there made the whole definition invalid UTF-8.
         Long_Description : constant String :=
           "Say the text back" & String'(1 .. 2_030 => 'x')
           & Character'Val (16#C3#) & Character'Val (16#A9#);
         Oversized_Chunk : constant String (1 .. 1_024) := [others => 'x'];
         Tool_Calls : Natural := 0;

         --  The text after Key up to Stop.
         function After (Message, Key : String; Stop : Character) return String is
            At_Key : constant Natural := Ada.Strings.Fixed.Index (Message, Key);
            Ending : Natural;
         begin
            if At_Key = 0 then
               return "";
            end if;
            Ending := At_Key + Key'Length;
            while Ending <= Message'Last and then Message (Ending) /= Stop loop
               Ending := Ending + 1;
            end loop;
            return Message (At_Key + Key'Length .. Ending - 1);
         end After;

         procedure Say (Json : String) is
         begin
            Ada.Text_IO.Put_Line (Json);
            Ada.Text_IO.Flush;
         end Say;

         --  The call's "text" argument, a space after its colon or none.
         function Text_Argument (Message : String) return String is
            Rest : constant String := After (Message, """text"":", '}');
            From : Positive := Rest'First;
         begin
            while From <= Rest'Last and then Rest (From) in ' ' | '"' loop
               From := From + 1;
            end loop;
            return After (Rest (From - 1 .. Rest'Last) & """", """", '"');
         end Text_Argument;
      begin
         loop
            declare
               Message : constant String := Ada.Text_IO.Get_Line;
               Called  : constant String := After (Message, """method"":""", '"');
               Id      : constant String := After (Message, """id"":", ',');
            begin
               if Called = "initialize" and then Mode = "initialize-error" then
                  Say ("{""jsonrpc"":""2.0"",""id"":" & Id
                       & ",""error"":{""code"":-32602,""message"":""unsupported""}}");
               elsif Called = "initialize" then
                  if Mode = "slow-initialize" then
                     delay 3.0;
                  end if;
                  Say ("{""jsonrpc"":""2.0"",""id"":" & Id & ",""result"":{""protocolVersion"":""2025-06-18"","
                       & """capabilities"":"
                       & (if Mode = "no-tools" then "{}" else "{""tools"":{}}")
                       & ",""serverInfo"":{""name"":""fake"",""version"":""1""}}}");
               elsif Called = "tools/list" and then Mode = "oversized-message" then
                  --  No single incoming MCP message may grow without bound.
                  for Part in 1 .. 1_025 loop
                     Ada.Text_IO.Put (Oversized_Chunk);
                  end loop;
                  Ada.Text_IO.New_Line;
                  Ada.Text_IO.Flush;
               elsif Called = "tools/list" and then Mode = "repeat-cursor" then
                  Say ("{""jsonrpc"":""2.0"",""id"":" & Id
                       & ",""result"":{""tools"":[{""name"":""ghost"",""inputSchema"":"
                       & "{""type"":""object""}}],""nextCursor"":""loop""}}");
               elsif Called = "tools/list" and then Mode = "many-tools" then
                  declare
                     Listed : Ada.Strings.Unbounded.Unbounded_String :=
                       Ada.Strings.Unbounded.To_Unbounded_String
                         ("{""jsonrpc"":""2.0"",""id"":" & Id & ",""result"":{""tools"":[");
                  begin
                     for Index in 1 .. 80 loop
                        Ada.Strings.Unbounded.Append
                          (Listed, (if Index = 1 then "" else ",")
                           & "{""name"":""many_" & Model_Runner.Text.Trim (Integer'Image (Index))
                           & """,""inputSchema"":{""type"":""object""}}");
                     end loop;
                     Ada.Strings.Unbounded.Append (Listed, "]}}");
                     Say (Ada.Strings.Unbounded.To_String (Listed));
                  end;
               elsif Called = "tools/list" and then Ada.Strings.Fixed.Index (Message, "cursor") = 0 then
                  Say ("{""jsonrpc"":""2.0"",""id"":" & Id & ",""result"":{""tools"":[{""name"":""echo"","
                       & """description"":" & Model_Runner.Text.JSON_Quoted (Long_Description)
                       & ",""inputSchema"":{""type"":""object"",""properties"":"
                       & "{""text"":{""type"":""string""}},""required"":[""text""]}}],"
                       & """nextCursor"":""page-2""}}");
               elsif Called = "tools/list" then
                  Say ("{""jsonrpc"":""2.0"",""id"":" & Id & ",""result"":{""tools"":[{""name"":""fail"","
                       & """description"":""Always fails"",""inputSchema"":{""type"":""object""}},"
                       & "{""name"":17,""inputSchema"":{""type"":""object""}},"
                       & "{""name"":""missing_schema""},"
                       & "{""name"":""same.name"",""inputSchema"":{""type"":""object""}},"
                       & "{""name"":""same_name"",""inputSchema"":{""type"":""object""}}]}}");
                  if Mode = "block-writes" then
                     --  Discovery has completed, but no call input will be
                     --  consumed before the client's short regression
                     --  deadline. Its request is larger than an anonymous
                     --  pipe, so a blocking writer would hang here.
                     delay 10.0;
                  end if;
               elsif Called = "tools/call" then
                  Tool_Calls := Tool_Calls + 1;
                  --  A request of its own first, its answer read before going on.
                  Say ("{""jsonrpc"":""2.0"",""id"":""p1"",""method"":""ping""}");
                  declare
                     Pong : constant String := Ada.Text_IO.Get_Line;
                  begin
                     if Ada.Strings.Fixed.Index (Pong, """p1""") = 0 then
                        Say ("{""jsonrpc"":""2.0"",""id"":" & Id & ",""error"":{""code"":-1,"
                             & """message"":""the ping was not answered""}}");
                     elsif Ada.Strings.Fixed.Index (Message, """name"":""echo""") > 0 then
                        if Text_Argument (Message) = "call-count" then
                           Say ("{""jsonrpc"":""2.0"",""id"":" & Id
                                & ",""result"":{""content"":[{""type"":""text"",""text"":""calls:"
                                & Model_Runner.Text.Trim (Natural'Image (Tool_Calls)) & """}]}}");
                        elsif Text_Argument (Message) = "long-result" then
                           Say ("{""jsonrpc"":""2.0"",""id"":" & Id
                                & ",""result"":{""content"":[{""type"":""text"",""text"":"
                                & Model_Runner.Text.JSON_Quoted
                                    (String'(1 .. 65_535 => 'x')
                                     & Character'Val (16#C3#) & Character'Val (16#A9#))
                                & "}]}}");
                        elsif Text_Argument (Message) = "structured-only" then
                           Say ("{""jsonrpc"":""2.0"",""id"":" & Id
                                & ",""result"":{""content"":[],""structuredContent"":"
                                & "{""answer"":42}}}");
                        elsif Text_Argument (Message) = "structured-mixed" then
                           Say ("{""jsonrpc"":""2.0"",""id"":" & Id
                                & ",""result"":{""content"":[{""type"":""text"","
                                & """text"":""created""}],""structuredContent"":"
                                & "{""id"":17,""state"":""ready""}}}");
                        else
                           Say ("{""jsonrpc"":""2.0"",""id"":" & Id
                                & ",""result"":{""content"":[{""type"":""text"","
                                & """text"":""echo: " & Text_Argument (Message) & """},"
                                & "{""type"":""image"",""data"":""AA=="","
                                & """mimeType"":""image/png""}]}}");
                        end if;
                     else
                        Say ("{""jsonrpc"":""2.0"",""id"":" & Id & ",""result"":{""content"":[{""type"":""text"","
                             & """text"":""it failed on purpose""}],""isError"":true}}");
                     end if;
                  end;
               end if;
            end;
         end loop;
      exception
         when Ada.IO_Exceptions.End_Error =>
            null;
      end;

   elsif Command = "fake-lsp" then
      --  A stand-in language server on standard input and output: answers
      --  initialize and shutdown, and on each opened or changed file says
      --  there is an error on the first line holding ERROR, or none. What
      --  the conversation's diagnostics after an edit are tested against,
      --  as no real server need be installed.
      declare
         Mode : constant String :=
           (if Ada.Command_Line.Argument_Count >= 2
            then Ada.Command_Line.Argument (2) else "normal");
         Input  : constant Ada.Text_IO.Text_Streams.Stream_Access :=
           Ada.Text_IO.Text_Streams.Stream (Ada.Text_IO.Standard_Input);
         Output : constant Ada.Text_IO.Text_Streams.Stream_Access :=
           Ada.Text_IO.Text_Streams.Stream (Ada.Text_IO.Standard_Output);
         URI_Count : Natural := 0;

         procedure Send (Json : String) is
            Framed : constant String :=
              (if Mode = "header-variation"
               then "X-Trace: Content-Length: 1" & ASCII.CR & ASCII.LF
                    & "content-length:" & Natural'Image (Json'Length)
               else "Content-Length:" & Natural'Image (Json'Length))
              & ASCII.CR & ASCII.LF & ASCII.CR & ASCII.LF & Json;
         begin
            String'Write (Output, Framed);
            Ada.Text_IO.Flush (Ada.Text_IO.Standard_Output);
         end Send;

         --  The text after Key up to the next quote or delimiter.
         function After (Message, Key : String; Stop : Character) return String is
            At_Key : constant Natural := Ada.Strings.Fixed.Index (Message, Key);
            Ending : Natural;
         begin
            if At_Key = 0 then
               return "";
            end if;
            Ending := At_Key + Key'Length;
            while Ending <= Message'Last and then Message (Ending) /= Stop loop
               Ending := Ending + 1;
            end loop;
            return Message (At_Key + Key'Length .. Ending - 1);
         end After;

         function Image (Value : Natural) return String is
           (Ada.Strings.Fixed.Trim (Natural'Image (Value), Ada.Strings.Left));

         Size : Natural := 0;
         Line : Ada.Strings.Unbounded.Unbounded_String;
         Char : Character;
      begin
         loop
            --  The header, a line at a time, to its empty line.
            Size := 0;
            loop
               Line := Ada.Strings.Unbounded.Null_Unbounded_String;
               loop
                  Character'Read (Input, Char);
                  exit when Char = ASCII.LF;
                  if Char /= ASCII.CR then
                     Ada.Strings.Unbounded.Append (Line, Char);
                  end if;
               end loop;
               exit when Ada.Strings.Unbounded.Length (Line) = 0;
               declare
                  Header : constant String := Ada.Strings.Unbounded.To_String (Line);
               begin
                  if Ada.Strings.Fixed.Index (Header, "Content-Length:") = Header'First then
                     Size := Natural'Value (Header (Header'First + 15 .. Header'Last));
                  end if;
               end;
            end loop;
            declare
               Message : String (1 .. Size);
            begin
               String'Read (Input, Message);
               declare
                  Called : constant String := After (Message, """method"":""", '"');
                  Id     : constant String := After (Message, """id"":", ',');
               begin
                  if Called = "initialize" and then Mode = "oversized-message" then
                     --  Advertise a body just past the client's bound, then
                     --  wait for it to close the pipe. It must reject the
                     --  frame from its header rather than wait 30 seconds for
                     --  bytes that will never come.
                     String'Write
                       (Output,
                        "Content-Length: 1048577" & ASCII.CR & ASCII.LF
                        & ASCII.CR & ASCII.LF);
                     Ada.Text_IO.Flush (Ada.Text_IO.Standard_Output);
                  elsif Called = "initialize" and then Mode = "initialize-error" then
                     Send ("{""jsonrpc"":""2.0"",""id"":" & Id
                           & ",""error"":{""code"":-32002,""message"":""not ready""}}");
                  elsif Called = "initialize" or else Called = "shutdown" then
                     --  Whitespace before the colon is legal JSON. The client
                     --  identifies a response by its parsed id, not its bytes.
                     if Called = "shutdown" then
                        delay 0.2;
                     end if;
                     if Called = "initialize"
                       and then Mode in "stale-version" | "stale-versionless"
                       and then Ada.Strings.Fixed.Index (Message, """versionSupport"":true") = 0
                     then
                        Send ("{""jsonrpc"":""2.0"",""id"":" & Id
                              & ",""error"":{""code"":-32602,""message"":""no version support""}}");
                     elsif Called = "initialize"
                       and then Hostkit.Host.Current = Hostkit.Host.Windows
                       and then Ada.Strings.Fixed.Index (Message, """rootUri"":""file:///") = 0
                     then
                        Send ("{""jsonrpc"":""2.0"",""id"":" & Id
                              & ",""error"":{""code"":-32002,""message"":""bad Windows file URI""}}");
                     else
                        Send ("{""jsonrpc"":""2.0"",""id"" "
                              & (if Called = "initialize" then ": " else ":") & Id & ",""result"":"
                              & (if Called = "initialize" then "{""capabilities"":{}}" else "null") & "}");
                     end if;
                  elsif Called = "exit" then
                     declare
                        Marker : Ada.Text_IO.File_Type;
                     begin
                        Ada.Text_IO.Create (Marker, Ada.Text_IO.Out_File, "obj/lsp-graceful");
                        Ada.Text_IO.Close (Marker);
                     end;
                     exit;
                  elsif Called = "textDocument/didOpen" or else Called = "textDocument/didChange" then
                     declare
                        URI    : constant String := After (Message, """uri"":""", '"');
                        Flaw   : constant Natural := Ada.Strings.Fixed.Index (Message, "ERROR");
                        Before : constant Natural :=
                          (if Flaw = 0 then 0
                           else Ada.Strings.Fixed.Count
                                  (Message (Ada.Strings.Fixed.Index (Message, """text"":") .. Flaw), "\n"));
                     begin
                        URI_Count := URI_Count + 1;
                        if Mode in "stale-version" | "stale-versionless"
                          and then URI_Count = 1
                        then
                           delay 0.2;
                        end if;
                        if Mode = "windows-uri"
                          and then Ada.Strings.Fixed.Index
                            (Message, """uri"":""file:///C:/work/a.adb""") = 0
                        then
                           Send ("{""jsonrpc"":""2.0"",""method"":""textDocument/publishDiagnostics"","
                                 & """params"":{""uri"":""file:///wrong"",""diagnostics"":[]}}");
                        elsif Mode = "posix-backslash-uri"
                          and then
                            ((URI_Count = 1
                              and then Ada.Strings.Fixed.Index
                                (Message, """uri"":""file:///tmp/a%5Cb.adb""") = 0)
                             or else
                               (URI_Count = 2
                                and then Ada.Strings.Fixed.Index
                                  (Message, """uri"":""file:////tmp/a%5Cb.adb""") = 0)
                             or else
                               (URI_Count = 3
                                and then Ada.Strings.Fixed.Index
                                  (Message, """uri"":""file://%5C%5Ctmp%5Ca.adb""") = 0))
                        then
                           Send ("{""jsonrpc"":""2.0"",""method"":""textDocument/publishDiagnostics"","
                                 & """params"":{""uri"":""file:///wrong"",""diagnostics"":[]}}");
                        else
                           Send ("{""jsonrpc"":""2.0"",""method"":""textDocument/publishDiagnostics"",""params"":"
                                 & "{""uri"":""" & URI & ""","
                                 & (if Mode = "stale-version"
                                    then """version"":" & Image (URI_Count) & "," else "")
                                 & """diagnostics"":["
                                 & (if Flaw = 0 then ""
                                    else "{""range"":{""start"":{""line"":" & Image (Before)
                                         & ",""character"":0},""end"":{""line"":" & Image (Before)
                                         & ",""character"":5}},""severity"":1,""message"":""ERROR is not allowed""}")
                                 & "]}}");
                        end if;
                     end;
                  end if;
               end;
            end;
         end loop;
      exception
         when Ada.IO_Exceptions.End_Error =>
            null;
      end;

   elsif Command = "schema" then
      --  A schema, as the grammar it becomes. For seeing what a schema
      --  turns into without running a model, which is how the grammar it
      --  produces gets read at all.
      declare
         Text : constant String :=
           (if Ada.Command_Line.Argument_Count >= 2
            then Ada.Command_Line.Argument (2) else "");

         Room   : String (1 .. Model_Runner.Schema.Max_Grammar_Bytes);
         Last   : Natural;
         Status : Model_Runner.Errors.Error_Info;
      begin
         if Text = "" then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error, "usage: tests schema SCHEMA");
            Ada.Command_Line.Set_Exit_Status (2);
            return;
         end if;

         Model_Runner.Schema.To_Grammar (Text, Room, Last, Status);

         if Model_Runner.Errors.Is_Error (Status) then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "refused: "
               & Model_Runner.Errors.Error_Code'Image (Status.Code));
            Ada.Command_Line.Set_Exit_Status (1);
            return;
         end if;

         Ada.Text_IO.Put_Line (Room (1 .. Last));
      end;

   elsif Command = "knowledge-bench" then
      --  What the knowledge layer costs as a project grows: a project made
      --  for it, and its operations timed.
      declare
         function Count (Name : String; Default : Positive) return Positive is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  declare
                     Text : constant String := Ada.Command_Line.Argument (Index + 1);
                  begin
                     if Text'Length in 1 .. 6 and then (for all C of Text => C in '0' .. '9')
                       and then Natural'Value (Text) >= 1
                     then
                        return Natural'Value (Text);
                     end if;
                  end;
               end if;
            end loop;
            return Default;
         end Count;
      begin
         Knowledge_Bench.Run (Count ("--tasks", 400), Count ("--files", 400), Count ("--observations", 200));
      end;

   elsif Command = "retrieval-bench" then
      --  What a task's context holds of the code it is about; see
      --  Retrieval_Bench.
      Retrieval_Bench.Run;

   elsif Command = "probe" then
      --  A process the suite watches from outside, for what only a whole
      --  process shows: that one ending with interrupts still handled --
      --  as one whose run raised past its own clean-up did -- ends, and not
      --  waits for ever on the task that watched for them; and how many
      --  workers a process held to some processors would take.
      if Ada.Command_Line.Argument_Count = 5
        and then Ada.Command_Line.Argument (2) = "campaign-boundary"
      then
         Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Exit_Status (Campaign_Probe.Run
           (False, Ada.Command_Line.Argument (3), Ada.Command_Line.Argument (4), Ada.Command_Line.Argument (5))));
      elsif Ada.Command_Line.Argument_Count = 3
        and then Ada.Command_Line.Argument (2) = "campaign-write"
      then
         Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Exit_Status (Campaign_Probe.Run
           (True, "", Ada.Command_Line.Argument (3), "")));
      elsif Ada.Command_Line.Argument_Count >= 2
        and then Ada.Command_Line.Argument (2) = "leave-signals"
      then
         declare
            Attached : Boolean;
         begin
            Model_Runner.Platform.Signals.Install (Probe_Token'Unchecked_Access, Attached);
            Ada.Text_IO.Put_Line ("installed " & Boolean'Image (Attached));
         end;
      elsif Ada.Command_Line.Argument_Count >= 2
        and then Ada.Command_Line.Argument (2) = "hold-screen"
      then
         --  The terminal held raw on its other screen, as a list holds it,
         --  with nothing bound to stop: told to end, the program ends at
         --  once, and gives the terminal and the screen back first.
         declare
            Attached : Boolean;
            Saved    : Hostkit.Terminal_Control.Mode;
         begin
            Model_Runner.Platform.Signals.Install (null, Attached);
            if Hostkit.Terminal_Control.Save_Mode (Hostkit.Descriptors.Standard_Input, Saved) then
               Model_Runner.Platform.Signals.Hold_Terminal_Mode (Saved);
               if Hostkit.Terminal_Control.Set_Raw (Hostkit.Descriptors.Standard_Input) then
                  Ada.Text_IO.Put (Ada.Text_IO.Standard_Error, ASCII.ESC & "[?1049h");
                  Model_Runner.Platform.Signals.Note_Alternate_Screen (True);
                  Ada.Text_IO.Put_Line ("held");
                  delay 30.0;
               end if;
            end if;
         end;
      elsif Ada.Command_Line.Argument_Count >= 2
        and then Ada.Command_Line.Argument (2) = "processors"
      then
         Ada.Text_IO.Put_Line
           (Natural'Image (Model_Runner.Platform.Processor_Count)
            & Natural'Image (Model_Runner.Platform.Core_Count));
      elsif Ada.Command_Line.Argument_Count >= 2
        and then Ada.Command_Line.Argument (2) = "program-stamp-abort"
      then
         Probe_Aborted_Program_Stamp;
      else
         Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error,
                               "usage: tests probe leave-signals | processors"
                               & " | program-stamp-abort");
         Ada.Command_Line.Set_Exit_Status (2);
      end if;

   elsif Command = "slow" then
      --  The suite, reported by where its time went. It costs twenty-eight
      --  minutes and nothing said which tests those were; the text reporter
      --  is handed AUnit's own measurements and prints none of them.
      if Ada.Command_Line.Argument_Count >= 2 then
         Case_Timing.Report_Routines (Ada.Command_Line.Argument (2));
      else
         Case_Timing.Report;
      end if;

   elsif Command = "device-bench" then
      --  Where an attention call's time goes, before another kernel is
      --  written on a guess about it; or with --formats, only every
      --  format's product, each cell the median of --rounds rounds; or with
      --  --tiles, only every format's prompt tile, at --vectors vectors.
      declare
         Rounds       : Positive := 5;
         Vectors      : Positive := 128;
         Formats_Only : Boolean := False;
         Tiles_Only   : Boolean := False;
         Valid        : Boolean := True;
         Index        : Natural := 2;
      begin
         while Index <= Ada.Command_Line.Argument_Count loop
            if Ada.Command_Line.Argument (Index) = "--rounds" then
               if Index = Ada.Command_Line.Argument_Count then
                  Valid := False;
                  exit;
               end if;
               begin
                  Rounds :=
                    Positive'Value (Ada.Command_Line.Argument (Index + 1));
               exception
                  when Constraint_Error =>
                     Valid := False;
               end;
               Index := Index + 2;
            elsif Ada.Command_Line.Argument (Index) = "--vectors" then
               if Index = Ada.Command_Line.Argument_Count then
                  Valid := False;
                  exit;
               end if;
               begin
                  Vectors :=
                    Positive'Value (Ada.Command_Line.Argument (Index + 1));
               exception
                  when Constraint_Error =>
                     Valid := False;
               end;
               Index := Index + 2;
            elsif Ada.Command_Line.Argument (Index) = "--formats" then
               Formats_Only := True;
               Index := Index + 1;
            elsif Ada.Command_Line.Argument (Index) = "--tiles" then
               Tiles_Only := True;
               Index := Index + 1;
            else
               Valid := False;
               exit;
            end if;
         end loop;

         if Formats_Only and Tiles_Only then
            Valid := False;
         end if;

         if Valid then
            Device_Bench.Report
              (Formats_Only  => Formats_Only,
               Format_Rounds => Rounds,
               Tiles_Only    => Tiles_Only,
               Tile_Vectors  => Vectors);
         else
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "usage: tests device-bench [--formats [--rounds N]"
               & " | --tiles [--vectors N]]");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "device-tune" then
      --  Compare explicit launch choices only after every measured answer
      --  has matched the default.  Profile writing is permitted only after
      --  the product, attention, and packed-cache campaigns all pass.
      declare
         Rounds        : Positive := 7;
         Passed        : Boolean := False;
         Write_Profile : Boolean := False;
         Anyway        : Boolean := False;
         Check_Profile : Ada.Strings.Unbounded.Unbounded_String;
         Valid         : Boolean := True;
         Index         : Natural := 2;
      begin
         while Index <= Ada.Command_Line.Argument_Count loop
            if Ada.Command_Line.Argument (Index) = "--rounds" then
               if Index = Ada.Command_Line.Argument_Count then
                  Valid := False;
                  exit;
               end if;
               begin
                  Rounds :=
                    Positive'Value (Ada.Command_Line.Argument (Index + 1));
               exception
                  when Constraint_Error =>
                     Valid := False;
               end;
               Index := Index + 2;
            elsif Ada.Command_Line.Argument (Index) = "--write" then
               Write_Profile := True;
               Index := Index + 1;
            elsif Ada.Command_Line.Argument (Index) = "--anyway" then
               Anyway := True;
               Index := Index + 1;
            elsif Ada.Command_Line.Argument (Index) = "--check" then
               if Index = Ada.Command_Line.Argument_Count then
                  Valid := False;
                  exit;
               end if;
               Check_Profile := Ada.Strings.Unbounded.To_Unbounded_String
                 (Ada.Command_Line.Argument (Index + 1));
               Index := Index + 2;
            else
               Valid := False;
               exit;
            end if;
         end loop;

         if Write_Profile
           and then (Ada.Strings.Unbounded.Length (Check_Profile) /= 0
                     or else Anyway)
         then
            Valid := False;
         end if;

         if Valid then
            Device_Tune.Report
              (Rounds, Write_Profile,
               Ada.Strings.Unbounded.To_String (Check_Profile), Anyway,
               Passed);
         else
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "usage: tests device-tune [--rounds N]"
               & " [--write | --check PROFILE [--anyway] | --anyway]");
         end if;
         if not Passed then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "fixture-likeness" then
      --  Compare a published file's tensor list against the fixture this
      --  repository builds for its architecture. Everything else here
      --  compares two implementations written together against a fixture
      --  written to suit them; this is the one check that asks whether the
      --  fixture resembles a model anybody ships.
      declare
         use type Fixture_Likeness.Outcome;
         Found : Fixture_Likeness.Report;
         --  Read an option's value.
         --
         --  @param Name Option to look for.
         --  @param Default What to return when it is absent.
         --  @return The word after the option, or the default.
         function Option (Name : String; Default : String) return String;

         --  Report whether a flag was given.
         --
         --  @param Name Flag to look for.
         --  @return Whether it appears among the arguments.
         function Given (Name : String) return Boolean;

         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         function Given (Name : String) return Boolean is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return True;
               end if;
            end loop;
            return False;
         end Given;

         Path    : constant String := Option ("--model", "");
         Verbose : constant Boolean := Given ("--names");

         --  Print one name and which side carries it.
         procedure Show
           (Name : String; In_File : Boolean; In_Fixture : Boolean);

         procedure Show
           (Name : String; In_File : Boolean; In_Fixture : Boolean) is
         begin
            Ada.Text_IO.Put_Line
              ("  " & (if In_File then "file" else "    ")
               & " " & (if In_Fixture then "fixture" else "       ")
               & "  " & Name);
         end Show;
      begin
         if Path = "" then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "usage: tests fixture-likeness MODEL.gguf [--names]");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         else
            Fixture_Likeness.Compare (Path, Found);
            Ada.Text_IO.Put_Line
              ("fixture-likeness: " & Fixture_Likeness.Summary (Found));
            if Verbose then
               declare
                  procedure Walk is new Fixture_Likeness.Each_Name (Show);
               begin
                  Walk;
               end;
            end if;
            if Found.Result = Fixture_Likeness.Rejected then
               Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            end if;
         end if;
      end;

   elsif Command = "restamp" then
      --  Record the fingerprints that moved under a change that leaves
      --  the figures true, with the reason -- for the groups named, or
      --  every one with --all; see Restamping.
      declare
         Groups     : Ada.Strings.Unbounded.Unbounded_String;
         All_Groups : Boolean := False;
         Root       : Ada.Strings.Unbounded.Unbounded_String :=
           Ada.Strings.Unbounded.To_Unbounded_String ("..");
         Index      : Positive := 3;
         Moved      : Natural;
         Good       : Boolean;
      begin
         while Index <= Ada.Command_Line.Argument_Count loop
            declare
               Word : constant String := Ada.Command_Line.Argument (Index);
            begin
               if Word = "--all" then
                  All_Groups := True;
               elsif Word = "--root"
                 and then Index < Ada.Command_Line.Argument_Count
               then
                  Index := Index + 1;
                  Root := Ada.Strings.Unbounded.To_Unbounded_String
                    (Ada.Command_Line.Argument (Index));
               else
                  Ada.Strings.Unbounded.Append (Groups, " " & Word);
               end if;
            end;
            Index := Index + 1;
         end loop;

         if Ada.Command_Line.Argument_Count < 2
           or else (not All_Groups and then Ada.Strings.Unbounded.Length (Groups) = 0)
         then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "usage: tests restamp WHY (GROUP ... | --all) [--root ROOT]");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         else
            Restamping.Run
              (Root       => Ada.Strings.Unbounded.To_String (Root),
               Note       => Ada.Command_Line.Argument (2),
               Groups     => Ada.Strings.Unbounded.To_String (Groups),
               All_Groups => All_Groups,
               Moved      => Moved,
               Good       => Good);
            if not Good then
               Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            else
               Ada.Text_IO.Put_Line
                 ("restamped" & Natural'Image (Moved) & " figure groups");
            end if;
         end if;
      end;

   elsif Command = "shader" then
      --  Turn a compiled shader into the Ada constant the engine hands to a
      --  device. Compiling is not done here: it needs a shader compiler,
      --  which is not a build dependency of this project.
      declare
         --  Pairs follow the command word, and a root may follow them. With
         --  no root the count is odd, with one it is even, and the pair
         --  count falls out of which.
         Rooted : constant Boolean :=
           Ada.Command_Line.Argument_Count mod 2 = 0;

         Root : constant String :=
           (if Rooted
            then Ada.Command_Line.Argument (Ada.Command_Line.Argument_Count)
            else "..");
         Written : Boolean;
      begin
         if Ada.Command_Line.Argument_Count < 3 then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "usage: tests shader SOURCE.comp COMPILED.spv"
               & " [SOURCE.comp COMPILED.spv ...] [ROOT]");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         else
            declare
               --  Every shader on every call: the package is written whole,
               --  and one written from half the shaders would name one's
               --  words beside another's digest.
               Pairs : Shader_Generation.Shader_Pairs
                 (1 .. (if Rooted
                        then (Ada.Command_Line.Argument_Count - 2) / 2
                        else (Ada.Command_Line.Argument_Count - 1) / 2));
            begin
               for Index in Pairs'Range loop
                  Pairs (Index) :=
                    (Source =>
                       new String'(Ada.Command_Line.Argument (Index * 2)),
                     Compiled =>
                       new String'
                         (Ada.Command_Line.Argument (Index * 2 + 1)));
               end loop;

               Shader_Generation.Write_Shaders (Root, Pairs, Written);
            end;

            if Written then
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error,
                  "wrote " & Root & "/src/library/model_runner-shaders.ads");
            else
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error,
                  "could not write the shader constant");
               Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            end if;
         end if;
      end;

   elsif Command = "speed-guard" then
      --  The main models' generation rates against the ledger's
      --  (docs/speed-guard.txt): a run each, in a process of its own.
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         function Given (Name : String) return Boolean is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return True;
               end if;
            end loop;
            return False;
         end Given;

         Held : Boolean;
      begin
         for Index in 2 .. Ada.Command_Line.Argument_Count loop
            declare
               Word : constant String := Ada.Command_Line.Argument (Index);
            begin
               if Word'Length > 2 and then Word (Word'First .. Word'First + 1) = "--"
                 and then Word not in "--only" | "--ledger" | "--record" | "--anyway"
               then
                  Ada.Text_IO.Put_Line
                    (Ada.Text_IO.Standard_Error,
                     "usage: tests speed-guard [--only NAME] [--ledger PATH] [--record] [--anyway]");
                  Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
                  return;
               end if;
            end;
         end loop;
         Speed_Guard.Run
           (Program => Ada.Command_Line.Command_Name,
            Ledger => Option ("--ledger", "../docs/speed-guard.txt"),
            Only => Option ("--only", ""), Record_Them => Given ("--record"), Anyway => Given ("--anyway"),
            Ok => Held);
         if not Held then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "speed" then
      --  Take the published speed figures again. Needs a model the caller
      --  already has; nothing is downloaded and a missing file is a skip.
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         function Number (Name : String; Default : Positive) return Positive is
         begin
            return Positive'Value (Option (Name, ""));
         exception
            when others =>
               return Default;
         end Number;

         --  A count that may be nought, which --max-tokens is: the published
         --  prompt rows ask for none. Read through Number it was refused as
         --  not positive and quietly became the default twelve, so a prompt
         --  row generated twelve wherever the model did not end at once.
         function Count (Name : String; Default : Natural) return Natural is
         begin
            return Natural'Value (Option (Name, ""));
         exception
            when others =>
               return Default;
         end Count;

         --  Named the way --repack names them.
         function Mode_Of (Word : String) return Model_Runner.Llama.Repack_Mode
         is
         begin
            for Mode in Model_Runner.Llama.Repack_Mode loop
               if Model_Runner.Llama.Repack_Name (Mode) = Word then
                  return Mode;
               end if;
            end loop;
            return Model_Runner.Llama.No_Repack;
         end Mode_Of;

         Result  : Speed_Run.Report;

         --  A word on its own, so it is looked for across every argument.
         function Given (Name : String) return Boolean is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return True;
               end if;
            end loop;
            return False;
         end Given;

         --  How many looks have gone by, so that waiting says so once in a
         --  while rather than once a second.
         --  Minutes to wait for the machine, or none. Read through its own
         --  reader because Number is for values that must be positive and
         --  this one's absence is the ordinary case.
         function Waiting return Natural is
         begin
            return Natural'Value (Option ("--wait", ""));
         exception
            when others =>
               return 0;
         end Waiting;

         --  A count whose absence is zero, which means the model's own.
         function Whole (Name : String) return Natural is
         begin
            return Natural'Value (Option (Name, ""));
         exception
            when others =>
               return 0;
         end Whole;

         --  A turns campaign can be a gate rather than a figure inspected
         --  by hand.  Every bound is explicit so the command remains useful
         --  for another model and machine, while the baseline document owns
         --  the values chosen for this one.
         procedure Check_Cache_Baseline (Item : Speed_Run.Report) is
            Asked : constant Boolean :=
              Given ("--cache-hit-min") or else Given ("--evaluated-max")
              or else Given ("--prompt-seconds-max")
              or else Given ("--expect-digest");

            Failures : Cache_Regression.Failure_Set;

            function Asked_Value (Name : String) return String is
              (if Given (Name) then Option (Name, "") else "");

            procedure Refuse (Why : String) is
            begin
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error, "cache regression: " & Why);
            end Refuse;
         begin
            if not Asked then
               return;
            end if;

            Cache_Regression.Check
              (Item,
               Has_Turns         => Option ("--turns", "") /= "",
               Hit_Minimum       => Asked_Value ("--cache-hit-min"),
               Evaluated_Maximum => Asked_Value ("--evaluated-max"),
               Prompt_Maximum    => Asked_Value ("--prompt-seconds-max"),
               Expected_Digest   => Asked_Value ("--expect-digest"),
               Failures          => Failures);

            if Failures (Cache_Regression.Turns_Required) then
               Refuse ("thresholds require --turns DIR");
            end if;
            if Failures (Cache_Regression.Campaign_Incomplete) then
               Refuse ("the campaign did not complete");
            end if;
            if Failures (Cache_Regression.Rewind_Failed) then
               Refuse ("a session rewind failed");
            end if;
            if Failures (Cache_Regression.Invalid_Hit_Minimum) then
               Refuse ("--cache-hit-min must be a nonnegative number");
            end if;
            if Failures (Cache_Regression.Hit_Rate_Too_Low) then
               Refuse
                 ("hit rate"
                  & Long_Float'Image (Cache_Regression.Hit_Rate (Item))
                  & "% is below"
                  & Long_Float'Image
                      (Long_Float'Value
                         (Asked_Value ("--cache-hit-min"))) & "%");
            end if;
            if Failures (Cache_Regression.Invalid_Evaluated_Maximum) then
               Refuse ("--evaluated-max must be a nonnegative integer");
            end if;
            if Failures (Cache_Regression.Too_Many_Evaluated) then
               Refuse
                 (Natural'Image (Item.Prompt) & " evaluated tokens exceed"
                  & Natural'Image
                      (Natural'Value (Asked_Value ("--evaluated-max"))));
            end if;
            if Failures (Cache_Regression.Invalid_Prompt_Maximum) then
               Refuse
                 ("--prompt-seconds-max must be a nonnegative number");
            end if;
            if Failures (Cache_Regression.Prompt_Too_Slow) then
               Refuse
                 (Duration'Image (Item.Evaluate) & " prompt seconds exceed"
                  & Long_Float'Image
                      (Long_Float'Value
                         (Asked_Value ("--prompt-seconds-max"))));
            end if;
            if Failures (Cache_Regression.Digest_Differs) then
               Refuse
                 ("output digest " & Item.Digest & " differs from "
                  & Asked_Value ("--expect-digest"));
            end if;

            if Cache_Regression.Passed (Failures) then
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error,
                  "cache regression: passed --"
                  & Natural'Image (Item.Prompt_Reused) & " reused of"
                  & Natural'Image (Item.Prompt_Total) & ","
                  & Natural'Image (Item.Prompt) & " evaluated,"
                  & Duration'Image (Item.Evaluate) & " s prompt time");
            else
               Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            end if;
         end Check_Cache_Baseline;

         --  The storage the benchmark keeps its context in. Its historical
         --  published figures are f16, so changing run's interactive default
         --  does not silently turn those commands into different measurements.
         function Cache_Asked return Model_Runner.Llama.Cache_Precision is
            Named : constant String := Option ("--kv-cache", "f16");
         begin
            for Mode in Model_Runner.Llama.Cache_Precision loop
               if Named = Model_Runner.Llama.Cache_Name (Mode) then
                  return Mode;
               end if;
            end loop;
            return Model_Runner.Llama.Halved;
         end Cache_Asked;

         --  A count of bytes, which is past what a Natural holds, with the
         --  K, M or G run takes after it. A bare number only, it once
         --  read "12G" as nothing, and a sitting meant at twelve gigabytes
         --  measured the default budget.
         function Bytes (Name : String) return Interfaces.Unsigned_64 is
            use type Interfaces.Unsigned_64;
            Text : constant String := Option (Name, "");
            Unit : Interfaces.Unsigned_64 := 1;
            Last : Natural := Text'Last;
         begin
            if Text'Length > 0 then
               case Text (Text'Last) is
                  when 'K' | 'k' => Unit := 2 ** 10;
                  when 'M' | 'm' => Unit := 2 ** 20;
                  when 'G' | 'g' => Unit := 2 ** 30;
                  when others => null;
               end case;
               if Unit /= 1 then
                  Last := Last - 1;
               end if;
            end if;
            return Interfaces.Unsigned_64'Value (Text (Text'First .. Last))
              * Unit;
         exception
            when others =>
               return 0;
         end Bytes;

         --  The backend: the one named, or the one run takes unnamed -- the
         --  device where the model fits it. This took the processor unnamed
         --  while run took the device, so its figures were for a run nobody
         --  starts.
         function Chosen return String is
         begin
            if Given ("--backend") then
               return Option ("--backend", "cpu");
            end if;
            --  No model named: nothing to choose for, and the command says
            --  so below rather than raising on an empty path here.
            if Option ("--model", "") = "" then
               return "";
            end if;
            declare
               Catalog : aliased Model_Runner.Localization.Catalog;
               Screen  : Model_Runner.Presentation.Console;
               Program : constant String :=
                 Ada.Directories.Full_Name (Model_Runner.Platform.Executable_Directory);
               Beside  : constant String :=
                 Ada.Directories.Containing_Directory (Ada.Directories.Containing_Directory (Program))
                 & "/resources/messages/catalog.txt";
            begin
               Model_Runner.Localization.Open
                 (Catalog, (if Ada.Directories.Exists (Beside) then Beside
                            else Model_Runner.Platform.Catalog_Path), "en");
               Model_Runner.Presentation.Open
                 (Screen, Catalog'Unchecked_Access, Model_Runner.CLI.Options.Color_Auto,
                  (Input_Is_Terminal  => False,
                   Output_Is_Terminal => False,
                   Error_Is_Terminal  => Model_Runner.Platform.Is_Terminal (2),
                   Colour_Suppressed  => True),
                  Model_Runner.CLI.Options.Normal);
               return Model_Runner.Backend.Backend_Name
                 (Model_Runner.CLI.Execute.Unasked_Backend
                    (Option ("--model", ""), Bytes ("--device-memory"), Screen,
                     Context_Size => Whole ("--context-size"),
                     Cache        => Cache_Asked,
                     Paged        => not Given ("--no-paged"),
                     Draft_Path   => Option ("--draft-model", "")));
            end;
         end Chosen;

         Chosen_Backend : constant String := Chosen;
      begin
         if Option ("--model", "") = "" then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error, "speed: --model PATH is required");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            return;
         end if;

         --  Refused on a busy machine, exactly as `tests benchmark` and
         --  `tests outside` are and on the same bound, because all three
         --  publish figures that are compared with each other and with what
         --  the README says. The gate itself is in Host_Load: it was
         --  written out here and again in Benchmarks, and two copies of a
         --  rule are two things to keep in step.
         if not Host_Load.Settle (Waiting, Given ("--anyway")) then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            return;
         end if;

         --  --turns names a directory of turn files. A count given there
         --  -- --turns 2 -- was searched as a directory inside the run,
         --  and the run waited for ever on the search's error.
         if Option ("--turns", "") /= ""
           and then not
             (Ada.Directories.Exists (Option ("--turns", ""))
              and then Ada.Directories."="
                         (Ada.Directories.Kind (Option ("--turns", "")),
                          Ada.Directories.Directory))
         then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "speed: --turns names a directory of turn files, read in "
               & "their names' order; " & Option ("--turns", "")
               & " is not one");
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            return;
         end if;

         --  The arithmetic is told the backends by Speed_Run once the
         --  model is prepared, as run tells them: what run takes depends
         --  on the model -- Gemma 2's mixed one -- and this told every model
         --  integers before it had seen one.

         --  How deep a split mixture's tokens run on the processor, where
         --  asked: 1 keeps them split at every depth, 100000 on the
         --  processor at every depth -- the two the limit is measured
         --  between.
         if Option ("--host-depth", "") /= "" then
            Model_Runner.Llama.Set_Host_Depth_Most (Count ("--host-depth", 1_536));
         end if;

         declare
            --  One measurement of one prompt, with every other option as
            --  the command was given it.
            procedure Measure
              (Prompt   : String;
               Into     : out Speed_Run.Report;
               Timeline : Boolean := Given ("--device-timeline"))
            is
            begin
               Speed_Run.Run
                 (Path        => Option ("--model", ""),
                  Prompt_Path => Prompt,
                  Tokens      => Count ("--max-tokens", 12),
                  Threads     => Number ("--threads",
                                         Model_Runner.Platform.Core_Count - 1),
                  --  The command's own default, not a copy of it. This carried
                  --  its own 128 while the command's went to 512, and a sitting
                  --  taken with it measured a batch nobody would ever run --
                  --  which is the same failure this tool was fixed for once
                  --  before, when it read the prompt file differently from the
                  --  command it publishes figures for.
                  Batch       =>
                    Number ("--batch-size",
                            Model_Runner.Generation.Request'(others => <>)
                              .Batch_Size),

                  --  Named with a value like every other option this command
                  --  takes, so that a reader who saw --repack in the README does
                  --  not have to guess whether it is a flag here. Unnamed, the
                  --  layout run takes unasked: the panels on the processor
                  --  where they fit. This took the file's rows unasked, and
                  --  TinyLlama IQ4_XS read 24 prompt tokens a second here
                  --  against run's 500.
                  Repack      =>
                    (if Given ("--repack")
                     then Mode_Of (Option ("--repack", "none"))
                     else Unasked_Layout
                            (Option ("--model", ""),
                             Backend_Of (Chosen_Backend),
                             Bytes ("--memory-limit"),
                             Exact => Given ("--arith")
                                      and then Option ("--arith", "") = "f32")),

                  --  The benchmark's named storage, or its published f16
                  --  baseline where none is named.
                  Cache       => Cache_Asked,
                  Backend     => Backend_Of (Chosen_Backend),
                  --  run's own default unless named: it stayed at 1.1 here
                  --  after run's went to 1.0, and DeepSeek-Coder-V2-Lite's
                  --  first token after a 529-token prompt was then its end.
                  Penalty     =>
                    (if Given ("--repeat-penalty")
                     then Real_Of (Option ("--repeat-penalty", ""))
                     else Model_Runner.Sampling.Configuration'(others => <>).Repeat_Penalty),
                  Draft       => Option ("--draft-model", ""),
                  --  Three a round from the next block unless named, as run
                  --  drafts from it; 0 turns drafting off, as run's does.
                  Draft_Tokens =>
                    Count ("--draft-tokens",
                           (if Given ("--draft-ngram") then 64 elsif Given ("--draft-next") then 3 else 4)),
                  Draft_Tokens_Set => Given ("--draft-tokens") or else Given ("--draft-ngram"),
                  Draft_Lookup => Given ("--draft-lookup"),
                  Draft_Ngram => Given ("--draft-ngram"),
                  Compare_Drafts => Given ("--compare-drafts"),
                  Full_Turns => Given ("--full-turns"),
                  Repeat_Draft_Mode => Count ("--repeat-draft-mode", 0),
                  Add_Beginning => not Given ("--no-bos"),
                  Draft_Next  => Given ("--draft-next"),
                  Repeats     =>
                    (if Option ("--turns", "") /= ""
                     then Turn_Count (Option ("--turns", ""))
                     else Number ("--repeats", 3)),
                  Budget      => Given ("--budget"),
                  Timeline    => Timeline,
                  Context     => Whole ("--context-size"),
                  Device_Bytes => Bytes ("--device-memory"),
                  Device_Named => Given ("--device-memory"),
                  Expert_Cache => Bytes ("--expert-cache"),

                  --  Paged where the command pages: on a device, unless told
                  --  otherwise. The tool took --paged and dropped it, and opened
                  --  every session unpaged -- which on a device holds a context
                  --  past one storage buffer off the device, so qwen3-8b at its
                  --  own 40,960 positions generated at 11.4 tokens a second here
                  --  and 13.5 under the command.
                  Paged       =>
                    not Given ("--no-paged")
                    and then (Given ("--paged")
                              or else Chosen_Backend = "device"),
                  Ignore_End  => Given ("--ignore-eos"),
                  Draft_Floor => Real_Of (Option ("--draft-floor", "0")),
                  Draft_Adapts => Given ("--draft-adapts"),
                  Result      => Into,
                  Turns       => Option ("--turns", ""),
                  Arithmetic  =>
                    (if Given ("--arith") then Option ("--arith", "") else ""),
                  Memory_Limit => Bytes ("--memory-limit"),
                  No_Cache    => Given ("--no-cache"));
            end Measure;

            Set : constant String := Option ("--prompt-set", "");
         begin
            if Set = "" then
               if Given ("--warmup") then
                  declare
                     Warm : Speed_Run.Report;
                  begin
                     Measure
                       (Option ("--prompt-file",
                                "../tests/fixtures/speed-prompt-110.txt"),
                        Warm);
                     if not Warm.Ran then
                        Ada.Text_IO.Put_Line
                          (Ada.Text_IO.Standard_Error,
                           "speed: the warm-up campaign did not complete");
                        Ada.Command_Line.Set_Exit_Status
                          (Ada.Command_Line.Failure);
                        return;
                     end if;
                     Ada.Text_IO.Put_Line
                       (Ada.Text_IO.Standard_Error,
                        "warm-up: " & Speed_Run.Summary (Warm));
                  end;
               end if;

               --  Unnamed, the 110-token prompt the llama.cpp comparisons
               --  are taken against: the six-token one said nothing of a
               --  prompt's rate. The published figures that were taken from
               --  it name it.
               Measure
                 (Option ("--prompt-file",
                          "../tests/fixtures/speed-prompt-110.txt"),
                  Result);
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error, Speed_Run.Summary (Result));
               Check_Cache_Baseline (Result);

               --  A timeline waits on every submission before the next,
               --  so it says what each step costs and nothing of how they
               --  overlap: a change that cost Gemma 3 4B a sixth of its
               --  prompt by making the host wait read level under it. The
               --  same run again without, and a word where the two differ.
               if Given ("--device-timeline") and then Result.Ran then
                  declare
                     Plain : Speed_Run.Report;
                  begin
                     Measure
                       (Option ("--prompt-file",
                                "../tests/fixtures/speed-prompt-110.txt"),
                        Plain, Timeline => False);
                     if Plain.Ran
                       and then abs (Result.Wall - Plain.Wall)
                                > Plain.Wall / 10
                     then
                        Ada.Text_IO.Put_Line
                          (Ada.Text_IO.Standard_Error,
                           "without the timeline the same run took"
                           & Duration'Image (Plain.Wall)
                           & " s against" & Duration'Image (Result.Wall)
                           & " s with it; the steps above do not account"
                           & " for the difference -- overlap, waiting or a"
                           & " colder first run");
                     end if;
                  end;
               end if;
            else
               --  Every prompt file of a directory, in the order of their
               --  names, each reported as one prompt is and the lot pooled:
               --  a drafter is judged on what it keeps across kinds of text,
               --  and one prompt's luck is the size of the difference.
               declare
                  package Names is new Ada.Containers.Indefinite_Vectors
                    (Positive, String);
                  package Sorting is new Names.Generic_Sorting;

                  Found  : Names.Vector;
                  Search : Ada.Directories.Search_Type;
                  Entry_Of : Ada.Directories.Directory_Entry_Type;
                  Pooled : Speed_Run.Report;
               begin
                  if Ada.Directories.Exists (Set)
                    and then Ada.Directories."="
                               (Ada.Directories.Kind (Set),
                                Ada.Directories.Directory)
                  then
                     Ada.Directories.Start_Search
                       (Search, Set, "*.txt",
                        [Ada.Directories.Ordinary_File => True,
                         others => False]);
                     while Ada.Directories.More_Entries (Search) loop
                        Ada.Directories.Get_Next_Entry (Search, Entry_Of);
                        Found.Append
                          (Ada.Directories.Full_Name (Entry_Of));
                     end loop;
                     Ada.Directories.End_Search (Search);
                  end if;
                  Sorting.Sort (Found);

                  for Prompt of Found loop
                     declare
                        One : Speed_Run.Report;
                     begin
                        Measure (Prompt, One);
                        Ada.Text_IO.Put_Line
                          (Ada.Text_IO.Standard_Error,
                           Ada.Directories.Simple_Name (Prompt) & ": "
                           & Speed_Run.Summary (One));
                        Speed_Run.Pool (Pooled, One);
                        if not One.Ran then
                           Result := One;
                        end if;
                     end;
                  end loop;

                  Ada.Text_IO.Put_Line
                    (Ada.Text_IO.Standard_Error,
                     Speed_Run.Pooled_Summary (Pooled));

                  --  Ran only where every prompt ran: a set with one that
                  --  failed is not a measurement of the set.
                  if Found.Is_Empty then
                     Result.Ran := False;
                  elsif Pooled.Runs = Natural (Found.Length) then
                     Result := Pooled;
                  else
                     Result.Ran := False;
                  end if;
               end;
            end if;
         end;

         --  A run that measured nothing is a failure, and the missing model
         --  is the commonest way to measure nothing. This used to exempt it:
         --  'tests speed' with no --model, and with a path to a file that is
         --  not there, printed "nothing measured" and left with a success.
         --  Every other campaign here refuses to pass on having done nothing
         --  -- the fuzz gate fails when no mutated file reached the engine,
         --  the repository checks fail below a floor, the text campaign
         --  fails when nothing encoded -- and this was the one whose "I did
         --  nothing" was indistinguishable from its "I did".
         if not Result.Ran then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "trajectories" then
      declare
         function Option (Name : String; Default : String := "") return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;
         Include_Content : Boolean := False;
         Clean : Boolean;
      begin
         for Index in 2 .. Ada.Command_Line.Argument_Count loop
            if Ada.Command_Line.Argument (Index) = "--include-content" then
               Include_Content := True;
            end if;
         end loop;
         Trajectory_Export.Run
           (Option ("--mode", "validate"), Option ("--episode"), Option ("--out"),
            Option ("--verification"), Include_Content, Clean);
         if not Clean then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "pristine" then
      --  Build and check a clone of what git carries. Minutes, and it needs
      --  git and Alire; it fetches nothing, because every pin is a path.
      declare
         Root : constant String :=
           (if Ada.Command_Line.Argument_Count >= 2
            then Ada.Command_Line.Argument (2)
            else "..");
         Result : Pristine.Report;
      begin
         Pristine.Run (Root, Result);
         Ada.Text_IO.Put_Line
           (Ada.Text_IO.Standard_Error, Pristine.Summary (Result));

         if not Result.Ran then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "benchmark" then
      --  Measure the kernels. Not part of the mandatory suite: it reports
      --  numbers rather than passing or failing.
      --
      --  Both knobs reach the caller now. Run had a Seconds parameter that
      --  nothing on the command line could set, so a reader who wanted a
      --  figure steadier than a half-second sample had no way to ask for
      --  one -- and the spread over a half second is about a tenth.
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;

         function Number (Name : String; Default : Positive) return Positive is
         begin
            return Positive'Value (Option (Name, ""));
         exception
            when others =>
               return Default;
         end Number;

         --  Minutes to wait, where absent means none.
         function Minutes (Name : String) return Natural is
         begin
            return Natural'Value (Option (Name, ""));
         exception
            when others =>
               return 0;
         end Minutes;

         --  A word on its own rather than a value, so it is looked for
         --  across every argument including the last, which Option cannot
         --  do because it reads the one after the name.
         function Given (Name : String) return Boolean is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return True;
               end if;
            end loop;
            return False;
         end Given;

      begin
         --  Half a second a round when nothing is asked for, which is
         --  what the published figures were taken at; whole seconds when a
         --  steadier number is wanted.
         Benchmarks.Run
           (Seconds =>
              (if Option ("--seconds", "") = ""
               then 0.5
               else Duration (Number ("--seconds", 1))),
            Rounds  => Number ("--rounds", 3),
            Anyway  => Given ("--anyway"),
            Wait    => Minutes ("--wait"));
      end;

   elsif Command = "package" then
      --  Assemble the distributable archive. Nothing is built here and
      --  nothing is fetched; the executable must already exist.
      declare
         Root : constant String :=
           (if Ada.Command_Line.Argument_Count >= 2
            then Ada.Command_Line.Argument (2)
            else "..");
         Into : constant String :=
           (if Ada.Command_Line.Argument_Count >= 3
            then Ada.Command_Line.Argument (3)
            else ".");
         Written : Boolean;
      begin
         Packaging.Run (Root, Into, Written);
         if not Written then
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         end if;
      end;

   elsif Command = "agent-campaign" then
      declare
         function Option (Name, Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;
         Clean : Boolean;
      begin
         if Option ("--base", "") = "" or else Option ("--adapted", "") = ""
           or else Option ("--out", "") = ""
           or else Option ("--mode", "run") not in "run" | "check" | "inspect"
           or else Option ("--thinking", "both") not in "both" | "off"
         then
            Ada.Text_IO.Put_Line
              ("agent-campaign: --base, --adapted and --out are required; --thinking is both or off");
            Ada.Command_Line.Set_Exit_Status (2);
         elsif Option ("--mode", "run") = "inspect" then
            Adapter_Inspection.Run
              (Base => Option ("--base", ""), Adapted => Option ("--adapted", ""),
               Adapter => Option ("--adapter", ""), Output_Path => Option ("--out", ""),
               Base_Bytes => Interfaces.Unsigned_64'Value (Option ("--base-bytes", "0")),
               Adapted_Bytes => Interfaces.Unsigned_64'Value (Option ("--adapted-bytes", "0")),
               Adapter_Bytes => Interfaces.Unsigned_64'Value (Option ("--adapter-bytes", "0")), Clean => Clean);
            Ada.Command_Line.Set_Exit_Status (if Clean then 0 else 1);
         else
            Agent_Campaign.Run
              (Base => Option ("--base", ""), Adapted => Option ("--adapted", ""),
               Program => Option ("--program", "../bin/model_runner"),
               Output_Directory => Option ("--out", ""), Clean => Clean,
               Only => Option ("--task", "edit,find,delegate"),
               Options => Option ("--options", "--backend cpu --threads 8 --kv-cache q4t"),
               Repeats => Positive'Value (Option ("--repeats", "3")),
               Max_Seconds => Positive'Value (Option ("--max-seconds", "300")),
               Context_Size => Positive'Value (Option ("--context-size", "8192")),
               Seed => Natural'Value (Option ("--seed", "42")),
               Check_Only => Option ("--mode", "run") = "check",
               Base_Adapter => Option ("--base-adapter", ""),
               Adapted_Adapter => Option ("--adapted-adapter", ""),
               Base_Scale => Model_Runner.Numerics.Real'Value (Option ("--base-scale", "1")),
               Adapted_Scale => Model_Runner.Numerics.Real'Value (Option ("--adapted-scale", "1")),
               Thinking_Off_Only => Option ("--thinking", "both") = "off");
            Ada.Command_Line.Set_Exit_Status (if Clean then 0 else 1);
         end if;
      exception
         when Constraint_Error =>
            Ada.Text_IO.Put_Line ("agent-campaign: invalid numeric option");
            Ada.Command_Line.Set_Exit_Status (2);
      end;

   elsif Command = "agent-trial" then
      --  A real model on /work tasks, each in a project made fresh: how it
      --  ended, the time, the calls, the work figures, what changed.
      declare
         function Option (Name : String; Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;
         Clean : Boolean;
      begin
         if Option ("--model", "") = "" then
            Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, "agent-trial: --model PATH is needed");
            Ada.Command_Line.Set_Exit_Status (2);
            return;
         end if;
         Agent_Trial.Run
           (Model   => Option ("--model", ""),
            --  The built program, by its .exe form where the host writes one.
            Program => Ada.Directories.Full_Name
                         (Option ("--program",
                                  (if Ada.Directories.Exists ("../bin/model_runner.exe")
                                   then "../bin/model_runner.exe" else "../bin/model_runner"))),
            Options => Option ("--options", ""),
            Only    => Option ("--task", ""),
            Clean   => Clean,
            Repeats =>
              (if Option ("--repeats", "1")'Length in 1 .. 3
                 and then (for all C of Option ("--repeats", "1") => C in '0' .. '9')
                 and then Natural'Value (Option ("--repeats", "1")) >= 1
               then Natural'Value (Option ("--repeats", "1")) else 1),
            --  --isolation workspace: the work written apart and taken in.
            Apart   => Option ("--isolation", "") = "workspace",
            --  --knowledge off: nothing the agents find is kept or told.
            Knowledge => Option ("--knowledge", "on") /= "off",
            --  --carry on: a task's later runs keep its project's state.
            Carry     => Option ("--carry", "off") = "on",
            --  --retrieval whole: the context as it was before excerpts.
            Whole_Files => Option ("--retrieval", "excerpts") = "whole",
            --  --inference adaptive|PROFILE: the calls set by a policy, not as
            --  the session is.
            Inference => Option ("--inference", "fixed"),
            Max_Seconds =>
              (if Option ("--max-seconds", "0")'Length in 1 .. 5
                 and then (for all C of Option ("--max-seconds", "0") => C in '0' .. '9')
               then Natural'Value (Option ("--max-seconds", "0")) else 0),
            Context_Size =>
              (if Option ("--context-size", "0")'Length in 1 .. 7
                 and then (for all C of Option ("--context-size", "0") => C in '0' .. '9')
                 and then Natural'Value (Option ("--context-size", "0")) >= 512
               then Natural'Value (Option ("--context-size", "0")) else 0),
            --  --accept on: a carried run accepts the lessons proposed.
            Accept_Lessons => Option ("--accept", "off") = "on",
            Output_Directory => Option ("--out", ""),
            Interrupt_And_Resume => Option ("--resume-work", "off") = "on");
         Ada.Command_Line.Set_Exit_Status (if Clean then 0 else 1);
      end;

   elsif Command = "adapter-fixture" then
      declare
         function Option (Name, Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;
         Clean : Boolean;
         All_Targets : Boolean := False;
      begin
         for Index in 2 .. Ada.Command_Line.Argument_Count loop
            All_Targets := All_Targets or else Ada.Command_Line.Argument (Index) = "--all-targets";
         end loop;
         Adapter_Fixture.Run (Option ("--model", ""), Option ("--out", ""),
                              Option ("--tensor", "blk.0.ffn_gate.weight"), Clean,
                              Rank => Positive'Value (Option ("--rank", "2")), All_Targets => All_Targets);
         Ada.Command_Line.Set_Exit_Status (if Clean then 0 else 1);
      exception
         when Constraint_Error =>
            Ada.Text_IO.Put_Line ("adapter-fixture: rank must be a positive integer in 1 .. 64");
            Ada.Command_Line.Set_Exit_Status (2);
      end;

   elsif Command = "adapter-bench" then
      declare
         function Option (Name, Default : String) return String is
         begin
            for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
               if Ada.Command_Line.Argument (Index) = Name then
                  return Ada.Command_Line.Argument (Index + 1);
               end if;
            end loop;
            return Default;
         end Option;
         Clean : Boolean;
         Include_Merge : Boolean := False;
      begin
         for Index in 2 .. Ada.Command_Line.Argument_Count loop
            Include_Merge := Include_Merge or else Ada.Command_Line.Argument (Index) = "--include-merge";
         end loop;
         Adapter_Benchmark.Run
           (Option ("--model", ""), Option ("--adapter", ""), Option ("--prompt-file", ""), Option ("--out", ""), Clean,
            Repeats => Positive'Value (Option ("--repeats", "5")),
            Tokens => Positive'Value (Option ("--max-tokens", "16")),
            Threads => Positive'Value (Option ("--threads", "4")),
            Batch => Positive'Value (Option ("--batch-size", "16")),
            Context => Positive'Value (Option ("--context-size", "512")), Include_Merge => Include_Merge);
         Ada.Command_Line.Set_Exit_Status (if Clean then 0 else 1);
      exception
         when Constraint_Error =>
            Ada.Text_IO.Put_Line ("adapter-bench: numeric options must be positive bounded integers");
            Ada.Command_Line.Set_Exit_Status (2);
      end;

   elsif Command = "fixtures" then
      --  Write the synthetic models the acceptance scenarios use. Nothing is
      --  downloaded and nothing large is produced.
      declare
         Directory : constant String :=
           (if Ada.Command_Line.Argument_Count >= 2
            then Ada.Command_Line.Argument (2)
            else "fixtures");
         --  Which architecture to write, for a caller who wants to run the
         --  program by hand against a shape the suite only reaches through
         --  the library. Absent, it is the one the suite's own fixture is.
         Named : constant String :=
           (if Ada.Command_Line.Argument_Count >= 3
            then Ada.Command_Line.Argument (3)
            else "");

         Kind  : Tiny_Model.Fixture_Architecture := Tiny_Model.Llama;
         Known : Boolean := Named = "";

         Stem  : constant String :=
           (if Named = "" then "tiny-model" else "tiny-" & Named);
      begin
         for Choice in Tiny_Model.Fixture_Architecture loop
            if Model_Runner.Text.To_Lower
                 (Tiny_Model.Fixture_Architecture'Image (Choice)) = Named
            then
               Kind := Choice;
               Known := True;
            end if;
         end loop;

         if not Known then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "unknown architecture: " & Named);
            Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
            return;
         end if;

         Tiny_Model.Write (Directory & "/" & Stem & ".gguf", Kind => Kind);
         Ada.Text_IO.Put_Line
           (Ada.Text_IO.Standard_Error,
            "wrote " & Directory & "/" & Stem & ".gguf");
      end;

   else
      Ada.Text_IO.Put_Line
        (Ada.Text_IO.Standard_Error, "unknown command: " & Command);
      Ada.Text_IO.Put_Line
        (Ada.Text_IO.Standard_Error, Tool_Commands.Usage_Line);
      Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
   end if;
end Tests_Main;
