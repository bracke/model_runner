with Ada.Strings.Unbounded;
with Interfaces;
with Model_Runner.Errors;
with Model_Runner.Framework.Candidates;
with Model_Runner.Framework.Stores;
private with Model_Runner.Framework.Records;

--  Native enforcement of an independently issued integration decision.
--  The coordinator owns qualification; this unit owns exact native binding
--  and calls only the operator-configured, content-pinned authority service.
package Model_Runner.Framework.Qualified_Integration is
   --  A claim identifies evidence to check; it never grants permission.
   --  @field Execution_Operation Original immutable headless execute operation.
   --  @field Integration_Operation Fresh idempotency identity for integration.
   --  @field Candidate_Id Immutable native candidate SHA-256 identity.
   --  @field Qualification_Id Exact independent coordinator qualification.
   --  @field Qualification_SHA256 Digest of the complete qualification evidence.
   --  @field Coordinator_Policy Coordinator effective policy SHA-256 identity.
   --  @field Lease_Resource Coordinator integration lease resource.
   --  @field Lease_Owner Coordinator integration lease owner.
   --  @field Fence Positive coordinator lease generation.
   type Claim is record
      Execution_Operation, Integration_Operation, Candidate_Id, Qualification_Id,
        Qualification_SHA256, Coordinator_Policy, Lease_Resource, Lease_Owner :
          Ada.Strings.Unbounded.Unbounded_String;
      Fence : Interfaces.Unsigned_64 := 0;
   end record;

   --  Encode caller claims without granting any native authority.
   --  @param Value Typed claim to encode.
   --  @return qualified-integration-claim-v1 JSON.
   function Claim_JSON (Value : Claim) return String;

   --  Strictly decode a bounded caller claim; this cannot create a Permit.
   --  @param Payload Caller claim JSON.
   --  @param Value Complete claim, empty on failure.
   --  @param Status Missing, incompatible or malformed claims are refused.
   procedure Decode_Claim
     (Payload : String; Value : out Claim; Status : out Model_Runner.Errors.Error_Info);

   --  Only Authorize can construct a usable permit. A decoded caller claim,
   --  a boolean permission or an agent's own verification is insufficient.
   type Permit is private;
   --  Empty authority for legacy callers; governed integration refuses it.
   No_Permit : constant Permit;

   --  Expiry check during file application; it grants no permission by itself.
   --  @param Granted Existing opaque permit.
   --  @return Whether its exclusive deadline still holds.
   function Deadline_Holds (Granted : Permit) return Boolean;

   --  Return the exact canonical request retained by a completed integration authorization.
   --  It is evidence for native preimage retention, not a recovery permit or a new authorization.
   --  @param Granted Existing opaque integration permit.
   --  @return Complete canonical native request; empty for No_Permit.
   function Authorized_Request (Granted : Permit) return String;

   --  Return the original native request identity without refreshing its authority.
   --  @param Granted Existing opaque integration permit.
   --  @return Original SHA-256 request identity; empty for No_Permit.
   function Request_SHA256 (Granted : Permit) return String;

   --  Read the original exact authorization as historical evidence, including after its deadline.
   --  This never refreshes that deadline or constructs an integration or recovery permit.
   --  @param Item Open native store; read-only access is sufficient.
   --  @param Integration_Operation Exact original integration operation, never a latest lookup.
   --  @param Request Canonical original request on success; empty on every failure.
   --  @param Status Missing, conflicting, retired or incompatible authorization is refused.
   procedure Read_Authorization
     (Item : Stores.Store; Integration_Operation : String;
      Request : out Ada.Strings.Unbounded.Unbounded_String; Status : out Model_Runner.Errors.Error_Info);

   --  Read the policy without treating corrupt or unknown configuration as
   --  an ungoverned project. An absent configuration retains legacy behavior.
   --  @param Item Open native store.
   --  @param Required Whether qualified integration is required.
   --  @param Status Configuration or compatibility failure.
   procedure Requirement
     (Item : Stores.Store; Required : out Boolean; Status : out Model_Runner.Errors.Error_Info);

   --  Persist the exact request, invoke the pinned authority outside a record
   --  transaction, then recheck native facts and retain its bounded decision.
   --  @param Item Exclusively opened writable native store.
   --  @param Value Caller claim, with no authority of its own.
   --  @param Granted Opaque permit only on complete independent authorization.
   --  @param Status Missing, incompatible, stale or mismatched evidence is refused.
   procedure Authorize
     (Item : in out Stores.Store; Value : Claim; Granted : out Permit;
      Status : out Model_Runner.Errors.Error_Info);

   --  Check immediately before integration. A governed project requires the
   --  exact still-valid permit, retained decision, active execution and bytes.
   --  @param Item Exclusively opened writable native store.
   --  @param Workspace_Id Exact workspace about to be integrated.
   --  @param Granted Permit from Authorize, or No_Permit for legacy callers.
   --  @param Source Sealed candidate tree when governed, empty for legacy work.
   --  @param Status Refusal leaves project files and caller transaction untouched.
   procedure Check
     (Item : Stores.Store; Workspace_Id : String; Granted : Permit;
      Source : out Ada.Strings.Unbounded.Unbounded_String;
      Status : out Model_Runner.Errors.Error_Info);

   --  The version-one authority reply codec is public for contract consumers;
   --  decoding it does not construct an integration permit.
   --  @field Authorization_Id Independent immutable authorization identity.
   --  @field Issued_At UTC Unix seconds at issuance.
   --  @field Expires_At Exclusive UTC Unix deadline, at most five minutes later.
   type Decision is record
      Authorization_Id : Ada.Strings.Unbounded.Unbounded_String;
      Issued_At, Expires_At : Interfaces.Unsigned_64 := 0;
   end record;

   --  Strict, duplicate-free, bounded qualified-integration-authorization-v1.
   --  @param Payload Authority stdout, never caller-supplied authority.
   --  @param Request_SHA256 Exact length-framed native request identity.
   --  @param Issuer Operator-configured coordinator identity.
   --  @param Now UTC Unix seconds at validation.
   --  @param Value Complete decision on success, empty on failure.
   --  @param Status Unsupported contracts, refusal and integrity errors.
   procedure Decode_Decision
     (Payload, Request_SHA256, Issuer : String; Now : Interfaces.Unsigned_64;
      Value : out Decision; Status : out Model_Runner.Errors.Error_Info);

private
   type Permit is record
      Request : Records.Item;
      Candidate : Candidates.Descriptor;
      Reply : Ada.Strings.Unbounded.Unbounded_String;
      Expires_At : Interfaces.Unsigned_64 := 0;
      Complete : Boolean := False;
   end record;
   No_Permit : constant Permit := (others => <>);
end Model_Runner.Framework.Qualified_Integration;
