separate (Tests.Workflow_Command_Cases)
procedure Bulk_Completion_Keeps_Dependency_Order (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   Root : constant String := Fresh ("bulk-completion-evidence", Apart => False);
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;

   function State (Id : String) return String is
      Value : Unbounded_String;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open bulk task state");
      Value := To_Unbounded_String (Tk.State_Of (Store, Id));
      S.Close (Store);
      return To_String (Value);
   end State;

   function Verification (Id : String) return R.Item is
      Value : R.Item;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open bulk verification");
      S.Read (Store, F.Verification_Area, Id, Value, Status);
      Check (Status, "read bulk verification");
      S.Close (Store);
      return Value;
   end Verification;

   function Count (Area : F.Area; Prefix : String) return Natural is
      Value : Natural := 0;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open bulk evidence inventory");
      for Name of S.Names (Store, Area) loop
         if Ada.Strings.Fixed.Index (Name, Prefix) = Name'First then
            Value := Value + 1;
         end if;
      end loop;
      S.Close (Store);
      return Value;
   end Count;

   function Definition (Id : String) return String is
      Value : R.Item;
      Text : Unbounded_String;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open bulk definition");
      Tk.Definition (Store, Id, Value, Status);
      Check (Status, "read bulk definition");
      Text := To_Unbounded_String (R.Serialize (Value));
      S.Close (Store);
      return To_String (Text);
   end Definition;
begin
   Say (Root, "/task new Dependent change kind=implementation component=core", "TASK-001");
   Say (Root, "/task new Prerequisite change kind=implementation component=core", "TASK-002");
   Say (Root, "/task depend TASK-001 TASK-002");
   Say (Root, "/task accept all");
   Assert (State ("TASK-001") = "accepted" and then State ("TASK-002") = "accepted" and then Calls = 0,
           "bulk acceptance ran work or failed to persist explicit approval");
   Say (Root, "/task new Undecided change kind=implementation component=core", "TASK-003");
   Say (Root, "/task complete all");
   Assert (State ("TASK-001") = "accepted" and then State ("TASK-002") = "accepted"
           and then State ("TASK-003") = "candidate",
           "failed bulk completion advanced a task or implicitly approved an undecided candidate");
   Assert (Count (F.Verification_Area, "VER-") = 1
           and then R.Get (Verification ("VER-000001"), "task") = "TASK-002"
           and then R.Get (Verification ("VER-000001"), "passed") = "false",
           "bulk completion ignored dependency order or repeated the same failing project check");
   Assert (Calls = 0 and then Count (F.Invocations_Area, "INV-") = 0
           and then Read (Root & "/src/hello.adb") = Before_Body,
           "bulk manual completion invoked an agent, fabricated provenance or rewrote source");
   declare
      Failed : constant String := R.Serialize (Verification ("VER-000001"));
   begin
      Put (Root & "/src/hello.adb", Fixed_Body);
      Say (Root, "/task complete all");
      Assert (State ("TASK-002") = "complete" and then State ("TASK-001") = "complete"
              and then State ("TASK-003") = "candidate",
              "bulk completion did not finish approved dependencies or included a candidate");
      Assert (Count (F.Verification_Area, "VER-") = 3
              and then R.Get (Verification ("VER-000002"), "task") = "TASK-002"
              and then R.Get (Verification ("VER-000003"), "task") = "TASK-001"
              and then R.Get (Verification ("VER-000002"), "passed") = "true"
              and then R.Get (Verification ("VER-000003"), "passed") = "true",
              "bulk completion did not retain fresh passing evidence in dependency order");
      Assert (R.Serialize (Verification ("VER-000001")) = Failed,
              "bulk repair replaced its original failed verification");
      declare
         First : constant String := Definition ("TASK-001");
         Second : constant String := Definition ("TASK-002");
      begin
         Say (Root, "/task show TASK-001,TASK-002", "TASK-002");
         Say (Root, "/task audit TASK-001 TASK-002", "TASK-002");
         Say (Root, "/task diff TASK-001 TASK-002");
         Assert (Definition ("TASK-001") = First and then Definition ("TASK-002") = Second
                 and then Count (F.Verification_Area, "VER-") = 3,
                 "batch inspection revised definitions or generated verification evidence");
      end;
      Say (Root, "/task verify TASK-001 TASK-002");
      Assert (Count (F.Verification_Area, "VER-") = 5
              and then R.Get (Verification ("VER-000004"), "task") = "TASK-001"
              and then R.Get (Verification ("VER-000005"), "task") = "TASK-002"
              and then R.Get (Verification ("VER-000004"), "passed") = "true"
              and then R.Get (Verification ("VER-000005"), "passed") = "true",
              "explicit batch rechecking did not retain both independent checks");
      Say (Root, "/task complete all");
      Assert (Count (F.Verification_Area, "VER-") = 5 and then State ("TASK-003") = "candidate",
              "completing all with no approved work selected a candidate or repeated completed work");
      Assert (R.Serialize (Verification ("VER-000001")) = Failed,
              "batch inspection or rechecking overwrote failed history");
   end;
   Assert (Calls = 0 and then Count (F.Invocations_Area, "INV-") = 0
           and then Read (Root & "/src/hello.adb") = Fixed_Body,
           "bulk operator commands invented inference or changed the human repair");
exception
   when others =>
      S.Close (Store);
      raise;
end Bulk_Completion_Keeps_Dependency_Order;
