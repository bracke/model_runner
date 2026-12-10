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
   declare
      package Rp renames Model_Runner.Framework.Repository;
      Project : constant String := Fresh ("verification-binary-order");
      Kept, Refreshed, Scanned, Empty : Rp.Graph;
      Read_Again : Natural;
   begin
      Dirs.Create_Path (Project);
      Put_File (Project & "/z.bin", "z" & ASCII.NUL & "bytes");
      --  Age the kernel change stamp past the repository's two-second
      --  freshness window; changing mtime alone does not age ctime.
      delay 2.1;
      Kept := Rp.Scan (Project);
      Put_File (Project & "/a.bin", "a" & ASCII.NUL & "bytes");
      Refreshed := Rp.Refresh (Project, Kept, Read_Again);
      --  Scan may itself reuse the process cache. An empty graph forces
      --  this independent refresh to discover both fixtures together.
      Scanned := Rp.Refresh (Project, Empty, Read_Again);
      Assert (Natural (Rp.Binary_Files (Refreshed).Length) = 2
              and then Rp.Binary_Files (Refreshed) = Rp.Binary_Files (Scanned)
              and then Rp.Graph_Fingerprint (Refreshed) = Rp.Graph_Fingerprint (Scanned),
              "unchanged binary fixtures have different identities after incremental refresh");
   end;
exception
   when others =>
      Model_Runner.Race_Points.Disarm (Model_Runner.Race_Points.Verification_Snapshot_Captured);
      S.Close (Store);
      raise;
end Verification_Snapshot_Is_Consistent;
