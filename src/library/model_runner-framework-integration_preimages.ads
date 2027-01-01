with Model_Runner.Errors;
with Model_Runner.Framework.Qualified_Integration;
with Model_Runner.Framework.Stores;
private with Model_Runner.Framework.Records;

--  Immutable original bytes for qualified integrations; retaining or reading them grants no rollback authority.
package Model_Runner.Framework.Integration_Preimages is
   --  The native owner captures these bytes before application and commits their receipt with integration.
   type Descriptor is private;

   --  Retain the complete native integration journal's original files, permissions and explicit absences.
   --  @param Item Exclusively opened native store.
   --  @param Change The integration's existing native transaction; no independent commit is performed here.
   --  @param Granted Exact still-valid opaque integration permit.
   --  @param Value Complete immutable descriptor on success, empty on failure.
   --  @param Status Missing, changed, linked or unbounded originals prevent integration before its first write.
   --  @param Base Where the workspace keeps the files as they were when it was made, by which a file's mode is
   --  the work's or stays the project's; "" when there is none, and every mode is then the work's.
   procedure Capture
     (Item : Stores.Store; Change : in out Stores.Transaction;
      Granted : Qualified_Integration.Permit; Value : out Descriptor;
      Status : out Model_Runner.Errors.Error_Info; Base : String := "");

   --  Read one exact committed integration's preimages, independently verifying every retained byte and mode.
   --  @param Item Open native store; read-only access is sufficient.
   --  @param Integration_Operation Exact original native integration operation, never a latest lookup.
   --  @param Value Complete immutable descriptor, empty on failure.
   --  @param Status Missing, ambiguous, unsupported, corrupt or incomplete evidence is refused.
   procedure Read
     (Item : Stores.Store; Integration_Operation : String; Value : out Descriptor;
      Status : out Model_Runner.Errors.Error_Info);

   --  Serialize the complete retained descriptor without granting permission to restore it.
   --  @param Value Validated native descriptor.
   --  @return Canonical model_runner.integration-preimage version-one record, empty for an empty descriptor.
   function Encoded (Value : Descriptor) return String;

   --  Bind the complete canonical descriptor, including all original file facts and the authorized request.
   --  @param Value Validated native descriptor.
   --  @return SHA-256 identity, empty for an empty descriptor.
   function Identity (Value : Descriptor) return String;

   --  Resolve the validated original file tree within its owning store. Explicit absences have no file there.
   --  @param Item Open native store containing this descriptor.
   --  @param Value Validated native descriptor.
   --  @return Owner-derived source directory; empty for an empty or foreign descriptor or a closed store.
   function Source_Root (Item : Stores.Store; Value : Descriptor) return String;
private
   type Descriptor is record
      Data : Records.Item;
   end record;
end Model_Runner.Framework.Integration_Preimages;
