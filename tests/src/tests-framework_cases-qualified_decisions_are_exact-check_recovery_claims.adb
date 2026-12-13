separate (Tests.Framework_Cases.Qualified_Decisions_Are_Exact)
procedure Check_Recovery_Claims is
   package RC renames Model_Runner.Framework.Recovery_Claims;
   Original : constant RC.Claim :=
     (Execution_Operation => To_Unbounded_String ("execution-1"),
      Integration_Operation => To_Unbounded_String ("integration-1"),
      Recovery_Operation => To_Unbounded_String ("recovery-1"),
      Preimage_SHA256 => To_Unbounded_String (Hash), Failure_Id => To_Unbounded_String ("failure-1"),
      Failure_SHA256 => To_Unbounded_String (Id), Coordinator_Policy => To_Unbounded_String (Hash),
      Lease_Resource => To_Unbounded_String ("project-resource"), Lease_Owner => To_Unbounded_String ("owner"),
      Fence => Interfaces.Unsigned_64'Last);
   Encoded : constant String := RC.JSON (Original);
   Claim : RC.Claim;

   function Changed (Before, After : String) return String is
      Cut : constant Natural := Ada.Strings.Fixed.Index (Encoded, Before);
   begin
      Assert (Cut /= 0, "recovery claim test replacement must exist");
      return Encoded (1 .. Cut - 1) & After & Encoded (Cut + Before'Length .. Encoded'Last);
   end Changed;

   procedure Reject_Claim (Payload : String) is
   begin
      RC.Decode (Encoded, Claim, Status);
      RC.Decode (Payload, Claim, Status);
      Assert (E.Is_Error (Status) and then not RC.Valid (Claim) and then Claim.Fence = 0
              and then Length (Claim.Execution_Operation) = 0 and then Length (Claim.Failure_Id) = 0,
              "malformed recovery claim was accepted or leaked partial evidence");
   end Reject_Claim;
begin
   declare
      Empty : RC.Claim;
      Payload : Unbounded_String;
      Raised : Boolean := False;
   begin
      begin
         Payload := To_Unbounded_String (RC.JSON (Empty));
      exception
         when Constraint_Error => Raised := True;
      end;
      Assert (Raised and then Length (Payload) = 0, "an incomplete typed recovery claim serialized as a request");
   end;
   RC.Decode (Encoded, Claim, Status);
   Assert (E.Is_Ok (Status) and then RC.Valid (Claim) and then RC.JSON (Claim) = Encoded,
           "recovery claim lost exact references or maximum unsigned fence");
   Reject_Claim ("");
   Reject_Claim ("null");
   Reject_Claim ("[]");
   Reject_Claim (Encoded & "{}");
   Reject_Claim (Encoded (1 .. Encoded'Last - 1));
   Reject_Claim (Encoded (1 .. Encoded'Last - 1) & ",""extra"":true}");
   Reject_Claim (Encoded (1 .. Encoded'Last - 1) & ",""failure_id"":""failure-1""}");
   Reject_Claim (Changed ("""failure_id"":""failure-1""", """other"":""failure-1"""));
   Reject_Claim (Changed ("""failure_id"":""failure-1""", """failure_id"":null"));
   Reject_Claim (Changed ("""failure_id"":""failure-1""", """failure_id"":""\n"""));
   Reject_Claim (Changed ("""failure_id"":""failure-1""", """failure_id"":"""""));
   Reject_Claim (Changed ("""schema_version"":1", """schema_version"":2"));
   Assert (Status.Code = E.Framework_Format_Unsupported, "future recovery claim version was not incompatible");
   Reject_Claim (Changed ("""schema_version"":1", """schema_version"":""1"""));
   Reject_Claim (Changed ("qualified-recovery-claim-v1", "qualified-integration-claim-v1"));
   Reject_Claim (Changed ("""recovery_operation"":""recovery-1""", """recovery_operation"":""execution-1"""));
   Reject_Claim (Changed ("""recovery_operation"":""recovery-1""", """recovery_operation"":""integration-1"""));
   Reject_Claim (Changed ("""recovery_operation"":""recovery-1""", """recovery_operation"":""../escape"""));
   Reject_Claim (Changed ("""preimage_sha256"":""" & Hash & """", """preimage_sha256"":""bad"""));
   Reject_Claim (Changed ("""failure_sha256"":""" & Id & """", """failure_sha256"":""" & [1 .. 64 => 'B'] & """"));
   Reject_Claim (Changed ("""fence"":""18446744073709551615""", """fence"":1"));
   Reject_Claim (Changed ("""fence"":""18446744073709551615""", """fence"":""0"""));
   Reject_Claim (Changed ("""fence"":""18446744073709551615""", """fence"":""01"""));
   Reject_Claim (Changed ("""fence"":""18446744073709551615""", """fence"":""18446744073709551616"""));
   Reject_Claim ([1 .. 65_537 => ' ']);
end Check_Recovery_Claims;
