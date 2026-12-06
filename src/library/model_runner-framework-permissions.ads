with Model_Runner.Errors;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Records;

--  What an agent may do, as capabilities with scope.
--
--  A permission is a capability -- write_source, run_tests, create_children
--  and the rest -- and what limits it: the roots it applies under and the
--  paths denied inside them, the profiles it may run, how deep and how many
--  children it may make. What an agent may do is the intersection of every
--  level that says: the project's maximum, its task kind's maximum, its
--  role's restriction and whatever the run itself restricts. Each level can
--  only take away; nothing below the project can give what the project does
--  not. A capability nothing grants is not granted.
--
--  The configuration writes a level as map permission.LEVEL.CAPABILITY =
--  CONSTRAINTS, where LEVEL is project, kind.KIND or role.ROLE and the
--  constraints are roots=A|B, deny=C|D, profiles=P|Q, max_depth=N and
--  max_children=N, separated by commas; an empty value grants the
--  capability without limit. A project that says nothing gets the least
--  that work needs: reading and writing source and specifications,
--  running builds and tests, proposing tasks, and making at most two
--  children one level down.
--
--  A task may narrow what its agent gets further with a permissions field:
--  CAPABILITY or CAPABILITY: CONSTRAINTS, separated by semicolons, as
--  write_source: roots=src/parser/; run_tests: profiles=quick. What it does
--  not name, its agent may not do.
package Model_Runner.Framework.Permissions is
   --  What an agent may do, as capabilities with scope.

   --  What may be done.
   --  @enum Read_Source Read source files within the granted roots.
   --  @enum Write_Source Change source files within the granted roots.
   --  @enum Read_Specs Read specification documents within the granted roots.
   --  @enum Write_Specs Change specification documents within the granted roots.
   --  @enum Run_Build Run an admitted build operation.
   --  @enum Run_Tests Run admitted independent test profiles.
   --  @enum Run_Static_Analysis Run admitted static analysis.
   --  @enum Create_Children Create bounded helper agents within inherited authority.
   --  @enum Propose_Tasks Propose candidate native tasks without certifying their completion.
   --  @enum Request_Integration Request integration through the native authorization path.
   --  @enum Use_Network Use network access where the host boundary also permits it.
   --  @enum Execute_External_Process Execute external programs admitted by the execution policy.
   type Capability is
     (Read_Source,
      Write_Source,
      Read_Specs,
      Write_Specs,
      Run_Build,
      Run_Tests,
      Run_Static_Analysis,
      Create_Children,
      Propose_Tasks,
      Request_Integration,
      Use_Network,
      Execute_External_Process);

   --  One capability's grant.
   --  @field Granted Whether the capability is granted subject to its constraints.
   --  @field Max_Depth Maximum permitted helper-agent depth.
   --  @field Max_Children Maximum permitted child-agent count.
   type Grant is record
      Granted      : Boolean := False;

      --  Where it applies; empty for everywhere.
      Roots        : Name_Lists.Vector;

      --  Where it does not, inside its roots.
      Deny         : Name_Lists.Vector;

      --  The profiles it covers; empty for all.
      Profiles     : Name_Lists.Vector;

      Max_Depth    : Natural := Natural'Last;
      Max_Children : Natural := Natural'Last;
   end record;

   --  Every capability's grant.
   type Permission_Set is array (Capability) of Grant;

   --  A path as its parts say it: separators of either kind, no empty part
   --  and no ".", joined by "/" -- ./src//x and src/x are one path.
   --
   --  @param Path The path.
   --  @return It, so written.
   function Normal (Path : String) return String;

   --  Everything, without limit: the identity of intersection.
   Unrestricted : constant Permission_Set;

   --  Nothing at all.
   Nothing : constant Permission_Set;

   --  The word a capability is written as.
   --
   --  @param Item The capability.
   --  @return Its word, as write_source.
   function Word (Item : Capability) return String;

   --  A grant's constraints as a setting's value writes them.
   --
   --  @param Given The grant.
   --  @return Its constraints, a space apart; empty for none.
   function Grant_Text (Given : Grant) return String;

   --  A level as the configuration writes it: the project's default with
   --  what the project's level names put over it, or for a kind or a role
   --  everything the level above gives with what it names put over that --
   --  off withholding.
   --
   --  @param Item The store.
   --  @param Level project, kind.KIND or role.ROLE.
   --  @param Present Whether the configuration says anything at that
   --    level.
   --  @return The grants it makes.
   function Level_Of
     (Item    : Stores.Store;
      Level   : String;
      Present : out Boolean) return Permission_Set;

   --  What a project that says nothing of its permissions gives: enough to
   --  work and no more. A project capability written as inherit is this.
   --
   --  @return The default grants.
   function Project_Default return Permission_Set;

   --  The same, from a configuration not yet kept: one a change would
   --  make.
   --
   --  @param Config The configuration.
   --  @param Level project, kind.KIND or role.ROLE.
   --  @param Present Whether it says anything at that level.
   --  @return The grants it makes.
   function Level_Of
     (Config  : Records.Item;
      Level   : String;
      Present : out Boolean) return Permission_Set;

   --  The environment variable a sandbox is set by.
   Sandbox_Variable : constant String := "MODEL_RUNNER_SANDBOX";

   --  What the run itself is confined to: the sandbox level, below every
   --  other. MODEL_RUNNER_SANDBOX, written as a task's permissions field
   --  writes a restriction, confines every agent the process starts --
   --  from the shell that starts it, or from /sandbox in a session. Unset
   --  or empty, it confines nothing; one that does not read confines to
   --  nothing.
   --
   --  @return The sandbox level.
   function Sandbox return Permission_Set;

   --  Confine the session, or free it: what Sandbox reads afterwards,
   --  within whatever MODEL_RUNNER_SANDBOX confines the process to -- a
   --  session narrows the shell's sandbox, and never lifts it.
   --
   --  @param Text The restriction; empty to lift the session's own.
   --  @param Status Framework_Schema_Violation when it does not read, and
   --    then nothing changes.
   procedure Set_Sandbox
     (Text   : String;
      Status : out Model_Runner.Errors.Error_Info);

   --  The confinement in force as it was written: the shell's, a line end,
   --  and the session's -- what a computation that rests on Sandbox names
   --  as what it rested on.
   --
   --  @return The two texts.
   function Sandbox_Text return String;

   --  Where the confinement in force comes from, to be said with what it
   --  refused: MODEL_RUNNER_SANDBOX, the session's /sandbox, both, or none.
   --
   --  @return As said; empty where nothing confines the run.
   function Sandbox_Source return String;

   --  What is wrong with the sandbox the environment sets, if anything:
   --  one that does not read confines an agent to nothing.
   --
   --  @return Why it does not read, or the empty string.
   function Sandbox_Problem return String;

   --  Whether the session's sandbox, rather than the project, keeps a
   --  path from being written or read.
   --
   --  @param Path The path within the project.
   --  @param Writing Whether it is written.
   --  @return True when a sandbox is set and does not allow it.
   function Sandbox_Refuses (Path : String; Writing : Boolean) return Boolean;

   --  What two levels both allow.
   --
   --  @param Left One level.
   --  @param Right The other.
   --  @return Their intersection.
   function Intersect (Left, Right : Permission_Set) return Permission_Set;

   --  What an agent working on a task of a kind, in a role, may do.
   --
   --  @param Item The store.
   --  @param Kind The task's kind; empty for none.
   --  @param Role The agent's role; empty for none.
   --  @param Runtime What the caller restricts to, beside the Sandbox,
   --    which always applies.
   --  @param Task_Level The task's own restriction, as its permissions field
   --    writes it; empty for none. One that does not read restricts to
   --    nothing.
   --  @param Within_Sandbox Whether the session's sandbox narrows it too:
   --    False for what the configuration itself allows.
   --  @return The effective permissions.
   function Effective
     (Item    : Stores.Store;
      Kind    : String;
      Role    : String;
      Runtime : Permission_Set := Unrestricted;
      Task_Level : String := "";
      Within_Sandbox : Boolean := True) return Permission_Set;

   --  What keeps a grant as a configuration holds it from being read:
   --  a key no constraint is called, a count that is not one -- not the
   --  stricter spellings /reconfigure asks for of what it is given.
   --
   --  @param Capability_Word The capability, as its word.
   --  @param Text The grant as written.
   --  @return "" where it reads.
   function Grant_Problem (Capability_Word, Text : String) return String;

   --  A task's own restriction, as its permissions field writes it.
   --
   --  @param Text The field.
   --  @param Result What it allows.
   --  @param Status Framework_Schema_Violation naming a word that is no
   --    capability.
   procedure Restriction
     (Text   : String;
      Result : out Permission_Set;
      Status : out Model_Runner.Errors.Error_Info);

   --  Whether a capability is granted for a verification profile.
   --
   --  @param Set The permissions.
   --  @param Item The capability.
   --  @param Profile The profile.
   --  @return True when it is granted and its profiles, if any, name it.
   function Allows_Profile
     (Set     : Permission_Set;
      Item    : Capability;
      Profile : String) return Boolean;

   --  Whether a capability is granted at a path.
   --
   --  @param Set The permissions.
   --  @param Item The capability.
   --  @param Path A path within the project; empty to ask of the
   --    capability alone.
   --  @return True when it is.
   function Allows
     (Set  : Permission_Set;
      Item : Capability;
      Path : String := "") return Boolean;

   --  An agent the harness starts as a process of its own is told where it
   --  works and what it may do by these, and its file tools hold it to
   --  them as the session's hold its agents: the tree, and the agent's
   --  permissions as Image writes them.
   Agent_Root_Variable        : constant String := "MODEL_RUNNER_AGENT_ROOT";
   --  Environment key carrying serialized effective permissions into an agent boundary.
   Agent_Permissions_Variable : constant String := "MODEL_RUNNER_AGENT_PERMISSIONS";

   --  What the harness passes such an agent: the file, beside its prompt,
   --  that holds its permissions.
   --
   --  @param Prompt_Path The agent's prompt.
   --  @return The file's path.
   function Permissions_Beside (Prompt_Path : String) return String;

   --  Why an agent's file tool may not touch a path, or nothing when it
   --  may. The path is relative to the tree the agent works in and stays
   --  there, every link on the way followed; the project's state is the
   --  harness's and neither read nor written, whatever a grant says, since
   --  it changes only through the harness's own transactions; version
   --  control is not written; and what is left must be within the source or
   --  specification grants of the set.
   --
   --  @param Root The tree the agent works in: the project, or its
   --    workspace.
   --  @param Path The path the tool was given.
   --  @param Writing Whether the tool writes.
   --  @param Allowed The agent's permissions.
   --  @return The refusal, as the agent is told it, or "".
   function Path_Refusal
     (Root    : String;
      Path    : String;
      Writing : Boolean;
      Allowed : Permission_Set := Unrestricted) return String;

   --  Which of Path_Refusal's refusals it gives, for a caller that acts on
   --  what refused rather than on the words: none, a path out of the tree,
   --  the harness's own state or version control, or the permissions.
   --  @enum Path_Allowed The normalized path is within the effective authority.
   --  @enum Path_Outside The path escapes the project boundary.
   --  @enum Path_Harness_Owned The requested mutation targets harness-owned state or version control.
   --  @enum Path_Not_Granted The capability or path constraints do not grant the requested operation.
   type Path_Verdict is
     (Path_Allowed, Path_Outside, Path_Harness_Owned, Path_Not_Granted);

   --  Path_Refusal's judgement as a verdict.
   --
   --  @param Root As Path_Refusal.
   --  @param Path As Path_Refusal.
   --  @param Writing As Path_Refusal.
   --  @param Allowed As Path_Refusal.
   --  @return Path_Allowed exactly where Path_Refusal answers "".
   function Path_Refused_As
     (Root    : String;
      Path    : String;
      Writing : Boolean;
      Allowed : Permission_Set := Unrestricted) return Path_Verdict;

   --  Whether one set gives anything the other does not: a capability, a
   --  root outside the other's, a profile, a larger limit.
   --
   --  @param Wider The set that may be wider.
   --  @param Than The set it should stay within.
   --  @return The first capability that widens, as its word, or the empty
   --    string when none does.
   function Widening (Wider, Than : Permission_Set) return String;

   --  Every capability one set gives beyond the other, as Widening finds
   --  the first.
   --
   --  @param Wider The set that may be wider.
   --  @param Than The set it should stay within.
   --  @return Their words, in the order of Capability; empty for none.
   function Widenings (Wider, Than : Permission_Set) return Name_Lists.Vector;

   --  What a set that asks for more than another gets of each capability it
   --  asks too much of: each word, with what both allow of it.
   --
   --  @param Asked What is asked.
   --  @param Allowed What the level above allows.
   --  @return As "write_source roots=src/: granted there only as
   --    roots=tests/, so it gets none; use_network: not granted there, so
   --    it gets none"; empty where nothing is asked too much.
   function Clipped (Asked, Allowed : Permission_Set) return String;

   --  A set, written as one line a granted capability.
   --
   --  @param Set The permissions.
   --  @return The text.
   function Image (Set : Permission_Set) return String;

   --  Where write_specs with no roots named lets an agent write, in words.
   Specification_Places : constant String := "docs/, doc/, specs/, spec/ or a .md file";

   --  Permissions as Image writes them -- a line or a ";" apart each --
   --  said in words, a comma apart: write_source roots=docs/ is "write
   --  files in docs/", create_children max_children=2 "make helpers (at
   --  most 2)".
   --
   --  @param Text The permissions.
   --  @return The words; "nothing" for none.
   function In_Words (Text : String) return String;

   --  A set as Image writes it.
   --
   --  @param Text The text.
   --  @return The permissions; what the text does not name is not granted.
   function Value (Text : String) return Permission_Set;

   --  A setting's value as a person reads it: a capability set with no
   --  limits -- empty -- is granted with none, not nothing.
   --
   --  @param Subject The setting's name.
   --  @param Value Its value.
   --  @return The value, or "granted, no limits".
   function Value_Said (Subject, Value : String) return String;

   --  The places a grant names -- its roots= and deny= -- that are not in
   --  the project: each with the directory most like it, where one is.
   --
   --  @param Project The project's top directory.
   --  @param Text The grant, as roots=src/ deny=src/gen/.
   --  @return As "scr/ (no such directory here; src/ is)", a comma apart;
   --    empty where every place is there.
   function Missing_Places (Project, Text : String) return String;

   --  Whether a task's permissions only take capabilities away -- each
   --  entry a -CAPABILITY -- leaving the rest as the levels above give it.
   --
   --  @param Text The permissions field.
   --  @return True when every entry is one taken away.
   function Only_Withholds (Text : String) return Boolean;

   --  Whether a ruling on one capability says what the configuration
   --  gives it -- off for one withheld, however that comes about, inherit
   --  from a level above that withholds it included.
   --
   --  @param Item The store.
   --  @param Config The configuration, as it is or would be.
   --  @param Setting The capability's setting, map.permission.LEVEL.CAPABILITY.
   --  @param Ruling What the ruling says: on, off, none or constraints.
   --  @return True when they agree.
   function Ruling_Agrees
     (Item : Stores.Store; Config : Records.Item; Setting, Ruling : String) return Boolean;

private

   Unrestricted : constant Permission_Set := [others => (Granted => True, others => <>)];
   Nothing      : constant Permission_Set := [others => (others => <>)];

end Model_Runner.Framework.Permissions;
