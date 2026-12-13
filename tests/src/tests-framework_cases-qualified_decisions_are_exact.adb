with Model_Runner.Framework.Qualified_Integration;
with Model_Runner.Framework.Authority_Contracts;
with Model_Runner.Framework.Recovery_Claims;

separate (Tests.Framework_Cases)
procedure Qualified_Decisions_Are_Exact (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package QI renames Model_Runner.Framework.Qualified_Integration;
   use type Interfaces.Unsigned_64;
   Hash : constant String := [1 .. 64 => 'a'];
   Id : constant String := [1 .. 64 => 'b'];
   Good : constant String :=
     "{""schema_version"":1,""kind"":""qualified-integration-authorization-v1"",""request_sha256"":""" & Hash
     & """,""issuer"":""test authority"",""decision"":""authorized"",""issued_at"":""100"","
     & """expires_at"":""200"",""authorization_id"":""" & Id & """}";
   Value : QI.Decision;
   Status : E.Error_Info;

   function Replaced (Before, After : String) return String is
      Cut : constant Natural := Ada.Strings.Fixed.Index (Good, Before);
   begin
      Assert (Cut /= 0, "authority reply test replacement was not in the frozen contract");
      return Good (Good'First .. Cut - 1) & After & Good (Cut + Before'Length .. Good'Last);
   end Replaced;

   procedure Reject (Payload : String; Now : Interfaces.Unsigned_64 := 150) is
   begin
      QI.Decode_Decision (Good, Hash, "test authority", 150, Value, Status);
      QI.Decode_Decision (Payload, Hash, "test authority", Now, Value, Status);
      Assert (E.Is_Error (Status) and then Length (Value.Authorization_Id) = 0
              and then Value.Issued_At = 0 and then Value.Expires_At = 0,
              "authority reply accepted incomplete/mismatched evidence or leaked a partial decision: " & Payload);
   end Reject;
   procedure Check_Authority_Domains is separate;
   procedure Check_Recovery_Claims is separate;
begin
   QI.Decode_Decision (Good, Hash, "test authority", 150, Value, Status);
   Assert (E.Is_Ok (Status) and then To_String (Value.Authorization_Id) = Id
           and then Value.Issued_At = 100 and then Value.Expires_At = 200,
           "frozen independent decision did not decode exactly");
   QI.Decode_Decision (Good, Hash, "test authority", 100, Value, Status);
   Assert (E.Is_Ok (Status), "issuance time is an inclusive boundary");
   QI.Decode_Decision (Good, Hash, "test authority", 199, Value, Status);
   Assert (E.Is_Ok (Status), "valid authorization expired one second early");
   Reject (Good, 99);
   Reject (Good, 200);
   Reject (Good, Interfaces.Unsigned_64'Last);
   Reject ("");
   Reject ("null");
   Reject ("[]");
   Reject (Good (1 .. Good'Last - 1));
   Reject (Good & "false");
   Reject (Good (1 .. Good'Last - 1) & ",""issuer"":""test authority""}");
   Reject (Good (1 .. Good'Last - 1) & ",""extra"":true}");
   Reject (Replaced ("""issuer"":""test authority""", """unknown"":""test authority"""));
   Reject (Replaced ("""issuer"":""test authority""", """issuer"":null"));
   Reject (Replaced ("""issuer"":""test authority""", """issuer"":""other authority"""));
   Reject (Replaced ("""decision"":""authorized""", """decision"":""refused"""));
   Reject (Replaced ("""decision"":""authorized""", """decision"":""unknown"""));
   Assert (Status.Code = E.Framework_Format_Unsupported, "unknown authority state was not a compatibility error");
   Reject (Replaced ("""schema_version"":1", """schema_version"":2"));
   Assert (Status.Code = E.Framework_Format_Unsupported, "unknown authority version was not a compatibility error");
   Reject (Replaced ("""schema_version"":1", """schema_version"":""1"""));
   Reject (Replaced ("""kind"":""qualified-integration-authorization-v1""", """kind"":""other"""));
   Reject (Replaced (Hash, Id));
   Reject (Replaced ("""authorization_id"":""" & Id & """", """authorization_id"":"""""));
   Reject (Replaced ("""issued_at"":""100""", """issued_at"":100"));
   Reject (Replaced ("""issued_at"":""100""", """issued_at"":""0100"""));
   Reject (Replaced ("""issued_at"":""100""", """issued_at"":""0"""));
   Reject (Replaced ("""expires_at"":""200""", """expires_at"":""100"""));
   Reject (Replaced ("""expires_at"":""200""", """expires_at"":""401"""));
   Reject (Replaced ("""expires_at"":""200""", """expires_at"":""-1"""));
   Reject (Replaced ("""expires_at"":""200""", """expires_at"":""18446744073709551616"""));
   Reject ([1 .. 16_385 => ' ']);
   QI.Decode_Decision (Good, "", "test authority", 150, Value, Status);
   Assert (E.Is_Error (Status), "missing expected request digest was accepted");
   QI.Decode_Decision (Good, Hash, "", 150, Value, Status);
   Assert (E.Is_Error (Status), "missing configured issuer was accepted");
   declare
      Original : constant QI.Claim :=
        (Execution_Operation => To_Unbounded_String ("original-execution"),
         Integration_Operation => To_Unbounded_String ("integration-1"),
         Candidate_Id => To_Unbounded_String (Hash), Qualification_Id => To_Unbounded_String ("qualification-1"),
         Qualification_SHA256 => To_Unbounded_String (Id), Coordinator_Policy => To_Unbounded_String (Hash),
         Lease_Resource => To_Unbounded_String ("integration-resource"), Lease_Owner => To_Unbounded_String ("owner"),
         Fence => Interfaces.Unsigned_64'Last);
      Claim : QI.Claim;
      Encoded : constant String := QI.Claim_JSON (Original);

      function Changed (Before, After : String) return String is
         Cut : constant Natural := Ada.Strings.Fixed.Index (Encoded, Before);
      begin
         Assert (Cut /= 0, "claim boundary test replacement does not exist");
         return Encoded (1 .. Cut - 1) & After & Encoded (Cut + Before'Length .. Encoded'Last);
      end Changed;

      procedure Reject_Claim (Payload : String) is
      begin
         QI.Decode_Claim (Encoded, Claim, Status);
         QI.Decode_Claim (Payload, Claim, Status);
         Assert (E.Is_Error (Status) and then Length (Claim.Execution_Operation) = 0 and then Claim.Fence = 0,
                 "malformed caller claim was accepted or leaked partial evidence");
      end Reject_Claim;
   begin
      QI.Decode_Claim (Encoded, Claim, Status);
      Assert (E.Is_Ok (Status) and then QI.Claim_JSON (Claim) = Encoded,
              "complete caller claim did not preserve all exact identities and maximum U64 fence");
      Reject_Claim ("");
      Reject_Claim ("null");
      Reject_Claim (Encoded & "{}");
      Reject_Claim (Encoded (1 .. Encoded'Last - 1));
      Reject_Claim (Encoded (1 .. Encoded'Last - 1) & ",""extra"":true}");
      Reject_Claim (Encoded (1 .. Encoded'Last - 1) & ",""fence"":""1""}");
      Reject_Claim (Changed ("""schema_version"":1", """schema_version"":2"));
      Assert (Status.Code = E.Framework_Format_Unsupported, "unknown claim version was not incompatible");
      Reject_Claim (Changed ("""schema_version"":1", """schema_version"":""1"""));
      Reject_Claim (Changed ("""kind"":""qualified-integration-claim-v1""", """kind"":""unknown"""));
      Reject_Claim (Changed ("""lease_owner"":""owner""", """lease_owner"":null"));
      Reject_Claim (Changed ("""lease_owner"":""owner""", """lease_owner"":"""""));
      Reject_Claim (Changed ("""lease_owner"":""owner""", """lease_owner"":""\n"""));
      Reject_Claim (Changed ("""fence"":""18446744073709551615""", """fence"":1"));
      Reject_Claim (Changed ("""fence"":""18446744073709551615""", """fence"":""0"""));
      Reject_Claim (Changed ("""fence"":""18446744073709551615""", """fence"":""01"""));
      Reject_Claim (Changed ("""fence"":""18446744073709551615""", """fence"":""18446744073709551616"""));
      Reject_Claim (Changed ("""candidate_id"":""" & Hash & """", """candidate_id"":""bad"""));
      Reject_Claim (Changed ("""integration_operation"":""integration-1""",
                             """integration_operation"":""original-execution"""));
      Reject_Claim ([1 .. 65_537 => ' ']);
   end;
   Check_Authority_Domains;
   Check_Recovery_Claims;
end Qualified_Decisions_Are_Exact;
