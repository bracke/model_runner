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
with Ada_Quality.Policy;
with Audit_Scope;
with GNAT.SHA256;
with Interfaces;
with Improve.Config;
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
   use type Seconds, M.Work_State, P.Permission, P.Action_Kind, QM.Config.Project_Mode;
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
   DB : S.Store;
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
   procedure Open is
      Effective : P.Policy_Set;
   begin
      S.Open (DB, T (Settings.Coordinator_Database), True, Status, Require_Existing => True);
      Check;
      Require (S.Identity (DB) = Issuer, "wrong coordinator");
      S.Decoding.Read_Work (DB, T (Selected), Work, Status);
      Check;
      Require (Work.Finding_Identities = Audit_Scope.Reference and then Work.Project.Canonical_Path = Arg (3)
               and then Work.Work_Id = T (Selected), "different audit");
      O.Read (DB, Work.Project, Prefs, Status);
      Check;
      Effective := O.Effective (Prefs, Settings.Production.Global_Mode, P.Initial_Maximum);
      Require (O.Ready (Prefs) and then O.Native_Identity (Prefs) = "PROJECT-DDC29E274AA8596A"
               and then O.Mode (Prefs) >= QM.Config.Supervised
               and then Effective.Permissions (P.Integrate_Conflict_Free_Changes) /= P.Denied
               and then Effective.Permissions (P.Review_Unknown_Change) /= P.Denied, "project policy refused");
      S.Read (DB, T (Work.Work_Id), Row, Status);
      Check;
      S.Read_Candidate (DB, T (Work.Work_Id), Candidate, Status, Fence'Access);
      Check;
      Require (Candidate.Native.Project_Id = O.Native_Identity (Prefs)
               and then Length (Candidate.Native.Invocation_Id) > 0,
               "different native execution");
      Packet.Lease_Resource := B ("project-execution:" & I.Canonical_Digest
        ([I.Text_Value (T (Work.Project.Quality_Database_Id)),
          I.Number_Value (Seconds (Work.Project.Quality_Project_Id)),
          I.Text_Value (Arg (3))]));
      S.Read (DB, "lease:" & T (Packet.Lease_Resource), Lease, Status);
      Check;
      Require (Lease.State = Fence.Owner and then Lease.Generation = Fence.Generation
               and then Seconds'Value (T (Lease.Payload)) > Clock, "original execution fence expired");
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
           (if Arg (4) = "--measure" then T (Entry_Row.State) in "AWAITING_CANDIDATE" | "CANDIDATE_ASSESSING"
            else T (Entry_Row.State) in "CANDIDATE_VERIFYING" | "CANDIDATE_QUALIFIED" | "AWAITING_INTEGRATION")
         then
            S.Decoding.Read_Work (DB, T (Entry_Row.Entity_Key), Item, Status);
            Check;
            if Item.Project.Canonical_Path = Arg (3) and then Item.Finding_Identities = Audit_Scope.Reference then
               Require (Length (Selected) = 0, "ambiguous candidate");
               Selected := Item.Work_Id;
            end if;
         end if;
      end loop;
      Close;
   end Discover;

   procedure Grant (Action, Content, File : String; Id : out Unbounded_String) is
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
      Require (Start < Stop and then Audit_Scope.Audit_Only (Context.Baseline, Context.Proposed),
               "audit inventory or lease changed");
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
      Owners.Inspect (Manager_DB, T (Selected), State, Quality, Executable, Arg (8), Policy.Value,
                      Improve.Config.Load (T (Settings.Improve_Config)), Report, Status);
      Check;
      Require (Owners.Is_Present (Report), "owner checks unavailable");
      Subject := Owners.Candidate_Of (Report);
      Context.Baseline := SI.Original (Owners.Inventories (Report));
      Context.Proposed := SI.Proposed (Owners.Inventories (Report));
      Require (Audit_Scope.Audit_Only (Context.Baseline, Context.Proposed), "candidate exceeds audit scope");
      N.Candidate_Checks.Inspect (Runner, Arg (3), Subject, Verification, T (Packet.Policy_Digest),
                                  Native, Status);
      Check;
      Open;
      Require (Work.State = M.Candidate_Verifying and then QM.Candidates.Preserves (Candidate, Subject),
               "candidate changed while checking owners");
      Packet.Candidate := Subject;
      for Gate in Q.Freshness .. Q.Regression loop
         Packet.Gates (Gate) := Owners.Witness_Of (Report, Gate);
      end loop;
      Packet.Gates (Q.Native) := N.Candidate_Checks.Witness_Of (Native);
      R.Assess (Work, Subject, Context.Baseline, Context.Proposed, Context.Global_Policy, Context.Project_Policy,
                Decision, Status);
      Check;
      Require (Decision.Changed_Files = 1 and then Decision.Required (Action)
               and then (for all Other in P.Action_Kind => Other = Action or else not Decision.Required (Other)),
               "additional protected resources");
      Check_Impact;
      Require (Packet.Gates (Q.Impact).State = Q.Satisfied, "consumer checks incomplete");
      Grant (R.Action_Name (Action), T (Decision.Request_Digest), "scope", Context.Grants (Action));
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
      if Length (Context.Grants (P.Review_Unknown_Change)) = 0 then
         Grant (R.Action_Name (P.Review_Unknown_Change), T (Decision.Request_Digest), "scope",
                Context.Grants (P.Review_Unknown_Change));
      end if;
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
         C.Verifier_SHA256 => B ("49673e7c6ee99a10bc596bd4efb93057e93af3583b4b35ca3d753e77327c28cb"),
         C.Workspace => Native.Workspace_Id,
         C.Workspace_Directory => Work.Project.Canonical_Path & "/.model_runner/workspaces/" & Native.Workspace_Id];
      Status := C.Validate (Context.Native);
      Check;
      Grant ("qualified-integration-v1", C.Request_Digest (Context.Native), "apply", Context.Integration_Approval);
      if Work.State = M.Candidate_Qualified then Advance (M.Awaiting_Integration); end if;
      S.Prepare_Qualified_Integration (DB, QM.Integration_Contexts.Encode (Context), Clock, Status);
      Check;
      Ada.Text_IO.Put_Line ("Independent qualification retained and audit prepared " & Id);
   end Prepare;
begin
   Require (CLI.Argument_Count = 11 and then Hash (Arg (3)) =
              "f27015a5c06fb252cfc805ae7bf2816b9181ede16eeaf85840ec9934c150c6f8"
            and then Hash (Read (Arg (1))) = "4bc86df4695734acba1df046b5f23ffb66b73760c96508a4b3fdfc593802b53b"
            and then Hash (Read (Arg (2))) = "1be8bca44fa393547f0ff440c0c54feefbcfe6318b43fce92588d76507754dc2",
            "different deployment");
   Require (Arg (4) in "--measure" | "--qualify", "invalid audit action");
   QM.Config.Load_Production (Arg (1), "local-observe", Settings, Status);
   Check;
   QM.Deployment.Evidence.Inspect (Settings, Arg (2), Deployment, Status);
   Check;
   Require (QM.Deployment.Accepted (Deployment) and then Settings.Production.Global_Mode = QM.Config.Supervised
            and then Hash (Read (T (Settings.Improve_Config))) =
              "8851b754f456588ed0af7f8bb96b34c44ad519f190bee7128aa4b5bd400d9ba4", "deployment differs");
   Require (not GNAT.OS_Lib.Is_Symbolic_Link (Arg (8)) and then File_Hash (Arg (8)) = Arg (9)
            and then not GNAT.OS_Lib.Is_Symbolic_Link (Arg (10)) and then File_Hash (Arg (10)) = Arg (11),
            "owner executable differs");
   N.Initialize (Runner, T (Settings.Model_Runner_Executable), Arg (3),
                 Candidate_Evidence_Executable => Arg (10));
   Discover;
   if Length (Selected) = 0 then return; end if;
   if Arg (4) = "--measure" then
      Open;
      Require (Work.State in M.Awaiting_Candidate | M.Candidate_Assessing, "candidate state changed");
      Measure;
      Close;
      return;
   end if;
   Open;
   Context.Work_Id := Work.Work_Id;
   Context.Global_Policy := P.Initial_Maximum;
   Context.Project_Policy := P.Initial_Maximum;
   if Work.State = M.Candidate_Verifying then

      Qualify;
      Prepare;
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
            Require (Decision.Required (Action), "wrong protection scope");
            Prepare;
         else
            Check;
         end if;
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
