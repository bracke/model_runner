separate (Tests.Workflow_Command_Cases)
procedure Bulk_Approval_Respects_Registers (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   Root : constant String := Fresh ("bulk-register-approval", Apart => False);
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;
   Initial_Config : Unbounded_String;

   function Standing (Kind : Nt.Intent_Kind; Id : String) return String is
      Value : Nt.Entity;
      State : Unbounded_String;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open approval register");
      Nt.Read (Store, Kind, Id, Value, Status);
      Check (Status, "read approval register");
      State := Value.State;
      S.Close (Store);
      return To_String (State);
   end Standing;

   function Candidates return F.Name_Lists.Vector is
      Names : F.Name_Lists.Vector;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open task candidate inventory");
      Names := Tk.List (Store, "candidate");
      S.Close (Store);
      return Names;
   end Candidates;

   function State (Id : String) return String is
      Value : Unbounded_String;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "read scoped task approval");
      Value := To_Unbounded_String (Tk.State_Of (Store, Id));
      S.Close (Store);
      return To_String (Value);
   end State;

   procedure No_Work is
   begin
      Assert (Calls = 0 and then Read (Root & "/src/hello.adb") = Before_Body,
              "approval commands ran work or rewrote source");
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "read approval provenance");
      Assert (R.Serialize (Cf.Required (Store)) = To_String (Initial_Config),
              "approval changed configuration or execution permissions");
      for Name of S.Names (Store, F.Invocations_Area) loop
         Assert (Ada.Strings.Fixed.Index (Name, "INV-") /= Name'First,
                 "approval fabricated a model invocation");
      end loop;
      for Name of S.Names (Store, F.Verification_Area) loop
         Assert (Ada.Strings.Fixed.Index (Name, "VER-") /= Name'First,
                 "approval certified work without running checks");
      end loop;
      S.Close (Store);
   end No_Work;
begin
   S.Open (Store, Root, Recovery, Status);
   Check (Status, "open approval configuration");
   Initial_Config := To_Unbounded_String (R.Serialize (Cf.Required (Store)));
   S.Close (Store);
   Say (Root, "/task new Explicit pending work kind=analysis", "TASK-001");
   Say (Root, "/req new Checked requirement text=Review bounded input", "REQ-001");
   Say (Root, "/spec new Checked specification text=Keep the input bounded", "SPEC-001");
   Say (Root, "/decision new Checked decision text=Keep the independent checks", "DEC-001");
   Say (Root, "/accept 1");
   Assert (State ("TASK-001") = "candidate"
           and then Standing (Nt.Requirement, "REQ-001") = "candidate"
           and then Standing (Nt.Specification, "SPEC-001") = "candidate"
           and then Standing (Nt.Decision, "DEC-001") = "candidate",
           "ambiguous numeric approval guessed a register or task");
   No_Work;
   Say (Root, "/accept REQ-001");
   Assert (Standing (Nt.Requirement, "REQ-001") = "accepted" and then State ("TASK-001") = "candidate"
           and then Standing (Nt.Specification, "SPEC-001") = "candidate"
           and then Standing (Nt.Decision, "DEC-001") = "candidate",
           "one explicitly named approval changed another register's standing");
   Say (Root, "/reject SPEC-001");
   Assert (Standing (Nt.Specification, "SPEC-001") = "rejected" and then State ("TASK-001") = "candidate",
           "one explicitly rejected specification decided pending work");
   Say (Root, "/accept all");
   Assert (State ("TASK-001") = "accepted"
           and then Standing (Nt.Requirement, "REQ-001") = "accepted"
           and then Standing (Nt.Decision, "DEC-001") = "accepted"
           and then Standing (Nt.Specification, "SPEC-001") = "rejected",
           "explicit global acceptance skipped pending registers or revived a rejected specification");
   Say (Root, "/accept all");
   No_Work;
   Say (Root, "/req new Later pending requirement text=Keep later approval explicit", "REQ-002");
   Say (Root, "/task new Later pending task kind=analysis");
   declare
      Pending : constant F.Name_Lists.Vector := Candidates;
   begin
      Assert (not Pending.Is_Empty, "the scoped approval fixture has no task candidates");
      Say (Root, "/task reject all");
      for Id of Pending loop
         Assert (State (Id) = "rejected", "task-scoped bulk rejection omitted " & Id);
      end loop;
      Assert (Standing (Nt.Requirement, "REQ-002") = "candidate" and then State ("TASK-001") = "accepted",
              "task-scoped bulk rejection changed intent approval or accepted work");
      Say (Root, "/accept all");
      Assert (Standing (Nt.Requirement, "REQ-002") = "accepted",
              "global approval omitted the remaining requirement");
      for Id of Pending loop
         Assert (State (Id) = "rejected", "global approval silently revived explicitly rejected work");
         Say (Root, "/task reconsider " & Id);
         Assert (State (Id) = "candidate", "explicit reconsideration did not restore the pending task");
         Say (Root, "/task accept " & Id);
         Assert (State (Id) = "accepted", "explicit task approval did not persist");
      end loop;
   end;

   --  Register-local batch commands validate every identity before moving
   --  any entry, select the only pending entry when none is named, and keep
   --  an empty `all` request idempotent.
   Say (Root, "/req new First local batch text=Keep the first local approval explicit", "REQ-003");
   Say (Root, "/req new Second local batch text=Keep the second local approval explicit", "REQ-004");
   Say (Root, "/req accept REQ-003 REQ-404", "MR-");
   Assert (Standing (Nt.Requirement, "REQ-003") = "candidate"
           and then Standing (Nt.Requirement, "REQ-004") = "candidate",
           "a partly invalid local batch moved a requirement");
   Say (Root, "/req accept REQ-003 REQ-004");
   Assert (Standing (Nt.Requirement, "REQ-003") = "accepted"
           and then Standing (Nt.Requirement, "REQ-004") = "accepted",
           "a valid local batch omitted a requirement");

   Say (Root, "/req new Only local candidate text=Select the only pending requirement", "REQ-005");
   Say (Root, "/req accept");
   Assert (Standing (Nt.Requirement, "REQ-005") = "accepted",
           "an unnamed local approval did not select the only candidate");

   Say (Root, "/req new First local rejection text=Reject the first local candidate", "REQ-006");
   Say (Root, "/req new Second local rejection text=Reject the second local candidate", "REQ-007");
   Say (Root, "/req reject all");
   Assert (Standing (Nt.Requirement, "REQ-006") = "rejected"
           and then Standing (Nt.Requirement, "REQ-007") = "rejected",
           "a register-local all request omitted a candidate");
   Say (Root, "/req reject all");
   No_Work;
exception
   when others =>
      S.Close (Store);
      raise;
end Bulk_Approval_Respects_Registers;
