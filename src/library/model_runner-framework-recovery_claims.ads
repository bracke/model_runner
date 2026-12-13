with Ada.Strings.Unbounded;
with Interfaces;
with Model_Runner.Errors;

--  Untrusted caller references for separately authorized recovery; a decoded claim is never a mutation permit.
package Model_Runner.Framework.Recovery_Claims is
   --  Exact retained evidence and fresh recovery operation to resolve through the owning services.
   --  @field Execution_Operation Original native execution.
   --  @field Integration_Operation Original applied qualified integration.
   --  @field Recovery_Operation Fresh immutable recovery operation, distinct from both original operations.
   --  @field Preimage_SHA256 Complete independently retained native original-byte descriptor identity.
   --  @field Failure_Id Exact failed independent post-integration verification evidence.
   --  @field Failure_SHA256 Complete independently retained failure evidence digest.
   --  @field Coordinator_Policy Current recovery permission policy digest.
   --  @field Lease_Resource Exact project recovery/execution resource.
   --  @field Lease_Owner Current coordinator ownership epoch.
   --  @field Fence Positive current coordinator generation; original integration fencing remains historical evidence.
   type Claim is record
      Execution_Operation, Integration_Operation, Recovery_Operation, Preimage_SHA256,
        Failure_Id, Failure_SHA256, Coordinator_Policy, Lease_Resource, Lease_Owner :
          Ada.Strings.Unbounded.Unbounded_String;
      Fence : Interfaces.Unsigned_64 := 0;
   end record;

   --  Check canonical bounded identities without inferring any authority or missing evidence.
   --  @param Value Complete caller references.
   --  @return True only for a syntactically complete version-one claim.
   function Valid (Value : Claim) return Boolean;

   --  Encode exactly the ten references plus schema version and kind.
   --  @param Value Caller references, not an operator authorization.
   --  @return qualified-recovery-claim-v1 JSON; malformed references raise Constraint_Error.
   function JSON (Value : Claim) return String;

   --  Reject extended, duplicate, malformed, noncanonical or unsupported caller claims.
   --  @param Payload Complete JSON claim, at most 65,536 bytes.
   --  @param Value Complete references on success, empty on every failure.
   --  @param Status Successful decoding still requires independently resolved source, failure and live authority.
   procedure Decode (Payload : String; Value : out Claim; Status : out Model_Runner.Errors.Error_Info);
end Model_Runner.Framework.Recovery_Claims;
