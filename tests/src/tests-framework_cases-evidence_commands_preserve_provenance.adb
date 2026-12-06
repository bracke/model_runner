separate (Tests.Framework_Cases)
procedure Evidence_Commands_Preserve_Provenance (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Rs renames Model_Runner.Framework.Results;
   Store : S.Store;
   Change : S.Transaction;
   Status : E.Error_Info;
   Recovery : S.Recovery_Report;
   Root, Id, Answer, Manifest : Unbounded_String;
   Original_Task, Original_Invocation, Original_Verification : Unbounded_String;
   Original_Call_Shapes, Original_Requirement_Check, Original_Project_Check : Unbounded_String;
   Original_Empty_Agent : Unbounded_String;
   Large : Rs.Result;
   Sentinel : constant String := "END-OF-PROTECTED-RESULT";
   Payload : constant String := [1 .. Rs.Inline_Limit + 1 => 'x'] & LF & Sentinel;

   procedure Open is
   begin
      S.Open (Store, To_String (Root), Recovery, Status);
      Assert (E.Is_Ok (Status), "evidence fixture could not reopen: " & Code_Of (Status));
   end Open;

   function Saved (Area : F.Area; Name : String) return String is
      Value : R.Item;
   begin
      S.Read (Store, Area, Name, Value, Status);
      Assert (E.Is_Ok (Status), "evidence record was not read: " & Name & " " & Code_Of (Status));
      return R.Serialize (Value);
   end Saved;

   procedure Unchanged is
      Back : Rs.Result;
   begin
      Open;
      Assert (R.Serialize (Definition_Of (Store, To_String (Id))) = To_String (Original_Task)
              and then Tk.State_Of (Store, To_String (Id)) = "complete",
              "an evidence display revised or reopened completed work");
      Assert (Saved (F.Invocations_Area, "INV-000001") = To_String (Original_Invocation),
              "an evidence display changed invocation provenance");
      Assert (Saved (F.Verification_Area, "VER-000001") = To_String (Original_Verification),
              "an evidence display changed independent verification");
      Assert (Saved (F.Invocations_Area, "INV-SYNTHETIC") = To_String (Original_Call_Shapes)
              and then Saved (F.Verification_Area, "VER-000000-REQ")
                         = To_String (Original_Requirement_Check)
              and then Saved (F.Verification_Area, "VER-000000-PROJECT")
                         = To_String (Original_Project_Check)
              and then Saved (F.Runtime_Area, "agent.AG-SYNTHETIC") = To_String (Original_Empty_Agent),
              "an evidence display changed a retained display-shape record");
      Rs.Read (Store, To_String (Large.Id), Back, Status);
      Assert (E.Is_Ok (Status) and then To_String (Back.Payload) = Payload,
              "an evidence display changed the large retained payload");
      S.Close (Store);
   end Unchanged;

   procedure Issue (Line : String; Contains : String := "") is
      Said : constant String := Command_Output (To_String (Root), [Line]);
   begin
      Assert (Said'Length > 0 and then Ada.Strings.Fixed.Index (Said, "MR-") = 0,
              "evidence display did not answer the valid command: " & Line & LF & Said);
      Assert (Contains = "" or else Ada.Strings.Fixed.Index (Said, Contains) > 0,
              "evidence display lost its provenance: " & Line & LF & Said);
      Unchanged;
   end Issue;
begin
   Task_Project
     (Store, "evidence-command-contracts",
      "set execution.allowed = test" & LF
      & "profile checks = Oracle: test -f src/hello.adb" & LF
      & "scalar verification.default = checks" & LF);
   Root := To_Unbounded_String (Fresh_Root (Store));
   Dirs.Create_Path (To_String (Root) & "/src");
   Put_File (To_String (Root) & "/src/hello.adb", "procedure Hello is begin null; end Hello;" & LF);
   Tk.Create (Store, Change, Fields ("Inspect independent evidence", "analysis"), "user", "", Id, Status);
   S.Commit (Store, Change, Status);
   Assert (E.Is_Ok (Status), "evidence task was not created");
   Tk.Move (Store, Change, To_String (Id), "accepted", "", Status => Status);
   S.Commit (Store, Change, Status);
   Assert (E.Is_Ok (Status), "evidence task was not accepted");
   S.Close (Store);
   declare
      Said : constant String :=
        Command_Output (To_String (Root), ["/work " & To_String (Id)],
                        "status: done" & LF & "summary: Inspected the fixture without changes.");
   begin
      Assert (Ada.Strings.Fixed.Index (Said, "MR-") = 0,
              "native work could not prepare independent evidence: " & Said);
   end;
   Open;
   Assert (Tk.State_Of (Store, To_String (Id)) = "complete", "checked evidence task did not complete");
   declare
      Invocation, Verification : R.Item;
   begin
      S.Read (Store, F.Invocations_Area, "INV-000001", Invocation, Status);
      Assert (E.Is_Ok (Status) and then R.Get (Invocation, "task") = To_String (Id),
              "native invocation did not bind the task");
      Answer := To_Unbounded_String (R.Get (Invocation, "result"));
      Manifest := To_Unbounded_String (R.Get (Invocation, "context_manifest"));
      S.Read (Store, F.Verification_Area, "VER-000001", Verification, Status);
      Assert (E.Is_Ok (Status) and then R.Get (Verification, "passed") = "true"
              and then R.Get (Verification, "task") = To_String (Id),
              "native verification did not independently check the task");
   end;
   Original_Task := To_Unbounded_String (R.Serialize (Definition_Of (Store, To_String (Id))));
   Original_Invocation := To_Unbounded_String (Saved (F.Invocations_Area, "INV-000001"));
   Original_Verification := To_Unbounded_String (Saved (F.Verification_Area, "VER-000001"));
   Large := (Kind => Rs.Analysis, Producer => To_Unbounded_String ("independent-fixture"),
             Summary => To_Unbounded_String ("Large retained payload"),
             Payload => To_Unbounded_String (Payload), others => <>);
   Rs.Add (Store, Change, Large, Status);
   declare
      Invocation : R.Item := R.Create
        (Model_Runner.Framework.Schemas.Invocation_Schema, 1, "INV-SYNTHETIC", 1);
      Requirement_Check : R.Item := R.Create
        (Model_Runner.Framework.Schemas.Evidence_Schema, 1, "VER-000000-REQ", 1);
      Project_Check : R.Item := R.Create
        (Model_Runner.Framework.Schemas.Evidence_Schema, 1, "VER-000000-PROJECT", 1);
      Agent : R.Item := R.Create
        (Model_Runner.Framework.Schemas.Agent_Schema, 1, "AG-SYNTHETIC", 1);
   begin
      R.Set (Invocation, "task", To_String (Id));
      R.Set (Invocation, "state", "completed");
      R.Set (Invocation, "agent", "AG-SYNTHETIC");
      R.Set (Invocation, "model_profile", "test");
      R.Set (Invocation, "context_manifest", "CTX-SYNTHETIC");
      R.Set (Invocation, "result_contract", "work_claim");
      R.Set (Invocation, "started_at", "2026-01-01T00:00:00Z");
      R.Set (Invocation, "call.1", "edit" & ASCII.HT & "x" & ASCII.HT & "answer" & ASCII.HT & "answered");
      R.Set (Invocation, "call.2", "lookup" & ASCII.HT & "x" & ASCII.HT & "answer");
      R.Set (Invocation, "call.3", "read" & ASCII.HT & "x");
      R.Set (Invocation, "call.4", "plain");
      R.Set (Invocation, "status", "done");
      R.Set (Requirement_Check, "task", "REQ-SYNTHETIC");
      R.Set (Requirement_Check, "profile", "checks");
      R.Set (Requirement_Check, "started_at", "2026-01-01T00:00:00Z");
      R.Set (Requirement_Check, "ended_at", "2026-01-01T00:00:01Z");
      R.Set (Requirement_Check, "repository_revision", "abc123");
      R.Set (Requirement_Check, "configuration_fingerprint", "0000000000000000");
      R.Set (Requirement_Check, "passed", "true");
      R.Set (Project_Check, "profile", "checks");
      R.Set (Project_Check, "task", "");
      R.Set (Project_Check, "started_at", "2026-01-01T00:00:00Z");
      R.Set (Project_Check, "ended_at", "2026-01-01T00:00:01Z");
      R.Set (Project_Check, "repository_revision", "abc123");
      R.Set (Project_Check, "configuration_fingerprint", "0000000000000000");
      R.Set (Project_Check, "passed", "true");
      R.Set (Agent, "state", "completed");
      R.Set (Agent, "task", To_String (Id));
      R.Set (Agent, "started_at", "2026-01-01T00:00:00Z");
      R.Set (Agent, "summary", "");
      R.Set (Agent, "depth", "2");
      R.Set (Agent, "permissions", "create_children max_depth=2" & LF & "read");
      S.Put (Change, F.Invocations_Area, "INV-SYNTHETIC", Invocation);
      S.Put (Change, F.Verification_Area, "VER-000000-REQ", Requirement_Check);
      S.Put (Change, F.Verification_Area, "VER-000000-PROJECT", Project_Check);
      S.Put (Change, F.Runtime_Area, "agent.AG-SYNTHETIC", Agent);
   end;
   S.Commit (Store, Change, Status);
   Assert (E.Is_Ok (Status), "large independent result could not be committed: " & Code_Of (Status));
   Original_Call_Shapes := To_Unbounded_String (Saved (F.Invocations_Area, "INV-SYNTHETIC"));
   Original_Requirement_Check := To_Unbounded_String
     (Saved (F.Verification_Area, "VER-000000-REQ"));
   Original_Project_Check := To_Unbounded_String
     (Saved (F.Verification_Area, "VER-000000-PROJECT"));
   Original_Empty_Agent := To_Unbounded_String (Saved (F.Runtime_Area, "agent.AG-SYNTHETIC"));
   S.Close (Store);

   Issue ("/state", "VER-000001");
   Issue ("/task audit " & To_String (Id), "INV-000001");
   Issue ("/task show " & To_String (Id), To_String (Id));
   Issue ("/result INV-000001", To_String (Id));
   Issue ("/result inv-1", To_String (Id));
   Issue ("/result VER-000001", "Oracle");
   Issue ("/result ver-1", "Oracle");
   Issue ("/result AG-000001", To_String (Id));
   Issue ("/result ag-1", To_String (Id));
   Issue ("/result INV-SYNTHETIC", "answered");
   Issue ("/result VER-000000-REQ", "REQ-SYNTHETIC");
   Issue ("/result VER-000000-PROJECT", "passed");
   Issue ("/result AG-SYNTHETIC", "(it gave none)");
   Issue ("/result " & To_String (Manifest), To_String (Id));
   Issue ("/result " & To_String (Answer), "Inspected the fixture");
   Issue ("/result " & Slice (Answer, 5, 12), "Inspected the fixture");
   Issue ("/result 1", "Inspected the fixture");
   Issue ("/result " & To_String (Id), "VER-000001");
   declare
      Short : constant String := Command_Output (To_String (Root), ["/result " & To_String (Large.Id)]);
   begin
      Assert (Ada.Strings.Fixed.Index (Short, "Large retained payload") > 0
              and then Ada.Strings.Fixed.Index (Short, Sentinel) = 0,
              "an unrequested large payload was read whole or lost its summary");
      Unchanged;
   end;
   Issue ("/result " & To_String (Large.Id) & " full", Sentinel);
   for Line of F.Name_Lists.Vector'
     (["/result RES-DOES-NOT-EXIST", "/result INV-0", "/result VER-0", "/result CTX-UNKNOWN"])
   loop
      declare
         Said : constant String := Command_Output (To_String (Root), [Line]);
      begin
         Assert (Ada.Strings.Fixed.Index (Said, "MR-") > 0
                 and then Ada.Strings.Fixed.Index (Said, "MR-INTERNAL-") = 0,
                 "unknown evidence did not fail explicitly: " & Line & LF & Said);
         Unchanged;
      end;
   end loop;
exception
   when others =>
      S.Close (Store);
      raise;
end Evidence_Commands_Preserve_Provenance;
