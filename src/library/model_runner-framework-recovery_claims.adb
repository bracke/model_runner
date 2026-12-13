with Ada.Strings.Fixed;
with Jsonlib.Documents;
with Jsonlib.Errors;
with Jsonlib.Parsers;
with Model_Runner.Text;

package body Model_Runner.Framework.Recovery_Claims is
   use Ada.Strings.Unbounded;
   use type Interfaces.Unsigned_64;
   package E renames Model_Runner.Errors;
   package J renames Jsonlib.Documents;
   use type J.Value_Kind;

   function Operation (Text : String) return Boolean
   is (Text'Length in 1 .. 128 and then
       (for all Byte of Text => Byte in 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '-' | '_' | '.'));

   function SHA256 (Text : String) return Boolean
   is (Text'Length = 64 and then (for all Byte of Text => Byte in '0' .. '9' | 'a' .. 'f'));

   function Present (Text : String) return Boolean
   is (Text'Length in 1 .. 4_096 and then (for all Byte of Text => Byte >= ' ' and then Byte /= ASCII.DEL)
       and then Ada.Strings.Fixed.Trim (Text, Ada.Strings.Both) /= "");

   function Operations_Valid (Value : Claim) return Boolean
   is (Operation (To_String (Value.Execution_Operation)) and then Operation (To_String (Value.Integration_Operation))
       and then Operation (To_String (Value.Recovery_Operation))
       and then Value.Execution_Operation /= Value.Integration_Operation
       and then Value.Recovery_Operation /= Value.Execution_Operation
       and then Value.Recovery_Operation /= Value.Integration_Operation);

   function Valid (Value : Claim) return Boolean
   is (Operations_Valid (Value) and then SHA256 (To_String (Value.Preimage_SHA256))
       and then SHA256 (To_String (Value.Failure_SHA256)) and then Present (To_String (Value.Failure_Id))
       and then SHA256 (To_String (Value.Coordinator_Policy)) and then Present (To_String (Value.Lease_Resource))
       and then Present (To_String (Value.Lease_Owner)) and then Value.Fence > 0);

   function JSON (Value : Claim) return String is
      function Q (Text : Unbounded_String) return String
      is (Model_Runner.Text.JSON_Quoted (To_String (Text)));
   begin
      if not Valid (Value) then
         raise Constraint_Error with "incomplete native recovery claim";
      end if;
      return "{""schema_version"":1,""kind"":""qualified-recovery-claim-v1"",""execution_operation"":"
        & Q (Value.Execution_Operation) & ",""integration_operation"":" & Q (Value.Integration_Operation)
        & ",""recovery_operation"":" & Q (Value.Recovery_Operation)
        & ",""preimage_sha256"":" & Q (Value.Preimage_SHA256)
        & ",""failure_id"":" & Q (Value.Failure_Id) & ",""failure_sha256"":" & Q (Value.Failure_SHA256)
        & ",""coordinator_policy"":" & Q (Value.Coordinator_Policy) & ",""lease_resource"":" & Q (Value.Lease_Resource)
        & ",""lease_owner"":" & Q (Value.Lease_Owner) & ",""fence"":"
        & Model_Runner.Text.JSON_Quoted (Ada.Strings.Fixed.Trim (Value.Fence'Image, Ada.Strings.Both)) & "}";
   end JSON;

   procedure Decode (Payload : String; Value : out Claim; Status : out E.Error_Info) is
      Doc : J.Document;
      Error : Jsonlib.Errors.Error_Info;
      Parsed : Claim;

      function Field (Name : String; Kind : J.Value_Kind) return J.Node is
         Node : constant J.Node := J.Member (Doc, J.Root (Doc), Name);
      begin
         if not J.Is_Present (Node) or else J.Kind (Doc, Node) /= Kind then
            raise Constraint_Error;
         end if;
         return Node;
      end Field;

      function Text (Name : String) return Unbounded_String
      is (To_Unbounded_String (J.As_String (Doc, Field (Name, J.String_Value))));
   begin
      Value := (others => <>);
      Jsonlib.Parsers.Parse
        (Payload, Doc, Error, (Max_Depth => 2, Max_Length => 65_536, Duplicates => Jsonlib.Parsers.Refuse_Duplicates));
      if Jsonlib.Errors.Failed (Error) or else J.Kind (Doc, J.Root (Doc)) /= J.Object_Value
        or else J.Length (Doc, J.Root (Doc)) /= 12
      then
         raise Constraint_Error;
      end if;
      if J.As_Integer (Doc, Field ("schema_version", J.Integer_Value)) /= 1
        or else To_String (Text ("kind")) /= "qualified-recovery-claim-v1"
      then
         Status := E.Make (E.Framework_Format_Unsupported);
         return;
      end if;
      Parsed.Execution_Operation := Text ("execution_operation");
      Parsed.Integration_Operation := Text ("integration_operation");
      Parsed.Recovery_Operation := Text ("recovery_operation");
      Parsed.Preimage_SHA256 := Text ("preimage_sha256");
      Parsed.Failure_Id := Text ("failure_id");
      Parsed.Failure_SHA256 := Text ("failure_sha256");
      Parsed.Coordinator_Policy := Text ("coordinator_policy");
      Parsed.Lease_Resource := Text ("lease_resource");
      Parsed.Lease_Owner := Text ("lease_owner");
      declare
         Raw : constant String := To_String (Text ("fence"));
      begin
         Parsed.Fence := Interfaces.Unsigned_64'Value (Raw);
         if Ada.Strings.Fixed.Trim (Parsed.Fence'Image, Ada.Strings.Both) /= Raw then
            raise Constraint_Error;
         end if;
      end;
      if not Valid (Parsed) then
         raise Constraint_Error;
      end if;
      Value := Parsed;
      Status := E.Success;
   exception
      when Constraint_Error =>
         Value := (others => <>);
         Status := E.Make (E.Framework_Integrity_Failed);
         E.Add_Text (Status, "detail", "native recovery claim is incomplete, substituted or noncanonical");
   end Decode;
end Model_Runner.Framework.Recovery_Claims;
