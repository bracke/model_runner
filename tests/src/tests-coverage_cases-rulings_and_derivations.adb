with Model_Runner.Framework.Permissions;

separate (Tests.Coverage_Cases)
procedure Rulings_And_Derivations (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Pm renames F.Permissions;
   Root : constant String := Fresh ("rulings-and-derivations");
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;
   Change : S.Transaction;
   Req, Replacement, Work : Unbounded_String;
   Held : Nt.Entity;

   procedure Open is
   begin
      S.Open (Store, Root, Recovery, Status);
      Must (Status, "open ruling fixture");
   end Open;

   function Setting (Key : String) return String is
   begin
      Open;
      declare
         Value : constant String := R.Get (Cf.Required (Store), Key);
      begin
         S.Close (Store);
         return Value;
      end;
   end Setting;

   function Decision return Nt.Entity is
      Value : Nt.Entity;
   begin
      Open;
      Nt.Read (Store, Nt.Decision, "DEC-001", Value, Status);
      Must (Status, "read governing decision");
      S.Close (Store);
      return Value;
   end Decision;

   procedure Rejected_Ruling (Text : String) is
      Before : constant Nt.Entity := Decision;
      Before_Lease : constant String := Setting ("scalar.work.lease");
   begin
      Issue (Root, Text, Refused => True);
      Assert (Decision = Before and then Setting ("scalar.work.lease") = Before_Lease,
              "invalid ruling changed its decision or configuration");
   end Rejected_Ruling;

   procedure Commit is
   begin
      Must (Status, "stage ruling fixture");
      S.Commit (Store, Change, Status);
      Must (Status, "commit ruling fixture");
   end Commit;
begin
   Initialize
     (Store, Root,
      "set components = parser" & LF & "set components = lexer" & LF
      & "map component.parser = roots=src/parser/" & LF
      & "map component.lexer = roots=src/lexer/" & LF
      & "scalar work.lease = 60" & LF
      & "map permission.project.use_network = off" & LF);
   Dirs.Create_Path (Root & "/src/parser");
   Dirs.Create_Path (Root & "/src/lexer");
   Put (Root & "/authored.txt", "keep this source" & LF);
   S.Close (Store);

   Issue (Root, "/decision new Bound work text=Work has a bounded lease");
   Issue (Root, "/decision accept DEC-001");
   Issue (Root, "/decision govern DEC-001 work.lease 90");
   Assert (Setting ("scalar.work.lease") = "60", "a disagreement implicitly overrode CONFIG");
   Issue (Root, "/decision show DEC-001", Expected => "90");
   Issue (Root, "/decision govern DEC-001 work.lease 90 overrides=CONFIG");
   Assert (Setting ("scalar.work.lease") = "90", "an explicit ruling was not applied to CONFIG");
   declare
      Before : constant Nt.Entity := Decision;
   begin
      Issue (Root, "/decision govern DEC-001 work.lease 90 overrides=CONFIG");
      Assert (Decision = Before, "replayed identical ruling allocated another decision revision");
   end;
   Rejected_Ruling ("/decision govern DEC-001 work.lease 100 overrides=DEC-404");
   Rejected_Ruling ("/decision govern DEC-001 work.lease nonsense overrides=CONFIG");
   Rejected_Ruling ("/decision govern DEC-001 absent.setting 100 overrides=CONFIG");
   Rejected_Ruling ("/decision govern DEC-001 permission.project none");
   for Invalid of F.Name_Lists.Vector'
     (["task.max_seconds.analysis unbounded", "task.max_steps.absent 3",
       "permission.project.read_source roots=../outside/"])
   loop
      Rejected_Ruling ("/decision govern DEC-001 " & Invalid & " overrides=CONFIG");
   end loop;
   declare
      Before : constant Nt.Entity := Decision;
      Text : constant String := Command (Root, "/decision show DEC-001");
   begin
      Says (Text, "work.lease");
      Assert (Decision = Before, "presenting a disagreement revised the ruling");
   end;

   --  An absent known limit has no CONFIG value to override. Its accepted
   --  ruling must still become the effective setting, including aliases.
   Issue (Root, "/decision govern DEC-001 task.max_steps.analysis 7");
   Assert (Setting ("scalar.task.max_steps.analysis") = "7", "a kind-specific limit was not applied");
   Issue (Root, "/decision govern DEC-001 task.token_budget.analysis 1024");
   Assert (Setting ("scalar.task.token_budget.analysis") = "1024", "a bounded token ruling was not applied");
   Issue (Root, "/decision show DEC-001", Expected => "1024");
   Issue (Root, "/decision govern DEC-001 permission.project.write_source roots=missing/ overrides=CONFIG");
   Assert (Ada.Strings.Fixed.Index (Setting ("map.permission.project.write_source"), "missing/") > 0,
           "a missing source root was silently rewritten to a broader grant");
   Assert (not Dirs.Exists (Root & "/missing"), "showing a missing-root warning created the root");
   Issue (Root, "/decision govern DEC-001 permission.kind.analysis.use_network on overrides=CONFIG");
   Open;
   Assert (not Pm.Effective (Store, "analysis", "worker") (Pm.Use_Network).Granted,
           "a kind's ruling enlarged the project-level network authority");
   S.Close (Store);
   Issue (Root, "/decision govern DEC-001 task.max_steps.analysis none");
   Issue (Root, "/decision show DEC-001", Expected => "work.lease");
   Rejected_Ruling ("/decision govern DEC-001 task.max_steps.analysis none");

   --  Several accepted and pending entries exercise collective moves and
   --  refusal to claim authority over entries that have already retired.
   Issue (Root, "/decision new Replacement bounds text=Use the replacement bounds");
   Issue (Root, "/decision accept DEC-002");
   Issue (Root, "/decision obsolete DEC-002");
   Rejected_Ruling ("/decision govern DEC-001 work.lease 120 overrides=DEC-002");
   Issue (Root, "/spec new A separate specification text=Keep source immutable");
   Issue (Root, "/spec govern SPEC-001 scalar.agents.max_steps 5 overrides=CONFIG");
   Issue (Root, "/spec accept SPEC-001");
   Assert (Setting ("scalar.agents.max_steps") = "5", "accepted specification ruling did not apply");
   Issue (Root, "/spec show SPEC-001", Expected => "5");

   --  Acceptance derives work through the existing orchestrator. Explicit
   --  component links retain all scopes while selecting one task home.
   Open;
   Nt.Propose (Store, Change, Nt.Requirement, "", "Parse bounded input", "The parser SHALL bound input.",
               "Boundaries are checked.", "user", "", "project", Req, Status);
   Commit;
   Nt.Link (Store, Change, Nt.Requirement, To_String (Req), Nt.Component, "parser", Status);
   Commit;
   Nt.Link (Store, Change, Nt.Requirement, To_String (Req), Nt.Component, "lexer", Status);
   Commit;
   S.Close (Store);
   Issue (Root, "/req accept " & To_String (Req), Expected => "TASK-");
   Open;
   declare
      Defined : R.Item;
   begin
      for Id of Tk.List (Store) loop
         Tk.Definition (Store, Id, Defined, Status);
         Must (Status, "read derived task");
         if F.Lines_Of (R.Get (Defined, "requirements")).Contains (To_String (Req)) then
            Work := To_Unbounded_String (Id);
            exit;
         end if;
      end loop;
      Assert (Length (Work) > 0, "accepted requirement did not derive serving work");
   end;
   Assert (Nt.Links (Store, Nt.Requirement, To_String (Req), Nt.Component).Contains ("parser")
           and then Nt.Links (Store, Nt.Requirement, To_String (Req), Nt.Component).Contains ("lexer"),
           "derivation discarded a requirement's second component scope");
   S.Close (Store);
   Issue (Root, "/task accept " & To_String (Work));
   Issue (Root, "/req obsolete " & To_String (Req), Expected => To_String (Work));
   Issue (Root, "/task show " & To_String (Work), Expected => "obsolete");
   Issue (Root, "/req show " & To_String (Req), Expected => "obsolete");

   --  A replacement with a different scope is explicit, and serving work
   --  is linked to the replacement without reviving an obsolete source.
   Open;
   Nt.Propose (Store, Change, Nt.Requirement, "", "Replacement input", "The lexer SHALL classify input.",
               "Classes are retained.", "user", "", "lexer", Replacement, Status);
   Commit;
   S.Close (Store);
   Issue (Root, "/req accept " & To_String (Replacement));
   Issue (Root, "/req link " & To_String (Replacement) & " task " & To_String (Work));
   Issue (Root, "/req show " & To_String (Replacement), Expected => To_String (Work));
   Issue (Root, "/req link " & To_String (Replacement) & " dependency " & To_String (Req));
   Issue (Root, "/req show " & To_String (Replacement), Expected => To_String (Req));
   Issue (Root, "/req unlink " & To_String (Replacement) & " dependency " & To_String (Req));
   Open;
   Nt.Read (Store, Nt.Requirement, To_String (Req), Held, Status);
   Must (Status, "read retired source after relinking");
   Assert (To_String (Held.State) = "obsolete", "linking a replacement revived the retired requirement");
   Assert (Nt.Links (Store, Nt.Requirement, To_String (Replacement), Nt.Task_Link).Contains (To_String (Work)),
           "the replacement lost its explicit serving task");
   S.Close (Store);

   --  Dropping a ruling never writes an unrelated file, starts a model or
   --  automatically accepts the candidates emitted by orchestration.
   Issue (Root, "/decision govern DEC-001 permission.project.write_source none");
   Issue (Root, "/decision govern DEC-001 work.lease none");
   Issue (Root, "/decision show DEC-001", Expected => "Bound work");
   Assert (Read (Root & "/authored.txt") = "keep this source" & LF,
           "governance changed unrelated authored source");
   Open;
   Assert (S.Names (Store, F.Invocations_Area).Is_Empty, "governance invoked a model");
   for Id of Tk.List (Store) loop
      Assert (Tk.State_Of (Store, Id) in "candidate" | "accepted",
              "derivation ran or completed a task without an invocation");
   end loop;
   S.Close (Store);
exception
   when others =>
      S.Close (Store);
      raise;
end Rulings_And_Derivations;
