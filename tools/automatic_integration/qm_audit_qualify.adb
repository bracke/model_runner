with Repair_Scope;
with Improve.Storage;
with Improve.Model;
with Repair_Authority;
with Repair_Recovery;
with Ada.Streams.Stream_IO;
with GNAT.OS_Lib;
with Ada.Calendar.Conversions;
with Ada.Command_Line;
with Ada.Exceptions;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada.Text_IO;
with Ada_Quality.Assessment_Operations;
with Ada_Quality.Candidate_Sources;
with Ada_Quality.Checks;
with Ada_Quality.Documentation_Profiles;
with Ada_Quality.Reporting;
with Ada_Quality.Policy;
with Audit_Scope;
with GNAT.SHA256;
with Interfaces;
with Improve.Config;
with Improve.Source;
with Quality_Manager.Source_Bindings;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Records;
with Model_Runner.Errors;
with Quality_Manager.Storage.Portfolio.Scheduling;
with Quality_Manager.Storage.Portfolio.Downstream;
with QM_Owner_Candidate_Checks;
with QM_Protection_Candidate_Checks;
with Quality_Manager.Candidates;
with Quality_Manager.Config;
with Quality_Manager.Deployment.Evidence;
with Quality_Manager.Dispatch;
with Quality_Manager.Identities;
with Quality_Manager.Integration_Contexts;
with Quality_Manager.Integration_Contracts;
with Quality_Manager.Integrations.Runner.Candidate_Checks;
with Quality_Manager.Integrations.Runner.Source_Inventories;
with Quality_Manager.Model;
with Quality_Manager.Policies;
with Quality_Manager.Project_Onboarding;
with Quality_Manager.Protection;
with Quality_Manager.Qualification;
with Quality_Manager.Release_Artifacts;
with Quality_Manager.Release_Policy;
with Quality_Manager.Results; use Quality_Manager.Results;
with Quality_Manager.Storage.Decoding;
with Quality_Manager.Storage.Corrections;
with Quality_Manager.Storage.Records;
with Quality_Manager.Storage.Schema;

--  Discover the exact current native verification. Only independent owner
--  adapters and the fenced portfolio evaluator can establish the seven gates.
procedure QM_Audit_Qualify is
   package CLI renames Ada.Command_Line;
   package QM renames Quality_Manager;
   package S renames QM.Storage;
   package Q renames QM.Qualification;
   package M renames QM.Model;
   package I renames QM.Identities;
   package C renames QM.Integration_Contracts;
   package N renames QM.Integrations.Runner;
   package SI renames N.Source_Inventories;
   package P renames QM.Policies;
   package O renames QM.Project_Onboarding;
   package R renames QM.Protection;
   package A renames QM.Release_Artifacts;
   package AQ renames Ada_Quality;
   package AO renames AQ.Assessment_Operations;
   package Owners renames QM_Owner_Candidate_Checks;
   package Guards renames QM_Protection_Candidate_Checks;
   subtype Seconds is Interfaces.Unsigned_64;
   use type Seconds, M.Work_State, M.Workflow_Kind, P.Permission, P.Action_Kind, QM.Config.Project_Mode;
   use type AO.Request_Digest;
   function Arg (N : Positive) return String renames CLI.Argument;
   function T (V : Unbounded_String) return String renames To_String;
   function B (V : String) return Unbounded_String renames To_Unbounded_String;
   function Hash (V : String) return String is (GNAT.SHA256.Digest (V));
   function Read (Path : String) return String renames QM.Release_Policy.Read_Regular_File;
   function Clock return Seconds is (Seconds (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock)));
   function Image (V : Seconds) return String is (Ada.Strings.Fixed.Trim (V'Image, Ada.Strings.Both));
   Operator_SHA : constant String := "87bea2221843aeb03a0b1c404b289bc1cc62776dda803f37163ac7793cf8b298";
   Issuer : constant String := "a6a3cc32-de5e-4dc7-ab31-0839379645c5";
   package Portfolio renames S.Portfolio;
   package Scheduling renames Portfolio.Scheduling;
   package Downstream renames Portfolio.Downstream;
   Reservation : Scheduling.Reservation;
   Reserved : Boolean := False;
   Settings : QM.Config.Settings;
   Deployment : QM.Deployment.Observation;
   DB : aliased S.Store;
   Status : Operation_Result;
   Selected : Unbounded_String;
   Row, Lease : S.Stored_Entity;
   Work : S.Schema.Work_Item;
   Candidate : QM.Candidates.Evidence;
   Fence : aliased S.Candidate_Fence;
   Context : QM.Integration_Contexts.Context;
   Packet : Q.Request;
   Decision : R.Decision;
   Verdict : Q.Decision;
   Runner : N.Adapter;
   Prefs : O.Snapshot;
   package IO renames Ada.Streams.Stream_IO;
   use type Ada.Streams.Stream_Element_Offset;
   function File_Hash (Path : String) return String is
      File : IO.File_Type;
      Data : Ada.Streams.Stream_Element_Array (1 .. 65_536);
      Last : Ada.Streams.Stream_Element_Offset;
      Hasher : GNAT.SHA256.Context := GNAT.SHA256.Initial_Context;
   begin
      IO.Open (File, IO.In_File, Path);
      while not IO.End_Of_File (File) loop
         IO.Read (File, Data, Last);
         if Last < Data'First then raise Program_Error with "short read"; end if;
         GNAT.SHA256.Update (Hasher, Data (1 .. Last));
      end loop;
      IO.Close (File);
      return GNAT.SHA256.Digest (Hasher);
   end File_Hash;

   procedure Require (OK : Boolean; Reason : String) is
   begin
      if not OK then raise Constraint_Error with Reason; end if;
   end Require;
   procedure Check is
   begin
      Require (Status.Kind = Success, Message (Status));
   end Check;
   procedure Close is
   begin
      S.Close (DB, Status);
      Check;
   end Close;
   package Repairs renames S.Corrections;
   Correcting : Boolean := False;
   function Delegated return Boolean is (Arg (4) = "--qualify-low-risk");
   function Receipt_Only return Boolean is (Arg (4) in "--recheck-approved" | "--recheck-audit");
   function Allowed_Mode return Boolean is (not Receipt_Only);
   function Ordinary return Boolean is
     (Delegated or else Arg (4) in "--measure-approved" | "--qualify-approved" | "--recheck-approved");
   function Measuring return Boolean is (Arg (4) in "--measure" | "--measure-approved");
   function Eligible (Job : S.Schema.Work_Item) return Boolean is
     (Job.Project.Canonical_Path = Arg (3) and then
        (if Ordinary then Repair_Authority.Allows (Arg (14), Arg (15), Job, Settings.Remediation_Attempts,
                                                Clock, Delegated or else Receipt_Only)
         else Job.Finding_Identities = Audit_Scope.Reference));

   function Authorized_Limit return Positive is
     (if Ordinary then Repair_Authority.Ceiling
        (Arg (14), Arg (15), Work, Settings.Remediation_Attempts, Clock, Delegated)
      else Settings.Remediation_Attempts);

   function Resource (Item : S.Schema.Work_Item) return String is
     ("project-execution:" & I.Canonical_Digest
        ([I.Text_Value (T (Item.Project.Quality_Database_Id)),
          I.Number_Value (Seconds (Item.Project.Quality_Project_Id)),
          I.Text_Value (Arg (3))]));

   procedure Open is
      Effective : P.Policy_Set;
   begin
      S.Open (DB, T (Settings.Coordinator_Database), True, Status, Require_Existing => True);
      Check;
      Require (S.Identity (DB) = Issuer, "wrong coordinator");
      S.Decoding.Read_Work (DB, T (Selected), Work, Status);
      Check;
      Require (Eligible (Work)
               and then Work.Work_Id = T (Selected), "different audit");
      O.Read (DB, Work.Project, Prefs, Status);
      Check;
      Effective := O.Effective (Prefs, Settings.Production.Global_Mode, P.Initial_Maximum);
      Require (O.Ready (Prefs) and then O.Native_Identity (Prefs) = Repair_Authority.Native_Id (Arg (3))
               and then O.Mode (Prefs) >= QM.Config.Supervised
               and then Effective.Permissions (P.Execute_Isolated_Changes) /= P.Denied
               and then Effective.Permissions (P.Integrate_Conflict_Free_Changes) /= P.Denied
               and then Effective.Permissions (P.Run_Quality_Check) = P.Allowed, "project policy refused");
      S.Read (DB, T (Work.Work_Id), Row, Status);
      Check;
      S.Read_Candidate (DB, T (Work.Work_Id), Candidate, Status, Fence'Access);
      Check;
      Require (Candidate.Native.Project_Id = O.Native_Identity (Prefs)
               and then Length (Candidate.Native.Invocation_Id) > 0,
               "different native execution");
      Packet.Lease_Resource := B (Resource (Work));
      S.Read (DB, "lease:" & T (Packet.Lease_Resource), Lease, Status);
      Check;
      if Work.State = M.Needs_Intervention and then Arg (4) = "--measure-approved" then
         declare
            Limit : constant Positive := Authorized_Limit;
         begin
            Require (Limit > Settings.Remediation_Attempts, "renewal needs a new signed repair batch");
            Repairs.Renew (DB, T (Selected), Limit - Settings.Remediation_Attempts, Status);
            Check;
            Ada.Text_IO.Put_Line ("Renewed independent rejection " & T (Fence.Cause));
            S.Decoding.Read_Work (DB, T (Selected), Work, Status);
            Check;
            Require (Work.State = M.Blocked and then Eligible (Work), "renewed work changed");
            S.Read_Candidate (DB, T (Selected), Candidate, Status, Fence'Access);
            Check;
            S.Read (DB, "lease:" & T (Packet.Lease_Resource), Lease, Status);
            Check;
         end;
      end if;
      if Measuring and then Work.State = M.Blocked and then Repairs.Pending (Fence)
        and then Lease.State = Fence.Owner and then Lease.Generation = Fence.Generation
        and then Seconds'Value (T (Lease.Payload)) in 1 .. Clock
      then
         declare
            Original : constant S.Candidate_Fence := Fence;
         begin
            Repairs.Reclaim_Pending (DB, T (Selected), Authorized_Limit, Original, Row.Generation, Status);
            Check;
            S.Decoding.Read_Work (DB, T (Selected), Work, Status);
            Check;
            S.Read_Candidate (DB, T (Selected), Candidate, Status, Fence'Access);
            Check;
            S.Read (DB, "lease:" & T (Packet.Lease_Resource), Lease, Status);
            Check;
            Require (Work.State = M.Blocked and then Eligible (Work) and then Fence.Owner = Original.Owner
                     and then Fence.Generation = Original.Generation + 1 and then Fence.Cause = Original.Cause,
                     "pending correction changed");
            Ada.Text_IO.Put_Line ("Reclaimed pending correction " & T (Selected));
         end;
      elsif (Delegated or else Arg (4) = "--measure-approved"
             or else (Arg (4) in "--qualify" | "--recheck-audit" and then not Ordinary
                      and then Work.State = M.Candidate_Verifying
                      and then Work.Origin = M.Maintenance and then Work.Finding_Identities = Audit_Scope.Reference))
        and then Work.State in M.Candidate_Assessing | M.Candidate_Verifying
        and then Lease.State = Fence.Owner and then Lease.Generation = Fence.Generation
        and then Seconds'Value (T (Lease.Payload)) in 1 .. Clock
      then
         --  The enrolled work and project policy were checked above. A fresh
         --  epoch must repeat every gate against the same measured bytes.
         S.Advance_Candidate
           (DB, Candidate, Work.State, Work.State, Row.Generation, T (Fence.Owner),
            Fence.Generation + 1, Clock, "restart expired candidate checks", Status,
            Restart_Verification => True);
         Check;
         S.Read (DB, T (Work.Work_Id), Row, Status);
         Check;
         S.Read_Candidate (DB, T (Work.Work_Id), Candidate, Status, Fence'Access);
         Check;
         S.Read (DB, "lease:" & T (Packet.Lease_Resource), Lease, Status);
         Check;
         Ada.Text_IO.Put_Line ("Reclaimed verification for " & Work.State'Image & " " & T (Candidate.Candidate_Id));
      end if;
      Require (Lease.State = Fence.Owner and then Lease.Generation = Fence.Generation,
               "execution lease changed since candidate verification");
      Require (Seconds'Value (T (Lease.Payload)) > Clock, "original execution fence expired");
      Packet.Lease_Owner := Fence.Owner;
      Packet.Lease_Generation := Fence.Generation;
      Packet.Policy_Digest := B (Q.Policy_Binding (T (Work.Effective_Policy_Digest),
                                                  T (Work.Protection_Policy_Digest)));
   end Open;
   procedure Advance (Target : M.Work_State) is
   begin
      S.Advance_Candidate (DB, Candidate, Work.State, Target, Row.Generation, T (Fence.Owner),
                           Fence.Generation, Clock, "independent audit reconciliation", Status);
      Check;
      Work.State := Target;
      Row.Generation := Row.Generation + 1;
   end Advance;

   Final_Check : Boolean := False;
   procedure Verify is separate;
   procedure Repair is separate;
   procedure Bind_Method is
      Session : AQ.Reporting.Session;
   begin
      AQ.Reporting.Open (Session, T (Settings.Quality_Database));
      Require (AQ.Reporting.Database_Identity (Session) = T (Work.Project.Quality_Database_Id),
               "documentation baseline database changed");
      AQ.Documentation_Profiles.Bind
        (Session, Work.Baseline_Assessment_Run, Work.Project.Quality_Project_Id,
         T (Work.Planned_Source_Fingerprint), T (Work.Effective_Policy_Digest));
      AQ.Reporting.Close (Session);
      Ada.Text_IO.Put_Line ("Documentation method " & AQ.Documentation_Profiles.Current'Image
                            & " from baseline" & Work.Baseline_Assessment_Run'Image);
   end Bind_Method;
   procedure Measure is separate;
   procedure Discover is
      Rows : S.Entity_Vectors.Vector;
      Item : S.Schema.Work_Item;
   begin
      S.Open (DB, T (Settings.Coordinator_Database), False, Status, Require_Existing => True);
      Check;
      Require (S.Identity (DB) = Issuer, "wrong coordinator");
      S.List (DB, S.Work_Item_Record, Rows, 100_000, Status);
      Check;
      Require (Natural (Rows.Length) < 100_000, "incomplete work scan");
      for Entry_Row of Rows loop
         if not Entry_Row.Terminal and then
           (if Receipt_Only then T (Entry_Row.State) = "CANDIDATE_VERIFYING"
            elsif Measuring then T (Entry_Row.State) in "AWAITING_CANDIDATE" | "CANDIDATE_ASSESSING"
              | "BLOCKED" | "AWAITING_ASSESSMENT" | "VERIFYING"
              or else (Ordinary and then T (Entry_Row.State) in "CANDIDATE_VERIFYING" | "NEEDS_INTERVENTION")
            else T (Entry_Row.State) in "CANDIDATE_VERIFYING" | "CANDIDATE_QUALIFIED" | "AWAITING_INTEGRATION")
         then
            S.Decoding.Read_Work (DB, T (Entry_Row.Entity_Key), Item, Status);
            Check;
            if Eligible (Item) then
               Require (Item.Project.Quality_Project_Id = Repair_Authority.Project_Number (Arg (3)),
                        "candidate project identity differs");
               if Item.State in M.Blocked | M.Needs_Intervention then
                  S.Read_Candidate (DB, T (Item.Work_Id), Candidate, Status, Fence'Access);
                  if Status.Kind = Not_Found then goto Continue; end if;
                  Check;
                  if (if Item.State = M.Blocked then not Repairs.Pending (Fence)
                      else not Repairs.Renewable (Fence)) then goto Continue; end if;
               end if;
               Require (Length (Selected) = 0, "ambiguous candidate");
               Final_Check := Item.State in M.Awaiting_Assessment | M.Verifying;
               Selected := Item.Work_Id;
            end if;
         end if;
         <<Continue>>
      end loop;
      if Length (Selected) > 0 then
         S.Decoding.Read_Work (DB, T (Selected), Item, Status);
         Check;
         --  Even an authorized archive needs a fresh assessment. Reclaiming
         --  its execution lease here would keep that assessment locked out.
         if Item.State = M.Candidate_Verifying then
            declare
               Current : constant String := AQ.Checks.Source_Fingerprint (Arg (3));
            begin
               if Repair_Recovery.Stale_Verification (Item, Current) then
                  Ada.Text_IO.Put_Line ("Stale verification " & T (Selected) & " assessment" &
                    Item.Baseline_Assessment_Run'Image & " planned=" & T (Item.Planned_Source_Fingerprint) &
                    " current=" & Current & " retained for reassessment and authorized replanning");
                  Selected := Null_Unbounded_String;
               elsif Arg (4) = "--qualify" and then Audit_Scope.Verifying_Audit (Item) then
                  --  Check before reclaiming an expired execution lease. The
                  --  full owner check still runs for every admitted candidate.
                  declare
                     Binding : QM.Source_Bindings.Binding;
                     Policy : constant Improve.Config.Settings := Improve.Config.Load (T (Settings.Improve_Config));
                     Actual : constant String := Improve.Source.Working_Fingerprint
                       (Arg (3), T (Settings.Improve_State), Policy.Maximum_Source_File_Bytes,
                        Policy.Maximum_Source_Total_Bytes);
                  begin
                     QM.Source_Bindings.Decode (T (Item.Owner_Source_Binding), Binding, Status);
                     Check;
                     Require (Binding.Assessment_Source = Item.Planned_Source_Fingerprint,
                              "retained assessment binding differs");
                     if Audit_Scope.Working_Drift (Item, T (Binding.Working_Source), Actual) then
                        Ada.Text_IO.Put_Line ("Stale working source for audit " & T (Selected) & " assessment" &
                          Item.Baseline_Assessment_Run'Image & " planned=" & T (Binding.Working_Source) &
                          " current=" & Actual & " retained for authorized replanning");
                        Selected := Null_Unbounded_String;
                     end if;
                  end;
               end if;
            end;
         end if;
      end if;
      if Arg (4) in "--qualify" | "--recheck-audit" and then Length (Selected) > 0 then
         S.Decoding.Read_Work (DB, T (Selected), Item, Status);
         Check;
         if Audit_Scope.Archive_Subject (Item) and then Item.State = M.Candidate_Verifying then
            S.Read_Candidate (DB, T (Selected), Candidate, Status, Fence'Access);
            Check;
            S.Read (DB, "lease:" & Resource (Item), Lease, Status);
            Check;
            if Lease.Generation > Fence.Generation and then
              Audit_Scope.Awaiting_Archive (Item, T (Candidate.Candidate_Id),
                                            AQ.Checks.Source_Fingerprint (Arg (3)), Fence, Lease)
            then
               --  Keep the evidence intact. Reconciliation needs a current assessment and a fresh planner lease.
               Ada.Text_IO.Put_Line ("Stale audit awaiting planner retirement " & T (Selected));
               Selected := Null_Unbounded_String;
            end if;
         end if;
      end if;
      Close;
   end Discover;

   procedure Check_Delegated_Scope is
      State : Improve.Storage.Store;
      Plan : Improve.Model.Plan_Revision;
      Source : constant AQ.Candidate_Sources.View := AQ.Candidate_Sources.Resolve
        (Arg (3), T (Candidate.Candidate_Id), T (Settings.Model_Runner_Executable));
   begin
      Require (Eligible (Work), "repair delegation expired");
      Improve.Storage.Open (State, T (Settings.Improve_State), False);
      Plan := Improve.Storage.Load (State, T (Work.Improve_Plan_Id), Work.Improve_Revision);
      Improve.Storage.Close (State);
      Require (Improve.Model.Plan_Content_Fingerprint (Plan) = Work.Improve_Content_SHA256
               and then Repair_Scope.Selected (Plan) and then Plan.Tasks.First_Element.Id = Work.Improve_Task_Id
               and then Plan.Project.Path = Arg (3) and then Plan.Baseline.Source_Id = Work.Planned_Source_Fingerprint
               and then Repair_Scope.Matches
                 (Plan, Context.Baseline, Context.Proposed, Arg (3), AQ.Candidate_Sources.Source_Path (Source))
               and then AQ.Candidate_Sources.Is_Current (Source), "candidate outside low-risk delegation");
      for Action in P.Action_Kind loop
         if Decision.Required (Action) then
            Require (Repair_Scope.Reviewable (Plan.Findings.First_Element, Action),
                     "protected change needs separate review");
         end if;
      end loop;
   exception
      when others => Improve.Storage.Close (State); raise;
   end Check_Delegated_Scope;

   procedure Grant (Action, Content, File : String; Id : out Unbounded_String) is
      use type Q.Gate_State, Q.Gate_Kind;
      Start : constant Seconds := Clock;
      Stop : constant Seconds := Seconds'Min (Start + 300, Seconds'Value (T (Lease.Payload)));
      Data : constant String := I.Canonical_Digest
        ([I.Text_Value ("audit-grant-v1"), I.Text_Value (T (Work.Work_Id)), I.Text_Value (Action),
          I.Text_Value (Content), I.Text_Value (T (Decision.Policy_Digest)), I.Number_Value (Start),
          I.Number_Value (Stop), I.Number_Value (Fence.Generation), I.Text_Value (T (Fence.Owner))]);
      Path : constant String := Arg (7) & "/" & File;
      Value : S.Schema.Approval;
      Existing : S.Stored_Entity;
      Expires : Seconds;
   begin
      if Ordinary and then not Delegated then
         --  An approved source repair never inherits the documentary signer.
         declare
            Rows : S.Entity_Vectors.Vector;
            Approved : S.Schema.Approval;
         begin
            S.List (DB, S.Approval_Record, Rows, 100_000, Status);
            Check;
            Require (Natural (Rows.Length) < 100_000, "incomplete approval scan");
            Id := Null_Unbounded_String;
            for Item of Rows loop
               R.Validate_Grant (Item, Work, Action, Content, T (Decision.Policy_Digest), Clock, Expires, Status);
               if Status.Kind = Success then
                  S.Decoding.Decode_Approval (Item, Approved, Status);
                  Check;
                  Require (Length (Id) = 0, "ambiguous protection or integration grants");
                  Id := Approved.Approval_Id;
               end if;
            end loop;
            Require (Length (Id) > 0, "missing independent approval for " & Action & " " & Content);
            return;
         end;
      end if;
      Require (Start < Stop, "expired execution lease");
      if Delegated then
         Check_Delegated_Scope;
         for Gate in Q.Gate_Kind loop
            if Gate /= Q.Protection or else Action = "qualified-integration-v1" then
               Require (Packet.Gates (Gate).State = Q.Satisfied, "independent check outstanding");
            end if;
         end loop;
      else
         Require (Audit_Scope.Audit_Only (Context.Baseline, Context.Proposed), "audit inventory changed");
      end if;
      Require (Length (Packet.Gates (Q.Impact).Evidence_Digest) > 0, "missing impact receipt");
      Id := B (I.Canonical_Digest
        ([I.Text_Value ("audit-approval-v2"), I.Text_Value (Action), I.Text_Value (Content),
          I.Text_Value (T (Work.Work_Id)), I.Text_Value (T (Packet.Gates (Q.Impact).Evidence_Digest)),
          I.Text_Value (T (Fence.Owner)), I.Number_Value (Fence.Generation)]));
      S.Read (DB, "approval:" & T (Id), Existing, Status);
      if Status.Kind = Success then
         R.Validate_Grant (Existing, Work, Action, Content, T (Decision.Policy_Digest), Clock, Expires, Status);
         Check;
         return;
      elsif Status.Kind /= Not_Found then
         Check;
      end if;
      A.Write_Signed (Path, Arg (5), Operator_SHA, Data, Status);
      Check;
      A.Verify_Exact (Path, Arg (6), Operator_SHA, Hash (Data), Status);
      Check;
      Value := (Id, Work.Project, Work.Improve_Plan_Id, Work.Improve_Revision, B (Content), B (Action),
                Decision.Policy_Digest, B (Operator_SHA), Start, Stop);
      S.Records.Save (DB, Value, Status);
      Check;
   end Grant;

   procedure Protection_Grants is
      Effective : constant P.Policy_Set := O.Effective (Prefs, Settings.Production.Global_Mode, P.Initial_Maximum);
   begin
      for Action in P.Action_Kind loop
         if Decision.Required (Action) then
            Require (Effective.Permissions (Action) /= P.Denied and then
                     (Ordinary or else Action = P.Review_Unknown_Change), "protected resource denied");
            if Length (Context.Grants (Action)) = 0 then
               Grant (R.Action_Name (Action), T (Decision.Request_Digest), "scope", Context.Grants (Action));
            end if;
         end if;
      end loop;
   end Protection_Grants;

   function Verification return String is
      package F renames Model_Runner.Framework;
      Store : F.Stores.Store;
      State : F.Records.Item;
      Result : Model_Runner.Errors.Error_Info;
   begin
      F.Stores.Open_To_Read (Store, Arg (3), Result);
      Require (Model_Runner.Errors.Is_Ok (Result), "native project unavailable");
      F.Stores.Read (Store, F.Tasks_Area, T (Candidate.Native.Task_Id) & ".state", State, Result);
      F.Stores.Close (Store);
      Require (Model_Runner.Errors.Is_Ok (Result)
               and then F.Records.Get (State, "generation") = Image (Candidate.Native.Generation)
               and then F.Records.Get (State, "current_verification") /= "", "no current native verification");
      return F.Records.Get (State, "current_verification");
   end Verification;

   procedure Recheck_Receipts is separate;

   procedure Check_Impact is
      use type Portfolio.Graph, Portfolio.AQ.Scope;
      Registry : constant String := T (Work.Project.Quality_Database_Id);
      Database : constant String := T (Settings.Quality_Database);
      Source : constant AQ.Candidate_Sources.View := AQ.Candidate_Sources.Resolve
        (Arg (3), T (Candidate.Candidate_Id), T (Settings.Model_Runner_Executable));
      Last : Natural := 0;
      Head, Current : Portfolio.Graph;
      Marker : S.Stored_Entity;
      Extra : Portfolio.Contexts (1 .. 255);
      Count : Natural := 0;
      Data : Unbounded_String;
      procedure Consumer_Check
        (Consumer : Portfolio.Vertex; Root, Binding : String; Value : out Downstream.Observation) is
         pragma Unreferenced (Root, Binding);
      begin
         --  The enrolled audit has no authorization for other project jobs.
         --  An unexpected dependent needs its independent consumer receipt.
         Ada.Text_IO.Put_Line ("Downstream verification required for " & T (Consumer.Project.Canonical_Path));
         Value := (State => Q.Unresolved, others => <>);
      end Consumer_Check;
   begin
      loop
         Require (Last < 10_000, "portfolio history limit");
         S.Read (DB, "portfolio-graph:" & Image (Seconds (Last + 1)), Marker, Status);
         exit when Status.Kind = Not_Found;
         Check;
         Last := Last + 1;
      end loop;
      if Last > 0 then
         Head := Portfolio.Read (DB, Last, Registry);
         for Node of Head.Nodes loop
            if Node.Source.Context /= Portfolio.AQ.Production then
               Count := Count + 1;
               Extra (Count) := (Node.Project.Quality_Project_Id, Node.Source.Root, Node.Source.Context);
            end if;
         end loop;
         Current := Portfolio.Capture (DB, Last, Database, Registry, Extra (1 .. Count), Persist => False);
      end if;
      if Last = 0 or else Current /= Head then
         Last := Last + 1;
         Head := Portfolio.Capture (DB, Last, Database, Registry, Extra (1 .. Count));
      end if;
      Require (Head.Coordinator = Issuer, "portfolio coordinator differs");
      Packet.Checked_At := Clock;
      Packet.Valid_Until := Seconds'Min (Packet.Checked_At + 120, Seconds'Value (T (Lease.Payload)));
      Scheduling.Hold_Candidate (DB, Last, Database, T (Selected), T (Fence.Owner), Packet.Valid_Until,
                                 Fence.Generation, Reservation, Status);
      Check;
      Reserved := True;
      Downstream.Qualify (DB, Last, Database, Work.Project, Source, Reservation, Consumer_Check'Access, Packet, Status);
      Check;
      S.Read_Impact (DB, Work.Project, Packet.Gates (Q.Impact), Data, Status);
      Check;
      Require (Length (Data) > 0 and then Hash (T (Data)) = Packet.Gates (Q.Impact).Evidence_Digest,
               "unverified consumer report");
   end Check_Impact;

   procedure Qualify is
      use type Q.Gate_State;
      Report : Owners.Report;
      Guard : Guards.Report;
      Native : N.Candidate_Checks.Report;
      Policy : constant AQ.Policy.Load_Result := AQ.Policy.Load (T (Settings.Quality_Policy));
      State : constant String := T (Settings.Improve_State);
      Quality : constant String := T (Settings.Quality_Database);
      Manager_DB : constant String := T (Settings.Coordinator_Database);
      Executable : constant String := T (Settings.Model_Runner_Executable);
      Evidence : Unbounded_String;
      Subject : QM.Candidates.Evidence;
      Action : constant P.Action_Kind := P.Review_Unknown_Change;
   begin
      Require (Policy.Success, "registered quality policy unavailable");
      Close;
      Recheck_Receipts;
      Ada.Text_IO.Put_Line ("Collecting owner evidence for " & T (Candidate.Native.Task_Id));
      Owners.Inspect (Manager_DB, T (Selected), State, Quality, Executable, Arg (8), Policy.Value,
                      Improve.Config.Load (T (Settings.Improve_Config)), Report, Status);
      Check;
      Require (Owners.Is_Present (Report), "owner checks unavailable");
      Subject := Owners.Candidate_Of (Report);
      Context.Baseline := SI.Original (Owners.Inventories (Report));
      Context.Proposed := SI.Proposed (Owners.Inventories (Report));
      Require (Ordinary or else Audit_Scope.Audit_Only (Context.Baseline, Context.Proposed),
               "candidate exceeds audit scope");
      for Gate in Q.Gate_Kind loop
         if Gate in Q.Freshness | Q.Scope | Q.Target | Q.Regression then
            Packet.Gates (Gate) := Owners.Witness_Of (Report, Gate);
         end if;
      end loop;
      if Packet.Gates (Q.Target).State = Q.Rejected or else Packet.Gates (Q.Regression).State = Q.Rejected then
         Open;
         Repairs.Reject (DB, Subject, Packet.Gates, Authorized_Limit, Status);
         if Status.Kind = Resource_Limit and then Delegated then
            Ada.Text_IO.Put_Line ("Rejected candidate retained for fresh signed repair authorization");
            Correcting := True;
            return;
         end if;
         Check;
         Repair;
         return;
      end if;
      for Gate in Q.Gate_Kind loop
         if Gate in Q.Freshness | Q.Scope | Q.Target | Q.Regression then
            Require (Packet.Gates (Gate).State = Q.Satisfied, "owner check incomplete " & Gate'Image);
         end if;
      end loop;
      Ada.Text_IO.Put_Line ("Inspecting native verification " & Verification);
      N.Candidate_Checks.Inspect (Runner, Arg (3), Subject, Verification, T (Packet.Policy_Digest),
                                  Native, Status);
      Check;
      Open;
      Require (Work.State = M.Candidate_Verifying and then QM.Candidates.Preserves (Candidate, Subject),
               "candidate changed while checking owners");
      Packet.Candidate := Subject;
      Packet.Gates (Q.Native) := N.Candidate_Checks.Witness_Of (Native);
      R.Assess (Work, Subject, Context.Baseline, Context.Proposed, Context.Global_Policy, Context.Project_Policy,
                Decision, Status);
      Check;
      Require (Ordinary or else (Decision.Changed_Files = 1 and then Decision.Required (Action)
               and then (for all Other in P.Action_Kind => Other = Action or else not Decision.Required (Other))),
               "additional protected resources");
      Ada.Text_IO.Put_Line ("Checking downstream impact for " & T (Candidate.Native.Task_Id));
      Check_Impact;
      Require (Packet.Gates (Q.Impact).State = Q.Satisfied, "consumer checks incomplete");
      Protection_Grants;
      Close;
      Guards.Inspect (Manager_DB, Report, Runner, Arg (8), Context.Global_Policy, Context.Project_Policy,
                      Context.Grants, Guard, Status);
      Check;
      Require (Guards.Is_Present (Guard), "independent protection check unavailable");
      Packet.Gates (Q.Protection) := Guards.Witness_Of (Guard);
      Open;
      Require (Work.State = M.Candidate_Verifying and then QM.Candidates.Preserves (Candidate, Subject),
               "candidate changed while checking protection");
      Packet.Checked_At := Clock;
      Q.Evaluate (Packet, Clock, Verdict, Status);
      Check;
      Require (Verdict.Qualified, "qualification incomplete");
      S.Record_Qualification (DB, Q.Encode (Packet), Clock, Evidence, Status);
      Check;
      Require (Evidence = Verdict.Digest, "qualification receipt differs");
      Candidate := Subject;
      Candidate.Qualification_Digest := Evidence;
      Advance (M.Candidate_Qualified);
   end Qualify;

   procedure Prepare is
      Id : constant String := T (Candidate.Qualification_Digest);
      Evidence : Unbounded_String;
      Native : QM.Candidates.Native_Identity renames Candidate.Native;
      Op : constant String := QM.Dispatch.Operation_Name
        (I.Operation_Identity ("qualified-audit", Issuer & T (Selected) & Id));
   begin
      S.Read_Qualification (DB, Id, Evidence, Status);
      Check;
      Q.Decode (T (Evidence), Packet, Status);
      Check;
      Q.Evaluate (Packet, Clock, Verdict, Status);
      Check;
      Require (Verdict.Qualified and then Verdict.Digest = Id and then Packet.Lease_Generation = Fence.Generation
               and then Packet.Lease_Owner = Fence.Owner, "stale qualification or execution fence");
      Protection_Grants;
      Context.Native :=
        [C.Baseline => Native.Source_Fingerprint, C.Candidate => Candidate.Candidate_Id,
         C.Coordinator_Policy => Packet.Policy_Digest, C.Execution_Operation => Native.Operation_Id,
         C.Execution_Policy => Native.Execution_Policy, C.Fence => B (Image (Fence.Generation)),
         C.Generation => B (Image (Native.Generation)), C.Integration_Operation => B (Op),
         C.Invocation => Native.Invocation_Id, C.Issuer => B (Issuer), C.Lease_Owner => Fence.Owner,
         C.Lease_Resource => Packet.Lease_Resource, C.Original_Source_SHA256 => Context.Baseline.Manifest_Digest,
         C.Project => Native.Project_Id, C.Project_Directory => Work.Project.Canonical_Path,
         C.Qualification => Candidate.Qualification_Digest, C.Qualification_SHA256 => B (Hash (T (Evidence))),
         C.Task_Id => Native.Task_Id, C.Task_Revision => Native.Task_Revision,
         C.Verifier_SHA256 => B ("5a85a5b70fc6ba2454712a218d6a378d43c2666a55d535be4588b3b5673dd69d"),
         C.Workspace => Native.Workspace_Id,
         C.Workspace_Directory => Work.Project.Canonical_Path & "/.model_runner/workspaces/" & Native.Workspace_Id];
      Status := C.Validate (Context.Native);
      Check;
      Grant ("qualified-integration-v1", C.Request_Digest (Context.Native), "apply", Context.Integration_Approval);
      if Work.State = M.Candidate_Qualified then Advance (M.Awaiting_Integration); end if;
      S.Prepare_Qualified_Integration (DB, QM.Integration_Contexts.Encode (Context), Clock, Status);
      Check;
      Ada.Text_IO.Put_Line ("Independent qualification retained and integration prepared " & Id);
   end Prepare;
begin
   Require (CLI.Argument_Count in 13 | 15 and then Allowed_Mode and then
              (Repair_Authority.Project_Number (Arg (3)) = 5 or else
               (Ordinary and then Repair_Authority.Project_Number (Arg (3)) in 1 .. 4))
            and then Hash (Read (Arg (1))) = "4bc86df4695734acba1df046b5f23ffb66b73760c96508a4b3fdfc593802b53b"
            and then Hash (Read (Arg (2))) = "1be8bca44fa393547f0ff440c0c54feefbcfe6318b43fce92588d76507754dc2",
            "different deployment");
   Require (CLI.Argument_Count = (if Ordinary then 15 else 13), "wrong argument count");
   Require (Ordinary or else Arg (4) in "--measure" | "--qualify" | "--recheck-audit", "invalid action");
   if Receipt_Only then
      Require (Arg (5) = "-" and then Arg (6) = "-" and then Arg (7) = "-" and then
               Repair_Authority.Project_Number (Arg (3)) = (if Ordinary then 2 else 5),
               "receipt checks require a keyless enrolled owner");
   end if;
   Require (not Ordinary or else Delegated or else (Arg (5) = "-" and then Arg (6) = "-" and then Arg (7) = "-"),
            "ordinary repairs do not accept signing keys");
   QM.Config.Load_Production (Arg (1), "local-observe", Settings, Status);
   Check;
   --  Empty ticks must not hold the coordinator through a portfolio scan.
   --  Discard this selection. Only discovery after inspection can admit work.
   Discover;
   if Length (Selected) = 0 then return; end if;
   if Receipt_Only then
      --  An accepted native receipt needs no new owner lease or status scan.
      declare
         Native : Model_Runner.Framework.Stores.Store;
         Proof : Model_Runner.Framework.Records.Item;
         Err : Model_Runner.Errors.Error_Info;
      begin
         S.Open (DB, T (Settings.Coordinator_Database), False, Status, Require_Existing => True);
         Check;
         Require (S.Identity (DB) = Issuer, "wrong coordinator");
         S.Read_Candidate (DB, T (Selected), Candidate, Status, Fence'Access);
         Check;
         Close;
         declare
            Current : constant String := Verification;
            package F renames Model_Runner.Framework;
         begin
            F.Stores.Open_To_Read (Native, Arg (3), Err);
            Require (Model_Runner.Errors.Is_Ok (Err), "native project unavailable");
            F.Stores.Read (Native, F.Verification_Area, Current, Proof, Err);
            F.Stores.Close (Native);
            Require (Model_Runner.Errors.Is_Ok (Err) and then
                     F.Records.Get (Proof, "task") = T (Candidate.Native.Task_Id) and then
                     F.Records.Get (Proof, "generation") = Image (Candidate.Native.Generation),
                     "verification subject differs");
            if F.Records.Get (Proof, "passed") = "true" then return; end if;
         end;
      end;
   end if;
   Selected := Null_Unbounded_String;
   Final_Check := False;
   QM.Deployment.Evidence.Inspect
     (Settings, Arg (2), Deployment, Status,
      Status_Project => Repair_Authority.Project_Number (Arg (3)));
   Check;
   Require (QM.Deployment.Accepted (Deployment) and then Settings.Production.Global_Mode = QM.Config.Supervised
            and then Hash (Read (T (Settings.Improve_Config))) =
              "8851b754f456588ed0af7f8bb96b34c44ad519f190bee7128aa4b5bd400d9ba4", "deployment differs");
   Require (not GNAT.OS_Lib.Is_Symbolic_Link (Arg (8)) and then File_Hash (Arg (8)) = Arg (9)
            and then not GNAT.OS_Lib.Is_Symbolic_Link (Arg (10)) and then File_Hash (Arg (10)) = Arg (11)
            and then not GNAT.OS_Lib.Is_Symbolic_Link (Arg (12)) and then File_Hash (Arg (12)) = Arg (13),
            "owner executable differs");
   N.Initialize (Runner, T (Settings.Model_Runner_Executable), Arg (3),
                 Candidate_Evidence_Executable => Arg (10));
   Discover;
   if Length (Selected) = 0 then return; end if;
   if Receipt_Only then
      Open;
      Require (Work.State = M.Candidate_Verifying, "candidate no longer awaiting verification");
      Close;
      Recheck_Receipts;
      return;
   end if;
   if Final_Check then Verify; return; end if;
   if Measuring then
      Open;
      if Work.State = M.Blocked then
         Repair;
         Close;
         return;
      end if;
      Require (Work.State in M.Awaiting_Candidate | M.Candidate_Assessing | M.Candidate_Verifying,
               "candidate state changed");
      Bind_Method;
      Measure;
      if S.Is_Open (DB) then Close; end if;
      return;
   end if;
   Open;
   Context.Work_Id := Work.Work_Id;
   Context.Global_Policy := P.Initial_Maximum;
   Context.Project_Policy := P.Initial_Maximum;
   if Work.State = M.Candidate_Verifying then

      Bind_Method;
      Qualify;
      if not Correcting then Prepare; end if;
   elsif Work.State in M.Candidate_Qualified | M.Awaiting_Integration then
      declare
         Capture : SI.Report;
         Action : constant P.Action_Kind := P.Review_Unknown_Change;
         Retained : Unbounded_String;
      begin
         S.Read_Work_Integration_Context (DB, T (Work.Work_Id), Retained, Status);
         if Status.Kind in Not_Found | Not_Ready then
            SI.Inspect (Runner, Arg (8), Arg (3), T (Work.Planned_Source_Fingerprint), Candidate, Capture, Status);
            Check;
            Context.Baseline := SI.Original (Capture);
            Context.Proposed := SI.Proposed (Capture);
            R.Assess (Work, Candidate, Context.Baseline, Context.Proposed, Context.Global_Policy,
                      Context.Project_Policy, Decision, Status);
            Check;
            Require (Ordinary or else Decision.Required (Action), "wrong protection scope");
            Prepare;
         else
            Check;
         end if;
      end;
   end if;
   if Ordinary and then Work.State = M.Awaiting_Integration then
      declare
         Snapshot : N.Task_Snapshot;
         Start : constant Seconds := Clock;
      begin
         QM.Dispatch.Integrate_Persisted (DB, Runner, T (Selected), T (Fence.Owner),
                                           Start, Start + 3600, Snapshot, Status);
         Check;
      end;
   end if;
   Close;
exception
   when E : others =>
      CLI.Set_Exit_Status (CLI.Failure);
      Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, Ada.Exceptions.Exception_Message (E));
      if S.Is_Open (DB) then
         if Reserved and then Work.State = M.Candidate_Verifying then
            Scheduling.Release (DB, Reservation, Status);
         end if;
         S.Close (DB, Status);
      end if;
end QM_Audit_Qualify;
