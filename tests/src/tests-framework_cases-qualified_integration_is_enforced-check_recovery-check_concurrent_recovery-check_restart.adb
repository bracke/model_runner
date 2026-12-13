separate (Tests.Framework_Cases.Qualified_Integration_Is_Enforced.Check_Recovery.Check_Concurrent_Recovery)
procedure Check_Restart is
   Simulated_Crash : exception;
   Put_Back : F.Name_Lists.Vector;
   Payload : Unbounded_String;
   Marker : Unbounded_String;

   procedure Interrupt_Publication is
   begin
      raise Simulated_Crash;
   end Interrupt_Publication;
begin
   Start ("simulated-recovery-restart", Asked.Fence + 5);
   Marker := To_Unbounded_String
     (S.Root (Store) & "/runtime/integrating-recovery-" & To_String (Race.Recovery_Operation));
   Model_Runner.Race_Points.Arm
     (Model_Runner.Race_Points.Recovery_Source_Published, Interrupt_Publication'Unrestricted_Access);
   begin
      Ws.Restore_Qualified (Store, Authority, Paths, Status);
      Assert (False, "deterministic recovery interruption did not leave the physical journal boundary");
   exception
      when Simulated_Crash =>
         null;
   end;
   Assert (Dirs.Exists (To_String (Marker)) and then Read_Whole (Target) = Old_Changed,
           "interrupted recovery did not retain the actual journal and first published original");
   S.Close (Store);
   S.Open (Store, To_String (Project), Recovery, Status);
   Assert (E.Is_Ok (Status), "native record store could not reopen after interrupted source publication");
   Ws.Recover_Integrations (Store, Put_Back, Status);
   Assert (E.Is_Ok (Status) and then Put_Back.Is_Empty
           and then Hostkit.Fs.Entry_Is_Absent (To_String (Marker)),
           "native opening did not dispatch the qualified physical journal or invented a workspace identifier: "
           & E.Text_Of (Status, "detail"));
   Cn.Validate_Integrated (Store, Candidate, Status);
   Assert (E.Is_Ok (Status), "native opening did not compensate the exact interrupted source inventory");
   QR.Recover (Store, Race, Payload, Status);
   Assert (E.Is_Error (Status)
           and then Ada.Strings.Fixed.Index (To_String (Payload), """restoration_state"":""aborted""") /= 0
           and then Tk.Counts_As (Store, Tk.State_Of (Store, To_String (Id))) = "failed",
           "reopened prepared recovery reapplied source or failed to retain its exact negative terminal result");
   Put_File (Target, "developer edit after recovered interruption");
   Check_CLI (Race, To_String (Payload), Failed => True);
   Put_File (Target, Applied);
exception
   when others =>
      Model_Runner.Race_Points.Disarm (Model_Runner.Race_Points.Recovery_Source_Published);
      raise;
end Check_Restart;
