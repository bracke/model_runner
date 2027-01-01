with Quality_Manager.Backlog;
with Quality_Manager.Candidates;
with Working_Replan;
with Repair_Recovery;
with Ada.Calendar.Conversions;
with Ada.Command_Line;
with Ada.Environment_Variables;
with Ada.Exceptions;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada.Text_IO;
with Ada_Quality.Checks;
with Audit_Scope;
with GNAT.SHA256;
with Interfaces;
with Improve.Config;
with Improve.Model;
with Improve.Operations;
with Improve.Planner;
with Improve.Programme_Audits;
with Improve.Source;
with Improve.Source_Bindings;
with Improve.Storage;
with Quality_Manager.Config;
with Quality_Manager.Deployment.Evidence;
with Quality_Manager.Identities;
with Quality_Manager.Integrations.Improve;
with Quality_Manager.Model;
with Quality_Manager.Planning;
with Quality_Manager.Policies;
with Quality_Manager.Project_Onboarding;
with Quality_Manager.Release_Policy;
with Quality_Manager.Results; use Quality_Manager.Results;
with Quality_Manager.Storage.Decoding;
with Quality_Manager.Storage.Schema;
with Quality_Manager.Production;
with Repair_Locks;

--  A separate, source-bound documentary plan. Ordinary assessment findings
--  and their approvals remain in their originating maintenance plans.
procedure QM_Audit_Plan is
   package C renames Ada.Command_Line;
   package Q renames Quality_Manager;
   package S renames Q.Storage;
   package O renames Q.Project_Onboarding;
   package P renames Q.Policies;
   package I renames Q.Integrations.Improve;
   package A renames Improve.Programme_Audits;
   use type Interfaces.Unsigned_64, P.Permission, Q.Config.Project_Mode;
   function T (Value : Unbounded_String) return String renames To_String;
   function Arg (N : Positive) return String renames C.Argument;
   Replan_Only : constant Boolean := C.Argument_Count = 6 and then Arg (6) = "--replan-verified";
   function Read (Path : String) return String renames Q.Release_Policy.Read_Regular_File;
   function Clock return Interfaces.Unsigned_64 is
     (Interfaces.Unsigned_64 (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock)));
   Config : Q.Config.Settings;
   Observed : Q.Deployment.Observation;
   Coordinator : Repair_Locks.Guard;
   DB : S.Store;
   Quality : Improve.Source.Repository;
   State : Improve.Storage.Store;
   Status : Operation_Result;
   Owner : constant String := "programme-audit-plan" & Clock'Image;
   Fence : Interfaces.Unsigned_64 := 0;
   Held : Boolean := False;
   procedure Require (OK : Boolean; Reason : String) is
   begin
      if not OK then raise Constraint_Error with Reason; end if;
   end Require;
   procedure Check is
   begin
      Require (Status.Kind = Success, Message (Status));
   end Check;
   procedure Plan is
      Root : constant String := Arg (3);
      Settings : constant Improve.Config.Settings := Improve.Config.Load (T (Config.Improve_Config));
      Path : constant String := T (Config.Improve_State);
      Project : Improve.Model.Project_Reference;
      Planner : I.Adapter;
      Prefs : O.Snapshot;
   begin
      Improve.Source.Open (Quality, T (Config.Quality_Database), Improve.Operations.Quality_Load_Limits (Settings),
                           Settings.Maximum_Quality_Database_Bytes, Report_Busy => True);
      Project := Improve.Source.Resolve_Project (Quality, Root);
      Require (Project.Path = Root and then Project.Id = 5 and then Project.Name = "quality_manager"
               and then Project.Database_Id = Config.Quality_Database, "different registered project");
      declare
         Selected : constant Improve.Source.Selection :=
           Improve.Source.Select_Assessment (Quality, Project, 0, Settings.Maximum_Assessment_Bytes);
         Base : Improve.Model.Assessment_Baseline renames Selected.Baseline;
         Key : constant Q.Identities.Project_Key :=
           (To_Unbounded_String ("1ecaec9d-6f6d-4322-908e-d5440cc4dda4"), Project.Id, Project.Path);
         Replacement : S.Schema.Work_Item;
         Replace : Boolean := False;
         New_Working : Unbounded_String;
         function Read_Working return String is
           (Improve.Source.Working_Fingerprint
              (Root, Path, Settings.Maximum_Source_File_Bytes, Settings.Maximum_Source_Total_Bytes));
         procedure Check_Working (Work : S.Schema.Work_Item) is
            Candidate : Q.Candidates.Evidence;
            Epoch : aliased S.Candidate_Fence;
            Lease : S.Stored_Entity;
            package Id renames Q.Identities;
            Resource : constant String := "project-execution:" & Id.Canonical_Digest
              ([Id.Text_Value (T (Key.Quality_Database_Id)),
                Id.Number_Value (Interfaces.Unsigned_64 (Key.Quality_Project_Id)), Id.Text_Value (Root)]);
         begin
            Require (not Replace and then Base.Run_Id >= Work.Baseline_Assessment_Run
                     and then Base.Source_Id = Ada_Quality.Checks.Source_Fingerprint (Root),
                     "replacement requires a current assessment");
            S.Read_Candidate (DB, T (Work.Work_Id), Candidate, Status, Epoch'Access);
            Check;
            Require (Candidate.Candidate_Id = Working_Replan.Candidate
                     and then Candidate.Native.Task_Id = Working_Replan.Task_Id
                     and then Candidate.Native.Workspace_Id = Working_Replan.Space
                     and then Candidate.Native.Generation = 1 and then Length (Candidate.Qualification_Digest) = 0
                     and then Length (Candidate.Integration_Operation) = 0, "unauthorized candidate");
            S.Read (DB, "lease:" & Resource, Lease, Status);
            Check;
            Require (Interfaces.Unsigned_64'Value (T (Lease.Payload)) <= Clock,
                     "candidate lease remains active until " & T (Lease.Payload));
            Replacement := Work;
            Replace := True;
         end Check_Working;
         procedure Reconcile is
            Current : constant String := Ada_Quality.Checks.Source_Fingerprint (Root);
            Rows : S.Entity_Vectors.Vector;
            Work : S.Schema.Work_Item;
         begin
            Require (Q.Production.Hex (Current, 16) and then Q.Production.Hex (T (Base.Source_Id), 16)
                     and then A.Pending (Root), "missing audit source evidence");
            S.List (DB, S.Work_Item_Record, Rows, 100_000, Status);
            Check;
            Require (Natural (Rows.Length) < 100_000, "incomplete audit work scan");
            for Row of Rows loop
               if not Row.Terminal and then T (Row.State) in "AWAITING_APPROVAL" | "PUBLISHABLE" | "QUEUED"
                 | "CANDIDATE_VERIFYING" | "BLOCKED"
               then
                  S.Decoding.Decode_Work (Row, Work, Status);
                  Check;
                  --  The compact row may contain only a marker for retained findings.
                  if Q.Identities.Equal (Work.Project, Key) then
                     S.Decoding.Read_Work (DB, T (Row.Entity_Key), Work, Status);
                     Check;
                  end if;
                  if Replan_Only and then Q.Identities.Equal (Work.Project, Key)
                    and then Repair_Recovery.Working_Audit (Work)
                  then
                     Check_Working (Work);
                  elsif Replan_Only and then not (Q.Identities.Equal (Work.Project, Key)
                                              and then Audit_Scope.Verified_Audit (Work)) then
                     null;
                  elsif Q.Identities.Equal (Work.Project, Key) and then Audit_Scope.Archive_Subject (Work) then
                     Require (Replan_Only or else not Audit_Scope.Verified_Audit (Work),
                              "verified audit requires scoped replanning");
                     Require (not Replace, "multiple stale audits");
                     if Base.Run_Id > Work.Baseline_Assessment_Run and then Base.Source_Id = Current
                       and then Work.Planned_Source_Fingerprint /= Current
                     then
                        Replacement := Work;
                        Replace := True;
                     end if;
                  elsif T (Row.State) = "QUEUED" and then Q.Identities.Equal (Work.Project, Key)
                    and then Work.Finding_Identities = Audit_Scope.Reference
                    and then Repair_Recovery.Obsolete (Work, Base, Current)
                  then
                     declare
                        Limits : constant Improve.Storage.Persistence_Limits :=
                          Improve.Operations.Storage_Limits (Settings);
                        Prior : Improve.Model.Plan_Revision;
                     begin
                        Improve.Storage.Open (State, Path, False, Limits);
                        Prior := Improve.Storage.Load (State, T (Work.Improve_Plan_Id), Work.Improve_Revision, Limits);
                        Improve.Storage.Close (State);
                        Repair_Recovery.Reconcile (DB, Work, Prior, Base, Path, Limits, Owner, Fence);
                        Ada.Text_IO.Put_Line ("Superseded unstarted audit " & T (Work.Work_Id));
                     end;
                  elsif Audit_Scope.Obsolete (Work, Key, Base.Run_Id, T (Base.Source_Id), Current) then
                     Require (Ada_Quality.Checks.Source_Fingerprint (Root) = Current, "source changed during scan");
                     S.Transition_Work
                       (DB, T (Work.Work_Id), Work.State, Q.Model.Superseded,
                        "event:" & T (Work.Work_Id) & ":audit-superseded",
                        "unpublished audit baseline superseded",
                        "assessment=" & Base.Run_Id'Image & " baseline=" & T (Base.Source_Id) & " source=" & Current,
                        Status);
                     Check;
                     Ada.Text_IO.Put_Line ("Superseded unpublished audit " & T (Work.Improve_Plan_Id)
                                           & " revision" & Work.Improve_Revision'Image);
                  end if;
               end if;
            end loop;
         end Reconcile;
         procedure Prepare (Plan_Id : out Unbounded_String; Revision : out Positive) is
            Binding : constant Improve.Source_Bindings.Snapshot :=
              Improve.Source_Bindings.Capture (Root, Path, T (Base.Source_Id),
                                               Improve.Config.Evidence_Limits_Of (Settings));
            Draft : constant Improve.Model.Plan_Revision := Improve.Planner.Generate
              (Selected, Improve.Model.Finding_Vectors.Empty_Vector, Improve.Operations.Planning_Policy (Settings),
               T (Binding.Working_Source), T (Binding.Native_Source), T (Binding.Native_Project),
               T (Binding.Native_Policy));
            Saved : Improve.Storage.Save_Result;
         begin
            Require (Binding.Native_Project = Arg (4) and then Natural (Draft.Tasks.Length) = 1
                     and then A.Matches (Draft.Tasks.First_Element) and then A.Pending (Root), "audit scope differs");
            Improve.Model.Validate (Draft);
            if Replace and then Repair_Recovery.Working_Audit (Replacement) then
               Require (Binding.Working_Source = New_Working, "working source changed during planning");
            end if;
            Improve.Storage.Open
              (State, Path, Writable => True, Limits => Improve.Operations.Storage_Limits (Settings));
            Saved := Improve.Storage.Save (State, Draft, Improve.Operations.Storage_Limits (Settings));
            Improve.Storage.Close (State);
            Require (Saved.Plan.Fingerprint = Draft.Fingerprint and then Natural (Saved.Plan.Tasks.Length) = 1
                     and then A.Matches (Saved.Plan.Tasks.First_Element), "stored plan differs");
            Require (not Replan_Only or else Saved.Plan.Tasks.First_Element.Id /= Replacement.Improve_Task_Id,
                     "replacement audit would reuse the archived task identity");
            Plan_Id := Saved.Plan.Plan_Id;
            Revision := Saved.Plan.Revision;
         end Prepare;
         Prepared : Unbounded_String;
         Prepared_Revision : Positive := 1;
         procedure Generate (Plan_Id : out Unbounded_String; Revision : out Positive) is
         begin
            if Replace then
               Require (Length (Prepared) > 0, "missing replacement plan");
               Plan_Id := Prepared;
               Revision := Prepared_Revision;
            else
               Prepare (Plan_Id, Revision);
            end if;
         end Generate;
      begin
         Improve.Source.Close (Quality);
         S.Open (DB, T (Config.Coordinator_Database), True, Status, Require_Existing => True);
         Check;
         Require (S.Identity (DB) = Arg (5), "wrong coordinator");
         S.Acquire_Exclusive_Lease (DB, "active-coordinator", Owner, Clock, Clock + 900, Fence, Status);
         Check;
         Held := True;
         O.Read (DB, Key, Prefs, Status);
         Check;
         Require (O.Ready (Prefs) and then O.Native_Identity (Prefs) = Arg (4)
                  and then O.Mode (Prefs) >= Q.Config.Supervised
                  and then O.Effective (Prefs, Config.Production.Global_Mode, P.Initial_Maximum).Permissions
                    (P.Approve_Improve_Plan) /= P.Denied, "project policy refused planning");
         Reconcile;
         Require (not Replan_Only or else Replace, "verified audit needs a newer current assessment");
         if Ada_Quality.Checks.Source_Fingerprint (Root) = Base.Source_Id then
            if Replace then
               declare
                  Prior : Improve.Model.Plan_Revision;
                  Limits : constant Improve.Storage.Persistence_Limits := Improve.Operations.Storage_Limits (Settings);
               begin
                  Improve.Storage.Open (State, Path, False, Limits);
                  Prior := Improve.Storage.Load
                    (State, T (Replacement.Improve_Plan_Id), Replacement.Improve_Revision, Limits);
                  Improve.Storage.Close (State);
                  Require (Repair_Recovery.Bound (Replacement, Prior), "audit binding changed");
                  if Repair_Recovery.Working_Audit (Replacement) then
                     New_Working := To_Unbounded_String (Read_Working);
                     Require (Prior.Working_Source_Id /= New_Working, "working source is still current");
                  end if;
                  Prepare (Prepared, Prepared_Revision);
                  Repair_Recovery.Retire_Archived
                    (DB, Replacement, Prior, Base, Owner, Fence, T (New_Working), Read_Working'Access);
                  if Base.Run_Id = Replacement.Baseline_Assessment_Run then
                     --  Work and dispatch identities both include the registered
                     --  run. The archive event asks the driver for a new one.
                     S.Release_Lease (DB, "active-coordinator", Owner, Fence, Status);
                     Check;
                     Held := False;
                     S.Close (DB, Status);
                     Check;
                     Ada.Text_IO.Put_Line ("Archived audit awaiting a distinct registered assessment");
                     return;
                  end if;
               end;
            end if;
            I.Initialize (Planner, T (Config.Improve_Executable), T (Config.Improve_Config),
                          T (Config.Quality_Database), Path);
            Q.Planning.Generate_Or_Reconcile
              (DB, Planner, Key, Base.Run_Id, T (Base.Source_Id), T (Base.Policy_Id), Q.Model.Maintenance,
               GNAT.SHA256.Digest (A.Reference & T (Base.Evidence_Id) & Base.Run_Id'Image),
               Status, Generate'Access);
            Check;
            Ada.Text_IO.Put_Line ("Audit plan reconciled for assessment" & Base.Run_Id'Image);
         else
            Ada.Text_IO.Put_Line ("Waiting for a current Quality Manager assessment before audit planning");
         end if;
         S.Release_Lease (DB, "active-coordinator", Owner, Fence, Status);
         Check;
         Held := False;
         S.Close (DB, Status);
         Check;
      end;
   end Plan;
begin
   Require ((C.Argument_Count = 5 or else Replan_Only) and then Arg (4) = "PROJECT-DDC29E274AA8596A"
            and then Arg (5) = "a6a3cc32-de5e-4dc7-ab31-0839379645c5"
            and then GNAT.SHA256.Digest (Arg (3)) = "f27015a5c06fb252cfc805ae7bf2816b9181ede16eeaf85840ec9934c150c6f8"
            and then GNAT.SHA256.Digest (Read (Arg (1))) =
              "4bc86df4695734acba1df046b5f23ffb66b73760c96508a4b3fdfc593802b53b"
            and then GNAT.SHA256.Digest (Read (Arg (2))) =
              "1be8bca44fa393547f0ff440c0c54feefbcfe6318b43fce92588d76507754dc2", "wrong audit enrollment");
   if Q.Backlog.Enabled then
      declare
         Pending : constant Q.Backlog.Snapshot := Q.Backlog.Load;
      begin
         if Replan_Only then
            Require (Pending.Active (5), "audit is not active in the backlog");
         elsif not Pending.Audit and then (Q.Backlog.Pending_Work (Pending) or else not Pending.Findings.Is_Empty) then
            Ada.Text_IO.Put_Line ("New audit planning paused until earlier issues are verified");
            return;
         end if;
      end;
   end if;
   if A.Pending (Arg (3)) then
      Q.Config.Load_Production (Arg (1), "local-observe", Config, Status);
      Check;
      Q.Deployment.Evidence.Inspect
        (Config, Arg (2), Observed, Status, Wait_For_Quality => False, Status_Project => 5);
      if Status.Kind = Temporarily_Unavailable and then Diagnostic_Strings.To_String (Status.Upstream_Code)
        = "qm.quality.busy"
      then
         Ada.Text_IO.Put_Line ("Quality snapshot busy, deferring audit planning");
         return;
      end if;
      Check;
      Require (Q.Deployment.Accepted (Observed) and then Config.Production.Global_Mode = Q.Config.Supervised
               and then GNAT.SHA256.Digest (Read (T (Config.Improve_Config))) =
                 "8851b754f456588ed0af7f8bb96b34c44ad519f190bee7128aa4b5bd400d9ba4", "deployment differs");
      declare
         Runtime : constant String := Ada.Environment_Variables.Value ("XDG_RUNTIME_DIR", "");
      begin
         Require (Runtime /= "" and then Runtime (Runtime'First) = '/', "missing coordinator runtime");
         if not Repair_Locks.Try_Acquire (Coordinator, Runtime & "/quality-manager-coordinator.lock") then
            Ada.Text_IO.Put_Line ("Coordinator busy, deferring audit planning");
            return;
         end if;
      end;
      if A.Pending (Arg (3)) then Plan; end if;
   end if;
exception
   when Improve.Source.Snapshot_Busy =>
      Ada.Text_IO.Put_Line ("Quality snapshot busy, deferring audit planning");
   when E : others =>
      C.Set_Exit_Status (C.Failure);
      Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, Ada.Exceptions.Exception_Message (E));
      if Held then S.Release_Lease (DB, "active-coordinator", Owner, Fence, Status); end if;
      if S.Is_Open (DB) then S.Close (DB, Status); end if;
end QM_Audit_Plan;
