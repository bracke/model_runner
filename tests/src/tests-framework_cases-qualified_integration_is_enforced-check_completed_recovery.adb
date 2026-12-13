separate (Tests.Framework_Cases.Qualified_Integration_Is_Enforced)
procedure Check_Completed_Recovery (Forbidden : Boolean) is
   package QR renames Model_Runner.Framework.Qualified_Recovery;
   package RC renames Model_Runner.Framework.Recovery_Claims;
   Original : Ip.Descriptor;
   Asked : RC.Claim;
   Granted : QR.Permit;
   Recovery : S.Recovery_Report;
   Paths : F.Name_Lists.Vector;
   Payload, Snapshot, Passing : Unbounded_String;
   Before : Unbounded_String;

   procedure Assert_Prepared is
      Effective : R.Item;
   begin
      Tk.Effective (Store, To_String (Id), Effective, Status);
      Assert (E.Is_Ok (Status) and then R.Get (Effective, "runtime.generation") =
                To_String (Native_Execution.Generation)
              and then Tk.Counts_As (Store, Tk.State_Of (Store, To_String (Id))) = "failed",
              "source restoration began before invalidating actual completion in its original generation");
   end Assert_Prepared;
begin
   S.Open (Store, To_String (Project), Recovery, Status);
   Assert (E.Is_Ok (Status) and then Tk.Counts_As (Store, Tk.State_Of (Store, To_String (Id))) = "complete",
           "completed recovery fixture did not pass actual native final verification");
   Passing := To_Unbounded_String (Vf.Latest (Store, To_String (Id), "checks"));
   Assert (Length (Passing) > 0 and then Vf.Why_Failed (Store, To_String (Passing)).Is_Empty,
           "completed recovery fixture has no actual passing check receipt");
   Ip.Read (Store, To_String (Claim.Integration_Operation), Original, Status);
   Assert (E.Is_Ok (Status), "completed recovery fixture has no retained original source");
   Asked :=
     (Execution_Operation => Claim.Execution_Operation, Integration_Operation => Claim.Integration_Operation,
      Recovery_Operation => To_Unbounded_String ("simulated-completed-recovery"),
      Preimage_SHA256 => To_Unbounded_String (Ip.Identity (Original)),
      Failure_Id => To_Unbounded_String ("simulated-independent-failure-after-real-native-check"),
      Failure_SHA256 => To_Unbounded_String (GNAT.SHA256.Digest ("explicitly simulated independent failure")),
      Coordinator_Policy => Claim.Coordinator_Policy, Lease_Resource => Claim.Lease_Resource,
      Lease_Owner => To_Unbounded_String ("simulated-completed-recovery-owner"), Fence => 2);
   Put_File (Database, "authorize" & LF);
   QR.Authorize (Store, Asked, Granted, Status);
   Assert (E.Is_Ok (Status), "completed recovery fixture could not obtain separate authority: "
           & E.Text_Of (Status, "detail"));
   Snapshot := To_Unbounded_String (State_Snapshot);
   Before := To_Unbounded_String (Rp.Graph_Fingerprint (Rp.Now (Store)));
   QR.Prepare (Store, Granted, Status);
   if Forbidden then
      Assert (E.Is_Error (Status) and then not QR.Is_Prepared (Granted)
              and then Tk.Counts_As (Store, Tk.State_Of (Store, To_String (Id))) = "complete"
              and then State_Snapshot = To_String (Snapshot)
              and then Rp.Graph_Fingerprint (Rp.Now (Store)) = To_String (Before),
              "separate recovery authority bypassed the native person's explicit forbidden reopen policy");
      Ws.Restore_Qualified (Store, Granted, Paths, Status);
      Assert (E.Is_Error (Status) and then Paths.Is_Empty
              and then Rp.Graph_Fingerprint (Rp.Now (Store)) = To_String (Before),
              "refused native preparation still authorized source restoration");
      S.Close (Store);
      return;
   end if;
   Assert (E.Is_Ok (Status) and then QR.Is_Prepared (Granted),
           "actual completed task could not be reopened and retained as failed: " & E.Text_Of (Status, "detail"));
   Assert_Prepared;
   Assert (Rp.Graph_Fingerprint (Rp.Now (Store)) = To_String (Before),
           "completion invalidation restored source before its failed-state commit");
   Model_Runner.Race_Points.Arm
     (Model_Runner.Race_Points.Recovery_Source_Published, Assert_Prepared'Unrestricted_Access);
   Ws.Restore_Qualified (Store, Granted, Paths, Status);
   Assert (E.Is_Ok (Status) and then Natural (Paths.Length) = 4,
           "completed-task recovery could not restore its exact original inventory: " & E.Text_Of (Status, "detail"));
   QR.Complete (Store, Granted, Payload, Status);
   Assert (E.Is_Ok (Status) and then Length (Payload) > 0, "completed-task recovery did not retain its native outcome");
   Ws.Settle_Qualified_Recovery (Store, To_String (Asked.Recovery_Operation), Status);
   Assert (E.Is_Ok (Status), "completed-task recovery did not settle its committed physical journal");
   Assert_Prepared;
   Assert (Vf.Latest (Store, To_String (Id), "checks") = To_String (Passing)
           and then Vf.Why_Failed (Store, To_String (Passing)).Is_Empty
           and then Read_Whole (To_String (Project) & "/src/changed.ads") = Old_Changed
           and then Read_Whole (To_String (Project) & "/src/removed.ads") = Old_Removed
           and then Hostkit.Fs.Entry_Is_Absent (To_String (Project) & "/src/hello.adb"),
           "recovery lost historical passing evidence, original source or the failed current task state");
   S.Close (Store);
exception
   when others =>
      Model_Runner.Race_Points.Disarm (Model_Runner.Race_Points.Recovery_Source_Published);
      S.Close (Store);
      raise;
end Check_Completed_Recovery;
