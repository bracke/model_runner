with Ada.Streams.Stream_IO;
with Ada.Command_Line;
with Ada.Directories;
with Ada.Environment_Variables;
with Quality_Manager.Candidates;
with GNAT.OS_Lib;
with Quality_Manager.Integrations.Processes;
with Verified_Replans;
with Verified_Replan_Helper;

separate (Repair_Recovery)
procedure Retire_Archived
  (DB : in out S.Store; Job : S.Schema.Work_Item; Plan : Improve.Model.Plan_Revision;
   Latest : Improve.Model.Assessment_Baseline; Owner : String; Fence : Interfaces.Unsigned_64;
   Replacement_Source : String := ""; Read_Working : access function return String := null)
is
   package C renames Ada.Command_Line;
   package Q renames Quality_Manager;
   subtype Seconds is Interfaces.Unsigned_64;
   function Clock return Seconds is (Seconds (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock)));
   function B (V : String) return Unbounded_String renames To_Unbounded_String;
   Root : constant String := T (Job.Project.Canonical_Path);
   Status : Operation_Result;
   package W renames Working_Replan;
   Working : constant Boolean := Working_Audit (Job);
   Audit : constant Boolean := Working or else Audit_Scope.Archive_Subject (Job);
   package V renames Verified_Replans;
   Verified : constant Boolean := Working or else Audit_Scope.Verified_Audit (Job) or else Verified_Summary (Job);
   procedure Require (OK : Boolean; Detail : String) is
   begin
      if not OK then raise Program_Error with Detail; end if;
   end Require;
   procedure Check is
   begin
      Require (Status.Kind = Success, Message (Status));
   end Check;
   package Processes renames Q.Integrations.Processes;
   package I renames Q.Identities;
   Archive_Helper : constant String :=
     (if Verified then Verified_Replan_Helper.SHA else
        "67327c9a0ecca6b9ad7b2f55dec26f439c68137d400a04526dd7b2ccc1bc4cd9");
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

   Archive : constant String :=
     (if Working then W.Archive elsif Verified then V.Archive (Audit)
      elsif Audit then "d7101ec7a3dae1d70395853cd035485e5b4303b54183876ae4cf9cb52feaa3f0"
      else "487ee9adc92f89711241f2b70dbd9ca13454ec315bb73602821029ab3fa4b758");
   Reason : constant String := "archived-stale-v1:" & Archive;
   Helper : constant String := Ada.Directories.Containing_Directory (C.Command_Name) &
     (if Verified then "/qm_retire_verified-" else "/qm_retire_archived-") &
     Archive_Helper (1 .. 12);
   Key : constant String := T (Job.Work_Id);
   Resource : constant String := "project-execution:" & I.Canonical_Digest
     ([I.Text_Value (T (Job.Project.Quality_Database_Id)),
       I.Number_Value (Seconds (Job.Project.Quality_Project_Id)), I.Text_Value (Root)]);
   Value : Q.Candidates.Evidence;
   Epoch : aliased S.Candidate_Fence;
   Lease, Row : S.Stored_Entity;
   Generation : Seconds := 0;
   Leased : Boolean := False;
   Candidate : constant String :=
     (if Working then W.Candidate elsif Verified then V.Candidate (Audit)
      elsif Audit then Audit_Scope.Archived_Candidate
      else "401f005aa01018310fac88f990ac74ccc493c5c153e13461034c00774e3dbba7");
   Space : constant String := (if Working then W.Space
     elsif Verified then V.Workspace (Audit) elsif Audit then "WS-000009" else "WS-000022");
   Task_Id : constant String := (if Working then W.Task_Id
     elsif Verified then V.Task_Id (Audit) elsif Audit then "TASK-197" else "TASK-001");
   Input : Processes.Request;
   Output : Processes.Execution_Result;
   procedure Reload is
   begin
      S.Read (DB, Key, Row, Status);
      Check;
      S.Read_Candidate (DB, Key, Value, Status, Epoch'Access);
      Check;
      S.Read (DB, "lease:" & Resource, Lease, Status);
      Check;
      Require (Value.Candidate_Id = Candidate and then not Row.Terminal
               and then Value.Native.Project_Id = Plan.Native_Project_Id and then Value.Native.Task_Id = Task_Id
               and then Value.Native.Generation = (if Verified then 1 elsif Audit then 2 else 22)
               and then Value.Native.Workspace_Id = Space
               and then Length (Value.Qualification_Digest) = 0 and then Length (Value.Integration_Operation) = 0
               and then Length (Value.Integrated_Native_Source) = 0 and then Length (Value.Final_Verification) = 0,
               "archived execution differs");
   end Reload;
begin
   Require ((Verified or else Audit or else (Job.Project.Quality_Project_Id = 2 and then Job.Origin = M.Campaign
                             and then Job.Baseline_Assessment_Run = 79
                             and then Job.Planned_Source_Fingerprint = "737378c25ded37d4"))
            and then Job.State in M.Candidate_Verifying | M.Blocked
            and then (if Working then Latest.Run_Id >= Job.Baseline_Assessment_Run
                      and then Read_Working /= null and then Replacement_Source /= ""
                      and then Plan.Working_Source_Id /= Replacement_Source
                      else Latest.Run_Id > Job.Baseline_Assessment_Run
                      and then Job.Planned_Source_Fingerprint /= Latest.Source_Id)
            and then Latest.Project_Id = Job.Project.Quality_Project_Id
            and then Latest.Source_Id = Ada_Quality.Checks.Source_Fingerprint (Root)
            and then Repair_Recovery.Bound (Job, Plan) and then not GNAT.OS_Lib.Is_Symbolic_Link (Helper)
            and then File_Hash (Helper) = Archive_Helper, "archive scope or helper changed");
   Reload;
   Require (Row.State = Job.State'Image and then (Job.State /= M.Blocked or else Epoch.Cause = Reason),
            "different blocked operation");
   --  Each assessment reserves and releases the execution resource. Its
   --  generation advances independently of the sealed candidate's event.
   --  Working-only drift may leave the original expired candidate fence.
   Require ((Seconds'Value (T (Lease.Payload)) = 0
             or else (Working and then Lease.Generation = Epoch.Generation and then Lease.State = Epoch.Owner
                      and then Seconds'Value (T (Lease.Payload)) <= Clock)
             or else (Lease.State = Reason and then Seconds'Value (T (Lease.Payload)) <= Clock))
            and then ((Job.State = M.Candidate_Verifying and then (Verified or else Audit or else Epoch.Generation = 37)
                       and then (Lease.Generation > Epoch.Generation or else
                         (Working and then Lease.Generation = Epoch.Generation and then Lease.State = Epoch.Owner)))
                      or else (Job.State = M.Blocked and then Epoch.Owner = Reason
                               and then Lease.Generation >= Epoch.Generation)),
            "archive lease unavailable");
   S.Renew_Exclusive_Lease (DB, "active-coordinator", Owner, Fence, Clock, Clock + 900, Status);
   Check;
   S.Acquire_Exclusive_Lease (DB, Resource, Reason, Clock, Clock + 900, Generation, Status);
   Check;
   Leased := True;
   Reload;
   Require (Lease.State = Reason and then Lease.Generation = Generation
            and then Seconds'Value (T (Lease.Payload)) > Clock and then Row.State = Job.State'Image,
            "archive lease changed");
   Require (Latest.Source_Id = Ada_Quality.Checks.Source_Fingerprint (Root), "project changed before retirement");
   if Working then
      Require (Read_Working.all = Replacement_Source,
               "working source changed before retirement");
   end if;
   Input.Executable := B (Helper);
   Input.Working_Directory := Job.Project.Canonical_Path;
   Input.Environment.Append (B ("PATH=" & Ada.Environment_Variables.Value ("PATH", "/usr/bin:/bin")));
   Input.Timeout_Seconds := 300;
   Input.Output_Limit := 4096;
   Input.Arguments := [Value.Candidate_Id, Value.Native.Invocation_Id, Lease.Payload];
   Processes.Execute (Input, Output);
   Require (Output.Started and then not Output.Timed_Out and then not Output.Cancelled
            and then not Output.Output_Exceeded and then Output.Exit_Status = 0
            and then Output.Standard_Output = "archived " & Archive & ASCII.LF,
            "archive owner did not acknowledge, exit" & Output.Exit_Status'Image &
              (if Verified then " " & T (Output.Error_Output) else ""));
   S.Renew_Exclusive_Lease (DB, "active-coordinator", Owner, Fence, Clock, Clock + 900, Status);
   Check;
   if Job.State = M.Candidate_Verifying then
      S.Advance_Candidate (DB, Value, Job.State, M.Blocked, Row.Generation, Reason,
                           Generation, Clock, Reason, Status);
      Check;
      Reload;
   end if;
   Require (Epoch.Cause = Reason, "missing archive receipt");
   S.Advance_Candidate (DB, Value, M.Blocked, M.Superseded, Row.Generation, Reason,
                        Generation, Clock, Reason, Status);
   Check;
   S.Release_Lease (DB, Resource, Reason, Generation, Status);
   Check;
   Leased := False;
   Ada.Text_IO.Put_Line ("Retired archived " & Space & " with verification " &
                         (if Working then W.Proof & " " elsif Verified then V.Proof (Audit) & " "
                          elsif Audit then "VER-000209 " else "VER-000023 ")
                         & Archive);
exception
   when others =>
      if Leased then
         S.Release_Lease (DB, Resource, Reason, Generation, Status);
         Check;
      end if;
      raise;
end Retire_Archived;
