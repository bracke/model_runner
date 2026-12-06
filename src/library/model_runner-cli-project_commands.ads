with Model_Runner.CLI.Command_Lines;
with Ada.Strings.Unbounded;

with Model_Runner.Cancellation;
with Model_Runner.Agent;
with Model_Runner.CLI.Options;
with Model_Runner.Errors;
with Model_Runner.Framework;
with Model_Runner.Framework.Context;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Work;
with Model_Runner.Llama;
with Model_Runner.Presentation;
with Model_Runner.Stops;

--  The project's commands, typed in the conversation.
--
--  A session with a model is where a project is developed, so the harness's
--  commands are typed there, between turns, as slash commands:
--
--    /init [TEMPLATE] [NAME=VALUE ...]     start the project's state
--    /bootstrap [FILE ...]                 read documents for requirements
--    /state                                where the project stands
--    /config                               the resolved configuration
--    /task [ACTION] [ARGUMENT] [NAME=VALUE ...]
--                                          list and manage tasks
--    /accept   /reject                     the one candidate waiting
--    /work [TASK]                          run a ready task, on this model
--    /cancel [TASK]                        cancel a task
--    /check [full]                         verify the project now
--    /req [ID]   /result ID                read a requirement or a result
--    /tree   /sym NAME   /refs NAME   /impact FILE   /trace NODE
--                                          ask the repository
--
--  The project is the directory the session was started in. None of these
--  asks the model anything except /work, and /work asks it in a
--  conversation of its own: its context is built from the project state,
--  never from the conversation on the screen, and the conversation on the
--  screen is left as it was. The model works with the built-in file tools
--  only -- no shell, no network -- inside the project or the workspace the
--  task is given, and may hand a part of the work to a child agent the
--  harness makes and answers for.
package Model_Runner.CLI.Project_Commands is
   --  The project's commands, typed in the conversation.

   --  What the last run of an agent was refused on its way -- a write
   --  where it may not, a path outside the project -- kept with the agent
   --  that ran rather than in this package, for its outcome to say.
   type Run_Notes is limited private;

   --  An agent that is the session's own model, already loaded. Cancel, when
   --  it is set, stops it and every child it made at the next token. Notes
   --  is where its runs leave what they were refused.
   --  @field Prepared Borrowed already-loaded target model.
   --  @field Session Borrowed conversation session used when no separate work session exists.
   --  @field Stop_Set Borrowed target-model stopping tokens.
   --  @field Screen Console receiving work progress and approval prompts.
   --  @field Item Immutable command options governing this agent.
   --  @field Cancel Cancellation token shared by the run and its children.
   --  @field Notes Per-agent record of refused work.
   --  @field Auto_Drafted Whether the drafter was selected automatically.
   --  @field Draft_Session Draft partner for the main conversation.
   --  @field Work_Draft_Session Draft partner belonging to the retained work session.
   --  @field Helper_Draft_Session Draft partner belonging to the serial helpers session.
   type Session_Agent
     (Prepared : not null access Model_Runner.Llama.Model;
      Session  : not null access Model_Runner.Llama.Session;
      Stop_Set : not null access constant Model_Runner.Stops.Set;
      Screen   : not null access Model_Runner.Presentation.Console;
      Item     : not null access constant Model_Runner.CLI.Options.Command;
      Cancel   : Model_Runner.Cancellation.Token_Reference;
      Notes    : not null access Run_Notes)
   is new Model_Runner.Framework.Work.Parenting_Runner with record
      --  Replies taken in place of the model's, for a test of what the
      --  session's work does around them; null for the model's own.
      Script : Model_Runner.Agent.Script_Reference := null;

      --  A session reserved for project work, separate from the conversation
      --  on the screen. It is opened lazily from Session's geometry and kept
      --  between /work calls, so an identical prefix remains committed. Null
      --  keeps the former one-session behaviour (and is useful to callers
      --  which do not own a second Session object).
      Work_Session : Model_Runner.Llama.Session_Access := null;

      --  The serial helpers' session. A delegate call keeps this cache for a
      --  retry and the next helper, exact prefix comparison deciding what is
      --  reusable. It is never the parent's Work_Session.
      Helper_Session : Model_Runner.Llama.Session_Access := null;

      --  The existing loader's immutable drafter and a distinct mutable
      --  partner for each retained target. Closed partners open lazily.
      Draft : access Model_Runner.Llama.Model'Class := null;
      Auto_Drafted : Boolean := False;
      Draft_Session : Model_Runner.Llama.Session_Access := null;
      Work_Draft_Session : Model_Runner.Llama.Session_Access := null;
      Helper_Draft_Session : Model_Runner.Llama.Session_Access := null;
   end record;

   --  Run the agent without children: a fresh conversation holding the
   --  task's context and the agent loop with the file tools. Where
   --  Work_Session is set, its longest matching committed prefix is retained
   --  between runs; otherwise Session is reset so the conversation on the
   --  screen is read again on its next turn.
   --
   --  @param Self The agent.
   --  @param Prompt_Path Where the task's context is.
   --  @param Project Where it works.
   --  @param Answer Its final answer.
   --  @param Status A failure of the loop.
   overriding procedure Run
     (Self        : Session_Agent;
      Prompt_Path : String;
      Project     : String;
      Answer      : out Ada.Strings.Unbounded.Unbounded_String;
      Status      : out Model_Runner.Errors.Error_Info);

   --  Run the agent with children: as Run, and where its permissions let
   --  it, it may hand a part of the work to a helper with the delegate tool.
   --  The harness makes the child through Children; it runs in an isolated
   --  KV session over the same prepared model, with the tools its own
   --  permissions give, and its parent is told only its result. Where
   --  Helper_Session is supplied, failure to open it fails the helper rather
   --  than letting its unrelated prompt replace the parent's cache.
   --
   --  @param Self The agent.
   --  @param Prompt_Path Where the task's context is.
   --  @param Project Where it works.
   --  @param Children Where its children are made.
   --  @param Answer Its final answer.
   --  @param Status A failure of the loop.
   overriding procedure Run_Parenting
     (Self        : Session_Agent;
      Prompt_Path : String;
      Project     : String;
      Children    : in out Model_Runner.Framework.Work.Child_Host'Class;
      Answer      : out Ada.Strings.Unbounded.Unbounded_String;
      Status      : out Model_Runner.Errors.Error_Info);

   --  Look at the state of the project in the session's directory, if there
   --  is one, as the session starts: what an interruption left is put right
   --  and said, before anything is asked of it.
   --
   --  @param Screen Where to write.
   --  @param Session_Start True where a session starts, so relative paths
   --    it is given are read from where it started, not from where an
   --    earlier session in the same process did; False where a session
   --    already under way looks again (after /init).
   procedure Recover_Here
     (Screen        : in out Model_Runner.Presentation.Console;
      Session_Start : Boolean := False);

   --  The session's model, as /work budgets a context for it: its file name,
   --  the session's own context size, the reply length asked for, and the
   --  tools it is offered.
   --
   --  @param Self The agent.
   --  @return Its profile.
   overriding function Profile
     (Self : Session_Agent) return Model_Runner.Framework.Context.Model_Profile;

   --  Whether a path the agent names stays in the tree its work is done in:
   --  relative, never climbing out, and -- links followed -- still inside
   --  it. A file not there yet is judged by the nearest part of its path
   --  that is. The tree is named, not taken from the process's directory.
   --
   --  @param Root The tree: the project, or a workspace's.
   --  @param Path The path, relative to it.
   --  @return True when it stays inside.
   function Within_Project (Root, Path : String) return Boolean;

   --  Whether a word is one of the project's commands.
   --
   --  @param Word The word as typed, slash included.
   --  @return True when it is.
   function Is_Project_Command (Word : String) return Boolean;

   --  Whether a project command runs the session's model: /work does, and
   --  waits for its weights' first reading; the rest are the project's
   --  records and its tree, and do not.
   --
   --  @param Word The word as typed, slash included.
   --  @return True when it does.
   function Runs_Model (Word : String) return Boolean;

   --  Every project command's name, a space before and after each: what
   --  completion offers, from the one table the commands are run from.
   --
   --  @return The names.
   function Command_Names return String;

   --  What a line asks, read once: the command, its words, its settings --
   --  every command's line read by this one reader before it is acted on.
   --
   --  @param Line The line typed.
   --  @return The request.
   function Request_Of (Line : String) return Model_Runner.CLI.Command_Lines.Request;

   --  Whether a project command may run while a message is being typed,
   --  the message kept to go on with: what its entry in the command table
   --  says -- every command but those that start a model's run or remake
   --  the project's set-up, which wait for the message to be sent.
   --
   --  @param Word The command, slash and all.
   --  @return Whether it runs mid-message.
   function Runs_Mid_Message (Word : String) return Boolean;

   --  The project's revision here, or nought where there is no project.
   --
   --  @return The revision.
   function Project_Revision return Natural;

   --  What changed in the project here since a revision, as a note to put
   --  before the session model's next turn -- the tasks moved, the runs
   --  made, the files a run changed -- so a conversation about the project
   --  does not go on from what it no longer is. Not the project's state:
   --  the store is that; this says only that it moved, and how.
   --
   --  @param Seen The revision the conversation last saw; moved to now.
   --  @return The note, or "" where nothing changed.
   function Changes_Since (Seen : in out Natural) return String;

   --  One help line for each command.
   --
   --  @param Screen Where to write.
   --  @param All_Of_Them Every command, where it applies here or not.
   procedure Help (Screen : in out Model_Runner.Presentation.Console; All_Of_Them : Boolean := False);

   --  Carry out a project command.
   --
   --  @param Line The line as typed.
   --  @param Screen Where to write.
   --  @param Agent The agent /work runs.
   procedure Run
     (Line   : String;
      Screen : in out Model_Runner.Presentation.Console;
      Agent  : Model_Runner.Framework.Work.Agent_Runner'Class);

   --  Carry out one session command -- /task list, /req accept REQ-001 --
   --  with no model loaded and no session around it: what a program that
   --  keeps project state for itself, a test among them, drives. The
   --  commands are the session's; nothing of this reaches the command line.
   --
   --  @param Line The command as a session takes it, its slash first.
   --  @param Screen Where to write.
   --  @param Status The exit status: that of the first error reported, or
   --    what the command's own part set.
   procedure Run_Without_Model
     (Line   : String;
      Screen : in out Model_Runner.Presentation.Console;
      Status : out Natural);

   --  Whether the /work just run held typing back unshown, and so the next
   --  line read, taken at once, was typed during it: asked once, it says
   --  so only the first time.
   --
   --  @return True after such a /work.
   function Typed_During_Work return Boolean;

   --  What an agent's last run was refused on the way -- a write where it
   --  may not, a path outside the project -- for its outcome to say.
   --
   --  @param Agent The agent /work ran.
   --  @return The refusals, a semicolon apart; empty for none, and for an
   --    agent that is not the session's.
   function Last_Refusals
     (Agent : Model_Runner.Framework.Work.Agent_Runner'Class) return String;

   --  Whether any of those was a path outside the project, which no
   --  permission reaches.
   --
   --  @param Agent The agent /work ran.
   --  @return True when one was.
   function Refused_Outside
     (Agent : Model_Runner.Framework.Work.Agent_Runner'Class) return Boolean;

   --  Where the session was started, as a path within the project it
   --  moved up to: src/shop, for paths typed there to be found.
   --
   --  @return The path; "" where it was started at the project's top.
   function Started_Below return String;

   --  A path typed in the session, as the directory the session was
   --  started in reads it: the session moves to its project's top, and a
   --  relative path was read from there -- /image cat.png looked above
   --  where it was typed, and /save notes.json wrote above it.
   --
   --  @param Path As typed.
   --  @return Path where it is absolute or nothing moved; otherwise the
   --    same path from the directory the session started in.
   function From_Session_Start (Path : String) return String;

   --  The issues /result lists: kept, not dismissed, not acted on.
   --
   --  @param Store The project's state, open.
   --  @return Their identifiers.
   function Open_Issues (Store : Model_Runner.Framework.Stores.Store) return Model_Runner.Framework.Name_Lists.Vector;

   --  The issues taken off /result's list, which /result restore puts back.
   --
   --  @param Store The project's state, open.
   --  @return Their identifiers.
   function Dismissed_Issues
     (Store : Model_Runner.Framework.Stores.Store) return Model_Runner.Framework.Name_Lists.Vector;

   --  The same, with the agent /work runs supplied: a test's own, in
   --  place of a model.
   --
   --  @param Line The command as a session takes it, its slash first.
   --  @param Screen Where to write.
   --  @param Agent What /work runs.
   --  @param Status The exit status, as Run_Without_Model sets it.
   procedure Run_With_Agent
     (Line   : String;
      Screen : in out Model_Runner.Presentation.Console;
      Agent  : Model_Runner.Framework.Work.Agent_Runner'Class;
      Status : out Natural);

private

   type Run_Notes is limited record
      Refused : Ada.Strings.Unbounded.Unbounded_String;
      Outside : Boolean := False;
   end record;

end Model_Runner.CLI.Project_Commands;
