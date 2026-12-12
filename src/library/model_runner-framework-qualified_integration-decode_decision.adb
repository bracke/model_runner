separate (Model_Runner.Framework.Qualified_Integration)
procedure Decode_Decision
  (Payload, Request_SHA256, Issuer : String; Now : Interfaces.Unsigned_64;
   Value : out Decision; Status : out E.Error_Info)
is
   Doc : J.Document;
   Error : Jsonlib.Errors.Error_Info;
   Result : Decision;

   function Text (Name : String) return String is
      Node : constant J.Node := J.Member (Doc, J.Root (Doc), Name);
   begin
      if not J.Is_Present (Node) or else J.Kind (Doc, Node) /= J.String_Value then
         raise Constraint_Error;
      end if;
      return J.As_String (Doc, Node);
   end Text;

   function Number (Name : String) return Interfaces.Unsigned_64 is
      Raw : constant String := Text (Name);
      Parsed : constant Interfaces.Unsigned_64 := Interfaces.Unsigned_64'Value (Raw);
   begin
      if Image (Parsed) /= Raw then
         raise Constraint_Error;
      end if;
      return Parsed;
   end Number;

   function Shape_Valid return Boolean is
     (not Jsonlib.Errors.Failed (Error) and then J.Kind (Doc, J.Root (Doc)) = J.Object_Value
      and then J.Length (Doc, J.Root (Doc)) = 8 and then SHA256 (Request_SHA256) and then Present (Issuer));

   procedure Check_Header is
      Version : constant J.Node := J.Member (Doc, J.Root (Doc), "schema_version");
   begin
      Status := E.Success;
      if not J.Is_Present (Version) or else J.Kind (Doc, Version) /= J.Integer_Value then
         raise Constraint_Error;
      elsif J.As_Integer (Doc, Version) /= 1 or else Text ("kind") /= "qualified-integration-authorization-v1" then
         Status := E.Make (E.Framework_Format_Unsupported);
         E.Add_Text (Status, "detail", "unsupported qualified integration authority contract");
      end if;
   end Check_Header;

   function Binding_Valid return Boolean is
     (Text ("request_sha256") = Request_SHA256 and then Text ("issuer") = Issuer
      and then SHA256 (To_String (Result.Authorization_Id))
      and then Result.Issued_At > 0 and then Result.Issued_At <= Now and then Result.Expires_At > Now
      and then Result.Expires_At > Result.Issued_At and then Result.Expires_At - Result.Issued_At <= 300);
begin
   Value := (others => <>);
   Jsonlib.Parsers.Parse
     (Payload, Doc, Error, (Max_Depth => 2, Max_Length => 16_384, Duplicates => Jsonlib.Parsers.Refuse_Duplicates));
   if not Shape_Valid then
      raise Constraint_Error;
   end if;
   Check_Header;
   if E.Is_Error (Status) then
      return;
   end if;
   Result.Authorization_Id := To_Unbounded_String (Text ("authorization_id"));
   Result.Issued_At := Number ("issued_at");
   Result.Expires_At := Number ("expires_at");
   if not Binding_Valid then
      raise Constraint_Error;
   elsif Text ("decision") = "refused" then
      Refuse ("independent authority did not authorize this exact integration", Status);
      return;
   elsif Text ("decision") /= "authorized" then
      Status := E.Make (E.Framework_Format_Unsupported);
      E.Add_Text (Status, "detail", "unsupported qualified integration authority decision state");
      return;
   end if;
   Value := Result;
   Status := E.Success;
exception
   when Constraint_Error =>
      Status := E.Make (E.Framework_Integrity_Failed);
      E.Add_Text (Status, "detail", "qualified integration authority reply is incomplete, stale or mismatched");
end Decode_Decision;
