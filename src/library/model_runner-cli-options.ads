with Interfaces;

with Model_Runner.Backend;
with Model_Runner.Llama;
with Model_Runner.Numerics;
with Model_Runner.Byte_Sources.Files;
with Model_Runner.Errors;
with Model_Runner.Sampling;
with Model_Runner.Templates;
with Model_Runner.Text;

--  Argument tokenization, parsing and typed command construction.
--
--  Parsing is separated from execution: this package turns an argument vector
--  into a Command value, and nothing downstream ever looks at a raw argument
--  string again. A command that parses is internally consistent, so execution
--  has no option conflicts left to discover.
--
--  Arguments arrive through the Arguments interface rather than from
--  Ada.Command_Line directly, so a test can drive the parser with an exact
--  vector without a process.
--
--  Task safety: parsing is a pure function of the argument vector plus the
--  produced command.
package Model_Runner.CLI.Options is
   --  Argument tokenization, parsing and typed command construction.

   --  Source of the argument vector.
   type Arguments is limited interface;

   --  Number of arguments, excluding the program name.
   --
   --  @param Self Argument source.
   --  @return Argument count.
   function Count (Self : Arguments) return Natural is abstract;

   --  One argument.
   --
   --  @param Self Argument source.
   --  @param Index Position in 1 .. Count.
   --  @return Argument text.
   function Value (Self : Arguments; Index : Positive) return String is abstract;

   --  Arguments taken from the process command line.
   type Process_Arguments is limited new Arguments with null record;

   --  Number of process arguments.
   --
   --  @param Self Argument source.
   --  @return Argument count.
   overriding function Count (Self : Process_Arguments) return Natural;

   --  One process argument.
   --
   --  @param Self Argument source.
   --  @param Index Position in 1 .. Count.
   --  @return Argument text.
   overriding function Value
     (Self : Process_Arguments; Index : Positive) return String;

   --  Commands the program accepts. Command names are never localized.
   --  @enum Command_None No recognized top-level command.
   --  @enum Command_Run Generate text or run an interactive model session.
   --  @enum Command_Embed Produce pooled text embeddings.
   --  @enum Command_Image Generate or edit an image.
   --  @enum Command_Transcribe Transcribe or translate recorded audio.
   --  @enum Command_Inspect Inspect a model container.
   --  @enum Command_Models Manage model files in the local store.
   --  @enum Command_Help Display command help.
   --  @enum Command_Version Display the program version.
   type Command_Kind is
     (Command_None,
      Command_Run,
      Command_Embed,
      Command_Image,
      Command_Transcribe,
      Command_Inspect,
      Command_Models,
      Command_Help,
      Command_Version);

   --  How the positions of a text are reduced to one vector.
   --
   --  Mean averages every position's hidden state, which is what a text's
   --  embedding usually means: every word contributes. Last takes the final
   --  position alone, which is what a model trained to summarize into its
   --  last token wants. Neither is right for every model, so neither is
   --  chosen on a model's behalf.
   --  Cls takes the first position alone, which is what a model trained
   --  with a position that stands for the whole text wants -- bert puts a
   --  marker there and is trained so that what it becomes is the text's
   --  own vector.
   --  @enum Pool_Mean Average the hidden states of all positions.
   --  @enum Pool_Last Use the final position hidden state.
   --  @enum Pool_Cls Use the first classification position hidden state.
   type Pooling_Kind is (Pool_Mean, Pool_Last, Pool_Cls);

   --  The word a caller types for a pooling.
   --
   --  @param Item Pooling to name.
   --  @return Lower-case identifier.
   function Pooling_Word (Item : Pooling_Kind) return String
   is (case Item is
         when Pool_Mean => "mean",
         when Pool_Last => "last",
         when Pool_Cls  => "cls");

   --  The poolings a caller may name, in one line.
   --
   --  @return Comma-separated identifiers, in declaration order.
   function Pooling_Names return String;

   --  Which commands an option belongs to.
   type Command_Set is array (Command_Kind) of Boolean;

   --  How many options the program accepts.
   --
   --  @return The number of entries in the option registry.
   function Option_Count return Natural;

   --  One option's name, with its leading dashes.
   --
   --  @param Index Position, from one.
   --  @return The option name as it is typed.
   function Option_Name (Index : Positive) return String;

   --  The commands that take an option.
   --
   --  @param Index Position, from one.
   --  @return The set of commands it belongs to.
   function Option_Commands (Index : Positive) return Command_Set;

   --  The catalog key suffix that documents an option.
   --
   --  The full key is "help." & command & "." & this, so one option
   --  documented under two commands has a line for each, in each locale.
   --
   --  @param Index Position, from one.
   --  @return The suffix, or an empty string for an option no help lists.
   function Option_Help (Index : Positive) return String;

   --  The word a caller types for a command.
   --
   --  Never localized: it is protocol. A diagnostic naming a translated
   --  command word would tell the reader to type something the parser
   --  refuses.
   --
   --  @param Kind Command to name.
   --  @return The word, or an empty string for no command.
   function Command_Word (Kind : Command_Kind) return String;

   --  The command a word names.
   --
   --  @param Word Word as typed.
   --  @return The command, or Command_None when no command has that word.
   function Command_Of (Word : String) return Command_Kind;

   --  The repacking modes a caller may name, in one line.
   --
   --  @return Comma-separated identifiers, in declaration order.
   function Repack_Names return String;

   --  The cache precisions a caller may name, in one line.
   --
   --  @return Comma-separated identifiers, in declaration order.
   function Cache_Names return String;

   --  The storages a caller may name for the values apart from the keys.
   --
   --  @return Comma-separated identifiers, the two packed ones.
   function Value_Names return String;

   --  The arithmetics a caller may name, in one line.
   --
   --  @return Comma-separated identifiers, in declaration order.
   function Arithmetic_Names return String;

   --  Report whether a command takes an option.
   --
   --  Every option used to be accepted by every command: `inspect m.gguf
   --  --temperature 0.5 --interactive` ran the inspection and said nothing,
   --  and thirty-two options were reachable on a command whose help
   --  documents five. A reader who cannot tell a refusal from an
   --  acceptance cannot tell a typo from a setting.
   --
   --  @param Kind Command being parsed.
   --  @param Name Option name, with its dashes.
   --  @return True when that command takes it.
   function Accepts (Kind : Command_Kind; Name : String) return Boolean;

   --  Whether a command that takes --backend has that backend: transcribe
   --  and image have no reference path, and took the name to mean the
   --  processor's without a word.
   --
   --  @param Kind Command being parsed.
   --  @param Backend Backend named.
   --  @return True when that command runs on it.
   function Has_Backend
     (Kind    : Command_Kind;
      Backend : Model_Runner.Backend.Backend_Kind) return Boolean
   is (not (Kind in Command_Transcribe | Command_Image
            and then Model_Runner.Backend."=" (Backend, Model_Runner.Backend.Backend_Reference)));

   --  Where the prompt comes from.
   --  @enum Prompt_Unset No prompt source was selected.
   --  @enum Prompt_Inline Prompt text was supplied as an argument.
   --  @enum Prompt_File Read the prompt from a named file.
   --  @enum Prompt_Parts Read structured multimodal prompt parts.
   --  @enum Prompt_Standard_Input Read prompt text from standard input.
   --  @enum Prompt_Interactive Collect prompts through an interactive conversation.
   type Prompt_Source is
     (Prompt_Unset,
      Prompt_Inline,
      Prompt_File,
      Prompt_Parts,
      Prompt_Standard_Input,
      Prompt_Interactive);

   --  Terminal styling policy.
   --  @enum Color_Auto Select terminal styling from the detected console capabilities.
   --  @enum Color_Always Explicitly request terminal color.
   --  @enum Color_Never Suppress terminal color.
   type Color_Mode is (Color_Auto, Color_Always, Color_Never);

   --  The name a caller asks for a colour mode by.
   --
   --  Read by the parser and by the message that lists what was expected, so
   --  that neither can offer a mode that is not there. The list used to be
   --  written into the catalog in every locale.
   --
   --  @param Item Mode to name.
   --  @return Lower-case identifier such as "auto".
   function Color_Name (Item : Color_Mode) return String
   is (case Item is
         when Color_Auto   => "auto",
         when Color_Always => "always",
         when Color_Never  => "never");

   --  The colour modes this build accepts, comma-separated.
   --
   --  @return "auto, always, never" and whatever else is added.
   function Color_Names return String;

   --  How much diagnostic output to produce.
   --  @enum Quiet Reduce routine diagnostic and progress output.
   --  @enum Normal Use ordinary diagnostic output.
   --  @enum Verbose Include detailed diagnostic and progress output.
   type Verbosity is (Quiet, Normal, Verbose);

   --  Owned command text released by the command option lifecycle.
   type Text_Access is access String;

   --  How many prompts one command may carry. A caller wanting more than
   --  this is asking for a batch runner, which is a different program.
   Max_Prompts : constant := 16;

   --  The most pictures an edit is drawn beside.
   Max_References : constant := 4;

   --  Bounded prompt text slots carried by one parsed command.
   type Prompt_List is array (1 .. Max_Prompts) of Text_Access;

   --  How many turns of a conversation one command may carry beside its
   --  prompt. A tool loop is a handful of them, and a conversation longer
   --  than this is what --interactive is for.
   Max_Turns : constant := 32;

   --  What a turn beside the prompt is: the model's own previous reply, or
   --  what a tool answered when the reply asked for one -- each as text,
   --  or as a JSON list of parts.
   --  @enum Turn_Assistant A preceding assistant reply supplied as text.
   --  @enum Turn_Tool A preceding tool response supplied as text.
   --  @enum Turn_Assistant_Parts A preceding assistant reply supplied as structured parts.
   --  @enum Turn_Tool_Parts A preceding tool response supplied as structured parts.
   type Turn_Kind is
     (Turn_Assistant, Turn_Tool, Turn_Assistant_Parts, Turn_Tool_Parts);

   --  Role and representation of each retained conversation turn.
   type Turn_Kind_List is array (1 .. Max_Turns) of Turn_Kind;
   --  Owned text or structured-parts payloads of retained conversation turns.
   type Turn_List is array (1 .. Max_Turns) of Text_Access;

   --  How many adapters one command may stack.
   Max_Adapters : constant := 8;

   --  Bounded ordered paths of adapters requested by one command.
   type Adapter_List is
     array (1 .. Max_Adapters) of Model_Runner.Text.Bounded;

   --  Explicit GGUF files carrying tensors beside the backbone, usually a
   --  separately distributed PLE/engram table.
   Max_Auxiliary_Shards : constant := 8;

   --  How many guardrail rules of each kind the agent's approver may carry.
   Max_Guards : constant := 32;

   --  Bounded guardrail rule texts supplied to the agent approver.
   type Guard_List is
     array (1 .. Max_Guards) of Model_Runner.Text.Bounded;

   --  A fully validated command.
   --
   --  Owns the heap text it points at; release it with Release.
   --  @field Kind Selected top-level command after argument validation.
   --  @field Prompt_Kind Source selected for prompt input, or Prompt_Unset before one is chosen.
   --  @field Prompt_Count Number of populated prompt entries, in command-line order.
   --  @field Prompt_Text Owned text of the first prompt; aliases its first prompt entry when present.
   --  @field Prompt_Path File path selected as a prompt source.
   --  @field System_Text Owned system-message text when explicitly supplied.
   --  @field System_Path File path from which to read the system message.
   --  @field Has_System Whether an explicit system-message source was supplied.
   --  @field Turn_Texts Owned text for the ordered assistant and tool turns.
   --  @field Turn_Paths Input file paths for turns whose contents are read from files.
   --  @field Turn_Count Number of populated entries in the parallel turn arrays.
   --  @field Max_Tokens Upper bound on tokens generated for the requested completion.
   --  @field Context_Size Requested context capacity in tokens; zero leaves it to model selection.
   --  @field Deny_Tool_Count Number of leading Deny_Tools entries that restrict tool execution.
   --  @field Deny_Args Substrings that cause matching tool arguments to be refused before execution.
   --  @field Deny_Arg_Count Number of leading Deny_Args entries that are active.
   --  @field Resume Whether the interactive command should resume its saved conversation.
   --  @field Rope_Scale Requested rotary scale override; zero leaves the model's declared value unchanged.
   --  @field Rope_Base Requested rotary frequency-base override; zero leaves the model value unchanged.
   --  @field Yarn_Original Requested YaRN original context length; zero leaves it unspecified.
   --  @field Yarn_Attention Requested YaRN attention-factor override; zero leaves it unspecified.
   --  @field Yarn_Beta_Fast Requested YaRN fast-band correction; zero leaves it unspecified.
   --  @field Yarn_Beta_Slow Requested YaRN slow-band correction; zero leaves it unspecified.
   --  @field Sampling Parsed token-sampling configuration before model-specific defaults are applied.
   --  @field Seed Requested random sampling seed, meaningful when Has_Seed is true.
   --  @field Has_Seed Whether the caller explicitly supplied a sampling seed.
   --  @field Image_Width Requested generated image width in pixels.
   --  @field Image_Height Requested generated image height in pixels.
   --  @field Image_Steps Requested denoising step count.
   --  @field Image_Steps_Set Whether the denoising step count was explicitly supplied.
   --  @field Image_Guidance Guidance strength relative to the negative image prompt.
   --  @field Image_Strength Fraction of an initial image to redraw during image-to-image generation.
   --  @field Image_Strength_Set Whether image-to-image redraw strength was explicitly supplied.
   --  @field Image_Ref_Count Number of leading reference-image paths to pass to the text encoder and denoiser.
   --  @field Text_Encoder_Path Separate text-encoder model file used by image generation.
   --  @field VAE_Path Separate variational autoencoder model file used to decode generated images.
   --  @field Stop_Strings Bounded stop strings considered during generation.
   --  @field Stop_Count Number of populated Stop_Strings entries.
   --  @field Stop_Tokens Token identities that terminate generation.
   --  @field Stop_Token_Count Number of populated Stop_Tokens entries.
   --  @field Bias_Amounts Logit adjustments associated with the selected bias-token identities.
   --  @field Bias_Count Number of active token/logit-bias pairs.
   --  @field Context_Keep Number of initial context positions preserved when sliding the context.
   --  @field Speech_Language Spoken language identifier; empty requests language detection.
   --  @field Speech_Device Recording source identifier; empty selects the default microphone.
   --  @field Speech_Max_Seconds Maximum recording duration in seconds.
   --  @field Speech_Max_Seconds_Set Whether the recording duration limit was explicitly supplied.
   --  @field Speech_Keep_Loaded Whether the speech model remains loaded between recordings.
   --  @field Speech_Initial_Prompt Initial text conditioning supplied to speech recognition.
   --  @field Speech_Enabled Whether speech input is enabled when a speech model is configured.
   --  @field Speech_Shortcut Terminal shortcut that starts and stops speech recording.
   --  @field Speech_Timestamps Whether transcription output includes timestamp information.
   --  @field Speech_Translate Whether the speech recognizer translates rather than only transcribes.
   --  @field Speech_Word_Timestamps Whether transcription output requests word-level timestamps.
   --  @field Draft_Tokens Maximum speculative tokens proposed by one draft round.
   --  @field Memory_Limit Total memory limit selected by the command, in bytes.
   --  @field Device_Memory_Set Whether the device memory budget was explicitly supplied.
   --  @field Expert_Cache_Set Whether the device expert-cache reservation was explicitly supplied.
   --  @field Device_Tuning_Set Whether an explicit device tuning policy or profile was supplied.
   --  @field Device_Patience_Set Whether the device operation timeout was explicitly supplied.
   --  @field Device_Index_Set Whether an explicit device index was selected.
   --  @field Mapping Model-file memory-mapping policy.
   --  @field Level Selected command output verbosity.
   --  @field Show_Stats Whether to report generation statistics.
   --  @field Stats_Set Whether the caller explicitly selected the statistics display policy.
   --  @field Color Selected terminal color policy.
   --  @field Paged_Named Whether paged-cache policy was explicitly selected rather than inherited.
   --  @field Save_Session Session output file selected for saving inference state.
   --  @field Adapter_Scales Positional scales for the supplied adapter files.
   --  @field Adapter_Count Number of populated adapter path entries.
   --  @field Scale_Count Number of explicitly supplied adapter scales.
   --  @field Adapter_Runtime Whether adapters remain runtime attachments instead of being merged.
   --  @field Adapter_Mode_Set Whether the adapter execution mode was explicitly supplied.
   --  @field Adapter_Scale Default adapter scale used when no positional override applies.
   --  @field Auxiliary_Shards Explicit auxiliary GGUF paths supplied beside the backbone model.
   --  @field Auxiliary_Count Number of populated auxiliary shard paths.
   --  @field Schema_Path JSON Schema file used to constrain generated output.
   --  @field Grammar_Text Owned inline grammar source used for constrained generation.
   --  @field Grammar_Path File path from which to load a generation grammar.
   --  @field Tools_Path File defining the tools offered to the model.
   --  @field Pooling Requested reduction of token states into an embedding vector.
   --  @field Normalize Whether to normalize the produced embedding vector.
   --  @field Locale Locale selected for presentation and diagnostics.
   --  @field Show_Tensors Whether model inspection includes individual tensor metadata.
   --  @field Validate_Only Whether inspection validates the model without performing inference.
   type Command is record
      Kind : Command_Kind := Command_None;

      --  Model path, exactly as given. Never resolved against a registry.
      Model_Path : Model_Runner.Text.Bounded;

      --  Topic of a help request, or an empty value for the general help.
      Help_Topic : Model_Runner.Text.Bounded;

      Prompt_Kind : Prompt_Source := Prompt_Unset;

      --  The prompts, in the order they were given. Several are several
      --  sequences from one loaded model: the model is read once and each
      --  prompt gets its own context, which is the whole saving.
      --
      --  Prompt_Text is the first of them, kept because most of the program
      --  wants one prompt and should not have to say which.
      Prompts      : Prompt_List := [others => null];
      Prompt_Count : Natural := 0;
      Prompt_Text  : Text_Access := null;
      Prompt_Path : Model_Runner.Text.Bounded;

      --  The prompt as a list of parts, when it is one: the JSON list a
      --  template that reads pictures beside words walks. Its text parts,
      --  run together, are the prompt wherever the prompt is wanted as
      --  text.
      Prompt_Parts_Text : Text_Access := null;

      System_Text : Text_Access := null;
      System_Path : Model_Runner.Text.Bounded;
      Has_System  : Boolean := False;

      --  A developer message, the turn the newest templates read
      --  instructions from after the system turn: gpt-oss writes it as
      --  a turn of its own, Qwen3.6 folds it into the system turn, and a
      --  template that names no such role writes it as a turn under its
      --  own name or refuses it in its author's words.
      Developer_Text : Text_Access := null;

      --  The query a reranker scores each document against, from --query. The
      --  prompt is the document; the two are joined as the model's pair.
      Query_Text : Text_Access := null;

      --  The turns that follow the prompt, in the order they were written.
      --  This is how a single run closes the loop a tool call opens: the
      --  model asks for a tool, the caller runs it and hands the answer
      --  back on the next run, and what it hands back is the conversation
      --  the model saw -- its own reply included, because a reply left out
      --  is a call the model never made.
      --
      --  A turn holds its text or the path to read it from, decided one
      --  turn at a time. The reply's calls are read out of the reply
      --  itself, so a caller pastes back what the model printed rather than
      --  taking it apart first.
      Turn_Kinds : Turn_Kind_List := [others => Turn_Assistant];
      Turn_Texts : Turn_List := [others => null];
      Turn_Paths : Model_Runner.Text.Bounded_List (1 .. Max_Turns) :=
        [others => Model_Runner.Text.Empty];
      Turn_Count : Natural := 0;

      --  Bypass the chat template and tokenize the prompt directly.
      Raw : Boolean := False;

      --  Whether a model that reasons before it answers was asked to. Its
      --  template reads a name for this and asks first whether the name was
      --  given a value at all, so saying nothing is a third answer and not
      --  the same as saying yes: a caller who says nothing leaves the model
      --  to do what it was trained to do.
      Thinking : Model_Runner.Templates.Thinking_Choice :=
        Model_Runner.Templates.Thinking_Unstated;

      --  How much it was asked to reason, where its template takes a level
      --  (--reasoning-effort); unstated leaves it to Thinking.
      Effort : Model_Runner.Templates.Reasoning_Effort :=
        Model_Runner.Templates.Effort_Unstated;

      --  The inference policy a harness resolved for this run, where it
      --  runs an agent as a process of its own (--policy-file): the file
      --  Framework.Inference_Policy.Policy_Beside names.
      Policy_File : Model_Runner.Text.Bounded := Model_Runner.Text.Empty;

      --  Whether the reply is shown without its reasoning: a think block's
      --  text, or a harmony reply's messages before its final one.
      Hide_Reasoning : Boolean := False;

      --  A chat format named on the command line, replacing the model's own.
      --  Empty means the model's template is used.
      Chat_Template : Model_Runner.Text.Bounded;

      --  The path of a template file whose contents replace the model's own,
      --  for a template this build carries no name for. Empty means none was
      --  given; where both this and Chat_Template are, the file is used.
      Chat_Template_Path : Model_Runner.Text.Bounded;

      --  The path of a file whose contents are the system prompt each
      --  sub-agent a delegate spawns is opened with. Empty means the built-in
      --  sub-agent prompt is used.
      Delegate_System_Path : Model_Runner.Text.Bounded;

      Max_Tokens   : Natural := 256;

      --  Whether --max-tokens was given: an agent's reply is allowed more
      --  than a plain run's where it was not.
      Max_Tokens_Set : Boolean := False;
      Context_Size : Natural := 0;

      --  Close the tool loop rather than leaving it open. Without this a run
      --  that is offered tools writes its calls and stops, for the caller to
      --  run and hand back on the next run; with it, the program runs the
      --  built-in tools itself and feeds the answers back until the model
      --  answers or the step budget below runs out. The built-in tools are
      --  all this program can run -- a tool that reaches the world lives in
      --  a caller's own runner, which is a library thing and not a flag.
      Agent : Boolean := False;

      --  Most model turns the agent loop takes before it gives up on a call
      --  it cannot get answered. A task that needs one tool and a reply
      --  takes two.
      Max_Steps : Natural := 8;

      --  How many times a generation that ends in a runtime error is reset
      --  and tried again before the loop gives up. Zero, the default, fails
      --  on the first such error.
      Max_Retries : Natural := 0;

      --  A ceiling on the tokens the agent may generate over the whole loop.
      --  Checked between steps, so the reply in flight finishes; zero, the
      --  default, sets no ceiling.
      Max_Total_Tokens : Natural := 0;

      --  How many of a turn's calls may run at once. One, the default, runs
      --  them one after another; more lets the parallel-safe ones overlap on
      --  that many worker tasks.
      Max_Parallel : Natural := 1;

      --  How deep helpers may go: a helper's helper is depth two. One, the
      --  default, lets the agent make helpers that make none; nought makes
      --  none at all.
      Delegate_Depth : Natural := 1;

      --  Whether to ask before each tool call the agent would run. With it,
      --  the program prints the call and waits on standard input: a line
      --  starting y runs it, n declines it and tells the model, and q or an
      --  end of input stops the loop. Without it every call runs unasked.
      Confirm_Tools : Boolean := False;

      --  Guardrails for an unattended run: tools named here are refused, and
      --  any call whose arguments contain one of the deny strings is refused,
      --  before it runs and with no one asked. A refused call is not fatal --
      --  the model is told and may take another way -- so the run goes on
      --  within the fence rather than stopping. Empty lists fence nothing.
      Deny_Tools      : Guard_List := [others => Model_Runner.Text.Empty];
      Deny_Tool_Count : Natural := 0;
      Deny_Args       : Guard_List := [others => Model_Runner.Text.Empty];
      Deny_Arg_Count  : Natural := 0;

      --  Whether to compact the conversation and carry on when it grows too
      --  large to render, rather than stopping. The oldest turns are dropped,
      --  keeping the system message, the task, and the most recent turns.
      Compact : Boolean := False;

      --  Take up a kept conversation in the session: the latest
      --  (--continue), or one chosen from those kept (--resume).
      Continue_Last : Boolean := False;
      Resume        : Boolean := False;

      --  Write each prompt's reply as one JSON object on standard output,
      --  for a program to read, in place of the text as it comes.
      Output_Json : Boolean := False;

      --  A model to embed with for the agent's retrieve tool, so it ranks a
      --  folder's passages by meaning. Empty means retrieve embeds with the
      --  model being run, or, if that is set aside, ranks by words alone. A
      --  model trained to embed ranks better than a generation model asked
      --  to.
      Embed_Model_Path : Model_Runner.Text.Bounded := Model_Runner.Text.Empty;

      --  A file to keep the agent's memory in, so what memory_put writes
      --  outlives the run and a later run reads it back. Empty means memory
      --  lives only for the run.
      Memory_File_Path : Model_Runner.Text.Bounded := Model_Runner.Text.Empty;

      --  A file to write a machine-readable trace of the agent run to -- its
      --  calls and their results in order, with timings and the final tally,
      --  as JSON. Empty writes none.
      Trace_File_Path : Model_Runner.Text.Bounded := Model_Runner.Text.Empty;

      --  A file the agent run checkpoints its conversation to at the end and
      --  resumes from at the start: when it already holds a conversation, the
      --  run continues that one rather than starting from the prompt, so a run
      --  stopped at a limit can be taken up again. Empty checkpoints nothing.
      Checkpoint_File_Path : Model_Runner.Text.Bounded :=
        Model_Runner.Text.Empty;

      --  What the caller asks of the rotation, over what the file states.
      --
      --  A model is trained at one context length and its rotation is
      --  written for that length; stretching it is what lets the model be
      --  run past that length, and the engine has done it since it first
      --  read a file that asked for it. These are the same numbers, asked
      --  for here instead -- so a model whose author did not write them can
      --  still be stretched by whoever runs it.
      --
      --  Empty and zero mean unasked, which is what every command that does
      --  not name them means: the file decides, as it always did.
      Rope_Scaling   : Model_Runner.Text.Bounded := Model_Runner.Text.Empty;
      Rope_Scale     : Model_Runner.Numerics.Real := 0.0;
      Rope_Base      : Model_Runner.Numerics.Real := 0.0;
      Yarn_Original  : Natural := 0;
      Yarn_Attention : Model_Runner.Numerics.Real := 0.0;
      Yarn_Beta_Fast : Model_Runner.Numerics.Real := 0.0;
      Yarn_Beta_Slow : Model_Runner.Numerics.Real := 0.0;

      --  The engine's cap, for the reason written above Generation's own
      --  default: it is what measured fastest on both backends, and on the
      --  device by nearly a factor of two.
      Batch_Size   : Natural := 512;

      --  Worker count for matrix-vector products. Zero means "choose from the
      --  processor count"; one means serial execution on the calling task.
      Threads      : Natural := 0;

      --  Which backend evaluates the model. There is one, and naming it is
      --  still worth doing: a name this build does not have is refused by
      --  name rather than running somewhere the caller did not ask for.
      Backend      : Model_Runner.Backend.Backend_Kind :=
        Model_Runner.Backend.Backend_CPU;

      --  Whether --backend was given. Unnamed, a run takes the device where
      --  one opens and the model fits what it holds, and the processor
      --  otherwise: the device reads a prompt seven to forty times faster
      --  and generates up to eight times faster on the models this was
      --  measured on, and a model larger than it holds runs faster on the
      --  processor. Named, the named backend runs, as it always did.
      Backend_Set  : Boolean := False;

      Sampling : Model_Runner.Sampling.Configuration;

      --  The sampling settings named on the command line: those a model
      --  file's own settings do not replace.
      Sampling_Given : Model_Runner.Sampling.Key_Set := Model_Runner.Sampling.No_Keys;

      Seed     : Interfaces.Unsigned_64 := 0;
      Has_Seed : Boolean := False;

      --  image: the picture's file, its size in pixels, the denoiser's
      --  steps, and the text encoder and VAE beside the denoiser.
      Image_Out          : Model_Runner.Text.Bounded := Model_Runner.Text.Empty;
      Image_Width        : Positive := 1024;
      Image_Height       : Positive := 1024;
      Image_Steps        : Positive := 40;
      --  How many pictures, each from the seed after the one before's.
      Image_Count        : Positive := 1;
      Image_Steps_Set    : Boolean := False;
      --  The distilled denoiser and its eight fixed levels.
      Image_Turbo        : Boolean := False;
      --  Guidance: what the picture is not to be, and how far from it the
      --  step leans; one leans nowhere and costs no second pass.
      Image_Negative     : Model_Runner.Text.Bounded := Model_Runner.Text.Empty;
      Image_Guidance     : Model_Runner.Numerics.Real := 1.0;
      --  Whether --size was given: a picture drawn from another takes that
      --  one's size unless it was.
      Picture_Size_Set     : Boolean := False;
      --  A picture drawn from another: its file, and how much of it is
      --  drawn anew -- 0.75 unless said, the reference's.
      Image_Init         : Model_Runner.Text.Bounded := Model_Runner.Text.Empty;
      Image_Strength     : Model_Runner.Numerics.Real := 0.75;
      Image_Strength_Set : Boolean := False;
      --  The pictures an edit is drawn beside, in order, each seen by the
      --  text encoder through --mmproj and laid in the denoiser's prefix.
      Image_Refs         : Model_Runner.Text.Bounded_List (1 .. Max_References) :=
        [others => Model_Runner.Text.Empty];
      Image_Ref_Count    : Natural := 0;
      Text_Encoder_Path  : Model_Runner.Text.Bounded := Model_Runner.Text.Empty;
      VAE_Path           : Model_Runner.Text.Bounded := Model_Runner.Text.Empty;

      Stop_Strings : Model_Runner.Text.Bounded_List (1 .. 16) :=
        [others => Model_Runner.Text.Empty];
      Stop_Count   : Natural := 0;

      Stop_Tokens      : Model_Runner.Text.Number_List (1 .. 64) :=
        [others => 0];
      Stop_Token_Count : Natural := 0;

      --  Per-token additions to the logits, as TOKEN=AMOUNT pairs. A short
      --  list because that is what the option is for: nudging a handful of
      --  tokens up or down, not carrying a second copy of the vocabulary.
      Bias_Tokens  : Model_Runner.Text.Number_List (1 .. 64) := [others => 0];
      Bias_Amounts : Model_Runner.Numerics.Real_List (1 .. 64) :=
        [others => 0.0];
      Bias_Count   : Natural := 0;

      --  How many alternatives to report for each generated token, or zero
      --  for none.
      Logprobs : Natural := 0;

      --  A file to write each token's report into as a line of JSON, or
      --  empty for none. Given without --logprobs, twenty alternatives.
      Logprobs_Path : Model_Runner.Text.Bounded;

      --  How many of the oldest positions to drop when the context fills,
      --  and how many at the front to keep when that happens.
      Context_Shift : Natural := 0;
      Context_Keep  : Natural := 1;

      --  A smaller model to propose tokens for the real one to check, and
      --  how many it may propose at a time.
      Draft_Path   : Model_Runner.Text.Bounded := Model_Runner.Text.Empty;

      --  The vision projector a picture in --prompt-parts is read with:
      --  the model's second file, holding the image encoder and the map
      --  into the text model's width.
      Projector_Path : Model_Runner.Text.Bounded := Model_Runner.Text.Empty;

      --  Pan and scan: show a wide or tall picture whole and then in
      --  crops along its longer side, as the reference processor can.
      Pan_And_Scan : Boolean := False;

      --  Speech input: the Whisper file, the language spoken ("" to detect
      --  it), the microphone's source ("" for the default), the longest
      --  recording, whether the model stays read between recordings, text
      --  to prompt it with, whether speech is on where a model is named,
      --  the key that starts and stops a recording, and whether a
      --  transcript is shown with its times.
      Speech_Model_Path     : Model_Runner.Text.Bounded := Model_Runner.Text.Empty;
      Speech_Language       : Model_Runner.Text.Bounded := Model_Runner.Text.Empty;
      Speech_Device         : Model_Runner.Text.Bounded := Model_Runner.Text.Empty;
      Speech_Max_Seconds    : Natural := 120;
      Speech_Max_Seconds_Set : Boolean := False;
      Speech_Keep_Loaded    : Boolean := True;
      Speech_Initial_Prompt : Model_Runner.Text.Bounded := Model_Runner.Text.Empty;
      Speech_Enabled        : Boolean := True;
      Speech_Shortcut       : Character := Character'Val (7);
      Speech_Timestamps     : Boolean := False;
      Speech_Translate      : Boolean := False;
      Speech_Word_Timestamps : Boolean := False;
      --  Read the language off the window as it is decoded, not by an
      --  encode of its own over the padded spectrogram (Options.
      --  Detect_From_Window): one encode a short recording rather than two.
      Speech_Detect_From_Window : Boolean := False;

      --  The recording transcribe hears.
      Audio_Path            : Model_Runner.Text.Bounded := Model_Runner.Text.Empty;
      Draft_Tokens : Natural := 4;

      --  Or propose them out of the context, with no model at all: what
      --  followed the last two tokens the last time they occurred.
      Draft_Lookup : Boolean := False;
      --  Private hashed 24-token matches, with 48 .. 64-token drafts.
      Draft_Ngram : Boolean := False;

      --  Whether the caller named the count. A count without a draft model
      --  is an option that cannot do anything, and saying so beats leaving
      --  it to be discovered.
      Draft_Tokens_Set : Boolean := False;
      --  Automatic policy with timed Qwen4 next-block lengths enabled.
      Adaptive_Draft : Boolean := False;
      Loop_Retry : Boolean := False;

      --  Whether --arith was named, so that a model whose family is known
      --  to want another arithmetic than the default gets it only when the
      --  caller said nothing.
      Arithmetic_Set : Boolean := False;

      Memory_Limit : Interfaces.Unsigned_64 := 0;

      --  Bytes of device memory the model's matrices may take, and whether
      --  the caller said so. Zero and False leave the choice to the device:
      --  a share of the heap it reports, and a refusal for a model larger
      --  than that share. A caller who names a number has been told what
      --  the device has and means it, so the refusal becomes a note and the
      --  run goes ahead with whatever giving-back that implies.
      Device_Memory     : Interfaces.Unsigned_64 := 0;
      Device_Memory_Set : Boolean := False;

      --  Bytes withheld from a partially held mixture for individually
      --  retained experts. Zero disables physical expert admission.
      Expert_Cache     : Interfaces.Unsigned_64 := 0;
      Expert_Cache_Set : Boolean := False;

      --  Zero bytes of the device's own memory, which means the weights are
      --  read where they lie rather than copied anywhere.
      Device_Share      : Boolean := False;

      --  Empty selects the exact automatic profile, "none" disables launch
      --  tuning, and every other value is an explicit profile path.
      Device_Tuning     : Model_Runner.Text.Bounded := Model_Runner.Text.Empty;
      Device_Tuning_Set : Boolean := False;

      --  How long to wait for one product before giving up on the device,
      --  in seconds. The default is a minute, which is far longer than any
      --  product on any machine this has run on and is a bound rather than
      --  a wait: a device that has stopped answering gives the caller back
      --  its thread instead of keeping it forever.
      --
      --  Said on the command line because the bound is a guess about
      --  hardware, and a guess about hardware is exactly what a caller with
      --  different hardware needs to be able to correct. A model wide
      --  enough, on a device slow enough, can take longer than a minute for
      --  one product, and before this that caller had no way to say so.
      --
      --  How often the wait asks whether the caller wants to stop is not
      --  said here and stays at twenty milliseconds. That is a
      --  responsiveness number rather than a hardware one -- it decides how
      --  quickly a Ctrl-C is noticed, and no person notices the difference
      --  between twenty milliseconds and five.
      Device_Patience     : Duration := 60.0;
      Device_Patience_Set : Boolean := False;

      --  Which of the host's devices to compute on, counting from one in the
      --  order `inspect` lists them. A machine with one device has nothing
      --  to choose and the default chooses it; a machine with an integrated
      --  device beside a discrete one has a reason to say which, and before
      --  this there was no way to.
      Device_Index        : Positive := 1;
      Device_Index_Set    : Boolean := False;
      Mapping      : Model_Runner.Byte_Sources.Files.Mapping_Policy :=
        Model_Runner.Byte_Sources.Files.Mapping_Automatic;

      Level      : Verbosity := Normal;
      Show_Stats : Boolean := False;
      Stats_Set  : Boolean := False;
      Color      : Color_Mode := Color_Auto;

      --  What to decode the weight matrices into at load, if anything.
      Repack     : Model_Runner.Llama.Repack_Mode :=
        Model_Runner.Llama.No_Repack;

      --  Whether --repack was given at all: "none" said outright is not
      --  the absence of a choice, and a run that was told none keeps the
      --  file's layout rather than taking the processor's default.
      Repack_Asked : Boolean := False;

      --  How the session stores what it has committed. The default is q4t:
      --  Q4-sized storage whose transformed keys retain substantially more
      --  of the exact cache's answer than ordinary Q4. A model whose head
      --  width cannot be divided into its groups falls back to binary16.
      --  An explicitly named q4t remains strict and is refused instead.
      Cache      : Model_Runner.Llama.Cache_Precision :=
        Model_Runner.Llama.Transformed_Fourth;

      --  Whether --kv-cache was named. Silence permits the q4t default's
      --  compatibility fallback; a named storage is always honoured or
      --  refused, never silently changed.
      Cache_Asked : Boolean := False;

      --  --kv-cache fit: the halved cache where the context fits on the
      --  device beside a dense model's matrices, and the byte cache where
      --  only that does -- a longer context on the device rather than part
      --  of the model on the processor. Lossy, so asked for, never taken.
      Cache_Fit  : Boolean := False;

      --  How the values are stored where that differs from the keys: one
      --  of the packed storages beside a packed --kv-cache, since attention
      --  reads the values through a weighted sum that averages their
      --  roundings and the keys through a dot product that does not.
      Values     : Model_Runner.Llama.Value_Precision :=
        Model_Runner.Llama.Same_As_Keys;

      --  Whether the device's cache is dealt in pages -- a context paying
      --  for the positions it fills rather than a block its whole width.
      --  On for the device by default: a paged cache attends whole on the
      --  device, bit for bit and at a block's speed, so its saved memory
      --  costs nothing where the context is partly filled. --paged and
      --  --no-paged override, and Paged_Named tells a choice from silence.
      Paged       : Boolean := False;
      Paged_Named : Boolean := False;

      --  The models command with 'remove': the model named by the operand
      --  after it is deleted rather than the directory listed.
      Models_Remove : Boolean := False;

      --  Do not reuse or write the prefill cache for this run.
      No_Cache : Boolean := False;

      --  How a matrix product multiplies. Quantized, because it is twice
      --  the speed for a bound the conformance sweep states and holds, and
      --  because a default nobody selects is a path nobody exercises.
      --  --arith f32 is the other one and the reference backend is neither.
      Arithmetic : Model_Runner.Llama.Arithmetic_Mode :=
        Model_Runner.Llama.Integer_Activations;

      --  How an embedding reduces the positions of its text, and whether
      --  the result is scaled to unit length. Unit length is the default
      --  because the usual thing to do with two embeddings is compare their
      --  directions, and a comparison of directions is a dot product only
      --  when both have length one.
      --  A grammar the generated text must obey, as text or as a path to a
      --  file holding it. Empty for neither, and naming both is a usage
      --  error rather than a precedence rule nobody would remember.
      --  A low-rank adapter to merge into the weights before generating,
      --  and what to scale its difference by. An adapter needs the weights
      --  as binary32, so naming one selects that repacking when the caller
      --  named none, and naming brain floats beside it is a usage error
      --  rather than a quiet rounding of every merged weight.
      --  A saved session to fill the cache from before the prompt is read,
      --  and one to write it to when the run is done. Either may be given
      --  without the other: reading a document once and saving it, then
      --  asking about it many times, is the shape this is for.
      Load_Session : Model_Runner.Text.Bounded;
      Save_Session : Model_Runner.Text.Bounded;

      --  The adapters, in the order they were given, and what to multiply
      --  each one's difference by. They are merged in that order, which is
      --  the order they were trained to be applied in; a merge is an
      --  addition, so a later one does not undo an earlier one -- and a
      --  scale of minus one does exactly that, which is how an adapter comes
      --  off again.
      Adapters       : Adapter_List := [others => Model_Runner.Text.Empty];
      Adapter_Scales : Model_Runner.Numerics.Real_List (1 .. Max_Adapters) :=
        [others => 1.0];
      Adapter_Count  : Natural := 0;
      Scale_Count    : Natural := 0;
      Adapter_Runtime : Boolean := False;
      Adapter_Mode_Set : Boolean := False;

      --  The first of them, kept because the parts of the program that ask
      --  whether there is an adapter at all should not have to count.
      Adapter_Path  : Model_Runner.Text.Bounded;
      Adapter_Scale : Model_Runner.Numerics.Real := 1.0;

      Auxiliary_Shards : Model_Runner.Text.Bounded_List
        (1 .. Max_Auxiliary_Shards) := [others => Model_Runner.Text.Empty];
      Auxiliary_Count : Natural := 0;

      --  A JSON schema, which becomes a grammar before anything is
      --  generated. Held apart from the grammar so that a caller naming both
      --  is refused rather than silently given one of them.
      Schema_Text : Text_Access := null;
      Schema_Path : Model_Runner.Text.Bounded;

      Grammar_Text : Text_Access := null;
      Grammar_Path : Model_Runner.Text.Bounded;

      --  The tools offered to the model, as JSON, and the file they may be
      --  read from instead. A caller naming both has written the offer
      --  twice and is refused rather than given one of them.
      Tools_Text : Text_Access := null;
      Tools_Path : Model_Runner.Text.Bounded;

      --  A program the agent loop runs a tool through, instead of the
      --  built-in tools. With it, a call the model makes is handed to the
      --  program as its two arguments -- the function name and the arguments
      --  as JSON -- and what the program prints is the tool's answer. The
      --  tools offered come from --tools or --tools-file, so the model is
      --  told what the program can do; this only says how to run it. Empty
      --  means the agent uses its built-in tools.
      Tool_Command : Text_Access := null;

      Pooling    : Pooling_Kind := Pool_Mean;

      --  Whether the caller named one. A model may state which pooling it
      --  was trained for, and a caller who named none takes that; one who
      --  named one takes their own, whatever the file says. Without this
      --  the two cases are the same value and the file would override a
      --  caller who typed the default.
      Pooling_Named : Boolean := False;
      Normalize  : Boolean := True;
      --  Which norm, where it is: two the Euclidean length, nought the
      --  largest magnitude scaled to sixteen-bit integers, any other p the
      --  p-norm (--normalize).
      Norm_Power : Natural := 2;

      --  Embed the first positions the model reads where the text is
      --  longer, rather than refuse it.
      Truncate   : Boolean := False;
      Locale     : Model_Runner.Text.Bounded;

      --  Inspect modes.
      Show_Metadata : Boolean := False;
      Show_Tensors  : Boolean := False;
      Validate_Only : Boolean := False;
   end record;

   --  What a run on a model samples with: the settings named on the
   --  command line, and the model file's own for each that was not, as
   --  llama.cpp takes them. One rule for run, an interactive turn and a
   --  /work agent's. Where what the two make together is not a setting the
   --  sampler takes, what was named stands alone: a file's settings never
   --  make a run fail that would have run without them.
   --
   --  @param Item The parsed command.
   --  @param Prepared The model.
   --  @return The configuration to sample with.
   function Sampling_For
     (Item : Command; Prepared : Model_Runner.Llama.Model) return Model_Runner.Sampling.Configuration;

   --  The tokens a turn of a conversation may write when --max-tokens
   --  names none: a reasoning model thinks before it answers, and at the
   --  plain run's 256 it was cut off mid-thought -- so up to 4096, or a
   --  quarter of the context where that is less, 1024 at least, and 1024
   --  where thinking is turned off -- and never more than half the context,
   --  which a reply of a thousand tokens in a context of five hundred had
   --  refused every turn for. What --max-tokens names, where it names
   --  something. One rule for an interactive turn, a /work agent's and run's
   --  agent, and for the room a context keeps for a reply.
   --
   --  @param Item The parsed command.
   --  @param Capacity Positions the session holds.
   --  @return The reply's token limit.
   function Reply_Tokens (Item : Command; Capacity : Natural) return Natural
   is (if Item.Max_Tokens_Set then Item.Max_Tokens
       else Natural'Max
              (1,
               Natural'Min
                 (Capacity / 2,
                  (if Model_Runner.Templates."="
                        (Item.Thinking, Model_Runner.Templates.Thinking_Off)
                   then 1024
                   else Natural'Max (1024, Natural'Min (4096, Capacity / 4))))));

   --  The longest reply `run` writes for a prompt where --max-tokens names
   --  none: long enough for an answer and the reasoning before it, and a
   --  bound where nobody may be watching to stop a reply that never ends.
   Run_Reply_Default : constant := 4096;

   --  The reply's limit for `run` with a prompt: --max-tokens, or the
   --  default, which the context's end may cut shorter (Fill_Context).
   --
   --  @param Item The parsed command.
   --  @return The reply's token limit.
   function Run_Reply_Tokens (Item : Command) return Natural
   is (if Item.Max_Tokens_Set then Item.Max_Tokens else Run_Reply_Default);

   --  Release the heap text a command owns. Idempotent.
   --
   --  @param Item Command to release.
   procedure Release (Item : in out Command);

   --  Parse an argument vector into a command.
   --
   --  @param Source Argument vector.
   --  @param Result Typed command; released first.
   --  @param Status Success or a CLI diagnostic naming the offending option.
   procedure Parse
     (Source : Arguments'Class;
      Result : in out Command;
      Status : out Model_Runner.Errors.Error_Info);

   --  Look for --locale before full parsing.
   --
   --  Locale has to be resolved before any diagnostic can be rendered, so a
   --  narrow scan runs first. It reads only the option it is looking for and
   --  reports nothing: a malformed --locale is diagnosed by the full parse.
   --
   --  @param Source Argument vector.
   --  @return Requested locale, or an empty string.
   function Preliminary_Locale (Source : Arguments'Class) return String;

   --  Look for --color before full parsing, for the same reason.
   --
   --  @param Source Argument vector.
   --  @param Found True when the option was present and well formed.
   --  @return Requested mode; Color_Auto when not found.
   function Preliminary_Color
     (Source : Arguments'Class;
      Found  : out Boolean) return Color_Mode;

end Model_Runner.CLI.Options;
