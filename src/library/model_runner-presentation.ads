with Model_Runner.Clocks;
with Model_Runner.Backend;
with Ada.Text_IO;

with Model_Runner.CLI.Options;
with Model_Runner.Errors;
with Interfaces;

with Model_Runner.Generation;
with Model_Runner.Sampling;
with Model_Runner.Localization;
with Model_Runner.Output;
with Model_Runner.Progress;
with Model_Runner.Text;

--  Terminal presentation.
--
--  This is the only package that writes to standard output or standard error,
--  and the only one that uses terminal styling. Everything below it reports
--  structured values.
--
--  Stream discipline
--
--    generated model text   standard output, unchanged
--    help and version       standard output
--    diagnostics, warnings  standard error
--    progress, statistics   standard error
--    interactive prompts    standard error, so a redirected standard output
--                           receives only generated text
--
--  So `model_runner run m.gguf --prompt-file p.txt > answer.txt` puts only
--  generated text in answer.txt.
--
--  Styling. Roles, headings and diagnostic prefixes may be styled; generated
--  model text never is. Severity is always carried by a word as well as a
--  colour, so output stays meaningful when styling is off. Automatic mode is
--  decided per destination, so a piped standard output and a terminal standard
--  error behave correctly at the same time.
--
--  Task safety: a Console is used by one task. Open also writes the
--  colour policy of `terminal_styles`, which is global to the process; it
--  writes the same value every time, so consoles do not contend, but a
--  caller with a policy of its own does lose it.
package Model_Runner.Presentation is
   --  Terminal presentation.

   --  Capabilities of the destinations, so tests can substitute a terminal
   --  that is not there.
   --  @field Output_Is_Terminal Whether standard output is a terminal.
   --  @field Error_Is_Terminal Whether standard error is a terminal.
   --  @field Input_Is_Terminal Whether standard input is a terminal.
   --  @field Colour_Suppressed Whether color output is explicitly suppressed.
   type Terminal_Capabilities is record
      Output_Is_Terminal : Boolean := False;
      Error_Is_Terminal  : Boolean := False;
      Input_Is_Terminal  : Boolean := False;
      Colour_Suppressed  : Boolean := False;
   end record;

   --  Report whether an interactive session is possible on these
   --  destinations.
   --
   --  Both standard input and standard output must be terminals. Without the
   --  first there is nothing to read from and the session consumes a file as
   --  though someone were typing it; without the second it draws prompts into
   --  whatever the output was redirected to.
   --
   --  @param Item Capabilities of the destinations.
   --  @return True when an interactive session can be held.
   function Supports_Interaction (Item : Terminal_Capabilities) return Boolean
   is (Item.Input_Is_Terminal and then Item.Output_Is_Terminal);

   --  Presentation state: the catalog, the styling policy and the destination
   --  capabilities.
   type Console is tagged limited private;

   --  Prepare a console.
   --
   --  Sets the colour policy of `terminal_styles` to always, which is
   --  process-global state and not this console's. It is deliberate: that
   --  library gates styling on a policy of its own, judged by whether
   --  standard output is a terminal, and a global judged by one stream
   --  cannot answer a question asked per stream. This console has the mode,
   --  the destination and NO_COLOR in hand and decides for itself, so the
   --  library is told to emit what it is asked for.
   --
   --  What that costs a caller: a program embedding this engine and also
   --  using `terminal_styles` directly will find its own colour policy
   --  replaced. Set it again after opening a console if you rely on it.
   --
   --  @param Item Console to prepare.
   --  @param Catalog Resolved message catalog.
   --  @param Mode Requested styling policy.
   --  @param Capabilities Destination capabilities.
   --  @param Level Diagnostic verbosity.
   procedure Open
     (Item         : in out Console;
      Catalog      : access constant Model_Runner.Localization.Catalog;
      Mode         : Model_Runner.CLI.Options.Color_Mode;
      Capabilities : Terminal_Capabilities;
      Level        : Model_Runner.CLI.Options.Verbosity);

   --  Have the console write for a program: each message, note and error
   --  as one JSON object on standard output -- {"kind": ..., "key": ...,
   --  and each of its named values, with the text as it would read} -- so
   --  that what a command did can be read without reading its prose.
   --
   --  @param Item Console to change.
   --  @param On Whether to.
   procedure Use_Structured (Item : in out Console; On : Boolean);

   --  Whether the console writes for a program, as Use_Structured set it.
   --
   --  @param Item Console to inspect.
   --  @return True when it does.
   function Is_Structured (Item : Console) return Boolean;

   --  Report whether styling applies to standard error.
   --
   --  @param Item Console to inspect.
   --  @return True when diagnostics may carry escape sequences.
   function Styles_Diagnostics (Item : Console) return Boolean;

   --  Report whether styling applies to standard output, where answers go.
   --
   --  @param Item Console to inspect.
   --  @return True when answers may carry escape sequences.
   function Styles_Answers (Item : Console) return Boolean;

   --  Write a line of application text to standard output.
   --
   --  Used for help and version output, never for generated model text.
   --
   --  @param Item Console to write through.
   --  @param Text Line to write.
   procedure Put_Line (Item : in out Console; Text : String);

   --  How a value stands, for its colour at a terminal: done, waiting on
   --  something, gone wrong, or none of these.
   --  @enum Plain Ordinary unaccented value.
   --  @enum Good Successful or completed state.
   --  @enum Pending State waiting for work or a decision.
   --  @enum Bad Failed or blocked state.
   --  @enum Muted Secondary or intentionally subdued information.
   type Tone is (Plain, Good, Pending, Bad, Muted);

   --  How a state of the project's records stands, for its colour: done
   --  (complete, verified, passed), waiting on something (candidate,
   --  accepted, running), gone wrong (failed, blocked), ended by choice
   --  (cancelled, rejected, superseded), or none of these.
   --
   --  @param State The state, as its word.
   --  @return Its tone.
   function Tone_Of (State : String) return Tone;

   --  Write a localized line to standard output as a heading: set apart
   --  at a terminal that shows colour, plain anywhere else.
   --
   --  @param Item Console to write through.
   --  @param Key Stable message identifier.
   --  @param Arguments Message arguments.
   procedure Put_Header
     (Item      : in out Console;
      Key       : String;
      Arguments : Model_Runner.Localization.Argument_List :=
        Model_Runner.Localization.Empty_Arguments);

   --  Begin a group of a record's fields: a blank line and its title set
   --  apart as a heading; in structured output, the title alone.
   --
   --  @param Item Console to write through.
   --  @param Key Stable message identifier of the title.
   procedure Put_Section (Item : in out Console; Key : String);

   --  Write a localized NAME and VALUE line to standard output: at a
   --  terminal that shows colour, the name muted and the value in its
   --  tone; anywhere else, and in structured output, as Put_Message.
   --
   --  @param Item Console to write through.
   --  @param Key Stable message identifier, with {name} and {value}.
   --  @param Name The name.
   --  @param Value The value.
   --  @param Value_Tone How the value stands.
   --  @param Indent How many spaces the line is set in by, as a field of a
   --    group; none in structured output.
   procedure Put_Pair
     (Item       : in out Console;
      Key        : String;
      Name       : String;
      Value      : String;
      Value_Tone : Tone := Plain;
      Indent     : Natural := 0);

   --  Write a localized line to standard output set in by some spaces, as
   --  a field of a group is under its title; in structured output, as
   --  Put_Message.
   --
   --  @param Item Console to write through.
   --  @param Key Stable message identifier.
   --  @param Arguments Message arguments.
   --  @param Indent How many spaces it is set in by.
   procedure Put_Indented
     (Item      : in out Console;
      Key       : String;
      Arguments : Model_Runner.Localization.Argument_List;
      Indent    : Positive := 2);

   --  Write a localized line to standard output with one word of it in
   --  its tone at a terminal that shows colour: a list's state, a check's
   --  outcome. Anywhere else, and in structured output, as Put_Message.
   --
   --  @param Item Console to write through.
   --  @param Key Stable message identifier.
   --  @param Arguments Message arguments.
   --  @param Mark The word to colour, found whole in the rendered line.
   --  @param Mark_Tone Its tone.
   procedure Put_Marked
     (Item      : in out Console;
      Key       : String;
      Arguments : Model_Runner.Localization.Argument_List;
      Mark      : String;
      Mark_Tone : Tone);

   --  Write a localized line to standard error, with no program name before
   --  it, one word of it in its tone at a terminal that shows colour: a
   --  choice's warning in a list a person picks from.
   --
   --  @param Item Console to write through.
   --  @param Key Stable message identifier.
   --  @param Arguments Message arguments.
   --  @param Mark The words to colour, found in the rendered line.
   --  @param Mark_Tone Their tone.
   procedure Put_Aside_Marked
     (Item      : in out Console;
      Key       : String;
      Arguments : Model_Runner.Localization.Argument_List;
      Mark      : String;
      Mark_Tone : Tone);

   --  Write a row of data to standard output: what it is about, then what
   --  is said of it muted at a terminal that shows colour -- a file and its
   --  language, a symbol and where it is declared.
   --
   --  @param Item Console to write through.
   --  @param Main What the row is about; its controls are shown escaped.
   --  @param Aside What is said of it; its controls are shown escaped.
   --  @param Indent How many spaces it is set in by.
   --  @param Main_Tone How what it is about stands, for its colour.
   --  @param Mute_Aside Whether what is said of it is muted.
   procedure Put_Row
     (Item       : in out Console;
      Main       : String;
      Aside      : String;
      Indent     : Natural := 0;
      Main_Tone  : Tone := Plain;
      Mute_Aside : Boolean := True);

   --  JSON as a reader takes it in at a terminal that shows colour: its keys,
   --  its strings, its numbers and literals each in a colour of their own,
   --  and the brackets, commas and colons that hold them muted. Text that
   --  is not JSON -- around it, or in place of it -- is left as it is.
   --
   --  @param Text The text, already escaped.
   --  @return It coloured.
   function JSON_Coloured (Text : String) return String;

   --  Whether a text is JSON, by its first and last characters: an object
   --  or a list.
   --
   --  @param Text The text.
   --  @return True for one that reads as JSON.
   function Looks_Like_JSON (Text : String) return Boolean;

   --  Write a line of help on standard error: the command it is for --
   --  its first word -- in bold at a terminal that shows colour.
   --
   --  @param Item Console to write through.
   --  @param Key Stable message identifier of the line.
   procedure Put_Help_Line (Item : in out Console; Key : String);

   --  A help line given as its text rather than its key: a command of the
   --  user's own, which no catalog holds.
   --
   --  @param Item Console to write to.
   --  @param Text The command, two spaces, and what it does.
   procedure Put_Help_Line_Text (Item : in out Console; Text : String);

   --  Write how a command is used on standard error, a form a line: the
   --  text's parts, which " -- " parts, each set in on a line of its own
   --  with its command in bold at a terminal that shows colour.
   --
   --  @param Item Console to write through.
   --  @param Key Stable message identifier of the usage text.
   procedure Put_Usage (Item : in out Console; Key : String);

   --  Write a line of a unified diff to standard output: at a terminal
   --  that shows colour, an added line green, a removed one red, and a
   --  file or hunk header muted. Control characters in the line are
   --  shown escaped, tabs kept.
   --
   --  @param Item Console to write through.
   --  @param Line The line.
   procedure Put_Diff_Line (Item : in out Console; Line : String);

   --  Write a localized line to standard output.
   --
   --  @param Item Console to write through.
   --  @param Key Stable message identifier.
   --  @param Arguments Message arguments.
   procedure Put_Message
     (Item      : in out Console;
      Key       : String;
      Arguments : Model_Runner.Localization.Argument_List :=
        Model_Runner.Localization.Empty_Arguments);

   --  Look up a localized value for embedding in a field.
   --
   --  @param Item Console to read through.
   --  @param Key Stable message identifier.
   --  @return Rendered text.
   function Message_Value (Item : Console; Key : String) return String;

   --  A note as Put_Note draws it, for a caller that writes it itself --
   --  the line editor, above the line it is editing.
   --
   --  @param Item Console to read through.
   --  @param Key Stable message identifier.
   --  @param Arguments Values to substitute.
   --  @return The note's line, styled where the console styles notes.
   function Note_Line
     (Item      : Console;
      Key       : String;
      Arguments : Model_Runner.Localization.Argument_List) return String;

   --  Look up a next step for embedding in other text, with its values.
   --
   --  @param Item Console to read through.
   --  @param Key Stable message identifier.
   --  @param Arguments Values to substitute.
   --  @return Rendered text.
   function Next_Step_Value
     (Item      : Console;
      Key       : String;
      Arguments : Model_Runner.Localization.Argument_List) return String;

   --  A condition's message, as a report would say it, for a line of
   --  status rather than a report of its own.
   --
   --  @param Item Console to read through.
   --  @param Condition The condition.
   --  @return Its rendered text; its message key where no catalog is open.
   function Described (Item : Console; Condition : Model_Runner.Errors.Error_Info) return String;

   --  Which stream a line belongs on.
   --
   --  An answer is what the command was asked for, and belongs on standard
   --  output where a caller can redirect it. Everything else -- diagnostics,
   --  warnings, progress, statistics, and the responses interactive mode
   --  gives its own commands -- belongs on standard error, so that
   --  redirecting the answer does not collect them.
   --
   --  Headings and fields carry both kinds: an inspection report is an
   --  answer, the statistics after a run are not, and they are written by
   --  the same two operations. There is no default, because the whole of the
   --  inspection report went to standard error for as long as there was one
   --  -- `inspect MODEL > report.txt` wrote an empty file -- and it did that
   --  by inheriting a destination nobody at the call site had to think about.
   --  @enum Answer Requested answer written to standard output.
   --  @enum Diagnostic Operational commentary written to standard error.
   type Destination is (Answer, Diagnostic);

   --  Write a heading.
   --
   --  @param Item Console to write through.
   --  @param Key Stable message identifier of the heading.
   --  @param Where Which stream the heading belongs on.
   --  @param Gap Whether a blank line sets it apart from what came
   --    before, as the second and later groups of a record are.
   procedure Put_Heading
     (Item  : in out Console;
      Key   : String;
      Where : Destination;
      Gap   : Boolean := False);

   --  Write a labelled value.
   --
   --  The label is localized; the value is not, because it is data.
   --
   --  @param Item Console to write through.
   --  @param Key Stable message identifier of the label.
   --  @param Value Value text, already escaped when it came from a model file.
   --  @param Where Which stream the line belongs on.
   --  @param Value_Tone How the value stands, for its colour at a terminal.
   procedure Put_Field
     (Item       : in out Console;
      Key        : String;
      Value      : String;
      Where      : Destination;
      Value_Tone : Tone := Plain);

   --  A count of bytes as a reader takes it in: 644.4 MiB, the exact
   --  count beside it in brackets.
   --
   --  @param Bytes The count.
   --  @return The words.
   function Size_Image (Bytes : Interfaces.Unsigned_64) return String;

   --  Write a labelled value whose label is data rather than a message.
   --
   --  A metadata key comes from the model file, so unlike Put_Field's label it
   --  is not localized and is untrusted: escape it as you would any other
   --  text a file supplied.
   --
   --  @param Item Console to write through.
   --  @param Label Label text, already escaped.
   --  @param Value Value text, already escaped.
   --  @param Where Which stream the line belongs on.
   procedure Put_Data_Field
     (Item  : in out Console;
      Label : String;
      Value : String;
      Where : Destination);

   --  Write a message on standard error as a line of its own, with no
   --  program name before it: what a session says about itself -- its help
   --  -- where standard output is the model's alone.
   --
   --  @param Item Console to write through.
   --  @param Key Catalog key.
   --  @param Arguments Named arguments.
   --  @param Indent How many spaces the line is set in by, as a field
   --    under a name is.
   procedure Put_Aside
     (Item      : in out Console;
      Key       : String;
      Arguments : Model_Runner.Localization.Argument_List :=
        Model_Runner.Localization.Empty_Arguments;
      Indent    : Natural := 0);

   --  Have the console speak for a session: its usage errors point to the
   --  session's help.
   --
   --  @param Item Console to change.
   --  @param On Whether it is a session's.
   procedure Use_Session (Item : in out Console; On : Boolean);

   --  The session's command now running, as /help knows it: a usage error
   --  it reports points to that command's help. Empty for none.
   --
   --  @param Item Console to change.
   --  @param Word The command, without its slash.
   procedure Use_Command (Item : in out Console; Word : String);

   --  Hold next steps back, or let them through again: a command done for
   --  several things at once says its next step once, at its end, not one
   --  for each.
   --
   --  @param Item Console to change.
   --  @param Held Whether notes that name a next step are left unsaid.
   procedure Hold_Next_Steps (Item : in out Console; Held : Boolean);

   --  Whether next steps are said as a session types them.
   --
   --  @param Item Console to ask.
   --  @return True in a session.
   function In_Session (Item : Console) return Boolean;

   --  The exit status of the first error reported since the console was
   --  opened or this was last asked with Reset: what a command that reports
   --  its own failures ended with.
   --
   --  @param Item Console to ask.
   --  @param Reset Forget it once asked.
   --  @return The status, zero when no error was reported.
   function First_Failure (Item : in out Console; Reset : Boolean := True) return Natural;

   --  How many errors the console has reported since it was opened: a
   --  caller that reports its own failures and might report one twice
   --  compares it before and after.
   --
   --  @param Item Console to ask.
   --  @return The count.
   function Errors_Reported (Item : Console) return Natural;

   --  Report a structured condition on standard error.
   --
   --  Emits the severity word, the public diagnostic code and the localized
   --  description. Context frames and the file offset are added only in
   --  verbose mode. Prompt text, system messages and generated output are
   --  never included.
   --
   --  @param Item Console to write through.
   --  @param Condition Condition to report.
   procedure Report
     (Item      : in out Console;
      Condition : Model_Runner.Errors.Error_Info);

   --  Report a localized warning on standard error.
   --
   --  @param Item Console to write through.
   --  @param Key Stable message identifier.
   --  @param Arguments Message arguments.
   procedure Warn
     (Item      : in out Console;
      Key       : String;
      Arguments : Model_Runner.Localization.Argument_List :=
        Model_Runner.Localization.Empty_Arguments);

   --  Write a localized note to standard error, with no severity prefix.
   --
   --  Used for usage hints and interactive responses, which are neither
   --  diagnostics nor generated text.
   --
   --  @param Item Console to write through.
   --  @param Key Stable message identifier.
   --  @param Arguments Message arguments.
   procedure Put_Note
     (Item      : in out Console;
      Key       : String;
      Arguments : Model_Runner.Localization.Argument_List :=
        Model_Runner.Localization.Empty_Arguments);

   --  Write an interactive prompt marker to standard error without a line
   --  break, so that the user types on the same line.
   --
   --  @param Item Console to write through.
   --  @param Key Stable message identifier of the marker.
   procedure Put_Prompt (Item : in out Console; Key : String);

   --  A command line with its commands coloured, where colour shows on the
   --  diagnostic stream; as it is otherwise.
   --
   --  @param Item The console.
   --  @param Text The line.
   --  @return It, coloured or not.
   function Coloured_Commands (Item : Console; Text : String) return String;

   --  Say that something other than progress was written to the terminal:
   --  the next progress line goes below it rather than over the last
   --  progress line. Every writer here says so itself; one elsewhere
   --  that writes to the terminal while a model loads -- the line editor,
   --  a download's meter -- calls this first.
   procedure End_Progress_Line;

   --  A blank line on a terminal, for distance: between the command line
   --  that started the program and what it says, after the conversation's
   --  banner, between a message typed and the reply, and after the
   --  reply. Nothing where standard error is no terminal or
   --  the console is quiet.
   --
   --  @param Item Console to write to.
   procedure Put_Blank_Line (Item : in out Console);

   --  Whether standard error is a terminal: where what is said is for a
   --  person watching, not a log.
   --
   --  @param Item Console.
   --  @return True at a terminal.
   function Error_Is_Terminal (Item : Console) return Boolean;

   --  The columns a reply's row has taken after a piece of it, counted as
   --  the terminal wraps them: from the last line end in the piece where it
   --  has one, else on from Before; a style's sequence takes none.
   --
   --  @param Before Columns taken before the piece.
   --  @param Item The piece, as written.
   --  @param Width The window's width; 0 where it is not known.
   --  @return Columns taken after it.
   function Reply_Columns (Before : Natural; Item : String; Width : Natural) return Natural;

   --  Whether a row is full to its edge, the terminal not yet wrapped:
   --  where the reply's spinner is not drawn, as drawing it would wrap the
   --  row and a line end after it would leave a blank one.
   --
   --  @param Columns Columns the reply's row has taken.
   --  @param Width The window's width; 0 where it is not known.
   --  @return Whether the last row is exactly full.
   function Row_Full (Columns, Width : Natural) return Boolean;

   --  Clear a terminal's screen, its cursor at the top: nothing where
   --  standard error is no terminal.
   --
   --  @param Item Console to clear.
   procedure Clear_Screen (Item : in out Console);

   --  Finish the prompt's line with what is shown as typed there: a line
   --  read without its echo, shown as if it had been typed after it.
   --
   --  @param Item Console to write to.
   --  @param Key The message.
   --  @param Arguments Its values.
   procedure Put_After_Prompt
     (Item      : in out Console;
      Key       : String;
      Arguments : Model_Runner.Localization.Argument_List);

   --  The agent trace: the calls a run makes, their results, and how it ended,
   --  written to standard error as the loop unfolds. These read as a flow --
   --  a call, its result, the outcome -- rather than a column of identical
   --  diagnostic lines, so a glyph leads each (an arrow in, an arrow out, a
   --  mark for the end) and colour carries the tool name and the outcome's
   --  kind. When the stream is not styled the glyph is plain ASCII and there
   --  is no colour, so a redirected trace stays readable. The name and the
   --  arguments are data, already escaped by the caller; nothing here is
   --  localized but the leading glyph and the words are the same everywhere.

   --  A call the model made, about to run.
   --
   --  @param Item Console to write through.
   --  @param Named The tool called.
   --  @param Arguments Its arguments, as one line of JSON.
   procedure Put_Tool_Call
     (Item : in out Console; Named : String; Arguments : String);

   --  What running a call returned.
   --
   --  @param Item Console to write through.
   --  @param Result The tool's answer, as text.
   procedure Put_Tool_Result (Item : in out Console; Result : String);

   --  How the agent loop ended, for the outcome line's glyph and colour: a
   --  clean answer, a stop short of one (a budget, a repeat, a decline), or a
   --  failure.
   --  @enum Answered_Well Agent loop returned a clean answer.
   --  @enum Stopped_Short Agent loop stopped before a clean answer.
   --  @enum Failed Agent loop failed.
   type Agent_Result is (Answered_Well, Stopped_Short, Failed);

   --  The agent loop's final tally.
   --
   --  @param Item Console to write through.
   --  @param State The stop reason, as its name.
   --  @param Steps Model turns taken.
   --  @param Calls Tool calls run.
   --  @param Result Which kind of ending it was.
   procedure Put_Agent_Outcome
     (Item   : in out Console;
      State  : String;
      Steps  : Natural;
      Calls  : Natural;
      Result : Agent_Result);

   --  Write an indented help line to standard output.
   --
   --  Indentation is layout, so it lives here rather than inside a translated
   --  string where it could be lost or reflowed.
   --
   --  A help line that carries a value -- the backends this build has, the
   --  chat formats it knows, the colour modes it takes -- goes through here
   --  too. It did not, once: three such lines were printed with Put_Message
   --  instead, one at a time, and each lost its indentation and its place in
   --  the list because that is what the two calls differ in.
   --
   --  @param Item Console to write through.
   --  @param Key Stable message identifier.
   --  @param Arguments Named arguments the line may reference.
   procedure Put_Option
     (Item      : in out Console;
      Key       : String;
      Arguments : Model_Runner.Localization.Argument_List :=
        Model_Runner.Localization.Empty_Arguments);

   --  Report generation statistics on standard error.
   --
   --  @param Item Console to write through.
   --  @param Outcome Generation result to summarize.
   --  @param Device Name of the device the run used, or empty for a run that
   --    used none. The three fields after it are reported only when it is
   --    given, because they are answers to a question a run on the processor
   --    is not asked.
   --  @param Resident How many of the model's matrices the device holds.
   --  @param Resident_Limit The most it will hold, as a count. Printed
   --    beside the count because a count printed alone sat at exactly its
   --    bound on a mixture of experts, with half the byte budget unspent,
   --    and nothing said that was what it was.
   --  @param Imported How many of those it is reading where they already
   --    are, rather than from a copy. On a device that shares the host's
   --    memory this is the difference between holding the model once and
   --    holding it twice.
   --  @param Resident_Bytes How many bytes those take.
   --  @param Given_Back How many matrices were released to make room for
   --    others. Anything above zero says the model does not fit and is being
   --    uploaded again as it is wanted, which is the difference between a
   --    device that is computing and one that is being fed.
   --  @param Moved_Over How many matrices the device held until the cache
   --    wanted their room, and gave back as their layers moved to the
   --    processor. Said only where there were any.
   --  @param Cached_Bytes How many bytes of context the device is holding.
   --    Zero says it holds none, which is a different thing from holding no
   --    weights: a device with the model and not the context computes the
   --    products there and hands attention back, and processor time a run
   --    should not have needed was the only sign of it.
   --  @param State_Bytes How many bytes the room a hybrid's rings of
   --    states are seated in takes there, or zero where the model has no
   --    linear layers or none went over: the other thing a session holds
   --    on the device, and one a run said nothing about.
   --  @param Layers_Whole How many layers went over whole.
   --  @param Layers_Handed How many the processor took instead. A layer
   --    handed back runs with the device idle and a fetch a token, and
   --    the run reported the same device and the same context whether
   --    every layer went over or none did.
   --  @param Layers_Split How many ran their front half on the device and
   --    their feed-forward -- a mixture's experts, or a dense layer's gate,
   --    up and down -- on the processor.
   --  @param Handed_Why The message key naming why the first of those was
   --    handed back, or the empty string where none were.
   --  @param Blocks_Moved How often a block was moved to close a gap
   --    below it, and
   --  @param Rings_Moved the same for a seat. Blocks and seats are placed
   --    at the first gap that holds them and given back in whatever order
   --    the sessions close, so the places are packed forward rather than
   --    the buffer growing past a gap too small to use -- which costs
   --    what a turnover costs, the cache or the ring written where it now
   --    is. Said only where it happened.
   procedure Put_Statistics
     (Item           : in out Console;
      Outcome        : Model_Runner.Generation.Result;
      Device         : String := "";
      Resident       : Natural := 0;
      Resident_Limit : Natural := 0;
      Imported       : Natural := 0;
      Resident_Bytes : Interfaces.Unsigned_64 := 0;
      Given_Back     : Natural := 0;
      Moved_Over     : Natural := 0;
      Cached_Bytes   : Interfaces.Unsigned_64 := 0;
      State_Bytes    : Interfaces.Unsigned_64 := 0;
      Layers_Whole   : Natural := 0;
      Layers_Handed  : Natural := 0;
      Layers_Split   : Natural := 0;
      Handed_Why     : String := "";
      Blocks_Moved   : Natural := 0;
      Rings_Moved    : Natural := 0);

   --  What an embedding cost, to standard error as a run's statistics go:
   --  the tokens read, how long and how fast, and where. Only the fields
   --  that mean something for a text reduced to a vector -- nothing was
   --  generated -- under the same headings and words a run's take.
   --
   --  @param Item Console to write to.
   --  @param Tokens How many tokens were read.
   --  @param Elapsed How long reading them took.
   --  @param Backend Where they were read.
   --  @param Workers How many workers the processor gave, one on the device.
   procedure Put_Embedding_Statistics
     (Item    : in out Console;
      Tokens  : Natural;
      Elapsed : Model_Runner.Clocks.Nanoseconds;
      Backend : Model_Runner.Backend.Backend_Kind;
      Workers : Positive);

   --  Somewhere for per-token explanations to go: standard error, one line
   --  a token, in a shape a program can read.
   --
   --  Standard error rather than standard output, because standard output
   --  is the generated text and a caller redirecting it is asking for the
   --  text and not for a commentary on it.
   --  @field Screen Console receiving per-token probability explanations.
   type Logprob_Reporter
     (Screen : access Console) is limited new Model_Runner.Generation.Explainer
   with null record;

   --  Write one position's probabilities.
   --
   --  @param Item Reporter to write through.
   --  @param Report What the model made of the position.
   overriding procedure Explain
     (Item   : in out Logprob_Reporter;
      Report : Model_Runner.Sampling.Explanation);

   --  The same report a position at a time, as a line of JSON in a file,
   --  for a program to read rather than a person: the token chosen, its
   --  log-probability, and the likeliest tokens with theirs --
   --  {"token":T,"logprob":L,"top":[[ID,L],...]}. What a draft model is
   --  taught from: the model's own distribution at each token it wrote.
   --  @field File Open destination for one JSON probability report per position.
   type Logprob_File_Reporter is
     limited new Model_Runner.Generation.Explainer with record
      File : Ada.Text_IO.File_Type;
   end record;

   --  Write one position's probabilities as a line.
   --
   --  @param Item Reporter to write through.
   --  @param Report What the model made of the position.
   overriding procedure Explain
     (Item   : in out Logprob_File_Reporter;
      Report : Model_Runner.Sampling.Explanation);

   --  Create the file, replacing one that is there.
   --
   --  @param Item Reporter to open.
   --  @param Path Where the lines go.
   --  @param Ok False where the file could not be made.
   procedure Open
     (Item : in out Logprob_File_Reporter;
      Path : String;
      Ok   : out Boolean);

   --  Close the file, where it is open.
   --
   --  @param Item Reporter to close.
   procedure Close (Item : in out Logprob_File_Reporter);

   --  A sink that writes generated text to standard output.
   --
   --  Text is written exactly as received, but where standard output is a
   --  terminal: there its control characters are shown, not obeyed (see
   --  Model_Runner.Text.Show_Controls). Closure of the destination -- a
   --  broken pipe -- is reported through the Closed flag rather than raised,
   --  so it becomes the completion reason Output_Closed.
   type Standard_Output_Sink is limited new Model_Runner.Output.Sink
   with private;

   --  Write generated text.
   --
   --  @param Self Sink instance.
   --  @param Item Text to write, unchanged.
   --  @param Closed True once the destination has gone away.
   overriding procedure Write
     (Self   : in out Standard_Output_Sink;
      Item   : String;
      Closed : out Boolean);

   --  Text as the screen is to show it: on a terminal its controls written
   --  out (Model_Runner.Text.Show_Controls), elsewhere as it is. For a
   --  caller that decorates the model's words before writing them -- the
   --  decoration's own sequences are not the model's, and are not shown.
   --
   --  @param Self Sink instance.
   --  @param Item The model's text.
   --  @return The text to decorate and write with Write_Shown.
   function Shown (Self : in out Standard_Output_Sink; Item : String) return String;

   --  Write text already as the screen is to show it, unchanged.
   --
   --  @param Self Sink instance.
   --  @param Item Text Shown made, decorated or not.
   --  @param Closed True once the destination has gone away.
   procedure Write_Shown
     (Self   : in out Standard_Output_Sink;
      Item   : String;
      Closed : out Boolean);

   --  Flush buffered output.
   --
   --  @param Self Sink instance.
   --  @param Closed True once the destination has gone away.
   overriding procedure Flush
     (Self : in out Standard_Output_Sink; Closed : out Boolean);

   --  Report whether the destination has closed.
   --
   --  @param Self Sink instance.
   --  @return True once closure was observed.
   overriding function Is_Closed (Self : Standard_Output_Sink) return Boolean;

   --  Whether reasoning is set apart -- in italics -- where standard output
   --  is a terminal. Off unless asked: a console told to style nothing
   --  leaves it as it is.
   --
   --  @param Self Sink instance.
   --  @param On Whether to set reasoning apart.
   procedure Use_Styles (Self : in out Standard_Output_Sink; On : Boolean);

   --  Reasoning in italics, the rest plain, where styles are used and
   --  standard output is a terminal.
   --
   --  @param Self Sink instance.
   --  @param Style How what follows is to look.
   overriding procedure Set_Style
     (Self : in out Standard_Output_Sink; Style : Model_Runner.Output.Text_Style);

   --  End the line the model's text left open, where it left one and
   --  standard output is a terminal: what is said beside the text -- a
   --  call it made, what the call answered -- starts a line of its own on
   --  a terminal that shows both, not the end of the model's last one.
   --  Written to a file or a pipe, the text is left as the model wrote it.
   --
   --  @param Self Sink instance.
   procedure End_Line (Self : in out Standard_Output_Sink);

   --  A progress observer that writes to standard error.
   --
   --  Progress is suppressed on a non-terminal destination unless verbose mode
   --  asks for it, and every progress line is finished before a diagnostic is
   --  written, so the two never interleave.
   type Progress_Reporter (Owner : access Console)
   is limited new Model_Runner.Progress.Observer with private;

   --  Handle a progress event.
   --
   --  @param Self Observer instance.
   --  @param Item Event to display or discard.
   overriding procedure Notify
     (Self : in out Progress_Reporter;
      Item : Model_Runner.Progress.Event);

private

   type Console is tagged limited record
      Catalog       : access constant Model_Runner.Localization.Catalog := null;
      Mode          : Model_Runner.CLI.Options.Color_Mode :=
        Model_Runner.CLI.Options.Color_Auto;
      Capabilities  : Terminal_Capabilities;
      Level         : Model_Runner.CLI.Options.Verbosity :=
        Model_Runner.CLI.Options.Normal;
      Structured    : Boolean := False;
      Failure       : Natural := 0;
      Error_Count   : Natural := 0;
      Session       : Boolean := False;
      Next_Held     : Boolean := False;
      Command       : Model_Runner.Text.Bounded;
   end record;

   type Standard_Output_Sink is limited new Model_Runner.Output.Sink with record
      Closed   : Boolean := False;
      --  Whether standard output was asked about yet, and is a terminal:
      --  there what the model writes is shown through Show_Controls.
      Asked    : Boolean := False;
      Terminal : Boolean := False;
      --  A C2 held back from the last piece, a C1 control perhaps cut.
      Lead     : Boolean := False;
      --  Whether the last text written left its line open.
      Open     : Boolean := False;
      --  A carriage return that ended the last piece, held for the next.
      Held_CR  : Boolean := False;
      --  Whether reasoning is set apart, and whether it is now.
      Styled   : Boolean := False;
      Italic   : Boolean := False;
   end record;

   type Progress_Reporter (Owner : access Console)
   is limited new Model_Runner.Progress.Observer with null record;

end Model_Runner.Presentation;
