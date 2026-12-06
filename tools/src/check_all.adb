with Ada.Command_Line;
with Ada.Directories;
with Ada.Exceptions;
with Ada.Strings.Unbounded;
with Ada.Text_IO;

with GNAT.OS_Lib;

with Project_Tools.Processes;
with Project_Tools.Release_Checks;
with Project_Tools.Text;
with Project_Tools.Tree_Checks;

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
   Short  : constant Boolean :=
     Ada.Command_Line.Argument_Count >= 1
     and then Ada.Command_Line.Argument (1) = "--short";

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
begin
   if not Ada.Directories.Exists (Root & "/model_runner.gpr") then
      Put_Line (Standard_Error, "check_all must be run from the model_runner root or tools directory");
      Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
      return;
   end if;

   Project_Tools.Processes.Require_Command
     ("alr", "alr executable not found on PATH");
   Require_Alire_GNAT_15;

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
   Project_Tools.Release_Checks.Run
     ("validate the runner", Root, Alr,
      [new String'("build"), new String'("--validation")]);
   Project_Tools.Release_Checks.Run
     ("validate the tests and runner library", Root & "/tests", Alr,
      [new String'("build"), new String'("--validation"),
       new String'("--profiles=model_runner=validation")]);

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
   if Short then
      Project_Tools.Release_Checks.Run
        ("suite, repository checks, short conformance and fuzzing",
         Root & "/tests",
         Built ("./bin/tests", Root & "/tests/bin/tests"),
         [new String'("check"), new String'("--short")]);
   else
      Project_Tools.Release_Checks.Run
        ("suite, repository checks, conformance and fuzzing", Root & "/tests",
         Built ("./bin/tests", Root & "/tests/bin/tests"),
         [1 => new String'("check")]);
   end if;

   --  The long campaign, which is this checklist's own addition. The gate
   --  asks whether the parser still refuses what it should; two thousand
   --  cases are for finding a way to break it that nobody has found yet, and
   --  that is worth a release's time rather than a developer's.
   Project_Tools.Release_Checks.Run
     ("container fuzzing, long campaign", Root & "/tests",
      Built ("./bin/tests", Root & "/tests/bin/tests"),
      GNAT.OS_Lib.Argument_List'[new String'("fuzz"), new String'("--seed"), new String'("1"),
       new String'("--cases"), new String'("2000")]);

   --  The gate reads these now, and the library's as well, which this never
   --  did: forty-nine warnings were waiting under model_runner/obj because
   --  the only thing that looked at build logs looked at the other two trees.
   Project_Tools.Tree_Checks.Require_No_Nonempty_Stderr (Root & "/tools/obj");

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
   Project_Tools.Release_Checks.Run
     ("the checklist refuses what it should", Root,
      Root & "/tools/bin/check_all_selftest", GNAT.OS_Lib.Argument_List'[]);

   Put_Line ("model_runner aggregate release checklist passed");
   Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Success);
exception
   when Program_Error =>
      null;
   when E : others =>
      Put_Line
        (Standard_Error,
         "model_runner aggregate release checklist failed: " & Ada.Exceptions.Exception_Message (E));
      Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
end Check_All;
