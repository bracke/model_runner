with Model_Runner.Errors;
with Model_Runner.Framework.Records;

--  What a record of each kind must hold.
--
--  A schema names the fields a record keeps: which must be there, which
--  may be, and what each holds -- text, a number, an identifier, or one of
--  a fixed set of words. It also says what becomes of a field it does not
--  name. Most schemas keep such a field as it was, so that state written
--  by a later build is not stripped by an earlier one rewriting it; a few,
--  whose every field means something, refuse it. A field in an extension
--  namespace -- a name with a colon in it -- is always kept. Neither kind
--  of unknown field is ever acted on.
--
--  A record says which version of its schema it keeps to. One written to a
--  later version than this build knows is refused, rather than read as if
--  it meant what an earlier version would have meant by it.
package Model_Runner.Framework.Schemas is
   --  What a record of each kind must hold.

   --  The state root's own record.
   Root_Schema : constant String := "framework.root";

   --  The project's identity.
   Identity_Schema : constant String := "project.identity";

   --  One fact about the project.
   Fact_Schema : constant String := "project.fact";

   --  One stored result.
   Result_Schema : constant String := "result.object";

   --  The derived index of every entity in the state.
   Index_Schema : constant String := "index.entities";

   --  One of the derived indexes that are looked up: what it was built
   --  from, and its entries.
   Derived_Index_Schema : constant String := "index.derived";

   --  A derivation kept to be used again, and the record saying which one
   --  of a kind and subject is the latest.
   Derivation_Schema      : constant String := "derived.artifact";
   --  Schema of the latest derivation pointer for a kind and subject.
   Derivation_Head_Schema : constant String := "derived.head";

   --  What was learned while working.
   Observation_Schema : constant String := "knowledge.observation";

   --  A project's resolved configuration, current or of one revision.
   Configuration_Schema : constant String := "project.configuration";

   --  An explicitly governed configuration. Older harnesses refuse this
   --  schema instead of ignoring its mandatory integration authority.
   Qualified_Configuration_Schema : constant String := "project.qualified-configuration";

   --  A specification, requirement or decision.
   Intent_Schema : constant String := "intent.entity";

   --  An explicit instruction a person gave, which outranks everything
   --  else about its subject while it stands.
   Instruction_Schema : constant String := "authority.instruction";

   --  A task's definition, and its runtime state.
   Task_Definition_Schema : constant String := "task.definition";
   --  Schema of a task runtime record.
   Task_Runtime_Schema    : constant String := "task.runtime";

   --  The derived cache of which tasks are ready.
   Readiness_Schema : constant String := "index.readiness";

   --  The derived graph of the repository's files, units and symbols.
   Repository_Schema : constant String := "index.repository";

   --  A context manifest, and a call made to a model.
   Manifest_Record_Schema : constant String := "context.manifest";
   --  Schema of a persisted model invocation.
   Invocation_Schema      : constant String := "model.invocation";

   --  What a verification run found, kept as it was.
   Evidence_Schema : constant String := "verification.evidence";

   --  An agent: who worked on which task, and how it ended.
   Agent_Schema : constant String := "runtime.agent";

   --  A workspace an agent writes in.
   Workspace_Schema : constant String := "runtime.workspace";

   --  One event.
   Event_Schema : constant String := "event.record";

   --  A lease on a resource, held by one owner until it expires.
   Lease_Schema : constant String := "runtime.lease";

   --  The events one consumer has acted on.
   Consumption_Schema : constant String := "runtime.consumed";

   --  The list of changes a transaction is making.
   Manifest_Schema : constant String := "journal.manifest";

   --  The version of a schema this build writes and reads.
   --
   --  @param Schema_Id The schema.
   --  @return Its version, or zero when this build does not know it.
   function Current_Version (Schema_Id : String) return Natural;

   --  One step of a schema's history: what carries a record written at one
   --  version to the next -- renaming a field, giving a new one its value.
   --  It receives the record at its old version and returns it at the next.
   --  @param Value Old-version record updated to the next schema version.
   --  @param Status Migration result; failure prevents treating the record as migrated.
   type Migration_Step is access procedure
     (Value  : in out Records.Item;
      Status : out Model_Runner.Errors.Error_Info);

   --  Say how a schema's records are carried from one version to the next.
   --  The schema that changes registers its step here when it does, and a
   --  record written before the change is read forward through it.
   --
   --  @param Schema_Id The schema.
   --  @param From The version the step reads.
   --  @param Step What it does.
   procedure Register_Migration
     (Schema_Id : String;
      From      : Positive;
      Step      : Migration_Step);

   --  Carry a record forward, step by step, to a version of its schema.
   --
   --  @param Value The record, at its version on entry and at To_Version
   --    after.
   --  @param To_Version The version wanted.
   --  @param Status Framework_Format_Unsupported when a step on the way is
   --    missing, or the record is past To_Version.
   procedure Migrate
     (Value      : in out Records.Item;
      To_Version : Positive;
      Status     : out Model_Runner.Errors.Error_Info);

   --  Check a record against its schema.
   --
   --  @param Value The record.
   --  @param Origin Where it came from, for the diagnostic.
   --  @param Status Framework_Format_Unsupported when the record is of a
   --    later schema version than this build knows,
   --    Framework_Schema_Violation when it breaks its schema or names a
   --    schema nobody defined, and a success otherwise.
   procedure Validate
     (Value  : Records.Item;
      Origin : String;
      Status : out Model_Runner.Errors.Error_Info);

end Model_Runner.Framework.Schemas;
