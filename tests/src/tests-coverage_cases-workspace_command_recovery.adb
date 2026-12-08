with Model_Runner.Framework.Workspaces;

separate (Tests.Coverage_Cases)
procedure Workspace_Command_Recovery (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Ws renames F.Workspaces;
   use type F.Name_Lists.Vector;
   Root : constant String := Fresh ("workspace-command-recovery");
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;
   A, B : Ws.Workspace;
   First_Space, Second_Space : Unbounded_String;
   Baseline : constant String := "first line" & LF & "baseline" & LF & "last line" & LF;
   Candidate_A : constant String := "first line" & LF & "candidate A" & LF & "last line" & LF;
   Candidate_B : constant String := "first line" & LF & "candidate B" & LF & "last line" & LF;
   Developer : constant String := "first line" & LF & "developer edit" & LF & "last line" & LF;
   Resolved : constant String := "first line" & LF & "reviewed resolution" & LF & "last line" & LF;

   procedure Open is
   begin
      S.Open (Store, Root, Recovery, Status);
      Must (Status, "open workspace command fixture");
   end Open;

   procedure State_Is (Id, Expected : String) is
   begin
      Open;
      Assert (Tk.State_Of (Store, Id) = Expected, "unexpected task state for " & Id);
      S.Close (Store);
   end State_Is;

   procedure Source_Is (Expected : String) is
   begin
      Assert (Read (Root & "/src/shared.txt") = Expected,
              "workspace command did not preserve the expected registered bytes");
      Assert (Read (Root & "/authored.txt") = "unrelated owner content" & LF,
              "workspace command altered unrelated source");
   end Source_Is;

   procedure Work (Id, Value : String) is
      Text : constant String := Command
        (Root, "/work " & Id,
         "status: done" & LF & "summary: changed the owned fixture" & LF & "changed_files: src/shared.txt",
         File_Name => "src/shared.txt", Contents => Value);
   begin
      Says (Text, Id);
      Assert (Ada.Strings.Fixed.Index (Text, "MR-") = 0, "workspace work failed: " & Text);
      State_Is (Id, "verification");
      Source_Is (Baseline);
   end Work;

   function Inventory return F.Name_Lists.Vector is
   begin
      Open;
      declare
         Value : constant F.Name_Lists.Vector := Ws.Kept_Copies (Store);
      begin
         S.Close (Store);
         return Value;
      end;
   end Inventory;
begin
   Initialize
     (Store, Root,
      "set components = parser" & LF & "map component.parser = roots=src/" & LF
      & "scalar work.isolation = workspace" & LF
      & "set execution.allowed = test" & LF
      & "profile checks = present: test -f tests/ready" & LF
      & "scalar verification.default = checks" & LF
      & "scalar task.profile.implementation = checks" & LF
      & "map permission.project.write_source = roots=src/" & LF);
   Dirs.Create_Path (Root & "/src");
   Dirs.Create_Path (Root & "/tests");
   Put (Root & "/tests/ready", "independent check fixture" & LF);
   Put (Root & "/src/shared.txt", Baseline);
   Put (Root & "/authored.txt", "unrelated owner content" & LF);
   S.Close (Store);
   Issue (Root, "/task new First candidate kind=implementation component=parser");
   Issue (Root, "/task new Second candidate kind=implementation component=parser");
   Issue (Root, "/task accept TASK-001");
   Issue (Root, "/task accept TASK-002");
   Work ("TASK-001", Candidate_A);
   Work ("TASK-002", Candidate_B);
   Open;
   First_Space := To_Unbounded_String (Ws.Active_For (Store, "TASK-001"));
   Second_Space := To_Unbounded_String (Ws.Active_For (Store, "TASK-002"));
   Assert (Length (First_Space) > 0 and then Length (Second_Space) > 0
           and then First_Space /= Second_Space, "two candidates shared one mutable workspace");
   Ws.Read (Store, To_String (First_Space), A, Status);
   Must (Status, "read first candidate workspace");
   Ws.Read (Store, To_String (Second_Space), B, Status);
   Must (Status, "read second candidate workspace");
   S.Close (Store);
   Assert (Read (To_String (A.Path) & "/src/shared.txt") = Candidate_A
           and then Read (To_String (B.Path) & "/src/shared.txt") = Candidate_B,
           "candidate workspaces lost their distinct source bytes");

   --  Diff remains anchored to the workspace baseline and names other
   --  pending work touching the same file. It must not integrate either.
   Issue (Root, "/task diff TASK-001", Expected => "candidate A");
   Issue (Root, "/task diff TASK-002", Expected => "TASK-001");
   State_Is ("TASK-001", "verification");
   State_Is ("TASK-002", "verification");
   Source_Is (Baseline);
   --  Added and removed files use separate diff paths. Restoring the exact
   --  candidate bytes keeps this inspection from changing its qualification.
   declare
      New_File : constant String := To_String (A.Path) & "/src/new-file.txt";
      Shared : constant String := To_String (A.Path) & "/src/shared.txt";
   begin
      Put (New_File, "new candidate file" & LF);
      Issue (Root, "/task diff TASK-001", Expected => "new-file.txt");
      Source_Is (Baseline);
      Assert (not Dirs.Exists (Root & "/src/new-file.txt"),
              "showing an added candidate file published it to registered source");
      Dirs.Delete_File (New_File);
      Dirs.Delete_File (Shared);
      Issue (Root, "/task diff TASK-001", Expected => "removed");
      Source_Is (Baseline);
      Put (Shared, Candidate_A);
      Issue (Root, "/task diff TASK-001", Expected => "candidate A");
      Assert (Read (To_String (B.Path) & "/src/shared.txt") = Candidate_B,
              "inspecting a candidate changed its peer's workspace");
      Assert (Inventory.Is_Empty, "read-only diff allocated a recovery copy");
   end;
   Put (Root & "/src/shared.txt", Developer);
   Issue (Root, "/task diff TASK-001", Expected => "shared.txt");
   Source_Is (Developer);
   Issue (Root, "/task integrate TASK-001", Refused => True, Expected => "conflict");
   Source_Is (Developer);
   State_Is ("TASK-001", "verification");
   Open;
   Assert (not Ws.Conflict_Files (Store, To_String (First_Space), Unsettled_Only => True).Is_Empty,
           "conflicting integration did not retain an independently inspectable conflict");
   S.Close (Store);
   Issue (Root, "/task diff TASK-001", Expected => "conflict");
   Source_Is (Developer);

   --  The merge directory is an explicit operator editing surface. A file
   --  still containing conflict markers may not be taken as settled.
   declare
      Merge_Root : constant String := Dirs.Containing_Directory (To_String (A.Path)) & "/merge";
      Merge_File : constant String := Merge_Root & "/src/shared.txt";
   begin
      Dirs.Create_Path (Merge_Root & "/src");
      Put (Merge_File, "<<<<<<< project" & LF & Developer & "=======" & LF & Candidate_A & ">>>>>>> work" & LF);
      Issue (Root, "/task integrate TASK-001 resolved", Refused => True);
      Source_Is (Developer);
      State_Is ("TASK-001", "verification");
      Put (Merge_File, Resolved);
      Issue (Root, "/task integrate TASK-001 resolved", Expected => "shared.txt");
      Source_Is (Resolved);
      State_Is ("TASK-001", "complete");
   end;
   Issue (Root, "/task audit TASK-001", Expected => "integration");
   Issue (Root, "/task diff TASK-001", Expected => "TASK-001");
   Source_Is (Resolved);

   --  The second candidate still carries its own baseline. Discarding it
   --  must retain its work for recovery and preserve the integrated first.
   Issue (Root, "/task diff TASK-002", Expected => "candidate B");
   State_Is ("TASK-002", "verification");
   Issue (Root, "/task integrate TASK-002 discard", Expected => "TASK-002");
   State_Is ("TASK-002", "accepted");
   Source_Is (Resolved);
   Open;
   Assert (Ws.Active_For (Store, "TASK-002") = "", "discard left a mutable candidate workspace active");
   declare
      Copy : constant String := Ws.Kept_Copy (Store, To_String (Second_Space));
   begin
      Assert (Dirs.Exists (Copy & "/src/shared.txt")
              and then Read (Copy & "/src/shared.txt") = Candidate_B,
              "discard erased the second candidate instead of preserving its recovery copy");
   end;
   S.Close (Store);
   Issue (Root, "/task kept", Expected => "TASK-002");
   declare
      Before : constant F.Name_Lists.Vector := Inventory;
   begin
      Issue (Root, "/task integrate TASK-002 discard", Expected => "TASK-002");
      Assert (Inventory = Before, "replayed discard allocated another recovery copy");
   end;
   Source_Is (Resolved);
   Issue (Root, "/task integrate TASK-001 nonsense", Refused => True);
   Issue (Root, "/task integrate TASK-404 resolved", Refused => True);
   Source_Is (Resolved);

   --  All operations came through supported native execution, verification
   --  and integration transitions; source changes require the exact task.
   Open;
   Assert (Tk.State_Of (Store, "TASK-001") = "complete"
           and then Tk.State_Of (Store, "TASK-002") = "accepted",
           "workspace recovery changed another task's lifecycle");
   Assert (not S.Names (Store, F.Invocations_Area).Is_Empty,
           "the candidates have no recorded execution provenance");
   S.Close (Store);
exception
   when others =>
      S.Close (Store);
      raise;
end Workspace_Command_Recovery;
