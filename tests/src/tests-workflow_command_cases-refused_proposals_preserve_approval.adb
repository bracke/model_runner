separate (Tests.Workflow_Command_Cases)
procedure Refused_Proposals_Preserve_Approval
  (T : in out AUnit.Test_Cases.Test_Case'Class)
is
   pragma Unreferenced (T);
   Policy : constant String :=
     "map permission.project.read_source =" & LF
     & "map permission.project.write_source = roots=src/" & LF
     & "map permission.project.run_tests = profiles=checks" & LF
     & "map permission.project.propose_tasks = off" & LF
     & "map permission.project.create_children = off" & LF
     & "map permission.kind.analysis.read_source =" & LF
     & "map permission.kind.analysis.write_source = roots=src/" & LF
     & "map permission.kind.analysis.run_tests = profiles=checks" & LF
     & "map permission.kind.analysis.propose_tasks = off" & LF
     & "map permission.kind.analysis.create_children = off" & LF;
   Root : constant String := Fresh ("refused-proposal-approval", Policy => Policy);
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;
   Configuration : Unbounded_String;
begin
   Say (Root, "/task new Review checked implementation kind=analysis", "TASK-001");
   Say (Root, "/task new Existing follow-up kind=analysis", "TASK-002");
   Say (Root, "/task accept TASK-001");
   S.Open (Store, Root, Recovery, Status);
   Check (Status, "open proposal authority before work");
   Configuration := To_Unbounded_String (R.Serialize (Cf.Required (Store)));
   S.Close (Store);
   declare
      Said : constant String := Issue
        (Root, "/work TASK-001",
         Report => "status: done" & LF & "summary: Checked the fixture and proposed follow-up reviews." & LF
           & "changed_files: src/hello.adb" & LF
           & "proposed_tasks: Existing follow-up; kind=analysis" & LF
           & "New review; kind=analysis; component=core" & LF & "Unspecified follow-up");
   begin
      Assert (Ada.Strings.Fixed.Index (Said, "MR-INTERNAL-") = 0,
              "refused proposals raised an internal diagnostic: " & Said);
      Assert (Ada.Strings.Fixed.Index (Said, "/task new ""New review"" kind=analysis component=core") > 0
              and then Ada.Strings.Fixed.Index (Said, "/task new ""Unspecified follow-up"" kind=analysis") > 0,
              "refused proposals did not explain how the operator can create the distinct tasks: " & Said);
      Assert (Ada.Strings.Fixed.Index (Said, "/task new ""Existing follow-up""") = 0,
              "an existing candidate was offered as another new task: " & Said);
   end;
   S.Open (Store, Root, Recovery, Status);
   Check (Status, "open proposal authority after work");
   Assert (Natural (Tk.List (Store).Length) = 2 and then Tk.State_Of (Store, "TASK-002") = "candidate",
           "refused model proposals created tasks or approved the existing candidate");
   Assert (R.Serialize (Cf.Required (Store)) = To_String (Configuration),
           "a model proposal changed the permissions that refused it");
   S.Close (Store);
   Assert (Calls = 1 and then Task_State (Root) = "verification"
           and then Read (Root & "/src/hello.adb") = Before_Body
           and then Read (Workspace_Path (Root) & "/src/hello.adb") = Fixed_Body,
           "refused follow-ups bypassed independent checked-work integration or reran the agent");
   declare
      Blocked_Root : constant String := Fresh ("blocked-proposal-approval", Policy => Policy);
      Before : Unbounded_String;
   begin
      Say (Blocked_Root, "/task new Review blocked follow-ups kind=analysis", "TASK-001");
      Say (Blocked_Root, "/task accept TASK-001");
      S.Open (Store, Blocked_Root, Recovery, Status);
      Check (Status, "open blocked proposal authority before work");
      Before := To_Unbounded_String (R.Serialize (Cf.Required (Store)));
      S.Close (Store);
      declare
         Said : constant String := Issue
           (Blocked_Root, "/work TASK-001", Write_Body => False,
            Report => "status: blocked" & LF & "summary: Await explicit follow-up approval." & LF
              & "proposed_tasks: New blocked review; kind=analysis");
      begin
         Assert (Ada.Strings.Fixed.Index (Said, "MR-INTERNAL-") = 0
                 and then Ada.Strings.Fixed.Index (Said, "/task split TASK-001") > 0
                 and then Ada.Strings.Fixed.Index (Said, "New blocked review") > 0,
                 "blocked refused work omitted its explicit operator action: " & Said);
      end;
      S.Open (Store, Blocked_Root, Recovery, Status);
      Check (Status, "open blocked proposal authority after work");
      Assert (Natural (Tk.List (Store).Length) = 1 and then Tk.State_Of (Store, "TASK-001") = "blocked"
              and then R.Serialize (Cf.Required (Store)) = To_String (Before),
              "a blocked proposal created or approved work or changed its permissions");
      S.Close (Store);
      Assert (Calls = 1 and then Read (Blocked_Root & "/src/hello.adb") = Before_Body,
              "blocked follow-ups executed another agent or changed project source");
   end;
exception
   when others => S.Close (Store); raise;
end Refused_Proposals_Preserve_Approval;
