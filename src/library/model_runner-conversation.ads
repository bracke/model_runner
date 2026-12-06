private with Ada.Finalization;
private with Model_Runner.Heap_Buffers;

with Model_Runner.Errors;
with Model_Runner.Limits;
with Model_Runner.Tools;

--  Structured conversation history.
--
--  A conversation is a sequence of messages, each with a role and content.
--  Nothing here stores a formatted string such as "User:": how a conversation
--  becomes a prompt is the template's decision, not the history's, and the
--  same history can be rendered by different templates.
--
--  Bounds. The message count and the total content size are bounded by the
--  session limits, so neither a long session nor a hostile input can make the
--  history grow without limit.
--
--  Privacy. Content is held in memory for the life of the history and is
--  cleared on Close. It is never written to disk by this package.
--
--  Task safety: a History is owned by one task.
package Model_Runner.Conversation is
   --  Structured conversation history.

   --  Who a message is from.
   --
   --  A tool message is what a caller hands back after the model asked for
   --  a tool: it is not the model speaking and it is not the person either,
   --  and a template that reads tools writes it differently from both --
   --  Qwen3 wraps it in <tool_response> and folds a run of them into one
   --  turn. Giving it a role of its own is what lets the template do that;
   --  handing the same text back as a user message would be a different
   --  conversation, rendered the same way for a model trained to tell them
   --  apart.
   --
   --  A developer message is what the newest templates -- gpt-oss's,
   --  Qwen3.6's -- read instructions from beside or instead of a system
   --  message: gpt-oss writes it as its own turn after the system turn it
   --  composes itself, Qwen3.6 folds it into the system turn. A caller
   --  who has one names it, and a template that reads no such role
   --  writes it as it writes any role it does not know.
   --  @enum System_Role System instruction message.
   --  @enum User_Role User request message.
   --  @enum Assistant_Role Assistant reply or tool-call message.
   --  @enum Tool_Role Tool-result message.
   --  @enum Developer_Role Developer instruction message.
   type Role is
     (System_Role, User_Role, Assistant_Role, Tool_Role, Developer_Role);

   --  Stable machine-readable role name, as a chat template spells it. Never
   --  localized: templates compare against these exact strings.
   --
   --  @param Item Role to name.
   --  @return "system", "user", "assistant" or "tool".
   function Role_Name (Item : Role) return String;

   --  A conversation. Release with Close, which is idempotent.
   type History is tagged limited private;

   --  Prepare an empty history.
   --
   --  @param Item History to open; released first.
   --  @param Bounds Session limits that bound the history.
   --  @param Status Success or Memory_Allocation_Failed.
   procedure Open
     (Item   : in out History;
      Bounds : Model_Runner.Limits.Session_Limits :=
        Model_Runner.Limits.Default_Session_Limits;
      Status : out Model_Runner.Errors.Error_Info);

   --  The bounds a history was opened with.
   --
   --  @param Item The history.
   --  @return Its bounds.
   function Bounds_Of (Item : History) return Model_Runner.Limits.Session_Limits;

   --  Release a history and clear its content.
   --
   --  @param Item History to release.
   procedure Close (Item : in out History);

   --  Drop every message, keeping the allocated storage.
   --
   --  @param Item History to clear.
   procedure Clear (Item : in out History);

   --  Append a message.
   --
   --  @param Item History to extend.
   --  @param Sender Role of the message.
   --  @param Content Message text, UTF-8.
   --  @param Status Success, Conversation_Too_Long or Conversation_Empty when
   --    the content is empty.
   procedure Append
     (Item    : in out History;
      Sender  : Role;
      Content : String;
      Status  : out Model_Runner.Errors.Error_Info);

   --  Append an assistant turn that asks for tools.
   --
   --  Its text may be empty where a plain message's may not: a model that
   --  answers with a call and nothing else said nothing, and the turn it
   --  said nothing in is still a turn. The calls it asks for follow, one
   --  Append_Call each.
   --
   --  @param Item History to extend.
   --  @param Content What the model said before it called, which may be
   --    nothing at all.
   --  @param Status Success or Conversation_Too_Long.
   procedure Append_Asking
     (Item    : in out History;
      Content : String;
      Status  : out Model_Runner.Errors.Error_Info);

   --  Attach one tool call to the message appended last.
   --
   --  A call is kept beside the text rather than inside it. What the model
   --  wrote is one spelling of the call; a history that keeps that spelling
   --  hands the model its own words back, where a history that keeps the
   --  call lets the template write it again the way that model was trained
   --  to read it. Which is the whole difference between a conversation this
   --  engine understands and one it merely transcribes.
   --
   --  @param Item History to extend.
   --  @param Named The function the model called.
   --  @param Arguments The arguments, as one line of JSON.
   --  @param Id Optional protocol call identifier.
   --  @param Status Success, Conversation_Empty when nothing has been
   --    appended for the call to belong to, or Conversation_Too_Long.
   procedure Append_Call
     (Item      : in out History;
      Named     : String;
      Arguments : String;
      Status    : out Model_Runner.Errors.Error_Info;
      Id        : String := "");

   --  Set the last message's optional sender name and originating tool call.
   --  Both use the existing bounded history pool; failure leaves it unchanged.
   --  @param Item History whose last message is identified.
   --  @param Named Optional sender or tool name.
   --  @param Tool_Call_Id Optional originating call identifier.
   --  @param Status Success, Conversation_Empty or Conversation_Too_Long.
   procedure Identify_Last
     (Item : in out History; Named, Tool_Call_Id : String := "";
      Status : out Model_Runner.Errors.Error_Info);

   --  Keep the reasoning the last message's reply opened with beside it,
   --  for a template that writes it back (message.reasoning_content). A
   --  history without it renders a reply other than the one generated, and
   --  a session that keeps states reads that reply again every turn:
   --  Inkling 2 Mini re-read some 200 tokens a /work turn, its thought
   --  dropped from before the call it was generated in front of.
   --  @param Item History whose last message is given it.
   --  @param Reasoning The reasoning, as generated.
   --  @param Status Success, Conversation_Empty or Conversation_Too_Long.
   procedure Keep_Reasoning
     (Item : in out History; Reasoning : String;
      Status : out Model_Runner.Errors.Error_Info);

   --  Return the reasoning kept (Keep_Reasoning), empty when none or out of range.
   --  @param Item History to inspect.
   --  @param Index Message position.
   --  @return The reasoning kept (Keep_Reasoning), empty when none or out
   --    of range.
   function Reasoning_At (Item : History; Index : Positive) return String;

   --  Return optional sender name, empty when absent or out of range.
   --  @param Item History to inspect.
   --  @param Index Message position.
   --  @return Optional sender name, empty when absent or out of range.
   function Name_At (Item : History; Index : Positive) return String;

   --  Return originating call identifier, empty when absent or out of range.
   --  @param Item History to inspect.
   --  @param Index Message position.
   --  @return Originating call identifier, empty when absent or out of range.
   function Tool_Call_Id_At (Item : History; Index : Positive) return String;

   --  Return call identifier, empty when absent or out of range.
   --  @param Item History to inspect.
   --  @param Index Message position.
   --  @param Call Call position within the message.
   --  @return Call identifier, empty when absent or out of range.
   function Call_Id (Item : History; Index, Call : Positive) return String;

   --  A reply with the reasoning it opened and never closed closed: what a
   --  turn cut off by its token limit leaves. Committed open, the rest of
   --  the reasoning became the turn's visible words in every later turn,
   --  where a template that splits a turn at its close found none. A reply
   --  whose reasoning closes, or that opens with none, comes back as it is.
   --
   --  @param Reply The reply as it came.
   --  @return The reply, its reasoning closed where it was left open.
   function Closed_Reasoning (Reply : String) return String;

   --  What a chat's turn holds of a reply that called nothing: a harmony
   --  reply's final message -- gpt-oss's template refuses a turn that
   --  carries the channels' markers, so the next turn would not render --
   --  and any other reply with its reasoning closed (Closed_Reasoning).
   --
   --  @param Reply The reply as it came.
   --  @param Syntax The call syntax the model writes in.
   --  @return The turn's text.
   function Reply_Turn
     (Reply  : String;
      Syntax : Model_Runner.Tools.Call_Syntax) return String;

   --  Append a model's reply as the turn it is.
   --
   --  A reply that asks for tools is what the model said and then the
   --  blocks it wrote its calls in. This takes the two apart: the text
   --  becomes the turn's content and each call is attached to it, so that
   --  the turn reaching the model again is written by the model's own
   --  template rather than pasted back in the model's own spelling.
   --
   --  For a reply to a model that was offered tools. A model offered none
   --  has no reason to write a call, and a reply that carries the words
   --  anyway is text: append that one.
   --
   --  @param Item History to extend.
   --  @param Reply What the model produced.
   --  @param Status Success, Conversation_Too_Long, or Conversation_Empty
   --    when the reply is empty and carries no call.
   --  @param Reading Whether the calls could be read. A block this cannot
   --    read, where no other was read, leaves the reply appended whole, as
   --    text; beside calls that did read, those are the turn's calls and
   --    Reading says one was lost, for the caller to tell the model -- one
   --    bad block took all the others with it. Too many calls leave none.
   --  @param Syntax The shape the reply's calls are written in, passed to the
   --    tools reader (see Model_Runner.Tools.Read_Calls).
   --  @param Offered The tools offered, which name a call's arguments
   --    written in their places; null where none are known.
   procedure Append_Reply
     (Item    : in out History;
      Reply   : String;
      Status  : out Model_Runner.Errors.Error_Info;
      Reading : out Model_Runner.Errors.Error_Info;
      Syntax  : Model_Runner.Tools.Call_Syntax :=
        Model_Runner.Tools.Tool_Call_JSON;
      Offered : access constant Model_Runner.Tools.Definitions'Class := null);

   --  Set or replace the system message, which is always message 1.
   --
   --  Changing the system message invalidates every cached model position, so
   --  the caller resets the session afterwards.
   --
   --  @param Item History to update.
   --  @param Content System message text; an empty string removes it.
   --  @param Status Success or Conversation_Too_Long.
   procedure Set_System
     (Item    : in out History;
      Content : String;
      Status  : out Model_Runner.Errors.Error_Info);

   --  Remove the last Count messages.
   --
   --  Used to drop a cancelled assistant turn so that the structured history
   --  never contains a response the model did not finish.
   --
   --  @param Item History to shorten.
   --  @param Count Number of trailing messages to remove.
   procedure Drop_Last (Item : in out History; Count : Natural);

   --  The characters a compaction's synopsis keeps unless asked for fewer,
   --  and the fewest it keeps: enough for a line, so that a synopsis
   --  carried from an earlier compaction is cut too.
   Default_Synopsis : constant := 2560;
   --  Minimum retained synopsis length in characters during history compaction.
   Least_Synopsis   : constant := 64;

   --  Drop the oldest turns to make room, keeping the shape a model can
   --  still read.
   --
   --  A long tool-using conversation grows until it will not render into the
   --  space it is given. This makes room by dropping the oldest turns in the
   --  middle, and keeps three things whole: the system message, the first
   --  user turn -- the task, which the loop must not forget -- and the most
   --  recent Keep_Recent turns. The recent boundary is pulled back past a
   --  leading tool turn so a kept result still has the call that asked for
   --  it. What survives is a coherent prefix and a coherent tail with the
   --  middle removed, which is lossy on purpose: the alternative is a
   --  conversation that cannot be rendered at all.
   --
   --  It does not touch the pool's size, only what fills it, and it leaves
   --  the model positions meaningless, so a caller resets the session after.
   --
   --  What the task carries of what went is two things. A synopsis of the
   --  dropped turns, a line each, bounded and added to each time. And,
   --  where the caller keeps one, Work_Record: the work as it stands --
   --  what was changed, what still fails, what was refused -- which a
   --  harness writes from what it saw happen rather than asking the model
   --  to summarize itself. It replaces the one an earlier compaction
   --  carried, since it is the state and not a history, and goes only
   --  where the dropped turns leave room for it.
   --
   --  @param Item History to compact.
   --  @param Keep_Recent How many of the most recent turns to keep whole.
   --  @param Dropped How many turns were removed; zero when nothing could be.
   --  @param Work_Record The harness's record of the work, or "" for none.
   --  @param Synopsis_Room The most characters the synopsis keeps: a
   --    context of a few hundred positions has no room for the default's,
   --    which filled it on its own and refused the turn the compaction was
   --    for. At least Least_Synopsis.
   procedure Compact
     (Item          : in out History;
      Keep_Recent   : Natural;
      Dropped       : out Natural;
      Work_Record   : String := "";
      Synopsis_Room : Positive := Default_Synopsis);

   --  Number of messages.
   --
   --  @param Item History to inspect.
   --  @return Message count.
   function Length (Item : History) return Natural;

   --  Role of a message.
   --
   --  @param Item History to inspect.
   --  @param Index Message position in 1 .. Length.
   --  @return Role; User_Role when out of range.
   function Sender_At (Item : History; Index : Positive) return Role;

   --  Content of a message.
   --
   --  @param Item History to inspect.
   --  @param Index Message position in 1 .. Length.
   --  @return Message text, or an empty string when out of range.
   function Content_At (Item : History; Index : Positive) return String;

   --  How many tool calls a message asks for.
   --
   --  @param Item History to inspect.
   --  @param Index Message position in 1 .. Length.
   --  @return Call count; zero when the message asks for none and when the
   --    position is out of range.
   function Call_Count (Item : History; Index : Positive) return Natural;

   --  The function one call names.
   --
   --  @param Item History to inspect.
   --  @param Index Message position in 1 .. Length.
   --  @param Call Call position in 1 .. Call_Count.
   --  @return The name, or an empty string when either position is out of
   --    range.
   function Call_Name
     (Item : History; Index : Positive; Call : Positive) return String;

   --  The arguments one call carries.
   --
   --  @param Item History to inspect.
   --  @param Index Message position in 1 .. Length.
   --  @param Call Call position in 1 .. Call_Count.
   --  @return The arguments as one line of JSON, or an empty string when
   --    either position is out of range.
   function Call_Arguments
     (Item : History; Index : Positive; Call : Positive) return String;

   --  Report whether the history begins with a system message.
   --
   --  @param Item History to inspect.
   --  @return True when message 1 is a system message.
   function Has_System (Item : History) return Boolean;

   --  Append a message whose content is a list of parts rather than text:
   --  what the newest templates read a picture or a video from beside
   --  the words, as a JSON list of objects -- {"type": "text", "text":
   --  "..."}, {"type": "image"} -- which the template walks. The text
   --  parts, run together, are what the message reads as wherever its
   --  content is wanted as text: a digest, a checkpoint, a prefix.
   --
   --  @param Item History to extend.
   --  @param Sender Who the message is from.
   --  @param Parts The parts, as one JSON list.
   --  @param Status Success, Conversation_Empty when the list is not one
   --    or holds no parts, or Conversation_Too_Long.
   procedure Append_Parts
     (Item   : in out History;
      Sender : Role;
      Parts  : String;
      Status : out Model_Runner.Errors.Error_Info);

   --  The content of a JSON string, its escapes undone: the two-character
   --  ones, the six-character \uXXXX, and a surrogate pair of those as
   --  the one character it spells. A lone surrogate is dropped. The text
   --  is what stands between the quotes, not the quotes.
   --
   --  @param Escaped The string's content as written.
   --  @return The content as meant.
   function Unescaped (Escaped : String) return String;

   --  The text parts of a JSON list of parts, run together: what a
   --  message given as parts reads as where text is wanted.
   --
   --  @param Parts The parts, as one JSON list.
   --  @return Every "text" member's value, in order.
   function Text_Of_Parts (Parts : String) return String;

   --  A parts list written as a prompt: each part in its order -- a text
   --  part's words, an image part replaced by Image_Marker and a video
   --  part by Video_Marker -- run together, which is what a model's own
   --  template gets when it writes message['content'] or adds it to text.
   --
   --  @param Parts The parts, as one JSON list.
   --  @param Image_Marker What an image part stands as.
   --  @param Video_Marker What a video part stands as.
   --  @return The parts as one string.
   function Prompt_Of_Parts
     (Parts : String; Image_Marker, Video_Marker : String) return String;

   --  The parts of a message, as the JSON list it was given, or the empty
   --  string where its content is text.
   --
   --  @param Item History to inspect.
   --  @param Index Message position in 1 .. Length.
   --  @return The parts, or "".
   function Parts_At (Item : History; Index : Positive) return String;

private

   Max_Messages : constant := 4096;

   --  How many tool calls one history holds, over every message in it:
   --  as many as its messages can answer, each call's answer a message of
   --  its own. Held to 256, a run of two calls a step ended near its 128th
   --  step with the history said too long, room or no room; this is 32 KB.
   Max_Calls : constant := Max_Messages / 2;

   type Message is record
      Sender : Role := User_Role;
      Offset : Natural := 0;
      Length : Natural := 0;

      --  Where the message's parts lie when it has them, as the JSON list
      --  the caller gave, and zero length where its content is text.
      Parts_Offset : Natural := 0;
      Parts_Length : Natural := 0;

      --  Where this message's calls begin in the call table, and how many
      --  it has. They lie together because a call is only ever attached to
      --  the message appended last.
      Name_Offset, Name_Length : Natural := 0;
      Tool_Id_Offset, Tool_Id_Length : Natural := 0;
      Reasoning_Offset, Reasoning_Length : Natural := 0;
      First_Call : Natural := 0;
      Calls      : Natural := 0;
   end record;

   type Message_Array is array (1 .. Max_Messages) of Message;

   --  One call, as two slices of the same storage the content lies in: a
   --  call costs the room its text takes and no allocation of its own.
   type Call_Row is record
      Name_Offset : Natural := 0;
      Name_Length : Natural := 0;
      Args_Offset : Natural := 0;
      Args_Length : Natural := 0;
      Id_Offset, Id_Length : Natural := 0;
   end record;

   type Call_Array is array (1 .. Max_Calls) of Call_Row;

   --  Tool identities enlarge the bounded row tables beyond a safe task
   --  frame. Their existing heap holder is acquired by Open and released
   --  by Close; the public history remains small even before it is open.
   type Row_Tables is record
      Messages : Message_Array := [others => <>];
      Calls : Call_Array := [others => <>];
   end record;
   package Row_Rooms is new Model_Runner.Heap_Buffers.Holders (Row_Tables);
   type Row_Room_Access is access Row_Rooms.Holder;

   type Storage_Access is access String;

   type History is limited new Ada.Finalization.Limited_Controlled with record
      Bounds   : Model_Runner.Limits.Session_Limits :=
        Model_Runner.Limits.Default_Session_Limits;
      Rows     : Row_Room_Access := null;
      Used     : Natural := 0;
      Storage  : Storage_Access := null;
      Filled   : Natural := 0;
      --  The furthest the storage has been written, which Filled can fall
      --  back from: what is cleared before the storage is given back.
      Reached  : Natural := 0;
      Call_Used : Natural := 0;
   end record;

   --  Release owned conversation messages and retained context.
   --  @param Item Owned object being finalized.
   overriding procedure Finalize (Item : in out History);

end Model_Runner.Conversation;
