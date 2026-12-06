with Model_Runner.Conversation;
with Model_Runner.Agent;
with Model_Runner.Stops;
with Model_Runner.Text;
with Model_Runner.Cancellation;
with Model_Runner.CLI.Options;
with Model_Runner.Generation;
with Model_Runner.Llama;
with Model_Runner.Presentation;
with Model_Runner.Tools;

--  Interactive conversation.
--
--  Interactive mode keeps a structured committed history and renders it
--  through the model's own chat template on every turn. The history and the
--  KV cache are kept in step by verifying, before each turn, that the freshly
--  tokenized conversation is an exact prefix extension of what the cache
--  already holds; when it is not, the session is reset and the whole
--  conversation is re-evaluated. There is never a displayed history that
--  differs from the model's context.
--
--  Commands. The command tokens are protocol and are never localized; their
--  descriptions and responses are. An unknown command produces a localized
--  diagnostic and the session continues.
--
--    /exit   /reset   /help   /settings   /stats   /context   /system [TEXT]
--    /tools  /tool TEXT
--
--  and the project's own -- /init, /task, /work, /state and the rest --
--  which CLI.Project_Commands carries out between turns: the session is
--  where a project is developed, and /work runs the session's own model on
--  a task in a conversation apart from the one on the screen.
--
--  /system with no text removes the system message, which is otherwise the
--  one thing a session cannot undo: --system sets one before the first turn
--  and /system TEXT replaces it, and without this there is no way back to a
--  conversation that has none.
--
--  /tool is the other half of a tool call. The model writes a call into its
--  reply; whoever is at the terminal runs it -- this program runs nothing --
--  and hands the answer back with /tool, which is a turn of its own and not
--  the person speaking. The calls a reply carries are read out and shown
--  after it, so that what has to be answered is on the screen rather than
--  buried in the reply.
--
--  Input policy. Non-empty lines accumulate; a blank line submits. An empty
--  submission is ignored. At end of file a pending non-empty prompt is
--  submitted and then the session ends.
--
--  Cancellation. A cancelled assistant response is not committed to the
--  structured history. The next turn's prompt is checked token by token
--  against what the cache holds and the cache rewound to where they part,
--  so the prior committed conversation is not read again; the session is
--  reset only where it keeps recurrent state a stopped batch may have
--  moved. Text that was already streamed stays visible.
--
--  Persistence. The conversation is not written to disk on its own; /save
--  writes it to a file the user names and /load replaces it with one. The
--  one other file is the line editor's: inside a project, the lines typed
--  are kept for recall in .model_runner/runtime/prompt-history, the last
--  five hundred; outside one they are kept in memory only.
--
--  Task safety: the loop runs on the calling task.
package Model_Runner.CLI.Interactive is
   --  Interactive conversation.

   --  What a line of input asks for.
   --  @enum Not_A_Command Ordinary user text rather than a slash command.
   --  @enum Leave End the interactive session.
   --  @enum Reset Reset the current conversation.
   --  @enum Help Display interactive command help.
   --  @enum Settings Display effective session settings.
   --  @enum Statistics Display session statistics.
   --  @enum Context Display the current context.
   --  @enum Set_System Set the conversation system text.
   --  @enum Show_Tools Display tools offered to the model.
   --  @enum Tool_Result Supply a tool response to the conversation.
   --  @enum Save_Conversation Save the current conversation.
   --  @enum Load_Conversation Load a saved conversation.
   --  @enum Show_Picture Add a picture to the conversation.
   --  @enum Show_Video Add video input to the conversation.
   --  @enum Switch_Model Request a session on another model while carrying the conversation.
   --  @enum Undo_Changes Request undo of retained project changes.
   --  @enum Compact_Now Compact the current conversation.
   --  @enum Plan_Mode Select the interactive planning mode.
   --  @enum Show_Jobs Display background jobs.
   --  @enum Paste_Picture Add a clipboard picture.
   --  @enum Show_Servers Display or manage configured MCP servers.
   --  @enum Unknown An unrecognized slash command.
   type Command_Kind is
     (Not_A_Command,
      Leave,
      Reset,
      Help,
      Settings,
      Statistics,
      Context,
      Set_System,
      Show_Tools,
      Tool_Result,
      Save_Conversation,
      Load_Conversation,
      Show_Picture,
      Show_Video,
      Switch_Model,
      Undo_Changes,
      Compact_Now,
      Plan_Mode,
      Show_Jobs,
      Paste_Picture,
      Show_Servers,
      Unknown);

   --  The word a caller types for an interactive command.
   --
   --  The words were matched in one chain, listed again in another, and
   --  written a third time inside the help lines of three locales, with
   --  nothing relating the three. Renaming one meant editing all of them
   --  and nothing would have said so: every locale would have gone on
   --  advertising a command the parser refuses.
   --
   --  The help line of a command is "cli.interactive.help." and this word
   --  without its slash, which is why the two cannot drift apart.
   --
   --  @param Kind Command to name.
   --  @return The word including its slash, or an empty string for
   --    Not_A_Command and Unknown, which are not typed.
   function Command_Word (Kind : Command_Kind) return String;

   --  Where the argument of a command sits in the line.
   --  @field Kind Recognized command or text classification.
   --  @field First First argument character within the input line, or zero.
   --  @field Last Last argument character within the input line, or zero.
   type Parsed_Command is record
      Kind  : Command_Kind := Not_A_Command;
      First : Natural := 0;
      Last  : Natural := 0;
   end record;

   --  Read one line of input as a command.
   --
   --  Separated from the loop that acts on it so that it can be tested:
   --  the loop itself needs a terminal at both ends and no test drives it.
   --
   --  @param Line One line of input, already stripped of its terminator.
   --  @return What the line asks for. First and Last bound the argument
   --    within Line, and are zero when there is none. A line that does not
   --    begin with a slash is Not_A_Command, which is ordinary text.
   function Parse (Line : String) return Parsed_Command;

   --  Largest prompt one turn may accumulate before it is submitted: the
   --  prompt's own bound. A turn begins with First_Turn_Bytes of room and
   --  grows; it was sixty-four kilobytes, under a fifth of a long context.
   Max_Turn_Bytes   : constant := 16 * 1024 * 1024;
   --  Initial text capacity allocated for a turn before bounded growth.
   First_Turn_Bytes : constant := 65_536;

   --  What one line of input did to the turn being built.
   --  @enum Command_Mid_Message Run a project command while retaining the partly entered message.
   type Line_Effect is
     (Held,        --  added to the turn, which is not finished
      Submits,     --  a blank line: the turn, if any, is complete
      Is_Command,  --  a slash command, to be read with Parse
      Command_Mid_Message,
                   --  a project command, typed while a turn is:
                   --  run, and the turn kept to go on with
      Too_Long);   --  the line would push the turn past Max_Turn_Bytes

   --  A turn being typed. Release with Close, which is idempotent.
   type Turn is tagged limited private;

   --  Begin an empty turn.
   --
   --  @param Item Turn to open; released first.
   --  @param Ok False when the buffer could not be allocated.
   procedure Open (Item : in out Turn; Ok : out Boolean);

   --  Release a turn.
   --
   --  @param Item Turn to release.
   procedure Close (Item : in out Turn);

   --  Offer one line of input to the turn.
   --
   --  This is the whole input policy: non-empty lines accumulate, separated
   --  by line feeds; a blank line submits; a line is read as a command when
   --  nothing is pending; and while something is, a line is a command only
   --  where it is a project command the command table lets run mid-message
   --  (Project_Commands.Runs_Mid_Message) -- run, and the pending message
   --  kept to go on with. Anything else with a slash on a later line of a
   --  prompt is the text it looks like, not a command interrupting a
   --  half-typed thought.
   --
   --  A line that would push the turn past Max_Turn_Bytes is refused and the
   --  turn is emptied, because a turn that kept the part that fit would send
   --  the model half a sentence.
   --
   --  @param Item Turn to add to.
   --  @param Line One line of input, already stripped of its terminator.
   --  @param Effect What the line did.
   procedure Offer
     (Item   : in out Turn;
      Line   : String;
      Effect : out Line_Effect);

   --  The prompt accumulated so far, empty when there is none.
   --
   --  @param Item Turn to read.
   --  @return The accumulated text.
   function Pending (Item : Turn) return String;

   --  Put a message back whole, as it was pending: a turn refused before
   --  the model read it, kept to add to or send again. Its lines are not
   --  read again, so a line that looks like a command stays text.
   --
   --  @param Item Turn to put it in, emptied first.
   --  @param Text The message, at most Max_Turn_Bytes.
   procedure Restore (Item : in out Turn; Text : String);

   --  Empty the turn, after its prompt has been taken.
   --
   --  @param Item Turn to empty.
   procedure Taken (Item : in out Turn);

   --  What /model offers where no model is named: the models on hand to
   --  choose from, Picked false where none was chosen. Set by whoever runs
   --  the session -- the command line's run -- and null where none is.
   --  @param Screen Console used to offer the available models.
   --  @param Path Chosen model path when Picked is true.
   --  @param Picked Whether the user selected an available model.
   type Model_Picker is access procedure
     (Screen : in out Model_Runner.Presentation.Console;
      Path   : out Model_Runner.Text.Bounded;
      Picked : out Boolean);

   --  Give /model its picker.
   --
   --  @param Picker The picker, or null.
   procedure Set_Model_Picker (Picker : Model_Picker);

   --  The model a /model asked for as the session ended: the session is to
   --  start again on it, its conversation carried. Empty where none was.
   --
   --  @return The model, as named or chosen.
   function Switch_Requested return String;

   --  The switch taken up: Switch_Requested is empty again. The carried
   --  conversation stays until a session takes it in.
   procedure Clear_Switch;

   --  Whether a conversation waits to be carried into the next session,
   --  which takes it in at its start in place of the banner.
   --
   --  @return True while one waits.
   function Carrying return Boolean;

   --  The carried conversation given up, its file removed.
   procedure Drop_Carried;

   --  Take up a kept conversation in the next session: read in at its start
   --  in place of the banner, and written on to as it goes.
   --
   --  @param Path The conversation's file.
   procedure Resume_From (Path : String);

   --  The smallest context a conversation is offered the built-in tools in:
   --  their definitions and the turns of a call and its answer need room,
   --  and in less they crowd the conversation out.
   Tools_Least_Context : constant := 4096;

   --  Hold a conversation until the user leaves or input ends.
   --
   --  @param Item Typed command supplying sampling and stop settings.
   --  @param Screen Console for prompts, diagnostics and statistics.
   --  @param Prepared Prepared model.
   --  @param Session Open session on that model.
   --  @param Rules Grammar each reply must obey, or null.
   --  @param Tools Tool definitions offered to the model, or null.
   --  @param Status Process exit status.
   --  @param Cancel Cancellation token for the reply or work, or null.
   --  @param Agent_Turn Tool-capable turn procedure, or null.
   --  @param Messages Conversation passed to Agent_Turn.
   --  @param Request Generation request passed to Agent_Turn.
   --  @param Stop_Set Stop sequences passed to Agent_Turn.
   --  @param Reason Agent_Turn's resulting stop reason.
   --  @param Draft Existing loaded drafter, or null; weights are not loaded here.
   --  @param Draft_Session Partner of the conversation session, or null.
   --  @param Auto_Drafted Whether the drafter was discovered by the loader.
   procedure Run
     (Item     : Model_Runner.CLI.Options.Command;
      Screen   : in out Model_Runner.Presentation.Console;
      Prepared : in out Model_Runner.Llama.Model;
      Session  : in out Model_Runner.Llama.Session;
      Rules    : Model_Runner.Generation.Grammar_Reference := null;
      Tools    : access constant Model_Runner.Tools.Definitions := null;
      Status   : out Natural;
      Cancel   : Model_Runner.Cancellation.Token_Reference := null;
      Agent_Turn : access procedure
        (Messages : in out Model_Runner.Conversation.History;
         Request  : Model_Runner.Generation.Request;
         Stop_Set : Model_Runner.Stops.Set;
         Reason   : out Model_Runner.Agent.Stop_Reason) := null;
      Draft : access Model_Runner.Llama.Model'Class := null;
      Draft_Session : access Model_Runner.Llama.Session := null;
      Auto_Drafted : Boolean := False);

private

   type Text_Access is access String;

   --  Held on the heap rather than inline: a turn is sixty-four kilobytes
   --  and more, and the loop that owns one runs on the calling task.
   type Turn is tagged limited record
      Room : Text_Access := null;
      Used : Natural := 0;

      --  Whether what is pending was put back by Restore: a message kept
      --  back, which the session's remedies -- /reset, /save, /load,
      --  /context -- run beside rather than join.
      Kept : Boolean := False;
   end record;

end Model_Runner.CLI.Interactive;
