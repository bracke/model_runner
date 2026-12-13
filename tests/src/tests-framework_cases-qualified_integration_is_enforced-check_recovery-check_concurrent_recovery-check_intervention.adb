separate (Tests.Framework_Cases.Qualified_Integration_Is_Enforced.Check_Recovery.Check_Concurrent_Recovery)
procedure Check_Intervention is
   package AC renames Model_Runner.Framework.Authority_Contracts;
   Payload, Again, Snapshot, Live, Marker : Unbounded_String;
   Put_Back : F.Name_Lists.Vector;
   Returned : Boolean;

   procedure Check_Application_Failure is
      Historical : Unbounded_String;
      Request, Failure : R.Item;
      Receipt : Rs.Result;
      Count : Natural := 0;
   begin
      QR.Read_Authorization (Store, To_String (Race.Recovery_Operation), Historical, Status);
      Assert (E.Is_Ok (Status), "failed recovery lost its exact native authorization history");
      R.Parse (To_String (Historical), "failed recovery request", Request, Status);
      Assert (E.Is_Ok (Status), "failed recovery retained an invalid native request");
      for Name of S.Names (Store, F.Results_Area) loop
         Rs.Read (Store, Name, Receipt, Status);
         Assert (E.Is_Ok (Status), "failed recovery receipt cannot be inspected");
         if To_String (Receipt.Producer) = "model_runner.qualified-recovery/1/failure"
           and then Receipt.Provenance = Race.Recovery_Operation
         then
            Count := Count + 1;
            R.Parse (To_String (Receipt.Payload), "actual recovery application failure", Failure, Status);
            Assert (E.Is_Ok (Status) and then Receipt.Kind = Rs.Diagnostic
                    and then R.Schema_Id (Failure) = "model_runner.qualified-recovery-failure"
                    and then R.Field_Count (Failure) = 3
                    and then R.Get (Failure, "request_sha256") = AC.Request_SHA256 (AC.Recovery, Request)
                    and then E.Is_Error (E.Make (E.Error_Code'Value (R.Get (Failure, "error_code"))))
                    and then R.Get (Failure, "diagnostic") /= "",
                    "top-level recovery did not retain the actual exact application failure");
         end if;
      end loop;
      Assert (Count = 1, "top-level recovery duplicated or omitted its actual application failure");
   end Check_Application_Failure;
begin
   Race.Recovery_Operation := To_Unbounded_String ("simulated-recovery-intervention");
   Race.Fence := Asked.Fence + 6;
   Marker := To_Unbounded_String
     (S.Root (Store) & "/runtime/integrating-recovery-" & To_String (Race.Recovery_Operation));
   Live := To_Unbounded_String (To_String (Marker) & ".control/live/src/changed.ads");
   Model_Runner.Race_Points.Arm
     (Model_Runner.Race_Points.Recovery_Target_Captured, Recreate_After_Capture'Unrestricted_Access);
   QR.Recover (Store, Race, Payload, Status);
   Assert (E.Is_Error (Status) and then Read_Whole (Target) = "developer replacement after native capture",
           "intervention fixture did not preserve the concurrent developer replacement");
   QR.Recover (Store, Race, Payload, Status);
   Assert (E.Is_Error (Status)
           and then Ada.Strings.Fixed.Index
             (To_String (Payload), """restoration_state"":""intervention_required""") /= 0
           and then Read_Whole (Target) = "developer replacement after native capture"
           and then Read_Whole (To_String (Live)) = Applied and then Dirs.Exists (To_String (Marker)),
           "uncertain compensation lost source, captured evidence or its immutable intervention result: "
           & E.Text_Of (Status, "detail"));
   Snapshot := To_Unbounded_String (State_Snapshot);
   Put_File (Target, "later developer edit after terminal intervention");
   QR.Recover (Store, Race, Again, Status);
   Assert (E.Is_Error (Status) and then Again = Payload and then State_Snapshot = To_String (Snapshot)
           and then Read_Whole (Target) = "later developer edit after terminal intervention",
           "terminal intervention retry changed history or touched later developer source");
   Check_Application_Failure;
   Ws.Cancel_Qualified_Recovery (Store, To_String (Race.Recovery_Operation), Status);
   Assert (E.Is_Error (Status), "terminal intervention allowed further compensation");
   Ws.Recover_Integrations (Store, Put_Back, Status);
   Assert (E.Is_Error (Status) and then Put_Back.Is_Empty and then Dirs.Exists (To_String (Marker))
           and then Read_Whole (Target) = "later developer edit after terminal intervention"
           and then Read_Whole (To_String (Live)) = Applied,
           "native opening discarded terminal intervention evidence or rewrote developer source");
   Check_CLI (Race, To_String (Payload), Failed => True);
   --  Return only this fixture's own captured candidate after removing its own developer simulation.
   Dirs.Delete_File (Target);
   Returned := Hostkit.Fs.Move_No_Replace (To_String (Live), Target);
   Assert (Returned, "intervention fixture cannot return its own captured candidate entry");
   Cn.Validate_Integrated (Store, Candidate, Status);
   Assert (E.Is_Ok (Status), "intervention fixture did not return its own candidate source");
   --  The terminal result remains intervention_required; its actual physical journal is deliberately retained.
exception
   when others =>
      Model_Runner.Race_Points.Disarm (Model_Runner.Race_Points.Recovery_Target_Captured);
      raise;
end Check_Intervention;
