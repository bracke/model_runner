with Model_Runner.Tools.Runner;
with Model_Runner.Tools.Builtin;
with Model_Runner.Errors;
with Ada.Strings.Unbounded;
with Model_Runner.Agent;
with Model_Runner.Presentation;
with Model_Runner.Code_Health.Hooks;

--  A conversation's turns with the tools: what is asked before a call runs,
--  and what /undo puts back.
--
--  A call that only reads -- the files, the clock, a sum, the project's
--  graph -- runs unasked; one that changes something, starts a program or
--  reaches the network is asked in the selector first: this once, the tool
--  for the rest of the session, not this one (the model is told and may try
--  another way), or stop the turn. Esc is no; with no terminal to ask at,
--  it is not run.
--
--  Before a call that writes or edits a file runs, the file as it was is
--  kept -- its bytes, or that it was not there -- with the turn it was
--  changed in; /undo puts back the files the last turn changed, and again
--  the turn's before it. What a program a shell ran changed is not kept.
package Model_Runner.CLI.Tool_Turns is
   --  A conversation's turns with the tools: what is asked before a call runs,
   --  and what /undo puts back.

   --  Session approver combining explicit tool rules, plan mode and console confirmation.
   --  @field Screen Console used to explain and request approval for a tool call.
   type Conversation_Approver (Screen : access Model_Runner.Presentation.Console) is
     limited new Model_Runner.Agent.Approver with private;

   --  Apply session rules and explicit approval to the proposed tool call.
   --  @param Self Conversation approver and retained session permissions.
   --  @param Named Tool being requested.
   --  @param Arguments Proposed JSON arguments.
   --  @return  Approval verdict; plan mode and deny rules remain effective.
   overriding function Consider
     (Self : in out Conversation_Approver; Named : String; Arguments : String)
      return Model_Runner.Agent.Verdict;

   --  In plan mode, a refusal that says so: the change described, not made.
   --  @param Self Approver retaining the last refusal reason.
   --  @param Reason Explanation of the last refusal, including plan-mode refusal.
   overriding procedure Explain
     (Self   : in out Conversation_Approver;
      Reason : out Ada.Strings.Unbounded.Unbounded_String);

   --  Whether a built-in tool is left out of a conversation's: the
   --  demonstrations -- a calculator, a fact table, text turned round or
   --  into base64 -- and the scratchpad memory, which the conversation is.
   --
   --  @param Named The tool's name.
   --  @return True when it is not offered.
   function Left_Out_Of_Talk (Named : String) return Boolean
   is (Named in "calculator" | "string_length" | "reverse_text" | "lookup"
              | "base64_encode" | "base64_decode" | "memory_put" | "memory_get");

   --  What the settings file's rules say of a call. tools.deny refuses a
   --  call unasked -- any tool's, one that only reads too -- and
   --  tools.allow runs one unasked; a call neither names is asked about as
   --  before, and deny goes before allow. A rule is a tool's name, or its
   --  name and a pattern in parentheses, matched to what the call is on:
   --  its command, else its path, else its address, else its arguments as
   --  they were written; * in a pattern stands for any run of characters.
   --  Rules have a space between them; a pattern may hold spaces.
   --
   --    tools.allow = shell(alr build*) shell(git status) write_file(src/*)
   --    tools.deny  = shell(git push*) fetch_url
   --
   --  Plan mode refuses a change that tools.allow names, as it refuses any.
   --  @enum No_Rule No explicit allow or deny rule matches.
   --  @enum Rule_Allows An explicit allow rule matches, subject to plan mode.
   --  @enum Rule_Denies An explicit deny rule matches and takes precedence over allow rules.
   type Rule_Answer is (No_Rule, Rule_Allows, Rule_Denies);

   --  Return the effective rule for the supplied tool name.
   --  @param Named The tool's name.
   --  @param Arguments The call's arguments, as JSON.
   --  @return What the rules say of it.
   function Rule_For (Named, Arguments : String) return Rule_Answer;

   --  Whether Text is Pattern, * in it standing for any run of characters.
   --
   --  @param Pattern The pattern.
   --  @param Text The text.
   --  @return Whether it matches, the whole of it.
   function Matches (Pattern, Text : String) return Boolean;

   --  Plan mode: while it is on, a call that would change something is not
   --  run and nobody is asked -- the model reads, and proposes.
   --
   --  @param On Whether plan mode is on.
   procedure Set_Planning (On : Boolean);

   --  Whether plan mode is on.
   --  @return Whether calls that change state are refused as plans.
   function Planning return Boolean;

   --  Let a tool run unasked for the rest of the session, as "yes, and
   --  this tool" does.
   --
   --  @param Self The approver.
   --  @param Named The tool's name.
   procedure Allow_Always (Self : in out Conversation_Approver; Named : String);

   --  The folder a call's relative path is in, as the tools' own base is:
   --  where the session is, unless set.
   --
   --  @param Directory The folder.
   procedure Set_Base (Directory : String);

   --  A turn with the tools begins: what it changes is kept apart from the
   --  turn's before it.
   procedure Begin_Turn;

   --  The file a call names, as its "path" argument says it; "" where it
   --  names none.
   --
   --  @param Arguments The call's arguments, as JSON.
   --  @return The path.
   function Path_Of (Arguments : String) return String;

   --  Keep a file as it is, before a call changes it -- once a turn.
   --
   --  @param Path The file.
   procedure Before_Change (Path : String);

   --  Put back the files the latest turn that changed any changed: each as
   --  it was, or gone where it was not there.
   --
   --  @param Restored The files put back, a line each; "" where no turn
   --    changed any.
   procedure Undo (Restored : out Ada.Strings.Unbounded.Unbounded_String);

   --  The built-in tools with the user's hooks: after a write or an edit
   --  that ran, the settings file's hook.after-edit runs -- $FILE in it
   --  the file's quoted path -- and what it said, with how it ended, is
   --  put after the tool's answer, so the model reads it too.
   type Hooked_Instance is new Model_Runner.Tools.Builtin.Instance with private;

   --  Enable native Code Health for this runner.  Handler is invoked
   --  synchronously after actual successful filesystem changes.
   --  @param Self Tool runner to configure.
   --  @param Handler Synchronous assessment dispatcher.
   --  @param Project Project or workspace root.
   --  @param Status Success or initial snapshot failure.
   --  @param Workspace Workspace provenance.
   --  @param Task_Id Task provenance.
   --  @param Generation Execution generation.
   procedure Enable_Code_Health
     (Self       : in out Hooked_Instance;
      Handler    : not null Model_Runner.Code_Health.Hooks.Dispatcher_Reference;
      Project    : String;
      Status     : out Model_Runner.Errors.Error_Info;
      Workspace  : String := "";
      Task_Id    : String := "";
      Generation : Natural := 0);

   --  Detach this runner from its native Code Health assessment context.
   --  @param Self Tool runner whose Code Health context is disabled.
   procedure Disable_Code_Health (Self : in out Hooked_Instance);

   --  Run the built-in call and append configured hooks and native assessment feedback.
   --  @param Self Hooked tool runner.
   --  @param Named Built-in tool name.
   --  @param Arguments Tool arguments encoded as JSON.
   --  @param Result Caller-owned buffer receiving the reply.
   --  @param Last Last written Result index, or Result first index minus one for empty output.
   --  @param Outcome Normalized outcome of the call.
   --  @param Status Execution or dispatch failure, otherwise Success.
   overriding procedure Run
     (Self      : in out Hooked_Instance;
      Named     : String;
      Arguments : String;
      Result    : out String;
      Last      : out Natural;
      Outcome   : out Model_Runner.Tools.Runner.Call_Outcome;
      Status    : out Model_Runner.Errors.Error_Info);

   --  A hook the settings file names, run by the host's shell in the
   --  session's folder: "" where none is set, else what it said and how it
   --  ended.
   --
   --  @param Key The setting: hook.after-edit, hook.after-turn.
   --  @param File The file to put for $FILE, or "".
   --  @param Failed Whether it ended other than with status 0.
   --  @return What it said, its status after.
   function Run_Hook (Key, File : String; Failed : out Boolean) return String;

private

   type Hooked_Instance is new Model_Runner.Tools.Builtin.Instance with record
      Health : Model_Runner.Code_Health.Hooks.Context;
   end record;

   type Conversation_Approver (Screen : access Model_Runner.Presentation.Console) is
     limited new Model_Runner.Agent.Approver with record
        --  The tools allowed for the session, a space either side of each.
        Always : Ada.Strings.Unbounded.Unbounded_String :=
          Ada.Strings.Unbounded.To_Unbounded_String (" ");
        --  Whether the last refusal was plan mode's, or the rules'.
        Planned : Boolean := False;
        Ruled   : Boolean := False;
     end record;

end Model_Runner.CLI.Tool_Turns;
