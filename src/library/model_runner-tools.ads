private with Ada.Finalization;

with Model_Runner.Errors;

--  The tools a caller offers a model, and the calls the model writes back.
--
--  A model trained to call tools is told what there is in its prompt -- its
--  own chat template writes the definitions into a system block -- and
--  answers with a call written into its reply. Nothing here runs anything.
--  This program starts no process, opens no socket and loads no library, so
--  a tool call is text the model wrote and a tool result is text the caller
--  hands back; the loop closes outside this program or it does not close at
--  all. What this package is for is the two ends of it: reading the
--  definitions a caller offers, and reading the calls back out of what the
--  model produced.
--
--  Definitions are written back rather than passed through. A caller writes
--  a file with newlines and indentation in it; the implementation these
--  templates were written for holds a parsed object and prints it in one
--  spelling, and that spelling is what the model was trained on. So a
--  definition read here is parsed and written out again in that spelling --
--  no line breaks, a space after each colon and each comma, escapes decoded
--  to the characters they stand for -- and what the template emits is this
--  engine's text rather than the caller's file. A number is written back as
--  the file spells it: 1.50 stays 1.50, because rewriting it would mean
--  choosing a spelling for every number a file could hold, and a schema's
--  bounds are read by the model as text either way.
--
--  A call is read by the convention the template states. Qwen3 tells the
--  model to write each call as a JSON object between <tool_call> and
--  </tool_call>, and that is the convention this reads; a model that answers
--  in another one produces a reply with no calls in it rather than a wrong
--  call, and the reply itself is still the caller's to read.
--
--  Bounds. The number of definitions, the number of calls and the room all
--  of them take are fixed here rather than taken from a caller: these are
--  small things and a file that is not one is refused rather than fitted.
--
--  Task safety: a Definitions or a Calls value is owned by one task; both
--  are read-only once read.
package Model_Runner.Tools is
   --  The tools a caller offers a model, and the calls the model writes back.

   --  Largest number of tools one caller may offer.
   Max_Definitions : constant := 64;

   --  Room every definition takes together, once written back.
   Max_Definition_Bytes : constant := 64 * 1024;

   --  Largest number of calls read out of one reply.
   Max_Calls : constant := 32;

   --  Room every call's name and arguments take together.
   Max_Call_Bytes : constant := 32 * 1024;

   --  The tools a caller offers. Release with Close, which is idempotent.
   type Definitions is tagged limited private;

   --  Read a list of tool definitions.
   --
   --  Text is a JSON array of objects, or one object where there is only
   --  one. Each object is written back in the one spelling described above,
   --  and each has to name the function it describes -- as "name" at its top
   --  level, or as the "name" of its "function" member, which is the shape
   --  callers usually write. A tool nobody can name is refused rather than
   --  offered, because a model calling it would produce a call the caller
   --  cannot match to anything.
   --
   --  @param Item Definitions to fill in; released first.
   --  @param Text The definitions, as JSON.
   --  @param Status Success, Tools_Invalid_JSON when the text is not JSON
   --    this can read, Tools_Not_An_Object when an entry is not an object,
   --    Tools_Missing_Name when an entry names no function, Tools_Too_Many
   --    or Tools_Too_Large.
   procedure Read
     (Item   : in out Definitions;
      Text   : String;
      Status : out Model_Runner.Errors.Error_Info);

   --  Release the definitions.
   --
   --  @param Item Definitions to release.
   procedure Close (Item : in out Definitions);

   --  How many tools are offered.
   --
   --  @param Item Definitions to inspect.
   --  @return Tool count; zero when nothing was read.
   function Count (Item : Definitions) return Natural;

   --  One tool, as the template writes it.
   --
   --  @param Item Definitions to inspect.
   --  @param Index Position in 1 .. Count.
   --  @return The definition as one line of JSON, or an empty string when
   --    the position is out of range.
   function Definition (Item : Definitions; Index : Positive) return String;

   --  The name of one tool.
   --
   --  @param Item Definitions to inspect.
   --  @param Index Position in 1 .. Count.
   --  @return The function name, or an empty string when the position is out
   --    of range.
   function Tool_Name (Item : Definitions; Index : Positive) return String;

   --  Whether a name is one of the tools offered.
   --
   --  @param Item Definitions to inspect.
   --  @param Called The name a model wrote.
   --  @return True when a tool of that name is offered.
   function Offers (Item : Definitions; Called : String) return Boolean;

   --  The calls read out of one reply. Release with Close, which is
   --  idempotent.
   type Calls is tagged limited private;

   --  The shape a model writes its calls in. Families differ: most wrap a
   --  JSON object in <tool_call> tags, which is what the loop was built for;
   --  MiniCPM writes an XML element instead, a <function> named by an
   --  attribute with a <param> per argument. Whichever shape a reply is read
   --  in, a call comes out the same -- a name and its arguments as one line
   --  of JSON -- so the rest of the program need not know which family wrote
   --  it.
   type Call_Syntax is
     (Tool_Call_JSON,   --  <tool_call>{"name": .., "arguments": {..}}</tool_call>
      Open_JSON,        --  that, or the object standing open in the text
      Function_XML,     --  <function name=".."><param name="p">v</param></function>
      Qwen_XML,         --  <function=..><parameter=p>\nv\n</parameter></function>
      Recipient_JSON,   --  >>>name\n{"a": 1}, Functionary's recipient form
      Python_Code,      --  ```tool_code\nname(a=1)\n```, Gemma's; or open JSON
      Mistral_Call,     --  [TOOL_CALLS]name[ARGS]{"a": 1}, Mistral's own
      DeepSeek_Fenced,  --  DeepSeek R1's: function, the name, a ```json fence
      DeepSeek_Plain,   --  DeepSeek V3.1's: the name, the object
      Harmony_Call,     --  to=functions.name ...<|message|>{"a": 1}, gpt-oss's
      Gemma4_Call,      --  Gemma4 call tokens and relaxed object syntax
      Inkling_Call);    --  message_model / content_invoke_tool_json blocks

   --  Inkling's typed model blocks. A turn ends only at End_Sampling;
   --  End_Message closes one text, thinking or tool block within that turn.
   Inkling_Model : constant String := "<|message_model|>";
   --  Opening marker of an Inkling visible-text block.
   Inkling_Text : constant String := "<|content_text|>";
   --  Opening marker of an Inkling thinking block.
   Inkling_Thinking : constant String := "<|content_thinking|>";
   --  Opening marker of an Inkling JSON tool-invocation block.
   Inkling_Tool_JSON : constant String := "<|content_invoke_tool_json|>";
   --  End of one Inkling text, thinking or tool block within a turn.
   Inkling_End_Message : constant String := "<|end_message|>";
   --  End of the complete Inkling model turn.
   Inkling_End_Sampling : constant String := "<|content_model_end_sampling|>";

   --  Return visible text blocks, without thinking, tool calls or control tokens.
   --  @param Reply Complete or partial model reply.
   --  @return Visible text blocks, without thinking, tool calls or control tokens.
   function Inkling_Answer (Reply : String) return String;

   --  Return the body of the thinking block the reply opens with, as generated; empty where it opens with none or
   --    never closes it.
   --  @param Reply Complete or partial model reply.
   --  @return The body of the thinking block the reply opens with, as
   --    generated; empty where it opens with none or never closes it.
   function Inkling_Thought (Reply : String) return String;

   --  gpt-oss's harmony markers: what names a call's recipient in a
   --  message's header, what opens a message's body, and the channels a
   --  reply's reasoning and its answer are written on.
   Harmony_Recipient : constant String := "to=functions.";
   --  Harmony message-body delimiter.
   Harmony_Message   : constant String := "<|message|>";
   --  Harmony analysis-channel and message-body prefix.
   Harmony_Analysis  : constant String := "<|channel|>analysis<|message|>";
   --  Harmony final-channel and message-body prefix.
   Harmony_Final     : constant String := "<|channel|>final<|message|>";
   --  Harmony channel-name delimiter.
   Harmony_Channel   : constant String := "<|channel|>";

   --  What a harmony reply answers: the body of its last message on the
   --  final channel, up to the marker that ends it; nothing where it wrote
   --  on other channels only -- reasoning, or a call -- and the reply
   --  itself where it is not in the harmony form at all.
   --
   --  @param Reply What the model produced.
   --  @return The answer.
   function Harmony_Answer (Reply : String) return String;

   --  The two characters DeepSeek's markers are written with, as UTF-8:
   --  U+FF5C, the fullwidth vertical line, and U+2581, the lower one-eighth
   --  block that stands for a space.
   Full_Bar  : constant String :=
     Character'Val (16#EF#) & Character'Val (16#BD#) & Character'Val (16#9C#);
   --  UTF-8 spelling of U+2581 used within DeepSeek control markers.
   Low_Block : constant String :=
     Character'Val (16#E2#) & Character'Val (16#96#) & Character'Val (16#81#);

   --  DeepSeek's call markers: the calls' envelope, each call's, and the
   --  separator between the call's kind or name and what follows.
   DeepSeek_Calls_Begin : constant String :=
     "<" & Full_Bar & "tool" & Low_Block & "calls" & Low_Block & "begin"
     & Full_Bar & ">";
   --  Closing marker of a DeepSeek tool-call envelope.
   DeepSeek_Calls_End   : constant String :=
     "<" & Full_Bar & "tool" & Low_Block & "calls" & Low_Block & "end"
     & Full_Bar & ">";
   --  Opening marker of one DeepSeek tool call.
   DeepSeek_Call_Begin  : constant String :=
     "<" & Full_Bar & "tool" & Low_Block & "call" & Low_Block & "begin"
     & Full_Bar & ">";
   --  Closing marker of one DeepSeek tool call.
   DeepSeek_Call_End    : constant String :=
     "<" & Full_Bar & "tool" & Low_Block & "call" & Low_Block & "end"
     & Full_Bar & ">";
   --  Delimiter between the DeepSeek call name or kind and its payload.
   DeepSeek_Sep         : constant String :=
     "<" & Full_Bar & "tool" & Low_Block & "sep" & Full_Bar & ">";

   --  Mistral's: what opens each call, and what parts its name from its
   --  arguments.
   Mistral_Calls : constant String := "[TOOL_CALLS]";

   --  Gemma4's call markers: what opens a call -- the token, then "call:"
   --  and the name -- what closes it, and what stands either side of a
   --  string among its arguments, which are written as an object with
   --  bare keys rather than as JSON.
   Gemma4_Call_Open  : constant String := "<|tool_call>call:";
   --  Closing marker of a Gemma4 tool call.
   Gemma4_Call_Close : constant String := "<tool_call|>";
   --  String delimiter in Gemma4 relaxed object arguments.
   Gemma4_Quote      : constant String := "<|""|>";
   --  Delimiter between a Mistral tool name and its arguments.
   Mistral_Args  : constant String := "[ARGS]";

   --  Read every call a reply carries.
   --
   --  In Tool_Call_JSON, what lies between <tool_call> and </tool_call> is a
   --  JSON object naming the function and its arguments; the arguments are
   --  written back in the same spelling the definitions are. In Function_XML,
   --  each <function name=".."> ... </function> names a call and each
   --  <param name="p">v</param> inside it one argument, whose value -- a
   --  <![CDATA[..]]> block unwrapped -- becomes a JSON string, so the call's
   --  arguments read as one JSON object either way. What a caller reads here
   --  is a call and not a transcription.
   --
   --  In Open_JSON the envelope is read as in Tool_Call_JSON, and so is a
   --  JSON object standing anywhere in the reply -- bare, or in a ```json
   --  fence -- that names a function and carries arguments: the shapes a
   --  model trained on no envelope at all writes when asked for one, Gemma
   --  among them. An object without both members is text, and so is one
   --  that does not read as JSON; nothing that was not announced as a call
   --  is an error for not being one.
   --
   --  A reply with no such block carries no calls and is not an error: a
   --  model asked a question it can answer itself answers it.
   --
   --  @param Item Calls to fill in; released first.
   --  @param Reply What the model produced.
   --  @param Status Success, Tools_Call_Malformed when a block is not a call
   --    this can read -- the calls read before it are kept -- Tools_Too_Many
   --    or Tools_Too_Large.
   --  @param Syntax The shape the calls are written in.
   --  @param Offered The tools offered: in Python_Code, an argument written
   --    without its keyword is the parameter its definition names in that
   --    place; null where none are known, and such an argument is refused.
   procedure Read_Calls
     (Item   : in out Calls;
      Reply  : String;
      Status : out Model_Runner.Errors.Error_Info;
      Syntax : Call_Syntax := Tool_Call_JSON;
      Offered : access constant Definitions'Class := null);

   --  Release the calls.
   --
   --  @param Item Calls to release.
   procedure Close (Item : in out Calls);

   --  How many calls the reply carried.
   --
   --  @param Item Calls to inspect.
   --  @return Call count.
   function Count (Item : Calls) return Natural;

   --  The name of one call.
   --
   --  @param Item Calls to inspect.
   --  @param Index Position in 1 .. Count.
   --  @return The function name the model wrote, or an empty string when the
   --    position is out of range.
   function Called (Item : Calls; Index : Positive) return String;

   --  The arguments of one call.
   --
   --  @param Item Calls to inspect.
   --  @param Index Position in 1 .. Count.
   --  @return The arguments as one line of JSON, or an empty string when the
   --    position is out of range.
   function Arguments (Item : Calls; Index : Positive) return String;

   --  Where the model stopped speaking and started calling.
   --
   --  A reply that asks for a tool is what the model said and then the
   --  blocks it wrote the calls in. What it said belongs in the turn's
   --  text and the calls belong beside it, because a history that keeps
   --  the blocks as text hands the model its own spelling back on the next
   --  turn rather than the one its template writes.
   --
   --  @param Reply What the model produced.
   --  @return The length of the spoken part, with the whitespace before the
   --    first block taken off; the whole reply when it called nothing.
   function Spoken_Length (Reply : String) return Natural;

   --  A model's JSON with the raw tabs and line breaks inside its strings
   --  written as the escapes they stand for: JSON allows none raw, and a
   --  model writing text into a string puts one there easily. What a model
   --  wrote is put right so, and then read as JSON is -- by jsonlib.
   --
   --  @param Text The JSON as written.
   --  @return It with its strings' raw controls escaped.
   function Controls_Escaped (Text : String) return String;

   --  The span of Reply that is what the model said, taking the call syntax
   --  into account. For the tag and JSON syntaxes the spoken part is the
   --  prose before the first block, so this is Spoken_Length as a span from
   --  Reply'First. For Functionary's recipient form the spoken part is the
   --  ">>>all" block's body, which is not a prefix -- a reply may open with a
   --  call and carry the words after it -- so this finds that block wherever
   --  it stands and answers its body, the trailing whitespace the template
   --  re-adds taken off. For gpt-oss's harmony form it is the body of the
   --  last analysis message before the first call, which is what its
   --  template renders back before the call. Last below First is an empty
   --  span: a reply that only called, whose turn carries the calls and no
   --  words.
   --
   --  @param Reply What the model produced.
   --  @param Syntax The call syntax the reply is in.
   --  @param First Where the spoken part begins.
   --  @param Last Where it ends; below First when there is none.
   procedure Spoken_Span
     (Reply  : String;
      Syntax : Call_Syntax;
      First  : out Natural;
      Last   : out Natural);

   --  Where in the text read the first call standing loose began: an
   --  object with no envelope, or a <name> and its <arguments>, as the open
   --  form reads them. Spoken_Span cuts the prose at a line that opens one;
   --  one in the middle of a line, or in the tagged form, is a call all the
   --  same, and kept as the turn's text too, the next prompt held it twice.
   --
   --  @param Item The calls read.
   --  @return The index in the text read, or 0 where no call stood loose.
   function Loose_Start (Item : Calls) return Natural;

   --  Write a value back in the spelling this engine uses.
   --
   --  Exposed because a template renders text this produced and a test has
   --  to be able to produce it too, and because a caller assembling a
   --  conversation by hand needs the same spelling the model was trained on.
   --
   --  @param Text A JSON value.
   --  @param Target Buffer receiving the value, written back.
   --  @param Last Number of bytes written; 0 on failure.
   --  @param Status Success, Tools_Invalid_JSON naming where the text stops
   --    being JSON, or Tools_Too_Large when the buffer is too small.
   procedure Rewrite
     (Text   : String;
      Target : out String;
      Last   : out Natural;
      Status : out Model_Runner.Errors.Error_Info);

private

   --  Where one entry's text and its name lie in the pool. Both are slices
   --  of the same storage, so a definition costs one copy and not two.
   type Span is record
      Offset : Natural := 0;
      Length : Natural := 0;
   end record;

   type Entry_Row is record
      Text : Span;
      Name : Span;
   end record;

   type Entry_Array is array (1 .. Max_Definitions) of Entry_Row;

   type Call_Row is record
      Name      : Span;
      Arguments : Span;
   end record;

   type Call_Array is array (1 .. Max_Calls) of Call_Row;

   type Storage_Access is access String;

   type Definitions is limited new Ada.Finalization.Limited_Controlled with
   record
      Rows    : Entry_Array := [others => <>];
      Used    : Natural := 0;
      Pool    : Storage_Access := null;
      Filled  : Natural := 0;
   end record;

   --  Release storage owned by the tool-definition collection.
   --  @param Item Tool definitions whose owned text storage is being released.
   overriding procedure Finalize (Item : in out Definitions);

   type Calls is limited new Ada.Finalization.Limited_Controlled with record
      Rows   : Call_Array := [others => <>];
      Used   : Natural := 0;
      Pool   : Storage_Access := null;
      Filled : Natural := 0;
      --  Where the first call read standing loose began, or 0.
      Loose  : Natural := 0;
   end record;

   --  Release storage owned by the parsed tool-call collection.
   --  @param Item Parsed calls whose owned text storage is being released.
   overriding procedure Finalize (Item : in out Calls);

end Model_Runner.Tools;
