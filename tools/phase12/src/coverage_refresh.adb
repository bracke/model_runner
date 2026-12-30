with Ada.Command_Line;
with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with GNAT.Regpat;
with Driver_Support; use Driver_Support;
with Private_Build; use Private_Build;

--  Model Runner only. Keep other registered projects on their pinned collectors.
procedure Coverage_Refresh is
   package Env renames Ada.Environment_Variables;
   Model : constant String := "/tmp/model_runner";
   Tools : constant String := Model & "/tools/automatic_integration";
   Profile : constant String := " -XMODEL_RUNNER_COVERAGE=gcov";
   Objects : Strings.Vector;
   package Sorter is new Strings.Generic_Sorting;
   Seen : Boolean := False;
   procedure Add (Item : D.Directory_Entry_Type) is
      Name : constant String := D.Simple_Name (Item);
   begin
      if Name (Name'First) /= '.' then
         Objects.Append (D.Full_Name (Item));
         Seen := Seen or else D.Exists (D.Full_Name (Item) & "/model_runner-framework-state_snapshots.gcda");
      end if;
   end Add;

   procedure Test (Program : String; Options : Args := []) is
      Ran : Boolean := False;
      procedure Inspect (Line : String) is
      begin
         Require (not GNAT.Regpat.Match ("^(FAIL |ERROR |raised )", Line) and then
                  Ada.Strings.Fixed.Index (Line, "libgcov profiling error") = 0, "test failure");
         Ran := Ran or else GNAT.Regpat.Match ("^Successful Tests: +[1-9]", Line);
      end Inspect;
   begin
      Quiet (Program, Options);
      Lines ("/tmp/last-build.log", Inspect'Access);
      Require (Ran, "no successful tests");
   end Test;
begin
   Prepare;
   Require (Ada.Command_Line.Argument_Count = 4 and Arg (1) = "4", "expected Model Runner project 4");
   Require (Capture ("uname", [U ("-sm")]) = "Linux x86_64", "unsupported host");
   Stage (4);
   D.Set_Directory ("/tmp/improve");
   Env.Set ("GPR_PROJECT_PATH", Env.Value ("GPR_PROJECT_PATH") & ":/tmp/tarlib");
   Env.Set ("QUALITY_MANAGER_COVERAGE", "true");
   Env.Set ("IMPROVE_COVERAGE_ROOT", "/tmp/icov");
   Build (Tools & "/coverage_report.gpr");
   D.Create_Path ("/tmp/linux-inventory/src/platform");
   for Path of Split ("library main platform/posix platform/linux platform/x86_64") loop
      Run ("cp", [U ("-al"), U (Model & "/src/" & Path), U ("/tmp/linux-inventory/src/" & Path)]);
   end loop;
   Build (Model & "/tests/tests.gpr" & Profile & " tests_main.adb conformance_part_probe.adb " &
          "qualification_authority_probe.adb cpu_work_probe.adb no_adapter_probe.adb");
   Build (Model & "/model_runner.gpr" & Profile);
   Build (Model & "/tests/state_snapshots.gpr" & Profile);
   D.Set_Directory (Model & "/tests");
   Test ("./bin/tests", Words ("test --sandbox-coverage"));
   Test ("./bin/tests", Words ("test --only") & U ("command line and generation : a full interactive command"));
   Test ("./obj/state-snapshots/state_snapshot_tests");
   D.Set_Directory ("/tmp/improve");
   D.Search (Model & "/obj", "*", [D.Directory => True, others => False], Add'Access);
   Sorter.Sort (Objects);
   Require (Seen, "state snapshot coverage missing");
   Run ("alr", Words ("-n exec --") & [U (Tools & "/bin/qm_coverage_report"), U (Model), U (Arg (2)), U (Arg (3))] &
        Args'[for I in 1 .. Objects.Last_Index => U (Objects (I))]);
end Coverage_Refresh;
