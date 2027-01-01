with Repair_Authority;
with Repair_Memory;
with Audit_Scope; use Audit_Scope;
with Ada.Calendar.Conversions;
with Ada.Command_Line;
with Ada.Exceptions;
with Ada.Streams.Stream_IO;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada.Text_IO;
with GNAT.OS_Lib;
with GNAT.SHA256;
with Interfaces;
with Jsonlib.Documents;
with Jsonlib.Errors;
with Jsonlib.Parsers;
with Model_Runner.Errors;
with Model_Runner.Framework.Configuration_Records;
with Model_Runner.Framework.Records;
with Model_Runner.Framework.Repository;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Tasks;
with Quality_Manager.Candidates;
with Quality_Manager.Config;
with Quality_Manager.Deployment.Installation;
with Quality_Manager.Dispatch;
with Quality_Manager.Integration_Contexts;
with Quality_Manager.Integration_Contracts;
with Quality_Manager.Integrations.Runner;
with Quality_Manager.Integrations.Improve;
with Quality_Manager.Integrations.JSON_CLI;
with Quality_Manager.Integrations.Observations;
with Quality_Manager.Integrations.Processes;
with Quality_Manager.Identities;
with Quality_Manager.Model;
with Quality_Manager.Policies;
with Quality_Manager.Project_Onboarding;
with Quality_Manager.Production;
with Quality_Manager.Protection;
with Quality_Manager.Release_Artifacts;
with Quality_Manager.Release_Policy;
with Quality_Manager.Source_Bindings;
with Quality_Manager.Results; use Quality_Manager.Results;
with Quality_Manager.Storage;
with Quality_Manager.Storage.Decoding;
with Quality_Manager.Storage.Records;
with Quality_Manager.Storage.Schema;

--  One immutable candidate per enrollment. Only the coordinator can supply
--  the independent qualification, integration grant and fenced context.
procedure QM_Automatic_Integration is
   package CLI renames Ada.Command_Line;
   package S renames Quality_Manager.Storage;
   package C renames Quality_Manager.Integration_Contracts;
   package IC renames Quality_Manager.Integration_Contexts;
   package Native renames Quality_Manager.Integrations.Runner;
   package Observations renames Quality_Manager.Integrations.Observations;
   package IO renames Ada.Streams.Stream_IO;
   use type Interfaces.Unsigned_64;
   use type Ada.Streams.Stream_Element_Offset;
   function Arg (N : Positive) return String renames CLI.Argument;
   function Text (U : Unbounded_String) return String renames To_String;
   procedure Log (Line : String) renames Ada.Text_IO.Put_Line;
   Blocked : exception;
   package P renames Quality_Manager.Protection;
   Approved : constant String := "2e937727557bf2dbe48807a1df0d79cb4e405273c39e2816fff523457ae453e4";
   Operator_SHA : constant String := "87bea2221843aeb03a0b1c404b289bc1cc62776dda803f37163ac7793cf8b298";
   function Enrolled_Project return Boolean is
     (Repair_Authority.Native_Id (Arg (4)) = Arg (5) and then
        (Repair_Authority.Project_Number (Arg (4)) = 5 or else
         (Arg (1) in "--publish-approved" | "--execute-approved"
          and then Repair_Authority.Project_Number (Arg (4)) in 1 .. 4)));

   function Plan_Digest (Value : String) return Boolean is
      Prefix : constant String := "plan-content-sha256-v2:";
   begin
      return Value'Length = Prefix'Length + 64
        and then Value (Value'First .. Value'First + Prefix'Length - 1) = Prefix
        and then Quality_Manager.Production.Hex (Value (Value'First + Prefix'Length .. Value'Last));
   end Plan_Digest;

   procedure Check_Single_Task (Data : String; Work : S.Schema.Work_Item) is
      package D renames Jsonlib.Documents;
      use type D.Value_Kind;
      Doc : D.Document;
      Error : Jsonlib.Errors.Error_Info;
      Plan, Tasks, Spec : D.Node;
      procedure Require (OK : Boolean) is
      begin
         if not OK then raise Blocked with "operator authorization requires an audit-only Improve plan"; end if;
      end Require;
      function Field (Node : D.Node; Key : String) return String is (Doc.As_String (Doc.Member (Node, Key)));
      function Number (Key : String) return Natural is (Natural (Doc.As_Integer (Doc.Member (Plan, Key))));
      procedure Count (Key : String; Size : Natural) is
         List : constant D.Node := Doc.Member (Spec, Key);
      begin
         Require (Doc.Kind (List) = D.Array_Value and then Doc.Length (List) = Size);
      end Count;
   begin
      Jsonlib.Parsers.Parse (Data, Doc, Error, (Max_Depth => 64, Max_Length => 16 * 1_024 * 1_024,
                                               Duplicates => Jsonlib.Parsers.Refuse_Duplicates));
      Require (not Jsonlib.Errors.Failed (Error) and then Field (Doc.Root, "command") = "plan"
               and then Doc.As_Integer (Doc.Member (Doc.Root, "schema_version")) = 2);
      Plan := Doc.Member (Doc.Root, "data");
      if Number ("revision") /= Work.Improve_Revision then
         raise Blocked with "audit revision differs, expected" & Work.Improve_Revision'Image
           & " observed" & Number ("revision")'Image;
      end if;
      Require (Field (Plan, "plan_id") = Work.Improve_Plan_Id
               and then Field (Plan, "content_sha256") = Work.Improve_Content_SHA256
               and then Number ("project_id") = Work.Project.Quality_Project_Id
               and then Number ("run_id") = Work.Baseline_Assessment_Run
               and then Doc.As_Boolean (Doc.Member (Plan, "stored"))
               and then not Doc.As_Boolean (Doc.Member (Plan, "dry_run")));
      Tasks := Doc.Member (Plan, "tasks");
      Require (Doc.Kind (Tasks) = D.Array_Value and then Doc.Length (Tasks) = 1);
      Spec := Doc.Element (Tasks, 1);
      Require (Field (Spec, "id") = Work.Improve_Task_Id and then Field (Spec, "category") = "programme-audit-v1"
               and then Field (Spec, "evidence") = Reference and then Field (Spec, "candidate_kind") = "investigation"
               and then Doc.As_Boolean (Doc.Member (Spec, "requires_review")));
      Count ("files", 1);
      Count ("findings", 0);
      Count ("depends_on", 0);
      Require (Doc.As_String (Doc.Element (Doc.Member (Spec, "files"), 1)) = Target_Path);
   end Check_Single_Task;

   function Matches
     (Target : C.Binding; Project, Directory, Task_Id, Candidate, Issuer, Owner : String) return Boolean is
     (Target (C.Project) = Project and then Target (C.Project_Directory) = Directory
      and then Target (C.Task_Id) = Task_Id and then Target (C.Candidate) = Candidate
      and then Target (C.Issuer) = Issuer and then Owner /= "" and then Target (C.Lease_Owner) = Owner);

   --  The registered store namespace and the reviewed documentary task
   --  contract are constant across assessment revisions. Task IDs are not.
   function Audit_Origin (Id : String) return String is
     ("improve:sha256:a0d10de34c2365f03d5773a7c5639825934a20593bbad6acea495fc50a8cb3f1:task:" & Id
      & ":contract:sha256:03df6ad43ea0376dd073c431218882ccd63411876e0acba1953c51533926eea3");

   function Audit_Definition (Definition : Model_Runner.Framework.Records.Item; Id : String) return Boolean is
      use Model_Runner.Framework.Records;
   begin
      return Id /= "" and then Get (Definition, "kind") = "phase12_supervised_audit"
        and then Get (Definition, "origin") = Audit_Origin (Id)
        and then Get (Definition, "field.phase12_id") = "TASK-12E-07"
        and then Get (Definition, "field.evidence") = Reference
        and then Get (Definition, "field.repository") = "[""quality_manager""]"
        and then Get (Definition, "field.permitted_modifications") =
          "Only " & Target_Path & " with the reviewed audit digest.";
   end Audit_Definition;

   function Audit_Grant (Work : S.Schema.Work_Item; Issued, Expires : Interfaces.Unsigned_64) return String is
     ("qm-audit-publication-v1 " & Approved & " " & Text (Work.Work_Id) & " "
      & Text (Work.Improve_Content_SHA256) & " " & GNAT.SHA256.Digest (Text (Work.Effective_Policy_Digest))
      & Issued'Image & Expires'Image & ASCII.LF);

   function Resumable (Work : S.Schema.Work_Item; Grant : S.Schema.Approval;
                       Now : Interfaces.Unsigned_64) return Boolean is
     (Grant.Approver = Operator_SHA and then Grant.Authorized_Action = "publish"
      and then Grant.Created_At <= Now and then Now < Grant.Expires_At
      and then Grant.Expires_At - Grant.Created_At = 600
      and then Grant.Plan_Id = Work.Improve_Plan_Id and then Grant.Plan_Revision = Work.Improve_Revision
      and then Grant.Content_Digest = Work.Improve_Content_SHA256
      and then Grant.Policy_Digest = Work.Effective_Policy_Digest
      and then Grant.Approval_Id = GNAT.SHA256.Digest (Audit_Grant (Work, Grant.Created_At, Grant.Expires_At)));

   function Publication_Start (Grant : S.Schema.Approval; Checked_At : Interfaces.Unsigned_64)
                               return Interfaces.Unsigned_64 is
     (if Length (Grant.Approval_Id) = 0 then Checked_At else Grant.Created_At);

   function Newer_Revision (Selected, Other : S.Schema.Work_Item) return Boolean is
     (Other.Improve_Revision > Selected.Improve_Revision
      and then Other.Improve_Plan_Id = Selected.Improve_Plan_Id
      and then Quality_Manager.Identities.Equal (Other.Project, Selected.Project));

   function Renewable (Work : S.Schema.Work_Item; Original : S.Schema.Dispatch;
                       Prior : S.Schema.Approval; Now : Interfaces.Unsigned_64) return Boolean is
      use type Quality_Manager.Model.Work_State;
   begin
      return Work.State = Quality_Manager.Model.Published and then Work.Finding_Identities = Reference
        and then Original.State = Quality_Manager.Model.Published and then Original.Active
        and then Original.Work_Id = Work.Work_Id and then Original.Logical_Remediation = Work.Global_Remediation
        and then Original.Improve_Task.Plan_Id = Work.Improve_Plan_Id
        and then Original.Improve_Task.Revision = Work.Improve_Revision
        and then Original.Improve_Task.Task_Id = Work.Improve_Task_Id
        and then Length (Original.Native_Task_Id) > 0 and then Original.Authorization_Id = Prior.Approval_Id
        and then Quality_Manager.Identities.Equal (Prior.Project, Work.Project)
        and then Prior.Expires_At < Now and then Resumable (Work, Prior, Prior.Created_At);
   end Renewable;

   function CPU_Deferred (Value : Quality_Manager.Integrations.Processes.Execution_Result) return Boolean is
      use type Observations.Outcome;
   begin
      return Observations.Inspect (Value, False).Kind = Observations.Command_Failed
        and then Value.Exit_Status = 1 and then Value.Error_Output = "defer for CPU utilization" & ASCII.LF;
   end CPU_Deferred;

   function Probe_Seconds (Now, Expires : Interfaces.Unsigned_64; Sampling : Natural) return Natural is
     (if Now >= Expires or else Expires - Now > 600
        or else Expires - Now <= Interfaces.Unsigned_64 (Sampling) + 1
      then 0 else Natural (Expires - Now) - Sampling - 1);

   function Health_Handoff_Due (Now, Oldest, Lifetime, Margin : Interfaces.Unsigned_64)
                                return Boolean is
     (Now < Oldest or else Now - Oldest >= Lifetime or else Lifetime - (Now - Oldest) <= Margin);

   procedure Self_Test is
      Binding : C.Binding;
      function Match return Boolean is (Matches (Binding, "p", "/project", "t", "c", "i", "coordinator:i"));
      procedure Test_Probe is
         use Observations;
         Value : Quality_Manager.Integrations.Processes.Execution_Result;
         procedure Expect (Kind : Outcome; Peak : Interfaces.Unsigned_64 := 0) is
         begin
            if Inspect (Value, True) /= (Kind, Peak) then raise Program_Error with Kind'Image; end if;
         end Expect;
      begin
         if Probe_Seconds (100, 700, 10) /= 589 or else Probe_Seconds (648, 700, 10) /= 41
           or else Probe_Seconds (688, 700, 10) /= 1 or else Probe_Seconds (689, 700, 10) /= 0
           or else Probe_Seconds (700, 700, 10) /= 0 or else Probe_Seconds (701, 700, 10) /= 0
           or else Probe_Seconds (99, 700, 10) /= 0
         then raise Program_Error with "model probe grant budget"; end if;
         if Health_Handoff_Due (149, 100, 60, 10) or else not Health_Handoff_Due (150, 100, 60, 10)
           or else not Health_Handoff_Due (160, 100, 60, 0) or else not Health_Handoff_Due (99, 100, 60, 10)
           or else not Health_Handoff_Due (161, 100, 60, 10)
         then raise Program_Error with "health observation handoff window"; end if;
         Expect (Launch_Failed);
         Value.Started := True;
         Value.Exit_Status := 1;
         Expect (Command_Failed);
         Value.Error_Output := To_Unbounded_String ("defer for CPU utilization" & ASCII.LF);
         if not CPU_Deferred (Value) then raise Program_Error; end if;
         Value.Timed_Out := True;
         if CPU_Deferred (Value) then raise Program_Error; end if;
         Value.Timed_Out := False;
         Value.Error_Output := To_Unbounded_String ("defer for available memory" & ASCII.LF);
         if CPU_Deferred (Value) then raise Program_Error; end if;
         Value.Error_Output := To_Unbounded_String ("Another Phase 12 run is active" & ASCII.LF);
         Expect (Workspace_Busy);
         Value.Timed_Out := True;
         Expect (Timed_Out);
         Value.Timed_Out := False;
         Value.Exit_Status := 0;
         Expect (Missing_Measurement);
         Value.Error_Output := To_Unbounded_String ("audit-peak-kib=0");
         Expect (Invalid_Measurement);
         Value.Error_Output := To_Unbounded_String ("audit-peak-kib=4" & ASCII.LF & "audit-peak-kib=2");
         Expect (Invalid_Measurement);
         Value.Error_Output := To_Unbounded_String ("probe" & ASCII.LF & "audit-peak-kib=123" & ASCII.LF);
         Expect (Completed, 123);
         Value.Output_Exceeded := True;
         Expect (Output_Limit);
         Value.Cancelled := True;
         Expect (Cancelled);
      end Test_Probe;
   begin
      Test_Probe;
      if Match then raise Program_Error; end if;
      Binding (C.Project) := To_Unbounded_String ("p");
      Binding (C.Project_Directory) := To_Unbounded_String ("/project");
      Binding (C.Task_Id) := To_Unbounded_String ("t");
      Binding (C.Candidate) := To_Unbounded_String ("c");
      Binding (C.Issuer) := To_Unbounded_String ("i");
      Binding (C.Lease_Owner) := To_Unbounded_String ("coordinator:i");
      if not Match then raise Program_Error; end if;
      for Field in C.Binding_Field loop
         if Field in C.Project | C.Project_Directory | C.Task_Id | C.Candidate | C.Issuer | C.Lease_Owner then
            declare
               Saved : constant C.Text := Binding (Field);
            begin
               Binding (Field) := To_Unbounded_String ("substitute");
               if Match then raise Program_Error; end if;
               Binding (Field) := Saved;
            end;
         end if;
      end loop;
      declare
         Base, Proposed : P.Inventory;
         File : P.File_Entry;
      begin
         Base.Version := 2;
         File.Path := To_Unbounded_String (Target_Path);
         File.SHA256 := To_Unbounded_String (Pending_SHA);
         File.Size := 8;
         Base.Files.Append (File);
         Proposed := Base;
         Proposed.Files (1).SHA256 := To_Unbounded_String (Audit_SHA);
         Proposed.Files (1).Size := 571;
         if Audit_Only (Base, Proposed) then raise Program_Error; end if;
         File.Path := To_Unbounded_String (Proof_Path);
         File.SHA256 := To_Unbounded_String (Proof_SHA);
         File.Size := 868;
         Base.Files.Append (File);
         Proposed.Files.Append (File);
         if not Audit_Only (Base, Proposed) then raise Program_Error; end if;
         if Wrong_Output_Only (Base, Proposed) or else not Wrong_Output_Only (Base, Base)
           or else not Plan_Digest ("plan-content-sha256-v2:" & Audit_SHA)
           or else Plan_Digest (Audit_SHA) or else Plan_Digest ("plan-content-sha256-v1:" & Audit_SHA)
         then raise Program_Error; end if;
         Proposed.Files (1).Executable_Bits := 1;
         if Audit_Only (Base, Proposed) then raise Program_Error; end if;
         Proposed.Files (1).Executable_Bits := 0;
         Proposed.Files (2).Size := 869;
         if Wrong_Output_Only (Base, Proposed) then raise Program_Error; end if;
         if Audit_Only (Base, Proposed) then raise Program_Error; end if;
         Proposed.Files.Append (File);
         if Audit_Only (Base, Proposed) then raise Program_Error; end if;
      end;
      declare
         Work : S.Schema.Work_Item;
         Spec : constant String :=
           "{""id"":""audit"",""category"":""programme-audit-v1"",""candidate_kind"":""investigation"","
           & """requires_review"":true,""findings"":[],""depends_on"":[],""files"":[""" & Target_Path
           & """],""evidence"":""" & Reference & """}";
         function Plan (Tasks : String) return String is
           ("{""schema_version"":2,""command"":""plan"",""data"":{""plan_id"":""test"",""revision"":1,"
            & """project_id"":1,""run_id"":2,""content_sha256"":""test-digest"",""stored"":true,"
            & """dry_run"":false,""tasks"":[" & Tasks & "]}}");
         procedure Reject (Tasks : String) is
         begin
            Check_Single_Task (Plan (Tasks), Work);
            raise Program_Error with "unrelated publication accepted";
         exception
            when Blocked => null;
         end Reject;
      begin
         Work.Project.Quality_Project_Id := 1;
         Work.Baseline_Assessment_Run := 2;
         Work.Improve_Plan_Id := To_Unbounded_String ("test");
         Work.Improve_Revision := 1;
         Work.Improve_Content_SHA256 := To_Unbounded_String ("test-digest");
         Work.Improve_Task_Id := To_Unbounded_String ("audit");
         declare
            Later : S.Schema.Work_Item := Work;
         begin
            Later.State := Quality_Manager.Model.Candidate_Verifying;
            Later.Improve_Revision := Work.Improve_Revision + 1;
            if not Newer_Revision (Work, Later) or else Newer_Revision (Later, Work)
              or else Newer_Revision (Work, Work)
            then raise Program_Error with "audit revision ordering"; end if;
            Later.Project.Quality_Project_Id := 2;
            if Newer_Revision (Work, Later) then raise Program_Error with "other project"; end if;
            Later.Project := Work.Project;
            Later.Improve_Plan_Id := To_Unbounded_String ("other");
            if Newer_Revision (Work, Later) then raise Program_Error with "other plan"; end if;
         end;
         Check_Single_Task (Plan (Spec), Work);
         declare
            G : S.Schema.Approval;
         begin
            G.Approver := To_Unbounded_String (Operator_SHA);
            G.Authorized_Action := To_Unbounded_String ("publish");
            G.Plan_Id := Work.Improve_Plan_Id;
            G.Plan_Revision := Work.Improve_Revision;
            G.Content_Digest := Work.Improve_Content_SHA256;
            G.Policy_Digest := Work.Effective_Policy_Digest;
            G.Created_At := 100;
            G.Expires_At := 700;
            if Publication_Start (G, 850) /= 850 then raise Program_Error with "preflight charged to grant"; end if;
            G.Approval_Id := To_Unbounded_String (GNAT.SHA256.Digest (Audit_Grant (Work, 100, 700)));
            if Publication_Start (G, 850) /= 100 then raise Program_Error with "expired grant extended"; end if;
            if not Resumable (Work, G, 100) or else Resumable (Work, G, 99) or else Resumable (Work, G, 700)
            then raise Program_Error with "audit approval window"; end if;
            declare
               Job : S.Schema.Work_Item := Work;
               Original : S.Schema.Dispatch;
               Prior : S.Schema.Approval := G;
            begin
               Job.State := Quality_Manager.Model.Published;
               Job.Finding_Identities := To_Unbounded_String (Reference);
               Prior.Project := Job.Project;
               Original.Work_Id := Job.Work_Id;
               Original.Logical_Remediation := Job.Global_Remediation;
               Original.Improve_Task := (Job.Improve_Plan_Id, 1, Job.Improve_Task_Id);
               Original.Native_Task_Id := To_Unbounded_String ("TASK-1");
               Original.Authorization_Id := Prior.Approval_Id;
               if not Renewable (Job, Original, Prior, 701) or else Renewable (Job, Original, Prior, 700)
               then raise Program_Error with "audit renewal window"; end if;
               Original.Active := False;
               if Renewable (Job, Original, Prior, 701) then raise Program_Error with "inactive dispatch"; end if;
               Original.Active := True;
               Original.Improve_Task.Task_Id := To_Unbounded_String ("other");
               if Renewable (Job, Original, Prior, 701) then raise Program_Error with "changed task"; end if;
               Original.Improve_Task.Task_Id := Job.Improve_Task_Id;
               Prior.Policy_Digest := To_Unbounded_String ("other");
               if Renewable (Job, Original, Prior, 701) then raise Program_Error with "changed policy"; end if;
            end;
            G.Plan_Revision := G.Plan_Revision + 1;
            if Resumable (Work, G, 101) then raise Program_Error with "changed revision"; end if;
            G.Plan_Revision := Work.Improve_Revision;
            G.Approval_Id := To_Unbounded_String ("other");
            if Resumable (Work, G, 101) then raise Program_Error with "other approval"; end if;
         end;
         declare
            package R renames Model_Runner.Framework.Records;
            Def : R.Item := R.Create ("task.definition", 1, "TASK-001", 1);
         begin
            R.Set (Def, "kind", "phase12_supervised_audit");
            R.Set (Def, "origin", Audit_Origin ("audit"));
            R.Set (Def, "field.phase12_id", "TASK-12E-07");
            R.Set (Def, "field.evidence", Reference);
            R.Set (Def, "field.repository", "[""quality_manager""]");
            R.Set (Def, "field.permitted_modifications", "Only " & Target_Path & " with the reviewed audit digest.");
            if not Audit_Definition (Def, "audit") or else Audit_Definition (Def, "other") then
               raise Program_Error with "wrong audit task binding";
            end if;
            R.Set (Def, "field.permitted_modifications", "all files");
            if Audit_Definition (Def, "audit") then raise Program_Error with "expanded audit scope"; end if;
         end;
         Reject ("");
         Reject (Spec & ",{""id"":""other""}");
         Work.Improve_Revision := 2;
         Reject (Spec);
         Work.Origin := Quality_Manager.Model.Maintenance;
         Work.State := Quality_Manager.Model.Publishable;
         Work.Finding_Identities := To_Unbounded_String (Reference);
         Work.Planned_Source_Fingerprint := To_Unbounded_String ("prior");
         if not Obsolete (Work, Work.Project, 2, "prior", "fresh")
           or else not Obsolete (Work, Work.Project, 3, "prior", "prior")
           or else Obsolete (Work, Work.Project, 2, "prior", "prior")
           or else Obsolete (Work, Work.Project, 1, "prior", "fresh")
           or else Obsolete (Work, Work.Project, 2, "prior", "")
         then raise Program_Error with "audit freshness"; end if;
         Work.State := Quality_Manager.Model.Publishing;
         if Obsolete (Work, Work.Project, 3, "prior", "fresh") then raise Program_Error; end if;
         Work.State := Quality_Manager.Model.Awaiting_Approval;
         Work.Finding_Identities := To_Unbounded_String ("other");
         if Obsolete (Work, Work.Project, 3, "prior", "fresh") then raise Program_Error; end if;
      end;
      Log ("Enrollment, single-task publication and exact audit scope checks passed");
   end Self_Test;

   function Digest (Path : String) return String is
      File : IO.File_Type;
      Data : Ada.Streams.Stream_Element_Array (1 .. 65_536);
      Last : Ada.Streams.Stream_Element_Offset;
      Hash : GNAT.SHA256.Context := GNAT.SHA256.Initial_Context;
   begin
      IO.Open (File, IO.In_File, Path);
      while not IO.End_Of_File (File) loop
         IO.Read (File, Data, Last);
         if Last < Data'First then raise Program_Error with "short read"; end if;
         GNAT.SHA256.Update (Hash, Data (1 .. Last));
      end loop;
      IO.Close (File);
      return GNAT.SHA256.Digest (Hash);
   end Digest;

   --  Enrollment authenticates the proposed inputs. Only the owner API may
   --  verify an install-only grant, acquire the lease and publish a bundle.
   procedure Install (Apply : Boolean; Enrolled : Boolean := False) is
      package DI renames Quality_Manager.Deployment.Installation;
      function Read (Path : String) return String renames Quality_Manager.Release_Policy.Read_Regular_File;
      Root : constant String := Arg (2) & "/";
      Config : constant String := Root & "production.json";
      Request : constant String := Root & "request.json";
      Evidence : constant String := Root & "evidence.json";
      Policy : constant String := Root & "policy.json";
      Grant : constant String := (if Enrolled then Arg (5) else Root & "install-only.json");
      --  Authority is restricted to this reviewed input set, including the
      --  coordinator and Improve hashes, install-only policy and public key.
      Plan : DI.Plan;
      Status : Operation_Result;
      procedure Check is
      begin
         if Status.Kind /= Success then raise Blocked with Message (Status); end if;
      end Check;
      procedure Pin is
         function Hash (Path : String) return String is (GNAT.SHA256.Digest (Read (Path)));
      begin
         if (Enrolled and then Arg (3) /= Approved)
           or else Root (1) /= '/' or else not Quality_Manager.Production.Hex (Arg (3))
           or else GNAT.SHA256.Digest (Hash (Config) & Hash (Request) & Hash (Evidence) & Hash (Policy)) /= Arg (3)
         then raise Blocked with "release inputs differ from enrollment"; end if;
      end Pin;
   begin
      Pin;
      if not Apply then Log ("Release input pins verified"); return; end if;
      if not Enrolled and then
        (not GNAT.OS_Lib.Is_Regular_File (Grant) or else not GNAT.OS_Lib.Is_Regular_File (Grant & ".sig"))
      then
         raise Blocked with "waiting for independent signed install-only authority";
      end if;
      DI.Prepare (Config, Evidence, Request, Policy, Plan, Status);
      Check;
      Pin;
      declare
         Raw : constant String := Read (Root & "plan.json");
         Canonical : constant String := DI.Encode (Plan);
      begin
         if not DI.Ready (Plan) or else (Raw /= Canonical and then Raw /= Canonical & ASCII.LF) then
            raise Blocked with "inspected deployment differs from the enrolled release";
         end if;
      end;
      if Enrolled then
         declare
            Now : constant Interfaces.Unsigned_64 := Interfaces.Unsigned_64
              (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock));
            Data : constant String :=
              "{""schema_version"":1,""kind"":""deployment-installation-authorization"","
              & """purpose"":""install-only"",""deployment_identity"":""local-observe"","
              & """plan_sha256"":""" & DI.Fingerprint (Plan) & """,""policy_sha256"":""" & Digest (Policy)
              & """,""issued_at"":" & Now'Image & ",""expires_at"":" & Interfaces.Unsigned_64'Image (Now + 600) & "}";
         begin
            Pin;
            Quality_Manager.Release_Artifacts.Write_Signed (Grant, Arg (4), Operator_SHA, Data, Status);
            Check;
         end;
      end if;
      DI.Apply (Plan, Grant, Interfaces.Unsigned_64
                  (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock)), Status);
      Check;
      Log ("Installation reconciled for " & DI.Fingerprint (Plan));
   end Install;

   procedure Poll (Apply : Boolean; Task_Id, Candidate : String; Audit : Boolean := False) is
      Database : constant String := Arg (2);
      Issuer : constant String := Arg (3);
      Directory : constant String := Arg (4);
      Project : constant String := Arg (5);
      Runner : constant String := Arg (CLI.Argument_Count - 1);
      Runner_SHA : constant String := Arg (CLI.Argument_Count);
      DB : S.Store;
      Status : Operation_Result;
      Work : Unbounded_String;
      Context : IC.Context;
      Receipt : aliased S.Candidate_Fence;
      Adapter : Native.Adapter;
      Snapshot : Native.Task_Snapshot;

      procedure Require_Success is
      begin
         if Status.Kind /= Success then
            raise Program_Error with Status.Kind'Image & " " & Message (Status);
         end if;
      end Require_Success;

      procedure Open (Writable : Boolean) is
      begin
         S.Open (DB, Database, Writable, Status, Require_Existing => True);
         Require_Success;
         if S.Identity (DB) /= Issuer then raise Program_Error with "wrong coordinator"; end if;
      end Open;

      procedure Close is
      begin
         S.Close (DB, Status);
         Require_Success;
      end Close;

      function Discover return Boolean is
         use type Quality_Manager.Model.Work_State;
         Prefix : constant String := "active-dispatch:";
         Rows : S.Entity_Vectors.Vector;
         Mapping : S.Schema.Dispatch;
         Item : S.Schema.Work_Item;
         Evidence : Quality_Manager.Candidates.Evidence;
         Found : Unbounded_String;
      begin
         S.List (DB, S.Dispatch_Record, Rows, 100_000, Status);
         Require_Success;
         if Natural (Rows.Length) >= 100_000 then
            raise Blocked with "dispatch scan limit reached";
         end if;
         for Row of Rows loop
            if not Row.Terminal and then Index (Row.Entity_Key, Prefix) = 1 then
               S.Decoding.Decode_Active_Dispatch
                 (Row, Slice (Row.Entity_Key, Prefix'Length + 1, Length (Row.Entity_Key)), Mapping, Status);
               Require_Success;
               if Mapping.Native_Task_Id = Task_Id then
                  S.Decoding.Read_Work (DB, Text (Mapping.Work_Id), Item, Status);
                  Require_Success;
                  if Item.Project.Canonical_Path = Directory then
                     if Mapping.Work_Id /= Item.Work_Id or else Mapping.Logical_Remediation /= Item.Global_Remediation
                       or else Mapping.Improve_Task.Plan_Id /= Item.Improve_Plan_Id
                       or else Mapping.Improve_Task.Revision /= Item.Improve_Revision
                       or else Mapping.Improve_Task.Task_Id /= Item.Improve_Task_Id
                       or else Length (Mapping.Authorization_Id) = 0
                     then
                        raise Blocked with Task_Id & " inconsistent Improve dispatch";
                     end if;
                     if Length (Found) > 0 then raise Blocked with Task_Id & " ambiguous dispatch"; end if;
                     Found := Item.Work_Id;
                  end if;
               end if;
            end if;
         end loop;
         if Length (Found) = 0 then
            raise Blocked with Task_Id & " has no active Improve dispatch for this project. "
              & "Direct native runs cannot be adopted. Start with coordinator publication and execution.";
         end if;
         if Length (Work) > 0 and then Found /= Work then
            raise Blocked with Task_Id & " dispatch changed during poll";
         end if;
         Work := Found;
         S.Read_Candidate (DB, Text (Work), Evidence, Status, Receipt'Access);
         if Status.Kind = Not_Found then
            raise Blocked with Task_Id & " has no coordinator candidate evidence";
         end if;
         Require_Success;
         if Evidence.Work_Id /= Work or else Evidence.Candidate_Id /= Candidate
           or else Evidence.Native.Project_Id /= Project or else Evidence.Native.Task_Id /= Task_Id
         then
            raise Blocked with Task_Id & " coordinator candidate differs from enrollment";
         end if;
         if Length (Evidence.Integration_Operation) > 0 then
            Log (Task_Id & " integration already recorded for " & Candidate);
            return False;
         end if;
         S.Decoding.Read_Work (DB, Text (Work), Item, Status);
         Require_Success;
         if Audit and then Item.Finding_Identities /= Reference then
            raise Blocked with "audit evidence binding changed";
         end if;
         if Item.State /= Quality_Manager.Model.Awaiting_Integration then
            Log (Task_Id & " coordinator state " & Item.State'Image);
            return False;
         end if;
         return True;
      end Discover;

      function Prepared return Boolean is
         Payload : Unbounded_String;
      begin
         S.Read_Work_Integration_Context (DB, Text (Work), Payload, Status);
         if Status.Kind in Not_Found | Not_Ready then
            Log ("Waiting for independent qualification and a prepared integration context");
            return False;
         end if;
         Require_Success;
         IC.Decode (Text (Payload), Context, Status);
         Require_Success;
         if Context.Work_Id /= Work
           or else not Matches (Context.Native, Project, Directory, Task_Id, Candidate, Issuer,
                                (if Audit then Text (Receipt.Owner) else "coordinator:" & Issuer))
           or else Context.Native (C.Fence) /= Ada.Strings.Fixed.Trim (Receipt.Generation'Image, Ada.Strings.Both)
           or else Length (Context.Integration_Approval) = 0
           or else (Audit and then not Audit_Only (Context.Baseline, Context.Proposed))
         then
            raise Program_Error with "unbound integration request";
         end if;
         return True;
      end Prepared;
   begin
      if not Quality_Manager.Production.Hex (Candidate) or else not Quality_Manager.Production.Hex (Runner_SHA)
        or else Database (Database'First) /= '/' or else Directory (Directory'First) /= '/'
        or else Runner (Runner'First) /= '/' or else GNAT.OS_Lib.Is_Symbolic_Link (Runner)
        or else GNAT.OS_Lib.Is_Symbolic_Link (Database) or else Digest (Runner) /= Runner_SHA
      then
         raise Program_Error with "invalid enrollment or changed runner";
      end if;
      Open (False);
      if Discover and then Prepared then
         if Apply then
            --  Never promote a read-only observation. Reopen, rebind, then
            --  dispatch through the normal approval and replay journal.
            Close;
            Open (True);
            if Discover and then Prepared then
               Native.Initialize (Adapter, Runner, Directory);
               declare
                  Now : constant Interfaces.Unsigned_64 :=
                    Interfaces.Unsigned_64 (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock));
               begin
                  Quality_Manager.Dispatch.Integrate_Persisted
                    (DB, Adapter, Text (Work), Text (Receipt.Owner), Now, Now + 3_600, Snapshot, Status);
                  Require_Success;
                  Log (Task_Id & " qualified operation reconciled for " & Candidate);
               end;
            end if;
         else
            Log (Task_Id & " prepared context found. Dispatch still requires live authorization.");
         end if;
      end if;
      Close;
   exception
      when others =>
         if S.Is_Open (DB) then S.Close (DB, Status); end if;
         raise;
   end Poll;

   procedure Follow_Audit (Apply : Boolean) is
      package SB renames Quality_Manager.Source_Bindings;
      DB : S.Store;
      Status : Operation_Result;
      Rows : S.Entity_Vectors.Vector;
      Item : S.Schema.Work_Item;
      Binding : SB.Binding;
      Evidence : Quality_Manager.Candidates.Evidence;
      Task_Id, Candidate : Unbounded_String;
      procedure Check is
      begin
         if Status.Kind /= Success then raise Blocked with Message (Status); end if;
      end Check;
   begin
      if GNAT.OS_Lib.Is_Symbolic_Link (Arg (2)) then raise Blocked with "linked store"; end if;
      S.Open (DB, Arg (2), False, Status, Require_Existing => True);
      Check;
      if S.Identity (DB) /= Arg (3) then raise Blocked with "wrong coordinator"; end if;
      S.List (DB, S.Work_Item_Record, Rows, 100_000, Status);
      Check;
      if Natural (Rows.Length) >= 100_000 then raise Blocked with "work scan limit reached"; end if;
      for Row of Rows loop
         if not Row.Terminal and then Row.State = Quality_Manager.Model.Awaiting_Integration'Image then
            S.Decoding.Read_Work (DB, Text (Row.Entity_Key), Item, Status);
            Check;
            if Item.Project.Canonical_Path = Arg (4) and then Item.Finding_Identities = Reference then
               SB.Decode (Text (Item.Owner_Source_Binding), Binding, Status);
               Check;
               S.Read_Candidate (DB, Text (Item.Work_Id), Evidence, Status);
               Check;
               if Binding.Native_Project /= Arg (5) or else Evidence.Work_Id /= Item.Work_Id
                 or else Length (Candidate) /= 0
               then raise Blocked with "ambiguous or mismatched audit"; end if;
               Task_Id := Evidence.Native.Task_Id;
               Candidate := Evidence.Candidate_Id;
            end if;
         end if;
      end loop;
      S.Close (DB, Status);
      Check;
      if Length (Candidate) = 0 then
         Log ("Waiting for a coordinator-qualified TASK-12E-07 audit");
      else
         Poll (Apply, Text (Task_Id), Text (Candidate), Audit => True);
      end if;
   exception
      when others =>
         if S.Is_Open (DB) then S.Close (DB, Status); end if;
         raise;
   end Follow_Audit;

   --  Publish only a reviewed audit. The existing dispatch journal handles
   --  interrupted approvals and publication. Execution requires its own grant.
   procedure Publish_Audit is
      package M renames Quality_Manager.Model;
      package O renames Quality_Manager.Project_Onboarding;
      package Policy renames Quality_Manager.Policies;
      package I renames Quality_Manager.Integrations.Improve;
      package Config renames Quality_Manager.Config;
      subtype Seconds is Interfaces.Unsigned_64;
      use type M.Work_State;
      use type Policy.Permission;
      function Clock return Seconds is
        (Seconds (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock)));
      Settings : Config.Settings;
      DB : S.Store;
      Status : Operation_Result;
      Rows : S.Entity_Vectors.Vector;
      Item, Selected : S.Schema.Work_Item;
      Mapping : S.Schema.Dispatch;
      Grant, Selected_Grant : S.Schema.Approval;
      Prefs : O.Snapshot;
      Effective : Policy.Policy_Set;
      Binding : Quality_Manager.Source_Bindings.Binding;
      Planner : I.Adapter;
      Runner : Native.Adapter;
      Owner : constant String := "audit-publication:" & Arg (3) & Clock'Image;
      Fence : Seconds := 0;
      Held : Boolean := False;
      Preview : constant Boolean := Arg (1) = "--inspect-publication";
      Enrolled : constant Boolean := Arg (1) = "--publish-enrolled" or else Preview;
      Ordinary : constant Boolean := Arg (1) = "--publish-approved";
      Signed_Audit : Boolean := False;
      Recovering : Boolean := False;
      function Eligible return Boolean is
        (if Ordinary then Repair_Authority.Allows (Arg (10), Arg (11), Item, Settings.Remediation_Attempts, Clock)
         else Item.Finding_Identities = Reference);

      procedure Check is
      begin
         if Status.Kind /= Success then raise Blocked with Message (Status); end if;
      end Check;

      procedure Select_Approved is
      begin
         S.List (DB, S.Work_Item_Record, Rows, 100_000, Status);
         Check;
         if Natural (Rows.Length) >= 100_000 then raise Blocked with "work scan limit reached"; end if;
         for Row of Rows loop
            if not Row.Terminal and then Text (Row.State) in "AWAITING_APPROVAL" | "PUBLISHABLE" |
              "PUBLISHING" | "PUBLISHED"
            then
               S.Decoding.Decode_Work (Row, Item, Status);
               Check;
               if Item.Project.Canonical_Path = Arg (4) then
                  S.Decoding.Read_Work (DB, Text (Row.Entity_Key), Item, Status);
                  Check;
                  if Eligible then
                     S.Decoding.Find_Approval_For_Work (DB, Item, Clock, Grant, Status);
                     if Enrolled and then
                       ((Status.Kind = Not_Found and then Item.State = M.Awaiting_Approval)
                        or else (Status.Kind = Authorization_Required and then
                                 Item.State in M.Publishable | M.Published))
                     then
                        if Length (Selected.Work_Id) = 0
                          or else Item.Baseline_Assessment_Run > Selected.Baseline_Assessment_Run
                        then
                           Selected := Item;
                           Selected_Grant.Approval_Id := Null_Unbounded_String;
                        elsif Item.Baseline_Assessment_Run = Selected.Baseline_Assessment_Run then
                           raise Blocked with "ambiguous audit plan for latest assessment";
                        end if;
                     elsif Status.Kind not in Not_Found | Authorization_Required then
                        Check;
                        if Length (Selected.Work_Id) = 0 or else
                          (Enrolled and then Item.Baseline_Assessment_Run > Selected.Baseline_Assessment_Run)
                        then
                           Selected := Item;
                           Selected_Grant := Grant;
                        elsif not Enrolled or else Item.Baseline_Assessment_Run = Selected.Baseline_Assessment_Run then
                           raise Blocked with "ambiguous audit approval";
                        end if;
                     end if;
                  end if;
               end if;
            end if;
         end loop;
         --  A later revision remains authoritative after it leaves the
         --  publication queue, even when its approval is no longer live.
         if Enrolled and then Length (Selected.Work_Id) > 0 then
            for Row of Rows loop
               S.Decoding.Decode_Work (Row, Item, Status);
               Check;
               if Newer_Revision (Selected, Item) then
                  Log ("Skipping obsolete audit publication " & Text (Selected.Improve_Plan_Id)
                       & " revision" & Selected.Improve_Revision'Image
                       & " because revision" & Item.Improve_Revision'Image & " is recorded");
                  Selected.Work_Id := Null_Unbounded_String;
                  Selected_Grant.Approval_Id := Null_Unbounded_String;
                  return;
               end if;
            end loop;
         end if;
      end Select_Approved;

      procedure Authorize is
         package A renames Quality_Manager.Release_Artifacts;
         Response : Quality_Manager.Integrations.JSON_CLI.Response;
         Resume : constant Boolean := Length (Selected_Grant.Approval_Id) /= 0;
         Issued, Expires : Seconds;
         Id : String (1 .. 64);
      begin
         if not Enrolled or else Preview or else not Enrolled_Project
           or else (if Resume then not Resumable (Item, Selected_Grant, Clock)
                    else Item.State not in M.Awaiting_Approval | M.Publishable and then not Recovering)
           or else not Quality_Manager.Production.Hex (Text (Item.Work_Id))
           or else not Plan_Digest (Text (Item.Improve_Content_SHA256))
         then raise Blocked with "unapproved publication"; end if;
         --  A failed preflight can outlive its short publication grant. Only
         --  renew for an unchanged, still-current single documentary task.
         I.Read_Plan (Planner, Text (Item.Improve_Plan_Id), 0, Response);
         Status := Response.Status;
         Check;
         Check_Single_Task (Text (Response.Document), Item);
         --  Reading the plan can take minutes. Charge only a new signature
         --  from this point. Recovery always retains the original window.
         Issued := Publication_Start (Selected_Grant, Clock);
         Expires := Issued + 600;
         if Clock >= Expires or else (Resume and then not Resumable (Item, Selected_Grant, Clock)) then
            raise Blocked with "audit approval outside original window after preflight";
         end if;
         declare
            Data : constant String := Audit_Grant (Item, Issued, Expires);
         begin
            Id := GNAT.SHA256.Digest (Data);
            A.Write_Signed (Arg (11), Arg (10), Operator_SHA, Data, Status);
         end;
         Check;
         A.Verify_Exact (Arg (11), Arg (12), Operator_SHA, Id, Status);
         Check;
         if Resume then
            Signed_Audit := True;
            Log ("Resumed enrolled audit approval " & Id);
            return;
         end if;
         Selected_Grant :=
           (Approval_Id => To_Unbounded_String (Id), Project => Item.Project,
            Plan_Id => Item.Improve_Plan_Id, Plan_Revision => Item.Improve_Revision,
            Content_Digest => Item.Improve_Content_SHA256, Authorized_Action => To_Unbounded_String ("publish"),
            Policy_Digest => Item.Effective_Policy_Digest, Approver => To_Unbounded_String (Operator_SHA),
            Created_At => Issued, Expires_At => Expires);
         S.Records.Save (DB, Selected_Grant, Status);
         Check;
         Signed_Audit := True;
      end Authorize;

      --  Improve publishes a candidate. Admission covers the exact signed task
      --  only. Execution still requires a separate grant.
      procedure Admit_Published (Inspect_Only : Boolean := False) is
         package F renames Model_Runner.Framework;
         package R renames F.Records;
         package E renames Model_Runner.Errors;
         Store : F.Stores.Store;
         Recovery : F.Stores.Recovery_Report;
         Tx : F.Stores.Transaction;
         Err : E.Error_Info;
         Definition, Configuration : R.Item;
         Id : constant String := Text (Mapping.Native_Task_Id);
         procedure Check_Native is
         begin
            if not E.Is_Ok (Err) then raise Blocked with "native admission " & Err.Code'Image; end if;
         end Check_Native;
         procedure Check_Grant is
         begin
            if not Mapping.Active or else Mapping.Work_Id /= Item.Work_Id
              or else Mapping.Improve_Task.Plan_Id /= Item.Improve_Plan_Id
              or else Mapping.Improve_Task.Revision /= Item.Improve_Revision
              or else Mapping.Improve_Task.Task_Id /= Item.Improve_Task_Id
              or else Mapping.Logical_Remediation /= Item.Global_Remediation
            then raise Blocked with "repair admission dispatch mapping differs"; end if;
            if Clock >= Selected_Grant.Expires_At then
               raise Blocked with "repair admission approval expired at" & Selected_Grant.Expires_At'Image;
            end if;
            if Effective.Permissions (Policy.Execute_Isolated_Changes) = Policy.Denied then
               raise Blocked with "repair admission denied by isolated execution policy";
            end if;
            if Mapping.Authorization_Id /= Selected_Grant.Approval_Id then
               --  Retain the immutable dispatch even after a fresh signature.
               if not Ordinary and then not (Recovering and then Signed_Audit) then
                  raise Blocked with "audit approval changed";
               end if;
               Quality_Manager.Dispatch.Validate_Renewal (DB, Mapping, Selected_Grant, Clock, Status);
               Check;
            end if;
            if Enrolled then
               if not Signed_Audit or else Preview or else Item.Finding_Identities /= Reference
                 or else Digest (Arg (4) & "/" & Target_Path) /= Pending_SHA
                 or else Digest (Arg (4) & "/" & Proof_Path) /= Proof_SHA
               then raise Blocked with "audit enrollment changed before admission"; end if;
               Quality_Manager.Release_Artifacts.Verify_Exact
                 (Arg (11), Arg (12), Operator_SHA, Text (Selected_Grant.Approval_Id), Status);
               Check;
            elsif not Ordinary or else not Repair_Authority.Allows
              (Arg (10), Arg (11), Item, Settings.Remediation_Attempts, Clock, Low_Risk_Only => True)
            then raise Blocked with "repair signature differs"; end if;
         end Check_Grant;
      begin
         if not Inspect_Only then Check_Grant; end if;
         F.Stores.Open (Store, Arg (4), Recovery, Err);
         Check_Native;
         F.Configuration_Records.Read (Store, Configuration, Err);
         Check_Native;
         F.Tasks.Definition (Store, Id, Definition, Err);
         Check_Native;
         if F.Stores.Project_Id (Store) /= Arg (5) or else R.Fingerprint_Of (Configuration) /= Binding.Native_Policy
           or else R.Get (Definition, "created_by") /= "improve"
           or else (if Enrolled then not Audit_Definition (Definition, Text (Item.Improve_Task_Id))
                    else R.Get (Definition, "kind") /= "phase12_source_repair")
           or else R.Get (Definition, "depends_on") /= ""
           or else Ada.Strings.Fixed.Index
             (R.Get (Definition, "origin"), ":task:" & Text (Item.Improve_Task_Id) & ":contract:sha256:") = 0
         then raise Blocked with "native repair identity differs"; end if;
         declare
            Graph : constant F.Repository.Graph := F.Repository.Now (Store);
         begin
            if F.Repository.Unread_Count (Graph) /= 0
              or else F.Repository.Graph_Fingerprint (Graph) /= Binding.Native_Source
            then raise Blocked with "native repair source changed"; end if;
         end;
         if Inspect_Only then
            if F.Tasks.State_Of (Store, Id) /= "candidate" then
               raise Blocked with "audit renewal requires a published candidate";
            end if;
         elsif F.Tasks.State_Of (Store, Id) = "candidate" then
            F.Tasks.Move (Store, Tx, Id, "accepted", "Signed Improve repair " & Text (Item.Work_Id),
                          Status => Err, Actor => "quality-manager");
            Check_Native;
            Check_Grant;
            F.Stores.Commit (Store, Tx, Err);
            Check_Native;
            Log ("Admitted approved repair " & Id);
         end if;
         F.Stores.Close (Store);
      exception
         when others =>
            if F.Stores.Is_Open (Store) then F.Stores.Close (Store); end if;
            raise;
      end Admit_Published;

      procedure Check_Original is
         Row : S.Stored_Entity;
         Prior : S.Schema.Approval;
      begin
         S.Decoding.Read_Active_Dispatch (DB, Text (Item.Global_Remediation), Mapping, Status);
         Check;
         S.Read (DB, "approval:" & Text (Mapping.Authorization_Id), Row, Status);
         Check;
         S.Decoding.Decode_Approval (Row, Prior, Status);
         Check;
         if not Renewable (Item, Mapping, Prior, Clock)
           or else Effective.Permissions (Policy.Execute_Isolated_Changes) = Policy.Denied
           or else Digest (Arg (4) & "/" & Target_Path) /= Pending_SHA
           or else Digest (Arg (4) & "/" & Proof_Path) /= Proof_SHA
         then raise Blocked with "original enrolled audit or review differs"; end if;
         Admit_Published (Inspect_Only => True);
         Recovering := True;
      end Check_Original;

      procedure Dispatch is
      begin
         S.Acquire_Exclusive_Lease (DB, "active-coordinator", Owner, Clock, Clock + 3_600, Fence, Status);
         Check;
         Held := True;
         S.Decoding.Read_Work (DB, Text (Selected.Work_Id), Item, Status);
         Check;
         if not Eligible or else Item.Project.Canonical_Path /= Arg (4)
           or else Item.State /= Selected.State or else Item.Improve_Task_Id /= Selected.Improve_Task_Id
         then raise Blocked with "audit work changed"; end if;
         Quality_Manager.Source_Bindings.Decode (Text (Item.Owner_Source_Binding), Binding, Status);
         Check;
         O.Read (DB, Item.Project, Prefs, Status);
         Check;
         Effective := O.Effective (Prefs, Settings.Production.Global_Mode, Policy.Initial_Maximum);
         if not O.Ready (Prefs) or else O.Native_Identity (Prefs) /= Arg (5)
           or else Binding.Native_Project /= Arg (5)
           or else Effective.Permissions (Policy.Approve_Improve_Plan) = Policy.Denied
           or else Effective.Permissions (Policy.Publish_Approved_Remediation) /= Policy.Allowed
         then raise Blocked with "onboarding or publication policy refused audit"; end if;
         I.Initialize (Planner, Text (Settings.Improve_Executable), Text (Settings.Improve_Config),
                       Text (Settings.Quality_Database), Text (Settings.Improve_State));
         Native.Initialize (Runner, Text (Settings.Model_Runner_Executable), Arg (4));
         if Enrolled and then Item.State = M.Published then
            S.Decoding.Read_Active_Dispatch (DB, Text (Item.Global_Remediation), Mapping, Status);
            Check;
            if Mapping.Authorization_Id /= Selected_Grant.Approval_Id then
               Check_Original;
               if Length (Selected_Grant.Approval_Id) /= 0 and then not Resumable (Item, Selected_Grant, Clock)
               then raise Blocked with "unrecognized audit renewal"; end if;
            end if;
         end if;
         if Length (Selected_Grant.Approval_Id) = 0 or else
           (Enrolled and then Resumable (Item, Selected_Grant, Clock))
         then Authorize; end if;
         Quality_Manager.Dispatch.Publish_Approved (DB, Planner, Item, Selected_Grant, Clock, Mapping, Status);
         Check;
         if Signed_Audit or else (Ordinary and then Repair_Authority.Allows
           (Arg (10), Arg (11), Item, Settings.Remediation_Attempts, Clock, Low_Risk_Only => True))
         then
            Admit_Published;
         end if;
         Quality_Manager.Dispatch.Queue_Persisted (DB, Runner, Text (Item.Work_Id), Status);
         Check;
         Log ("Queued authorized task " & Text (Mapping.Native_Task_Id));
      end Dispatch;
   begin
      if (Enrolled or else Ordinary) and then (not Enrolled_Project or else
          Arg (7) /= "4bc86df4695734acba1df046b5f23ffb66b73760c96508a4b3fdfc593802b53b" or else
          Arg (8) /= "012081e8af4c72fe8ecb453c790ba9b8475e1e4e684a4518d177eac63f02a881" or else
          Arg (9) /= "efa9ca6b2dbf984b47a819bf134253af91e50e0444f49ffad4505f54a7cc7428" or else
          Arg (3) /= "a6a3cc32-de5e-4dc7-ab31-0839379645c5")
      then raise Blocked with "publication enrollment differs"; end if;
      if GNAT.OS_Lib.Is_Symbolic_Link (Arg (6)) or else Digest (Arg (6)) /= Arg (7) then
         raise Blocked with "changed release configuration";
      end if;
      Config.Load_Production (Arg (6), "local-observe", Settings, Status);
      Check;
      if Settings.Coordinator_Database /= Arg (2) or else GNAT.OS_Lib.Is_Symbolic_Link (Arg (2))
        or else Digest (Text (Settings.Improve_Executable)) /= Arg (8)
        or else Digest (Text (Settings.Model_Runner_Executable)) /= Arg (9)
      then raise Blocked with "wrong registered deployment"; end if;
      --  Audit and repair planning both use the content-based native graph fingerprint.
      --  Preview must check the same publisher that will perform the approved operation.
      --  Retain the registered deployment pins and verify the companion independently.
      if Preview or (Enrolled and CLI.Argument_Count = 13) or (Ordinary and CLI.Argument_Count = 12) then
         declare
            Publisher : constant String := Arg (CLI.Argument_Count);
         begin
            if GNAT.OS_Lib.Is_Symbolic_Link (Publisher) or else Digest (Publisher) /=
              "6fd9df2ebe5ceca45dbd77bc0589a780d68edd086c4c549831371e0092c56878"
            then raise Blocked with "publisher pin mismatch"; end if;
            Settings.Improve_Executable := To_Unbounded_String (Publisher);
         end;
      end if;
      S.Open (DB, Arg (2), False, Status, Require_Existing => True);
      Check;
      if S.Identity (DB) /= Arg (3) then raise Blocked with "wrong coordinator"; end if;
      Select_Approved;
      S.Close (DB, Status);
      Check;
      if Length (Selected.Work_Id) = 0 then Log ("Waiting for exact audit publication approval"); return; end if;
      if Preview then
         declare
            Response : Quality_Manager.Integrations.JSON_CLI.Response;
         begin
            Log (Text (Selected.Improve_Plan_Id) & " " & Selected.State'Image & " " & Text (Selected.Improve_Task_Id));
            I.Initialize (Planner, Text (Settings.Improve_Executable), Text (Settings.Improve_Config),
                          Text (Settings.Quality_Database), Text (Settings.Improve_State));
            I.Read_Plan (Planner, Text (Selected.Improve_Plan_Id), 0, Response);
            Status := Response.Status;
            Check;
            Check_Single_Task (Text (Response.Document), Selected);
            Log ("Audit publication scope verified");
            return;
         end;
      end if;
      S.Open (DB, Arg (2), True, Status, Require_Existing => True);
      Check;
      if S.Identity (DB) /= Arg (3) then raise Blocked with "wrong coordinator"; end if;
      Dispatch;
      S.Release_Lease (DB, "active-coordinator", Owner, Fence, Status);
      Check;
      Held := False;
      S.Close (DB, Status);
      Check;
   exception
      when others =>
         if Held then S.Release_Lease (DB, "active-coordinator", Owner, Fence, Status); end if;
         if S.Is_Open (DB) then S.Close (DB, Status); end if;
         raise;
   end Publish_Audit;

   procedure Execute_Audit is separate;
begin
   if CLI.Argument_Count = 1 and then Arg (1) = "--self-test" then
      Repair_Memory.Self_Test;
      Self_Test;
   elsif CLI.Argument_Count = 4 and then Arg (1) = "--memory-ready" then
      if Repair_Memory.Waiting (Arg (2), Arg (3), Arg (4)) then
         Log ("Waiting for available memory before repair planning");
         CLI.Set_Exit_Status (CLI.Failure);
      end if;
   elsif CLI.Argument_Count = 3 and then Arg (1) in "--inspect-release" | "--install-release" then
      Install (Arg (1) = "--install-release");
   elsif CLI.Argument_Count = 5 and then Arg (1) = "--install-enrolled" then
      Install (True, True);
   elsif CLI.Argument_Count = 9 and then Arg (1) in "--inspect" | "--poll" then
      Poll (Arg (1) = "--poll", Arg (6), Arg (7));
   elsif CLI.Argument_Count = 7 and then Arg (1) in "--inspect-audit" | "--follow-audit" then
      Follow_Audit (Arg (1) = "--follow-audit");
   elsif (CLI.Argument_Count = 9 and then Arg (1) = "--publish-audit")
     or else (CLI.Argument_Count = 10 and then Arg (1) = "--inspect-publication")
     or else (CLI.Argument_Count in 11 .. 12 and then Arg (1) = "--publish-approved")
     or else (CLI.Argument_Count in 12 .. 13 and then Arg (1) = "--publish-enrolled")
   then
      Publish_Audit;
   elsif (CLI.Argument_Count = 7 and then Arg (1) in "--execute-audit" | "--inspect-execution")
     or else (CLI.Argument_Count = 9 and then Arg (1) = "--execute-enrolled")
     or else (CLI.Argument_Count = 10 and then Arg (1) = "--execute-live")
     or else (CLI.Argument_Count = 11 and then Arg (1) = "--execute-approved")
   then
      Execute_Audit;
   else
      raise Constraint_Error with "--inspect|--poll DB ISSUER ROOT PROJECT TASK CANDIDATE RUNNER RUNNER_SHA256";
   end if;
exception
   when Error : Blocked =>
      Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, "Blocked: " & Ada.Exceptions.Exception_Message (Error));
      CLI.Set_Exit_Status (3);
   when Error : others =>
      Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, Ada.Exceptions.Exception_Message (Error));
      CLI.Set_Exit_Status (CLI.Failure);
end QM_Automatic_Integration;
