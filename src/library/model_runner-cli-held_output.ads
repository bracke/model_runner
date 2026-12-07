with Ada.Strings.Unbounded;
with Model_Runner.Cancellation;
with Model_Runner.Presentation;

--  A model's text written as it comes, with what may be a call held back:
--  a line that opens with {, ``` or < is kept from where it starts, dropped
--  when the call it was is made -- the call is shown in its own line -- and
--  written out when it was only text. Shared by /work and run --agent.
package Model_Runner.CLI.Held_Output is
   --  A model's text written as it comes, with what may be a call held back:
   --  a line that opens with {, ``` or < is kept from where it starts, dropped
   --  when the call it was is made -- the call is shown in its own line -- and
   --  written out when it was only text. Shared by /work and run --agent.

   use Ada.Strings.Unbounded;
   package Pres renames Model_Runner.Presentation;

   --  Generated text written as it comes, and between its pieces the work
   --  asked after: ended elsewhere -- cancelled from another terminal --
   --  the turn stops there, not at its next call.
   --  @field Stop Cancellation token checked while generated output arrives.
   --  @field Holding Whether a possible tool-call prefix is being retained.
   --  @field At_Line_Start Whether the next output byte starts a new line.
   type Watching_Sink is limited new Pres.Standard_Output_Sink with record
      Stop : Model_Runner.Cancellation.Token_Reference := null;

      --  A line that may open a call -- {, ``` or <tool_call> -- held back
      --  from where it starts: dropped when the call is made, as the call
      --  is shown in its own line; written out when it was only text.
      Held          : Unbounded_String;
      Holding       : Boolean := False;
      At_Line_Start : Boolean := True;

      --  A < inside a line, held while it may still be </think> or
      --  <tool_call>: a reply that closes its thought and calls on the same
      --  line (Qwen's <think>...</think><tool_call>) showed the call's
      --  markup. Written as soon as it can be neither.
      Maybe         : Unbounded_String;
      --  Whether the line a dropped call began in is left open -- a call
      --  opened after </think> on its line -- so the run's own line for the
      --  call starts a line of its own.
      Line_Open     : Boolean := False;

      --  A helper's run: what it writes is its report, which the agent
      --  that asked reads and the screen shows as that call's answer.
      Quiet         : Boolean := False;

      --  Whether standard output shows colour: an answer's JSON coloured.
      Styled        : Boolean := False;

      --  The console whose language says a repeated line's count; null
      --  for English.
      Screen        : access constant Pres.Console := null;
   end record;

   --  What was held back was a call: not written.
   --
   --  @param Self The sink.
   procedure Drop_Held (Self : in out Watching_Sink'Class);

   --  What was held back was text: written now.
   --
   --  @param Self The sink.
   procedure Release_Held (Self : in out Watching_Sink'Class);

   --  Write a piece of generated text, holding back what may be a call.
   --
   --  @param Self The sink.
   --  @param Item The text.
   --  @param Closed Whether standard output has closed.
   overriding procedure Write
     (Self   : in out Watching_Sink;
      Item   : String;
      Closed : out Boolean);

end Model_Runner.CLI.Held_Output;
