private with Ada.Containers.Vectors;

with Ada.Strings.Unbounded;

with Model_Runner.Framework.Stores;

--  What in the project state does not hold together.
--
--  The check reads the whole state and reports each thing it finds wrong,
--  without changing anything and without asking a model. What it finds is
--  said by kind and subject, so a caller can list it, count it or refuse
--  to go on. Each phase of the framework adds the checks its own state
--  needs; these are the ones every state has.
package Model_Runner.Framework.Consistency is
   --  What in the project state does not hold together.

   --  What is wrong.
   --  @enum Schema_Mismatch A retained record does not satisfy its declared schema.
   --  @enum Duplicate_Identifier State contains conflicting uses of one entity identity.
   --  @enum Incomplete_Transaction A transaction has not reached a consistent completed state.
   --  @enum Index_Mismatch A derived index disagrees with authoritative state.
   --  @enum Stale_Lease A retained lease no longer represents its recorded owner.
   --  @enum Undefined_Requirement A task or link names a requirement the project does not hold.
   --  @enum Retired_Requirement Open work still serves a retired requirement.
   --  @enum Conflicting_Authority Standing rulings conflict without a declared override.
   --  @enum Unapplied_Ruling A governing ruling does not agree with the effective configuration.
   --  @enum Unknown_Task_Reference A retained reference names no known task.
   --  @enum Cyclic_Dependency Task dependencies form a cycle.
   --  @enum Invalid_Task_Kind A retained task names a kind absent from the configuration.
   --  @enum Invalid_Task_Field A retained task field violates the kind schema.
   --  @enum Missing_Symbol A recorded implementation or test symbol is absent from the repository graph.
   --  @enum Missing_File A referenced project file is absent.
   --  @enum Missing_Evidence Required independent evidence is absent.
   --  @enum Stale_Verification Retained verification no longer applies to the current work.
   --  @enum Completed_Without_Gate A completed task lacks a satisfied completion gate.
   --  @enum Workspace_Assignment A workspace assignment disagrees with retained task or agent state.
   --  @enum Agent_Assignment An agent assignment disagrees with retained task state.
   --  @enum Unprovable_Result A retained result lacks the provenance needed to establish its claim.
   --  @enum Permission_Widening Task permissions exceed the governing grants.
   --  @enum Permission_Withheld An assigned operation requires a capability currently withheld.
   --  @enum Missing_Component A task names a component the project does not define.
   --  @enum Ready_With_Open_Dependency A task marked ready still waits on unfinished work.
   --  @enum Waits_On_Ended_Part A parent remains held by a part that has already ended.
   --  @enum Unserved_Requirement An accepted requirement has no task serving it.
   type Finding_Kind is
     (Schema_Mismatch,
      Duplicate_Identifier,
      Incomplete_Transaction,
      Index_Mismatch,
      Stale_Lease,
      Undefined_Requirement,
      Retired_Requirement,
      Conflicting_Authority,
      Unapplied_Ruling,
      Unknown_Task_Reference,
      Cyclic_Dependency,
      Invalid_Task_Kind,
      Invalid_Task_Field,
      Missing_Symbol,
      Missing_File,
      Missing_Evidence,
      Stale_Verification,
      Completed_Without_Gate,
      Workspace_Assignment,
      Agent_Assignment,
      Unprovable_Result,
      Permission_Widening,
      Permission_Withheld,
      Missing_Component,
      Ready_With_Open_Dependency,
      Waits_On_Ended_Part,
      Unserved_Requirement);

   --  One thing found wrong.
   --  @field Kind Consistency rule that found the problem.
   type Finding is record
      Kind    : Finding_Kind := Schema_Mismatch;

      --  What it is about: a record's place, an entity, a resource.
      Subject : Ada.Strings.Unbounded.Unbounded_String;

      --  What exactly.
      Detail  : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   --  What a check found.
   type Finding_List is private;

   --  The word a kind of finding is written as.
   --
   --  @param Kind The kind.
   --  @return Its word, as duplicate_identifier.
   function Kind_Word (Kind : Finding_Kind) return String;

   --  Check an open store.
   --
   --  @param Item The store.
   --  @return What was found; empty when the state holds together.
   function Check (Item : Stores.Store) return Finding_List;

   --  How many findings a list holds.
   --
   --  @param From The list.
   --  @return The count.
   function Length (From : Finding_List) return Natural;

   --  One finding.
   --
   --  @param From The list.
   --  @param Index 1 .. Length.
   --  @return The finding.
   function Element (From : Finding_List; Index : Positive) return Finding;

private

   package Finding_Vectors is new Ada.Containers.Vectors
     (Index_Type => Positive, Element_Type => Finding);

   type Finding_List is record
      Findings : Finding_Vectors.Vector;
   end record;

end Model_Runner.Framework.Consistency;
