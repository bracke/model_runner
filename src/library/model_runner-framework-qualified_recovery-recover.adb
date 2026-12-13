separate (Model_Runner.Framework.Qualified_Recovery)
procedure Recover
  (Item : in out Stores.Store; Value : Recovery_Claims.Claim; Payload : out Unbounded_String; Status : out E.Error_Info)
is
   Granted : Permit;
   Found, Prepared, Handled : Boolean;
   Previous : R.Item;
   Paths : Name_Lists.Vector;
   Settled : E.Error_Info;

   procedure Reconcile_Previous is
   begin
      Handled := False;
      Find (Item, "authorized", To_String (Value.Recovery_Operation), Previous, Found, Status);
      if E.Is_Error (Status) or else not Found then
         return;
      end if;
      R.Remove (Previous, "authorization_reply");
      if not Claim_Matches_Request (Value, Previous) then
         Handled := True;
         Refuse ("recovery operation was previously authorized for different exact references", Status);
         return;
      end if;
      Read_Preparation (Item, Previous, Prepared, Status);
      if E.Is_Ok (Status) and then Prepared then
         Handled := True;
         Abort_Interrupted (Item, Value, Payload, Status);
      end if;
   end Reconcile_Previous;

   procedure Keep_Application_Failure (Failure : E.Error_Info) is
      Detail : R.Item := R.Create
        ("model_runner.qualified-recovery-failure", 1, To_String (Value.Recovery_Operation), 1);
      Change : Stores.Transaction;
      Receipt : Rs.Result;
   begin
      R.Set (Detail, "request_sha256", AC.Request_SHA256 (AC.Recovery, Granted.Request));
      R.Set (Detail, "error_code", Failure.Code'Image);
      R.Set (Detail, "diagnostic", E.Text_Of (Failure, "detail"));
      Receipt :=
        (Kind => Rs.Diagnostic, Producer => To_Unbounded_String (Prefix & "failure"),
         Summary => To_Unbounded_String ("actual native qualified recovery application failure"),
         Payload => To_Unbounded_String (R.Serialize (Detail)), Provenance => Value.Recovery_Operation,
         References => To_Unbounded_String (R.Get (Granted.Request, "task")), others => <>);
      Rs.Add (Item, Change, Receipt, Status);
      if E.Is_Ok (Status) then
         Stores.Commit (Item, Change, Status);
      end if;
   end Keep_Application_Failure;
begin
   Read_Outcome (Item, Value, Payload, Found, Status);
   if E.Is_Error (Status) or else Found then
      return;
   elsif not Stores.Is_Open (Item) or else Stores.Is_Read_Only (Item) then
      Refuse ("new recovery requires an exclusive writable native store", Status);
      return;
   end if;
   Reconcile_Previous;
   if E.Is_Error (Status) or else Handled then
      return;
   end if;
   Authorize (Item, Value, Granted, Status);
   if E.Is_Ok (Status) then
      Prepare (Item, Granted, Status);
   end if;
   if E.Is_Error (Status) then
      return;
   end if;
   Workspaces.Restore_Qualified (Item, Granted, Paths, Status);
   if E.Is_Error (Status) then
      declare
         Failure : constant E.Error_Info := Status;
      begin
         Keep_Application_Failure (Failure);
         if E.Is_Ok (Status) then
            Abort_Interrupted (Item, Value, Payload, Status);
         end if;
      end;
      return;
   end if;
   Complete (Item, Granted, Payload, Status);
   if E.Is_Error (Status) then
      --  A native commit may require record-journal roll-forward. Keep physical evidence until opening resolves it.
      return;
   end if;
   Workspaces.Settle_Qualified_Recovery (Item, To_String (Value.Recovery_Operation), Settled);
   if E.Is_Error (Settled) then
      --  The immutable committed result remains authoritative. Later opening retries private journal retirement.
      Status := Settled;
   end if;
exception
   when Constraint_Error | Ada.Directories.Name_Error | Ada.Directories.Use_Error =>
      Payload := Null_Unbounded_String;
      Refuse ("qualified native recovery was interrupted; its actual journals and evidence are retained", Status);
end Recover;
