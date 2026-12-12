separate (Model_Runner.Framework.Qualified_Integration)
procedure Authorize
  (Item : in out Stores.Store; Value : Claim; Granted : out Permit; Status : out E.Error_Info)
is
   Bound, Previous, Fresh : R.Item;
   Candidate, Rechecked : Candidates.Descriptor;
   Found, Had_Authorization : Boolean;
   Previous_Authorization : R.Item;
   Reply : Decision;
   Payload : Unbounded_String;
   procedure Prepare_Intent is
   begin
      Find (Item, "intent", To_String (Value.Integration_Operation), Previous, Found, Status);
      if E.Is_Error (Status) then
         return;
      elsif Found and then R.Serialize (Previous) /= R.Serialize (Bound) then
         Refuse ("integration operation is already bound to different exact evidence", Status);
         return;
      end if;
      Fence_Check (Item, Bound, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Find (Item, "authorized", To_String (Value.Integration_Operation), Previous_Authorization,
            Had_Authorization, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      if not Found then
         Keep (Item, "intent", Bound, Status);
         if E.Is_Error (Status) then
            return;
         end if;
      end if;
   end Prepare_Intent;

begin
   Granted := No_Permit;
   Native_Request (Item, Value, Bound, Candidate, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   Prepare_Intent;
   if E.Is_Error (Status) then
      return;
   end if;
   Ask (Item, Bound, Candidate, Payload, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   Decode_Decision (To_String (Payload), Digest (Bound), R.Get (Bound, "issuer"), Wall_Time, Reply, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   Native_Request (Item, Value, Fresh, Rechecked, Status);
   if E.Is_Error (Status) then
      return;
   elsif R.Serialize (Fresh) /= R.Serialize (Bound)
     or else Candidates.Encoded (Candidate) /= Candidates.Encoded (Rechecked)
   then
      Refuse ("native evidence changed during independent authorization", Status);
      return;
   end if;
   Fence_Check (Item, Bound, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   R.Set (Fresh, "authorization_reply", To_String (Payload));
   if Had_Authorization and then R.Serialize (Previous_Authorization) /= R.Serialize (Fresh) then
      Refuse ("independent authority changed the immutable decision for this integration operation", Status);
      return;
   elsif not Had_Authorization then
      Keep (Item, "authorized", Fresh, Status);
   end if;
   if E.Is_Ok (Status) then
      Granted := (Request => Bound, Candidate => Candidate, Reply => Payload, Expires_At => Reply.Expires_At,
                  Complete => True);
   end if;
exception
   when Constraint_Error | Ada.Directories.Name_Error | Ada.Directories.Use_Error =>
      Granted := No_Permit;
      Refuse ("independent integration authority configuration or exchange is unavailable", Status);
end Authorize;
