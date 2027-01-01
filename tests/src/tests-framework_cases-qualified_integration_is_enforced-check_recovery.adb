separate (Tests.Framework_Cases.Qualified_Integration_Is_Enforced)
procedure Check_Recovery (Integration_Outcome : String) is
   package QR renames Model_Runner.Framework.Qualified_Recovery;
   package RC renames Model_Runner.Framework.Recovery_Claims;
   package Tk renames Model_Runner.Framework.Tasks;
   package Ws renames Model_Runner.Framework.Workspaces;
   Recovery : S.Recovery_Report;
   Original, Checked : Ip.Descriptor;
   Asked, Wrong : RC.Claim;
   Granted, Again, Refused : QR.Permit;
   Binding : R.Item;
   Applied_Mode : Natural;
   Mode_Known : Boolean;
   use type Interfaces.Unsigned_64;

   procedure Reject_Kept_Copy is
      Before : constant String := State_Snapshot;
      Source : constant String := Read_Whole (To_String (Project) & "/src/changed.ads");
   begin
      Dirs.Create_Path (S.Root (Store) & "/runtime/given-up-qualified-recovery/src");
      Put_File (S.Root (Store) & "/runtime/given-up-qualified-recovery/src/changed.ads", Old_Changed);
      Ws.Restore_Kept (Store, "given-up-qualified-recovery", Status);
      Assert (Status.Code = E.Framework_Integration_Refused and then State_Snapshot = Before
              and then Read_Whole (To_String (Project) & "/src/changed.ads") = Source
              and then not Dirs.Exists (S.Root (Store) & "/runtime/integrating-restore-given-up-qualified-recovery"),
              "kept-copy restoration bypassed separate recovery authority or changed native source/state");
   end Reject_Kept_Copy;

   procedure Reject_Authority (Mode : String) is
   begin
      Put_File (Database, Mode & LF);
      QR.Authorize (Store, Asked, Refused, Status);
      Assert (E.Is_Error (Status) and then QR.Authorized_Request (Refused) = "",
              "native recovery accepted the simulated authority's " & Mode & " response");
      if Mode = "refuse" then
         declare
            Historical : Unbounded_String := To_Unbounded_String ("previous incomplete authorization");
            Before : constant String := State_Snapshot;
         begin
            QR.Read_Authorization (Store, To_String (Asked.Recovery_Operation), Historical, Status);
            Assert (E.Is_Error (Status) and then Length (Historical) = 0 and then State_Snapshot = Before,
                    "an intent without a successful independent decision was exposed as recovery authority");
         end;
      end if;
      QR.Check (Store, Refused, Checked, Status);
      Assert (E.Is_Error (Status) and then Ip.Encoded (Checked) = "", "refused recovery leaked native authority");
   end Reject_Authority;

   procedure Check_Partial_Restoration is
      Path : constant String := To_String (Project) & "/src/changed.ads";
      Applied : constant String := Read_Whole (Path);
      Progress : F.Name_Lists.Vector := ["src/changed.ads"];
   begin
      Put_File (Path, Old_Changed);
      QR.Check (Store, Granted, Checked, Status);
      Assert (E.Is_Error (Status), "initial recovery check accepted an unaccounted partial restoration");
      QR.Check_Progress (Store, Granted, Progress, Checked, Status);
      Assert (E.Is_Ok (Status) and then Ip.Identity (Checked) = Ip.Identity (Original),
              "journal progress did not accept exactly the already restored original file: "
              & E.Text_Of (Status, "detail"));
      Progress.Append ("src/changed.ads");
      QR.Check_Progress (Store, Granted, Progress, Checked, Status);
      Assert (E.Is_Error (Status) and then Ip.Encoded (Checked) = "", "duplicate restoration progress was accepted");
      Progress := ["src/changed.ads", "src/not-in-journal.ads"];
      QR.Check_Progress (Store, Granted, Progress, Checked, Status);
      Assert (E.Is_Error (Status), "restoration progress accepted a path outside the original integration journal");
      Progress := ["src/changed.ads"];
      Put_File (To_String (Project) & "/src/shared.ads", "developer edit during partial restoration");
      QR.Check_Progress (Store, Granted, Progress, Checked, Status);
      Assert (E.Is_Error (Status) and then
                Read_Whole (To_String (Project) & "/src/shared.ads") = "developer edit during partial restoration",
              "partial restoration ignored or overwrote an unrelated concurrent developer change");
      Put_File (To_String (Project) & "/src/shared.ads", "package Shared is end Shared;" & LF);
      Put_File (Path, Applied);
      QR.Check (Store, Granted, Checked, Status);
      Assert (E.Is_Ok (Status), "fixture did not restore its own exact integrated bytes after overlay checks");
   end Check_Partial_Restoration;

   procedure Check_Reopened_Task is
   begin
      Tk.Move (Store, Change, To_String (Id), "accepted", "fixture reopens its own blocked task", Status => Status);
      if E.Is_Ok (Status) then
         S.Commit (Store, Change, Status);
      end if;
      Assert (E.Is_Ok (Status), "fixture cannot reopen its own blocked task");
      QR.Check (Store, Granted, Checked, Status);
      Assert (E.Is_Error (Status) and then Ip.Encoded (Checked) = "",
              "recovery permit ignored a task reopened after its original integration");
      Tk.Move (Store, Change, To_String (Id), "blocked", "fixture restores its own blocked state", Status => Status);
      if E.Is_Ok (Status) then
         S.Commit (Store, Change, Status);
      end if;
      Assert (E.Is_Ok (Status), "fixture cannot restore its own blocked task state");
      QR.Check (Store, Granted, Checked, Status);
      Assert (E.Is_Ok (Status), "exact recovery authority did not revalidate after restoring the fixture's task state");
   end Check_Reopened_Task;

   procedure Check_Read_Only_History is
      Reader : S.Store;
      Historical : Unbounded_String;
      Rejected : Unbounded_String;
      Retained_Candidate : Cn.Descriptor;
      Retained_Originals : Ip.Descriptor;
   begin
      S.Open_To_Read (Reader, To_String (Project), Status);
      Assert (E.Is_Ok (Status), "cannot inspect recovery history while its independent grant is revoked");
      QR.Recover (Reader, Asked, Rejected, Status);
      Assert (E.Is_Error (Status) and then Length (Rejected) = 0,
              "read-only history handle began a new recovery or returned a fabricated terminal outcome");
      QR.Read_Authorization (Reader, To_String (Asked.Recovery_Operation), Historical, Status);
      Assert (E.Is_Ok (Status) and then To_String (Historical) = QR.Authorized_Request (Granted),
              "historical recovery read needed fresh authority or changed the retained native request");
      QR.Read_Recovery_Evidence
        (Reader, To_String (Asked.Recovery_Operation), Historical, Retained_Candidate, Retained_Originals, Status);
      Assert (E.Is_Ok (Status) and then To_String (Historical) = QR.Authorized_Request (Granted)
              and then Cn.Identity (Retained_Candidate) = Cn.Identity (Candidate)
              and then Ip.Identity (Retained_Originals) = Ip.Identity (Original),
              "read-only recovery evidence did not resolve actual native retention while authority was revoked");
      declare
         Path : constant String := Ip.Source_Root (Store, Original) & "/src/changed.ads";
      begin
         Put_File (Path, "tampered retained native original");
         QR.Read_Recovery_Evidence
           (Reader, To_String (Asked.Recovery_Operation), Historical, Retained_Candidate, Retained_Originals, Status);
         Assert (E.Is_Error (Status) and then Length (Historical) = 0
                 and then Cn.Identity (Retained_Candidate) = "" and then Ip.Encoded (Retained_Originals) = "",
                 "changed native original bytes leaked a partially trusted recovery evidence bundle");
         Put_File (Path, Old_Changed);
      end;
      declare
         Root : constant String := Ip.Source_Root (Store, Original);
         Rejected_Link : Boolean;
      begin
         Dirs.Rename (Root, Root & ".held");
         Assert (Hostkit.Fs.Create_Link (Root & ".held", Root), "cannot vary the fixture's retained original path");
         QR.Read_Recovery_Evidence
           (Reader, To_String (Asked.Recovery_Operation), Historical, Retained_Candidate, Retained_Originals, Status);
         Rejected_Link := E.Is_Error (Status) and then Length (Historical) = 0
           and then Cn.Identity (Retained_Candidate) = "" and then Ip.Encoded (Retained_Originals) = "";
         Assert (Hostkit.Fs.Delete_Link (Root), "cannot remove the fixture's link");
         Dirs.Rename (Root & ".held", Root);
         Assert (Rejected_Link, "a substituted original-files directory exposed trusted recovery evidence");
      end;
      QR.Read_Recovery_Evidence
        (Reader, "missing-recovery-operation", Historical, Retained_Candidate, Retained_Originals, Status);
      Assert (E.Is_Error (Status) and then Length (Historical) = 0
              and then Cn.Identity (Retained_Candidate) = "" and then Ip.Encoded (Retained_Originals) = "",
              "missing recovery leaked a partially trusted retention bundle");
      QR.Read_Authorization (Reader, "missing-recovery-operation", Historical, Status);
      Assert (E.Is_Error (Status) and then Length (Historical) = 0, "missing recovery leaked historical evidence");
      QR.Read_Authorization (Reader, "../escape", Historical, Status);
      Assert (E.Is_Error (Status) and then Length (Historical) = 0, "unsafe recovery operation was resolved");
      Ws.Restore_Kept (Reader, "given-up-qualified-recovery", Status);
      Assert (Status.Code = E.Framework_Integration_Refused, "qualified read-only handle restored a native kept copy");
      S.Close (Reader);
   end Check_Read_Only_History;

   procedure Check_Preparation is
      Reader : S.Store;
      Copy : QR.Permit := Granted;
      Snapshot : Unbounded_String;
   begin
      S.Open_To_Read (Reader, To_String (Project), Status);
      Assert (E.Is_Ok (Status), "cannot inspect the fixture before native recovery preparation");
      QR.Prepare (Reader, Copy, Status);
      Assert (E.Is_Error (Status) and then not QR.Is_Prepared (Copy),
              "read-only handle prepared source restoration or leaked prepared authority");
      S.Close (Reader);
      Assert (not QR.Is_Prepared (Granted), "authorization alone claimed native recovery was prepared");
      QR.Prepare (Store, Granted, Status);
      Assert (E.Is_Ok (Status) and then QR.Is_Prepared (Granted)
              and then Tk.Counts_As (Store, Tk.State_Of (Store, To_String (Id))) = "failed",
              "native preparation did not retain failure before source restoration: " & E.Text_Of (Status, "detail"));
      Cn.Validate_Integrated (Store, Candidate, Status);
      Assert (E.Is_Ok (Status), "native preparation changed integrated source before journaled restoration");
      Snapshot := To_Unbounded_String (State_Snapshot);
      QR.Prepare (Store, Granted, Status);
      Assert (E.Is_Ok (Status) and then QR.Is_Prepared (Granted) and then State_Snapshot = To_String (Snapshot),
              "exact native preparation retry changed its immutable history or task state");
      Put_File (Database, "refuse" & LF);
      QR.Prepare (Store, Granted, Status);
      Assert (E.Is_Error (Status) and then not QR.Is_Prepared (Granted)
              and then Tk.Counts_As (Store, Tk.State_Of (Store, To_String (Id))) = "failed",
              "lost authority prepared recovery or returned failed work to success");
      Put_File (Database, "authorize" & LF);
      QR.Prepare (Store, Granted, Status);
      Assert (E.Is_Ok (Status) and then QR.Is_Prepared (Granted) and then State_Snapshot = To_String (Snapshot),
              "retained native preparation did not revalidate after the simulated authority resumed");
   end Check_Preparation;

   procedure Check_Journaled_Restoration is
      Paths : F.Name_Lists.Vector;
      Known : Boolean;
      Bits : Natural;
      Operation : constant String := To_String (Asked.Recovery_Operation);
   begin
      Ws.Restore_Qualified (Store, QR.No_Permit, Paths, Status);
      Assert (E.Is_Error (Status) and then Paths.Is_Empty, "empty native permit staged source recovery");
      Ws.Restore_Qualified (Store, Granted, Paths, Status);
      Assert (E.Is_Ok (Status) and then Natural (Paths.Length) = 4,
              "native journal did not restore its exact original inventory: " & E.Text_Of (Status, "detail"));
      Bits := Hostkit.Metadata.File_Permission_Bits (To_String (Project) & "/src/run.dat", Known);
      Assert (Read_Whole (To_String (Project) & "/src/changed.ads") = Old_Changed
              and then Read_Whole (To_String (Project) & "/src/removed.ads") = Old_Removed
              and then Hostkit.Fs.Entry_Is_Absent (To_String (Project) & "/src/hello.adb")
              and then Read_Whole (To_String (Project) & "/src/run.dat") = Old_Data
              and then Known and then (Bits = 8#750# or else not Hostkit.Metadata.Mode_Bits_Are_Native),
              "native recovery omitted original bytes, deletions, additions or exact permissions");
      Ws.Settle_Integration (Store, "recovery-" & Operation, True, Status);
      Assert (Status.Code = E.Framework_Integration_Refused
              and then Dirs.Exists (S.Root (Store) & "/runtime/integrating-recovery-" & Operation),
              "legacy boolean settlement discarded a qualified recovery journal without its committed outcome");
      Ws.Cancel_Qualified_Recovery (Store, Operation, Status);
      Assert (E.Is_Ok (Status), "uncommitted source recovery could not compensate its own entries: "
              & E.Text_Of (Status, "detail"));
      Cn.Validate_Integrated (Store, Candidate, Status);
      Bits := Hostkit.Metadata.File_Permission_Bits (To_String (Project) & "/src/run.dat", Known);
      Assert (E.Is_Ok (Status) and then Known and then (Bits = 8#700# or else not Hostkit.Metadata.Mode_Bits_Are_Native)
              and then not Dirs.Exists (S.Root (Store) & "/runtime/integrating-recovery-" & Operation)
              and then Tk.Counts_As (Store, Tk.State_Of (Store, To_String (Id))) = "failed",
              "compensation changed source provenance, permissions or returned failed work to success");
   end Check_Journaled_Restoration;

   procedure Check_CLI (Value : RC.Claim; Expected : String; Failed : Boolean) is separate;
   procedure Check_Concurrent_Recovery is separate;
   procedure Check_Refusal_Boundaries is separate;
begin
   S.Open_To_Read (Store, To_String (Project), Status);
   Assert (E.Is_Ok (Status), "cannot inspect completed integration for recovery fixture");
   Ip.Read (Store, To_String (Claim.Integration_Operation), Original, Status);
   Assert (E.Is_Ok (Status), "recovery fixture has no retained native originals");
   Asked :=
     (Execution_Operation => Claim.Execution_Operation, Integration_Operation => Claim.Integration_Operation,
      Recovery_Operation => To_Unbounded_String ("simulated-recovery-1"),
      Preimage_SHA256 => To_Unbounded_String (Ip.Identity (Original)),
      Failure_Id => To_Unbounded_String ("simulated-independent-failure-1"),
      Failure_SHA256 => To_Unbounded_String (GNAT.SHA256.Digest ("explicitly simulated failure evidence")),
      Coordinator_Policy => Claim.Coordinator_Policy, Lease_Resource => Claim.Lease_Resource,
      Lease_Owner => To_Unbounded_String ("simulated-recovery-owner"), Fence => Claim.Fence + 1);
   QR.Authorize (Store, Asked, Refused, Status);
   Assert (E.Is_Error (Status) and then QR.Authorized_Request (Refused) = "",
           "read-only native handle created recovery authority");
   QR.Check (Store, QR.No_Permit, Checked, Status);
   Assert (E.Is_Error (Status) and then Ip.Encoded (Checked) = "", "empty permit authorized recovery");
   S.Close (Store);
   S.Open (Store, To_String (Project), Recovery, Status);
   Assert (E.Is_Ok (Status), "cannot exclusively open the native recovery fixture");
   Reject_Kept_Copy;
   Wrong := Asked;
   Wrong.Preimage_SHA256 := To_Unbounded_String ([1 .. 64 => '0']);
   QR.Authorize (Store, Wrong, Refused, Status);
   Assert (E.Is_Error (Status), "recovery accepted substituted original-byte identity");
   Wrong := Asked;
   Wrong.Execution_Operation := To_Unbounded_String ("different-original-execution");
   QR.Authorize (Store, Wrong, Refused, Status);
   Assert (E.Is_Error (Status), "recovery accepted a different original native execution");
   Wrong := Asked;
   Wrong.Fence := Claim.Fence;
   QR.Authorize (Store, Wrong, Refused, Status);
   Assert (E.Is_Error (Status), "recovery reused the historical integration lease fence");
   Reject_Authority ("refuse");
   Reject_Authority ("malformed");
   Reject_Authority ("expired");
   Reject_Authority ("wrong-domain");
   Reject_Authority ("oversized");
   Put_File (Database, "authorize" & LF);
   QR.Authorize (Store, Asked, Granted, Status);
   Assert (E.Is_Ok (Status) and then QR.Deadline_Holds (Granted),
           "exact separate recovery authorization failed: " & Code_Of (Status) & " " & E.Text_Of (Status, "detail"));
   R.Parse (QR.Authorized_Request (Granted), "native recovery request", Binding, Status);
   Assert (E.Is_Ok (Status) and then R.Field_Count (Binding) = 24
           and then R.Get (Binding, "integration_outcome_sha256") = GNAT.SHA256.Digest (Integration_Outcome)
           and then R.Get (Binding, "integrated_source") /= ""
           and then Ada.Strings.Fixed.Index
             (Integration_Outcome, """source_fingerprint"":" & Q (R.Get (Binding, "integrated_source"))) /= 0,
           "recovery request did not bind the exact public native outcome and its recorded integrated source");
   Check_Refusal_Boundaries;
   QR.Authorize (Store, Asked, Again, Status);
   Assert (E.Is_Ok (Status) and then QR.Authorized_Request (Again) = QR.Authorized_Request (Granted),
           "exact recovery authorization did not replay its immutable decision");
   Wrong := Asked;
   Wrong.Failure_Id := To_Unbounded_String ("substituted-failure-evidence");
   QR.Authorize (Store, Wrong, Refused, Status);
   Assert (E.Is_Error (Status), "same recovery operation was rebound to different failure evidence");
   declare
      Rejected : Unbounded_String;
      Before : constant String := State_Snapshot;
   begin
      QR.Recover (Store, Wrong, Rejected, Status);
      Assert (E.Is_Error (Status) and then Length (Rejected) = 0 and then State_Snapshot = Before,
              "top-level recovery rebound an authorized operation to substituted failure evidence");
   end;
   QR.Check (Store, Granted, Checked, Status);
   Assert (E.Is_Ok (Status) and then Ip.Identity (Checked) = Ip.Identity (Original),
           "fresh recovery authority did not revalidate the exact native originals");
   Put_File (Database, "refuse" & LF);
   Check_Read_Only_History;
   QR.Check (Store, Granted, Checked, Status);
   Assert (E.Is_Error (Status) and then Ip.Encoded (Checked) = "", "revoked recovery grant remained usable");
   Put_File (Database, "authorize" & LF);
   Put_File (To_String (Project) & "/src/shared.ads", "later unrelated developer edit");
   QR.Check (Store, Granted, Checked, Status);
   Assert (E.Is_Error (Status) and then Ip.Encoded (Checked) = ""
           and then Read_Whole (To_String (Project) & "/src/shared.ads") = "later unrelated developer edit",
           "recovery ignored or overwrote a later developer source change");
   Put_File (To_String (Project) & "/src/shared.ads", "package Shared is end Shared;" & LF);
   Applied_Mode := Hostkit.Metadata.File_Permission_Bits (To_String (Project) & "/src/run.dat", Mode_Known);
   Assert (Mode_Known, "cannot read the applied source permissions in recovery fixture");
   Assert (Hostkit.Metadata.Set_Permissions
             (To_String (Project) & "/src/run.dat",
              (if Hostkit.Metadata.Mode_Bits_Are_Native then 8#710# else 8#744#)),
           "cannot vary applied source permissions in recovery fixture");
   QR.Check (Store, Granted, Checked, Status);
   Assert (E.Is_Error (Status) and then Ip.Encoded (Checked) = "",
           "recovery ignored a later permission change");
   --  As they were: 8#700# is only what a host with mode bits applied.
   Assert (Hostkit.Metadata.Set_Permissions (To_String (Project) & "/src/run.dat", Applied_Mode),
           "cannot restore the fixture's own applied source permissions");
   QR.Check (Store, Granted, Checked, Status);
   Assert (E.Is_Ok (Status), "exact recovery evidence did not revalidate after the fixture restored its own edits: "
           & E.Text_Of (Status, "detail"));
   Check_Partial_Restoration;
   Check_Reopened_Task;
   Check_Preparation;
   Check_Journaled_Restoration;
   Check_Concurrent_Recovery;
   Assert (Read_Whole (To_String (Project) & "/src/changed.ads") = Old_Changed
           and then Read_Whole (To_String (Project) & "/src/removed.ads") = Old_Removed,
           "committed native recovery did not leave its exact restored original source");
   S.Close (Store);
end Check_Recovery;
