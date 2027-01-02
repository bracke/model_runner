separate (Tests.Framework_Cases.Qualified_Integration_Is_Enforced.Check_Recovery.Check_Concurrent_Recovery)
procedure Check_New_CLI is
   Asked_Process : Model_Runner.Processes.Request;
   Claim_Path : constant String := Dirs.Containing_Directory (Database) & "/new-recovery-claim.json";
   Hello_Path : constant String := To_String (Project) & "/src/hello.adb";
   Script_Path : constant String := To_String (Project) & "/src/run.dat";
   Hello : constant String := Read_Whole (Hello_Path);
   Script : constant String := Read_Whole (Script_Path);
   Payload : Unbounded_String;
   Found, Known : Boolean;
   Known_Before : Boolean;
   Applied_Mode : constant Natural := Hostkit.Metadata.File_Permission_Bits (Script_Path, Known_Before);
   Mode : Natural;

   procedure Add (Text : String) is
   begin
      Asked_Process.Arguments.Append (To_Unbounded_String (Text));
   end Add;
begin
   Race.Recovery_Operation := To_Unbounded_String ("simulated-recovery-new-cli");
   Race.Fence := Asked.Fence + 8;
   Put_File (Claim_Path, RC.JSON (Race));
   Asked_Process.Program := To_Unbounded_String (Native_Program);
   --  This invocation owns the full restore and journal settlement. The
   --  replay-only CLI checks retain their shorter limit.
   Asked_Process.Limit := 60.0;
   Add ("work");
   Add ("recover-qualified");
   Add ("--project");
   Add (To_String (Project));
   Add ("--operation-id");
   Add (To_String (Race.Execution_Operation));
   Add ("--recovery-request");
   Add (Claim_Path);
   Add ("--format");
   Add ("json");
   S.Close (Store);
   declare
      Ran : constant Model_Runner.Processes.Result := Model_Runner.Processes.Run (Asked_Process);
   begin
      Assert (Ran.Started and then not Ran.Stopped and then not Ran.Truncated and then Ran.Exit_Status = 0,
              "fresh recovery CLI failed the owning native sequence, stopped=" & Ran.Stopped'Image
              & ", status=" & Ran.Exit_Status'Image & " " & To_String (Ran.Output));
      S.Open (Store, To_String (Project), Recovery, Status);
      Assert (E.Is_Ok (Status), "fresh recovery CLI did not release its exclusive native store");
      QR.Read_Outcome (Store, Race, Payload, Found, Status);
      Assert (E.Is_Ok (Status) and then Found
              --  A line ends with a carriage return too on Windows.
              and then To_String (Ran.Output) in
                To_String (Payload) & LF | To_String (Payload) & ASCII.CR & LF
              and then Ada.Strings.Fixed.Index (To_String (Payload), """restoration_state"":""restored""") /= 0,
              "fresh recovery CLI did not retain the exact native committed restoration result");
   end;
   Mode := Hostkit.Metadata.File_Permission_Bits (Script_Path, Known);
   Assert (Read_Whole (Target) = Old_Changed
           and then Read_Whole (To_String (Project) & "/src/removed.ads") = Old_Removed
           and then Hostkit.Fs.Entry_Is_Absent (Hello_Path) and then Read_Whole (Script_Path) = Old_Data
           and then Known and then (Mode = 8#750# or else not Hostkit.Metadata.Mode_Bits_Are_Native)
           and then Tk.Counts_As (Store, Tk.State_Of (Store, To_String (Id))) = "failed"
           and then Hostkit.Fs.Entry_Is_Absent
             (S.Root (Store) & "/runtime/integrating-recovery-" & To_String (Race.Recovery_Operation)),
           "fresh recovery CLI omitted source, modes, failed lifecycle or physical journal settlement");
   Put_File (Target, "developer edit after fresh CLI recovery");
   Check_CLI (Race, To_String (Payload), Failed => False);
   --  Return only this isolated fixture's own simulated candidate for the separate direct-commit case.
   Put_File (Target, Applied);
   Put_File (Hello_Path, Hello);
   Put_File (Script_Path, Script);
   Dirs.Delete_File (To_String (Project) & "/src/removed.ads");
   Assert (Known_Before and then Hostkit.Metadata.Set_Permissions (Script_Path, Applied_Mode),
           "fixture cannot restore its candidate mode");
   Cn.Validate_Integrated (Store, Candidate, Status);
   Assert (E.Is_Ok (Status), "fresh CLI fixture did not return its own exact candidate source");
end Check_New_CLI;
