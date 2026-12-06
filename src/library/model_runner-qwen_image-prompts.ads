with Model_Runner.Backend.CPU;
with Model_Runner.Errors;
with Model_Runner.Llama;
with Model_Runner.Tensors;
with Model_Runner.Tokenizer;
with Model_Runner.Images;
with Model_Runner.Vision;

--  The rows Qwen-Image 2.1's denoiser reads a prompt as: Qwen3-VL's state
--  of every token of it after the last layer, before the final norm
--  (docs/plan-image-generation.md, step 2).
--
--  The prompt is written into a raw template, not the chat template, and
--  the system turn's tokens -- counted by tokenizing that turn alone, as
--  the reference does -- are read and then dropped: they shape what
--  follows them, and the denoiser is given only what follows.
--
--  Task safety: one call at a time a model, which it opens a session of.
package Model_Runner.Qwen_Image.Prompts is
   --  The rows Qwen-Image 2.1's denoiser reads a prompt as: Qwen3-VL's state
   --  of every token of it after the last layer, before the final norm
   --  (docs/plan-image-generation.md, step 2).

   --  What comes before the prompt, the system turn and the user's opening.
   System_Turn : constant String :=
     "<|im_start|>system" & ASCII.LF & "Comprehend and analyze the provided prompt.<|im_end|>" & ASCII.LF;

   --  The template the encoder reads.
   --
   --  @param Prompt what the picture is to be
   --  @return the prompt within its turns, the assistant's opened
   function Template (Prompt : String) return String
   is (System_Turn & "<|im_start|>user" & ASCII.LF & Prompt & "<|im_end|>" & ASCII.LF
       & "<|im_start|>assistant" & ASCII.LF);

   --  The longest prompt read, in tokens.
   Max_Tokens : constant := 4_096;

   --  Encode a prompt.
   --
   --  @param Encoder the text encoder, prepared
   --  @param Prompt what the picture is to be
   --  @param Rows the rows, Count of them, each the encoder's width, the
   --    system turn's dropped; null on failure
   --  @param Count how many
   --  @param Status success, or why not: the tokenizer's refusal, a prompt
   --    past Max_Tokens (Tokenizer_Input_Too_Long), or the session's
   --  @param Workers the pool the encoder's products are shared across;
   --    null reads the prompt on this task alone, eight times slower on
   --    eight cores
   procedure Encode
     (Encoder : in out Model_Runner.Llama.Model'Class;
      Prompt  : String;
      Rows    : out Model_Runner.Tensors.Real_Array_Access;
      Count   : out Natural;
      Status  : out Model_Runner.Errors.Error_Info;
      Workers : Model_Runner.Backend.CPU.Pool_Reference := null);

   --  The pictures an edit is drawn beside, as the encoder sees them: each
   --  already its size for the VAE, every side a multiple of thirty-two.
   type Picture_List is array (Positive range <>) of Model_Runner.Images.Raster;

   --  Each kept row's slot, as the denoiser reads them.
   type Slots_Access is access Model_Runner.Qwen_Image.Slot_List;

   --  The template with pictures, as the reference writes it: after the
   --  user's opening, each picture as <imageN><|vision_start|>, a vision
   --  row's worth of <|image_pad|> each, <|vision_end|>, a space between
   --  two; then the prompt, or a space where there is none.
   --
   --  @param Prompt what the picture is to be
   --  @param Counts each picture's vision rows
   --  @return the template
   function Template_With (Prompt : String; Counts : Model_Runner.Qwen_Image.Slot_List) return String;

   --  Encode a prompt beside pictures: each picture through the vision
   --  tower at its own size, composited on white, its rows -- the deepstack
   --  beside them -- standing in for its <|image_pad|> tokens, placed by
   --  its row and column as Qwen3-VL places a picture; the rows of every
   --  token after the system turn kept, and each kept row's slot: nought
   --  for the text, N for picture N's.
   --
   --  @param Encoder the text encoder, prepared
   --  @param Eyes the vision tower, open
   --  @param Prompt what the picture is to be
   --  @param Pictures the pictures, in order
   --  @param Rows the rows, Count of them, each the encoder's width
   --  @param Count how many
   --  @param Slots each row's slot
   --  @param Status success, Tensor_Shape_Mismatch where a picture's sides
   --    are not multiples of thirty-two, or the tower's or the session's
   --    refusal
   --  @param Workers the pool, or null
   procedure Encode_With_Pictures
     (Encoder  : in out Model_Runner.Llama.Model'Class;
      Eyes     : in out Model_Runner.Vision.Encoder;
      Prompt   : String;
      Pictures : Picture_List;
      Rows     : out Model_Runner.Tensors.Real_Array_Access;
      Count    : out Natural;
      Slots    : out Slots_Access;
      Status   : out Model_Runner.Errors.Error_Info;
      Workers  : Model_Runner.Backend.CPU.Pool_Reference := null);

   --  Encode's reading, once the template is tokens: every token read,
   --  in as many batches as the encoder takes, and the rows of those
   --  after the first Dropped kept.
   --
   --  @param Encoder the text encoder, prepared
   --  @param Tokens the template's tokens
   --  @param Dropped how many of them the system turn is, read and not kept
   --  @param Rows Tokens'Length - Dropped rows, each the encoder's width;
   --    null on failure
   --  @param Status success, or the session's refusal
   --  @param Workers the pool the encoder's products are shared across;
   --    null reads the prompt on this task alone, eight times slower on
   --    eight cores
   --  @param Given rows standing in for a token's positions -- a picture's
   --    -- the first of them First for each batch worked out here
   procedure Rows_Of
     (Encoder : in out Model_Runner.Llama.Model'Class;
      Tokens  : Model_Runner.Tokenizer.Token_Array;
      Dropped : Natural;
      Rows    : out Model_Runner.Tensors.Real_Array_Access;
      Status  : out Model_Runner.Errors.Error_Info;
      Workers : Model_Runner.Backend.CPU.Pool_Reference := null;
      Given   : Model_Runner.Llama.Given_Rows := Model_Runner.Llama.No_Given_Rows);

   --  The rows a prompt was read as, kept on disk under a key that says
   --  everything they depend on -- the encoder file as it is, the program's
   --  build, the backend, the template and the prompt -- so that a picture
   --  drawn again from the same prompt need not read the encoder again.
   --  The key is written whole into the file and compared on reading, so
   --  two keys that hash alike cannot be confused.
   --
   --  @param Key What the rows depend on.
   --  @param Rows The rows kept, each Width values; null where none are.
   --  @param Count How many.
   procedure Find_Kept
     (Key   : String;
      Rows  : out Model_Runner.Tensors.Real_Array_Access;
      Count : out Natural);

   --  Keep a prompt's rows under Key, the cache trimmed after to
   --  Platform.Prompt_Cache_Most; nothing is kept where the cache cannot
   --  be written, and nothing is said.
   --
   --  @param Key What the rows depend on.
   --  @param Rows The rows, Count of them.
   --  @param Count How many.
   procedure Keep
     (Key   : String;
      Rows  : Model_Runner.Tensors.Real_Array;
      Count : Natural);

end Model_Runner.Qwen_Image.Prompts;
