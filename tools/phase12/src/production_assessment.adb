with Receipt_Protocol;
with Ada.Command_Line;
with Ada.Environment_Variables;
with Binary_Files; use Binary_Files;
with Driver_Support; use Driver_Support;
with Private_Build; use Private_Build;

procedure Production_Assessment is
   package Env renames Ada.Environment_Variables;
   Target : constant String := Arg (1);
   Scripts : constant String := Source & "/tools/automatic_integration";
   Bin : constant String := D.Containing_Directory (D.Full_Name (Ada.Command_Line.Command_Name));
   Model : constant String := "/tmp/model_runner";
   QM : constant String := "/tmp/quality_manager";
   Integration : constant String := Model & "/tools/automatic_integration";
   Mains : constant String := " quality_manager_tests.adb qm_adapter_fixture.adb";
   Fast : constant String := " -cargs:Ada -O0 -g0";

   procedure Patch (Name, Dir : String) is
   begin
      Run ("patch", Words ("--quiet --batch --forward --fuzz=0 -p0 -d " & Dir & " -i") &
           U (Scripts & "/" & Name & ".patch"));
   end Patch;

   procedure Supervised is
      Relative : constant String := "/src/library/model_runner-framework-execution.adb";
      Tree : constant String := Receipt_Protocol.Tree;
   begin
      Run (Bin & "/test_supervised_peer", []);
      Run (Bin & "/build_supervised_check", []);
      D.Create_Path (Model & "/src/library");
      D.Copy_File (Source & Relative, Model & Relative);
      Run (Bin & "/stage_supervised_peer", []);
      D.Set_Directory (Tree);
      Run ("env", Words ("-i PATH=/usr/bin:/bin /tmp/check_supervised"), "/tmp/receipt", True);
      Require (Str (Load ("/tmp/receipt")) = Receipt_Protocol.Confirmation, "unexpected checker reply");
      Run ("cat", [U ("/tmp/receipt")]);
   end Supervised;

   procedure Adapter_Check is
      Tree : constant String := Source & "/tools/phase12/fixtures/repair_probe/.model_runner/workspaces/WS-01/tree";
      Dir : constant String := Temp;
      Old : constant String := Env.Value ("PATH");
   begin
      Copy (Bin & "/../adapter/bin/repair_build", Dir & "/alr");
      D.Set_Directory (Tree);
      Env.Set ("PATH", Dir & ":" & Old);
      Quiet ("alr", Words ("-n build"));
      Env.Set ("PATH", Old);
      declare
         Exe : constant String := Capture ("find", Words ("/tmp -path */repair_probe/bin/main -type f -executable"));
      begin
         Require (Exe /= "", "adapter did not build the private candidate");
         Run (Exe, []);
      end;
   end Adapter_Check;

   procedure Probe is
   begin
      Save ("alire.toml", "name = ""probe""" & ASCII.LF & "version = ""0.1.0""" & ASCII.LF &
            "description = ""Private assessment""" & ASCII.LF & "[[depends-on]]" & ASCII.LF &
            "gnat_native = ""=15.2.1""" & ASCII.LF);
   end Probe;

   procedure Scoped is
      Paths : Text;
   begin
      for Name of Split ("config jsonlib database hostkit cryptolib representation quality_manager") loop
         D.Create_Directory (Name);
         for File of Split ("src config " & Name & ".gpr") loop
            Copy (Source & "/../" & Name & "/" & File, Name);
         end loop;
         US.Append (Paths, ":/tmp/" & Name);
      end loop;
      for Dir of Split ("src-linux src-arch-x86_64") loop
         Copy (Source & "/../cryptolib/" & Dir, "cryptolib");
      end loop;
      Copy ("/tmp/alire-settings/cache/releases/aunit_26.0.0_b882e96a", "aunit");
      Env.Set ("GPR_PROJECT_PATH", "/tmp/aunit/lib/gnat" & Str (Paths));
      D.Set_Directory (QM);
      D.Create_Path ("tools/src");
      D.Create_Path ("tests/fixtures");
      for Path of Split ("tools/assessment_request.gpr tools/reconciliation tools/src/qm_assessment_request.adb " &
                         "tests/quality_manager_tests.gpr tests/src tests/fixtures/phase12-production-config.json") loop
         Copy (Source & "/../quality_manager/" & Path, D.Containing_Directory (Path));
      end loop;
      Patch ("scoped_assessment", QM);
      Patch ("scoped_assessment_test", QM);
      Probe;
      Build ("tools/assessment_request.gpr" & Fast);
      Build ("quality_manager.gpr" & Fast);
      Build ("tests/quality_manager_tests.gpr" & Mains & Fast);
      D.Set_Directory ("tests");
      Expect ("./bin/quality_manager_tests", [U ("deployment inspection")], "^Successful Tests: +1$");
   end Scoped;

   procedure Summary is
      Cached : constant Boolean := Target = "summary-cache";
      Members : constant String := "/tmp/aunit/lib/aunit-obj/native-full";
      procedure Hashes (Folder, Pattern, File : String; Both : Boolean := False) is
         Items : Strings.Vector := Names (Folder, Pattern);
      begin
         if Both then
            Items.Append (Names (Folder, "*.ali"));
         end if;
         Require (not Items.Is_Empty, "no members");
         Run ("sha256sum", [for I in 1 .. Items.Last_Index => U (Items (I))], File);
      end Hashes;
   begin
      D.Set_Directory ("/tmp/ada_quality_summary");
      if Cached then
         Run ("alr", Words ("-n exec --") & U (Helper ("compare")) & U ("summary"));
         Save ("/tmp/restored", "");
      end if;
      Build ("tests/ada_quality_summary_tests.gpr aqs_coverage.adb");
      Build ("tests/coverage.gpr");
      D.Set_Directory ("tests");
      Env.Set ("AQS_BINARY", D.Full_Name ("cov-bin/ada-quality-summary"));
      Env.Set ("AQS_TOOLS", D.Full_Name ("cov-bin"));
      Quiet ("./cov-bin/ada_quality_summary_tests");
      Quiet ("./cov-bin/snapshot_quiescence_tests");
      D.Set_Directory ("..");
      if Cached then
         Require (Capture ("find", Words ("/tmp/aunit/lib/aunit-obj -name *.o -newer /tmp/restored")) = "",
                  "cache misses");
         Run ("sha256sum", Words ("tests/cov-bin/ada_quality_summary_tests tests/cov-bin/snapshot_quiescence_tests"),
              "/tmp/warm");
         Hashes (Members, "*.o", "/tmp/members", True);
         Hashes ("tests/cov-obj", "*.o", "/tmp/consumers");
         Run ("rm", Words ("-r /tmp/aunit/lib/aunit-obj /tmp/aunit/lib/aunit"));
         Build ("/tmp/aunit/lib/gnat/aunit.gpr");
         Run ("sha256sum", Words ("-c --quiet /tmp/members"));
         D.Delete_File ("tests/cov-bin/ada_quality_summary_tests");
         D.Delete_File ("tests/cov-bin/snapshot_quiescence_tests");
         Build ("tests/coverage.gpr -l");
         Run ("sha256sum", Words ("-c --quiet /tmp/consumers"));
         Run ("sha256sum", Words ("-c /tmp/warm"));
      end if;
   end Summary;

   procedure Audit is
      Tool : constant String := Bin & "/preserve_enrollment";
   begin
      if Target /= "correction" then
         D.Create_Path (Integration);
         for Pattern of Split ("*.adb *.ads *.gpr") loop
            for Path of Names (Scripts, Pattern) loop
               Copy (Path, Integration);
            end loop;
         end loop;
      end if;
      if Target = "native" then
         Build (Model & "/model_runner.gpr -c -u model_runner-quantization-integers-plain.ads " &
                "model_runner-quantization-integers-wide.ads");
         Build (QM & "/tools/owner_native_fixture.gpr" & Fast);
         Build (Integration & "/native_correction.gpr qm_native_correct.adb" & Fast);
         Run (Bin & "/native_correction", []);
         Run (Bin & "/native_correction", [U ("COMPILATION")]);
         return;
      end if;
      Run (Tool, [U ("--corrections")]);
      if Target = "enrolled" then
         Run (Tool, []);
      elsif Target = "correction" then
         Patch ("pending_correction_test", QM & "/tests/src");
      end if;
      Env.Set ("GPR_PROJECT_PATH", Env.Value ("GPR_PROJECT_PATH") &
               ":/tmp/model_runner/framework:/tmp/ada_quality:/tmp/improve");
      if Target /= "correction" then
         Build (Integration & "/automatic_integration.gpr -c -u qm_automatic_integration.adb");
         Build (Integration & "/audit_owners.gpr -c -u qm_audit_qualify.adb");
      end if;
      Build (QM & "/tests/quality_manager_tests.gpr" & Mains);
      D.Set_Directory (QM & "/tests");
      if Target = "correction" then
         Expect ("./bin/quality_manager_tests", [U ("atomic candidate progress")], "^OK atomic candidate progress$");
         Require (Status ("grep", [U ("-E"), U ("^(FAIL |ERROR |raised )"), U ("/tmp/check.log")]) = 1,
                  "atomic candidate progress failed");
         return;
      end if;
      Expect ("./bin/quality_manager_tests", [U ("deployment inspection")], "^OK deployment inspection$");
      D.Set_Directory ("/tmp/improve");
      Build (Integration & "/automatic_integration.gpr");
      Build (Integration & "/audit_owners.gpr qm_audit_qualify.adb qm_repair_tests.adb qm_repair_plan.adb");
      D.Set_Directory (Integration);
      Run ("./bin/qm_automatic_integration", [U ("--self-test")]);
      Run ("./bin/qm_repair_tests", []);
      Run ("sha256sum", Words ("bin/qm_automatic_integration bin/qm_audit_qualify bin/qm_repair_plan"));
   end Audit;

   procedure Runner is
      Checker : constant String := "tools/bin/check_all";
      Tool : constant String := "./bin/tests";
      Fuzz : constant Args := Words ("fuzz --seed 1 --cases 200");
      Device : constant Args := [U ("--require-device")];
      procedure Reject (Params : String) is
      begin
         Require (Status (Tool, Words (Params), "/tmp/refusal", True) > 0, "accepted " & Params);
      end Reject;
   begin
      Build (Model & "/model_runner.gpr -c -u model_runner-quantization-integers-plain.ads " &
             "model_runner-quantization-integers-wide.ads");
      Build (Model & "/tests/tests.gpr tests_main.adb conformance_part_probe.adb" & Fast);
      if Target = "feedback" then
         D.Set_Directory (Model & "/tests");
         Run (Bin & "/repair_feedback", []);
         return;
      end if;
      Build (Model & "/tools/model_runner_check_all.gpr" & Fast);
      D.Set_Directory (Model);
      Run ("tools/bin/check_all_selftest", []);
      Expect (Checker, Words ("--assessment --plan"), "^gate-plan-v1 acceptance .* check ");
      Expect (Checker, Words ("--plan"), "^gate-plan-v1 release .* check ");
      Expect (Checker, Words ("--assessment --after-aunit --plan"), "^gate-plan-v1 acceptance .* check-after-aunit ");
      Expect (Checker, Words ("--after-aunit --plan"), "^gate-plan-v1 supplement .* check-after-aunit ");
      Expect (Checker, Words ("--short --plan"), "^gate-plan-v1 feedback .*check-short ");
      Expect (Checker, [U ("--only"), U ("the checklist refuses")], "^gate-receipt-v1 feedback selftest [a-f0-9]{64}$");
      D.Set_Directory ("tests");
      Run (Tool, Words ("conformance-inventory"), "/tmp/ids");
      Run ("sort", Words ("-u /tmp/ids"), "/tmp/sorted");
      for File of Split ("/tmp/ids /tmp/sorted") loop
         Require (US.Count (Load (File), String'(1 => ASCII.LF)) = 896, "wrong case count");
      end loop;
      Run (Tool, Words ("conformance-case LLAMA/F32"));
      Run (Tool, Words ("conformance-case QWEN2/Q4_0"));
      if Target = "runner" then
         Expect (Tool, Fuzz & U ("--text-only"), "^text fuzz seed");
         Require (Status ("grep", [U ("^fuzz seed"), U ("/tmp/check.log")]) = 1, "wrong campaign");
         Expect (Tool, Words ("conformance-case MAMBA/F32 --arith int8"), "^host case MAMBA/F32 int8 sequences ");
         Reject ("conformance-case MAMBA/F32 --arith unknown");
         Expect (Tool, Fuzz & U ("--container-only"), "^fuzz seed");
         Require (Status ("grep", [U ("^text fuzz seed"), U ("/tmp/check.log")]) = 1, "wrong campaign");
         Reject ("fuzz --text-only --require-device");
         Reject ("fuzz --text-only --container-only");
         for Name of Args'[U ("command line and generation : Tab at the prompt completes a command, " &
                              "its action and its arguments"),
                           U ("command line and generation : the harness's screen takes keys and text whole"),
                           U ("command line and generation : the shared selector moves, filters, explains " &
                              "and fits its window"),
                           U ("speech : what is heard goes in at the cursor, spaced, one line, never as a command"),
                           U ("gguf container : a mutation campaign produces only controlled outcomes")]
         loop
            Run (Tool, Words ("test --only") & Name);
         end loop;
      end if;
      Reject ("conformance-case UNKNOWN/F32");
      Expect (Tool, Words ("test --only") & U ("memory accounting and clocks : conformance process failure"),
              "^OK memory accounting and clocks : conformance process failure");
      Run (Tool, Words ("conformance --part 1/32 --short"), "/tmp/conformance");
      Run ("grep", [U ("-Fx"), U ("host-v1 LLAMA/F32"), U ("/tmp/conformance")]);
      D.Rename ("../LICENSE", "../LICENSE.disabled");
      Expect (Tool, Words ("check"), "LICENSE is missing", True);
      Run ("grep", [U ("-F"), U ("check: failed at repository"), U ("/tmp/check.log")]);
      Require (Status ("grep", [U ("-E"), U ("conformance-part:|suite: passed|fuzz: cases"), U ("/tmp/check.log")])
               = 1, "unexpected continuation");
      D.Rename ("../LICENSE.disabled", "../LICENSE");
      Expect (Tool, Words ("check --require-device --repository"), "incompatible device and repository options", True);
      if Target = "device" then
         Expect (Tool, Words ("conformance --short") & Device, "^conformance: sequences [0-9]+, on a device [1-9]");
         Quiet (Tool, Words ("fuzz --seed 1 --cases 2000") & Device);
      else
         Quiet (Tool, Words ("fuzz --seed 1 --cases 2000"));
      end if;
   end Runner;
begin
   Prepare;
   Require (Ada.Command_Line.Argument_Count = 1, "expected one assessment target");
   if Target = "supervised" then
      Supervised;
   elsif Target = "scoped" then
      Scoped;
   elsif Target in "cache" | "cache-miss" then
      D.Create_Directory ("probe");
      D.Set_Directory ("probe");
      Probe;
      Run ("alr", Words ("-n exec --") & U (Helper ("compare")) & U (Target));
   elsif Target = "observer" then
      D.Set_Directory (Bin & "/..");
      Run (Bin & "/check_candidates", []);
      Run (Bin & "/test_execution_memory", []);
      Run (Bin & "/test_supervised_peer", []);
      Run (Bin & "/../adapter/bin/check_repair", []);
      Adapter_Check;
      D.Set_Directory (Temp);
      Run (Bin & "/confinement_tests", [U ("--check-import")]);
   elsif Target in "summary-cache" | "summary-clean" then
      Stage (2);
      Summary;
   elsif Target = "analysis" then
      Stage (1);
      D.Set_Directory ("/tmp/ada_quality");
      Build ("tests/ada_quality_tests.gpr ada_quality_tests.adb" & Fast);
      D.Set_Directory ("tests");
      for Mode of Split ("local-v1 full-v1") loop
         Env.Set ("ADA_QUALITY_ANALYSIS_MODE", Mode);
         Expect ("./bin/ada_quality_tests", [U ("SOURCE_ANALYSIS_TEST")], "^OK SOURCE_ANALYSIS_TEST$");
      end loop;
   else
      Require (Target in "runner" | "feedback" | "device" | "audit" | "enrolled" | "correction" | "native",
               "invalid target");
      if Target = "device" then
         declare
            Node : constant Text := U (Env.Value ("PHASE12_RENDER_DEVICE", ""));
         begin
            Run ("test", [U ("-c"), Node]);
            Run ("test", [U ("-w"), Node]);
         end;
      end if;
      Stage (if Target in "runner" | "feedback" | "device" then 4 else 5);
      D.Set_Directory ("/tmp/improve");
      Env.Set ("GPR_PROJECT_PATH", Env.Value ("GPR_PROJECT_PATH") & ":/tmp/tarlib");
      if Target in "audit" | "enrolled" | "correction" | "native" then
         Audit;
      else
         Runner;
      end if;
   end if;
end Production_Assessment;
