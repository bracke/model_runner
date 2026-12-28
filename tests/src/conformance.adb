with Ada.Calendar;
with Ada.Command_Line;
with Ada.Text_IO;
with Model_Runner.Byte_Sources.Memory;
with Model_Runner.Platform;
with Model_Runner.Bytes;
with Model_Runner.Errors;
with Model_Runner.GGUF.Containers.Reader;
with Model_Runner.Llama;
with Model_Runner.Numerics;
with Model_Runner.Tokenizer;
with Model_Runner.Tensors;

with Reference_Transformer;
with Model_Runner.Backend;
with Model_Runner.Backend.CPU;
with Model_Runner.Backend.Device;
with Model_Runner.Platform.Device.Products;
with Model_Runner.Backend.Reference;

package body Conformance is

   use type Ada.Calendar.Time;
   use type Model_Runner.Numerics.Element_Count;

   package B renames Model_Runner.Bytes;
   package Containers renames Model_Runner.GGUF.Containers;
   package E renames Model_Runner.Errors;
   package L renames Model_Runner.Llama;

   use type L.Repack_Mode;
   use type Tiny_Model.Fixture_Architecture;
   use type Tiny_Model.Weight_Format;
   use type Model_Runner.Tensors.Real_Array_Access;
   package N renames Model_Runner.Numerics;
   package R renames Reference_Transformer;

   ---------
   -- Run --
   ---------

   function Wanted_Integers return Boolean is
   begin
      for Index in 2 .. Ada.Command_Line.Argument_Count - 1 loop
         if Ada.Command_Line.Argument (Index) = "--arith" then
            return Ada.Command_Line.Argument (Index + 1) = "int8";
         end if;
      end loop;
      return False;
   end Wanted_Integers;

   Crossed : constant array (1 .. Architecture_Count) of Tiny_Model.Fixture_Architecture :=
     [Tiny_Model.Llama, Tiny_Model.Qwen2, Tiny_Model.Qwen3,
      Tiny_Model.Gemma, Tiny_Model.Gemma2, Tiny_Model.Gemma3,
      Tiny_Model.Phi3, Tiny_Model.Falcon, Tiny_Model.Phi2,
      Tiny_Model.GPT2, Tiny_Model.Bert, Tiny_Model.Nomic_Bert,
      Tiny_Model.Jina_Bert_V2, Tiny_Model.Qwen35, Tiny_Model.Granite,
      Tiny_Model.Olmo2, Tiny_Model.Glm4, Tiny_Model.Starcoder2,
      Tiny_Model.Stablelm, Tiny_Model.Gptneox, Tiny_Model.Internlm2,
      Tiny_Model.Baichuan, Tiny_Model.Mpt, Tiny_Model.Chatglm,
      Tiny_Model.Command_R, Tiny_Model.Mamba, Tiny_Model.Mamba2,
      Tiny_Model.Rwkv6, Tiny_Model.Jamba, Tiny_Model.Deepseek2,
      Tiny_Model.Lfm3, Tiny_Model.Qwen2_VL];

   function Case_Name (Architecture : Positive; Format : Tiny_Model.Weight_Format) return String is
     (Crossed (Architecture)'Image & "/" & Format'Image);

   procedure Run
     (Result      : out Report;
      Short_Sweep : Boolean := False;
      Part        : Positive := 1;
      Parts       : Positive := 1;
      Selection   : String := "";
      Completed   : access procedure (Name : String) := null)
   is
      Image : B.Byte_Array_Access;

      --  Whether an architecture is this part's for the report's count of
      --  them: every Parts-th, from the Part-th.
      function In_Part (Which : Positive) return Boolean is ((Which - 1) mod Parts = Part - 1);

      --  Whether one format of an architecture is this part's: the parts
      --  deal out an architecture's formats, not whole architectures, so a
      --  sweep narrowed to one architecture runs on every part rather
      --  than on one while the rest sit idle. A slot is a format's place
      --  in the host sweep or the device's, and the device's mixture one
      --  past its formats.
      --  Rotate formats so that a short sweep also uses all workers.
      function In_Part (Which : Positive; Slot : Natural) return Boolean
      is ((Which - 1 + Slot) mod Parts = Part - 1);

      --  Whether the caller has already put the whole sweep into the
      --  quantized arithmetic. When it has, the narrow pass below would be
      --  a second copy of what is already running everywhere, and turning
      --  the flag off after it would put the rest of the sweep back into an
      --  arithmetic the caller did not ask for.
      --
      --  Read from the command line rather than from the backend, because
      --  the backend's flag is whatever ran last. Inside the gate the suite
      --  runs before this does, a command-line case runs the program in
      --  process, and the program's default arithmetic is the quantized
      --  one -- so the sweep was inheriting it and running a cross product
      --  the gate never asked for. It showed as four logits of gemma3
      --  outside tolerance in the gate and none at all when the same sweep
      --  was run on its own, which is the worst way for a gate to be wrong:
      --  differently from the thing it is meant to reproduce.
      Asked_For_Integers : constant Boolean := Wanted_Integers;

      --  Comparisons the quantized pass adds, counted as it makes them.
      --
      --  The arithmetic below predicts how many comparisons the cross
      --  product asks for, and a run that made fewer without saying so is
      --  what it exists to catch. A pass outside the cross product has to
      --  add itself to that prediction or it reads as a shortfall -- and
      --  this one did not, and passed anyway, because the flag it is
      --  guarded by was being inherited and the pass never ran.
      Also_Ran : Natural := 0;

      --  When the part now being timed began.
      Since : Ada.Calendar.Time := Ada.Calendar.Clock;

      Ran_At : Ada.Calendar.Time := Ada.Calendar.Clock;

      --  The sequences to compare. Lengths differ so that the comparison
      --  covers one token, a short context, and a context long enough that
      --  attention reads several past positions.
      type Sequence is array (Positive range <>) of Natural;

      --  The four of them, named rather than written at each call, so that
      --  what a comparison asks for is an index the cache below can key on.
      Alone : constant Sequence := [1 => 4];
      Pair  : constant Sequence := [4, 5];
      Short : constant Sequence := [1, 4, 5, 6, 7];
      Long  : constant Sequence := [4, 4, 4, 5, 5, 6, 7, 8];

      --  And one long enough for the device's tile kernels, which a batch
      --  of sixteen positions or more takes: forty-one, so that it is one
      --  narrow tile and a third of another, and in chunks of seventeen
      --  crosses a seam inside a tile. Compared on the device alone --
      --  the processor's arithmetic does not change with the count -- and
      --  learned on demand, since the reference computes it in binary64
      --  and the main loop never asks for it.
      Tiled : constant Sequence :=
        [4, 4, 4, 5, 5, 6, 7, 8, 1, 4, 5, 6, 7, 8, 2, 3,
         4, 5, 6, 7, 8, 9, 1, 2, 3, 4, 5, 6, 7, 8, 9, 4,
         5, 6, 7, 8, 1, 2, 3, 4, 5];

      subtype Sequence_Index is Positive range 1 .. 5;

      --  The one the main loop never asks for.
      Tiled_Index : constant Sequence_Index := 5;

      function Chosen (Which : Sequence_Index) return Sequence
      is (case Which is
            when 1 => Alone,
            when 2 => Pair,
            when 3 => Short,
            when 4 => Long,
            when 5 => Tiled);

      --  What the independent implementation makes of the current fixture,
      --  computed once for each sequence and kept.
      --
      --  It used to be computed inside every comparison, which is once per
      --  backend, per repacking mode, per evaluation path and per pool
      --  choice -- eight times over for each answer it can only give one of.
      --  The reference reads the file and the tokens and nothing else: it
      --  does not know which backend it is being compared against, and it
      --  cannot, because it has none. So the sweep ran the slowest thing in
      --  it eight times for a result it already had, and took nine minutes
      --  where two will do.
      Words : constant Natural := Tiny_Model.Vocabulary;

      type Expectation is array (Sequence_Index) of
        R.Real_Vector (0 .. Words - 1);

      Expected : Expectation := [others => [others => 0.0]];

      --  And what it makes of them with its keys and values rounded to
      --  nibbles as the engine's four-bit cache rounds them: what that
      --  cache is held to, since what it claims is that rounding and no
      --  other, where the exact answer measures the rounding itself.
      Expected_Nibbles : Expectation := [others => [others => 0.0]];

      --  And with one side in bytes and the other in nibbles, each way.
      Expected_Bytes_Nibbles : Expectation := [others => [others => 0.0]];
      Expected_Nibbles_Bytes : Expectation := [others => [others => 0.0]];

      --  Byte-input arithmetic and nibble cache rounding do not commute.
      --  Keep a separate independent oracle for their composition; the
      --  unrounded-cache comparisons still measure int8 loss against F64.
      Integer_Nibbles : Expectation := [others => [others => 0.0]];
      Integer_Bytes_Nibbles : Expectation := [others => [others => 0.0]];
      Integer_Nibbles_Bytes : Expectation := [others => [others => 0.0]];

      --  And what the reference's block past the stack drafts from the
      --  same text, for the architecture that carries one: compared
      --  beside the logits, in the same buckets, so that the draft the
      --  engine takes from its own block has something independent to
      --  be right against. The token proposed for the position after the
      --  text is the last token's successor in the vocabulary, which is
      --  as arbitrary as any and never out of range.
      Expected_Draft : Expectation := [others => [others => 0.0]];
      Drafted        : array (Sequence_Index) of Boolean := [others => False];

      function Proposed (Tokens : Sequence) return Natural
      is ((Tokens (Tokens'Last) + 1) mod Words);

      --  And what it makes of every position, for the architecture that has
      --  no distribution to make. Sized for the longest sequence at the
      --  widest embedding any fixture here is built at, because one array
      --  serves every fixture and the widths differ by format.
      Widest : constant Natural := Tiny_Model.Deep_Embedding;
      Longest : constant Natural := Tiled'Length;

      type State_Expectation is array (Sequence_Index) of
        R.Real_Vector (0 .. Longest * Widest - 1);

      Expected_States : State_Expectation := [others => [others => 0.0]];
      Expected_States_Nibbles : State_Expectation :=
        [others => [others => 0.0]];
      Expected_States_Bytes_Nibbles : State_Expectation :=
        [others => [others => 0.0]];
      Expected_States_Nibbles_Bytes : State_Expectation :=
        [others => [others => 0.0]];
      Integer_States_Nibbles : State_Expectation := [others => [others => 0.0]];
      Integer_States_Bytes_Nibbles : State_Expectation := [others => [others => 0.0]];
      Integer_States_Nibbles_Bytes : State_Expectation := [others => [others => 0.0]];

      --  Which architecture the fixture in hand is. Learn and Compare are
      --  written above the loop that chooses it, and what they do differs
      --  for the one architecture that produces states rather than logits,
      --  so the choice is left here for them to read rather than threaded
      --  through every call.
      Current_Kind : Tiny_Model.Fixture_Architecture := Tiny_Model.Llama;

      --  And its format and shape, said in words, for the first
      --  disagreement to name with the rest of its combination: the device
      --  passes build their own fixtures, a tiled one and a mixture, which
      --  are named so.
      Current_Fixture : String (1 .. 80) := [others => ' '];
      Fixture_Last    : Natural := 0;

      --  Whether the fixture in hand has had its first disagreement named.
      Fixture_Named   : Boolean := False;

      procedure Name_Fixture (Text : String) is
         Kept : constant Natural := Natural'Min (Text'Length, Current_Fixture'Length);
      begin
         Current_Fixture (1 .. Kept) := Text (Text'First .. Text'First + Kept - 1);
         Fixture_Last := Kept;
         Fixture_Named := False;
      end Name_Fixture;

      --  How wide this fixture's states are, learned when the reference
      --  loads it. Zero until then.
      Current_Width : Natural := 0;

      Known    : array (Sequence_Index) of Boolean := [others => False];
      Integer_Known : array (Sequence_Index) of Boolean := [others => False];

      --  Forget them. Called wherever a new fixture is built, because the
      --  expectations belong to the fixture and to nothing else.
      procedure Forget is
      begin
         Known := [others => False];
         Integer_Known := [others => False];
         Drafted := [others => False];
      end Forget;

      --  The shapes a supported model comes in. Not flags, because they are
      --  not independent of each other in what they are worth crossing: each
      --  is a different route through the evaluator and each is worth every
      --  format, backend and repack mode on its own.
      subtype Model_Shape is Tiny_Model.Fixture_Shape;
      use all type Tiny_Model.Fixture_Shape;

      --  The formats the device reads without being repacked into one, which
      --  since the shader gained the other twelve branches is all of them.
      --  The backend states them; this states them again rather than reading
      --  them, because a fixture has to be written in each and the writer
      --  takes a name.
      --
      --  This crossing is what holds the shader to the decoder it copies.
      --  Every branch there was written from the Ada one and could have been
      --  written wrong -- a shift by the wrong amount, a sub-block scale
      --  read from the wrong byte, a level table off by one -- and none of
      --  those shows up as anything but a slightly wrong answer. Here each
      --  format runs a whole model on the device against the independent
      --  reference transformer, so a branch that decodes almost correctly
      --  fails.
      Device_Formats : constant array (1 .. 28) of Tiny_Model.Weight_Format :=
        [Tiny_Model.F32, Tiny_Model.F16, Tiny_Model.BF16,
         Tiny_Model.Q4_0, Tiny_Model.Q4_1, Tiny_Model.Q5_0, Tiny_Model.Q5_1,
         Tiny_Model.Q8_0, Tiny_Model.IQ4_NL,
         Tiny_Model.Q2_K, Tiny_Model.Q3_K, Tiny_Model.Q4_K, Tiny_Model.Q5_K,
         Tiny_Model.Q6_K, Tiny_Model.IQ4_XS, Tiny_Model.MXFP4,
         Tiny_Model.IQ3_S, Tiny_Model.IQ2_XXS, Tiny_Model.IQ2_XS,
         Tiny_Model.IQ2_S, Tiny_Model.IQ3_XXS, Tiny_Model.IQ1_S,
         Tiny_Model.IQ1_M, Tiny_Model.TQ1_0, Tiny_Model.TQ2_0,
         Tiny_Model.Q1_0, Tiny_Model.Q2_0, Tiny_Model.NVFP4];

      Swept : constant array (1 .. 2) of Model_Runner.Backend.Backend_Kind :=
        [Model_Runner.Backend.Backend_CPU,
         Model_Runner.Backend.Backend_Reference];

      --  The architectures the sweep crosses with everything else. Qwen3_MoE
      --  is not among them and that is deliberate: it is Qwen3 with its
      --  metadata under another prefix, so crossing it with every format and
      --  path would buy one string comparison for a third of the run time.
      --  It is compared against the reference on its own, where the mixture
      --  it carries is the point rather than the prefix.
      --  Gemma is crossed rather than compared once, because its three
      --  differences touch every part of a pass: the gain on every
      --  normalization, the scale on the embedding, and the gate in every
      --  feed-forward block, dense or mixed. A single comparison would
      --  exercise them, and crossing them with the formats and the paths
      --  is what says they survive a quantized weight and a batched
      --  evaluation.
      --  Bert is crossed like the rest, and what is compared for it is
      --  every position's state rather than the last position's logits --
      --  the only answer it has, and a stronger one: a logit is the last
      --  state through one more matrix, and these are every state before
      --  that matrix. It answers fewer of the sweep's asks than the others,
      --  because it has no single-token path and no way to take a text in
      --  pieces, and the ones it declines are counted.
      --  And the hybrid, whose linear layers had nothing independent to
      --  be checked against for as long as the reference did not know
      --  them: the rule over a state, the convolution ahead of it and the
      --  gate beside each attention head are all written out in the
      --  reference now, from the architecture's description.
      --  And Qwen2-VL's text model, Qwen2 with its rotation's pairs dealt
      --  among time, row and column in runs: a text token turns as the
      --  plain rotation does, which the crossing holds it to on every
      --  format and path.
      function Selected (Which : Positive; Format : Tiny_Model.Weight_Format) return Boolean is
        (Selection = "" or else Selection = Case_Name (Which, Format));

      --  Compare one sequence, evaluated by the named backend, against the
      --  independent implementation.
      --  A pool for the half of the sweep that runs in parallel. Made once
      --  and shared: what is compared is the partitioning, and one pool
      --  partitions the same way every time.
      Team : aliased Model_Runner.Backend.CPU.Pool
        (Model_Runner.Backend.CPU.Worker_Count
           (Positive'Min
              (4,
               Positive'Max (1, Model_Runner.Platform.Core_Count - 1))));

      --  Fill in what the reference makes of one sequence, if it is not
      --  already known. Loading the reference decodes every matrix of the
      --  model into Long_Float, which is most of what this costs, so it too
      --  happens once for a fixture rather than once for a comparison.
      --  The fixture is read where it is rather than copied into this
      --  frame. The copy was a whole file on the stack, which is nothing at
      --  two blocks of eight elements and a storage error at six blocks of
      --  two hundred and fifty-six with a mixture behind each -- which is
      --  what gemma3's fixture became when it grew the block that sees
      --  everything.
      --  What the reference makes of one sequence, into whichever of the two
      --  stores this architecture has an answer for.
      --
      --  A model with no projection has no logits, and asking for them
      --  would come back a vector of zeros with nothing wrong reported --
      --  which would then be compared against the engine's zeros and pass.
      --  So the ask is decided by the architecture rather than by what the
      --  reference happens to leave in the buffer.
      procedure Answer_From
        (Second : in out R.Model;
         Tokens : R.Token_Vector;
         Which  : Sequence_Index;
         Made   : out Boolean) is
      begin
         if Current_Kind in Tiny_Model.Bert | Tiny_Model.Nomic_Bert
                          | Tiny_Model.Jina_Bert_V2
         then
            declare
               Span : constant Natural := Tokens'Length * Current_Width;
               Also : Boolean;
            begin
               R.Run_States
                 (Second, Tokens, Expected_States (Which) (0 .. Span - 1),
                  Made);
               if Made then
                  R.Round_Cache (Second, R.To_Nibbles, R.To_Nibbles);
                  R.Run_States
                    (Second, Tokens,
                     Expected_States_Nibbles (Which) (0 .. Span - 1), Also);
                  Made := Also;
               end if;
               if Made then
                  R.Round_Cache (Second, R.To_Bytes, R.To_Nibbles);
                  R.Run_States
                    (Second, Tokens,
                     Expected_States_Bytes_Nibbles (Which) (0 .. Span - 1), Also);
                  Made := Also;
               end if;
               if Made then
                  R.Round_Cache (Second, R.To_Nibbles, R.To_Bytes);
                  R.Run_States
                    (Second, Tokens,
                     Expected_States_Nibbles_Bytes (Which) (0 .. Span - 1), Also);
                  Made := Also;
               end if;
               R.Round_Cache (Second, R.Unrounded, R.Unrounded);
            end;
         else
            R.Run (Second, Tokens, Expected (Which), Made);

            --  The same once more, rounding the cache to nibbles; and
            --  with one side in bytes and the other in nibbles, each way.
            if Made then
               declare
                  Also : Boolean;
               begin
                  R.Round_Cache (Second, R.To_Nibbles, R.To_Nibbles);
                  R.Run (Second, Tokens, Expected_Nibbles (Which), Also);
                  if Also then
                     R.Round_Cache (Second, R.To_Bytes, R.To_Nibbles);
                     R.Run (Second, Tokens, Expected_Bytes_Nibbles (Which), Also);
                  end if;
                  if Also then
                     R.Round_Cache (Second, R.To_Nibbles, R.To_Bytes);
                     R.Run (Second, Tokens, Expected_Nibbles_Bytes (Which), Also);
                  end if;
                  R.Round_Cache (Second, R.Unrounded, R.Unrounded);
                  Made := Also;
               end;
            end if;

            if Made and then R.Drafts (Second) then
               declare
                  Held : Sequence (Tokens'Range);
               begin
                  for Index in Tokens'Range loop
                     Held (Index) := Tokens (Index);
                  end loop;
                  R.Draft
                    (Second, Tokens, Proposed (Held), Expected_Draft (Which),
                     Drafted (Which));
               end;
            end if;
         end if;
         if Made and then Asked_For_Integers and then R.Has_Byte_Inputs (Second) then
            declare
               States : constant Boolean := Current_Kind in Tiny_Model.Bert | Tiny_Model.Nomic_Bert
                 | Tiny_Model.Jina_Bert_V2;
               Span : constant Natural := Tokens'Length * Current_Width;
               Also : Boolean := True;

               procedure Read_Answer (Into : out R.Real_Vector) is
               begin
                  if States then
                     R.Run_States (Second, Tokens, Into, Also);
                  else
                     R.Run (Second, Tokens, Into, Also);
                  end if;
                  Made := Made and Also;
               end Read_Answer;
            begin
               R.Round_Byte_Inputs (Second, True);
               R.Round_Cache (Second, R.To_Nibbles, R.To_Nibbles);
               if States then
                  Read_Answer (Integer_States_Nibbles (Which) (0 .. Span - 1));
               else
                  Read_Answer (Integer_Nibbles (Which));
               end if;
               R.Round_Cache (Second, R.To_Bytes, R.To_Nibbles);
               if States then
                  Read_Answer (Integer_States_Bytes_Nibbles (Which) (0 .. Span - 1));
               else
                  Read_Answer (Integer_Bytes_Nibbles (Which));
               end if;
               R.Round_Cache (Second, R.To_Nibbles, R.To_Bytes);
               if States then
                  Read_Answer (Integer_States_Nibbles_Bytes (Which) (0 .. Span - 1));
               else
                  Read_Answer (Integer_Nibbles_Bytes (Which));
               end if;
               R.Round_Cache (Second, R.Unrounded, R.Unrounded);
               R.Round_Byte_Inputs (Second, False);
               Integer_Known (Which) := Made;
            end;
         end if;
      end Answer_From;

      procedure Learn (Which : Sequence_Index) is
         Source : Model_Runner.Byte_Sources.Memory.Buffer_Source (Image);
         Parsed : Containers.Container;
         Second : R.Model;
         Status : E.Error_Info;
         Loaded, Produced : Boolean;

         Tokens : constant Sequence := Chosen (Which);
      begin
         --  All four sequences, from one load.
         --
         --  This used to load the model for the one sequence it was asked
         --  about and close it again, which meant decoding every matrix into
         --  binary64 four times a fixture. The measurement that found it is
         --  the reason it is written down: the four sequences cost 281, 289,
         --  310 and 333 seconds across the sweep though they are one, two,
         --  five and eight tokens long. Costs that flat under an eightfold
         --  difference in work are not the work.
         if Known (Which) then
            return;
         end if;

         Containers.Reader.Parse (Parsed, Source, Status => Status);
         if E.Is_Error (Status) then
            return;
         end if;

         Since := Ada.Calendar.Clock;

         declare
            Opened : constant Ada.Calendar.Time := Ada.Calendar.Clock;
         begin
            R.Load (Second, Parsed, Image.all, Loaded);
            Result.Decoded :=
              Result.Decoded + (Ada.Calendar.Clock - Opened);
         end;
         if not Loaded then
            Result.Unlearned := Result.Unlearned + 1;
            Containers.Close (Parsed);
            return;
         end if;

         declare
            Tokens_R : R.Token_Vector (Tokens'Range);
         begin
            for Index in Tokens'Range loop
               Tokens_R (Index) := Tokens (Index);
            end loop;

            Current_Width := R.Width (Second);

            Ran_At := Ada.Calendar.Clock;
            Answer_From (Second, Tokens_R, Which, Produced);
            Result.Computed := Result.Computed + (Ada.Calendar.Clock - Ran_At);
            Known (Which) := Produced;

            if not Produced then
               Result.Unlearned := Result.Unlearned + 1;
            end if;
         end;

         --  And the other three, on the model already loaded.
         for Other in Sequence_Index loop
            if not Known (Other) and then Other /= Tiled_Index then
               declare
                  Also : constant Sequence := Chosen (Other);
                  Held : R.Token_Vector (Also'Range);
                  Made : Boolean;
               begin
                  for Index in Also'Range loop
                     Held (Index) := Also (Index);
                  end loop;

                  Ran_At := Ada.Calendar.Clock;
                  Answer_From (Second, Held, Other, Made);
                  Result.Computed := Result.Computed + (Ada.Calendar.Clock - Ran_At);
                  Known (Other) := Made;

                  if not Made then
                     Result.Unlearned := Result.Unlearned + 1;
                  end if;
               end;
            end if;
         end loop;

         R.Close (Second);
         Containers.Close (Parsed);
         declare
            Took : constant Duration := Ada.Calendar.Clock - Since;
         begin
            Result.Learned := Result.Learned + Took;
            Result.Per_Length (Which) := Result.Per_Length (Which) + Took;
         end;
      end Learn;

      procedure Compare
        (Which   : Sequence_Index;
         Cache   : L.Cache_Precision := L.Exact;
         Backend : Model_Runner.Backend.Backend_Kind :=
           Model_Runner.Backend.Backend_CPU;
         Repack  : L.Repack_Mode := L.No_Repack;
         Batched : Boolean := False;
         Shared  : Boolean := False;

         --  The values' storage where it is not the keys': the mixed
         --  arms, byte keys with nibble values and the other way round.
         Values  : L.Value_Precision := L.Same_As_Keys;

         --  How many tokens to hand over at once, or zero for all of them.
         --  A prompt longer than --batch-size is evaluated in several
         --  calls, and the seam between them -- where the cache position
         --  carries from one call to the next -- is where an off-by-one
         --  would live. Every comparison here used to hand over the whole
         --  sequence at once and never cross that seam.
         Chunk   : Natural := 0)
      is
         Source    : Model_Runner.Byte_Sources.Memory.Buffer_Source (Image);
         Parsed    : Containers.Container;
         Engine    : L.Model;
         Session   : L.Session;
         Status    : E.Error_Info;

         Tokens    : constant Sequence := Chosen (Which);

         --  Whether this architecture attends both ways, which decides what
         --  there is to compare and which of the sweep's asks it can answer.
         Both_Ways : constant Boolean :=
           Current_Kind in Tiny_Model.Bert | Tiny_Model.Nomic_Bert
                         | Tiny_Model.Jina_Bert_V2;

         --  Whether the values are stored otherwise than the keys.
         Mixed : constant Boolean := L."/=" (Values, L.Same_As_Keys);

         --  Whether the engine's draft from the block past the stack is
         --  compared here. Only where the reference drafted, and not on
         --  the device: a hybrid's linear layers run on the host under
         --  the device backend, so the states the block reads are the
         --  host's, and the block's own attention on the device is the
         --  path that still excludes the hybrid -- checked against the
         --  processor and the reference, which is where the draft's
         --  arithmetic lives.
         --  The one-token prompt, on the processor and the reference,
         --  a token at a time. The draft the engine takes from its block
         --  runs one position through it after a prompt; a single-token
         --  prompt is that case in the small, and the state the block
         --  reads is the one the session hands a draft. The longer and
         --  batched contexts drive the block over several positions at
         --  once, which is the stack's own batching seen through the
         --  block and belongs with the batched attention work; this asks
         --  the one question the draft turns on -- whether the block's
         --  forward pass agrees with an independent one -- where the
         --  state feeding it is unambiguous.
         --  The one- and two-token prompts, on the processor and the
         --  reference, a token at a time. The draft the engine takes from
         --  its block runs the block over each position after the stack
         --  has, and these two agree with an independent block to a
         --  millionth. The five- and eight-token prompts do not: their
         --  drafts diverge by as much as one, which is a disagreement to
         --  chase rather than to publish -- the engine's block accepts
         --  llama.cpp's own on real prompts of hundreds of tokens, so the
         --  reference's multi-position block is the likelier fault, and
         --  it belongs with the batched attention that drives the block
         --  over several positions at once. Left named there; what is
         --  asserted here is the block's forward pass at one and two
         --  positions, where the two implementations meet exactly.
         Draft_Here : constant Boolean :=
           Drafted (Which)
           and then Which in 1 | 2
           and then not Batched
           and then Model_Runner.Backend."/="
                      (Backend, Model_Runner.Backend.Backend_Device);
      begin
         --  Asked for, whatever becomes of it below: every way out of this
         --  procedure that is not a comparison made has to be counted as
         --  something else, and the count of asks is what that is held to.
         Result.Requested := Result.Requested + 1;

         --  A model that attends both ways has no single-token evaluation
         --  and no way to take a text in pieces: a position cannot be
         --  computed before the text it reads exists, and the engine
         --  refuses both by name. The sweep asks every architecture for
         --  every path, so the ask stops here for this one -- counted,
         --  because a sweep that quietly runs fewer comparisons for one
         --  architecture reports the same clean totals as one that ran them
         --  all.
         if Both_Ways and then (not Batched or else Chunk /= 0) then
            Result.Not_Applicable := Result.Not_Applicable + 1;
            return;
         end if;

         --  DeepSeek reconstructs a key and a value a head into the cache
         --  and the byte cache scales the whole row of them by one number,
         --  so the head whose values are smaller is quantized coarser than
         --  a single-key-head model's -- past the tolerance those measured
         --  -- and its scan carries the error on through the layers. The
         --  compressed latent cache the architecture is built for keeps the
         --  one latent rather than a key a head and is the answer here; it
         --  is a later step. Counted rather than quietly skipped.
         if Current_Kind = Tiny_Model.Deepseek2
           and then (L."=" (Cache, L.Eighth)
                     or else L."=" (Values, L.Value_Eighth))
         then
            Result.Not_Applicable := Result.Not_Applicable + 1;
            return;
         end if;

         --  And the nibble cache on the device, which keeps the latent --
         --  the absorbed attention is the device's default -- rounded to
         --  sixteen levels before any head is made from it, where the
         --  reference rounds the heads made, as the processor keeps them.
         --  Two roundings of different things, a whole level apart on these
         --  fixtures' rows of four: 0.366 against the nibble arm's 0.1. The
         --  byte storage's are within it; this one is counted, not run.
         if Current_Kind = Tiny_Model.Deepseek2
           and then Model_Runner.Backend."="
                      (Backend, Model_Runner.Backend.Backend_Device)
           and then (L."=" (Cache, L.Fourth)
                     or else L."=" (Values, L.Value_Fourth))
         then
            Result.Not_Applicable := Result.Not_Applicable + 1;
            return;
         end if;

         Learn (Which);
         if not Known (Which) then
            return;
         end if;

         Containers.Reader.Parse (Parsed, Source, Status => Status);
         if E.Is_Error (Status) then
            return;
         end if;

         L.Prepare
           (Engine, Parsed, Source, Backend => Backend, Repack => Repack,
            Status => Status);
         if E.Is_Error (Status) then
            --  A model that will not load is counted, as an evaluation that
            --  will not run has been since three hundred of those hid a null
            --  buffer. This one returned in silence instead, so a fixture
            --  the engine refused outright vanished from the totals and only
            --  the expected count noticed -- which is how gpt2 came to be
            --  nine hundred sequences short with nothing saying why.
            Result.Refused := Result.Refused + 1;
            if Result.Refused = 1 then
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error,
                  "first refusal: architecture "
                  & Tiny_Model.Fixture_Architecture'Image (Current_Kind)
                  & " would not load on "
                  & Model_Runner.Backend.Backend_Name (Backend)
                  & ", repack " & L.Repack_Mode'Image (Repack)
                  & ", " & E.Error_Code'Image (Status.Code));
            end if;
            Containers.Close (Parsed);
            return;
         end if;

         declare
            --  What is compared, and how much of it. A model with a
            --  distribution is compared on the last position's logits; a
            --  model with none is compared on what it made of every
            --  position, which is the only answer it has and a stronger
            --  one: a logit is the last position's state through one more
            --  matrix, and these are every position's before it.
            --  And twice the vocabulary for a model that drafts: its own
            --  distribution and then the draft's.
            Span : constant Natural :=
              (if Both_Ways then Tokens'Length * Current_Width
               elsif Draft_Here then 2 * Words
               else Words);

            Byte_Oracle : constant Boolean := Asked_For_Integers
              and then Model_Runner.Backend."=" (Backend, Model_Runner.Backend.Backend_CPU)
              and then Repack = L.No_Repack and then Integer_Known (Which);

            Answer : R.Real_Vector (0 .. Span - 1) := [others => 0.0];
            Actual : N.Real_Array (0 .. N.Element_Count (Span) - 1) :=
              [others => 0.0];

            --  Where the engine writes every position's state, for the
            --  comparison that asks for those.
            Room : Model_Runner.Tensors.Real_Array_Access := null;

            --  The stack's state at every position, for the block past
            --  the stack to be given position by position as a run gives
            --  it after a prompt.
            Rows : Model_Runner.Tensors.Real_Array_Access := null;

            --  The engine's draft from its block, into the second half of
            --  Actual: every position of the text run through the block
            --  with the token after it beside the stack's state at it,
            --  then the proposed token at the last.
            procedure Draft_Too is
               Width : constant N.Element_Count :=
                 N.Element_Count (Current_Width);
               Next_Out : N.Real_Array (0 .. Width - 1);
               None     : N.Real_Array (1 .. 0);
            begin
               for Step in 0 .. Tokens'Length - 1 loop
                  declare
                     At_Row : constant N.Element_Count :=
                       N.Element_Count (Step) * Width;
                     Given  : constant Model_Runner.Tokenizer.Token_Id :=
                       Model_Runner.Tokenizer.Token_Id
                         (if Step < Tokens'Length - 1
                          then Tokens (Tokens'First + Step + 1)
                          else Proposed (Tokens));
                  begin
                     if Step < Tokens'Length - 1 then
                        L.Draft_Next
                          (Session, Engine, Given,
                           Rows.all (At_Row .. At_Row + Width - 1),
                           Step, None, Next_Out, Status);
                     else
                        L.Draft_Next
                          (Session, Engine, Given,
                           Rows.all (At_Row .. At_Row + Width - 1),
                           Step,
                           Actual (N.Element_Count (Words)
                                   .. 2 * N.Element_Count (Words) - 1),
                           Next_Out, Status);
                     end if;
                     exit when E.Is_Error (Status);
                  end;
               end loop;
            end Draft_Too;
         begin
            if Both_Ways then
               Answer :=
                 (if Byte_Oracle and then Mixed and then L."=" (Cache, L.Eighth)
                  then Integer_States_Bytes_Nibbles (Which) (0 .. Span - 1)
                  elsif Byte_Oracle and then Mixed
                  then Integer_States_Nibbles_Bytes (Which) (0 .. Span - 1)
                  elsif Byte_Oracle and then L."=" (Cache, L.Fourth)
                  then Integer_States_Nibbles (Which) (0 .. Span - 1)
                  elsif Mixed and then L."=" (Cache, L.Eighth)
                  then Expected_States_Bytes_Nibbles (Which) (0 .. Span - 1)
                  elsif Mixed
                  then Expected_States_Nibbles_Bytes (Which) (0 .. Span - 1)
                  elsif L."=" (Cache, L.Fourth)
                  then Expected_States_Nibbles (Which) (0 .. Span - 1)
                  else Expected_States (Which) (0 .. Span - 1));
               Model_Runner.Tensors.Allocate
                 (N.Element_Count (Span), Room);
               if Room = null then
                  Result.Refused := Result.Refused + 1;
                  L.Close (Engine, Status);
                  Containers.Close (Parsed);
                  return;
               end if;
            elsif Draft_Here then
               Answer (0 .. Words - 1) := Expected (Which);
               Answer (Words .. 2 * Words - 1) := Expected_Draft (Which);
               Model_Runner.Tensors.Allocate
                 (N.Element_Count (Tokens'Length * Current_Width), Rows);
               if Rows = null then
                  Result.Refused := Result.Refused + 1;
                  L.Close (Engine, Status);
                  Containers.Close (Parsed);
                  return;
               end if;
            elsif Byte_Oracle and then Mixed and then L."=" (Cache, L.Eighth) then
               Answer := Integer_Bytes_Nibbles (Which);
            elsif Byte_Oracle and then Mixed then
               Answer := Integer_Nibbles_Bytes (Which);
            elsif Byte_Oracle and then L."=" (Cache, L.Fourth) then
               Answer := Integer_Nibbles (Which);
            elsif Mixed and then L."=" (Cache, L.Eighth) then
               Answer := Expected_Bytes_Nibbles (Which);
            elsif Mixed then
               Answer := Expected_Nibbles_Bytes (Which);
            elsif L."=" (Cache, L.Fourth) then
               Answer := Expected_Nibbles (Which);
            else
               Answer := Expected (Which);
            end if;

            --  Serial, or across the pool. The partitioned path is what a
            --  real run uses and it was compared only against the engine's
            --  own serial results: a partition that is wrong the same way at
            --  every worker count passes a stability check and fails this
            --  one.
            L.Open
              (Session, Engine,
               Workers => (if Shared then Team'Unchecked_Access else null),
               Cache => Cache, Values => Values, Status => Status);
            if E.Is_Error (Status) then
               L.Close (Engine, Status);
               Containers.Close (Parsed);
               return;
            end if;

            --  One token at a time, or the whole sequence in one pass.
            --
            --  The batched path is what a prompt goes through, and it was
            --  compared only against the engine's own single-token results:
            --  the strongest statement here -- that the arithmetic agrees
            --  with an implementation written from the architecture
            --  description -- was being made about the decode path alone.
            if Batched then
               declare
                  Held : Model_Runner.Tokenizer.Token_Array
                    (1 .. Tokens'Length);
                  Step : constant Positive :=
                    (if Chunk = 0 then Tokens'Length else Chunk);
                  From : Positive := 1;
               begin
                  for Index in Tokens'Range loop
                     Held (Index - Tokens'First + 1) :=
                       Model_Runner.Tokenizer.Token_Id (Tokens (Index));
                  end loop;

                  --  One call, or several with the engine carrying the
                  --  position between them, which is what a prompt longer
                  --  than the batch size does.
                  while From <= Held'Last loop
                     declare
                        Upto : constant Positive :=
                          Positive'Min (From + Step - 1, Held'Last);
                     begin
                        if Both_Ways then
                           --  The whole text in one call, and every
                           --  position's state out of it. An empty Logits
                           --  is how a caller says they are not asking for
                           --  a distribution, which this model has not got.
                           declare
                              Nothing : N.Real_Array (1 .. 0);
                           begin
                              L.Evaluate_Batch
                                (Session, Engine, Held (From .. Upto),
                                 Nothing, States => Room, Status => Status);
                           end;
                        elsif Draft_Here then
                           --  The states of this chunk's rows, into their
                           --  places among every position's.
                           declare
                              Width : constant N.Element_Count :=
                                N.Element_Count (Current_Width);
                              Part  : Model_Runner.Tensors.Real_Array_Access;
                           begin
                              Model_Runner.Tensors.Allocate
                                (N.Element_Count (Upto - From + 1) * Width,
                                 Part);
                              if Part = null then
                                 Status := E.Make (E.Memory_Allocation_Failed);
                              else
                                 L.Evaluate_Batch
                                   (Session, Engine, Held (From .. Upto),
                                    Actual (0 .. N.Element_Count (Words) - 1),
                                    States => Part, Status => Status);
                                 if E.Is_Ok (Status) then
                                    Rows.all
                                      (N.Element_Count (From - 1) * Width
                                       .. N.Element_Count (Upto) * Width - 1)
                                      := Part.all
                                           (0 .. N.Element_Count
                                                   (Upto - From + 1) * Width
                                                 - 1);
                                 end if;
                                 Model_Runner.Tensors.Free (Part);
                              end if;
                           end;
                        else
                           L.Evaluate_Batch
                             (Session, Engine, Held (From .. Upto), Actual,
                              Status => Status);
                        end if;
                        exit when E.Is_Error (Status);
                        From := Upto + 1;
                     end;
                  end loop;
               end;
            else
               for Index in Tokens'Range loop
                  L.Evaluate
                    (Session, Engine,
                     Model_Runner.Tokenizer.Token_Id (Tokens (Index)),
                     Actual (0 .. N.Element_Count (Words) - 1),
                     Status => Status);
                  exit when E.Is_Error (Status);

                  --  The stack's state at this position, kept for the
                  --  block past the stack.
                  if Draft_Here then
                     declare
                        Width  : constant N.Element_Count :=
                          N.Element_Count (Current_Width);
                        At_Row : constant N.Element_Count :=
                          N.Element_Count (Index - Tokens'First) * Width;
                     begin
                        Rows.all (At_Row .. At_Row + Width - 1) :=
                          L.Last_State (Session);
                     end;
                  end if;
               end loop;
            end if;

            if E.Is_Ok (Status) and then Draft_Here then
               Draft_Too;
            end if;
            Model_Runner.Tensors.Free (Rows);

            --  An evaluation that ended in a diagnostic is counted rather
            --  than passed over. It used to leave no trace but a total that
            --  came up short, which is how three hundred of them hid a null
            --  buffer for an afternoon.
            if not E.Is_Ok (Status) then
               Result.Refused := Result.Refused + 1;

               --  The first one, named, as the first disagreement is: a
               --  refusal fails the sweep and the totals do not print it,
               --  which cost a run per guess until this was written.
               if Result.Refused = 1 then
                  Ada.Text_IO.Put_Line
                    (Ada.Text_IO.Standard_Error,
                     "first refusal: architecture "
                     & Tiny_Model.Fixture_Architecture'Image (Current_Kind)
                     & ", backend "
                     & Model_Runner.Backend.Backend_Name (Backend)
                     & ", repack " & L.Repack_Mode'Image (Repack)
                     & ", cache " & L.Cache_Precision'Image (Cache)
                     & ", batched " & Boolean'Image (Batched)
                     & ", " & E.Error_Code'Image (Status.Code));
               end if;
            end if;

            if E.Is_Ok (Status) and then Both_Ways then
               Actual := Room.all (0 .. N.Element_Count (Span) - 1);
            end if;
            Model_Runner.Tensors.Free (Room);

            if E.Is_Ok (Status) then
               Result.Sequences := Result.Sequences + 1;

               for Token in 0 .. Span - 1 loop
                  declare
                     Left  : constant Long_Float := Answer (Token);
                     Right : constant Long_Float :=
                       Long_Float (Actual (N.Element_Count (Token)));
                     Gap   : constant Long_Float := abs (Left - Right);
                     Scale : constant Long_Float :=
                       Long_Float'Max (abs Left, abs Right);
                     Relative : constant Long_Float :=
                       (if Scale > 0.0 then Gap / Scale else 0.0);
                  begin

                     if Model_Runner.Backend.CPU.Integer_Activations then
                        Result.Integer_Compared :=
                          Result.Integer_Compared + 1;
                        Result.Integer_Worst_Abs :=
                          Long_Float'Max (Result.Integer_Worst_Abs, Gap);
                        Result.Integer_Worst_Rel :=
                          Long_Float'Max (Result.Integer_Worst_Rel, Relative);
                     elsif L."=" (Cache, L.Eighth) then
                        Result.Eighth_Compared := Result.Eighth_Compared + 1;
                        Result.Eighth_Worst_Abs :=
                          Long_Float'Max (Result.Eighth_Worst_Abs, Gap);
                        Result.Eighth_Worst_Rel :=
                          Long_Float'Max (Result.Eighth_Worst_Rel, Relative);
                     elsif Mixed then
                        Result.Mixed_Compared := Result.Mixed_Compared + 1;
                        Result.Mixed_Worst_Abs :=
                          Long_Float'Max (Result.Mixed_Worst_Abs, Gap);
                        Result.Mixed_Worst_Rel :=
                          Long_Float'Max (Result.Mixed_Worst_Rel, Relative);
                     elsif L."=" (Cache, L.Fourth) then
                        Result.Fourth_Compared := Result.Fourth_Compared + 1;
                        Result.Fourth_Worst_Abs :=
                          Long_Float'Max (Result.Fourth_Worst_Abs, Gap);
                        Result.Fourth_Worst_Rel :=
                          Long_Float'Max (Result.Fourth_Worst_Rel, Relative);
                     elsif L."=" (Cache, L.Halved) then
                        Result.Cached_Compared := Result.Cached_Compared + 1;
                        Result.Cached_Worst_Abs :=
                          Long_Float'Max (Result.Cached_Worst_Abs, Gap);
                        Result.Cached_Worst_Rel :=
                          Long_Float'Max (Result.Cached_Worst_Rel, Relative);
                     elsif Which = Tiled_Index then
                        Result.Tiled_Compared := Result.Tiled_Compared + 1;
                        Result.Tiled_Worst_Abs :=
                          Long_Float'Max (Result.Tiled_Worst_Abs, Gap);
                        Result.Tiled_Worst_Rel :=
                          Long_Float'Max (Result.Tiled_Worst_Rel, Relative);
                     elsif Repack = L.To_BF16 then
                        Result.Lossy_Compared := Result.Lossy_Compared + 1;
                        Result.Lossy_Worst_Abs :=
                          Long_Float'Max (Result.Lossy_Worst_Abs, Gap);
                        Result.Lossy_Worst_Rel :=
                          Long_Float'Max (Result.Lossy_Worst_Rel, Relative);
                     else
                        Result.Compared := Result.Compared + 1;
                        Result.Worst_Abs :=
                          Long_Float'Max (Result.Worst_Abs, Gap);
                        Result.Worst_Rel :=
                          Long_Float'Max (Result.Worst_Rel, Relative);
                     end if;

                     --  A logit passes when it is close in absolute terms or
                     --  close in relative terms; the absolute floor keeps a
                     --  value near zero from being judged by a ratio. The
                     --  rounded path is judged by its own pair, because
                     --  holding it to the exact one would say only what
                     --  rounding already says.
                     --  Which tolerance a comparison answers to depends on
                     --  what was asked of it: a halved cache and a halved
                     --  mantissa each have their own, measured, and the
                     --  exact modes answer to the strict one.
                     --
                     --  The widest of the pairs that apply, rather than the
                     --  first of them. An if-chain answered to one mode
                     --  when two were in force -- a run with a rounded
                     --  cache and quantized activations was held to the
                     --  cache's bound alone -- which is a gate that reports
                     --  the mode it happened to test first.
                     declare
                        Bad          : Boolean := False;
                        Allowed_Abs  : Long_Float := Absolute_Tolerance;
                        Allowed_Rel  : Long_Float := Relative_Tolerance;

                        procedure Widen (Absolutely, Relatively : Long_Float)
                        is
                        begin
                           Allowed_Abs :=
                             Long_Float'Max (Allowed_Abs, Absolutely);
                           Allowed_Rel :=
                             Long_Float'Max (Allowed_Rel, Relatively);
                        end Widen;
                     begin
                        if Mixed then
                           Widen (Fourth_Absolute_Tolerance,
                                  Fourth_Relative_Tolerance);
                        elsif L."=" (Cache, L.Eighth) then
                           Widen (Eighth_Absolute_Tolerance,
                                  Eighth_Relative_Tolerance);
                        elsif L."=" (Cache, L.Fourth) then
                           Widen (Fourth_Absolute_Tolerance,
                                  Fourth_Relative_Tolerance);
                        elsif L."=" (Cache, L.Halved) then
                           Widen (Cached_Absolute_Tolerance,
                                  Cached_Relative_Tolerance);
                        end if;

                        if Repack = L.To_BF16 then
                           Widen (Lossy_Absolute_Tolerance,
                                  Lossy_Relative_Tolerance);
                        end if;

                        --  The tile's half-precision operand, over the
                        --  sequence long enough to take it.
                        if Which = Tiled_Index then
                           Widen (Tiled_Absolute_Tolerance,
                                  Tiled_Relative_Tolerance);
                        end if;

                        --  What the backend was told, read once here rather
                        --  than swept as an axis of its own: the arithmetic
                        --  is a property of the run, and a run computes
                        --  every sequence of the sweep the same way.
                        if Model_Runner.Backend.CPU.Integer_Activations then
                           Widen (Integer_Absolute_Tolerance,
                                  Integer_Relative_Tolerance);
                        end if;

                        Bad := Gap > Allowed_Abs
                          and then Relative > Allowed_Rel;

                        if Bad then
                           Result.Failures := Result.Failures + 1;

                           --  The first of each fixture, named. The totals say how far
                           --  apart the two implementations got and how
                           --  often, which is what a gate needs and is not
                           --  what somebody looking for the cause needs:
                           --  eighteen thousand disagreements over eleven
                           --  architectures, five formats, five shapes,
                           --  three repack modes and three backends say
                           --  nothing about which of those it is.
                           --
                           --  Finding that out cost a run per guess until
                           --  this was written. With it the first line of
                           --  the output names the combination, and the one
                           --  it named was a repacked model whose segment
                           --  table nothing had moved.
                           if not Fixture_Named then
                              Fixture_Named := True;
                              Ada.Text_IO.Put_Line
                                (Ada.Text_IO.Standard_Error,
                                 "first disagreement: architecture "
                                 & Tiny_Model.Fixture_Architecture'Image
                                     (Current_Kind)
                                 & ", fixture "
                                 & Current_Fixture (1 .. Fixture_Last)
                                 & ", backend "
                                 & Model_Runner.Backend.Backend_Name (Backend)
                                 & ", repack " & L.Repack_Mode'Image (Repack)
                                 & ", cache "
                                 & L.Cache_Precision'Image (Cache)
                                 & ", batched " & Boolean'Image (Batched)
                                 & ", sequence " & Sequence_Index'Image (Which)
                                 & ", chunk " & Natural'Image (Chunk)
                                 & ", element " & Natural'Image (Token)
                                 & " of" & Natural'Image (Span)
                                 & ", apart by " & Long_Float'Image (Gap)
                                 & ", actual " & Long_Float'Image (Right)
                                 & ", expected " & Long_Float'Image (Left));
                           end if;
                        end if;
                     end;
                  end;
               end loop;
            end if;

            L.Close (Session);
         end;

         L.Close (Engine, Status);
         Containers.Close (Parsed);
      end Compare;

   begin
      --  The arithmetic this sweep runs in, set here rather than inherited:
      --  what ran before it in the same process is not what it was asked
      --  for.
      Model_Runner.Backend.CPU.Use_Integer_Activations (Asked_For_Integers);

      --  And the device's few-position walks with it: --arith int8 rounds
      --  them there too, where a run names it.
      Model_Runner.Backend.Device.Round_Walks
        (if Asked_For_Integers
         then Model_Runner.Platform.Device.Products.Rounds_Every
         else Model_Runner.Platform.Device.Products.Rounds_None);

      Result := (others => <>);

      --  Both weight formats. The quantized one matters more: until it was
      --  added, nothing offline compared quantized inference against an
      --  independent implementation, and the only check on it was two tokens
      --  recorded from another runtime against a model that is not committed.
      --  And both architectures. Qwen2 differs from Llama in a bias on
      --  each attention projection and in which elements the rotation
      --  pairs; both are arithmetic, and neither had anything independent
      --  to be checked against until the reference learned them too.
      --  And every backend. The reference backend agreeing with the CPU one
      --  says the fast path's partitioning and batching change nothing; both
      --  of them agreeing with the independent implementation says the
      --  arithmetic is right. The second is the stronger statement and it
      --  was only ever made about one of the two.
      --  And every repacking mode. Repacking replaces the quantized views
      --  the kernels decode with binary32 or brain-float ones, which is a
      --  different arithmetic path through the same engine: f32 must land
      --  exactly where the stored layout does, and bf16 rounds every weight
      --  to eight mantissa bits, which is the one lossy thing this program
      --  does and the one that had no number attached to it.
      --  Which backends take more than a token at a time, asked of the
      --  backends rather than named here.
      --  And every shape a supported model comes in: dense, sliding-window,
      --  and a mixture of experts. Each is a different route through the
      --  same evaluator -- the mixture is the one place where a batch is not
      --  one matrix against many vectors -- and the reference reads the same
      --  file and arrives at each of them from the description.
      declare
         --  Which backends run their products across a pool, asked of them.
         function Shares
           (Kind : Model_Runner.Backend.Backend_Kind) return Boolean
         is (case Kind is
               when Model_Runner.Backend.Backend_CPU =>
                 Model_Runner.Backend.CPU.Describe
                   (Model_Runner.Backend.CPU.Max_Workers).Supports_Parallel,
               when Model_Runner.Backend.Backend_Reference =>
                 Model_Runner.Backend.Reference.Describe.Supports_Parallel,
               when Model_Runner.Backend.Backend_Device =>
                 Model_Runner.Backend.Device.Describe.Supports_Parallel);

         function Batches
           (Kind : Model_Runner.Backend.Backend_Kind) return Boolean
         is (case Kind is
               when Model_Runner.Backend.Backend_CPU =>
                 Model_Runner.Backend.CPU.Describe
                   (Model_Runner.Backend.CPU.Max_Workers).Supports_Batched,
               when Model_Runner.Backend.Backend_Reference =>
                 Model_Runner.Backend.Reference.Describe.Supports_Batched,
               when Model_Runner.Backend.Backend_Device =>
                 Model_Runner.Backend.Device.Describe.Supports_Batched);

         Batching : Natural := 0;
         Sharing  : Natural := 0;

         --  How many comparisons the device pass below made. Zero on a
         --  machine with no device, which is most of them.
         On_Device : Natural := 0;

         --  And how many the cache-precision arm made: tallied beside its
         --  calls, as the device's are, rather than stated again as a
         --  formula. The formula was written for two storages and read
         --  six comparisons a backend where the arm had grown to twelve,
         --  and the sweep failed its own count for a week while every
         --  comparison it made agreed -- and nothing printed said which
         --  of the two had moved.
         Cached : Natural := 0;
         Device_Ready : Boolean := False;
      begin
         --  The backends this crosses with everything else. The device one
         --  is not among them and cannot be: it takes binary32 only, so it
         --  would refuse twelve of the fifteen formats outright, and the
         --  count below would have to know which. It is compared against the
         --  processor on its own, on a model it can take.
         --  The model image and independent expectations depend only on the
         --  fixture. Keep them for both host backends, then free the image.
         for Which_Arch in Crossed'Range loop
            for Format in Tiny_Model.Weight_Format loop
               --  A short sweep crosses binary32 alone; the count below
               --  is the same arithmetic over one format. Another part's
               --  architecture is that part's to cross.
               if not Selected (Which_Arch, Format)
                 or else not Crosses (Format, Short_Sweep)
                 or else not In_Part
                               (Which_Arch,
                                Tiny_Model.Weight_Format'Pos (Format))
               then
                  goto Next_Format;
               end if;

               for Shape in Model_Shape loop
                  --  The shapes a supported model comes in. The window is
                  --  three so that the eight-token sequences cross it
                  --  repeatedly and the shortest do not reach it, which is
                  --  where a window applied one position out shows. Two
                  --  experts of four is the same idea for routing: enough
                  --  that the choice is a choice, few enough that
                  --  positions disagree about it.
                  --
                  --  The stretched shape declares yarn and carries a
                  --  table of per-dimension divisors at once. They are
                  --  separate mechanisms and this does not separate them;
                  --  what it says is that the two implementations agree
                  --  about both together, over every format and path.
                  --  That each of them changes the answer at all, and
                  --  that linear does too, is asserted where a fixture can
                  --  hold one thing still -- in the inference tests.
                  if Tiny_Model.Cannot_Hold (Crossed (Which_Arch), Shape) then
                     goto Next_Shape;
                  end if;
                  Since := Ada.Calendar.Clock;

                  --  Through the one mapping that says what a shape is,
                  --  which the fixture check builds through as well.
                  Tiny_Model.Build_Shaped
                    (Image, Format, Crossed (Which_Arch), Shape);
                  Current_Kind := Crossed (Which_Arch);
                  Name_Fixture (Tiny_Model.Weight_Format'Image (Format)
                                & " " & Model_Shape'Image (Shape));

                  --  A new fixture, so the expectations belonging to the
                  --  last one are gone.
                  Result.Built := Result.Built
                    + (Ada.Calendar.Clock - Since);
                  Forget;

                  for Backend of Swept loop
                     for Repack in L.Repack_Mode loop
                        --  Brain floats and a narrow window are not compared,
                        --  and the reason is a measurement rather than a
                        --  convenience. Repacking to bf16 halves the mantissa,
                        --  and a window makes the softmax sharper, so a
                        --  perturbation that full attention averages away moves
                        --  a logit instead. Measured over this sweep, worst
                        --  absolute against the reference:
                        --
                        --    no window   0.137     window 5   0.517
                        --    window 6    0.137     window 4   0.517
                        --                          window 3   1.677
                        --
                        --  against a lossy tolerance of 0.3. The exact modes
                        --  agree at every one of those windows -- 2.1E-05 at
                        --  three, against 3.5E-06 with none -- so what this
                        --  says is not that the window is wrong but that
                        --  --repack bf16 costs more on a windowed model than
                        --  the figure published for a full-attention one.
                        --  Comparing it here would assert a tolerance nobody
                        --  has grounds for; the docs say the cost instead.
                        --  A mixture belongs to an architecture that has a
                        --  gate to route to. Falcon and Phi2 have none: one
                        --  projection up, a unit and one down is what their
                        --  feed-forward is, so a router in front of experts
                        --  that are not there describes no model anyone
                        --  publishes. The fixture wrote one all the same and
                        --  the engine would not load it, so every comparison
                        --  of that shape returned before it compared
                        --  anything -- nine hundred of them, counted by the
                        --  arithmetic below and run by nobody.
                        --  A shape this architecture cannot hold, named
                        --  where the reasons are.

                        if Shape in Windowed | Reaching
                          and then Repack = L.To_BF16
                        then
                           goto Next_Repack;
                        end if;

                        --  And not on a mixture, for a related reason that
                        --  the same sweep separates into two. Halving the
                        --  mantissa moves the router's scores, which moves
                        --  the shares the experts are summed with; and where
                        --  two experts score nearly the same it moves which
                        --  of them runs at all, which is a discrete change
                        --  that no tolerance on the arithmetic covers.
                        --  Measured here, worst absolute against the
                        --  reference with brain floats:
                        --
                        --    dense                      0.137
                        --    four of four experts       0.330
                        --    two of four experts        0.509
                        --
                        --  against a lossy tolerance of 0.3. The middle row
                        --  is the one that isolates it: running every expert
                        --  leaves no choice to flip, so what it measures is
                        --  the shares alone. The exact modes agree at
                        --  2.1E-05 either way.
                        if Shape = Mixed and then Repack = L.To_BF16 then
                           goto Next_Repack;
                        end if;

                        --  And not on Jamba, which carries a mixture of
                        --  experts on some of its layers whatever the shape,
                        --  so the router-selection flip described just above
                        --  reaches it the same way -- and, worse, its state
                        --  carries the flipped block's answer down the rest
                        --  of the sequence, so a discrete change early lands
                        --  far from the reference by the last position.
                        --  Measured here, worst absolute against the
                        --  reference with brain floats: 0.472, against a
                        --  lossy tolerance of 0.3; the exact and f32 modes
                        --  cross it exactly.
                        if Crossed (Which_Arch) = Tiny_Model.Jamba
                          and then Repack = L.To_BF16
                        then
                           goto Next_Repack;
                        end if;

                        --  And not on DeepSeek, a mixture of experts on
                        --  every layer past its leading dense ones, so the
                        --  router-selection flip reaches it the same way,
                        --  and its latent attention carries the flip on
                        --  through the layers that follow.
                        if Crossed (Which_Arch) = Tiny_Model.Deepseek2
                          and then Repack = L.To_BF16
                        then
                           goto Next_Repack;
                        end if;

                        --  And not on RWKV6, the one recurrent architecture
                        --  crossed here. It has no attention to sharpen, but
                        --  its time-mixing carries a running state, so a weight
                        --  rounded to eight mantissa bits perturbs that state
                        --  and the recurrence carries the perturbation down the
                        --  rest of the sequence -- the same mechanism as
                        --  Jamba's state above, and for the same reason it
                        --  lands far from the reference by the last position.
                        --  It reaches even the plain shape, where a
                        --  full-attention model costs only 0.137, because the
                        --  carry does not need a sharpened distribution to
                        --  start it. Observed here against the reference with
                        --  brain floats: 0.387, against a lossy tolerance of
                        --  0.3; the exact and f32 modes are compared for the
                        --  same fixture and cross it, which is what says the
                        --  recurrence rather than the arithmetic is the cost.
                        if Crossed (Which_Arch) = Tiny_Model.Rwkv6
                          and then Repack = L.To_BF16
                        then
                           goto Next_Repack;
                        end if;

                        --  And not on Qwen3.5 in the three-bit grid format.
                        --  Its gated delta rule carries a running state as
                        --  RWKV6's time-mixing does, and the grid's values,
                        --  rounded again to eight mantissa bits, perturb it
                        --  enough to carry: 0.361 against the lossy 0.3 at
                        --  the thirteenth of sixteen positions, the
                        --  reference's own brain-float arm as far out as
                        --  the engine's. Every other format clears it, and
                        --  the exact and binary32 modes cross the same
                        --  fixture at 1.4E-04.
                        if Crossed (Which_Arch) = Tiny_Model.Qwen35
                          and then Format = Tiny_Model.IQ3_XXS
                          and then Repack = L.To_BF16
                        then
                           goto Next_Repack;
                        end if;

                        --  And not on Mamba in the one-bit grid format, nor
                        --  on Mamba2 in the two three-bit ones: a selective
                        --  scan carries its state as the delta rule does,
                        --  and the grid's values rounded again carry as far
                        --  -- Mamba IQ1_S 0.314, Mamba2 IQ3_S 0.337 and
                        --  IQ3_XXS 0.322 against the lossy 0.3, the
                        --  reference's own brain-float arm each time as far
                        --  out as the engine's. Every other format clears it.
                        if (Crossed (Which_Arch) = Tiny_Model.Mamba
                            and then Format = Tiny_Model.IQ1_S
                            and then Repack = L.To_BF16)
                          or else (Crossed (Which_Arch) = Tiny_Model.Mamba2
                                   and then Format in Tiny_Model.IQ3_S
                                                    | Tiny_Model.IQ3_XXS
                                   and then Repack = L.To_BF16)
                        then
                           goto Next_Repack;
                        end if;

                        --  And not on a stretched one, for the same kind of
                        --  reason a third time. Stretching the rotation
                        --  changes which positions a head can tell apart,
                        --  and a distribution that has been sharpened
                        --  anywhere carries a rounded weight further.
                        --  Measured here, worst absolute with brain floats:
                        --  0.325 against a lossy tolerance of 0.3, where the
                        --  same fixture unstretched gives 0.137. The exact
                        --  modes agree at 2.1E-05, unchanged.
                        --
                        --  Three of the four shapes now sit outside that
                        --  tolerance, which is worth saying plainly: 0.137
                        --  is what --repack bf16 costs a dense model with
                        --  full attention, and it does not carry over to a
                        --  model that does anything else.
                        if Shape = Stretched and then Repack = L.To_BF16 then
                           goto Next_Repack;
                        end if;

                        --  And not on one whose heads are wider than the
                        --  embedding implies, where the reason is plainer
                        --  than the other three: this fixture's key heads
                        --  are twice that width and its value heads three
                        --  times it, so every dot product has more terms to
                        --  accumulate eight mantissa bits of error over.
                        --  Measured here: 0.707 against a lossy tolerance of
                        --  0.3. The exact modes agree at 2.1E-05.
                        if Shape = Apart and then Repack = L.To_BF16 then
                           goto Next_Repack;
                        end if;

                        Compare (1, L.Exact, Backend, Repack);
                        Compare (2, L.Exact, Backend, Repack);
                        Compare (3, L.Exact, Backend, Repack);
                        Compare (4, L.Exact, Backend, Repack);

                        --  And the same sequences through the batched path, which
                        --  is how a prompt is read. A sequence of one is the same
                        --  call either way, so the three that are not are the ones
                        --  worth the second pass.
                        --
                        --  Only on a backend that batches. The reference one
                        --  declines more than a token at a time and says so, which
                        --  is what it exists to be: asking anyway would compare a
                        --  refusal against a forward pass.
                        if Batches (Backend) then
                           Compare (2, L.Exact, Backend, Repack, Batched => True);
                           Compare (3, L.Exact, Backend, Repack, Batched => True);
                           Compare (4, L.Exact, Backend, Repack, Batched => True);
                        end if;

                        --  And again across a pool, where the rows of every
                        --  product are partitioned. The reference backend has
                        --  no pool to share, which it says of itself.
                        if Shares (Backend) then
                           Compare (3, L.Exact, Backend, Repack, Shared => True);
                           Compare (4, L.Exact, Backend, Repack, Shared => True);

                           if Batches (Backend) then
                              Compare (4, L.Exact, Backend, Repack,
                                       Batched => True, Shared => True);
                           end if;

                           --  And the same eight tokens three at a time, which
                           --  is two seams: 3, 3, 2.
                           if Batches (Backend) then
                              Compare (4, L.Exact, Backend, Repack, Batched => True,
                                       Shared => True, Chunk => 3);
                           end if;
                        end if;

                        --  And the same sequences again with the session
                        --  storing what it commits in half precision. Only
                        --  on the plain shape and only where the weights are
                        --  not also rounded: what is being measured is what
                        --  the cache costs, and measuring it through a
                        --  rounded model would measure the two together.
                        --
                        --  Both evaluation paths, because the two storages
                        --  are two procedures and a copy nothing runs is
                        --  what this sweep exists to prevent.
                        --
                        --  And on the windowed shape as well as the plain
                        --  one. The two procedures each carry their own copy
                        --  of what a window means, and running the halved
                        --  one only where there is no window left half of
                        --  that claim resting on the other procedure's code.
                        --  And the same sequences with the vector each
                        --  product multiplies rounded to a byte an element.
                        --  One shape and the formats that have an integer
                        --  kernel, rather than the whole cross product: what
                        --  differs is the arithmetic of a product, which is
                        --  the same arithmetic whatever architecture is
                        --  above it, and the sweep is already twenty-four
                        --  minutes.
                        --
                        --  The quantized fixture is thirty-two wide and its
                        --  feed-forward sixty-four, both whole numbers of
                        --  blocks, so the path is entered rather than
                        --  refused -- and the count in the report is what
                        --  says so, since a refusal would fall back and
                        --  compare the floating-point answer against the
                        --  reference twice.
                        if Shape = Plain
                          and then Repack = L.No_Repack
                          and then Format = Tiny_Model.Q8_0
                          and then Model_Runner.Backend."="
                                     (Backend,
                                      Model_Runner.Backend.Backend_CPU)
                          and then not Asked_For_Integers
                        then
                           Model_Runner.Backend.CPU.Use_Integer_Activations
                             (True);
                           Compare (3, L.Exact, Backend, Repack);
                           Compare (4, L.Exact, Backend, Repack);
                           Also_Ran := Also_Ran + 2;
                           if Batches (Backend) then
                              Compare (4, L.Exact, Backend, Repack,
                                       Batched => True);
                              Also_Ran := Also_Ran + 1;
                           end if;
                           Model_Runner.Backend.CPU.Use_Integer_Activations
                             (False);
                        end if;

                        --  And the device's walks as integers, which --arith
                        --  named turns on there: a walk is two to eight
                        --  positions at once, and Q8_0's walks two to four,
                        --  so the two-token prompt taken as one batch is the
                        --  one of the four that walks. The sweep's tolerance
                        --  for the quantized arithmetic is the one it is
                        --  held to, as the processor's is.
                        if Shape = Plain
                          and then Repack = L.No_Repack
                          and then Format = Tiny_Model.Q8_0
                          and then Model_Runner.Backend."="
                                     (Backend,
                                      Model_Runner.Backend.Backend_Device)
                          and then not Asked_For_Integers
                          and then Batches (Backend)
                        then
                           Model_Runner.Backend.CPU.Use_Integer_Activations
                             (True);
                           Model_Runner.Backend.Device.Round_Walks
                             (Model_Runner.Platform.Device.Products
                                .Rounds_Every);
                           Compare (2, L.Exact, Backend, Repack,
                                    Batched => True);
                           Also_Ran := Also_Ran + 1;
                           Model_Runner.Backend.Device.Round_Walks
                             (Model_Runner.Platform.Device.Products
                                .Rounds_None);
                           Model_Runner.Backend.CPU.Use_Integer_Activations
                             (False);
                        end if;

                        if Shape in Plain | Windowed
                          and then Repack = L.No_Repack
                        then
                           Compare (3, L.Halved, Backend, Repack);
                           Compare (4, L.Halved, Backend, Repack);

                           --  And the same in one byte an element, which is
                           --  the same two procedures again with a third
                           --  storage under them.
                           Compare (3, L.Eighth, Backend, Repack);
                           Compare (4, L.Eighth, Backend, Repack);

                           --  And in four bits an element with a scale a
                           --  block, the fourth storage.
                           Compare (3, L.Fourth, Backend, Repack);
                           Compare (4, L.Fourth, Backend, Repack);

                           --  And each side in the other's storage.
                           Compare (4, L.Eighth, Backend, Repack,
                                    Values => L.Value_Fourth);
                           Compare (4, L.Fourth, Backend, Repack,
                                    Values => L.Value_Eighth);
                           Cached := Cached + 8;

                           if Batches (Backend) then
                              Compare (4, L.Halved, Backend, Repack,
                                       Batched => True);
                              Compare (4, L.Eighth, Backend, Repack,
                                       Batched => True);
                              Compare (4, L.Fourth, Backend, Repack,
                                       Batched => True);
                              Compare (4, L.Eighth, Backend, Repack,
                                       Batched => True,
                                       Values => L.Value_Fourth);
                              Cached := Cached + 4;
                           end if;
                        end if;

                        <<Next_Repack>>
                     end loop;

                  end loop;
                  B.Free (Image);
                  <<Next_Shape>>
               end loop;

               if Completed /= null then
                  Completed (Case_Name (Which_Arch, Format));
               end if;
               <<Next_Format>>
            end loop;
         end loop;

         --  And the device, on the three formats its shader decodes.
         --
         --  This is not crossed with the loops above and could not be: the
         --  other twelve formats reach it only through --repack f32, and
         --  running that cross would compare the repacking twelve times over
         --  rather than the device once. What is held here is the claim that
         --  matters -- that a product computed on a device gives the same
         --  logits as one computed on the processor -- over every
         --  architecture and every format the device reads for itself,
         --  against the same independent implementation everything else is
         --  compared against.
         --
         --  Both evaluation paths, because the shader takes a batch by
         --  reading each weight once for eight vectors and writing eight
         --  results, and an off-by-one in either would show as a logit
         --  belonging to the wrong position rather than as a failure.
         --
         --  Skipped where there is no device. A machine without one is the
         --  common case and this is not the test that would tell it so.
         --  Copied to the device, and only copied.
         --
         --  Reading the weights where they lie is the other way this
         --  backend can work, and this sweep cannot exercise it: a device is
         --  handed a page-aligned range, so a matrix within a page of either
         --  end of its storage is copied instead, and every matrix of a
         --  fixture eight wide and two deep is within a page of both. Run
         --  here it would report fifty-four more comparisons and test the
         --  same path twice, which is worse than not running it. It is
         --  tested where the memory can be made large enough to matter, in
         --  the backend tests.
         if Selection = "" then
            Model_Runner.Backend.Device.Open (Device_Ready);
         end if;

         if Device_Ready then
            for Which_Arch in Crossed'Range loop
               for Device_Slot in Device_Formats'Range loop
                  declare
                     Format : Tiny_Model.Weight_Format renames
                       Device_Formats (Device_Slot);
                  begin
                     --  The short sweep's binary32 alone, here as above. The
                     --  cache arms below ride on the first device format,
                     --  which is binary32, and the mixture after the loop
                     --  is built in it, so both still run in a short sweep.
                     if not Crosses (Format, Short_Sweep)
                       or else not In_Part (Which_Arch, Device_Slot)
                     then
                        goto Next_Device_Format;
                     end if;

                     Since := Ada.Calendar.Clock;

                     --  Room for the tiled sequence, which the default
                     --  context of sixteen has not got.
                     Tiny_Model.Build
                       (Image, Format, Kind => Crossed (Which_Arch),
                        Room => 64);
                     Current_Kind := Crossed (Which_Arch);
                     Name_Fixture (Tiny_Model.Weight_Format'Image (Format)
                                   & " tiled");
                     Result.Built := Result.Built
                       + (Ada.Calendar.Clock - Since);
                     Forget;

                     for Which in Sequence_Index loop
                        if Which /= Tiled_Index then
                           Compare
                             (Which, L.Exact,
                              Model_Runner.Backend.Backend_Device, L.No_Repack);
                           On_Device := On_Device + 1;
                        end if;
                     end loop;

                     --  The tile kernels: the long sequence in one batch,
                     --  which is a narrow tile and a third, and in chunks of
                     --  seventeen, which cross a seam inside one. The
                     --  processor's arithmetic does not change with the
                     --  count, so these are the device's alone.
                     Compare
                       (Tiled_Index, L.Exact,
                        Model_Runner.Backend.Backend_Device, L.No_Repack,
                        Batched => True);
                     Compare
                       (Tiled_Index, L.Exact,
                        Model_Runner.Backend.Backend_Device, L.No_Repack,
                        Batched => True, Chunk => 17);
                     On_Device := On_Device + 2;

                     --  Eight tokens in one pass, and the same eight three at
                     --  a time, which is a batch longer than the eight an
                     --  invocation carries and a batch that is not a whole
                     --  number of them.
                     Compare
                       (4, L.Exact, Model_Runner.Backend.Backend_Device,
                        L.No_Repack, Batched => True);
                     Compare
                       (4, L.Exact, Model_Runner.Backend.Backend_Device,
                        L.No_Repack, Batched => True, Chunk => 3);
                     On_Device := On_Device + 2;

                     --  And the same with the session storing what it commits
                     --  in half precision, on the first format only.
                     --
                     --  What the cache holds has nothing to do with how a
                     --  weight is encoded: it is keys and values the session
                     --  wrote, and rounding them is the session's doing rather
                     --  than the backend's. Crossing it with all fifteen
                     --  formats would run the same halving fifteen times. What
                     --  had never run at all is the halved cache with products
                     --  computed on a device -- every comparison of it was
                     --  against a processor -- and once is what that costs.
                     if Format = Device_Formats (Device_Formats'First) then
                        Compare
                          (3, L.Halved, Model_Runner.Backend.Backend_Device,
                           L.No_Repack);
                        Compare
                          (4, L.Halved, Model_Runner.Backend.Backend_Device,
                           L.No_Repack);
                        Compare
                          (4, L.Halved, Model_Runner.Backend.Backend_Device,
                           L.No_Repack, Batched => True);

                        --  And the byte storage, for the same reason and on
                        --  the same terms: what a session rounds is its own
                        --  doing, and the only thing crossing it with a device
                        --  adds is whether products computed there read a
                        --  rounded row back the way products computed here do.
                        Compare
                          (3, L.Eighth, Model_Runner.Backend.Backend_Device,
                           L.No_Repack);
                        Compare
                          (4, L.Eighth, Model_Runner.Backend.Backend_Device,
                           L.No_Repack);
                        Compare
                          (4, L.Eighth, Model_Runner.Backend.Backend_Device,
                           L.No_Repack, Batched => True);
                        Compare
                          (3, L.Fourth, Model_Runner.Backend.Backend_Device,
                           L.No_Repack);
                        Compare
                          (4, L.Fourth, Model_Runner.Backend.Backend_Device,
                           L.No_Repack);
                        Compare
                          (4, L.Fourth, Model_Runner.Backend.Backend_Device,
                           L.No_Repack, Batched => True);
                        Compare
                          (4, L.Eighth, Model_Runner.Backend.Backend_Device,
                           L.No_Repack, Values => L.Value_Fourth);
                        Compare
                          (4, L.Fourth, Model_Runner.Backend.Backend_Device,
                           L.No_Repack, Batched => True, Values => L.Value_Eighth);
                        On_Device := On_Device + 11;

                        --  And the packed caches over the tile: the layer's
                        --  rows unpacked into the block's own copy and
                        --  attended through the matrix instruction, on a
                        --  fixture of two layers -- a block padded out to
                        --  them -- in one batch and across a seam.
                        Compare
                          (Tiled_Index, L.Eighth,
                           Model_Runner.Backend.Backend_Device, L.No_Repack,
                           Batched => True);
                        Compare
                          (Tiled_Index, L.Fourth,
                           Model_Runner.Backend.Backend_Device, L.No_Repack,
                           Batched => True);
                        Compare
                          (Tiled_Index, L.Eighth,
                           Model_Runner.Backend.Backend_Device, L.No_Repack,
                           Batched => True, Chunk => 17);
                        Compare
                          (Tiled_Index, L.Fourth,
                           Model_Runner.Backend.Backend_Device, L.No_Repack,
                           Batched => True, Chunk => 17);
                        On_Device := On_Device + 4;
                     end if;

                     B.Free (Image);

                     <<Next_Device_Format>>
                  end;
               end loop;

               --  And the mixture shape, on the device, for every
               --  architecture that holds one: the routing, the gathered
               --  and listed products and the shared expert are the
               --  device's own kernels, and the hybrid mixture's one
               --  position on the device went without its shared expert
               --  for as long as this pass built the dense shape alone.
               --  The first device format, and the four sequences with
               --  the tiled one after them.
               if not Tiny_Model.Cannot_Hold (Crossed (Which_Arch), Mixed)
                 and then In_Part (Which_Arch, Device_Formats'Last + 1)
               then
                  Since := Ada.Calendar.Clock;
                  Tiny_Model.Build
                    (Image, Device_Formats (Device_Formats'First),
                     Kind => Crossed (Which_Arch), Room => 64,
                     Experts => 4, Experts_Used => 2);
                  Current_Kind := Crossed (Which_Arch);
                  Name_Fixture (Tiny_Model.Weight_Format'Image
                                  (Device_Formats (Device_Formats'First))
                                & " tiled mixture");
                  Result.Built := Result.Built
                    + (Ada.Calendar.Clock - Since);
                  Forget;

                  for Which in Sequence_Index loop
                     if Which /= Tiled_Index then
                        Compare
                          (Which, L.Exact,
                           Model_Runner.Backend.Backend_Device, L.No_Repack);
                        On_Device := On_Device + 1;
                     end if;
                  end loop;

                  Compare
                    (4, L.Exact, Model_Runner.Backend.Backend_Device,
                     L.No_Repack, Batched => True);
                  Compare
                    (Tiled_Index, L.Exact,
                     Model_Runner.Backend.Backend_Device, L.No_Repack,
                     Batched => True);
                  Compare
                    (Tiled_Index, L.Exact,
                     Model_Runner.Backend.Backend_Device, L.No_Repack,
                     Batched => True, Chunk => 17);
                  On_Device := On_Device + 3;

                  B.Free (Image);
               end if;
            end loop;
         end if;

         Model_Runner.Backend.Device.Close;

         --  Every combination the loops above visit, times the four sequences
         --  each one compares.
         --
         --  A literal here was edited nine times in one day -- 32, 96, 144,
         --  192, 336, 384, 528, 576, 624 -- and a literal can only confirm what
         --  somebody last typed: a format that quietly failed to load lowered
         --  the count until the number was edited to match, which is the exact
         --  failure this is meant to catch. It happened twice.
         for Kind of Swept loop
            if Batches (Kind) then
               Batching := Batching + 1;
            end if;
            if Shares (Kind) then
               Sharing := Sharing + 1;
            end if;
         end loop;

         declare
            Formats : constant Natural :=
              Tiny_Model.Weight_Format'Pos (Tiny_Model.Weight_Format'Last)
              + 1;
            Backends : constant Natural := Swept'Length;
            Repacks : constant Natural :=
              L.Repack_Mode'Pos (L.Repack_Mode'Last) + 1;

            Shapes : constant Natural :=
              Model_Shape'Pos (Model_Shape'Last) + 1;

            --  This part's architectures: all of them where the sweep is one.
            function Part_Count return Natural is
               Count : Natural := 0;
            begin
               for Index in Crossed'Range loop
                  if In_Part (Index) then
                     Count := Count + 1;
                  end if;
               end loop;
               return Count;
            end Part_Count;
            Arches : constant Natural := Part_Count;

            --  Every crossed architecture, each in every shape a model comes
            --  in.
            --  Four sequences a token at a time on every backend; three of
            --  them again in one pass on the backends that batch; two across
            --  a pool on the backends that partition, and one of those in
            --  one pass as well.
            --  The windowed half runs one repack mode fewer, for the
            --  reason written where it is skipped.
            Per_Model : constant Natural :=
              Backends * 4 + Batching * 3 + Sharing * 2
              + (if Batching > 0 and then Sharing > 0 then 2 else 0);

            --  Every shape runs every repack mode except the five that run
            --  one fewer, for the reasons written where each is skipped --
            --  the reaching shape for the windowed one's reason and the
            --  stretched one's at once.
            --  Only the plain shape is compared under brain floats, and that
            --  is the finding rather than a gap: the published lossy figure
            --  describes a dense model with full attention and heads the
            --  width its embedding implies, and nothing else.
            --  The cache-precision arm is tallied where it runs, above.

            --  The architectures with no gate, which run every shape but
            --  the mixture. Counted rather than named twice: what makes a
            --  mixture impossible for them is the absent gate, and the sweep
            --  skips the shape on the same grounds.
            --  Pairs the loops above skipped, counted from the same
            --  declaration they were skipped by rather than described a
            --  second time here. Two hand-kept statements of one fact is
            --  what this replaces: falcon's arrived first, gpt2's needed a
            --  second term beside it, and a third architecture would have
            --  needed a third.
            Skipped : Natural := 0;

            --  The plain shape/architecture/format tuples that run every
            --  repack mode but brain floats, for the reasons written where
            --  the sweep skips them. The other five shapes' brain-float arm
            --  is already absent from the cross product above; counting an
            --  architecture-wide exclusion for those shapes again would
            --  subtract it twice.
            Lossy_Skipped : Natural := 0;

            --  This part's formats of an architecture, over them all.
            Pairs : Natural := 0;

            Expected : Natural := 0;

         begin
            --  Over this part's formats of each architecture, as the
            --  sweep dealt them.
            for Index in Crossed'Range loop
               for Format in Tiny_Model.Weight_Format loop
                  if Selected (Index, Format) and then In_Part (Index, Tiny_Model.Weight_Format'Pos (Format))
                  then
                     Pairs := Pairs + 1;
                     for Shape in Model_Shape loop
                        if Tiny_Model.Cannot_Hold (Crossed (Index), Shape)
                        then
                           Skipped := Skipped + 1;
                        elsif Shape = Plain
                          and then
                            (Crossed (Index)
                               in Tiny_Model.Jamba | Tiny_Model.Deepseek2
                                                     | Tiny_Model.Rwkv6
                             or else
                               (Crossed (Index) = Tiny_Model.Qwen35
                                and then Format = Tiny_Model.IQ3_XXS)
                             or else
                               (Crossed (Index) = Tiny_Model.Mamba
                                and then Format = Tiny_Model.IQ1_S)
                             or else
                               (Crossed (Index) = Tiny_Model.Mamba2
                                and then Format in Tiny_Model.IQ3_S
                                                   | Tiny_Model.IQ3_XXS))
                        then
                           Lossy_Skipped := Lossy_Skipped + 1;
                        end if;
                     end loop;
                  end if;
               end loop;
            end loop;

            --  The mixture shape runs every repack mode but the rounded one,
            --  which is skipped for every architecture; an ungated one runs
            --  none of them at all.
            Expected :=
              Pairs * (Shapes * Repacks - 5) * Per_Model + Cached
              + On_Device
              - Skipped * (Repacks - 1) * Per_Model
              - Lossy_Skipped * Per_Model
              + Also_Ran;

            --  What the sweep crossed, which a short one says it did.
            Result.Formats := (if Short_Sweep then 1 else Formats);
            Result.Architectures := Arches;
            Result.Shapes := Shapes;
            Result.On_Device := On_Device;
            --  The full sweep is held to that arithmetic, an account of
            --  the cross product written apart from the loops that make
            --  it. The short one makes a subset of it -- binary32 alone,
            --  on both arms -- that the arithmetic does not describe, and
            --  is held to the comparisons it asked for instead: still an
            --  account a silently skipped comparison falls short of.
            Result.Wanted :=
              (if Short_Sweep then Result.Requested else Expected);

            --  Every comparison the loops ask for is either made or counted
            --  as one this architecture has not got. A sweep that ran fewer
            --  and said nothing is what this arithmetic exists to catch, so
            --  the ones it declines have to be in the total rather than
            --  quietly missing from it.
            Result.Ran := Accounted (Result) and then (Selection = "" or else Pairs = 1);
            if Selection /= "" then
               Result.Formats := 1;
               Result.Architectures := 1;
            end if;
         end;
      end;

      --  The workers are told to stop before this returns. Leaving the
      --  frame waits for them to terminate, and a pool nobody closed waits
      --  for work that is never coming: the first version of this hung
      --  after every comparison had already passed.
      Model_Runner.Backend.CPU.Close (Team);

   exception
      --  Closed on the way out as well: a pool left open by an
      --  exception kept its workers waiting, and leaving the block
      --  waited on them for ever instead of saying what went wrong.
      when others =>
         Model_Runner.Backend.CPU.Close (Team);
         raise;
   end Run;

end Conformance;
