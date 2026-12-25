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
   declare
      package Rp renames Model_Runner.Framework.Repository;
      Home : constant String := S.Root (Store) & "/workspaces/WS-000001";
      Base : constant String := Home & "/base";
      Tree : constant String := Home & "/tree";
      Fixture : constant String := "/fixture.bin";
      function Historical (Registered : Boolean) return String is
        (Rp.Legacy_Revision (Store, "WS-000001", Registered));
   begin
      Dirs.Create_Path (Base & "/src");
      Dirs.Create_Path (Tree & "/src");
      Dirs.Copy_File (Fresh_Root (Store) & "/src/one.adb", Base & "/src/one.adb");
      Put_File (Tree & "/src/one.adb", "procedure One is begin null; end One;");
      Put_File (Fresh_Root (Store) & Fixture, ASCII.NUL & "a");
      Dirs.Copy_File (Fresh_Root (Store) & Fixture, Base & Fixture);
      Dirs.Copy_File (Fresh_Root (Store) & Fixture, Tree & Fixture);
      Assert (Historical (True)'Length = 16 and then Historical (False)'Length = 16,
              "unchanged fixtures could not reproduce historical revisions");
      declare
         Graph : constant Rp.Graph := Rp.Now (Store);
      begin
         Assert (Rp.Prior_Revision (Graph, Rp.Graph_Fingerprint (Graph)) = Historical (True)
                 and then Rp.Prior_Revision (Graph, "wrong") = "",
                 "retry projection did not bind both identities to the same registered graph");
      end;
      Put_File (Tree & Fixture, ASCII.NUL & "b");
      Assert (Historical (True) = "" and then Historical (False) = "",
              "legacy comparison accepted changed workspace bytes");
      Put_File (Tree & Fixture, ASCII.NUL & "a");
      Put_File (Base & "/src/one.adb", "changed");
      Assert (Historical (False) = "", "legacy comparison accepted a changed workspace base");
   end;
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
      declare
         Workspace : constant String := Fresh ("verification-binary-copy");
         Revision  : constant String := Rp.Graph_Fingerprint (Scanned);
      begin
         for Name of String'("az") loop
            Dirs.Copy_File (Project & "/" & Name & ".bin", Workspace & "/" & Name & ".bin",
                            Form => "preserve=all_attributes");
         end loop;
         Kept := Rp.Scan (Workspace);
         Assert (Rp.Graph_Fingerprint (Kept) = Revision,
                 "copying binary fixtures changed the workspace revision");
         Put_File (Workspace & "/a.bin", "a" & ASCII.NUL & "byteS");
         Refreshed := Rp.Refresh (Workspace, Kept, Read_Again);
         Assert (Rp.Graph_Fingerprint (Refreshed) /= Revision,
                 "same-size binary edit escaped incremental refresh");
         Dirs.Delete_File (Workspace & "/a.bin");
         Kept := Rp.Refresh (Workspace, Refreshed, Read_Again);
         Assert (Rp.Graph_Fingerprint (Kept) /= Rp.Graph_Fingerprint (Refreshed)
                 and then Rp.Graph_Fingerprint (Kept) = Rp.Graph_Fingerprint (Rp.Scan (Workspace)),
                 "removed binary fixture survived incremental refresh");
      end;
   end;
exception
   when others =>
      Model_Runner.Race_Points.Disarm (Model_Runner.Race_Points.Verification_Snapshot_Captured);
      S.Close (Store);
      raise;
end Verification_Snapshot_Is_Consistent;
