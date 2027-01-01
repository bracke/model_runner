with Ada.Directories;
with Ada.Environment_Variables;
with QM_Candidate_Scope;
with Jsonlib.Documents;
with Jsonlib.Errors;
with Jsonlib.Parsers;
with Ada_Quality.Operation_Execution;
with Ada_Quality.Operation_Inputs;
with Quality_Manager.Compiler_Diagnostics;
with Repair_Compiler;
with Ada_Quality.Reporting.Candidates;
with Ada_Quality.Storage.Operations;
with Quality_Manager.Integrations.Processes;

separate (QM_Audit_Qualify)
procedure Measure is
   package Processes renames QM.Integrations.Processes;
   package Execution renames AQ.Operation_Execution;
   use type AO.Operation_State;
   Policy : constant AQ.Policy.Load_Result := AQ.Policy.Load (T (Settings.Quality_Policy));
   Store : AQ.Storage.Store;
   Operation : AO.Operation_Id;
   Worker : AO.Worker_Id;
   Request : AO.Assessment_Request;
   Snapshot : AQ.Storage.Operations.Snapshot;
   Before, After : R.Inventory;
   Rechecking : constant Boolean := Work.State = M.Candidate_Verifying;
   Previous : constant QM.Candidates.Evidence := Candidate;
   Prior : AO.Assessment_Request;
   Replacing : Boolean := False;
   Failed_Run : Natural := 0;

   --  The task category alone never establishes coverage equivalence.
   procedure Check_Documentation (Source : AQ.Candidate_Sources.View) is
      Path : constant String := Arg (3) & "/coverage/gcov-summary.txt";
      State : Improve.Storage.Store;
      Plan : Improve.Model.Plan_Revision;
   begin
      if not Ada.Directories.Exists (Path) then return; end if;
      if Ordinary then
         Improve.Storage.Open (State, T (Settings.Improve_State), False);
         Plan := Improve.Storage.Load (State, T (Work.Improve_Plan_Id), Work.Improve_Revision);
         Improve.Storage.Close (State);
         if not Repair_Scope.Selected (Plan) or else not Repair_Scope.Documentary (Plan.Findings.First_Element)
           or else Improve.Model.Plan_Content_Fingerprint (Plan) /= Work.Improve_Content_SHA256
           or else Plan.Tasks.First_Element.Id /= Work.Improve_Task_Id or else Plan.Project.Path /= Arg (3)
           or else Plan.Baseline.Source_Id /= Work.Planned_Source_Fingerprint
           or else not Repair_Scope.Matches (Plan, Before, After, Arg (3), AQ.Candidate_Sources.Source_Path (Source))
         then return; end if;
      elsif not Audit_Scope.Audit_Only (Before, After) then
         return;
      end if;
      declare
         Report : constant String := Read (Path);
         Stable : constant String := Arg (3) & "/coverage/gcov-stability.txt";
      begin
         if Work.Project.Quality_Project_Id = 1 and then
           (not Ada.Directories.Exists (Stable) or else Read (Stable) /= Report)
         then return; end if;
         AQ.Documentation_Profiles.Confirm_Documentation
           (AQ.Candidate_Sources.Identity (Source), T (Work.Planned_Source_Fingerprint), Report);
      end;
   end Check_Documentation;

   --  Only the keyless measurement service may refresh a summary-only repair check.
   procedure Complete_Checks is
      Input : Processes.Request;
      Output : Processes.Execution_Result;
   begin
      if Arg (4) /= "--measure-approved" then return; end if;
      Input.Executable := B (Arg (10));
      Input.Working_Directory := Work.Project.Canonical_Path;
      Input.Environment := [B ("PATH=" & Ada.Environment_Variables.Value ("PATH"))];
      Input.Timeout_Seconds := 2100;
      Input.Output_Limit := 4096;
      Input.Arguments := [Work.Project.Canonical_Path, Candidate.Candidate_Id, Candidate.Native.Task_Id,
                          B (Image (Candidate.Native.Generation)), Candidate.Native.Project_Id];
      Processes.Execute (Input, Output);
      if Length (Output.Standard_Output) > 0 then Ada.Text_IO.Put (T (Output.Standard_Output)); end if;
      Require (Output.Started and then not Output.Output_Exceeded and then not Output.Cancelled
               and then not Output.Timed_Out and then Output.Exit_Status = 0,
               "native log refresh failed " & T (Output.Error_Output));
   end Complete_Checks;

   --  Never ask the model to repair a failed ownership or environment check.
   --  Re-observe the producer's bindings. Published requests are immutable.
   procedure Check_Bindings (Source : AQ.Candidate_Sources.View; Refresh : Boolean := False) is
      Current, Expected : AO.Assessment_Request;
      Unissued : Boolean;
   begin
      if not AQ.Candidate_Sources.Is_Current (Source) then
         Ada.Text_IO.Put_Line ("Measurement deferred, native source or exporter changed");
         return;
      end if;
      AQ.Storage.Open (Store, T (Settings.Quality_Database), Create_If_Missing => False);
      Current := Execution.Bind_Candidate_Request
        (Store, Request.Operation, Work.Project.Quality_Project_Id, Source, Policy.Value, T (Request.Attempt_Identity));
      Unissued := Refresh and then not AQ.Storage.Operations.Lookup (Store, Request.Operation).Found;
      AQ.Storage.Close (Store);
      Ada.Text_IO.Put_Line
        ("Measurement recovery project=" & Arg (3) & " candidate=" & T (Candidate.Candidate_Id)
         & " dependency_change=" & Boolean'Image (Current.Dependency_Fingerprint /= Request.Dependency_Fingerprint)
         & " profile_change=" & Boolean'Image (Current.Profile_Fingerprint /= Request.Profile_Fingerprint)
         & " toolchain_change=" & Boolean'Image (Current.Toolchain_Fingerprint /= Request.Toolchain_Fingerprint)
         & " same_request=" & Boolean'Image (AO.Digest (Current) = AO.Digest (Request)));
      --  Never replace a recorded request. A dependency-only change before
      --  publication requires a new comparison of both private workspaces.
      Expected := Request;
      Expected.Dependency_Fingerprint := Current.Dependency_Fingerprint;
      if Unissued and then Work.State = M.Awaiting_Candidate
        and then Current.Dependency_Fingerprint /= Request.Dependency_Fingerprint
        and then AO.Digest (Expected) = AO.Digest (Current)
      then
         Request := Current;
      end if;
   end Check_Bindings;

   --  A failed assessment is not itself a reason to edit code. Check only
   --  the one approved unit against a separately staged original.
   function Compiler_Check (Source : AQ.Candidate_Sources.View) return QM.Compiler_Diagnostics.Report is
      package Diagnostics renames QM.Compiler_Diagnostics;
      State : Improve.Storage.Store;
      Plan : Improve.Model.Plan_Revision;
      Failure : Diagnostics.Report;
      Subject : constant QM.Candidates.Evidence := Candidate;
   begin
      Improve.Storage.Open (State, T (Settings.Improve_State), False);
      Plan := Improve.Storage.Load (State, T (Work.Improve_Plan_Id), Work.Improve_Revision);
      Improve.Storage.Close (State);
      Require (Improve.Model.Plan_Content_Fingerprint (Plan) = Work.Improve_Content_SHA256
               and then Plan.Project.Path = Arg (3) and then Plan.Baseline.Source_Id = Work.Planned_Source_Fingerprint,
               "compiler check plan changed");
      if not Repair_Scope.Selected (Plan) then return Failure; end if;
      Require (Plan.Tasks.First_Element.Id = Work.Improve_Task_Id and then
               Repair_Scope.Matches (Plan, Before, After, Arg (3), AQ.Candidate_Sources.Source_Path (Source)),
               "compiler check outside approved scope");
      declare
         Path : constant String := T (Plan.Findings.First_Element.Relative_Path);
      begin
         for File of Before.Files loop
            if File.Path = Path then
               Failure := Repair_Compiler.Check (Subject, Source, Path, T (File.SHA256), Policy.Value);
               exit;
            end if;
         end loop;
      end;
      return Failure;
   end Compiler_Check;

   --  Hold neither database while the compiler runs. For a new export,
   --  leave the durable state unchanged until all inputs have been rechecked.
   function Compiler_Rejected (Source : AQ.Candidate_Sources.View) return Boolean is
      Subject : QM.Candidates.Evidence := Candidate;
      Original : constant AO.Request_Digest := AO.Digest (Request);
      Initial : constant M.Work_State := Work.State;
      Failure : QM.Compiler_Diagnostics.Report;
   begin
      AQ.Storage.Close (Store);
      Close;
      Failure := Compiler_Check (Source);
      if not AQ.Operation_Inputs.Match (Request, Policy.Value, Source) then
         Check_Bindings (Source, Refresh => True);
         Require (AO.Digest (Request) /= Original,
                  "compiler check inputs changed, defer for fresh measurement");
         Open;
         Require (Work.State = Initial and then QM.Candidates.Encode (Previous) = QM.Candidates.Encode (Candidate),
                  "compiler subject changed during dependency refresh");
         Close;
         Subject.Request_Digest := B (AO.Image (AO.Digest (Request)));
         Candidate := Subject;
         Ada.Text_IO.Put_Line ("Repeating unissued compiler comparison with fresh dependencies");
         Failure := Compiler_Check (Source);
         Require (AQ.Operation_Inputs.Match (Request, Policy.Value, Source),
                  "compiler inputs still changing, defer for fresh measurement");
      end if;
      Open;
      Require (Work.State = Initial and then QM.Candidates.Encode (Previous) = QM.Candidates.Encode (Candidate),
               "compiler subject changed");
      Candidate := Subject;
      if QM.Compiler_Diagnostics.Detail (Failure) = "" then
         AQ.Storage.Open (Store, T (Settings.Quality_Database), Create_If_Missing => False);
         return False;
      end if;
      if Work.State = M.Awaiting_Candidate then Advance (M.Candidate_Assessing); end if;
      Repairs.Reject_Compilation (DB, Candidate, Failure, Authorized_Limit, Status);
      if Status.Kind = Resource_Limit then
         Ada.Text_IO.Put_Line ("Rejected candidate retained for fresh signed repair authorization");
      else
         Check;
         S.Read_Candidate (DB, T (Selected), Candidate, Status, Fence'Access);
         Check;
         Repair;
      end if;
      return True;
   end Compiler_Rejected;

   --  An operation is immutable, even when it failed. Follow only the
   --  journal for this exact subject. A crash before coordinator publication
   --  must rediscover the same successor instead of starting another run.
   procedure Recover_Pending (Key : String) is
      Original : constant String := AO.Image (AO.Digest (Request));
      Old : constant AQ.Storage.Operations.Snapshot :=
        AQ.Storage.Operations.Lookup (Store, Request.Operation);
   begin
      if not Old.Found then
         Require (Candidate.Request_Digest = Original, "candidate request changed on replay");
         return;
      end if;
      Require (Old.Run_Id > 0 and then Candidate.Request_Digest = AO.Image (Old.Digest)
               and then Old.Digest = AO.Digest (Old.Request), "unbound prior measurement");
      if Old.State /= AO.Failed and then Candidate.Request_Digest = Original then return; end if;
      Require (Old.State in AO.Failed | AO.Completed, "prior measurement is not closed");
      declare
         Expected : AO.Assessment_Request := Old.Request;
      begin
         Expected.Dependency_Fingerprint := Request.Dependency_Fingerprint;
         Expected.Profile_Fingerprint := Request.Profile_Fingerprint;
         Require (AO.Digest (Expected) = AO.Digest (Request), "candidate or assessment contract changed");
      end;
      Replacing := True;
      Failed_Run := Old.Run_Id;
      Request.Attempt_Identity := B (Hash (Key & T (Candidate.Request_Digest) & Original));
      Require (AO.Parse_Operation_Id ("qm-audit:" & T (Request.Attempt_Identity), Request.Operation),
               "replacement operation identity invalid");
      Ada.Text_IO.Put_Line
        ("Recovering measurement project=" & Arg (3) & " candidate=" & T (Candidate.Candidate_Id)
         & " previous_run=" & Old.Run_Id'Image & " state=" & Old.State'Image
         & " deps_changed=" & Boolean'Image (Request.Dependency_Fingerprint /= Old.Request.Dependency_Fingerprint)
         & " profile_changed=" & Boolean'Image (Request.Profile_Fingerprint /= Old.Request.Profile_Fingerprint));
   end Recover_Pending;

   procedure Resume_Successor is
      Last : AQ.Storage.Operations.Snapshot;
   begin
      --  Consult existing successors only. At most one execution per pass.
      loop
         Last := AQ.Storage.Operations.Lookup (Store, Request.Operation);
         exit when not Last.Found;
         Require (Last.Digest = AO.Digest (Request) and then Last.Run_Id > Failed_Run,
                  "replacement measurement history differs");
         exit when Last.State /= AO.Failed;
         Failed_Run := Last.Run_Id;
         Request.Attempt_Identity := B (Hash ("qm-remeasure-v1:" & AO.Image (Last.Digest)));
         Require (AO.Parse_Operation_Id ("qm-audit:" & T (Request.Attempt_Identity), Request.Operation),
                  "measurement successor identity invalid");
      end loop;
   end Resume_Successor;

   procedure Read_Prior is
      Session : AQ.Reporting.Session;
      Manifest : AO.Manifest_Digest;
   begin
      Require (AO.Parse_Manifest_Digest (T (Previous.Manifest_Digest), Manifest), "missing measured manifest");
      AQ.Reporting.Open (Session, T (Settings.Quality_Database));
      Prior := AQ.Reporting.Candidates.Read
        (Session, Previous.Assessment_Run, T (Previous.Candidate_Id), Manifest).Request;
      AQ.Reporting.Close (Session);
      Require (Previous.Request_Digest = AO.Image (AO.Digest (Prior)), "prior measurement binding changed");
   exception
      when others =>
         if AQ.Reporting.Is_Open (Session) then AQ.Reporting.Close (Session); end if;
         raise;
   end Read_Prior;

   function Export return String is
      Input : Processes.Request;
      Output : Processes.Execution_Result;
      Reply : Jsonlib.Documents.Document;
      Failure : Jsonlib.Errors.Error_Info;
      Native : QM.Candidates.Native_Identity renames Candidate.Native;
      function Get (Key : String) return String is (Reply.As_String (Reply.Member (Reply.Root, Key)));
   begin
      if Work.State = M.Candidate_Assessing or else Rechecking then return T (Candidate.Candidate_Id); end if;
      Input.Executable := Settings.Model_Runner_Executable;
      Input.Working_Directory := Work.Project.Canonical_Path;
      Input.Timeout_Seconds := 300;
      Input.Output_Limit := 16 * 1024 * 1024;
      Input.Arguments := [B ("work"), B ("export-candidate"), B ("--project"), Work.Project.Canonical_Path,
                          B ("--task"), Native.Task_Id, B ("--expected-project-identity"), Native.Project_Id,
                          B ("--generation"), B (Image (Native.Generation)), B ("--workspace-id"), Native.Workspace_Id,
                          B ("--invocation-id"), Native.Invocation_Id, B ("--format"), B ("json")];
      Processes.Execute (Input, Output);
      Require (Output.Started and then not Output.Output_Exceeded and then not Output.Cancelled
               and then not Output.Timed_Out and then Output.Exit_Status = 0, "native export unavailable");
      Jsonlib.Parsers.Parse (T (Output.Standard_Output), Reply, Failure,
                            (Max_Depth => 8, Max_Length => Input.Output_Limit,
                             Duplicates => Jsonlib.Parsers.Refuse_Duplicates));
      Require (not Jsonlib.Errors.Failed (Failure) and then Get ("kind") = "candidate-export"
               and then Get ("contract") = "native-candidate-v1"
               and then Reply.As_Integer (Reply.Member (Reply.Root, "schema_version")) = 1, "wrong export");
      return Reply.As_String (Reply.Member (Reply.Member (Reply.Root, "metadata"), "id"));
   end Export;
begin
   Require (Policy.Success and then AQ.Policy.Fingerprint (Policy.Value) = Work.Effective_Policy_Digest,
            "different inherited quality policy");
   declare
      Id : constant String := Export;
      Source : constant AQ.Candidate_Sources.View :=
        AQ.Candidate_Sources.Resolve (Arg (3), Id, T (Settings.Model_Runner_Executable));
      Key : constant String := Hash (T (Work.Work_Id) & Id);
   begin
      Require (AO.Parse_Operation_Id ("qm-audit:" & Key, Operation)
               and then AO.Parse_Worker_Id ("qm-audit-" & Image (Fence.Generation), Worker),
               "operation identity invalid");
      if Rechecking then Read_Prior; end if;
      AQ.Storage.Open (Store, T (Settings.Quality_Database), Create_If_Missing => False);
      Request := Execution.Bind_Candidate_Request
        (Store, Operation, Work.Project.Quality_Project_Id, Source, Policy.Value, Key);
      Require (Request.Database_Identity = Work.Project.Quality_Database_Id
               and then Request.Project_Path = Work.Project.Canonical_Path and then Request.Scope_Identity = Id
               and then Request.Policy_Fingerprint = Work.Effective_Policy_Digest, "wrong candidate request");
      if Rechecking then
         declare
            Expected : AO.Assessment_Request := Prior;
         begin
            Expected.Operation := Request.Operation;
            Expected.Attempt_Identity := Request.Attempt_Identity;
            Expected.Dependency_Fingerprint := Request.Dependency_Fingerprint;
            Expected.Profile_Fingerprint := Request.Profile_Fingerprint;
            Require (AO.Digest (Expected) = AO.Digest (Request), "candidate or assessment contract changed");
            if Request.Dependency_Fingerprint = Prior.Dependency_Fingerprint
              and then Request.Profile_Fingerprint = Prior.Profile_Fingerprint
            then
               AQ.Storage.Close (Store);
               Close;
               Complete_Checks;
               return;
            end if;
            Ada.Text_IO.Put_Line
              ("Reassessing run" & Previous.Assessment_Run'Image & " dependencies changed="
               & Boolean'Image (Request.Dependency_Fingerprint /= Prior.Dependency_Fingerprint)
               & " profile changed=" & Boolean'Image (Request.Profile_Fingerprint /= Prior.Profile_Fingerprint));
            Request.Attempt_Identity := B (Hash (Key & T (Previous.Request_Digest) & AO.Image (AO.Digest (Request))));
            Require (AO.Parse_Operation_Id ("qm-audit:" & T (Request.Attempt_Identity), Request.Operation),
                     "replacement operation identity invalid");
            Failed_Run := Previous.Assessment_Run;
         end;
      elsif Work.State = M.Awaiting_Candidate then
         Candidate.Candidate_Id := B (Id);
         Candidate.Manifest_Digest := B (AO.Image (Request.Candidate_Manifest));
         Candidate.Request_Digest := B (AO.Image (AO.Digest (Request)));
         Candidate.Candidate_Source := Request.Source_Fingerprint;
      else
         Recover_Pending (Key);
      end if;
      if Replacing or else Rechecking then Resume_Successor; end if;
      Require (Candidate.Manifest_Digest = AO.Image (Request.Candidate_Manifest)
               and then Candidate.Candidate_Source = Request.Source_Fingerprint, "candidate input changed");
      SI.Preflight (Runner, Arg (8), Arg (3), T (Work.Planned_Source_Fingerprint), Candidate, Before, After, Status);
      Check;
      --  Keep the three Is_Current checks, but distinguish unavailable
      --  evidence from a confirmed change to the candidate's bytes.
      declare
         package CS renames AQ.Candidate_Sources;
         use type AO.Manifest_Digest;
         Current : constant CS.View :=
           CS.Resolve (CS.Registered_Path (Source), CS.Identity (Source), T (Settings.Model_Runner_Executable));
      begin
         Require (CS.Manifest (Current) = CS.Manifest (Source), "candidate manifest changed after preflight");
         Require (CS.Fingerprint (Current) = CS.Fingerprint (Source), "candidate source fingerprint changed");
         Require (CS.Producer_Fingerprint (Current) = CS.Producer_Fingerprint (Source),
                  "candidate producer fingerprint changed");
      end;
      if Ordinary then
         Require (QM_Candidate_Scope.Accepted (QM_Candidate_Scope.Inspect
           (T (Settings.Improve_State), T (Work.Improve_Plan_Id), Positive (Work.Improve_Revision),
            T (Work.Improve_Content_SHA256), T (Work.Improve_Task_Id), Before, After)), "outside approved task");
      elsif Audit_Scope.Wrong_Output_Only (Before, After) then
         if Work.State = M.Awaiting_Candidate then Advance (M.Candidate_Assessing); end if;
         AQ.Storage.Close (Store);
         Repairs.Reject_Output (DB, Candidate, Settings.Remediation_Attempts, Status);
         Check;
         Repair;
         return;
      else
         Require (Audit_Scope.Audit_Only (Before, After), "refusing an out-of-scope candidate");
      end if;
      if Arg (4) = "--measure-approved" and then not Rechecking and then Compiler_Rejected (Source) then
         return;
      end if;
      Check_Documentation (Source);
      if Work.State = M.Awaiting_Candidate then Advance (M.Candidate_Assessing); end if;
      Close;
      Snapshot := Execution.Execute_Candidate (Store, Request, Worker, Source, Policy.Value);
      AQ.Storage.Close (Store);
      if Snapshot.State = AO.Failed then Check_Bindings (Source); end if;
      Require (Snapshot.Found and then Snapshot.State = AO.Completed and then Snapshot.Run_Id > Failed_Run
               and then Snapshot.Digest = AO.Digest (Request),
               "measurement incomplete project=" & Arg (3) & " run=" & Snapshot.Run_Id'Image
               & " state=" & Snapshot.State'Image & " found=" & Snapshot.Found'Image
               & " digest_matches=" & Boolean'Image (Snapshot.Digest = AO.Digest (Request))
               & " operation=" & AO.Image (Request.Operation));
      Open;
      if Rechecking then
         Require (Work.State = M.Candidate_Verifying and then QM.Candidates.Encode (Previous) =
                    QM.Candidates.Encode (Candidate), "candidate changed while remeasuring");
         Candidate.Request_Digest := B (AO.Image (Snapshot.Digest));
         Candidate.Assessment_Run := Snapshot.Run_Id;
         S.Advance_Candidate
           (DB, Candidate, Work.State, Work.State, Row.Generation, T (Fence.Owner), Fence.Generation, Clock,
            "new assessment after dependency or profile change", Status, New_Measurement => True);
         Check;
      elsif Replacing then
         Require (Work.State = M.Candidate_Assessing and then QM.Candidates.Encode (Previous) =
                    QM.Candidates.Encode (Candidate), "candidate changed while recovering measurement");
         Candidate.Request_Digest := B (AO.Image (Snapshot.Digest));
         Candidate.Assessment_Run := Snapshot.Run_Id;
         S.Advance_Candidate
           (DB, Candidate, Work.State, M.Candidate_Verifying, Row.Generation, T (Fence.Owner), Fence.Generation,
            Clock, "completed replacement for pending assessment", Status, New_Measurement => True);
         Check;
      else
         Require (Work.State = M.Candidate_Assessing and then Candidate.Candidate_Id = Id
                  and then Candidate.Request_Digest = AO.Image (Snapshot.Digest), "measurement subject changed");
         Candidate.Assessment_Run := Snapshot.Run_Id;
         Advance (M.Candidate_Verifying);
      end if;
      Ada.Text_IO.Put_Line ("Audit candidate " & Id & " measured in run" & Snapshot.Run_Id'Image);
   end;
   Close;
   Complete_Checks;
exception
   when others =>
      if AQ.Storage.Is_Open (Store) then AQ.Storage.Close (Store); end if;
      raise;
end Measure;
