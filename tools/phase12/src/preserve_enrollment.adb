with Ada.Command_Line;
with Ada.Environment_Variables;
with GNAT.SHA256;
with Binary_Files; use Binary_Files;
with Driver_Support; use Driver_Support;

procedure Preserve_Enrollment is
   use type US.Unbounded_String;
   subtype Digest is String (1 .. 64);
   Audit : constant Digest := "7dbb7fef8eef9d1d6d53269a51d9be54b7b51d03eedbcc0a65c6d88de994f52a";
   Repair : constant Digest := "d47846926b38e6900bc119c36aa8565fbfbb6cca83d56035dc2a064524b047c9";
   Publisher : constant Digest := "96701b2b0e4996873b812bf8cf00a727229716dc8c4bf14b0639861478d1da31";
   Executor : constant Digest := "760264254c7765a8af8921814ab38b013fb013019c313385f2b41631c811782f";
   Health : constant Digest := "3f31a8e8a7e6029d317fd27b1b7f6e6436ce14a18957ae51a77bb3078047e360";
   Default_Audit : constant Digest := "2e937727557bf2dbe48807a1df0d79cb4e405273c39e2816fff523457ae453e4";
   Default_Config : constant Digest := "4bc86df4695734acba1df046b5f23ffb66b73760c96508a4b3fdfc593802b53b";
   Default_Publisher : constant Digest := "efa9ca6b2dbf984b47a819bf134253af91e50e0444f49ffad4505f54a7cc7428";
   Default_Health : constant Digest := "1ac1ea555a2054c7db609a9a24a9e3e35a995c77292099543ee8342ab9e94107";
   Deployment : constant Digest := "1bb4853d3c2f338e1a913acea4519719507861abeaad4634042a5ab881b8dbcc";
   Corrections_Spec : constant Digest := "a34fb007194bed45f4ccb7186bfd2c2e71e97bb000efa82e03c14db463038f01";
   Corrections_Body : constant Digest := "473a4e5c1b190f8a2d9dc03276514f8ea5022f78a2ae14a587c8fc87dbc150b1";
   Advance : constant Digest := "c310ae63a303d59fe49f7660a1394bb43d7fc352ed6a00ab6b4339fad49ed26e";
   Default_Evidence : constant Digest := "1be8bca44fa393547f0ff440c0c54feefbcfe6318b43fce92588d76507754dc2";
   Qualifier : constant Digest := "e7a603dc7f7613c0a06a00cb0f4306711b547091ed4ffb731fc2c418f5a561ce";
   Campaigns : constant Digest := "bbdd007b682114de955768b2a33efd7576ae4dbf98934d356dfb606737805908";
   Audit_Plan : constant Digest := "a9e48eba7259fe7676b600e55d850443c02d6c8d56f3427a012e94094ab792fb";
   Repair_Plan : constant Digest := Campaigns;
   Integration : constant Digest := "e83122790f3ad909ebaf43eddb7c416e3f87e7a1482c26e722b63f9b54dd8ebf";
   Original : constant Digest := "9c0f7ee8f123d65a004ea9f3a61104b73f73ecd0316948c5becdfe3faec3ee34";
   Publish_Worker : constant Digest := "64c25687342479e8c6f040fa28f61d0beffa783d17b2389dd54578f419c645b3";
   Companion : constant Digest := "6fd9df2ebe5ceca45dbd77bc0589a780d68edd086c4c549831371e0092c56878";
   Original_Qualifier : constant Digest := "bec0763999f547c0a2865f8febb6653769c2ac3c5fa2809bd3370905c8652ac8";
   Original_Repair : constant Digest := "769b2cf36ed56de1f8cadb1561e4d5cb7da1d6ee8e6193a11c34bd3d486c2251";
   LF : constant Character := ASCII.LF;
   Source : constant String := Ada.Environment_Variables.Value ("PHASE12_SOURCE", "");
   Home : constant String := Ada.Environment_Variables.Value ("HOME");
   Units : constant String := Home & "/.config/systemd/user/quality-manager-";
   Config : constant String := Home & "/.config/quality-manager/";
   Relative : constant String := "/tools/automatic_integration/";
   Stage : constant String := "/tmp/model_runner" & Relative;
   QM : constant String := "/tmp/quality_manager/src/";
   Main : constant String := "qm_automatic_integration.adb";
   Execute : constant String := "audit-execute.service.d/20-enrolled.conf";
   Publish : constant String := "audit-publish.service.d/20-enrolled.conf";
   Mode : constant String := Arg (1);
   type Profile is record
      Settings, Evidence : Digest;
   end record;
   A, R : Profile;

   procedure Regular (Path : String) is
   begin
      Require (Capture ("realpath", [U ("-e"), U (Path)]) = Path, "unexpected link " & Path);
   end Regular;

   function Hash (Path : String) return Digest is
   begin
      Regular (Path);
      return Capture ("sha256sum", [U (Path)]) (1 .. 64);
   end Hash;

   function Read_Profile (Id : Digest) return Profile is
      Base : constant String := Config & "repair-" & Id (1 .. 12) & "/";
      Settings : constant Digest := Hash (Base & "production.json");
      Evidence : constant Digest := Hash (Base & "evidence.json");
   begin
      Require (GNAT.SHA256.Digest (Settings & Hash (Base & "request.json") & Evidence & Hash (Base & "policy.json"))
               = Id, "installation inputs changed");
      return (Settings, Evidence);
   end Read_Profile;

   procedure Replace (Data : in out Text; Old, New_Value : String) is
      Pos : constant Natural := US.Index (Data, Old);
   begin
      Require (US.Count (Data, Old) = 1, "unexpected template");
      US.Replace_Slice (Data, Pos, Pos + Old'Length - 1, New_Value);
   end Replace;

   procedure Budget is
      Path : constant String := QM & "quality_manager-deployment.adb";
      Data : Text;
      Name : constant String := "Portfolio_Status_Seconds";
      Marker : constant String := "      procedure Check_Contracts is" & LF;
   begin
      Require (Hash (Path) = Deployment, "review changed deployment source");
      Data := Load (Path);
      while US.Index (Data, Name) > 0 loop
         declare
            Pos : constant Positive := US.Index (Data, Name);
         begin
            US.Replace_Slice (Data, Pos, Pos + Name'Length - 1, "Status_Seconds");
         end;
      end loop;
      Replace (Data, "   Status_Seconds : constant Positive := 360;" & LF, "");
      Replace (Data, Marker, Marker &
               "         --  Leave one minute of the executor's ten-minute grant for fresh health checks." & LF &
               "         Status_Seconds : constant Positive :=" & LF &
               "           (if Status_Project = 0 then 360 else " &
               "Positive'Min (540, Settings.Maximum_Task_Seconds));" & LF);
      Require (US.Count (Data, "Status_Seconds") = 3, "unexpected status call sites");
      Save (Path, Data);
   end Budget;

   function Template (Name : String) return Text is
      Path : constant String := Stage & Name;
   begin
      Regular (Path);
      Require (Hash (Path) = Hash (Source & Relative & Name), "unexpected build input");
      return Load (Path);
   end Template;

   procedure Verify (Worker : String; Id : Digest; Services : String; Pins : Args) is
      Path : constant String := Source & "/bin/runner-1798292600/" & Worker & "-" & Id (1 .. 12);
   begin
      Require (Hash (Path) = Id, "worker identity differs");
      for Unit of Split (Services) loop
         Require (US.Index (Load (Units & Unit), Path) > 0, "wrong worker in " & Unit);
      end loop;
      for Pin of Pins loop
         Run ("grep", [U ("-aFq"), Pin, U (Path)]);
      end loop;
   end Verify;

   procedure Planner (Worker, Services : String; Id : Digest; Inputs : Profile) is
      Name : constant String := (if Worker = "audit_qualify" then "qm_audit_qualify" else Worker) & ".adb";
      Data : Text := Template (Name);
   begin
      Verify (Worker, Id, Services, [U (Inputs.Settings), U (Inputs.Evidence)]);
      Replace (Data, Default_Config, Inputs.Settings);
      Replace (Data, Default_Evidence, Inputs.Evidence);
      Save (Stage & Name, Data);
   end Planner;

   procedure Bind_Executor (Id, Settings : Digest) is
      Data : Text := Template (Main);
   begin
      Replace (Data, Default_Audit, Id);
      Replace (Data, Default_Config, Settings);
      Replace (Data, Default_Publisher, Publisher);
      Save (Stage & Main, Data);
   end Bind_Executor;

   procedure Prepare is
      Inputs : constant Profile := Read_Profile (Executor);
      Path : constant String := Config & "automatic/profile-" & Health (1 .. 12) & ".json";
      Unit : constant Text := Load (Units & Execute);
      Name : constant String := "qm_automatic_integration-execute_audit-observe_live.adb";
      Data : Text := Template (Name);
   begin
      Require (US.Index (Unit, Executor) > 0 and then US.Index (Unit, Path) > 0 and then Hash (Path) = Health,
               "executor inputs differ");
      Replace (Data, Default_Health, Health);
      Bind_Executor (Executor, Inputs.Settings);
      Save (Stage & Name, Data);
      Budget;
   end Prepare;

   procedure Corrections is
      Base : constant String := QM & "quality_manager-storage-";
   begin
      Require (Hash (Base & "corrections.ads") = Corrections_Spec and then
               Hash (Base & "corrections.adb") = Corrections_Body and then
               Hash (Base & "advance_candidate.adb") = Advance, "review changed correction sources");
      Run ("patch", Words ("--quiet --batch --forward --fuzz=0 -p0 -d " & QM & " -i") &
           U (Source & Relative & "pending_correction.patch"));
   end Corrections;

   Qualifiers : constant String := "audit-measure.service audit-qualify.service";
   Low : constant String := "low-risk-ada_quality.service low-risk-ada_quality_summary.service " &
     "low-risk-improve.service low-risk-model_runner.service";
begin
   Require (Source /= "" and then D.Current_Directory = "/tmp/improve" and then
            Capture ("stat", Words ("-f -c %T /tmp")) = "tmpfs" and then
            Status ("mountpoint", Words ("-q /tmp")) = 0 and then
            Status ("test", [U ("!"), U ("-w"), U (Source)]) = 0, "requires disposable Phase 12 build");
   Require (Ada.Command_Line.Argument_Count <= 1 and then Mode in "" | "--qualifier" | "--corrections" | "--receipts" |
            "--executor" | "--campaigns" | "--verified-plans" | "--planners" | "--publisher" | "--integration",
            "unexpected arguments");
   if Mode in "--qualifier" | "--corrections" | "--receipts" | "--verified-plans" then
      Corrections;
      if Mode = "--corrections" then
         return;
      end if;
   elsif Mode = "--executor" then
      Prepare;
      return;
   end if;
   A := Read_Profile (Audit);
   R := Read_Profile (Repair);
   Require (A.Evidence = R.Evidence, "installation evidence differs");
   if Mode = "--verified-plans" then
      Budget;
      Planner ("qm_audit_plan", "audit-plan.service", Audit_Plan, A);
      Planner ("qm_repair_plan", "low-risk-ada_quality_summary.service", Campaigns, R);
      for Name of Split ("qm_repair_plan.adb qm_audit_plan.adb") loop
         declare
            Code : Text := Load (Stage & Name);
            Anchor : constant String := "begin" & LF & "   Require (" &
              (if Name = "qm_repair_plan.adb" then "C.Argument_Count in 3 | 6" else "(C.Argument_Count = 5");
         begin
            Replace (Code, Anchor, "begin" & LF &
                     "   Require (Replan_Only, ""only approved archive replanning is permitted"");" &
                     LF & "   Require (" & Anchor (Anchor'First + 18 .. Anchor'Last));
            Save (Stage & Name, Code);
         end;
      end loop;
   elsif Mode = "--receipts" then
      declare
         Name : constant String := "qm_audit_qualify.adb";
         Data : Text := Template (Name);
      begin
         Verify ("audit_qualify", Qualifier, Qualifiers, [U (A.Settings), U (A.Evidence)]);
         Verify ("qm_audit_qualify", "6091d822d8ec0c0794a086f453df99d2be5b46a66d2a134f3782ddc99441850a",
                 "low-risk-ada_quality_summary-measure.service", [U (R.Settings), U (R.Evidence)]);
         Budget;
         Replace (Data, "function Allowed_Mode return Boolean is (not Receipt_Only);",
                  "function Allowed_Mode return Boolean is (Receipt_Only);");
         Replace (Data, """" & Default_Config & """",
                  LF & "              (if Ordinary then """ & R.Settings & """" &
                  LF & "               else """ & A.Settings & """)");
         Replace (Data, Default_Evidence, A.Evidence);
         Save (Stage & Name, Data);
      end;
   elsif Mode = "--qualifier" then
      Budget;
      Planner ("audit_qualify", Qualifiers, Qualifier, A);
   elsif Mode = "--campaigns" then
      Verify ("qm_repair_plan", Repair_Plan, "low-risk-quality_manager.service", [U (R.Settings), U (R.Evidence)]);
      Planner ("qm_repair_plan", Low, Campaigns, R);
   elsif Mode = "--planners" then
      Budget;
      Planner ("qm_audit_plan", "audit-plan.service", Audit_Plan, A);
      Planner ("qm_repair_plan", "low-risk-quality_manager.service", Repair_Plan, R);
   else
      Require ((Mode = "--publisher" or else US.Index (Load (Units & Execute), Audit) > 0) and then
               US.Index (Load (Units & Publish), Publisher) > 0, "audit arguments differ");
      if Mode = "--publisher" then
         declare
            Name : constant String := "publisher-" & Companion (1 .. 12);
         begin
            Require (Hash (Home & "/.local/lib/quality-manager/automatic/" & Name) = Companion and then
                     US.Index (Load (Units & Publish), Name) > 0 and then US.Index (Template (Main), Companion) > 0,
                     "unrecognized publisher");
            Verify ("qm_automatic_integration", Publish_Worker, Publish, [U (Audit), U (A.Settings), U (Publisher)]);
         end;
      else
         Verify ("audit_integration", (if Mode = "--integration" then Integration else Original),
                 Execute, [U (Audit), U (A.Settings), U (Publisher)]);
      end if;
      Bind_Executor (Audit, A.Settings);
      if Mode = "" then
         Planner ("audit_qualify", Qualifiers, Original_Qualifier, A);
         Planner ("qm_repair_plan", Low & " low-risk-quality_manager.service", Original_Repair, R);
      end if;
   end if;
end Preserve_Enrollment;
