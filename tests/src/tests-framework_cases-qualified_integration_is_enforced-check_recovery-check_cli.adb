separate (Tests.Framework_Cases.Qualified_Integration_Is_Enforced.Check_Recovery)
procedure Check_CLI (Value : RC.Claim; Expected : String; Failed : Boolean) is
   Claim_Path : constant String := Authority & "/recovery-claim.json";
   Bad_Path : constant String := Authority & "/bad-recovery-claim.json";
   Target : constant String := To_String (Project) & "/src/changed.ads";
   Before : constant String := State_Snapshot;
   Source : constant String := Read_Whole (Target);

   function Run
     (Path : String; Operation : String := To_String (Value.Execution_Operation);
      Format : Boolean := True; Repeated : Boolean := False) return Model_Runner.Processes.Result
   is
      Asked : Model_Runner.Processes.Request;
      procedure Add (Text : String) is
      begin
         Asked.Arguments.Append (To_Unbounded_String (Text));
      end Add;
   begin
      Asked.Program := To_Unbounded_String (Native_Program);
      Asked.Limit := 10.0;
      Add ("work");
      Add ("recover-qualified");
      Add ("--project");
      Add (To_String (Project));
      if Operation /= "" then
         Add ("--operation-id");
         Add (Operation);
      end if;
      if Path /= "" then
         Add ("--recovery-request");
         Add (Path);
         if Repeated then
            Add ("--recovery-request");
            Add (Path);
         end if;
      end if;
      if Format then
         Add ("--format");
         Add ("json");
      end if;
      return Model_Runner.Processes.Run (Asked);
   end Run;

   procedure Refuse
     (Path : String; Operation : String := To_String (Value.Execution_Operation);
      Format : Boolean := True; Repeated : Boolean := False)
   is
      Ran : constant Model_Runner.Processes.Result := Run (Path, Operation, Format, Repeated);
   begin
      Assert (Ran.Started and then not Ran.Stopped and then not Ran.Truncated and then Ran.Exit_Status /= 0,
              "invalid recovery CLI request was accepted or not bounded: " & To_String (Ran.Output));
      Assert (State_Snapshot = Before and then Read_Whole (Target) = Source,
              "rejected recovery CLI request changed native history or later developer source");
   end Refuse;
begin
   declare
      Typed : constant String := Model_Runner.CLI.Headless_Work.Recover_Qualified
        (To_String (Project), Value, Status);
   begin
      Assert (E.Is_Error (Status) = Failed and then Typed = Expected
              and then State_Snapshot = Before and then Read_Whole (Target) = Source,
              "typed qualified recovery API changed an exact terminal outcome, native history or later developer data");
   end;
   Put_File (Claim_Path, RC.JSON (Value));
   declare
      Ran : constant Model_Runner.Processes.Result := Run (Claim_Path);
      --  A line ends with a carriage return too on Windows.
   begin
      Assert (Ran.Started and then not Ran.Stopped and then not Ran.Truncated
              and then (Ran.Exit_Status /= 0) = Failed
              and then To_String (Ran.Output) in Expected & LF | Expected & ASCII.CR & LF,
              "recovery CLI failed exact immutable replay beside a writer: " & To_String (Ran.Output));
      Assert (State_Snapshot = Before and then Read_Whole (Target) = Source,
              "recovery CLI replay rewrote history or later developer source");
   end;
   Refuse (Claim_Path, "different-execution");
   Refuse (Claim_Path, "");
   Refuse (Claim_Path, Format => False);
   Refuse (Claim_Path, Repeated => True);
   Refuse ("");
   Refuse (Bad_Path);
   Refuse (Authority);
   Put_File (Bad_Path, "{}");
   Refuse (Bad_Path);
   Put_File (Bad_Path, String'[1 .. 65_537 => ' ']);
   Refuse (Bad_Path);
end Check_CLI;
