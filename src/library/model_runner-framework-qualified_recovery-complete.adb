separate (Model_Runner.Framework.Qualified_Recovery)
procedure Complete
  (Item : in out Stores.Store; Granted : Permit; Payload : out Unbounded_String; Status : out E.Error_Info)
is
   Found : Boolean;
   Originals : IP.Descriptor;
   Metadata, Original, Value : R.Item;
   Paths : Name_Lists.Vector;
   Decision : AC.Decision;
   Change : Stores.Transaction;
   Receipt : Rs.Result;
   Source : Unbounded_String;
   procedure Resolve_Restoration is
   begin
      IP.Read (Item, R.Get (Granted.Request, "integration_operation"), Originals, Status);
      if E.Is_Ok (Status) then
         R.Parse (IP.Encoded (Originals), "completed native recovery originals", Metadata, Status);
      end if;
      if E.Is_Error (Status) then
         return;
      end if;
      for Index in 1 .. Natural'Value (R.Get (Metadata, "file_count")) loop
         Paths.Append (R.Get (Metadata, "file." & Image (Interfaces.Unsigned_64 (Index)) & ".path"));
      end loop;
      Check_Progress (Item, Granted, Paths, Originals, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      R.Parse (R.Get (Granted.Request, "integration_request"), "completed recovery original request", Original, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Source := To_Unbounded_String (Repository.Graph_Fingerprint (Repository.Now (Item)));
      if To_String (Source) /= R.Get (Original, "baseline") then
         Refuse ("restored native source does not match the actual original integration baseline", Status);
         return;
      end if;
      AC.Decode_Historical_Decision
        (AC.Recovery, To_String (Granted.Reply), AC.Request_SHA256 (AC.Recovery, Granted.Request),
         R.Get (Granted.Request, "issuer"), Decision, Status);
      if E.Is_Error (Status) then
         return;
      end if;
   end Resolve_Restoration;

begin
   Read_Outcome (Item, Granted.Claim, Payload, Found, Status);
   if E.Is_Error (Status) or else Found then
      return;
   elsif not Is_Prepared (Granted) then
      Refuse ("committing recovery requires its own live prepared authority", Status);
      return;
   end if;
   Resolve_Restoration;
   if E.Is_Error (Status) then
      return;
   end if;
   Value := R.Create (Outcome_Schema, 1, R.Get (Granted.Request, "recovery_operation"), 1);
   R.Set (Value, "project", R.Get (Granted.Request, "project"));
   R.Set (Value, "task", R.Get (Granted.Request, "task"));
   R.Set (Value, "claim", Recovery_Claims.JSON (Granted.Claim));
   R.Set (Value, "request", R.Serialize (Granted.Request));
   R.Set (Value, "request_sha256", AC.Request_SHA256 (AC.Recovery, Granted.Request));
   R.Set (Value, "outcome", Outcome_JSON (Granted.Request, To_String (Decision.Authorization_Id), To_String (Source),
                                         "restored"));
   R.Set (Value, "error_code", E.No_Error'Image);
   R.Set (Value, "diagnostic", "");
   Validate_Outcome (Value, Granted.Request, To_String (Decision.Authorization_Id), Status);
   if E.Is_Error (Status) then
      return;
   end if;
   Work.Note_Undone
     (Item, Change, R.Get (Granted.Request, "task"),
      "qualified recovery " & R.Get (Granted.Request, "recovery_operation"), Status);
   if E.Is_Error (Status) then
      return;
   end if;
   Receipt :=
     (Kind => Rs.Integration_Report, Producer => To_Unbounded_String (Prefix & "outcome"),
      Summary => To_Unbounded_String ("immutable qualified native recovery outcome"),
      Payload => To_Unbounded_String (R.Serialize (Value)),
      Provenance => To_Unbounded_String (R.Get (Granted.Request, "recovery_operation")),
      References => To_Unbounded_String (R.Get (Granted.Request, "task")), others => <>);
   Rs.Add (Item, Change, Receipt, Status);
   if E.Is_Error (Status) then
      return;
   elsif not Deadline_Holds (Granted) then
      Change := Stores.No_Changes;
      Refuse ("recovery authority expired before source outcome could commit", Status);
      return;
   end if;
   Stores.Commit (Item, Change, Status);
   if E.Is_Ok (Status) then
      Payload := To_Unbounded_String (R.Get (Value, "outcome"));
   end if;
exception
   when Constraint_Error | Ada.Directories.Name_Error | Ada.Directories.Use_Error =>
      Payload := Null_Unbounded_String;
      Refuse ("native recovery outcome could not be committed; journal is retained for reconciliation", Status);
end Complete;
