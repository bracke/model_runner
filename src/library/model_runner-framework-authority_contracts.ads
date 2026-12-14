with Ada.Strings.Unbounded;
with Interfaces;
with Model_Runner.Errors;
with Model_Runner.Framework.Records;

--  Explicitly separated integration and recovery wire domains. Codecs alone grant no native authority.
package Model_Runner.Framework.Authority_Contracts is
   --  Each mutation uses its own contract, even when the pinned authority service is shared.
   --  @enum Integration Independently qualified candidate application.
   --  @enum Recovery Separately authorized exact-source recovery.
   type Contract_Kind is (Integration, Recovery);

   --  Validated reply facts, not an opaque mutation permit.
   --  @field Authorization_Id Immutable SHA-256 authorization identity.
   --  @field Issued_At Original positive UTC Unix issuance time.
   --  @field Expires_At Exclusive deadline, at most 300 seconds after issuance.
   type Decision is record
      Authorization_Id : Ada.Strings.Unbounded.Unbounded_String;
      Issued_At, Expires_At : Interfaces.Unsigned_64 := 0;
   end record;

   --  Name the domain used by the request envelope and native length-framed digest.
   --  @param Contract Explicit operation domain.
   --  @return Current qualified-integration-request-v2 or qualified-recovery-request-v1.
   function Request_Kind (Contract : Contract_Kind) return String;

   --  Validate a current or historical native record without issuing authority or refreshing its deadline.
   --  @param Contract Explicit original mutation domain.
   --  @param Binding Complete original record, including its reply when Retained_Authorization is true.
   --  @param Retained_Authorization Require a retained nonempty reply and validate the underlying request shape.
   --  @return Supported exact record header, count and version-specific digest fields.
   function Request_Binding_Valid
     (Contract : Contract_Kind; Binding : Records.Item; Retained_Authorization : Boolean := False) return Boolean;

   --  Reproduce two native uint64 length frames: domain, then canonical Records.Serialize.
   --  @param Contract Explicit operation domain.
   --  @param Binding Exact owner-generated request; integration versions one and two retain separate domains.
   --  Version one remains readable for historical provenance and cannot satisfy the current native authorizer.
   --  @return Request SHA-256; incompatible headers or exhausted record bounds raise Constraint_Error.
   function Request_SHA256 (Contract : Contract_Kind; Binding : Records.Item) return String;

   --  Encode exactly four envelope members, including all binding fields without truncation.
   --  @param Contract Explicit operation domain.
   --  @param Binding Owner-generated facts; the owning authorizer independently validates their semantics.
   --  @return Canonical request JSON; exhausted complete-envelope bounds raise Constraint_Error.
   function Encode_Request (Contract : Contract_Kind; Binding : Records.Item) return String;

   --  Decode exactly eight authorization members in the selected domain. A reply for the other action is refused.
   --  @param Contract Expected mutation domain, never inferred from caller JSON.
   --  @param Payload Complete bounded authority stdout.
   --  @param Request_SHA256 Exact independently constructed request identity.
   --  @param Issuer Operator-pinned authority identity.
   --  @param Now Trusted current UTC Unix time.
   --  @param Value Complete decision on success, empty on failure; never a mutation permit.
   --  @param Status Unsupported, stale, refused, duplicate or mismatched evidence is explicit failure.
   procedure Decode_Decision
     (Contract : Contract_Kind; Payload, Request_SHA256, Issuer : String; Now : Interfaces.Unsigned_64;
      Value : out Decision; Status : out Model_Runner.Errors.Error_Info);

   --  Inspect an original retained decision at its original issuance time, without refreshing its deadline.
   --  Historical decoding is evidence only and must never be used to construct a fresh mutation permit.
   --  @param Contract Explicit original domain.
   --  @param Payload Exact reply retained by the native owning authorizer.
   --  @param Request_SHA256 Complete independently reconstructed original request identity.
   --  @param Issuer Original pinned issuer, not the current caller's assertion.
   --  @param Value Original decision facts, including the unchanged exclusive deadline; empty on failure.
   --  @param Status Missing, incompatible, duplicate or mismatched historical evidence is refused.
   procedure Decode_Historical_Decision
     (Contract : Contract_Kind; Payload, Request_SHA256, Issuer : String;
      Value : out Decision; Status : out Model_Runner.Errors.Error_Info);
end Model_Runner.Framework.Authority_Contracts;
