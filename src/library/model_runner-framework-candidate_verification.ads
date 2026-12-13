with Ada.Strings.Unbounded;

with Model_Runner.Errors;
with Model_Runner.Framework.Candidates;
with Model_Runner.Framework.Stores;

--  Independent native checks of one exact sealed workspace candidate.
package Model_Runner.Framework.Candidate_Verification is
   --  An inspectable owner fact; this grants no integration or registered-source authority.
   type Report is private;

   --  Inspect the exact current workspace verification through its owning native store.
   --  The candidate, active execution and complete workspace bytes are checked before and after the proof.
   --  A missing, stale, failed, incomplete or substituted check produces no report and changes no native records.
   --  @param Item Exclusively opened writable native store; inspection itself does not stage or commit changes.
   --  @param Candidate Descriptor already obtained from the native candidate owner.
   --  @param Evidence Exact expected verification identity; an older pass is never selected in its place.
   --  @param Value Complete owner receipt on success, empty on every refusal.
   --  @param Status Missing, incompatible, stale, negative or unbounded evidence is refused.
   procedure Inspect
     (Item : Stores.Store;
      Candidate : Candidates.Descriptor;
      Evidence : String;
      Value : out Report;
      Status : out Model_Runner.Errors.Error_Info);

   --  Content-bind the complete owner receipt; an identifier alone grants no authority.
   --  @param Value Receipt obtained from Inspect.
   --  @return Domain-separated SHA-256, or empty for an empty report.
   function Identity (Value : Report) return String;

   --  Render the complete candidate-verification-v1 owner receipt.
   --  @param Value Receipt obtained from Inspect.
   --  @return Canonical JSON, or empty for an empty report; no decoder can construct a passing report.
   function Encoded (Value : Report) return String;

private

   type Report is record
      JSON : Ada.Strings.Unbounded.Unbounded_String;
   end record;

end Model_Runner.Framework.Candidate_Verification;
