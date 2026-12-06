with Model_Runner.Framework.Verification;

separate (Tests.Workflow_Command_Cases)
procedure Stale_Work_Requires_Fresh_Checks (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Vf renames Model_Runner.Framework.Verification;
   use type Vf.Applicability;
   Root : constant String := Fresh ("stale-work-evidence", Apart => False);
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;
   Gate_Detail : Unbounded_String;

   procedure Check_Independently is
      Change : S.Transaction;
      Evidence : Unbounded_String;
      Passed : Boolean;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open independent manual check");
      Vf.Run_Profile (Store, Change, "checks", "TASK-001", Evidence, Passed, Status);
      Check (Status, "run independent manual check");
      S.Commit (Store, Change, Status);
      Check (Status, "commit independent manual check");
      S.Close (Store);
      Assert (Passed, "the independent initial check did not pass");
   end Check_Independently;

   function Verification (Id : String) return R.Item is
      Value : R.Item;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open stale-work evidence");
      S.Read (Store, F.Verification_Area, Id, Value, Status);
      Check (Status, "read stale-work evidence");
      S.Close (Store);
      return Value;
   end Verification;

   function Applicability (Id : String) return Vf.Applicability is
      Value : Vf.Applicability_Report;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open evidence applicability");
      Value := Vf.Applicable (Store, Id);
      S.Close (Store);
      return Value.Kind;
   end Applicability;

   function Gates_Pass return Boolean is
      Value : Boolean := True;
   begin
      Gate_Detail := Null_Unbounded_String;
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open current completion gates");
      declare
         Gates : constant Vf.Gate_List := Vf.Gates (Store, "TASK-001");
      begin
         Assert (Vf.Length (Gates) > 0, "stale-work fixture has no independent completion gates");
         for Index in 1 .. Vf.Length (Gates) loop
            Value := Value and then Vf.Element (Gates, Index).Passed;
            if not Vf.Element (Gates, Index).Passed then
               Append (Gate_Detail, To_String (Vf.Element (Gates, Index).Name) & ": "
                       & To_String (Vf.Element (Gates, Index).Reason) & LF);
            end if;
         end loop;
      end;
      S.Close (Store);
      return Value;
   end Gates_Pass;
begin
   Put (Root & "/src/hello.adb", Fixed_Body);
   Say (Root, "/task new Checked manual repair kind=implementation component=core", "TASK-001");
   Say (Root, "/task accept TASK-001");
   Check_Independently;
   Check_Independently;
   Say (Root, "/task complete TASK-001");
   Assert (Task_State (Root) = "complete", "initial manual completion did not finish");
   Assert (R.Get (Verification ("VER-000002"), "passed") = "true",
           "initial manual completion omitted passing evidence");
   Assert (Applicability ("VER-000002") = Vf.Current,
           "initial evidence is " & Vf.Applicability'Image (Applicability ("VER-000002")));
   Assert (Applicability ("VER-000001") = Vf.Stale_Generation,
           "manual completion also adopted earlier evidence it did not name");
   Assert (Gates_Pass, "initial completion gates do not pass: " & To_String (Gate_Detail));
   declare
      Unlinked_Pass : constant String := R.Serialize (Verification ("VER-000001"));
      Original_Pass : constant String := R.Serialize (Verification ("VER-000002"));
   begin
      Put (Root & "/src/hello.adb", Before_Body);
      Assert (Applicability ("VER-000002") /= Vf.Current and then not Gates_Pass,
              "changed source inherited a completed task's passing evidence");
      Say (Root, "/task show TASK-001", "TASK-001");
      Say (Root, "/task audit TASK-001", "VER-000001");
      Say (Root, "/task context TASK-001 --verbose", "TASK-001");
      Say (Root, "/task verify TASK-001");
      Assert (R.Get (Verification ("VER-000003"), "passed") = "false"
              and then Applicability ("VER-000003") = Vf.Current and then not Gates_Pass,
              "a failed current recheck was treated as successful completion evidence");
      Assert (R.Serialize (Verification ("VER-000002")) = Original_Pass,
              "source invalidation or rechecking overwrote historical passing evidence");
      declare
         Failed_Recheck : constant String := R.Serialize (Verification ("VER-000003"));
      begin
         Say (Root, "/task reopen TASK-001");
         Assert (Task_State (Root) = "accepted" and then Calls = 0,
                 "explicit reopening ran an agent or failed to restore approved work");
         Assert (Applicability ("VER-000002") = Vf.Stale_Generation,
                 "reopening kept the preceding manual handover's evidence current");
         Put (Root & "/src/hello.adb", Fixed_Body);
         Say (Root, "/task complete TASK-001");
         Assert (Task_State (Root) = "complete"
                 and then R.Get (Verification ("VER-000004"), "passed") = "true"
                 and then Applicability ("VER-000004") = Vf.Current and then Gates_Pass,
                 "repaired reopened work completed without current independently passing checks");
         Assert (Applicability ("VER-000002") = Vf.Stale_Generation
                 and then Applicability ("VER-000003") = Vf.Stale_Generation,
                 "a later manual completion adopted another attempt's unlinked evidence");
         Assert (R.Serialize (Verification ("VER-000001")) = Unlinked_Pass
                 and then R.Serialize (Verification ("VER-000002")) = Original_Pass
                 and then R.Serialize (Verification ("VER-000003")) = Failed_Recheck,
                 "repaired completion replaced earlier pass or failure history");
      end;
   end;
   S.Open (Store, Root, Recovery, Status);
   Check (Status, "read stale-work invocation provenance");
   for Name of S.Names (Store, F.Invocations_Area) loop
      Assert (Ada.Strings.Fixed.Index (Name, "INV-") /= Name'First,
              "manual stale-work recovery invented a model invocation");
   end loop;
   S.Close (Store);
   Assert (Calls = 0 and then Read (Root & "/src/hello.adb") = Fixed_Body,
           "evidence inspection or completion rewrote the human repair or invoked an agent");
exception
   when others =>
      S.Close (Store);
      raise;
end Stale_Work_Requires_Fresh_Checks;
