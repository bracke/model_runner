with Ada.Strings.Unbounded;
private with Model_Runner.Framework.Records;

with Model_Runner.Errors;
with Model_Runner.Framework.Stores;

--  Content-bound exports of ended native workspace executions. An export is
--  evidence of bytes and provenance; it grants no assessment or integration authority.
package Model_Runner.Framework.Candidates is
   --  The exact native execution requested by the caller. Every field is required.
   --  @field Project_Id Native project identity.
   --  @field Task_Id Native task identity.
   --  @field Generation Exact task execution generation.
   --  @field Workspace_Id Workspace owned by that execution.
   --  @field Invocation_Id Completed native invocation in that workspace.
   type Execution is record
      Project_Id    : Ada.Strings.Unbounded.Unbounded_String;
      Task_Id       : Ada.Strings.Unbounded.Unbounded_String;
      Generation    : Ada.Strings.Unbounded.Unbounded_String;
      Workspace_Id  : Ada.Strings.Unbounded.Unbounded_String;
      Invocation_Id : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   --  A versioned descriptor with a complete, sorted SHA-256 file manifest.
   type Descriptor is private;

   --  Boundaries used by deterministic owner recovery tests.
   --  @enum Intent_Kept Intent is durable and copying has not begun.
   --  @enum Tree_Kept Exported bytes are durable and the outcome has not committed.
   type Checkpoint is (Intent_Kept, Tree_Kept);
   --  A fault or concurrent change injected once at a candidate boundary.
   type Checkpoint_Action is access procedure;
   --  Arm one boundary, replacing its previous action. Actions are removed
   --  before invocation and run outside any record transaction or protected action.
   --  @param Where Candidate boundary to arm.
   --  @param Doing One action for the next export reaching this boundary.
   procedure Arm_Checkpoint (Where : Checkpoint; Doing : not null Checkpoint_Action);
   --  Clear an action, including during exception cleanup in a test.
   --  @param Where Candidate boundary to disarm.
   procedure Disarm_Checkpoint (Where : Checkpoint);

   --  Export one completed invocation's active workspace into private native
   --  runtime storage. Persist intent, copy without an open transaction, verify
   --  source and destination, then commit the receipt. Exact retries reconcile
   --  the same intent; changed content cannot replace a candidate. The original
   --  project and workspace are never integrated or modified.
   --  @param Item Exclusively opened writable project store.
   --  @param Expected Exact execution identities; no inferred generation or workspace.
   --  @param Value Complete descriptor on success, empty on failure.
   --  @param Status Missing, incompatible, changed or unbounded evidence is refused.
   procedure Export
     (Item     : in out Stores.Store;
      Expected : Execution;
      Value    : out Descriptor;
      Status   : out Model_Runner.Errors.Error_Info);

   --  Read and independently rehash an already committed candidate. This works
   --  with a read-only store and after the original workspace has been released.
   --  @param Item Open native store.
   --  @param Id The exact candidate SHA-256 identity.
   --  @param Value Descriptor only when every exported byte still agrees.
   --  @param Status Missing receipt, unknown contract or changed bytes is an error.
   procedure Read
     (Item   : Stores.Store;
      Id     : String;
      Value  : out Descriptor;
      Status : out Model_Runner.Errors.Error_Info);

   --  Recover the exact execution sealed into a validated descriptor.
   --  @param Value Descriptor obtained from Export or Read.
   --  @return Its five native identities, empty for an empty descriptor.
   function Execution_Of (Value : Descriptor) return Execution;

   --  Check that the execution still owns the active workspace and that its
   --  complete bytes and native provenance still equal the sealed descriptor.
   --  This grants no authority and writes no records or files.
   --  @param Item Exclusively opened writable native store.
   --  @param Value Descriptor obtained from Export or Read.
   --  @param Status Changed, inactive or missing native evidence is refused.
   procedure Validate_Active
     (Item   : Stores.Store;
      Value  : Descriptor;
      Status : out Model_Runner.Errors.Error_Info);

   --  Return the content identity retained by a validated export.
   --  @param Value Descriptor obtained from Export or Read.
   --  @return Candidate identity, empty for an empty descriptor.
   function Identity (Value : Descriptor) return String;
   --  Resolve a validated candidate's source directory within its owning store.
   --  @param Item Open native store.
   --  @param Value Validated descriptor.
   --  @return The exported source directory under this store, never a stored absolute path.
   function Source_Root (Item : Stores.Store; Value : Descriptor) return String;
   --  Serialize the canonical native descriptor, including its content identity.
   --  @param Value Descriptor obtained from Export or Read.
   --  @return Canonical model_runner.candidate-export record, version 1.
   function Encoded (Value : Descriptor) return String;

   --  Render the public versioned descriptor and resolved source directory as JSON.
   --  @param Item Open native store containing this candidate.
   --  @param Value Validated descriptor.
   --  @return native-candidate-v1 JSON with exact native metadata and the complete file manifest.
   function JSON (Item : Stores.Store; Value : Descriptor) return String;

private
   type Descriptor is record
      Record_Value : Records.Item;
   end record;
end Model_Runner.Framework.Candidates;
