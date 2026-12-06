separate (Tests.Workflow_Command_Cases)
procedure Task_Refusals_Preserve_Persisted_Authority
  (T : in out AUnit.Test_Cases.Test_Case'Class)
is
   pragma Unreferenced (T);
   Root : constant String := Fresh ("task-refusal-authority", Apart => False);
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;

   function Snapshot return String is
      Text : Unbounded_String;
      Value : R.Item;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open task authority snapshot");
      for Area in F.Area loop
         if Area in F.Config_Area | F.Specs_Area | F.Requirements_Area | F.Decisions_Area
                    | F.Tasks_Area | F.Verification_Area | F.Invocations_Area
         then
            for Name of S.Names (Store, Area) loop
               S.Read (Store, Area, Name, Value, Status);
               Check (Status, "read task authority record " & Name);
               Append (Text, F.Area'Image (Area) & LF & Name & LF & R.Serialize (Value) & LF);
            end loop;
         end if;
      end loop;
      S.Close (Store);
      return To_String (Text);
   end Snapshot;

   procedure Refused (Line : String) is
      Before : constant String := Snapshot;
   begin
      Say (Root, Line, "MR-");
      Assert (Snapshot = Before, "a refused task command changed stored authority: " & Line);
   end Refused;

   procedure Observed (Line : String) is
      Before : constant String := Snapshot;
   begin
      Say (Root, Line);
      Assert (Snapshot = Before, "a read-only task command changed stored authority: " & Line);
   end Observed;

   procedure No_Work is
   begin
      Assert (Calls = 0 and then Read (Root & "/src/hello.adb") = Before_Body,
              "task administration invoked an agent or rewrote implementation");
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open task administration provenance");
      Assert (S.Names (Store, F.Invocations_Area).Is_Empty
              and then S.Names (Store, F.Verification_Area).Is_Empty,
              "task administration invented invocation or verification evidence");
      S.Close (Store);
   end No_Work;
begin
   Say (Root, "/task new Independent first review kind=analysis", "TASK-001");
   Say (Root, "/task new Independent second review kind=analysis", "TASK-002");
   for Line of F.Name_Lists.Vector'
     (["/task list state=candidate", "/task list candidate",
       "/task list kind=analysis", "/task list component=core",
       "/task list state=waiting-for-parts", "/task list waiting for parts",
       "/task list to-integrate", "/task list checks_failed",
       "/task list serves retired", "/task list waiting on an ended task"])
   loop
      Observed (Line);
   end loop;
   Observed ("/task accept");
   Observed ("/task reject");
   Observed ("/task step");
   Observed ("/task kept");
   Observed ("/task plan");
   Observed ("/task derive");
   Observed ("/task help");
   Observed ("/task verify all");
   Observed ("/task integrate all");
   for Line of F.Name_Lists.Vector'
     (["/task unknown", "/task new", "/task audit",
       "/task context", "/task context TASK-001 unexpected",
       "/task context TASK-001 profile=", "/task context TASK-001 profile=missing",
       "/task link", "/task note", "/task grant", "/task withhold",
       "/task rehome", "/task split", "/task verify", "/task complete", "/task integrate",
       "/task diff", "/task kept diff", "/task kept restore", "/task kept drop",
       "/task show", "/task show all", "/task show candidate", "/task show TASK-999",
       "/task list unknown=value", "/task list kind=analysys", "/task list state=unknown",
       "/task list canddate", "/task list blocked state=ready",
       "/work TASK-001 unknown=value", "/work TASK-001 profile=missing",
       "/work TASK-001 steps=1", "/work TASK-001 model=missing.gguf",
       "/work TASK-001 model=missing.gguf steps=0",
       "/work TASK-001 model=missing.gguf steps=abc",
       "/task cancel", "/task cancel all", "/task cancel candidate", "/task cancel TASK-001 now",
       "/task cancel TASK-001", "/task reopen TASK-001",
       "/task move", "/task move TASK-001", "/task move all ready",
       "/task accept candidate", "/task complete candidate",
       "/task reopen", "/task depend", "/task depend TASK-001",
       "/task accept TASK-001 unexpected", "/task reject TASK-001 unexpected",
       "/task audit TASK-001 unexpected", "/task reopen TASK-001 unexpected",
       "/task reconsider TASK-001 unexpected", "/task note TASK-001", "/task link TASK-001",
       "/task grant TASK-001", "/task withhold TASK-001", "/task split TASK-001",
       "/task rehome core", "/task depend TASK-001 TASK-002 remove extra",
       "/task depend TASK-001 TASK-999", "/task depend TASK-001 TASK-001",
       "/task edit TASK-001 notes+=one", "/task edit TASK-001 requirements+=REQ-001",
       "/task edit TASK-001 depends_on-=TASK-002", "/task edit TASK-001 title+=revised",
       "/task edit TASK-001",
       "/task grant TASK-001 imaginary", "/task withhold TASK-001 imaginary",
       "/task split TASK-001 One part", "/task split TASK-999 One; Two",
       "/task rehome TASK-001 missing-component", "/task edit TASK-001 kind=missing-kind",
       "/task kept unknown",
       "/task move TASK-001 ready", "/task move TASK-001 waiting", "/task move TASK-001 refused",
       "/task move TASK-001 stopped", "/task move TASK-001 to integrate",
       "/task move TASK-001 running", "/task move TASK-001 complete",
       "/task move TASK-001 cancelled reason", "/task reconsider TASK-001",
       "/task verify TASK-001", "/task integrate TASK-001", "/task complete TASK-999",
       "/task link TASK-001 REQ-999", "/task audit TASK-999"])
   loop
      Refused (Line);
      Assert (Task_State (Root) = "candidate" and then Task_State (Root, "TASK-002") = "candidate",
              "a refused command changed an approval standing");
      No_Work;
   end loop;
   Say (Root, "/task accept TASK-001");
   Assert (Task_State (Root) = "accepted", "explicit first approval was not persisted");
   Refused ("/work TASK-001 model=missing.gguf");
   Put (Root & "/not-a-model.gguf", "not a GGUF model");
   Refused ("/work TASK-001 model=" & Root & "/not-a-model.gguf");
   Ada.Directories.Create_Directory (Root & "/unreadable-model.gguf");
   Refused ("/work TASK-001 model=" & Root & "/unreadable-model.gguf");
   No_Work;
   Observed ("/task list accepted");
   Observed ("/task list state=ready");
   Refused ("/task verify TASK-001");
   declare
      Before : constant String := Snapshot;
   begin
      Say (Root, "/task accept TASK-001");
      Say (Root, "/task move TASK-001 accepted");
      Assert (Snapshot = Before, "idempotent acceptance made another task revision");
   end;
   Refused ("/task reconsider TASK-001");
   Refused ("/task move TASK-001 running");
   Refused ("/task move TASK-001 complete");
   Refused ("/task move TASK-001 ready");
   Say (Root, "/task move TASK-001 blocked Waiting for independent review");
   Assert (Task_State (Root) = "blocked" and then Task_State (Root, "TASK-002") = "candidate",
           "explicit blocking affected another task or lost its own state");
   Refused ("/task move TASK-001 running");
   Say (Root, "/task accept TASK-001");
   Assert (Task_State (Root) = "accepted", "explicit acceptance did not release the operator's block");
   Say (Root, "/task cancel TASK-001");
   Assert (Task_State (Root) = "cancelled", "explicit cancellation did not persist");
   Observed ("/task cancel TASK-001");
   Refused ("/task complete TASK-001");
   Refused ("/task accept TASK-001");
   Refused ("/task reconsider TASK-001");
   Say (Root, "/task reopen TASK-001");
   Assert (Task_State (Root) = "accepted", "explicit reopening did not restore the accepted task");
   Say (Root, "/task reject TASK-002 reason=Review declined");
   Assert (Task_State (Root, "TASK-002") = "rejected", "explicit rejection did not persist");
   Refused ("/task complete TASK-002");
   Refused ("/task accept TASK-002");
   Refused ("/task reopen TASK-002");
   Say (Root, "/task reconsider TASK-002");
   Assert (Task_State (Root, "TASK-002") = "candidate" and then Task_State (Root) = "accepted",
           "reconsideration approved the rejected task or changed another task");
   Say (Root, "/task accept TASK-002");
   Assert (Task_State (Root, "TASK-002") = "accepted", "approval after reconsideration did not persist");
   Say (Root, "/task split TASK-001 First independent part; Second independent part", "TASK-003");
   Assert (Task_State (Root, "TASK-003") = "accepted"
           and then Task_State (Root, "TASK-004") = "accepted",
           "splitting an accepted task did not preserve its explicit approval for both parts");
   Refused ("/task complete TASK-001");
   Say (Root, "/task cancel TASK-003");
   Say (Root, "/task reject TASK-004 reason=No longer required");
   Say (Root, "/task show TASK-001", "TASK-003 cancelled");
   Say (Root, "/task list waiting on an ended task", "no task matches");
   Assert (Task_State (Root) = "blocked",
           "ended parts did not leave their parent visibly blocked for operator resolution");
   for Line of F.Name_Lists.Vector'
     (["/task list blocked", "/task list state=blocked",
       "/task list state=cancelled", "/task list rejected",
       "/task list parent=TASK-001", "/task list kind=analysis parent=TASK-001"])
   loop
      Observed (Line);
   end loop;
   No_Work;
   Say (Root, "/task reconsider TASK-004");
   Say (Root, "/task accept TASK-004");
   Say (Root, "/task cancel TASK-004");
   Say (Root, "/task accept TASK-001");
   Put (Root & "/src/hello.adb", Fixed_Body);
   declare
      Said : constant String := Issue (Root, "/task complete TASK-001");
   begin
      Assert (Task_State (Root) = "complete"
              and then Ada.Strings.Fixed.Index (Said, "TASK-003 cancelled") > 0
              and then Ada.Strings.Fixed.Index (Said, "TASK-004 cancelled") > 0,
              "manual parent completion omitted its explicitly ended parts: " & Said);
   end;
   Put (Root & "/src/hello.adb", Before_Body);

   --  A parsed profile= setting must select that named model profile, not
   --  silently fall back to the default.  Keep this after No_Work: a valid
   --  context request deliberately retains its source-bound manifest.
   Say (Root, "/reconfigure map.model.small=""context=2300 reserve=0"" confirm=yes");
   Say (Root, "/task context TASK-001 profile=small", "of 2300");
   declare
      Before : constant String := Snapshot;
   begin
      Say (Root, "/task context TASK-001 profile=small", "of 2300");
      Assert (Snapshot = Before,
              "rebuilding the same named-profile context retained another manifest");
   end;
   Refused ("/task context TASK-001 profile=");
   Refused ("/task context TASK-001 profile=missing");

   --  Passing the four-byte preflight is not completion: a model-backed
   --  worker that cannot load its file must retain a blocked attempt and
   --  leave the implementation untouched for an explicit retry.
   Put (Root & "/broken-model.gguf", "GGUF");
   Say (Root, "/task new Exercise model startup failure kind=analysis", "TASK-005");
   Say (Root, "/task accept TASK-005");
   declare
      Said : constant String := Issue
        (Root, "/work TASK-005 model=" & Root & "/broken-model.gguf steps=1");
   begin
      Assert (Task_State (Root, "TASK-005") = "blocked" and then Calls = 0
              and then Read (Root & "/src/hello.adb") = Before_Body,
              "a failed model-backed worker changed implementation or lost its attempt: " & Said);
   end;

   Put (Root & "/src/hello.adb", Fixed_Body);
   Put (Root & "/simulated-work-model.gguf", "GGUF");
   Say (Root, "/task new Exercise successful model handoff kind=analysis", "TASK-006");
   Say (Root, "/task accept TASK-006");
   declare
      Said : constant String := Issue
        (Root, "/work TASK-006 model=" & Root & "/simulated-work-model.gguf steps=2");
   begin
      Assert (Task_State (Root, "TASK-006") = "complete" and then Calls = 0
              and then Ada.Strings.Fixed.Index (Said, "The simulated model completed its review.") > 0
              and then Ada.Strings.Fixed.Index (Said, "read") > 0
              and then Read (Root & "/src/hello.adb") = Fixed_Body,
              "a successful model-backed worker lost its trace or changed implementation: " & Said);
   end;
   Say (Root, "/task verify all");
   Observed ("/task integrate all");

   Say (Root, "/task new Waiting dependent kind=analysis", "TASK-007");
   Say (Root, "/task new Independent prerequisite kind=analysis", "TASK-008");
   Say (Root, "/task new Rejected prerequisite kind=analysis", "TASK-009");
   Say (Root, "/task reject TASK-009 reason=Not required");
   Assert (Task_State (Root, "TASK-009") = "rejected",
           "the rejected-dependency fixture did not retain its terminal standing");
   Refused ("/task depend TASK-006 TASK-007");
   Observed ("/task depend TASK-007 TASK-006");
   Refused ("/task depend TASK-007 TASK-003");
   Refused ("/task depend TASK-007 TASK-009");
   Say (Root, "/task depend TASK-007 TASK-008");
   Refused ("/task complete TASK-007");
   Say (Root, "/task move TASK-008 blocked Awaiting operator evidence");
   Refused ("/task complete TASK-007");
   Say (Root, "/task accept TASK-008");
   Say (Root, "/task split TASK-008 First prerequisite part; Second prerequisite part", "TASK-010");
   Refused ("/task complete TASK-007");

   declare
      Before_Calls : constant Natural := Calls;
      Before_Source : constant String := Read (Root & "/src/hello.adb");
   begin
      Say (Root, "/req new Retired obligation text=This review is no longer required", "REQ-001");
      Say (Root, "/task new Review retired obligation kind=analysis", "TASK-012");
      Say (Root, "/task edit TASK-012 requirements=REQ-001");
      Say (Root, "/req reject REQ-001");
      declare
         Before : constant String := Snapshot;
      begin
         Say (Root, "/task accept TASK-012", "MR-");
         Assert (Snapshot = Before, "accepting a task serving only retired intent changed stored authority");
      end;
      Observed ("/task list serves retired");
      Assert (Task_State (Root, "TASK-012") = "candidate",
              "a task serving only a retired requirement was accepted or lost");

      Say (Root, "/task new Dependent bulk approval kind=analysis", "TASK-013");
      Say (Root, "/task new Ready bulk approval kind=analysis", "TASK-014");
      Say (Root, "/task depend TASK-013 TASK-014");
      Say (Root, "/task accept TASK-013 TASK-014", "TASK-014");
      Assert (Task_State (Root, "TASK-013") = "accepted"
              and then Task_State (Root, "TASK-014") = "accepted",
              "bulk acceptance lost a dependent task or approved work beyond the named tasks");
      Assert (Calls = Before_Calls and then Read (Root & "/src/hello.adb") = Before_Source,
              "retirement or bulk approval invoked an agent or rewrote implementation");
   end;
exception
   when others =>
      S.Close (Store);
      raise;
end Task_Refusals_Preserve_Persisted_Authority;
