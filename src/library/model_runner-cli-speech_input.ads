with Ada.Finalization;
with Ada.Strings.Unbounded;

with Model_Runner.CLI.Choosers;
with Model_Runner.CLI.Options;
with Model_Runner.Errors;
with Model_Runner.Speech;

--  Speech input in an interactive session: the line editor's dictation,
--  answered by a Model_Runner.Speech recognizer made from the run's
--  options (--speech-model and the rest, or the settings file's).
--
--  Only the harness reaches this. The recognizer it holds owns the speech
--  model and nothing of the conversation's; the editor puts what was heard
--  into the line it is editing, and only the person's Enter sends it.
--
--  The recognizer's tasks are stopped when an Input is closed or goes out
--  of scope, so a session that ends by any road -- /exit, end of input, an
--  exception -- leaves none running.
--
--  Task safety: one task, the terminal's.
package Model_Runner.CLI.Speech_Input is
   --  Speech input in an interactive session: the line editor's dictation,
   --  answered by a Model_Runner.Speech recognizer made from the run's
   --  options (--speech-model and the rest, or the settings file's).

   --  Terminal-owned dictation adapter owning a speech recognizer independently of the conversation model.
   type Input is new Ada.Finalization.Limited_Controlled and Model_Runner.CLI.Choosers.Dictation with private;

   --  Make the recognizer where the options name a speech model and do not
   --  turn speech off. Nothing is read or recorded yet.
   --
   --  @param Item The input; closed first.
   --  @param From The run's options.
   procedure Open (Item : in out Input; From : Model_Runner.CLI.Options.Command);

   --  Stop the recognizer and give it back. Idempotent.
   --
   --  @param Item The input.
   procedure Close (Item : in out Input);

   --  Return whether speech is on: a model named and not turned off.
   --  @param Item An input.
   --  @return Whether speech is on: a model named and not turned off.
   function Is_Enabled (Item : Input) return Boolean;

   --  Start a new recording through the configured speech recognizer.
   --  @param Item Enabled dictation input.
   --  @param Status Success or the recognizer admission or recording failure.
   overriding procedure Begin_Dictation (Item : in out Input; Status : out Model_Runner.Errors.Error_Info);
   --  Return elapsed recording seconds.
   --  @param Item Dictation input to inspect.
   --  @return  Whole recording seconds reported by the recognizer.
   overriding function Seconds (Item : Input) return Natural;
   --  Report whether recording ended without an explicit editor stop.
   --  @param Item Dictation input to inspect.
   --  @return  Whether the recognizer stopped the recording itself.
   overriding function Ended_Itself (Item : Input) return Boolean;
   --  Stop recording and let the recognizer finish its result.
   --  @param Item Dictation input whose recording should stop.
   overriding procedure End_Dictation (Item : in out Input);
   --  Cancel the active dictation and discard its pending result.
   --  @param Item Dictation input whose current operation is abandoned.
   overriding procedure Abandon (Item : in out Input);
   --  Report whether the current dictation result is ready to take.
   --  @param Item Dictation input to inspect.
   --  @return  True when recognition has a result, or no recognizer is owned.
   overriding function Is_Done (Item : Input) return Boolean;
   --  Take the completed transcript and its independent recognition status.
   --  @param Item Dictation input with a completed result.
   --  @param Text Recognized transcript, or empty when no text was heard or recognition failed.
   --  @param Status Recognition result, including cancellation or a structured failure.
   --  @param Limit_Reached Whether recording ended at its configured duration limit.
   overriding procedure Take
     (Item          : in out Input;
      Text          : out Ada.Strings.Unbounded.Unbounded_String;
      Status        : out Model_Runner.Errors.Error_Info;
      Limit_Reached : out Boolean);

private

   type Input is new Ada.Finalization.Limited_Controlled and Model_Runner.CLI.Choosers.Dictation with record
      Owner : Model_Runner.Speech.Recognizer_Access := null;
   end record;

   --  Close the input and release its recognizer and background tasks.
   --  @param Item Dictation input being finalized.
   overriding procedure Finalize (Item : in out Input);

end Model_Runner.CLI.Speech_Input;
