with Audit_Scope;
with Verified_Replans;
with Working_Replan;
with Quality_Manager.Release_Policy;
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

   function Stale_Verification (Work : S.Schema.Work_Item; Current : String) return Boolean is
     (Work.State = M.Candidate_Verifying and then Work.Baseline_Assessment_Run > 0
      and then (Work.Origin = M.Campaign or else Audit_Scope.Verifying_Audit (Work))
      and then Quality_Manager.Production.Hex (T (Work.Planned_Source_Fingerprint), 16)
      and then Quality_Manager.Production.Hex (Current, 16)
      and then Work.Planned_Source_Fingerprint /= Current);

   function Verified_Summary (Work : S.Schema.Work_Item) return Boolean is
     (Work.Origin = M.Campaign and then Work.Project.Quality_Project_Id = 2
      and then Work.State in M.Candidate_Verifying | M.Blocked and then Work.Baseline_Assessment_Run = 139
      and then Work.Planned_Source_Fingerprint = "e7bf4ae17c47ee44"
      and then Work.Work_Id = "1fcd9c1bb1cd3273a061885d25e09ed72ed80c65c3a864736d734149d99bf4ba");

   function Reused_Publication (Work : S.Schema.Work_Item) return Boolean is
     (Work.State = M.Published and then Work.Origin = M.Campaign and then Work.Project.Quality_Project_Id = 2
      and then Work.Work_Id = Verified_Replans.Reused_Work
      and then Work.Baseline_Assessment_Run = 146 and then Work.Planned_Source_Fingerprint = "1d80abfebd77db71"
      and then Work.Improve_Task_Id = "IMP-000001");

   function Queued_Audit (Work : S.Schema.Work_Item) return Boolean is
     (Work.Origin = M.Maintenance and then Work.State = M.Queued
      and then Work.Project.Quality_Project_Id = 5 and then Work.Finding_Identities = Audit_Scope.Reference);

   function Obsolete (Work : S.Schema.Work_Item; Latest : IM.Assessment_Baseline; Current : String)
     return Boolean is
     ((Work.Origin = M.Campaign or else Queued_Audit (Work)) and then
        (Work.State in M.Awaiting_Approval | M.Publishable | M.Published or else
           (Work.State in M.Queued | M.Blocked and then Work.Planned_Source_Fingerprint /= Current))
      and then Work.Project.Quality_Project_Id = Latest.Project_Id
      and then Work.Baseline_Assessment_Run in 1 .. Latest.Run_Id - 1
      and then Quality_Manager.Production.Hex (T (Work.Planned_Source_Fingerprint), 16)
      and then Quality_Manager.Production.Hex (Current, 16) and then Latest.Source_Id = Current);

   function Working_Audit (Work : S.Schema.Work_Item) return Boolean is
     (Work.Project.Quality_Project_Id = 5 and then Work.Origin = M.Maintenance
      and then Work.State in M.Candidate_Verifying | M.Blocked
      and then Work.Improve_Task_Id = Working_Replan.Improve_Task
      and then Work.Finding_Identities = Audit_Scope.Reference);

   function Bound (Work : S.Schema.Work_Item; Plan : IM.Plan_Revision) return Boolean is
     (((Work.Origin = M.Campaign and then Repair_Scope.Selected (Plan))
       or else ((Queued_Audit (Work) or else Audit_Scope.Archive_Subject (Work) or else Working_Audit (Work))
                and then Natural (Plan.Tasks.Length) = 1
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

   function Empty_Terminal
     (Runtime, Workspace, Invocation : R.Item; Task_Id, Generation, State : String) return Boolean is
     (R.Schema_Id (Runtime) = "task.runtime" and then R.Entity_Id (Runtime) = Task_Id & "-STATE"
      and then R.Get (Runtime, "state") = State and then R.Get (Runtime, "accepted_by") = "quality-manager"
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

   function Empty_Failure
     (Runtime, Workspace, Invocation : R.Item; Task_Id, Generation : String) return Boolean is
     (Empty_Terminal (Runtime, Workspace, Invocation, Task_Id, Generation, "failed"));

   function Empty_Agent_Block
     (Runtime, Workspace, Agent, Invocation : R.Item; Task_Id, Generation : String) return Boolean
   is
      Failure : constant String := R.Get (Invocation, "failure");
      Code : constant String := Model_Runner.Errors.Diagnostic_Code (Model_Runner.Errors.Framework_Agent_Failed);
      Reason : constant String := Failure & "; its workspace " & R.Entity_Id (Workspace) & " is given up";
   begin
      return Empty_Terminal (Runtime, Workspace, Invocation, Task_Id, Generation, "blocked")
        and then R.Get (Invocation, "state") = "failed"
        and then Ada.Strings.Fixed.Index (Failure, Code & " (name: the agent; detail: ") = 1
        and then R.Get (Runtime, "blocking_reasons") = Reason
        and then R.Schema_Id (Agent) = "runtime.agent" and then R.Entity_Id (Agent) = R.Get (Runtime, "active_agent")
        and then R.Get (Agent, "task") = Task_Id and then R.Get (Agent, "generation") = Generation
        and then R.Get (Agent, "state") = "failed" and then R.Get (Agent, "outcome") = "blocked"
        and then R.Get (Agent, "summary") = Reason and then R.Get (Agent, "workspace") = R.Entity_Id (Workspace)
        and then R.Get (Agent, "invocation") = R.Entity_Id (Invocation)
        and then R.Get (Agent, "result") = R.Get (Runtime, "last_result");
   end Empty_Agent_Block;

   function Abandoned_Publication
     (Runtime, Workspace, Agent, Invocation : R.Item; Task_Id : String; Blocked : Boolean := False) return Boolean is
     (Empty_Terminal (Runtime, Workspace, Invocation, Task_Id, R.Get (Runtime, "generation"),
                      (if Blocked then "blocked" else "failed"))
      and then (not Blocked or else
                (R.Get (Invocation, "state") = "failed" and then R.Get (Runtime, "blocking_reasons") =
                   "MR-FRAMEWORK-0031 (name: the reply's length); its workspace "
                   & R.Entity_Id (Workspace) & " is given up"))
      and then R.Schema_Id (Agent) = "runtime.agent" and then R.Entity_Id (Agent) = R.Get (Runtime, "active_agent")
      and then R.Get (Agent, "task") = Task_Id and then R.Get (Agent, "state") = "failed"
      and then R.Get (Agent, "generation") = R.Get (Runtime, "generation")
      and then R.Get (Agent, "workspace") = R.Entity_Id (Workspace)
      and then R.Get (Agent, "invocation") = R.Entity_Id (Invocation)
      and then R.Get (Agent, "result") = R.Get (Runtime, "last_result"));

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

   procedure Retire_Archived
     (DB : in out S.Store; Job : S.Schema.Work_Item; Plan : Improve.Model.Plan_Revision;
      Latest : Improve.Model.Assessment_Baseline; Owner : String; Fence : Interfaces.Unsigned_64;
      Replacement_Source : String := ""; Read_Working : access function return String := null) is separate;

   procedure Reconcile
     (DB : in out S.Store; Work : S.Schema.Work_Item; Plan : IM.Plan_Revision;
      Latest : IM.Assessment_Baseline; Path : String; Limits : Improve.Storage.Persistence_Limits;
      Owner : String; Fence : Interfaces.Unsigned_64;
      Grant, Public_Key : String := ""; Batch : Positive := 1;
      Recover_Publication : Boolean := False; Inspect_Only : Boolean := False)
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
      Native_Block : constant Boolean := (Resume or else (Inspect_Only and then not Recover_Publication))
        and then Work.State = M.Blocked and then Work.Origin = M.Campaign;
      Retry : constant Boolean := Native_Block or else
        (Work.State = M.Queued and then (Resume or else Latest.Run_Id > Work.Baseline_Assessment_Run));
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
         Workspace, Invocation, Agent : R.Item;
         Is_Blocked : constant Boolean := R.Get (Runtime, "state") = "blocked";
         Event : S.Stored_Entity;
      begin
         D.Latest_Execution_Attempt (DB, T (Mapping.Dispatch_Id), Attempt, Op, Status);
         if Status.Kind = Not_Found and then not Resume
           and then (Recover_Publication or else Accepted_Unstarted (Runtime, T (Mapping.Native_Task_Id)))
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
            Report (if Recover_Publication then "no execution for reused publication"
                    else "new assessment supersedes an accepted task with no execution");
            return;
         end if;
         if Recover_Publication then raise Program_Error with "cannot establish unused dispatch"; end if;
         Check;
         Previous_Attempt := Attempt;
         S.Read (DB, "event:" & T (Work.Work_Id) & ":native:attempt-"
                 & Ada.Strings.Fixed.Trim (Attempt'Image, Ada.Strings.Both)
                 & (if Is_Blocked then ":native-blocked" else ":retry-queued"), Event, Status);
         Check;
         if Native_Block or else Is_Blocked then
            if not Is_Blocked or else not (Resume or else Native_Block) or else Work.Origin /= M.Campaign then
               raise Program_Error with "native blocked state differs";
            end if;
            if Work.State = M.Queued then
               S.Read (DB, "event:" & T (Work.Work_Id) & ":native:attempt-"
                       & Ada.Strings.Fixed.Trim (Attempt'Image, Ada.Strings.Both) & ":retry-queued", Event, Status);
               Check;
            end if;
            S.Read (DB, "candidate:" & T (Work.Work_Id), Event, Status);
            if Status.Kind /= Not_Found then raise Program_Error with "cannot establish absent candidate"; end if;
         end if;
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
         if Snapshot.State /= (if Is_Blocked then N.Blocked_State else N.Failed_State)
           or else Snapshot.Native_Task_State /= (if Is_Blocked then "blocked" else "failed")
           or else Snapshot.Core_State /= Snapshot.Native_Task_State or else Snapshot.Ready
           or else Snapshot.Workspace_Id /= ""
           or else Snapshot.Workspace_State /= "none" or else Snapshot.Native_Result /= "execution_failed"
           or else Length (Snapshot.Audit_Reference) = 0
         then raise Program_Error with "queued execution has no terminal failure"; end if;
         F.Stores.Read (Native, F.Workspaces_Area, R.Get (Runtime, "current_workspace"), Workspace, Err);
         Check_Native;
         F.Stores.Read (Native, F.Invocations_Area, T (Snapshot.Audit_Reference), Invocation, Err);
         Check_Native;
         if Is_Blocked then
            F.Stores.Read (Native, F.Runtime_Area, "agent." & R.Get (Runtime, "active_agent"), Agent, Err);
            Check_Native;
            if not Empty_Agent_Block
              (Runtime, Workspace, Agent, Invocation, T (Input.Task_Id), T (Snapshot.Execution_Generation))
            then raise Program_Error with "preserving unresolved native block or changed files"; end if;
         elsif not Empty_Failure (Runtime, Workspace, Invocation, T (Input.Task_Id), T (Snapshot.Execution_Generation))
         then raise Program_Error with "preserving unresolved workspace or changed files"; end if;
         Proof := To_Unbounded_String (GNAT.SHA256.Digest (T (View.Outcome)));
      end Check_Retry;
      procedure Check_Candidate is
         Id : constant String := T (Mapping.Native_Task_Id);
         Contract : constant String := IM.Effective_Task_Contract_Fingerprint (Plan, Work.Improve_Task_Id);
         Origin : Unbounded_String;
         function Obsolete_Failure return Boolean is
            Agent, Workspace, Invocation : R.Item;
            Candidate : S.Stored_Entity;
         begin
            if Work.Origin /= M.Campaign or else Work.State not in M.Published | M.Blocked or else Resume
              or else Latest.Run_Id <= Work.Baseline_Assessment_Run
              or else R.Get (Runtime, "state") not in "failed" | "blocked"
            then return False; end if;
            S.Read (DB, "candidate:" & T (Work.Work_Id), Candidate, Status);
            if Status.Kind /= Not_Found then return False; end if;
            F.Stores.Read (Native, F.Runtime_Area, "agent." & R.Get (Runtime, "active_agent"), Agent, Err);
            Check_Native;
            F.Stores.Read (Native, F.Workspaces_Area, R.Get (Runtime, "current_workspace"), Workspace, Err);
            Check_Native;
            F.Stores.Read (Native, F.Invocations_Area, R.Get (Agent, "invocation"), Invocation, Err);
            Check_Native;
            if not Abandoned_Publication (Runtime, Workspace, Agent, Invocation, Id, Work.State = M.Blocked)
            then return False; end if;
            Proof := To_Unbounded_String (GNAT.SHA256.Digest
              (R.Fingerprint_Of (Runtime) & R.Fingerprint_Of (Workspace)
               & R.Fingerprint_Of (Agent) & R.Fingerprint_Of (Invocation)));
            return True;
         end Obsolete_Failure;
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
           or else F.Leases.Holder (Native, "task." & Id) /= ""
           or else not F.Task_Workspaces.Every_Active (Native, Id).Is_Empty
           or else (not Recover_Publication and then not Preflight and then not Retry
                    and then (Work.State = M.Blocked or else not Unstarted (Runtime))
                    and then not Obsolete_Failure)
         then raise Program_Error with "preserving started or unrelated native work"; end if;
         if Recover_Publication then
            declare
               function Digest (Name : String) return String is
                 (GNAT.SHA256.Digest (Quality_Manager.Release_Policy.Read_Regular_File (Name)));
               Archive : constant String := "/home/bent/.local/share/quality-manager/archives/" &
                 "ada_quality_summary-TASK-002-WS-000023.zip";
            begin
               if Id /= Verified_Replans.Task_Id (False) or else R.Get (Runtime, "state") /= "cancelled"
                 or else Digest (Root & "/.model_runner/tasks/" & Id & ".state.rec") /=
                   "2eedba9a13fc0b31cd456ae9e80507be31a3e5a3fb7693369b59051619b414f8"
                 or else Digest (Archive) /= Verified_Replans.Archive (False)
               then raise Program_Error with "cancelled publication or archive differs"; end if;
               Check_Retry;
               Proof := To_Unbounded_String (Verified_Replans.Archive (False));
            end;
         end if;
         if Preflight then Check_Preflight; end if;
         if Retry and then (Native_Block or else not (Resume and then R.Get (Runtime, "state") = "accepted")) then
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
         --  A crash after this transition leaves queued work with an intact
         --  native block. The next planner validates the same outcome again.
         if Native_Block then
            S.Transition_Work
              (DB, T (Work.Work_Id), M.Blocked, M.Queued,
               "event:" & T (Work.Work_Id) & ":native:attempt-"
               & Ada.Strings.Fixed.Trim (Previous_Attempt'Image, Ada.Strings.Both) & ":retry-queued",
               "empty native agent failure, signed retry within existing batch", T (Proof), Status);
            Check;
            Report ("requeued verified empty native failure");
         end if;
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
        (Recover_Publication and then (not Reused_Publication (Work) or else Resume)) or else
        (if Preflight or else Resume or else Native_Block or else Recover_Publication then
           Latest.Run_Id /= Work.Baseline_Assessment_Run
           or else Latest.Source_Id /= Plan.Baseline.Source_Id
         else not Obsolete (Work, Latest, Ada_Quality.Checks.Source_Fingerprint (Root)))
      then raise Program_Error with "repair baseline or identity changed"; end if;
      S.Decoding.Read_Active_Dispatch (DB, T (Work.Global_Remediation), Mapping, Status);
      if Work.State in M.Published | M.Blocked or else Preflight or else Retry then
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
      if Inspect_Only then
         if F.Stores.Is_Open (Native) then F.Stores.Close (Native); end if;
         return;
      end if;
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
         (if Recover_Publication then Verified_Replans.Publication_Cause
          elsif Work.State in M.Published | M.Blocked and then Length (Proof) > 0 then
             "new assessment supersedes empty failed task"
          elsif Previous_Attempt > 0 then "changed source supersedes empty failed repair" else
            "new completed assessment supersedes unstarted repair"),
         "baseline=" & Work.Baseline_Assessment_Run'Image & " assessment=" & Latest.Run_Id'Image
         & " source=" & T (Latest.Source_Id) & " task=" & T (Mapping.Native_Task_Id)
         & (if Length (Proof) > 0 then " outcome=" & T (Proof) else ""), Status);
      Check;
      if F.Stores.Is_Open (Native) then F.Stores.Close (Native); end if;
   exception
      when others =>
         Improve.Storage.Close (State);
         if F.Stores.Is_Open (Native) then F.Stores.Close (Native); end if;
         raise;
   end Reconcile;
end Repair_Recovery;
