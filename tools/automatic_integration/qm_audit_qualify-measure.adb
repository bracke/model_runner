with QM_Candidate_Scope;
with Jsonlib.Documents;
with Jsonlib.Errors;
with Jsonlib.Parsers;
with Ada_Quality.Operation_Execution;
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
               return;
            end if;
            Ada.Text_IO.Put_Line
              ("Reassessing run" & Previous.Assessment_Run'Image & " dependencies changed="
               & Boolean'Image (Request.Dependency_Fingerprint /= Prior.Dependency_Fingerprint)
               & " profile changed=" & Boolean'Image (Request.Profile_Fingerprint /= Prior.Profile_Fingerprint));
            Request.Attempt_Identity := B (Hash (Key & T (Previous.Request_Digest) & AO.Image (AO.Digest (Request))));
            Require (AO.Parse_Operation_Id ("qm-audit:" & T (Request.Attempt_Identity), Request.Operation),
                     "replacement operation identity invalid");
            Candidate.Request_Digest := B (AO.Image (AO.Digest (Request)));
         end;
      elsif Work.State = M.Awaiting_Candidate then
         Candidate.Candidate_Id := B (Id);
         Candidate.Manifest_Digest := B (AO.Image (Request.Candidate_Manifest));
         Candidate.Request_Digest := B (AO.Image (AO.Digest (Request)));
         Candidate.Candidate_Source := Request.Source_Fingerprint;
      end if;
      Require (Candidate.Request_Digest = AO.Image (AO.Digest (Request)), "candidate request changed on replay");
      SI.Preflight (Runner, Arg (8), Arg (3), T (Work.Planned_Source_Fingerprint), Candidate, Before, After, Status);
      Check;
      Require (AQ.Candidate_Sources.Is_Current (Source), "candidate source changed");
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
      if Work.State = M.Awaiting_Candidate then Advance (M.Candidate_Assessing); end if;
      Close;
      Snapshot := Execution.Execute_Candidate (Store, Request, Worker, Source, Policy.Value);
      AQ.Storage.Close (Store);
      Require (Snapshot.Found and then Snapshot.State = AO.Completed and then Snapshot.Run_Id > 0
               and then Snapshot.Digest = AO.Digest (Request), "measurement incomplete");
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
      else
         Require (Work.State = M.Candidate_Assessing and then Candidate.Candidate_Id = Id
                  and then Candidate.Request_Digest = AO.Image (Snapshot.Digest), "measurement subject changed");
         Candidate.Assessment_Run := Snapshot.Run_Id;
         Advance (M.Candidate_Verifying);
      end if;
      Ada.Text_IO.Put_Line ("Audit candidate " & Id & " measured in run" & Snapshot.Run_Id'Image);
   end;
exception
   when others =>
      if AQ.Storage.Is_Open (Store) then AQ.Storage.Close (Store); end if;
      raise;
end Measure;
