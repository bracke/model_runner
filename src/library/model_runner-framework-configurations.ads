with Ada.Strings.Unbounded;

with Model_Runner.Errors;
with Model_Runner.Framework.Configuration_Records;
with Model_Runner.Framework.Records;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Templates;

--  What a project is configured as, and how it came to be.
--
--  Initializing a project resolves a composed template against the project
--  directory and what the caller supplied: discovery rules look at the
--  files that are there, each input takes the value it was given, else the
--  one discovery found, else its default, and every declaration has the
--  inputs it names written into it. What comes out is the Resolved Project
--  Configuration -- one record, whose revision is the configuration's
--  revision and whose fingerprint covers what it means and nothing about
--  where or when it was made -- together with the facts the templates and
--  the discovery established, and the directories and files the templates
--  ask for. From then on the project runs on that record, not on the
--  template: removing or changing the template changes nothing.
--
--  Within a value, ${name} is the input called name, and ${directory_name}
--  is the name of the project's directory. A project's name is its
--  project_name input when a template asks for one, and its directory's
--  name otherwise.
package Model_Runner.Framework.Configurations is
   --  What a project is configured as, and how it came to be.

   --  Names to values: the inputs given, found or resolved.
   package Value_Maps renames Configuration_Records.Value_Maps;

   --  What initializing a project will do.
   --  @field Discovered_Facts Facts established by discovery rather than template declarations.
   --  @field Files Paths and contents of files to write during initialization.
   type Plan is record
      --  What the project will be called.
      Project_Name  : Ada.Strings.Unbounded.Unbounded_String;

      --  Every input's value, secrets included.
      Inputs        : Value_Maps.Map;

      --  The inputs that are required and have no value.
      Missing       : Name_Lists.Vector;

      --  Why a missing input's default did not do, by input: the value it
      --  came to and what it broke.
      Missing_Why   : Value_Maps.Map;

      --  Facts to record: the templates' and what discovery found.
      Template_Facts   : Value_Maps.Map;
      Discovered_Facts : Value_Maps.Map;

      --  Directories to make and files to write in the project, by path.
      Directories   : Name_Lists.Vector;
      Files         : Value_Maps.Map;

      --  Files the templates have that are left out because the project
      --  has sources of its own, by path.
      Skipped_Files : Name_Lists.Vector;

      --  The configuration, at revision 1.
      Configuration : Records.Item;
   end record;

   --  What initialization did in the project directory.
   --  @field Made_Directories Directories actually created during initialization.
   --  @field Written_Files Files actually written during initialization.
   type Outcome is record
      Made_Directories : Name_Lists.Vector;
      Written_Files    : Name_Lists.Vector;

      --  Files the templates declare that were there already and were left
      --  as they were.
      Kept_Files       : Name_Lists.Vector;

      --  What the check of the result found, SUBJECT: KIND: DETAIL a line:
      --  what the configuration says that is not granted, and, when the
      --  state did not come out whole, why the initialization was undone.
      Findings         : Name_Lists.Vector;

      --  What an initialization that failed made and could not take back:
      --  the state's directory, a file or a directory it wrote. Left there,
      --  the project reads as initialized, and the next initialization is
      --  refused until they are removed.
      Left_Behind      : Name_Lists.Vector;
   end record;

   --  The fingerprint of a configuration: of what it configures, and not of
   --  which templates it came from, where they were read, its revision or
   --  the fingerprint itself.
   --
   --  @param Value The configuration record.
   --  @return Sixteen hexadecimal digits.
   function Configuration_Fingerprint (Value : Records.Item) return String;

   --  The fingerprint of what in a configuration bears on verification:
   --  all of it but who works and how -- the agent, its permissions, work
   --  and bootstrap settings, the task kinds and the programs it may run --
   --  so that changing those leaves evidence as it was.
   --
   --  @param Value The configuration record.
   --  @return Sixteen hexadecimal digits.
   function Verification_Fingerprint (Value : Records.Item) return String;

   --  The project policy that gives Code Health evidence its meaning.
   --  Agent preferences and presentation limits are not included; check
   --  selection, blocking policy, execution confinement and source scope
   --  are. A change to any of them invalidates completion evidence.
   --
   --  @param Value The configuration record.
   --  @return Sixteen hexadecimal digits.
   function Code_Health_Fingerprint (Value : Records.Item) return String;

   --  Work out what initializing a project from a composition will do.
   --
   --  @param Composed The composed template.
   --  @param Project_Directory The project.
   --  @param Given Inputs the caller supplied, by identifier.
   --  @param Result The plan; its Missing is filled in even when Status
   --    reports inputs missing, so that a caller can ask for them.
   --  @param Status Framework_Input_Missing naming every required input
   --    with no value, Framework_Input_Invalid when a value is not one the
   --    input takes or names no input, and Framework_Template_Invalid when
   --    a value names an input there is not or writes a secret into the
   --    configuration.
   procedure Prepare
     (Composed          : Templates.Composition;
      Project_Directory : String;
      Given             : Value_Maps.Map;
      Result            : out Plan;
      Status            : out Model_Runner.Errors.Error_Info);

   --  An input as a project makes it: where it has a provider, its choices
   --  are what the provider finds in the project -- its directories, or its
   --  files at the top that match -- and it is a choice among them.
   --
   --  A provider's listing that fails is a failure, not a project that
   --  offers no choices.
   --
   --  @param Declared The input.
   --  @param Project_Directory The project.
   --  @param Status IO_Read_Failed naming the project, where what the
   --    provider lists could not be listed.
   --  @return The input, its choices filled in; as declared on a failure.
   function Resolved
     (Declared          : Templates.Input_Declaration;
      Project_Directory : String;
      Status            : out Model_Runner.Errors.Error_Info) return Templates.Input_Declaration;

   --  The same, raising Ada.IO_Exceptions.Use_Error where the listing
   --  failed, rather than answering with no choices.
   --
   --  @param Declared The input.
   --  @param Project_Directory The project.
   --  @return The input, its choices filled in.
   function Resolved
     (Declared          : Templates.Input_Declaration;
      Project_Directory : String) return Templates.Input_Declaration;

   --  Whether a value is one an input takes.
   --
   --  @param Declared The input.
   --  @param Value The value.
   --  @param Status Framework_Input_Invalid saying why when it is not.
   procedure Check_Input
     (Declared : Templates.Input_Declaration;
      Value    : String;
      Status   : out Model_Runner.Errors.Error_Info);

   --  Initialize a project: make its state with the configuration, its
   --  first revision's copy and the facts, all in one transaction, and
   --  then make the directories and write the files the plan names that
   --  are not there.
   --
   --  @param Item The store, open afterwards when Status is a success.
   --  @param Project_Directory The project.
   --  @param Planned The plan.
   --  @param Done What was made and what was left.
   --  @param Status Framework_Already_Initialized when the project has
   --    state, and a write failure otherwise.
   procedure Initialize
     (Item              : in out Stores.Store;
      Project_Directory : String;
      Planned           : Plan;
      Done              : out Outcome;
      Status            : out Model_Runner.Errors.Error_Info);

   --  A change to a project's configuration, worked out and not yet made.
   --  @field After Proposed resolved configuration after the change.
   type Change_Plan is record
      --  The configuration it starts from, and the one it would make.
      Before  : Records.Item;
      After   : Records.Item;

      --  Each field it changes: NAME: OLD -> NEW, with "(none)" for a field
      --  added or removed.
      Changed : Name_Lists.Vector;

      --  What the change reaches: what it invalidates, and what it alters
      --  from now on.
      Impact  : Name_Lists.Vector;
   end record;

   --  Work out a change to the configuration: start from the current one,
   --  apply the changes named -- NAME to a new value, or to "" to remove it --
   --  and check the whole of what results: each value as its field reads,
   --  and every setting that names another -- a profile, a task kind -- as
   --  naming one that is there. Only the settings are changed this way:
   --  scalar., set., list., map., profile., fact., adapter., task_kind.,
   --  schema. and baseline. fields; where the configuration came from and
   --  what it wrote are the harness's. No template is read: a template's new defaults
   --  reach a project only when someone names them.
   --
   --  @param Item The store.
   --  @param Changes The fields and their new values.
   --  @param Result The plan.
   --  @param Status Framework_Schema_Violation naming a field that cannot be
   --    changed or a value that does not read; Framework_Name_Invalid for a
   --    name that is no field name.
   procedure Plan_Change
     (Item    : Stores.Store;
      Changes : Value_Maps.Map;
      Result  : out Change_Plan;
      Status  : out Model_Runner.Errors.Error_Info);

   --  Stage a planned change in a transaction, to be committed with what
   --  follows from it -- the requirements it takes verification from -- as
   --  one: the new revision, its copy in the history, and
   --  Configuration_Changed.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Planned The plan.
   --  @param Status Framework_Revision_Conflict when the configuration
   --    changed after the plan was made.
   procedure Stage_Change
     (Item    : Stores.Store;
      Change  : in out Stores.Transaction;
      Planned : Change_Plan;
      Status  : out Model_Runner.Errors.Error_Info);

   --  Make a planned change: a new revision of the configuration, kept in its
   --  history, committed at once, with Configuration_Changed emitted.
   --
   --  @param Item The store.
   --  @param Planned The plan.
   --  @param Revision The new revision.
   --  @param Status Framework_Revision_Conflict when the configuration
   --    changed after the plan was made.
   procedure Reconfigure
     (Item     : in out Stores.Store;
      Planned  : Change_Plan;
      Revision : out Natural;
      Status   : out Model_Runner.Errors.Error_Info);

   --  Read a project's current configuration.
   --
   --  @param Item The store.
   --  @param Value The configuration record.
   --  @param Status Framework_Not_Found when the project has none, and
   --    Framework_Integrity_Failed when it no longer matches its
   --    fingerprint.
   procedure Read
     (Item   : Stores.Store;
      Value  : out Records.Item;
      Status : out Model_Runner.Errors.Error_Info);

   --  A project's configuration that could not be read, where the caller
   --  has no status to say so through. Raised, not answered with defaults:
   --  every initialized project has a configuration -- Initialize writes
   --  one -- so one that cannot be read is the project's integrity failing,
   --  and a decision taken from defaults in its place would be a decision
   --  for some other project. The message names the failure.
   Configuration_Unavailable : exception;

   --  Whether a read's status says the configuration is there but cannot
   --  be read. One that is not there at all is a project not configured
   --  yet, whose settings are their defaults; one that is there and will
   --  not read is damage.
   --
   --  @param Status What Read said.
   --  @return True for any failure but Framework_Not_Found.
   function Unreadable (Status : Model_Runner.Errors.Error_Info) return Boolean;

   --  A revision of the configuration as the history kept it.
   --
   --  @param Item The store.
   --  @param Revision Which; the current one is read as it is now.
   --  @param Value The configuration at it.
   --  @param Status Framework_Not_Found when the history keeps no such one.
   procedure Revision_At
     (Item     : Stores.Store;
      Revision : Positive;
      Value    : out Records.Item;
      Status   : out Model_Runner.Errors.Error_Info);

   --  What differs between two configurations: each setting one has that
   --  the other has not, or has otherwise, as NAME: BEFORE -> AFTER, in the
   --  order of their names; the fingerprint, which differs with anything,
   --  left out.
   --
   --  @param Before The one.
   --  @param After The other.
   --  @return The differences; empty for none.
   function Differences (Before, After : Records.Item) return Name_Lists.Vector;

   --  The project's configuration, for a caller that answers with a value
   --  rather than a status. Every caller with a status reads it with Read
   --  and returns its failure where it is Unreadable; this is for the rest.
   --
   --  @param Item The store.
   --  @return The configuration, empty where there is none yet.
   --  @exception Configuration_Unavailable When it is there and cannot be
   --    read.
   function Required (Item : Stores.Store) return Records.Item;

   --  Put the configuration right from its history, where it cannot be
   --  read or no longer matches its fingerprint: the newest revision the
   --  history keeps that does, made current again.
   --
   --  @param Item The store.
   --  @param Restored The revision put back, or 0 when nothing was wrong
   --    or nothing in the history could be used.
   --  @param Status Any failure to keep it.
   procedure Recover
     (Item     : in out Stores.Store;
      Restored : out Natural;
      Status   : out Model_Runner.Errors.Error_Info);

   --  The settings the harness reads, by their whole names: those that
   --  mean something whether or not a configuration sets them.
   --
   --  @return The names.
   function Known_Names return Name_Lists.Vector;

   --  What a setting the harness reads does, and the values it takes, in a
   --  line; "" for one it has no line for.
   --
   --  @param Name The setting's whole name.
   --  @return The line.
   function Meaning_Of (Name : String) return String;

   --  What a known setting means when the configuration does not set it.
   --
   --  @param Name Its whole name.
   --  @return The value it takes, said as it holds; empty where the
   --    harness has no one default.
   function Default_Of (Name : String) return String;

end Model_Runner.Framework.Configurations;
