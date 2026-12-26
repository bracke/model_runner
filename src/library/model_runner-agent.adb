with Model_Runner.Numerics;
with Ada.Exceptions;
with Ada.Strings.Fixed;
with Ada.Real_Time;
with Ada.Characters.Handling;
with Ada.Unchecked_Deallocation;
with Interfaces;

with Model_Runner.Agent.Recall;
with Model_Runner.Bytes;
with Model_Runner.UTF8;
with Model_Runner.Grammar;
with Model_Runner.Tokenizer;
with Model_Runner.Tools.Builtin;
with Model_Runner.Output.Harmony;
with Model_Runner.Output.Reasoning;
with Model_Runner.Tools.Constraint;
with Model_Runner.Grammar.Rooms;
with Model_Runner.Platform;
with Model_Runner.Sampling;

package body Model_Runner.Agent is

   use type Model_Runner.Tools.Runner.Call_Kind;
   use type Model_Runner.Tools.Runner.Answer_Kind;

   package Conv renames Model_Runner.Conversation;
   package U renames Ada.Strings.Unbounded;
   package E renames Model_Runner.Errors;
   package Gen renames Model_Runner.Generation;
   package L renames Model_Runner.Llama;
   package Vocab renames Model_Runner.Tokenizer;
   package Trace renames Model_Runner.Trajectories;

   use type Gen.Completion_Reason;
   use type Interfaces.Unsigned_64;
   use type E.Error_Code;
   use type Model_Runner.Clocks.Clock_Reference;

   --  How many distinct calls one loop remembers, to notice a repeat. A
   --  model asks for a handful of tools; a table this size costs a couple
   --  of kilobytes and holds far more calls than a well-behaved loop makes.

   type Text_Access is access String;
   procedure Free is new Ada.Unchecked_Deallocation (String, Text_Access);

   ---------------
   -- Answer_Of --
   ---------------

   function Answer_Of (Reply : String) return String is
      --  The first close, as llama.cpp takes it: a reply whose answer
      --  quotes "</think>" keeps what follows the quote.
      Close : constant Natural := Ada.Strings.Fixed.Index (Reply, "</think>");
      First : Positive := (if Close = 0 then Reply'First else Close + 8);
   begin
      --  A harmony reply's answer is its final channel's message, and a
      --  reply that wrote on none answered nothing.
      if Ada.Strings.Fixed.Index (Reply, Model_Runner.Tools.Inkling_Model) > 0 then
         return Model_Runner.Tools.Inkling_Answer (Reply);
      end if;
      if Close = 0
        and then Ada.Strings.Fixed.Index
                   (Reply, Model_Runner.Tools.Harmony_Channel) > 0
      then
         return Model_Runner.Tools.Harmony_Answer (Reply);
      end if;

      if Close = 0 then
         --  Reasoning that never closed is no answer: a delegated task
         --  that stopped mid-thought handed its thinking back as one.
         --  Reasoning is what opens the reply, as llama.cpp reads it: an
         --  answer that mentions <think> further on is still an answer.
         declare
            Lead : Positive := Reply'First;
         begin
            while Lead <= Reply'Last
              and then Reply (Lead) in ' ' | ASCII.HT | ASCII.LF | ASCII.CR
            loop
               Lead := Lead + 1;
            end loop;
            return (if Reply'Last - Lead + 1 >= 7
                      and then Reply (Lead .. Lead + 6) = "<think>"
                    then "" else Reply);
         end;
      end if;
      while First <= Reply'Last and then Reply (First) in ' ' | ASCII.HT | ASCII.LF | ASCII.CR loop
         First := First + 1;
      end loop;
      return Reply (First .. Reply'Last);
   end Answer_Of;

   ------------------
   -- Reason_Words --
   ------------------

   function Reason_Words (Reason : Stop_Reason) return String is
      Said : String := Ada.Characters.Handling.To_Lower (Stop_Reason'Image (Reason));
   begin
      for C of Said loop
         if C = '_' then
            C := ' ';
         end if;
      end loop;
      return Said;
   end Reason_Words;

   ---------
   -- Run --
   ---------

   --------------
   -- Class_Of --
   --------------

   function Class_Of (Status : Model_Runner.Errors.Error_Info) return Failure_Class
   is (case Status.Code is
         when E.Template_Output_Too_Large => Too_Large_To_Render,
         when E.Generation_Context_Exhausted | E.Generation_Prompt_Too_Long => Context_Exhausted,
         when E.Generation_Cancelled => Interrupted,
         when E.Tools_Call_Malformed => Unreadable_Call,
         when others =>
           (if E.Is_Error (Status) then Backend_Error else Other_Failure));

   procedure Run
     (Source     : Model_Runner.Llama.Model'Class;
      Session    : in out Model_Runner.Llama.Session;
      Messages   : in out Model_Runner.Conversation.History;
      Offered    : Model_Runner.Tools.Definitions;
      Executor   : in out Model_Runner.Tools.Runner.Instance'Class;
      Generation : Model_Runner.Generation.Request;
      Stop_Set   : Model_Runner.Stops.Set;
      Sink       : Model_Runner.Output.Sink_Reference;
      Time       : Model_Runner.Clocks.Clock_Reference;
      Seeds      : Model_Runner.Entropy.Source_Reference;
      Cancel     : Model_Runner.Cancellation.Token_Reference := null;
      Max_Steps  : Positive := 8;
      Max_Seconds : Duration := 0.0;
      Max_Total_Tokens : Natural := 0;
      Max_Parallel : Positive := 1;
      Tool_Syntax : Model_Runner.Tools.Call_Syntax :=
        Model_Runner.Tools.Tool_Call_JSON;
      Thinking   : Model_Runner.Templates.Thinking_Choice :=
        Model_Runner.Templates.Thinking_Unstated;
      Effort     : Model_Runner.Templates.Reasoning_Effort :=
        Model_Runner.Templates.Effort_Unstated;
      Hide_Reasoning : Boolean := False;
      Watch      : Observer_Reference := null;
      Approve    : Approver_Reference := null;
      Max_Retries : Natural := 0;
      Compact     : Boolean := False;
      Work_Claim  : Boolean := False;
      Keep_Recent : Positive := 6;
      Answer_Schema : String := "";
      Pictures    : Model_Runner.Generation.Picture_Set :=
        Model_Runner.Generation.No_Pictures;
      Bounds     : Model_Runner.Limits.Session_Limits :=
        Model_Runner.Limits.Default_Session_Limits;
      Think_Budget : Natural := 0;
      Script     : Script_Reference := null;
      Carry      : Memory_Reference := null;
      Pace_Tokens : Natural := 0;
      Pace        : Pace_Reference := null;
      Round_Rule  : access constant Model_Runner.Output.Repetition.Rule := null;
      Call_First  : Boolean := False;
      Gate        : Answer_Gate_Reference := null;
      Capture    : Model_Runner.Trajectories.Options := Model_Runner.Trajectories.Configured;
      Result     : out Outcome;
      Draft      : access Model_Runner.Llama.Model'Class := null;
      Draft_Session : access Model_Runner.Llama.Session := null;
      Store      : Prompt_Store_Reference := null)
   is
      Local_Draft : aliased L.Session;
      Using_Draft : constant access L.Session :=
        (if Draft_Session = null then Local_Draft'Access else Draft_Session);
      Active_Draft : access L.Model'Class := null;

      --  When the existing lifecycle discards the target's tentative state,
      --  its partner must start afresh too. Prefix-only draft fallback in
      --  Generation does not call this: it preserves the validated target.
      procedure Reset_Sessions is
      begin
         L.Reset (Session);
         if Draft /= null then
            L.Reset (Using_Draft.all);
         end if;
      end Reset_Sessions;

      --  The shape the model's calls are read in: the caller's, unless it
      --  left the JSON default and the model's own template writes another
      --  -- a helper run with the default on a gpt-oss, Gemma or
      --  Qwen3-Coder model read none of its calls and ended with no answer.
      Own_Syntax : constant Model_Runner.Tools.Call_Syntax :=
        Model_Runner.Templates.Reading_Syntax
          (Model_Runner.Llama.Template_Format (Source));
      Read_Syntax : constant Model_Runner.Tools.Call_Syntax :=
        (if Tool_Syntax in Model_Runner.Tools.Tool_Call_JSON
                         | Model_Runner.Tools.Open_JSON
           and then Own_Syntax not in Model_Runner.Tools.Tool_Call_JSON
                                    | Model_Runner.Tools.Open_JSON
         then Own_Syntax else Tool_Syntax);

      Words : constant access constant Vocab.Vocabulary :=
        L.Vocabulary (Source);

      --  A message's content as the template is to see it: a control
      --  marker someone wrote in it is text, not a turn.
      function Content_Text (Text : String) return String
      is (Vocab.Defused (Words.all, Text));

      --  The tokens the tool answers given back since the last reply take,
      --  for what the context can still hold of the next one.
      Round_Taken : Natural := 0;

      --  How many tokens a text is, as the model reads it; a third of its
      --  bytes where it will not encode.
      function Token_Count (Text : String) return Natural is
         type Token_Access is access Vocab.Token_Array;
         procedure Free is new Ada.Unchecked_Deallocation (Vocab.Token_Array, Token_Access);
         Room : Token_Access := new Vocab.Token_Array (1 .. Text'Length + 8);
         Last : Natural := 0;
         Read : E.Error_Info;
      begin
         Vocab.Encode (Words.all, Text, False, False, Room.all, Last, Read);
         Free (Room);
         return (if E.Is_Error (Read) then Text'Length / 3 else Last);
      end Token_Count;

      Have_Tools : constant Boolean :=
        Model_Runner.Tools.Count (Offered) > 0;

      --  Whether generation is grammar-constrained at all: whenever there
      --  are tools to call, and also when a final answer must take a shape,
      --  even with no tools.
      use type Model_Runner.Tools.Call_Syntax;

      --  The call grammar shapes the <tool_call> envelope and both tag
      --  forms -- Qwen3-Coder's <function=..> and MiniCPM's <function
      --  name="..">, each with a <think> block admitted ahead of the
      --  reply, since those families reason in one. Left free before,
      --  because that block's '<' was one the grammar's prose refused, a
      --  0.8B wrote <parameter/op> and lost the argument; shaped, it
      --  cannot. Gemma's Python calls are shaped the same way, the block
      --  that opens one the only fence prose may not hold.
      --  Open_JSON still reads bare objects, but marked calls must obey
      --  their schemas too. Its prose admits bare JSON while excluding the
      --  tool opener, so marked calls cannot escape through the prose arm.
      Constrain : constant Boolean := Have_Tools or else Answer_Schema /= "";

      --  The grammar, compiled once: the tools do not change between steps,
      --  so neither does what a call may look like.
      Grammar_Room  : Model_Runner.Grammar.Rooms.Holder;
      Rules_Grammar : Model_Runner.Grammar.Compiled renames Grammar_Room.Data.all;
      Rules         : Gen.Grammar_Reference := null;

      --  The first reply's grammar where it must be calls: compiled apart,
      --  in the envelope the template writes where the rest are read open.
      Required_Room : Model_Runner.Grammar.Rooms.Holder;
      Required      : Model_Runner.Grammar.Compiled renames Required_Room.Data.all;
      First_Rules   : Gen.Grammar_Reference := null;

      --  A generation request the loop owns the discipline of. The caller's
      --  sampling and budget are kept; the three fields the loop must decide
      --  are set here, over whatever the caller left in them.
      Request : Gen.Request := Generation;

      Last_Result : Gen.Result;

      Evidence : aliased Trace.Recorder;
      Capture_Tokens : access Trace.Recorder;
      Prior_Lineage : constant Trace.Lineage := Trace.Current;

      function Q (Text : String) return String renames Trace.Quote;
      function I (Value : Long_Long_Integer) return String renames Trace.Number;

      procedure Keep_Context is
         Text : U.Unbounded_String;
      begin
         if not Trace.Active (Evidence) then
            return;
         end if;
         for Index in 1 .. Conv.Length (Messages) loop
            declare
               Calls : U.Unbounded_String;
            begin
               for Call in 1 .. Conv.Call_Count (Messages, Index) loop
                  U.Append (Calls, (if Call = 1 then "" else ",")
                    & "{""name"":" & Q (Conv.Call_Name (Messages, Index, Call))
                    & ",""arguments"":" & Q (Conv.Call_Arguments (Messages, Index, Call)) & "}");
               end loop;
               U.Append (Text, (if Index = 1 then "" else ",")
                 & "{""role"":" & Q (Conv.Role_Name (Conv.Sender_At (Messages, Index)))
                 & ",""content"":" & Q (Conv.Content_At (Messages, Index))
                 & ",""parts"":" & Q (Conv.Parts_At (Messages, Index))
                 & ",""calls"" :[" & U.To_String (Calls) & "]}");
            end;
         end loop;
         Trace.Append (Evidence, Trace.Context, "{""messages"" :[" & U.To_String (Text) & "]}");
      end Keep_Context;

      procedure End_Capture is
      begin
         Keep_Context;
         Trace.Finish (Evidence,
           "{""complete"":true,""reason"":" & Q (Reason_Words (Result.Reason))
           & ",""error"":" & Q (Result.Error.Code'Image)
           & ",""calls"":" & I (Long_Long_Integer (Result.Calls))
           & ",""steps"":" & I (Long_Long_Integer (Result.Steps)) & "}", Result.Capture_Error);
         if E.Is_Error (Result.Capture_Error) and then Trace.Path (Evidence) /= "" then
            Result.Capture_Path := U.To_Unbounded_String (Trace.Path (Evidence) & ".partial");
         end if;
         Trace.Enter (Prior_Lineage);
      end End_Capture;

      procedure Enter_Call (Call : Positive) is
      begin
         if Capture_Tokens /= null then
            Trace.Enter ((Parent => U.To_Unbounded_String (Trace.Path (Evidence)), Parent_Call => Call,
              Provenance => Capture.Provenance, Directory => Capture.Directory,
              Max_Bytes => Capture.Max_Bytes, Max_Episodes => Capture.Max_Episodes));
         end if;
      end Enter_Call;

      --  A tool's answer held to what the context can still take: the
      --  last prompt and its reply, the answers given back since, and
      --  room for the next reply kept. Past it, cut at a line, and said so
      --  with how to read the rest -- Gemma 4's 12B read a 59 KB body and
      --  then its spec whole into a 32,768-token context, and the task
      --  failed on a prompt it could not hold.
      Fit_Least : constant := 512;

      function Fitted (Text : String) return String is
         Capacity : constant Natural := L.Capacity (Session);
         Count    : constant Natural := Token_Count (Text);
         Used     : constant Natural :=
           Last_Result.Prompt_Tokens + Last_Result.Generated_Tokens + Round_Taken;
         Reserve  : constant Natural := Natural'Min (4_096, Capacity / 8);
         Room     : constant Integer := Capacity - Used - Reserve;
      begin
         --  A short answer is not what fills a context: kept whole.
         if Capacity = 0 or else Count <= Fit_Least or else Count <= Integer'Max (Room, 0) then
            Round_Taken := Round_Taken + Count;
            return Text;
         end if;
         declare
            Keep  : constant Natural :=
              (if Room <= 256 then 0
               else Natural (Long_Long_Integer (Text'Length)
                             * Long_Long_Integer (Room - 200) / Long_Long_Integer (Count)));
            Cut   : Natural := Text'First + Keep - 1;
            Shown, Total : Natural := 0;
         begin
            while Cut >= Text'First and then Text (Cut) /= ASCII.LF loop
               Cut := Cut - 1;
            end loop;
            for C of Text loop
               if C = ASCII.LF then
                  Total := Total + 1;
               end if;
            end loop;
            for C of Text (Text'First .. Cut) loop
               if C = ASCII.LF then
                  Shown := Shown + 1;
               end if;
            end loop;
            declare
               Note : constant String :=
                 (if Cut >= Text'First then "" & ASCII.LF else "")
                 & "(note from the harness: this answer is cut here to fit the room left in the"
                 & " context -- the first" & Natural'Image (Shown) & " of" & Natural'Image (Total)
                 & " lines. Read the rest a part at a time with read_file's lines, or find what"
                 & " you need with find.)";
               Kept : constant String := Text (Text'First .. Cut) & Note;
            begin
               Round_Taken := Round_Taken + Token_Count (Kept);
               return Kept;
            end;
         end;
      end Fitted;

      --  A wall-clock budget for the loop, checked between steps. Read once
      --  at the start; a monotonic clock never goes back, so the elapsed
      --  time below is never negative.
      Timing    : constant Boolean := Time /= null and then Max_Seconds > 0.0;

      --  The tokens decoded so far and the time decoding them took -- the
      --  speed a run held to a pace is measured by -- and when the pace
      --  began: the work's, where the caller keeps it across its runs.
      Own_Pace : aliased Pace_State;
      Kept     : constant Pace_Reference := (if Pace /= null then Pace else Own_Pace'Unchecked_Access);
      Started   : constant Model_Runner.Clocks.Nanoseconds :=
        (if Timing then Model_Runner.Clocks.Read (Time) else 0);
      Budget_Ns : constant Model_Runner.Clocks.Nanoseconds :=
        Model_Runner.Clocks.Nanoseconds (Long_Float (Max_Seconds) * 1.0e9);

      --  The same budget as the deadline the run's calls run within.
      Deadline : constant Ada.Real_Time.Time :=
        (if Timing then Ada.Real_Time."+" (Ada.Real_Time.Clock, Ada.Real_Time.To_Time_Span (Max_Seconds))
         else Ada.Real_Time.Time_Last);

      --  What the replies are streamed to: gpt-oss's through a filter that
      --  shows its reasoning and answer without the harmony markup, and
      --  its calls not at all -- the run says each call itself.
      Tidied : aliased Model_Runner.Output.Harmony.Filter (Sink);
      --  And any other model's, its think block left out, where the
      --  caller asked for the answer alone.
      Unthought : aliased Model_Runner.Output.Reasoning.Filter (Sink);
      Shown  : constant Model_Runner.Output.Sink_Reference :=
        (if Model_Runner.Output."=" (Sink, null) then Sink
         elsif Read_Syntax in Model_Runner.Tools.Harmony_Call | Model_Runner.Tools.Inkling_Call
         then Tidied'Unchecked_Access
         elsif Hide_Reasoning then Unthought'Unchecked_Access
         else Sink);
      --  And watched on the way for a thought that goes round, by the
      --  rule its family keeps to.
      Kept_Rule : constant Model_Runner.Output.Repetition.Rule :=
        (if Round_Rule /= null then Round_Rule.all else Round_Rule_For (Read_Syntax, Effort));
      Rounds  : aliased Model_Runner.Output.Repetition.Watch (Shown);
      Watched : constant Model_Runner.Output.Sink_Reference :=
        (if Kept_Rule.Watching then Rounds'Unchecked_Access else Shown);

      --  Tokens the run has spent, its own and its children's.
      function Spent return Natural is (Result.Generated_Tokens + Result.Delegated_Tokens);

      --  The calls made since the state they read last changed, by their
      --  identity -- name and canonical arguments -- so a call the model has already made is
      --  noticed rather than run again -- a real tool may not be
      --  idempotent, and a model that repeats itself is not making
      --  progress -- with what each answered and how it ended. See Recall.
      --  Held here, or carried from an earlier run of the loop on this
      --  conversation.
      Own   : aliased Model_Runner.Agent.Recall.Carried;
      State : constant access Model_Runner.Agent.Recall.Carried :=
        (if Carry = null then Own'Access
         else Model_Runner.Agent.Recall.Carried (Carry.all)'Unchecked_Access);

      Made : Model_Runner.Agent.Recall.Memory renames State.Made;

      --  And the work as it went, for a compacted conversation to carry.
      Work : Model_Runner.Agent.Recall.Work_Log renames State.Work;

      --  How many answered calls in a row have changed nothing. A run
      --  going nowhere is told so -- the harness says what it sees rather
      --  than waiting for the step budget to run out (Recall.Note_For, over
      --  what State has seen).
      Quiet   : Natural := 0;

      --  Whether any call has changed state yet: before one, an answer
      --  the same as before is no news.
      Made_Change : Boolean renames State.Made_Change;

      --  Calls made in the turns before this one: a call's number in the
      --  run is this and its place in its turn.
      Invocations : Natural := 0;

      --  Turns in a row that only repeated calls: going round is the
      --  second such turn, not the first.
      Stalled : Natural := 0;
      Guided_Step : Natural := 0;

      --  Whether the conversation still holds a call's answer: one a
      --  compaction dropped, made again, is the model seeing it again and
      --  no repeat -- held to be one, a run recovering what it had read
      --  stopped as repeating, told its result was above. Looked for in the
      --  conversation itself, which a compaction keeps the recent turns of
      --  and a later run carries whole: a set of its own, emptied at every
      --  compaction and begun empty each run, called answers in plain view
      --  dropped.
      function In_View (Key : String) return Boolean is
         Answer : constant String := Made.Answer (Key);
      begin
         if Answer = "" then
            return False;
         end if;
         for Index in reverse 1 .. Conv.Length (Messages) loop
            if Conv."=" (Conv.Sender_At (Messages, Index), Conv.Tool_Role) then
               declare
                  Held : constant String := Conv.Content_At (Messages, Index);
               begin
                  if Held'Length >= Answer'Length
                    and then Held (Held'First .. Held'First + Answer'Length - 1) = Answer
                  then
                     return True;
                  end if;
               end;
            end if;
         end loop;
         return False;
      end In_View;

      --  Retries left for a generation that ends in a runtime error. Spent
      --  down as they are used; when none are left, such an error stops the
      --  loop as it always did.
      Retries_Left : Natural := Max_Retries;

      --  Times a reply whose call would not read is given back to the
      --  model, and what the last reply's reading said.
      Chances_Left : Natural := 2;

      --  How often a reply cut off at its length limit, with no call and no
      --  answer in it yet, may be told to go on.
      Cut_Notes_Left : Natural := 2;

      --  The most a reply may be, where the context has less room than the
      --  request asks and nothing old is left to drop: what remains.
      Reply_Cap : Natural := Natural'Last;

      --  A thought closed at its budget: what the reply said before the
      --  closing, and the tokens it took; nothing where none was.
      Thought_Before : U.Unbounded_String;
      Thought_Tokens : Natural := 0;

      --  Whether that thought was still open when its budget came, and so
      --  was closed for it; False where the reply had closed it itself.
      Was_Open : Boolean := False;

      --  The line a thought of the reply went round, where one did: named
      --  in the thought as it is closed, and in the note where the reply
      --  gave nothing after -- told only that it ended in its reasoning,
      --  gpt-oss went round the same line again each time it was asked.
      Went_Round : U.Unbounded_String;

      --  What a reply that ended in its reasoning is told.
      function Reasoning_Ended return String
      is (if U.Length (Went_Round) = 0
          then "Your reply ended after its reasoning, with no tool call and no answer. Go on:"
               & " make your next tool call, or give your answer."
          else "Your reasoning went round """ & U.To_String (Went_Round) & """ and ended with no tool"
               & " call and no answer. Do not go over that again: make your next tool call with what you"
               & " know, or give your answer.");

      --  What a script that keeps to the limit has still to give of its
      --  reply: what a generation it was cut at did not take.
      Script_Rest : U.Unbounded_String;

      --  The whole of the reply the script is giving, and the reply to give
      --  again where a generation of it failed for room.
      Script_Whole : U.Unbounded_String;
      Script_Again : U.Unbounded_String;

      --  The most a thought may take where the step's room is less than
      --  its budget and an answer after it: the budget less the answer's
      --  room, until compaction makes room again.
      Thought_Cap : Natural := Natural'Last;

      --  What a reply needs after its thought to make a call or answer in.
      Answer_Room : constant := 384;

      --  A generation's time, read and written, counted to the loop's.
      procedure Count_Time (Generated : Gen.Result; Prompt : String; Continued : Boolean := False) is
      begin
         Result.Drafted_Tokens := Result.Drafted_Tokens + Generated.Drafted;
         Result.Accepted_Drafts := Result.Accepted_Drafts + Generated.Accepted;
         Result.Prompt_Ns := Result.Prompt_Ns + Generated.Prefill_Ns;
         Result.Reply_Ns := Result.Reply_Ns + Generated.Decode_Ns;
         --  A request refused before reading -- no room for its reply --
         --  read nothing: counted, a step that made its reply fit on the
         --  second asking was said to have read its prompt twice (an
         --  Inkling /work run "read" 61,028 tokens where it read 10,000).
         if not (Generated.Reason = Gen.Runtime_Error and then Generated.Prefill_Ns = 0) then
            Result.Read_Tokens :=
              Result.Read_Tokens
              + (Generated.Prompt_Tokens - Natural'Min (Generated.Prompt_Tokens, Generated.Reused_Tokens));
         end if;
         Result.Reused_Tokens := Result.Reused_Tokens + Generated.Reused_Tokens;
         if Gen."=" (Result.First_Cache_Event, Gen.No_Cache_Event) then
            Result.First_Cache_Event := Generated.Cache_Event;
         end if;
         Result.Last_Cache_Event := Generated.Cache_Event;
         if Watch /= null then
            Watch.On_Generation (Session'Address'Image, Continued, Prompt, Generated);
         end if;
      end Count_Time;

      --  The reply as a whole: what came before a closed thought, and what
      --  the generation after it said.
      function Reply_Text return String
      is (U.To_String (Thought_Before) & Gen.Generated_Text (Last_Result));

      --  A run that ended with no answer, its notes to go on spent: by a
      --  limit where one was reached, else a generation that gave none --
      --  said to be the token limit with no budget set, /work reported a
      --  budget stop for a model that gave no answer.
      procedure No_Answer is
      begin
         if Result.Steps >= Max_Steps then
            Result.Reason := Step_Limit;
         elsif Max_Total_Tokens > 0 and then Spent >= Max_Total_Tokens then
            Result.Reason := Token_Limit;
         else
            Result.Reason := Generation_Failed;
            --  Said as what it is: "a assistant message has no content"
            --  read as a broken conversation, not a model with no answer.
            Result.Error := E.Make (E.Generation_No_Answer);
         end if;
      end No_Answer;

      --  Ask the harness whether a candidate answer may end the run. A
      --  rejected answer either becomes one more trusted user turn, while
      --  the run still has room, or an explicit incomplete outcome.
      procedure Check_Completion
        (Answer   : String;
         Accepted : out Boolean;
         Resume   : out Boolean)
      is
         Decision : Answer_Decision;
         Feedback : U.Unbounded_String;
         Checked  : E.Error_Info;
         Told     : E.Error_Info;
      begin
         Accepted := True;
         Resume := False;
         if Gate = null then
            return;
         end if;

         Gate.Evaluate (Answer, Decision, Feedback, Checked);
         Result.Completion_Feedback := Feedback;
         if E.Is_Error (Checked) then
            Accepted := False;
            Result.Reason := Completion_Blocked;
            Result.Error := Checked;
         elsif Decision = Accept_Answer then
            null;
         elsif Decision = Continue_After_Feedback
           and then Result.Steps < Max_Steps
           and then (Max_Total_Tokens = 0 or else Spent < Max_Total_Tokens)
           and then not Model_Runner.Cancellation.Is_Cancelled (Cancel)
           and then (not Timing
                     or else Model_Runner.Clocks.Read (Time) - Started <= Budget_Ns)
           and then U.Length (Feedback) > 0
         then
            Conv.Append (Messages, Conv.User_Role, U.To_String (Feedback), Told);
            if E.Is_Ok (Told) then
               Accepted := False;
               Resume := True;
            else
               Accepted := False;
               Result.Reason := Completion_Blocked;
               Result.Error := Told;
            end if;
         else
            Accepted := False;
            Result.Reason := Completion_Blocked;
         end if;
      end Check_Completion;

      --  Whether the step's prompt opened a thought for the reply.
      Prompt_Thought : Boolean := False;
      --  Whether the reply being generated began on an empty session, with
      --  the store asked for a prompt read before: its first turn is kept.
      Cold : Boolean := False;

      --  The reply as its turn holds it: where the prompt opened a thought
      --  the reply never closed, all of it is thought, and is kept so --
      --  read as it stands, the calls it drafted ran, and the turn was
      --  kept with no close, every later prompt carrying it whole.
      function Turn_Text return String is
         Text : constant String := Reply_Text;
      begin
         if Prompt_Thought and then Ada.Strings.Fixed.Index (Text, "</think>") = 0
           and then Ada.Strings.Fixed.Index (Ada.Strings.Fixed.Trim (Text, Ada.Strings.Left), "<think>") /= 1
         then
            return "<think>" & Text;
         end if;
         return Text;
      end Turn_Text;
      Reading      : E.Error_Info;

      --  Whether a reply's text closes the call it ends in, in the syntax the
      --  calls are read in: a marked call by its closing tag, an open one by
      --  its object's brace or its fence.
      function Closes_Call (Text : String) return Boolean is
         Last : Natural := Text'Last;
      begin
         while Last >= Text'First and then Text (Last) in ' ' | ASCII.HT | ASCII.LF | ASCII.CR loop
            Last := Last - 1;
         end loop;
         declare
            Trimmed : constant String := Text (Text'First .. Last);
            function Ends (Mark : String) return Boolean is
              (Trimmed'Length >= Mark'Length
               and then Trimmed (Trimmed'Last - Mark'Length + 1 .. Trimmed'Last) = Mark);
         begin
            case Read_Syntax is
               when Model_Runner.Tools.Function_XML => return Ends ("</function>");
               when Model_Runner.Tools.Tool_Call_JSON | Model_Runner.Tools.Qwen_XML =>
                  return Ends ("</tool_call>");
               when Model_Runner.Tools.DeepSeek_Fenced
                  | Model_Runner.Tools.DeepSeek_Plain =>
                  return Ends (Model_Runner.Tools.DeepSeek_Calls_End)
                    or else Ends (Model_Runner.Tools.DeepSeek_Call_End);
               --  A harmony call ends at <|call|>, which ends the generation
               --  and is not in the text: its header says a call was made.
               when Model_Runner.Tools.Inkling_Call =>
                  return Ends (Model_Runner.Tools.Inkling_End_Message)
                    or else Ends (Model_Runner.Tools.Inkling_End_Sampling);
               when Model_Runner.Tools.Harmony_Call =>
                  return Ada.Strings.Fixed.Index (Trimmed, Model_Runner.Tools.Harmony_Recipient) > 0;
               when others => return Ends ("}") or else Ends ("```");
            end case;
         end;
      end Closes_Call;

      --  Whether a reply's text ends inside a call it opened: its last
      --  opening after its last close, in the syntax the calls are read in
      --  -- or, for the open forms, an object or a list of arguments left
      --  open. A whole call with words after it ends in no call: taken by
      --  the text's last characters alone, such a call was said to be cut
      --  short, and not run.
      --  Whether a reply's text ends in a call's header, or right after its
      --  body's opener with nothing yet: a harmony call before or just past
      --  its <|message|>, a recipient block's name and no body. Read as whole,
      --  such a call ran with no arguments at all; it is the call cut.
      function Cut_At_Opener (Text : String) return Boolean is
         function Last_Of (Mark : String) return Natural
         is (Ada.Strings.Fixed.Index (Text, Mark, Ada.Strings.Backward));
         function Blank_After (Mark : String) return Boolean
         is (Last_Of (Mark) > 0
             and then (for all C of Text (Last_Of (Mark) + Mark'Length .. Text'Last) =>
                         C in ' ' | ASCII.HT | ASCII.LF | ASCII.CR));
      begin
         if Read_Syntax = Model_Runner.Tools.Harmony_Call then
            return (Last_Of (Model_Runner.Tools.Harmony_Recipient) > 0
                    and then Last_Of (Model_Runner.Tools.Harmony_Recipient)
                             > Last_Of (Model_Runner.Tools.Harmony_Message))
              or else Blank_After (Model_Runner.Tools.Harmony_Message);
         elsif Read_Syntax = Model_Runner.Tools.Recipient_JSON and then Last_Of (">>>") > 0 then
            declare
               Rest : constant String := Text (Last_Of (">>>") + 3 .. Text'Last);
            begin
               return Rest /= "" and then (for all C of Rest => C /= '{')
                 and then Ada.Strings.Fixed.Index (Rest, "all") /= Rest'First;
            end;
         end if;
         return False;
      end Cut_At_Opener;

      function Ends_Inside_Call (Text : String) return Boolean is
         function Last_Of (Mark : String) return Natural
         is (Ada.Strings.Fixed.Index (Text, Mark, Ada.Strings.Backward));
         function After (Opening, Closing : String) return Boolean
         is (Last_Of (Opening) > 0 and then Last_Of (Opening) > Last_Of (Closing));
      begin
         case Read_Syntax is
            when Model_Runner.Tools.Function_XML =>
               return After ("<function", "</function>");
            when Model_Runner.Tools.Tool_Call_JSON =>
               return After ("<tool_call>", "</tool_call>");
            when Model_Runner.Tools.Qwen_XML =>
               return After ("<tool_call>", "</tool_call>") or else After ("<function=", "</function>");
            when Model_Runner.Tools.DeepSeek_Fenced | Model_Runner.Tools.DeepSeek_Plain =>
               return After (Model_Runner.Tools.DeepSeek_Call_Begin, Model_Runner.Tools.DeepSeek_Call_End);
            when others =>
               --  An object opened after the last call, its thought or its
               --  envelope's close, and never closed: the open forms' calls
               --  are objects -- counted over the whole reply, a bracket or
               --  a quote in its thought or in the prose after a whole call
               --  took that call for cut short.
               if Cut_At_Opener (Text) then
                  return True;
               end if;
               if After ("<tool_call>", "</tool_call>") then
                  return True;
               elsif Read_Syntax = Model_Runner.Tools.Python_Code then
                  --  Inside the last block opened, ```tool_code or
                  --  ```tool_call, where no fence closes it: fences its
                  --  content holds come in pairs.
                  declare
                     Opened : constant Natural := Natural'Max (Last_Of ("```tool_code"), Last_Of ("```tool_call"));
                     Fences : Natural := 0;
                  begin
                     if Opened > 0 then
                        for At_It in Opened + 3 .. Text'Last - 2 loop
                           if Text (At_It .. At_It + 2) = "```" then
                              Fences := Fences + 1;
                           end if;
                        end loop;
                        --  Closed, it is closed: braces in its calls' strings
                        --  -- if (x) { -- are no object left open.
                        return Fences mod 2 = 0;
                     end if;
                  end;
               end if;
               declare
                  function Past (Mark : String) return Natural
                  is (if Last_Of (Mark) = 0 then Text'First else Last_Of (Mark) + Mark'Length);
                  Start : constant Natural :=
                    Natural'Max (Natural'Max (Past ("</think>"), Past ("</tool_call>")),
                                 Natural'Max (Past (Model_Runner.Tools.Harmony_Message),
                                              Natural'Max (Past (">>>"), Past (Model_Runner.Tools.Mistral_Calls))));
                  Depth     : Natural := 0;
                  In_String : Boolean := False;
                  Escaped   : Boolean := False;
               begin
                  for C of Text (Start .. Text'Last) loop
                     if Depth = 0 then
                        if C = '{' then
                           Depth := 1;
                        end if;
                     elsif In_String then
                        if Escaped then
                           Escaped := False;
                        elsif C = '\' then
                           Escaped := True;
                        elsif C = '"' then
                           In_String := False;
                        end if;
                     elsif C = '"' then
                        In_String := True;
                     elsif C = '{' then
                        Depth := Depth + 1;
                     elsif C = '}' then
                        Depth := Depth - 1;
                     end if;
                  end loop;
                  return Depth > 0;
               end;
         end case;
      end Ends_Inside_Call;

      --  A call on the last step cannot run. Keep parsing calls even
      --  when we stop advertising them so markup cannot become a claim.
      function Offer_Tools return Boolean is
        (Have_Tools and then (not Work_Claim or else Result.Steps < Max_Steps - 1));

      --  Render the committed conversation, with the tools in it, ready for
      --  the model to continue.
      procedure Render
        (Rendered : out Text_Access;
         Status   : out E.Error_Info)
      is
         Buffer : Text_Access := new String (1 .. Bounds.Max_Rendered_Bytes);
         Last   : Natural;
      begin
         Rendered := null;
         Model_Runner.Templates.Render
           (L.Template (Source).all, Messages,
            Vocab.Token_Text (Words.all, Vocab.Beginning_Token (Words.all)),
            Vocab.Token_Text (Words.all, Vocab.End_Token (Words.all)),
            True, Buffer.all, Last, Status,
            Thinking => Thinking,
            Tools    => (if Offer_Tools then Offered'Unrestricted_Access
                         else null),
            Literal => Content_Text'Access,
            Effort  => Effort);
         if E.Is_Ok (Status) then
            Rendered := new String'(Buffer.all (1 .. Last));
         end if;
         Free (Buffer);
      end Render;

   begin
      Result := (Reason => Answered, others => <>);
      --  Eligibility follows the resolved turn policy. In particular, never
      --  turn a sampled task greedy merely to make DSpark usable.
      if Script = null and then Draft /= null and then Generation.Draft_Tokens > 0
        and then not Model_Runner.Cancellation.Is_Cancelled (Cancel)
        and then (L."/=" (L.Config (Draft.all).Kind, L.DFlash)
          or else Model_Runner.Sampling.Is_Greedy (Generation.Sampling))
      then
         if L.State (Using_Draft.all) in L.Closed | L.Failed then
            declare
               Opened : E.Error_Info;
            begin
               L.Close (Using_Draft.all);
               L.Open (Using_Draft.all, Draft.all, L.Capacity (Session),
                 Session_Bounds => Bounds, Workers => L.Workers (Session),
                 Cache => (if L."=" (L.Config (Draft.all).Kind, L.DFlash)
                           then L.Exact else L.Precision (Session)), Status => Opened);
               if E.Is_Error (Opened) then
                  Result.Reason := Generation_Failed;
                  Result.Error := Opened;
                  return;
               end if;
            end;
         end if;
         Active_Draft := Draft;
      end if;
      if U.Length (Capture.Directory) > 0 then
         declare
            Offered_JSON : U.Unbounded_String;
         begin
            for Index in 1 .. Model_Runner.Tools.Count (Offered) loop
               U.Append (Offered_JSON, (if Index = 1 then "" else ",")
                 & Model_Runner.Tools.Definition (Offered, Index));
            end loop;
            Trace.Open (Evidence, Capture,
              "{""parent_episode"":" & Q (U.To_String (Prior_Lineage.Parent))
              & ",""parent_call"":" & I (Long_Long_Integer (Prior_Lineage.Parent_Call))
              & ",""model_fingerprint"":" & Q (L.Fingerprint (Source)'Image)
              & ",""harness_sha256"":" & Q (Model_Runner.Platform.Program_Stamp)
              & ",""template_source"":" & Q
                  (if L.Template (Source) = null then ""
                   else Model_Runner.Templates.Source_Of (L.Template (Source).all))
              & ",""thinking"":" & Q (Thinking'Image) & ",""effort"":" & Q (Effort'Image)
              & ",""syntax"":" & Q (Read_Syntax'Image) & ",""answer_schema"":" & Q (Answer_Schema)
              & ",""call_first"":" & (if Call_First then "true" else "false")
              & ",""think_budget"":" & I (Long_Long_Integer (Think_Budget))
              & ",""max_steps"":" & I (Long_Long_Integer (Max_Steps))
              & ",""max_total_tokens"":" & I (Long_Long_Integer (Max_Total_Tokens))
              & ",""max_seconds"":" & Q (Max_Seconds'Image)
              & ",""tools"" :[" & U.To_String (Offered_JSON) & "]}", Result.Capture_Error);
            Result.Capture_Path := U.To_Unbounded_String
              (if Trace.Path (Evidence) = "" then U.To_String (Capture.Directory) else Trace.Path (Evidence));
            if Trace.Active (Evidence) then
               Capture_Tokens := Evidence'Unchecked_Access;
            end if;
            if Script /= null then
               Trace.Append (Evidence, Trace.Ineligible,
                 "{""reason"":""scripted replies do not have sampled model token IDs""}");
            end if;
         end;
      elsif U.Length (Prior_Lineage.Parent) > 0 then
         --  An explicitly disabled child is still a missing stream in its
         --  captured parent's family; never hide the opt-out behind success.
         Trace.Open (Evidence, Capture, "{}", Result.Capture_Error);
      end if;
      Tidied.Inkling_Blocks (Read_Syntax = Model_Runner.Tools.Inkling_Call);
      Tidied.Answer_Only (Hide_Reasoning);
      --  The pace begins with the work's first run.
      if Timing and then Kept.Started = 0 then
         Kept.Started := Started;
      end if;

      Request.Add_Beginning := False;
      Request.Retain_Text := True;
      Request.Deadline := Deadline;
      Request.Reuse_Committed_Prefix := True;
      if not L.Capability (Source).Supports_Batched then
         Request.Batch_Size := 1;
      end if;

      if Constrain then
         Model_Runner.Tools.Constraint.Compile_Call_Grammar
           (Offered, Rules_Grammar, Result.Error,
            Answer_Schema => Answer_Schema,
            Syntax        => Read_Syntax);
         if E.Is_Error (Result.Error) then
            Result.Reason := Grammar_Failed;
            End_Capture;
            return;
         end if;
         Rules := Rules_Grammar'Unchecked_Access;
      end if;
      if Call_First and then Have_Tools
        and then Read_Syntax in Model_Runner.Tools.Open_JSON | Model_Runner.Tools.Tool_Call_JSON
                              | Model_Runner.Tools.Qwen_XML | Model_Runner.Tools.Function_XML
      then
         declare
            Made : E.Error_Info;
         begin
            Model_Runner.Tools.Constraint.Compile_Call_Grammar
              (Offered, Required, Made,
               Syntax        => (if Read_Syntax = Model_Runner.Tools.Open_JSON
                                 then Model_Runner.Tools.Tool_Call_JSON else Read_Syntax),
               Call_Required => True);
            --  One that will not compile leaves the first reply as the rest.
            if E.Is_Ok (Made) then
               First_Rules := Required'Unchecked_Access;
            end if;
         end;
      end if;

      Step_Loop :
      loop
         --  The wall-clock budget, between steps. A generation in flight is
         --  bounded by its token budget, so this is checked here rather than
         --  inside one.
         if Timing
           and then Model_Runner.Clocks.Read (Time) - Started > Budget_Ns
         then
            Result.Reason := Timed_Out;
            exit Step_Loop;
         end if;
         --  And the pace: what Pace_Tokens take at the speed it decodes at.
         if Timing
           and then Past_Pace (Model_Runner.Clocks.Read (Time) - Kept.Started, Kept.Spent_Ns, Kept.Tokens,
                               Pace_Tokens)
         then
            Result.Reason := Timed_Out;
            exit Step_Loop;
         end if;

         declare
            Rendered : Text_Access := null;
            Status   : E.Error_Info;
         begin
            Keep_Context;
            Render (Rendered, Status);

            --  A conversation too large to render is made to fit by dropping
            --  its oldest turns, rather than ending the loop -- when the
            --  caller asked for that. Each compaction that drops something
            --  invalidates the committed positions, so the session is reset
            --  before rendering again.
            while E.Is_Error (Status)
              and then Recovery_For (Class_Of (Status), Compact, Retries_Left, 0)
                       = Compact_And_Retry
            loop
               declare
                  Gone : Natural;
               begin
                  Conv.Compact (Messages, Keep_Recent, Gone, Work.Record_Text);
                  exit when Gone = 0;
                  Reset_Sessions;
                  Result.Compactions := Result.Compactions + 1;
                  Trace.Append
                    (Evidence, Trace.Compaction, "{""removed_messages"":" & I (Long_Long_Integer (Gone)) & "}");
                  Keep_Context;
                  --  Room made: the reply may be as long as asked again, as
                  --  after a compaction for a full context.
                  Reply_Cap := Natural'Last;
                  Thought_Cap := Natural'Last;
                  Free (Rendered);
                  Render (Rendered, Status);
               end;
            end loop;

            if E.Is_Error (Status) then
               Result.Reason := Render_Failed;
               Result.Error := Status;
               exit Step_Loop;
            end if;

            Request.Hold_Back :=
              Model_Runner.Templates.Opening
                (L.Template (Source).all, Messages,
                 Vocab.Token_Text
                   (Words.all, Vocab.Beginning_Token (Words.all)),
                 Vocab.Token_Text (Words.all, Vocab.End_Token (Words.all)),
                 Rendered.all,
                 Thinking => Thinking,
                 Tools    => (if Offer_Tools then Offered'Unrestricted_Access
                              else null),
                 Literal => Content_Text'Access,
                 Effort  => Effort);

            --  The front other sessions of the kind share: everything before
            --  the first user message's text (tools, effort, the template's
            --  opening of the message). A /work session's own task comes
            --  later in that message.
            Request.Hold_Front := 0;
            for Index in 1 .. Conv.Length (Messages) loop
               if Conv."=" (Conv.Sender_At (Messages, Index), Conv.User_Role) then
                  declare
                     Text : constant String := Conv.Content_At (Messages, Index);
                     Head : constant String :=
                       Text (Text'First .. Natural'Min (Text'Last, Text'First + 63));
                     Found : constant Natural :=
                       (if Head'Length = 0 then 0
                        else Ada.Strings.Fixed.Index (Rendered.all, Head));
                  begin
                     if Found > Rendered.all'First then
                        Request.Hold_Front := Found - Rendered.all'First;
                     end if;
                  end;
                  exit;
               end if;
            end loop;

            --  Where the tools this session's helpers are offered too end:
            --  a helper is offered the same tools but delegate, the last,
            --  so its prompt parts from this one there, before the front,
            --  and a helper adopting this session's kept prompt read its
            --  own from the start (about 40 s an Inkling /work helper).
            --  Found as where this prompt and the same one rendered
            --  without delegate first differ.
            Request.Hold_Tools := 0;
            if Have_Tools and then Model_Runner.Tools.Offers (Offered, "delegate")
              and then Model_Runner.Tools.Count (Offered) > 1
            then
               declare
                  Shared_Tools : aliased Model_Runner.Tools.Definitions;
                  Listed : U.Unbounded_String;
                  Read_Status, Render_Status : E.Error_Info;
                  Buffer : Text_Access := new String (1 .. Bounds.Max_Rendered_Bytes);
                  Last : Natural := 0;
                  Common : Natural := 0;
               begin
                  for Index in 1 .. Model_Runner.Tools.Count (Offered) loop
                     if Model_Runner.Tools.Tool_Name (Offered, Index) /= "delegate" then
                        U.Append (Listed, (if U.Length (Listed) = 0 then "" else ",")
                          & Model_Runner.Tools.Definition (Offered, Index));
                     end if;
                  end loop;
                  Model_Runner.Tools.Read (Shared_Tools, "[" & U.To_String (Listed) & "]", Read_Status);
                  if E.Is_Ok (Read_Status) then
                     Model_Runner.Templates.Render
                       (L.Template (Source).all, Messages,
                        Vocab.Token_Text (Words.all, Vocab.Beginning_Token (Words.all)),
                        Vocab.Token_Text (Words.all, Vocab.End_Token (Words.all)),
                        True, Buffer.all, Last, Render_Status,
                        Thinking => Thinking,
                        Tools    => Shared_Tools'Unchecked_Access,
                        Literal  => Content_Text'Access,
                        Effort   => Effort);
                     if E.Is_Ok (Render_Status) then
                        while Common < Last and then Common < Rendered.all'Length
                          and then Rendered.all (Rendered.all'First + Common) = Buffer.all (1 + Common)
                        loop
                           Common := Common + 1;
                        end loop;
                        if Common > 0 and then Common < Rendered.all'Length
                          and then (Request.Hold_Front = 0 or else Common < Request.Hold_Front)
                        then
                           Request.Hold_Tools := Common;
                        end if;
                     end if;
                  end if;
                  Free (Buffer);
                  Model_Runner.Tools.Close (Shared_Tools);
               exception
                  when others =>
                     Free (Buffer);
                     Model_Runner.Tools.Close (Shared_Tools);
                     Request.Hold_Tools := 0;
               end;
            end if;

            --  Each step asks for the reply's whole room afresh: what the
            --  last step's thought budget or cap left in the request is not
            --  this one's -- a reply that ended within its budget held every
            --  later step to it, and long thoughts were cut.
            Request.Max_Tokens := Generation.Max_Tokens;
            --  No more asked of a generation than the run has left.
            if Max_Total_Tokens > 0 then
               if Spent >= Max_Total_Tokens then
                  Free (Rendered);
                  Result.Reason := Token_Limit;
                  exit Step_Loop;
               end if;
               Request.Max_Tokens :=
                 Natural'Min (Generation.Max_Tokens, Max_Total_Tokens - Spent);
            end if;
            Request.Max_Tokens := Natural'Min (Request.Max_Tokens, Reply_Cap);

            declare
               --  A thought held to its budget: the reply is asked for that
               --  much first, and where it is still thinking there, the
               --  thought is closed for it and the rest of the reply is
               --  asked for after. qwen3-8b thought 3,000 tokens before
               --  each call and made seven calls in twenty minutes.
               Full     : constant Natural := Request.Max_Tokens;
               Budget   : constant Natural := Natural'Min (Think_Budget, Thought_Cap);
               Budgeted : constant Boolean :=
                 Budget > 0 and then Budget < Full
                 and then not Model_Runner.Templates."=" (Thinking, Model_Runner.Templates.Thinking_Off)
                 --  Not a harmony reply: its analysis is no <think> to be
                 --  closed, and what followed the budget was asked for with
                 --  no grammar -- calls the grammar would have shaped came
                 --  out unreadable. An Inkling reply is: its thinking message
                 --  is ended and a fresh model message begun (Closing), which
                 --  is where its grammar starts anyway. Left out, Inkling
                 --  thought to the reply's limit step after step, was told to
                 --  go on each time, and the task was blocked.
                 and then Read_Syntax /= Model_Runner.Tools.Harmony_Call;
               --  A harmony analysis is closed as the model ends one, the
               --  next message begun for it to name its channel.
               Closing  : constant String :=
                 (if Model_Runner.Tools."=" (Read_Syntax, Model_Runner.Tools.Harmony_Call)
                  then "<|end|><|start|>assistant"
                  elsif Read_Syntax = Model_Runner.Tools.Inkling_Call
                  then Model_Runner.Tools.Inkling_End_Message & Model_Runner.Tools.Inkling_Model
                  else Thought_Closing);

               --  Written in a thought closed going round, ahead of its
               --  closing: the line it came back to, said to lead nowhere.
               Turned : U.Unbounded_String;

               --  A script that keeps to the limit, given as a model gives:
               --  as much of its reply as the generation may take, four
               --  bytes a token, stopped at the limit where it was longer --
               --  the rest kept for what the reply is asked for after -- and
               --  shown as it comes.
               procedure Take_Scripted (Given : Natural := 0; New_Prompt : Natural := 0) is
                  Rest  : constant String := U.To_String (Script_Rest);
                  Most  : constant Natural := Natural'Min (Request.Max_Tokens, Natural'Last / 4) * 4;
                  Taken : constant String :=
                    (if Rest'Length > Most then Rest (Rest'First .. Rest'First + Most - 1) else Rest);
                  Shown_Closed : Boolean;
                  Room  : constant Natural := Script.Room;
               begin
                  --  Past the room the step has, after what it has taken:
                  --  refused as a full context is, the reply given again.
                  if Room /= Natural'Last
                    and then Long_Long_Integer (New_Prompt) + Long_Long_Integer (Request.Max_Tokens)
                             > Long_Long_Integer (Room - Natural'Min (Room, Given))
                  then
                     declare
                        Status : E.Error_Info := E.Make (E.Generation_Context_Exhausted);
                     begin
                        E.Add_Integer (Status, "prompt", Long_Long_Integer (New_Prompt), E.Param_Tokens);
                        E.Add_Integer (Status, "requested", Long_Long_Integer (Request.Max_Tokens), E.Param_Tokens);
                        E.Add_Integer (Status, "available", Long_Long_Integer (Room - Natural'Min (Room, Given)),
                                       E.Param_Tokens);
                        Script_Again := Script_Whole;
                        Last_Result :=
                          (Reason => Gen.Runtime_Error, Error => Status,
                           Text   => new Model_Runner.Bytes.Byte_Array'(Model_Runner.Bytes.To_Bytes ("")),
                           others => <>);
                        return;
                     end;
                  end if;
                  --  A line at a time, as a model writes it, so a thought that
                  --  goes round is stopped where a model's would be.
                  declare
                     Upto : Natural := Taken'First - 1;
                  begin
                     Shown_Closed := False;
                     while Upto < Taken'Last and then not Shown_Closed loop
                        declare
                           Ends : constant Natural :=
                             Ada.Strings.Fixed.Index (Taken (Upto + 1 .. Taken'Last), [ASCII.LF]);
                           Last : constant Natural := (if Ends = 0 then Taken'Last else Ends);
                        begin
                           Model_Runner.Output.Emit (Watched, Taken (Upto + 1 .. Last), Shown_Closed);
                           Upto := Last;
                        end;
                     end loop;
                     if Rounds.Looped then
                        Script_Rest := U.To_Unbounded_String (Rest (Upto + 1 .. Rest'Last));
                        Last_Result :=
                          (Reason           => Gen.Output_Closed,
                           Generated_Tokens => Natural'Max (1, (Upto - Taken'First + 4) / 4),
                           Text             => new Model_Runner.Bytes.Byte_Array'
                                                 (Model_Runner.Bytes.To_Bytes (Taken (Taken'First .. Upto))),
                           Text_Length      => Upto - Taken'First + 1,
                           others           => <>);
                        return;
                     end if;
                  end;
                  Script_Rest := U.To_Unbounded_String (Rest (Rest'First + Taken'Length .. Rest'Last));
                  Last_Result :=
                    (Reason           => (if Script.Out_Of_Time then Gen.Time_Limit
                                          elsif Script.Context_Filled then Gen.Context_Full
                                          elsif Rest'Length > Most or else Script.Cut_Off then Gen.Maximum_Tokens
                                          else Gen.End_Of_Sequence),
                     Generated_Tokens => Natural'Max (1, (Taken'Length + 3) / 4),
                     Text             => new Model_Runner.Bytes.Byte_Array'
                                           (Model_Runner.Bytes.To_Bytes (Taken)),
                     Text_Length      => Taken'Length,
                     others           => <>);
               end Take_Scripted;
            begin
               if Budgeted then
                  Request.Max_Tokens := Budget;
               end if;
               Gen.Release (Last_Result);
               Thought_Before := U.Null_Unbounded_String;
               Thought_Tokens := 0;
               --  A scripted reply, taken as a model's that ended where it
               --  meant to.
               Prompt_Thought := Thought_Open ("", Rendered.all);
               if Script /= null and then not Script.Keeps_To_Limit then
                  declare
                     Said : constant String := Script.Next_Reply;
                  begin
                     Last_Result :=
                       (Reason           => (if Script.Out_Of_Time then Gen.Time_Limit
                                             elsif Script.Context_Filled then Gen.Context_Full
                                             elsif Script.Cut_Off then Gen.Maximum_Tokens
                                             else Gen.End_Of_Sequence),
                        Generated_Tokens => Natural'Max (1, Said'Length / 4),
                        Text             => new Model_Runner.Bytes.Byte_Array'
                                              (Model_Runner.Bytes.To_Bytes (Said)),
                        Text_Length      => Said'Length,
                        others           => <>);
                  end;
                  goto Generated;
               end if;
               --  Whether this reply begins in a think block its prompt
               --  opened, for the answer-alone filter to start inside it.
               Unthought.Start_Reply
                 (Inside => Thought_Open ("", Rendered.all));
               Went_Round := U.Null_Unbounded_String;
               Rounds.Keep_To (Kept_Rule);
               Rounds.Start_Reply
                 (Inside => Thought_Open ("", Rendered.all)
                            or else Ada.Strings.Fixed.Index
                                      (Rendered.all (Natural'Max (Rendered'First, Rendered'Last - 40) .. Rendered'Last),
                                       "<|channel|>analysis", Ada.Strings.Backward) > 0);
               if Script /= null then
                  if U.Length (Script_Again) > 0 then
                     Script_Rest := Script_Again;
                     Script_Again := U.Null_Unbounded_String;
                  else
                     Script_Rest := U.To_Unbounded_String (Script.Next_Reply);
                  end if;
                  Script_Whole := Script_Rest;
                  Take_Scripted;
               else
                  Cold := Store /= null and then L.Position (Session) = 0;
                  if Cold then
                     Store.Restore (Source, Session, Rendered.all);
                  end if;
                  Gen.Generate
                    (Source   => Source,
                     Session  => Session,
                     Prompt   => Rendered.all,
                     Draft    => Active_Draft,
                     Draft_Session => (if Active_Draft = null then null else Using_Draft),
                     Item     => Request,
                     Stop_Set => Stop_Set,
                     Rules    =>
                       (if Gen."/=" (First_Rules, null) and then Result.Steps = 0 and then not Prompt_Thought
                        then First_Rules else Rules),
                     Sink     => Watched,
                     Observer => null,
                     Time     => Time,
                     Seeds    => Seeds,
                     Cancel   => Cancel,
                     Bounds   => Bounds,
                     Pictures => Pictures,
                     Capture  => Capture_Tokens,
                     Outcome  => Last_Result);
                  Count_Time (Last_Result, Rendered.all);
                  if Cold and then Last_Result.Reason not in Gen.Runtime_Error | Gen.Cancelled
                    and then L.Position (Session) > 0
                  then
                     Store.Keep (Source, Session, Rendered.all);
                  end if;
               end if;
               --  Stopped at the thought's budget: the thought closed for it
               --  where it is still thinking, and the reply asked for after
               --  -- and where it closed its thought itself and was writing
               --  a call when the budget came, that is asked for after too,
               --  as it stands: asked for the budget's tokens alone, Mellum
               --  closed its thought, began a call and was cut there.
               --  Stopped where its thought went round, the same: the thought
               --  closed where it came back to a line for the fourth time, and
               --  the rest asked for -- gpt-oss went over one wrong idea for
               --  seventeen minutes, and gave the task up after.
               if (Budgeted and then Last_Result.Reason = Gen.Maximum_Tokens
                   and then Last_Result.Generated_Tokens < Full)
                 or else (Rounds.Looped and then Last_Result.Reason = Gen.Output_Closed)
               then
                  Was_Open := Rounds.Looped or else Thought_Open (Gen.Generated_Text (Last_Result), Rendered.all)
                    or else (Read_Syntax = Model_Runner.Tools.Inkling_Call
                             and then Inkling_Thinking_Open (Gen.Generated_Text (Last_Result), Rendered.all));
                  if Rounds.Looped then
                     Result.Thoughts_Looped := Result.Thoughts_Looped + 1;
                     Went_Round := U.To_Unbounded_String (Rounds.Repeated);
                     Turned := U.To_Unbounded_String
                       (ASCII.LF & "I keep coming back to """ & Rounds.Repeated & """. Going over it again"
                        & " gets me nowhere: I go on with what I have." & ASCII.LF);
                     Rounds.Start_Reply (Inside => False);
                  end if;
                  Thought_Before := U.To_Unbounded_String
                    (Gen.Generated_Text (Last_Result)
                     & (if Was_Open then U.To_String (Turned) & Closing else ""));
                  Thought_Tokens := Last_Result.Generated_Tokens;
                  if Was_Open and then Last_Result.Reason = Gen.Maximum_Tokens then
                     Result.Thoughts_Closed := Result.Thoughts_Closed + 1;
                  end if;
                  if Was_Open then
                     Trace.Append (Evidence, Trace.Forced_Text,
                       "{""loss_mask"":0,""text"":" & Q (U.To_String (Turned) & Closing) & "}");
                     --  Shown closed too, as the prompt has it: what the reply
                     --  goes on with is no longer thought, and a call it
                     --  opens is held back as a call -- shown as thought, a
                     --  call's opening markup reached the screen.
                     declare
                        Closed : Boolean;
                     begin
                        Model_Runner.Output.Emit (Shown, U.To_String (Turned) & Closing, Closed);
                     end;
                  end if;
                  declare
                     Continued : constant String := Rendered.all & U.To_String (Thought_Before);
                     Resumed_Rules : constant Gen.Grammar_Reference :=
                       (if Gen."/=" (First_Rules, null) and then Result.Steps = 0
                          and then not Prompt_Thought then First_Rules else Rules);
                  begin
                     --  The whole reply's room again after its thought, not
                     --  what the thought left: a thought at its budget left
                     --  half, and a call that rewrote a function ran out in
                     --  its middle -- Mellum's, cut where its new text was,
                     --  shown as markup with no call. What remains where the
                     --  context is short of room (Reply_Cap set), and never
                     --  past what the run has left to spend.
                     --  Room for the closing is in the cap itself: set from a
                     --  step's room, it is held Slack short of it.
                     Request.Max_Tokens :=
                       (if Reply_Cap = Natural'Last then Full else Full - Thought_Tokens);
                     if Max_Total_Tokens > 0 then
                        Request.Max_Tokens :=
                          Natural'Max
                            (1, Natural'Min
                                  (Request.Max_Tokens,
                                   Max_Total_Tokens - Natural'Min (Max_Total_Tokens, Spent + Thought_Tokens)));
                     end if;
                     --  And never past the room the session has left after
                     --  its thought, where that still holds an answer: asked
                     --  for the whole reply's again, an Inkling continuation
                     --  after a thought of 1,024 at 6,362 of 8,192 was refused
                     --  unread, and the step compacted, read 2,000 tokens
                     --  again and thought the same thought over -- twice,
                     --  until the work's time ran out. The closing and what
                     --  turned the thought still to read, counted generously.
                     declare
                        To_Read : constant Natural := (U.Length (Turned) + Closing'Length) / 2 + 16;
                        Least_Answer : constant := 64;
                        Left    : constant Natural :=
                          L.Capacity (Session) - Natural'Min (L.Capacity (Session), L.Position (Session));
                     begin
                        --  As little as a short answer needs: refused, the
                        --  step compacted and, past a sliding window's
                        --  reach, read its whole prompt again -- an Inkling
                        --  task done but for its report ran out of time so,
                        --  with 363 positions left.
                        if Left >= To_Read + Least_Answer and then Left - To_Read < Request.Max_Tokens then
                           Request.Max_Tokens := Left - To_Read;
                        end if;
                     end;
                     --  The whole reply so far is the turn's, not the
                     --  conversation's: held back with its opening.
                     Request.Hold_Back := Request.Hold_Back + U.Length (Thought_Before);
                     Gen.Release (Last_Result);
                     if Script /= null then
                        Take_Scripted
                          (Given      => Thought_Tokens,
                           New_Prompt =>
                             (if Was_Open then (U.Length (Turned) + Closing'Length + 3) / 4 else 0));
                     else
                        declare
                           --  Its thought closed at the budget, an Inkling
                           --  reply goes on to its call or its answer, and
                           --  opens no thought again: left to, it began a
                           --  second one where the first was closed, and
                           --  thought another 100 to 180 tokens a step past
                           --  the budget meant to bound it.
                           Thinking_Token : constant Vocab.Token_Id :=
                             (if Was_Open and then Read_Syntax = Model_Runner.Tools.Inkling_Call
                              then Vocab.Find (Words.all, Model_Runner.Tools.Inkling_Thinking)
                              else Vocab.No_Token);
                           Resumed : Gen.Request := Request;
                        begin
                           if Vocab."/=" (Thinking_Token, Vocab.No_Token)
                             and then Resumed.Bias_Count < Resumed.Bias_Tokens'Last
                           then
                              Resumed.Bias_Count := Resumed.Bias_Count + 1;
                              Resumed.Bias_Tokens (Resumed.Bias_Count) := Thinking_Token;
                              Resumed.Bias_Amounts (Resumed.Bias_Count) := Model_Runner.Numerics."-" (1.0E30);
                           end if;
                           Gen.Generate
                             (Source   => Source,
                              Session  => Session,
                              Prompt   => Continued,
                              Draft    => Active_Draft,
                              Draft_Session => (if Active_Draft = null then null else Using_Draft),
                              Item     => Resumed,
                              Stop_Set => Stop_Set,
                              --  A forced thought closing begins a fresh reply.
                              --  A partial call instead resumes the grammar at
                              --  the already generated prefix, without dropping it.
                              Rules    => Resumed_Rules,
                              Rules_Prefix =>
                                (if not Was_Open and then Gen."/=" (Resumed_Rules, null)
                                 then U.To_String (Thought_Before) else ""),
                              Sink     => Watched,
                              Observer => null,
                              Time     => Time,
                              Seeds    => Seeds,
                              Cancel   => Cancel,
                              Bounds   => Bounds,
                              Pictures => Pictures,
                              Capture  => Capture_Tokens,
                              Outcome  => Last_Result);
                        end;
                        Count_Time (Last_Result, Continued, Continued => True);
                     end if;
                     --  Round again after it: the reply ends there.
                     if Rounds.Looped then
                        Went_Round := U.To_Unbounded_String (Rounds.Repeated);
                     end if;
                  end;
               end if;
               <<Generated>>
               if Trace.Active (Evidence) then
                  Trace.Append (Evidence, Trace.Raw_Reply,
                    "{""text"":" & Q (Reply_Text) & ",""reason"":" & Q (Gen.Reason_Name (Last_Result.Reason)) & "}");
               end if;
            end;
            Free (Rendered);
         end;

         if Last_Result.Reason = Gen.Runtime_Error then
            --  An unfinished turn is not committed, and the session is reset
            --  so the next attempt re-evaluates the committed conversation.
            --  What it generated was spent all the same: counted, so a
            --  retry is held to the run's budget.
            Result.Generated_Tokens := Result.Generated_Tokens + Last_Result.Generated_Tokens + Thought_Tokens;
            --  Out of room is found before anything is read: what the
            --  session holds is kept for the shared prefix -- reset, every
            --  retry with a shorter reply read the whole conversation again.
            if Class_Of (Last_Result.Error) /= Context_Exhausted then
               Reset_Sessions;
            end if;
            case (if Class_Of (Last_Result.Error) = Context_Exhausted
                  then Compact_And_Retry
                  else Recovery_For (Class_Of (Last_Result.Error), Compact, Retries_Left, 0)) is
               when Retry_Same =>
                  --  A retry: the committed conversation is unchanged, so
                  --  the loop renders it again and generates again. The step
                  --  is not counted, only the retry.
                  Retries_Left := Retries_Left - 1;
                  Result.Retries := Result.Retries + 1;
                  Trace.Append (Evidence, Trace.Retry, "{""error"":" & Q (Last_Result.Error.Code'Image) & "}");
                  goto Next_Iteration;
               when Compact_And_Retry =>
                  --  Out of context: room made by dropping the oldest turns,
                  --  and the step tried again -- where it was tried again as
                  --  it was, and ran out the same way.
                  --  Where the caller lets it: the reply made to fit, below,
                  --  needs no turn dropped, and was never tried without it.
                  declare
                     Gone : Natural := 0;
                  begin
                     if Compact then
                        Conv.Compact (Messages, Keep_Recent, Gone, Work.Record_Text);
                     end if;
                     if Gone > 0 then
                        Result.Compactions := Result.Compactions + 1;
                        Trace.Append (Evidence, Trace.Compaction,
                          "{""removed_messages"":" & I (Long_Long_Integer (Gone)) & "}");
                        Keep_Context;
                        --  The conversation changed near its start: where the
                        --  session can no longer go back there -- a sliding
                        --  window past it -- it starts empty, and takes the
                        --  front its kept prompts hold rather than reading
                        --  the whole prompt from its first token (an Inkling
                        --  /work step at 7,700 positions read 4,586 again).
                        if Store /= null and then L.Position (Session) > 0
                          and then L.Rewind_Point (Session, 1) = 0
                        then
                           L.Reset (Session);
                        end if;
                        --  Room made: the reply may be as long as asked again.
                        Reply_Cap := Natural'Last;
                        Thought_Cap := Natural'Last;
                        goto Next_Iteration;
                     end if;
                     --  Nothing old left to drop: the reply made to fit what
                     --  room there is, where that is room enough to answer in.
                     --  A conversation of few long turns filled the context
                     --  and the task failed with room for 1,900 tokens left.
                     declare
                        function Number (Name : String) return Natural is
                           Text : constant String := E.Text_Of (Last_Result.Error, Name);
                        begin
                           return (if Text'Length in 1 .. 9 and then (for all C of Text => C in '0' .. '9')
                                   then Natural'Value (Text) else 0);
                        end Number;
                        Room : constant Integer := Number ("available") - Number ("prompt");

                        --  Out of room after a thought closed at its budget:
                        --  the thought took the room the answer needed. The
                        --  step's room was what is left and what the thought
                        --  took; tried again with a thought that leaves the
                        --  answer its room -- a qwen3.5-4b task failed with
                        --  120 tokens left after a thought of 1,024.
                        Step_Room : constant Integer := Number ("available") + Thought_Tokens;

                        --  Less what the closing itself costs.
                        Slack     : constant := 16;
                     begin
                        if Thought_Tokens > 0 and then Step_Room - Slack - Answer_Room >= 128
                          and then Step_Room - Slack - Answer_Room < Thought_Tokens
                        then
                           Reply_Cap := Step_Room - Slack;
                           Thought_Cap := Reply_Cap - Answer_Room;
                           goto Next_Iteration;
                        --  After a thought, the step's own room: what the
                        --  thought left was set as the cap of the whole reply,
                        --  its thought made again from nothing in it.
                        elsif Thought_Tokens > 0 and then Step_Room - Slack >= 256
                          and then Step_Room - Slack < Reply_Cap
                        then
                           Reply_Cap := Step_Room - Slack;
                           goto Next_Iteration;
                        elsif Thought_Tokens = 0 and then Room >= 256 and then Room < Request.Max_Tokens then
                           Reply_Cap := Room;
                           goto Next_Iteration;
                        end if;
                     end;
                  end;
               when Return_To_Model | Stop =>
                  null;
            end case;
            Result.Reason := Generation_Failed;
            Result.Error := Last_Result.Error;
            exit Step_Loop;
         end if;

         --  A reply stopped part way was generated all the same: counted,
         --  as the run's output and in the speed its pace measures.
         if Last_Result.Reason in Gen.Cancelled | Gen.Time_Limit then
            Result.Generated_Tokens := Result.Generated_Tokens + Last_Result.Generated_Tokens + Thought_Tokens;
            Kept.Tokens := Kept.Tokens + Last_Result.Generated_Tokens;
            Kept.Spent_Ns := Kept.Spent_Ns + Last_Result.Decode_Ns;
         end if;

         if Last_Result.Reason = Gen.Cancelled then
            Reset_Sessions;
            Result.Reason := Cancelled;
            exit Step_Loop;
         end if;

         --  The run's time ran out inside the reply: stopped there, not
         --  after it, and the turn cut short is not committed.
         if Last_Result.Reason = Gen.Time_Limit then
            Reset_Sessions;
            Result.Reason := Timed_Out;
            exit Step_Loop;
         end if;

         --  Commit the reply as the turn it is: the text becomes the
         --  content, and each call is attached so the next render writes it
         --  in the template's own spelling.
         declare
            Status  : E.Error_Info;
         begin
            Reading := E.Success;
            if Have_Tools then
               Conv.Append_Reply
                 (Messages, Turn_Text, Status, Reading,
                  Syntax => Read_Syntax, Offered => Offered'Unchecked_Access);
            else
               --  As a turn with calls is kept: a harmony reply as its final
               --  message -- kept raw, its channels' markers were refused by
               --  the template the next render.
               Conv.Append
                 (Messages, Conv.Assistant_Role,
                  Conv.Reply_Turn (Turn_Text, Read_Syntax), Status);
            end if;

            --  An empty reply -- no words and no call -- is not a failure of
            --  the history; it is a model with nothing more to say. Take the
            --  loop as answered rather than erroring on the empty turn, which
            --  a model does reach when a tool's result was all it needed and
            --  it adds nothing to it.
            --  No turn, as a harmony reply whose only call would not read,
            --  or was cut, keeps none: that is said below, as for any call
            --  -- taken for reasoning alone, it was told it gave no answer.
            if Status.Code = E.Conversation_Empty
              and then Ada.Strings.Fixed.Trim (Reply_Text, Ada.Strings.Both) /= ""
              and then (E.Is_Error (Reading) or else Last_Result.Reason in Gen.Maximum_Tokens | Gen.Context_Full)
            then
               Status := E.Success;
            elsif Status.Code = E.Conversation_Empty then
               --  Its thought, where it was all thought, was generated all
               --  the same.
               Result.Generated_Tokens := Result.Generated_Tokens + Last_Result.Generated_Tokens + Thought_Tokens;
               --  Empty as a turn, but not as a reply: a harmony reply that
               --  wrote its analysis alone, or was cut in it, gave no
               --  answer -- told so and goes on, as a thought alone is,
               --  where it was taken for an empty answer.
               if Ada.Strings.Fixed.Trim (Reply_Text, Ada.Strings.Both) /= "" then
                  if Cut_Notes_Left > 0 and then Result.Steps < Max_Steps
                    and then (Max_Total_Tokens = 0 or else Spent < Max_Total_Tokens)
                  then
                     declare
                        Told : E.Error_Info;
                     begin
                        Cut_Notes_Left := Cut_Notes_Left - 1;
                        Conv.Append
                          (Messages, Conv.User_Role,
                           Reasoning_Ended, Told);
                        if E.Is_Ok (Told) then
                           goto Next_Iteration;
                        end if;
                     end;
                  end if;
                  No_Answer;
                  exit Step_Loop;
               end if;
               if Gate /= null then
                  declare
                     Accepted : Boolean;
                     Resume   : Boolean;
                  begin
                     --  The ordinary answer path counts its generated turn
                     --  before consulting the gate. Do the same here so an
                     --  empty candidate cannot obtain unbounded retries.
                     Result.Steps := Result.Steps + 1;
                     Check_Completion ("", Accepted, Resume);
                     if Resume then
                        goto Next_Iteration;
                     elsif not Accepted then
                        exit Step_Loop;
                     end if;
                  end;
               end if;
               Result.Reason := Answered;
               exit Step_Loop;
            end if;

            if E.Is_Error (Status) then
               Reset_Sessions;
               Result.Reason := History_Failed;
               Result.Error := Status;
               exit Step_Loop;
            end if;
         end;

         Result.Steps := Result.Steps + 1;
         Result.Generated_Tokens :=
           Result.Generated_Tokens + Last_Result.Generated_Tokens + Thought_Tokens;
         --  The speed, from the generation this reply ended with: a thought
         --  closed at its budget took its own, which is not kept.
         Kept.Tokens := Kept.Tokens + Last_Result.Generated_Tokens;
         Kept.Spent_Ns := Kept.Spent_Ns + Last_Result.Decode_Ns;
         Result.Prompt_Tokens := Last_Result.Prompt_Tokens;
         Round_Taken := 0;

         --  A call written so that it could not be read: the model is told,
         --  and tries again, twice at most -- where the reply was taken as
         --  an answer with no call in it and the run ended.
         --  Only where a call is marked as one: the open syntax reads a bare
         --  or fenced object as a call, and an answer showing a sample of
         --  JSON is no broken call.
         --  More calls in one reply than are read: none of them run, and
         --  told so with the limit -- the reply was taken for an answer, the
         --  run ended, and not one of its calls was said to be missing.
         --  Calls larger than one reply's may be, the same: the reply was
         --  kept as its text, and the run ended as answered.
         if E.Is_Error (Reading) and then (E."=" (Reading.Code, E.Tools_Too_Many)
                                           or else E."=" (Reading.Code, E.Tools_Too_Large))
           and then Conv.Call_Count (Messages, Conv.Length (Messages)) = 0
           and then Result.Steps < Max_Steps and then Chances_Left > 0
         then
            declare
               Told : E.Error_Info;
            begin
               Chances_Left := Chances_Left - 1;
               Conv.Append
                 (Messages, Conv.User_Role,
                  (if E."=" (Reading.Code, E.Tools_Too_Many)
                   then "Your reply made more tool calls than one reply may --"
                        & Natural'Image (Model_Runner.Tools.Max_Calls)
                        & " at most -- so none of them was run. Make them over several replies, at most that"
                        & " many in each."
                   else "Your reply's tool calls were larger than one reply's may be --"
                        & Natural'Image (Model_Runner.Tools.Max_Call_Bytes)
                        & " bytes at most, all its calls together -- so none of them was run. Make them over"
                        & " several replies; write a large file in parts: write_file with its first part,"
                        & " then edit_file to add the rest."), Told);
               if E.Is_Ok (Told) then
                  goto Next_Iteration;
               end if;
            end;
         end if;
         --  Not where the reply stopped at its length limit inside what it
         --  began: that call is cut short, not malformed, and is told so as
         --  a reply cut short is -- told to write it again in the format, a
         --  model wrote it again as long, and was cut again.
         --  In the open form a bare object in an answer is no broken call;
         --  one marked in its tags is, as in the tagged form -- /work reads
         --  a JSON template's calls in the open form, and a marked call that
         --  would not read failed the work at the first.
         if E.Is_Error (Reading)
           and then not (Last_Result.Reason in Gen.Maximum_Tokens | Gen.Context_Full
                         and then Ends_Inside_Call (Reply_Text))
           and then (Model_Runner.Tools."/=" (Read_Syntax, Model_Runner.Tools.Open_JSON)
                     or else Ada.Strings.Fixed.Index (Reply_Text, "</tool_call>") > 0)
           and then Conv.Call_Count (Messages, Conv.Length (Messages)) = 0
           and then Result.Steps < Max_Steps
           and then Recovery_For (Class_Of (Reading), Compact, Retries_Left, Chances_Left)
                    = Return_To_Model
         then
            declare
               Told : E.Error_Info;
            begin
               Chances_Left := Chances_Left - 1;
               Conv.Append
                 (Messages, Conv.User_Role,
                  "Your tool call could not be read: " & E.Error_Code'Image (Reading.Code)
                  & ". Write the call again, exactly in the format the tools were offered"
                  & " in, or answer without a call.", Told);
               if E.Is_Ok (Told) then
                  goto Next_Iteration;
               end if;
            end;
         end if;

         --  A call written in a form of tags the JSON envelope's reader does
         --  not read -- <tool><name>write_file</name><arguments>.. -- is no
         --  call, and the reply was the answer: told so, with the envelope
         --  that is read. A Steelman-14B root wrote its write so, after two
         --  status blocks, and the task failed for the answer's last line.
         if E.Is_Ok (Reading)
           and then Model_Runner.Tools."=" (Read_Syntax, Model_Runner.Tools.Open_JSON)
           and then Conv.Call_Count (Messages, Conv.Length (Messages)) = 0
           and then Ada.Strings.Fixed.Index (Reply_Text, "<tool>") > 0
           and then Ada.Strings.Fixed.Index (Reply_Text, "<name>") > 0
           and then Result.Steps < Max_Steps and then Chances_Left > 0
         then
            declare
               Told : E.Error_Info;
            begin
               Chances_Left := Chances_Left - 1;
               Conv.Append
                 (Messages, Conv.User_Role,
                  "Your reply writes a tool call as <tool><name>..., which is not read, so nothing was run."
                  & " Write each call as <tool_call>{""name"": ""the tool"", ""arguments"": {...}}</tool_call>,"
                  & " or answer without a call.", Told);
               if E.Is_Ok (Told) then
                  goto Next_Iteration;
               end if;
            end;
         end if;

         declare
            Turn  : constant Positive := Conv.Length (Messages);
            Asked : constant Natural := Conv.Call_Count (Messages, Turn);

            --  Whether this turn made a call it had not made before. A turn
            --  whose calls are all repeats got nowhere, and the loop stops
            --  rather than circle.
            Progressed : Boolean := False;

            --  Whether the reply stopped at its token limit inside its last
            --  call: the text does not close it. Such a call is read from
            --  what was written before the cut -- a file's content stopping
            --  mid-line -- and is not run: a write of it would leave the
            --  file cut short.
            --  Not where the cut call is the block that would not read: the
            --  calls before it are whole and run, and the cut one is said
            --  -- taken for the last of those read, a whole call was not run.
            --  An open form's object never closed is no call read -- the
            --  reader passes over it -- so it is one more call cut, not the
            --  last of those read: taken for that, a whole call was not run
            --  and the cut one never said.
            Open_Form : constant Boolean :=
              Read_Syntax not in Model_Runner.Tools.Function_XML | Model_Runner.Tools.Tool_Call_JSON
                               | Model_Runner.Tools.Qwen_XML | Model_Runner.Tools.DeepSeek_Fenced
                               | Model_Runner.Tools.DeepSeek_Plain;
            --  Cut at a call's opener, the call read is the cut one: its
            --  form read it whole, with no arguments.
            Opener_Cut : constant Boolean :=
              Last_Result.Reason in Gen.Maximum_Tokens | Gen.Context_Full and then Cut_At_Opener (Reply_Text)
              and then E.Is_Ok (Reading);
            Lost_Cut : constant Boolean :=
              Last_Result.Reason in Gen.Maximum_Tokens | Gen.Context_Full
              and then Ends_Inside_Call (Reply_Text)
              and then not Opener_Cut
              and then ((E.Is_Error (Reading) and then E."=" (Reading.Code, E.Tools_Call_Malformed))
                        or else Open_Form);
            Cut_Last : constant Boolean :=
              Last_Result.Reason in Gen.Maximum_Tokens | Gen.Context_Full
              and then Ends_Inside_Call (Reply_Text)
              and then not Lost_Cut;

            --  A block of the reply that would not read, beside the calls
            --  that did and ran: said, so the model writes it again -- after
            --  every answer to the turn's calls, which go together.
            procedure Tell_Lost is
               Told : E.Error_Info;
            begin
               if Lost_Cut or else (E.Is_Error (Reading) and then E."=" (Reading.Code, E.Tools_Call_Malformed)) then
                  Conv.Append
                    (Messages, Conv.User_Role,
                     (if Lost_Cut
                      then "Your reply reached its length limit in the middle of one more tool call, so that"
                           & " one was not run; the other calls did run. Write it again if you still need"
                           & " it, and think less before it."
                      else "One more tool call in your reply could not be read, so it was not run; the calls"
                           & " that could be read did run. Write it again, exactly in the format the tools were offered"
                           & " in, if you still need it."),
                     Told);
               end if;
            end Tell_Lost;
         begin
            --  Stopped at its length limit before it called or answered -- a
            --  reasoning model mid-thought: not an answer. It is told so and
            --  goes on, twice at most; it was taken for the answer, and the
            --  work ended with no report.
            if Asked = 0 and then Last_Result.Reason = Gen.Maximum_Tokens
              and then Cut_Notes_Left > 0 and then Result.Steps < Max_Steps
              --  Its own length, not the run's budget, which ends it.
              and then (Max_Total_Tokens = 0 or else Spent < Max_Total_Tokens)
            then
               declare
                  Told : E.Error_Info;
               begin
                  Cut_Notes_Left := Cut_Notes_Left - 1;
                  Conv.Append
                    (Messages, Conv.User_Role,
                     "Your reply reached its length limit before it was finished, with no tool call and"
                     & " no answer in it. Go on: make your next tool call, or give your answer -- and"
                     & " think less before it.", Told);
                  if E.Is_Ok (Told) then
                     if Watch /= null then
                        Watch.On_Cut_Off;
                     end if;
                     goto Next_Iteration;
                  end if;
               end;
            end if;

            --  A reply that thought and stopped with nothing after its
            --  thought -- the harness closed it at its budget and the reply
            --  ended there -- gave no answer: told so and goes on, as a cut
            --  reply is; taken as one, a helper handed back nothing and the
            --  work ended with no report.
            if Asked = 0 and then Last_Result.Reason not in Gen.Maximum_Tokens | Gen.Context_Full
              and then E.Is_Ok (Reading)
              and then (Thought_Tokens > 0 or else Ada.Strings.Fixed.Index (Reply_Text, "</think>") > 0
                        or else Turn_Text /= Reply_Text)
              and then Ada.Strings.Fixed.Trim (Answer_Of (Turn_Text), Ada.Strings.Both) = ""
            then
               if Cut_Notes_Left > 0 and then Result.Steps < Max_Steps
                 and then (Max_Total_Tokens = 0 or else Spent < Max_Total_Tokens)
               then
                  declare
                     Told : E.Error_Info;
                  begin
                     Cut_Notes_Left := Cut_Notes_Left - 1;
                     Conv.Append
                       (Messages, Conv.User_Role,
                        Reasoning_Ended, Told);
                     if E.Is_Ok (Told) then
                        goto Next_Iteration;
                     end if;
                  end;
               end if;
               No_Answer;
               exit Step_Loop;
            end if;

            --  A final answer is only a candidate until the harness's
            --  completion gate accepts it. The gate may synchronously run
            --  required checks and return trusted repair feedback. Going on
            --  remains subject to this run's own step, token, time and
            --  cancellation limits.
            if Asked = 0
              and then Gate /= null
              and then Last_Result.Reason not in Gen.Maximum_Tokens | Gen.Context_Full
              and then E.Is_Ok (Reading)
            then
               declare
                  Accepted : Boolean;
                  Resume   : Boolean;
               begin
                  Check_Completion (Answer_Of (Turn_Text), Accepted, Resume);
                  if Resume then
                     goto Next_Iteration;
                  elsif not Accepted then
                     exit Step_Loop;
                  end if;
               end;
            end if;

            --  Nothing left to run: the model has answered -- unless the
            --  reply was cut at its length or the context's, or could not
            --  be read on the last step: then what stopped it was a limit,
            --  and the cut text is no answer.
            if Asked = 0 then
               if Last_Result.Reason in Gen.Maximum_Tokens | Gen.Context_Full then
                  Result.Reason :=
                    (if Result.Steps >= Max_Steps then Step_Limit else Token_Limit);
               --  A call attempted, its block closed, that would not read --
               --  not prose that names the tag.
               elsif E.Is_Error (Reading) and then Result.Steps >= Max_Steps
                 and then (Closes_Call (Reply_Text) or else Ada.Strings.Fixed.Index (Reply_Text, "</tool_call>") > 0)
               then
                  Result.Reason := Step_Limit;
               --  A call that would not read once its chances to write it
               --  again were spent: no answer -- the markup was handed back
               --  as one, a helper's result the broken call.
               elsif E.Is_Error (Reading)
                 and then (Class_Of (Reading) = Unreadable_Call or else E."=" (Reading.Code, E.Tools_Too_Many)
                           or else E."=" (Reading.Code, E.Tools_Too_Large))
                 and then (Closes_Call (Reply_Text) or else Ada.Strings.Fixed.Index (Reply_Text, "</tool_call>") > 0)
               then
                  Result.Reason := Generation_Failed;
                  Result.Error := Reading;
               end if;
               exit Step_Loop;
            end if;

            if Watch /= null then
               Watch.On_Turn (Result.Steps, Asked);
            end if;

            --  Calls to run, but no room to run them and read the answer --
            --  or the cumulative token budget is spent: each call answered
            --  as not run, as a halt's are -- a conversation picked up again
            --  rendered calls with none, which a template refuses.
            if Result.Steps >= Max_Steps
              or else (Max_Total_Tokens > 0 and then Spent >= Max_Total_Tokens)
            then
               Result.Reason := (if Result.Steps >= Max_Steps then Step_Limit else Token_Limit);
               for Call in 1 .. Asked loop
                  declare
                     Told : E.Error_Info;
                  begin
                     Conv.Append
                       (Messages, Conv.Tool_Role,
                        "error: not run -- the run's "
                        & (if Result.Reason = Step_Limit then "step" else "token") & " limit was reached",
                        Told);
                     exit when E.Is_Error (Told);
                  end;
               end loop;
               exit Step_Loop;
            end if;

            --  The run's limits, for every call of the turn to run within.
            Model_Runner.Tools.Runner.Set_Context
              (Executor,
               (Cancel      => Cancel,
                Deadline    => Deadline,
                Tokens_Left => (if Max_Total_Tokens = 0 then Natural'Last
                                else Max_Total_Tokens - Spent),
                --  As deep as the runner was made for: a helper's runner
                --  is handed its depth before its loop starts.
                Depth       => Model_Runner.Tools.Runner.Context_Of (Executor).Depth));

            --  Decide, run and report the turn's calls. The decisions --
            --  dedup and approval -- and every result appended stay on this
            --  task and in call order; the runs of calls the Executor marks
            --  parallel-safe may overlap on worker tasks in between. A real
            --  tool need not be safe to run twice, so a call the model already
            --  made is not run again: the model is told it repeated itself and
            --  pointed back at the answer it has.
            declare
               type Plan_Kind is (As_Note, As_Serial, As_Parallel);
               type Item_Rec is record
                  Named  : U.Unbounded_String;
                  Args   : U.Unbounded_String;
                  Kind   : Plan_Kind := As_Note;
                  Text   : U.Unbounded_String;  --  a note, or a run's answer
                  Failed : Boolean := False;     --  the answer would not fit
                  Done   : Boolean := False;     --  the run has happened
                  Copy_Of : Natural := 0;        --  the same call earlier this turn
                  --  How the run, or the note in its place, ended.
                  Ended  : Model_Runner.Tools.Runner.Call_Outcome :=
                    Model_Runner.Tools.Runner.Done;
               end record;

               Items   : array (1 .. Asked) of Item_Rec;
               Planned : Natural := 0;  --  calls decided before an approval halt
               Halted  : Boolean := False;

               --  Whether a call that Changes is planned this turn: a call
               --  after it waits for it, not run ahead of it with the
               --  parallel-safe ones, whose runs come before the serial.
               Changing : Boolean := False;

               --  A note in a call's place: refused by what, or failed.
               Failed_Note : constant Model_Runner.Tools.Runner.Call_Outcome :=
                 (Answer => Model_Runner.Tools.Runner.Failed, others => <>);

               Repeat_Note : constant String :=
                 "error: this exact call was already made in this "
                 & "conversation, and its result is above; where that "
                 & "was an error, the same call gives it again -- change "
                 & "the call, or do something else";
            begin
               --  Decide each call in order: dedup, then approval.
               Plan_Calls :
               for Call in 1 .. Asked loop
                  declare
                     Named : constant String :=
                       Conv.Call_Name (Messages, Turn, Call);
                     Args  : constant String :=
                       Conv.Call_Arguments (Messages, Turn, Call);
                     Key   : constant String := Model_Runner.Agent.Recall.Identity (Named, Args);
                     Effect : constant Model_Runner.Tools.Runner.Call_Kind :=
                       Executor.Kind (Named);
                  begin
                     Items (Call).Named := U.To_Unbounded_String (Named);
                     Items (Call).Args  := U.To_Unbounded_String (Args);
                     if Trace.Active (Evidence) then
                        Trace.Append (Evidence, Trace.Tool_Call,
                          "{""id"":" & I (Long_Long_Integer (Invocations + Call))
                          & ",""name"":" & Q (Named) & ",""arguments"":" & Q (Args) & "}");
                     end if;
                     if Watch /= null then
                        Watch.On_Call
                          ((Id => Invocations + Call, In_Turn => Call, Of_Turn => Asked,
                            Changes => Effect = Model_Runner.Tools.Runner.Changes),
                           Named, Args);
                     end if;

                     --  An answer read from the tree stands while what it read
                     --  does: changed under it, by an editor or a build, it
                     --  is forgotten and the call runs again.
                     if Effect = Model_Runner.Tools.Runner.Reads and then Made.Answered (Key)
                       and then Made.Stamp_Of (Key) /= Executor.Stamp (Named, Args)
                     then
                        Made.Forget (Key);
                     end if;

                     --  A change that failed changed nothing: refused again
                     --  while what it found stands, and let run once that
                     --  has moved -- the file edited elsewhere, or by another
                     --  call -- not refused for good on a state long gone.
                     if Effect = Model_Runner.Tools.Runner.Changes and then Made.Answered (Key)
                       and then Made.Ended (Key).Answer /= Model_Runner.Tools.Runner.Answered
                       and then Made.Stamp_Of (Key) /= ""
                       and then Made.Stamp_Of (Key) /= Executor.Stamp (Named, Args)
                     then
                        Made.Forget (Key);
                     end if;

                     --  Made before, its answer dropped since: a change that
                     --  failed is let run again, its error no longer above;
                     --  one that worked is given again below, as progress.
                     if Made.Holds (Key) and then Made.Answered (Key) and then not In_View (Key)
                       and then Made.Ended (Key).Answer /= Model_Runner.Tools.Runner.Answered
                     then
                        Made.Forget (Key);
                     end if;

                     if Call = Asked and then Cut_Last then
                        --  Cut off before it was whole: told, not run.
                        Items (Call).Text := U.To_Unbounded_String
                          ("error: your reply reached its length limit before this call was"
                           & " complete, so it was not run. Say less before a call; to change part"
                           & " of a file, edit_file replaces just that part.");
                        Items (Call).Ended := Failed_Note;
                        Progressed := True;
                        goto Decided;
                     end if;

                     --  The same call earlier in this very turn: its answer,
                     --  once it has one -- not run twice, not told off. A
                     --  clock is read again whatever was read before.
                     if Effect /= Model_Runner.Tools.Runner.Varies
                       and then Made.Holds (Key) and then not Made.Answered (Key)
                       and then (for some Earlier in 1 .. Call - 1 =>
                                   Model_Runner.Agent.Recall.Identity
                                     (U.To_String (Items (Earlier).Named),
                                      U.To_String (Items (Earlier).Args)) = Key)
                     then
                        for Earlier in 1 .. Call - 1 loop
                           if Model_Runner.Agent.Recall.Identity
                                (U.To_String (Items (Earlier).Named),
                                 U.To_String (Items (Earlier).Args)) = Key
                             and then Items (Call).Copy_Of = 0
                           then
                              Items (Call).Copy_Of := Earlier;
                           end if;
                        end loop;
                     elsif Effect /= Model_Runner.Tools.Runner.Varies and then Made.Holds (Key) then
                        --  Where it worked, the same answer again; where it
                        --  was an error, said that it will be again.
                        declare
                           Worked : constant Boolean :=
                             Made.Answered (Key)
                             and then Made.Ended (Key).Answer = Model_Runner.Tools.Runner.Answered;
                        begin
                           Items (Call).Text := U.To_Unbounded_String
                             (if Worked then Made.Answer (Key)
                              --  A change that failed, given again: what it
                              --  was given is not in the file as given, so
                              --  the way on is to see the file as it is. One
                              --  model resent such an edit until stopped.
                              elsif Effect = Model_Runner.Tools.Runner.Changes
                              then Repeat_Note & "; for a change that failed, read the file again"
                                   & " whole -- read_file with only its path -- and give the text"
                                   & " exactly as it shows now"
                              else Repeat_Note);
                           Items (Call).Ended :=
                             (if Worked then Made.Ended (Key) else Failed_Note);
                           if Worked and then not In_View (Key) then
                              Progressed := True;
                           end if;
                        end;
                     else
                        --  Only a call not made before gets further: a
                        --  clock read again runs, and is no progress.
                        if not Made.Holds (Key) then
                           Progressed := True;
                           Made.Remember (Key, Executor.Touches (Named));
                        end if;
                        if not Model_Runner.Tools.Offers (Offered, Named) then
                           --  The grammar should have made this impossible;
                           --  if it happens anyway, the model hears the truth
                           --  and may correct itself.
                           declare
                              Listed : U.Unbounded_String;
                           begin
                              for Index in 1 .. Model_Runner.Tools.Count (Offered) loop
                                 U.Append (Listed, (if Index = 1 then "" else ", ")
                                           & Model_Runner.Tools.Tool_Name (Offered, Index));
                              end loop;
                              Items (Call).Text := U.To_Unbounded_String
                                ("error: no tool named """ & Named & """ is offered here; the tools"
                                 & " offered are " & U.To_String (Listed));
                              Items (Call).Ended := Failed_Note;
                           end;
                        elsif Model_Runner.Tools.Builtin.Schema_Given (Args) /= "" then
                           --  The tool's schema written back as its call --
                           --  a 14B helper sent every tool's so, and read
                           --  "needs a path" as no more than a missing one.
                           Items (Call).Text := U.To_Unbounded_String
                             ("error: these arguments are " & Named & "'s parameter schema, as the"
                              & " tools are described, not values for it; call " & Named
                              & " with the values themselves, as {""name"": value} for each of: "
                              & Model_Runner.Tools.Builtin.Schema_Given (Args));
                           Items (Call).Ended := Failed_Note;
                        else
                           case (if Approve = null then Allow
                                 else Approve.Consider (Named, Args))
                           is
                              when Halt =>
                                 --  The gate stopped the run: the calls so far
                                 --  stand and the loop ends after they report.
                                 Halted := True;
                                 exit Plan_Calls;

                              when Deny =>
                                 --  The gate declined this one call. The model
                                 --  is told -- in the gate's own words where it
                                 --  has them -- and may take another way.
                                 declare
                                    Why : U.Unbounded_String;
                                 begin
                                    Approve.Explain (Why);
                                    Items (Call).Text :=
                                      (if U.Length (Why) > 0 then Why
                                       else U.To_Unbounded_String
                                              ("error: running """ & Named
                                               & """ was not approved; do not repeat it "
                                               & "-- take a different approach or answer "
                                               & "without it"));
                                 end;
                                 Items (Call).Ended :=
                                   (Answer  => Model_Runner.Tools.Runner.Refused,
                                    Refusal => Model_Runner.Tools.Runner.Not_Permitted, others => <>);

                              when Allow =>
                                 --  After a call that changes state, in
                                 --  order: never run ahead of it.
                                 if Executor.Parallel_Safe (Named) and then not Changing then
                                    Items (Call).Kind := As_Parallel;
                                 else
                                    Items (Call).Kind := As_Serial;
                                 end if;
                                 --  And what was answered before it is
                                 --  stale once it has run.
                                 if Effect = Model_Runner.Tools.Runner.Changes then
                                    Changing := True;
                                    Made.Changed (Key, Executor.Touches (Named));
                                 end if;
                           end case;
                        end if;
                     end if;
                     <<Decided>>
                     Planned := Call;
                  end;
               end loop Plan_Calls;

               --  Overlap the parallel-safe runs when there is more than one
               --  and room to. Each worker takes the next such call, runs it
               --  into its own buffer, and leaves the answer in its slot; the
               --  block's end waits for them all.
               declare
                  P_Index : array (1 .. Planned) of Positive;
                  P_Count : Natural := 0;
               begin
                  for I in 1 .. Planned loop
                     if Items (I).Kind = As_Parallel then
                        P_Count := P_Count + 1;
                        P_Index (P_Count) := I;
                     end if;
                  end loop;

                  if Max_Parallel > 1 and then P_Count > 1 then
                     declare
                        protected Dispatch is
                           procedure Next (Slot : out Natural);
                        private
                           Cursor : Natural := 0;
                        end Dispatch;

                        protected body Dispatch is
                           procedure Next (Slot : out Natural) is
                           begin
                              if Cursor < P_Count then
                                 Cursor := Cursor + 1;
                                 Slot   := Cursor;
                              else
                                 Slot := 0;
                              end if;
                           end Next;
                        end Dispatch;

                        --  A stack of the main task's size and more: a call
                        --  reads a file whole -- up to its four megabytes --
                        --  and a worker's default two overflowed under it.
                        task type Worker with Storage_Size => 32 * 1024 * 1024;
                        task body Worker is
                           Slot : Natural;
                        begin
                           loop
                              Dispatch.Next (Slot);
                              exit when Slot = 0;
                              declare
                                 Idx  : constant Positive := P_Index (Slot);
                                 Buf  : String
                                   (1 .. Model_Runner.Tools.Max_Call_Bytes);
                                 Fill : Natural;
                                 Ran  : E.Error_Info;
                              begin
                                 Enter_Call (Invocations + Idx);
                                 Executor.Run
                                   (U.To_String (Items (Idx).Named),
                                    U.To_String (Items (Idx).Args),
                                    Buf, Fill, Items (Idx).Ended, Ran);
                                 if E.Is_Error (Ran) then
                                    Items (Idx).Failed := True;
                                 else
                                    Items (Idx).Text :=
                                      U.To_Unbounded_String (Buf (1 .. Fill));
                                 end if;
                                 Items (Idx).Done := True;
                              exception
                                 when Fault : others =>
                                    --  A tool that raised: a failed call,
                                    --  said, not an answer too large.
                                    Items (Idx).Text := U.To_Unbounded_String
                                      ("error: " & U.To_String (Items (Idx).Named) & " failed: "
                                       & Ada.Exceptions.Exception_Name (Fault)
                                       & (if Ada.Exceptions.Exception_Message (Fault) = "" then ""
                                          else " -- " & Ada.Exceptions.Exception_Message (Fault)));
                                    Items (Idx).Ended := Failed_Note;
                                    Items (Idx).Done  := True;
                              end;
                           end loop;
                        end Worker;

                        Crew : array
                          (1 .. Positive'Min (Max_Parallel, P_Count))
                          of Worker;
                     begin
                        null;  --  the block's end waits for every Worker
                     end;
                  end if;
               end;

               --  Report every decided call, in order. A parallel run's answer
               --  is already in hand; a serial run -- and a parallel one no
               --  worker took (Max_Parallel one, or the turn's only such call)
               --  -- happens here on this task.
               Report_Calls :
               for Call in 1 .. Planned loop
                  declare
                     Named  : constant String :=
                       U.To_String (Items (Call).Named);
                     Status : E.Error_Info;
                  begin
                     if Items (Call).Kind = As_Serial
                       or else (Items (Call).Kind = As_Parallel
                                and then not Items (Call).Done)
                     then
                        declare
                           Buf  : String
                             (1 .. Model_Runner.Tools.Max_Call_Bytes);
                           Fill : Natural;
                           Ran  : E.Error_Info;
                        begin
                           Enter_Call (Invocations + Call);
                           Executor.Run
                             (Named, U.To_String (Items (Call).Args),
                              Buf, Fill, Items (Call).Ended, Ran);
                           if E.Is_Error (Ran) then
                              Items (Call).Failed := True;
                           else
                              Items (Call).Text :=
                                U.To_Unbounded_String (Buf (1 .. Fill));
                           end if;
                        exception
                           when Fault : others =>
                              --  A tool that raised is a call that failed,
                              --  said to the model; it does not end the run.
                              Items (Call).Text := U.To_Unbounded_String
                                ("error: " & Named & " failed: " & Ada.Exceptions.Exception_Name (Fault)
                                 & (if Ada.Exceptions.Exception_Message (Fault) = "" then ""
                                    else " -- " & Ada.Exceptions.Exception_Message (Fault)));
                              Items (Call).Ended := Failed_Note;
                        end;
                     end if;

                     declare
                        Source : constant Positive :=
                          (if Items (Call).Copy_Of > 0 then Items (Call).Copy_Of else Call);
                        --  An answer too large to return is not a change
                        --  not made: one the tool made is said, and kept.
                        Made_It : constant Boolean :=
                          Items (Source).Failed and then Items (Source).Ended.Changed;
                        Said_By_Tool : constant String :=
                          (if Items (Source).Failed
                           then "error: the tool's answer was too large to "
                                & "return" & (if Made_It then "; it did make its change -- read what it changed"
                                              else "")
                           else U.To_String (Items (Source).Text));
                        Ended : constant Model_Runner.Tools.Runner.Call_Outcome :=
                          (if Made_It then Items (Source).Ended
                           elsif Items (Source).Failed then Failed_Note else Items (Source).Ended);

                        Args    : constant String := U.To_String (Items (Call).Args);
                        Key     : constant String := Model_Runner.Agent.Recall.Identity (Named, Args);
                        Ran_Now : constant Boolean :=
                          Items (Call).Kind /= As_Note and then Items (Call).Copy_Of = 0;

                        --  What the harness sees in this call, said after
                        --  its answer: a check answering exactly as before
                        --  the last change, a file put back as an earlier
                        --  write left it, a run of calls changing nothing.
                        function Seen return String is
                           Has_Path : Boolean;
                           Path     : constant String :=
                             Model_Runner.Tools.Builtin.Text_Argument (Args, "path", Has_Path);
                        begin
                           return Model_Runner.Agent.Recall.Note_For
                             (State.all, Key, (if Has_Path then Path else ""), Said_By_Tool,
                              Ran     => Ran_Now,
                              Reads   => Executor.Kind (Named) = Model_Runner.Tools.Runner.Reads,
                              Answered => Ended.Answer = Model_Runner.Tools.Runner.Answered,
                              Changed => Ended.Changed,
                              After   => (if Ended.After_Revision = Model_Runner.Tools.Runner.No_Revision then ""
                                          else String (Ended.After_Revision)),
                              Quiet   => Quiet);
                        end Seen;
                     begin
                        if Ran_Now then
                           if Ended.Changed then
                              Quiet := 0;
                              Made_Change := True;
                           elsif Ended.Answer = Model_Runner.Tools.Runner.Answered then
                              Quiet := Quiet + 1;
                           end if;
                        end if;
                        declare
                           --  The harness's note is only ever its own: what
                           --  a tool gave back that reads like one -- a file
                           --  holding the words -- is said as quoted.
                           function Unforged (Text : String) return String is
                              Mark  : constant String := "(note from the harness";
                              At_It : constant Natural := Ada.Strings.Fixed.Index (Text, Mark);
                           begin
                              if At_It = 0 then
                                 return Text;
                              end if;
                              return Text (Text'First .. At_It - 1) & "(quoted, not the harness's: note"
                                & Unforged (Text (At_It + Mark'Length .. Text'Last));
                           end Unforged;
                           --  As text: a tool's answer cut at a byte bound
                           --  -- a range, a search hit, a file's head and
                           --  tail -- may split a character, and a file is
                           --  not always UTF-8; kept so, the next prompt
                           --  could not be read into tokens at all.
                           Answer : constant String := Unforged (Model_Runner.UTF8.Repaired (Said_By_Tool));
                           Reply  : constant String := Fitted (Answer & Seen);
                        begin
                           --  Kept by the call, for a repeat of it, and in the
                           --  record of the work: by the path it named, where
                           --  it named one. The tool's answer alone: kept with
                           --  the harness's note, a repeat gave the note back
                           --  as the tool's -- said as quoted, and said again.
                           Made.Keep (Model_Runner.Agent.Recall.Identity (Named, Args), Answer, Ended,
                                      Stamp =>
                                        (if Executor.Kind (Named) = Model_Runner.Tools.Runner.Reads
                                           or else (Executor.Kind (Named) = Model_Runner.Tools.Runner.Changes
                                                    and then Ended.Answer /= Model_Runner.Tools.Runner.Answered)
                                         then Executor.Stamp (Named, Args) else ""));
                           declare
                              Named_Path : Boolean;
                              Path       : constant String :=
                                Model_Runner.Tools.Builtin.Text_Argument
                                  (U.To_String (Items (Call).Args), "path", Named_Path);
                           begin
                              Work.Note (Named, (if Named_Path then Path else ""),
                                         Executor.Kind (Named), Ended);
                           end;
                           Conv.Append (Messages, Conv.Tool_Role, Reply, Status);
                           if E.Is_Ok (Status) then
                              Conv.Identify_Last (Messages, Named => Named, Status => Status);
                           end if;
                           if Trace.Active (Evidence) then
                              Trace.Append (Evidence, Trace.Tool_Result,
                                "{""id"":" & I (Long_Long_Integer (Invocations + Call))
                                & ",""text"":" & Q (Reply) & ",""ending"":" & Q (Ended'Image) & "}");
                           end if;
                           if Watch /= null then
                              Watch.On_Result
                                ((Id => Invocations + Call, In_Turn => Call, Of_Turn => Asked,
                                  Changes => Executor.Kind (Named) = Model_Runner.Tools.Runner.Changes),
                                 Named, Args, Reply, Ended);
                           end if;
                        end;
                     end;

                     Result.Calls := Result.Calls + 1;
                     if Items (Call).Copy_Of = 0 and then Items (Call).Kind /= As_Note then
                        Result.Delegated_Tokens := Result.Delegated_Tokens + Items (Call).Ended.Tokens;
                     end if;
                     if E.Is_Error (Status) then
                        Reset_Sessions;
                        Result.Reason := History_Failed;
                        Result.Error := Status;
                        exit Step_Loop;
                     end if;
                  end;
               end loop Report_Calls;

               if Halted then
                  --  The calls the gate stopped before they ran each have an
                  --  answer too, saying so: a conversation picked up again
                  --  rendered calls with none, which a template refuses.
                  for Call in Planned + 1 .. Asked loop
                     declare
                        Told : E.Error_Info;
                     begin
                        Conv.Append
                          (Messages, Conv.Tool_Role,
                           "error: not run -- the run was stopped before this call", Told);
                        if E.Is_Ok (Told) then
                           Conv.Identify_Last
                             (Messages, Named => Conv.Call_Name (Messages, Turn, Call), Status => Told);
                        end if;
                        exit when E.Is_Error (Told);
                     end;
                  end loop;
                  Tell_Lost;
                  Result.Reason := Declined;
                  exit Step_Loop;
               end if;
               Tell_Lost;

               --  A call the run's own limits stopped ends the run: its
               --  cancellation, its deadline. A tool's own time limit is
               --  the tool's failure, and the model hears it.
               if Model_Runner.Cancellation.Is_Cancelled (Cancel)
                 and then (for some Call in 1 .. Planned =>
                             Items (Call).Ended.Answer = Model_Runner.Tools.Runner.Cancelled)
               then
                  Result.Reason := Cancelled;
                  exit Step_Loop;
               elsif Timing
                 and then Model_Runner.Clocks.Read (Time) - Started > Budget_Ns
               then
                  Result.Reason := Timed_Out;
                  exit Step_Loop;
               end if;
            end;

            Invocations := Invocations + Asked;

            --  A turn that only repeated calls it had already made is going
            --  in circles. Stop rather than let it spend the step budget on
            --  the same calls over and over.
            if Progressed then
               Stalled := 0;
            else
               Stalled := Stalled + 1;
               if Stalled >= 2 then
                  Result.Reason := Repeating;
                  exit Step_Loop;
               end if;
            end if;
         end;

         --  The step's turn and its tool results are in the history now; a
         --  watcher may persist the run's progress before the next step.
         if Watch /= null then
            Watch.On_Step;
         end if;

         --  Where a retried generation rejoins the loop, having reset the
         --  session and left the committed conversation as it was.
         <<Next_Iteration>>
         if Work_Claim and then Result.Steps > Guided_Step and then Result.Steps < Max_Steps then
            Guided_Step := Result.Steps;
            declare
               Left : constant Positive := Max_Steps - Result.Steps;
               Told : E.Error_Info;
               Note : constant String :=
                 (if Left = 1 then
                     "Final step. No more tools can run. Return the requested status: report now."
                     & " Report only confirmed changes. If unfinished, give status: failed and the specific obstacle."
                  elsif Left = 2 or else (not Made_Change and then
                    (Result.Steps = Max_Steps / 3 or else Stalled = 1)) then
                     "Tool turns remaining:" & Natural'Image (Left - 1) & "."
                     & (if Made_Change then " Finish the change and report the result."
                        else " No change recorded. Use the evidence already gathered. If the task requires edits,"
                        & " make the smallest justified edit now. Avoid repeated searches.")
                  else "");
            begin
               if Note /= "" then
                  Conv.Append (Messages, Conv.User_Role, Note, Told);
                  if E.Is_Error (Told) then
                     Result.Reason := History_Failed;
                     Result.Error := Told;
                     exit Step_Loop;
                  end if;
               end if;
            end;
         end if;
      end loop Step_Loop;

      Result.Work_Record := U.To_Unbounded_String (Work.Record_Text);
      End_Capture;
      Gen.Release (Last_Result);
      Model_Runner.Grammar.Close (Rules_Grammar);
   exception
      when Failure : others =>
         Gen.Release (Last_Result);
         Model_Runner.Grammar.Close (Rules_Grammar);
         Result.Reason := Generation_Failed;
         Result.Error := E.Unexpected (Failure, "agent");
         End_Capture;
   end Run;

   ---------------
   -- Past_Pace --
   ---------------

   function Past_Pace
     (Elapsed, Generating : Model_Runner.Clocks.Nanoseconds;
      Generated : Natural;
      Pace      : Natural) return Boolean
   is
   begin
      return Pace > 0 and then Generated >= Pace_Least and then Generating > 0
        and then Long_Float (Elapsed)
                 > Long_Float (Generating) / Long_Float (Generated) * Long_Float (Pace);
   end Past_Pace;

   ------------------
   -- Thought_Open --
   ------------------

   function Inkling_Thinking_Open (Reply, Prompt : String) return Boolean is
      package Tl renames Model_Runner.Tools;
      Tail : constant String :=
        Prompt (Natural'Max (Prompt'First, Prompt'Last - 63) .. Prompt'Last) & Reply;
      function Last (Mark : String) return Natural is
        (Ada.Strings.Fixed.Index (Tail, Mark, Ada.Strings.Backward));
      Thinking : constant Natural := Last (Tl.Inkling_Thinking);
   begin
      return Thinking > 0
        and then Thinking > Last (Tl.Inkling_End_Message)
        and then Thinking > Last (Tl.Inkling_Text)
        and then Thinking > Last (Tl.Inkling_Tool_JSON);
   end Inkling_Thinking_Open;

   function Thought_Open (Reply, Prompt : String) return Boolean is
      Tail   : constant String := Prompt (Natural'Max (Prompt'First, Prompt'Last - 15) .. Prompt'Last);
      Lead   : Natural := Reply'First;
      --  The prompt opened one where its last opening comes after its last
      --  close: a thinking-off prompt ending "<think></think>" opened none.
      Opened : constant Natural := Ada.Strings.Fixed.Index (Tail, "<think>", Ada.Strings.Backward);
      Shut   : constant Natural := Ada.Strings.Fixed.Index (Tail, "</think>", Ada.Strings.Backward);
   begin
      while Lead <= Reply'Last and then Reply (Lead) in ' ' | ASCII.HT | ASCII.LF | ASCII.CR loop
         Lead := Lead + 1;
      end loop;
      --  A thought is what opens the reply, as Answer_Of reads it: "<think>"
      --  further on -- in a call's file text -- is no thought, and closing
      --  it there wrote the closing into the file.
      return Ada.Strings.Fixed.Index (Reply, "</think>") = 0
        and then ((Lead + 6 <= Reply'Last and then Reply (Lead .. Lead + 6) = "<think>")
                  or else (Opened > 0 and then Opened > Shut));
   end Thought_Open;

end Model_Runner.Agent;
