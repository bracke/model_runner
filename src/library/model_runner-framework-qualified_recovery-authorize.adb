separate (Model_Runner.Framework.Qualified_Recovery)
procedure Authorize
  (Item : in out Stores.Store; Value : Recovery_Claims.Claim; Granted : out Permit; Status : out E.Error_Info)
is
   Bound, Previous, Fresh, Previous_Authorization : R.Item;
   Candidate, Rechecked : Candidates.Descriptor;
   Originals, Rechecked_Originals : IP.Descriptor;
   Found, Had_Authorization : Boolean;
   Reply : AC.Decision;
   Payload : Unbounded_String;

   function Native_Facts_Unchanged return Boolean
   is (R.Serialize (Fresh) = R.Serialize (Bound)
       and then Candidates.Encoded (Candidate) = Candidates.Encoded (Rechecked)
       and then IP.Encoded (Originals) = IP.Encoded (Rechecked_Originals)
       and then Wall_Time >= Reply.Issued_At and then Wall_Time < Reply.Expires_At);

   procedure Prepare_Intent is
   begin
      Find (Item, "intent", To_String (Value.Recovery_Operation), Previous, Found, Status);
      if E.Is_Error (Status) then
         return;
      elsif Found and then R.Serialize (Previous) /= R.Serialize (Bound) then
         Refuse ("recovery operation is already bound to different exact evidence", Status);
         return;
      end if;
      Fence_Check (Item, Bound, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Find (Item, "authorized", To_String (Value.Recovery_Operation), Previous_Authorization,
            Had_Authorization, Status);
      if E.Is_Ok (Status) and then not Found then
         Keep (Item, "intent", Bound, Status);
      end if;
   end Prepare_Intent;
begin
   Granted := No_Permit;
   Native_Request (Item, Value, Bound, Candidate, Originals, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   Prepare_Intent;
   if E.Is_Error (Status) then
      return;
   end if;
   --  This process exchange runs outside every record transaction. The authority owns failure evidence,
   --  the separate rollback grant, exact project recovery resource, current policy and live fenced lease.
   Ask (Item, Bound, Candidate, Originals, Payload, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   AC.Decode_Decision
     (AC.Recovery, To_String (Payload), AC.Request_SHA256 (AC.Recovery, Bound),
      R.Get (Bound, "issuer"), Wall_Time, Reply, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   Native_Request (Item, Value, Fresh, Rechecked, Rechecked_Originals, Status);
   if E.Is_Error (Status) then
      return;
   elsif not Native_Facts_Unchanged then
      Refuse ("native evidence or deadline changed during independent recovery authorization", Status);
      return;
   end if;
   Fence_Check (Item, Bound, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   R.Set (Fresh, "authorization_reply", To_String (Payload));
   if Had_Authorization and then R.Serialize (Previous_Authorization) /= R.Serialize (Fresh) then
      Refuse ("independent authority changed this recovery operation's immutable decision", Status);
      return;
   elsif not Had_Authorization then
      Keep (Item, "authorized", Fresh, Status);
   end if;
   if E.Is_Ok (Status) then
      Granted := (Request => Bound, Claim => Value, Candidate => Candidate, Originals => Originals,
                  Reply => Payload, Expires_At => Reply.Expires_At, Complete => True, Prepared => False);
   end if;
exception
   when Constraint_Error | Ada.Directories.Name_Error | Ada.Directories.Use_Error =>
      Granted := No_Permit;
      Refuse ("independent recovery authority configuration or native evidence is unavailable", Status);
end Authorize;
