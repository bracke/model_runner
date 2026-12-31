with Ada.Command_Line;
with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with GNAT.OS_Lib;
with GNAT.Regpat;
with Compare;
with Driver_Support; use Driver_Support;
with Private_Build; use Private_Build;

procedure Coverage_Refresh is
   package Env renames Ada.Environment_Variables;
   Project : Positive;
   Q : constant String := "/tmp/quality_manager";
   T : constant String := Q & "/tools/bin";
   N : constant String := T & "/coverage";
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
   procedure Owner_Report is
      Report : constant String := "gcov-summary.txt";
   begin
      if Project = 1 then
         D.Set_Directory ("/tmp/ada_quality");
         D.Create_Directory ("coverage");
         for Name of Split ("gcov-summary.txt gcov-stability.txt") loop
            Run ("git", [U ("-C"), U (Source & "/../ada_quality"), U ("show"), U ("HEAD:coverage/" & Name)],
                 "coverage/" & Name);
         end loop;
         Quiet ("git", Words ("init -q"));
         Quiet ("git", Words ("add -f ."));
         Quiet ("git", Words ("-c user.name=Fixture -c user.email=fixture@localhost -c commit.gpgSign=false " &
                              "-c core.hooksPath=/dev/null commit -qm") & U ("Isolated coverage baseline"));
         Build ("ada_quality.gpr");
         Build ("tests/ada_quality_tests.gpr");
         Env.Set ("ADA_QUALITY_INTERNAL_COVERAGE_OUTPUT_DIR", "/tmp/owner-output");
         Quiet ("alr", Words ("-n exec -- ./bin/coverage"));
         D.Set_Directory ("/tmp/owner-output");
         Quiet ("cmp", Words ("-s gcov-summary.txt gcov-stability.txt"));
      else
         D.Set_Directory ("/tmp/ada_quality_summary");
         if Status ("alr", Words ("-n exec --") & U (Helper ("coverage_refresh")) & U ("summary"),
                    "/tmp/cache.log", True) /= 0
         then
            D.Rename ("/tmp/aunit", "/tmp/unused-aunit");
            Copy ("/tmp/alire-settings/cache/releases/aunit_26.0.0_b882e96a", "/tmp/aunit");
         end if;
         Build ("tests/ada_quality_summary_tests.gpr aqs_coverage.adb");
         Build ("tests/coverage.gpr");
         D.Set_Directory ("tests");
         Env.Set ("AQS_BINARY", D.Current_Directory & "/cov-bin/ada-quality-summary");
         Env.Set ("AQS_TOOLS", D.Current_Directory & "/cov-bin");
         Quiet ("./cov-bin/ada_quality_summary_tests");
         Quiet ("./cov-bin/snapshot_quiescence_tests");
         D.Set_Directory ("..");
         Quiet ("alr", Words ("-n exec -- ./tests/bin/aqs_coverage --report-only"));
         D.Set_Directory ("coverage");
      end if;
      Run ("grep", [U ("-Fxq"), U ("source_fingerprint=" & Arg (2)), U (Report)]);
      Run ("grep", [U ("-Fxq"), U ("toolchain_fingerprint=" & Arg (3)), U (Report)]);
      Run ("cat", [U (Report)]);
   end Owner_Report;

   procedure Manager is
   begin
      Build (Q & "/quality_manager.gpr");
      Build (Q & "/tools/automatic_assessment.gpr qm_automatic_assessment.adb");
      Quiet (T & "/qm_automatic_assessment", [U ("--self-test")]);
      Run ("test", [U ("-s"), U (Q & "/obj/quality_manager-backlog.gcno")]);
      Build (Q & "/tests/quality_manager_tests.gpr");
      Build (Q & "/tests/storage_snapshots.gpr");
      D.Set_Directory (Q & "/tests");
      Quiet ("./bin/quality_manager_tests");
      Quiet ("./bin/storage_snapshot_tests");
      D.Set_Directory ("/tmp/improve");
      Build ("../model_runner/model_runner.gpr -c -u model_runner-quantization-integers-plain.ads " &
             "model_runner-quantization-integers-wide.ads");
      for Name of Split ("native_candidate_checks native_source_inventories native_recovery_evidence " &
                          "native_workflow_control native_candidate_checks_tests owner_native_fixture") loop
         Build (Q & "/tools/" & Name & ".gpr -cargs:Ada -O0");
      end loop;
      Build (Q & "/tests/native_workflow.gpr -cargs:Ada -O0");
      for Name of Split ("portfolio_sdk owner_candidate_checks_tests candidate_scope_tests backup_schedule") loop
         Build (Q & "/tools/" & Name & ".gpr");
      end loop;
      Build (Q & "/tests/state_snapshot_contracts.gpr");
      D.Create_Path ("/tmp/ada_quality/bin");
      Run ("ln", [U ("-s"), U (Arg (4)), U ("/tmp/ada_quality/bin/ada-quality")]);
      D.Set_Directory (Q);
      Quiet ("./tests/bin/state_snapshot_contract_tests");
      D.Set_Directory ("tests");
      Quiet ("env", Words ("-i PATH=/usr/bin:/bin") & [U (T & "/qm_native_candidate_checks_tests"),
             U (N & "/qm_native_candidate_checks"), U (N & "/qm_native_source_inventories")]);
      Quiet ("./bin/qm_native_workflow_tests", [U (N & "/qm_native_workflow_control"),
             U (Source & "/resources/templates"), U ("/tmp/qm-native-work")]);
      Quiet (T & "/qm_candidate_scope_tests");
      Quiet (T & "/qm_owner_candidate_checks_tests", [U (T & "/qm_owner_native_fixture"),
             U (Source & "/bin/model_runner"), U (N & "/qm_native_source_inventories")]);
      D.Set_Directory ("/tmp/improve");
      Objects.Append (Q & "/obj");
      Objects.Append (Q & "/tests/obj/native_workflow");
      for Name of Split ("portfolio_sdk candidate_owner_sdk") loop
         Objects.Append (Q & "/tools/obj/" & Name);
      end loop;
      declare
         Paths : Strings.Vector;
         procedure Include_Path (Item : D.Directory_Entry_Type) is
         begin
            Paths.Append (D.Full_Name (Item));
         end Include_Path;
      begin
         D.Search (Q & "/tools/obj", "*-coverage", [D.Directory => True, others => False], Include_Path'Access);
         Sorter.Sort (Paths);
         Require (not Paths.Is_Empty, "missing coverage directories");
         Objects.Append (Paths);
      end;
   end Manager;
begin
   if Arg (1) = "summary" and Ada.Command_Line.Argument_Count = 1 then
      Compare;
      return;
   end if;
   Prepare;
   Require (Ada.Command_Line.Argument_Count = 4 and GNAT.Regpat.Match ("^[1-5]$", Arg (1)), "project 1..5 required");
   Project := Positive'Value (Arg (1));
   Stage (Project);
   if Project <= 2 then
      Owner_Report;
      return;
   end if;
   D.Create_Path (Tools);
   for Name of Split ("coverage_report.gpr qm_coverage_report.adb") loop
      Copy (Source & "/tools/automatic_integration/" & Name, Tools);
   end loop;
   D.Set_Directory ("/tmp/improve");
   if Project = 4 then
      Env.Set ("GPR_PROJECT_PATH", Env.Value ("GPR_PROJECT_PATH") & ":/tmp/tarlib");
   end if;
   Env.Set ("QUALITY_MANAGER_COVERAGE", "true");
   Env.Set ("IMPROVE_COVERAGE_ROOT", "/tmp/icov");
   Build (Tools & "/coverage_report.gpr");
   case Project is
      when 3 =>
         Build ("tests/coverage.gpr");
         Build ("tests/coverage.gpr -c -u");
         D.Set_Directory ("tests");
         Quiet ("/tmp/icov/bin/improve_tests");
         Quiet ("/tmp/icov/bin/snapshot_quiescence_tests");
         D.Set_Directory ("..");
         Quiet ("/tmp/icov/bin/improve", [U ("help")]);
         Objects.Append ("/tmp/icov/obj");
      when 4 =>
         Require (Capture ("uname", [U ("-sm")]) = "Linux x86_64", "unsupported host");
         declare
            function Dup2 (Fd, Target : Integer) return Integer with Import, Convention => C, External_Name => "dup2";
            Input : constant GNAT.OS_Lib.File_Descriptor := GNAT.OS_Lib.Open_Read ("/dev/null", GNAT.OS_Lib.Binary);
         begin
            Require (Dup2 (Integer (Input), 0) = 0, "stdin");
            GNAT.OS_Lib.Close (Input);
         end;
         D.Create_Path ("/tmp/linux-inventory/src/platform");
         for Path of Split ("library main platform/posix platform/linux platform/x86_64") loop
            Run ("cp", [U ("-al"), U (Model & "/src/" & Path), U ("/tmp/linux-inventory/src/" & Path)]);
         end loop;
         Build (Model & "/tests/tests.gpr" & Profile & " tests_main.adb conformance_part_probe.adb " &
                "qualification_authority_probe.adb cpu_work_probe.adb no_adapter_probe.adb test_fixture.adb");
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
      when 5 => Manager;
      when others => raise Program_Error;
   end case;
   Run ("alr", Words ("-n exec --") & [U (Tools & "/bin/qm_coverage_report"),
         U ((case Project is when 3 => "/tmp/improve", when 4 => Model, when others => Q)),
         U (Arg (2)), U (Arg (3))] &
        Args'[for I in 1 .. Objects.Last_Index => U (Objects (I))]);
end Coverage_Refresh;
