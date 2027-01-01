with Quality_Manager.Integrations.Processes;
with Ada.Environment_Variables;

separate (QM_Audit_Qualify)
procedure Recheck_Receipts is
   package Processes renames QM.Integrations.Processes;
   package F renames Model_Runner.Framework;
   Store : F.Stores.Store;
   Proof : F.Records.Item;
   Err : Model_Runner.Errors.Error_Info;
   Input : Processes.Request;
   Output : Processes.Execution_Result;
   Native : QM.Candidates.Native_Identity renames Candidate.Native;
   Budget : constant Positive := (if Arg (4) = "--recheck-approved" then 2_100 else 300);
   Deadline : constant Seconds := Seconds'Min (Seconds'Value (T (Lease.Payload)), Clock + Seconds (Budget));
   Previous : Unbounded_String;
   function Diagnostic return String is
      Raw : constant String := T (Output.Error_Output);
      function Has (Text : String) return Boolean is (Ada.Strings.Fixed.Index (Raw, Text) > 0);
      Marker : constant String := "audit receipt check ";
      Pos : constant Natural := Ada.Strings.Fixed.Index (Raw, Marker);
   begin
      if Output.Timed_Out then return "timed out";
      elsif Output.Cancelled then return "cancelled";
      elsif Output.Output_Exceeded then return "output limit";
      elsif not Output.Started then return "not started";
      elsif Has ("audit project changed during recovery") then return "project recovery changed state";
      elsif Has ("different audit verification subject") then return "verification binding changed";
      elsif Has ("native audit failed") then return "different failure receipt";
      elsif Has ("checker digest or mode changed") then return "checker digest or mode changed";
      elsif Has ("unrecognized audit failure") then return "not an enrolled audit infrastructure failure";
      elsif Has ("independent check failed") then return "independent check failed, see the new verification";
      elsif Has ("unrecognized build failure") then return "failure is not a namespace error";
      elsif Has ("foreign verification output") then return "verification output provenance differs";
      elsif Has ("invalid verification output") then return "verification result binding differs";
      elsif Has ("verification binding changed") then return "native verification binding changed";
      elsif Has ("different audit workspace") then return "workspace mismatch";
      elsif Has ("fresh audit verification failed") then return "new check failed";
      elsif Has ("audit check authority expired") then return "lease expired";
      elsif Has ("invalid enrolled project") then return "project identity mismatch";
      elsif Has ("STORAGE_ERROR") then return "storage error";
      elsif Has ("CONSTRAINT_ERROR") then return "constraint error";
      elsif Pos > 0 then
         declare
            First : constant Positive := Pos + Marker'Length;
            Last : Natural := First;
         begin
            while Last <= Raw'Last and then Last - First < 40
              and then Raw (Last) in 'A' .. 'Z' | '0' .. '9' | '-'
            loop
               Last := Last + 1;
            end loop;
            return "native error " & Raw (First .. Last - 1);
         end;
      end if;
      return "missing acknowledgement";
   end Diagnostic;
begin
   if not Receipt_Only and then (Ordinary or else Arg (4) /= "--qualify") then return; end if;
   Previous := B (Verification);
   F.Stores.Open_To_Read (Store, Arg (3), Err);
   Require (Model_Runner.Errors.Is_Ok (Err), "cannot open audit project");
   F.Stores.Read (Store, F.Verification_Area, T (Previous), Proof, Err);
   F.Stores.Close (Store);
   Require (Model_Runner.Errors.Is_Ok (Err), "audit receipt unavailable");
   if F.Records.Get (Proof, "passed") = "true" then return; end if;
   Require (F.Records.Get (Proof, "passed") = "false" and then F.Records.Get (Proof, "task") = T (Native.Task_Id)
            and then F.Records.Get (Proof, "generation") = Image (Native.Generation),
            "different failed verification");
   Require (Receipt_Only, "independent receipt check required for " & T (Previous));
   Require (not GNAT.OS_Lib.Is_Symbolic_Link (Arg (10)) and then File_Hash (Arg (10)) = Arg (11),
            "different recheck tool");
   if Ordinary then
      Require (Repair_Authority.Allows (Arg (14), Arg (15), Work, Settings.Remediation_Attempts, Deadline, True),
               "signed repair grant does not cover the check");
   end if;
   Input.Executable := B (Arg (10));
   Require (Deadline > Clock and then Eligible (Work) and then Work.State = M.Candidate_Verifying,
            "verification lease or candidate changed");
   Input.Working_Directory := Work.Project.Canonical_Path;
   --  Processes starts with an empty environment. Use the same executable
   --  search path as native verification, without inheriting credentials.
   Input.Environment.Append (B ("PATH=" & Ada.Environment_Variables.Value ("PATH", "/usr/bin:/bin")));
   if not Ordinary then
      Input.Environment.Append (B ("HOME=/home/bent"));
   end if;
   Input.Timeout_Seconds := Natural (Deadline - Clock);
   Require (Input.Timeout_Seconds in 1 .. Budget, "expired verification deadline");
   Input.Output_Limit := 4096;
   Input.Arguments := [Work.Project.Canonical_Path, Candidate.Candidate_Id, Native.Task_Id,
                       B (Image (Native.Generation)), Native.Project_Id, Native.Workspace_Id,
                       Native.Invocation_Id, B (Image (Deadline))];
   Processes.Execute (Input, Output);
   Require (Output.Started and then not Output.Timed_Out and then not Output.Cancelled
            and then not Output.Output_Exceeded and then Output.Exit_Status = 0 and then Verification /= Previous,
            "audit receipt recheck failed for " & T (Previous) & " exit" & Output.Exit_Status'Image & " " & Diagnostic);
   Ada.Text_IO.Put_Line ("Retained failed receipt " & T (Previous) & ", verified candidate " & Verification);
end Recheck_Receipts;
