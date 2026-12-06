with Ada.Containers.Indefinite_Hashed_Maps;
with Ada.Strings.Hash;
with Ada.Strings.Unbounded;

with Model_Runner.Errors;
with Model_Runner.Framework.Permissions;
with Model_Runner.Numerics;
with Model_Runner.Tools.Runner;
with Model_Runner.Tools.Schemas;

--  The runner of the built-in tools.
--
--  There are two sets. The pure set -- arithmetic, two string operations and
--  a fixed lookup -- answers from its arguments and nothing else: same
--  arguments, same answer, on every machine and every run. That is what the
--  eval needs, so `Definitions_Text` offers exactly those four and the eval
--  scores against them.
--
--  The full set adds tools that reach the world: a scratchpad the model
--  writes and reads, base64, the clock, files, a shell, a Python
--  interpreter, an HTTP fetch, a web search and SQLite. These do start
--  processes, open files and read the clock -- so this package no longer
--  keeps the "starts no process, opens no socket" promise the rest of the
--  library keeps, and the ones that reach the network or a database do it by
--  running `curl`, `python3`, `sqlite3` or `sh`, and say so plainly when
--  that program is not on the machine. `All_Definitions_Text` offers the
--  whole set, and `model_runner run --agent` uses it; the eval does not,
--  because a shell or a fetch is not a thing a test can keep answering the
--  same way.
package Model_Runner.Tools.Builtin is
   --  The runner of the built-in tools.

   --  The pure tools' definitions, as the JSON array Tools.Read takes. The
   --  same text drives the prompt, the grammar, and the answers, so they
   --  cannot drift. The eval offers these.
   --
   --  @return A JSON array of function definitions.
   function Definitions_Text return String;

   --  Every built-in tool's definitions, pure and impure alike. What
   --  `run --agent` offers.
   --
   --  @return A JSON array of function definitions.
   function All_Definitions_Text return String;

   --  Something that turns a text into one vector, for the retrieve tool's
   --  semantic ranking. A caller that has a model loaded supplies one (see
   --  Use_Embedder); with it, retrieve ranks a folder's passages by how close
   --  their meaning is to the query rather than by the words they share.
   --  Without one, retrieve ranks by words alone.
   --
   --  The vector is unit length, so the similarity of two texts is the dot
   --  product of their vectors.
   type Embedder is limited interface;

   --  Reduce Text to one unit-length vector.
   --
   --  @param Self The embedder.
   --  @param Text The text to embed.
   --  @param Vector Receives the vector in 0 .. Last; must be at least the
   --    model's embedding width wide, or Status fails.
   --  @param Last The last index written -- the embedding width minus one.
   --  @param Status Success, or a diagnostic when the text cannot be embedded
   --    or the buffer is too small.
   procedure Embed
     (Self   : in out Embedder;
      Text   : String;
      Vector : out Model_Runner.Numerics.Real_Array;
      Last   : out Natural;
      Status : out Model_Runner.Errors.Error_Info) is abstract;

   --  A reference to whatever embeds for the retrieve tool.
   type Embedder_Reference is access all Embedder'Class;

   --  Something that runs one self-contained subtask on a fresh agent loop of
   --  its own and hands back its answer, for the delegate tool. A caller that
   --  has a model loaded supplies one (see Use_Delegator); with it, the model
   --  can split a large job into pieces, each run by a sub-agent with its own
   --  budget and its own conversation, so the detail of a piece never fills
   --  the caller's own context -- only the answer comes back.
   --
   --  The sub-agent runs on a session of its own, so the caller's loop is not
   --  disturbed, and it is itself given no delegator, so delegation cannot
   --  recurse without bound: a sub-agent's own delegate call is declined.
   type Delegator is limited interface;

   --  How a sub-agent's run ended. Completed: it answered, and its answer
   --  is the result. Failed: it could not go on -- a render, a generation,
   --  a grammar failed, or it went round in circles. Cancelled: the run it
   --  belongs to was. Exhausted: a budget ran out -- steps, tokens, time --
   --  before it answered. Only Completed is a result; what a sub-agent said
   --  before it stopped any other way is not its answer.
   --  @enum Completed The child answered; this execution outcome does not independently verify its claims.
   --  @enum Failed The child could not continue after a runtime, rendering, grammar or progress failure.
   --  @enum Cancelled Cancellation of the enclosing run stopped the child.
   --  @enum Exhausted A step, token or time budget ended the child before an answer.
   type Sub_State is (Completed, Failed, Cancelled, Exhausted);

   --  A sub-agent's run, beside its answer: how it ended, why in words,
   --  and what it took.
   --  @field State How the child execution ended.
   --  @field Reason Recorded explanation of the child execution outcome.
   --  @field Timed Time was the budget that ran out.
   --  @field Steps Model steps consumed by the child.
   --  @field Calls Tool calls consumed by the child.
   --  @field Tokens Generated child tokens charged to the enclosing run.
   type Sub_Outcome is record
      State   : Sub_State := Failed;
      Reason  : Ada.Strings.Unbounded.Unbounded_String;
      Timed   : Boolean := False;
      Steps   : Natural := 0;
      Calls   : Natural := 0;
      Tokens  : Natural := 0;
   end record;

   --  Run Instruction as a subtask and return the sub-agent's final answer.
   --
   --  @param Self The delegator.
   --  @param Instruction The subtask, in the words the sub-agent is given as
   --    its task.
   --  @param Context What the calling run has left -- its cancellation, its
   --    deadline, its tokens -- which the sub-agent runs within: a child's
   --    budget is the least of its own and its parent's.
   --  @param Result Buffer receiving the sub-agent's answer from its first
   --    index, written only when it completed.
   --  @param Last The index of the last byte written, as a runner's Last
   --    is; Result'First - 1 when none was.
   --  @param Ended How the sub-agent's run ended; Timed says a budget of
   --    time was the one that ran out.
   --  @param Status Success, or a diagnostic when the subtask could not run.
   procedure Run_Sub
     (Self        : in out Delegator;
      Instruction : String;
      Context     : Model_Runner.Tools.Runner.Tool_Context;
      Result      : out String;
      Last        : out Natural;
      Ended       : out Sub_Outcome;
      Status      : out Model_Runner.Errors.Error_Info) is abstract;

   --  A reference to whatever runs a delegated subtask.
   type Delegator_Reference is access all Delegator'Class;

   --  Something that puts a question to the user and returns their answer,
   --  for the ask_user tool. A caller with a console supplies one (see
   --  Use_Inquirer); with it, the model can pause mid-loop to ask for what
   --  only the user knows -- a missing detail, a choice, a go-ahead -- and
   --  carry on with the answer. Without one, ask_user declines, so a run with
   --  no one to ask (an eval, a library embedding) does not block.
   type Inquirer is limited interface;

   --  Put Question to the user and return their answer.
   --
   --  @param Self The inquirer.
   --  @param Question The question, in the words the user is shown.
   --  @param Answer Buffer receiving the user's answer.
   --  @param Last Number of bytes written.
   --  @param Status Success, or a diagnostic when no answer can be had.
   procedure Ask
     (Self     : in out Inquirer;
      Question : String;
      Answer   : out String;
      Last     : out Natural;
      Status   : out Model_Runner.Errors.Error_Info) is abstract;

   --  A reference to whatever asks the user a question.
   type Inquirer_Reference is access all Inquirer'Class;

   --  A runner over the built-in tools. It carries the scratchpad the memory
   --  tools write and read, so a call to remember something is seen by a
   --  later call to recall it, for the life of this runner.
   type Instance is new Model_Runner.Tools.Runner.Instance with private;

   --  Give this runner an embedder, so its retrieve tool ranks by meaning.
   --  Passing null (the default state) leaves retrieve ranking by words.
   --
   --  @param Self The runner.
   --  @param Source What retrieve will embed with, or null.
   procedure Use_Embedder
     (Self : in out Instance; Source : Embedder_Reference);

   --  Give this runner a delegator, so its delegate tool runs a subtask on a
   --  sub-agent. Passing null (the default state) leaves delegate declining,
   --  which is also how a sub-agent's own runner is left, so delegation does
   --  not recurse without bound.
   --
   --  @param Self The runner.
   --  @param Source What delegate will run a subtask with, or null.
   procedure Use_Delegator
     (Self : in out Instance; Source : Delegator_Reference);

   --  Give this runner an inquirer, so its ask_user tool can put a question
   --  to the user. Passing null (the default state) leaves ask_user declining,
   --  so a run with no one to ask does not block.
   --
   --  @param Self The runner.
   --  @param Source What ask_user will ask through, or null.
   procedure Use_Inquirer
     (Self : in out Instance; Source : Inquirer_Reference);

   --  Back this runner's memory with a file, so what memory_put writes
   --  outlives the run: the notes already in the file are read in now, and
   --  each later memory_put writes the whole set back. Passing an empty path
   --  (the default state) keeps memory in this runner alone, gone when it is.
   --  The file is this runner's own -- two runs sharing one, or a fanned-out
   --  sub-agent sharing the caller's, would race on it -- so the caller gives
   --  it only to a runner whose memory calls do not overlap.
   --
   --  A file not there yet is no notes yet. One that is there and cannot
   --  be read, or does not parse to its last byte, is said, and the runner
   --  holds no notes: notes asked to be kept that cannot be found again
   --  are not an empty store.
   --
   --  @param Self The runner.
   --  @param Path The file to keep the notes in, or "" for memory in this
   --    runner alone.
   --  @param Status IO_Read_Failed, with why, where the file is there and
   --    cannot be read or is damaged.
   procedure Use_Memory_File
     (Self   : in out Instance;
      Path   : String;
      Status : out Model_Runner.Errors.Error_Info);

   --  Answer one call to a built-in tool.
   --
   --  A call to a tool not in the set, or with an argument it cannot read,
   --  is answered rather than refused: the result says what was wrong, in
   --  words the model reads as the tool's own answer, so the loop goes on
   --  and the model may correct itself. A tool that reaches the world and
   --  fails -- a missing file, a command that is not installed -- answers
   --  the same way, with an error the model can read. Status fails only when
   --  the answer would not fit the buffer.
   --
   --  @param Self The runner.
   --  @param Named The function called.
   --  @param Arguments The arguments, as one line of JSON.
   --  @param Result Buffer receiving the answer.
   --  @param Last Number of bytes written.
   --  @param Status Success or Tools_Too_Large.
   --  A string argument of a call, decoded from its JSON.
   --
   --  @param Args The call's arguments, a JSON object.
   --  @param Key The argument's name.
   --  @param Found Whether it was there as a string.
   --  @return Its content, or "" when not Found.
   function Text_Argument (Args : String; Key : String; Found : out Boolean)
     return String;

   --  Whether a call's arguments are a parameter schema -- an object of
   --  "type": "object" and "properties" -- rather than values: a model
   --  shown the tools wrote each one's schema back as its call.
   --
   --  @param Args The call's arguments, a JSON object.
   --  @return The parameters the schema requires, or every one it
   --    describes where it requires none, joined by ", "; "(none)" for a
   --    schema that describes none; "" when Args is no schema.
   function Schema_Given (Args : String) return String;

   --  A call's arguments with one string argument given another value --
   --  that argument alone, by its name, not by where its text first
   --  appears.
   --
   --  @param Args The call's arguments, a JSON object.
   --  @param Key The argument's name.
   --  @param Value Its new content.
   --  @return The arguments as JSON, or "" when they hold no such argument.
   function With_Text_Argument (Args : String; Key : String; Value : String) return String;

   --  A list-of-strings argument of a call, each decoded from its JSON.
   --
   --  @param Args The call's arguments, a JSON object.
   --  @param Key The argument's name.
   --  @param Items Its strings, in order; empty when it is not there.
   --  @param Found Whether it was there.
   --  @param Well_Formed False when it was there and was not a JSON array
   --    of strings -- a list written as one string among them, which is
   --    then not guessed at.
   procedure Text_List_Argument
     (Args        : String;
      Key         : String;
      Items       : out Schemas.Choice_Lists.Vector;
      Found       : out Boolean;
      Well_Formed : out Boolean);

   --  The tools this runner can carry out as it is wired: every built-in
   --  one, but delegate only where it has a delegator and ask_user only
   --  where it has somebody to ask. A tool the model is shown is one its
   --  call can run -- a model told of a tool the runner will decline spends
   --  its tokens choosing it.
   --
   --  @param Self The runner.
   --  @return A JSON array of function definitions.
   function Offered_Text (Self : Instance) return String;

   --  Execute one built-in tool under the configured context and return its normalized outcome.
   --  @param Self Configured built-in runner and its retained scratchpad.
   --  @param Named Built-in tool identity requested by the model.
   --  @param Arguments Complete JSON argument object supplied to the tool.
   --  @param Result Caller buffer receiving the textual tool response from its first index.
   --  @param Last Last written buffer index, or Result'First minus one for an empty response.
   --  @param Outcome Structured execution, refusal, change and resource-accounting result.
   --  @param Status Runner-level failure, distinct from the tool outcome returned to the model.
   overriding procedure Run
     (Self      : in out Instance;
      Named     : String;
      Arguments : String;
      Result    : out String;
      Last      : out Natural;
      Outcome   : out Model_Runner.Tools.Runner.Call_Outcome;
      Status    : out Model_Runner.Errors.Error_Info);

   --  Whether this runner carries out a tool the registry names: every tool
   --  but those a project's work carries out itself -- its checks and the
   --  questions to its graph -- is handled here, by one row each.
   --
   --  @param Named The tool.
   --  @return Whether a call to it is carried out here.
   function Handles (Named : String) return Boolean;

   --  Name the directory the file tools work in: a relative path a call
   --  gives is under it, said to the model as it gave it. Without one they
   --  work in the process's own, as a person's run does; a project's work
   --  names the project, so what it reaches is not whatever directory the
   --  process happens to be in.
   --
   --  @param Self The runner.
   --  @param Base The directory, absolute; "" for the process's own.
   procedure Set_Base (Self : in out Instance; Base : String);

   --  Hold a file as seen at a revision, as a read of it would: a change
   --  that finds it otherwise is refused until it is read again. For what
   --  the agent was shown before its first call -- its context's files.
   --
   --  @param Self The runner.
   --  @param Path The file, as the agent names it.
   --  @param Revision Its revision as shown.
   procedure Note_Seen (Self : in out Instance; Path : String; Revision : String);

   --  Hold what this task's searches find to what the agent now working
   --  may read, judged where each file lands, until Let_Reads_Go: a
   --  search over a folder is a read of each file it shows. A process of
   --  its own is held by its environment instead.
   --
   --  @param Root The tree the work is done in.
   --  @param Allowed What the agent may.
   procedure Hold_Reads (Root : String; Allowed : Model_Runner.Framework.Permissions.Permission_Set);

   --  End what Hold_Reads began, for this task.
   procedure Let_Reads_Go;

   --  Whether a file a search or the graph found may be shown: what the
   --  agent may read, as Hold_Reads holds it, or a process of its own its
   --  environment; every file where neither holds.
   --
   --  @param Path The file, within the tree.
   --  @return Whether it may be shown.
   function May_Read_Found (Path : String) return Boolean;

   --  The directory the file tools work in, as Set_Base named it; "" for
   --  the process's own.
   --
   --  @param Self The runner.
   --  @return The directory.
   function Base (Self : Instance) return String;

   --  What each built-in tool does to the state later calls read, as the
   --  registry describes it (Registry.Kind_Of).
   --  @param Self Configured built-in runner.
   --  @param Named Built-in tool identity to inspect.
   --  @return  State-change classification used by result reuse.
   overriding function Kind
     (Self : Instance; Named : String) return Model_Runner.Tools.Runner.Call_Kind;

   --  What each built-in tool reads or changes, as the registry describes
   --  it (Registry.Touches).
   --  @param Self Configured built-in runner.
   --  @param Named Built-in tool identity to inspect.
   --  @return  Resource whose changes invalidate this tool result.
   overriding function Touches
     (Self : Instance; Named : String) return Model_Runner.Tools.Runner.Resource;

   --  What a call reading the tree read, as it is now: a file it names by
   --  its contents' revision, and a folder or the whole tree -- a search,
   --  the graph, the checks -- by every file's name, size and time under
   --  it, the folders that start with a dot left out. "" for a call that
   --  reads no files.
   --  @param Self Configured built-in runner.
   --  @param Named Built-in tool identity to inspect.
   --  @param Arguments JSON arguments identifying the files or tree read by this call.
   --  @return  Current content or tree stamp, or empty when the call reads no files.
   overriding function Stamp
     (Self : Instance; Named : String; Arguments : String) return String;

   --  Which built-in tools are safe to run beside another call in the turn:
   --  those the registry marks so (Registry.Parallel), narrowed by what this
   --  runner holds -- retrieve only while it ranks by words alone, the one
   --  embedding session being shared, and delegate only where its delegator
   --  can run two subtasks at once.
   --  @param Self Configured built-in runner.
   --  @param Named Built-in tool identity to inspect.
   --  @return  Whether this runner can safely execute the tool beside another call.
   overriding function Parallel_Safe
     (Self : Instance; Named : String) return Boolean;

private

   package Revision_Maps is new Ada.Containers.Indefinite_Hashed_Maps
     (String, String, Ada.Strings.Hash, "=");

   --  The revisions, kept by calls that may run side by side.
   protected type Revisions is
      procedure Put (Path : String; Revision : String);
      procedure Forget (Path : String);
      function Has (Path : String) return Boolean;
      function Get (Path : String) return String;
   private
      Held : Revision_Maps.Map;
   end Revisions;

   --  The scratchpad: a bounded set of key-value notes the memory tools
   --  keep. Small on purpose -- a model's working memory, not a store.
   Max_Notes : constant := 64;

   type Note is record
      Key   : Ada.Strings.Unbounded.Unbounded_String;
      Value : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   type Notes is array (1 .. Max_Notes) of Note;

   type Instance is new Model_Runner.Tools.Runner.Instance with record
      Memory : Notes;
      Used   : Natural := 0;

      --  The directory a relative path a file tool is given is under; ""
      --  for the process's own.
      Base   : Ada.Strings.Unbounded.Unbounded_String;

      --  Each file's revision as this runner's agent last read or wrote
      --  it: a change to one that has moved since -- an editor, a helper,
      --  another process -- is refused, not made over what it did not see.
      Seen   : Revisions;

      --  The lines of each file this runner's agent last read in part, as
      --  FIRST:LAST ("" after a whole read): a passage an edit finds in more
      --  than one place is taken where it starts within them.
      Read_At : Revisions;

      --  The revision of each file this runner's agent last saw whole --
      --  read whole and not cut short, or wrote whole: a file written over
      --  is written over what it saw, not over a middle it never read.
      Whole  : Revisions;

      --  Each file's old_text in the last edit of it this runner's agent
      --  made: given again, it is the agent's view of a file it has since
      --  changed.
      Replaced : Revisions;

      --  What retrieve embeds with, or null to rank by words alone.
      Embed  : Embedder_Reference := null;

      --  What delegate runs a subtask with, or null to decline delegation.
      Sub    : Delegator_Reference := null;

      --  What ask_user asks through, or null to decline the question.
      Asker  : Inquirer_Reference := null;

      --  The file the notes are kept in, or empty for memory in this runner
      --  alone. When set, memory_put writes the whole set back after a change.
      Store  : Ada.Strings.Unbounded.Unbounded_String;
   end record;

end Model_Runner.Tools.Builtin;
