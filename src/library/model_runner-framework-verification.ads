private with Ada.Containers.Vectors;

with Ada.Strings.Unbounded;

with Model_Runner.Errors;
with Model_Runner.Framework.Derivations;
with Model_Runner.Framework.Stores;

--  Deciding, without a model, whether work is done.
--
--  A verification profile is the configuration's profile NAME: checks
--  separated by semicolons, each LABEL: COMMAND, LABEL in DIRECTORY:
--  COMMAND to run it somewhere in the project, and LABEL? for one whose
--  failure does not fail the profile. Running a profile runs each check
--  through the execution layer and reads what the tools said into
--  diagnostics -- tool, severity, file, line, column, message -- and the
--  run is kept as evidence: what ran, against which state of the
--  repository, the configuration and the requirements, and what came of it.
--  Evidence is never changed afterwards.
--
--  Evidence is current only while what it was gathered against is: the
--  same files, the same configuration, the same revisions of the
--  requirements it covers. A task completes through its gates -- current
--  passing evidence for its profile, its children done, nothing blocking --
--  and never because an agent says it is done. A requirement becomes
--  verified when the tasks serving it are complete and their evidence is
--  current, and goes back to implemented, recorded, when that evidence
--  stops being so.
package Model_Runner.Framework.Verification is
   --  Deciding, without a model, whether work is done.

   --  One check of a profile.
   --  A check is written LABEL[OPTIONS]? in DIRECTORY: COMMAND, where ?
   --  makes it optional and OPTIONS, separated by commas, may say
   --  timeout=SECONDS, retry=TIMES, severity=warning -- a failure recorded
   --  that does not fail the profile -- and keep=summary, for evidence that
   --  keeps only the end of its output.
   --  @field Label Check identity within the selected verification profile.
   --  @field Command Exact command to execute.
   --  @field Directory Project-relative working directory, or empty for the project root.
   --  @field Required Whether failure contributes to the profile failure.
   --  @field Timeout Seconds allowed per attempt, or zero when unspecified.
   --  @field Retries Additional attempts allowed after the first.
   --  @field Warning Record a failed check as a warning without failing the profile.
   --  @field Keep_Whole Retain complete output rather than the configured summary tail.
   type Check is record
      Label     : Ada.Strings.Unbounded.Unbounded_String;
      Command   : Ada.Strings.Unbounded.Unbounded_String;
      Directory : Ada.Strings.Unbounded.Unbounded_String;
      Required  : Boolean := True;
      Timeout   : Natural := 0;
      Retries   : Natural := 0;
      Warning   : Boolean := False;
      Keep_Whole : Boolean := True;
   end record;

   --  One thing a tool said.
   --  @field Tool Tool that produced the diagnostic.
   --  @field Severity Normalized diagnostic severity.
   --  @field File Reported source path, or empty when no file is identified.
   --  @field Line Reported source line, or zero when unspecified.
   --  @field Column Reported source column, or zero when unspecified.
   --  @field Message Diagnostic message retained from the tool output.
   type Diagnostic is record
      Tool     : Ada.Strings.Unbounded.Unbounded_String;
      Severity : Ada.Strings.Unbounded.Unbounded_String;
      File     : Ada.Strings.Unbounded.Unbounded_String;
      Line     : Natural := 0;
      Column   : Natural := 0;
      Message  : Ada.Strings.Unbounded.Unbounded_String;

      --  The tool's own name for it, where it gives one: -gnatwu, E0308.
      Code     : Ada.Strings.Unbounded.Unbounded_String;

      --  The name it is about, where it quotes one.
      Symbol   : Ada.Strings.Unbounded.Unbounded_String;

      --  The other places it points at, as FILE:LINE, separated by ;.
      Related  : Ada.Strings.Unbounded.Unbounded_String;

      --  Where it was said: the raw log's result and its line there, as
      --  RES-...:LINE.
      Raw      : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   --  One gate, and whether it passed.
   --  @field Name Configured completion gate identity.
   --  @field Passed Whether the gate independently found its condition satisfied.
   --  @field Reason Explanation of the gate outcome.
   type Gate is record
      Name   : Ada.Strings.Unbounded.Unbounded_String;
      Passed : Boolean := False;
      Reason : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   --  Checks, diagnostics or gates, in order.
   type Check_List is private;
   --  Ordered normalized diagnostics retained from tool output.
   type Diagnostic_List is private;
   --  Ordered completion gate decisions and their reasons.
   type Gate_List is private;

   --  How many a list holds.
   --
   --  @param From The list.
   --  @return The count.
   function Length (From : Check_List) return Natural;

   --  Return the number of entries in the verification diagnostic list.
   --  @param From The list.
   --  @return The count.
   function Length (From : Diagnostic_List) return Natural;

   --  Return the number of entries in the verification gate list.
   --  @param From The list.
   --  @return The count.
   function Length (From : Gate_List) return Natural;

   --  One of them.
   --
   --  @param From The list.
   --  @param Index 1 .. Length.
   --  @return The check.
   function Element (From : Check_List; Index : Positive) return Check;

   --  Return the verification diagnostic at the supplied one-based list position.
   --  @param From The list.
   --  @param Index 1 .. Length.
   --  @return The diagnostic.
   function Element (From : Diagnostic_List; Index : Positive) return Diagnostic;

   --  Return the verification gate at the supplied one-based list position.
   --  @param From The list.
   --  @param Index 1 .. Length.
   --  @return The gate.
   function Element (From : Gate_List; Index : Positive) return Gate;

   --  The checks a profile holds.
   --
   --  @param Text The profile, as the configuration writes it.
   --  @return Its checks, in order.
   function Parse_Profile (Text : String) return Check_List;

   --  What tools said, from their output: lines of FILE:LINE:COLUMN:
   --  [SEVERITY:] MESSAGE, as GNAT and GCC write them, and lines starting
   --  error: or warning:. A style message is a warning. A trailing [CODE]
   --  or error[CODE] is its code, the first quoted name its symbol, and
   --  "at FILE:LINE" or "at line N" in it a related place.
   --
   --  @param Tool What wrote the output.
   --  @param Output The output.
   --  @param Raw_Log The result the whole output is kept as, for each
   --    diagnostic's reference back to where it was said.
   --  @return The diagnostics, in order.
   function Normalize
     (Tool    : String;
      Output  : String;
      Raw_Log : String := "") return Diagnostic_List;

   --  The verification profile a task is checked by: the configuration's
   --  scalar task.profile.KIND, else scalar verification.default.
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @return The profile's name, or the empty string for none.
   function Profile_Of (Item : Stores.Store; Task_Id : String) return String;

   --  The reuse index rid of entries naming evidence no longer there: one
   --  file a distinct run, it is pruned at opening rather than let grow.
   --
   --  @param Item The store.
   --  @return How many entries went.
   function Prune_Reuse_Index (Item : Stores.Store) return Natural;

   --  Run a profile for a task, and keep the evidence.
   --
   --  @param Item The store.
   --  @param Change The transaction the evidence is staged in.
   --  @param Profile The profile.
   --  @param Task_Id The task; may be empty for a run for the project.
   --  @param Evidence The evidence's identifier, VER- and a number.
   --  @param Passed Whether every required check passed.
   --  @param Status Framework_Not_Found when there is no such profile,
   --    Framework_Execution_Refused when the policy refuses one of its
   --    commands.
   --  @param Given Values its commands and directories may use, as
   --    NAME=VALUE: {NAME} in a check stands for VALUE. Each is kept on the
   --    evidence.
   --  @param Stands_For The task's own profile, when this narrower one is
   --    run in its place; its evidence then counts for that profile.
   --  @param Offline Whether it runs for an agent without use_network, its
   --    commands kept off the network where the host can do that.
   --  @param Workspace A workspace's tree to run it in rather than the
   --    project: the work before it is taken in. Its evidence says so and
   --    names the tree's own revision, and never counts as the project's.
   --  @param Within Seconds left for the whole run where it is bounded --
   --    an agent's own time -- no check running past them; 0 for no bound.
   --  @param Definition The profile's checks as a run resolved them when it
   --    started, which a /reconfigure since does not change; empty for the
   --    configuration's own now.
   --  @param Selection The derivation the tests it is given were chosen by,
   --    named on the evidence; "" for none.
   --  @param Derived What choosing them worked out, kept with the evidence.
   --  @param Unkept Whether the run's transaction is to be let go, not
   --    committed: it then neither takes an earlier run's result nor is
   --    named for a later one to take, so an identifier it never kept is
   --    never looked up.
   --  @param Complete_Logs Run fresh checks with full output even for summary profiles.
   procedure Run_Profile
     (Item     : Stores.Store;
      Change   : in out Stores.Transaction;
      Profile  : String;
      Task_Id  : String;
      Evidence : out Ada.Strings.Unbounded.Unbounded_String;
      Passed   : out Boolean;
      Status   : out Model_Runner.Errors.Error_Info;
      Given    : Name_Lists.Vector := Name_Lists.Empty_Vector;
      Stands_For : String := "";
      Offline  : Boolean := False;
      Workspace : String := "";
      Within   : Natural := 0;
      Definition : String := "";
      Selection : String := "";
      Derived  : Derivations.Staged := Derivations.Nothing_Staged;
      Unkept   : Boolean := False;
      Complete_Logs : Boolean := False);

   --  How widely a task's work is verified, and with what.
   --  @field Stands_For Task profile answered by a narrower selected profile.
   --  @field Reason Why this verification scope was selected.
   --  @field Derived Staged derivation explaining the selected tests for retention with the evidence.
   type Choice is record
      --  The profile to run, and the task's own it answers for when that is
      --  another.
      Profile    : Ada.Strings.Unbounded.Unbounded_String;
      Stands_For : Ada.Strings.Unbounded.Unbounded_String;

      --  How widely: certain_tests, component_tests or full_suite, and why.
      Scope      : Ada.Strings.Unbounded.Unbounded_String;
      Reason     : Ada.Strings.Unbounded.Unbounded_String;

      --  What the checks may use: tests, scope, component, as NAME=VALUE.
      Given      : Name_Lists.Vector;

      --  The derivation the tests were chosen by, DRV- and its key, which
      --  the evidence names; "" where nothing could be traced. And what
      --  was worked out to choose them, for the run to keep.
      Selection  : Ada.Strings.Unbounded.Unbounded_String;
      Derived    : Derivations.Staged;
   end record;

   --  Choose how to verify a task's work from what it changed: what the
   --  change reaches in the traceability graph, the tests that selects and
   --  how sure it is, and the project's policy. A narrower scope runs the
   --  profile the configuration names for it -- scalar
   --  verification.scope.KIND.WIDTH, else verification.scope.WIDTH, with
   --  WIDTH certain or component -- and otherwise, as for the full suite,
   --  the task's own profile. What cannot be traced is verified in full.
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @param Changed The files its work changed.
   --  @param Own_Profile The task's own profile as a run resolved it when
   --    it started; empty for the configuration's now.
   --  @return The choice; an empty profile when none applies.
   function Choose
     (Item    : Stores.Store;
      Task_Id : String;
      Changed : Name_Lists.Vector;
      Own_Profile : String := "") return Choice;

   --  The diagnostics a piece of evidence recorded.
   --
   --  @param Item The store.
   --  @param Evidence The evidence.
   --  @return Its diagnostics.
   function Diagnostics_Of
     (Item     : Stores.Store;
      Evidence : String) return Diagnostic_List;

   --  Why a requirement is not verified now, and what would verify it:
   --  a task serving it not complete, evidence missing, not passing, no
   --  longer applying, or running no tests.
   --
   --  @param Item The store.
   --  @param Requirement The requirement.
   --  @return Why, or the empty string when the evidence verifies it.
   function Why_Not_Verified (Item : Stores.Store; Requirement : String) return String;

   --  Whether a piece of evidence ran tests and the runner found none to
   --  run, as its log says: a pass that shows nothing.
   --
   --  @param Item The store.
   --  @param Evidence The evidence.
   --  @return True when it found none.
   function Found_No_Tests (Item : Stores.Store; Evidence : String) return Boolean;

   --  Why a piece of evidence did not pass, a line each required check
   --  that failed: what it ran, how it ended, the result its log is kept
   --  in, and the last lines of that log -- what a person reads first.
   --
   --  @param Item The store.
   --  @param Evidence The evidence.
   --  @param Lines How many of the log's last lines to give.
   --  @return The lines; none when it passed.
   function Why_Failed
     (Item     : Stores.Store;
      Evidence : String;
      Lines    : Positive := 6) return Name_Lists.Vector;

   --  Whether a run of the whole suite that passed was taken after
   --  evidence: what a later check says of the files stands for it.
   --
   --  @param Item The store.
   --  @param Evidence The evidence.
   --  @return True when one was.
   function Passed_After (Item : Stores.Store; Evidence : String) return Boolean;

   --  How evidence stands to the work now, by the first thing that keeps
   --  it from applying: not there, not to be read, an earlier attempt's,
   --  taken on a project not wholly read, taken in a workspace, the files
   --  changed, its checks' configuration, environment or tools changed,
   --  or what it was held to changed its meaning.
   --  @enum Current Evidence still matches every checked source and verification identity.
   --  @enum Missing The referenced evidence is absent.
   --  @enum Corrupt The referenced evidence cannot be read as valid evidence.
   --  @enum Stale_Generation Evidence belongs to another task execution generation.
   --  @enum Incomplete_Repository Evidence was taken without a complete repository snapshot.
   --  @enum Workspace_Only Evidence was taken in a workspace rather than the current project.
   --  @enum Stale_Repository Repository contents differ from the evidence snapshot.
   --  @enum Stale_Configuration Verification configuration differs from the recorded configuration.
   --  @enum Stale_Environment Verification environment differs from the recorded environment.
   --  @enum Stale_Toolchain Verification tools differ from the recorded tool identities.
   --  @enum Stale_Authority The governing requirements or authority changed the verification meaning.
   type Applicability is
     (Current, Missing, Corrupt, Stale_Generation, Incomplete_Repository, Workspace_Only,
      Stale_Repository, Stale_Configuration, Stale_Environment, Stale_Toolchain, Stale_Authority);

   --  The first kind, and every reason in words.
   --  @field Kind First applicability failure, or Current when no failure is found.
   --  @field Reasons All observed reasons the evidence does not apply.
   type Applicability_Report is record
      Kind    : Applicability := Current;
      Reasons : Name_Lists.Vector;
   end record;

   --  A kind in words, as it leads the first reason: "stale (the files)",
   --  "an earlier attempt's", "unusable".
   --
   --  @param Kind The kind.
   --  @return The words.
   function Kind_Said (Kind : Applicability) return String;

   --  How evidence stands: one definition of whether it applies, which
   --  Is_Current, the gates and /why all read.
   --
   --  @param Item The store.
   --  @param Evidence The evidence.
   --  @param Configuration The verification fingerprint to hold it to:
   --    empty for the one in force, or one being staged.
   --  @return The report.
   function Applicable
     (Item          : Stores.Store;
      Evidence      : String;
      Configuration : String := "") return Applicability_Report;

   --  Whether evidence still applies: the same files, configuration and
   --  requirement revisions as when it was gathered.
   --
   --  @param Item The store.
   --  @param Evidence The evidence.
   --  @param Reasons Why not, when it does not.
   --  @param Configuration The verification fingerprint to hold it to:
   --    empty for the one in force, or one being staged.
   --  @return True when it applies.
   function Is_Current
     (Item          : Stores.Store;
      Evidence      : String;
      Reasons       : out Name_Lists.Vector;
      Configuration : String := "") return Boolean;

   --  The latest evidence for a task and profile.
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @param Profile The profile.
   --  @return Its identifier, or the empty string when there is none.
   function Latest
     (Item    : Stores.Store;
      Task_Id : String;
      Profile : String) return String;

   --  A task's completion gates: the configuration's set task.gates, by
   --  default verification, children, no_blocking_issue and integration --
   --  no workspace of its work left untaken. A configured code_health gate
   --  requires current full assessment evidence for this task generation.
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @param Profile The profile its work was verified by, held from when
   --    the work began; "" for the configuration's own now.
   --  @return Each gate and whether it passes.
   function Gates (Item : Stores.Store; Task_Id : String; Profile : String := "") return Gate_List;

   --  Complete a task through its gates, and mark the requirements it
   --  serves implemented. A task not in verification -- accepted, failed,
   --  or blocked with nothing of its own open -- whose work was done by hand
   --  is taken through running and verification to completion, as one
   --  generation the harness records; a block is set aside by it.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Task_Id The task.
   --  @param Status Framework_Task_Not_Ready naming the gates that did not
   --    pass.
   --  @param Profile As Gates takes it.
   procedure Complete_Task
     (Item    : Stores.Store;
      Change  : in out Stores.Transaction;
      Task_Id : String;
      Status  : out Model_Runner.Errors.Error_Info;
      Profile : String := "");

   --  Verify a requirement itself by the project's profile for
   --  requirements, scalar verification.requirements: {requirement} in a
   --  check stands for its identifier and {tests} for the tests it names.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Requirement The requirement.
   --  @param Evidence The evidence taken.
   --  @param Passed Whether it passed.
   --  @param Status Framework_Not_Found when the project names no such
   --    profile or there is no such requirement.
   procedure Verify_Requirement
     (Item        : Stores.Store;
      Change      : in out Stores.Transaction;
      Requirement : String;
      Evidence    : out Ada.Strings.Unbounded.Unbounded_String;
      Passed      : out Boolean;
      Status      : out Model_Runner.Errors.Error_Info);

   --  Work out again which requirements are verified: an implemented one
   --  whose serving tasks are complete with current passing evidence,
   --  that something implements -- a linked implementation, or files a
   --  serving task changed -- and, where the project names a profile for
   --  requirements (scalar verification.requirements), that has current
   --  passing evidence of it taken for the requirement itself, becomes
   --  verified, naming that evidence; a verified one whose evidence
   --  stopped applying goes back to implemented.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Changed The requirements whose state changed.
   --  @param Status A failure staging a change.
   --  @param Configuration The verification fingerprint evidence is held
   --    to: empty for the one in force, or that of a change staged in the
   --    same transaction, so that both are committed as one.
   procedure Reevaluate_Requirements
     (Item    : Stores.Store;
      Change  : in out Stores.Transaction;
      Changed : out Name_Lists.Vector;
      Status  : out Model_Runner.Errors.Error_Info;
      Configuration : String := "");

private

   package Check_Vectors is new Ada.Containers.Vectors
     (Index_Type => Positive, Element_Type => Check);

   package Diagnostic_Vectors is new Ada.Containers.Vectors
     (Index_Type => Positive, Element_Type => Diagnostic);

   package Gate_Vectors is new Ada.Containers.Vectors
     (Index_Type => Positive, Element_Type => Gate);

   type Check_List is record
      Items : Check_Vectors.Vector;
   end record;

   type Diagnostic_List is record
      Items : Diagnostic_Vectors.Vector;
   end record;

   type Gate_List is record
      Items : Gate_Vectors.Vector;
   end record;

end Model_Runner.Framework.Verification;
