separate (Tests.Coverage_Cases)
procedure External_Accounting_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   Root : constant String := Fresh ("external-accounting-contracts");
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;
   Counter : Natural := 0;
   First_Id, First_Record : Unbounded_String;
   Original_Config : Unbounded_String;

   procedure Open is
   begin
      S.Open (Store, Root, Recovery, Status);
      Must (Status, "open native external accounting fixture");
   end Open;

   function Invocation_Count return Natural is
      Count : Natural := 0;
   begin
      for Name of S.Names (Store, F.Invocations_Area) loop
         if Ada.Strings.Fixed.Index (Name, "INV-") = Name'First
           and then Ada.Strings.Fixed.Index (Name, ".rev-") = 0
         then
            Count := Count + 1;
         end if;
      end loop;
      return Count;
   end Invocation_Count;

   procedure Attempt (Mode, Expected : String; Succeeds : Boolean := False) is
      Path : constant String := Root & "/simulated-work-" & Mode & ".gguf";
      Id : Unbounded_String;
      Before : Natural;
      Defined : R.Item;
   begin
      Counter := Counter + 1;
      Id := To_Unbounded_String ("TASK-00" & Ada.Strings.Fixed.Trim (Counter'Image, Ada.Strings.Both));
      Put (Path, "GGUF");
      Issue (Root, "/task new Native fixture " & Mode & " kind=analysis");
      Issue (Root, "/task accept " & To_String (Id));
      Open;
      Before := Invocation_Count;
      S.Close (Store);
      declare
         Output : constant String := Command (Root, "/work " & To_String (Id) & " model=" & Path & " steps=2");
      begin
         Says (Output, Expected);
         Assert (Ada.Strings.Fixed.Index (Output, "MR-INTERNAL-") = 0,
                 "a native child accounting boundary escaped as an internal error");
         if Mode = "lines" then
            Assert (Ada.Strings.Fixed.Index (Output, "first line excluded") = 0,
                    "failure summary retained output older than its bounded tail");
         elsif Mode = "long" then
            Assert (Ada.Strings.Fixed.Index (Output, String'(1 .. 450 => 'x')) = 0,
                    "failure summary exceeded its bounded diagnostic tail");
         end if;
      end;
      Open;
      Assert (Tk.State_Of (Store, To_String (Id)) = (if Succeeds then "complete" else "blocked"),
              "native child " & Mode & " ended in the wrong persisted task state");
      Assert (Invocation_Count = Before + 1, "native child attempt lost or duplicated its invocation");
      Assert (R.Serialize (Cf.Required (Store)) = To_String (Original_Config),
              "native child failure silently widened model or harness configuration");
      Tk.Definition (Store, To_String (Id), Defined, Status);
      Must (Status, "read task definition after native model handoff");
      Assert (R.Get (Defined, "kind") = "analysis", "native handoff changed the approved task kind");
      for Name of S.Names (Store, F.Invocations_Area) loop
         if Ada.Strings.Fixed.Index (Name, "INV-") = Name'First
           and then Ada.Strings.Fixed.Index (Name, ".rev-") = 0
         then
            declare
               Value : R.Item;
            begin
               S.Read (Store, F.Invocations_Area, Name, Value, Status);
               Must (Status, "read native invocation accounting");
               Assert (R.Get (Value, "state") /= "started", "a settled child left a live invocation");
               if First_Id = Null_Unbounded_String then
                  First_Id := To_Unbounded_String (Name);
                  First_Record := To_Unbounded_String (R.Serialize (Value));
               end if;
               if Name = To_String (First_Id) then
                  Assert (R.Serialize (Value) = To_String (First_Record),
                          "a later native attempt rewrote an earlier invocation receipt");
               end if;
            end;
         end if;
      end loop;
      S.Close (Store);
      Assert (Read (Root & "/src/owned.txt") = "developer source is retained" & LF,
              "external accounting failure changed registered source");
   end Attempt;
begin
   Initialize
     (Store, Root, "scalar task.max_steps.analysis = 3" & LF
      & "set execution.allowed = test" & LF
      & "profile checks = independent: test -f tests/ready" & LF
      & "scalar task.profile.analysis = checks" & LF
      & "scalar verification.default = checks" & LF);
   Original_Config := To_Unbounded_String (R.Serialize (Cf.Required (Store)));
   S.Close (Store);
   Dirs.Create_Path (Root & "/src");
   Dirs.Create_Path (Root & "/tests");
   Put (Root & "/tests/ready", "independent check fixture" & LF);
   Put (Root & "/src/owned.txt", "developer source is retained" & LF);

   --  These fixed filenames select owner test doubles in tests_main. The
   --  actual parent process still invokes, reads, accounts and persists;
   --  this is adapter coverage and makes no real-model qualification claim.
   Attempt ("missing-trace", "what it used cannot be told");
   Attempt ("empty-trace", "what it used cannot be told");
   Attempt ("incomplete-trace", "what it used cannot be told");
   Attempt ("error", "fixture exceeds the declared context room");
   Attempt ("silent", "the agent ended with");
   Attempt ("lines", "tail-three");
   Attempt ("long", "fixture-tail");
   Attempt ("model", "The simulated model completed its review.", Succeeds => True);

   --  A successful later child does not convert an earlier unaccounted
   --  attempt into success. Its original receipt remains immutable.
   Open;
   Assert (Tk.State_Of (Store, "TASK-001") = "blocked"
           and then Tk.State_Of (Store, "TASK-002") = "blocked"
           and then Tk.State_Of (Store, "TASK-003") = "blocked",
           "a later accounted run retroactively completed unaccounted attempts");
   Assert (Invocation_Count = 8, "the external adapter matrix did not retain all eight attempts");
   declare
      Value : R.Item;
   begin
      S.Read (Store, F.Invocations_Area, "INV-000008", Value, Status);
      Must (Status, "read the successful synthetic child receipt");
      Assert (R.Get (Value, "prompt_tokens") = "12" and then R.Get (Value, "output_tokens") = "4",
              "successful child accounting did not retain its exact fixture counters");
   end;
   S.Close (Store);
   Says (Command (Root, "/task show TASK-001"), "blocked");
   Says (Command (Root, "/task show TASK-008"), "complete");
   Assert (Read (Root & "/src/owned.txt") = "developer source is retained" & LF,
           "presenting native accounting outcomes changed source");
exception
   when others =>
      S.Close (Store);
      raise;
end External_Accounting_Contracts;
