separate (Model_Runner.Framework.Qualified_Recovery)
procedure Abort_Interrupted
  (Item : in out Stores.Store; Value : Recovery_Claims.Claim; Payload : out Unbounded_String; Status : out E.Error_Info)
is
   Historical, Source, State : Unbounded_String;
   Bound, Authorization, Outcome : R.Item;
   Found, Prepared : Boolean;
   Decision : AC.Decision;
   Failure, Settled : E.Error_Info;
   Change : Stores.Transaction;
   Receipt : Rs.Result;

   procedure Resolve_Actual_Preparation is
   begin
      Read_Authorization (Item, To_String (Value.Recovery_Operation), Historical, Status);
      if E.Is_Ok (Status) then
         R.Parse (To_String (Historical), "interrupted native recovery", Bound, Status);
      end if;
      if E.Is_Error (Status) then
         return;
      elsif not Claim_Matches_Request (Value, Bound) then
         Refuse ("interrupted recovery binds different exact caller references", Status);
         return;
      end if;
      Read_Preparation (Item, Bound, Prepared, Status);
      if E.Is_Ok (Status) and then not Prepared then
         Refuse ("interrupted recovery has no actual committed native preparation", Status);
      end if;
   end Resolve_Actual_Preparation;

   procedure Resolve_Original_Decision is
   begin
      Find (Item, "authorized", To_String (Value.Recovery_Operation), Authorization, Found, Status);
      if E.Is_Error (Status) then
         return;
      elsif not Found then
         Refuse ("interrupted recovery has no retained independent decision", Status);
         return;
      end if;
      AC.Decode_Historical_Decision
        (AC.Recovery, R.Get (Authorization, "authorization_reply"), AC.Request_SHA256 (AC.Recovery, Bound),
         R.Get (Bound, "issuer"), Decision, Status);
   end Resolve_Original_Decision;

   procedure Build_Outcome is
   begin
      Outcome := R.Create (Outcome_Schema, 1, To_String (Value.Recovery_Operation), 1);
      R.Set (Outcome, "project", R.Get (Bound, "project"));
      R.Set (Outcome, "task", R.Get (Bound, "task"));
      R.Set (Outcome, "claim", Recovery_Claims.JSON (Value));
      R.Set (Outcome, "request", R.Serialize (Bound));
      R.Set (Outcome, "request_sha256", AC.Request_SHA256 (AC.Recovery, Bound));
      R.Set (Outcome, "outcome", Outcome_JSON (Bound, To_String (Decision.Authorization_Id), To_String (Source),
                                             To_String (State)));
      R.Set (Outcome, "error_code", Failure.Code'Image);
      R.Set (Outcome, "diagnostic", E.Text_Of (Failure, "detail"));
      Validate_Outcome (Outcome, Bound, To_String (Decision.Authorization_Id), Status);
   end Build_Outcome;

   procedure Keep_Outcome is
   begin
      Receipt :=
        (Kind => Rs.Integration_Report, Producer => To_Unbounded_String (Prefix & "outcome"),
         Summary => To_Unbounded_String ("immutable qualified native recovery outcome"),
         Payload => To_Unbounded_String (R.Serialize (Outcome)), Provenance => Value.Recovery_Operation,
         References => To_Unbounded_String (R.Get (Bound, "task")), others => <>);
      Rs.Add (Item, Change, Receipt, Status);
      if E.Is_Ok (Status) then
         Stores.Commit (Item, Change, Status);
      end if;
      if E.Is_Ok (Status) then
         Payload := To_Unbounded_String (R.Get (Outcome, "outcome"));
         Status := Failure;
      end if;
   end Keep_Outcome;
begin
   Read_Outcome (Item, Value, Payload, Found, Status);
   if E.Is_Error (Status) or else Found then
      return;
   elsif not Stores.Is_Open (Item) or else Stores.Is_Read_Only (Item) then
      Refuse ("interrupted recovery reconciliation requires an exclusive writable native store", Status);
      return;
   end if;
   Resolve_Actual_Preparation;
   if E.Is_Ok (Status) then
      Resolve_Original_Decision;
   end if;
   if E.Is_Error (Status) then
      return;
   end if;
   Workspaces.Settle_Qualified_Recovery (Item, To_String (Value.Recovery_Operation), Settled);
   Failure := E.Make (E.Framework_Recovery_Required);
   if E.Is_Ok (Settled) then
      State := To_Unbounded_String ("aborted");
      E.Add_Text (Failure, "detail", "interrupted source recovery was compensated; remediation remains failed");
   else
      State := To_Unbounded_String ("intervention_required");
      E.Add_Text (Failure, "detail", E.Text_Of (Settled, "detail"));
   end if;
   Source := To_Unbounded_String (Repository.Graph_Fingerprint (Repository.Now (Item)));
   Build_Outcome;
   if E.Is_Ok (Status) then
      Keep_Outcome;
   end if;
exception
   when Constraint_Error | Ada.Directories.Name_Error | Ada.Directories.Use_Error =>
      Payload := Null_Unbounded_String;
      Refuse ("interrupted native recovery evidence cannot be reconciled safely", Status);
end Abort_Interrupted;
