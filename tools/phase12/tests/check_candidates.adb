with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with Ada.Text_IO; use Ada.Text_IO;
with Binary_Files; use Binary_Files;
with Driver_Support; use Driver_Support;

procedure Check_Candidates is
   use type US.Unbounded_String;
   LF : constant Character := ASCII.LF;
   Q : constant String := "quality-manager-";
   Auto : constant String := "units/" & Q & "automatic.service";
   Command : constant String := "/usr/bin/flock -w 1800 -o %t/quality-manager-coordinator.lock driver ";
   Recovery : constant String := "ExecStopPost=driver --recover profile pin" & LF;
   Stages : constant Strings.Vector := Split
     ("prepare automatic improve-coverage-candidate improve-coverage-verify audit-release " &
      "low-risk-ada_quality low-risk-ada_quality_summary low-risk-improve low-risk-model_runner " &
      "low-risk-quality_manager audit-plan audit-publish audit-execute audit-measure audit-qualify " &
      "integration repair-publish repair-execute repair-check");
   Units : Text;
   Earlier : Text;
   Root : constant String := D.Current_Directory;
   Temp : constant String := Driver_Support.Temp;
   function Unit (Name : String) return String is
     ((if Ada.Strings.Fixed.Index (Name, "improve-") = 1 then "" else Q) & Name & ".service");
   function Contains (Data, Pattern : String) return Boolean is (Ada.Strings.Fixed.Index (Data, Pattern) > 0);
   function Render (Name : String) return Integer is
     (Status (Root & "/bin/serial_schedule", [U ("units"), U (Temp & "/" & Name)], "run.log", True));

   procedure Schedule is
   begin
      D.Create_Directory ("units");
      for Stage of Stages loop
         Save ("units/" & Unit (Stage), "");
      end loop;
      Save ("units/improve-coverage-candidate.service", "[Unit]" & LF & "Before=" & Unit ("automatic") & LF);
      Save ("units/" & Q & "retry@.timer", "[Timer]" & LF & "Unit=%i.service" & LF & "OnActiveSec=90s" & LF);
      Save (Auto, "[Unit]" & LF & "OnSuccess=other.service" & LF & "[Service]" & LF &
            "ExecStart=" & Command & "--parallel profile pin" & LF & "ExecStartPost=driver --drain profile pin" &
            LF & Recovery);
      Require (Render ("candidate") = 0, "could not render schedule");
      Run ("cp", Words ("-r candidate/. units/"));
      Require (Render ("again") = 0, "could not render twice");
      Run ("diff", Words ("-r candidate again"));
      Require (Str (Load (Auto)) = "[Unit]" & LF & "[Service]" & LF &
               "ExecStart=" & Command & "--dispatch profile pin" & LF & Recovery, "wrong assessment");
      Require (Contains (Str (Load ("units/" & Q & "prepare.service.d/98-settlement.conf")),
               "ExecStartPre=" & Command & "--settle profile pin" & LF), "missing settlement");
      Require (Contains (Str (Load ("units/" & Q & "prepare.service.d/80-workspace.conf")),
               "flock --shared --timeout 1800 %h/Projekte/Ada/model_runner/tools/phase12"), "missing lock");
      Require (Contains (Str (Load ("units/" & Q & "retry@.timer")), "Unit=quality-manager-cycle.service" & LF),
               "retry changed");
      Require (Contains (Str (Load ("units/improve-coverage-candidate.service")), "After=" & Unit ("automatic") & LF),
               "old edge retained");
      for Stage of Stages loop
         declare
            Data : constant String := Str (Load ("units/" & Unit (Stage) & ".d/99-serial.conf"));
         begin
            if Stage /= "prepare" then
               Require (Contains (Data, "After=" & Str (Earlier) & LF), "wrong order");
               US.Append (Earlier, ' ');
            end if;
            for Item of Split ("intent.json request.json grant") loop
               Require (Contains (Data, "ConditionPathExists=!%h/.local/share/quality-manager/state/supervision/" &
                        Item & LF) = (Stage /= "automatic"), "wrong guard");
            end loop;
            US.Append (Earlier, Unit (Stage));
         end;
      end loop;
      Units := Load ("units/" & Q & "pass.service");
      Require (US.Index (Units, "After=" & Str (Earlier) & LF) > 0 and
               US.Index (Units, "Wants=" & Str (Earlier) & LF) > 0, "wrong batch");
      declare
         Home : constant String := Temp & "/home";
         Live : constant String := Home & "/.config/systemd/user";
         Exec : constant Args := [U ("HOME=" & Home), U (Root & "/bin/serial_schedule"), U (Live)];
      begin
         D.Create_Path (Live);
         Run ("cp", [U ("-r"), U ("units/."), U (Live)]);
         for Stage of Stages loop
            if Ada.Strings.Fixed.Index (Stage, "low-risk-") = 1 then
               Save (Live & "/" & Unit (Stage), "ExecStart=" & Command & "--execute-approved profile" & LF);
            end if;
         end loop;
         Run ("env", Exec);
         Run ("env", Exec);
         declare
            Data : constant String := Str (Load (Live & "/" & Unit ("low-risk-model_runner")));
         begin
            Require (Ada.Strings.Fixed.Count (Data, "repair-tools-") = 1, "adapter setup not idempotent");
         end;
         Run ("ln", [U ("-sf"), U ("/dev/null"), U (Live & "/" & Q & "cycle.timer")]);
         Require (Status ("env", Exec, "rejection", True) /= 0, "linked timer accepted");
      end;
      Save (Auto, "ExecStart=other" & LF);
      Require (Render ("invalid") > 0 and then not D.Exists ("invalid"), "partial output");
      Put_Line ("Serial schedule checks passed");
   end Schedule;

   procedure Checkout is
      Source : constant String := Temp & "/source";
      Project : constant String := Temp & "/staged";
      Name : constant String := "tests/src/text_fuzzing.adb";
      procedure Git (Command : String) is
      begin
         Run ("git", [U ("-C"), U (Source)] & Words ("-c core.hooksPath=/dev/null -c user.name=Fixture " &
              "-c user.email=test@example.invalid -c commit.gpgSign=false " & Command));
      end Git;
      procedure Check (Scoped : Boolean) is
         Plan : constant String := Capture ("env", [U ("PHASE12_SOURCE=" & Source), U (Root & "/bin/repair_feedback"),
                                                   U ("--checkout-plan"), U (Project)]);
      begin
         Require (Contains (Plan, "--text-only") = Scoped and Contains (Plan, "feedback check") /= Scoped,
                  "checkout selection");
      end Check;
   begin
      D.Create_Path (Source & "/tests/src");
      D.Create_Path (Project & "/tests/src");
      Save (Source & "/" & Name, "before");
      Save (Project & "/" & Name, "before");
      Git ("init -q");
      Git ("add " & Name);
      Git ("commit -qm fixture");
      Save (Source & "/" & Name, "after");
      Check (False);
      Save (Project & "/" & Name, "after");
      Check (True);
      Git ("add " & Name);
      Check (True);
      Save (Source & "/unknown.adb", "");
      Check (False);
   end Checkout;

   procedure Feedback is
      Mamba : constant String := "src/library/model_runner-llama-mamba_batch.adb" & LF;
      RWKV : constant String := "src/library/model_runner-llama-rwkv6_batch.adb" & LF;
      All_Text : constant String := "tests/src/text_fuzzing.adb" & LF;
      Container : constant String := "tests/src/fuzzing.adb" & LF;
      Valid, Backward : Text;
      function Plan (Changes : String; Inventory : Text) return String is
      begin
         Save ("changes", Changes);
         Save ("inventory", Inventory);
         return Capture (Root & "/bin/repair_feedback", Words ("--plan changes inventory"));
      end Plan;
      Full : constant String := Plan ("", U (""));
   begin
      for I in 1 .. 32 loop
         for J in 0 .. 27 loop
            declare
               Name : constant String := (case I is
                                            when 1 => "MAMBA", when 2 => "MAMBA2",
                                            when 3 => "JAMBA", when 4 => "RWKV6",
                                            when others => "A" & Img (I));
               Line : constant String := Name & "/F" & Img (J) & LF;
            begin
               US.Append (Valid, Line);
               US.Insert (Backward, 1, Line);
            end;
         end loop;
      end loop;
      declare
         Result : constant String := Plan (Mamba & RWKV, Valid);
      begin
         Require (Result = Plan (RWKV & Mamba, Backward), "order changed selection");
         Require (Ada.Strings.Fixed.Count (Result, "conformance-case ") = 168 and
                  Contains (Result, "RWKV6/F27 --arith int8") and Contains (Result, "JAMBA/F27") and
                  not Contains (Result, "MAMBA2/F27") and Ada.Strings.Fixed.Count (Result, "feedback fuzz ") = 1,
                  "host selection");
      end;
      Require (Plan (Mamba, Valid & "MAMBA/F0" & LF) = Full, "duplicate inventory");
      Require (Plan (Mamba, U ("bad")) = Full, "invalid inventory");
      Require (Plan (All_Text & "unknown" & LF, Valid) = Full, "unrecognized change");
      Require (Ends (Plan (All_Text, Valid), "--text-only"), "text only");
      Require (Ends (Plan (Container, Valid), "--container-only"), "container only");
      Require (Ends (Plan (Container & All_Text, Valid), "--cases 2000"), "both campaigns");
      Put_Line ("Feedback checks passed");
   end Feedback;
   procedure Status_Report is
      package Env renames Ada.Environment_Variables;
      Old : constant String := Env.Value ("PATH");
   begin
      D.Create_Directory ("mock");
      for Tool of Split ("systemctl journalctl") loop
         D.Copy_File (Root & "/bin/service_fixture", "mock/" & Tool);
         Run ("chmod", Words ("700 mock/" & Tool));
      end loop;
      Env.Set ("PATH", Temp & "/mock:" & Old);
      Require (Locate ("systemctl") = Temp & "/mock/systemctl" and then
               Locate ("journalctl") = Temp & "/mock/journalctl", "service fixtures missing");
      declare
         Report : constant String := Capture (Root & "/bin/phase12_status", [U (Temp)]);
      begin
         Require (Contains (Report, "running quality-manager-automatic.service") and then
                  Contains (Report, "waiting in sequence 1") and then
                  Contains (Report, "unit: first" & LF & "unit: second"), "job report");
      end;
      Env.Set ("PATH", Old);
      Put_Line ("Status fixture passed");
   end Status_Report;

begin
   Require (Ada.Environment_Variables.Value ("PHASE12_SOURCE", "") /= "", "run under phase12-run");
   D.Set_Directory (Temp);
   Schedule;
   Feedback;
   Checkout;
   Status_Report;
   D.Set_Directory (Root);
   D.Delete_Tree (Temp);
end Check_Candidates;
