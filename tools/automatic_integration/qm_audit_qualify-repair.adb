with Quality_Manager.Integrations.Processes;
with Ada_Quality.History;
with Ada_Quality.Indicators;
with Ada_Quality.Reporting.Candidates;
with Improve.Operations;
with Repair_Feedback;

separate (QM_Audit_Qualify)
procedure Repair is
   package Processes renames QM.Integrations.Processes;
   --  Resume may run in a later service after renewal. Reopen only the
   --  immutable plan and the exact pair of assessments in the receipt.
   function Feedback (Job : S.Schema.Work_Item; Subject : QM.Candidates.Evidence;
                      Why : Repairs.Reason) return String is
      package Reports renames AQ.Reporting;
      package RC renames Reports.Candidates;
      use type AQ.History.Comparison_Status;
      Config : constant Improve.Config.Settings := Improve.Config.Load (T (Settings.Improve_Config));
      Limits : constant Improve.Storage.Persistence_Limits := Improve.Operations.Storage_Limits (Config);
      Store : Improve.Storage.Store;
      Plan : Improve.Model.Plan_Revision;
      Targets : AQ.Indicators.Indicator_Set := [others => False];
      Policy : constant AQ.Policy.Load_Result := AQ.Policy.Load (T (Settings.Quality_Policy));
      Session : Reports.Session;
      Manifest : AO.Manifest_Digest;
      Request : AO.Request_Digest;
      Answer : Unbounded_String;
   begin
      Require (AO.Parse_Manifest_Digest (T (Subject.Manifest_Digest), Manifest)
               and then AO.Parse_Request_Digest (T (Subject.Request_Digest), Request), "missing feedback binding");
      Improve.Storage.Open (Store, T (Settings.Improve_State), False, Limits => Limits);
      Plan := Improve.Storage.Load (Store, T (Job.Improve_Plan_Id), Job.Improve_Revision, Limits);
      Improve.Storage.Close (Store);
      Require (Policy.Success and then AQ.Policy.Fingerprint (Policy.Value) = Job.Effective_Policy_Digest
               and then Improve.Model.Plan_Content_Fingerprint (Plan) = Job.Improve_Content_SHA256
               and then Plan.Baseline.Run_Id = Job.Baseline_Assessment_Run, "feedback plan changed");
      for Task_Item of Plan.Tasks loop
         if Task_Item.Id = Job.Improve_Task_Id then
            for Finding of Plan.Findings loop
               if Task_Item.Finding_Keys.Contains (B (Improve.Model.Finding_Key (Finding))) then
                  Targets (Finding.Indicator) := True;
               end if;
            end loop;
         end if;
      end loop;
      Reports.Open (Session, T (Settings.Quality_Database), Improve.Operations.Quality_Load_Limits (Config));
      Require (Reports.Database_Identity (Session) = T (Job.Project.Quality_Database_Id), "feedback store changed");
      if Why in Repairs.Compilation then
         declare
            Before : constant Reports.Assessment_Record :=
              Reports.Read_Assessment (Session, Job.Baseline_Assessment_Run);
            Detail : constant String := Repairs.Compilation_Detail (Fence, Subject);
         begin
            Reports.Close (Session);
            Require (Detail /= "" and then Before.Run.Source_Id = Job.Planned_Source_Fingerprint
                     and then Repair_Scope.Selected (Plan), "compiler feedback subject changed");
            return Detail & Repair_Feedback.Objective
              (Before, Targets, T (Plan.Findings.First_Element.Relative_Path), Policy.Value.Maximum_Complexity);
         end;
      end if;
      declare
         Verdict : constant Reports.Project_Comparison := RC.Conclusion
           (RC.Compare (Session, Job.Baseline_Assessment_Run, Subject.Assessment_Run,
                        T (Subject.Candidate_Id), Manifest, Request));
         Before : constant Reports.Assessment_Record := Reports.Read_Assessment (Session, Job.Baseline_Assessment_Run);
         After : constant RC.Assessment_Record :=
           RC.Read (Session, Subject.Assessment_Run, T (Subject.Candidate_Id), Manifest);
      begin
         Require (Verdict.Selection.Status = AQ.History.Comparison_Available
                  and then Before.Run.Source_Id = Job.Planned_Source_Fingerprint
                  and then After.Digest = Request and then After.Evidence.Run.Source_Id = Subject.Candidate_Source,
                  "feedback source changed");
         Answer := B (Repair_Feedback.Explain
           (Before, After.Evidence, Verdict.Changes, Targets, Subject.Target_Satisfied,
            (if Repair_Scope.Selected (Plan) then T (Plan.Findings.First_Element.Relative_Path) else ""),
            Policy.Value.Maximum_Complexity));
      end;
      Reports.Close (Session);
      return T (Answer);
   exception
      when others =>
         if Reports.Is_Open (Session) then Reports.Close (Session); end if;
         raise;
   end Feedback;

   procedure Reset
     (Job : S.Schema.Work_Item; Subject : QM.Candidates.Evidence;
      Why : Repairs.Reason; Id : String; Result : out Operation_Result) is
      Input : Processes.Request;
      Output : Processes.Execution_Result;
      Native : QM.Candidates.Native_Identity renames Subject.Native;
      Deadline : constant Seconds := Seconds'Min (Seconds'Value (T (Lease.Payload)), Clock + 300);
   begin
      if Job.Work_Id /= Selected or else Deadline <= Clock or else File_Hash (Arg (12)) /= Arg (13)
        or else not Eligible (Job)
      then
         Result := Make_Result (Stale_Evidence, "correction owner changed");
         return;
      end if;
      Input.Executable := B (Arg (12));
      Input.Working_Directory := Job.Project.Canonical_Path;
      Input.Timeout_Seconds := 300;
      Input.Output_Limit := 4096;
      Input.Arguments := [Job.Project.Canonical_Path, Subject.Candidate_Id, Native.Project_Id, Native.Task_Id,
                          B (Image (Native.Generation)), Native.Workspace_Id, Native.Invocation_Id,
                          B (Why'Image), B (Id), B (Image (Deadline))];
      if Why in Repairs.Missed_Target | Repairs.Introduced_Regression | Repairs.Compilation then
         declare
            Detail : constant String := Feedback (Job, Subject, Why);
         begin
            Require (Detail /= "", "no bound correction details");
            Input.Arguments.Append (B (Detail));
            Ada.Text_IO.Put_Line ("Repair feedback " & Detail);
         end;
      end if;
      Processes.Execute (Input, Output);
      if not Output.Started or else Output.Timed_Out or else Output.Cancelled or else Output.Output_Exceeded
        or else Output.Exit_Status /= 0 or else T (Output.Standard_Output) /= "correction-v1 " & Id & ASCII.LF
      then
         if Output.Exit_Status = 1 and then Output.Error_Output = "invalid correction arguments" & ASCII.LF then
            Result := Make_Result (Not_Ready, "native correction helper rejected the feedback arguments " & Id);
         else
            Result := Make_Result (Not_Ready, "native correction not acknowledged " & Id
                                   & " exit" & Output.Exit_Status'Image);
         end if;
      else
         Result := Make_Result (Success);
      end if;
   end Reset;
begin
   Repairs.Resume (DB, T (Selected), Authorized_Limit, Reset'Access, Status);
   Check;
   Correcting := True;
   Ada.Text_IO.Put_Line ("Independent rejection retained, original task requeued " & T (Selected));
end Repair;
