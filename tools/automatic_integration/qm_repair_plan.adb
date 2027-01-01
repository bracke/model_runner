with Quality_Manager.Backlog;
with Ada.Calendar.Conversions;
with Ada.Command_Line;
with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Exceptions;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada.Text_IO;
with Ada_Quality.Checks;
with Ada_Quality.Policy;
with Ada_Quality.Types;
with GNAT.SHA256;
with Interfaces;
with Improve.Config;
with Improve.Findings;
with Improve.Model;
with Improve.Operations;
with Improve.Planner;
with Improve.Source;
with Improve.Source_Bindings;
with Improve.Storage;
with Project_Tools.Files;
with Model_Runner.Errors;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Configuration_Records;
with Model_Runner.Framework.Records;
with Repair_Projects;
with Quality_Manager.Config;
with Quality_Manager.Candidates;
with Quality_Manager.Dispatch;
with Quality_Manager.Storage.Corrections;
with Quality_Manager.Deployment.Evidence;
with Quality_Manager.Identities;
with Quality_Manager.Integrations.Improve;
with Quality_Manager.Model;
with Quality_Manager.Planning;
with Quality_Manager.Policies;
with Quality_Manager.Project_Onboarding;
with Quality_Manager.Release_Artifacts;
with Quality_Manager.Release_Policy;
with Quality_Manager.Results; use Quality_Manager.Results;
with Quality_Manager.Storage.Decoding;
with Quality_Manager.Storage.Records;
with Quality_Manager.Storage.Schema;
with Repair_Authority;
with Repair_Locks;
with Repair_Recovery;
with Repair_Scope;

--  Authorize one explicitly enrolled low-risk campaign, never its parent portfolio plan.
procedure QM_Repair_Plan is
   package C renames Ada.Command_Line;
   package Q renames Quality_Manager;
   package S renames Q.Storage;
   package O renames Q.Project_Onboarding;
   package P renames Q.Policies;
   package M renames Q.Model;
   package IM renames Improve.Model;
   package A renames Q.Release_Artifacts;
   subtype Seconds is Interfaces.Unsigned_64;
   use type Seconds, P.Permission, Q.Config.Project_Mode, M.Workflow_Kind, M.Work_State;

   function T (V : Unbounded_String) return String renames To_String;
   function B (V : String) return Unbounded_String renames To_Unbounded_String;
   function Arg (N : Positive) return String renames C.Argument;
   Recover_Publication : constant Boolean := C.Argument_Count = 6 and then Arg (4) = "--replan-published";
   Replan_Only : constant Boolean := Recover_Publication or else
     (C.Argument_Count = 6 and then Arg (4) = "--replan-verified");
   function Read (Path : String) return String renames Q.Release_Policy.Read_Regular_File;
   function Hash (Value : String) return String is (GNAT.SHA256.Digest (Value));
   function Clock return Seconds is (Seconds (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock)));
   Operator : constant String := "87bea2221843aeb03a0b1c404b289bc1cc62776dda803f37163ac7793cf8b298";
   Issuer : constant String := "a6a3cc32-de5e-4dc7-ab31-0839379645c5";
   Owner : constant String := "low-risk-repair" & Clock'Image;
   Config : Q.Config.Settings;
   Observed : Q.Deployment.Observation;
   DB : S.Store;
   Quality : Improve.Source.Repository;
   State : Improve.Storage.Store;
   Status : Operation_Result;
   Fence : Seconds := 0;
   Held : Boolean := False;
   Coordinator : Repair_Locks.Guard;
   procedure Require (OK : Boolean; Why : String) is
   begin
      if not OK then raise Program_Error with Why; end if;
   end Require;
   procedure Check is
   begin
      Require (Status.Kind = Success, Message (Status));
   end Check;


   procedure Defer_Snapshot is
   begin
      --  ExecCondition skips this pass before any lease or grant.
      --  The recurring assessment handoff schedules a fresh pass.
      Ada.Text_IO.Put_Line ("Quality snapshot busy, deferring " & Arg (3) & " until the next planning pass");
      C.Set_Exit_Status (75);
   end Defer_Snapshot;

   function Missing_Candidate (W : S.Schema.Work_Item) return Boolean is
      Row : S.Stored_Entity;
   begin
      if W.State /= M.Blocked then return False; end if;
      S.Read (DB, "candidate:" & T (W.Work_Id), Row, Status);
      if Status.Kind = Not_Found then return True; end if;
      Check;
      return False;
   end Missing_Candidate;

   function Attempt_Base (W : S.Schema.Work_Item) return Natural is
      Mapping : S.Schema.Dispatch;
      Op : Q.Identities.Operation_Id;
      Next : Positive;
      Batch : constant Positive := Config.Remediation_Attempts;
      Evidence : Q.Candidates.Evidence;
      Prior : aliased S.Candidate_Fence;
   begin
      if W.State not in M.Needs_Intervention | M.Queued | M.Blocked | M.Awaiting_Candidate |
        M.Candidate_Assessing | M.Candidate_Verifying | M.Candidate_Qualified | M.Awaiting_Integration |
        M.Awaiting_Assessment | M.Verifying
      then return 0; end if;
      S.Decoding.Read_Active_Dispatch (DB, T (W.Global_Remediation), Mapping, Status);
      Check;
      Require (Mapping.Work_Id = W.Work_Id, "attempt dispatch changed");
      Q.Dispatch.Next_Execution_Attempt (DB, T (Mapping.Dispatch_Id), Next, Op, Status);
      Check;
      if Missing_Candidate (W) then
         Require (Next > 1 and then (Next - 1) mod Batch /= 0, "no remaining native attempt in approved batch");
      elsif W.State in M.Needs_Intervention | M.Blocked then
         S.Read_Candidate (DB, T (W.Work_Id), Evidence, Status, Prior'Access);
         Check;
         if W.State = M.Needs_Intervention then
            Require (S.Corrections.Renewable (Prior) and then Next > 1 and then (Next - 1) mod Batch = 0,
                     "campaign requires review");
         else
            Require (S.Corrections.Pending (Prior), "campaign blocked without correction intent");
         end if;
      end if;
      --  Queued work needs the next attempt. An active candidate belongs
      --  to the batch that produced it, even at the last attempt.
      if W.State not in M.Queued | M.Blocked | M.Needs_Intervention then
         Require (Next > 1, "candidate has no completed attempt");
         Next := Next - 1;
      end if;
      return ((Next - 1) / Batch) * Batch;
   end Attempt_Base;

   procedure Delegate (W : S.Schema.Work_Item; Plan : IM.Plan_Revision) is
      Start : constant Seconds := Clock;
      Stop : constant Seconds := Start + 18_000;
      Content : constant String := IM.Plan_Content_Fingerprint (Plan);
      Base : constant Natural := Attempt_Base (W);
      Data : constant String := "{""schema_version"":1,""kind"":""low-risk-repair-v1"",""work"":""" & T (W.Work_Id)
        & """,""content_sha256"":""" & Content & """,""task"":""" & T (W.Improve_Task_Id)
        & """,""policy"":""" & T (W.Effective_Policy_Digest) & """,""maximum_attempts"":"
        & Config.Remediation_Attempts'Image
        & (if Base = 0 then "" else ",""attempt_base"":" & Base'Image)
        & ",""issued"":" & Start'Image & ",""expires"":" & Stop'Image & "}";
      Grant : S.Schema.Approval;
   begin
      Require (Plan.Project.Path = Arg (3) and then Repair_Recovery.Bound (W, Plan), "campaign binding differs");
      if W.State not in M.Awaiting_Assessment | M.Verifying then
         if Ada_Quality.Checks.Source_Fingerprint (Arg (3)) /= W.Planned_Source_Fingerprint then
            Ada.Text_IO.Put_Line ("Waiting for a current assessment of " & Arg (3));
            return;
         end if;
      end if;
      if Base > 0 then
         Ada.Text_IO.Put_Line ("Authorizing repair attempts" & Positive'Image (Base + 1)
                               & " through" & Positive'Image (Base + Config.Remediation_Attempts));
      end if;
      Require (not Replan_Only, "archive replay cannot sign");
      A.Write_Signed (Arg (6), Arg (4), Operator, Data, Status);
      Check;
      A.Verify_Exact (Arg (6), Arg (5), Operator, Hash (Data), Status);
      Check;
      if W.State in M.Awaiting_Approval | M.Publishable | M.Publishing | M.Published then
         S.Decoding.Find_Approval_For_Work (DB, W, Start, Grant, Status);
         if Status.Kind in Not_Found | Authorization_Required then
            Grant := (B (Hash (Data)), W.Project, Plan.Plan_Id, Plan.Revision, B (Content), B ("publish"),
                      W.Effective_Policy_Digest, B (Operator), Start, Stop);
            S.Records.Save (DB, Grant, Status);
         end if;
         Check;
      end if;
      Ada.Text_IO.Put_Line ("Signed repair grant for " & T (W.Improve_Task_Id) & " "
                            & T (Plan.Findings.First_Element.Relative_Path) & " work=" & T (W.Work_Id)
                            & " state=" & W.State'Image & " assessment=" & W.Baseline_Assessment_Run'Image);
   end Delegate;

   --  Reuse the fresh assessment instead of loading the entire database
   --  twice while other projects wait for the coordinator lock.
   function Waiting_For_Assessment (Assessed, Current : String; Run : Natural) return Boolean is
      Root : constant String := Arg (3);
      Rows : S.Entity_Vectors.Vector;
      Work : S.Schema.Work_Item;
      Pending : Boolean := False;
   begin
      if Assessed = Current then return False; end if;
      Ada.Text_IO.Put_Line ("Assessment mismatch project=" & Root & " run=" & Run'Image
                            & " assessed_source=" & Assessed & " current_source=" & Current);
      S.Open (DB, T (Config.Coordinator_Database), False, Status, Require_Existing => True);
      Check;
      Require (S.Identity (DB) = Issuer, "wrong coordinator");
      S.List (DB, S.Work_Item_Record, Rows, 100_000, Status);
      Check;
      Require (Natural (Rows.Length) < 100_000, "incomplete work scan");
      for Row of Rows loop
         if not Row.Terminal then
            S.Decoding.Decode_Work (Row, Work, Status);
            Check;
            if Work.Project.Canonical_Path = Root and then Repair_Recovery.Needs_Inspection (Work, Current) then
               Pending := True;
               exit;
            end if;
         end if;
      end loop;
      S.Close (DB, Status);
      Check;
      return not Pending;
   end Waiting_For_Assessment;

   package Queue renames Quality_Manager.Backlog;
   Filter : constant Boolean := C.Argument_Count = 6 and then Queue.Enabled;
   Known : Queue.Snapshot;

   procedure Choose is
      Live_Campaign : Boolean := False;
      function Existing (Finding : IM.Finding_Reference) return Boolean is
        (not Filter or else Queue.May_Repair
           (Known, Finding.Project_Id, Queue.Key_Of
              (Finding.Project_Id, Ada_Quality.Types.Image (Finding.Indicator),
               (if Finding.Indicator_Level then T (Finding.Rule) else IM.Finding_Key (Finding)))));
      Root : constant String := Arg (3);
      Settings : constant Improve.Config.Settings := Improve.Config.Load (T (Config.Improve_Config));
      Limits : constant Improve.Storage.Persistence_Limits := Improve.Operations.Storage_Limits (Settings);
      Path : constant String := T (Config.Improve_State);
      Project : IM.Project_Reference;
      Planner : Q.Integrations.Improve.Adapter;
      Prefs : O.Snapshot;
      Rows : S.Entity_Vectors.Vector;
      Work : S.Schema.Work_Item;
      function Preflight_Event (Suffix : String) return Boolean is
         Event : S.Stored_Entity;
      begin
         S.Read (DB, "event:" & T (Work.Work_Id) & Suffix, Event, Status);
         if Status.Kind = Not_Found then return False; end if;
         Check;
         return True;
      end Preflight_Event;
      procedure Scan is
      begin
         S.List (DB, S.Work_Item_Record, Rows, 100_000, Status);
         Check;
         Require (Natural (Rows.Length) < 100_000, "incomplete work scan");
      end Scan;
   begin
      begin
         Improve.Source.Open (Quality, T (Config.Quality_Database), Improve.Operations.Quality_Load_Limits (Settings),
                              Settings.Maximum_Quality_Database_Bytes, Report_Busy => C.Argument_Count = 6);
      exception
         when Improve.Source.Snapshot_Busy =>
            Defer_Snapshot;
            return;
      end;
      Project := Improve.Source.Resolve_Project (Quality, Root);
      Require (Project.Path = Root and then Project.Id = Repair_Authority.Project_Number (Root)
               and then Project.Database_Id = Config.Quality_Database, "project mismatch");
      declare
         Selected : constant Improve.Source.Selection :=
           Improve.Source.Select_Assessment (Quality, Project, 0, Settings.Maximum_Assessment_Bytes);
         Base : IM.Assessment_Baseline renames Selected.Baseline;
         Key : constant Q.Identities.Project_Key :=
           (B ("1ecaec9d-6f6d-4322-908e-d5440cc4dda4"), Project.Id, Project.Path);
         Findings : constant IM.Finding_Vectors.Vector := Improve.Findings.Normalize
           (Selected, Improve.Config.Quality_Severity (Settings.Minimum_Severity), Settings.Allow_Investigation_Tasks,
            Settings.Maximum_Assessment_Findings, Settings.Maximum_Normalized_Finding_Bytes);
         One : IM.Finding_Vectors.Vector;
         Replacement : Boolean := False;
         Policy : Improve.Planner.Policy := Improve.Operations.Planning_Policy (Settings);
         Effective : P.Policy_Set;
         Saved : Improve.Storage.Save_Result;
         function Enrolled_Roots return String is
            package F renames Model_Runner.Framework;
            Store : F.Stores.Store;
            State : F.Records.Item;
            Result : Model_Runner.Errors.Error_Info;
         begin
            if Project.Id /= 1 then return ""; end if;
            F.Stores.Open_To_Read (Store, Root, Result);
            Require (Model_Runner.Errors.Is_Ok (Result), "native project unavailable");
            F.Configuration_Records.Read (Store, State, Result);
            F.Stores.Close (Store);
            Require (Model_Runner.Errors.Is_Ok (Result), "native repair permissions unavailable");
            return F.Records.Get (State, "map.permission.kind.phase12_source_repair.write_source");
         end Enrolled_Roots;
         Roots : constant String := Enrolled_Roots;
         function Permitted (Finding : IM.Finding_Reference) return Boolean is
           ((not Repair_Scope.Documentary (Finding) or else Effective.Permissions (P.Modify_Public_API) /= P.Denied)
            and then (Project.Id /= 1 or else Repair_Projects.Includes_Unit (Roots, T (Finding.Relative_Path)))
            and then (Project.Id not in 1 | 2 | 5
                      or else Effective.Permissions (P.Modify_Quality_Infrastructure) /= P.Denied));

         Eligible, Restricted, Unscoped, Contextual, Outside, Unconfirmed : Natural := 0;
         Current : Ada_Quality.Checks.Source_Analysis;

         --  A signed assessment can predate a detector fix. Never ask the model to
         --  change a unit for a diagnostic that the current scanner cannot reproduce.
         procedure Recheck_Sources is
            Paths : IM.UString_Vectors.Vector;
            Policy : constant Ada_Quality.Policy.Load_Result := Ada_Quality.Policy.Load (T (Config.Quality_Policy));
         begin
            Require (Policy.Success and then Ada_Quality.Policy.Fingerprint (Policy.Value) = Base.Policy_Id,
                     "source recheck policy differs");
            for F of Findings loop
               if Existing (F) and then Repair_Scope.Eligible (F) and then not Repair_Scope.Documentary (F)
                 and then not Paths.Contains (F.Relative_Path)
               then
                  Paths.Append (F.Relative_Path);
               end if;
            end loop;
            if not Paths.Is_Empty then
               declare
                  Files : constant Project_Tools.Files.Path_List := [for I in 1 .. Paths.Last_Index => Paths (I)];
               begin
                  Current := Ada_Quality.Checks.Analyze_Changed_Sources (Root, Files, Policy.Value);
               end;
            end if;
         end Recheck_Sources;

         function Confirmed (F : IM.Finding_Reference) return Boolean is
            use type Ada_Quality.Types.Indicator_Id;
         begin
            return Project.Id /= 1 or else Repair_Scope.Documentary (F) or else
              (for some Hit of Current.Findings =>
                 Hit.Indicator = F.Indicator and then Hit.Relative_Path = F.Relative_Path
                 and then Hit.Fingerprint = F.Fingerprint);
         end Confirmed;
         procedure Report_Prerequisites is
            package AQ renames Ada_Quality.Types;
            use type AQ.Execution_Status, AQ.Compliance_Status;
         begin
            for Result of Selected.Assessment.Results loop
               if Result.Applicable and then Result.Indicator in AQ.BLD_01 .. AQ.BLD_04 | AQ.DEP_01 .. AQ.DEP_03
                 and then (Result.Execution /= AQ.Succeeded or else Result.Compliance /= AQ.Pass)
               then
                  Ada.Text_IO.Put_Line
                    ("Assessment" & Base.Run_Id'Image & " " & AQ.Image (Result.Indicator) & " "
                     & Result.Execution'Image & " " & Result.Compliance'Image
                     & (case Result.Indicator is
                           when AQ.DEP_01 | AQ.DEP_03 => " inspect resolved dependencies and Alire lock evidence",
                           when AQ.DEP_02 => " review release manifest pins",
                           when AQ.BLD_04 => " check the registered toolchain",
                           when others => " review the compiler diagnostics before changing build settings"));
               end if;
            end loop;
         end Report_Prerequisites;
      begin
         Improve.Source.Close (Quality);
         if C.Argument_Count = 6 and then Waiting_For_Assessment
           (T (Base.Source_Id), Ada_Quality.Checks.Source_Fingerprint (Root), Base.Run_Id)
         then
            Ada.Text_IO.Put_Line ("Waiting for a current assessment of " & Root);
            return;
         end if;
         S.Open (DB, T (Config.Coordinator_Database), C.Argument_Count = 6, Status, Require_Existing => True);
         Check;
         Require (S.Identity (DB) = Issuer, "wrong coordinator");
         if C.Argument_Count = 6 then
            S.Acquire_Exclusive_Lease (DB, "active-coordinator", Owner, Clock, Clock + 900, Fence, Status);
            Check;
            Held := True;
         end if;
         O.Read (DB, Key, Prefs, Status);
         Check;
         Effective := O.Effective (Prefs, Config.Production.Global_Mode, P.Initial_Maximum);
         Report_Prerequisites;
         if Project.Id = 1 then Recheck_Sources; end if;
         for Finding of Findings loop
            if not Existing (Finding) then
               null;
            elsif Finding.Indicator_Level or else Length (Finding.Relative_Path) = 0 then
               declare
                  File : constant String := Improve.Planner.Investigation_File (Root, Finding);
               begin
                  if File = "" then
                     Unscoped := Unscoped + 1;
                  else
                     Contextual := Contextual + 1;
                     Ada.Text_IO.Put_Line
                       ("Assessment" & Base.Run_Id'Image & " " & Ada_Quality.Types.Image (Finding.Indicator)
                        & " read-only investigation context " & File);
                  end if;
               end;
            elsif not Repair_Scope.Eligible (Finding) then
               Outside := Outside + 1;
            elsif not Permitted (Finding) then
               Restricted := Restricted + 1;
            elsif not Confirmed (Finding) then
               Unconfirmed := Unconfirmed + 1;
            else
               Eligible := Eligible + 1;
               if One.Is_Empty or else
                 (Repair_Scope.Documentary (Finding) and then not Repair_Scope.Documentary (One.First_Element))
               then
                  One.Clear;
                  One.Append (Finding);
               end if;
            end if;
         end loop;
         Ada.Text_IO.Put_Line
           ("Assessment" & Base.Run_Id'Image & " eligible" & Eligible'Image & ", protected" & Restricted'Image
            & ", investigation files" & Contextual'Image & ", without file" & Unscoped'Image
            & ", outside repair scope" & Outside'Image
            & ", not reproduced" & Unconfirmed'Image);
         if C.Argument_Count = 3 then
            Ada.Text_IO.Put_Line (if One.Is_Empty then "No low-risk work" else T (One.First_Element.Relative_Path));
            Scan;
            for Row of Rows loop
               S.Decoding.Decode_Work (Row, Work, Status);
               Check;
               if not Row.Terminal and then Q.Identities.Equal (Key, Work.Project) and then Work.Origin = M.Campaign
               then
                  Ada.Text_IO.Put_Line
                    ("Pending " & Work.State'Image & " baseline" & Work.Baseline_Assessment_Run'Image
                     & " source " & T (Work.Planned_Source_Fingerprint) & " current " & T (Base.Source_Id));
               end if;
            end loop;
            return;
         end if;

         Require (O.Ready (Prefs) and then O.Native_Identity (Prefs) = Repair_Authority.Native_Id (Root)
                  and then O.Mode (Prefs) >= Q.Config.Supervised
                  and then Effective.Permissions (P.Approve_Improve_Plan) /= P.Denied
                  and then Effective.Permissions (P.Publish_Approved_Remediation) = P.Allowed
                  and then Effective.Permissions (P.Execute_Isolated_Changes) /= P.Denied,
                  "project policy refused repair");
         Scan;
         --  Never start a second campaign over an existing dispatch or reset its budget.
         for Row of Rows loop
            S.Decoding.Decode_Work (Row, Work, Status);
            Check;
            if not Row.Terminal and then Work.Origin = M.Campaign then Live_Campaign := True; end if;
            if Work.State = M.Superseded and then Work.Origin = M.Campaign
              and then Q.Identities.Equal (Key, Work.Project) and then Work.Baseline_Assessment_Run = Base.Run_Id
              and then Preflight_Event (":model-enrolled")
            then
               Ada.Text_IO.Put_Line ("Waiting for a current assessment after native model enrollment");
               return;
            end if;
            if Q.Identities.Equal (Key, Work.Project) and then Work.Origin = M.Campaign
              and then (not Row.Terminal or else
                          (Work.State /= M.Superseded and then Work.Planned_Source_Fingerprint = Base.Source_Id))
            then
               Require (not Row.Terminal and then Work.State /= M.Integration_Recovery,
                        "campaign requires review");
               if Recover_Publication then
                  Require (Repair_Recovery.Reused_Publication (Work) and then Base.Run_Id = Work.Baseline_Assessment_Run
                           and then Base.Source_Id = Work.Planned_Source_Fingerprint,
                           "different published replacement");
               elsif Replan_Only then
                  Require (Repair_Recovery.Verified_Summary (Work)
                           and then Base.Run_Id > Work.Baseline_Assessment_Run
                           and then Base.Source_Id /= Work.Planned_Source_Fingerprint
                           and then Base.Source_Id = Ada_Quality.Checks.Source_Fingerprint (Root),
                           "verified Summary needs a newer current assessment");
               end if;
               Improve.Storage.Open (State, Path, False, Limits);
               Saved.Plan := Improve.Storage.Load (State, T (Work.Improve_Plan_Id), Work.Improve_Revision, Limits);
               Improve.Storage.Close (State);
               if Recover_Publication or else (Project.Id = 2 and then Work.State in M.Candidate_Verifying | M.Blocked
                 and then (Work.Baseline_Assessment_Run = 79
                           or else (Replan_Only and then Repair_Recovery.Verified_Summary (Work)))
                 and then Base.Run_Id > Work.Baseline_Assessment_Run
                 and then Work.Planned_Source_Fingerprint /= Base.Source_Id)
               then
                  --  The approval covers only the archived candidate. Replan
                  --  its exact finding, never the default highest ranked one.
                  Require (Repair_Recovery.Bound (Work, Saved.Plan), "archived plan no longer bound");
                  if Recover_Publication then
                     Repair_Recovery.Reconcile
                       (DB, Work, Saved.Plan, Base, Path, Limits, Owner, Fence,
                        Recover_Publication => True, Inspect_Only => True);
                  end if;
                  One.Clear;
                  for Finding of Findings loop
                     if Existing (Finding) and then Repair_Scope.Eligible (Finding)
                       and then Permitted (Finding) and then Confirmed (Finding)
                       and then Finding.Relative_Path = "src/ada_quality_summary-criteria.adb"
                       and then IM.Finding_Key (Finding) = IM.Finding_Key (Saved.Plan.Findings.First_Element)
                     then
                        One.Append (Finding);
                     end if;
                  end loop;
                  Require (Natural (One.Length) = 1, "archived finding not uniquely reproduced");
                  for Other of Rows loop
                     if not Other.Terminal and then Other.Entity_Key /= Work.Work_Id then
                        declare
                           Related : S.Schema.Work_Item;
                        begin
                           S.Decoding.Decode_Work (Other, Related, Status);
                           Check;
                           Require (Related.Origin /= M.Campaign or else not Q.Identities.Equal (Key, Related.Project),
                                    "another campaign owns this project");
                        end;
                     end if;
                  end loop;
                  Replacement := True;
                  exit;
               elsif Repair_Recovery.Stale_Verification (Work, T (Base.Source_Id)) then
                  Ada.Text_IO.Put_Line ("Stale campaign " & T (Work.Work_Id) & " prior assessment" &
                    Work.Baseline_Assessment_Run'Image & " latest" & Base.Run_Id'Image &
                    " retained pending authorized replacement");
                  return;
               elsif Work.State = M.Executing or else
                 (Work.State = M.Queued and then Preflight_Event (":preflight-aborted"))
               then
                  Repair_Recovery.Reconcile (DB, Work, Saved.Plan, Base, Path, Limits, Owner, Fence);
                  Ada.Text_IO.Put_Line ("Reconciled rejected native preflight for " & T (Work.Work_Id));
                  return;
               elsif Work.Baseline_Assessment_Run < Base.Run_Id
                 and then (Work.State in M.Awaiting_Approval | M.Publishable | M.Published
                           or else (Work.State in M.Queued | M.Blocked
                                    and then Work.Planned_Source_Fingerprint /= Base.Source_Id))
               then
                  if Ada_Quality.Checks.Source_Fingerprint (Root) /= Base.Source_Id then
                     Ada.Text_IO.Put_Line ("Waiting for a current assessment before replacing " & T (Work.Work_Id));
                     return;
                  end if;
                  Repair_Recovery.Reconcile (DB, Work, Saved.Plan, Base, Path, Limits, Owner, Fence);
                  Ada.Text_IO.Put_Line
                    ("Superseded " & T (Work.Work_Id) & " assessment" & Work.Baseline_Assessment_Run'Image
                     & " replaced by" & Base.Run_Id'Image);
               else
                  if Work.State not in M.Awaiting_Assessment | M.Verifying then
                     Require (Work.Baseline_Assessment_Run = Base.Run_Id, "pending campaign baseline changed");
                     Require (Repair_Scope.Selected (Saved.Plan), "pending campaign outside repair scope");
                     --  A newly eligible, higher priority finding must not displace a bound repair.
                     Require
                       ((for some F of Findings =>
                           Repair_Scope.Eligible (F) and then Permitted (F) and then Confirmed (F)
                           and then IM.Finding_Key (F) = IM.Finding_Key (Saved.Plan.Findings.First_Element)),
                        "pending campaign finding absent or no longer permitted");
                  end if;
                  if Missing_Candidate (Work) then
                     Repair_Recovery.Reconcile
                       (DB, Work, Saved.Plan, Base, Path, Limits, Owner, Fence, Inspect_Only => True);
                  end if;
                  Delegate (Work, Saved.Plan);
                  if (Work.State = M.Queued or else Missing_Candidate (Work))
                    and then Ada.Directories.Exists (Arg (6) & ".sig")
                  then
                     Repair_Recovery.Reconcile
                       (DB, Work, Saved.Plan, Base, Path, Limits, Owner, Fence,
                        Arg (6), Arg (5), Config.Remediation_Attempts);
                  end if;
                  return;
               end if;
            end if;
         end loop;
         Require (not Replan_Only or else Replacement, "no verified Summary awaiting replacement");
         if Filter and then not Replacement and then (Live_Campaign or else Queue.Pending_Work (Known)) then
            Ada.Text_IO.Put_Line ("New campaigns paused until existing work is verified");
            return;
         end if;
         if Ada_Quality.Checks.Source_Fingerprint (Root) /= Base.Source_Id then
            Ada.Text_IO.Put_Line ("Waiting for a current assessment of " & Root);
            return;
         elsif One.Is_Empty then
            Ada.Text_IO.Put_Line ("No eligible finding under current policy for " & Root);
            return;
         end if;
         Policy.Allow_Investigation := False;
         Require (Policy.Require_Review, "review policy changed");
         declare
            Binding : constant Improve.Source_Bindings.Snapshot :=
              Improve.Source_Bindings.Capture (Root, Path, T (Base.Source_Id),
                                               Improve.Config.Evidence_Limits_Of (Settings));
            Draft : constant IM.Plan_Revision := Improve.Planner.Generate
              (Selected, One, Policy, T (Binding.Working_Source), T (Binding.Native_Source),
               T (Binding.Native_Project), T (Binding.Native_Policy));
            Previous : constant IM.Plan_Revision := Saved.Plan;
         begin
            Require (Repair_Scope.Selected (Draft) and then Binding.Native_Project = Repair_Authority.Native_Id (Root),
                     "plan exceeds enrolled scope");
            Improve.Storage.Open (State, Path, True, Limits);
            Saved := Improve.Storage.Save (State, Draft, Limits);
            Improve.Storage.Close (State);
            Require (Draft.Fingerprint = Saved.Plan.Fingerprint, "unexpected stored plan");
            if Replacement then
               Require (not Replan_Only or else Saved.Plan.Tasks.First_Element.Id /= Previous.Tasks.First_Element.Id,
                        "replacement repair would reuse the archived task identity");
               Require (IM.Finding_Key (Saved.Plan.Findings.First_Element) =
                          IM.Finding_Key (Previous.Findings.First_Element), "different replacement finding");
               if Recover_Publication then
                  Repair_Recovery.Reconcile
                    (DB, Work, Previous, Base, Path, Limits, Owner, Fence, Recover_Publication => True);
               else
                  Repair_Recovery.Retire_Archived (DB, Work, Previous, Base, Owner, Fence);
               end if;
            end if;
         end;
         if Recover_Publication then
            --  Work IDs bind assessment and finding. The prior ID is immutable
            --  even after supersession. Leave the new identity for a fresh run.
            Ada.Text_IO.Put_Line ("Unstarted publication superseded. Waiting for a newer assessment.");
            return;
         end if;
         Q.Integrations.Improve.Initialize (Planner, T (Config.Improve_Executable), T (Config.Improve_Config),
                                           T (Config.Quality_Database), Path);
         Q.Planning.Reconcile_Repair
           (DB, Planner, Key, Base.Run_Id, T (Base.Source_Id), T (Base.Policy_Id), T (Saved.Plan.Plan_Id),
            IM.Plan_Content_Fingerprint (Saved.Plan), T (Saved.Plan.Tasks.First_Element.Id),
            Saved.Plan.Revision, Status);
         Check;
         Scan;
         for Row of Rows loop
            S.Decoding.Decode_Work (Row, Work, Status);
            Check;
            if Work.Origin = M.Campaign and then Q.Identities.Equal (Key, Work.Project)
              and then Work.Improve_Plan_Id = Saved.Plan.Plan_Id and then Work.Improve_Revision = Saved.Plan.Revision
              and then Work.State = M.Awaiting_Approval and then not Row.Terminal
            then
               if Replan_Only then
                  Ada.Text_IO.Put_Line ("Replacement awaiting approval " & T (Work.Work_Id));
               else
                  Delegate (Work, Saved.Plan);
               end if;
               return;
            end if;
         end loop;
         raise Program_Error with "campaign not retained";
      end;
   end Choose;
begin
   Require (C.Argument_Count in 3 | 6 and then Repair_Authority.Project_Number (Arg (3)) > 0
            and then Hash (Read (Arg (1))) = "4bc86df4695734acba1df046b5f23ffb66b73760c96508a4b3fdfc593802b53b"
            and then Hash (Read (Arg (2))) = "1be8bca44fa393547f0ff440c0c54feefbcfe6318b43fce92588d76507754dc2",
            "wrong repair deployment");
   Require (not Replan_Only or else (Filter and then Repair_Authority.Project_Number (Arg (3)) = 2
            and then Arg (5) = "-" and then Arg (6) = "-"), "expected keyless Summary replan");
   Q.Config.Load_Production (Arg (1), "local-observe", Config, Status);
   Check;
   Require (Hash (Read (T (Config.Improve_Config))) =
              "8851b754f456588ed0af7f8bb96b34c44ad519f190bee7128aa4b5bd400d9ba4", "planning policy changed");
   if C.Argument_Count = 6 then
      if Filter then
         Known := Queue.Load;
         if not Queue.May_Inspect (Known, Repair_Authority.Project_Number (Arg (3))) then
            Ada.Text_IO.Put_Line ("Repair discovery paused for " & Arg (3) & " while earlier issues remain");
            C.Set_Exit_Status (75);
            return;
         end if;
         --  The automatic assessment stage refreshed this snapshot. Only
         --  decline stale discovery here. A positive match still needs the
         --  independent inspection and a fresh selection under the lock.
         declare
            Id : constant Queue.Project := Repair_Authority.Project_Number (Arg (3));
            Current : constant String := Ada_Quality.Checks.Source_Fingerprint (Arg (3));
            Runtime : constant String := Ada.Environment_Variables.Value ("XDG_RUNTIME_DIR", "");
            Probe : Repair_Locks.Guard;
         begin
            if Repair_Recovery.Stale_Assessment (Known, Id, Current) then
               Require (Runtime /= "" and then Runtime (Runtime'First) = '/', "missing coordinator runtime");
               if not Repair_Locks.Try_Acquire (Probe, Runtime & "/quality-manager-coordinator.lock") then
                  Ada.Text_IO.Put_Line ("Coordinator busy before assessment check for " & Arg (3));
                  C.Set_Exit_Status (75);
                  return;
               end if;
               if Waiting_For_Assessment (Known.Assessed (Id), Current, Known.Latest (Id)) then
                  Ada.Text_IO.Put_Line ("Waiting for a current assessment of " & Arg (3)
                                        & " before deployment inspection");
                  C.Set_Exit_Status (75);
                  return;
               end if;
            end if;
         end;
      end if;
      Q.Deployment.Evidence.Inspect
        (Config, Arg (2), Observed, Status, Wait_For_Quality => False,
         Status_Project => Repair_Authority.Project_Number (Arg (3)));
      if Status.Kind = Temporarily_Unavailable and then Diagnostic_Strings.To_String (Status.Upstream_Code)
        = "qm.quality.busy"
      then
         Defer_Snapshot;
         return;
      end if;
      Check;
      Require (Q.Deployment.Accepted (Observed) and then Config.Production.Global_Mode = Q.Config.Supervised,
               "deployment differs");
      --  Keep the lock through lease cleanup, including exceptional exits.
      --  Read the assessment and recheck exclusions only after admission.
      declare
         Runtime : constant String := Ada.Environment_Variables.Value ("XDG_RUNTIME_DIR", "");
      begin
         Require (Runtime /= "" and then Runtime (Runtime'First) = '/', "missing coordinator runtime");
         if not Repair_Locks.Try_Acquire (Coordinator, Runtime & "/quality-manager-coordinator.lock") then
            Ada.Text_IO.Put_Line ("Coordinator busy, deferring " & Arg (3) & " until the next planning pass");
            C.Set_Exit_Status (75);
            return;
         end if;
         if Ada.Directories.Exists
           (Runtime & "/quality-manager-handoff/active-" & Ada.Directories.Simple_Name (Arg (3)))
         then
            Ada.Text_IO.Put_Line ("Deferring repair of the project currently under assessment");
            C.Set_Exit_Status (75);
            return;
         end if;
      end;
   end if;
   Choose;
   if Held then
      S.Release_Lease (DB, "active-coordinator", Owner, Fence, Status);
      Check;
      Held := False;
      S.Close (DB, Status);
      Check;
   end if;
exception
   when E : others =>
      C.Set_Exit_Status (255);
      if C.Argument_Count = 6 then
         Ada.Text_IO.Put_Line ("Repair planning failed project=" & Arg (3)
                               & " execution skipped, next check at the next scheduled cycle");
      end if;
      Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, Ada.Exceptions.Exception_Message (E));
      if Held then S.Release_Lease (DB, "active-coordinator", Owner, Fence, Status); end if;
      if S.Is_Open (DB) then S.Close (DB, Status); end if;
end QM_Repair_Plan;
