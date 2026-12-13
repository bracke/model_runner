with Ada.Strings.Unbounded;
with Interfaces;
with Model_Runner.Errors;
with Model_Runner.Framework.Integration_Preimages;
with Model_Runner.Framework.Candidates;
with Model_Runner.Framework.Recovery_Claims;
with Model_Runner.Framework.Stores;
private with Model_Runner.Framework.Records;

--  A separately issued, short-lived native recovery authority. Historical integration permits never suffice.
package Model_Runner.Framework.Qualified_Recovery is
   --  Only Authorize can construct a usable exact-source recovery permit.
   type Permit is private;
   --  Empty authority; every recovery mutation refuses it.
   No_Permit : constant Permit;

   --  Resolve original native receipts and exact integrated bytes, then ask the pinned independent authority.
   --  The authority must independently resolve the failed verification and a separate explicit rollback grant.
   --  @param Item Exclusively opened writable native store.
   --  @param Value Untrusted references; they never grant authority themselves.
   --  @param Granted Opaque recovery permit only on complete fresh authorization.
   --  @param Status Missing, stale, changed, unsupported or mismatched evidence is refused.
   procedure Authorize
     (Item : in out Stores.Store; Value : Recovery_Claims.Claim; Granted : out Permit;
      Status : out Model_Runner.Errors.Error_Info);

   --  Invalidate prior completion through the native lifecycle before any source restoration can begin.
   --  Native person-policy restrictions still apply, including explicit reopening of completed work.
   --  @param Item Exclusively opened writable native store.
   --  @param Granted Fresh independent permit; prepared only after retained failure state and live revalidation.
   --  @param Status Refusal creates no source change; a committed failure state is never restored to success.
   procedure Prepare
     (Item : in out Stores.Store; Granted : in out Permit; Status : out Model_Runner.Errors.Error_Info);

   --  Inspect whether this opaque permit completed native preparation without renewing its deadline.
   --  @param Granted Existing opaque permit, prepared through Prepare.
   --  @return True only for prepared, complete, unexpired authority; writing still requires Check_Progress.
   function Is_Prepared (Granted : Permit) return Boolean;

   --  Recheck exact native facts, retained authority and the live independent recovery grant before writing.
   --  @param Item Exclusively opened writable native store.
   --  @param Granted Opaque permit from this recovery authorizer.
   --  @param Originals Validated retained original bytes, empty on failure.
   --  @param Status Refusal grants no restoration authority and changes no project file.
   procedure Check
     (Item : Stores.Store; Granted : Permit; Originals : out Integration_Preimages.Descriptor;
      Status : out Model_Runner.Errors.Error_Info);

   --  Recheck a journal's exact partial restoration before its next durable write.
   --  @param Item Exclusively opened writable native store.
   --  @param Granted Existing independent recovery permit; its original deadline and bindings remain unchanged.
   --  @param Restored Complete sorted original inventory paths already restored by this operation.
   --  @param Originals Validated retained original bytes, empty on failure.
   --  @param Status Unexpected source, permissions, policy, task state or lost authority stops further writes.
   procedure Check_Progress
     (Item : Stores.Store; Granted : Permit; Restored : Name_Lists.Vector;
      Originals : out Integration_Preimages.Descriptor; Status : out Model_Runner.Errors.Error_Info);

   --  Inspect a permit's exclusive deadline without refreshing it or authorizing any action.
   --  @param Granted Existing opaque permit.
   --  @return True only while its independently issued deadline holds.
   function Deadline_Holds (Granted : Permit) return Boolean;

   --  Retain exact recovery provenance without granting authority to reconstruct a permit.
   --  @param Granted Existing opaque permit.
   --  @return Canonical native request, empty for No_Permit.
   function Authorized_Request (Granted : Permit) return String;

   --  Read the exact original authorization for interrupted-journal reconciliation, without renewing authority.
   --  @param Item Open native store; read-only access is sufficient.
   --  @param Recovery_Operation Exact native recovery operation, never a latest lookup.
   --  @param Request Canonical retained request on success, empty on every failure.
   --  @param Status Missing, retired, conflicting, foreign or incompatible history is refused.
   procedure Read_Authorization
     (Item : Stores.Store; Recovery_Operation : String;
      Request : out Ada.Strings.Unbounded.Unbounded_String; Status : out Model_Runner.Errors.Error_Info);

   --  Resolve the actual retained source evidence for an interrupted native journal, including after expiry.
   --  This grants no authority for new writes and never asks a caller to provide witness bytes or paths.
   --  @param Item Open native store; read-only access is sufficient.
   --  @param Recovery_Operation Exact original recovery operation.
   --  @param Request Canonical actual retained recovery request, empty on failure.
   --  @param Candidate Validated immutable original applied candidate, empty on failure.
   --  @param Originals Validated actual retained original bytes, empty on failure.
   --  @param Status Missing, retired, unsupported, corrupt or substituted evidence is refused.
   procedure Read_Recovery_Evidence
     (Item : Stores.Store; Recovery_Operation : String;
      Request : out Ada.Strings.Unbounded.Unbounded_String; Candidate : out Candidates.Descriptor;
      Originals : out Integration_Preimages.Descriptor; Status : out Model_Runner.Errors.Error_Info);

   --  Read the exact immutable result without opening a writer or reapplying source over later work.
   --  @param Item Open native store; read-only access is sufficient.
   --  @param Value Exact original caller references; substitutions under the same operation are refused.
   --  @param Payload Original outcome bytes on success, empty on absence or failure.
   --  @param Found Whether the exact completed native outcome exists.
   --  @param Status Original retained result status, or an integrity/compatibility refusal.
   procedure Read_Outcome
     (Item : Stores.Store; Value : Recovery_Claims.Claim;
      Payload : out Ada.Strings.Unbounded.Unbounded_String; Found : out Boolean;
      Status : out Model_Runner.Errors.Error_Info);

   --  Resolve committed source restoration for the native journal's owning settlement engine.
   --  @param Item Open native store; no fresh mutation permission is created.
   --  @param Recovery_Operation Exact journal operation.
   --  @param Request_SHA256 Exact physical journal request identity.
   --  @param Restored Whether the retained outcome committed restoration, never inferred from a filesystem mark.
   --  @param Found Whether an exact terminal outcome exists.
   --  @param Status Missing is reported through Found; incompatible or substituted evidence is refused.
   procedure Outcome_Commitment
     (Item : Stores.Store; Recovery_Operation, Request_SHA256 : String;
      Restored, Found : out Boolean; Status : out Model_Runner.Errors.Error_Info);

   --  Commit restored-source provenance and task undo history only after complete live recovery checks.
   --  The native task remains failed; this never certifies a successful remediation.
   --  @param Item Exclusively opened writable native store.
   --  @param Granted Exact prepared independent permit used by the physical journal.
   --  @param Payload Immutable original result on success, including exact replay; empty on failure.
   --  @param Status Missing authority, incomplete restoration, changed source or a failed native commit.
   procedure Complete
     (Item : in out Stores.Store; Granted : Permit;
      Payload : out Ada.Strings.Unbounded.Unbounded_String; Status : out Model_Runner.Errors.Error_Info);

   --  Reconcile an actually prepared interrupted operation and retain its exact negative terminal result.
   --  This may compensate the operation's own pending journal; it never begins a new restoration or renews a grant.
   --  @param Item Exclusively opened writable native store.
   --  @param Value Exact original caller references, resolved through retained native authority and preparation.
   --  @param Payload Immutable aborted/intervention result, including exact replay; empty on invalid evidence.
   --  @param Status Negative recovery result or a native evidence/commit failure; never remediation success.
   procedure Abort_Interrupted
     (Item : in out Stores.Store; Value : Recovery_Claims.Claim;
      Payload : out Ada.Strings.Unbounded.Unbounded_String; Status : out Model_Runner.Errors.Error_Info);

   --  Run the owning recovery sequence, reconciling prior prepared attempts and replaying terminal outcomes.
   --  @param Item Exclusively opened writable native store; readonly completed lookup uses Read_Outcome instead.
   --  @param Value Complete untrusted caller references, independently authorized before new source changes.
   --  @param Payload Exact native terminal outcome when retained, empty on rejected or ambiguous evidence.
   --  @param Status Native restoration/reconciliation result; failed remediation is never certified as success.
   procedure Recover
     (Item : in out Stores.Store; Value : Recovery_Claims.Claim;
      Payload : out Ada.Strings.Unbounded.Unbounded_String; Status : out Model_Runner.Errors.Error_Info);
private
   type Permit is record
      Request : Records.Item;
      Claim : Recovery_Claims.Claim;
      Candidate : Candidates.Descriptor;
      Originals : Integration_Preimages.Descriptor;
      Reply : Ada.Strings.Unbounded.Unbounded_String;
      Expires_At : Interfaces.Unsigned_64 := 0;
      Complete : Boolean := False;
      Prepared : Boolean := False;
   end record;
   No_Permit : constant Permit := (others => <>);
end Model_Runner.Framework.Qualified_Recovery;
