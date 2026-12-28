with Audit_Scope;
with Improve.Programme_Audits;
with Ada.Calendar.Conversions;
with Ada.Text_IO;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada_Quality.Checks;
with GNAT.SHA256;
with Model_Runner.Framework.Configuration_Records;
with Model_Runner.Framework.Headless_Operations;
with Model_Runner.Framework.Repository;
with Quality_Manager.Dispatch;
with Quality_Manager.Identities;
with Quality_Manager.Integrations.Runner;
with Improve.State;
with Model_Runner.Errors;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Tasks;
with Model_Runner.Framework.Task_Workspaces;
with Model_Runner.Framework.Leases;
with Quality_Manager.Model;
with Quality_Manager.Production;
with Quality_Manager.Results; use Quality_Manager.Results;
with Quality_Manager.Storage.Decoding;
with Repair_Projects;
with Repair_Authority;
with Repair_Scope;

package body Repair_Recovery is
   package M renames Quality_Manager.Model;
   package IM renames Improve.Model;
   package F renames Model_Runner.Framework;
   package R renames F.Records;
   use type M.Work_State, M.Workflow_Kind, Interfaces.Unsigned_64;
   function T (Value : Unbounded_String) return String renames To_String;

   function Stale_Assessment
     (Known : Quality_Manager.Backlog.Snapshot; Id : Quality_Manager.Backlog.Project; Current : String)
      return Boolean is
     (Known.Latest (Id) > 0
      and then Quality_Manager.Production.Hex (Known.Assessed (Id), 16)
      and then Quality_Manager.Production.Hex (Current, 16)
      and then Known.Assessed (Id) /= Current);

   function Needs_Inspection (Work : S.Schema.Work_Item; Current : String) return Boolean is
     (Work.Origin = M.Campaign and then
        (Work.State in M.Awaiting_Assessment | M.Verifying | M.Needs_Intervention | M.Integration_Recovery
         or else Work.Planned_Source_Fingerprint = Current));

   function Queued_Audit (Work : S.Schema.Work_Item) return Boolean is
     (Work.Origin = M.Maintenance and then Work.State = M.Queued
      and then Work.Project.Quality_Project_Id = 5 and then Work.Finding_Identities = Audit_Scope.Reference);

   function Obsolete (Work : S.Schema.Work_Item; Latest : IM.Assessment_Baseline; Current : String)
     return Boolean is
     ((Work.Origin = M.Campaign or else Queued_Audit (Work)) and then
        (Work.State in M.Awaiting_Approval | M.Publishable | M.Published or else
           (Work.State = M.Queued and then Work.Planned_Source_Fingerprint /= Current))
      and then Work.Project.Quality_Project_Id = Latest.Project_Id
      and then Work.Baseline_Assessment_Run in 1 .. Latest.Run_Id - 1
      and then Quality_Manager.Production.Hex (T (Work.Planned_Source_Fingerprint), 16)
      and then Quality_Manager.Production.Hex (Current, 16) and then Latest.Source_Id = Current);

   function Bound (Work : S.Schema.Work_Item; Plan : IM.Plan_Revision) return Boolean is
     (((Work.Origin = M.Campaign and then Repair_Scope.Selected (Plan))
       or else (Queued_Audit (Work) and then Natural (Plan.Tasks.Length) = 1
                and then Improve.Programme_Audits.Matches (Plan.Tasks.First_Element)))
      and then Work.Project.Canonical_Path = Plan.Project.Path
      and then Repair_Projects.Project_Number (T (Plan.Project.Path)) = Plan.Project.Id
      and then Plan.Native_Project_Id = Repair_Projects.Native_Id (T (Plan.Project.Path))
      and then Work.Project.Quality_Project_Id = Plan.Project.Id
      and then Work.Improve_Content_SHA256 = IM.Plan_Content_Fingerprint (Plan)
      and then Work.Improve_Task_Id = Plan.Tasks.First_Element.Id and then Work.Improve_Plan_Id = Plan.Plan_Id
      and then Work.Improve_Revision = Plan.Revision and then Work.Effective_Policy_Digest = Plan.Baseline.Policy_Id
      and then Work.Planned_Source_Fingerprint = Plan.Baseline.Source_Id
      and then Work.Baseline_Assessment_Run = Plan.Baseline.Run_Id);

   function Accepted_Unstarted (Runtime : R.Item; Task_Id : String) return Boolean is
     (R.Schema_Id (Runtime) = "task.runtime" and then R.Schema_Version (Runtime) = 1
      and then R.Entity_Id (Runtime) = Task_Id & "-STATE" and then R.Revision (Runtime) = 2
      and then R.Field_Count (Runtime) = 4 and then R.Get (Runtime, "state") = "accepted"
      and then R.Get (Runtime, "generation") = "0" and then R.Get (Runtime, "accepted_by") = "quality-manager"
      and then R.Get (Runtime, "moved_by") = "quality-manager");

   function Unstarted (Runtime : R.Item) return Boolean is
     (R.Schema_Id (Runtime) = "task.runtime" and then R.Revision (Runtime) = 1
      and then R.Get (Runtime, "state") = "candidate" and then R.Get (Runtime, "generation") = "0"
      and then R.Get (Runtime, "current_workspace") = "");

   function Retry_In_Batch (Previous, Ceiling : Natural; Batch : Positive) return Boolean is
     (Previous > 0 and then Ceiling >= Batch and then Previous >= Ceiling - Batch and then Previous < Ceiling);

   function Empty_Failure
     (Runtime, Workspace, Invocation : R.Item; Task_Id, Generation : String) return Boolean is
     (R.Schema_Id (Runtime) = "task.runtime" and then R.Entity_Id (Runtime) = Task_Id & "-STATE"
      and then R.Get (Runtime, "state") = "failed" and then R.Get (Runtime, "accepted_by") = "quality-manager"
      and then Generation /= "" and then Generation /= "0" and then R.Get (Runtime, "generation") = Generation
      and then R.Has (Runtime, "changed_files") and then R.Get (Runtime, "changed_files") = ""
      and then R.Get (Runtime, "active_agent") /= "" and then R.Get (Runtime, "last_result") /= ""
      and then R.Schema_Id (Workspace) = "runtime.workspace"
      and then R.Entity_Id (Workspace) = R.Get (Runtime, "current_workspace")
      and then R.Get (Workspace, "task") = Task_Id and then R.Get (Workspace, "generation") = Generation
      and then R.Get (Workspace, "status") = "abandoned"
      and then R.Get (Workspace, "agent") = R.Get (Runtime, "active_agent")
      and then R.Schema_Id (Invocation) = "model.invocation"
      and then R.Get (Invocation, "task") = Task_Id and then R.Get (Invocation, "generation") = Generation
      and then R.Get (Invocation, "state") in "completed" | "failed"
      and then R.Get (Invocation, "agent") = R.Get (Runtime, "active_agent")
      and then R.Get (Invocation, "result") = R.Get (Runtime, "last_result"));

   function Rejected_Before_Start
     (Runtime : R.Item; Outcome, Operation, Project, Source,
      Task_Id, Revision, Effective, Policy : String) return Boolean is
     (R.Schema_Id (Runtime) = "task.runtime" and then R.Revision (Runtime) = 2
      and then R.Get (Runtime, "state") = "accepted" and then R.Get (Runtime, "generation") = "0"
      and then R.Get (Runtime, "accepted_by") = "quality-manager"
      and then R.Get (Runtime, "current_workspace") = ""
      and then Outcome = "{""schema_version"":1,""kind"":""work-operation"",""operation_id"":""" & Operation
        & """,""project_identity"":""" & Project & """,""source_fingerprint"":""" & Source
        & """,""task_id"":""" & Task_Id & """,""task_revision"":""" & Revision
        & """,""effective_task_revision"":""" & Effective & """,""execution_policy"":""" & Policy
        & """,""execution_generation"":""0"",""execution_state"":""ready"",""native_task_state"":""accepted"""
        & ",""core_state"":""accepted"",""ready"":true,""readiness_reasons"":[],""workspace_id"":"""""
        & ",""workspace_state"":""none"",""result"":""execution_error"",""diagnostics"":[],""audit_reference"":""""}");

   procedure Reconcile
     (DB : in out S.Store; Work : S.Schema.Work_Item; Plan : IM.Plan_Revision;
      Latest : IM.Assessment_Baseline; Path : String; Limits : Improve.Storage.Persistence_Limits;
      Owner : String; Fence : Interfaces.Unsigned_64;
      Grant, Public_Key : String := ""; Batch : Positive := 1)
   is
      Root : constant String := T (Work.Project.Canonical_Path);
      Native : F.Stores.Store;
      Recovery : F.Stores.Recovery_Report;
      State : Improve.Storage.Store;
      Status : Operation_Result;
      Err : Model_Runner.Errors.Error_Info;
      Mapping : S.Schema.Dispatch;
      Definition, Runtime : R.Item;
      Resume : constant Boolean := Grant /= "";
      Retry : constant Boolean := Work.State = M.Queued and then
        (Resume or else Latest.Run_Id > Work.Baseline_Assessment_Run);
      Previous_Attempt : Natural := 0;
      Preflight : constant Boolean := Work.State in M.Executing | M.Queued and then not Retry;
      Request : Quality_Manager.Integrations.Runner.Execution_Request;
      Proof : Unbounded_String;
      procedure Report (Detail : String) is
      begin
         Ada.Text_IO.Put_Line
           ("Repair recovery project=" & Root & " task=" & T (Work.Improve_Task_Id)
            & " native_task=" & T (Mapping.Native_Task_Id) & " work=" & T (Work.Work_Id)
            & " dispatch=" & T (Mapping.Dispatch_Id) & " state=" & Work.State'Image
            & " baseline=" & Work.Baseline_Assessment_Run'Image & " latest=" & Latest.Run_Id'Image
            & " previous_attempt=" & Previous_Attempt'Image & " " & Detail);
      end Report;
      procedure Check is
      begin
         if Status.Kind /= Success then
            Report ("result=" & Status.Kind'Image & " code=" & Diagnostic_Strings.To_String (Status.Upstream_Code)
                    & " reason=" & Message (Status));
            raise Program_Error with Message (Status);
         end if;
      end Check;
      procedure Check_Native is
      begin
         if not Model_Runner.Errors.Is_Ok (Err) then raise Program_Error with Err.Code'Image; end if;
      end Check_Native;
      procedure Check_Preflight is
         package H renames F.Headless_Operations;
         package D renames Quality_Manager.Dispatch;
         Current : constant R.Item := F.Configuration_Records.Required (Native);
         Prior, Effective : R.Item;
         View : H.Operation_View;
         Input : H.Request_Binding;
         Attempt : Positive;
         Op : Quality_Manager.Identities.Operation_Id;
      begin
         --  Reconstruct the prior native policy. Even one unrelated change
         --  invalidates the historical task's authority for this recovery.
         if R.Revision (Current) < 2 or else R.Get (Current, "scalar.work.model") = ""
           or else R.Get (Current, "scalar.work.profile") /= "phase12_source_repair"
         then raise Program_Error with "no repaired model selection"; end if;
         Prior := Current;
         R.Remove (Prior, "scalar.work.model");
         R.Remove (Prior, "scalar.work.profile");
         R.Set_Revision (Prior, R.Revision (Current) - 1);
         R.Set (Prior, "configuration_fingerprint", F.Configuration_Records.Fingerprint (Prior));
         D.Next_Execution_Attempt (DB, T (Mapping.Dispatch_Id), Attempt, Op, Status);
         Check;
         H.Read (Native, D.Operation_Name (Op), View, Err);
         Check_Native;
         H.Decode_Request (T (View.Request_Text), Input, Err);
         Check_Native;
         F.Tasks.Effective (Native, T (Mapping.Native_Task_Id), Effective, Err);
         Check_Native;
         if Attempt /= 1 or else not View.Has_Intent or else not View.Has_Invoking or else not View.Has_Outcome
           or else View.Task_Id /= Mapping.Native_Task_Id or else Input.Task_Id /= View.Task_Id
           or else Input.Operation_Id /= D.Operation_Name (Op) or else not Input.Noninteractive
           or else Input.Project_Directory /= Root or else Input.Project_Identity /= Plan.Native_Project_Id
           or else Input.Task_Revision /= R.Fingerprint_Of (Definition)
           or else Input.Execution_Policy /= R.Fingerprint_Of (Prior)
           or else Input.Execution_Policy /= Plan.Native_Policy_Id
           or else Input.Source_Fingerprint /= Plan.Native_Source_Id
           or else Input.Source_Fingerprint /= F.Repository.Graph_Fingerprint (F.Repository.Now (Native))
           or else not Rejected_Before_Start
             (Runtime, T (View.Outcome), D.Operation_Name (Op), T (Input.Project_Identity),
              T (Input.Source_Fingerprint), T (Input.Task_Id), T (Input.Task_Revision),
              R.Fingerprint_Of (Effective), T (Input.Execution_Policy))
         then raise Program_Error with "unproven native preflight rejection"; end if;
         Request := (Input.Project_Directory, Input.Task_Id, Input.Operation_Id, Input.Task_Revision,
                     Input.Project_Identity, Input.Source_Fingerprint, Input.Execution_Policy, Input.Timeout_Seconds);
         Proof := To_Unbounded_String (GNAT.SHA256.Digest (T (View.Outcome)));
      end Check_Preflight;
      procedure Check_Retry is
         package H renames F.Headless_Operations;
         package D renames Quality_Manager.Dispatch;
         package N renames Quality_Manager.Integrations.Runner;
         use type N.Execution_State;
         View : H.Operation_View;
         Input : H.Request_Binding;
         Attempt : Positive;
         Op : Quality_Manager.Identities.Operation_Id;
         Snapshot : N.Task_Snapshot;
         Workspace, Invocation : R.Item;
         Event : S.Stored_Entity;
      begin
         D.Latest_Execution_Attempt (DB, T (Mapping.Dispatch_Id), Attempt, Op, Status);
         if Status.Kind = Not_Found and then not Resume
           and then Accepted_Unstarted (Runtime, T (Mapping.Native_Task_Id))
         then
            D.Next_Execution_Attempt (DB, T (Mapping.Dispatch_Id), Attempt, Op, Status);
            Check;
            if Attempt /= 1 then raise Program_Error with "dispatch already attempted"; end if;
            S.Read (DB, "journal:" & Ada.Strings.Fixed.Trim (Op'Image, Ada.Strings.Both), Event, Status);
            if Status.Kind = Success then raise Program_Error with "preserving journaled execution"; end if;
            if Status.Kind /= Not_Found then Check; end if;
            H.Read (Native, D.Operation_Name (Op), View, Err);
            Check_Native;
            if View.Has_Intent or else View.Has_Invoking or else View.Has_Outcome then
               raise Program_Error with "preserving native operation";
            end if;
            Report ("new assessment supersedes an accepted task with no execution");
            return;
         end if;
         Check;
         Previous_Attempt := Attempt;
         S.Read (DB, "event:" & T (Work.Work_Id) & ":native:attempt-"
                 & Ada.Strings.Fixed.Trim (Attempt'Image, Ada.Strings.Both) & ":retry-queued", Event, Status);
         Check;
         H.Read (Native, D.Operation_Name (Op), View, Err);
         Check_Native;
         H.Decode_Request (T (View.Request_Text), Input, Err);
         Check_Native;
         if not View.Has_Intent or else not View.Has_Invoking or else not View.Has_Outcome
           or else View.Task_Id /= Mapping.Native_Task_Id or else Input.Task_Id /= View.Task_Id
           or else Input.Operation_Id /= D.Operation_Name (Op) or else not Input.Noninteractive
           or else Input.Project_Directory /= Root or else Input.Project_Identity /= Plan.Native_Project_Id
           or else Input.Task_Revision /= R.Fingerprint_Of (Definition)
           or else Input.Execution_Policy /= Plan.Native_Policy_Id
           or else Input.Source_Fingerprint /= Plan.Native_Source_Id
         then raise Program_Error with "queued execution binding differs"; end if;
         Request := (Input.Project_Directory, Input.Task_Id, Input.Operation_Id, Input.Task_Revision,
                     Input.Project_Identity, Input.Source_Fingerprint, Input.Execution_Policy, Input.Timeout_Seconds);
         N.Decode_Snapshot ((Document => View.Outcome, Status => Make_Result (Negative_Result), others => <>),
                            Snapshot, Status);
         Check;
         N.Validate_Execution (Snapshot, Request, Status);
         Check;
         if Snapshot.State /= N.Failed_State or else Snapshot.Native_Task_State /= "failed"
           or else Snapshot.Core_State /= "failed" or else Snapshot.Ready or else Snapshot.Workspace_Id /= ""
           or else Snapshot.Workspace_State /= "none" or else Snapshot.Native_Result /= "execution_failed"
           or else Length (Snapshot.Audit_Reference) = 0
         then raise Program_Error with "queued execution has no terminal failure"; end if;
         F.Stores.Read (Native, F.Workspaces_Area, R.Get (Runtime, "current_workspace"), Workspace, Err);
         Check_Native;
         F.Stores.Read (Native, F.Invocations_Area, T (Snapshot.Audit_Reference), Invocation, Err);
         Check_Native;
         if not Empty_Failure (Runtime, Workspace, Invocation, T (Input.Task_Id), T (Snapshot.Execution_Generation))
         then raise Program_Error with "preserving unresolved workspace or changed files"; end if;
         Proof := To_Unbounded_String (GNAT.SHA256.Digest (T (View.Outcome)));
      end Check_Retry;
      procedure Check_Candidate is
         Id : constant String := T (Mapping.Native_Task_Id);
         Contract : constant String := IM.Effective_Task_Contract_Fingerprint (Plan, Work.Improve_Task_Id);
         Origin : Unbounded_String;
      begin
         if not Mapping.Active or else Mapping.Work_Id /= Work.Work_Id
           or else Mapping.Improve_Task.Plan_Id /= Plan.Plan_Id or else Mapping.Improve_Task.Revision /= Plan.Revision
           or else Mapping.Improve_Task.Task_Id /= Work.Improve_Task_Id
         then raise Program_Error with "obsolete repair dispatch differs"; end if;
         --  Validate history before taking the native lock. Never hold both stores at once.
         Improve.Storage.Open (State, Path, False, Limits);
         declare
            History : constant Improve.State.Publication_Vectors.Vector :=
              Improve.Storage.Publications (State, T (Plan.Plan_Id), Limits => Limits);
         begin
            for Publication of History loop
               if Publication.Improve_Task_Id = Work.Improve_Task_Id and then Publication.Harness_Task_Id = Id
                 and then Publication.Plan_Revision <= Plan.Revision and then Publication.Contract = Contract
               then
                  if Length (Origin) > 0 and then Origin /= Publication.Origin then
                     raise Program_Error with "ambiguous repair provenance";
                  end if;
                  Origin := Publication.Origin;
               end if;
            end loop;
         end;
         Improve.Storage.Close (State);
         if Length (Origin) = 0 then raise Program_Error with "missing exact Improve publication"; end if;
         --  Hold the native writer lock through the coordinator transition to prevent a concurrent start.
         F.Stores.Open (Native, Root, Recovery, Err);
         Check_Native;
         F.Tasks.Definition (Native, Id, Definition, Err);
         Check_Native;
         F.Stores.Read (Native, F.Tasks_Area, Id & ".state", Runtime, Err);
         Check_Native;
         if F.Stores.Project_Id (Native) /= Plan.Native_Project_Id or else R.Get (Definition, "created_by") /= "improve"
           or else R.Get (Definition, "origin") /= Origin
           or else (if Queued_Audit (Work) then
                      R.Get (Definition, "kind") /= "phase12_supervised_audit"
                      or else R.Get (Definition, "field.evidence") /= Audit_Scope.Reference
                      or else not Accepted_Unstarted (Runtime, Id)
                    else R.Get (Definition, "kind") /= "phase12_source_repair")
           or else (not Preflight and then not Retry and then not Unstarted (Runtime))
           or else F.Leases.Holder (Native, "task." & Id) /= ""
           or else not F.Task_Workspaces.Every_Active (Native, Id).Is_Empty
         then raise Program_Error with "preserving started or unrelated native work"; end if;
         if Preflight then Check_Preflight; end if;
         if Retry and then not (Resume and then R.Get (Runtime, "state") = "accepted") then
            Check_Retry;
         end if;
      end Check_Candidate;

      procedure Readmit is
         Tx : F.Stores.Transaction;
         Id : constant String := T (Mapping.Native_Task_Id);
         Graph : constant F.Repository.Graph := F.Repository.Now (Native);
         procedure Require_Grant is
            Now : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock));
            Ceiling : constant Natural := Repair_Authority.Ceiling
              (Grant, Public_Key, Work, Batch, Now, Low_Risk_Only => True);
         begin
            if not Retry_In_Batch (Previous_Attempt, Ceiling, Batch)
            then raise Program_Error with "no signed attempt remaining"; end if;
         end Require_Grant;
      begin
         if R.Get (Runtime, "state") = "accepted" then return; end if;
         if F.Repository.Unread_Count (Graph) /= 0 then
            Report ("unread_files=" & F.Repository.Unread_Count (Graph)'Image);
            raise Program_Error with "native retry refused because the source inventory is incomplete";
         end if;
         declare
            Source : constant String := F.Repository.Graph_Fingerprint (Graph);
            Policy : constant String := R.Fingerprint_Of (F.Configuration_Records.Required (Native));
         begin
            if Source /= Plan.Native_Source_Id or else Policy /= Plan.Native_Policy_Id then
               Report ("expected_source=" & T (Plan.Native_Source_Id) & " current_source=" & Source
                       & " expected_policy=" & T (Plan.Native_Policy_Id) & " current_policy=" & Policy
                       & " retry requires matching source and policy");
               raise Program_Error with
                 (if Source = Plan.Native_Source_Id then "native retry policy changed"
                  elsif Policy = Plan.Native_Policy_Id then "native retry source changed"
                  else "native retry source and policy changed");
            end if;
         end;
         Require_Grant;
         F.Tasks.Move (Native, Tx, Id, "accepted", "Retry after empty failed execution " & T (Proof),
                       Status => Err, Actor => "quality-manager");
         Check_Native;
         Require_Grant;
         F.Stores.Commit (Native, Tx, Err);
         Check_Native;
      end Readmit;
   begin
      if not Bound (Work, Plan) or else (Queued_Audit (Work) and then (Resume or else not Retry))
        or else (Resume and then not Retry) or else
        (if Preflight or else Resume then Latest.Run_Id /= Work.Baseline_Assessment_Run
           or else Latest.Source_Id /= Plan.Baseline.Source_Id
         else not Obsolete (Work, Latest, Ada_Quality.Checks.Source_Fingerprint (Root)))
      then raise Program_Error with "repair baseline or identity changed"; end if;
      S.Decoding.Read_Active_Dispatch (DB, T (Work.Global_Remediation), Mapping, Status);
      if Work.State = M.Published or else Preflight or else Retry then
         Check;
         Check_Candidate;
      elsif Status.Kind /= Not_Found then
         raise Program_Error with "cannot establish absence of repair dispatch";
      end if;
      if Ada_Quality.Checks.Source_Fingerprint (Root) /= Latest.Source_Id then
         raise Program_Error with "source changed during campaign recovery";
      end if;
      declare
         Now : constant Interfaces.Unsigned_64 :=
           Interfaces.Unsigned_64 (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock));
      begin
         S.Renew_Exclusive_Lease (DB, "active-coordinator", Owner, Fence, Now, Now + 900, Status);
         Check;
      end;
      if Resume then
         Readmit;
         F.Stores.Close (Native);
         return;
      elsif Preflight then
         Quality_Manager.Dispatch.Abort_Preflight (DB, T (Mapping.Dispatch_Id), Request, T (Proof), Status);
         Check;
         if Work.State = M.Executing then
            S.Transition_Work
              (DB, T (Work.Work_Id), M.Executing, M.Queued, "event:" & T (Work.Work_Id) & ":preflight-aborted",
               "native preflight failed before invocation", T (Proof), Status);
            Check;
         end if;
         S.Transition_Work
           (DB, T (Work.Work_Id), M.Queued, M.Superseded, "event:" & T (Work.Work_Id) & ":model-enrolled",
            "reassess after native model enrollment", T (Proof), Status);
         Check;
         F.Stores.Close (Native);
         return;
      end if;
      S.Transition_Work
        (DB, T (Work.Work_Id), Work.State, M.Superseded, "event:" & T (Work.Work_Id) & ":repair-superseded",
         (if Previous_Attempt > 0 then "changed source supersedes empty failed repair" else
            "new completed assessment supersedes unstarted repair"),
         "baseline=" & Work.Baseline_Assessment_Run'Image & " assessment=" & Latest.Run_Id'Image
         & " source=" & T (Latest.Source_Id) & " task=" & T (Mapping.Native_Task_Id)
         & (if Previous_Attempt > 0 then " outcome=" & T (Proof) else ""), Status);
      Check;
      if F.Stores.Is_Open (Native) then F.Stores.Close (Native); end if;
   exception
      when others =>
         Improve.Storage.Close (State);
         if F.Stores.Is_Open (Native) then F.Stores.Close (Native); end if;
         raise;
   end Reconcile;
end Repair_Recovery;
