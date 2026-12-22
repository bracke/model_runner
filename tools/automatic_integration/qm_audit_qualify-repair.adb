with Quality_Manager.Integrations.Processes;

separate (QM_Audit_Qualify)
procedure Repair is
   package Processes renames QM.Integrations.Processes;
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
      Processes.Execute (Input, Output);
      if not Output.Started or else Output.Timed_Out or else Output.Cancelled or else Output.Output_Exceeded
        or else Output.Exit_Status /= 0 or else T (Output.Standard_Output) /= "correction-v1 " & Id & ASCII.LF
      then
         Result := Make_Result (Not_Ready, "native correction not acknowledged " & Id);
      else
         Result := Make_Result (Success);
      end if;
   end Reset;
begin
   Repairs.Resume (DB, T (Selected), Settings.Remediation_Attempts, Reset'Access, Status);
   Check;
   Correcting := True;
   Ada.Text_IO.Put_Line ("Independent rejection retained, original task requeued " & T (Selected));
end Repair;
