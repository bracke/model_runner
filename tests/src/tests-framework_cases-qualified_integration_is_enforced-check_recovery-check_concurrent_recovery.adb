with Model_Runner.Framework.Authority_Contracts;

separate (Tests.Framework_Cases.Qualified_Integration_Is_Enforced.Check_Recovery)
procedure Check_Concurrent_Recovery is
   Paths : F.Name_Lists.Vector;
   Race : RC.Claim := Asked;
   Authority : QR.Permit;
   Target : constant String := To_String (Project) & "/src/changed.ads";
   Applied : constant String := Read_Whole (Target);

   procedure Start (Name : String; Fence : Interfaces.Unsigned_64) is
   begin
      Race.Recovery_Operation := To_Unbounded_String (Name);
      Race.Fence := Fence;
      QR.Authorize (Store, Race, Authority, Status);
      Assert (E.Is_Ok (Status), "concurrent recovery fixture could not obtain separate authority: "
              & E.Text_Of (Status, "detail"));
      QR.Prepare (Store, Authority, Status);
      Assert (E.Is_Ok (Status), "concurrent recovery fixture could not prepare native failure");
   end Start;

   procedure Developer_Write is
   begin
      Put_File (Target, "developer version written during native recovery");
   end Developer_Write;

   procedure Recreate_After_Capture is
   begin
      Put_File (Target, "developer replacement after native capture");
   end Recreate_After_Capture;

   procedure Delete_After_Publication is
   begin
      Dirs.Delete_File (Target);
   end Delete_After_Publication;

   procedure Check_Before_Capture is
   begin
      Start ("simulated-recovery-before-capture", Asked.Fence + 1);
      Model_Runner.Race_Points.Arm
        (Model_Runner.Race_Points.Large_Copy_Renames, Developer_Write'Unrestricted_Access);
      Ws.Restore_Qualified (Store, Authority, Paths, Status);
      Assert (E.Is_Error (Status) and then Paths.Is_Empty
              and then Read_Whole (Target) = "developer version written during native recovery",
              "native recovery overwrote a developer edit made after its final source inspection");
      Ws.Cancel_Qualified_Recovery (Store, To_String (Race.Recovery_Operation), Status);
      Assert (E.Is_Error (Status) and then Read_Whole (Target) = "developer version written during native recovery",
              "recovery compensation overwrote an untouched developer edit");
      Put_File (Target, Applied);
      Ws.Cancel_Qualified_Recovery (Store, To_String (Race.Recovery_Operation), Status);
      Assert (E.Is_Ok (Status), "fixture could not compensate after restoring its own before-capture edit");
   end Check_Before_Capture;

   procedure Check_After_Capture is
      Live : Unbounded_String;
      Returned : Boolean;
   begin
      Start ("simulated-recovery-after-capture", Asked.Fence + 2);
      Model_Runner.Race_Points.Arm
        (Model_Runner.Race_Points.Recovery_Target_Captured, Recreate_After_Capture'Unrestricted_Access);
      Ws.Restore_Qualified (Store, Authority, Paths, Status);
      Assert (E.Is_Error (Status) and then Paths.Is_Empty
              and then Read_Whole (Target) = "developer replacement after native capture",
              "native recovery replaced an entry created by a developer after capture");
      Ws.Cancel_Qualified_Recovery (Store, To_String (Race.Recovery_Operation), Status);
      Assert (E.Is_Error (Status) and then Read_Whole (Target) = "developer replacement after native capture",
              "native compensation replaced a developer entry with captured source");
      Live := To_Unbounded_String (S.Root (Store) & "/runtime/integrating-recovery-"
                                  & To_String (Race.Recovery_Operation) & ".control/live/src/changed.ads");
      Assert (Read_Whole (To_String (Live)) = Applied, "native recovery lost its captured original entry");
      Dirs.Delete_File (Target);
      Returned := Hostkit.Fs.Move_No_Replace (To_String (Live), Target);
      Assert (Returned, "fixture cannot return its own captured entry after removing its own developer simulation");
      Ws.Cancel_Qualified_Recovery (Store, To_String (Race.Recovery_Operation), Status);
      Assert (E.Is_Ok (Status), "fixture could not finish compensation after restoring its own captured entry");
   end Check_After_Capture;

   procedure Check_Developer_Deletion is
      Witness : Unbounded_String;
      Recreated : Boolean;
   begin
      Start ("simulated-recovery-developer-deletion", Asked.Fence + 3);
      Model_Runner.Race_Points.Arm
        (Model_Runner.Race_Points.Recovery_Source_Published, Delete_After_Publication'Unrestricted_Access);
      Ws.Restore_Qualified (Store, Authority, Paths, Status);
      Assert (E.Is_Error (Status) and then Paths.Is_Empty and then Hostkit.Fs.Entry_Is_Absent (Target),
              "native recovery continued after a developer deleted its published source");
      Ws.Cancel_Qualified_Recovery (Store, To_String (Race.Recovery_Operation), Status);
      Assert (E.Is_Error (Status) and then Hostkit.Fs.Entry_Is_Absent (Target),
              "native compensation recreated a file deleted by a developer after publication");
      Witness := To_Unbounded_String (S.Root (Store) & "/runtime/integrating-recovery-"
                                     & To_String (Race.Recovery_Operation) & ".control/witness/src/changed.ads");
      Recreated := Hostkit.Fs.Create_Hard_Link (To_String (Witness), Target);
      Assert (Recreated, "fixture cannot restore its own published entry after simulating developer deletion");
      Ws.Cancel_Qualified_Recovery (Store, To_String (Race.Recovery_Operation), Status);
      Assert (E.Is_Ok (Status), "fixture cannot compensate after returning its own deleted publication");
   end Check_Developer_Deletion;

   procedure Check_Missing_Ownership is
      Witness : Unbounded_String;
      Recreated : Boolean;
   begin
      Start ("simulated-recovery-missing-ownership", Asked.Fence + 4);
      Ws.Restore_Qualified (Store, Authority, Paths, Status);
      Assert (E.Is_Ok (Status), "ownership-loss fixture could not stage source restoration");
      Witness := To_Unbounded_String (S.Root (Store) & "/runtime/integrating-recovery-"
                                     & To_String (Race.Recovery_Operation) & ".control/witness/src/changed.ads");
      Dirs.Delete_File (To_String (Witness));
      Ws.Cancel_Qualified_Recovery (Store, To_String (Race.Recovery_Operation), Status);
      Assert (E.Is_Error (Status) and then Read_Whole (Target) = Old_Changed
              and then Read_Whole (To_String (Project) & "/src/removed.ads") = Old_Removed,
              "missing physical ownership evidence allowed compensation to guess or partially rewrite source");
      Recreated := Hostkit.Fs.Create_Hard_Link (Target, To_String (Witness));
      Assert (Recreated, "fixture cannot return its own missing ownership witness");
      Ws.Cancel_Qualified_Recovery (Store, To_String (Race.Recovery_Operation), Status);
      Assert (E.Is_Ok (Status), "restored physical ownership evidence did not permit exact compensation");
   end Check_Missing_Ownership;

   procedure Check_Committed_Outcome is
      First, Replayed : Unbounded_String;
      Request : R.Item;
      Found, Restored : Boolean;
      Reader : S.Store;
      Wrong : RC.Claim;
      Snapshot : Unbounded_String;
      package AC renames Model_Runner.Framework.Authority_Contracts;
   begin
      Start ("simulated-recovery-committed", Asked.Fence + 9);
      Ws.Restore_Qualified (Store, Authority, Paths, Status);
      Assert (E.Is_Ok (Status), "committed recovery fixture could not stage original source");
      QR.Complete (Store, Authority, First, Status);
      Assert (E.Is_Ok (Status)
              and then Ada.Strings.Fixed.Index (To_String (First), """restoration_state"":""restored""") /= 0
              and then Ada.Strings.Fixed.Index
                (To_String (First), """remediation_verification_state"":""failed""") /= 0,
              "native recovery did not commit a distinct immutable non-success remediation result: "
              & E.Text_Of (Status, "detail"));
      R.Parse (QR.Authorized_Request (Authority), "committed recovery request", Request, Status);
      QR.Outcome_Commitment
        (Store, To_String (Race.Recovery_Operation), AC.Request_SHA256 (AC.Recovery, Request), Restored, Found, Status);
      Assert (E.Is_Ok (Status) and then Found and then Restored,
              "native settlement could not resolve the actual exact committed source outcome");
      QR.Outcome_Commitment
        (Store, To_String (Race.Recovery_Operation), String'(1 .. 64 => '0'), Restored, Found, Status);
      Assert (E.Is_Error (Status) and then not Found and then not Restored,
              "committed source outcome authorized settlement of another physical request");
      Put_File (Target, "developer edit after committed recovery");
      Snapshot := To_Unbounded_String (State_Snapshot);
      Ws.Cancel_Qualified_Recovery (Store, To_String (Race.Recovery_Operation), Status);
      Assert (E.Is_Error (Status) and then Read_Whole (Target) = "developer edit after committed recovery",
              "committed source recovery was compensated over later developer work");
      Ws.Settle_Qualified_Recovery (Store, To_String (Race.Recovery_Operation), Status);
      Assert (E.Is_Ok (Status) and then Read_Whole (Target) = "developer edit after committed recovery"
              and then not Dirs.Exists
                (S.Root (Store) & "/runtime/integrating-recovery-" & To_String (Race.Recovery_Operation)),
              "committed recovery settlement reapplied source or failed to retire only its journal");
      S.Open_To_Read (Reader, To_String (Project), Status);
      Assert (E.Is_Ok (Status), "completed native recovery cannot be replayed beside an unrelated writer");
      QR.Read_Outcome (Reader, Race, Replayed, Found, Status);
      Assert (E.Is_Ok (Status) and then Found and then Replayed = First,
              "native recovery replay recomputed its outcome from later source or metadata");
      Wrong := Race;
      Wrong.Failure_Id := To_Unbounded_String ("different-completed-failure");
      QR.Read_Outcome (Reader, Wrong, Replayed, Found, Status);
      Assert (E.Is_Error (Status) and then not Found and then Length (Replayed) = 0,
              "completed recovery replay accepted substituted caller references");
      S.Close (Reader);
      QR.Complete (Store, Authority, Replayed, Status);
      Assert (E.Is_Ok (Status) and then Replayed = First and then State_Snapshot = To_String (Snapshot)
              and then Read_Whole (Target) = "developer edit after committed recovery",
              "exact completed recovery retry changed native history or overwrote later developer data");
      Check_CLI (Race, To_String (First), Failed => False);
      Put_File (Target, Old_Changed);
   end Check_Committed_Outcome;

   procedure Check_Aborted_Outcome is
      First, Replayed : Unbounded_String;
      Found : Boolean;
      Snapshot : Unbounded_String;
   begin
      Start ("simulated-recovery-aborted", Asked.Fence + 7);
      Ws.Restore_Qualified (Store, Authority, Paths, Status);
      Assert (E.Is_Ok (Status), "interrupted recovery fixture could not stage source");
      QR.Recover (Store, Race, First, Status);
      Assert (E.Is_Error (Status)
              and then Ada.Strings.Fixed.Index (To_String (First), """restoration_state"":""aborted""") /= 0,
              "interrupted native recovery did not retain an immutable negative result: "
              & E.Text_Of (Status, "detail"));
      Cn.Validate_Integrated (Store, Candidate, Status);
      Assert (E.Is_Ok (Status), "interrupted recovery did not compensate its own source before recording abortion");
      Snapshot := To_Unbounded_String (State_Snapshot);
      Put_File (Target, "developer edit after aborted recovery");
      QR.Read_Outcome (Store, Race, Replayed, Found, Status);
      Assert (E.Is_Error (Status) and then Found and then Replayed = First,
              "negative recovery replay recomputed or lost its original terminal result");
      QR.Abort_Interrupted (Store, Race, Replayed, Status);
      Assert (E.Is_Error (Status) and then Replayed = First and then State_Snapshot = To_String (Snapshot)
              and then Read_Whole (Target) = "developer edit after aborted recovery",
              "interrupted recovery retry changed native history or developer source");
      Check_CLI (Race, To_String (First), Failed => True);
      Put_File (Target, Applied);
      QR.Check (Store, Authority, Checked, Status);
      Assert (E.Is_Error (Status) and then Ada.Strings.Fixed.Index (E.Text_Of (Status, "detail"), "terminal") /= 0,
              "expected a terminal refusal for the aborted recovery, got " & Code_Of (Status)
              & " " & E.Text_Of (Status, "detail"));
   end Check_Aborted_Outcome;

   procedure Check_New_CLI is separate;
   procedure Check_Restart is separate;
   procedure Check_Intervention is separate;
begin
   Check_Before_Capture;
   Check_After_Capture;
   Check_Developer_Deletion;
   Check_Missing_Ownership;
   Check_Restart;
   Check_Intervention;
   Check_Aborted_Outcome;
   Cn.Validate_Integrated (Store, Candidate, Status);
   Assert (E.Is_Ok (Status), "concurrent recovery fixture did not restore its own exact candidate source");
   Check_New_CLI;
   Check_Committed_Outcome;
exception
   when others =>
      Model_Runner.Race_Points.Disarm (Model_Runner.Race_Points.Large_Copy_Renames);
      Model_Runner.Race_Points.Disarm (Model_Runner.Race_Points.Recovery_Target_Captured);
      Model_Runner.Race_Points.Disarm (Model_Runner.Race_Points.Recovery_Source_Published);
      raise;
end Check_Concurrent_Recovery;
