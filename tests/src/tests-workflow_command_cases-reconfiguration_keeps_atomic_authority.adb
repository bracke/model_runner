separate (Tests.Workflow_Command_Cases)
procedure Reconfiguration_Keeps_Atomic_Authority
  (T : in out AUnit.Test_Cases.Test_Case'Class)
is
   pragma Unreferenced (T);
   Root : constant String := Fresh ("reconfiguration-authority", Apart => False);
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;

   function Configuration return R.Item is
      Value : R.Item;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open reconfigured project");
      Value := Cf.Required (Store);
      S.Close (Store);
      return Value;
   end Configuration;

   function Ruling (Id : String) return String is
      Value : Unbounded_String;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open governing decision");
      Value := To_Unbounded_String (Nt.Governs (Store, Nt.Decision, Id));
      S.Close (Store);
      return To_String (Value);
   end Ruling;

   procedure No_Work is
   begin
      Assert (Task_State (Root) = "candidate" and then Calls = 0
              and then Read (Root & "/src/hello.adb") = Before_Body,
              "configuration changes approved work, ran an agent or rewrote source");
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open configuration evidence inventory");
      Assert (S.Names (Store, F.Invocations_Area).Is_Empty
              and then S.Names (Store, F.Verification_Area).Is_Empty,
              "configuration commands invented execution or verification evidence");
      S.Close (Store);
   end No_Work;

   procedure Refused (Line : String) is
      Before : constant String := R.Serialize (Configuration);
   begin
      Say (Root, Line, "MR-");
      Assert (R.Serialize (Configuration) = Before, "a refused multi-setting change partly committed: " & Line);
      No_Work;
   end Refused;
begin
   Say (Root, "/task new Independently approved later kind=analysis", "TASK-001");
   Say (Root, "/reconfigure scalar.agents.max_steps = 7 confirm=yes");
   Assert (R.Get (Configuration, "scalar.agents.max_steps") = "7",
           "spaced assignment did not retain the explicit limit");
   declare
      Before : constant String := R.Serialize (Configuration);
   begin
      Say (Root, "/reconfigure scalar.agents.max_steps=7 confirm=yes");
      Say (Root, "/config agents.max_steps");
      Say (Root, "/reconfigure --help");
      Assert (R.Serialize (Configuration) = Before, "idempotent assignment or configuration display made a revision");
   end;
   Say (Root, "/reconfigure add set.execution.allowed printf scalar.agents.max_steps=9 confirm=yes");
   Assert (R.Get (Configuration, "scalar.agents.max_steps") = "9"
           and then Ada.Strings.Fixed.Index (R.Get (Configuration, "set.execution.allowed"), "grep") > 0
           and then Ada.Strings.Fixed.Index (R.Get (Configuration, "set.execution.allowed"), "printf") > 0,
           "one explicit set-and-scalar change lost an existing program or a requested setting");
   declare
      Before : constant String := R.Serialize (Configuration);
   begin
      Say (Root, "/reconfigure add set.execution.allowed printf confirm=yes");
      Assert (R.Serialize (Configuration) = Before, "adding a retained program made another revision");
   end;
   for Line of F.Name_Lists.Vector'
     (["/reconfigure scalar.agents.max_steps=eleven confirm=yes",
       "/reconfigure scalar.agents.max_steps=11 scalar.work.isolation=nowhere confirm=yes",
       "/reconfigure remove set.execution.allowed grep confirm=yes",
       "/reconfigure add set.execution.allowed",
       "/reconfigure set.execution.allowed+=printf confirm=yes",
       "/reconfigure scalar.agents.max_steps=""11"" stray confirm=yes",
       "/reconfigure profile.checks=Unsupported: unknown-check-program confirm=yes"])
   loop
      Refused (Line);
   end loop;
   Say (Root, "/reconfigure remove set.execution.allowed printf confirm=yes");
   Assert (Ada.Strings.Fixed.Index (R.Get (Configuration, "set.execution.allowed"), "grep") > 0
           and then Ada.Strings.Fixed.Index (R.Get (Configuration, "set.execution.allowed"), "printf") = 0
           and then R.Get (Configuration, "scalar.agents.max_steps") = "9",
           "removing one program lost the independent oracle or another setting");

   --  An accepted ruling over CONFIG is an explicit fence on a later
   --  configuration change. Removing that ruling is a separate user action.
   Say (Root, "/decision new Keep manual integration text=Review before integration", "DEC-001");
   Say (Root, "/decision govern DEC-001 scalar.work.integrate manual overrides=CONFIG");
   Say (Root, "/decision accept DEC-001");
   declare
      Before : constant String := R.Serialize (Configuration);
   begin
      Say (Root, "/decision govern DEC-001 scalar.work.integrate manual overrides=CONFIG");
      Assert (R.Serialize (Configuration) = Before, "repeating a ruling silently changed configuration");
   end;
   declare
      Before : constant String := Ruling ("DEC-001");
   begin
      for Line of F.Name_Lists.Vector'
        (["/decision govern DEC-001 scalar.work.isolation none",
          "/decision govern DEC-001 map.permission.project none",
          "/decision govern DEC-001 map.permission.project.write_source none",
          "/decision govern DEC-001 write_source off",
          "/decision govern DEC-001 max_steps 10",
          "/decision govern DEC-001 scalar.work.integrate nowhere"])
      loop
         Refused (Line);
         Assert (Ruling ("DEC-001") = Before, "a refused ruling changed the accepted decision: " & Line);
      end loop;
   end;
   Refused ("/reconfigure scalar.work.integrate=automatic confirm=yes");
   Refused ("/reconfigure scalar.agents.max_steps=13 scalar.work.integrate=automatic confirm=yes");
   Say (Root, "/decision govern DEC-001 scalar.work.integrate none");
   Say (Root, "/reconfigure scalar.work.integrate=automatic confirm=yes");
   Assert (R.Get (Configuration, "scalar.work.integrate") = "automatic"
           and then R.Get (Configuration, "scalar.agents.max_steps") = "9",
           "releasing one ruling applied an earlier refused change or lost the explicit new setting");

   --  Repeating a value over a newly named source changes only its explicit
   --  precedence. A second setting does not discard the first ruling.
   Say (Root, "/decision new Keep bounded agents text=Keep model work explicitly bounded", "DEC-002");
   Say (Root, "/decision govern DEC-002 scalar.agents.token_budget 100");
   Say (Root, "/decision accept DEC-002");
   Say (Root, "/decision govern DEC-002 scalar.agents.token_budget 100 overrides=CONFIG");
   Say (Root, "/decision govern DEC-002 scalar.work.isolation project overrides=CONFIG");
   Assert (R.Get (Configuration, "scalar.agents.token_budget") = "100"
           and then R.Get (Configuration, "scalar.work.isolation") = "project",
           "accepted multi-setting rulings did not retain their values and explicit precedence");
   No_Work;
exception
   when others =>
      S.Close (Store);
      raise;
end Reconfiguration_Keeps_Atomic_Authority;
