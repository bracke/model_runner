with Ada.Strings.Unbounded;

with Model_Runner.Errors;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Transitions;

--  What the project is meant to be: specifications, requirements and
--  decisions, kept apart from any conversation.
--
--  The three share a shape. Each is proposed as a candidate with a stable
--  identifier -- SPEC-, REQ- or DEC-, a key and a number -- moves through a
--  lifecycle of its own, and is changed by a new revision that keeps the
--  one before it: a revision's text is never rewritten, and a copy of each
--  earlier revision stays where it was. What a revision means normatively
--  -- its text and its criteria -- is fingerprinted, so a change of wording
--  can be told from a change of meaning.
--
--  Requirements move from candidate through accepted and implemented to
--  verified. A revision that changes a requirement's meaning undoes what
--  no longer applies: new criteria make a verified requirement implemented
--  again, since the evidence was for the old ones; a new statement sends
--  an implemented or verified one back to accepted, since the
--  implementation was for the old one. Neither is a rewrite of what
--  happened: the earlier revision and its events stay as they were.
--
--  A decision that replaces another says so, and the one replaced is
--  superseded rather than deleted. The accepted decisions that apply to a
--  component are what a task working on it is told.
package Model_Runner.Framework.Intent is
   --  What the project is meant to be: specifications, requirements and
   --  decisions, kept apart from any conversation.

   --  Which register an entity is in.
   --  @enum Specification Specification register with SPEC identifiers.
   --  @enum Requirement Requirement register with REQ identifiers and acceptance criteria.
   --  @enum Decision Decision register with DEC identifiers and rationale.
   type Intent_Kind is (Specification, Requirement, Decision);

   --  Give an entity another identifier: its record kept under the new
   --  one, the old one gone, and every entry linked to it linked to the
   --  new -- what a document's own identifier asks for where an earlier
   --  reading gave that number to another.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Kind Which register.
   --  @param Old_Id Its identifier now.
   --  @param New_Id The identifier it takes.
   --  @param Status Framework_Not_Found when there is no such entity,
   --    Framework_Input_Invalid when the new one is taken or is no
   --    identifier of that register.
   procedure Renumber
     (Item   : Stores.Store;
      Change : in out Stores.Transaction;
      Kind   : Intent_Kind;
      Old_Id : String;
      New_Id : String;
      Status : out Model_Runner.Errors.Error_Info);

   --  What an entity is linked to.
   --  @enum Dependency Another intent entity on which this one depends.
   --  @enum Component Component to which the entity applies.
   --  @enum Implementation Implementation reference serving the entity.
   --  @enum Task_Link Task serving the entity.
   --  @enum Test Test reference checking the entity.
   --  @enum Verification Verification evidence linked to the entity.
   type Link_Kind is
     (Dependency,
      Component,
      Implementation,
      Task_Link,
      Test,
      Verification);

   --  One entity, as read.
   --  @field Kind Register from which the entity was read.
   --  @field Id Stable identifier within that register.
   --  @field Revision Persisted revision number.
   --  @field State Current lifecycle state.
   --  @field Title Display title of the current revision.
   --  @field Provenance Source key used to recognize the same imported entity again.
   --  @field Superseded_By Identifier of the entity that replaced this one, or empty.
   type Entity is record
      Kind        : Intent_Kind := Requirement;
      Id          : Ada.Strings.Unbounded.Unbounded_String;
      Revision    : Natural := 0;
      State       : Ada.Strings.Unbounded.Unbounded_String;
      Title       : Ada.Strings.Unbounded.Unbounded_String;

      --  What it says: a specification's text, a requirement's statement,
      --  a decision's ruling.
      Text        : Ada.Strings.Unbounded.Unbounded_String;

      --  What it is judged by: a requirement's acceptance criteria, a
      --  decision's rationale, a specification's nothing.
      Criteria    : Ada.Strings.Unbounded.Unbounded_String;

      --  Where it came from, and the key that says it is the same thing
      --  when it comes again.
      Source      : Ada.Strings.Unbounded.Unbounded_String;
      Provenance  : Ada.Strings.Unbounded.Unbounded_String;

      --  What it applies to: "project", or a component's name.
      Scope       : Ada.Strings.Unbounded.Unbounded_String;

      --  The fingerprint of Text and Criteria.
      Meaning     : Ada.Strings.Unbounded.Unbounded_String;

      --  The entity this one replaces, and the one that replaced it.
      Supersedes    : Ada.Strings.Unbounded.Unbounded_String;
      Superseded_By : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   --  What a revision did beyond itself.
   --  @field After Lifecycle state after the revision was applied.
   type Impact is record
      --  Whether the meaning changed, and not only the wording around it.
      Normative     : Boolean := False;

      --  The state before and after.
      Before        : Ada.Strings.Unbounded.Unbounded_String;
      After         : Ada.Strings.Unbounded.Unbounded_String;

      --  Whether verification that applied no longer does.
      Invalidated   : Boolean := False;
   end record;

   --  The word a kind is written as, and the namespace of its identifiers.
   --
   --  @param Kind The kind.
   --  @return SPEC, REQ or DEC.
   function Namespace (Kind : Intent_Kind) return String;

   --  The default lifecycle of a kind.
   --
   --  @param Kind The kind.
   --  @return Its machine.
   function Machine_Of (Kind : Intent_Kind) return Transitions.Machine;

   --  The requirement states the harness itself gives meaning to, which a
   --  project cannot take away: candidate, accepted, implemented, verified,
   --  blocked, obsolete and rejected.
   --
   --  @return Them.
   function Core_Requirement_States return Name_Lists.Vector;

   --  The core state a requirement's state counts as for the work that
   --  serves it: a core state itself, and a project's own the core state its
   --  meaning begins with, as map requirement.state.in_review = accepted,
   --  and waiting for sign-off.
   --
   --  @param Item The store.
   --  @param State The state.
   --  @return The core state.
   function Counts_As (Item : Stores.Store; State : String) return String;

   --  A kind's lifecycle in a project: the default one, and for
   --  requirements what the project's policy adds -- a state of its own
   --  with what it means, map requirement.state.NAME = MEANING, and moves
   --  to and from it, a line FROM -> TO each of set
   --  requirement.transitions. Nothing it adds changes what the core states
   --  mean; a state without a stated meaning is not added.
   --
   --  @param Item The store.
   --  @param Kind The kind.
   --  @return Its machine.
   function Lifecycle_Of
     (Item : Stores.Store;
      Kind : Intent_Kind) return Transitions.Machine;

   --  The state a kind starts in.
   --
   --  @param Kind The kind.
   --  @return candidate, for every kind.
   function First_State (Kind : Intent_Kind) return String;

   --  Propose an entity.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Kind Which register.
   --  @param Key What it belongs to, as PARSER; empty for none.
   --  @param Title A line to show it by.
   --  @param Text What it says.
   --  @param Criteria What it is judged by; may be empty.
   --  @param Source Where it came from, as a file or "user".
   --  @param Provenance What makes it the same thing when it comes again;
   --    may be empty.
   --  @param Scope "project" or a component's name.
   --  @param Id Its identifier.
   --  @param Status Framework_Identifier_Invalid when the key makes none.
   --  @param Given The identifier a source already gives it, kept where it
   --    is one of this kind's and nothing has it yet; otherwise one is
   --    made. A made one is never one something already has.
   procedure Propose
     (Item       : Stores.Store;
      Change     : in out Stores.Transaction;
      Kind       : Intent_Kind;
      Key        : String;
      Title      : String;
      Text       : String;
      Criteria   : String;
      Source     : String;
      Provenance : String;
      Scope      : String;
      Id         : out Ada.Strings.Unbounded.Unbounded_String;
      Status     : out Model_Runner.Errors.Error_Info;
      Given      : String := "");

   --  Read an entity's current revision.
   --
   --  @param Item The store.
   --  @param Kind Which register.
   --  @param Id Its identifier.
   --  @param Value The entity.
   --  @param Status Framework_Not_Found when there is none.
   procedure Read
     (Item   : Stores.Store;
      Kind   : Intent_Kind;
      Id     : String;
      Value  : out Entity;
      Status : out Model_Runner.Errors.Error_Info);

   --  The state an entity is in.
   --
   --  @param Item The store.
   --  @param Kind Which register.
   --  @param Id Its identifier.
   --  @return Its state, or the empty string when there is none.
   function State_Of (Item : Stores.Store; Kind : Intent_Kind; Id : String) return String;

   --  What an entity governs: the setting and its ruling.
   --
   --  @param Item The store.
   --  @param Kind Which register.
   --  @param Id Its identifier.
   --  @return SETTING = RULING, or the empty string when it governs none.
   function Governs (Item : Stores.Store; Kind : Intent_Kind; Id : String) return String;

   --  Why an entity is blocked, as the person who blocked it said.
   --
   --  @param Item The store.
   --  @param Kind Which register.
   --  @param Id Its identifier.
   --  @return The reason, or "" for none given or not blocked.
   function Blocked_Because (Item : Stores.Store; Kind : Intent_Kind; Id : String) return String;

   --  Who last accepted or rejected an entity, as its move recorded it.
   --
   --  @param Item The store.
   --  @param Kind Which register.
   --  @param Id Its identifier.
   --  @param Move "accepted" or "rejected".
   --  @return The one named for that move; "" where nobody is.
   function Moved_By (Item : Stores.Store; Kind : Intent_Kind; Id : String; Move : String) return String;

   --  What else an entity governs, besides the setting Governs gives: a
   --  decision may rule on several, each kept.
   --
   --  @param Item The store.
   --  @param Kind Which register.
   --  @param Id Its identifier.
   --  @return Each as SETTING = RULING, with (over ...) where it says so.
   function Also_Governs (Item : Stores.Store; Kind : Intent_Kind; Id : String) return Name_Lists.Vector;

   --  Move an entity through its lifecycle, with the event that says so.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Kind Which register.
   --  @param Id Its identifier.
   --  @param Next The state to move to.
   --  @param Granted The policies the move may use.
   --  @param Status Framework_Transition_Invalid when the move is not one.
   --  @param Actor Who moved it, as Transitions.Apply keeps it.
   --  @param Reason Why, kept with it as blocked_because while it is blocked.
   procedure Move
     (Item    : Stores.Store;
      Change  : in out Stores.Transaction;
      Kind    : Intent_Kind;
      Id      : String;
      Next    : String;
      Granted : Transitions.Permissions;
      Status  : out Model_Runner.Errors.Error_Info;
      Actor   : String := "";
      Reason  : String := "");

   --  Change what an entity says, as its next revision, keeping a copy of
   --  the revision it replaces and undoing what the change leaves no
   --  longer true.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Kind Which register.
   --  @param Id Its identifier.
   --  @param Title The new title.
   --  @param Text The new text.
   --  @param Criteria The new criteria.
   --  @param Result What else changed.
   --  @param Status Framework_Transition_Invalid when an obsolete or
   --    superseded entity is revised.
   procedure Revise
     (Item     : Stores.Store;
      Change   : in out Stores.Transaction;
      Kind     : Intent_Kind;
      Id       : String;
      Title    : String;
      Text     : String;
      Criteria : String;
      Result   : out Impact;
      Status   : out Model_Runner.Errors.Error_Info);

   --  Place an entity in another scope -- the project, or a component --
   --  as its next revision.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Kind Which register.
   --  @param Id Its identifier.
   --  @param Scope project, or a component's name.
   --  @param Status Framework_Transition_Invalid for one retired.
   procedure Rescope
     (Item   : Stores.Store;
      Change : in out Stores.Transaction;
      Kind   : Intent_Kind;
      Id     : String;
      Scope  : String;
      Status : out Model_Runner.Errors.Error_Info);

   --  Take a link off an entity, as its next revision.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Kind Which register.
   --  @param Id Its identifier.
   --  @param Relation What kind of link.
   --  @param Target What it links to.
   --  @param Status Framework_Not_Found when there is no such entity, or it
   --    has no such link.
   procedure Unlink
     (Item     : Stores.Store;
      Change   : in out Stores.Transaction;
      Kind     : Intent_Kind;
      Id       : String;
      Relation : Link_Kind;
      Target   : String;
      Status   : out Model_Runner.Errors.Error_Info);

   --  Link an entity to something, as its next revision.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Kind Which register.
   --  @param Id Its identifier.
   --  @param Relation What kind of link.
   --  @param Target What it links to.
   --  @param Status Framework_Not_Found when there is no such entity.
   procedure Link
     (Item     : Stores.Store;
      Change   : in out Stores.Transaction;
      Kind     : Intent_Kind;
      Id       : String;
      Relation : Link_Kind;
      Target   : String;
      Status   : out Model_Runner.Errors.Error_Info);

   --  What an entity is linked to.
   --
   --  @param Item The store.
   --  @param Kind Which register.
   --  @param Id Its identifier.
   --  @param Relation What kind of link.
   --  @return The targets, in the order they were linked.
   function Links
     (Item     : Stores.Store;
      Kind     : Intent_Kind;
      Id       : String;
      Relation : Link_Kind) return Name_Lists.Vector;

   --  Say what an entity rules on a subject, as its next revision: the
   --  statement authority resolution sets against the others about it.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Kind Which register.
   --  @param Id Its identifier.
   --  @param Subject What it governs, as scalar.build.command.
   --  @param Ruling What it says about it; empty takes its ruling on
   --    Subject off.
   --  @param Overrides The source whose statement it knowingly overrides;
   --    empty for none.
   --  @param Status Framework_Not_Found when there is no such entity.
   procedure Govern
     (Item      : Stores.Store;
      Change    : in out Stores.Transaction;
      Kind      : Intent_Kind;
      Id        : String;
      Subject   : String;
      Ruling    : String;
      Overrides : String;
      Status    : out Model_Runner.Errors.Error_Info);

   --  Replace an accepted entity with another, which is accepted in its
   --  place; the one replaced is superseded and says by what.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Kind Specification or Decision.
   --  @param Old_Id What is replaced.
   --  @param New_Id What replaces it.
   --  @param Status Framework_Transition_Invalid when either cannot move.
   procedure Supersede
     (Item   : Stores.Store;
      Change : in out Stores.Transaction;
      Kind   : Intent_Kind;
      Old_Id : String;
      New_Id : String;
      Status : out Model_Runner.Errors.Error_Info);

   --  The entities of a register, current revisions only.
   --
   --  @param Item The store.
   --  @param Kind Which register.
   --  @param State Only those in this state; empty for all.
   --  @return Their identifiers, sorted.
   function List
     (Item  : Stores.Store;
      Kind  : Intent_Kind;
      State : String := "") return Name_Lists.Vector;

   --  The entity that came from a provenance key, if one did.
   --
   --  @param Item The store.
   --  @param Kind Which register.
   --  @param Provenance The key.
   --  @return Its identifier, or the empty string.
   function Find_By_Provenance
     (Item       : Stores.Store;
      Kind       : Intent_Kind;
      Provenance : String) return String;

   --  The accepted decisions that apply to a component: its own and the
   --  project's.
   --
   --  @param Item The store.
   --  @param Component The component; empty for the project's alone.
   --  @return Their identifiers, sorted.
   function Applicable_Decisions
     (Item      : Stores.Store;
      Component : String) return Name_Lists.Vector;

end Model_Runner.Framework.Intent;
