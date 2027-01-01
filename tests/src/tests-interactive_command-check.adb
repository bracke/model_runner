separate (Tests.Interactive_Command)
procedure Check (Restore_Settings : not null access procedure)
is
   package U renames Ada.Strings.Unbounded;
   package Files renames Project_Tools.Files;
   use type Ada.Real_Time.Time;
   use type Ada.Streams.Stream_Element_Offset;
   use type Hostkit.Descriptors.Descriptor;
   use type Hostkit.Spawn.Spawn_Outcome;
   Home : constant String := Ada.Directories.Full_Name ("obj/native-interactive-agent");
   Model : constant String := Home & "/model.gguf";
   Plain : constant String := "../bin/model_runner";
   Binary : constant String :=
     Ada.Directories.Full_Name (if Ada.Directories.Exists (Plain) then Plain else Plain & ".exe");
   Server_Plain : constant String := "bin/tests";
   Server : constant String := Ada.Directories.Full_Name
     (if Ada.Directories.Exists (Server_Plain) then Server_Plain else Server_Plain & ".exe");
   Answer : constant String := "interactive-fixture-answer";
   Unit_Text : constant String := "package Preserved is end Preserved;" & ASCII.LF;

   procedure Run (Name, Settings, Lines : String; Success : Boolean := True) is
      Root : constant String := Home & "/" & Name;
      Configuration : constant String := Root & "/settings";
      Saved : constant String := Root & "/saved.txt";
      Log : constant String := Root & "/stderr.txt";
      Words : Hostkit.String_Vectors.Vector;
      Pair : Hostkit.Pty.Pair;
      Options : Hostkit.Spawn.Options;
      Child : Hostkit.Spawn.Process_Handle;
      Watcher : Child_Guards.Guard;
      Outcome : Hostkit.Spawn.Status;
      Drawn : U.Unbounded_String;
      Deadline : constant Ada.Real_Time.Time := Ada.Real_Time.Clock + Ada.Real_Time.Seconds (30);
      Finished : Boolean := False;
      Before : U.Unbounded_String;
      Ready_Task, Candidate_Task, Pending_Task, Pending_Workspace : U.Unbounded_String;
      Cursor_Answered : Natural := 0;
      Auto_Cursor : Boolean := True;

      procedure Add (Text : String) is
      begin
         Words.Append (U.To_Unbounded_String (Text));
      end Add;

      procedure Take (Quiet : Natural := 100) is
         Buffer : Ada.Streams.Stream_Element_Array (1 .. 4_096);
         Last : Ada.Streams.Stream_Element_Offset;
      begin
         while Ada.Real_Time.Clock < Deadline
           and then Hostkit.Descriptors.Wait_Readable (Pair.From_Child, Quiet)
         loop
            exit when Hostkit.Descriptors."/="
              (Hostkit.Descriptors.Read (Pair.From_Child, Buffer, Last), Hostkit.Descriptors.Transfer_Ok)
              or else Last < Buffer'First;
            for Byte of Buffer (Buffer'First .. Last) loop
               U.Append (Drawn, Character'Val (Byte));
            end loop;
            --  Findings use the terminal's cursor report instead of the
            --  conversation prompt. Reply as a terminal would, including
            --  when the query arrived across two reads.
            while Cursor_Answered < U.Length (Drawn) loop
               declare
                  Query : constant Natural := U.Index (Drawn, ASCII.ESC & "[6n", From => Cursor_Answered + 1);
                  Reply : constant Ada.Streams.Stream_Element_Array (1 .. 6) := [27, 91, 49, 59, 55, 82];
                  Sent : Ada.Streams.Stream_Element_Offset;
                  Written : Hostkit.Descriptors.Transfer_Outcome;
               begin
                  exit when Query = 0;
                  if Auto_Cursor then
                     Written := Hostkit.Descriptors.Write (Pair.To_Child, Reply, Sent);
                     Assert (Hostkit.Descriptors."="
                               (Written, Hostkit.Descriptors.Transfer_Ok)
                             and then Sent = Reply'Last, "the terminal did not return its cursor position");
                  end if;
                  Cursor_Answered := Query + 3;
               end;
            end loop;
         end loop;
      end Take;

      procedure Await_Prompt (After : Natural) is
         Ready : constant String := ASCII.ESC & "[?2004h";
      begin
         while Ada.Real_Time.Clock < Deadline
           and then U.Index (Drawn, Ready, From => After + 1) = 0
         loop
            Take (50);
         end loop;
         Assert (U.Index (Drawn, Ready, From => After + 1) > 0,
                 "the full interactive terminal did not become ready: " & U.To_String (Drawn));
      end Await_Prompt;

      procedure Type_Keys (Text : String) is
         Keys : Ada.Streams.Stream_Element_Array (1 .. Ada.Streams.Stream_Element_Offset (Text'Length));
         Last : Ada.Streams.Stream_Element_Offset;
      begin
         for Index in Text'Range loop
            Keys (Ada.Streams.Stream_Element_Offset (Index - Text'First + 1)) := Character'Pos (Text (Index));
         end loop;
         declare
            Written : constant Hostkit.Descriptors.Transfer_Outcome :=
              Hostkit.Descriptors.Write (Pair.To_Child, Keys, Last);
         begin
            Assert (Hostkit.Descriptors."=" (Written, Hostkit.Descriptors.Transfer_Ok) and then Last = Keys'Last,
                    "the bounded conversation could not receive its complete input");
         end;
      end Type_Keys;

      procedure Send (Text : String; Wait_For_Prompt : Boolean := True) is
         From : constant Natural := U.Length (Drawn);
      begin
         Type_Keys (Text & ASCII.CR);
         Take;
         if Wait_For_Prompt then
            Await_Prompt (From);
         end if;
      end Send;

      procedure Complete (Prefix, Suffix : String) is
         From : constant Positive := U.Length (Drawn) + 1;
         Suggestion : constant String := ASCII.ESC & "[2m" & Suffix & ASCII.ESC & "[0m";
      begin
         Type_Keys (Prefix);
         while Ada.Real_Time.Clock < Deadline and then U.Index (Drawn, Suggestion, From => From) = 0 loop
            Take (50);
         end loop;
         Assert (U.Index (Drawn, Suggestion, From => From) > 0,
                 "the native terminal did not offer the expected exact completion: " & Prefix);
         Send (ASCII.ESC & "[C");
      end Complete;

      procedure Assert_Task (Id, Expected : String) is
         package S renames Model_Runner.Framework.Stores;
         Store : S.Store;
         Status : Model_Runner.Errors.Error_Info;
      begin
         S.Open_To_Read (Store, Root, Status);
         Assert (Model_Runner.Errors.Is_Ok (Status), "could not inspect the native terminal task");
         Assert (Model_Runner.Framework.Tasks.State_Of (Store, Id) = Expected,
                 "the terminal command changed the wrong native task state: " & Id);
         S.Close (Store);
      end Assert_Task;

      function Task_Revision (Id : String) return String is
         package S renames Model_Runner.Framework.Stores;
         package R renames Model_Runner.Framework.Records;
         Store : S.Store;
         Value : R.Item;
         Status : Model_Runner.Errors.Error_Info;
      begin
         S.Open_To_Read (Store, Root, Status);
         Assert (Model_Runner.Errors.Is_Ok (Status), "could not inspect the native task revision");
         Model_Runner.Framework.Tasks.Definition (Store, Id, Value, Status);
         Assert (Model_Runner.Errors.Is_Ok (Status), "could not read the native task definition");
         S.Close (Store);
         return R.Fingerprint_Of (Value);
      exception
         when others =>
            S.Close (Store);
            raise;
      end Task_Revision;

      procedure Abort_Completion
        (Escape : Boolean; Keys : String := ""; Cancel : Character := ASCII.ESC;
         Late_Cursor : Boolean := False; Reply_After_Cancel : Boolean := False) is
         Id : constant String := U.To_String (Ready_Task);
         Prior : constant String := Task_Revision (Id);
         From : constant Positive := U.Length (Drawn) + 1;
      begin
         Auto_Cursor := not Late_Cursor;
         Send ("/task complete " & Id, Wait_For_Prompt => False);
         while Ada.Real_Time.Clock < Deadline and then U.Index (Drawn, "after found:", From => From) = 0 loop
            Take (50);
         end loop;
         Assert (U.Index (Drawn, "after found:", From => From) > 0,
                 "analysis completion did not ask for independent findings: " & U.To_String (Drawn));
         if Late_Cursor then
            --  Simulate a slow terminal response arriving among typed keys,
            --  beyond the bounded initial cursor-position wait.
            delay 0.2;
         end if;
         Auto_Cursor := True;
         if Escape then
            declare
               Before : constant Natural := U.Length (Drawn);
            begin
               if Keys /= "" then
                  Type_Keys (Keys);
                  Take;
               end if;
               Type_Keys ([1 => Cancel] & (if Reply_After_Cancel then ASCII.ESC & "[1;7R" else ""));
               Await_Prompt (Before);
            end;
         else
            Send ("/task note " & Id & " injected-unapproved-note");
         end if;
         Assert_Task (Id, "accepted");
         Assert (Task_Revision (Id) = Prior,
                 "aborting findings changed task evidence or executed a command typed as findings");
      end Abort_Completion;

      procedure Record_Unverified_Findings is
         Id : constant String := "TASK-004";
         Finding : constant String := "Confirmed the fixture boundary by hand.";
         From : Natural;
         Store : Model_Runner.Framework.Stores.Store;
         Value : Model_Runner.Framework.Records.Item;
         Status : Model_Runner.Errors.Error_Info;
      begin
         Send ("/task new Record the independent manual inspection kind=analysis");
         From := U.Length (Drawn);
         Send ("/task complete " & Id, Wait_For_Prompt => False);
         while Ada.Real_Time.Clock < Deadline and then U.Index (Drawn, "after found:", From => From + 1) = 0 loop
            Take (50);
         end loop;
         Assert (U.Index (Drawn, "after found:", From => From + 1) > 0,
                 "manual analysis did not ask for its operator's findings");
         From := U.Length (Drawn);
         Send (Finding);
         --  This fixture deliberately has no verification profile. Keeping
         --  the operator's finding must not manufacture passing evidence.
         Assert_Task (Id, "accepted");
         Assert (U.Index (Drawn, Model_Runner.Errors.Diagnostic_Code (Model_Runner.Errors.Framework_Not_Found),
                          From => From + 1) > 0,
                 "manual findings did not report the missing independent verification profile");
         Model_Runner.Framework.Stores.Open_To_Read (Store, Root, Status);
         Assert (Model_Runner.Errors.Is_Ok (Status), "could not inspect the completed manual analysis");
         Model_Runner.Framework.Tasks.Definition (Store, Id, Value, Status);
         Model_Runner.Framework.Stores.Close (Store);
         Assert (Model_Runner.Errors.Is_Ok (Status)
                 and then Model_Runner.Framework.Records.Get (Value, "notes") = "found: " & Finding,
                 "the refused completion lost or changed its operator's exact findings");
         From := U.Length (Drawn);
         Send ("/task show " & Id);
         Assert (U.Index (Drawn, Finding, From => From + 1) > 0,
                 "the task view lost the unverified manual finding");
         From := U.Length (Drawn);
         Send ("/result " & Id);
         Assert (U.Index (Drawn, Finding, From => From + 1) = 0,
                 "the result view presented unverified findings as a completed answer");
         Assert_Task (Id, "accepted");
      end Record_Unverified_Findings;

      procedure Cancel_With_Answer (Answer : String) is
         From : constant Positive := U.Length (Drawn) + 1;
      begin
         Send ("/cancel " & U.To_String (Ready_Task), Wait_For_Prompt => False);
         while Ada.Real_Time.Clock < Deadline
           and then U.Index (Drawn, "yes/no; Enter is no", From => From) = 0
         loop
            Take (50);
         end loop;
         Assert (U.Index (Drawn, "yes/no; Enter is no", From => From) > 0,
                 "task cancellation did not ask for explicit confirmation");
         Send (Answer);
      end Cancel_With_Answer;
   begin
      Ada.Directories.Create_Path (Root & "/src");
      Files.Write_Text_File (Root & "/src/preserved.ads", Unit_Text);
      Before := U.To_Unbounded_String (Files.Read_Raw_File (Root & "/src/preserved.ads"));
      Files.Write_Text_File
        (Root & "/fixture.gpr",
         "project Fixture is" & ASCII.LF
         & "   for Source_Dirs use (""src"");" & ASCII.LF
         & "   for Object_Dir use ""obj"";" & ASCII.LF
         & "end Fixture;" & ASCII.LF);
      Files.Write_Text_File (Configuration, Settings & ASCII.LF);
      if Name = "native-commands" then
         Files.Write_Text_File (Home & "/authority.db", "refuse");
         Native_Project
           (Root, Home & "/authority.db",
            Ada.Directories.Full_Name ("bin/qualification_authority_probe" & Hostkit.Fs.Executable_Suffix),
            Ready_Task, Candidate_Task, Pending_Task, Pending_Workspace);
      end if;
      Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Configuration);
      Add (Model);
      Add ("--interactive");
      Add ("--backend");
      Add ("cpu");
      Add ("--threads");
      Add ("1");
      Add ("--max-tokens");
      Add ("1");
      Add ("--temperature");
      Add ("0");
      Add ("--seed");
      Add ("1");
      Add ("--stop");
      Add (" fixture-stop");
      Assert (Hostkit.Pty.Is_Supported and then Hostkit.Pty.Open (Pair),
              "the full interactive command requires a supported pseudo-terminal");
      if Pair.Device = Hostkit.Descriptors.Invalid then
         --  Windows' console has no device to hold, and redraws what a program writes.
         Hostkit.Pty.Close (Pair);
         Ada.Text_IO.Put_Line ("note: no pseudo-terminal device here; not checked");
         return;
      end if;
      Options.Working_Directory := U.To_Unbounded_String (Root);
      Assert (Hostkit.Pty.Set_Size (Pair, (Rows => 24, Columns => 100))
              and then Hostkit.Pty.Attach (Pair, Options), "the native terminal could not be attached");
      Assert (Hostkit.Spawn.Start (Binary, Words, Options, Child) = Hostkit.Spawn.Spawn_Ok,
              "the full interactive command did not start");
      Child_Guards.Watch (Watcher, Child);
      Hostkit.Pty.Close_Device (Pair);
      if Success then
         Await_Prompt (0);
         declare
            First : Positive := Lines'First;
         begin
            for Index in Lines'Range loop
               if Lines (Index) = ASCII.LF then
                  if Index > First then
                     declare
                        From : constant Positive := U.Length (Drawn) + 1;
                     begin
                        Send (Lines (First .. Index - 1));
                        if Lines (First) /= '/' then
                           Assert (U.Index (Drawn, Answer, From => From) > 0,
                                   "the native tool turn did not complete its answer: " & U.To_String (Drawn));
                        end if;
                     end;
                  end if;
                  First := Index + 1;
               end if;
            end loop;
         end;
         if Name = "keyboard" then
            Complete ("/conte", "xt");
            Assert (Hostkit.Pty.Set_Size (Pair, (Rows => 12, Columns => 24)),
                    "the native input fixture could not resize its terminal");
            --  Kitty reports keys separately from their UTF-8 bytes. Mix
            --  shifted text, non-ASCII text, keypad keys and an ignored key.
            Send (ASCII.ESC & "[107;2u" & "itty-fixture-marker "
                  & ASCII.ESC & "[233u" & ASCII.ESC & "[8364u" & ASCII.ESC & "[128578u"
                  & ASCII.ESC & "[D" & ASCII.ESC & "[C"
                  & " " & ASCII.ESC & "[57399u" & ASCII.ESC & "[57409u"
                  & ASCII.ESC & "[57410u" & ASCII.ESC & "[57411u"
                  & ASCII.ESC & "[57412u" & ASCII.ESC & "[57413u"
                  & ASCII.ESC & "[57415u" & ASCII.ESC & "[57344u");
            --  Modified Enter inserts a line break without submitting an
            --  unfinished turn. A narrow terminal must keep the whole turn.
            Send ("keyboard-before" & ASCII.ESC & "[13;2u" & "keyboard-after");
            Send (ASCII.ESC & "[200~" & "pasted-before" & ASCII.LF
                  & "/task integrate TASK-999" & ASCII.LF & "pasted-after" & ASCII.ESC & "[201~");
            Send ("discarded-keyboard-input" & ASCII.ESC & "[1;5D" & ASCII.ESC & "[1;5C"
                  & ASCII.ETB & ASCII.SOH & ASCII.VT & "keyboard-edited-marker");
            Send ("keyboard-long-marker " & String'(1 .. 128 => 'a'));
         end if;
         if Name = "native-commands" then
            Abort_Completion (Escape => True);
            Abort_Completion (Escape => False);
            --  Editing a wrapped answer, including wide UTF-8 characters,
            --  cursor/function/Alt keys and C1 controls, must still leave
            --  the task untouched when the operator interrupts it.
            Abort_Completion
              (Escape => True,
               Keys => String'(1 .. 120 => 'x') & Character'Val (16#E7#)
                 & Character'Val (16#95#) & Character'Val (16#8C#) & ASCII.BS & ASCII.BS
                 & ASCII.ESC & "[D" & ASCII.ESC & "OP" & ASCII.ESC & "b"
                 & Character'Val (16#C2#) & Character'Val (16#80#)
                 & Character'Val (16#C2#) & "x",
               Cancel => ASCII.ETX);
            Abort_Completion (Escape => True, Cancel => ASCII.EOT);
            Abort_Completion
              (Escape => True, Keys => "edited" & ASCII.BS & ASCII.ESC & "[1;7R" & ASCII.BS,
               Cancel => ASCII.ETX, Late_Cursor => True);
            --  A cursor reply delivered after Escape belongs to the old
            --  question; a terminal that never replies must remain usable.
            Abort_Completion (Escape => True, Late_Cursor => True, Reply_After_Cancel => True);
            Abort_Completion (Escape => True, Late_Cursor => True);
            Abort_Completion (Escape => True, Cancel => ASCII.EOT);
            Send ("/sandbox");
            Send ("/sandbox read_source: roots=missing-place/");
            Send ("/sandbox write_source: roots=src/");
            Send ("/sandbox off");
            Send ("/cancel");
            Send ("/cancel all");
            Send ("/cancel TASK-999");
            Send ("/cancel " & U.To_String (Candidate_Task));
            Assert_Task (U.To_String (Candidate_Task), "candidate");
            Cancel_With_Answer ("no");
            Assert_Task (U.To_String (Ready_Task), "accepted");
            Cancel_With_Answer ("yes");
            Assert_Task (U.To_String (Ready_Task), "cancelled");
            Send ("/cancel " & U.To_String (Ready_Task));
            Send ("/result publish");
            Send ("/result show");
            Send ("/result full");
            Send ("/result dismiss 1");
            Send ("/result restore 1");
            Send ("/result 2");
            Send ("/result show RES-MISSING RES-ABSENT full");
            Send ("/result list");
            Complete ("/result li", "st");
            Complete ("/result ", "list");
            Send ("/task integrate " & U.To_String (Pending_Task));
            Send ("/task integrate " & U.To_String (Pending_Task) & " anyway");
            Send ("/task integrate " & U.To_String (Pending_Task) & " resolved");
            Send ("/task integrate " & U.To_String (Pending_Task) & " resolved anyway");
            Record_Unverified_Findings;
            declare
               package S renames Model_Runner.Framework.Stores;
               Store : S.Store;
               Status : Model_Runner.Errors.Error_Info;
            begin
               S.Open_To_Read (Store, Root, Status);
               Assert (Model_Runner.Errors.Is_Ok (Status), "could not inspect the guarded waiting workspace");
               Assert (Model_Runner.Framework.Workspaces.Active_For (Store, U.To_String (Pending_Task))
                         = U.To_String (Pending_Workspace)
                       and then not Ada.Directories.Exists (Root & "/src/waiting.ads"),
                       "a terminal command integrated or discarded an unrelated qualified workspace");
               S.Close (Store);
            end;
            Assert (Project_Tools.Text.Contains
                      (U.To_String (Drawn), Model_Runner.Errors.Diagnostic_Code
                        (Model_Runner.Errors.Framework_Integration_Refused)),
                    "the legacy native terminal command did not refuse missing integration authority");
         end if;
         Send ("/save " & Saved);
         Send ("/exit", Wait_For_Prompt => False);
      end if;
      while Ada.Real_Time.Clock < Deadline loop
         Take (50);
         if Child_Guards.Wait (Watcher, 0.0, Outcome) then
            Finished := True;
            exit;
         end if;
      end loop;
      Hostkit.Pty.Close (Pair);
      Files.Write_Text_File (Log, U.To_String (Drawn));
      Restore_Settings.all;
      Assert (Finished,
              "the bounded interactive command did not finish: " & Name & ": " & Text_Of (Log));
      Assert ((Outcome.Exit_Code = 0) = Success,
              "the interactive command reported the wrong result: " & Name & ": " & Text_Of (Log));
      Assert (Files.Read_Raw_File (Root & "/src/preserved.ads") = U.To_String (Before),
              "the interactive fixture changed unrelated source");
      if Success then
         Assert (Ada.Directories.Exists (Saved), "the full interactive command did not save its conversation");
         declare
            Kept : constant String := Text_Of (Saved);
         begin
            Assert (Project_Tools.Text.Contains (Kept, "first-user-marker")
                    and then Project_Tools.Text.Contains (Kept, Answer),
                    "the native tool loop lost its user turn or deterministic model answer: " & Kept);
            if Name = "switching" then
               Assert (Project_Tools.Text.Contains (Kept, "plain-user-marker")
                       and then Project_Tools.Text.Contains (Kept, "last-user-marker"),
                       "switching tool mode lost a conversation turn");
            end if;
            if Name = "mcp" then
               Assert (Project_Tools.Text.Contains (Text_Of (Log), "rejected"),
                       "the interactive command hid the unavailable local MCP service");
            end if;
            if Name = "keyboard" then
               Assert (Project_Tools.Text.Contains
                         (Kept, "Kitty-fixture-marker " & Character'Val (16#C3#) & Character'Val (16#A9#)
                          & Character'Val (16#E2#) & Character'Val (16#82#) & Character'Val (16#AC#)
                          & Character'Val (16#F0#) & Character'Val (16#9F#)
                          & Character'Val (16#99#) & Character'Val (16#82#) & " 0./*-+=")
                       and then Project_Tools.Text.Contains (Kept, "keyboard-before" & ASCII.LF & "keyboard-after")
                       and then Project_Tools.Text.Contains
                         (Kept, "pasted-before" & ASCII.LF & "/task integrate TASK-999" & ASCII.LF & "pasted-after")
                       and then Project_Tools.Text.Contains (Kept, "keyboard-edited-marker")
                       and then not Project_Tools.Text.Contains (Kept, "discarded-keyboard-input")
                       and then Project_Tools.Text.Contains (Kept, "keyboard-long-marker " & String'(1 .. 128 => 'a')),
                       "native terminal key decoding, multiline entry or wrapping changed the saved input: " & Kept);
            end if;
         end;
      elsif Name = "invalid-health" then
         Assert (not Ada.Directories.Exists (Saved), "invalid Code Health policy started a conversation");
         Assert (Project_Tools.Text.Contains (Text_Of (Log), "MR-FRAMEWORK-0005")
                 and then Project_Tools.Text.Contains (Text_Of (Log), "code-health.fast-profile")
                 and then Project_Tools.Text.Contains (Text_Of (Log), "unknown enabled profile"),
                 "the invalid interactive profile did not identify its refused policy");
      else
         Assert (not Ada.Directories.Exists (Saved)
                 and then Project_Tools.Text.Contains (Text_Of (Log), "MR-FRAMEWORK-0005"),
                 "invalid interactive Code Health scalar was accepted or not diagnosed");
      end if;
   exception
      when others =>
         Files.Write_Text_File (Log, U.To_String (Drawn));
         Hostkit.Pty.Close (Pair);
         Restore_Settings.all;
         raise;
   end Run;
begin
   if Ada.Directories.Exists (Home) then
      Ada.Directories.Delete_Tree (Home);
   end if;
   Ada.Directories.Create_Path (Home);
   Tiny_Model.Write
     (Model, Room => 32_768, Forced_Output => Answer & " fixture-stop",
      Template => Text_Of ("fixtures/qwen3-coder-own.jinja"));
   Run
     ("switching", "code-health.enabled = false",
      "first-user-marker" & ASCII.LF & ASCII.LF & "/tools off" & ASCII.LF
      & "plain-user-marker" & ASCII.LF & ASCII.LF & "/tools on" & ASCII.LF
      & "last-user-marker" & ASCII.LF & ASCII.LF);
   Run ("health", "code-health.enabled = true", "first-user-marker" & ASCII.LF & ASCII.LF);
   Run ("keyboard", "code-health.enabled = false", "first-user-marker" & ASCII.LF & ASCII.LF);
   Run ("native-commands", "code-health.enabled = false", "first-user-marker" & ASCII.LF & ASCII.LF);
   Run
     ("mcp", "code-health.enabled = false" & ASCII.LF
      & "mcp.fixture = " & Server & " fake-mcp" & ASCII.LF
      & "mcp.rejected = " & Server & " fake-mcp initialize-error",
      "first-user-marker" & ASCII.LF & ASCII.LF);
   Run
     ("invalid-health", "code-health.enabled = true" & ASCII.LF & "code-health.fast-profile = missing-profile",
      "first-user-marker" & ASCII.LF & ASCII.LF, Success => False);
   Run ("bad-enabled", "code-health.enabled = invalid", "", Success => False);
   Run ("bad-on-edit", "code-health.on-edit = invalid", "", Success => False);
   Run ("bad-fast", "code-health.fast-deadline = invalid", "", Success => False);
   Run ("bad-focused", "code-health.focused-deadline = 0", "", Success => False);
   Run ("bad-stagnant", "code-health.max-stagnant = 0", "", Success => False);
   Run ("bad-assessments", "code-health.max-assessments = 0", "", Success => False);
   Run ("bad-feedback", "code-health.feedback-limit = 0", "", Success => False);
   File_Commands (Home, Binary);
   Restore_Settings.all;
exception
   when others =>
      Restore_Settings.all;
      raise;
end Check;
