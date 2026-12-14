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

   --  Independently rehash the complete current project against an already retained candidate's SHA-256 inventory.
   --  This checks source facts after integration and grants no recovery or other mutation authority.
   --  @param Item Open native store; read-only inspection is sufficient.
   --  @param Value Exact retained candidate descriptor.
   --  @param Status Missing, substituted, added, removed or changed selected source is refused.
   procedure Validate_Integrated
     (Item : Stores.Store; Value : Descriptor; Status : out Model_Runner.Errors.Error_Info);

   --  Compare the complete current project with a candidate plus an explicit original-file overlay.
   --  A named path absent from Root is an expected removal; every other candidate file remains exact.
   --  This inspects facts only and grants no permission to alter the project or construct a mutation permit.
   --  @param Item Open native store; read-only inspection is sufficient.
   --  @param Value Exact retained candidate descriptor.
   --  @param Root Independently validated original-file directory, never inferred from caller paths.
   --  @param Paths Complete sorted unique set of paths already restored by the owning journal engine.
   --  @param Status Added, missing, changed, linked or unbounded evidence is refused.
   procedure Validate_Overlay
     (Item : Stores.Store; Value : Descriptor; Root : String; Paths : Name_Lists.Vector;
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

   --  Validate a canonical relative source path using the same rules as candidate manifests.
   --  @param Path Untrusted project-relative path.
   --  @return False for traversal, controls, invalid UTF-8, indirection syntax or an exhausted path bound.
   function Safe_Path (Path : String) return Boolean;

   --  Inspect one ordinary file without following a symlink component. Identity and revision are checked
   --  before and after the streamed read; this is evidence only and grants no mutation authority.
   --  @param Path Absolute file path.
   --  @param Digest Complete SHA-256, empty on failure.
   --  @param Bytes Byte count, bounded by the native 256-MiB per-file export limit.
   --  @param Executable Exact executable permission bits.
   --  @param Status Missing, changing, linked, oversized or unreadable files are refused.
   procedure File_Hash
     (Path : String; Digest : out Ada.Strings.Unbounded.Unbounded_String; Bytes, Executable : out Natural;
      Status : out Model_Runner.Errors.Error_Info);

   --  Hash the complete bounded native candidate source selection without exporting or changing it.
   --  @param Root Nonempty ordinary source directory; relative paths use the current directory without resolving links.
   --  @param Digest Domain-separated SHA-256 of every sorted path, complete file hash, size and executable mode.
   --  @param Status Unsafe, linked, changing, incomplete or over-budget source produces no digest.
   procedure Source_Digest
     (Root : String;
      Digest : out Ada.Strings.Unbounded.Unbounded_String;
      Status : out Model_Runner.Errors.Error_Info);

   --  Complete native source selection, captured by the owner; an absent inventory has no digest.
   --  This is source evidence only, distinct from AQ registered-source freshness and integration authority.
   type Source_Inventory is private;

   --  One ordinary file in the complete, path-sorted native selection.
   --  @field Path Canonical project-relative path.
   --  @field SHA256 Complete file-byte digest.
   --  @field Bytes Exact bounded byte count.
   --  @field Executable Exact executable permission bits, masked by octal 111.
   type Source_File is record
      Path, SHA256 : Ada.Strings.Unbounded.Unbounded_String;
      Bytes, Executable : Natural := 0;
   end record;

   --  Capture the same bounded selection used by exports and Source_Digest, without modifying source or state.
   --  @param Root Nonempty ordinary source directory; symbolic-link components are refused.
   --  @param Value Complete snapshot, cleared on every failure, including failures after partial traversal.
   --  @param Status Unsafe, linked, unreadable, changing or over-budget inputs fail closed.
   procedure Inspect_Source
     (Root : String; Value : out Source_Inventory; Status : out Model_Runner.Errors.Error_Info);

   --  Project the complete manifest of an owner-validated descriptor without accepting caller-supplied files.
   --  @param Value Descriptor returned by Export or Read; retained descriptors do not prove later freshness.
   --  @return Immutable declared inventory, absent for an empty descriptor; Read rehashes the actual export.
   function Inventory_Of (Value : Descriptor) return Source_Inventory;

   --  Return the existing native-candidate-source-inventory-v1 digest without changing its domain or selection.
   --  @param Value Complete owner snapshot.
   --  @return SHA-256, or empty for an absent snapshot; an empty captured directory still has a digest.
   function Source_Digest (Value : Source_Inventory) return String;

   --  Return the number of entries in the complete selection.
   --  @param Value Owner snapshot.
   --  @return Complete count; zero for an absent snapshot or an empty captured directory.
   function File_Count (Value : Source_Inventory) return Natural;

   --  Read one immutable manifest entry without returning a partial file on failure.
   --  @param Value Complete owner snapshot.
   --  @param Index One-based ordinal in canonical path order.
   --  @param Entry_Value Exact path, bytes, full digest and executable bits; cleared on failure.
   --  @param Status Absent snapshots and out-of-range ordinals return an integrity failure.
   procedure File_At
     (Value : Source_Inventory; Index : Natural; Entry_Value : out Source_File;
      Status : out Model_Runner.Errors.Error_Info);

   --  Recapture the entire native selection and compare it with a previous owner snapshot.
   --  @param Root Explicit source directory; callers retain their separate project and execution bindings.
   --  @param Value Previously captured complete inventory; no timestamp supplied by the caller is accepted.
   --  @return False for missing evidence or any changed, unreadable, unsafe or over-budget selection.
   function Is_Current (Root : String; Value : Source_Inventory) return Boolean;

private
   type Source_Inventory is record
      Files : Records.Item;
      Digest : Ada.Strings.Unbounded.Unbounded_String;
   end record;
   type Descriptor is record
      Record_Value : Records.Item;
   end record;
end Model_Runner.Framework.Candidates;
