separate (Model_Runner.Framework.Qualified_Integration)
procedure Decode_Decision
  (Payload, Request_SHA256, Issuer : String; Now : Interfaces.Unsigned_64;
   Value : out Decision; Status : out E.Error_Info)
is
   Parsed : Authority_Contracts.Decision;
begin
   Value := (others => <>);
   Authority_Contracts.Decode_Decision
     (Authority_Contracts.Integration, Payload, Request_SHA256, Issuer, Now, Parsed, Status);
   if E.Is_Ok (Status) then
      Value := (Authorization_Id => Parsed.Authorization_Id, Issued_At => Parsed.Issued_At,
                Expires_At => Parsed.Expires_At);
   end if;
end Decode_Decision;
