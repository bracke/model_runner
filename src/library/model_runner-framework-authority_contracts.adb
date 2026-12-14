with Ada.Streams;
with Ada.Strings.Fixed;
with GNAT.SHA256;
with Jsonlib.Documents;
with Jsonlib.Errors;
with Jsonlib.Parsers;
with Model_Runner.Text;

package body Model_Runner.Framework.Authority_Contracts is
   use Ada.Strings.Unbounded;
   use type Interfaces.Unsigned_64;
   package E renames Model_Runner.Errors;
   package R renames Records;
   package J renames Jsonlib.Documents;
   use type J.Value_Kind;

   function Name (Contract : Contract_Kind) return String
   is (case Contract is when Integration => "integration", when Recovery => "recovery");

   function Request_Kind (Contract : Contract_Kind) return String
   is ("qualified-" & Name (Contract) & "-request-v" & (if Contract = Integration then "2" else "1"));

   function Request_Kind (Contract : Contract_Kind; Version : Positive) return String
   is ("qualified-" & Name (Contract) & "-request-v"
       & Ada.Strings.Fixed.Trim (Version'Image, Ada.Strings.Both));

   function SHA256 (Text : String) return Boolean
   is (Text'Length = 64 and then (for all Byte of Text => Byte in '0' .. '9' | 'a' .. 'f'));

   function Present (Text : String) return Boolean
   is (Text'Length in 1 .. 4_096 and then (for all Byte of Text => Byte >= ' ' and then Byte /= ASCII.DEL)
       and then Ada.Strings.Fixed.Trim (Text, Ada.Strings.Both) /= "");

   function Image (Value : Interfaces.Unsigned_64) return String
   is (Ada.Strings.Fixed.Trim (Value'Image, Ada.Strings.Both));

   function Members_Present (Contract : Contract_Kind; Binding : R.Item) return Boolean is
      Required : constant Name_Lists.Vector :=
        (if Contract = Integration then
           ["baseline", "candidate", "coordinator_policy", "execution_operation", "execution_policy", "fence",
            "generation", "integration_operation", "invocation", "issuer", "lease_owner", "lease_resource",
            "project", "project_directory", "qualification", "qualification_sha256", "task", "task_revision",
            "verifier_sha256", "workspace", "workspace_directory"]
         else
           ["integration_request", "integration_request_sha256", "integration_outcome_sha256", "preimage_sha256",
            "integrated_source", "failure_id", "failure_sha256", "recovery_operation", "coordinator_policy",
            "lease_resource", "lease_owner", "fence", "project", "project_directory", "task", "task_revision",
            "generation", "workspace", "invocation", "execution_operation", "integration_operation", "issuer",
            "verifier_sha256", "configuration"]);
   begin
      return (for all Name of Required => R.Has (Binding, Name));
   end Members_Present;

   function Version_Supported (Contract : Contract_Kind; Version : Positive) return Boolean
   is (if Contract = Recovery then Version = 1 else Version in 1 .. 2);

   function Source_Field_Valid (Contract : Contract_Kind; Binding : R.Item) return Boolean
   is (Contract /= Integration or else R.Schema_Version (Binding) /= 2
       or else SHA256 (R.Get (Binding, "original_source_sha256")));

   procedure Check_Request (Contract : Contract_Kind; Binding : R.Item) is
      Key : constant String := (if Contract = Integration then "integration_operation" else "recovery_operation");
      Version : constant Positive := R.Schema_Version (Binding);
      Count : constant Positive := (if Contract = Recovery then 24 elsif Version = 1 then 21 else 22);
   begin
      if R.Schema_Id (Binding) /= "model_runner.qualified-" & Name (Contract) & "-request"
        or else not Version_Supported (Contract, Version)
        or else R.Revision (Binding) /= 1 or else R.Field_Count (Binding) /= Count
        or else not Members_Present (Contract, Binding)
        or else not Source_Field_Valid (Contract, Binding)
        or else R.Get (Binding, Key) = "" or else R.Entity_Id (Binding) /= R.Get (Binding, Key)
        or else R.Serialize (Binding)'Length > 262_144
      then
         raise Constraint_Error with "unsupported or unbounded native authority request";
      end if;
   end Check_Request;

   function Request_Binding_Valid
     (Contract : Contract_Kind; Binding : R.Item; Retained_Authorization : Boolean := False) return Boolean
   is
      Plain : R.Item := Binding;
   begin
      if Retained_Authorization then
         if R.Get (Plain, "authorization_reply") = "" then
            return False;
         end if;
         R.Remove (Plain, "authorization_reply");
      end if;
      Check_Request (Contract, Plain);
      return True;
   exception
      when Constraint_Error => return False;
   end Request_Binding_Valid;

   function Request_SHA256 (Contract : Contract_Kind; Binding : R.Item) return String is
      Hash : GNAT.SHA256.Context := GNAT.SHA256.Initial_Context;
      procedure Frame (Text : String) is
         Size : Interfaces.Unsigned_64 := Interfaces.Unsigned_64 (Text'Length);
         Header : Ada.Streams.Stream_Element_Array (1 .. 8);
      begin
         for Index in reverse Header'Range loop
            Header (Index) := Ada.Streams.Stream_Element (Size mod 256);
            Size := Size / 256;
         end loop;
         GNAT.SHA256.Update (Hash, Header);
         GNAT.SHA256.Update (Hash, Text);
      end Frame;
   begin
      Check_Request (Contract, Binding);
      Frame (Request_Kind (Contract, R.Schema_Version (Binding)));
      Frame (R.Serialize (Binding));
      return GNAT.SHA256.Digest (Hash);
   end Request_SHA256;

   function Encode_Request (Contract : Contract_Kind; Binding : R.Item) return String is
      function Q (Text : String) return String renames Model_Runner.Text.JSON_Quoted;
      Output : Unbounded_String := To_Unbounded_String
        ("{""schema_version"":" & Image (Interfaces.Unsigned_64 (R.Schema_Version (Binding)))
         & ",""kind"":" & Q (Request_Kind (Contract, R.Schema_Version (Binding)))
         & ",""request_sha256"":" & Q (Request_SHA256 (Contract, Binding)) & ",""binding"":{");
   begin
      for Index in 1 .. R.Field_Count (Binding) loop
         Append (Output, (if Index = 1 then "" else ",") & Q (R.Field_Name (Binding, Index)) & ':'
                 & Q (R.Field_Value (Binding, Index)));
      end loop;
      Append (Output, "}}");
      if Length (Output) > (if Contract = Integration then 98_304 else 524_288) then
         raise Constraint_Error with "native authority envelope exceeds its complete-evidence bound";
      end if;
      return To_String (Output);
   end Encode_Request;

   procedure Decode_Historical_Decision
     (Contract : Contract_Kind; Payload, Request_SHA256, Issuer : String;
      Value : out Decision; Status : out E.Error_Info)
   is
      Doc : J.Document;
      Error : Jsonlib.Errors.Error_Info;
      Issued : Interfaces.Unsigned_64;
      Node : J.Node;
   begin
      Value := (others => <>);
      Jsonlib.Parsers.Parse
        (Payload, Doc, Error, (Max_Depth => 2, Max_Length => 16_384, Duplicates => Jsonlib.Parsers.Refuse_Duplicates));
      if Jsonlib.Errors.Failed (Error) or else J.Kind (Doc, J.Root (Doc)) /= J.Object_Value then
         raise Constraint_Error;
      end if;
      Node := J.Member (Doc, J.Root (Doc), "issued_at");
      if not J.Is_Present (Node) or else J.Kind (Doc, Node) /= J.String_Value then
         raise Constraint_Error;
      end if;
      Issued := Interfaces.Unsigned_64'Value (J.As_String (Doc, Node));
      Decode_Decision (Contract, Payload, Request_SHA256, Issuer, Issued, Value, Status);
   exception
      when Constraint_Error =>
         Value := (others => <>);
         Status := E.Make (E.Framework_Integrity_Failed);
         E.Add_Text (Status, "detail", "historical authority reply is incomplete or noncanonical");
   end Decode_Historical_Decision;

   procedure Decode_Decision
     (Contract : Contract_Kind; Payload, Request_SHA256, Issuer : String; Now : Interfaces.Unsigned_64;
      Value : out Decision; Status : out E.Error_Info)
   is
      Doc : J.Document;
      Error : Jsonlib.Errors.Error_Info;
      Parsed : Decision;

      function Text (Field : String) return String is
         Node : constant J.Node := J.Member (Doc, J.Root (Doc), Field);
      begin
         if not J.Is_Present (Node) or else J.Kind (Doc, Node) /= J.String_Value then
            raise Constraint_Error;
         end if;
         return J.As_String (Doc, Node);
      end Text;

      function Number (Field : String) return Interfaces.Unsigned_64 is
         Raw : constant String := Text (Field);
         Parsed_Number : constant Interfaces.Unsigned_64 := Interfaces.Unsigned_64'Value (Raw);
      begin
         if Image (Parsed_Number) /= Raw then
            raise Constraint_Error;
         end if;
         return Parsed_Number;
      end Number;

      function Shape_Valid return Boolean
      is (not Jsonlib.Errors.Failed (Error) and then J.Kind (Doc, J.Root (Doc)) = J.Object_Value
          and then J.Length (Doc, J.Root (Doc)) = 8 and then SHA256 (Request_SHA256) and then Present (Issuer));

      procedure Check_Header is
         Version : constant J.Node := J.Member (Doc, J.Root (Doc), "schema_version");
      begin
         Status := E.Success;
         if not J.Is_Present (Version) or else J.Kind (Doc, Version) /= J.Integer_Value then
            raise Constraint_Error;
         elsif J.As_Integer (Doc, Version) /= 1
           or else Text ("kind") /= "qualified-" & Name (Contract) & "-authorization-v1"
         then
            Status := E.Make (E.Framework_Format_Unsupported);
            E.Add_Text (Status, "detail", "unsupported qualified " & Name (Contract) & " authority contract");
         end if;
      end Check_Header;

      function Binding_Valid return Boolean
      is (Text ("request_sha256") = Request_SHA256 and then Text ("issuer") = Issuer
          and then SHA256 (To_String (Parsed.Authorization_Id))
          and then Parsed.Issued_At > 0 and then Parsed.Issued_At <= Now and then Parsed.Expires_At > Now
          and then Parsed.Expires_At > Parsed.Issued_At and then Parsed.Expires_At - Parsed.Issued_At <= 300);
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
      Parsed.Authorization_Id := To_Unbounded_String (Text ("authorization_id"));
      Parsed.Issued_At := Number ("issued_at");
      Parsed.Expires_At := Number ("expires_at");
      if not Binding_Valid then
         raise Constraint_Error;
      elsif Text ("decision") = "refused" then
         Status := E.Make (E.Framework_Integration_Refused);
         E.Add_Text (Status, "detail", "independent authority did not authorize this exact " & Name (Contract));
         return;
      elsif Text ("decision") /= "authorized" then
         Status := E.Make (E.Framework_Format_Unsupported);
         E.Add_Text (Status, "detail", "unsupported qualified " & Name (Contract) & " authority decision state");
         return;
      end if;
      Value := Parsed;
      Status := E.Success;
   exception
      when Constraint_Error =>
         Status := E.Make (E.Framework_Integrity_Failed);
         E.Add_Text (Status, "detail", "qualified " & Name (Contract)
                     & " authority reply is incomplete, stale or mismatched");
   end Decode_Decision;
end Model_Runner.Framework.Authority_Contracts;
