with Ada.Calendar;
with Ada.Calendar.Conversions;
with Ada.Directories;
with Ada.Strings.Fixed;
with GNAT.SHA256;
with Hostkit.Fs;
with Hostkit.Metadata;
with Jsonlib.Documents;
with Jsonlib.Errors;
with Jsonlib.Parsers;
with Model_Runner.Framework.Authority_Contracts;
with Model_Runner.Framework.Authority_Exchange;
with Model_Runner.Framework.Configuration_Records;
with Model_Runner.Framework.Headless_Operations;
with Model_Runner.Framework.Qualified_Integration;
with Model_Runner.Framework.Results;
with Model_Runner.Framework.Schemas;
with Model_Runner.Framework.Tasks;
with Model_Runner.Framework.Transitions;
with Model_Runner.Framework.Verification;
with Model_Runner.Framework.Repository;
with Model_Runner.Framework.Work;
with Model_Runner.Framework.Workspaces;
with Model_Runner.Text;

package body Model_Runner.Framework.Qualified_Recovery is
   use Ada.Strings.Unbounded;
   use type Interfaces.Unsigned_64;
   package E renames Model_Runner.Errors;
   package R renames Records;
   package AC renames Authority_Contracts;
   package IP renames Integration_Preimages;
   package Rs renames Results;
   use type Rs.Result_Kind;
   package J renames Jsonlib.Documents;
   use type J.Value_Kind;
   Prefix : constant String := "model_runner.qualified-recovery/1/";
   Outcome_Schema : constant String := "model_runner.qualified-recovery-outcome";

   procedure Refuse (Detail : String; Status : out E.Error_Info) is
   begin
      Status := E.Make (E.Framework_Integration_Refused);
      E.Add_Text (Status, "detail", Detail);
   end Refuse;

   function Image (Value : Interfaces.Unsigned_64) return String
   is (Ada.Strings.Fixed.Trim (Value'Image, Ada.Strings.Both));

   function Wall_Time return Interfaces.Unsigned_64
   is (Interfaces.Unsigned_64 (Long_Long_Integer'Max
       (0, Long_Long_Integer (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock)))));

   function Deadline_Holds (Granted : Permit) return Boolean
   is (Granted.Complete and then Wall_Time < Granted.Expires_At);

   function Authorized_Request (Granted : Permit) return String
   is (if Granted.Complete then R.Serialize (Granted.Request) else "");

   function Claim_Matches_Request (Value : Recovery_Claims.Claim; Bound : R.Item) return Boolean
   is (To_String (Value.Execution_Operation) = R.Get (Bound, "execution_operation")
       and then To_String (Value.Integration_Operation) = R.Get (Bound, "integration_operation")
       and then To_String (Value.Recovery_Operation) = R.Get (Bound, "recovery_operation")
       and then To_String (Value.Preimage_SHA256) = R.Get (Bound, "preimage_sha256")
       and then To_String (Value.Failure_Id) = R.Get (Bound, "failure_id")
       and then To_String (Value.Failure_SHA256) = R.Get (Bound, "failure_sha256")
       and then To_String (Value.Coordinator_Policy) = R.Get (Bound, "coordinator_policy")
       and then To_String (Value.Lease_Resource) = R.Get (Bound, "lease_resource")
       and then To_String (Value.Lease_Owner) = R.Get (Bound, "lease_owner")
       and then Image (Value.Fence) = R.Get (Bound, "fence"));

   function Is_Prepared (Granted : Permit) return Boolean
   is (Granted.Prepared and then Deadline_Holds (Granted));

   function Producer_Supported (Value : Rs.Result) return Boolean is
      Name : constant String := To_String (Value.Producer);
   begin
      return Ada.Strings.Fixed.Index (Name, "model_runner.qualified-recovery/") /= 1
        or else Name in Prefix & "preimage" | Prefix & "intent" | Prefix & "authorized" | Prefix & "prepared"
          | Prefix & "journal" | Prefix & "outcome" | Prefix & "failure";
   end Producer_Supported;

   procedure Find
     (Item : Stores.Store; Stage, Operation : String; Value : out R.Item;
      Found : out Boolean; Status : out E.Error_Info)
   is
      Names : constant Name_Lists.Vector := Stores.Names (Item, Results_Area);
      Receipt : Rs.Result;
      Next : R.Item;
      function Valid return Boolean
      is (Length (Receipt.Retired) = 0 and then Rs.Identifier_Of (Receipt) = To_String (Receipt.Id)
          and then R.Schema_Id (Next) = "model_runner.qualified-recovery-request"
          and then R.Schema_Version (Next) = 1 and then R.Revision (Next) = 1
          and then R.Entity_Id (Next) = Operation and then R.Get (Next, "recovery_operation") = Operation
          and then R.Get (Next, "task") = To_String (Receipt.References)
          and then R.Field_Count (Next) = (if Stage = "intent" then 24 else 25)
          and then (not Found or else R.Serialize (Next) = R.Serialize (Value)));
   begin
      Found := False;
      Status := E.Success;
      if Natural (Names.Length) > Headless_Operations.Maximum_Operation_Results then
         Refuse ("recovery requires the complete bounded native authorization history", Status);
         return;
      end if;
      for Name of Names loop
         Rs.Read (Item, Name, Receipt, Status);
         if E.Is_Error (Status) then
            return;
         elsif not Producer_Supported (Receipt) then
            Status := E.Make (E.Framework_Format_Unsupported);
            return;
         elsif To_String (Receipt.Producer) = Prefix & Stage and then To_String (Receipt.Provenance) = Operation then
            R.Parse (To_String (Receipt.Payload), "qualified recovery journal", Next, Status);
            if E.Is_Error (Status) then
               return;
            elsif not Valid then
               Refuse ("recovery history is conflicting, retired or incomplete", Status);
               return;
            end if;
            Value := Next;
            Found := True;
         end if;
      end loop;
   end Find;

   procedure Read_Authorization
     (Item : Stores.Store; Recovery_Operation : String;
      Request : out Unbounded_String; Status : out E.Error_Info) is separate;

   procedure Read_Preparation
     (Item : Stores.Store; Request : R.Item; Found : out Boolean; Status : out E.Error_Info) is separate;

   procedure Prepare
     (Item : in out Stores.Store; Granted : in out Permit; Status : out E.Error_Info) is separate;

   procedure Keep
     (Item : in out Stores.Store; Stage : String; Value : R.Item; Status : out E.Error_Info)
   is
      Change : Stores.Transaction;
      Receipt : Rs.Result :=
        (Kind => Rs.Analysis, Producer => To_Unbounded_String (Prefix & Stage),
         Summary => To_Unbounded_String ("qualified recovery " & Stage),
         Payload => To_Unbounded_String (R.Serialize (Value)),
         Provenance => To_Unbounded_String (R.Get (Value, "recovery_operation")),
         References => To_Unbounded_String (R.Get (Value, "task")), others => <>);
   begin
      Rs.Add (Item, Change, Receipt, Status);
      if E.Is_Ok (Status) then
         Stores.Commit (Item, Change, Status);
      end if;
   end Keep;

   procedure Read_Integration_Outcome
     (Item : Stores.Store; Original : R.Item; Value : out R.Item;
      Integrated_Source : out Unbounded_String; Status : out E.Error_Info) is separate;

   procedure Read_Recovery_Evidence
     (Item : Stores.Store; Recovery_Operation : String;
      Request : out Unbounded_String; Candidate : out Candidates.Descriptor;
      Originals : out IP.Descriptor; Status : out E.Error_Info) is separate;

   procedure Validate_Outcome
     (Value, Bound : R.Item; Authorization_Id : String; Status : out E.Error_Info) is separate;

   procedure Find_Outcome
     (Item : Stores.Store; Operation : String; Value : out R.Item;
      Found : out Boolean; Status : out E.Error_Info) is separate;

   procedure Read_Outcome
     (Item : Stores.Store; Value : Recovery_Claims.Claim; Payload : out Unbounded_String;
      Found : out Boolean; Status : out E.Error_Info)
   is
      Retained : R.Item;
   begin
      Payload := Null_Unbounded_String;
      Found := False;
      if not Recovery_Claims.Valid (Value) then
         Refuse ("recovery replay requires complete exact caller references", Status);
         return;
      end if;
      Find_Outcome (Item, To_String (Value.Recovery_Operation), Retained, Found, Status);
      if E.Is_Error (Status) or else not Found then
         return;
      elsif R.Get (Retained, "claim") /= Recovery_Claims.JSON (Value) then
         Found := False;
         Refuse ("completed recovery operation binds different exact caller references", Status);
         return;
      end if;
      declare
         Code : constant E.Error_Code := E.Error_Code'Value (R.Get (Retained, "error_code"));
      begin
         Status := E.Make (Code);
         if E.Is_Error (Status) then
            E.Add_Text (Status, "detail", R.Get (Retained, "diagnostic"));
         end if;
         Payload := To_Unbounded_String (R.Get (Retained, "outcome"));
      end;
   exception
      when Constraint_Error =>
         Payload := Null_Unbounded_String;
         Found := False;
         Refuse ("retained recovery outcome status is incompatible", Status);
   end Read_Outcome;

   procedure Outcome_Commitment
     (Item : Stores.Store; Recovery_Operation, Request_SHA256 : String;
      Restored, Found : out Boolean; Status : out E.Error_Info)
   is
      Retained : R.Item;
   begin
      Restored := False;
      Find_Outcome (Item, Recovery_Operation, Retained, Found, Status);
      if E.Is_Error (Status) or else not Found then
         return;
      elsif R.Get (Retained, "request_sha256") /= Request_SHA256 then
         Found := False;
         Refuse ("committed recovery outcome binds a different physical journal request", Status);
         return;
      end if;
      declare
         Doc : J.Document;
         Error : Jsonlib.Errors.Error_Info;
      begin
         Jsonlib.Parsers.Parse (R.Get (Retained, "outcome"), Doc, Error);
         Restored := J.As_String (Doc, J.Member (Doc, J.Root (Doc), "restoration_state")) = "restored";
      end;
   exception
      when Constraint_Error =>
         Restored := False;
         Found := False;
         Refuse ("committed recovery result is incompatible", Status);
   end Outcome_Commitment;

   function Outcome_JSON
     (Bound : R.Item; Authorization_Id, Resulting_Source, State : String) return String is separate;

   procedure Complete
     (Item : in out Stores.Store; Granted : Permit;
      Payload : out Unbounded_String; Status : out E.Error_Info) is separate;

   procedure Abort_Interrupted
     (Item : in out Stores.Store; Value : Recovery_Claims.Claim;
      Payload : out Unbounded_String; Status : out E.Error_Info) is separate;

   procedure Recover
     (Item : in out Stores.Store; Value : Recovery_Claims.Claim;
      Payload : out Unbounded_String; Status : out E.Error_Info) is separate;

   procedure Native_Request
     (Item : Stores.Store; Value : Recovery_Claims.Claim; Bound : out R.Item;
      Candidate : out Candidates.Descriptor; Originals : out IP.Descriptor; Status : out E.Error_Info;
      Restored : Name_Lists.Vector := Name_Lists.Empty_Vector) is separate;

   procedure Fence_Check (Item : Stores.Store; Bound : R.Item; Status : out E.Error_Info) is separate;

   procedure Ask
     (Item : Stores.Store; Bound : R.Item; Candidate : Candidates.Descriptor; Originals : IP.Descriptor;
      Payload : out Unbounded_String; Status : out E.Error_Info)
   is
      Roots : Name_Lists.Vector;
      Original : R.Item;
   begin
      R.Parse (R.Get (Bound, "integration_request"), "original recovery binding", Original, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Roots.Append (Candidates.Source_Root (Item, Candidate));
      Roots.Append (IP.Source_Root (Item, Originals));
      Roots.Append (R.Get (Original, "workspace_directory"));
      Authority_Exchange.Run (Item, AC.Recovery, Bound, Roots, Payload, Status);
   end Ask;

   procedure Authorize
     (Item : in out Stores.Store; Value : Recovery_Claims.Claim; Granted : out Permit;
      Status : out E.Error_Info) is separate;

   procedure Check
     (Item : Stores.Store; Granted : Permit; Originals : out IP.Descriptor; Status : out E.Error_Info)
   is
   begin
      Check_Progress (Item, Granted, Name_Lists.Empty_Vector, Originals, Status);
   end Check;

   procedure Check_Progress
     (Item : Stores.Store; Granted : Permit; Restored : Name_Lists.Vector;
      Originals : out IP.Descriptor; Status : out E.Error_Info)
   is
      Fresh, Recorded : R.Item;
      Candidate : Candidates.Descriptor;
      Empty : IP.Descriptor;
      Reply : AC.Decision;
      Payload : Unbounded_String;
      Found : Boolean;

      procedure Check_Preparation is
      begin
         Read_Preparation (Item, Granted.Request, Found, Status);
         if E.Is_Ok (Status) and then
           (not Found or else Tasks.Counts_As (Item, Tasks.State_Of (Item, R.Get (Fresh, "task"))) /= "failed")
         then
            Refuse ("prepared recovery no longer has its exact retained native failure state", Status);
         end if;
      end Check_Preparation;

      procedure Check_Terminal is
         Outcome : R.Item;
      begin
         Find_Outcome (Item, R.Get (Granted.Request, "recovery_operation"), Outcome, Found, Status);
         if E.Is_Ok (Status) and then Found then
            Refuse ("terminal recovery outcomes cannot authorize new source writes", Status);
         end if;
      end Check_Terminal;

      procedure Check_Retained is
      begin
         Find (Item, "authorized", R.Get (Fresh, "recovery_operation"), Recorded, Found, Status);
         if E.Is_Error (Status) then
            return;
         elsif not Found or else R.Get (Recorded, "authorization_reply") /= To_String (Granted.Reply) then
            Refuse ("exact independent recovery authorization is not retained", Status);
            return;
         end if;
         R.Remove (Recorded, "authorization_reply");
         if R.Serialize (Recorded) /= R.Serialize (Fresh) then
            Refuse ("retained recovery authorization binds different native evidence", Status);
            return;
         end if;
         Fence_Check (Item, Fresh, Status);
      end Check_Retained;

      procedure Check_Live is
      begin
         Ask (Item, Fresh, Candidate, Originals, Payload, Status);
         if E.Is_Error (Status) then
            return;
         elsif Payload /= Granted.Reply then
            Refuse ("independent authority no longer confirms this exact recovery grant", Status);
            return;
         end if;
         AC.Decode_Decision
           (AC.Recovery, To_String (Payload), AC.Request_SHA256 (AC.Recovery, Fresh),
            R.Get (Fresh, "issuer"), Wall_Time, Reply, Status);
         if E.Is_Error (Status) then
            return;
         end if;
         Native_Request
           (Item, Granted.Claim, Recorded, Candidate, Originals, Status, Restored);
         if E.Is_Ok (Status) and then R.Serialize (Recorded) /= R.Serialize (Fresh) then
            Refuse ("native evidence changed during the final live recovery check", Status);
         end if;
      end Check_Live;
   begin
      Originals := Empty;
      if not Deadline_Holds (Granted) then
         Refuse ("recovery requires its own exact unexpired independent permit", Status);
         return;
      end if;
      Native_Request
        (Item, Granted.Claim, Fresh, Candidate, Originals, Status, Restored);
      if E.Is_Ok (Status) and then R.Serialize (Fresh) /= R.Serialize (Granted.Request) then
         Refuse ("native evidence changed after recovery authorization", Status);
      end if;
      if E.Is_Ok (Status) and then Granted.Prepared then
         Check_Preparation;
      end if;
      if E.Is_Ok (Status) then
         Check_Terminal;
      end if;
      if E.Is_Ok (Status) then
         Check_Retained;
      end if;
      if E.Is_Ok (Status) then
         Check_Live;
      end if;
      if E.Is_Error (Status) then
         Originals := Empty;
      end if;
   exception
      when Constraint_Error | Ada.Directories.Name_Error | Ada.Directories.Use_Error =>
         Originals := Empty;
         Refuse ("recovery authority or native evidence is unavailable", Status);
   end Check_Progress;
end Model_Runner.Framework.Qualified_Recovery;
