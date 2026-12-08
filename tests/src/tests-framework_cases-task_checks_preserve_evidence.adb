separate (Tests.Framework_Cases)
procedure Task_Checks_Preserve_Evidence (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Vf renames Model_Runner.Framework.Verification;
   Store : S.Store;
   Change : S.Transaction;
   Status : E.Error_Info;
   Recovery : S.Recovery_Report;
   Root, Id, Child, Requirement, Failed_Receipt, Passed_Receipt : Unbounded_String;
   Given : Tk.Field_Map;

   procedure Open is
   begin
      S.Open (Store, To_String (Root), Recovery, Status);
      Assert (E.Is_Ok (Status), "verification command fixture did not reopen: " & Code_Of (Status));
   end Open;

   procedure Commit is
   begin
      Assert (E.Is_Ok (Status), "verification command fixture failed: " & Code_Of (Status));
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "verification command fixture was not committed: " & Code_Of (Status));
   end Commit;

   function Issue (Line : String; Refused : Boolean := False) return String is
      Said : constant String := Command_Output (To_String (Root), [Line]);
   begin
      Assert (Ada.Strings.Fixed.Index (Said, "MR-INTERNAL-") = 0,
              "verification command raised an internal diagnostic: " & Line & LF & Said);
      Assert ((Ada.Strings.Fixed.Index (Said, "MR-") > 0) = Refused,
              "verification command had the wrong outcome: " & Line & LF & Said);
      return Said;
   end Issue;

   procedure Says (Line, Expected : String; Refused : Boolean := False) is
      Said : constant String := Issue (Line, Refused);
   begin
      Assert (Ada.Strings.Fixed.Index (Said, Expected) > 0,
              "verification command omitted its explanation: " & Line & LF & Said);
   end Says;

   procedure State_Is (Task_Name, Expected : String) is
   begin
      Open;
      Assert (Tk.State_Of (Store, Task_Name) = Expected,
              "verification command changed " & Task_Name & " to an unexpected state");
      S.Close (Store);
   end State_Is;

   function Receipt (Name : String) return String is
   begin
      return Read_Whole (To_String (Root) & "/.model_runner/verification/" & Name & ".rec");
   end Receipt;
begin
   Task_Project
     (Store, "task-verification-command-evidence",
      "set execution.allowed = test" & LF
      & "set execution.allowed = echo" & LF
      & "profile checks = present: test -f tests/ready; diagnostic: echo src/parser.adb:3:7: warning: fixture" & LF
      & "scalar task.profile.analysis = checks" & LF
      & "scalar verification.default = checks" & LF
      & "scalar verification.requirements = checks" & LF
      & "set task.gates = verification, children, no_blocking_issue, implementation_present, integration" & LF);
   Root := To_Unbounded_String (Fresh_Root (Store));
   Dirs.Create_Path (To_String (Root) & "/src");
   Dirs.Create_Path (To_String (Root) & "/tests");
   Put_File (To_String (Root) & "/src/parser.adb", "procedure Parser is begin null; end Parser;" & LF);
   Nt.Propose (Store, Change, Nt.Requirement, "CHECK", "Checked source", "The source SHALL pass its checks.",
               "An independent check passes.", "user", "", "", Requirement, Status);
   Commit;
   Nt.Move (Store, Change, Nt.Requirement, To_String (Requirement), "accepted", Tr.Ordinary_Only, Status);
   Commit;
   Given := Fields ("Inspect evidence", "analysis");
   Given.Include ("requirements", To_String (Requirement));
   Tk.Create (Store, Change, Given, "user", "", Id, Status);
   Commit;
   Tk.Create (Store, Change, Fields ("Open part", "analysis", "parent", To_String (Id)),
              "user", "", Child, Status);
   Commit;
   S.Close (Store);

   --  Bulk verification with no completed tasks is an explained no-op.
   Says ("/task verify all", "complete");
   Says ("/task verify " & To_String (Id), "candidate", Refused => True);
   State_Is (To_String (Id), "candidate");
   Says ("/task complete " & To_String (Id), To_String (Child), Refused => True);
   State_Is (To_String (Id), "candidate");

   --  Cancelled parts allow a parent to proceed, but a failed independent
   --  profile must retain its receipt and leave the parent uncompleted.
   Says ("/task accept " & To_String (Child), "accepted");
   Says ("/task cancel " & To_String (Child), To_String (Child));
   State_Is (To_String (Child), "cancelled");
   Says ("/task complete " & To_String (Id), "failed", Refused => True);
   State_Is (To_String (Id), "accepted");
   Open;
   Failed_Receipt := To_Unbounded_String (Vf.Latest (Store, To_String (Id), "checks"));
   Assert (Length (Failed_Receipt) > 0, "failed completion did not retain verification evidence");
   Assert (not Vf.Why_Failed (Store, To_String (Failed_Receipt)).Is_Empty,
           "the failed receipt has no failure explanation");
   Assert (Vf.Length (Vf.Diagnostics_Of (Store, To_String (Failed_Receipt))) > 0,
           "diagnostic output was lost on a failed profile");
   S.Close (Store);

   declare
      Failed_Bytes : constant String := Receipt (To_String (Failed_Receipt));
   begin
      --  Repair the actual prerequisite rather than changing the profile.
      Put_File (To_String (Root) & "/tests/ready", "ready" & LF);
      Says ("/task complete " & To_String (Id), "complete");
      State_Is (To_String (Id), "complete");
      Assert (Receipt (To_String (Failed_Receipt)) = Failed_Bytes,
              "a later successful completion rewrote the failed evidence");
      Open;
      Passed_Receipt := To_Unbounded_String (Vf.Latest (Store, To_String (Id), "checks"));
      Assert (Passed_Receipt /= Failed_Receipt
              and then Vf.Why_Failed (Store, To_String (Passed_Receipt)).Is_Empty,
              "successful completion did not allocate a distinct passing receipt");
      Assert (Vf.Length (Vf.Diagnostics_Of (Store, To_String (Passed_Receipt))) = 1,
              "passing verification failed to retain the warning diagnostic");
      declare
         Diagnostic : constant Vf.Diagnostic := Vf.Element (Vf.Diagnostics_Of (Store, To_String (Passed_Receipt)), 1);
      begin
         Assert (To_String (Diagnostic.File) = "src/parser.adb"
                 and then Diagnostic.Line = 3 and then To_String (Diagnostic.Severity) = "warning",
                 "parsed verification diagnostic lost its source location or severity");
      end;
      S.Close (Store);
      Says ("/task show " & To_String (Id), "profile checks");
      Says ("/task audit " & To_String (Id), To_String (Passed_Receipt));

      --  Completing completed work is refused and allocates no check.
      declare
         Passed_Bytes : constant String := Receipt (To_String (Passed_Receipt));
      begin
         Says ("/task complete " & To_String (Id), "complete", Refused => True);
         Open;
         Assert (Vf.Latest (Store, To_String (Id), "checks") = To_String (Passed_Receipt),
                 "replayed completion allocated another verification receipt");
         S.Close (Store);
         Assert (Receipt (To_String (Passed_Receipt)) = Passed_Bytes,
                 "replayed completion revised passing evidence");
      end;

      --  Reverification runs anew. A regression changes the latest result
      --  without erasing either the earlier pass or the failed attempt.
      Dirs.Delete_File (To_String (Root) & "/tests/ready");
      Says ("/task verify " & To_String (Id), "failed", Refused => True);
      Open;
      declare
         Latest : constant String := Vf.Latest (Store, To_String (Id), "checks");
      begin
         Assert (Latest /= To_String (Passed_Receipt) and then not Vf.Why_Failed (Store, Latest).Is_Empty,
                 "reverification concealed a regression behind the earlier pass");
      end;
      S.Close (Store);
      Assert (Receipt (To_String (Failed_Receipt)) = Failed_Bytes,
              "reverification rewrote the original failed receipt");
      Put_File (To_String (Root) & "/tests/ready", "ready again" & LF);
      Says ("/task verify all", "passed");
      Open;
      Assert (Vf.Why_Failed (Store, Vf.Latest (Store, To_String (Id), "checks")).Is_Empty,
              "bulk verification failed to retain the repaired result");
      S.Close (Store);
   end;

   --  A blocked task completed by hand retains the explicit handover and
   --  uses the same profile; the failure cannot be waived by that state.
   Says ("/task new Review blocked handover kind=analysis", "TASK-");
   Says ("/task accept TASK-003", "accepted");
   Says ("/task move TASK-003 blocked Waiting for operator", "blocked");
   Dirs.Delete_File (To_String (Root) & "/tests/ready");
   Says ("/task complete TASK-003", "failed", Refused => True);
   State_Is ("TASK-003", "blocked");
   Put_File (To_String (Root) & "/tests/ready", "operator repaired it" & LF);
   Says ("/task complete TASK-003", "complete");
   State_Is ("TASK-003", "complete");
   Says ("/task show TASK-003", "complete");
   Says ("/task verify TASK-003", "passed");
   State_Is ("TASK-003", "complete");
   Says ("/task verify TASK-NONE", "TASK-NONE", Refused => True);
   Says ("/task integrate all", "work");
   State_Is ("TASK-003", "complete");
   Open;
   Assert (Vf.Latest (Store, "TASK-003", "checks")'Length /= 0,
           "reverification lost the completed task's latest check identity");
   S.Close (Store);

   --  Nothing in receipt presentation changes authored source bytes.
   Assert (Read_Whole (To_String (Root) & "/src/parser.adb")
             = "procedure Parser is begin null; end Parser;" & LF,
           "verification commands changed the source they were meant to check");
   Open;
   Assert (Tk.State_Of (Store, To_String (Child)) = "cancelled",
           "parent verification reopened its cancelled child");
   S.Close (Store);
exception
   when others =>
      S.Close (Store);
      raise;
end Task_Checks_Preserve_Evidence;
