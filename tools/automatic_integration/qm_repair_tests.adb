with Quality_Manager.Backlog;
with GNAT.SHA256;
with Audit_Scope;
with Ada.Text_IO;
with Ada.Command_Line;
with Ada_Quality.Execution;
with Quality_Manager.Compiler_Diagnostics;
with Quality_Manager.Candidates;
with Quality_Manager.Storage.Corrections;
with Repair_Compiler;
with Ada.Strings.Fixed;
with Ada_Quality.History;
with Ada_Quality.Reporting;
with Repair_Feedback;
with Ada.Strings.Unbounded;
with Ada_Quality.Types;
with Ada_Quality.Checks;
with Improve.Incident_Planning;
with Improve.Model;
with Model_Runner.Framework.Records;
with Quality_Manager.Policies;
with Repair_Projects;
with Ada.Directories;
with Repair_Locks;
with Repair_Recovery;
with Verified_Replans;
with Working_Replan;
with Quality_Manager.Model;
with Quality_Manager.Storage.Schema;
with Repair_Scope;
procedure QM_Repair_Tests is
   LF : constant Character := ASCII.LF;
   function OK (S : String) return Boolean is (Repair_Scope.Comments_Only ("X" & LF, S));
begin
   declare
      package Q renames Quality_Manager.Backlog;
      Old : constant String := Q.Key_Of (1, "SRC-03", "old");
      Newer : constant String := Q.Key_Of (2, "TST-03", "new");
      Earlier, Latest, Unknown : Q.Keys.Set;
      Item, Loaded : Q.Snapshot;
      Rejected : Boolean := False;
   begin
      Item.Latest := [others => 1];
      Earlier.Include (Old);
      Latest.Include (Old);
      Latest.Include (Newer);
      Item.Findings := Q.Retain (Earlier, Latest, Unknown, False);
      Item.Pending (1) := True;
      Loaded := Q.Decode (Q.Encode (Item));
      pragma Assert (Q.May_Repair (Loaded, 1, Old) and then not Q.May_Repair (Loaded, 2, Newer));
      pragma Assert (not Q.May_Inspect (Loaded, 2));
      pragma Assert (not Q.May_Repair (Loaded, 1, Q.Key_Of (1, "SRC-03", "later")));
      pragma Assert (Q.May_Inspect ((others => <>), 2));
      Latest.Delete (Old);
      Unknown.Include ("1SRC-03");
      pragma Assert (Q.Retain (Earlier, Latest, Unknown, False).Contains (Old));
      Unknown.Clear;
      pragma Assert (Q.Retain (Earlier, Latest, Unknown, True).Contains (Old));
      pragma Assert (Q.Retain (Earlier, Latest, Unknown, False).Contains (Newer));
      Item.Active (2) := True;
      pragma Assert (not Q.May_Inspect (Item, 1) and then Q.May_Inspect (Item, 2));
      Item.Required (2) := Q.Source_Only;
      Item.Assessed (2) := "1234567890abcdef";
      Loaded := Q.Decode (Q.Encode (Item));
      pragma Assert (not Q.Needs_Assessment (Loaded, 2, "1234567890abcdef"));
      pragma Assert (Q.Needs_Assessment (Loaded, 2, "2234567890abcdef"));
      pragma Assert (not Q.Needs_Assessment (Loaded, 1, "2234567890abcdef"));
      pragma Assert (Repair_Recovery.Stale_Assessment (Loaded, 2, "2234567890abcdef"));
      Loaded.Active (2) := False;
      pragma Assert (Repair_Recovery.Stale_Assessment (Loaded, 2, "2234567890abcdef"));
      pragma Assert (not Repair_Recovery.Stale_Assessment (Loaded, 2, "1234567890abcdef"));
      pragma Assert (not Repair_Recovery.Stale_Assessment (Loaded, 2, ""));
      pragma Assert (not Repair_Recovery.Stale_Assessment (Loaded, 1, "1234567890abcdef"));
      Loaded := Q.Decode (Q.Encode (Item));
      Loaded.Required (2) := Q.Hold;
      pragma Assert (not Q.Needs_Assessment (Loaded, 2, "2234567890abcdef"));
      Loaded.Required (2) := Q.Full;
      pragma Assert (Q.Needs_Assessment (Loaded, 2, "1234567890abcdef"));
      declare
         Base : constant String := "1234567890abcdef";
         Applied : constant String := "2234567890abcdef";
         Data : constant String := "source_fingerprint=" & Base & LF & "covered=19" & LF & "total=20";
         Proof : constant Q.Coverage_Proof := (Base, Applied, GNAT.SHA256.Digest (Data));
      begin
         Item.Documentation (2) := Proof;
         Loaded := Q.Decode (Q.Encode (Item));
         pragma Assert (Q.Carry_Forward (Loaded.Documentation (2), Applied, Data) =
           "source_fingerprint=" & Applied & LF & "covered=19" & LF & "total=20" & LF
           & "documentation_predecessor=" & Base & ":" & Proof.Report & LF);
         pragma Assert (Q.Carry_Forward (Proof, Base, Data) = "");
         pragma Assert (Q.Carry_Forward (Proof, Applied, Data & "0") = "");
         pragma Assert (Q.Carry_Forward (Loaded.Documentation (3), Applied, Data) = "");
      end;
      begin
         Loaded := Q.Decode (Q.Encode (Item) & "x");
      exception
         when Constraint_Error => Rejected := True;
      end;
      pragma Assert (Rejected);
   end;
   declare
      use Ada.Strings.Unbounded;
      package CD renames Quality_Manager.Compiler_Diagnostics;
      package SC renames Quality_Manager.Storage.Corrections;
      package E renames Ada_Quality.Execution;
      use type E.Run_Status;
      Subject : Quality_Manager.Candidates.Evidence;
      Fence : Quality_Manager.Storage.Candidate_Fence;
      Unit_Name : constant String := "ada_quality_summary-criteria.adb";
      File : constant String := Unit_Name & ":23:25: error: ";
      Text : constant String := File & """Sort_Scope_Image"" is undefined" & LF
        & Unit_Name & ":28:07: error: missing case values: ""Default_Sort"" .. ""Sort_Findings""" & LF;
      function Inspect (Log : String; Reference, Completed : Boolean := True) return CD.Report is
        (CD.Inspect (Subject, Unit_Name, Reference, Completed, 4, Log));
   begin
      Subject.Candidate_Id := To_Unbounded_String ("candidate-a");
      pragma Assert (CD.Detail (Inspect (Text, False)) = "");
      pragma Assert (CD.Detail (Inspect (Text, True, False)) = "");
      pragma Assert (CD.Detail (Inspect ("other-" & Text (1 .. Ada.Strings.Fixed.Index (Text, "" & LF)))) = "");
      pragma Assert (CD.Detail (Inspect (File & "file ""dep.ads"" not found")) = "");
      pragma Assert (CD.Detail (Inspect (File & """untrusted text"" is undefined")) = "");
      declare
         Rejection : constant CD.Report := Inspect (Text);
         Receipt : constant String := CD.Receipt (Rejection, Subject);
         Detail : constant String := CD.Detail (Rejection);
      begin
         pragma Assert (Ada.Strings.Fixed.Index (Detail, "23:25 undefined Sort_Scope_Image") > 0);
         pragma Assert (Ada.Strings.Fixed.Index (Detail, "28:07 missing case values Default_Sort .. Sort_Findings") >
                        0);
         pragma Assert (CD.Read (Receipt & "x", Subject) = "");
         Fence.Cause := To_Unbounded_String ("repair-exhausted:COMPILATION:" & Receipt);
         pragma Assert (SC.Renewable (Fence) and then SC.Compilation_Detail (Fence, Subject) = Detail);
         pragma Assert (not SC.Valid_Pending (Fence, Subject));
         Fence.Cause := To_Unbounded_String ("repair-v1:COMPILATION:" & Receipt);
         pragma Assert (SC.Pending (Fence) and then SC.Compilation_Detail (Fence, Subject) = Detail);
         pragma Assert (SC.Valid_Pending (Fence, Subject));
         Subject.Candidate_Id := To_Unbounded_String ("candidate-b");
         pragma Assert (not SC.Valid_Pending (Fence, Subject));
         Fence.Cause := To_Unbounded_String ("repair-v1:INTRODUCED_REGRESSION:" & String'(1 .. 64 => 'a'));
         pragma Assert (not SC.Valid_Pending (Fence, Subject));
         Subject.Assessment_Run := 132;
         Subject.Preliminary_Report := To_Unbounded_String ("report");
         pragma Assert (SC.Valid_Pending (Fence, Subject));
         Replace_Element (Fence.Cause, Length (Fence.Cause), 'z');
         pragma Assert (not SC.Valid_Pending (Fence, Subject));
         pragma Assert (CD.Receipt (Rejection, Subject) = "" and then SC.Compilation_Detail (Fence, Subject) = "");
         pragma Assert (CD.Detail (Inspect (Unit_Name & ":11:27: warning: unrelated warning")) = "");
         pragma Assert (Ada.Strings.Fixed.Index (CD.Detail (Inspect
           (Unit_Name &
            ":15:06: warning: array aggregate using () is an obsolescent syntax, use [] instead [-gnatwj]")),
           "use [] for array aggregates") > 0);
         if Ada.Command_Line.Argument_Count in 2 .. 3 then
            declare
               function Build (N : Positive) return E.Run_Result is
                 (Repair_Compiler.Compile_Unit (Ada.Command_Line.Argument (N), "ada_quality_summary.gpr",
                                                Unit_Name, 300, 1_048_576));
               Before : constant E.Run_Result := Build (1);
               After : constant E.Run_Result := Build (2);
               Actual : constant CD.Report := CD.Inspect
                 (Subject, Unit_Name, Before.Status = E.Completed and Before.Exit_Code = 0,
                  After.Status = E.Completed and not After.Truncated, After.Exit_Code, To_String (After.Output));
            begin
               Ada.Text_IO.Put_Line ("Compiler feedback " & CD.Detail (Actual));
               pragma Assert (CD.Detail (Actual) = Detail);
               if Ada.Command_Line.Argument_Count = 3 then
                  declare
                     Bad : constant E.Run_Result := Build (3);
                     Warnings : constant String := CD.Detail (CD.Inspect
                       (Subject, Unit_Name, Before.Status = E.Completed and Before.Exit_Code = 0,
                        Bad.Status = E.Completed and not Bad.Truncated, Bad.Exit_Code, To_String (Bad.Output)));
                  begin
                     Ada.Text_IO.Put_Line ("Validation feedback " & Warnings);
                     pragma Assert (Ada.Strings.Fixed.Index (Warnings, "11:27 wrong array length") > 0
                       and then Ada.Strings.Fixed.Index (Warnings, "11:27 Constraint_Error") > 0
                       and then Ada.Strings.Fixed.Index (Warnings, "obsolescent") = 0);
                  end;
               end if;
            end;
         end if;
      end;
   end;
   declare
      use Ada.Strings.Unbounded;
      use Ada_Quality.Types;
      Before, After : Ada_Quality.Reporting.Assessment_Record;
      Changes : Ada_Quality.History.Regression_Vectors.Vector;
      Row : Indicator_Result;
   begin
      Before.Run.Id := 79;
      After.Run.Id := 110;
      Row.Indicator := DOC_01;
      Row.Execution := Succeeded;
      Row.Compliance := Pass;
      Row.Measurement := (Integer_Value, 0);
      Before.Results.Append (Row);
      Row.Compliance := Violation;
      Row.Measurement := (Integer_Value, 978);
      Row.Evidence := To_Unbounded_String ("untrusted");
      After.Results.Append (Row);
      for N in 1 .. 100 loop
         Changes.Append (Ada_Quality.History.Regression'
           (DOC_01, Ada_Quality.History.Introduced_Finding, Null_Unbounded_String, Row.Evidence));
      end loop;
      declare
         Detail : constant String := Repair_Feedback.Explain (Before, After, Changes, [others => False], False);
         function Has (Part : String) return Boolean is (Ada.Strings.Fixed.Index (Detail, Part) /= 0);
      begin
         pragma Assert (Has ("Baseline 79 to candidate 110") and Has ("DOC-01") and Has ("100 INTRODUCED_FINDING")
                        and Has ("0 warnings") and Has ("978 warnings") and not Has ("untrusted"));
      end;
      declare
         F : Finding;
         Prefix : constant String := "source complexity exceeds configured limit in ";
      begin
         Row.Indicator := SRC_03;
         F.Indicator := SRC_03;
         F.Rule := To_Unbounded_String ("complexity");
         F.Relative_Path := To_Unbounded_String ("src/demo.adb");
         F.Message := To_Unbounded_String (Prefix & "Parse");
         Row.Findings.Append (F);
         Before.Results.Append (Row);
         pragma Assert (Repair_Feedback.Objective
           (Before, [SRC_03 => True, others => False], "src/demo.adb", 15) =
           " Target SRC-03. Limit 15 per routine. Baseline routine Parse.");
         Row.Findings.Clear;
         F.Message := To_Unbounded_String (Prefix & "untrusted text");
         Row.Findings.Append (F);
         After.Results.Append (Row);
         declare
            Detail : constant String := Repair_Feedback.Explain
              (Before, After, Changes, [SRC_03 => True, others => False], False, "src/demo.adb", 15);
         begin
            pragma Assert (Ada.Strings.Fixed.Index (Detail, "Baseline routine Parse.") > 0
                           and Ada.Strings.Fixed.Index (Detail, "Reduce complexity in Parse again") > 0
                           and Ada.Strings.Fixed.Index (Detail, "untrusted") = 0);
         end;
      end;
   end;
   declare
      Existing : constant String := "roots=src/ada_quality-one.ads|src/ada_quality-two.adb";
      Extended : constant String := Existing & "|src/ada_quality-two.ads";
   begin
      pragma Assert (Repair_Projects.Quality_Subset (Existing, Extended));
      pragma Assert (not Repair_Projects.Quality_Subset (Extended, Existing));
      pragma Assert (not Repair_Projects.Quality_Subset ("roots=src/", Extended));
      pragma Assert (not Repair_Projects.Quality_Subset (Existing & "|", Extended));
      pragma Assert (not Repair_Projects.Includes_Unit (Existing, "src/ada_quality-two.ads"));
      pragma Assert (Repair_Projects.Includes_Unit (Existing, "src/ada_quality-two.adb"));
   end;
   declare
      Path : constant String := "repair-test-coordinator.lock";
      Other : Repair_Locks.Guard;
   begin
      if Ada.Directories.Exists (Path) then raise Program_Error; end if;
      declare
         First : Repair_Locks.Guard;
      begin
         if not Repair_Locks.Try_Acquire (First, Path) or else Repair_Locks.Try_Acquire (Other, Path) then
            raise Program_Error with "conflicting planner did not yield";
         end if;
      end;
      if not Repair_Locks.Try_Acquire (Other, Path) then raise Program_Error with "lock leaked"; end if;
      Ada.Directories.Delete_File (Path);
   end;
   declare
      package IP renames Improve.Incident_Planning;
      use type IP.Action;
      use Ada.Strings.Unbounded;
      Source : constant String := "1234567890abcdef";
      Base : constant String (1 .. 64) := [others => 'a'];
      Head : constant String (1 .. 40) := [others => 'c'];
      Patch : constant String (1 .. 64) := [others => 'b'];
      Project : constant String := "PROJECT-1";
      File : constant String := "src/example.adb";
      Task_One : constant IP.Proposal := IP.Plan (Project, Source, Base, File, Base, Head, Patch);
      Before, After : Ada_Quality.Checks.Source_Analysis;
      procedure Reject (Path, Blob : String) is
         Bad : IP.Proposal;
         pragma Unreferenced (Bad);
      begin
         Bad := IP.Plan (Project, Source, Base, Path, Base, Head, Blob);
         raise Program_Error with "unsafe proposal";
      exception
         when Improve.Argument_Error => null;
      end Reject;
   begin
      if Task_One.Kind /= IP.Verify_Upstream
        or else Task_One.Identity /= IP.Plan (Project, Source, Base, File, Base, Head, Patch).Identity
        or else Task_One.Identity = IP.Plan (Project, Source, Patch, File, Base, Head, Patch).Identity
        or else IP.Plan (Project, Source, Base, File, Base).Kind /= IP.Generate_Correction
        or else IP.Plan (Project, Source, Base).Kind /= IP.Investigate_Prerequisite
      then raise Program_Error with "incorrect investigation routing"; end if;
      Reject ("src/../other.adb", Patch);
      Reject (File, Base);
      Reject (File, "");
      Before.Production_Files := 1;
      Before.Complexity_Violations := 1;
      Before.Maximum_Complexity := 59;
      After.Production_Files := 1;
      After.Maximum_Complexity := 12;
      if not IP.Improves_Complexity (Before, After) then raise Program_Error; end if;
      After.Review_Waivers := 1;
      if IP.Improves_Complexity (Before, After) then raise Program_Error; end if;
      After.Review_Waivers := 0;
      After.Production_Files := 0;
      if IP.Improves_Complexity (Before, After) then raise Program_Error; end if;
   end;
   declare
      package R renames Model_Runner.Framework.Records;
      Runtime : R.Item := R.Create ("task.runtime", 1, "TASK-001-STATE", 1);
   begin
      R.Set (Runtime, "state", "candidate");
      if not Repair_Recovery.Retry_In_Batch (1, 2, 2)
        or else Repair_Recovery.Retry_In_Batch (0, 2, 2)
        or else Repair_Recovery.Retry_In_Batch (1, 0, 2)
        or else Repair_Recovery.Retry_In_Batch (2, 2, 2)
        or else Repair_Recovery.Retry_In_Batch (1, 4, 2)
      then raise Program_Error with "retry outside signed batch"; end if;
      if Repair_Recovery.Unstarted (Runtime) then raise Program_Error with "missing generation"; end if;
      R.Set (Runtime, "generation", "0");
      if not Repair_Recovery.Unstarted (Runtime) then raise Program_Error with "initial candidate"; end if;
      R.Set (Runtime, "state", "accepted");
      if Repair_Recovery.Unstarted (Runtime) then raise Program_Error with "admitted task"; end if;
      declare
         Ready : R.Item := R.Create ("task.runtime", 1, "TASK-001-STATE", 2);
      begin
         R.Set (Ready, "state", "accepted");
         R.Set (Ready, "generation", "0");
         R.Set (Ready, "accepted_by", "quality-manager");
         R.Set (Ready, "moved_by", "quality-manager");
         pragma Assert (Repair_Recovery.Accepted_Unstarted (Ready, "TASK-001"));
         pragma Assert (not Repair_Recovery.Accepted_Unstarted (Ready, "TASK-002"));
         R.Set (Ready, "current_workspace", "WS-001");
         pragma Assert (not Repair_Recovery.Accepted_Unstarted (Ready, "TASK-001"));
      end;
      declare
         Data : constant String :=
           "{""schema_version"":1,""kind"":""work-operation"",""operation_id"":""op"",""project_identity"":""p"""
           & ",""source_fingerprint"":""s"",""task_id"":""t"",""task_revision"":""r"",""effective_task_revision"":""e"""
           & ",""execution_policy"":""c"",""execution_generation"":""0"",""execution_state"":""ready"""
           & ",""native_task_state"":""accepted"",""core_state"":""accepted"",""ready"":true,""readiness_reasons"":[]"
           & ",""workspace_id"":"""",""workspace_state"":""none"",""result"":""execution_error"""
           & ",""diagnostics"":[],""audit_reference"":""""}";
         function Rejected (Receipt : String := Data; Op : String := "op") return Boolean is
           (Repair_Recovery.Rejected_Before_Start (Runtime, Receipt, Op, "p", "s", "t", "r", "e", "c"));
      begin
         R.Set_Revision (Runtime, 2);
         R.Set (Runtime, "accepted_by", "quality-manager");
         if not Rejected or else Rejected (Data & "x") or else Rejected (Op => "other") then
            raise Program_Error with "preflight receipt binding";
         end if;
         R.Set (Runtime, "generation", "1");
         if Rejected then raise Program_Error with "started preflight"; end if;
         R.Set (Runtime, "generation", "0");
         R.Set (Runtime, "current_workspace", "ws");
         if Rejected then raise Program_Error with "active workspace"; end if;
         R.Remove (Runtime, "current_workspace");
         R.Set_Revision (Runtime, 1);
      end;
      R.Set (Runtime, "state", "candidate");
      R.Set (Runtime, "generation", "1");
      if Repair_Recovery.Unstarted (Runtime) then raise Program_Error with "previous execution"; end if;
      R.Set (Runtime, "generation", "0");
      R.Set (Runtime, "current_workspace", "workspace");
      if Repair_Recovery.Unstarted (Runtime) then raise Program_Error with "open workspace"; end if;
      declare
         Space : R.Item := R.Create ("runtime.workspace", 1, "workspace", 2);
         Call : R.Item := R.Create ("model.invocation", 1, "inv", 3);
         function Empty return Boolean is (Repair_Recovery.Empty_Failure (Runtime, Space, Call, "TASK-001", "1"));
      begin
         R.Set (Runtime, "state", "failed");
         R.Set (Runtime, "generation", "1");
         R.Set (Runtime, "active_agent", "agent");
         R.Set (Runtime, "last_result", "answer");
         R.Set (Space, "task", "TASK-001");
         R.Set (Space, "generation", "1");
         R.Set (Space, "agent", "agent");
         R.Set (Space, "status", "abandoned");
         R.Set (Call, "agent", "agent");
         R.Set (Call, "state", "completed");
         R.Set (Call, "task", "TASK-001");
         R.Set (Call, "generation", "1");
         R.Set (Call, "result", "answer");
         if Empty then raise Program_Error with "absent change inventory"; end if;
         R.Set (Runtime, "changed_files", "");
         if not Empty then raise Program_Error with "empty failed workspace"; end if;
         declare
            Agent : R.Item := R.Create ("runtime.agent", 1, "agent", 1);
            function Abandoned return Boolean is
              (Repair_Recovery.Abandoned_Publication (Runtime, Space, Agent, Call, "TASK-001"));
         begin
            R.Set (Agent, "task", "TASK-001");
            R.Set (Agent, "generation", "1");
            R.Set (Agent, "state", "failed");
            R.Set (Agent, "workspace", "workspace");
            R.Set (Agent, "invocation", "inv");
            R.Set (Agent, "result", "answer");
            pragma Assert (Abandoned);
            R.Set (Runtime, "changed_files", "src/preserved.ads");
            pragma Assert (not Abandoned);
            R.Set (Runtime, "changed_files", "");
            R.Set (Agent, "invocation", "different");
            pragma Assert (not Abandoned);
            R.Set (Agent, "invocation", "inv");
            R.Set (Agent, "state", "running");
            pragma Assert (not Abandoned);
            R.Set (Agent, "state", "failed");
            R.Set (Runtime, "state", "blocked");
            R.Set (Call, "state", "failed");
            pragma Assert (not Repair_Recovery.Abandoned_Publication (Runtime, Space, Agent, Call, "TASK-001", True));
            R.Set (Runtime, "blocking_reasons",
                   "MR-FRAMEWORK-0031 (name: the reply's length); its workspace workspace is given up");
            pragma Assert (Repair_Recovery.Abandoned_Publication (Runtime, Space, Agent, Call, "TASK-001", True));
            declare
               Failure : constant String := "MR-FRAMEWORK-0034 (name: the agent; detail: the agent ended with 2)";
               Reason : constant String := Failure & "; its workspace workspace is given up";
               function Retryable return Boolean is
                 (Repair_Recovery.Empty_Agent_Block (Runtime, Space, Agent, Call, "TASK-001", "1"));
            begin
               R.Set (Agent, "outcome", "blocked");
               R.Set (Agent, "summary", Reason);
               R.Set (Call, "failure", Failure);
               pragma Assert (not Retryable);
               R.Set (Runtime, "blocking_reasons", Reason);
               pragma Assert (Retryable);
               R.Set (Runtime, "changed_files", "src/keep.adb");
               pragma Assert (not Retryable);
               R.Set (Runtime, "changed_files", "");
               R.Set (Space, "status", "active");
               pragma Assert (not Retryable);
               R.Set (Space, "status", "abandoned");
               R.Set (Agent, "generation", "2");
               pragma Assert (not Retryable);
               R.Set (Agent, "generation", "1");
               R.Set (Call, "failure", "unresolved prerequisite");
               pragma Assert (not Retryable);
            end;
            pragma Assert (not Empty and then not Abandoned);
            R.Set (Runtime, "state", "failed");
            R.Set (Call, "state", "completed");
         end;
         R.Set (Call, "generation", "2");
         if Empty then raise Program_Error with "different execution generation"; end if;
         R.Set (Call, "generation", "1");
         R.Set (Space, "status", "active");
         if Empty then raise Program_Error with "active retry workspace"; end if;
         R.Set (Space, "status", "abandoned");
         R.Set (Runtime, "changed_files", "src/sample.adb");
         if Empty then raise Program_Error with "preserve partial changes"; end if;
      end;
   end;
   declare
      use Ada.Strings.Unbounded;
      use Quality_Manager.Model;
      Work : Quality_Manager.Storage.Schema.Work_Item;
      Base : Improve.Model.Assessment_Baseline;
      Source : constant String := "1234567890abcdef";
   begin
      Work.Project.Quality_Project_Id := 3;
      Work.Origin := Campaign;
      Work.Planned_Source_Fingerprint := To_Unbounded_String ("abcdef1234567890");
      Work.Baseline_Assessment_Run := 51;
      Base.Project_Id := 3;
      Base.Source_Id := To_Unbounded_String (Source);
      Base.Run_Id := 75;
      for State in Work_State loop
         Work.State := State;
         pragma Assert (Repair_Recovery.Stale_Verification (Work, Source) = (State = Candidate_Verifying));
         pragma Assert (not Repair_Recovery.Stale_Verification (Work, "abcdef1234567890"));
         pragma Assert (not Repair_Recovery.Stale_Verification (Work, ""));
         if not Repair_Recovery.Needs_Inspection (Work, "abcdef1234567890")
           or else Repair_Recovery.Needs_Inspection (Work, Source) /=
             (State in Awaiting_Assessment | Verifying | Needs_Intervention | Integration_Recovery)
         then raise Program_Error with "stale assessment hid pending work " & State'Image; end if;
         if Repair_Recovery.Obsolete (Work, Base, Source) /=
           (State in Awaiting_Approval | Publishable | Published | Queued | Blocked)
         then raise Program_Error with "unexpected recovery eligibility " & State'Image; end if;
      end loop;
      Work.State := Queued;
      Work.Planned_Source_Fingerprint := Base.Source_Id;
      if Repair_Recovery.Obsolete (Work, Base, Source) then raise Program_Error with "same source retry"; end if;
      Work.Planned_Source_Fingerprint := To_Unbounded_String ("abcdef1234567890");
      Work.State := Published;
      if Repair_Recovery.Obsolete (Work, Base, "deadbeefdeadbeef") then raise Program_Error; end if;
      Work.Origin := Maintenance;
      if Repair_Recovery.Obsolete (Work, Base, Source) then raise Program_Error; end if;
      Work.State := Queued;
      Base.Project_Id := 5;
      Work.Project.Quality_Project_Id := 5;
      pragma Assert (not Repair_Recovery.Obsolete (Work, Base, Source));
      Work.Finding_Identities := To_Unbounded_String (Audit_Scope.Reference);
      pragma Assert (Repair_Recovery.Obsolete (Work, Base, Source));
      declare
         Audit : Quality_Manager.Storage.Schema.Work_Item := Work;
      begin
         Audit.Baseline_Assessment_Run := 130;
         for State in Work_State loop
            Audit.State := State;
            pragma Assert (Audit_Scope.Archive_Subject (Audit) = (State in Candidate_Verifying | Blocked));
         end loop;
         Audit.State := Candidate_Verifying;
         declare
            package S renames Quality_Manager.Storage;
            Epoch : constant S.Candidate_Fence :=
              (Owner => To_Unbounded_String ("prior"), Generation => 22, others => <>);
            Lease : S.Stored_Entity :=
              (Kind => S.Lease_Record, State => To_Unbounded_String ("assessment"), Generation => 23,
               Payload => To_Unbounded_String (" 0"), others => <>);
            function Waiting (Id : String := Audit_Scope.Archived_Candidate; Current : String := Source)
                              return Boolean is (Audit_Scope.Awaiting_Archive (Audit, Id, Current, Epoch, Lease));
         begin
            pragma Assert (Waiting and not Waiting ("other") and not Waiting (Current => ""));
            pragma Assert (not Waiting (Current => To_String (Audit.Planned_Source_Fingerprint)));
            Lease.Generation := 22;
            pragma Assert (not Waiting);
            Lease.Generation := 23;
            Lease.Payload := To_Unbounded_String ("1");
            pragma Assert (not Waiting);
            Lease.Payload := To_Unbounded_String ("0");
            Lease.State := Epoch.Owner;
            pragma Assert (not Waiting);
         end;
         Audit.Baseline_Assessment_Run := 131;
         pragma Assert (not Audit_Scope.Archive_Subject (Audit));
         declare
            Approved : Quality_Manager.Storage.Schema.Work_Item := Audit;
         begin
            Approved.State := Candidate_Verifying;
            Approved.Baseline_Assessment_Run := 141;
            pragma Assert (not Audit_Scope.Verified_Audit (Approved));
            Approved.Planned_Source_Fingerprint := To_Unbounded_String ("35c361a794b0eda0");
            pragma Assert (Audit_Scope.Verified_Audit (Approved) and Audit_Scope.Archive_Subject (Approved));
            pragma Assert (Repair_Recovery.Stale_Verification (Approved, "e7476edaf1d42a65"));
            pragma Assert (not Repair_Recovery.Stale_Verification (Approved, "35c361a794b0eda0"));
            Approved.State := Candidate_Qualified;
            pragma Assert (not Audit_Scope.Verified_Audit (Approved));
            Approved.State := Blocked;
            Approved.Origin := Campaign;
            Approved.Project.Quality_Project_Id := 2;
            Approved.Planned_Source_Fingerprint := To_Unbounded_String ("e7bf4ae17c47ee44");
            Approved.Baseline_Assessment_Run := 139;
            pragma Assert (not Repair_Recovery.Verified_Summary (Approved));
            Approved.Work_Id := To_Unbounded_String
              ("1fcd9c1bb1cd3273a061885d25e09ed72ed80c65c3a864736d734149d99bf4ba");
            pragma Assert (Repair_Recovery.Verified_Summary (Approved));
            Approved.State := Candidate_Verifying;
            pragma Assert (Repair_Recovery.Verified_Summary (Approved));
            Approved.Baseline_Assessment_Run := 140;
            pragma Assert (not Repair_Recovery.Verified_Summary (Approved));
            Approved.Baseline_Assessment_Run := 146;
            Approved.State := Published;
            Approved.Improve_Task_Id := To_Unbounded_String ("IMP-000001");
            Approved.Planned_Source_Fingerprint := To_Unbounded_String ("1d80abfebd77db71");
            pragma Assert (not Repair_Recovery.Reused_Publication (Approved));
            Approved.Work_Id := To_Unbounded_String
              ("1840079fc5d45b9fecde5cbbc24f1f0e404ac1afcc1b4c6d4b99c7b9fb402c9c");
            pragma Assert (Repair_Recovery.Reused_Publication (Approved));
            declare
               Payload : constant String := "cause=" & Verified_Replans.Publication_Cause & ASCII.LF &
                 "evidence=baseline= 146 assessment= 146 source=1d80abfebd77db71 task=TASK-002 outcome=" &
                 Verified_Replans.Archive (False);
            begin
               pragma Assert (Verified_Replans.Publication_Receipt ("PUBLISHED->SUPERSEDED", Payload));
               pragma Assert (not Verified_Replans.Publication_Receipt ("QUEUED->SUPERSEDED", Payload));
               pragma Assert (not Verified_Replans.Publication_Receipt ("PUBLISHED->SUPERSEDED", Payload & "0"));
            end;
            Approved.State := Queued;
            pragma Assert (not Repair_Recovery.Reused_Publication (Approved));
         end;
         for State in Work_State loop
            Audit.State := State;
            pragma Assert (Audit_Scope.Verifying_Audit (Audit) = (State = Candidate_Verifying));
            declare
               Cause : constant String := "archived-stale-v1:" & Working_Replan.Archive;
            begin
               pragma Assert (Audit_Scope.Archive_Receipt (Cause, Cause));
               pragma Assert (not Audit_Scope.Archive_Receipt (Cause, "other"));
               pragma Assert (not Audit_Scope.Archive_Receipt ("short", "short"));
            end;
            Audit.Improve_Task_Id := To_Unbounded_String (Working_Replan.Improve_Task);
            pragma Assert (Repair_Recovery.Working_Audit (Audit) = (State in Candidate_Verifying | Blocked));
            Audit.Improve_Task_Id := Null_Unbounded_String;
            pragma Assert (not Repair_Recovery.Working_Audit (Audit));
            declare
               A : constant String := "working-sha256-v5:" & String'(1 .. 64 => 'a');
               B : constant String := "working-sha256-v5:" & String'(1 .. 64 => 'b');
            begin
               pragma Assert (Audit_Scope.Working_Drift (Audit, A, B) = (State = Candidate_Verifying));
               pragma Assert (not Audit_Scope.Working_Drift (Audit, A, A));
               pragma Assert (not Audit_Scope.Working_Drift (Audit, A, ""));
               pragma Assert (not Audit_Scope.Working_Drift (Audit, A, B & "0"));
            end;
            pragma Assert (Repair_Recovery.Stale_Verification (Audit, Source) = (State = Candidate_Verifying));
         end loop;
         Audit.State := Candidate_Verifying;
         Audit.Project.Quality_Project_Id := 2;
         pragma Assert (not Audit_Scope.Verifying_Audit (Audit));
         Audit.Project.Quality_Project_Id := 5;
         Audit.Baseline_Assessment_Run := 0;
         pragma Assert (not Audit_Scope.Verifying_Audit (Audit));
         Audit.Baseline_Assessment_Run := 130;
         Audit.Origin := Campaign;
         pragma Assert (not Audit_Scope.Archive_Subject (Audit));
         Audit.Origin := Maintenance;
         Audit.Finding_Identities := Null_Unbounded_String;
         pragma Assert (not Repair_Recovery.Stale_Verification (Audit, Source));
         pragma Assert (not Audit_Scope.Archive_Subject (Audit));
      end;
      Work.State := Executing;
      pragma Assert (not Repair_Recovery.Obsolete (Work, Base, Source));
      Work.Project.Quality_Project_Id := 3;
      Work.State := Published;
      Work.Origin := Campaign;
      Base.Project_Id := 5;
      if Repair_Recovery.Obsolete (Work, Base, Source) then raise Program_Error; end if;
      Base.Project_Id := 3;
      for Run in 50 .. 51 loop
         Base.Run_Id := Run;
         if Repair_Recovery.Obsolete (Work, Base, Source) then raise Program_Error; end if;
      end loop;
   end;
   declare
      use Ada_Quality.Types;
      use Ada.Strings.Unbounded;
      Finding : Improve.Model.Finding_Reference :=
        (Project_Id => 3, Run_Id => 1, Indicator => SRC_01, others => <>);
   begin
      for Indicator in Indicator_Id loop
         Finding.Indicator := Indicator;
         Finding.Relative_Path := To_Unbounded_String ("src/improve-cli_outputs.adb");
         if Repair_Scope.Eligible (Finding) /= (Indicator in SRC_01 | SRC_03 | SRC_04 | SRC_06) then
            raise Program_Error with "body scope " & Indicator'Image;
         end if;
         Finding.Relative_Path := To_Unbounded_String ("src/improve-harness_states-persistence.ads");
         if Repair_Scope.Eligible (Finding) /= (Indicator in DOC_01 | DOC_02) then
            raise Program_Error with "documentation scope " & Indicator'Image;
         end if;
      end loop;
      Finding.Project_Id := 1;
      for Indicator in Indicator_Id loop
         Finding.Indicator := Indicator;
         Finding.Relative_Path := To_Unbounded_String ("src/ada_quality-artifact_signing-add_trusted_key.adb");
         if Repair_Scope.Eligible (Finding) /= (Indicator in SRC_01 .. SRC_06) then
            raise Program_Error with "Ada Quality implementation " & Indicator'Image;
         end if;
         Finding.Relative_Path := To_Unbounded_String ("src/ada_quality-archive_json.ads");
         if Repair_Scope.Eligible (Finding) /= (Indicator in DOC_01 | DOC_02) then
            raise Program_Error with "Ada Quality documentation " & Indicator'Image;
         end if;
      end loop;
      Finding.Indicator := DOC_02;
      Finding.Indicator_Level := True;
      if Repair_Scope.Eligible (Finding) then raise Program_Error with "unscoped diagnostic"; end if;
      Finding.Indicator_Level := False;
      Finding.Kind := Improve.Model.Diagnostic_Candidate;
      if Repair_Scope.Eligible (Finding) then raise Program_Error with "diagnostic candidate"; end if;
      Finding.Kind := Improve.Model.Remediation_Candidate;
      Finding.Project_Id := 2;
      Finding.Relative_Path := To_Unbounded_String ("src/ada_quality_summary-text.ads");
      declare
         use Quality_Manager.Policies;
      begin
         for Action in Action_Kind loop
            if Repair_Scope.Reviewable (Finding, Action) /=
              (Action in Review_Unknown_Change | Modify_Public_API | Modify_Quality_Infrastructure)
            then raise Program_Error with "review scope " & Action'Image; end if;
         end loop;
         Finding.Indicator := SRC_03;
         Finding.Relative_Path := To_Unbounded_String ("src/ada_quality_summary-criteria.adb");
         if Repair_Scope.Reviewable (Finding, Modify_Public_API)
           or else not Repair_Scope.Reviewable (Finding, Modify_Quality_Infrastructure)
         then raise Program_Error with "body review scope"; end if;
         Finding.Project_Id := 4;
         if Repair_Scope.Reviewable (Finding, Modify_Quality_Infrastructure) then raise Program_Error; end if;
      end;
   end;
   for Project in 1 .. 5 loop
      for Documentation in Boolean loop
         declare
            Paths : constant String := Repair_Projects.Paths (Project, Documentation);
            First : Positive := Paths'First;
         begin
            for Last in Paths'First .. Paths'Last + 1 loop
               if Last > Paths'Last or else Paths (Last) = '|' then
                  for Other in 0 .. 6 loop
                     if Repair_Scope.Allowed (Other, Paths (First .. Last - 1), Documentation) /= (Other = Project)
                       or else Repair_Scope.Allowed (Other, Paths (First .. Last - 1), not Documentation)
                     then
                        raise Program_Error with "repair path assigned to wrong scope";
                     end if;
                  end loop;
                  First := Last + 1;
               end if;
            end loop;
         end;
      end loop;
   end loop;
   if not OK ("-- Doc" & LF & "X" & LF) or else OK ("X" & LF) or else OK ("Y" & LF)
     or else Repair_Scope.Same_Exemptions ("X", "X -- AQ: audited exception boundary")
     or else Repair_Scope.Same_Exemptions ("X", "-- aq-WAIVER: SRC-03" & LF & "X")
     or else not Repair_Scope.Same_Exemptions ("-- AQ-WAIVER: old", "Y" & LF & "-- AQ-WAIVER: old")
     or else OK ("-- Doc" & LF & "X;" & LF) or else OK ("-- Doc" & LF)
     or else OK ("-- Bad" & ASCII.CR & LF & "X" & LF)
     or else Repair_Scope.Allowed (1, "src/ada_quality-../evil.adb", False)
     or else Repair_Scope.Allowed (1, "src/ada_quality-admin.ads|src/ada_quality.adb", False)
     or else Repair_Scope.Allowed (1, "src/ada_quality_posix_shim.c", False)
     or else Repair_Scope.Allowed (1, "tests/src/ada_quality_suite.adb", False)
     or else Repair_Scope.Allowed (1, "src/ada_quality-other.ads", False)
     or else Repair_Scope.Allowed (1, "src/ada_quality_summary-criteria.adb", False)
     or else Repair_Scope.Allowed (3, Repair_Projects.Paths (3, False), False)
     or else Repair_Scope.Allowed (3, "../src/improve-cli_outputs.adb", False)
     or else Repair_Scope.Allowed (5, "src/improve-cli_outputs.adb", False)
     or else Repair_Scope.Allowed (5, "src/quality_manager-config-production.ads", False)
     or else Repair_Scope.Allowed (3, "alire.toml", False)
     or else Repair_Scope.Allowed (3, "src/improve-cli_outputs.adb", True)
     or else not Repair_Scope.Allowed (3, "src/improve-cli_outputs.adb", False)
   then raise Program_Error with "repair scope test failed"; end if;
   Ada.Text_IO.Put_Line ("Repair scope tests passed");
end QM_Repair_Tests;
