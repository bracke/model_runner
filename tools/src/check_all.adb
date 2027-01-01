with Ada.Real_Time;
with Ada.Streams.Stream_IO;
with GNAT.SHA256;
with Ada.Command_Line;
with Ada.Directories;
with Ada.Exceptions;
with Ada.Strings.Unbounded;
with Ada.Text_IO;

with GNAT.OS_Lib;

with Project_Tools.Lanes;
with Project_Tools.Processes;
with Project_Tools.Release_Checks;
with Project_Tools.Text;
with Project_Tools.Tree_Checks;

--  Full acceptance and release are always fresh. --short and --only are
--  feedback profiles and cannot produce release receipts.
procedure Check_All is
   use Ada.Text_IO;

   function Project_Root return String is
      Here : constant String := Ada.Directories.Current_Directory;
   begin
      if Ada.Directories.Exists (Here & "/model_runner.gpr") then
         return Here;
      elsif Ada.Directories.Exists (Here & "/../model_runner.gpr") then
         return Ada.Directories.Full_Name (Here & "/..");
      else
         return Here;
      end if;
   end Project_Root;

   Root   : constant String := Project_Root;

   --  Whether the conformance sweep is to cross binary32 alone. See the
   --  gate's step below.
   Short  : constant Boolean := Project_Tools.Processes.Has_Argument ("--short");

   --  A built executable, by whichever name this host gives it.
   --
   --  Two paths, because the name is run from the directory the step runs
   --  in and looked for from here. Naming the Unix one alone is how a test
   --  came to report that the command was not built, on the host that
   --  writes .exe; this checklist runs on one host today and would say the
   --  same there.
   function Built (Run_As, Look_In : String) return String is
     (if Ada.Directories.Exists (Look_In & ".exe")
      then Run_As & ".exe" else Run_As);

   Alr    : constant String := Project_Tools.Processes.Locate_Command ("alr");
   Checks : constant Project_Tools.Release_Checks.Checker :=
     Project_Tools.Release_Checks.Create (Root);

   procedure Require_Alire_GNAT_15 is
      Output : Ada.Strings.Unbounded.Unbounded_String;
      Status : Integer;
   begin
      Status :=
        Project_Tools.Processes.Run_Status
          ("verify Alire-selected GNAT 15 toolchain",
           Root,
           Alr,
           GNAT.OS_Lib.Argument_List'
             [new String'("exec"), new String'("--"),
              new String'("gnatls"), new String'("--version")],
           Output,
           Quiet => False);

      if Status /= 0 then
         Put_Line (Standard_Error, "alr exec -- gnatls --version failed");
         Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         raise Program_Error;
      elsif Project_Tools.Text.Contains (Ada.Strings.Unbounded.To_String (Output), "GNATLS 15.") = False then
         Put_Line
           (Standard_Error,
            "model_runner must build with Alire-selected GNAT 15, got: "
            & Ada.Strings.Unbounded.To_String (Output));
         Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         raise Program_Error;
      end if;
   end Require_Alire_GNAT_15;

   Planning : constant Boolean := Project_Tools.Processes.Has_Argument ("--plan");
   After_AUnit : constant Boolean := Project_Tools.Processes.Has_Argument ("--after-aunit");
   Plan : Ada.Strings.Unbounded.Unbounded_String;
   Profile : constant String :=
     (if Short or else Project_Tools.Lanes.Filtered then "feedback"
      elsif Project_Tools.Processes.Has_Argument ("--assessment") then "acceptance"
      elsif After_AUnit then "supplement"
      else "release");

   function Executable_Key (Path : String) return String is
      use Ada.Streams;
      package IO renames Ada.Streams.Stream_IO;
      Input : IO.File_Type;
      Hash : GNAT.SHA256.Context := GNAT.SHA256.Initial_Context;
      Data : Stream_Element_Array (1 .. 65_536);
      Last : Stream_Element_Offset;
   begin
      IO.Open (Input, IO.In_File, Path);
      while not IO.End_Of_File (Input) loop
         IO.Read (Input, Data, Last);
         GNAT.SHA256.Update (Hash, Data (1 .. Last));
      end loop;
      IO.Close (Input);
      return GNAT.SHA256.Digest (Hash);
   end Executable_Key;

   function Inputs_Print return String is
     (Project_Tools.Lanes.Fingerprint
        ([Ada.Strings.Unbounded.To_Unbounded_String (Root & "/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/resources"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/tools/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/tests/tests.gpr"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/model_runner.adc"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/model_runner.gpr"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/alire.toml"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/tests/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/tests/alire.toml"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/../awklib/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/../cryptolib/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/../database/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/../hostkit/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/../httpclient/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/../jpeglib/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/../jsonlib/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/../messages/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/../regexp/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/../sshlib/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/../ssllib/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/../tarlib/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/../terminal_styles/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/../truststores/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/../versionlib/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/../zlib/src")]));

   procedure Step
     (Name    : String;
      Label   : String;
      Dir     : String;
      Program : String;
      Args    : GNAT.OS_Lib.Argument_List)
   is
      use Ada.Real_Time;

      function Key return String is
         Hash : GNAT.SHA256.Context := GNAT.SHA256.Initial_Context;

         procedure Include (Value : String) is
         begin
            GNAT.SHA256.Update (Hash, Value'Length'Image & ":" & Value);
         end Include;
      begin
         Include ("model-runner-gate-v1");
         Include (Profile);
         Include (Name);
         Include (Dir);
         Include (Executable_Key (if Program (Program'First) = '.' then Dir & "/" & Program else Program));
         Include (Executable_Key (Ada.Command_Line.Command_Name));
         for Arg of Args loop
            Include (Arg.all);
         end loop;
         if Name /= "fuzz-long" then
            Include (Inputs_Print);
         end if;
         return GNAT.SHA256.Digest (Hash);
      end Key;
   begin
      if Planning then
         if Project_Tools.Lanes.Selected (Label) then
            Ada.Strings.Unbounded.Append (Plan, " " & Name);
         end if;
         return;
      elsif not Project_Tools.Lanes.Selected (Label) then
         Put_Line ("gate-v1 " & Profile & " " & Name & " omitted");
         return;
      end if;
      declare
         Start : constant Time := Clock;
         Before : constant String := Key;
         Ready : constant Time := Clock;
         Id : constant String := "gate-v1 " & Profile & " " & Name & " " & Before;
      begin
         Put_Line (Id & " running lookup_s=" & To_Duration (Ready - Start)'Image);
         Project_Tools.Release_Checks.Run (Label, Dir, Program, Args);
         if Before /= Key then
            raise Program_Error with "verification inputs changed during " & Name;
         end if;
         Put_Line ("gate-receipt-v1 " & Profile & " " & Name & " " & Before);
         Put_Line (Id & " passed wall_s=" & To_Duration (Clock - Start)'Image);
      exception
         when others =>
            Put_Line (Standard_Error, Id & " failed, downstream checks unrun");
            raise;
      end;
   end Step;

begin
   if not Ada.Directories.Exists (Root & "/model_runner.gpr") then
      Put_Line (Standard_Error, "check_all must be run from the model_runner root or tools directory");
      Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
      return;
   end if;

   if not Planning then
      Project_Tools.Processes.Require_Command
        ("alr", "alr executable not found on PATH");
      Require_Alire_GNAT_15;
   end if;

   Project_Tools.Release_Checks.Require_File (Checks, "model_runner.gpr");
   Project_Tools.Release_Checks.Require_File (Checks, "tests/tests.gpr");
   Project_Tools.Release_Checks.Require_File
     (Checks, "tools/model_runner_check_all.gpr");
   Project_Tools.Release_Checks.Require_File
     (Checks, "resources/messages/catalog.txt");

   --  model_runner keeps its checks in the tests crate rather than a separate
   --  check_model_runner crate, because the specification this was built to
   --  requires every piece of project tooling to be Ada living there. The
   --  checks themselves are the same kind: repository structure, dependency
   --  boundaries, layering, and the documentation generated from the code.
   --  Validate both executables and the library rather than relying on a
   --  previous development build. Keep the tests' dependency on the same
   --  strict profile, overriding its ordinary release-engine preference.
   Step
     ("runner", "validate the runner", Root, Alr,
      [new String'("build"), new String'("--validation")]);
   Step
     ("tests", "validate the tests and runner library", Root & "/tests", Alr,
      [new String'("build"), new String'("--validation"),
       new String'("--profiles=model_runner=validation")]);
   --  Two programs with projects of their own, which the builds above leave
   --  out and the gate's warning check asks for.
   Step
     ("state-snapshots", "validate the state snapshot tests", Root & "/tests", Alr,
      [new String'("exec"), new String'("--"), new String'("gprbuild"), new String'("-P"),
       new String'("state_snapshots.gpr"), new String'("-p"), new String'("-j0")]);
   Step
     ("verifier", "validate the candidate verifier", Root, Alr,
      [new String'("exec"), new String'("--"), new String'("gprbuild"), new String'("-P"),
       new String'("tools/phase12_verifier.gpr"), new String'("-p"), new String'("-j0")]);

   --  One step, because tests check is one gate: it runs the suite, the
   --  repository and layering checks, the conformance comparison against the
   --  independently written forward pass, and a short fuzzing campaign, and
   --  it fails when a test is written and registered by nothing or when the
   --  suite has shrunk.
   --
   --  Those four used to be four steps here. That was not wrong, but it was
   --  a second definition of what must pass, kept in step with the first by
   --  hand -- and this repository has spent a great deal of effort removing
   --  exactly that arrangement everywhere else it appeared.
   --  A runner that cannot spend the hours the whole conformance sweep
   --  takes asks for --short, which the gate passes on: binary32 weights
   --  alone, every architecture and shape still. A release runs it whole.
   if After_AUnit then
      --  Ada Quality already ran the suite in this assessment. Retain the
      --  device requirement for the registered project's release checks.
      Step
        ("check-after-aunit", "repository checks, conformance and fuzzing", Root & "/tests",
         Built ("./bin/tests", Root & "/tests/bin/tests"),
         (if Profile = "supplement" then
             GNAT.OS_Lib.Argument_List'[new String'("check"), new String'("--after-aunit"),
                                        new String'("--require-device")]
          else GNAT.OS_Lib.Argument_List'[new String'("check"), new String'("--after-aunit")]));
   elsif Short then
      Step
        ("check-short", "suite, repository checks, short conformance and fuzzing",
         Root & "/tests",
         Built ("./bin/tests", Root & "/tests/bin/tests"),
         [new String'("check"), new String'("--short")]);
   else
      Step
        ("check", "suite, repository checks, conformance and fuzzing", Root & "/tests",
         Built ("./bin/tests", Root & "/tests/bin/tests"),
         (if Profile = "release"
          then GNAT.OS_Lib.Argument_List'[new String'("check"), new String'("--require-device")]
          else GNAT.OS_Lib.Argument_List'[1 => new String'("check")]));
   end if;

   --  The long campaign, which is this checklist's own addition. The gate
   --  asks whether the parser still refuses what it should; two thousand
   --  cases are for finding a way to break it that nobody has found yet, and
   --  that is worth a release's time rather than a developer's.
   Step
     ("fuzz-long", "container fuzzing, long campaign", Root & "/tests",
      Built ("./bin/tests", Root & "/tests/bin/tests"),
      (if Profile in "release" | "supplement"
       then GNAT.OS_Lib.Argument_List'[new String'("fuzz"), new String'("--seed"), new String'("1"),
              new String'("--cases"), new String'("2000"), new String'("--require-device")]
       else GNAT.OS_Lib.Argument_List'[new String'("fuzz"), new String'("--seed"), new String'("1"),
              new String'("--cases"), new String'("2000")]));

   --  The gate reads these now, and the library's as well, which this never
   --  did: forty-nine warnings were waiting under model_runner/obj because
   --  the only thing that looked at build logs looked at the other two trees.
   if not Planning then
      Project_Tools.Tree_Checks.Require_No_Nonempty_Stderr (Root & "/tools/obj");
   end if;

   --  And the gate checks itself. check_all_selftest runs this program from
   --  a directory that is not a model_runner tree and requires it to refuse,
   --  which is the one thing a checklist cannot establish by passing: a
   --  checklist that accepted anything would pass too.
   --
   --  It was written, declared as an executable, and called by nothing --
   --  not here, not in the README, not by any test. Fifty-nine lines
   --  guarding the thing that gates every release, run only if somebody
   --  remembered the name.
   --
   --  Last, so that a failure here is read against a run that otherwise
   --  passed, and safe from running forever: the copy it starts finds no
   --  model_runner.gpr and returns before it reaches this line.
   Step
     ("selftest", "the checklist refuses what it should", Root,
      Root & "/tools/bin/check_all_selftest", GNAT.OS_Lib.Argument_List'[]);

   if Planning then
      Put_Line ("gate-plan-v1 " & Profile & Ada.Strings.Unbounded.To_String (Plan));
   elsif Profile /= "release" then
      Put_Line ("model_runner " & Profile & " checks passed");
   else
      Put_Line ("model_runner aggregate release checklist passed");

   end if;
   Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Success);
exception
   when E : others =>
      Put_Line
        (Standard_Error,
         "model_runner aggregate release checklist failed: " & Ada.Exceptions.Exception_Message (E));
      Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
end Check_All;
