separate (Tests.Framework_Cases)
procedure Verification_Snapshot_Is_Consistent
  (T : in out AUnit.Test_Cases.Test_Case'Class)
is
   pragma Unreferenced (T);
   Store : S.Store;
   Change : S.Transaction;
   Status : E.Error_Info;
   Evidence : Unbounded_String;
   Passed : Boolean;
   Held : R.Item;
   Edited : Boolean := False;
   use type Vf.Applicability;

   procedure Edit_After_Capture is
   begin
      Put_File (Fresh_Root (Store) & "/src/one.adb", "procedure One is begin null; null; end One;");
      Edited := True;
   end Edit_After_Capture;
begin
   Task_Project
     (Store, "verification-snapshot",
      "set execution.allowed = true" & LF & "profile checks = check: true" & LF);
   Dirs.Create_Path (Fresh_Root (Store) & "/src");
   Put_File (Fresh_Root (Store) & "/src/one.adb", "procedure One is begin null; end One;");
   Model_Runner.Race_Points.Arm
     (Model_Runner.Race_Points.Verification_Snapshot_Captured, Edit_After_Capture'Unrestricted_Access);
   Vf.Run_Profile (Store, Change, "checks", "", Evidence, Passed, Status);
   S.Commit (Store, Change, Status);
   Assert (E.Is_Ok (Status) and then Passed and then Edited,
           "the check did not reach its deterministic source-capture race");
   S.Read (Store, F.Verification_Area, To_String (Evidence), Held, Status);
   Assert (E.Is_Ok (Status)
           and then R.Get (Held, "repository_revision") = F.Fingerprint (R.Get (Held, "files"))
           and then R.Get (Held, "workspace_revision") = R.Get (Held, "repository_revision"),
           "one verification record describes different source snapshots");
   Assert (Vf.Applicable (Store, To_String (Evidence)).Kind = Vf.Stale_Repository,
           "an edit after the captured snapshot was accepted as current evidence");
   S.Close (Store);
exception
   when others =>
      Model_Runner.Race_Points.Disarm (Model_Runner.Race_Points.Verification_Snapshot_Captured);
      S.Close (Store);
      raise;
end Verification_Snapshot_Is_Consistent;
