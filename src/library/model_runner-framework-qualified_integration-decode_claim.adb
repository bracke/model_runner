separate (Model_Runner.Framework.Qualified_Integration)
procedure Decode_Claim (Payload : String; Value : out Claim; Status : out E.Error_Info) is
   Doc : J.Document;
   Error : Jsonlib.Errors.Error_Info;
   Result : Claim;

   function Text (Name : String) return Unbounded_String is
      Node : constant J.Node := J.Member (Doc, J.Root (Doc), Name);
   begin
      if not J.Is_Present (Node) or else J.Kind (Doc, Node) /= J.String_Value then
         raise Constraint_Error;
      end if;
      return To_Unbounded_String (J.As_String (Doc, Node));
   end Text;
begin
   Value := (others => <>);
   Jsonlib.Parsers.Parse
     (Payload, Doc, Error, (Max_Depth => 2, Max_Length => 65_536, Duplicates => Jsonlib.Parsers.Refuse_Duplicates));
   if Jsonlib.Errors.Failed (Error) or else J.Kind (Doc, J.Root (Doc)) /= J.Object_Value
     or else J.Length (Doc, J.Root (Doc)) /= 11
   then
      raise Constraint_Error;
   end if;
   declare
      Version : constant J.Node := J.Member (Doc, J.Root (Doc), "schema_version");
   begin
      if not J.Is_Present (Version) or else J.Kind (Doc, Version) /= J.Integer_Value then
         raise Constraint_Error;
      elsif J.As_Integer (Doc, Version) /= 1 or else To_String (Text ("kind")) /= "qualified-integration-claim-v1" then
         Status := E.Make (E.Framework_Format_Unsupported);
         return;
      end if;
   end;
   Result.Execution_Operation := Text ("execution_operation");
   Result.Integration_Operation := Text ("integration_operation");
   Result.Candidate_Id := Text ("candidate_id");
   Result.Qualification_Id := Text ("qualification_id");
   Result.Qualification_SHA256 := Text ("qualification_sha256");
   Result.Coordinator_Policy := Text ("coordinator_policy");
   Result.Lease_Resource := Text ("lease_resource");
   Result.Lease_Owner := Text ("lease_owner");
   declare
      Raw : constant String := To_String (Text ("fence"));
   begin
      Result.Fence := Interfaces.Unsigned_64'Value (Raw);
      if Image (Result.Fence) /= Raw then
         raise Constraint_Error;
      end if;
   end;
   if not Claim_Valid (Result) then
      raise Constraint_Error;
   end if;
   Value := Result;
   Status := E.Success;
exception
   when Constraint_Error =>
      Status := E.Make (E.Framework_Integrity_Failed);
      E.Add_Text (Status, "detail", "qualified integration caller claim is incomplete or malformed");
end Decode_Claim;
