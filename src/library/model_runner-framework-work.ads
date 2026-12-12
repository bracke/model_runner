with Ada.Calendar;
with Ada.Containers.Vectors;
with Ada.Strings.Unbounded;

with Model_Runner.Agent;
with Model_Runner.Errors;
with Model_Runner.Framework.Qualified_Integration;
with Model_Runner.Generation;
with Model_Runner.Framework.Context;
with Model_Runner.Framework.Agents;
with Model_Runner.Framework.Inference_Policy;
with Model_Runner.Framework.Permissions;
with Model_Runner.Framework.Stores;

--  One task, run from ready to done by one agent.
--
--  A project whose configuration says scalar work.isolation = workspace
--  has its agents write in a workspace of their own, taken into the
--  project only by integration: by the harness at once when scalar
--  work.integrate = automatic, and otherwise by whoever has the right,
--  through Take_In. Verification then runs on the project as integrated.
--
--  Work on a task is a sequence the harness holds, not the agent: take a
--  lease on the task for a new agent record and start a new execution
--  generation; build the task's context and keep its manifest; record the
--  model invocation; let the agent work; read its answer against the work
--  contract; see for itself which files changed, whatever the answer says;
--  then run the task's verification and complete it through its gates, or
--  block it, or fail it, with the reason -- and let the lease go. Each step
--  is committed as it is taken, so a session that stops half way leaves a
--  state that says how far it got, and the next one finds a task whose
--  agent stopped and puts it back rather than leaving it running for ever.
--
--  The agent may write only where its permissions say: a file changed
--  outside its write_source roots, or inside a denied path, fails the task,
--  and its workspace, if it had one, is not taken in.
--
--  What the agent is, is the caller's: the command runs a model, a test runs
--  a script. The harness gives it the context in a file and takes an answer
--  back; it never gives it the right to change project state.
--
--  An agent that can have children of its own -- a Parenting_Runner -- is
--  handed a Child_Host with its context. A child is asked for there and
--  made by the harness, within what its parent was given; it gets a
--  context built for it alone, its answer is held to the child result
--  contract and kept, and its parent is told the result, never the
--  conversation that led to it. A required child that fails is run once
--  more (scalar agents.child_retries), and if it still fails its parent
--  cannot complete: the task is blocked, or failed where scalar
--  agents.on_child_failure = fail. A child left open when its parent stops
--  is recorded failed, so no child's failure goes unseen.
package Model_Runner.Framework.Work is
   --  One task, run from ready to done by one agent.

   --  Whatever does the work: given where its context is, it works in the
   --  project and answers.
   type Agent_Runner is interface;

   --  Where a runner that runs its agent apart -- as a process of its own,
   --  whose calls the harness does not see -- says what the agent used, for
   --  the harness to account as its own: lines of prompt_tokens N,
   --  prompt_read_tokens N, prompt_reused_tokens N, prompt_milliseconds N,
   --  output_tokens N, call NAME, a tab and its arguments, and settings
   --  LINE for what its calls were set to (Inference_Policy.Line_Of).
   --
   --  @param Prompt_Path The agent's prompt.
   --  @return The file's path.
   function Usage_Beside (Prompt_Path : String) return String;

   --  How long an agent may work on a task: its kind's scalar
   --  task.max_seconds.KIND, else agents.max_seconds, else the lease's
   --  length -- the lease's too where the setting is model, which bounds
   --  the work by the model's pace within it (Paced).
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @return The seconds.
   function Time_Allowed (Item : Stores.Store; Task_Id : String) return Natural;

   --  A time allowed, as it is said: none at all is no limit -- said as
   --  "0 seconds", the work was told it had no time.
   --
   --  @param Seconds The seconds, 0 for no limit.
   --  @return The words.
   function Time_Said (Seconds : Natural) return String;

   --  The tokens a task's work may take, at the speed its model generates
   --  at, where its time is set to model: a slow model is given longer for
   --  the same work, measured as it works, not guessed.
   Pace_Tokens : constant := 24_000;

   --  Whether a task's time is its model's pace: its kind's
   --  task.max_seconds.KIND, else agents.max_seconds, set to model.
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @return True where it is.
   function Paced (Item : Stores.Store; Task_Id : String) return Boolean;

   --  How many steps an agent may take on a task: its kind's scalar
   --  task.max_steps.KIND, else agents.max_steps, else 24.
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @return The steps.
   function Steps_Allowed (Item : Stores.Store; Task_Id : String) return Positive;

   --  Run the agent.
   --
   --  @param Self The runner.
   --  @param Prompt_Path The file its context and instructions are in.
   --  @param Project The project directory it works in.
   --  @param Answer What it answered.
   --  @param Status A failure to run it at all.
   procedure Run
     (Self        : Agent_Runner;
      Prompt_Path : String;
      Project     : String;
      Answer      : out Ada.Strings.Unbounded.Unbounded_String;
      Status      : out Model_Runner.Errors.Error_Info) is abstract;

   --  Whether the runner can start at all, asked before its task is moved:
   --  a program the policy would refuse or cannot find, a model that is
   --  not there. What it finds is a setup to put right, not a failed
   --  attempt, and the task is left as it was.
   --
   --  @param Self The runner.
   --  @param Item The store.
   --  @param Status Unchanged when it can start; otherwise why not.
   procedure Check_Start
     (Self   : Agent_Runner;
      Item   : Stores.Store;
      Status : in out Model_Runner.Errors.Error_Info) is null;

   --  What the runner is, for the record a person audits later: the
   --  command it runs, or the model.
   --
   --  @param Self The runner.
   --  @param Text Set to its description; left empty when it says none.
   procedure Describe
     (Self : Agent_Runner;
      Text : in out Ada.Strings.Unbounded.Unbounded_String) is null;

   --  Where a working agent's children are made and answered for.
   type Child_Host (<>) is tagged limited private;

   --  Make a child of the agent now working -- the root, or the innermost
   --  child still open -- and build the context it is given.
   --
   --  @param Host The host.
   --  @param Role What the child is for, as the parent names it.
   --  @param Need required, optional or advisory; anything else is required.
   --  @param Brief What the child is asked, in the parent's words.
   --  @param Retry_Of The child this one is run again for, or "".
   --  @param Child_Id The child.
   --  @param Context What it is told.
   --  @param Budget The tokens it may generate.
   --  @param Status Framework_Permission_Denied when the parent may not
   --    create children, Framework_Limit_Exceeded past a limit.
   --  @param Left What the parent's own run has left to spend now: what it
   --    generated is charged to its record only when it ends, and a child
   --    given half the record's rest took what the parent spent meanwhile.
   --  @param Documents_Only Whether every output the helper must write is
   --    a document, which inference.helpers may set apart.
   --  @param Inputs The files it starts from, quoted in its context where
   --    they fit.
   procedure Open_Child
     (Host     : in out Child_Host;
      Role     : String;
      Need     : String;
      Brief    : String;
      Retry_Of : String;
      Child_Id : out Ada.Strings.Unbounded.Unbounded_String;
      Context  : out Ada.Strings.Unbounded.Unbounded_String;
      Budget   : out Natural;
      Status   : out Model_Runner.Errors.Error_Info;
      Left     : Natural := Natural'Last;
      Documents_Only : Boolean := False;
      Inputs   : Name_Lists.Vector := Name_Lists.Empty_Vector);

   --  Take the innermost open child's answer: hold it to the child result
   --  contract, keep it, charge what it used and record how it ended.
   --
   --  @param Host The host.
   --  @param Answer What it answered.
   --  @param Tokens The tokens it generated.
   --  @param Ran A failure to run it at all.
   --  @param Told What its parent is told: the result, not the transcript.
   --  @param Retry Whether it is to be run again, with Retry_Of naming it.
   --  @param Prompt_Tokens How long its conversation came to be, in tokens.
   --  @param Prompt_Read_Tokens Prompt tokens evaluated rather than reused.
   --  @param Prompt_Reused_Tokens Prompt tokens retained in its KV cache.
   --  @param Prompt_Milliseconds Time spent evaluating prompt tokens.
   --  @param First_Cache_Event Why its first prompt did or did not reuse.
   --  @param Last_Cache_Event Why its last prompt did or did not reuse.
   procedure Close_Child
     (Host   : in out Child_Host;
      Answer : String;
      Tokens : Natural;
      Ran    : Model_Runner.Errors.Error_Info;
      Told   : out Ada.Strings.Unbounded.Unbounded_String;
      Retry  : out Boolean;
      Prompt_Tokens : Natural := 0;
      Prompt_Read_Tokens : Natural := 0;
      Prompt_Reused_Tokens : Natural := 0;
      Prompt_Milliseconds : Natural := 0;
      First_Cache_Event : Model_Runner.Generation.Prefix_Cache_Event :=
        Model_Runner.Generation.No_Cache_Event;
      Last_Cache_Event : Model_Runner.Generation.Prefix_Cache_Event :=
        Model_Runner.Generation.No_Cache_Event);

   --  Record a tool call the agent now working made, on its invocation.
   --
   --  @param Host The host.
   --  @param Named The tool.
   --  @param Arguments Its arguments.
   --  @param Answer What it answered.
   --  @param Number The entry Note_Start made for it, to fill in; nought
   --    for a new entry.
   --  @param Ended How it ended, as a word; "" for none.
   procedure Note_Call
     (Host      : in out Child_Host;
      Named     : String;
      Arguments : String;
      Answer    : String;
      Number    : Natural := 0;
      Ended     : String := "");

   --  Record a reply of the model's on the invocation now running.
   --
   --  @param Host The host.
   --  @param Text The reply, as the model wrote it.
   procedure Note_Reply (Host : in out Child_Host; Text : String);

   --  Record what the harness told the model, between its replies, on the
   --  invocation now running.
   --
   --  @param Host The host.
   --  @param Text What the model was told.
   procedure Note_Told (Host : in out Child_Host; Text : String);

   --  Record a call that may change state as started, before it runs, on
   --  the invocation now running; Note_Call with Number fills it in. A run
   --  that stops between leaves it said, and recovery names it.
   --
   --  @param Host The host.
   --  @param Named The tool.
   --  @param Arguments Its arguments.
   --  @param Number The entry, for Note_Call; nought where none was made.
   --  @param Status A failure putting it in the state: the call must then
   --    not run, or a run stopped in it would leave nothing to say it may
   --    have taken effect.
   procedure Note_Start
     (Host      : in out Child_Host;
      Named     : String;
      Arguments : String;
      Number    : out Natural;
      Status    : out Model_Runner.Errors.Error_Info);

   --  One part of a task, as its plan holds it.
   --  @field Id Native task identity of this part.
   --  @field Title Retained title of the part.
   --  @field State Native lifecycle state observed when planning.
   type Planned_Part is record
      Id    : Ada.Strings.Unbounded.Unbounded_String;
      Title : Ada.Strings.Unbounded.Unbounded_String;
      State : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   --  Ordered parts retained in a native work plan.
   package Part_Lists is new Ada.Containers.Vectors (Positive, Planned_Part);

   --  What a task's run is to be, worked out from the project state before
   --  its agent is called: the task and its kind, what the agent may do --
   --  write, check and by which profile, hand parts to helpers and how
   --  many, propose tasks, split the task -- its parts, and its budgets.
   --  The instructions the agent is given are this, rendered -- Rendered is
   --  the one place it becomes words -- and it is one object a caller can
   --  show, or set what a run did against.
   --  Effective task execution authority and bounded work controls resolved by the native harness.
   --  @field Task_Id Exact native task selected for execution.
   --  @field Kind Task kind whose schema and policy govern the execution.
   --  @field May_Write Whether the effective task authority allows writing during this execution.
   --  @field May_Check Whether the execution may invoke configured independent checks.
   --  @field Profile Verification profile selected for the task.
   --  @field May_Delegate Whether the task may request native child agents.
   --  @field Max_Helpers Maximum child-agent population permitted by effective policy.
   --  @field May_Propose Whether the execution may propose changes to managed intent.
   --  @field May_Split Whether the execution may decompose the task into native parts.
   --  @field Apart Whether source changes must remain in an isolated workspace until controlled integration.
   --  @field Read_Specs Whether the execution may read managed specifications.
   --  @field Source_Roots Permitted source-write roots after all authority layers are intersected.
   --  @field Source_Denied Source paths excluded from the permitted write roots.
   --  @field Write_Specs Whether the execution may modify managed specifications.
   --  @field Spec_Roots Permitted specification-write roots.
   --  @field Max_Steps Maximum native work steps or tool calls allowed for the task.
   --  @field Seconds Maximum execution duration in seconds.
   type Execution_Plan is record
      Task_Id      : Ada.Strings.Unbounded.Unbounded_String;
      Kind         : Ada.Strings.Unbounded.Unbounded_String;
      May_Write    : Boolean := False;
      May_Check    : Boolean := False;
      Profile      : Ada.Strings.Unbounded.Unbounded_String;
      May_Delegate : Boolean := False;
      Max_Helpers  : Natural := 0;
      May_Propose  : Boolean := False;
      May_Split    : Boolean := False;
      Apart        : Boolean := False;

      --  What it may read: the source, the specifications.
      Read_Source  : Boolean := False;
      Read_Specs   : Boolean := False;

      --  What it may write: source files, under these roots where any are
      --  named and not under these; specifications, under these roots
      --  where any are named.
      Write_Source  : Boolean := False;
      Source_Roots  : Name_Lists.Vector;
      Source_Denied : Name_Lists.Vector;
      Write_Specs   : Boolean := False;
      Spec_Roots    : Name_Lists.Vector;

      --  Its parts: identifier, title and state each.
      Parts        : Part_Lists.Vector;

      --  The most tool calls and steps a run may take, and the seconds it
      --  is given; nought for no bound.
      Max_Calls    : Natural := 0;
      Max_Steps    : Natural := 0;
      Seconds      : Natural := 0;

      --  What its model calls are set by: the mode, the profile its kind
      --  or its own field picks, and the configuration's revision. Each
      --  call's settings are resolved as it is made, by what it is for and
      --  the model it runs on (Policy_For_Call) -- never told the agent.
      Inference    : Inference_Policy.Selection;
   end record;

   --  The plan for a task's run, by the permissions its agent holds.
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @param Allowed The agent's permissions.
   --  @param Apart Whether it works apart, in a workspace.
   --  @param Helpers Whether the runner can make helpers.
   --  @return The plan.
   function Plan_For
     (Item    : Stores.Store;
      Task_Id : String;
      Allowed : Permissions.Permission_Set;
      Apart   : Boolean;
      Helpers : Boolean := True) return Execution_Plan;

   --  A plan as the agent is told it: how to answer, what it may do, its
   --  budget where it has one, and its parts.
   --
   --  @param Plan The plan.
   --  @return The text.
   function Rendered (Plan : Execution_Plan) return String;

   --  What a plan lets its agent do, in the words the agent is told it:
   --  only what it has a tool or a way to do, as "read the source; write
   --  files".
   --
   --  @param Plan The plan.
   --  @return The words.
   function Permitted_Words (Plan : Execution_Plan) return String;

   --  The lines of the project a check's output names as FILE:LINE --
   --  calc.adb:5 -- quoted from the file, three at most, each on a line of
   --  its own: a model read "overflow check failed" at calc.adb:5 and
   --  reasoned about another expression for pages, the line itself never
   --  read again.
   --
   --  @param Text The output.
   --  @param Project The project's directory.
   --  @param Known The project's files, relative to it: a name is the one
   --    whose path it is or ends in.
   --  @return The lines, each a line break and "PATH line N is: TEXT"; ""
   --    where none.
   function Quoted_Lines (Text : String; Project : String; Known : Name_Lists.Vector) return String;

   --  What a failed check step's output is said with: its last lines and
   --  the project's lines they name (Quoted_Lines) -- but where an
   --  earlier step failed and this one raised, the program it ran was
   --  built before that failure, so it is said to be that, and no line of
   --  the sources is quoted for it. gemma-3 was shown its run's overflow
   --  under line 5 as it had rewritten it -- a line that never compiled --
   --  and said the checks reported wrong errors.
   --
   --  @param Output The step's log, its last lines.
   --  @param Failed_Before The label of the first required step that
   --    failed before this one, or "".
   --  @param Project The project's directory.
   --  @param Known The project's files, relative to it.
   --  @return The text to say after the step's line, starting with a
   --    line break.
   function Step_Output
     (Output, Failed_Before, Project : String; Known : Name_Lists.Vector) return String;

   --  What a task's agent is told after its context -- how to answer, the
   --  tools it holds and what it may do -- as /work would tell it now: the
   --  text /task context shows.
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @return The text.
   function Instructions_Of (Item : Stores.Store; Task_Id : String) return String;

   --  What a task's agent is told it may do, in words, as Instructions_Of
   --  tells it: only what it has a tool or a way to do.
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @return The words, as "read the source; write files"; "" where the
   --    task cannot be read.
   function May_Do (Item : Stores.Store; Task_Id : String) return String;

   --  Why a task's agent would be left unable to do it, by its own
   --  permissions or the session's sandbox: nothing to do at all, no file
   --  to write where its gate wants one, nothing to read, or no write where
   --  its component's files are. "" when it is able.
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @return What it lacks, and what gives it the rest.
   function Unable_Reason (Item : Stores.Store; Task_Id : String) return String;

   --  Before an agent first writes a file in the project itself -- not a
   --  workspace -- the file as it was is copied aside, so a run that fails
   --  part way can be undone where version control cannot: an untracked
   --  file, or one with a person's edits not committed.
   --
   --  A copy that cannot be made is a failure, not a file with nothing to
   --  go back to: the write is then not to be made.
   --
   --  @param Host The host.
   --  @param Path The file, relative to the project.
   --  @param Status Framework_Transaction_Failed naming the copy where it
   --    could not be made; success where it was made, was made before, or
   --    there is no file to keep.
   procedure Keep_Before_Write
     (Host   : in out Child_Host;
      Path   : String;
      Status : out Model_Runner.Errors.Error_Info);

   --  Whether the work's time is up: past it, no tool call is run.
   --
   --  @param Host The host.
   --  @return True once a bounded work's deadline has passed.
   function Time_Is_Up (Host : Child_Host) return Boolean;

   --  The agent now working: the root, or the innermost open child.
   --
   --  @param Host The host.
   --  @return Its id.
   function Current (Host : Child_Host) return String;

   --  What the agent now working may do, as May weighs it: its own
   --  grants and what is allowed now, together; nothing where its record
   --  will not read.
   --
   --  @param Host The host.
   --  @return The set.
   function Grants_Now (Host : Child_Host) return Permissions.Permission_Set;

   --  Whether the agent now working may do something.
   --
   --  @param Host The host.
   --  @param What The capability.
   --  @param Path Where, for a capability with roots; "" for anywhere.
   --  @return True when it is granted there.
   function May
     (Host : Child_Host;
      What : Permissions.Capability;
      Path : String := "") return Boolean;

   --  Where the agent now working may write, as its grants say it: what a
   --  refused write is answered with.
   --
   --  @param Host The host.
   --  @return write_source and write_specs with their roots, or nothing.
   function Where_Writes (Host : Child_Host) return String;

   --  How many model turns the root agent may take: the task kind's scalar
   --  task.max_steps.KIND, else agents.max_steps, else 24.
   --
   --  @param Host The host.
   --  @return The limit.
   function Steps (Host : Child_Host) return Positive;

   --  How many tool calls an agent on the task may make: the kind's scalar
   --  task.max_tool_calls.KIND, else agents.max_tool_calls; zero for no
   --  bound but its steps.
   --
   --  @param Host The host.
   --  @return The budget.
   function Tool_Budget (Host : Child_Host) return Natural;

   --  How many tokens the agent now working may still generate: its budget
   --  less what it has used; at least one, so that a spent budget is a
   --  bound and not taken for none.
   --
   --  @param Host The host.
   --  @return The tokens left.
   function Token_Budget (Host : Child_Host) return Positive;

   --  How long the agent working now may still work: the task's time,
   --  from the kind's scalar task.max_seconds.KIND, else
   --  agents.max_seconds, else the task's lease, which work must not
   --  outlive -- and a child no longer than half of what its parent had
   --  left when it opened (Open_Child), as with its tokens. Never less
   --  than a second while any is left to give.
   --
   --  @param Host The host.
   --  @return The time left, or 0.0 for no bound.
   function Time_Left (Host : Child_Host) return Duration;

   --  Whether the agents on the task are held to their model's pace
   --  within that time: Pace_Tokens at the speed they generate at.
   --
   --  @param Host The host.
   --  @return True where the task's time is set to model.
   function Is_Paced (Host : Child_Host) return Boolean;

   --  How long a check run now may take: the time left, and where the
   --  work is paced and its speed measured, no more than its pace leaves.
   --
   --  @param Host The host.
   --  @return Whole seconds, 1 at least; 0 where the work is not bounded.
   function Checks_Time (Host : Child_Host) return Natural;

   --  The task's pace, measured across its root's runs and its helpers'.
   --
   --  @param Host The host.
   --  @return Where it is kept.
   function Pace_Of (Host : in out Child_Host) return Model_Runner.Agent.Pace_Reference;

   --  Whether the task's pace is spent: what Pace_Tokens take at the speed
   --  measured so far, against the time since its first run began. False
   --  where the work is not paced or no speed is measured yet.
   --
   --  @param Host The host.
   --  @param Now The clock's reading now, as the runs read it.
   --  @return True where it is spent.
   function Pace_Spent (Host : Child_Host; Now : Model_Runner.Agent.Clock_Reading) return Boolean;

   --  The verification profile the task is checked with.
   --
   --  @param Host The host.
   --  @return Its name, or "" when none applies.
   function Task_Profile (Host : Child_Host) return String;

   --  The project state the host works in, for a tool to ask of.
   --
   --  @param Host The host.
   --  @return Its store.
   function Store_Of (Host : Child_Host) return not null access Stores.Store;

   --  Code Health provenance for the agent currently hosted.
   --
   --  @param Host The host.
   --  @return Current task identity.
   function Task_Id_Of (Host : Child_Host) return String;

   --  Return current task execution generation.
   --  @param Host The host.
   --  @return Current task execution generation.
   function Generation_Of (Host : Child_Host) return Natural;

   --  Return current isolated workspace identity, or empty in-project.
   --  @param Host The host.
   --  @return Current isolated workspace identity, or empty in-project.
   function Workspace_Of (Host : Child_Host) return String;

   --  The current agent's most recent invocation.
   --  @param Host Active work host.
   --  @return Invocation identity, or empty before the first invocation.
   function Invocation_Of (Host : Child_Host) return String;

   --  Whether the agent now working may run a verification profile: run_build
   --  for a profile whose name says build, run_static_analysis for one that
   --  says analysis or lint, run_tests for any other -- each within its
   --  profiles -- and only where it works in the project itself, not in a
   --  workspace of its own the checks would not see.
   --
   --  @param Host The host.
   --  @param Profile The profile.
   --  @return True when it may.
   function May_Check (Host : Child_Host; Profile : String) return Boolean;

   --  Run a verification profile for the agent now working, and say how it
   --  went: each check, and for one that failed what it reported. The
   --  evidence is kept, as any other.
   --
   --  @param Host The host.
   --  @param Profile The profile.
   --  @param Report What the agent is told.
   --  @param Status A failure to run it at all.
   --  @param Affected Whether to check only what the work so far
   --    reaches: the files it changed, traced to the tests they touch, and
   --    the narrower profile the configuration names for that width
   --    (verification.scope) -- the task's own profile where nothing
   --    narrower applies or nothing was changed. The report says which.
   procedure Run_Checks
     (Host     : in out Child_Host;
      Profile  : String;
      Report   : out Ada.Strings.Unbounded.Unbounded_String;
      Status   : out Model_Runner.Errors.Error_Info;
      Affected : Boolean := False);

   --  Run, after a change, the checks the decisions that govern the task
   --  hold every change to -- those the harness proposed from failures
   --  mended alike in earlier tasks, once a person or the policy accepted
   --  them -- and say what they reported where one failed: the agent hears
   --  it with the change, not a check run later. Apart from the work's
   --  evidence: never kept, so a few of the profile's checks never stand
   --  for all of them.
   --
   --  @param Host The host.
   --  @param Report What the agent is told; "" where every one passed, or
   --    no such decision governs the task, or it may not run them.
   procedure Lesson_Checks
     (Host   : in out Child_Host;
      Report : out Ada.Strings.Unbounded.Unbounded_String);

   --  Keep what the agent now working found, from a record_observation
   --  call's arguments: kind, summary, and the files, symbols and evidence
   --  it names. Kept at once, as an observation of the task -- its
   --  generation, the agent, its parent and its invocation the host's own,
   --  never the call's -- so a run that ends or forgets has not lost it.
   --
   --  @param Host The host.
   --  @param Arguments The call's arguments, a JSON object.
   --  @param Report What the agent is told: kept as which, or why not.
   --  @param Status Why it was not kept.
   procedure Record_Observation
     (Host      : in out Child_Host;
      Arguments : String;
      Report    : out Ada.Strings.Unbounded.Unbounded_String;
      Status    : out Model_Runner.Errors.Error_Info);

   --  Whether a file is one of the checks the work is judged by, which its
   --  agent may not change: a file the task's check commands name, or one
   --  already under the project's test roots (repository.tests). Changed to
   --  pass, a check judges nothing -- a 4B rewrote the test of the function
   --  it was asked to fix until it could not fail. Where a check is wrong,
   --  the agent says so and a person decides. A task of kind test, whose
   --  work is its tests, is judged by none of its own.
   --
   --  @param Host The host.
   --  @param Path The file, relative to the project.
   --  @return True when the work may not change it.
   function Judged_By (Host : Child_Host; Path : String) return Boolean;

   --  The files a task's work is judged by, as they are now: what
   --  Judged_By refuses, listed for an agent run as a process of its own
   --  to be held to, and for its changes to be judged by after.
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @param Profile_Text Its profile's checks.
   --  @return Each, relative to the project.
   function Judged_Files
     (Item         : Stores.Store;
      Task_Id      : String;
      Profile_Text : String) return Name_Lists.Vector;

   --  What an answer's report lacks to be taken, as the harness reads it:
   --  the root's against the work's contract, a helper's against a
   --  helper's. "" where it holds.
   --
   --  @param Root Whether it is the root's answer.
   --  @param Answer The answer.
   --  @return The field and what is wrong with it; "" when it holds.
   function Report_Refusal (Root : Boolean; Answer : String) return String;

   --  What an agent's loop does once a round of its run has ended.
   type Round_Step is
     (Ask_To_Fix,     --  Its last checks failed: sent back once to fix them.
      Check_For_It,   --  Said done with no check run: the harness runs them.
      Ask_To_Mend,    --  Its report cannot be taken: handed back once.
      Ask_To_Report,  --  Repeating a write already made: asked for its report.
      Ask_To_Go_On,   --  Its reply was empty: asked once to go on.
      --  A root that answered without a call, or a helper that said done
      --  without one: told nothing changed.
      Ask_To_Call,
      Finish);        --  Its answer stands.

   --  How a round ended, as the loop decides on it.
   --  @field Root Whether this is the root agent rather than a helper.
   --  @field Repeating The loop detected repeated calls without useful progress.
   --  @field Round One-based round number for the current agent.
   --  @field Asked_To_Fix The agent has already been asked to repair failing checks.
   --  @field Asked_To_Mend The agent has already received a correction request for its result contract.
   --  @field Asked_To_Report The agent has already been asked for its final report.
   --  @field Asked_To_Go_On The agent has already been asked to continue after an empty reply.
   --  @field Checks_Failing The latest observed checks failed.
   --  @field May_Check The effective authority permits the agent to run checks.
   --  @field Time_Left The run still has time available for another round.
   --  @field Calls Number of tool calls made by the agent.
   --  @field Wrote Observed calls wrote project content.
   type Round_State is record
      Root            : Boolean := True;
      --  How the run stopped: it answered, or kept repeating a call.
      Answered        : Boolean := False;
      Repeating       : Boolean := False;
      Round           : Positive := 1;
      Asked_To_Fix    : Boolean := False;
      Asked_To_Mend   : Boolean := False;
      Asked_To_Report : Boolean := False;
      Asked_To_Go_On  : Boolean := False;
      --  Whether a work's host stands behind it, and what it says.
      Hosted          : Boolean := False;
      Checks_Failing  : Boolean := False;
      May_Check       : Boolean := False;
      Time_Left       : Boolean := False;
      --  The checks it ran itself, the calls it made, whether it wrote.
      Check_Runs      : Natural := 0;
      Calls           : Natural := 0;
      Wrote           : Boolean := False;
      --  Its last reply's answer, where the last turn is its own.
      Answer          : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   --  The next step of an agent's loop: a root has three rounds, a helper
   --  two, and each sending back is made once.
   --
   --  @param State How the round ended.
   --  @return What the loop does next.
   function Next_Step (State : Round_State) return Round_Step;

   --  Whether the last checks the work ran failed: what it reports done
   --  then is not, by its own checks.
   --
   --  @param Host The host.
   --  @return True after a run of the checks that failed, until one passes.
   function Checks_Failing (Host : Child_Host) return Boolean;

   --  The first record of the work the state could not keep, or success:
   --  tokens spent, a call's answer, a helper ended. No call that changes
   --  state is let start after one, and the work ends saying it.
   --
   --  @param Host The host.
   --  @return The failure.
   function Unkept (Host : Child_Host) return Model_Runner.Errors.Error_Info;

   --  Whether what the project allows the work now can be established:
   --  the task it is held by reads. Where it does not, every permission
   --  is refused, and the refusal is said as this, not as policy.
   --
   --  @param Host The host.
   --  @return True when it reads.
   function Authority_Readable (Host : Child_Host) return Boolean;

   --  What changed its meaning since a context told an agent of it: each
   --  requirement and decision its manifest names whose meaning now is not
   --  the one it was told -- revised while the attempt ran.
   --
   --  @param Item The store.
   --  @param Manifest_Id The context's manifest.
   --  @return Their identifiers, comma-separated; "" where none.
   function Authority_Changed (Item : Stores.Store; Manifest_Id : String) return String;

   --  The files the agent now working was shown in its context, each at the
   --  revision it was read at: path, a tab, the revision. Its tools hold
   --  a write to them as read at those -- a file changed since its excerpt
   --  was taken is read again before it is written over.
   --
   --  @param Host The host.
   --  @return The lines.
   function Shown_Revisions (Host : Child_Host) return Name_Lists.Vector;

   --  Set the call the agent now working is about to make, and keep what
   --  it was set to on its invocation: the run's selection -- its helper's
   --  own, for a helper -- and what the call is for, settled against what
   --  the session was told and what its model takes. A helper run again
   --  for one that failed recovers, one whose role checks analyses,
   --  whatever it is asked. Made before each round the harness gives the
   --  agent, never during one: a round's steps are all set alike.
   --
   --  @param Host The host.
   --  @param Doing What the call is for.
   --  @param Invoked What the session was told.
   --  @param Model The controls the model's template reads.
   --  @param Policy The call's settings; the session's own where Status
   --    fails.
   --  @param Status As Inference_Policy.Resolve says, or what keeping the
   --    settings on the call failed with; the call is then not to be made.
   procedure Policy_For_Call
     (Host    : in out Child_Host;
      Doing   : Inference_Policy.Activity;
      Invoked : Inference_Policy.Invocation_Settings;
      Model   : Inference_Policy.Reasoning_Controls;
      Policy  : out Inference_Policy.Effective;
      Status  : out Model_Runner.Errors.Error_Info);

   --  The selection the agent now working's calls are set by.
   --
   --  @param Host The host.
   --  @return The selection.
   function Selection_Now (Host : Child_Host) return Inference_Policy.Selection;

   --  Count tokens the agent now working generated against its budget.
   --
   --  @param Host The host.
   --  @param Tokens How many.
   --  @param Prompt_Tokens How long its conversation came to be.
   --  @param Prompt_Read_Tokens Prompt tokens evaluated rather than reused.
   --  @param Prompt_Reused_Tokens Prompt tokens retained in its KV cache.
   --  @param Prompt_Milliseconds Time spent evaluating prompt tokens.
   --  @param First_Cache_Event Why its first prompt did or did not reuse.
   --  @param Last_Cache_Event Why its last prompt did or did not reuse.
   procedure Spend
     (Host          : in out Child_Host;
      Tokens        : Natural;
      Prompt_Tokens : Natural := 0;
      Prompt_Read_Tokens : Natural := 0;
      Prompt_Reused_Tokens : Natural := 0;
      Prompt_Milliseconds : Natural := 0;
      First_Cache_Event : Model_Runner.Generation.Prefix_Cache_Event :=
        Model_Runner.Generation.No_Cache_Event;
      Last_Cache_Event : Model_Runner.Generation.Prefix_Cache_Event :=
        Model_Runner.Generation.No_Cache_Event);

   --  An agent that can have children: it is given the host they are made
   --  through as it runs.
   type Parenting_Runner is interface and Agent_Runner;

   --  The model it runs, as a context is budgeted for: its own limits, not
   --  a configured guess.
   --
   --  @param Self The runner.
   --  @return Its profile.
   function Profile (Self : Parenting_Runner) return Context.Model_Profile is abstract;

   --  Run the agent, with children made through Children.
   --
   --  @param Self The runner.
   --  @param Prompt_Path The file its context and instructions are in.
   --  @param Project The project directory it works in.
   --  @param Children Where its children are made.
   --  @param Answer What it answered.
   --  @param Status A failure to run it at all.
   procedure Run_Parenting
     (Self        : Parenting_Runner;
      Prompt_Path : String;
      Project     : String;
      Children    : in out Child_Host'Class;
      Answer      : out Ada.Strings.Unbounded.Unbounded_String;
      Status      : out Model_Runner.Errors.Error_Info) is abstract;

   --  What a run of work did.
   --  @field Task_Id Native task selected for this run.
   --  @field Agent_Id Agent record retained for this run.
   --  @field Invocation_Id Recorded model invocation for the run.
   --  @field Manifest_Id Source-bound context manifest supplied to the agent.
   --  @field Evidence_Id Independent verification evidence produced for the work, or empty when none was taken.
   --  @field Summary Summary retained from the agent answer.
   --  @field Changed_Files Files the harness independently observed changing.
   --  @field Reason Harness explanation when the task did not complete.
   --  @field Scope_Reason Why the independent verification scope was selected.
   type Report is record
      Task_Id       : Ada.Strings.Unbounded.Unbounded_String;
      Agent_Id      : Ada.Strings.Unbounded.Unbounded_String;
      Invocation_Id : Ada.Strings.Unbounded.Unbounded_String;
      Manifest_Id   : Ada.Strings.Unbounded.Unbounded_String;
      Evidence_Id   : Ada.Strings.Unbounded.Unbounded_String;

      --  The workspace the agent wrote in, when the project isolates work.
      Workspace_Id  : Ada.Strings.Unbounded.Unbounded_String;

      --  What the agent proposed that was not made, each with why: kept as
      --  an issue for a person instead.
      Kept_Back     : Name_Lists.Vector;

      --  Why the tree of a workspace taken in could not be removed: the
      --  work is the project's all the same, and the next opening tries
      --  again (Workspaces.Release_Leftovers). Empty where it went.
      Tree_Left     : Ada.Strings.Unbounded.Unbounded_String;

      --  The result the answer's issues -- and what was kept back -- are
      --  kept as, where there were any.
      Issue_Id      : Ada.Strings.Unbounded.Unbounded_String;

      --  What the agent claimed, and what the files show it changed.
      Claimed       : Ada.Strings.Unbounded.Unbounded_String;
      Summary       : Ada.Strings.Unbounded.Unbounded_String;
      Changed_Files : Name_Lists.Vector;

      --  Where the task ended, and why when not complete.
      Final_State   : Ada.Strings.Unbounded.Unbounded_String;
      Reason        : Ada.Strings.Unbounded.Unbounded_String;

      --  Requirements whose verification changed.
      Requirements  : Name_Lists.Vector;

      --  The agent's children, one a line: each one's need, how it ended,
      --  its result and summary.
      Children      : Name_Lists.Vector;

      --  The candidate tasks, decisions and specifications made from what it
      --  proposed.
      Proposed      : Name_Lists.Vector;

      --  Titles its answer proposed more than once: made once.
      Twice         : Name_Lists.Vector;

      --  The tasks it says this one should wait for: kept as said, not
      --  made so.
      Waits_For     : Name_Lists.Vector;

      --  How widely it was verified -- certain_tests, component_tests or
      --  full_suite -- and why.
      Scope         : Ada.Strings.Unbounded.Unbounded_String;
      Scope_Reason  : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   --  Put back the tasks whose agents stopped without finishing: a running
   --  task whose lease has run out is blocked, with why, and its agent and
   --  every child of it recorded as ended. Where scalar recovery.running
   --  says failed it is failed instead, and where it says accepted it is
   --  accepted again, for another try.
   --
   --  @param Item The store.
   --  @param Recovered The tasks put back.
   --  @param Status A failure committing it.
   procedure Recover
     (Item      : in out Stores.Store;
      Recovered : out Name_Lists.Vector;
      Status    : out Model_Runner.Errors.Error_Info);

   --  Readiness and which requirements are verified, worked out again as
   --  the state now stands: what a command that changed the state -- a
   --  bootstrap, a revision -- leaves to follow from it, said under that
   --  command rather than the next one.
   --
   --  @param Item The store.
   --  @param Said Each requirement whose state moved, and why, one a line.
   --  @param Status A failure committing it.
   procedure Reevaluate
     (Item   : in out Stores.Store;
      Said   : out Name_Lists.Vector;
      Status : out Model_Runner.Errors.Error_Info);

   --  Note in a task's history that what its work wrote was put back as
   --  the project had it: its work is in the project no more, and no change
   --  there is credited to it until it is taken in again.
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @param Copy The kept copy put back.
   --  @param Status A failure keeping it: the task's history does not say
   --    what the project holds of its work.
   procedure Note_Undone
     (Item : in out Stores.Store; Task_Id, Copy : String; Status : out Model_Runner.Errors.Error_Info);

   --  Note_Undone, staged in a change of the caller's rather than kept on
   --  its own: what a restore says of several tasks is kept as one, or not
   --  at all.
   --
   --  @param Item The store.
   --  @param Change The change it is staged in.
   --  @param Task_Id The task.
   --  @param Copy The kept copy put back; "" for its work back.
   --  @param Status A failure staging it; the change is then spoiled.
   procedure Note_Undone
     (Item    : Stores.Store;
      Change  : in out Stores.Transaction;
      Task_Id : String;
      Copy    : String;
      Status  : out Model_Runner.Errors.Error_Info);

   --  Note, in the change a restore keeps what it says of whose work in,
   --  that the restore of a kept copy is kept: what the next opening reads
   --  to settle a restore stopped part way, as the store's commit has it.
   --
   --  @param Item The store.
   --  @param Change The change it is staged in.
   --  @param Task_Id The task the copy is of.
   --  @param Restore The copy and its restore's token (Workspaces.Restore_Token).
   --  @param Status A failure staging it; the change is then spoiled.
   procedure Note_Kept_Restore
     (Item    : Stores.Store;
      Change  : in out Stores.Transaction;
      Task_Id : String;
      Restore : String;
      Status  : out Model_Runner.Errors.Error_Info);

   --  Note in a task's history that a copy of its work was put back in the
   --  project: the files as they are now are its, as if taken in.
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @param Files The files put back, as the project names them.
   --  @param Status A failure keeping it: what integration holds the task's
   --    files to is not what they are.
   procedure Note_Restored
     (Item : in out Stores.Store; Task_Id : String; Files : Name_Lists.Vector;
      Status : out Model_Runner.Errors.Error_Info);

   --  Note_Restored, staged in a change of the caller's.
   --
   --  @param Item The store.
   --  @param Change The change it is staged in.
   --  @param Task_Id The task.
   --  @param Files The files put back, as the project names them.
   --  @param Status A failure reading the task.
   procedure Note_Restored
     (Item    : Stores.Store;
      Change  : in out Stores.Transaction;
      Task_Id : String;
      Files   : Name_Lists.Vector;
      Status  : out Model_Runner.Errors.Error_Info);

   --  The task whose work a file holds now, by what it holds: the one whose
   --  taking in -- or a copy of its work put back -- left it just so.
   --
   --  @param Item The store.
   --  @param Path The file, as the project names it.
   --  @return The task; "" where no task's work is what it holds.
   function Holder_Of (Item : Stores.Store; Path : String) return String;

   --  Forget what a task's last attempt answered: its work given up to be
   --  done afresh, the next attempt is not told it.
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @param Status A failure forgetting it: the next attempt would be told
   --    the last one's answer.
   procedure Forget_Last_Answer
     (Item : in out Stores.Store; Task_Id : String; Status : out Model_Runner.Errors.Error_Info);

   --  What File_Print says of a file that is not there, and of one that is
   --  and could not be read.
   Absent_Print     : constant String := "-";
   --  Fingerprint sentinel for an existing file that could not be read; never a known content match.
   Unreadable_Print : constant String := "?";

   --  A file's content as a fingerprint, as what a task took in is kept.
   --
   --  @param Path The file.
   --  @return Its fingerprint, of every byte however large; Absent_Print
   --    where there is no such file, Unreadable_Print where it could not be
   --    read -- not the same, and neither ever a match (Same_File_Print).
   function File_Print (Path : String) return String;

   --  Whether a file is known to hold what it held: both prints read, and
   --  alike. A file that could not be read either time is not known to be
   --  unchanged.
   --
   --  @param Then_Print The print kept.
   --  @param Now_Print The print now.
   --  @return True where they are the same known content, or both absent.
   function Same_File_Print (Then_Print, Now_Print : String) return Boolean;

   --  Everything a project's state needs looked at when it is opened, with
   --  no conversation to go on: what the store's own recovery did to its
   --  transactions and index; tasks left running with no one running them
   --  (Recover); agents and invocations no one is running any more,
   --  recorded as abandoned; workspaces whose directory is gone or whose
   --  task has ended, abandoned; readiness and which requirements are
   --  verified, worked out again. What it cannot settle itself -- a
   --  workspace directory with no record -- it says, and leaves.
   --
   --  @param Item The store.
   --  @param Opened What opening the store recovered.
   --  @param Said What it found and did, one a line; empty when there was
   --    nothing to do.
   --  @param Status A failure committing it.
   procedure Recover_On_Opening
     (Item   : in out Stores.Store;
      Opened : Stores.Recovery_Report;
      Said   : out Name_Lists.Vector;
      Status : out Model_Runner.Errors.Error_Info);

   --  Run one task.
   --
   --  @param Item The store.
   --  @param Task_Id The task, which must be ready.
   --  @param Runner The agent.
   --  @param Model The profile the context is budgeted for.
   --  @param Result What it did.
   --  @param Starting Told the agent, its context and its call just before
   --    the agent starts: what a person watching a long run wants to know.
   --  @param Status Framework_Task_Not_Ready when the task is not ready,
   --    Framework_Lease_Held when another agent holds it; a failure of the
   --    agent itself ends the task failed and is reported in Result, not
   --    here.
   procedure Execute
     (Item     : aliased in out Stores.Store;
      Task_Id  : String;
      Runner   : Agent_Runner'Class;
      Model    : Context.Model_Profile;
      Result   : out Report;
      Status   : out Model_Runner.Errors.Error_Info;
      Starting : access procedure (Agent_Id, Manifest_Id, Invocation_Id : String) := null);

   --  Take a task's workspace into the project, then verify the project as
   --  it now is and complete the task through its gates. Whoever asks is
   --  taken to have the right to integrate.
   --
   --  @param Item The store.
   --  @param Task_Id The task, in verification with a workspace waiting.
   --  @param Result What it did.
   --  @param Status Framework_Not_Found when the task has no workspace
   --    waiting, Framework_Integration_Conflict naming the files in
   --    conflict, or what the code joins when that is not accepted.
   --  @param Semantic_Accepted Whether the person takes it in whatever the
   --    code joins it to.
   --  @param Text_Resolved Whether the person has settled the conflicts of
   --    text in the workspace's files, which are taken over the project's.
   --  @param Replaced_Kept Where the project's copies are kept that a
   --    resolved anyway put the workspace's over; "" where none was.
   --  @param Authority Opaque independent permit required by a qualified project.
   procedure Take_In
     (Item    : in out Stores.Store;
      Task_Id : String;
      Result  : out Report;
      Status  : out Model_Runner.Errors.Error_Info;
      Semantic_Accepted : Boolean := False;
      Text_Resolved     : Boolean := False;
      Replaced_Kept     : String := "";
      Authority : Qualified_Integration.Permit := Qualified_Integration.No_Permit);

   --  Cancel a task, and let go of what it holds whatever its state: its
   --  agent and every child of it still going are recorded cancelled, its
   --  leases let go, a workspace written for it abandoned -- one that
   --  waits in verification, or is kept while the task is blocked, as much
   --  as a running one's.
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @param Status Framework_Transition_Invalid when it is not in a state
   --    that can be cancelled.
   --  @param Actor Who cancelled it, as Transitions.Apply keeps it.
   procedure Cancel
     (Item    : in out Stores.Store;
      Task_Id : String;
      Status  : out Model_Runner.Errors.Error_Info;
      Actor   : String := "");

   --  What the state says about how a task came to be where it is, as
   --  question and answer, one a line -- the questions a completed task
   --  must answer without a conversation: the revisions that applied, why
   --  it could start, what the model was told and which model it was, what
   --  changed and where, what verified it and with which tools, what
   --  justified its completion, what integration took its work in, and
   --  what its requirements' verification became.
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @return The answers, as QUESTION: ANSWER.
   function Audit (Item : Stores.Store; Task_Id : String) return Name_Lists.Vector;

   --  What a /work helper is told after its context: how to work and
   --  answer, in the words its root is told them.
   --
   --  @param May_Write Whether it may change files: one that may not is
   --    told to read and answer.
   --  @param May_Check Whether it may run the project's checks.
   --  @return The text.
   function Child_Instructions (May_Write : Boolean := True; May_Check : Boolean := True) return String;

   --  What a /work helper's context opens with, in the words a task's
   --  opens with.
   --
   --  @param Role What it is for, as its parent named it.
   --  @return The text.
   function Child_Opening (Role : String) return String;

   --  The instructions an agent is given after its context: how to answer.
   --
   --  @return The text.
   function Instructions return String;

private

   package Time_Vectors is new Ada.Containers.Vectors (Positive, Ada.Calendar.Time,
                                                        Ada.Calendar."=");

   package Selection_Vectors is new Ada.Containers.Vectors (Positive, Inference_Policy.Selection,
                                                             Inference_Policy."=");
   package Activity_Vectors is new Ada.Containers.Vectors (Positive, Inference_Policy.Activity,
                                                            Inference_Policy."=");

   type Child_Host (Item : not null access Stores.Store) is tagged limited record
      Task_Id : Ada.Strings.Unbounded.Unbounded_String;

      --  Whether the agents write in a workspace apart from the project,
      --  and the workspace's tree, where its checks run.
      Apart   : Boolean := False;
      Tree    : Ada.Strings.Unbounded.Unbounded_String;

      --  Whether the last checks run for the work failed.
      Checks_Failed : Boolean := False;
      --  The profile whose run failed: a pass of it, or of the whole,
      --  clears the failure; another's narrower pass does not.
      Failed_Running : Ada.Strings.Unbounded.Unbounded_String;
      --  And how wide its run was: 1 certain tests, 2 component tests, 3
      --  the whole profile.
      Failed_Width   : Natural := 0;

      --  What each file the work had changed held when its checks last
      --  failed, its path, a NUL and its text: what the change that made
      --  them pass is told against.
      At_Failure : Name_Lists.Vector;

      --  The files copied aside before their first write.
      Kept_Before : Name_Lists.Vector;

      --  Every file the agents asked to write, in the project or apart:
      --  what a check of the affected scope traces.
      Edited : Name_Lists.Vector;

      --  What the checks run for the agents wrote, path and fingerprint
      --  separated by a tab: the agents' changes are what is left.
      Written : Name_Lists.Vector;

      --  The model contexts are budgeted for.
      Model   : Context.Model_Profile;

      --  Each open agent's invocation, and when it was opened, in step with
      --  Open.
      Calls   : Name_Lists.Vector;
      Opened  : Time_Vectors.Vector;
      --  And when each must end: the root at the task's deadline, a child
      --  at half of what its parent had left when it opened (Time_Left).
      Ends    : Time_Vectors.Vector;

      --  How many turns the root may take, and tool calls each agent.
      Max_Steps   : Natural := 24;
      Max_Calls   : Natural := 0;

      --  The profile the work's checks run and what running it takes, as
      --  they stood when the work started: what a check means is fixed
      --  for the run, as its other limits are, while whether the agent
      --  may still run it is asked live (May_Check). Unfrozen, the task's
      --  profile as the configuration says it now.
      Profile        : Ada.Strings.Unbounded.Unbounded_String;
      Profile_Text   : Ada.Strings.Unbounded.Unbounded_String;
      Profile_Need   : Permissions.Capability := Permissions.Run_Build;
      Profile_Frozen : Boolean := False;

      --  And how often a failed helper is run again, and how far helpers
      --  reach, as they stood when the work started.
      Child_Retries  : Natural := 1;
      Limits         : aliased Agents.Limits;
      Limits_Frozen  : Boolean := False;

      --  When the work must be over, where it is bounded.
      Bounded     : Boolean := False;
      Deadline    : Ada.Calendar.Time := Ada.Calendar.Clock;

      --  Whether, within that, the work is held to its model's pace, and
      --  the pace as measured: the task's, kept for its root and every
      --  helper, not one of each's own.
      Paced       : Boolean := False;
      Pace        : aliased Model_Runner.Agent.Pace_State;

      --  What the root generated, and how long its conversation came to be.
      Root_Out                 : Natural := 0;
      Root_Prompt              : Natural := 0;
      Root_Prompt_Read         : Natural := 0;
      Root_Prompt_Reused       : Natural := 0;
      Root_Prompt_Milliseconds : Natural := 0;
      Root_First_Cache_Event   : Model_Runner.Generation.Prefix_Cache_Event :=
        Model_Runner.Generation.No_Cache_Event;
      Root_Last_Cache_Event    : Model_Runner.Generation.Prefix_Cache_Event :=
        Model_Runner.Generation.No_Cache_Event;

      --  Whether the root went over its token budget.
      Root_Over   : Boolean := False;

      --  The first record of the work the state could not keep -- tokens
      --  spent, a call's answer, a helper ended: what budgets, recovery and
      --  completion read, not a log. No change starts after it.
      Unkept      : Model_Runner.Errors.Error_Info := Model_Runner.Errors.Success;

      --  The root, then each child still open, innermost last.
      Open    : Name_Lists.Vector;

      --  What each open agent's calls are set by, in step with Open, and
      --  what its own work is for: a helper run again for one that failed
      --  mends it, one whose role checks analyses.
      Policies : Selection_Vectors.Vector;
      Doing    : Activity_Vectors.Vector;
   end record;

end Model_Runner.Framework.Work;
