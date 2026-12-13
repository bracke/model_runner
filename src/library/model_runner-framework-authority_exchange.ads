with Ada.Strings.Unbounded;
with Model_Runner.Errors;
with Model_Runner.Framework.Authority_Contracts;
with Model_Runner.Framework.Records;
with Model_Runner.Framework.Stores;

--  The existing bounded native harness transport to the operator's content-pinned independent authority.
package Model_Runner.Framework.Authority_Exchange is
   --  Run only the explicitly selected integration or recovery authority command.
   --  @param Item Exclusively opened writable native store; the authority must never reopen it recursively.
   --  @param Contract Explicit operation domain and command, never a caller-provided executable or shell.
   --  @param Binding Complete owner-generated request; the owning authorizer checks its facts before and after.
   --  @param Excluded_Roots Complete execution/source roots outside which verifier and authority database must lie.
   --  @param Payload Complete bounded authority stdout on success, empty on failure; no permit is constructed.
   --  @param Status Missing, changing, unsafe, unavailable or unsuccessful authority is refused.
   procedure Run
     (Item : Stores.Store; Contract : Authority_Contracts.Contract_Kind; Binding : Records.Item;
      Excluded_Roots : Name_Lists.Vector; Payload : out Ada.Strings.Unbounded.Unbounded_String;
      Status : out Model_Runner.Errors.Error_Info);
end Model_Runner.Framework.Authority_Exchange;
