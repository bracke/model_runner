with Model_Runner.Framework.Authority_Contracts;
with Model_Runner.Framework.Authority_Exchange;

separate (Tests.Framework_Cases.Qualified_Integration_Is_Enforced.Check_Recovery)
procedure Check_Refusal_Boundaries is
   package AC renames Model_Runner.Framework.Authority_Contracts;
   package AE renames Model_Runner.Framework.Authority_Exchange;
   Before : constant String := State_Snapshot;
   Payload : Unbounded_String;
   Empty, Substituted : RC.Claim;
   Roots : F.Name_Lists.Vector;
   Found : Boolean;
   Reader : S.Store;

   procedure Unchanged is
      Checked_Source : E.Error_Info;
   begin
      Cn.Validate_Integrated (Store, Candidate, Checked_Source);
      Assert (E.Is_Ok (Checked_Source) and then State_Snapshot = Before,
              "refused recovery boundary changed exact integrated source or committed native state");
   end Unchanged;

   procedure Reject_Exchange is
   begin
      Payload := To_Unbounded_String ("previous transport payload must be cleared");
      AE.Run (Store, AC.Recovery, Binding, Roots, Payload, Status);
      Assert (E.Is_Error (Status) and then Length (Payload) = 0,
              "authority transport accepted missing, unsafe or governed exclusion roots");
      Unchanged;
   end Reject_Exchange;
begin
   Reject_Exchange;
   Roots.Append ("relative-excluded-root");
   Reject_Exchange;
   Roots := [Probe];
   Reject_Exchange;
   Roots := [Database];
   Reject_Exchange;
   declare
      Unsupported : constant R.Item :=
        R.Create ("model_runner.qualified-recovery-request", 2, To_String (Asked.Recovery_Operation), 1);
   begin
      Payload := To_Unbounded_String ("previous unsupported exchange payload");
      AE.Run (Store, AC.Recovery, Unsupported, Roots, Payload, Status);
      Assert (E.Is_Error (Status) and then Length (Payload) = 0,
              "authority transport accepted an unsupported native binding or leaked its previous payload");
      Unchanged;
   end;
   S.Open_To_Read (Reader, To_String (Project), Status);
   Assert (E.Is_Ok (Status), "cannot inspect read-only authority transport refusal");
   Payload := To_Unbounded_String ("previous read-only transport payload");
   AE.Run (Reader, AC.Recovery, Binding, Roots, Payload, Status);
   Assert (E.Is_Error (Status) and then Length (Payload) = 0,
           "read-only authority transport created an exchange or retained an old payload");
   Ws.Cancel_Qualified_Recovery (Reader, To_String (Asked.Recovery_Operation), Status);
   Assert (E.Is_Error (Status), "read-only native handle started recovery compensation");
   Ws.Settle_Qualified_Recovery (Reader, To_String (Asked.Recovery_Operation), Status);
   Assert (E.Is_Error (Status), "read-only native handle retired recovery evidence");
   QR.Authorize (Reader, Asked, Refused, Status);
   Assert (E.Is_Error (Status) and then QR.Authorized_Request (Refused) = "",
           "read-only native handle constructed a new recovery permit");
   Payload := To_Unbounded_String ("previous read-only interrupted outcome");
   QR.Abort_Interrupted (Reader, Asked, Payload, Status);
   Assert (E.Is_Error (Status) and then Length (Payload) = 0,
           "read-only native handle reconciled an uncompleted recovery");
   S.Close (Reader);
   Payload := To_Unbounded_String ("previous closed-store outcome");
   QR.Read_Outcome (Reader, Asked, Payload, Found, Status);
   Assert (E.Is_Error (Status) and then not Found and then Length (Payload) = 0,
           "closed native handle returned a recovery outcome or retained a previous payload");
   Ip.Read (Reader, To_String (Asked.Integration_Operation), Checked, Status);
   Assert (Status.Code = E.Framework_Not_Initialized and then Ip.Encoded (Checked) = "",
           "closed native handle exposed original files or retained a previous descriptor");
   QR.Read_Authorization (Reader, To_String (Asked.Recovery_Operation), Payload, Status);
   Assert (E.Is_Error (Status) and then Length (Payload) = 0,
           "closed native handle exposed a historical recovery authorization");
   Unchanged;
   Ws.Settle_Qualified_Recovery (Store, To_String (Asked.Recovery_Operation), Status);
   Assert (E.Is_Ok (Status), "settlement of an operation without a physical journal was not an inert retry");
   Unchanged;
   Payload := To_Unbounded_String ("previous outcome must be cleared");
   QR.Read_Outcome (Store, Empty, Payload, Found, Status);
   Assert (E.Is_Error (Status) and then not Found and then Length (Payload) = 0,
           "incomplete caller references produced a historical recovery outcome");
   QR.Complete (Store, Granted, Payload, Status);
   Assert (E.Is_Error (Status) and then Length (Payload) = 0,
           "fresh authorization without native failure preparation committed source restoration");
   QR.Abort_Interrupted (Store, Asked, Payload, Status);
   Assert (E.Is_Error (Status) and then Length (Payload) = 0,
           "unprepared recovery manufactured an interrupted terminal outcome");
   Substituted := Asked;
   Substituted.Failure_Id := To_Unbounded_String ("different-interrupted-failure");
   QR.Abort_Interrupted (Store, Substituted, Payload, Status);
   Assert (E.Is_Error (Status) and then Length (Payload) = 0,
           "interrupted recovery accepted references different from its actual authorization");
   Unchanged;
   declare
      Invalid : constant String := Model_Runner.CLI.Headless_Work.Recover_Qualified
        (To_String (Project), Empty, Status);
   begin
      Assert (E.Is_Error (Status) and then Invalid'Length > 0,
              "typed recovery entry accepted incomplete caller references");
   end;
   declare
      Missing : constant String := Model_Runner.CLI.Headless_Work.Recover_Qualified
        (Authority & "/missing-project", Asked, Status);
   begin
      Assert (E.Is_Error (Status) and then Missing'Length > 0,
              "typed recovery entry accepted a project without actual native state");
   end;
   declare
      Locked : constant String := Model_Runner.CLI.Headless_Work.Recover_Qualified
        (To_String (Project), Asked, Status);
   begin
      Assert (E.Is_Error (Status) and then Locked'Length > 0,
              "typed new recovery bypassed another native writer's exclusive lock");
   end;
   Put_File (Database, "wrong-domain" & LF);
   QR.Check (Store, Granted, Checked, Status);
   Assert (E.Is_Error (Status) and then Ip.Encoded (Checked) = "",
           "a changed live authority reply renewed or replaced the exact retained recovery grant");
   Put_File (Database, "authorize" & LF);
   Unchanged;
end Check_Refusal_Boundaries;
