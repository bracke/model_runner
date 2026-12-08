with Model_Runner.Framework.Authority;

separate (Tests.Coverage_Cases)
procedure Requirement_Check_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Au renames F.Authority;
   use type F.Name_Lists.Vector;
   Root : constant String := Fresh ("requirement-check-contracts");
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;
   Receipt_Id, Original_Receipt : Unbounded_String;
   Model_Invocations : F.Name_Lists.Vector;

   procedure Open is
   begin
      S.Open (Store, Root, Recovery, Status);
      Must (Status, "open requirement check fixture");
   end Open;

   function State (Id : String) return String is
   begin
      Open;
      declare
         Value : constant String := Nt.State_Of (Store, Nt.Requirement, Id);
      begin
         S.Close (Store);
         return Value;
      end;
   end State;

   procedure Receipt_Unchanged is
      Value : R.Item;
   begin
      Open;
      S.Read (Store, F.Verification_Area, To_String (Receipt_Id), Value, Status);
      Must (Status, "read independently executed original receipt");
      Assert (R.Serialize (Value) = To_String (Original_Receipt),
              "checking again rewrote an existing independent verification receipt");
      S.Close (Store);
   end Receipt_Unchanged;

   procedure Refuse_Instruction (Line : String) is
      Before : Unbounded_String;
      Instructions : F.Name_Lists.Vector;
   begin
      Open;
      Before := To_Unbounded_String (R.Serialize (Cf.Required (Store)));
      Instructions := Au.Standing_Instructions (Store);
      S.Close (Store);
      Issue (Root, Line, Refused => True);
      Open;
      Assert (R.Serialize (Cf.Required (Store)) = To_String (Before),
              "a refused instruction changed configured authority");
      Assert (Au.Standing_Instructions (Store) = Instructions,
              "a refused instruction changed the standing instruction inventory");
      S.Close (Store);
   end Refuse_Instruction;
begin
   Initialize
     (Store, Root,
      "set components = parser" & LF & "map component.parser = roots=src/" & LF
      & "set execution.allowed = test" & LF
      & "profile checks = task-marker: test -f tests/task-ready" & LF
      & "profile requirements = requirement-marker: test -f tests/requirement-ready" & LF
      & "scalar verification.default = checks" & LF
      & "scalar verification.requirements = requirements" & LF
      & "scalar task.profile.implementation = checks" & LF
      & "scalar profile_capability.requirements = run_tests" & LF
      & "scalar work.lease = 60" & LF);
   S.Close (Store);
   Dirs.Create_Path (Root & "/src");
   Dirs.Create_Path (Root & "/tests");
   Put (Root & "/src/owned.txt", "registered source" & LF);
   Put (Root & "/tests/task-ready", "independent task marker" & LF);
   Put (Root & "/tests/requirement-ready", "independent requirement marker" & LF);
   Put (Root & "/tests/acceptance.txt", "the independent check requires its marker" & LF);

   Issue (Root, "/req new Keep marker text=The checked marker SHALL remain present");
   Issue (Root, "/req link REQ-001 test tests/acceptance.txt");
   Issue (Root, "/task new Implement marker kind=implementation component=parser requirements=REQ-001");
   Issue (Root, "/req accept REQ-001");
   Issue (Root, "/task accept TASK-001");
   declare
      Output : constant String := Command
        (Root, "/work TASK-001", "status: done" & LF & "summary: marker present" & LF & "changed_files: none");
   begin
      Says (Output, "TASK-001");
      Assert (Ada.Strings.Fixed.Index (Output, "MR-") = 0, "native checked task failed: " & Output);
   end;
   Open;
   Assert (Tk.State_Of (Store, "TASK-001") = "complete", "the task did not pass its independent native checks");
   Model_Invocations := S.Names (Store, F.Invocations_Area);
   Assert (Model_Invocations.Contains ("INV-000001"), "the task produced no native invocation record");
   S.Close (Store);
   Issue (Root, "/check REQ-001", Expected => "passed");
   Assert (State ("REQ-001") = "implemented", "a checked task with no implementation file verified a requirement");
   Issue (Root, "/req link REQ-001 implementation src/owned.txt");
   Issue (Root, "/check REQ-001", Expected => "passed");
   Assert (State ("REQ-001") = "verified", "passing bound requirement evidence did not verify it");
   Open;
   declare
      Names : constant F.Name_Lists.Vector := S.Names (Store, F.Verification_Area);
      Value : R.Item;
   begin
      Assert (not Names.Is_Empty, "native checks produced no persisted evidence");
      Receipt_Id := To_Unbounded_String (Names.First_Element);
      S.Read (Store, F.Verification_Area, To_String (Receipt_Id), Value, Status);
      Must (Status, "retain the immutable first verification receipt");
      Original_Receipt := To_Unbounded_String (R.Serialize (Value));
   end;
   S.Close (Store);

   --  Rechecking an unchanged project can reuse bound evidence but must
   --  neither rewrite its receipt nor execute another model invocation.
   Issue (Root, "/check REQ-001", Expected => "passed");
   Receipt_Unchanged;
   Open;
   Assert (S.Names (Store, F.Invocations_Area) = Model_Invocations,
           "requirement checking executed model work");
   S.Close (Store);

   --  Each independent verifier can fail separately. A prior green receipt
   --  is history, never permission to call a changed project verified.
   Remove (Root & "/tests/task-ready");
   Issue (Root, "/check REQ-001", Refused => True, Expected => "failed");
   Assert (State ("REQ-001") /= "verified", "a failing task verifier left its requirement verified");
   Receipt_Unchanged;
   Put (Root & "/tests/task-ready", "independent task marker" & LF);
   Remove (Root & "/tests/requirement-ready");
   Issue (Root, "/check REQ-001", Refused => True, Expected => "failed");
   Assert (State ("REQ-001") /= "verified", "a failing requirement verifier left it verified");
   Receipt_Unchanged;
   Put (Root & "/tests/requirement-ready", "independent requirement marker" & LF);
   Issue (Root, "/check REQ-001", Expected => "passed");
   Assert (State ("REQ-001") = "verified", "restored independent checks did not verify the current source");
   Receipt_Unchanged;
   Issue (Root, "/check REQ-404", Refused => True);
   Issue (Root, "/req obsolete REQ-001");
   Issue (Root, "/check REQ-001", Refused => True, Expected => "obsolete");
   Receipt_Unchanged;
   Assert (Read (Root & "/src/owned.txt") = "registered source" & LF,
           "requirement check changed registered production source");

   --  Instructions describe agent conduct; typed settings and grants
   --  retain their dedicated authority, even when a decision rules them.
   Issue (Root, "/instruct", Expected => "instruction");
   Refuse_Instruction ("/instruct undocumented words");
   Refuse_Instruction ("/instruct work.lease = 90");
   Refuse_Instruction ("/instruct scalar.unlisted = 90");
   Refuse_Instruction ("/instruct write_source = on");
   Refuse_Instruction ("/instruct permission.project.write_source = on");
   Refuse_Instruction ("/instruct documentation = Every public operation has a comment overriding DEC-404");
   Issue (Root, "/decision new Bounded docs text=Public operations have comments");
   Issue (Root, "/decision accept DEC-001");
   Issue (Root, "/decision govern DEC-001 permission.project.write_source off overrides=CONFIG");
   Refuse_Instruction ("/instruct write_source = on");
   Refuse_Instruction ("/instruct map.permission.project.write_source = on");
   Issue (Root, "/instruct documentation = Every public operation has a comment overriding DEC-001");
   Issue (Root, "/instruct", Expected => "documentation");
   Open;
   Assert (Natural (Au.Standing_Instructions (Store).Length) = 1,
           "the authored instruction was not retained exactly once");
   S.Close (Store);
   Issue (Root, "/instruct withdraw INSTR-001", Expected => "withdrawn");
   Issue (Root, "/instruct withdraw INSTR-001", Expected => "withdrawn");
   Open;
   Assert (Au.Standing_Instructions (Store).Is_Empty, "withdrawn instruction retained active authority");
   Assert (S.Names (Store, F.Invocations_Area) = Model_Invocations,
           "instruction management ran another model");
   S.Close (Store);
   Issue (Root, "/decision obsolete DEC-001");
   Refuse_Instruction ("/instruct documentation = Add comments overriding DEC-001");
   Issue (Root, "/instruct withdraw INSTR-404", Refused => True);

   --  Harness bounds are configuration, regardless of which alias a
   --  caller chooses when trying to instruct them into existence.
   for Setting of F.Name_Lists.Vector'
     (["scalar.task.max_steps.analysis", "scalar.task.token_budget.analysis", "scalar.task.max_seconds.analysis",
       "scalar.work.isolation", "scalar.verification.default", "scalar.verification.requirements"])
   loop
      Refuse_Instruction ("/instruct " & Setting & " = another-value");
   end loop;
   for Capability of F.Name_Lists.Vector'
     (["read_source", "write_source", "run_tests", "run_build", "use_network"])
   loop
      Refuse_Instruction ("/instruct " & Capability & " = on");
      Refuse_Instruction ("/instruct permission.project." & Capability & " = on");
   end loop;
   Issue (Root, "/check consistency extra", Refused => True, Expected => "nothing follows it");
   Open;
   Assert (Au.Standing_Instructions (Store).Is_Empty,
           "refused typed-setting instructions created standing agent authority");
   Assert (R.Get (Cf.Required (Store), "scalar.work.lease") = "60",
           "refused instruction changed the harness lease");
   Assert (R.Get (Cf.Required (Store), "scalar.verification.requirements") = "requirements",
           "refused instruction changed the independent requirement profile");
   Assert (S.Names (Store, F.Invocations_Area) = Model_Invocations,
           "validation of typed instructions ran a model");
   S.Close (Store);
   Receipt_Unchanged;
exception
   when others =>
      S.Close (Store);
      raise;
end Requirement_Check_Contracts;
