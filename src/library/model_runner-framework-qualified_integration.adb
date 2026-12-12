with Ada.Calendar;
with Ada.Calendar.Conversions;
with Ada.Directories;
with Ada.Strings.Fixed;
with Ada.Streams;
with Ada.Streams.Stream_IO;
with GNAT.SHA256;
with Hostkit.Fs;
with Hostkit.Metadata;
with Jsonlib.Documents;
with Jsonlib.Errors;
with Jsonlib.Parsers;
with Model_Runner.Framework.Configuration_Records;
with Model_Runner.Framework.Headless_Operations;
with Model_Runner.Framework.Files;
with Model_Runner.Framework.Execution;
with Model_Runner.Framework.Repository;
with Model_Runner.Framework.Results;
with Model_Runner.Framework.Schemas;
with Model_Runner.Framework.Tasks;
with Model_Runner.Framework.Workspaces;
with Model_Runner.Text;

package body Model_Runner.Framework.Qualified_Integration is
   use Ada.Strings.Unbounded;
   use type Interfaces.Unsigned_64;
   use type Model_Runner.Errors.Error_Code;
   package E renames Model_Runner.Errors;
   package R renames Model_Runner.Framework.Records;
   package Cfg renames Model_Runner.Framework.Configuration_Records;
   package Ops renames Model_Runner.Framework.Headless_Operations;
   package Rs renames Model_Runner.Framework.Results;
   package J renames Jsonlib.Documents;
   use type J.Value_Kind;
   Prefix : constant String := "model_runner.qualified-integration/1/";

   procedure Refuse (Detail : String; Status : out E.Error_Info) is
   begin
      Status := E.Make (E.Framework_Integration_Refused);
      E.Add_Text (Status, "detail", Detail);
   end Refuse;

   function SHA256 (Text : String) return Boolean is
     (Text'Length = 64 and then (for all C of Text => C in '0' .. '9' | 'a' .. 'f'));

   function Present (Text : String) return Boolean is
     (Text'Length in 1 .. 4_096 and then (for all C of Text => C >= ' ' and then C /= ASCII.DEL)
      and then Ada.Strings.Fixed.Trim (Text, Ada.Strings.Both) /= "");

   function Safe_Absolute (Path : String) return Boolean is
   begin
      if not Present (Path) or else Path (Path'First) /= '/'
        or else Ada.Directories.Full_Name (Path) /= Path
      then
         return False;
      end if;
      for I in Path'Range loop
         if (I = Path'Last or else Path (I + 1) = '/')
           and then Hostkit.Fs.Is_Link (Path (Path'First .. I))
         then
            return False;
         end if;
      end loop;
      return True;
   end Safe_Absolute;

   function Image (Value : Interfaces.Unsigned_64) return String
   is (Ada.Strings.Fixed.Trim (Value'Image, Ada.Strings.Both));

   function Operation_Id (Value : String) return Boolean is
     (Value'Length in 1 .. 128 and then
        (for all C of Value => C in 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '-' | '_' | '.'));

   function Claim_Valid (Value : Claim) return Boolean is
     (Operation_Id (To_String (Value.Execution_Operation))
      and then Operation_Id (To_String (Value.Integration_Operation))
      and then Value.Execution_Operation /= Value.Integration_Operation
      and then SHA256 (To_String (Value.Candidate_Id)) and then Present (To_String (Value.Qualification_Id))
      and then SHA256 (To_String (Value.Qualification_SHA256)) and then SHA256 (To_String (Value.Coordinator_Policy))
      and then Present (To_String (Value.Lease_Resource)) and then Present (To_String (Value.Lease_Owner))
      and then Value.Fence /= 0);

   function Claim_JSON (Value : Claim) return String is
      function Q (Text : Unbounded_String) return String is
        (Model_Runner.Text.JSON_Quoted (To_String (Text)));
   begin
      return "{""schema_version"":1,""kind"":""qualified-integration-claim-v1"",""execution_operation"":"
        & Q (Value.Execution_Operation) & ",""integration_operation"":" & Q (Value.Integration_Operation)
        & ",""candidate_id"":" & Q (Value.Candidate_Id) & ",""qualification_id"":" & Q (Value.Qualification_Id)
        & ",""qualification_sha256"":" & Q (Value.Qualification_SHA256)
        & ",""coordinator_policy"":" & Q (Value.Coordinator_Policy)
        & ",""lease_resource"":" & Q (Value.Lease_Resource) & ",""lease_owner"":" & Q (Value.Lease_Owner)
        & ",""fence"":" & Model_Runner.Text.JSON_Quoted (Image (Value.Fence)) & "}";
   end Claim_JSON;

   procedure Decode_Claim (Payload : String; Value : out Claim; Status : out E.Error_Info) is separate;

   function Wall_Time return Interfaces.Unsigned_64 is
   begin
      return Interfaces.Unsigned_64 (Long_Long_Integer'Max
        (0, Long_Long_Integer (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock))));
   end Wall_Time;

   function Deadline_Holds (Granted : Permit) return Boolean
   is (Granted.Complete and then Wall_Time < Granted.Expires_At);

   function Digest (Value : R.Item) return String is
      Hash : GNAT.SHA256.Context := GNAT.SHA256.Initial_Context;
      procedure Frame (Text : String) is
         Size : Interfaces.Unsigned_64 := Interfaces.Unsigned_64 (Text'Length);
         Header : Ada.Streams.Stream_Element_Array (1 .. 8);
      begin
         for I in reverse Header'Range loop
            Header (I) := Ada.Streams.Stream_Element (Size mod 256);
            Size := Size / 256;
         end loop;
         GNAT.SHA256.Update (Hash, Header);
         GNAT.SHA256.Update (Hash, Text);
      end Frame;
   begin
      Frame ("qualified-integration-request-v1");
      Frame (R.Serialize (Value));
      return GNAT.SHA256.Digest (Hash);
   end Digest;

   procedure Requirement (Item : Stores.Store; Required : out Boolean; Status : out E.Error_Info) is
      Config : R.Item;
   begin
      Required := True;
      Cfg.Read (Item, Config, Status);
      if Status.Code = E.Framework_Not_Found then
         Required := False;
         Status := E.Success;
      elsif E.Is_Ok (Status) then
         Required := R.Schema_Id (Config) = Schemas.Qualified_Configuration_Schema
           or else R.Get (Config, "scalar.work.integrate") = "qualified";
      end if;
   end Requirement;

   procedure Decode_Decision
     (Payload, Request_SHA256, Issuer : String; Now : Interfaces.Unsigned_64;
      Value : out Decision; Status : out E.Error_Info) is separate;

   --  Reconstruct exact native facts; never compare a context-manifest print
   --  with the headless request's different source/configuration domains.
   procedure Native_Request
     (Item : Stores.Store; Value : Claim; Bound : out R.Item; Candidate : out Candidates.Descriptor;
      Status : out E.Error_Info) is separate;

   function Journal_Producer_Supported (Value : Rs.Result) return Boolean is
      Producer : constant String := To_String (Value.Producer);
   begin
      return Ada.Strings.Fixed.Index (Producer, "model_runner.qualified-integration/") /= 1
        or else Producer = Prefix & "intent" or else Producer = Prefix & "authorized";
   end Journal_Producer_Supported;

   procedure Find
     (Item : Stores.Store; Stage, Operation : String; Value : out R.Item;
      Found : out Boolean; Status : out E.Error_Info) is
      Names : constant Name_Lists.Vector := Stores.Names (Item, Results_Area);
      Receipt : Rs.Result;
      Next : R.Item;

      function Receipt_Valid return Boolean is
        (Length (Receipt.Retired) = 0 and then Rs.Identifier_Of (Receipt) = To_String (Receipt.Id)
         and then R.Schema_Id (Next) = "model_runner.qualified-integration-request"
         and then R.Schema_Version (Next) = 1 and then R.Revision (Next) = 1
         and then R.Entity_Id (Next) = Operation and then R.Get (Next, "integration_operation") = Operation
         and then R.Get (Next, "task") = To_String (Receipt.References)
         and then (not Found or else R.Serialize (Next) = R.Serialize (Value)));
   begin
      Found := False;
      Status := E.Success;
      if Natural (Names.Length) > Ops.Maximum_Operation_Results then
         Refuse ("qualified integration history exceeds its complete inventory bound", Status);
         return;
      end if;
      for Name of Names loop
         Rs.Read (Item, Name, Receipt, Status);
         if E.Is_Error (Status) then
            return;
         elsif not Journal_Producer_Supported (Receipt) then
            Status := E.Make (E.Framework_Format_Unsupported);
            E.Add_Text (Status, "detail", "unsupported qualified integration journal producer");
            return;
         end if;
         if To_String (Receipt.Producer) = Prefix & Stage and then To_String (Receipt.Provenance) = Operation then
            R.Parse (To_String (Receipt.Payload), "qualified integration receipt", Next, Status);
            if E.Is_Error (Status) then
               return;
            elsif not Receipt_Valid then
               Refuse ("qualified integration has conflicting or retired journal evidence", Status);
               return;
            end if;
            Value := Next;
            Found := True;
         end if;
      end loop;
   end Find;

   procedure Keep
     (Item : in out Stores.Store; Stage : String; Value : R.Item; Status : out E.Error_Info) is
      Change : Stores.Transaction;
      Receipt : Rs.Result :=
        (Kind => Rs.Analysis, Producer => To_Unbounded_String (Prefix & Stage),
         Summary => To_Unbounded_String ("qualified integration " & Stage),
         Payload => To_Unbounded_String (R.Serialize (Value)),
         Provenance => To_Unbounded_String (R.Get (Value, "integration_operation")),
         References => To_Unbounded_String (R.Get (Value, "task")), others => <>);
   begin
      Rs.Add (Item, Change, Receipt, Status);
      if E.Is_Ok (Status) then
         Stores.Commit (Item, Change, Status);
      end if;
   end Keep;

   procedure Fence_Check (Item : Stores.Store; Bound : R.Item; Status : out E.Error_Info) is separate;

   procedure Program_Digest (Path : String; Hash : out Unbounded_String; Status : out E.Error_Info) is separate;

   procedure Ask
     (Item : Stores.Store; Bound : R.Item; Candidate : Candidates.Descriptor;
      Payload : out Unbounded_String; Status : out E.Error_Info) is separate;

   procedure Authorize
     (Item : in out Stores.Store; Value : Claim; Granted : out Permit; Status : out E.Error_Info) is separate;

   procedure Check
     (Item : Stores.Store; Workspace_Id : String; Granted : Permit;
      Source : out Unbounded_String; Status : out E.Error_Info) is
      Required, Found : Boolean;
      Recorded, Fresh : R.Item;
      Candidate : Candidates.Descriptor;
      Value : Claim;
      Reply : Decision;
      Payload : Unbounded_String;
      procedure Check_Current is
      begin
         Native_Request (Item, Value, Fresh, Candidate, Status);
         if E.Is_Error (Status) then
            return;
         elsif R.Serialize (Fresh) /= R.Serialize (Granted.Request)
           or else Candidates.Encoded (Candidate) /= Candidates.Encoded (Granted.Candidate)
         then
            Refuse ("native source, policy or execution changed after independent authorization", Status);
            return;
         end if;
      end Check_Current;

      procedure Check_Retained is
      begin
         Find (Item, "authorized", To_String (Value.Integration_Operation), Recorded, Found, Status);
         if E.Is_Error (Status) then
            return;
         elsif not Found or else R.Get (Recorded, "authorization_reply") /= To_String (Granted.Reply) then
            Refuse ("independent integration authorization is not retained in the native journal", Status);
            return;
         end if;
         R.Remove (Recorded, "authorization_reply");
         if R.Serialize (Recorded) /= R.Serialize (Fresh) then
            Refuse ("retained authorization binds a different native request", Status);
            return;
         end if;
         Fence_Check (Item, Fresh, Status);
         if E.Is_Ok (Status) then
            Decode_Decision
              (To_String (Granted.Reply), Digest (Fresh), R.Get (Fresh, "issuer"), Wall_Time, Reply, Status);
         end if;
         if E.Is_Error (Status) then
            return;
         end if;
      end Check_Retained;

      procedure Check_Live is
      begin
         --  An old permit does not override a revoked grant or lost coordinator
         --  lease. The authority must check live facts before replaying its reply.
         Ask (Item, Fresh, Candidate, Payload, Status);
         if E.Is_Error (Status) then
            return;
         elsif Payload /= Granted.Reply then
            Refuse ("independent authority no longer confirms the retained exact integration decision", Status);
            return;
         end if;
         Native_Request (Item, Value, Recorded, Candidate, Status);
         if E.Is_Error (Status) then
            return;
         elsif R.Serialize (Recorded) /= R.Serialize (Fresh)
           or else Wall_Time < Reply.Issued_At or else Wall_Time >= Reply.Expires_At
         then
            Refuse ("native evidence or authorization validity changed during the final authority check", Status);
            return;
         end if;
      end Check_Live;

   begin
      Source := Null_Unbounded_String;
      Requirement (Item, Required, Status);
      if E.Is_Error (Status) then
         return;
      elsif not Required then
         if Granted.Complete then
            Refuse ("a qualified permit cannot be used after removing its governing policy", Status);
         end if;
         return;
      elsif not Deadline_Holds (Granted)
        or else R.Get (Granted.Request, "workspace") /= Workspace_Id
      then
         Refuse ("this project requires an exact, unexpired independent integration authorization", Status);
         return;
      end if;
      Value :=
        (Execution_Operation => To_Unbounded_String (R.Get (Granted.Request, "execution_operation")),
         Integration_Operation => To_Unbounded_String (R.Get (Granted.Request, "integration_operation")),
         Candidate_Id => To_Unbounded_String (R.Get (Granted.Request, "candidate")),
         Qualification_Id => To_Unbounded_String (R.Get (Granted.Request, "qualification")),
         Qualification_SHA256 => To_Unbounded_String (R.Get (Granted.Request, "qualification_sha256")),
         Coordinator_Policy => To_Unbounded_String (R.Get (Granted.Request, "coordinator_policy")),
         Lease_Resource => To_Unbounded_String (R.Get (Granted.Request, "lease_resource")),
         Lease_Owner => To_Unbounded_String (R.Get (Granted.Request, "lease_owner")),
         Fence => Interfaces.Unsigned_64'Value (R.Get (Granted.Request, "fence")));
      Check_Current;
      if E.Is_Error (Status) then
         return;
      end if;
      Check_Retained;
      if E.Is_Error (Status) then
         return;
      end if;
      Check_Live;
      if E.Is_Error (Status) then
         return;
      end if;
      if E.Is_Ok (Status) then
         Source := To_Unbounded_String (Candidates.Source_Root (Item, Candidate));
      end if;
   end Check;
end Model_Runner.Framework.Qualified_Integration;
