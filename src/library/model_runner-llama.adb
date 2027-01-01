with System.Machine_Code;
with System.Atomic_Operations.Integer_Arithmetic;
with Ada.Strings.Fixed;
with Ada.Real_Time;
with Ada.Exceptions;
with Ada.Unchecked_Deallocation;

with System.Storage_Elements;

with Model_Runner.Arithmetic;
with Model_Runner.Cache_Codecs.Transformed_Four_Bit;
with Model_Runner.Conversation;
with Model_Runner.Delta_Rule;
with Model_Runner.Backend.Device;
with Model_Runner.Backend.Reference;
with Model_Runner.Quantization.Integers;
with Model_Runner.GGUF;
with Model_Runner.Quantization.Interleave;
with Model_Runner.Zeroed_Storage;

package body Model_Runner.Llama is

   --  Metadata tables stay in mapped host storage; only actual products
   --  enter the backend matrix-residency inventory.
   function Inkling_Matrix_Role (Role : Inkling_Weight_Role) return Boolean is
     (Role in Inkling_Query .. Inkling_Attention_Gate
        | Inkling_Sink | Inkling_Relative | Inkling_Key_Dynamic | Inkling_Value_Dynamic
        | Inkling_Attention_Depth | Inkling_Feed_Depth | Inkling_Message_Query
        | Inkling_Q_Down .. Inkling_FFN_Forget);

   package Q4T renames Model_Runner.Cache_Codecs.Transformed_Four_Bit;

   --  A counter the workers of a pool job take items from.
   type Take_Counter is new Integer with Atomic;
   package Takes is new System.Atomic_Operations.Integer_Arithmetic
     (Take_Counter);

   ------------------------
   -- Expert_Cache_Stats --
   ------------------------

   function Expert_Cache_Stats
     (Item : Session) return Expert_Cache_Statistics
   is
      Counts : constant Model_Runner.Expert_Cache.Statistics :=
        Model_Runner.Expert_Cache.Current_Statistics (Item.Expert_Policy);
      Largest : Interfaces.Unsigned_64 := 0;
   begin
      if Item.Inkling_Layer_Scale_Bytes /= null then
         for Bytes of Item.Inkling_Layer_Scale_Bytes.all loop
            Largest := Interfaces.Unsigned_64'Max (Largest, Bytes);
         end loop;
      end if;
      return
        (Observations => Counts.Observations,
         Hits         => Counts.Hits,
         Misses       => Counts.Misses,
         Promotions   => Counts.Promotions,
         Evictions    => Counts.Evictions,
         Admissions   => Item.Expert_Cache_Admissions,
         Device_Runs  => Item.Expert_Cache_Device_Runs,
         Batched_Device_Aggregations => Item.Inkling_Batched_Reductions,
         Metadata_Bytes => Item.Inkling_Scale_Bytes,
         Largest_Metadata_Layer => Largest,
         Replayed_Tokens => Item.Inkling_Replayed_Tokens,
         Work_Plan_Hits => Item.Inkling_Plan_Hits,
         Work_Plan_Misses => Item.Inkling_Plan_Misses,
         Resident_Bytes => Item.Expert_Cache_Used,
         Reserve_Bytes  =>
           (if Item.Owner = null then 0 else Item.Owner.Expert_Cache_Room));
   end Expert_Cache_Stats;

   --  See Set_Stream_Least.
   Stream_Least : Positive := Stream_Least_Default;

   --  See Set_Host_Depth_Most.
   Host_Depth_Most : Natural := Host_Depth_Most_Default;

   --  The most positions a batch may hold beside a window: a sliding
   --  layer's cells are its window and this and the rewind slack, since a
   --  batch is written whole before anything reads it. A mixture's batch
   --  is the long one, so its cells are counted for it; any other model's
   --  windowed batch stays at Max_Batch.
   function Window_Margin (Settings : Configuration) return Positive
   is (Positive'Min
         ((if Settings.Experts > 0 then Streamed_Batch else Max_Batch),
          (if Settings.Window_Batch > 0 then Settings.Window_Batch
           else Positive'Last)));

   --  The most a call takes where the model reads its prompts on the
   --  device (Qwen4_Device): its layers' matrices are copied over once a
   --  call, 16.4 GB of them, so a call is as long as the device's rooms
   --  for it let -- at 4,096 positions 1.2 GB of answers, the result room
   --  dealt again within a layer (Products.Run's Plan_Reuse) -- and a
   --  prompt of 2,218 is one call where it was two, each copying them.
   Qwen4_Device_Most : constant := 4_096;

   --  A mixture whole on the device takes the long batch too: each batch
   --  walks every expert stack once, and a 533-token prompt cut 512 and
   --  21 paid a second walk for the 21 -- Mellum 596 -> 665 tokens a
   --  second, qwen3.6's 2,163 376 -> 445. Never more than a window's
   --  margin, which the cells were counted for: a batch past it wrote over
   --  cells the batch still read, and Mellum's 2,268-token prompt
   --  disagreed from position 1,536 on.
   function Batch_Limit (Item : Model'Class) return Positive
   is (Positive'Min
         (Item.Batch_Cap,
          Positive'Min
         ((if Item.Qwen4_Device then Qwen4_Device_Most
           elsif Item.Split_Feed and then Item.Settings.Experts = 0
           then Dense_Streamed_Batch
           elsif Item.Split_Feed then Streamed_Batch
           elsif Item.Settings.Experts > 0 then Streamed_Batch
           else Max_Batch),
          (if Item.Settings.Window > 0 then Window_Margin (Item.Settings)
           else Positive'Last))));

   function Batch_Limit (Item : Model'Class; Depth : Natural) return Positive
   is
      --  Depth at which the submission's fixed part and its attention take
      --  alike, and the depth the limit holds whole to (see the spec).
      Even_At : constant := 12_672;
      Held_To : constant := 16_384;

      --  And a split mixture's, whose layers attend one in four and are
      --  cheaper a position: Qwen3.6's longest submission at 2,048 was
      --  0.41 s from depth 16,447 and 0.74 from 31,957, about 0.08 s and
      --  0.021 s a thousand positions, so 1.31 s at 56k.
      Mixture_Even_At : constant := 3_900;
      Mixture_Held_To : constant := 56_000;
   begin
      if Item.Split_Feed and then Item.Settings.Experts > 0 then
         if Depth <= Mixture_Held_To then
            return Batch_Limit (Item);
         end if;
         return Positive'Max
           (64,
            Streamed_Batch * (Mixture_Even_At + Mixture_Held_To)
              / (Mixture_Even_At + Depth) / 64 * 64);
      end if;

      if not Item.Split_Feed or else Depth <= Held_To then
         return Batch_Limit (Item);
      end if;
      return Positive'Max
        (64,
         Dense_Streamed_Batch * (Even_At + Held_To) / (Even_At + Depth)
           / 64 * 64);
   end Batch_Limit;

   procedure Set_Stream_Least (Positions : Positive) is
   begin
      Stream_Least := Positions;
   end Set_Stream_Least;

   procedure Set_Host_Depth_Most (Positions : Natural) is
   begin
      Host_Depth_Most := Positions;
   end Set_Host_Depth_Most;

   use type Model_Runner.Tokenizer.Token_Id;
   use type Model_Runner.Numerics.Element_Count;
   use type System.Address;
   use type System.Storage_Elements.Integer_Address;

   procedure Free_Cells is
     new Ada.Unchecked_Deallocation (Cell_Counts, Cell_Counts_Access);

   procedure Free_Scale_Totals is new Ada.Unchecked_Deallocation
     (Inkling_Scale_Totals, Inkling_Scale_Totals_Access);
   procedure Free_Inkling_Decoded is new Ada.Unchecked_Deallocation
     (Inkling_Decoded_Array, Inkling_Decoded_Access);

   --  Whether a layer is one of the windowed ones of an architecture that
   --  windows some layers and not others. Asked whether or not the window
   --  survived being folded away against the context: the base a windowed
   --  layer turns on and its stretch are the layer's, not the window's.
   function Windowed_Layer
     (Settings : Configuration; Layer : Natural) return Boolean
   is (Settings.Alternating
       and then Layer <= Layer_Flags'Last
       and then Settings.Window_Layers (Layer));

   function Runtime_Layers (Settings : Configuration) return Natural
   is (if Settings.Kind = Inkling2_Loop then Settings.Inkling.Runtime_Layers else Settings.Layers);

   function Inkling_Conv_Room (Settings : Configuration) return Element_Count
   is (Element_Count (Settings.Inkling.Runtime_Layers)
       * Element_Count (Settings.Inkling.Convolution_Length - 1)
       * (2 * Element_Count (Settings.KV_Heads * Settings.Head_Size)
          + 2 * Element_Count (Settings.Embedding)));

   function Inkling_Work_Room (Settings : Configuration) return Element_Count
   is (19 * Element_Count (Settings.Embedding)
       + Element_Count (Settings.Heads)
         * (Element_Count (Settings.Inkling.Relative_Width) + Element_Count (Settings.Head_Size) + 1)
       + 2 * Element_Count (Settings.KV_Heads) * Element_Count (Settings.Inkling.Convolution_Length));

   --  Whether a layer slides a window.
   --
   --  The same rule Earliest applies, written once so that the two cannot
   --  disagree: a window at all, and not one of the layers the alternating
   --  architectures leave attending to everything.
   function Slides (Settings : Configuration; Layer : Natural) return Boolean
   is (Settings.Window > 0
       and then (not Settings.Alternating
                 or else Windowed_Layer (Settings, Layer)));

   --  Where a layer's keys, values and row scales begin.
   --
   --  A layer used to begin at its index times the whole context, because
   --  every layer held the whole context. They are different sizes now, so
   --  the beginnings are a running sum computed when the session opens and
   --  read from here rather than multiplied out at every use.
   function Keys_At (Item : Session; Layer : Natural) return Element_Count
   is (if Item.At_Keys = null then 0 else Item.At_Keys.all (Layer));

   function Values_At (Item : Session; Layer : Natural) return Element_Count
   is (if Item.At_Values = null then 0 else Item.At_Values.all (Layer));

   --  From one position's values to the next's: a value's width, or a
   --  key's where the values are the keys' rows (Values_In_Keys).
   function Value_Stride (Item : Session) return Element_Count
   is (Element_Count
         (if Item.Values_In_Keys
          then Key_Row_Width (Item.Owner.Settings)
          else Value_Row_Width (Item.Owner.Settings)));

   function Rows_At (Item : Session; Layer : Natural) return Element_Count
   is (if Item.At_Rows = null then 0 else Item.At_Rows.all (Layer));

   --  Where a position sits inside its layer.
   --
   --  Its distance from the lowest position that layer still holds. For a
   --  layer that holds everything that is the position itself, which is
   --  what this was before there was anything else.
   --
   --  A position below that is not held, and is read as the lowest the
   --  layer holds: what a window would see from there is gone. A shift
   --  that closes a hole across a slid layer's front leaves it so -- the
   --  origin at what was kept, the next position's window reaching
   --  before it -- and the difference went below zero.
   function Cell_Of
     (Item : Session; Layer : Natural; Position : Element_Count)
      return Element_Count
   is (if Item.Origin = null then Position
       else Element_Count'Max (Position, Item.Origin.all (Layer))
            - Item.Origin.all (Layer));

   --  The same reason the kernels give. Every activation and weight here
   --  came out of a model file, so a not-a-number or an infinity is possible
   --  input, and this package guards against it explicitly: a non-finite
   --  value found in a tensor is a diagnostic, and so is a non-finite logit.
   --  Validity checking raises when such a value is read, which is before
   --  any of those guards can run, so it would replace each diagnostic with
   --  an exception -- reported, since nothing may escape, as the engine
   --  finding a defect in itself. Bounds and range checking are untouched.
   pragma Suppress (Validity_Check);

   use type Model_Runner.Errors.Error_Code;
   use type Model_Runner.Kernels.Rotary_Sections;

   use type Interfaces.Unsigned_64;
   use type Model_Runner.Arithmetic.Checked;

   --  Record which carried chat format Chat holds; the empty string for the
   --  model's own template. Truncated to the room the record keeps, which
   --  every format name fits.
   procedure Set_Template_Format (Item : in out Model; Name : String);
   use type Model_Runner.Bytes.Byte_Count;
   use type Model_Runner.Bytes.Byte_Array_Access;
   use type Model_Runner.Numerics.Real;
   use type Model_Runner.Numerics.Wide_Real;
   use type Model_Runner.Bytes.Byte;
   use type Model_Runner.Tensors.Real_Array_Access;
   use type Model_Runner.Tensors.Half_Array_Access;

   function Key_Row_Width (Settings : Configuration) return Natural is
      Widest : Natural :=
        (if Settings.Kind = Gemma4 then 0 else Settings.KV_Heads * Settings.Head_Size);
   begin
      if Settings.Kind = Gemma4 then
         for Index in 0 .. Settings.Layers - 1 loop
            Widest := Natural'Max (Widest, KV_Heads_Of (Settings, Index) * Head_Of (Settings, Index));
         end loop;
      end if;
      return Widest;
   end Key_Row_Width;

   function Value_Row_Width (Settings : Configuration) return Natural is
      Widest : Natural :=
        (if Settings.Kind = Gemma4 then 0 else Settings.KV_Heads * Settings.Value_Size);
   begin
      if Settings.Kind = Gemma4 then
         for Index in 0 .. Settings.Layers - 1 loop
            Widest := Natural'Max (Widest, KV_Heads_Of (Settings, Index) * Value_Of (Settings, Index));
         end loop;
      end if;
      return Widest;
   end Value_Row_Width;

   --  Whether a paged device cache keeps a layer's values in its key rows,
   --  past its keys: where the two together are no wider than a row of
   --  keys, which a layer narrower than the widest is. Gemma 4's global
   --  layers, two heads of 512, hold 1,024 of keys and 1,024 of values in
   --  rows laid out for the windowed layers' eight heads of 256 -- 2,048
   --  of keys and 2,048 of values -- and filled half of every page; packed,
   --  their page is a row of keys a position, half a page (Page_Units).
   --  An exact or halved cache's own rows only; a packed cache, a latent
   --  read absorbed and a block keep theirs as they were, and so does any
   --  model whose rows of keys and of values differ in width.
   function Packs_Values
     (Settings : Configuration;
      Layer    : Natural;
      Held     : Cache_Precision;
      Paged    : Boolean) return Boolean
   is
      Own : constant Natural := Cache_Layer (Settings, Layer);
   begin
      return Paged
        and then Held in Exact | Halved
        and then not Settings.Latent_Attention
        and then Layer < Settings.Layers
        and then Own < Settings.Layers
        and then Key_Row_Width (Settings) = Value_Row_Width (Settings)
        and then KV_Heads_Of (Settings, Own)
                 * (Head_Of (Settings, Own) + Value_Of (Settings, Own))
                 <= Key_Row_Width (Settings);
   end Packs_Values;

   function Score_Scale (Settings : Configuration) return Real
   is (if Settings.Kind in Granite | Granite_MoE and then Settings.Attention_Mul /= 0.0
       then Settings.Attention_Mul
       --  Gemma4 scales nothing: its queries and keys are normalized a
       --  head before they meet, and the reference multiplies by one.
       elsif Settings.Kind = Gemma4 then 1.0
       else Real
         (1.0
          / Model_Runner.Numerics.Sqrt
              (Model_Runner.Numerics.Wide_Real
                 --  The 27B of each Gemma divides by the embedding over
                 --  the heads rather than by the head width -- 144 rather
                 --  than 128 -- as the reference does for the 27B by its
                 --  layer count: 46 for Gemma2, 62 for Gemma3.
                 (if ((Settings.Kind = Gemma3 and then Settings.Layers = 62)
                      or else (Settings.Kind = Gemma2 and then Settings.Layers = 46))
                     and then Settings.Heads > 0
                  then Settings.Embedding / Settings.Heads
                  --  Absorbed, the scores are the heads' own: their sums
                  --  run over the latent, their scale over the head.
                  else Head_Query_Width (Settings))))
         * Settings.Score_Gain);

   --  A view that says only how many rows DeepSeek's keys or values are:
   --  the device's whole layer reads their count off the views it is given
   --  for them, and makes them from the latent itself.
   function MLA_Rows
     (Up : Model_Runner.Tensors.View; Rows : Model_Runner.Numerics.Element_Count)
      return Model_Runner.Tensors.View
   is
      Result : Model_Runner.Tensors.View := Up;
   begin
      Result.Rows := Rows;
      return Result;
   end MLA_Rows;

   package A renames Model_Runner.Arithmetic;
   package B renames Model_Runner.Bytes;
   package C renames Model_Runner.Cancellation;
   package Containers renames Model_Runner.GGUF.Containers;
   package E renames Model_Runner.Errors;
   package K renames Model_Runner.Kernels;
   package Mem renames Model_Runner.Memory;
   package N renames Model_Runner.Numerics;
   package P renames Model_Runner.Progress;
   package T renames Model_Runner.Tensors;
   package Workers_CPU renames Model_Runner.Backend.CPU;

   --  For as long as one of these lives, the session's workers expect
   --  products to follow one another closely (Workers_CPU.Expect_Work), so
   --  they wait the longer, low-power while between them rather than
   --  parking: declared where an evaluation starts, it ends with it,
   --  however it ends.
   type Expecting_Work (Team : Workers_CPU.Pool_Reference) is
     new Ada.Finalization.Limited_Controlled with null record;

   overriding procedure Initialize (Guard : in out Expecting_Work);
   overriding procedure Finalize (Guard : in out Expecting_Work);

   overriding procedure Initialize (Guard : in out Expecting_Work) is
   begin
      if Workers_CPU."/=" (Guard.Team, null) then
         Workers_CPU.Expect_Work (Guard.Team.all);
      end if;
   end Initialize;

   overriding procedure Finalize (Guard : in out Expecting_Work) is
   begin
      if Workers_CPU."/=" (Guard.Team, null) then
         Workers_CPU.Expect_None (Guard.Team.all);
      end if;
   end Finalize;

   --  Which linear layer of the stack a layer is: how many linear layers
   --  come before it, which is where its state and its convolution's
   --  memory lie among the session's.
   function Linear_Ordinal
     (Settings : Configuration; Layer : Natural) return Natural
   is
      Count : Natural := 0;
   begin
      for Which in 0 .. Layer - 1 loop
         if Linear (Settings, Which) then
            Count := Count + 1;
         end if;
      end loop;

      return Count;
   end Linear_Ordinal;

   --  Where a linear layer's convolution memory begins: Conv_Kernel - 1
   --  positions' mixed projections, oldest first, Mix_Width apiece.
   --  Mamba's convolution runs over its inner width, the delta rule's over
   --  its mixed projection.
   --  Mamba convolves its inner width; Mamba2 convolves the inner width
   --  and its B and C beside it -- the block the in_projection lays out as
   --  one; the delta rule convolves its mixed projection.
   --  RWKV6 keeps two token-shift slots a layer -- the last position's ln1
   --  output for the time mix, its ln2 output for the channel mix -- as one
   --  memory of a single position (Conv_Kernel is two) that is twice the
   --  model width.
   function Conv_Width (Settings : Configuration) return Element_Count
   is (if Is_RWKV (Settings.Kind)
       then 2 * Element_Count (Settings.Embedding)
       elsif Is_Mamba2 (Settings.Kind)
       then Element_Count (Settings.Inner_Size)
            + 2 * Element_Count (Settings.Groups)
                * Element_Count (Settings.State_Size)
       elsif Pure_SSM (Settings.Kind) or else Is_Jamba (Settings.Kind)
       then Element_Count (Settings.Inner_Size)
       elsif Is_Lfm3 (Settings.Kind)
       then Element_Count (Settings.Embedding)
       else Element_Count (Mix_Width (Settings)));

   --  Mamba's state is a channel by a state, the delta rule's a value head
   --  by a state by a state.
   --  RWKV6's state is a matrix a head, the head's width by the head's
   --  width -- the linear attention it keeps instead of a cache.
   function State_Cells (Settings : Configuration) return Element_Count
   is (if Is_RWKV (Settings.Kind)
       then Element_Count (Settings.Ssm_Heads)
            * Element_Count (Settings.Head_Dim)
            * Element_Count (Settings.Head_Dim)
       elsif Pure_SSM (Settings.Kind) or else Is_Jamba (Settings.Kind)
       then Element_Count (Settings.Inner_Size)
            * Element_Count (Settings.State_Size)
       --  LFM3's convolution keeps its memory and no state beside it.
       elsif Is_Lfm3 (Settings.Kind)
       then 0
       else Element_Count (Settings.Value_Heads)
            * Element_Count (Settings.State_Size)
            * Element_Count (Settings.State_Size));

   function Conv_At
     (Settings : Configuration; Layer : Natural) return Element_Count
   is (Element_Count (Linear_Ordinal (Settings, Layer))
       * Element_Count (Settings.Conv_Kernel - 1)
       * Conv_Width (Settings));

   --  Where a linear layer's state begins within a slot: State_Size by
   --  State_Size a value head, the heads one after another, and within
   --  a head the state key-major -- row i holds S (i, j) for every j,
   --  contiguously -- so that every step of the rule is a row scaled
   --  into a running row.
   function State_At
     (Settings : Configuration; Layer : Natural) return Element_Count
   is (Element_Count (Linear_Ordinal (Settings, Layer)) * State_Cells (Settings));

   --  How many numbers all of a session's linear states take, and all of
   --  its convolution memories.
   function State_Room (Settings : Configuration) return Element_Count
   is (Element_Count (Linear_Ordinal (Settings, Settings.Layers))
       * State_Cells (Settings));

   function Conv_Room (Settings : Configuration) return Element_Count
   is (if Settings.Kind = Inkling2_Loop then Inkling_Conv_Room (Settings)
       else Element_Count (Linear_Ordinal (Settings, Settings.Layers))
       * Element_Count (Settings.Conv_Kernel - 1)
       * Conv_Width (Settings));

   --  How many numbers the records a check leaves take on the device, in a
   --  slot past every state: three rows a head -- a correction a column,
   --  the key, the decay -- where the heads are the width the device's
   --  rule holds in registers, the one that leaves records; none else.
   function Record_Room (Settings : Configuration) return Element_Count
   is (if Settings.State_Size = 128
       then State_Room (Settings) / Element_Count (Settings.State_Size) * 3
       else 0);

   --  Which slot of the ring holds the state a position reads: the one
   --  the position before it wrote. Kept_States + 1 slots, the one slot
   --  where nothing is kept.
   function State_Slot
     (Item : Session; Position : Natural) return Element_Count
   is (Element_Count (Position mod (Item.Kept_States + 1)));

   --  The three that shape a linear layer's numbers, in binary32 as the
   --  other runtime computes them.
   function Sigmoid (Value : Real) return Real
   is (Real (1.0 / (1.0 + N.Exp (N.Wide_Real (-Value)))));

   --  The integer-profile reference rounds transcendental results and
   --  each surrounding arithmetic stage to binary32. These are ordinary
   --  platform math functions, with no external model executor involved.
   function Reference_Exp (Value : Real) return Real
     with Import, Convention => C, External_Name => "expf";
   function Reference_Tanh (Value : Real) return Real
     with Import, Convention => C, External_Name => "tanhf";

   function Reference_Sigmoid (Value : Real) return Real is
     (if Value <= -88.72283935546875 then 0.0
      else 1.0 / (1.0 + Reference_Exp (-Value)));

   --  Padded reference attention uses the AVX-512 exponential polynomial,
   --  even with fewer than sixteen live positions. Evaluate one lane with
   --  the same binary32 FMAs; sinks and short depth softmax still use expf.
   function Reference_Attention_Exp (Value : Real) return Real is
      Coefficients : constant Real_Array :=
        [N.From_Bits (16#4B40_0000#), N.From_Bits (16#3FB8_AA3B#),
         N.From_Bits (16#35BF_BE8E#), N.From_Bits (16#3F31_7200#),
         N.From_Bits (16#3C07_2010#), N.From_Bits (16#3D2B_9F17#),
         N.From_Bits (16#3E2A_AF33#), N.From_Bits (16#3EFF_FEDB#),
         N.From_Bits (16#3F7F_FFF6#), 1.0];
      Result : Real;
      LF : constant Character := ASCII.LF;
   begin
      if Value < -104.0 then
         return 0.0;
      end if;
      if not Workers_CPU.Byte_Products then
         return Reference_Exp (Value);
      end if;
      System.Machine_Code.Asm
        ("vmovss %1, %%xmm0" & LF
         & "vmovss 0(%2), %%xmm1" & LF
         & "vfmadd231ss 4(%2), %%xmm0, %%xmm1" & LF
         & "vsubss 0(%2), %%xmm1, %%xmm1" & LF
         & "vfnmadd231ss 12(%2), %%xmm1, %%xmm0" & LF
         & "vfnmadd231ss 8(%2), %%xmm1, %%xmm0" & LF
         & "vmulss %%xmm0, %%xmm0, %%xmm2" & LF
         & "vmovss 20(%2), %%xmm3" & LF
         & "vfmadd231ss 16(%2), %%xmm0, %%xmm3" & LF
         & "vmovss 28(%2), %%xmm4" & LF
         & "vfmadd231ss 24(%2), %%xmm0, %%xmm4" & LF
         & "vfmadd231ss %%xmm3, %%xmm2, %%xmm4" & LF
         & "vmovss 36(%2), %%xmm5" & LF
         & "vfmadd231ss 32(%2), %%xmm0, %%xmm5" & LF
         & "vfmadd231ss %%xmm4, %%xmm2, %%xmm5" & LF
         & "vscalefss %%xmm1, %%xmm5, %%xmm5" & LF
         & "vmovss %%xmm5, %0" & LF
         & "vzeroupper",
         Outputs => [Real'Asm_Output ("=m", Result)],
         Inputs => [Real'Asm_Input ("m", Value),
                    System.Address'Asm_Input ("r", Coefficients (0)'Address)],
         Clobber => "ymm0,ymm1,ymm2,ymm3,ymm4,ymm5,cc,memory", Volatile => True);
      return Result;
   end Reference_Attention_Exp;

   procedure Draft_Vector_Exp (Values : in out Real_Array; Subtract : Real := 0.0) is
      Coefficients : constant Real_Array :=
        [N.From_Bits (16#4B40_0000#), N.From_Bits (16#3FB8_AA3B#),
         N.From_Bits (16#35BF_BE8E#), N.From_Bits (16#3F31_7200#),
         N.From_Bits (16#3C07_2010#), N.From_Bits (16#3D2B_9F17#),
         N.From_Bits (16#3E2A_AF33#), N.From_Bits (16#3EFF_FEDB#),
         N.From_Bits (16#3F7F_FFF6#), 1.0, -104.0, N.From_Bits (16#8000_0000#)];
      Blocks : constant Element_Count := (if Workers_CPU.Byte_Products then Values'Length / 16 else 0);
      LF : constant Character := ASCII.LF;
   begin
      if Blocks > 0 then
         System.Machine_Code.Asm
           ("movq %0, %%r8" & LF
            & "movq %1, %%r9" & LF
            & "movq %2, %%r10" & LF
            & "movq %3, %%r11" & LF
            & "vbroadcastss 0(%%r10), %%zmm16" & LF
            & "vbroadcastss 4(%%r10), %%zmm17" & LF
            & "vbroadcastss 8(%%r10), %%zmm18" & LF
            & "vbroadcastss 12(%%r10), %%zmm19" & LF
            & "vbroadcastss 16(%%r10), %%zmm20" & LF
            & "vbroadcastss 20(%%r10), %%zmm21" & LF
            & "vbroadcastss 24(%%r10), %%zmm22" & LF
            & "vbroadcastss 28(%%r10), %%zmm23" & LF
            & "vbroadcastss 32(%%r10), %%zmm24" & LF
            & "vbroadcastss 36(%%r10), %%zmm25" & LF
            & "vbroadcastss 40(%%r10), %%zmm26" & LF
            & "vbroadcastss 44(%%r10), %%zmm27" & LF
            & "vbroadcastss %4, %%zmm29" & LF
            & "1:" & LF
            & "vmovups (%%r8), %%zmm0" & LF
            & "vsubps %%zmm29, %%zmm0, %%zmm0" & LF
            & "vcmpps $17, %%zmm26, %%zmm0, %%k1" & LF
            & "vmovaps %%zmm16, %%zmm1" & LF
            & "vfmadd231ps %%zmm17, %%zmm0, %%zmm1" & LF
            & "vsubps %%zmm16, %%zmm1, %%zmm1" & LF
            & "vfnmadd231ps %%zmm19, %%zmm1, %%zmm0" & LF
            & "vfnmadd231ps %%zmm18, %%zmm1, %%zmm0" & LF
            & "vmulps %%zmm0, %%zmm0, %%zmm2" & LF
            & "vmovaps %%zmm21, %%zmm3" & LF
            & "vfmadd231ps %%zmm20, %%zmm0, %%zmm3" & LF
            & "vmovaps %%zmm23, %%zmm4" & LF
            & "vfmadd231ps %%zmm22, %%zmm0, %%zmm4" & LF
            & "vfmadd231ps %%zmm3, %%zmm2, %%zmm4" & LF
            & "vmovaps %%zmm25, %%zmm5" & LF
            & "vfmadd231ps %%zmm24, %%zmm0, %%zmm5" & LF
            & "vfmadd231ps %%zmm4, %%zmm2, %%zmm5" & LF
            & "vscalefps %%zmm1, %%zmm5, %%zmm5" & LF
            & "vxorps %%zmm28, %%zmm28, %%zmm28" & LF
            & "vmovaps %%zmm28, %%zmm5%{%%k1%}" & LF
            & "vmovups %%zmm5, (%%r8)" & LF
            & "addq $64, %%r8" & LF
            & "decq %%r9" & LF
            & "jnz 1b" & LF
            & "vzeroupper",
            Inputs => [System.Address'Asm_Input ("r", Values (Values'First)'Address),
                       Element_Count'Asm_Input ("r", Blocks),
                       System.Address'Asm_Input ("r", Coefficients (0)'Address),
                       System.Address'Asm_Input ("r", Coefficients'Address),
                       Real'Asm_Input ("m", Subtract)],
            Clobber => "r8,r9,r10,r11,zmm0,zmm1,zmm2,zmm3,zmm4,zmm5,k1,"
              & "zmm16,zmm17,zmm18,zmm19,zmm20,zmm21,zmm22,zmm23,zmm24,zmm25,"
              & "zmm26,zmm27,zmm28,zmm29,zmm30,cc,memory", Volatile => True);
      end if;
      for I in Blocks * 16 .. Values'Length - 1 loop
         Values (Values'First + I) := Reference_Attention_Exp (Values (Values'First + I) - Subtract);
      end loop;
   end Draft_Vector_Exp;

   procedure Draft_Vector_Activate (Gate : in out Real_Array; Up : Real_Array) is
      Coefficients : constant Real_Array :=
        [N.From_Bits (16#4B40_0000#), N.From_Bits (16#3FB8_AA3B#),
         N.From_Bits (16#35BF_BE8E#), N.From_Bits (16#3F31_7200#),
         N.From_Bits (16#3C07_2010#), N.From_Bits (16#3D2B_9F17#),
         N.From_Bits (16#3E2A_AF33#), N.From_Bits (16#3EFF_FEDB#),
         N.From_Bits (16#3F7F_FFF6#), 1.0, -104.0, N.From_Bits (16#8000_0000#)];
      Blocks : constant Element_Count := (if Workers_CPU.Byte_Products then Gate'Length / 16 else 0);
      LF : constant Character := ASCII.LF;
   begin
      pragma Assert (Up'Length >= Gate'Length);
      if Blocks > 0 then
         System.Machine_Code.Asm
           ("movq %0, %%r8" & LF
            & "movq %1, %%r9" & LF
            & "movq %2, %%r10" & LF
            & "movq %3, %%r11" & LF
            & "vbroadcastss 0(%%r10), %%zmm16" & LF
            & "vbroadcastss 4(%%r10), %%zmm17" & LF
            & "vbroadcastss 8(%%r10), %%zmm18" & LF
            & "vbroadcastss 12(%%r10), %%zmm19" & LF
            & "vbroadcastss 16(%%r10), %%zmm20" & LF
            & "vbroadcastss 20(%%r10), %%zmm21" & LF
            & "vbroadcastss 24(%%r10), %%zmm22" & LF
            & "vbroadcastss 28(%%r10), %%zmm23" & LF
            & "vbroadcastss 32(%%r10), %%zmm24" & LF
            & "vbroadcastss 36(%%r10), %%zmm25" & LF
            & "vbroadcastss 40(%%r10), %%zmm26" & LF
            & "vbroadcastss 44(%%r10), %%zmm27" & LF
            & "1:" & LF
            & "vmovups (%%r8), %%zmm0" & LF
            & "vmovaps %%zmm0, %%zmm30" & LF
            & "vxorps %%zmm27, %%zmm0, %%zmm0" & LF
            & "vcmpps $17, %%zmm26, %%zmm0, %%k1" & LF
            & "vmovaps %%zmm16, %%zmm1" & LF
            & "vfmadd231ps %%zmm17, %%zmm0, %%zmm1" & LF
            & "vsubps %%zmm16, %%zmm1, %%zmm1" & LF
            & "vfnmadd231ps %%zmm19, %%zmm1, %%zmm0" & LF
            & "vfnmadd231ps %%zmm18, %%zmm1, %%zmm0" & LF
            & "vmulps %%zmm0, %%zmm0, %%zmm2" & LF
            & "vmovaps %%zmm21, %%zmm3" & LF
            & "vfmadd231ps %%zmm20, %%zmm0, %%zmm3" & LF
            & "vmovaps %%zmm23, %%zmm4" & LF
            & "vfmadd231ps %%zmm22, %%zmm0, %%zmm4" & LF
            & "vfmadd231ps %%zmm3, %%zmm2, %%zmm4" & LF
            & "vmovaps %%zmm25, %%zmm5" & LF
            & "vfmadd231ps %%zmm24, %%zmm0, %%zmm5" & LF
            & "vfmadd231ps %%zmm4, %%zmm2, %%zmm5" & LF
            & "vscalefps %%zmm1, %%zmm5, %%zmm5" & LF
            & "vxorps %%zmm28, %%zmm28, %%zmm28" & LF
            & "vmovaps %%zmm28, %%zmm5%{%%k1%}" & LF
            & "vaddps %%zmm25, %%zmm5, %%zmm5" & LF
            & "vdivps %%zmm5, %%zmm30, %%zmm5" & LF
            & "vmulps (%%r11), %%zmm5, %%zmm5" & LF
            & "addq $64, %%r11" & LF
            & "vmovups %%zmm5, (%%r8)" & LF
            & "addq $64, %%r8" & LF
            & "decq %%r9" & LF
            & "jnz 1b" & LF
            & "vzeroupper",
            Inputs => [System.Address'Asm_Input ("r", Gate (Gate'First)'Address),
                       Element_Count'Asm_Input ("r", Blocks),
                       System.Address'Asm_Input ("r", Coefficients (0)'Address),
                       System.Address'Asm_Input ("r", Up (Up'First)'Address)],
            Clobber => "r8,r9,r10,r11,zmm0,zmm1,zmm2,zmm3,zmm4,zmm5,k1,"
              & "zmm16,zmm17,zmm18,zmm19,zmm20,zmm21,zmm22,zmm23,zmm24,zmm25,"
              & "zmm26,zmm27,zmm28,zmm29,zmm30,cc,memory", Volatile => True);
      end if;
      for I in Blocks * 16 .. Gate'Length - 1 loop
         declare
            At_Gate : constant Element_Count := Gate'First + I;
            Value : constant Real := Gate (At_Gate);
         begin
            Gate (At_Gate) := (Value / (1.0 + Reference_Attention_Exp (-Value))) * Up (Up'First + I);
         end;
      end loop;
   end Draft_Vector_Activate;

   procedure Draft_Exp (Values : in out Real_Array; Subtract : Real := 0.0) is
   begin
      if Workers_CPU.Byte_Products and then Values'Length >= 16 then
         Draft_Vector_Exp (Values, Subtract);
      else
         for Value of Values loop Value := Reference_Attention_Exp (Value - Subtract); end loop;
      end if;
   end Draft_Exp;

   procedure Draft_Activate (Gate : in out Real_Array; Up : Real_Array) is
   begin
      pragma Assert (Up'Length >= Gate'Length);
      if Workers_CPU.Byte_Products and then Gate'Length >= 16 then
         Draft_Vector_Activate (Gate, Up);
      else
         for I in Gate'Range loop
            Gate (I) := (Gate (I) / (1.0 + Reference_Attention_Exp (-Gate (I)))) * Up (Up'First + I - Gate'First);
         end loop;
      end if;
   end Draft_Activate;

   function Reference_Sum_Sixteen (Values : Real_Array) return Real is
      Eight : Real_Array (0 .. 7);
      Four : Real_Array (0 .. 3);
   begin
      pragma Assert (Values'Length = 16);
      for Index in Element_Count range 0 .. 7 loop
         Eight (Index) := Values (Values'First + Index + 8) + Values (Values'First + Index);
      end loop;
      for Index in Element_Count range 0 .. 3 loop
         Four (Index) := Eight (Index + 4) + Eight (Index);
      end loop;
      return (Four (2) + Four (0)) + (Four (3) + Four (1));
   end Reference_Sum_Sixteen;

   --  Depth mixing has at most five candidates, so the pinned reference
   --  takes its scalar expf tail and accumulates those results in binary64.
   procedure Reference_Depth_Softmax (Values : in out Real_Array; Ok : out Boolean) is
      Largest : Real := Real'First;
      Total : N.Wide_Real := 0.0;
   begin
      Ok := False;
      if Values'Length = 0 then
         return;
      end if;
      for Value of Values loop
         if not N.Is_Finite (Value) then
            return;
         end if;
         Largest := Real'Max (Largest, Value);
      end loop;
      for Value of Values loop
         Value := Reference_Exp (Value - Largest);
         Total := Total + N.Wide_Real (Value);
      end loop;
      declare
         Inverse : constant Real := Real (1.0 / Total);
      begin
         for Value of Values loop Value := Value * Inverse; end loop;
      end;
      Ok := True;
   end Reference_Depth_Softmax;

   --  The weight a shared expert's answer is added with: the sigmoid of
   --  the layer's own router row against the input, or one where the
   --  mixture keeps no such row.
   function Shared_Weight
     (Router : T.Real_Array_Access;
      Input  : Real_Array;
      At_Row : Element_Count) return Real
   is
      Gate : N.Wide_Real := 0.0;
   begin
      if Router = null then
         return 1.0;
      end if;
      for C in Router.all'Range loop
         Gate := Gate
           + N.Wide_Real (Input (At_Row + (C - Router.all'First)))
             * N.Wide_Real (Router.all (C));
      end loop;
      return Sigmoid (Real (Gate));
   end Shared_Weight;

   function Softplus (Value : Real) return Real
   is (if Value > 20.0 then Value
       else Real (N.Log (1.0 + N.Exp (N.Wide_Real (Value)))));

   --  Which matrix a view is, for a watcher. Declared here because the
   --  product wrappers below are above its body.
   function Named_As (Item : Model'Class; Which : T.View) return String;

   --  Tell a session's watcher what a product is about to read: an
   --  expert's slice as that expert of its stack, any other matrix by its
   --  own name, and nothing where the matrix has none.
   procedure Tell
     (Item   : Session;
      Weight : T.View;
      Values : Real_Array;
      Rows   : Element_Count);

   --  Bytes one cache element occupies, in each of the two storages a
   --  session may ask for. Exact is the correctness baseline every published
   --  figure is taken against; halved is what it says, and the conformance
   --  evidence this used to say it would need before being advertised is in
   --  the README.
   --  In sixteenths of a byte, since the four-bit cache is not a whole
   --  number of bytes an element: half a byte, and a scale of four bytes
   --  for every thirty-two -- ten sixteenths.
   Cache_Element_Sixteenths :
     constant array (Cache_Precision) of Interfaces.Unsigned_64 :=
       [Exact => 64, Halved => 32, Eighth => 16, Fourth => 10,
        Float_Eighth => 16, Transformed_Fourth => 10];

   --  The per-layer tensors jina-bert-v2's code variant carries and its text
   --  variant does not. Named here so that the loading below asks for
   --  all six by one list: a file with any of them has to carry every one.
   type Tensor_Name is access constant String;
   Jina_Code_Norms : constant array (1 .. 6) of Tensor_Name :=
     [new String'("attn_q_norm.weight"),
      new String'("attn_q_norm.bias"),
      new String'("attn_k_norm.weight"),
      new String'("attn_k_norm.bias"),
      new String'("attn_norm_2.weight"),
      new String'("attn_norm_2.bias")];

   --  Metadata keys are built once, here, so that no other package spells a
   --  tensor or metadata name.
   function Layer_Key (Index : Natural; Suffix : String) return String
   is ("blk." & Model_Runner.Text.Image (Long_Long_Integer (Index))
       & "." & Suffix);

   --  Metadata keys carry the architecture's own name, so the same reader
   --  finds llama.context_length in one file and qwen2.context_length in
   --  another without either name being written anywhere but here.
   function Model_Key
     (Kind : Architecture; Suffix : String) return String
   is (Architecture_Name (Kind) & "." & Suffix);

   procedure Deallocate_Layers is
     new Ada.Unchecked_Deallocation (Layer_Array, Layer_Array_Access);
   procedure Free_Light_List is
     new Ada.Unchecked_Deallocation (Light_List, Light_List_Access);

   procedure Deallocate_Experts is
     new Ada.Unchecked_Deallocation (Expert_Array, Expert_Array_Access);

   procedure Deallocate_History is
     new Ada.Unchecked_Deallocation (Token_History, Token_History_Access);
   procedure Deallocate_Notes is
     new Ada.Unchecked_Deallocation (Row_Notes, Row_Notes_Access);
   procedure Deallocate_Marks is
     new Ada.Unchecked_Deallocation (Rope_Marks, Rope_Marks_Access);

   --  The position a text token at Index turns by: what the mark before
   --  it says comes next, or the index itself where the model marks
   --  nothing. Past the last mark written, one more a position.
   function Rope_Next (Item : Session; Index : Natural) return Natural
   is (if Item.Marks = null or else Index = 0 then Index
       elsif Index <= Item.Marked then Item.Marks.all (Index - 1).Next
       elsif Item.Marked = 0 then Index
       else Item.Marks.all (Item.Marked - 1).Next + (Index - Item.Marked));

   --  What the position at Index turns by.
   function Place_At (Item : Session; Index : Natural) return K.Rotary_Place;

   function Turned_By
     (Item : Session; Index : Natural) return Model_Runner.Kernels.Rotary_Place
   is (Place_At (Item, Index));

   function Place_At (Item : Session; Index : Natural) return K.Rotary_Place
   is (if Item.Marks = null or else Index >= Item.Marked
         or else Index > Item.Marks.all'Last
       then K.Everywhere (Rope_Next (Item, Index))
       else Item.Marks.all (Index).Place);

   --  Write the mark for the position at Index: a text token's, or a
   --  given row's from where it stands in its picture. Nothing for a
   --  model that marks nothing.
   procedure Set_Mark
     (Item   : in out Session;
      Index  : Natural;
      Row    : Row_Place := (others => <>);
      Is_Row : Boolean := False)
   is
   begin
      if Item.Marks = null or else Index > Item.Marks.all'Last then
         return;
      end if;

      declare
         Text_At : constant Natural := Rope_Next (Item, Index);
         Start   : constant Natural :=
           (if not Is_Row or else Row.First or else Index = 0
            then Text_At
            else Item.Marks.all (Index - 1).Place.T);
      begin
         if Is_Row then
            Item.Marks.all (Index) :=
              (Place => (T => Start, H => Start + Row.Row, W => Start + Row.Column),
               Next  => Start + Row.Advance);
         else
            Item.Marks.all (Index) :=
              (Place => K.Everywhere (Text_At), Next => Text_At + 1);
         end if;
      end;

      if Index >= Item.Marked then
         Item.Marked := Index + 1;
      end if;
   end Set_Mark;

   ---------------------------------------------------------------------------
   --  Configuration
   ---------------------------------------------------------------------------

   --  Read and validate the architecture metadata.
   -------------------
   -- Apply_Stretch --
   -------------------

   --  Put what the caller asked of the rotation over what the file said.
   --
   --  Everything here was already read out of files and already runs. A
   --  model whose author wrote `rope.scaling.type` is stretched; a model
   --  whose author did not could not be stretched by anyone, which is a
   --  decision the file was making on the reader's behalf and had no
   --  business making. This is the same set of numbers, asked for.
   --
   --  EACH IS APPLIED ONLY WHERE IT WAS NAMED. Asking for a factor and
   --  nothing else takes the file's own band and attenuation with it, so a
   --  caller who wants twice the context of a Yarn model says so in one
   --  number and keeps everything the author tuned.
   procedure Apply_Stretch
     (Settings : in out Configuration;
      Ask      : Rotary_Request;
      Status   : out E.Error_Info)
   is
      --  Whether anything at all was asked for. A record of zeros is what
      --  every caller before this passed and means the file decides.
      Asked : constant Boolean :=
        Ask.Kind /= Unasked
        or else Ask.Factor /= 0.0
        or else Ask.Base /= 0.0
        or else Ask.Original /= 0
        or else Ask.Beta_Fast /= 0.0
        or else Ask.Beta_Slow /= 0.0
        or else Ask.Attenuation /= 0.0;
   begin
      Status := E.Success;

      if not Asked then
         return;
      end if;

      --  A model that turns nothing cannot be stretched, and the refusal
      --  says which model rather than which key. GPT2 and Bert learn a row
      --  a position and hold as many rows as they were trained with: there
      --  is no angle to turn by a different amount, and a caller asking for
      --  one has misunderstood the model rather than mistyped a number.
      if Settings.Rotary = 0 then
         Status := E.Make (E.Arch_Rotation_Not_Stretchable);
         E.Add_Text
           (Status, "architecture", Architecture_Name (Settings.Kind),
            E.Param_Identifier);
         return;
      end if;

      --  The kind. A factor named with no kind is the linear stretch, which
      --  is what a bare factor has always meant -- the key predates there
      --  being more than one kind of stretch, and so does the habit.
      case Ask.Kind is
         when Unasked =>
            if Ask.Factor /= 0.0 then
               Settings.Scaling.Kind := K.Linear;
            end if;

         when As_Trained =>
            Settings.Scaling.Kind := K.Unscaled;

         when Linear_Stretch =>
            Settings.Scaling.Kind := K.Linear;

         when Yarn_Stretch =>
            Settings.Scaling.Kind := K.Yarn;
      end case;

      --  The factor, as a person states it: two is twice the context. What
      --  the kernels hold is its reciprocal, because that is what a file
      --  states and what the arithmetic multiplies by.
      if Ask.Factor /= 0.0 then
         Settings.Scaling.Frequency := 1.0 / Ask.Factor;
      end if;

      if Ask.Base /= 0.0 then
         Settings.Rope_Base := Ask.Base;
      end if;

      if Ask.Beta_Fast /= 0.0 then
         Settings.Scaling.Beta_Fast := Ask.Beta_Fast;
      end if;

      if Ask.Beta_Slow /= 0.0 then
         Settings.Scaling.Beta_Slow := Ask.Beta_Slow;
      end if;

      if Ask.Attenuation /= 0.0 then
         Settings.Scaling.Attenuation := Ask.Attenuation;
      end if;

      --  What Yarn derives its ramp from. A caller who asked for Yarn and
      --  did not say what it was trained on means the context the file
      --  states, which is the same rule the file path takes.
      if Ask.Original /= 0 then
         Settings.Scaling.Original := Ask.Original;
      elsif K."=" (Settings.Scaling.Kind, K.Yarn)
        and then Settings.Scaling.Original = 0
      then
         Settings.Scaling.Original := Settings.Context_Length;
      end if;

      --  And the one consequence: a model stretched by request may be
      --  opened at a context longer than the one it was trained on. A model
      --  that was not may not, which is the rule as it was, and a request
      --  for the rotation as trained is a request to keep that rule.
      Settings.Stretched := not K."=" (Settings.Scaling.Kind, K.Unscaled);
   end Apply_Stretch;

   procedure Inkling_Tensors
     (Item : in out Model; Source : Containers.Container;
      Settings : Configuration; Load : Boolean; Status : out E.Error_Info);

   --  Qwen4's tensors, checked against the configuration and, where Load
   --  says, resolved into the model: every tensor the file carries is
   --  accounted for; the first prediction block read into Next.
   procedure Qwen4_Tensors
     (Item : in out Model; Source : Containers.Container;
      Settings : Configuration; Load : Boolean; Status : out E.Error_Info);

   --  A Qwen4 session's state: allocated for Capacity positions and
   --  cleared (Open), cleared again (Reset, a rewind to the front), and
   --  released (Close).
   procedure Open_Qwen4 (Item : in out Session; Settings : Configuration; Capacity : Natural;
                         Status : out E.Error_Info);
   procedure Clear_Qwen4 (Item : in out Session);
   procedure Close_Qwen4 (Item : in out Session);

   --  Its batch rooms made room for Rows positions (Fit), where they hold
   --  fewer -- only those a batch read on the device uses, where
   --  Device_Only; and the most positions a call of Qwen4_Evaluate takes.
   procedure Fit_Qwen4 (Item : in out Session; Settings : Configuration; Rows : Element_Count;
                        Status : out E.Error_Info; Device_Only : Boolean := False);
   Qwen4_Batch_Most : constant := 512;

   --  The cells a Qwen4 attention layer's cache holds for Capacity
   --  positions: one more, for the prediction block, whose cell for a
   --  position is the next one's (llama.cpp pairs the token at p with
   --  the trunk's state at p - 1 and writes it at p).
   function Qwen4_Cells (Capacity : Natural) return Natural is (Capacity + 1);

   --  The attention layers a Qwen4 session caches: the trunk's full ones,
   --  and the prediction block's where the file carries one.
   function Qwen4_Attending (Settings : Configuration) return Natural
   is (Settings.Qwen4.Full_Count + (if Settings.Qwen4.Next_Blocks > 0 then 1 else 0));

   --  Only the attention layers after the CPU front need device rows.
   function Qwen4_Host_Attention (Settings : Configuration; From : Natural) return Natural is
      Count : Natural := 0;
   begin
      for Index in 0 .. Natural'Min (From, Settings.Layers) - 1 loop
         if not Settings.Qwen4.Recurrent (Index) then
            Count := Count + 1;
         end if;
      end loop;
      return Count;
   end Qwen4_Host_Attention;

   function Qwen4_Device_State_Room
     (Settings : Configuration; Cells : Natural; Slots : Positive;
      Host_Layers : Natural := 0) return Element_Count
   is
      Q : Qwen4_Configuration renames Settings.Qwen4;
      N : constant Element_Count := Element_Count (Cells);
      Streams : constant Element_Count := Element_Count (Q.Streams);
      Width : constant Element_Count := Element_Count (Q.Indexer_Width);
      Pool : constant Element_Count := Element_Count'Max (1, Element_Count (Q.Pool));
      Attending : constant Element_Count := Element_Count (Qwen4_Attending (Settings) - Host_Layers);
      Mix : constant Element_Count := Element_Count (2 * Q.Key_Heads * Q.State_Size + Q.Inner_Size);
      Ring : constant Element_Count := Element_Count (Q.Linear_Count)
        * ((Element_Count (Q.Conv_Kernel) - 1) * Mix
           + Element_Count (Q.Value_Heads) * Element_Count (Q.State_Size)**2);
      History : constant Element_Count := 256 + Element_Count (Slots) * Ring;
      Gates : constant Element_Count := History + 2 * Element_Count ((Q.PLE_Kernel - 1) * Q.PLE_Ngram)
        * Streams * Element_Count (Settings.Embedding);
      Rows : constant Element_Count := Gates + Qwen4_Device_Most * Streams;
      Raw : constant Element_Count := Rows + Qwen4_Device_Most * Element_Count (Q.PLE_Heads * Q.PLE_Width);
      Pools : constant Element_Count := Raw + Attending * N * Width;
      Turns : constant Element_Count := Pools + Attending * (N / Pool) * Width;
      Pairs : constant Element_Count := Element_Count'Min (Element_Count (Settings.Rotary), Width) / 2;
      Scratch : constant Element_Count := Turns + (Qwen4_Device_Most + Pool) * Pairs * 4;
   begin
      return Scratch + 64 + 4 * 16 * Element_Count (Settings.KV_Heads)
        * (8 * Element_Count (Settings.Head_Size) + 16);
   end Qwen4_Device_State_Room;

   --  Shared by prompt admission and split admission. Count both cache
   --  buffers and the actual state layout, including pooled index rows.
   function Qwen4_Device_Storage
     (Settings : Configuration; Cells : Natural; Slots : Positive;
      Host_Layers : Natural := 0) return Interfaces.Unsigned_64
   is
      subtype U64 is Interfaces.Unsigned_64;
      Cache : constant U64 := 2 * U64 (Cells) * U64 (Qwen4_Attending (Settings) - Host_Layers)
        * U64 (Settings.KV_Heads) * U64 (Settings.Head_Size);
      --  Products.Reserve keeps a binary32 cache and a binary16 copy,
      --  each padded by a quarter up to 2**27 elements.
      Cache_Bytes : constant U64 := 6 * (Cache + U64'Min (Cache / 4, 2**27));
   begin
      return Cache_Bytes + 4 * U64 (Qwen4_Device_State_Room (Settings, Cells, Slots, Host_Layers));
   end Qwen4_Device_Storage;

   function Qwen4_Split_Reserve
     (Settings : Configuration; Capacity : Natural; Stack_Class : Interfaces.Unsigned_64;
      Host_Layers : Natural := 0)
      return Interfaces.Unsigned_64
   is
      subtype U64 is Interfaces.Unsigned_64;
      Cells : constant Natural := Qwen4_Cells (Capacity);
      --  Keep the existing working reserve for bounded 512-position
      --  calls. Streamed prediction stacks need two sets of three buffers
      --  and their other matrices, as Plan_Qwen4_Device counts them.
      Working : constant U64 := U64'Max
        (2 * 2**30, 7 * Stack_Class
         + 4 * U64 (Qwen4_Batch_Most) * 15 * U64 (Settings.Qwen4.Streams) * U64 (Settings.Embedding));
   begin
      return Working + Qwen4_Device_Storage (Settings, Cells, Qwen4_Split_Ring, Host_Layers);
   end Qwen4_Split_Reserve;

   --  How the prompt read from Item's position on, Count positions this
   --  call of Evaluate_Batch, goes on the device: the call's length, the
   --  length the rooms a call uses are made for, and whether the copies
   --  read through the host's cache (Qwen4_State's Device_ fields), sized
   --  to what the host has available.
   procedure Plan_Qwen4_Device (Item : in out Session; Source : Model'Class; Count : Element_Count)
   is separate;

   --  The delta rule's records a check round leaves, past the two slots:
   --  a head's three rows (Delta_Rule.Chunk's Noted) for every position
   --  of a round but its last.
   function Qwen4_Records (Settings : Configuration) return Element_Count
   is (Element_Count (Qwen4_Round_Most - 1) * Element_Count (Settings.Qwen4.Linear_Count * Settings.Qwen4.Value_Heads)
       * 3 * Element_Count (Settings.Qwen4.State_Size));

   --  A Qwen4 session walked back to Position inside its last check round
   --  (Qwen4_State): the delta rule's states carried from the round's
   --  first slot through the records of the positions kept, into the slot
   --  the session reads; the convolutions' memories as they stood after
   --  them. Arch_Unsupported_Feature where Position is not in the round.
   procedure Qwen4_Rewind (Item : in out Session; Settings : Configuration; Position : Natural;
                           Status : out E.Error_Info);

   --  Keep a Qwen4 session's states at its committed position as its
   --  conversation's checkpoint (Qwen4_State.Check_At), from the host's
   --  copy, which must be the session's; and put them back, the device's
   --  copy then no longer the session's past it. Restore fails, the
   --  session left as it was, where no checkpoint is kept at Position.
   --  The host's copy of a Qwen4 session brought up to the device's, where
   --  the device read batches since the processor last did: the linear
   --  layers' convolution memories and delta rule states, the hash
   --  embedding's history, and every attention layer's keys, values, raw
   --  indexer keys and completed pools from Host_From on; the prediction
   --  block's cache from Next_From on. Once; nothing where the host is not
   --  behind. Ok False, the session's states lost, where the device's copy
   --  is no longer this session's or a read failed. Trunk False: the
   --  prediction block's cache alone, which is all the block reads.
   procedure Qwen4_Home (Item : in out Session; Ok : out Boolean; Trunk : Boolean := True);

   --  The ordinals of the first linear and the first attention layer of
   --  the trunk at or past layer From: the first of each a generation
   --  split leaves the device (Qwen4_State.Split_From), or nought each
   --  where there is none.
   procedure Qwen4_Split_Ordinals
     (Settings : Configuration; From : Natural; Linear_First, Full_First : out Element_Count);

   --  The session whose states the device's rooms hold where it has
   --  left the host behind them (a generation split does, between every
   --  call), and the handing of the rooms to another: the holder's states
   --  brought home first (Qwen4_Home), so that what the other writes
   --  there loses it nothing. A session let go of keeps nothing there.
   type Session_Reference is access all Session'Class;
   Qwen4_Holder : Session_Reference := null;

   --  The generation split the engine holds layers for, decided by the
   --  first session to plan one (Qwen4_Evaluate.Device_Layers' Plan_Split)
   --  and taken by every session after: the held layers are the engine's.
   Qwen4_Split_Decided : Boolean := False;
   Qwen4_Split_Layer : Natural := 0;
   --  Whether the output head is held for a split (Plan_Split).
   Qwen4_Head_Held : Boolean := False;
   procedure Qwen4_Take_Device (Item : in out Session; Ok : out Boolean);

   --  Whether a session's trunk calls go, or may yet go, in a generation
   --  split: one there, or none decided yet where one is wanted -- or
   --  none for want of the host's memory (Memory_Short). Its prompts are
   --  then read in the processor's batches.
   function Qwen4_Split_Wanted return Boolean;
   function Qwen4_Split_Going (Item : Session) return Boolean
   is (Item.Qwen4 /= null
       and then (Item.Qwen4.Split_From > 0 or else Item.Qwen4.Memory_Short
                 or else (not Item.Qwen4.Split_Planned and then not Item.Qwen4.Host_Behind
                          and then not Item.Qwen4.Next_Behind and then Qwen4_Split_Wanted)));

   --  A Qwen4 session's snapshot and its reading back (Snapshot, Adopt):
   --  a format of its own, as Qwen4's caches and states are kept in rooms
   --  of its own -- the tokens, every attention layer's keys, values, raw
   --  indexer keys and completed pools of the committed positions, the
   --  linear layers' states and memories, the hash history, and the two
   --  checkpoints where they are kept.
   procedure Qwen4_Snapshot
     (Item : in out Session; Source : Model'Class; Into : out B.Byte_Array_Access; Status : out E.Error_Info);
   procedure Qwen4_Adopt
     (Item : in out Session; Source : Model'Class; From : B.Byte_Array; Status : out E.Error_Info);
   procedure Qwen4_Keep_Checkpoint (Item : in out Session; Front : Boolean := False);
   procedure Qwen4_Restore_Checkpoint (Item : in out Session; Position : Natural; Status : out E.Error_Info);

   --  Qwen4's prediction block for Draft_Next and Feed_Next, which hand
   --  over to these before reading anything of their own: the same
   --  contract, the state a position Next_State_Width wide.
   procedure Qwen4_Draft_Next
     (Item : in out Session; Source : Model'Class; Token : Token_Id; State : Real_Array; Position : Natural;
      Logits : out Real_Array; Next_State : out Real_Array; Status : out E.Error_Info);
   procedure Qwen4_Feed_Next
     (Item : in out Session; Source : Model'Class; Tokens : Model_Runner.Tokenizer.Token_Array;
      States : Real_Array; First : Natural; Status : out E.Error_Info);

   --  How long a Qwen4 room is, in elements: a kept one for Capacity
   --  positions, a batch's for one position of the batch.
   function Qwen4_Room_Size (Settings : Configuration; Capacity : Natural; Which : Qwen4_Room)
     return Element_Count;

   --  The feature-conditioned adapter's explicit binary32 contract.
   --  These bind platform scalar math, never an external model runtime.
   function Draft_FMA (Left, Right, Added : Real) return Real
     with Import, Convention => C, External_Name => "fmaf";
   function Draft_Power (Left, Right : Real) return Real
     with Import, Convention => C, External_Name => "powf";
   function Draft_Cosine (Value : Real) return Real
     with Import, Convention => C, External_Name => "cosf";
   function Draft_Sine (Value : Real) return Real
     with Import, Convention => C, External_Name => "sinf";

   procedure Draft_Rotate
     (Values : in out Real_Array; Heads, Width : Element_Count; Position : Natural; Base : Wide_Real)
   is
      Step : constant Real := Draft_Power (Real (Base), -2.0 / Real (Width));
      Angle : Real := Real (Position);
   begin
      for Pair in 0 .. Width / 2 - 1 loop
         declare
            C : constant Real := Draft_Cosine (Angle);
            S : constant Real := Draft_Sine (Angle);
         begin
            for Head in 0 .. Heads - 1 loop
               declare
                  At_Left : constant Element_Count := Values'First + Head * Width + Pair;
                  At_Right : constant Element_Count := At_Left + Width / 2;
                  Left : constant Real := Values (At_Left);
                  Right : constant Real := Values (At_Right);
               begin
                  Values (At_Left) := Draft_FMA (Left, C, -(Right * S));
                  Values (At_Right) := Draft_FMA (Left, S, Right * C);
               end;
            end loop;
         end;
         Angle := Angle * Step;
      end loop;
   end Draft_Rotate;

   procedure Draft_Rotation (Width : Element_Count; Position : Natural; Base : Wide_Real;
                             Table : out Real_Array) is
      Step : constant Real := Draft_Power (Real (Base), -2.0 / Real (Width));
      Angle : Real := Real (Position);
   begin
      pragma Assert (Width > 0 and then Width mod 2 = 0 and then Table'Length >= Width);
      for Pair in 0 .. Width / 2 - 1 loop
         Table (Table'First + 2 * Pair) := Draft_Cosine (Angle);
         Table (Table'First + 2 * Pair + 1) := Draft_Sine (Angle);
         Angle := Angle * Step;
      end loop;
   end Draft_Rotation;

   procedure Draft_Apply_Rotation (Values : in out Real_Array; Heads, Width : Element_Count;
                                   Table : Real_Array) is
   begin
      pragma Assert (Width mod 2 = 0 and then Table'Length >= Width and then Values'Length >= Heads * Width);
      for Pair in 0 .. Width / 2 - 1 loop
         declare
            C : constant Real := Table (Table'First + 2 * Pair);
            S : constant Real := Table (Table'First + 2 * Pair + 1);
         begin
            for Head in 0 .. Heads - 1 loop
               declare
                  At_Left : constant Element_Count := Values'First + Head * Width + Pair;
                  At_Right : constant Element_Count := At_Left + Width / 2;
                  Left : constant Real := Values (At_Left);
                  Right : constant Real := Values (At_Right);
               begin
                  Values (At_Left) := Draft_FMA (Left, C, -(Right * S));
                  Values (At_Right) := Draft_FMA (Left, S, Right * C);
               end;
            end loop;
         end;
      end loop;
   end Draft_Apply_Rotation;

   procedure DSpark_Tensors
     (Item : in out Model; Source : Containers.Container;
      Settings : Configuration; Load : Boolean; Status : out E.Error_Info);

   procedure Read_DSpark_Configuration
     (Source : Containers.Container; Bounds : Model_Runner.Limits.Model_Limits;
      Settings : out Configuration; Status : out E.Error_Info)
   is separate;

   procedure Read_Inkling_Configuration
     (Source   : Containers.Container;
      Bounds   : Model_Runner.Limits.Model_Limits;
      Settings : out Configuration;
      Status   : out E.Error_Info)
   is separate;

   procedure Read_Qwen4_Configuration
     (Source   : Containers.Container;
      Bounds   : Model_Runner.Limits.Model_Limits;
      Settings : out Configuration;
      Status   : out E.Error_Info)
   is separate;

   procedure Read_Configuration
     (Source   : Containers.Container;
      Bounds   : Model_Runner.Limits.Model_Limits;
      Settings : out Configuration;
      Status   : out E.Error_Info;
      Absorbed : Boolean := Absorb_Latent)
   is separate;

   ------------------
   -- Read_Config --
   ------------------

   procedure Read_Config
     (Source   : Containers.Container;
      Bounds   : Model_Runner.Limits.Model_Limits :=
        Model_Runner.Limits.Default_Model_Limits;
      Settings : out Configuration;
      Status   : out E.Error_Info) is
   begin
      Read_Configuration (Source, Bounds, Settings, Status);
   end Read_Config;

   ---------------------------------------------------------------------------
   --  Tensor resolution
   ---------------------------------------------------------------------------

   --  Every matrix a model holds, as references to the views that name
   --  them. A norm is already a decoded vector and a bias is too, so neither
   --  is here.
   --
   --  One list, because there are two questions about the same set -- what
   --  to decode when repacking, and how many bytes a backend would have to
   --  hold -- and a second copy of the walk is a second place for a tensor
   --  to be forgotten. The mixture layers are where that would happen: three
   --  matrices an expert, and a list written twice would have them in one.
   type View_Access is access all T.View;
   type View_List is array (Positive range <>) of View_Access;

   function Matrices (Item : in out Model) return View_List is
      --  Seven a dense layer, and a mixture layer instead carries a router
      --  and three matrices an expert.
      --  Nine more for a hybrid: a linear layer's five and a shared
      --  expert's three and the next block's projection, counted for every
      --  layer and left empty where a layer has none, since Add skips an
      --  empty view.
      Per_Layer : constant Positive :=
        (if Item.Settings.Experts = 0
         then 7
         else 4 + 1 + 3 * Item.Settings.Experts)
        + (if Hybrid (Item.Settings.Kind) then 9 else 0)
        + (if Is_RWKV (Item.Settings.Kind) then 8 else 0)
        --  DeepSeek's latent attention carries two query and two key-value
        --  matrices in place of the three a plain attention has, and a
        --  shared expert's three beside the routed ones. Counted for every
        --  layer and left empty where a layer has none, since Add skips an
        --  empty view.
        + (if Is_MLA (Item.Settings.Kind) then 6 else 0)
        --  Gemma4's embedding a layer adds its gate and its projection,
        --  and its mixture layer keeps a dense feed-forward's three beside
        --  the experts.
        + (if Item.Settings.Layer_Input > 0 then 2 else 0)
        + (if Item.Settings.Kind = Gemma4 and then Item.Settings.Experts > 0
           then 3 else 0)
        + (if Item.Settings.Kind = Inkling2_Loop then Inkling_Weight_Role'Pos (Inkling_Weight_Role'Last) + 1
           else 0)
        + (if Item.Settings.Kind = Qwen4_Exp then Qwen4_Weight_Role'Pos (Qwen4_Weight_Role'Last) + 1
           else 0);

      --  Four beside the layers -- the embedding table, the output
      --  projection, the positions and the segments -- though no
      --  architecture carries all four: a model with segments has no output
      --  projection. Sized for four anyway, because "three is enough" is
      --  true by a coincidence between two architectures rather than by
      --  anything holding it, and the cost of the fourth is a pointer.
      --  And one more for Gemma4's projection into its embedding a layer,
      --  which is present only where it has one.
      Room  : View_List
        (1 .. 8 + Per_Layer * (Item.Settings.Layers + Item.Settings.Next_Layers + Item.Settings.Qwen4.Next_Blocks));
      Count : Natural := 0;

      procedure Add (Where : View_Access) is
      begin
         if T.Is_Present (Where.all) then
            Count := Count + 1;
            Room (Count) := Where;
         end if;
      end Add;

      --  A layer's matrices, of the stack or past it.
      procedure Add_Layer (Which : in out Layer) is
      begin
         for Role in Inkling_Weight_Role loop
            if Inkling_Matrix_Role (Role) then
               Add (Which.Inkling_Weights (Role)'Unchecked_Access);
            end if;
         end loop;
         for Role in Qwen4_Weight_Role loop
            Add (Which.Qwen4_Weights (Role)'Unchecked_Access);
         end loop;
         Add (Which.Query'Unchecked_Access);

         --  DeepSeek's latent projections, read through the product like
         --  any matrix and so repacked like any; its two latent norms are
         --  read whole and are not here.
         Add (Which.Q_A'Unchecked_Access);
         Add (Which.Q_B'Unchecked_Access);
         Add (Which.KV_A_MQA'Unchecked_Access);
         Add (Which.KV_B'Unchecked_Access);
         Add (Which.Key'Unchecked_Access);
         Add (Which.Value'Unchecked_Access);
         Add (Which.Attention_Out'Unchecked_Access);
         Add (Which.Gate'Unchecked_Access);
         Add (Which.Up'Unchecked_Access);
         Add (Which.Down'Unchecked_Access);
         Add (Which.Router'Unchecked_Access);

         Add (Which.Mix'Unchecked_Access);
         Add (Which.Z_Gate'Unchecked_Access);
         Add (Which.Alpha'Unchecked_Access);
         Add (Which.Beta'Unchecked_Access);

         --  Mamba's three projected matrices, read through Product like any
         --  other and so repacked like any other; the scan's own vectors
         --  (Ssm_A, the convolution, Ssm_D) are read whole at load and are
         --  not here. Left out once, and a repacked model read Ssm_In out
         --  of storage the repacking had freed -- finite in, non-finite
         --  out, and the selective scan carried the NaN down the stack.
         Add (Which.Ssm_In'Unchecked_Access);
         Add (Which.Ssm_X'Unchecked_Access);
         Add (Which.Ssm_Dt'Unchecked_Access);
         Add (Which.Linear_Out'Unchecked_Access);

         --  RWKV6's eight wide matrices, read through the product like any
         --  other and so repacked like any other; its low projections and
         --  its vectors are read whole and are not here.
         Add (Which.Rwkv_R'Unchecked_Access);
         Add (Which.Rwkv_K'Unchecked_Access);
         Add (Which.Rwkv_V'Unchecked_Access);
         Add (Which.Rwkv_G'Unchecked_Access);
         Add (Which.Rwkv_TM_Out'Unchecked_Access);
         Add (Which.Rwkv_CM_K'Unchecked_Access);
         Add (Which.Rwkv_CM_V'Unchecked_Access);
         Add (Which.Rwkv_CM_R'Unchecked_Access);
         Add (Which.Shared_Gate'Unchecked_Access);
         Add (Which.Shared_Up'Unchecked_Access);
         Add (Which.Shared_Down'Unchecked_Access);
         Add (Which.Next_Proj'Unchecked_Access);
         Add (Which.Input_Gate'Unchecked_Access);
         Add (Which.Input_Proj'Unchecked_Access);

         if Which.Experts /= null then
            for Expert in Which.Experts.all'Range loop
               Add (Which.Experts.all (Expert).Gate'Unchecked_Access);
               Add (Which.Experts.all (Expert).Up'Unchecked_Access);
               Add (Which.Experts.all (Expert).Down'Unchecked_Access);
            end loop;
         end if;
      end Add_Layer;
   begin
      Add (Item.Embeddings'Unchecked_Access);
      Add (Item.Output'Unchecked_Access);
      Add (Item.Inkling_Output_Query'Unchecked_Access);
      Add (Item.Qwen4_Head_Down'Unchecked_Access);
      Add (Item.Qwen4_Head_Up'Unchecked_Access);
      Add (Item.Positions'Unchecked_Access);
      Add (Item.Segments'Unchecked_Access);

      --  Gemma4's projection into its embedding a layer; the table itself
      --  is read a row at a time and never through the product.
      Add (Item.Layer_Projection'Unchecked_Access);

      for Index in Item.Layers'Range loop
         Add_Layer (Item.Layers (Index));
      end loop;

      if Item.Next /= null then
         for Index in Item.Next'Range loop
            Add_Layer (Item.Next (Index));
         end loop;
      end if;

      return Room (1 .. Count);
   end Matrices;

   --  One routed expert as the device sees it.  A split model's Expert
   --  views may be processor panels, while the stack views deliberately
   --  retain the source layout.
   procedure Draft_Dots (Queries, Key : Real_Array; Width, Many : Element_Count; Result : out Real_Array) is
      type Addresses is array (0 .. 3) of System.Address;
      Inputs : aliased Addresses;
      Output : Real_Array (0 .. 3) := [others => 0.0];
      LF : constant Character := ASCII.LF;
   begin
      pragma Assert (Many in 1 .. 4 and then Width > 0 and then Width mod 64 = 0
                     and then Queries'Length >= Many * Width and then Key'Length >= Width
                     and then Result'Length >= Many);
      for I in Element_Count range 0 .. 3 loop
         Inputs (Integer (I)) := Queries (Queries'First + Element_Count'Min (I, Many - 1) * Width)'Address;
      end loop;
      case Many is
         when 1 =>
            System.Machine_Code.Asm
              ("movq %1, %%r8" & LF
               & "movq %2, %%r9" & LF
               & "movq %3, %%r10" & LF
               & "vxorps %%zmm0, %%zmm0, %%zmm0" & LF
               & "vxorps %%zmm1, %%zmm1, %%zmm1" & LF
               & "vxorps %%zmm2, %%zmm2, %%zmm2" & LF
               & "vxorps %%zmm3, %%zmm3, %%zmm3" & LF
               & "1:" & LF
               & "vmovups 0(%%r8), %%zmm16" & LF
               & "movq 0(%%r9), %%rdx" & LF
               & "vfmadd231ps 0(%%rdx), %%zmm16, %%zmm0" & LF
               & "vmovups 64(%%r8), %%zmm16" & LF
               & "movq 0(%%r9), %%rdx" & LF
               & "vfmadd231ps 64(%%rdx), %%zmm16, %%zmm1" & LF
               & "vmovups 128(%%r8), %%zmm16" & LF
               & "movq 0(%%r9), %%rdx" & LF
               & "vfmadd231ps 128(%%rdx), %%zmm16, %%zmm2" & LF
               & "vmovups 192(%%r8), %%zmm16" & LF
               & "movq 0(%%r9), %%rdx" & LF
               & "vfmadd231ps 192(%%rdx), %%zmm16, %%zmm3" & LF
               & "addq $256, %%r8" & LF
               & "addq $256, 0(%%r9)" & LF
               & "decq %%r10" & LF
               & "jnz 1b" & LF
               & "vaddps %%zmm2, %%zmm0, %%zmm0" & LF
               & "vaddps %%zmm3, %%zmm1, %%zmm1" & LF
               & "vaddps %%zmm1, %%zmm0, %%zmm0" & LF
               & "vextractf64x4 $1, %%zmm0, %%ymm1" & LF
               & "vaddps %%ymm0, %%ymm1, %%ymm1" & LF
               & "vextractf128 $1, %%ymm1, %%xmm2" & LF
               & "vaddps %%xmm1, %%xmm2, %%xmm2" & LF
               & "vpermilps $0x4e, %%xmm2, %%xmm1" & LF
               & "vaddps %%xmm2, %%xmm1, %%xmm1" & LF
               & "vmovaps %%xmm1, %%xmm2" & LF
               & "vshufps $0x55, %%xmm1, %%xmm1, %%xmm1" & LF
               & "vaddss %%xmm1, %%xmm2, %%xmm2" & LF
               & "vmovss %%xmm2, 0(%0)",
               Inputs => [System.Address'Asm_Input ("r", Output'Address),
                    System.Address'Asm_Input ("r", Key (Key'First)'Address),
                    System.Address'Asm_Input ("r", Inputs'Address), Element_Count'Asm_Input ("r", Width / 64)],
               Clobber => "rdx,r8,r9,r10,zmm0,zmm1,zmm2,zmm3,zmm4,zmm5,zmm6,zmm7,zmm8,zmm9,"
                 & "zmm10,zmm11,zmm12,zmm13,zmm14,zmm15,zmm16,zmm17,zmm18,cc,memory", Volatile => True);
         when 2 =>
            System.Machine_Code.Asm
              ("movq %1, %%r8" & LF
               & "movq %2, %%r9" & LF
               & "movq %3, %%r10" & LF
               & "vxorps %%zmm0, %%zmm0, %%zmm0" & LF
               & "vxorps %%zmm1, %%zmm1, %%zmm1" & LF
               & "vxorps %%zmm2, %%zmm2, %%zmm2" & LF
               & "vxorps %%zmm3, %%zmm3, %%zmm3" & LF
               & "vxorps %%zmm4, %%zmm4, %%zmm4" & LF
               & "vxorps %%zmm5, %%zmm5, %%zmm5" & LF
               & "vxorps %%zmm6, %%zmm6, %%zmm6" & LF
               & "vxorps %%zmm7, %%zmm7, %%zmm7" & LF
               & "1:" & LF
               & "vmovups 0(%%r8), %%zmm16" & LF
               & "movq 0(%%r9), %%rdx" & LF
               & "vfmadd231ps 0(%%rdx), %%zmm16, %%zmm0" & LF
               & "movq 8(%%r9), %%rdx" & LF
               & "vfmadd231ps 0(%%rdx), %%zmm16, %%zmm4" & LF
               & "vmovups 64(%%r8), %%zmm16" & LF
               & "movq 0(%%r9), %%rdx" & LF
               & "vfmadd231ps 64(%%rdx), %%zmm16, %%zmm1" & LF
               & "movq 8(%%r9), %%rdx" & LF
               & "vfmadd231ps 64(%%rdx), %%zmm16, %%zmm5" & LF
               & "vmovups 128(%%r8), %%zmm16" & LF
               & "movq 0(%%r9), %%rdx" & LF
               & "vfmadd231ps 128(%%rdx), %%zmm16, %%zmm2" & LF
               & "movq 8(%%r9), %%rdx" & LF
               & "vfmadd231ps 128(%%rdx), %%zmm16, %%zmm6" & LF
               & "vmovups 192(%%r8), %%zmm16" & LF
               & "movq 0(%%r9), %%rdx" & LF
               & "vfmadd231ps 192(%%rdx), %%zmm16, %%zmm3" & LF
               & "movq 8(%%r9), %%rdx" & LF
               & "vfmadd231ps 192(%%rdx), %%zmm16, %%zmm7" & LF
               & "addq $256, %%r8" & LF
               & "addq $256, 0(%%r9)" & LF
               & "addq $256, 8(%%r9)" & LF
               & "decq %%r10" & LF
               & "jnz 1b" & LF
               & "vaddps %%zmm2, %%zmm0, %%zmm0" & LF
               & "vaddps %%zmm3, %%zmm1, %%zmm1" & LF
               & "vaddps %%zmm1, %%zmm0, %%zmm0" & LF
               & "vaddps %%zmm6, %%zmm4, %%zmm4" & LF
               & "vaddps %%zmm7, %%zmm5, %%zmm5" & LF
               & "vaddps %%zmm5, %%zmm4, %%zmm4" & LF
               & "vextractf64x4 $1, %%zmm0, %%ymm1" & LF
               & "vaddps %%ymm0, %%ymm1, %%ymm1" & LF
               & "vextractf128 $1, %%ymm1, %%xmm2" & LF
               & "vaddps %%xmm1, %%xmm2, %%xmm2" & LF
               & "vpermilps $0x4e, %%xmm2, %%xmm1" & LF
               & "vaddps %%xmm2, %%xmm1, %%xmm1" & LF
               & "vmovaps %%xmm1, %%xmm2" & LF
               & "vshufps $0x55, %%xmm1, %%xmm1, %%xmm1" & LF
               & "vaddss %%xmm1, %%xmm2, %%xmm2" & LF
               & "vmovss %%xmm2, 0(%0)" & LF
               & "vextractf64x4 $1, %%zmm4, %%ymm1" & LF
               & "vaddps %%ymm4, %%ymm1, %%ymm1" & LF
               & "vextractf128 $1, %%ymm1, %%xmm2" & LF
               & "vaddps %%xmm1, %%xmm2, %%xmm2" & LF
               & "vpermilps $0x4e, %%xmm2, %%xmm1" & LF
               & "vaddps %%xmm2, %%xmm1, %%xmm1" & LF
               & "vmovaps %%xmm1, %%xmm2" & LF
               & "vshufps $0x55, %%xmm1, %%xmm1, %%xmm1" & LF
               & "vaddss %%xmm1, %%xmm2, %%xmm2" & LF
               & "vmovss %%xmm2, 4(%0)",
               Inputs => [System.Address'Asm_Input ("r", Output'Address),
                    System.Address'Asm_Input ("r", Key (Key'First)'Address),
                    System.Address'Asm_Input ("r", Inputs'Address), Element_Count'Asm_Input ("r", Width / 64)],
               Clobber => "rdx,r8,r9,r10,zmm0,zmm1,zmm2,zmm3,zmm4,zmm5,zmm6,zmm7,zmm8,zmm9,"
                 & "zmm10,zmm11,zmm12,zmm13,zmm14,zmm15,zmm16,zmm17,zmm18,cc,memory", Volatile => True);
         when 3 =>
            System.Machine_Code.Asm
              ("movq %1, %%r8" & LF
               & "movq %2, %%r9" & LF
               & "movq %3, %%r10" & LF
               & "vxorps %%zmm0, %%zmm0, %%zmm0" & LF
               & "vxorps %%zmm1, %%zmm1, %%zmm1" & LF
               & "vxorps %%zmm2, %%zmm2, %%zmm2" & LF
               & "vxorps %%zmm3, %%zmm3, %%zmm3" & LF
               & "vxorps %%zmm4, %%zmm4, %%zmm4" & LF
               & "vxorps %%zmm5, %%zmm5, %%zmm5" & LF
               & "vxorps %%zmm6, %%zmm6, %%zmm6" & LF
               & "vxorps %%zmm7, %%zmm7, %%zmm7" & LF
               & "vxorps %%zmm8, %%zmm8, %%zmm8" & LF
               & "vxorps %%zmm9, %%zmm9, %%zmm9" & LF
               & "vxorps %%zmm10, %%zmm10, %%zmm10" & LF
               & "vxorps %%zmm11, %%zmm11, %%zmm11" & LF
               & "1:" & LF
               & "vmovups 0(%%r8), %%zmm16" & LF
               & "movq 0(%%r9), %%rdx" & LF
               & "vfmadd231ps 0(%%rdx), %%zmm16, %%zmm0" & LF
               & "movq 8(%%r9), %%rdx" & LF
               & "vfmadd231ps 0(%%rdx), %%zmm16, %%zmm4" & LF
               & "movq 16(%%r9), %%rdx" & LF
               & "vfmadd231ps 0(%%rdx), %%zmm16, %%zmm8" & LF
               & "vmovups 64(%%r8), %%zmm16" & LF
               & "movq 0(%%r9), %%rdx" & LF
               & "vfmadd231ps 64(%%rdx), %%zmm16, %%zmm1" & LF
               & "movq 8(%%r9), %%rdx" & LF
               & "vfmadd231ps 64(%%rdx), %%zmm16, %%zmm5" & LF
               & "movq 16(%%r9), %%rdx" & LF
               & "vfmadd231ps 64(%%rdx), %%zmm16, %%zmm9" & LF
               & "vmovups 128(%%r8), %%zmm16" & LF
               & "movq 0(%%r9), %%rdx" & LF
               & "vfmadd231ps 128(%%rdx), %%zmm16, %%zmm2" & LF
               & "movq 8(%%r9), %%rdx" & LF
               & "vfmadd231ps 128(%%rdx), %%zmm16, %%zmm6" & LF
               & "movq 16(%%r9), %%rdx" & LF
               & "vfmadd231ps 128(%%rdx), %%zmm16, %%zmm10" & LF
               & "vmovups 192(%%r8), %%zmm16" & LF
               & "movq 0(%%r9), %%rdx" & LF
               & "vfmadd231ps 192(%%rdx), %%zmm16, %%zmm3" & LF
               & "movq 8(%%r9), %%rdx" & LF
               & "vfmadd231ps 192(%%rdx), %%zmm16, %%zmm7" & LF
               & "movq 16(%%r9), %%rdx" & LF
               & "vfmadd231ps 192(%%rdx), %%zmm16, %%zmm11" & LF
               & "addq $256, %%r8" & LF
               & "addq $256, 0(%%r9)" & LF
               & "addq $256, 8(%%r9)" & LF
               & "addq $256, 16(%%r9)" & LF
               & "decq %%r10" & LF
               & "jnz 1b" & LF
               & "vaddps %%zmm2, %%zmm0, %%zmm0" & LF
               & "vaddps %%zmm3, %%zmm1, %%zmm1" & LF
               & "vaddps %%zmm1, %%zmm0, %%zmm0" & LF
               & "vaddps %%zmm6, %%zmm4, %%zmm4" & LF
               & "vaddps %%zmm7, %%zmm5, %%zmm5" & LF
               & "vaddps %%zmm5, %%zmm4, %%zmm4" & LF
               & "vaddps %%zmm10, %%zmm8, %%zmm8" & LF
               & "vaddps %%zmm11, %%zmm9, %%zmm9" & LF
               & "vaddps %%zmm9, %%zmm8, %%zmm8" & LF
               & "vextractf64x4 $1, %%zmm0, %%ymm1" & LF
               & "vaddps %%ymm0, %%ymm1, %%ymm1" & LF
               & "vextractf128 $1, %%ymm1, %%xmm2" & LF
               & "vaddps %%xmm1, %%xmm2, %%xmm2" & LF
               & "vpermilps $0x4e, %%xmm2, %%xmm1" & LF
               & "vaddps %%xmm2, %%xmm1, %%xmm1" & LF
               & "vmovaps %%xmm1, %%xmm2" & LF
               & "vshufps $0x55, %%xmm1, %%xmm1, %%xmm1" & LF
               & "vaddss %%xmm1, %%xmm2, %%xmm2" & LF
               & "vmovss %%xmm2, 0(%0)" & LF
               & "vextractf64x4 $1, %%zmm4, %%ymm1" & LF
               & "vaddps %%ymm4, %%ymm1, %%ymm1" & LF
               & "vextractf128 $1, %%ymm1, %%xmm2" & LF
               & "vaddps %%xmm1, %%xmm2, %%xmm2" & LF
               & "vpermilps $0x4e, %%xmm2, %%xmm1" & LF
               & "vaddps %%xmm2, %%xmm1, %%xmm1" & LF
               & "vmovaps %%xmm1, %%xmm2" & LF
               & "vshufps $0x55, %%xmm1, %%xmm1, %%xmm1" & LF
               & "vaddss %%xmm1, %%xmm2, %%xmm2" & LF
               & "vmovss %%xmm2, 4(%0)" & LF
               & "vextractf64x4 $1, %%zmm8, %%ymm1" & LF
               & "vaddps %%ymm8, %%ymm1, %%ymm1" & LF
               & "vextractf128 $1, %%ymm1, %%xmm2" & LF
               & "vaddps %%xmm1, %%xmm2, %%xmm2" & LF
               & "vpermilps $0x4e, %%xmm2, %%xmm1" & LF
               & "vaddps %%xmm2, %%xmm1, %%xmm1" & LF
               & "vmovaps %%xmm1, %%xmm2" & LF
               & "vshufps $0x55, %%xmm1, %%xmm1, %%xmm1" & LF
               & "vaddss %%xmm1, %%xmm2, %%xmm2" & LF
               & "vmovss %%xmm2, 8(%0)",
               Inputs => [System.Address'Asm_Input ("r", Output'Address),
                    System.Address'Asm_Input ("r", Key (Key'First)'Address),
                    System.Address'Asm_Input ("r", Inputs'Address), Element_Count'Asm_Input ("r", Width / 64)],
               Clobber => "rdx,r8,r9,r10,zmm0,zmm1,zmm2,zmm3,zmm4,zmm5,zmm6,zmm7,zmm8,zmm9,"
                 & "zmm10,zmm11,zmm12,zmm13,zmm14,zmm15,zmm16,zmm17,zmm18,cc,memory", Volatile => True);
         when 4 =>
            System.Machine_Code.Asm
              ("movq %1, %%r8" & LF
               & "movq %2, %%r9" & LF
               & "movq %3, %%r10" & LF
               & "vxorps %%zmm0, %%zmm0, %%zmm0" & LF
               & "vxorps %%zmm1, %%zmm1, %%zmm1" & LF
               & "vxorps %%zmm2, %%zmm2, %%zmm2" & LF
               & "vxorps %%zmm3, %%zmm3, %%zmm3" & LF
               & "vxorps %%zmm4, %%zmm4, %%zmm4" & LF
               & "vxorps %%zmm5, %%zmm5, %%zmm5" & LF
               & "vxorps %%zmm6, %%zmm6, %%zmm6" & LF
               & "vxorps %%zmm7, %%zmm7, %%zmm7" & LF
               & "vxorps %%zmm8, %%zmm8, %%zmm8" & LF
               & "vxorps %%zmm9, %%zmm9, %%zmm9" & LF
               & "vxorps %%zmm10, %%zmm10, %%zmm10" & LF
               & "vxorps %%zmm11, %%zmm11, %%zmm11" & LF
               & "vxorps %%zmm12, %%zmm12, %%zmm12" & LF
               & "vxorps %%zmm13, %%zmm13, %%zmm13" & LF
               & "vxorps %%zmm14, %%zmm14, %%zmm14" & LF
               & "vxorps %%zmm15, %%zmm15, %%zmm15" & LF
               & "1:" & LF
               & "vmovups 0(%%r8), %%zmm16" & LF
               & "movq 0(%%r9), %%rdx" & LF
               & "vfmadd231ps 0(%%rdx), %%zmm16, %%zmm0" & LF
               & "movq 8(%%r9), %%rdx" & LF
               & "vfmadd231ps 0(%%rdx), %%zmm16, %%zmm4" & LF
               & "movq 16(%%r9), %%rdx" & LF
               & "vfmadd231ps 0(%%rdx), %%zmm16, %%zmm8" & LF
               & "movq 24(%%r9), %%rdx" & LF
               & "vfmadd231ps 0(%%rdx), %%zmm16, %%zmm12" & LF
               & "vmovups 64(%%r8), %%zmm16" & LF
               & "movq 0(%%r9), %%rdx" & LF
               & "vfmadd231ps 64(%%rdx), %%zmm16, %%zmm1" & LF
               & "movq 8(%%r9), %%rdx" & LF
               & "vfmadd231ps 64(%%rdx), %%zmm16, %%zmm5" & LF
               & "movq 16(%%r9), %%rdx" & LF
               & "vfmadd231ps 64(%%rdx), %%zmm16, %%zmm9" & LF
               & "movq 24(%%r9), %%rdx" & LF
               & "vfmadd231ps 64(%%rdx), %%zmm16, %%zmm13" & LF
               & "vmovups 128(%%r8), %%zmm16" & LF
               & "movq 0(%%r9), %%rdx" & LF
               & "vfmadd231ps 128(%%rdx), %%zmm16, %%zmm2" & LF
               & "movq 8(%%r9), %%rdx" & LF
               & "vfmadd231ps 128(%%rdx), %%zmm16, %%zmm6" & LF
               & "movq 16(%%r9), %%rdx" & LF
               & "vfmadd231ps 128(%%rdx), %%zmm16, %%zmm10" & LF
               & "movq 24(%%r9), %%rdx" & LF
               & "vfmadd231ps 128(%%rdx), %%zmm16, %%zmm14" & LF
               & "vmovups 192(%%r8), %%zmm16" & LF
               & "movq 0(%%r9), %%rdx" & LF
               & "vfmadd231ps 192(%%rdx), %%zmm16, %%zmm3" & LF
               & "movq 8(%%r9), %%rdx" & LF
               & "vfmadd231ps 192(%%rdx), %%zmm16, %%zmm7" & LF
               & "movq 16(%%r9), %%rdx" & LF
               & "vfmadd231ps 192(%%rdx), %%zmm16, %%zmm11" & LF
               & "movq 24(%%r9), %%rdx" & LF
               & "vfmadd231ps 192(%%rdx), %%zmm16, %%zmm15" & LF
               & "addq $256, %%r8" & LF
               & "addq $256, 0(%%r9)" & LF
               & "addq $256, 8(%%r9)" & LF
               & "addq $256, 16(%%r9)" & LF
               & "addq $256, 24(%%r9)" & LF
               & "decq %%r10" & LF
               & "jnz 1b" & LF
               & "vaddps %%zmm2, %%zmm0, %%zmm0" & LF
               & "vaddps %%zmm3, %%zmm1, %%zmm1" & LF
               & "vaddps %%zmm1, %%zmm0, %%zmm0" & LF
               & "vaddps %%zmm6, %%zmm4, %%zmm4" & LF
               & "vaddps %%zmm7, %%zmm5, %%zmm5" & LF
               & "vaddps %%zmm5, %%zmm4, %%zmm4" & LF
               & "vaddps %%zmm10, %%zmm8, %%zmm8" & LF
               & "vaddps %%zmm11, %%zmm9, %%zmm9" & LF
               & "vaddps %%zmm9, %%zmm8, %%zmm8" & LF
               & "vaddps %%zmm14, %%zmm12, %%zmm12" & LF
               & "vaddps %%zmm15, %%zmm13, %%zmm13" & LF
               & "vaddps %%zmm13, %%zmm12, %%zmm12" & LF
               & "vextractf64x4 $1, %%zmm0, %%ymm1" & LF
               & "vaddps %%ymm0, %%ymm1, %%ymm1" & LF
               & "vextractf128 $1, %%ymm1, %%xmm2" & LF
               & "vaddps %%xmm1, %%xmm2, %%xmm2" & LF
               & "vpermilps $0x4e, %%xmm2, %%xmm1" & LF
               & "vaddps %%xmm2, %%xmm1, %%xmm1" & LF
               & "vmovaps %%xmm1, %%xmm2" & LF
               & "vshufps $0x55, %%xmm1, %%xmm1, %%xmm1" & LF
               & "vaddss %%xmm1, %%xmm2, %%xmm2" & LF
               & "vmovss %%xmm2, 0(%0)" & LF
               & "vextractf64x4 $1, %%zmm4, %%ymm1" & LF
               & "vaddps %%ymm4, %%ymm1, %%ymm1" & LF
               & "vextractf128 $1, %%ymm1, %%xmm2" & LF
               & "vaddps %%xmm1, %%xmm2, %%xmm2" & LF
               & "vpermilps $0x4e, %%xmm2, %%xmm1" & LF
               & "vaddps %%xmm2, %%xmm1, %%xmm1" & LF
               & "vmovaps %%xmm1, %%xmm2" & LF
               & "vshufps $0x55, %%xmm1, %%xmm1, %%xmm1" & LF
               & "vaddss %%xmm1, %%xmm2, %%xmm2" & LF
               & "vmovss %%xmm2, 4(%0)" & LF
               & "vextractf64x4 $1, %%zmm8, %%ymm1" & LF
               & "vaddps %%ymm8, %%ymm1, %%ymm1" & LF
               & "vextractf128 $1, %%ymm1, %%xmm2" & LF
               & "vaddps %%xmm1, %%xmm2, %%xmm2" & LF
               & "vpermilps $0x4e, %%xmm2, %%xmm1" & LF
               & "vaddps %%xmm2, %%xmm1, %%xmm1" & LF
               & "vmovaps %%xmm1, %%xmm2" & LF
               & "vshufps $0x55, %%xmm1, %%xmm1, %%xmm1" & LF
               & "vaddss %%xmm1, %%xmm2, %%xmm2" & LF
               & "vmovss %%xmm2, 8(%0)" & LF
               & "vextractf64x4 $1, %%zmm12, %%ymm1" & LF
               & "vaddps %%ymm12, %%ymm1, %%ymm1" & LF
               & "vextractf128 $1, %%ymm1, %%xmm2" & LF
               & "vaddps %%xmm1, %%xmm2, %%xmm2" & LF
               & "vpermilps $0x4e, %%xmm2, %%xmm1" & LF
               & "vaddps %%xmm2, %%xmm1, %%xmm1" & LF
               & "vmovaps %%xmm1, %%xmm2" & LF
               & "vshufps $0x55, %%xmm1, %%xmm1, %%xmm1" & LF
               & "vaddss %%xmm1, %%xmm2, %%xmm2" & LF
               & "vmovss %%xmm2, 12(%0)",
               Inputs => [System.Address'Asm_Input ("r", Output'Address),
                    System.Address'Asm_Input ("r", Key (Key'First)'Address),
                    System.Address'Asm_Input ("r", Inputs'Address), Element_Count'Asm_Input ("r", Width / 64)],
               Clobber => "rdx,r8,r9,r10,zmm0,zmm1,zmm2,zmm3,zmm4,zmm5,zmm6,zmm7,zmm8,zmm9,"
                 & "zmm10,zmm11,zmm12,zmm13,zmm14,zmm15,zmm16,zmm17,zmm18,cc,memory", Volatile => True);
         when others => null;
      end case;
      Result (Result'First .. Result'First + Many - 1) := Output (0 .. Many - 1);
   end Draft_Dots;

   procedure Draft_Values (Value, Gains : Real_Array; Into : in out Real_Array;
                           Stride, Many : Element_Count) is
      LF : constant Character := ASCII.LF;
   begin
      pragma Assert (Many in 1 .. 4 and then Value'Length > 0 and then Value'Length mod 8 = 0
                     and then Gains'Length >= Many and then Stride >= Value'Length
                     and then Into'Length >= (Many - 1) * Stride + Value'Length);
      case Many is
         when 1 =>
            System.Machine_Code.Asm
              ("movq %0, %%r8" & LF
               & "movq %1, %%r9" & LF
               & "movq %2, %%rdx" & LF
               & "movq %3, %%r11" & LF
               & "movq %4, %%r10" & LF
               & "vbroadcastss 0(%%rdx), %%ymm0" & LF
               & "1:" & LF
               & "vmovups (%%r8), %%ymm4" & LF
               & "vmovaps %%ymm4, %%ymm5" & LF
               & "vfmadd213ps (%%r9), %%ymm0, %%ymm5" & LF
               & "vmovups %%ymm5, (%%r9)" & LF
               & "addq $32, %%r9" & LF
               & "addq $32, %%r8" & LF
               & "decq %%r10" & LF
               & "jnz 1b",
               Inputs => [System.Address'Asm_Input ("r", Value (Value'First)'Address),
                          System.Address'Asm_Input ("r", Into (Into'First)'Address),
                          System.Address'Asm_Input ("r", Gains (Gains'First)'Address),
                          Element_Count'Asm_Input ("r", Stride * 4),
                          Element_Count'Asm_Input ("r", Value'Length / 8)],
               Clobber => "rdx,r8,r9,r10,r11,r12,r13,r14,ymm0,ymm1,ymm2,ymm3,ymm4,ymm5,cc,memory",
               Volatile => True);
         when 2 =>
            System.Machine_Code.Asm
              ("movq %0, %%r8" & LF
               & "movq %1, %%r9" & LF
               & "movq %2, %%rdx" & LF
               & "movq %3, %%r11" & LF
               & "movq %4, %%r10" & LF
               & "vbroadcastss 0(%%rdx), %%ymm0" & LF
               & "leaq (%%r9,%%r11), %%r12" & LF
               & "vbroadcastss 4(%%rdx), %%ymm1" & LF
               & "1:" & LF
               & "vmovups (%%r8), %%ymm4" & LF
               & "vmovaps %%ymm4, %%ymm5" & LF
               & "vfmadd213ps (%%r9), %%ymm0, %%ymm5" & LF
               & "vmovups %%ymm5, (%%r9)" & LF
               & "addq $32, %%r9" & LF
               & "vmovaps %%ymm4, %%ymm5" & LF
               & "vfmadd213ps (%%r12), %%ymm1, %%ymm5" & LF
               & "vmovups %%ymm5, (%%r12)" & LF
               & "addq $32, %%r12" & LF
               & "addq $32, %%r8" & LF
               & "decq %%r10" & LF
               & "jnz 1b",
               Inputs => [System.Address'Asm_Input ("r", Value (Value'First)'Address),
                          System.Address'Asm_Input ("r", Into (Into'First)'Address),
                          System.Address'Asm_Input ("r", Gains (Gains'First)'Address),
                          Element_Count'Asm_Input ("r", Stride * 4),
                          Element_Count'Asm_Input ("r", Value'Length / 8)],
               Clobber => "rdx,r8,r9,r10,r11,r12,r13,r14,ymm0,ymm1,ymm2,ymm3,ymm4,ymm5,cc,memory",
               Volatile => True);
         when 3 =>
            System.Machine_Code.Asm
              ("movq %0, %%r8" & LF
               & "movq %1, %%r9" & LF
               & "movq %2, %%rdx" & LF
               & "movq %3, %%r11" & LF
               & "movq %4, %%r10" & LF
               & "vbroadcastss 0(%%rdx), %%ymm0" & LF
               & "leaq (%%r9,%%r11), %%r12" & LF
               & "vbroadcastss 4(%%rdx), %%ymm1" & LF
               & "leaq (%%r12,%%r11), %%r13" & LF
               & "vbroadcastss 8(%%rdx), %%ymm2" & LF
               & "1:" & LF
               & "vmovups (%%r8), %%ymm4" & LF
               & "vmovaps %%ymm4, %%ymm5" & LF
               & "vfmadd213ps (%%r9), %%ymm0, %%ymm5" & LF
               & "vmovups %%ymm5, (%%r9)" & LF
               & "addq $32, %%r9" & LF
               & "vmovaps %%ymm4, %%ymm5" & LF
               & "vfmadd213ps (%%r12), %%ymm1, %%ymm5" & LF
               & "vmovups %%ymm5, (%%r12)" & LF
               & "addq $32, %%r12" & LF
               & "vmovaps %%ymm4, %%ymm5" & LF
               & "vfmadd213ps (%%r13), %%ymm2, %%ymm5" & LF
               & "vmovups %%ymm5, (%%r13)" & LF
               & "addq $32, %%r13" & LF
               & "addq $32, %%r8" & LF
               & "decq %%r10" & LF
               & "jnz 1b",
               Inputs => [System.Address'Asm_Input ("r", Value (Value'First)'Address),
                          System.Address'Asm_Input ("r", Into (Into'First)'Address),
                          System.Address'Asm_Input ("r", Gains (Gains'First)'Address),
                          Element_Count'Asm_Input ("r", Stride * 4),
                          Element_Count'Asm_Input ("r", Value'Length / 8)],
               Clobber => "rdx,r8,r9,r10,r11,r12,r13,r14,ymm0,ymm1,ymm2,ymm3,ymm4,ymm5,cc,memory",
               Volatile => True);
         when 4 =>
            System.Machine_Code.Asm
              ("movq %0, %%r8" & LF
               & "movq %1, %%r9" & LF
               & "movq %2, %%rdx" & LF
               & "movq %3, %%r11" & LF
               & "movq %4, %%r10" & LF
               & "vbroadcastss 0(%%rdx), %%ymm0" & LF
               & "leaq (%%r9,%%r11), %%r12" & LF
               & "vbroadcastss 4(%%rdx), %%ymm1" & LF
               & "leaq (%%r12,%%r11), %%r13" & LF
               & "vbroadcastss 8(%%rdx), %%ymm2" & LF
               & "leaq (%%r13,%%r11), %%r14" & LF
               & "vbroadcastss 12(%%rdx), %%ymm3" & LF
               & "1:" & LF
               & "vmovups (%%r8), %%ymm4" & LF
               & "vmovaps %%ymm4, %%ymm5" & LF
               & "vfmadd213ps (%%r9), %%ymm0, %%ymm5" & LF
               & "vmovups %%ymm5, (%%r9)" & LF
               & "addq $32, %%r9" & LF
               & "vmovaps %%ymm4, %%ymm5" & LF
               & "vfmadd213ps (%%r12), %%ymm1, %%ymm5" & LF
               & "vmovups %%ymm5, (%%r12)" & LF
               & "addq $32, %%r12" & LF
               & "vmovaps %%ymm4, %%ymm5" & LF
               & "vfmadd213ps (%%r13), %%ymm2, %%ymm5" & LF
               & "vmovups %%ymm5, (%%r13)" & LF
               & "addq $32, %%r13" & LF
               & "vmovaps %%ymm4, %%ymm5" & LF
               & "vfmadd213ps (%%r14), %%ymm3, %%ymm5" & LF
               & "vmovups %%ymm5, (%%r14)" & LF
               & "addq $32, %%r14" & LF
               & "addq $32, %%r8" & LF
               & "decq %%r10" & LF
               & "jnz 1b",
               Inputs => [System.Address'Asm_Input ("r", Value (Value'First)'Address),
                          System.Address'Asm_Input ("r", Into (Into'First)'Address),
                          System.Address'Asm_Input ("r", Gains (Gains'First)'Address),
                          Element_Count'Asm_Input ("r", Stride * 4),
                          Element_Count'Asm_Input ("r", Value'Length / 8)],
               Clobber => "rdx,r8,r9,r10,r11,r12,r13,r14,ymm0,ymm1,ymm2,ymm3,ymm4,ymm5,cc,memory",
               Volatile => True);
         when others => null;
      end case;
   end Draft_Values;

   procedure Pick_Eight_Of_128 (Scores : Real_Array; Result : out Choice_List) is
      Count : Natural := 0;
      At_Pos : Natural;
   begin
      pragma Assert (Scores'Length = 128 and then Result'Length = 8);
      Result := [others => 0];
      for Which in Natural range 0 .. 127 loop
         if Count < 8 or else Scores (Scores'First + Element_Count (Which)) >
           Scores (Scores'First + Element_Count (Result (Result'First + 7)))
         then
            At_Pos := Natural'Min (Count, 7);
            while At_Pos > 0 and then Scores (Scores'First + Element_Count (Which)) >
              Scores (Scores'First + Element_Count (Result (Result'First + At_Pos - 1)))
            loop
               Result (Result'First + At_Pos) := Result (Result'First + At_Pos - 1);
               At_Pos := At_Pos - 1;
            end loop;
            Result (Result'First + At_Pos) := Which;
            Count := Natural'Min (8, Count + 1);
         end if;
      end loop;
   end Pick_Eight_Of_128;

   procedure Device_Expert_Views
     (Current : Layer;
      Which   : Natural;
      Feed    : Element_Count;
      Width   : Element_Count;
      Gate    : out T.View;
      Up      : out T.View;
      Down    : out T.View;
      Status  : out E.Error_Info)
   is
      procedure Rows_Of
        (Whole  : T.View;
         First  : Element_Count;
         Rows   : Element_Count;
         Result : out T.View) is
      begin
         T.Make
           (Format  => Whole.Format,
            Rows    => Rows,
            Columns => Whole.Columns,
            Base    => Whole.Base,
            Span    => Whole.Span,
            Offset  => Whole.Offset
              + B.Byte_Count (First) * T.Row_Bytes (Whole),
            Result  => Result,
            Status  => Status);
      end Rows_Of;
   begin
      Gate := T.Empty_View;
      Up := T.Empty_View;
      Down := T.Empty_View;
      Status := E.Success;
      if Current.Experts = null or else Which not in Current.Experts'Range then
         Status := E.Make (E.Tensor_Out_Of_Bounds);
         return;
      end if;
      if T.Is_Present (Current.Fused_Stack) then
         Rows_Of
           (Current.Fused_Stack, Element_Count (Which) * 2 * Feed,
            Feed, Gate);
         if E.Is_Ok (Status) then
            Rows_Of
              (Current.Fused_Stack,
               Element_Count (Which) * 2 * Feed + Feed, Feed, Up);
         end if;
      else
         Rows_Of
           (Current.Gate_Stack, Element_Count (Which) * Feed, Feed, Gate);
         if E.Is_Ok (Status) then
            Rows_Of
              (Current.Up_Stack, Element_Count (Which) * Feed, Feed, Up);
         end if;
      end if;
      if E.Is_Ok (Status) then
         Rows_Of
           (Current.Down_Stack, Element_Count (Which) * Width, Width, Down);
      end if;
      if E.Is_Ok (Status) then
         --  Storage comes from the original stack, but the per-expert
         --  views own the prepared architecture's activation contract.
         --  In particular, keep unsupported reference formats on the CPU.
         Gate.Role := Current.Experts (Which).Gate.Role;
         Gate.Reference_Activations := Current.Experts (Which).Gate.Reference_Activations;
         Up.Role := Current.Experts (Which).Up.Role;
         Up.Reference_Activations := Current.Experts (Which).Up.Reference_Activations;
         Down.Role := Current.Experts (Which).Down.Role;
         Down.Reference_Activations := Current.Experts (Which).Down.Reference_Activations;
      end if;
   end Device_Expert_Views;

   --  Resolve one tensor by name and check its shape against the role it
   --  plays. Every required tensor is resolved during preparation; no name
   --  lookup happens during evaluation.
   --  The role a weight plays, read from its name: what a file calls
   --  "attn_" is an attention projection, "ffn_" a feed-forward one, and
   --  the output head is the output weight or, tied, the token table.
   --  Everything else -- a hybrid's linear layers, the block past the
   --  stack -- is other.
   function Role_Of (Name : String) return T.Weight_Role is
      function Has (Part : String) return Boolean
      is (Ada.Strings.Fixed.Index (Name, Part) > 0);
   begin
      if Name = "output.weight" or else Name = "token_embd.weight" then
         return T.Role_Output;
      elsif Has (".attn_") then
         return T.Role_Attention;
      elsif Has (".ffn_") then
         return T.Role_Feed_Forward;
      else
         return T.Role_Other;
      end if;
   end Role_Of;

   --  Where the tensor at Absolute in the container's joined span is
   --  read: Offset bytes past Base, in storage Span long. The weights' one
   --  span (Weights_Base, past the data's start), or for a model mapped a
   --  file at a time (Weight_Parts) the mapping of the file that holds it.
   procedure Place
     (Item     : Model;
      Absolute : B.Byte_Count;
      Base     : out System.Address;
      Span     : out B.Byte_Count;
      Offset   : out B.Byte_Count) is
   begin
      Base := Item.Weights_Base;
      Span := Item.Weights_Span;
      Offset := Absolute - Item.Arena_Base;
      for Index in 2 .. Item.Weight_Part_Count loop
         if Absolute >= Item.Weight_Parts (Index).Start
           and then Absolute < Item.Weight_Parts (Index).Start + Item.Weight_Parts (Index).Length
         then
            Base := Item.Weight_Parts (Index).Base;
            Span := Item.Weight_Parts (Index).Length;
            Offset := Absolute - Item.Weight_Parts (Index).Start;
         end if;
      end loop;
   end Place;

   procedure Resolve
     (Item     : in out Model;
      Source   : Containers.Container;
      Name     : String;
      Rows     : Element_Count;
      Columns  : Element_Count;
      Result   : out T.View;
      Status   : out E.Error_Info;

      --  What the caller asked to have the weights decoded into, because
      --  that -- and not what the file holds -- is what a backend will read
      --  from this tensor.
      Repack   : Repack_Mode := No_Repack;

      --  False for a tensor decoded once at load and never handed over: a
      --  norm or a bias is a vector by the time anything computes with it,
      --  so the format the file wrote it in is nothing the backend sees.
      Reaches  : Boolean := True)
   is
      Index : constant Natural := Containers.Find_Tensor (Source, Name);
      Base   : System.Address;
      Span   : B.Byte_Count;
      Offset : B.Byte_Count;
   begin
      Result := T.Empty_View;

      if Index = 0 then
         Status := E.Make (E.Arch_Missing_Tensor);
         E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
         return;
      end if;

      if not Containers.Tensor_Is_Supported (Source, Index) then
         Status := E.Make (E.Arch_Invalid_Tensor_Format);
         E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
         E.Add_Text
           (Status, "format",
            Model_Runner.GGUF.Type_Name
              (Containers.Tensor_Format (Source, Index)),
            E.Param_Identifier);
         return;
      end if;

      --  And what the backend can read, which is a different question from
      --  what the container can describe. Asked here, per tensor, while the
      --  model loads: a backend that cannot take a format should refuse the
      --  model that carries it, not meet it in the middle of a token.
      --
      --  Asked of the format the backend will read, which is the repacking
      --  target when there is one. Asking it of the file's format instead
      --  refuses `--repack f32` on a quantized model -- and a backend that
      --  reads binary32 only is exactly the backend repacking exists to make
      --  usable, so the check would have refused every model the flag was
      --  for. It did, once.
      declare
         Seen : constant Model_Runner.GGUF.Tensor_Type :=
           (case Repack is
              when No_Repack | To_Rows =>
                Containers.Tensor_Format (Source, Index),
              when To_F32    => Model_Runner.GGUF.Type_F32,
              when To_BF16   => Model_Runner.GGUF.Type_BF16);
      begin
         if Reaches
           and then not Model_Runner.Backend.Supports (Item.Able, Seen)
         then
            Status := E.Make (E.Backend_Unsupported_Format);
            E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
            E.Add_Text
              (Status, "format", Model_Runner.GGUF.Type_Name (Seen),
               E.Param_Identifier);
            E.Add_Text
              (Status, "backend",
               Model_Runner.Backend.Backend_Name (Item.Able.Kind),
               E.Param_Identifier);
            return;
         end if;
      end;

      --  And where it sits. A backend states the alignment it needs from
      --  tensor storage; a file is free to place a tensor anywhere its own
      --  alignment allows, and the two are not the same number. Where it
      --  is read, not where it is in the file nor in the data: the view is
      --  made at Weights_Base -- the file's mapping at the data's start, or
      --  a heap arena -- plus the tensor's place in the data, and neither
      --  of the two offsets alone says whether that address is aligned. A
      --  file of alignment two placed a tensor that passed in the file, or
      --  in the data, and was not aligned where the mapping put it.
      Place (Item, B.Byte_Count (Containers.Tensor_Offset (Source, Index)), Base, Span, Offset);
      if (Interfaces.Unsigned_64 (System.Storage_Elements.To_Integer (Base))
          + Interfaces.Unsigned_64 (Offset))
         mod Interfaces.Unsigned_64 (Item.Able.Alignment) /= 0
      then
         Status := E.Make (E.Backend_Capability_Missing);
         E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
         E.Add_Text (Status, "capability", "alignment", E.Param_Identifier);
         E.Add_Integer
           (Status, "alignment", Long_Long_Integer (Item.Able.Alignment),
            E.Param_Bytes);
         return;
      end if;

      declare
         Rank      : constant Positive := Containers.Tensor_Rank (Source, Index);
         Contiguous : constant Element_Count :=
           Element_Count (Containers.Tensor_Dimension (Source, Index, 1));
         Remaining : Element_Count := 1;
      begin
         for Axis in 2 .. Rank loop
            Remaining := Remaining
              * Element_Count (Containers.Tensor_Dimension (Source, Index, Axis));
         end loop;

         if Contiguous /= Columns or else Remaining /= Rows then
            Status := E.Make (E.Arch_Invalid_Tensor_Shape);
            E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
            E.Add_Integer (Status, "columns", Long_Long_Integer (Contiguous));
            E.Add_Integer (Status, "rows", Long_Long_Integer (Remaining));
            E.Add_Integer
              (Status, "expected_columns", Long_Long_Integer (Columns));
            E.Add_Integer (Status, "expected_rows", Long_Long_Integer (Rows));
            return;
         end if;

         T.Make
           (Format  => Containers.Tensor_Format (Source, Index),
            Rows    => Rows,
            Columns => Columns,
            Base    => Base,
            Span    => Span,
            Offset  => Offset,
            Result  => Result,
            Status  => Status);

         if E.Is_Error (Status) then
            E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
         end if;
         Result.Role := Role_Of (Name);

         --  Where this matrix is, against what it is called. This is the
         --  one moment the two are in the same place: a view has an address
         --  and no name, and a name is what a watcher asks about.
         if E.Is_Ok (Status) and then Item.Named /= null then
            if Item.Named_Up < Item.Named.all'Length then
               Item.Named_Up := Item.Named_Up + 1;
               Item.Named.all (Item.Named_Up) :=
                 (Base   => Result.Base,
                  Offset => Result.Offset,
                  Name   => Model_Runner.Text.To_Bounded (Name),
                  others => <>);
            end if;
         end if;
      end;
   end Resolve;

   --  Resolve one projection out of a tensor that holds several.
   --
   --  Phi3 writes the queries, keys and values as one tensor and the gate
   --  and the up projection as another. A row is a whole number of blocks in
   --  every format this reads, so a part begins at a block boundary and is
   --  a view over the same bytes at an offset -- no copy, and the part is an
   --  ordinary matrix to everything downstream, including the repacking
   --  pass, which rewrites each part as its own tensor.
   --
   --  The whole shape is checked rather than the part's: a file whose fused
   --  tensor is the wrong size is a file this cannot read, and finding that
   --  out from the first part alone would take the first rows of something
   --  else and call them a projection.
   --
   --  @param Whole_Rows Rows the fused tensor holds altogether.
   --  @param First_Row Row this part starts at.
   --  @param Rows Rows this part holds.
   procedure Resolve_Part
     (Item       : in out Model;
      Source     : Containers.Container;
      Name       : String;
      Whole_Rows : Element_Count;
      Columns    : Element_Count;
      First_Row  : Element_Count;
      Rows       : Element_Count;
      Result     : out T.View;
      Status     : out E.Error_Info;
      Repack     : Repack_Mode := No_Repack)
   is
      Whole : T.View;
   begin
      Result := T.Empty_View;

      --  The whole tensor first, which is where the shape and the format
      --  are checked. Repack reaches it because that check asks what the
      --  backend will read rather than what the file holds.
      Resolve (Item, Source, Name, Whole_Rows, Columns, Whole, Status,
               Repack => Repack);
      if E.Is_Error (Status) then
         return;
      end if;

      declare
         Per_Block : constant Element_Count :=
           Element_Count (Model_Runner.GGUF.Block_Elements (Whole.Format));
         Row_Bytes : constant B.Byte_Count :=
           B.Byte_Count (Columns / Per_Block)
           * B.Byte_Count (Model_Runner.GGUF.Block_Bytes (Whole.Format));
      begin
         if Columns mod Per_Block /= 0 then
            Status := E.Make (E.Arch_Invalid_Tensor_Shape);
            E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
            E.Add_Integer (Status, "columns", Long_Long_Integer (Columns));
            return;
         end if;

         T.Make
           (Format  => Whole.Format,
            Rows    => Rows,
            Columns => Columns,
            Base    => Whole.Base,
            Span    => Whole.Span,
            Offset  => Whole.Offset + B.Byte_Count (First_Row) * Row_Bytes,
            Result  => Result,
            Status  => Status);
         Result.Role := Whole.Role;
      end;

      --  Nothing repacks here. The pass that rewrites weights runs later,
      --  over every view the model holds, and a part is one of those: it
      --  arrives there as an ordinary matrix and is rewritten as its own
      --  tensor, which is also what makes a repacked phi3 model stop being
      --  fused at all.
   end Resolve_Part;

   --  Resolve a one-dimensional normalization weight and decode it once into a
   --  plain vector. Norm weights are read on every layer of every token, and
   --  they are tiny, so keeping them decoded costs little and removes a
   --  dequantization from the inner loop.
   procedure Resolve_Norm
     (Item   : in out Model;
      Source : Containers.Container;
      Name   : String;
      Width  : Element_Count;
      Result : out T.Real_Array_Access;
      Status : out E.Error_Info)
   is
      Weight : T.View;
   begin
      Result := null;
      Resolve (Item, Source, Name, 1, Width, Weight, Status,
               Reaches => False);
      if E.Is_Error (Status) then
         return;
      end if;

      T.Allocate (Width, Result);
      if Result = null then
         Status := E.Make (E.Memory_Allocation_Failed);
         E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
         return;
      end if;

      Mem.Record_Allocation
        (Item.Accounting, Mem.Converted_Weights,
         Interfaces.Unsigned_64 (Width) * 4);
      Mem.Record_Conversion
        (Item.Accounting, Interfaces.Unsigned_64 (Width) * 4);

      T.Dequantize_Row (Weight, 0, Result.all, Status);
      if E.Is_Error (Status) then
         E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
      end if;
   end Resolve_Norm;

   --  Resolve part of a one-dimensional tensor several projections share.
   --
   --  The same arrangement the matrices are in: an architecture that writes
   --  its queries, keys and values as one tensor writes their biases as one
   --  vector too, and each is a run of elements at an offset. Copied out
   --  rather than made a view, because a bias is a few hundred numbers that
   --  are added to a row and nothing gains from sharing them.
   --
   --  @param Whole Elements the whole vector holds.
   --  @param First Element the part starts at.
   --  @param Count Elements the part holds.
   --  A small table of numbers -- Rows of Columns -- read whole into one
   --  array, row after row; or column after column, where the reader
   --  wants it the other way. The convolution's taps are one: the file
   --  keeps a row a component of the mixed projection with the taps along
   --  it, and the convolution wants a tap over every component, so that
   --  a tap is a run of the row it multiplies.
   procedure Resolve_Table
     (Item    : in out Model;
      Source  : Containers.Container;
      Name    : String;
      Rows    : Element_Count;
      Columns : Element_Count;
      Result  : out T.Real_Array_Access;
      Status  : out E.Error_Info;
      Turned  : Boolean := False)
   is
      Weight : T.View;
   begin
      Result := null;
      Resolve (Item, Source, Name, Rows, Columns, Weight, Status,
               Reaches => False);
      if E.Is_Error (Status) then
         return;
      end if;

      T.Allocate (Rows * Columns, Result);
      if Result = null then
         Status := E.Make (E.Memory_Allocation_Failed);
         E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
         return;
      end if;

      Mem.Record_Allocation
        (Item.Accounting, Mem.Converted_Weights,
         Interfaces.Unsigned_64 (Rows * Columns) * 4);
      Mem.Record_Conversion
        (Item.Accounting, Interfaces.Unsigned_64 (Rows * Columns) * 4);

      declare
         Line : Real_Array (0 .. Columns - 1);
      begin
         for Row in 0 .. Rows - 1 loop
            T.Dequantize_Row (Weight, Row, Line, Status);
            if E.Is_Error (Status) then
               E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
               return;
            end if;

            if Turned then
               for Column in 0 .. Columns - 1 loop
                  Result.all (Column * Rows + Row) := Line (Column);
               end loop;
            else
               Result.all (Row * Columns .. (Row + 1) * Columns - 1) := Line;
            end if;
         end loop;
      end;
   end Resolve_Table;

   procedure Resolve_Norm_Part
     (Item   : in out Model;
      Source : Containers.Container;
      Name   : String;
      Whole  : Element_Count;
      First  : Element_Count;
      Count  : Element_Count;
      Result : out T.Real_Array_Access;
      Status : out E.Error_Info)
   is
      Entire : T.Real_Array_Access;
   begin
      Result := null;
      Resolve_Norm (Item, Source, Name, Whole, Entire, Status);
      if E.Is_Error (Status) then
         return;
      end if;

      T.Allocate (Count, Result);
      if Result = null then
         T.Free (Entire);
         Status := E.Make (E.Memory_Allocation_Failed);
         E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
         return;
      end if;

      Result.all := Entire.all (First .. First + Count - 1);
      T.Free (Entire);
   end Resolve_Norm_Part;

   --  Resolve a layer's router and the stack of expert matrices behind it.
   --
   --  A file writes the experts of one layer as a single tensor with the
   --  expert axis outermost, so one expert's rows are contiguous and a view
   --  over them is arithmetic on an offset rather than a copy. That is the
   --  whole reason this is cheap: a mixture model holds no more bytes than
   --  the file does, and no expert is materialized until a position routes
   --  to it.
   procedure Resolve_Experts
     (Item    : in out Model;
      Source  : Containers.Container;
      Index   : Natural;
      Current : in out Layer;
      Status  : out E.Error_Info;
      Repack  : Repack_Mode := No_Repack)
   is
      Width : constant Element_Count :=
        Element_Count (Item.Settings.Embedding);
      Feed  : constant Element_Count :=
        Element_Count (Item.Settings.Expert_Feed);
      Count : constant Element_Count :=
        Element_Count (Item.Settings.Experts);

      --  One expert's rows out of the stack.
      procedure Slice
        (Whole  : T.View;
         Which  : Element_Count;
         Rows   : Element_Count;
         Result : out T.View;
         Status : out E.Error_Info) is
      begin
         T.Make
           (Format  => Whole.Format,
            Rows    => Rows,
            Columns => Whole.Columns,
            Base    => Whole.Base,
            Span    => Whole.Span,
            Offset  =>
              Whole.Offset
              + B.Byte_Count (Which) * B.Byte_Count (Rows)
                * T.Row_Bytes (Whole),
            Result  => Result,
            Status  => Status);
      end Slice;

      Gates, Ups, Downs : T.View;

      --  Whether gate and up are one stack, an expert's gate rows and then
      --  its up rows, as Gemma4 writes them.
      Fused : Boolean := False;

      --  Rows From .. From + Rows - 1 of a stack.
      procedure Rows_Of
        (Whole  : T.View;
         From   : Element_Count;
         Rows   : Element_Count;
         Result : out T.View;
         Status : out E.Error_Info) is
      begin
         T.Make
           (Format  => Whole.Format,
            Rows    => Rows,
            Columns => Whole.Columns,
            Base    => Whole.Base,
            Span    => Whole.Span,
            Offset  => Whole.Offset + B.Byte_Count (From) * T.Row_Bytes (Whole),
            Result  => Result,
            Status  => Status);
      end Rows_Of;

      --  An expert stack's biases, every expert's run of Each end to end:
      --  one vector as an earlier conversion wrote them, or a row an
      --  expert, as llama.cpp's converter writes them -- the same numbers
      --  in the same order, and the file ggml-org publishes was refused
      --  for the shape.
      procedure Resolve_Bias
        (Suffix : String; Each : Element_Count; Into : out T.Real_Array_Access)
      is
         Name  : constant String := Layer_Key (Index, Suffix);
         Found : constant Natural := Containers.Find_Tensor (Source, Name);
      begin
         if Found /= 0 and then Containers.Tensor_Rank (Source, Found) = 2 then
            Resolve_Table (Item, Source, Name, Count, Each, Into, Status);
         else
            Resolve_Norm (Item, Source, Name, Each * Count, Into, Status);
         end if;
      end Resolve_Bias;

   begin
      Current.Number := Index;
      Resolve
        (Item, Source, Layer_Key (Index, "ffn_gate_inp.weight"),
         Count, Width, Current.Router, Status, Repack);
      if E.Is_Error (Status) then
         return;
      end if;

      --  Gemma4's gate and up as one stack, each expert's gate rows then
      --  its up rows: the two stacks are that one, and an expert's gate
      --  and up are its first and second half (Fused, below).
      if Containers.Find_Tensor (Source, Layer_Key (Index, "ffn_gate_up_exps.weight")) /= 0 then
         Resolve
           (Item, Source, Layer_Key (Index, "ffn_gate_up_exps.weight"),
            2 * Feed * Count, Width, Gates, Status, Repack);
         if E.Is_Error (Status) then
            return;
         end if;
         Ups := Gates;
         Fused := True;
      else
         Resolve
           (Item, Source, Layer_Key (Index, "ffn_gate_exps.weight"),
            Feed * Count, Width, Gates, Status, Repack);
         if E.Is_Error (Status) then
            return;
         end if;

         Resolve
           (Item, Source, Layer_Key (Index, "ffn_up_exps.weight"),
            Feed * Count, Width, Ups, Status, Repack);
         if E.Is_Error (Status) then
            return;
         end if;
      end if;

      Resolve
        (Item, Source, Layer_Key (Index, "ffn_down_exps.weight"),
         Width * Count, Feed, Downs, Status, Repack);
      if E.Is_Error (Status) then
         return;
      end if;

      --  And the biases, which this architecture is the first mixture here
      --  to carry: one a router and one for each of an expert's three
      --  projections, laid out as the weights are -- every expert's in one
      --  tensor, taken apart below.
      if Item.Settings.Kind = GPT_OSS then
         Resolve_Norm
           (Item, Source, Layer_Key (Index, "ffn_gate_inp.bias"),
            Element_Count (Item.Settings.Experts), Current.Router_Bias,
            Status);
         if E.Is_Error (Status) then
            return;
         end if;

         Resolve_Bias
           ("ffn_gate_exps.bias", Feed, Current.Expert_Gate_Bias);
         if E.Is_Error (Status) then
            return;
         end if;

         Resolve_Bias
           ("ffn_up_exps.bias", Feed, Current.Expert_Up_Bias);
         if E.Is_Error (Status) then
            return;
         end if;

         Resolve_Bias
           ("ffn_down_exps.bias", Width, Current.Expert_Down_Bias);
         if E.Is_Error (Status) then
            return;
         end if;
      end if;

      --  The bias a mixture chooses by and does not weight by, where the
      --  file carries one -- as the reference runtime reads it, for any
      --  gate. Left unread, a DeepSeek-V3-style file chose its experts by
      --  the gate alone and routed to the wrong ones.
      if Containers.Find_Tensor
           (Source, Layer_Key (Index, "exp_probs_b.bias")) /= 0
      then
         Resolve_Norm
           (Item, Source, Layer_Key (Index, "exp_probs_b.bias"),
            Element_Count (Item.Settings.Experts), Current.Select_Bias,
            Status);
         if E.Is_Error (Status) then
            return;
         end if;
      end if;

      --  Each stack against its experts' count and length, so that a
      --  product reading one expert is told as that expert.
      declare
         procedure Mark (Whole : T.View; Rows : Element_Count) is
         begin
            if Item.Named = null then
               return;
            end if;
            for Index in 1 .. Item.Named_Up loop
               if Item.Named.all (Index).Base = Whole.Base
                 and then Item.Named.all (Index).Offset = Whole.Offset
               then
                  Item.Named.all (Index).Experts := Item.Settings.Experts;
                  Item.Named.all (Index).Slice :=
                    B.Byte_Count (Rows) * T.Row_Bytes (Whole);
                  return;
               end if;
            end loop;
         end Mark;
      begin
         if not Fused then
            Mark (Gates, Feed);
            Mark (Ups, Feed);
         end if;
         Mark (Downs, Width);
      end;

      Current.Experts := new Expert_Array (0 .. Item.Settings.Experts - 1);

      --  The stacks as the device gathers from them; a fused stack is read
      --  by the device's whole layer alone (Fused_Stack), an arm at a time,
      --  and everything else reads its experts a slice at a time.
      if Fused then
         Current.Fused_Stack := Gates;
      else
         Current.Gate_Stack := Gates;
         Current.Up_Stack := Ups;
      end if;
      Current.Down_Stack := Downs;

      for Which in Current.Experts.all'Range loop
         if Fused then
            Rows_Of
              (Gates, Element_Count (Which) * 2 * Feed, Feed,
               Current.Experts.all (Which).Gate, Status);
            if E.Is_Error (Status) then
               return;
            end if;

            Rows_Of
              (Gates, Element_Count (Which) * 2 * Feed + Feed, Feed,
               Current.Experts.all (Which).Up, Status);
            if E.Is_Error (Status) then
               return;
            end if;
         else
            Slice
              (Gates, Element_Count (Which), Feed,
               Current.Experts.all (Which).Gate, Status);
            if E.Is_Error (Status) then
               return;
            end if;

            Slice
              (Ups, Element_Count (Which), Feed,
               Current.Experts.all (Which).Up, Status);
            if E.Is_Error (Status) then
               return;
            end if;
         end if;

         Slice
           (Downs, Element_Count (Which), Width,
            Current.Experts.all (Which).Down, Status);
         if E.Is_Error (Status) then
            return;
         end if;
      end loop;
   end Resolve_Experts;

   procedure Inkling_Tensors
     (Item : in out Model; Source : Containers.Container;
      Settings : Configuration; Load : Boolean; Status : out E.Error_Info)
   is separate;

   procedure Qwen4_Tensors
     (Item : in out Model; Source : Containers.Container;
      Settings : Configuration; Load : Boolean; Status : out E.Error_Info)
   is separate;

   procedure DSpark_Tensors
     (Item : in out Model; Source : Containers.Container;
      Settings : Configuration; Load : Boolean; Status : out E.Error_Info)
   is separate;

   ---------------------
   -- Release_Weights --
   ---------------------

   procedure Release_Weights (Item : in out Model) is
   begin
      --  The device is told before the bytes go, never after.
      --
      --  It remembers a matrix by where its bytes lie, so an address it
      --  holds and this program has freed is an address the next matrix can
      --  be given -- and the device would answer for that one with these
      --  weights. This is the only place the weights are freed, so that it
      --  is the only place that has to remember to say so: there were two,
      --  and the second was found by listing what the first one's fix did
      --  not cover rather than by anything failing.
      --
      --  Said whenever this model holds weights, since a model cannot know
      --  whether the device holds its addresses. But not by one that holds
      --  none: the device forgets every matrix, not only this model's, and
      --  preparing a draft begins by closing it -- which emptied the
      --  device of the model it drafts for, eleven gigabytes that then
      --  came back one matrix a product (34.8 tokens a second to 2.9).
      if Item.Weights_Held
        or else Item.Weights_Span /= 0
        or else Item.Arena /= null
      then
         Model_Runner.Backend.Device.Forget_Matrices;
      end if;
      --  Only what was allocated is released. A borrowed span belongs to the
      --  source that gave it and is unmapped when that source closes.
      B.Free (Item.Arena);
      Item.Arena_Base := 0;
      Item.Weights_Base := System.Null_Address;
      Item.Weights_Span := 0;
      Item.Weights_Held := False;
      Item.Weight_Part_Count := 0;
      if Item.Samples /= null then
         Item.Samples.Taken := False;
      end if;
   end Release_Weights;

   --  The feed-forward gate this architecture was trained with.
   --
   --  Gemma's is a Gaussian error unit; everything else here is a logistic
   --  one. The two are close enough that reading a Gemma file with SiLU
   --  produces fluent wrong text rather than anything that looks broken,
   --  which is why this is decided from the architecture rather than left
   --  to a default.
   --  Which unit a gated block puts on its gate arm, as a number a device
   --  can be given. Beside Gate_Activation rather than anywhere else, so the
   --  two cannot come to disagree about which architecture takes which.
   --
   --  @param Item Model whose architecture decides.
   --  @return Zero for the sigmoid-weighted unit, one for the Gaussian one.
   function Gate_Unit (Item : Model'Class) return Natural
   is (if Item.Settings.Gate_Alpha > 0.0 then 3
       elsif Item.Settings.Kind
             in Gemma | Gemma2 | Gemma3 | Gemma4 | Falcon | Phi2 | GPT2 | Bert
                | Jina_Bert_V2 | Starcoder2 | Gptneox | Mpt
       then 1 else 0);

   procedure Gate_Activation (Item : Model'Class; Target : in out Real_Array)
   is
   begin
      if Item.Settings.Kind
         in Gemma | Gemma2 | Gemma3 | Gemma4 | Falcon | Phi2 | GPT2 | Bert
            | Jina_Bert_V2 | Starcoder2 | Gptneox | Mpt
      then
         K.GELU (Target);
      else
         K.SiLU (Target);
      end if;
   end Gate_Activation;

   --  The complete gated expert activation, shared by scalar and grouped
   --  execution. SITU softcaps both arms while retaining the raw gate's
   --  sigmoid; it cannot be represented by activating the gate alone.
   procedure Expert_Activation
     (Item : Model'Class; Gate : in out Real_Array; Up : Real_Array;
      Reference_Arithmetic : Boolean := False; Peak : access Real := null;
      Block_Peaks : access Real_Array := null) is
      Settings : Configuration renames Item.Settings;
   begin
      if Block_Peaks /= null then
         if Settings.Kind /= Inkling2_Loop or else not Reference_Arithmetic
           or else Gate'Length mod 32 /= 0 or else Block_Peaks.all'Length /= Gate'Length / 32
         then
            raise Constraint_Error with "invalid whole-run activation peaks";
         end if;
         Block_Peaks.all := [others => 0.0];
      end if;
      if Settings.Kind = Inkling2_Loop and then Reference_Arithmetic then
         K.Reference_SiTU (Gate, Up, Settings.Inkling.Gate_Softcap, Settings.Inkling.Up_Softcap);
         if Block_Peaks /= null or else Peak /= null then
            for Index in Gate'Range loop
               if Block_Peaks /= null then
                  declare
                     P : Real renames Block_Peaks.all (Block_Peaks.all'First + (Index - Gate'First) / 32);
                  begin
                     if P >= 0.0 then
                        if N.Is_Finite (Gate (Index)) then
                           P := Real'Max (P, abs (Gate (Index)));
                        else
                           P := -1.0;
                        end if;
                     end if;
                  end;
               elsif Peak.all >= 0.0 then
                  if N.Is_Finite (Gate (Index)) then
                     Peak.all := Real'Max (Peak.all, abs (Gate (Index)));
                  else
                     Peak.all := -1.0;
                  end if;
               end if;
            end loop;
         end if;
      elsif Settings.Kind = Inkling2_Loop then
         for Index in Gate'Range loop
            declare
               Raw : constant Real := Gate (Index);
               Value : constant Real := Up (Up'First + Index - Gate'First);
               Gate_Value : Real := Settings.Inkling.Gate_Softcap
                 * Real (N.Tanh (N.Wide_Real (Raw / Settings.Inkling.Gate_Softcap)));
               Up_Value : constant Real := Settings.Inkling.Up_Softcap
                 * Real (N.Tanh (N.Wide_Real (Value / Settings.Inkling.Up_Softcap)));
            begin
               --  Below -104 the binary32 sigmoid is zero; avoid an
               --  overflowing intermediate exponential for finite inputs.
               Gate_Value := Gate_Value * (if Raw < -104.0 then 0.0 else Sigmoid (Raw));
               Gate (Index) := Gate_Value * Up_Value;
            end;
         end loop;
      elsif Settings.Gate_Alpha > 0.0 then
         K.Clamped_Gate (Gate, Up, Settings.Gate_Alpha, Settings.Gate_Limit);
      else
         Gate_Activation (Item, Gate);
         K.Multiply (Gate, Up);
      end if;
   end Expert_Activation;

   --  The base a layer turns its rotation on.
   --
   --  One base for the whole model everywhere but Gemma3, which turns the
   --  windowed layers on a base of their own -- a small one for a layer that
   --  looks a few positions back and the model's own for the layer that sees
   --  everything. Asked per layer rather than carried in the plan, because
   --  the alternative is a field that can disagree with the window it is
   --  supposed to follow.
   function Turn_Base
     (Settings : Configuration; Layer : Natural) return N.Wide_Real
   is (if Settings.Local_Base > 0.0 and then Windowed_Layer (Settings, Layer)
       then Settings.Local_Base
       else Settings.Rope_Base);

   --  The stretch a layer turns its rotation with.
   --
   --  The model's own everywhere but on Gemma3's windowed layers, which
   --  turn unstretched: the factor a Gemma 3 file states -- eight, on the
   --  4B and up -- is for the layers that see the whole context, and a
   --  layer that looks a thousand positions back was trained on positions
   --  as they are. The reference runtime keeps a separate scale for the
   --  windowed layers and sets it to one for this family. Applied to every
   --  layer, the factor put the 4B's windowed layers at an eighth of their
   --  positions: a six-token prompt answered, a four-hundred-token one
   --  came apart into a word repeated. GPT-OSS, the other family here that
   --  windows on a base of its own, stretches its windowed layers as the
   --  rest, which the reference does too. OLMo-3 and Mellum are Gemma3's
   --  way round: the reference turns their windowed layers with a scale of
   --  one and no magnitude, so a file stating YaRN stretched three layers
   --  in four that were trained unstretched. And LFM3, whose windowed
   --  layers the reference leaves at its default scale of one: an LFM3
   --  file given YaRN four times over read 1,024-token chunks at 86.87
   --  stretched where llama.cpp reads 91.67, and the file unstretched
   --  61.69 against its 61.65.
   function Turn_Scaling
     (Settings : Configuration; Layer : Natural) return K.Rotary_Scaling
   is (if Settings.Kind in Gemma3 | Gemma4 | Olmo2 | Mellum | Lfm3
         and then Windowed_Layer (Settings, Layer)
       then K.Rotary_Scaling'(others => <>)
       else Settings.Scaling);

   --  A score held under a bound, as the architecture that states one puts
   --  it: cap times the hyperbolic tangent of the score over the cap. Small
   --  scores come back nearly unchanged and large ones stop just under the
   --  cap, which is what keeps one key from taking the whole of a softmax.
   --
   --  A cap of zero is no cap, which is every architecture here but Gemma2.
   function Capped (Score : Real; Cap : Real) return Real
   is (if Cap <= 0.0 then Score
       else Real (N.Wide_Real (Cap)
                  * N.Tanh (N.Wide_Real (Score) / N.Wide_Real (Cap))));

   --  The logits held under the bound the architecture states, if it states
   --  one. Applied to what the caller is about to be given rather than to
   --  the row the engine keeps, because it is part of the model's answer
   --  and not part of its bookkeeping.
   procedure Cap_Logits (Settings : Configuration; Values : in out Real_Array)
   is
   begin
      if Settings.Logit_Cap <= 0.0 then
         return;
      end if;

      K.Soft_Cap (Values, Settings.Logit_Cap);
   end Cap_Logits;

   --  The last two things done to a row of logits: the bias the output
   --  projection carries, and the bound the architecture puts on what it
   --  produced. Written once and called from each of the three places that
   --  produce logits -- a token at a time, every position of a batch, and
   --  the last position of one -- because the alternative is three copies
   --  and a fourth place that forgets one of them. That is not a
   --  hypothetical either: an architecture whose feed-forward result was
   --  discarded, and a batched path normalized one way where the rest of the
   --  program normalized another, were both a step written beside a branch
   --  rather than after it.
   procedure Finish_Logits
     (Source : Model'Class;
      Values : in out Real_Array; Reference_Arithmetic : Boolean := False; Add_Bias : Boolean := True) is
   begin
      if Add_Bias and then Source.Output_Bias /= null
        and then Source.Output_Bias.all'Length = Values'Length
      then
         K.Add (Values, Source.Output_Bias.all);
      end if;

      --  Granite divides its logits by a scalar the file carries, before
      --  any bound the architecture states. It states none, so the order is
      --  moot here, but the division is the last thing the model does.
      if Source.Settings.Kind in Granite | Granite_MoE
        and then Source.Settings.Logit_Mul /= 0.0
      then
         K.Scale (Values, 1.0 / Source.Settings.Logit_Mul);
      end if;

      --  Command-R multiplies by its scale where Granite divides by its.
      if Source.Settings.Kind = Command_R
        and then Source.Settings.Logit_Scale /= 0.0
      then
         K.Scale (Values, Source.Settings.Logit_Scale);
      end if;

      if Reference_Arithmetic and then Source.Settings.Kind = Inkling2_Loop
        and then Source.Settings.Logit_Cap > 0.0
      then
         declare
            Reciprocal : constant Real := 1.0 / Source.Settings.Logit_Cap;
         begin
            for Value of Values loop
               Value := Source.Settings.Logit_Cap * Reference_Tanh (Value * Reciprocal);
            end loop;
         end;
      else
         Cap_Logits (Source.Settings, Values);
      end if;
   end Finish_Logits;

   --  Every normalization here multiplies by the gain as the file stores
   --  it. Gemma trains its gains around zero and adds one at the point of
   --  use -- but the converter that writes a Gemma file adds that one to
   --  every norm weight as it writes, so a GGUF gain is already one plus
   --  the trained weight, and a runtime that lifts it again normalizes to
   --  two plus the weight. This engine did, for the whole family: every
   --  Gemma answered in fluent nonsense, and the fixtures and the reference
   --  agreed with it because they shared the belief. The kernels had an
   --  option to lift, and it is gone: nothing in a GGUF asks for it.

   -------------
   -- Account --
   -------------

   procedure Account (Item : in out Session; Wanted : Boolean) is
   begin
      Item.Spent := [others => 0.0];
      Item.Budgeting := Wanted;
   end Account;

   ----------------
   -- Time_Spent --
   ----------------

   function Time_Spent (Item : Session) return Phase_Times is (Item.Spent);

   -------------
   -- Sharing --
   -------------

   function Sharing (Item : Session) return Model_Runner.Shares.Team_Access
   is (Workers_CPU.Sharing (Item.Team));

   --  Charge what has passed since Mark to a phase, and move Mark to now.
   --
   --  Reading the clock is the whole cost of a budget, so it is read once
   --  here and serves as both the end of one phase and the start of the
   --  next: a pair of reads at every boundary would double what the
   --  instrument costs and would also leave the gap between them charged to
   --  nobody.
   procedure Charge
     (Item : in out Session;
      To   : Phase;
      Mark : in out Ada.Real_Time.Time);

   procedure Charge
     (Item : in out Session;
      To   : Phase;
      Mark : in out Ada.Real_Time.Time)
   is
      use type Ada.Real_Time.Time;
      Now : Ada.Real_Time.Time;
   begin
      if not Item.Budgeting then
         return;
      end if;

      Now := Ada.Real_Time.Clock;
      Item.Spent (To) := Item.Spent (To) + Ada.Real_Time.To_Duration (Now - Mark);
      Mark := Now;
   end Charge;

   --  A turning table for an architecture that turns nothing, for the
   --  device's whole layer.
   No_Turns : constant N.Wide_Real_Array (1 .. 0) := [others => 0.0];

   --  Whether a normalization with this shift is the centred one: the
   --  architectures whose normalization centres, and a shift the file
   --  carries. Asked by Normalize and by the pairing for the device, so
   --  that the two cannot disagree.
   --  MPT centres too, but carries no shift: it is a centred normalization
   --  without a bias, the one architecture here that separates the two. So
   --  the test is the kind and the bias together for every other centred
   --  one, and the kind alone for MPT, whose bias is null by design rather
   --  than by absence.
   function Centres
     (Item : Model'Class; Bias : T.Real_Array_Access) return Boolean
   is (Item.Settings.Kind in Mpt | Command_R
       or else (Item.Settings.Kind
                  in Falcon | Phi2 | GPT2 | Bert | Nomic_Bert | Jina_Bert_V2
                     | Starcoder2 | Stablelm | Gptneox | Rwkv6
                and then Bias /= null));

   --  Normalize the way the architecture does, into Target.
   --
   --  Falcon, Phi2, GPT2 and Bert centre and carry a bias; MPT centres and
   --  carries none, so where it centres the shift is zero; everything else
   --  divides by the root mean square and does not. One procedure rather
   --  than a test at each of the nine places a normalization happens,
   --  because nine tests are nine chances to write one of them the other
   --  way round.
   procedure Normalize
     (Item   : Model'Class;
      Source : Real_Array;
      Gain   : Real_Array;
      Bias   : T.Real_Array_Access;
      Target : out Real_Array) is
   begin
      if Centres (Item, Bias) then
         if Bias /= null then
            K.Layer_Norm
              (Source, Gain, Bias.all, Item.Settings.Epsilon, Target);
         else
            declare
               No_Shift : constant Real_Array (Gain'Range) := [others => 0.0];
            begin
               K.Layer_Norm
                 (Source, Gain, No_Shift, Item.Settings.Epsilon, Target);
            end;
         end if;
      else
         K.RMS_Norm (Source, Gain, Item.Settings.Epsilon, Target);
      end if;
   end Normalize;

   --  MPT clamps its queries, keys and values to a magnitude the file
   --  states, before it attends. Applied to the three rows once the
   --  projection has produced them, which is the same as clamping the fused
   --  projection before it is split, because the clamp is elementwise and
   --  MPT carries no bias between the two. A limit of zero -- every other
   --  architecture, and an MPT file that states none -- is no clamp.
   procedure Clip_QKV
     (Limit : N.Real; Query, Key, Value : in out Real_Array)
   is
      procedure Clip (Row : in out Real_Array) is
      begin
         for Value of Row loop
            if Value > Limit then
               Value := Limit;
            elsif Value < -Limit then
               Value := -Limit;
            end if;
         end loop;
      end Clip;
   begin
      if Limit > 0.0 then
         Clip (Query);
         Clip (Key);
         Clip (Value);
      end if;
   end Clip_QKV;

   --  Where each of an RWKV6 block's small tables lies in its pack, in
   --  elements, the model's width W and the two low ranks given: the two
   --  normalizations' gains and shifts, the plain shift's mix, the five
   --  streams' mixes and their map up, the decay's bias and map up, the
   --  bonus, the answer's normalization, and the channel mix's two mixes.
   type Rwkv_Places is record
      First_Norm, Second_Norm, Plain_Mix, Stream_Mix, Stream_Map,
      Decay_Bias, Decay_Map, Bonus, Out_Norm, Channel_Mix, Total :
        Element_Count := 0;
   end record;

   function Rwkv_Places_Of (Settings : Configuration) return Rwkv_Places is
      W     : constant Element_Count := Element_Count (Settings.Embedding);
      D_TM  : constant Element_Count := Element_Count (Settings.Mix_Extra);
      D_Dec : constant Element_Count := Element_Count (Settings.Decay_Extra);
      R     : Rwkv_Places;
   begin
      R.First_Norm  := 0;
      R.Second_Norm := 2 * W;
      R.Plain_Mix   := 4 * W;
      R.Stream_Mix  := 5 * W;
      R.Stream_Map  := 10 * W;
      R.Decay_Bias  := R.Stream_Map + 5 * W * D_TM;
      R.Decay_Map   := R.Decay_Bias + W;
      R.Bonus       := R.Decay_Map + W * D_Dec;
      R.Out_Norm    := R.Bonus + W;
      R.Channel_Mix := R.Out_Norm + 2 * W;
      R.Total       := R.Channel_Mix + 2 * W;
      return R;
   end Rwkv_Places_Of;

   --  Where each of a Mamba2 mixer's small tables lies in its pack, in
   --  elements: the taps a channel, their biases, dt's bias, A, D, and the
   --  normalization's gain.
   type Mamba2_Places is record
      Conv, Bias, Dt, A, D, Gain, Total : Element_Count := 0;
   end record;

   function Mamba2_Places_Of (Settings : Configuration) return Mamba2_Places
   is
      Inner : constant Element_Count := Element_Count (Settings.Inner_Size);
      Heads : constant Element_Count := Element_Count (Settings.Ssm_Heads);
      State : constant Element_Count := Element_Count (Settings.State_Size);
      DXBC  : constant Element_Count :=
        Inner + 2 * Element_Count (Settings.Groups) * State;
      R     : Mamba2_Places;
   begin
      --  Mamba's: the taps over x alone, and dt's bias, A and D a channel
      --  -- A a channel and a state -- with no gain; Jamba's then the gains
      --  of its x-projection's three normalizations, dt's rank, B and C.
      if not Is_Mamba2 (Settings.Kind) then
         R.Conv  := 0;
         R.Bias  := Inner * Element_Count (Settings.Conv_Kernel);
         R.Dt    := R.Bias + Inner;
         R.A     := R.Dt + Inner;
         R.D     := R.A + Inner * State;
         R.Gain  := R.D + Inner;
         R.Total := R.Gain
           + (if Is_Jamba (Settings.Kind)
              then Element_Count (Settings.Time_Rank) + 2 * State
              else 0);
         return R;
      end if;

      R.Conv  := 0;
      R.Bias  := DXBC * Element_Count (Settings.Conv_Kernel);
      R.Dt    := R.Bias + DXBC;
      R.A     := R.Dt + Heads;
      R.D     := R.A + Heads;
      R.Gain  := R.D + Heads;
      R.Total := R.Gain + Inner;
      return R;
   end Mamba2_Places_Of;

   --  The gain and the shift of each of a layer's centred normalizations
   --  laid end to end, for the device, which takes the two as one
   --  resident weight of twice the width. Built once, here, because the
   --  device keeps a weight by its address and the address has to stay:
   --  a pair made at the call would be resident once a call.
   procedure Pair_Norms (Item : Model'Class; Current : in out Layer) is
      procedure Pair
        (Gain, Bias : T.Real_Array_Access;
         Into       : in out T.Real_Array_Access) is
      begin
         if Gain = null
           or else Bias = null
           or else not Centres (Item, Bias)
           or else Gain.all'Length /= Bias.all'Length
         then
            return;
         end if;

         T.Allocate (2 * Gain.all'Length, Into);
         if Into = null then
            return;
         end if;

         Into.all (Into.all'First .. Into.all'First + Gain.all'Length - 1) :=
           Gain.all;
         Into.all (Into.all'First + Gain.all'Length .. Into.all'Last) :=
           Bias.all;
      end Pair;
   begin
      Pair (Current.Attention_Norm, Current.Attention_Norm_Bias,
            Current.Attention_Norm_Pair);
      Pair (Current.Feed_Norm, Current.Feed_Norm_Bias,
            Current.Feed_Norm_Pair);
      Pair (Current.Post_Attention_Norm, Current.Post_Attention_Norm_Bias,
            Current.Post_Attention_Norm_Pair);
      Pair (Current.Post_Feed_Norm, Current.Post_Feed_Norm_Bias,
            Current.Post_Feed_Norm_Pair);

      --  And a linear layer's three rows of numbers as one, for the
      --  device's rule step.
      if Current.A_Log /= null and then Current.DT_Bias /= null
        and then Current.State_Norm /= null
        and then Current.A_Log.all'Length = Current.DT_Bias.all'Length
      then
         declare
            Heads : constant Element_Count := Current.A_Log.all'Length;
            Wide  : constant Element_Count := Current.State_Norm.all'Length;
         begin
            T.Allocate (2 * Heads + Wide, Current.Linear_Numbers);
            if Current.Linear_Numbers /= null then
               Current.Linear_Numbers.all (0 .. Heads - 1) :=
                 Current.A_Log.all;
               Current.Linear_Numbers.all (Heads .. 2 * Heads - 1) :=
                 Current.DT_Bias.all;
               Current.Linear_Numbers.all (2 * Heads .. 2 * Heads + Wide - 1) :=
                 Current.State_Norm.all;
            end if;
         end;
      end if;

      --  And an RWKV6 block's small tables as one, for the device's
      --  sequence: every one of them present and of the length its place
      --  says, or no pack and the block goes a step at a time.
      if Is_RWKV (Item.Settings.Kind)
        and then Current.Attention_Norm /= null
        and then Current.Attention_Norm_Bias /= null
        and then Current.Second_Attention_Norm /= null
        and then Current.Second_Attention_Norm_Bias /= null
        and then Current.Rwkv_Lerp_X /= null
        and then Current.Rwkv_Lerp_Fused /= null
        and then Current.Rwkv_TM_W2 /= null
        and then Current.Rwkv_Decay /= null
        and then Current.Rwkv_Decay_W2 /= null
        and then Current.Rwkv_First /= null
        and then Current.Rwkv_TM_LN /= null
        and then Current.Rwkv_TM_LN_Bias /= null
        and then Current.Rwkv_CM_Lerp_K /= null
        and then Current.Rwkv_CM_Lerp_R /= null
      then
         declare
            P : constant Rwkv_Places := Rwkv_Places_Of (Item.Settings);
            W : constant Element_Count :=
              Element_Count (Item.Settings.Embedding);

            procedure Put (At_Element : Element_Count; From : T.Real_Array_Access)
            is
            begin
               Current.Rwkv_Pack.all
                 (At_Element .. At_Element + From.all'Length - 1) := From.all;
            end Put;
         begin
            if Current.Rwkv_Lerp_Fused.all'Length = 5 * W
              and then Current.Rwkv_TM_W2.all'Length
                       = P.Decay_Bias - P.Stream_Map
              and then Current.Rwkv_Decay_W2.all'Length
                       = P.Bonus - P.Decay_Map
              and then Current.Rwkv_First.all'Length = W
            then
               T.Allocate (P.Total, Current.Rwkv_Pack);
               if Current.Rwkv_Pack /= null then
                  Put (P.First_Norm, Current.Attention_Norm);
                  Put (P.First_Norm + W, Current.Attention_Norm_Bias);
                  Put (P.Second_Norm, Current.Second_Attention_Norm);
                  Put (P.Second_Norm + W, Current.Second_Attention_Norm_Bias);
                  Put (P.Plain_Mix, Current.Rwkv_Lerp_X);
                  Put (P.Stream_Mix, Current.Rwkv_Lerp_Fused);
                  Put (P.Stream_Map, Current.Rwkv_TM_W2);
                  Put (P.Decay_Bias, Current.Rwkv_Decay);
                  Put (P.Decay_Map, Current.Rwkv_Decay_W2);
                  Put (P.Bonus, Current.Rwkv_First);
                  Put (P.Out_Norm, Current.Rwkv_TM_LN);
                  Put (P.Out_Norm + W, Current.Rwkv_TM_LN_Bias);
                  Put (P.Channel_Mix, Current.Rwkv_CM_Lerp_K);
                  Put (P.Channel_Mix + W, Current.Rwkv_CM_Lerp_R);
               end if;
            end if;
         end;
      end if;

      --  And a Mamba or Mamba2 mixer's, every table present at the length
      --  its place says, or no pack and the mixer goes a step at a time.
      if (Pure_SSM (Item.Settings.Kind)
          or else (Is_Jamba (Item.Settings.Kind)
                   and then Current.Ssm_Dt_Norm /= null
                   and then Current.Ssm_B_Norm /= null
                   and then Current.Ssm_C_Norm /= null))
        and then Current.Conv /= null and then Current.Conv_Bias /= null
        and then Current.DT_Bias /= null and then Current.Ssm_A /= null
        and then Current.Ssm_D /= null
        and then (Current.State_Norm /= null
                  or else not Is_Mamba2 (Item.Settings.Kind))
      then
         declare
            P : constant Mamba2_Places := Mamba2_Places_Of (Item.Settings);

            procedure Put (At_Element : Element_Count;
                           From : T.Real_Array_Access) is
            begin
               Current.Ssm_Pack.all
                 (At_Element .. At_Element + From.all'Length - 1) := From.all;
            end Put;
         begin
            if Current.Conv.all'Length = P.Bias - P.Conv
              and then Current.Conv_Bias.all'Length = P.Dt - P.Bias
              and then Current.DT_Bias.all'Length = P.A - P.Dt
              and then Current.Ssm_A.all'Length = P.D - P.A
              and then Current.Ssm_D.all'Length = P.Gain - P.D
              and then (if Is_Mamba2 (Item.Settings.Kind)
                        then Current.State_Norm.all'Length = P.Total - P.Gain
                        elsif Is_Jamba (Item.Settings.Kind)
                        then Current.Ssm_Dt_Norm.all'Length
                             + Current.Ssm_B_Norm.all'Length
                             + Current.Ssm_C_Norm.all'Length
                             = P.Total - P.Gain
                        else P.Total = P.Gain)
            then
               T.Allocate (P.Total, Current.Ssm_Pack);
               if Current.Ssm_Pack /= null then
                  Put (P.Conv, Current.Conv);
                  Put (P.Bias, Current.Conv_Bias);
                  Put (P.Dt, Current.DT_Bias);
                  Put (P.A, Current.Ssm_A);
                  Put (P.D, Current.Ssm_D);
                  if Is_Mamba2 (Item.Settings.Kind) then
                     Put (P.Gain, Current.State_Norm);
                  elsif Is_Jamba (Item.Settings.Kind) then
                     Put (P.Gain, Current.Ssm_Dt_Norm);
                     Put (P.Gain + Current.Ssm_Dt_Norm.all'Length,
                          Current.Ssm_B_Norm);
                     Put (P.Gain + Current.Ssm_Dt_Norm.all'Length
                          + Current.Ssm_B_Norm.all'Length,
                          Current.Ssm_C_Norm);
                  end if;
               end if;
            end if;
         end;
      end if;
   end Pair_Norms;

   --  Whether a layer's normalizations go to the device centred: every
   --  one the layer has is paired above. All or none: the device's
   --  sequence centres a layer's normalizations together, and a layer
   --  with one centred and one not -- a GPT-2 file without its
   --  feed-forward shift is the one that would be -- goes a step at a
   --  time.
   function Norms_Shifted (L : Layer) return Boolean
   is (L.Attention_Norm_Pair /= null
       or else L.Post_Attention_Norm_Pair /= null);

   function Norms_Agree (L : Layer) return Boolean
   is ((L.Attention_Norm = null
        or else (L.Attention_Norm_Pair /= null) = Norms_Shifted (L))
       and then (L.Feed_Norm = null
                 or else (L.Feed_Norm_Pair /= null) = Norms_Shifted (L))
       and then (L.Post_Attention_Norm = null
                 or else (L.Post_Attention_Norm_Pair /= null)
                         = Norms_Shifted (L))
       and then (L.Post_Feed_Norm = null
                 or else (L.Post_Feed_Norm_Pair /= null)
                         = Norms_Shifted (L)));

   --  A normalization's weight as the device takes it: the pair where
   --  the layer's are centred, the gain where not, and null where the
   --  layer has not got one. By reference, because the device keeps a
   --  weight by its address.
   function Device_Norm
     (Gain, Pair : T.Real_Array_Access) return T.Real_Array_Access
   is (if Pair /= null then Pair else Gain);

   --  The state a position is left with: what the last layer produced,
   --  through the model's final normalization where it has one.
   --
   --  Bert has not got one, and that is not an omission in the file. Its
   --  layers normalize on the way out of each sublayer rather than on the
   --  way in, so the last thing the last layer did was normalize what it
   --  produced, and a second normalization here would be one the model was
   --  never trained with. What "nothing" has to be is a copy, because every
   --  caller of this writes somewhere other than where it read.
   procedure Final_State
     (Item   : Model'Class;
      Source : Real_Array;
      Target : out Real_Array) is
   begin
      if Item.Output_Norm = null then
         Target := Source;
      else
         Normalize
           (Item, Source, Item.Output_Norm.all, Item.Output_Norm_Bias,
            Target);
      end if;
   end Final_State;

   --  Normalize what a sublayer produced, where the architecture says so.
   --
   --  Gemma2 normalizes on the way out of each sublayer as well as on the
   --  way in; every other architecture here does nothing between the
   --  sublayer and the residual add. Given the layer's gain, which is null
   --  for those, so this is a call that costs a test rather than four call
   --  sites that each have to remember.
   procedure Post_Norm
     (Item   : Model'Class;
      Gain   : T.Real_Array_Access;
      Target : in out Real_Array;

      --  The scratch as a reference rather than as an array, because it is
      --  allocated only for the architecture that needs it: passing
      --  Room.all at a call site would dereference a null buffer for every
      --  architecture that does not, before this procedure could decide it
      --  had nothing to do. It did, and every model in the sweep failed as
      --  an invariant violation.
      Room   : T.Real_Array_Access) is
   begin
      if Gain = null or else Room = null then
         return;
      end if;

      K.RMS_Norm (Target, Gain.all, Item.Settings.Epsilon, Room.all);
      Target := Room.all;
   end Post_Norm;

   --  Add what a sublayer produced to the residual, normalizing on whichever
   --  side of the add the architecture normalizes.
   --
   --  Two arrangements meet here. Gemma2 normalizes what the sublayer
   --  produced and adds that to the residual; Bert adds it and then
   --  normalizes the sum. The same two tensors, read in the same two places,
   --  computing different models -- and the only thing that distinguishes
   --  them is which side of the add falls under the normalization.
   --
   --  Written once for that reason. A sublayer joins a residual at four
   --  places in this file, and a difference this quiet, repeated four times,
   --  is a difference three of them would eventually stop having.
   procedure Join_Residual
     (Item     : Model'Class;
      Produced : in out Real_Array;
      Residual : in out Real_Array;
      Gain     : T.Real_Array_Access;
      Bias     : T.Real_Array_Access;
      Room     : T.Real_Array_Access) is
   begin
      if not Normalizes_After (Item.Settings.Kind) then
         Post_Norm (Item, Gain, Produced, Room);
         if Item.Settings.Kind in Granite | Granite_MoE
           and then Item.Settings.Residual_Mul /= 0.0
         then
            K.Scale (Produced, Item.Settings.Residual_Mul);
         end if;
         K.Add (Residual, Produced);
         return;
      end if;

      K.Add (Residual, Produced);

      if Gain /= null and then Room /= null then
         Normalize (Item, Residual, Gain.all, Bias, Room.all);
         Residual := Room.all;
      end if;
   end Join_Residual;

   --  Normalize a projection over the whole of its width, in place, as the
   --  code variant of jina-bert-v2 does its queries and its keys: a centred
   --  normalization with a gain and a shift, over the projection rather
   --  than a head of it. The room is the projection's own width, taken
   --  here: the keys' is not the layer's where the key heads are fewer,
   --  and a scratch of the layer width would be the wrong length for them.
   --  Nothing is done where the gain is null.
   procedure Normalize_Whole
     (Item   : Model'Class;
      Vector : in out Real_Array;
      Gain   : T.Real_Array_Access;
      Bias   : T.Real_Array_Access)
   is
      Room : Real_Array (Vector'Range);
   begin
      if Gain = null then
         return;
      end if;

      Normalize (Item, Vector, Gain.all, Bias, Room);
      Vector := Room;
   end Normalize_Whole;

   --  The code variant's third normalization of the attention sublayer:
   --  the layer's input is added once more to the residual as the first
   --  join normalized it, and the sum is normalized again by a gain and a
   --  shift of its own. Input is the layer's input as it stood before the
   --  first join, which the caller kept.
   procedure Join_Again
     (Item     : Model'Class;
      Residual : in out Real_Array;
      Input    : Real_Array;
      Current  : Layer;
      Room     : T.Real_Array_Access) is
   begin
      if Current.Second_Attention_Norm = null or else Room = null then
         return;
      end if;

      K.Add (Residual, Input);
      Normalize
        (Item, Residual, Current.Second_Attention_Norm.all,
         Current.Second_Attention_Norm_Bias, Room.all);
      Residual := Room.all;
   end Join_Again;

   --  What the embedding row is multiplied by before the first layer.
   --
   --  One everywhere but Gemma, which scales by the square root of the
   --  embedding width -- about forty on a model of a useful size, so a file
   --  read without it produces text rather than a refusal, and the text is
   --  wrong. Computed here rather than stored, because it is one square root
   --  per token and the alternative is a field that can disagree with the
   --  architecture that decides it.
   function Embedding_Scale (Item : Model'Class) return Real
   is (if Item.Settings.Kind in Gemma | Gemma2 | Gemma3 | Gemma4
       then Real (N.Sqrt (N.Wide_Real (Item.Settings.Embedding)))
       elsif Item.Settings.Kind in Granite | Granite_MoE
             and then Item.Settings.Embedding_Mul /= 0.0
       then Item.Settings.Embedding_Mul
       else 1.0);

   --  Rows of the output head a draft from the block past the stack reads.
   --  See Draft_Next.
   Draft_Vocabulary : constant := 65_536;

   --  The first Rows rows of Head written again as the legacy four-bit
   --  kind, into Room: decoded a row at a time and encoded a block at a
   --  time the way the reference encoder writes one -- the scale is the
   --  value of largest magnitude over minus eight, with its sign, and each
   --  weight the nearest of sixteen steps of it, the first sixteen in the
   --  low nibbles and the last in the high. Room is null where Head's
   --  width is not whole blocks or its format is already four bits or
   --  fewer, and on any failure.
   --
   --  Or, with Five, the legacy five-bit kind, as ggml's reference
   --  encoder writes it: the scale the value of largest magnitude over
   --  minus sixteen, each weight the nearest of thirty-two steps, its low
   --  four bits in a nibble and the fifth gathered into a word before them
   --  -- from eight bits only, where it is the smaller.
   procedure Encode_Four_Bits
     (Accounting : in out Model_Runner.Memory.Account;
      Head       : T.View;
      Rows       : Element_Count;
      Threads    : Positive;
      Room       : out B.Byte_Array_Access;
      Status     : out E.Error_Info;
      Five       : Boolean := False)
   is
      use type Model_Runner.GGUF.Tensor_Type;
      use type Interfaces.Unsigned_16;
      use type Interfaces.Unsigned_32;

      --  The legacy four-bit block: a binary16 scale and thirty-two
      --  nibbles, eighteen bytes; the five-bit one has the fifth bits'
      --  word between, twenty-two.
      Block_Width : constant := 32;
      Block_Bytes : constant B.Byte_Count := (if Five then 22 else 18);

      Blocks : constant Element_Count := Head.Columns / Block_Width;
      Row_Bytes : constant B.Byte_Count := B.Byte_Count (Blocks) * Block_Bytes;
      Needed : constant B.Byte_Count := Row_Bytes * B.Byte_Count (Rows);
   begin
      Status := E.Success;
      Room := null;

      if Rows = 0
        or else Rows > Head.Rows
        or else Head.Columns mod Block_Width /= 0
        or else (Five and then Head.Format /= Model_Runner.GGUF.Type_Q8_0)
        or else Head.Format not in Model_Runner.GGUF.Type_F32
                                 | Model_Runner.GGUF.Type_F16
                                 | Model_Runner.GGUF.Type_BF16
                                 | Model_Runner.GGUF.Type_Q8_0
                                 | Model_Runner.GGUF.Type_Q6_K
                                 | Model_Runner.GGUF.Type_Q5_K
                                 | Model_Runner.GGUF.Type_Q5_0
                                 | Model_Runner.GGUF.Type_Q5_1
      then
         return;
      end if;

      Mem.Check_Allocation
        (Accounting, Mem.Converted_Weights,
         Interfaces.Unsigned_64 (Needed), Status);
      if E.Is_Error (Status) then
         return;
      end if;

      B.Allocate (Needed, Room);
      if Room = null then
         Status := E.Make (E.Memory_Allocation_Failed);
         return;
      end if;

      Mem.Record_Allocation
        (Accounting, Mem.Converted_Weights, Interfaces.Unsigned_64 (Needed));

      declare
         Target : B.Byte_Array renames Room.all;

         protected Trouble is
            procedure Note (Reason : E.Error_Info);
            function Reason return E.Error_Info;
         private
            Bad : E.Error_Info := E.Success;
         end Trouble;

         protected body Trouble is
            procedure Note (Reason : E.Error_Info) is
            begin
               if E.Is_Ok (Bad) then
                  Bad := Reason;
               end if;
            end Note;

            function Reason return E.Error_Info is (Bad);
         end Trouble;

         procedure Encode (First, Last : Element_Count) is
            Row    : N.Real_Array (0 .. Head.Columns - 1);
            Status : E.Error_Info;
         begin
            for Which in First .. Last loop
               T.Dequantize_Row (Head, Which, Row, Status);
               if E.Is_Error (Status) then
                  Trouble.Note (Status);
                  return;
               end if;

               for Block in 0 .. Blocks - 1 loop
                  declare
                     At_Byte : constant B.Byte_Count :=
                       Target'First + B.Byte_Count (Which) * Row_Bytes
                       + B.Byte_Count (Block) * Block_Bytes;
                     From    : constant Element_Count := Block * Block_Width;
                     Largest : Real := 0.0;
                     Signed  : Real := 0.0;
                  begin
                     for J in 0 .. Block_Width - 1 loop
                        if abs Row (From + Element_Count (J)) > Largest then
                           Largest := abs Row (From + Element_Count (J));
                           Signed := Row (From + Element_Count (J));
                        end if;
                     end loop;

                     declare
                        Scale   : constant Real :=
                          Signed / (if Five then -16.0 else -8.0);
                        Inverse : constant Real :=
                          (if Scale /= 0.0 then 1.0 / Scale else 0.0);
                        Bits    : constant Interfaces.Unsigned_16 :=
                          Interfaces.Unsigned_16 (N.To_Half (Scale));
                        Top     : constant Integer := (if Five then 31 else 15);
                        Centre  : constant Real := (if Five then 16.5 else 8.5);
                        Quants  : constant B.Byte_Count := (if Five then 6 else 2);
                        Fifths  : Interfaces.Unsigned_32 := 0;

                        function Step (Value : Real) return B.Byte is
                          (B.Byte
                             (Integer'Min
                                (Top,
                                 Integer'Max
                                   (0,
                                    Integer
                                      (Real'Truncation
                                         (Value * Inverse + Centre))))));
                     begin
                        Target (At_Byte) :=
                          B.Byte (Bits and 16#FF#);
                        Target (At_Byte + 1) :=
                          B.Byte (Interfaces.Shift_Right (Bits, 8));

                        for J in 0 .. 15 loop
                           declare
                              Low  : constant B.Byte :=
                                Step (Row (From + Element_Count (J)));
                              High : constant B.Byte :=
                                Step (Row (From + Element_Count (J) + 16));
                           begin
                              Target (At_Byte + Quants + B.Byte_Count (J)) :=
                                (Low and 16#0F#)
                                or Interfaces.Shift_Left (High and 16#0F#, 4);
                              Fifths := Fifths
                                or Interfaces.Shift_Left
                                     (Interfaces.Unsigned_32
                                        (Interfaces.Shift_Right (Low, 4)), J)
                                or Interfaces.Shift_Left
                                     (Interfaces.Unsigned_32
                                        (Interfaces.Shift_Right (High, 4)),
                                      J + 16);
                           end;
                        end loop;

                        if Five then
                           for K in 0 .. 3 loop
                              Target (At_Byte + 2 + B.Byte_Count (K)) :=
                                B.Byte (Interfaces.Shift_Right (Fifths, 8 * K)
                                        and 16#FF#);
                           end loop;
                        end if;
                     end;
                  end;
               end loop;
            end loop;
         end Encode;

         Workers : constant Positive :=
           Positive'Min (Threads, Positive'Max (1, Natural (Rows / 4096)));
         Share   : constant Element_Count :=
           (Rows + Element_Count (Workers) - 1) / Element_Count (Workers);

         task type Encoder is
            entry Start (First, Last : Element_Count);
         end Encoder;

         task body Encoder is
            From, To : Element_Count;
         begin
            accept Start (First, Last : Element_Count) do
               From := First;
               To := Last;
            end Start;
            Encode (From, To);
         exception
            when others =>
               Trouble.Note (E.Make (E.Internal_Invariant_Violated));
         end Encoder;
      begin
         declare
            Team : array (1 .. Workers) of Encoder;
         begin
            for Index in Team'Range loop
               declare
                  First : constant Element_Count :=
                    Element_Count (Index - 1) * Share;
               begin
                  Team (Index).Start
                    (First, Element_Count'Min (Rows - 1, First + Share - 1));
               end;
            end loop;
         end;

         Status := Trouble.Reason;
      end;

      if E.Is_Error (Status) then
         Mem.Record_Release
           (Accounting, Mem.Converted_Weights,
            Interfaces.Unsigned_64 (Needed));
         B.Free (Room);
      end if;
   end Encode_Four_Bits;

   --  A view over Room as the four-bit rows Encode_Four_Bits wrote, or
   --  the empty view where it wrote none.
   function Four_Bit_View
     (Room : B.Byte_Array_Access; Rows, Columns : Element_Count;
      Role : T.Weight_Role;
      Format : Model_Runner.GGUF.Tensor_Type := Model_Runner.GGUF.Type_Q4_0)
      return T.View
   is
      Fresh  : T.View;
      Status : E.Error_Info;
   begin
      if Room = null then
         return T.Empty_View;
      end if;

      T.Make
        (Format  => Format,
         Rows    => Rows,
         Columns => Columns,
         Data    => Room,
         Offset  => 0,
         Result  => Fresh,
         Status  => Status);
      if E.Is_Error (Status) then
         return T.Empty_View;
      end if;

      Fresh.Role := Role;
      return Fresh;
   end Four_Bit_View;

   ------------------
   -- Lighten_Head --
   ------------------

   procedure Lighten_Head
     (Item    : in out Model;
      Threads : Positive := 1;
      Status  : out E.Error_Info)
   is
      Head : constant T.View :=
        (if T.Is_Present (Item.Output_As_Stored) then Item.Output_As_Stored
         else Item.Output);
   begin
      Status := E.Success;
      if Item.Runtime_Pairs /= null then
         Status := E.Make (E.Arch_Unsupported_Feature);
         E.Add_Text (Status, "feature", "runtime_adapter_draft", E.Param_Identifier);
         return;
      end if;
      if Item.Light_Head /= null then
         return;
      end if;

      Encode_Four_Bits
        (Item.Accounting, Head, Head.Rows, Threads, Item.Light_Head, Status);
      if Item.Light_Head /= null then
         Item.Output :=
           Four_Bit_View (Item.Light_Head, Head.Rows, Head.Columns, Head.Role);
      end if;
   end Lighten_Head;

   ------------------------
   -- Lighten_Draft_Head --
   ------------------------

   procedure Lighten_Draft_Head
     (Item    : in out Model;
      Threads : Positive := 1;
      Status  : out E.Error_Info)
   is
      Head : constant T.View :=
        (if T.Is_Present (Item.Output_As_Stored) then Item.Output_As_Stored
         else Item.Output);
      Rows : constant Element_Count :=
        Element_Count'Min (Head.Rows, Draft_Vocabulary);
   begin
      Status := E.Success;
      if Item.Draft_Head_Bytes /= null then
         return;
      end if;

      --  A head read by the tiled kernels (Qwen4's Q6_K) is read faster as
      --  it is than as the four-bit copy, which has no tiled kernel: the
      --  draft then reads the head's first rows where they lie. Qwen4's
      --  draft head took 5.5 ms a proposal as the copy and 2.6 as stored,
      --  drafted generation 15.9 -> 16.5 tok/s, the same text.
      if Item.Output.Tiled then
         return;
      end if;

      Encode_Four_Bits
        (Item.Accounting, Head, Rows, Threads, Item.Draft_Head_Bytes, Status);
      Item.Draft_Head :=
        Four_Bit_View (Item.Draft_Head_Bytes, Rows, Head.Columns, Head.Role);
   end Lighten_Draft_Head;

   ------------------------
   -- Lighten_Next_Block --
   ------------------------

   procedure Lighten_Next_Block
     (Item    : in out Model;
      Threads : Positive := 1;
      Status  : out E.Error_Info)
   is
      use type Model_Runner.GGUF.Tensor_Type;
      Used : Natural := 0;

      procedure Lighten (View : in out T.View);

      procedure Lighten (View : in out T.View) is
         Local : E.Error_Info;
      begin
         --  Eight bits, and six and five in super-blocks: Swift-1.5-
         --  Qwen3.8-27B's block is Q6_K, a proposal's 4.75 ms of it.
         if View.Format not in Model_Runner.GGUF.Type_Q8_0
                             | Model_Runner.GGUF.Type_Q6_K
                             | Model_Runner.GGUF.Type_Q5_K
           or else Used = Item.Next_Light'Last
         then
            return;
         end if;

         Encode_Four_Bits
           (Item.Accounting, View, View.Rows, Threads,
            Item.Next_Light (Used + 1), Local);
         if Item.Next_Light (Used + 1) /= null then
            Used := Used + 1;
            View := Four_Bit_View
              (Item.Next_Light (Used), View.Rows, View.Columns, View.Role);
         elsif E.Is_Error (Local) then
            Status := Local;
         end if;
      end Lighten;
   begin
      Status := E.Success;
      if Item.Next = null or else Item.Next_Light (1) /= null then
         return;
      end if;

      for Layer of Item.Next.all loop
         Lighten (Layer.Query);
         Lighten (Layer.Key);
         Lighten (Layer.Value);
         Lighten (Layer.Attention_Out);
         Lighten (Layer.Gate);
         Lighten (Layer.Up);
         Lighten (Layer.Down);
         Lighten (Layer.Next_Proj);
      end loop;
   end Lighten_Next_Block;

   -------------------
   -- Lighten_Draft --
   -------------------

   procedure Lighten_Draft
     (Item    : in out Model;
      Threads : Positive := 1;
      Status  : out E.Error_Info)
   is
      Layers : E.Error_Info;
   begin
      if Item.Settings.Kind = DFlash then
         Status := E.Success;
         return;
      end if;
      Lighten_Head (Item, Threads, Status);
      Lighten_Layers (Item, Threads, Layers);
      if E.Is_Ok (Status) then
         Status := Layers;
      end if;
   end Lighten_Draft;

   --------------------
   -- Lighten_Layers --
   --------------------

   procedure Lighten_Layers
     (Item    : in out Model;
      Threads : Positive := 1;
      Status  : out E.Error_Info)
   is
      use type Model_Runner.GGUF.Tensor_Type;
      Per_Layer : constant := 7;
      Used : Natural := 0;

      procedure Lighten (View : in out T.View);

      procedure Lighten (View : in out T.View) is
         Local : E.Error_Info;
      begin
         if View.Format /= Model_Runner.GGUF.Type_Q8_0
           or else Used = Item.Layers_Light'Last
         then
            return;
         end if;

         Encode_Four_Bits
           (Item.Accounting, View, View.Rows, Threads,
            Item.Layers_Light (Used + 1), Local, Five => True);
         if Item.Layers_Light (Used + 1) /= null then
            Used := Used + 1;
            View := Four_Bit_View
              (Item.Layers_Light (Used), View.Rows, View.Columns, View.Role,
               Model_Runner.GGUF.Type_Q5_0);
         elsif E.Is_Error (Local) then
            Status := Local;
         end if;
      end Lighten;
   begin
      Status := E.Success;
      if Item.Runtime_Pairs /= null then
         Status := E.Make (E.Arch_Unsupported_Feature);
         E.Add_Text (Status, "feature", "runtime_adapter_repack", E.Param_Identifier);
         return;
      end if;
      if Item.Layers = null or else Item.Layers_Light /= null then
         return;
      end if;

      Item.Layers_Light :=
        new Light_List (1 .. Per_Layer * Item.Layers.all'Length);

      for Layer of Item.Layers.all loop
         Lighten (Layer.Query);
         Lighten (Layer.Key);
         Lighten (Layer.Value);
         Lighten (Layer.Attention_Out);
         Lighten (Layer.Gate);
         Lighten (Layer.Up);
         Lighten (Layer.Down);
      end loop;
   end Lighten_Layers;

   ---------------------
   -- Warm_Host_Pages --
   ---------------------

   procedure Warm_Host_Pages
     (Item : Model;
      Stop : Model_Runner.Cancellation.Token_Reference := null)
   is
      Seen : B.Byte := 0 with Volatile;

      procedure Touch (View : T.View);

      procedure Touch (View : T.View) is
         Page : constant B.Byte_Count := 4096;
      begin
         if View.Span = 0
           or else System."=" (View.Base, System.Null_Address)
           or else Model_Runner.Cancellation.Is_Cancelled (Stop)
         then
            return;
         end if;

         declare
            Held : B.Byte_Array (1 .. View.Span)
              with Import, Address => View.Base, Volatile;
            At_Byte : B.Byte_Count := 1;
         begin
            while At_Byte <= View.Span loop
               Seen := Seen xor Held (At_Byte);
               At_Byte := At_Byte + Page;
               --  Asked to stop, it stops within a few megabytes, not at
               --  the end of a view of gigabytes: leaving waits for it.
               exit when At_Byte mod (1024 * Page) = 1
                 and then Model_Runner.Cancellation.Is_Cancelled (Stop);
            end loop;
         end;
      end Touch;
   begin
      if Item.Layers = null or else not Item.Split_Feed then
         return;
      end if;

      for Layer of Item.Layers.all loop
         if Layer.Host_Feed then
            Touch (Layer.Gate);
            Touch (Layer.Up);
            Touch (Layer.Down);
            Touch (Layer.File_Gate);
            Touch (Layer.File_Up);
            Touch (Layer.File_Down);
         end if;

         if Layer.Experts /= null and then not Item.Stacked
           and then not Layer.Mixture_Held
         then
            for One of Layer.Experts.all loop
               Touch (One.Gate);
               Touch (One.Up);
               Touch (One.Down);
            end loop;
         end if;
      end loop;
   end Warm_Host_Pages;

   -----------------
   -- Head_Format --
   -----------------

   function Head_Format
     (Item : Model) return Model_Runner.GGUF.Tensor_Type
   is (Item.Output.Format);

   -------------
   -- Prepare --
   -------------

   ------------------
   -- Use_Template --
   ------------------

   procedure Use_Template
     (Item   : in out Model;
      Source : String;
      Bounds : Model_Runner.Limits.Model_Limits;
      Status : out Model_Runner.Errors.Error_Info;
      Name   : String := "") is
   begin
      Model_Runner.Templates.Close (Item.Chat);
      Model_Runner.Templates.Compile (Item.Chat, Source, Bounds, Status);
      Item.Chat_Present := E.Is_Ok (Status);
      Item.Chat_Status := Status;
      Set_Template_Format
        (Item, (if E.Is_Error (Status) then ""
                elsif Name /= "" then Name else Model_Runner.Templates.Recognise (Source)));
      Item.Chat_Stood_In := False;
   end Use_Template;

   -------------------------
   -- Set_Template_Format --
   -------------------------

   procedure Set_Template_Format (Item : in out Model; Name : String) is
      Used : constant Natural :=
        Natural'Min (Name'Length, Item.Chat_Format_Name'Length);
   begin
      Item.Chat_Format_Name (1 .. Used) :=
        Name (Name'First .. Name'First + Used - 1);
      Item.Chat_Format_Used := Used;
   end Set_Template_Format;

   procedure Prepare
     (Item     : in out Model;
      Source   : Containers.Container;
      Bytes    : in out Model_Runner.Byte_Sources.Source'Class;
      Bounds   : Model_Runner.Limits.Model_Limits :=
        Model_Runner.Limits.Default_Model_Limits;
      Cancel   : Model_Runner.Cancellation.Token_Reference := null;
      Observer : Model_Runner.Progress.Observer_Reference := null;
      Backend  : Model_Runner.Backend.Backend_Kind :=
        Model_Runner.Backend.Backend_CPU;
      Repack   : Repack_Mode := No_Repack;
      Fit_Required : Boolean := True;
      Threads  : Positive := 1;
      Status   : out E.Error_Info;
      Stretch  : Rotary_Request := No_Rotary_Request;
      Panel_Cache : String := "";
      Context  : Natural := 0;
      Cache    : Cache_Precision := Exact;
      Paged    : Boolean := True;
      Beside   : Interfaces.Unsigned_64 := 0;
      Expert_Cache : Interfaces.Unsigned_64 := 0;
      Target : access Model'Class := null)
   is separate;

   -----------
   -- Close --
   -----------

   ----------------
   -- Accounting --
   ----------------

   function Accounting (Item : Model) return Mem.Account
   is (Item.Accounting);

   ----------------
   -- Capability --
   ----------------

   function Capability
     (Item : Model) return Model_Runner.Backend.Capabilities
   is (Item.Able);

   function Accounting (Item : Session) return Mem.Account
   is (Item.Accounting);

   procedure Free_Runtime_Pairs is new Ada.Unchecked_Deallocation (Runtime_Pair_List, Runtime_Pair_Access);

   function Runtime_Adapter_Bytes (Item : Model) return Interfaces.Unsigned_64 is (Item.Runtime_Bytes);
   function Runtime_Adapter_Count (Item : Model) return Natural is (Item.Runtime_Files);

   procedure Apply_Adapters
     (Item : Session; Weight : T.View; Input : Real_Array; Into : in out Real_Array;
      Status : out E.Error_Info) is separate;

   procedure Apply_Adapters_Batch
     (Item : Session; Weight : T.View; Input : Real_Array; Count : Element_Count;
      Into : in out Real_Array; Status : out E.Error_Info) is separate;

   --  The product, through whichever backend this session was opened for.
   --
   --  Every matrix product in the engine goes through these two, so the
   --  choice is made once rather than at sixteen call sites. The CPU backend
   --  takes the pool; the reference backend has none and does not want one.
   procedure Product
     (Item   : Session;
      Weight : T.View;
      Vector : T.Real_Array_Access;
      Target : T.Real_Array_Access;
      Status : out E.Error_Info) is
   begin
      --  What this product was given, where anything asked to be told.
      if Item.Seen /= null then
         Tell (Item, Weight, Vector.all, 1);
      end if;

      case (if Item.Host_Feed then Model_Runner.Backend.Backend_CPU
            else Item.Owner.Able.Kind)
      is
         when Model_Runner.Backend.Backend_CPU =>
            Workers_CPU.Dispatch (Item.Team, Weight, Vector, Target, Status, Roles => Item.Arithmetic);
         when Model_Runner.Backend.Backend_Reference =>
            Model_Runner.Backend.Reference.Product
              (Weight, Vector, Target, Status);
         when Model_Runner.Backend.Backend_Device =>
            if Item.Owner.Settings.Kind = Inkling2_Loop and then (for some Role of Item.Arithmetic => Role)
              and then Weight.Format in Model_Runner.GGUF.Type_F32
            then
               Workers_CPU.Dispatch (Item.Team, Weight, Vector, Target, Status, Roles => Item.Arithmetic);
            else
               Model_Runner.Backend.Device.Dispatch
                 (Weight, Vector, Target, Status, Item.Stopping);
            end if;
      end case;
      if E.Is_Ok (Status) and then Item.Owner.Runtime_Pairs /= null then
         Apply_Adapters
           (Item, Weight, Vector.all (Vector'First .. Vector'First + Weight.Columns - 1),
            Target.all (Target'First .. Target'First + Weight.Rows - 1), Status);
      end if;
   end Product;

   --  Several matrices against one activation, as one thing where that is
   --  worth something.
   --
   --  The places a block reads more than one matrix from the same input with
   --  nothing between them: its queries, keys and values, and the gate and up
   --  projection of a gated feed-forward. A device can be told, and then it
   --  costs one upload of that input, one command buffer, one submission and
   --  one wait instead of one of each per matrix. The processor and the
   --  reference gain nothing from being told -- their work is the arithmetic,
   --  not the errand -- so they do what they did, one product after another,
   --  and the difference stays inside here rather than becoming a shape every
   --  backend has to answer for.
   --
   --  @param Item Session the layer belongs to.
   --  @param Weights The matrices, in the order their results are wanted.
   --  @param Vector The activation all of them read.
   --  @param Into Receives each matrix's result, in the same order.
   --  @param Status Success, or the first refusal among them.
   --  @param Count Contiguous inputs; grouped CPU batches reuse their packing.
   procedure Product_Group
     (Item    : Session;
      Weights : T.View_Group;
      Vector  : T.Real_Array_Access;
      Into    : T.Target_Group;
      Status  : out E.Error_Info;
      Apart   : Element_Count := 0;
      Count   : Element_Count := 1)
   is
      use type Model_Runner.Backend.Backend_Kind;
   begin
      if Count /= 1 then
         Status := E.Success;
         if Vector = null or else Weights'Length /= Into'Length then
            Status := E.Make (E.Tensor_Shape_Mismatch); return;
         end if;
         if Apart /= 0 then
            Status := E.Make (E.Backend_Capability_Missing); return;
         end if;
         if Weights'Length = 0 then
            return;
         end if;
         if (Item.Host_Feed or else Item.Owner.Able.Kind = Model_Runner.Backend.Backend_CPU)
           and then Item.Seen = null and then Item.Owner.Runtime_Pairs = null
           and then (for all Weight of Weights =>
             Item.Arithmetic (Weight.Role) = Item.Arithmetic (Weights (Weights'First).Role))
         then
            Workers_CPU.Dispatch_Group
              (Item.Team, Weights, Vector, Into, Status, Roles => Item.Arithmetic, Count => Count);
         else
            for Index in Weights'Range loop
               Product_Batch
                 (Item, Weights (Index), Vector, Count, Into (Into'First + Index - Weights'First), Status);
               exit when E.Is_Error (Status);
            end loop;
         end if;
         return;
      end if;
      if Item.Owner.Settings.Kind = Inkling2_Loop and then (for some Role of Item.Arithmetic => Role)
        and then Item.Owner.Able.Kind = Model_Runner.Backend.Backend_Device and then not Item.Host_Feed
      then
         if Vector = null or else Weights'Length /= Into'Length then
            Status := E.Make (E.Tensor_Shape_Mismatch); return;
         end if;
         if Weights'Length > 1 and then Item.Owner.Runtime_Pairs = null then
            declare
               function Native (Weight : T.View) return Boolean is
                 (Weight.Reference_Activations and then not Weight.Interleaved
                  and then Item.Arithmetic (Weight.Role)
                  and then Weight.Format in Model_Runner.GGUF.Type_Q4_K | Model_Runner.GGUF.Type_Q5_K
                    | Model_Runner.GGUF.Type_Q6_K | Model_Runner.GGUF.Type_Q8_0 | Model_Runner.GGUF.Type_Q5_0);
               Number : Natural := 0;
            begin
               for Weight of Weights loop
                  if Native (Weight) then
                     Number := Number + 1;
                  end if;
               end loop;
               if Number > 1 then
                  declare
                     Selected : T.View_Group (1 .. Number);
                     Targets : T.Target_Group (1 .. Number);
                     Columns : constant Element_Count := Weights (Weights'First).Columns;
                     Inputs : aliased Real_Array (0 .. Element_Count (Number) * Columns - 1);
                     At_View : Natural := 0;
                  begin
                     for Index in Weights'Range loop
                        declare
                           First : constant Element_Count := Vector.all'First
                             + Element_Count (Index - Weights'First) * Apart;
                           Weight : T.View renames Weights (Index);
                        begin
                           if Weight.Columns /= Columns or else First < Vector.all'First
                             or else First - Vector.all'First > Vector.all'Length
                             or else Columns > Vector.all'Length - (First - Vector.all'First)
                           then
                              Status := E.Make (E.Tensor_Shape_Mismatch);
                              return;
                           end if;
                           if Native (Weight) then
                              At_View := At_View + 1; Selected (At_View) := Weight;
                              Targets (At_View) := Into (Into'First + Index - Weights'First);
                              Inputs (Element_Count (At_View - 1) * Columns
                                .. Element_Count (At_View) * Columns - 1) :=
                                  Vector.all (First .. First + Columns - 1);
                              if Item.Seen /= null then
                                 Tell (Item, Weight, Vector.all (First .. First + Columns - 1), 1);
                              end if;
                           end if;
                        end;
                     end loop;
                     Model_Runner.Backend.Device.Dispatch_Group
                       (Selected, Inputs'Unrestricted_Access, Targets, Status, Item.Stopping, Apart => Columns);
                     if E.Is_Error (Status) then
                        return;
                     end if;
                     for Index in Weights'Range loop
                        if not Native (Weights (Index)) then
                           declare
                              First : constant Element_Count := Vector.all'First
                                + Element_Count (Index - Weights'First) * Apart;
                           begin
                              Product (Item, Weights (Index),
                                Vector.all (First .. First + Columns - 1)'Unrestricted_Access,
                                Into (Into'First + Index - Weights'First), Status);
                              if E.Is_Error (Status) then
                                 return;
                              end if;
                           end;
                        end if;
                     end loop;
                     return;
                  end;
               end if;
            end;
         end if;
         for Index in Weights'Range loop
            if Apart = 0 then
               Product (Item, Weights (Index), Vector, Into (Into'First + Index - Weights'First), Status);
            else
               declare
                  First : constant Element_Count := Vector.all'First + Element_Count (Index - Weights'First) * Apart;
               begin
                  if First + Weights (Index).Columns > Vector.all'First + Vector.all'Length then
                     Status := E.Make (E.Tensor_Shape_Mismatch); return;
                  end if;
                  Product (Item, Weights (Index),
                    Vector.all (First .. First + Weights (Index).Columns - 1)'Unrestricted_Access,
                    Into (Into'First + Index - Weights'First), Status);
               end;
            end if;
            if E.Is_Error (Status) then
               return;
            end if;
         end loop;
         return;
      end if;
      --  Every matrix of the group, because a group is what a generated
      --  token's three projections are: hooking only the single product
      --  below would miss them, and did -- a watched run named the
      --  feed-forward's matrices and none of attention's.
      --  Apart, each reads its own stretch of the activation, and is told
      --  that stretch.
      if Item.Seen /= null then
         for Index in Weights'Range loop
            if Apart = 0 then
               Tell (Item, Weights (Index), Vector.all, 1);
            else
               declare
                  From : constant Element_Count :=
                    Vector.all'First
                    + Element_Count (Index - Weights'First) * Apart;
               begin
                  Tell
                    (Item, Weights (Index),
                     Vector.all (From .. From + Weights (Index).Columns - 1),
                     1);
               end;
            end if;
         end loop;
      end if;

      if not Item.Host_Feed
        and then Item.Owner.Able.Kind = Model_Runner.Backend.Backend_Device
      then
         Model_Runner.Backend.Device.Dispatch_Group
           (Weights, Vector, Into, Status, Item.Stopping, Apart);
         return;
      end if;

      --  And the pool has a group of its own: the wake and the settle of
      --  each product after the first are what it saves, which a generated
      --  token was paying five times a layer. It takes one activation, so
      --  a group laid end to end goes the long way below -- which costs the
      --  processor nothing, because what a group saves there is a wake and
      --  the pool is already awake.
      if (Item.Host_Feed
          or else Item.Owner.Able.Kind = Model_Runner.Backend.Backend_CPU)
        and then Apart = 0
      then
         Workers_CPU.Dispatch_Group (Item.Team, Weights, Vector, Into, Status, Roles => Item.Arithmetic);
         if E.Is_Ok (Status) and then Item.Owner.Runtime_Pairs /= null then
            for Index in Weights'Range loop
               declare
                  Weight : T.View renames Weights (Index);
                  Output : constant T.Real_Array_Access := Into (Into'First + Index - Weights'First);
               begin
                  Apply_Adapters
                    (Item, Weight, Vector.all (Vector'First .. Vector'First + Weight.Columns - 1),
                     Output.all (Output'First .. Output'First + Weight.Rows - 1), Status);
                  exit when E.Is_Error (Status);
               end;
            end loop;
         end if;
         return;
      end if;

      --  One at a time, which every backend can do. A group laid end to
      --  end cannot come here, because a product takes a whole vector and
      --  there is no handing it a stretch of one; the caller asks for that
      --  only where a backend takes it.
      if Apart /= 0 then
         Status := E.Make (E.Backend_Capability_Missing);
         E.Add_Text (Status, "capability", "grouped_apart", E.Param_Identifier);
         return;
      end if;

      Status := E.Success;
      for Index in Weights'Range loop
         Product
           (Item, Weights (Index), Vector,
            Into (Into'First + (Index - Weights'First)), Status);
         exit when E.Is_Error (Status);
      end loop;
   end Product_Group;

   --  DeepSeek's queries as the projection makes them, each head its nope
   --  part then its rotated slice, reordered in place to the rotated slice
   --  then the nope part, for Count positions from At.
   procedure Rope_First
     (Item  : Session;
      Rows  : in out Real_Array;
      At_Row : Element_Count;
      Count : Element_Count)
   is
      Settings  : Configuration renames Item.Owner.Settings;
      Heads     : constant Element_Count := Element_Count (Settings.Heads);
      Head_Size : constant Element_Count := Element_Count (Settings.Head_Size);
      Rope      : constant Element_Count := Element_Count (Settings.Rotary);
      Nope      : constant Element_Count := Head_Size - Rope;
      Held      : Real_Array (0 .. Head_Size - 1);
   begin
      for P in 0 .. Count - 1 loop
         for Head in 0 .. Heads - 1 loop
            declare
               At_Head : constant Element_Count :=
                 At_Row + (P * Heads + Head) * Head_Size;
            begin
               Held := Rows (At_Head .. At_Head + Head_Size - 1);
               Rows (At_Head .. At_Head + Rope - 1) :=
                 Held (Nope .. Head_Size - 1);
               Rows (At_Head + Rope .. At_Head + Head_Size - 1) :=
                 Held (0 .. Nope - 1);
            end;
         end loop;
      end loop;
   end Rope_First;

   --  DeepSeek's latent attention projection for one position: the query,
   --  keys and values reconstructed a head at a time from their latents,
   --  into the same rows a plain attention writes -- a key of the nope part
   --  and the shared rotated slice, a value of the rest -- so the rotation,
   --  the cache and the blend that follow run unchanged, the rotation told
   --  where the rotated slice sits by an offset a head. The rope part is
   --  written unrotated here; the caller rotates it with everything else.
   procedure MLA_Project
     (Item    : Session;
      Current : Layer;
      Status  : out E.Error_Info)
   is
      Settings  : Configuration renames Item.Owner.Settings;
      Heads     : constant Element_Count := Element_Count (Settings.Heads);
      Head_Size : constant Element_Count := Element_Count (Settings.Head_Size);
      Rope      : constant Element_Count := Element_Count (Settings.Rotary);
      Nope      : constant Element_Count := Head_Size - Rope;
      V_Size    : constant Element_Count := Element_Count (Settings.Value_Size);
      KV_Lora   : constant Element_Count :=
        Element_Count (Settings.KV_Lora_Rank);
      KV_Stride : constant Element_Count := Nope + V_Size;
      K_At : constant Element_Count := Item.Key_Row.all'First;
      V_At : constant Element_Count := Item.Value_Row.all'First;
      L_At : constant Element_Count := Item.MLA_KV.all'First;
      R_At : constant Element_Count := Item.MLA_KV_Lat.all'First;

      --  Absorbed, the query heads come out at their own width beside the
      --  latent queries they are folded into.
      Latent   : constant Boolean := Settings.Latent_Attention;
      Q_Out    : constant T.Real_Array_Access :=
        (if Latent then Item.MLA_Q_Heads else Item.Query);
   begin
      --  The query, through a latent and a norm or straight where the file
      --  states no query latent.
      if Settings.Q_Lora_Rank > 0 then
         Product (Item, Current.Q_A, Item.Normalized, Item.MLA_Q_Lat, Status);
         if E.Is_Error (Status) then
            return;
         end if;
         declare
            Normed : T.Real_Array (Item.MLA_Q_Lat.all'Range);
         begin
            K.RMS_Norm
              (Item.MLA_Q_Lat.all, Current.Q_A_Norm.all, Settings.Epsilon,
               Normed);
            Item.MLA_Q_Lat.all := Normed;
         end;
         Product (Item, Current.Q_B, Item.MLA_Q_Lat, Q_Out, Status);
         if E.Is_Error (Status) then
            return;
         end if;
         Product
           (Item, Current.KV_A_MQA, Item.Normalized, Item.MLA_KV_Lat, Status);
      else
         --  The query and the key-value latent read the same row: one job
         --  rather than two, the row quantized once.
         Product_Group
           (Item, [Current.Query, Current.KV_A_MQA], Item.Normalized,
            [Q_Out, Item.MLA_KV_Lat], Status);
      end if;
      if E.Is_Error (Status) then
         return;
      end if;

      if Latent then
         --  The key is the rotated slice and the normalized latent, the
         --  value the latent -- one key-value head every query head reads --
         --  and each query head its own rotated slice, then its nope part
         --  through its key rows of the up-projection: the score it makes
         --  against the latent is the one it made against its own key.
         declare
            Q_Width : constant Element_Count :=
              Element_Count (Head_Query_Width (Settings));
            Plain   : constant Element_Count := Q_Width - Rope;
            Rank    : constant Element_Count := KV_Lora;
            Each    : constant Element_Count :=
              Plain + Element_Count (Head_Blend_Width (Settings));
            Dense   : T.Real_Array renames Current.KV_B_Dense.all;
            Q_At    : constant Element_Count := Item.MLA_Q_Heads.all'First;
            C_At    : constant Element_Count := Item.MLA_C_Norm.all'First;
            Out_At  : constant Element_Count := Item.Query.all'First;
         begin
            K.RMS_Norm
              (Item.MLA_KV_Lat.all (R_At .. R_At + KV_Lora - 1),
               Current.KV_A_Norm.all, Settings.Epsilon, Item.MLA_C_Norm.all);
            for I in 0 .. Rope - 1 loop
               Item.Key_Row.all (K_At + I) := Item.MLA_KV_Lat.all (R_At + KV_Lora + I);
            end loop;
            for I in 0 .. Rank - 1 loop
               Item.Key_Row.all (K_At + Rope + I) := Item.MLA_C_Norm.all (C_At + I);
               Item.Value_Row.all (V_At + I) := Item.MLA_C_Norm.all (C_At + I);
            end loop;

            for Head in 0 .. Heads - 1 loop
               declare
                  From : constant Element_Count := Q_At + Head * Q_Width;
                  To   : constant Element_Count := Out_At + Head * Head_Size;
                  Sums : T.Real_Array (0 .. Rank - 1) := [others => 0.0];
               begin
                  --  The file's head is its nope part, then its slice.
                  for I in 0 .. Rope - 1 loop
                     Item.Query.all (To + I) := Item.MLA_Q_Heads.all (From + Plain + I);
                  end loop;
                  for D in 0 .. Plain - 1 loop
                     declare
                        Q   : constant Real := Item.MLA_Q_Heads.all (From + D);
                        Row : constant Element_Count := (Head * Each + D) * Rank;
                     begin
                        for J in 0 .. Rank - 1 loop
                           Sums (J) := Sums (J) + Q * Dense (Row + J);
                        end loop;
                     end;
                  end loop;
                  Item.Query.all (To + Rope .. To + Rope + Rank - 1) := Sums;
               end;
            end loop;
         end;
         Status := E.Success;
         return;
      end if;

      --  The key-value latent and the rotated slice it shares across the
      --  heads; the latent normalized by itself and projected out a head.
      K.RMS_Norm
        (Item.MLA_KV_Lat.all (R_At .. R_At + KV_Lora - 1),
         Current.KV_A_Norm.all, Settings.Epsilon, Item.MLA_C_Norm.all);
      Product (Item, Current.KV_B, Item.MLA_C_Norm, Item.MLA_KV, Status);
      if E.Is_Error (Status) then
         return;
      end if;

      --  A head's key -- the shared rotated slice first, then the nope
      --  part from the up projection -- and its value, the rest of the up
      --  projection. Rotated first, and the query reordered to match: a
      --  score is the same sum whichever order its terms are in, and a head
      --  that turns from its first element is the shape the device's
      --  kernels take.
      Rope_First (Item, Item.Query.all, Item.Query.all'First, 1);
      for Head in 0 .. Heads - 1 loop
         for I in 0 .. Rope - 1 loop
            Item.Key_Row.all (K_At + Head * Head_Size + I) :=
              Item.MLA_KV_Lat.all (R_At + KV_Lora + I);
         end loop;
         for I in 0 .. Nope - 1 loop
            Item.Key_Row.all (K_At + Head * Head_Size + Rope + I) :=
              Item.MLA_KV.all (L_At + Head * KV_Stride + I);
         end loop;
         for I in 0 .. V_Size - 1 loop
            Item.Value_Row.all (V_At + Head * V_Size + I) :=
              Item.MLA_KV.all (L_At + Head * KV_Stride + Nope + I);
         end loop;
      end loop;

      Status := E.Success;
   end MLA_Project;

   --  Absorbed latent attention's blends, each head's taken back out of the
   --  latent through its value rows of the up-projection, into what the
   --  output projection reads: Count positions' worth, from Blends to Into.
   procedure MLA_Expand
     (Item    : Session;
      Current : Layer;
      Blends  : Real_Array;
      Into    : in out Real_Array;
      Count   : Element_Count)
   is
      Settings : Configuration renames Item.Owner.Settings;
      Heads    : constant Element_Count := Element_Count (Settings.Heads);
      Rank     : constant Element_Count := Element_Count (Settings.KV_Lora_Rank);
      Plain    : constant Element_Count :=
        Element_Count (Head_Query_Width (Settings) - Settings.Rotary);
      V_Width  : constant Element_Count := Element_Count (Head_Blend_Width (Settings));
      Each     : constant Element_Count := Plain + V_Width;
      Dense    : T.Real_Array renames Current.KV_B_Dense.all;
   begin
      for P in 0 .. Count - 1 loop
         for Head in 0 .. Heads - 1 loop
            declare
               From : constant Element_Count :=
                 Blends'First + (P * Heads + Head) * Rank;
               To   : constant Element_Count :=
                 Into'First + (P * Heads + Head) * V_Width;
            begin
               for V in 0 .. V_Width - 1 loop
                  declare
                     Row : constant Element_Count := (Head * Each + Plain + V) * Rank;
                     Sum : Real := 0.0;
                  begin
                     for J in 0 .. Rank - 1 loop
                        Sum := Sum + Dense (Row + J) * Blends (From + J);
                     end loop;
                     Into (To + V) := Sum;
                  end;
               end loop;
            end;
         end loop;
      end loop;
   end MLA_Expand;

   --  DeepSeek's latent projection for a batch: what MLA_Project does a
   --  position, each projection taken once over every position -- the
   --  query (through its latent and norm where the file has one), the
   --  key-value latent with the shared rotated slice, its norm a row, and
   --  the up projection -- then the rows laid out as MLA_Project lays them.
   --  A position at a time it was a product a projection a position, which
   --  on the device is a round trip each: a prompt of a hundred went at
   --  five tokens a second.
   procedure MLA_Project_Batch
     (Item    : Session;
      Current : Layer;
      Rows    : T.Real_Array_Access;
      Count   : Element_Count;
      Query   : T.Real_Array_Access;
      Keys    : T.Real_Array_Access;
      Values  : T.Real_Array_Access;
      Status  : out E.Error_Info)
   is
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Overflow_Check);

      Settings  : Configuration renames Item.Owner.Settings;
      Heads     : constant Element_Count := Element_Count (Settings.Heads);
      Head_Size : constant Element_Count := Element_Count (Settings.Head_Size);
      Rope      : constant Element_Count := Element_Count (Settings.Rotary);
      Nope      : constant Element_Count := Head_Size - Rope;
      V_Size    : constant Element_Count := Element_Count (Settings.Value_Size);
      KV_Lora   : constant Element_Count :=
        Element_Count (Settings.KV_Lora_Rank);
      Q_Lora    : constant Element_Count :=
        Element_Count (Settings.Q_Lora_Rank);
      KV_Stride : constant Element_Count := Nope + V_Size;
      Lat_Width : constant Element_Count := KV_Lora + Rope;

      Q_Lat, KV_Lat, C_Norm, KV : T.Real_Array_Access;

      --  Absorbed, the query heads at their own width, before each is
      --  folded into a latent query in Query; see MLA_Project.
      Latent  : constant Boolean := Settings.Latent_Attention;
      Q_Width : constant Element_Count := Element_Count (Head_Query_Width (Settings));
      Q_Heads : T.Real_Array_Access;
      Q_Out   : T.Real_Array_Access := Query;

      procedure Release is
      begin
         T.Free (Q_Lat); T.Free (KV_Lat); T.Free (C_Norm); T.Free (KV);
         T.Free (Q_Heads);
      end Release;
   begin
      Status := E.Success;
      T.Allocate (Count * Lat_Width, KV_Lat);
      T.Allocate (Count * KV_Lora, C_Norm);
      if Latent then
         T.Allocate (Count * Heads * Q_Width, Q_Heads);
         Q_Out := Q_Heads;
         T.Allocate (1, KV);
      else
         T.Allocate (Count * Heads * KV_Stride, KV);
      end if;
      if Q_Lora > 0 then
         T.Allocate (Count * Q_Lora, Q_Lat);
      end if;
      if KV_Lat = null or else C_Norm = null or else KV = null
        or else (Q_Lora > 0 and then Q_Lat = null)
      then
         Release;
         Status := E.Make (E.Memory_Allocation_Failed);
         return;
      end if;

      --  The queries.
      if Q_Lora > 0 then
         Product_Batch (Item, Current.Q_A, Rows, Count, Q_Lat, Status);
         if E.Is_Ok (Status) then
            for P in 0 .. Count - 1 loop
               declare
                  Normed : Real_Array (0 .. Q_Lora - 1);
               begin
                  K.RMS_Norm
                    (Q_Lat.all (P * Q_Lora .. P * Q_Lora + Q_Lora - 1),
                     Current.Q_A_Norm.all, Settings.Epsilon, Normed);
                  Q_Lat.all (P * Q_Lora .. P * Q_Lora + Q_Lora - 1) := Normed;
               end;
            end loop;
            Product_Batch (Item, Current.Q_B, Q_Lat, Count, Q_Out, Status);
         end if;
      else
         Product_Batch (Item, Current.Query, Rows, Count, Q_Out, Status);
      end if;
      if E.Is_Error (Status) then
         Release;
         return;
      end if;

      --  The key-value latents with their rotated slices, each latent
      --  normalized by itself, and the up projection of all of them.
      Product_Batch (Item, Current.KV_A_MQA, Rows, Count, KV_Lat, Status);
      if E.Is_Error (Status) then
         Release;
         return;
      end if;
      for P in 0 .. Count - 1 loop
         K.RMS_Norm
           (KV_Lat.all (P * Lat_Width .. P * Lat_Width + KV_Lora - 1),
            Current.KV_A_Norm.all, Settings.Epsilon,
            C_Norm.all (P * KV_Lora .. P * KV_Lora + KV_Lora - 1));
      end loop;
      if Latent then
         --  Each position's key the rotated slice and the latent, its
         --  value the latent, and each query head folded through its key
         --  rows of the up-projection, rotated slice first.
         declare
            Plain : constant Element_Count := Q_Width - Rope;
            Each  : constant Element_Count :=
              Plain + Element_Count (Head_Blend_Width (Settings));
            Dense : T.Real_Array renames Current.KV_B_Dense.all;
         begin
            for P in 0 .. Count - 1 loop
               Keys.all (P * Head_Size .. P * Head_Size + Rope - 1) :=
                 KV_Lat.all (P * Lat_Width + KV_Lora .. P * Lat_Width + KV_Lora + Rope - 1);
               Keys.all (P * Head_Size + Rope .. P * Head_Size + Head_Size - 1) :=
                 C_Norm.all (P * KV_Lora .. P * KV_Lora + KV_Lora - 1);
               Values.all (P * KV_Lora .. P * KV_Lora + KV_Lora - 1) :=
                 C_Norm.all (P * KV_Lora .. P * KV_Lora + KV_Lora - 1);
               for Head in 0 .. Heads - 1 loop
                  declare
                     From : constant Element_Count := (P * Heads + Head) * Q_Width;
                     To   : constant Element_Count := (P * Heads + Head) * Head_Size;
                     Sums : Real_Array (0 .. KV_Lora - 1) := [others => 0.0];
                  begin
                     Query.all (To .. To + Rope - 1) :=
                       Q_Heads.all (From + Plain .. From + Plain + Rope - 1);
                     for D in 0 .. Plain - 1 loop
                        declare
                           Q   : constant Real := Q_Heads.all (From + D);
                           Row : constant Element_Count := (Head * Each + D) * KV_Lora;
                        begin
                           for J in 0 .. KV_Lora - 1 loop
                              Sums (J) := Sums (J) + Q * Dense (Row + J);
                           end loop;
                        end;
                     end loop;
                     Query.all (To + Rope .. To + Rope + KV_Lora - 1) := Sums;
                  end;
               end loop;
            end loop;
         end;
         Release;
         return;
      end if;

      Product_Batch (Item, Current.KV_B, C_Norm, Count, KV, Status);
      if E.Is_Error (Status) then
         Release;
         return;
      end if;

      --  Each position's queries reordered rotated slice first, and its
      --  keys -- the shared rotated slice, then a head's nope part from the
      --  up projection -- and values, the rest of it; see MLA_Project.
      Rope_First (Item, Query.all, Query.all'First, Count);
      for P in 0 .. Count - 1 loop
         declare
            K_Row : constant Element_Count := P * Heads * Head_Size;
            V_Row : constant Element_Count := P * Heads * V_Size;
            L_Row : constant Element_Count := P * Heads * KV_Stride;
            R_Row : constant Element_Count := P * Lat_Width + KV_Lora;
         begin
            for Head in 0 .. Heads - 1 loop
               Keys.all (K_Row + Head * Head_Size
                         .. K_Row + Head * Head_Size + Rope - 1) :=
                 KV_Lat.all (R_Row .. R_Row + Rope - 1);
               Keys.all (K_Row + Head * Head_Size + Rope
                         .. K_Row + Head * Head_Size + Head_Size - 1) :=
                 KV.all (L_Row + Head * KV_Stride
                         .. L_Row + Head * KV_Stride + Nope - 1);
               Values.all (V_Row + Head * V_Size
                           .. V_Row + Head * V_Size + V_Size - 1) :=
                 KV.all (L_Row + Head * KV_Stride + Nope
                         .. L_Row + Head * KV_Stride + Nope + V_Size - 1);
            end loop;
         end;
      end loop;

      Release;
   end MLA_Project_Batch;

   procedure Product_Batch
     (Item    : Session;
      Weight  : T.View;
      Vectors : T.Real_Array_Access;
      Count   : Element_Count;
      Target  : T.Real_Array_Access;
      Status  : out E.Error_Info) is
   begin
      if Item.Seen /= null then
         declare
            --  Exactly the rows this product will read, and not whatever
            --  the buffer happens to be: a round hands a buffer sized for
            --  the whole batch and multiplies a few of its rows, so a
            --  watcher dividing the buffer by the count would take a
            --  column width several times too wide.
            Room : constant Element_Count := Count * Weight.Columns;
         begin
            if Vectors.all'Length >= Room then
               Tell
                 (Item, Weight,
                  Vectors.all (Vectors.all'First
                               .. Vectors.all'First + Room - 1),
                  Count);
            end if;
         end;
      end if;

      case (if Item.Host_Feed then Model_Runner.Backend.Backend_CPU
            else Item.Owner.Able.Kind)
      is
         when Model_Runner.Backend.Backend_CPU =>
            Workers_CPU.Dispatch_Batch
              (Item.Team, Weight, Vectors, Count, Target, Status, Roles => Item.Arithmetic);
         when Model_Runner.Backend.Backend_Reference =>
            Model_Runner.Backend.Reference.Product_Batch
              (Weight, Vectors, Count, Target, Status);

         when Model_Runner.Backend.Backend_Device =>
            if Item.Owner.Settings.Kind = Inkling2_Loop and then (for some Role of Item.Arithmetic => Role)
              and then Weight.Format in Model_Runner.GGUF.Type_F32
            then
               Workers_CPU.Dispatch_Batch (Item.Team, Weight, Vectors, Count, Target, Status, Roles => Item.Arithmetic);
            else
               Model_Runner.Backend.Device.Dispatch_Batch
                 (Weight, Vectors, Count, Target, Status, Item.Stopping);
            end if;
      end case;
      if E.Is_Ok (Status) and then Item.Owner.Runtime_Pairs /= null and then Count > 0 then
         Apply_Adapters_Batch
           (Item, Weight, Vectors.all, Count, Target.all, Status);
      end if;
   end Product_Batch;

   procedure Draft_Product_Add
     (Item : in out Session; Weight : T.View; Input : T.Real_Array_Access; Count : Element_Count;
      Residual, Room : T.Real_Array_Access; Status : out E.Error_Info)
   is
      use type Model_Runner.GGUF.Tensor_Type;
      Tile_Size : constant Element_Count := 128;
      Packed : Boolean := False;
      Eligible : constant Boolean := Item.Seen = null and then Item.Owner /= null
        and then Item.Owner.Settings.Kind = DFlash and then Item.Owner.Runtime_Pairs = null
        and then Model_Runner.Backend."=" (Item.Owner.Able.Kind, Model_Runner.Backend.Backend_CPU)
        and then Count in 1 .. 8 and then Weight.Rows > 0 and then Input /= null
        and then Residual /= null and then Residual'Length >= Count * Weight.Rows
        and then Weight.Format = Model_Runner.GGUF.Type_Q8_0 and then not Weight.Interleaved
        and then Item.Arithmetic (Weight.Role) and then Workers_CPU.Byte_Products;
   begin
      if Eligible then
         Workers_CPU.Pack (Item.Draft_Residual_Packed, Input, Count, Weight.Columns, False, Packed,
                           Roles => Item.Arithmetic, Reference_Arithmetic => Weight.Reference_Activations,
                           Half_Scales => True, Team => Item.Team);
      end if;
      if not Packed then
         Product_Batch (Item, Weight, Input, Count, Room, Status);
         if E.Is_Ok (Status) and then C.Is_Cancelled (Item.Stopping) then
            Status := E.Make (E.Generation_Cancelled);
         end if;
         if E.Is_Ok (Status) then
            for I in 0 .. Count * Weight.Rows - 1 loop
               Residual (Residual'First + I) := Residual (Residual'First + I) + Room (Room'First + I);
            end loop;
         end if;
         return;
      end if;
      declare
         Errors : array (0 .. 7) of E.Error_Info := [others => E.Success];
         type Product_Share is limited new Workers_CPU.Task_Item with record
            Next_Slot : aliased Take_Counter := 0;
         end record;
         overriding procedure Run (Work : in out Product_Share; From, To : Element_Count);
         overriding procedure Run (Work : in out Product_Share; From, To : Element_Count) is
            Slot : constant Natural := Natural (Takes.Atomic_Fetch_And_Add (Work.Next_Slot, 1));
            First : Element_Count := From;
            Values : aliased Real_Array (0 .. Count * Tile_Size - 1);
            Slice : T.View;
            Done : Boolean;
         begin
            pragma Assert (Slot < 8);
            while First <= To loop
               if C.Is_Cancelled (Item.Stopping) then
                  Errors (Slot) := E.Make (E.Generation_Cancelled); return;
               end if;
               declare
                  Rows : constant Element_Count := Element_Count'Min (Tile_Size, To - First + 1);
               begin
                  Slice := Weight; Slice.Rows := Rows; Slice.Scales := null;
                  Slice.Offset := Weight.Offset + B.Byte_Count (First) * T.Row_Bytes (Weight);
                  Slice.Length := B.Byte_Count (Rows) * T.Row_Bytes (Weight);
                  Workers_CPU.Multiply_Packed_Whole (Slice, Item.Draft_Residual_Packed, Values, Done);
                  if not Done then
                     Workers_CPU.Dispatch_Batch
                       (null, Slice, Input, Count, Values'Unrestricted_Access, Errors (Slot), Roles => Item.Arithmetic);
                  end if;
                  if E.Is_Error (Errors (Slot)) then
                     return;
                  end if;
                  for Token in 0 .. Count - 1 loop
                     for Row in 0 .. Rows - 1 loop
                        declare
                           At_Row : constant Element_Count := Residual'First + Token * Weight.Rows + First + Row;
                        begin
                           Residual (At_Row) := Residual (At_Row) + Values (Token * Rows + Row);
                        end;
                     end loop;
                  end loop;
                  First := First + Rows;
               end;
            end loop;
         end Run;
         Work : aliased Product_Share;
      begin
         Workers_CPU.Dispatch_Shares
           (Item.Team, Weight.Rows, Work'Unchecked_Access, Status,
            Cost => Count * Weight.Rows * Weight.Columns, Team_Size => 8);
         if E.Is_Error (Status) then
            return;
         end if;
         for Error of Errors loop
            if E.Is_Error (Error) then
               Status := Error;
               return;
            end if;
         end loop;
         Item.Draft_Residual_Runs := Item.Draft_Residual_Runs + 1;
      end;
   end Draft_Product_Add;

   procedure Draft_Project_Proposals
     (Item : Session; Weight : T.View; Input : T.Real_Array_Access; Count : Element_Count;
      Output : T.Real_Array_Access; Status : out E.Error_Info) is
   begin
      pragma Assert (Count in 2 .. 8 and then Input /= null and then Output /= null
                     and then Input'Length >= Count * Weight.Columns and then Output'Length >= Count * Weight.Rows);
      if Item.Seen = null then
         declare
            Inputs : Real_Array renames Input.all
              (Input'First + Weight.Columns .. Input'First + Count * Weight.Columns - 1);
            Outputs : Real_Array renames Output.all
              (Output'First + Weight.Rows .. Output'First + Count * Weight.Rows - 1);
         begin
            Product_Batch
              (Item, Weight, Inputs'Unrestricted_Access, Count - 1, Outputs'Unrestricted_Access, Status);
         end;
      else
         Product_Batch (Item, Weight, Input, Count, Output, Status);
      end if;
   end Draft_Project_Proposals;

   function Draft_Feature_Layers (Source : Model'Class) return Feature_Layers is
     (if Source.Settings.Kind = DFlash then Feature_Layers (Source.Settings.DSpark.Target_Layers)
      else Feature_Layers'(1 .. 0 => 0));

   function Draft_Feature_Room (Item : Session) return T.Real_Array_Access
   is (Item.Draft_Features);

   procedure Inject_Draft_Context
     (Item : in out Session; Source : Model'Class;
      Tokens : Model_Runner.Tokenizer.Token_Array;
      Features : T.Real_Array_Access;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Status : out E.Error_Info)
   is separate;

   procedure Propose_Draft_Block
     (Item : in out Session; Source : Model'Class;
      Anchor : Model_Runner.Tokenizer.Token_Id;
      Tokens : out Model_Runner.Tokenizer.Token_Array;
      Every : T.Real_Array_Access := null;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Status : out E.Error_Info)
   is separate;

   --  One expert's product over a batch, out of the stack it is a slice
   --  of, where the device holds the stacks; Product_Batch on the slice's
   --  own view everywhere else. The same answer either way; what differs
   --  is what the device keeps -- the stack once, rather than the slice
   --  beside it.
   --
   --  @param Item Session the layer belongs to.
   --  @param Slice The expert's own view, which is what a watcher names.
   --  @param Stack The stack the expert is a slice of.
   --  @param Each Rows one expert's slice holds.
   --  @param Member Which expert.
   --  @param Vectors Count vectors of the stack's column count.
   --  @param Count How many.
   --  @param Target Receives Count results of Each rows.
   --  @param Status Success, or the first refusal.
   --  @param Gates The layer's gate stack, where Stack is it or its up:
   --    the device may hold the two as one region.
   --  @param Ups The layer's up stack, likewise.
   procedure Product_Slice
     (Item    : Session;
      Slice   : T.View;
      Stack   : T.View;
      Each    : Element_Count;
      Member  : Natural;
      Vectors : T.Real_Array_Access;
      Count   : Element_Count;
      Target  : T.Real_Array_Access;
      Status  : out E.Error_Info;
      Gates   : T.View := T.Empty_View;
      Ups     : T.View := T.Empty_View)
   is
      use type Model_Runner.Backend.Backend_Kind;
   begin
      if Item.Owner.Settings.Kind = Inkling2_Loop and then (for some Role of Item.Arithmetic => Role) then
         Product_Batch (Item, Slice, Vectors, Count, Target, Status);
         return;
      end if;
      if not Item.Owner.all.Stacked
        or else Item.Owner.Able.Kind /= Model_Runner.Backend.Backend_Device
        or else not T.Is_Present (Stack)
      then
         Product_Batch (Item, Slice, Vectors, Count, Target, Status);
         return;
      end if;

      if Item.Seen /= null then
         declare
            Room  : constant Element_Count := Count * Slice.Columns;
         begin
            if Vectors.all'Length >= Room then
               Tell
                 (Item, Slice,
                  Vectors.all (Vectors.all'First
                               .. Vectors.all'First + Room - 1),
                  Count);
            end if;
         end;
      end if;

      Model_Runner.Backend.Device.Dispatch_Slice
        (Stack, Each, Member, Vectors, Count, Target, Status,
         Item.Stopping, Gates => Gates, Ups => Ups);
   end Product_Slice;

   --  Whether a matrix's format wants its activation's sums over a
   --  super-block, which decides which packing of a batch it can read.
   function Supers (Weight : T.View) return Boolean
   is (Model_Runner.Quantization.Integers.Supers_Vectors (Weight.Format));

   --  Whether a matrix splits into two halves of whole panels, its bytes a
   --  whole number a row: what Row_Slice needs of it.
   function Halves_Whole (Weight : T.View) return Boolean
   is (Weight.Rows > 0
       and then Weight.Rows mod 16 = 0
       and then Weight.Length mod B.Byte_Count (Weight.Rows) = 0);

   --  Rows First .. First + Count - 1 of a matrix, as a matrix. A file's
   --  rows lie one after another and a panelled copy's panels do, eight
   --  rows each, so either way a run of rows starting on a panel is a run
   --  of bytes at the same rate a row.
   function Row_Slice
     (Weight : T.View;
      First  : Element_Count;
      Count  : Element_Count) return T.View
   is (Weight with delta
         Rows   => Count,
         Offset => Weight.Offset
                   + Weight.Length / B.Byte_Count (Weight.Rows)
                     * B.Byte_Count (First),
         Length => Weight.Length / B.Byte_Count (Weight.Rows)
                   * B.Byte_Count (Count));

   --  The per-dimension divisors a session turns by: of LongRoPE's two
   --  tables the one the session chose as it opened, the model's one table
   --  where it carries one, and none where it carries none.
   --  LFM3's table is its full layers': it zeroes the rotation past half
   --  the head there, and its windowed layers turn the whole head.
   function Turns
     (Item    : Model'Class;
      Turning : Session'Class;
      Layer   : Natural) return Real_Array
   is (if (Is_Lfm3 (Item.Settings.Kind) or else Item.Settings.Kind = Gemma4)
         and then Windowed_Layer (Item.Settings, Layer)
       then K.No_Factors
       elsif Item.Rope_Long /= null and then Item.Rope_Short /= null
       then (if Turning.Long_Rope then Item.Rope_Long.all else Item.Rope_Short.all)
       elsif Item.Rope_Factors = null
       then K.No_Factors
       else Item.Rope_Factors.all);

   --  Whether a mixture chooses its experts within groups.
   function Grouped (Settings : Configuration) return Boolean
   is (Settings.Expert_Groups > 1
       and then Settings.Expert_Groups_Used < Settings.Expert_Groups);

   --  Experts, a flag each: taken, or out of the running.
   type Expert_Flags is array (Natural range <>) of Boolean;

   --  Put the experts of every group but the best few out of the running,
   --  as llama.cpp's build_moe_ffn does: a group's score is the sum of its
   --  two best selection scores, the Expert_Groups_Used best groups are
   --  kept -- the lower numbered of equal ones -- and the rest marked
   --  taken, so the choosing that follows never reaches them.
   --
   --  @param Settings The model's, for the group counts.
   --  @param Picks Each expert's selection score, the first expert first.
   --  @param Taken Marked for every expert of a group not kept.
   procedure Keep_Groups
     (Settings : Configuration;
      Picks    : Real_Array;
      Taken    : in out Expert_Flags)
   is
      Groups : constant Natural := Settings.Expert_Groups;
      Per    : constant Natural := Settings.Experts / Natural'Max (Groups, 1);
   begin
      if not Grouped (Settings) then
         return;
      end if;

      declare
         Score : array (0 .. Groups - 1) of Real;
         Kept  : array (0 .. Groups - 1) of Boolean := [others => False];
      begin
         for Group in Score'Range loop
            declare
               First, Second : Real := Real'First;
               Value : Real;
            begin
               for Member in 0 .. Per - 1 loop
                  Value := Picks (Picks'First + Element_Count (Group * Per + Member));
                  if Value > First then
                     Second := First;
                     First := Value;
                  elsif Value > Second then
                     Second := Value;
                  end if;
               end loop;
               Score (Group) := First + Second;
            end;
         end loop;

         for Round in 1 .. Settings.Expert_Groups_Used loop
            declare
               Best : Integer := -1;
            begin
               for Group in Score'Range loop
                  if not Kept (Group)
                    and then (Best < 0 or else Score (Group) > Score (Best))
                  then
                     Best := Group;
                  end if;
               end loop;
               Kept (Best) := True;
            end;
         end loop;

         for Group in Kept'Range loop
            if not Kept (Group) then
               for Member in 0 .. Per - 1 loop
                  Taken (Taken'First + Group * Per + Member) := True;
               end loop;
            end if;
         end loop;
      end;
   end Keep_Groups;

   --  Attention for one position, over every head.
   --
   --  Each head scores the positions it may read against its query, turns
   --  those scores into a distribution, and sums the values in proportion.
   --  Both evaluation paths call this -- a token at a time and a token of a
   --  batch -- so the arithmetic that decides what a position attends to
   --  exists once rather than twice.
   --
   --  There are two of these because the cache has two storages and the
   --  difference is one conversion in the innermost loop. A single body with
   --  a test in that loop would put a branch between every multiply and the
   --  next on the exact path, which is the default and the one every
   --  published figure was measured on. Both are reached by the conformance
   --  sweep, so neither is a copy nothing runs.
   --  How steeply one head's attention falls off with distance.
   --
   --  The ladder the architecture's own runtime computes, and it is not a
   --  straight geometric one. The heads up to the largest power of two not
   --  above the head count take m0 to the power h + 1, where m0 is two to
   --  the minus max_bias over that power; the heads above it take m1 to the
   --  power 2 (h - that) + 1, where m1 is the same with half the bias.
   --  Twelve heads take eight of the first and four of the second, so a
   --  ladder written as the first alone is right for two thirds of them and
   --  wrong for the rest -- which is an embedding rather than a refusal, and
   --  is why the file this was checked against is the twelve-head one.
   --
   --  Zero bias gives zero slope, which is no bias at all, and every
   --  architecture that rotates or learns a row for the position takes that.
   function Head_Slope
     (Max_Bias : Real; Head : Element_Count; Heads : Element_Count)
      return Real
   is
      Power : Element_Count := 1;
   begin
      if Max_Bias <= 0.0 then
         return 0.0;
      end if;

      while Power * 2 <= Heads loop
         Power := Power * 2;
      end loop;

      declare
         Rungs : constant N.Wide_Real := N.Wide_Real (Power);
         Bias  : constant N.Wide_Real := N.Wide_Real (Max_Bias);
         M0    : constant N.Wide_Real := N.Power (2.0, -(Bias / Rungs));
         M1    : constant N.Wide_Real :=
           N.Power (2.0, -(Bias / 2.0 / Rungs));
      begin
         if Head < Power then
            return Real (N.Power (M0, N.Wide_Real (Head + 1)));
         else
            return Real
              (N.Power (M1, N.Wide_Real (2 * (Head - Power) + 1)));
         end if;
      end;
   end Head_Slope;

   procedure Blend_Exact
     (Query      : Real_Array;
      Keys       : Real_Array;
      Values     : Real_Array;
      K_Base     : Element_Count;
      V_Base     : Element_Count;
      KV_Width   : Element_Count;
      V_Width    : Element_Count;
      Heads      : Element_Count;
      Head_Size  : Element_Count;
      Value_Size : Element_Count;
      Group_Size : Element_Count;
      First      : Element_Count;
      Last       : Element_Count;
      Scale      : Real;

      --  The bound the architecture states on a score, or zero for none.
      Cap        : Real;

      --  How steeply attention falls off with distance, or zero for an
      --  architecture that says where a token is some other way, and where
      --  the query itself is. The second is not Last: for a model that
      --  reads a whole text at once every slot of the batch sees the same
      --  last position, so the query's own position never reaches here
      --  unless it is passed. It has no default for that reason.
      Max_Bias   : Real;
      Query_At   : Element_Count;

      --  One score a head that joins the softmax's denominator and takes
      --  none of the weight, or null for an architecture that states none.
      Sinks      : Model_Runner.Tensors.Real_Array_Access;

      --  The heads this call is to blend, and how far apart the rows of the
      --  score buffer are.
      --
      --  A head at a time was one buffer for all of them, which is right
      --  when one task walks the heads in order and wrong the moment two do
      --  it at once: the scores of a head are written, softmaxed and read
      --  back within its own iteration, so two heads sharing them is two
      --  heads answering with each other's arithmetic. A row apiece is what
      --  lets a share of the heads run beside another share.
      From_Head  : Element_Count;
      To_Head    : Element_Count;
      Score_Room : Element_Count;
      Scores     : in out Real_Array;
      Target     : out Real_Array;
      Ok         : out Boolean) is separate;

   --  The device's cache, dealt out in blocks.
   --
   --  A device holds one cache buffer, and until a round there was one
   --  session reading it: it wrote from the start and read from the start.
   --  A round's rows are different sessions attending side by side, so the
   --  buffer is dealt out in blocks of one session's worth and row i of a
   --  round reads block i -- which is the whole of what the kernel needs to
   --  be told, since it multiplies the row number by the block width.
   --
   --  A block is remembered between calls, so the same members round after
   --  round pay for this once. Taking a block another session holds turns
   --  that session out; what the host holds is the copy of record, always,
   --  so the one turned out loses a copy and nothing else, and takes a
   --  block again by writing its cache into it when it next runs.
   --
   --  One device, one engine, one buffer: this state is the buffer's and is
   --  as concurrent as the engine, which is to say that two tasks
   --  evaluating on the same device at once was never a thing this program
   --  did.
   --  How far into the buffer blocks have been dealt, in elements: the
   --  table a round reads and a layer's sinks sit past it. It only grows
   --  while anything holds a block, so the table does not move under a
   --  round that is already formed.
   Block_Taken  : Element_Count := 0;

   --  What a block must begin on, in elements: a cache line of this part,
   --  sixteen binary32 words. Nothing in the kernels asks for it -- they
   --  index elements -- but a block that began at an odd element would
   --  have every row of keys in it straddling a line it need not, which
   --  is what the room of rings measured at a third of the rule's time
   --  when a ring began forty floats in. A kilobyte, as the rings use,
   --  would round a short session's whole block up to one.
   Block_Alignment : constant Element_Count := 16;
   Block_Holder : array (0 .. Model_Runner.Backend.Device.Block_Limit - 1)
     of Session_Access := [others => null];

   --  The room a model's attention sinks take in the device cache: a slot a
   --  head a layer, where the architecture learned them, and none where it
   --  did not. Sized to the model rather than to a fixed cap, so a sink
   --  model of any depth or width keeps every layer's sinks on the device
   --  rather than spilling the layers whose slot would fall past a constant
   --  to the host. The next block is counted with the stack: it attends
   --  like the rest, so it too reads a sink where the model has one.
   function Sink_Footprint (Settings : Configuration) return Element_Count
   is (if Settings.Kind = GPT_OSS
       then Element_Count
              ((Settings.Layers + Settings.Next_Layers) * Settings.Heads)
       else 0);

   --  What the sink region the held blocks were sized for holds: the model
   --  their session belongs to, since the device carries one model's cache
   --  at a time, and none where no block is held.
   function Held_Sink_Room return Element_Count is
   begin
      for Which in Block_Holder'Range loop
         if Block_Holder (Which) /= null then
            return Sink_Footprint (Block_Holder (Which).Owner.Settings);
         end if;
      end loop;
      return 0;
   end Held_Sink_Room;

   --  And when each block was last asked for. A session stamps its block
   --  every time it asks for it -- which is every layer that goes over
   --  whole, so the stamp is how recently the block was read rather than
   --  how recently it was granted -- and a session that finds every block
   --  held takes the one stamped longest ago. The clock counts asks and
   --  nothing else: it is compared and never read as a time.

   --  The cache dealt in pages rather than blocks. A page holds this many
   --  positions of one layer, its keys and then its values -- a power of
   --  two so a position's page and its place inside it are a shift and a
   --  mask, which is what the kernels read the cache by, and a multiple of
   --  the matrix instruction's sixteen so a tile of keys never straddles a
   --  page.
   --
   --  Sixteen, the smallest the tile allows, because that is what a
   --  measurement found optimal: the cache a page holds is a session's fill
   --  rounded up to the page, so a smaller page wastes less, and the
   --  throughput is the same at every size -- the wider table more pages
   --  carry costs nothing in time. A larger page only ever ties, where the
   --  fill rounds to its boundary. Set_Page_Size moves it, kept in step
   --  with the shift; a server holding very many long fills may take a
   --  larger page to spend fewer pages against the pool's cap. The two are
   --  one geometry, changed only while no page is held.
   Page_Positions  : Natural := 16;
   Page_Shift_Bits : Natural := 4;

   --  Extra entries a layer's page table carries past its own pages, each
   --  the base of a valid page. A kernel reads its keys and values in
   --  chunks -- eight positions at a time, or a tile of the matrix
   --  instruction's sixteen, or a whole sixty-four-position tile -- and
   --  the last chunk of a run reads a few positions past the last one that
   --  attends. Their weight in the softmax is zero, so what they read does
   --  not reach the answer; but their position, shifted to a page, indexes
   --  the table, and past a table with no slack that is a wild read of the
   --  cache. In a block the same over-read lands on the next block's
   --  cells, which are memory; here the padding entries point a masked
   --  over-read at a real page instead. Two pages cover a sixty-four
   --  position tile at this page size, with one to spare.
   Page_Table_Pad : constant := 2;

   --  How large a page is, in elements: the positions times a row of keys
   --  and a row of values together. It is the model's, set when a paged
   --  session is laid out and the same for every page of the run.
   Page_Elements : Element_Count := 0;

   --  The most slots one page of the pool's sessions takes. A slot is the
   --  smallest page the session that set the pool's size holds, and a page
   --  larger than that takes as many neighbouring slots as it fills
   --  (Page_Units): Gemma 4's windowed layers two, its global layers'
   --  packed pages one (Packs_Values). One for a pool of one size of page,
   --  as every pool was; a session whose page wants more than this is
   --  refused while another holds pages, as one larger than a slot was.
   Page_Units_Most : Natural := 1;

   --  Who holds each page slot of the cache, and how far into the buffer
   --  pages have been dealt -- what Block_Taken is for a cache in blocks.
   --  Slot I is the elements [I * Page_Elements, (I + 1) * Page_Elements).
   --
   --  Two pools of Page_Cap slots: the first's pages are in the device's
   --  copy, the second's -- slots from Page_Cap on -- in its second copy,
   --  numbered from Second_Copy. One storage buffer of halves held 29,127
   --  positions of Qwen3 8B's 36 layers; a session whose context would not
   --  fit one keeps its later layers' pages in the second (see
   --  Second_From), and a layer's pages are all in one pool, since a step
   --  reads one copy.
   Page_Cap : constant := 65_536;
   Page_Owner : array (0 .. 2 * Page_Cap - 1) of Session_Access :=
     [others => null];
   Pages_Taken : Element_Count := 0;

   --  Where the sinks of the session that last reserved the paged cache
   --  lie, and how many elements of them it reserved: past its pages, or
   --  past a round's table where it is a round's member. Take_Pages sets
   --  both as it reserves; nought where no paged reserve holds any. A
   --  paged session's sinks were reserved there and never put: every
   --  gpt-oss layer of a paged session -- the device's default -- attended
   --  on the host.
   Pages_Sinks_At   : Element_Count := 0;
   Pages_Sink_Room  : Element_Count := 0;

   --  And where the room a latent's batch lays its heads out in lies, past
   --  the pages and before the sinks, and how many elements of it: what
   --  the last Take_Pages that wrote tables was asked for (its Expand),
   --  or nought where it was asked for none or the device would not hold
   --  it. See Whole_Layer's MLA_Expand_At.
   Pages_Expand_At   : Element_Count := 0;
   Pages_Expand_Room : Element_Count := 0;

   --  The front of the cache's numbering, before the first page, that a
   --  paged session's tables are kept in: a word a page a layer and the
   --  padding, which the pool's slots and a pad a layer bound. Tables past
   --  the pages moved as the pages grew and had to be held in the binary32
   --  buffer with every row under them; at the front they stay where they
   --  are, and a cache whose rows are read only as halves keeps this front
   --  and the copy and nothing else.
   Page_Front : constant Element_Count :=
     Element_Count (2 * Page_Cap) + 4_096;

   --  And how far the second copy is dealt, in its own numbering past
   --  Second_Copy; nought where it holds none.
   Second_Copy : constant Element_Count :=
     Model_Runner.Backend.Device.Second_Copy;
   Pages_Taken_Second : Element_Count := 0;

   --  The slots of a pool a buffer of halves can hold: Page_Cap, or fewer
   --  where a page is wide enough that Page_Cap of them, past the front,
   --  would be past what one storage buffer holds.
   function Pool_Slots return Natural
   is (if Page_Elements = 0 then Page_Cap
       else Natural'Min
              (Page_Cap,
               Natural ((Element_Count (2) ** 31 - Page_Front)
                        / Page_Elements)));

   --  Where a slot's page begins in the cache's numbering.
   function Slot_Base (Slot : Natural) return Element_Count
   is (if Slot < Page_Cap
       then Page_Front + Element_Count (Slot) * Page_Elements
       else Second_Copy + Page_Front
            + Element_Count (Slot - Page_Cap) * Page_Elements);

   --  And the slot a page beginning there is.
   function Base_Slot (Base : Element_Count) return Natural
   is (if Base >= Second_Copy
       then Page_Cap + Natural ((Base - Second_Copy - Page_Front)
                                / Page_Elements)
       else Natural ((Base - Page_Front) / Page_Elements));

   --  Whose page tables are at the front of the pool, and where the front
   --  was when they were written. Every paged session writes its tables
   --  to the same place -- the front, Pages_Taken -- so a session may skip
   --  writing them again only while they are still its own and the front
   --  has not moved: a draft model's session between two of the target's
   --  tokens wrote its own there, and the target, its pages reaching far
   --  enough, read the draft's tables for its keys and values.
   Tables_Of    : Session_Access := null;
   Tables_Front : Element_Count := 0;

   --  How many slots are held, and the most that may be. The pool is
   --  bounded by the device's memory, which the reserve enforces; a server
   --  may bound it tighter, to hold more sessions in less by turning the
   --  coldest out rather than growing without end. The default is the
   --  pool's own size, which is no bound but the memory's.
   Pages_In_Use : Natural := 0;

   --  Paged sessions turned out since the device was opened: the count a
   --  server reads to know a tighter pool is churning the cache.

   --  Whether the last session to ask for a block and be refused was
   --  refused because every one of them was another session's, rather
   --  than for anything about its own shape or size. Read where the
   --  layer's outcome is noted, so that a run says which of the two it
   --  was: one is a context this device will not hold, the other is
   --  sixteen sessions that got there first.
   Blocks_Were_Held : Boolean := False;

   --  Who asked last, which is how a session's run of asks -- one a layer,
   --  through a token -- is told from the token before it.

   --  Which sessions hold a seat in the device's state room: a ring
   --  each, Kept_States + 1 slots of every linear layer's memories and
   --  states, laid one after another past the runs' table at the front.
   --  A seat is taken the first time a session's linear layer goes over
   --  and given back when the session closes or its ring changes size;
   --  a new one takes the first gap that fits, or the end.
   State_Seats : array (0 .. Model_Runner.Backend.Device.Block_Limit - 1)
     of Session_Access := [others => null];

   --  The runs' table at the front of the room: five words a run, one
   --  run a session of a round at most, in a stretch rounded up to the
   --  alignment below.
   --
   --  Every ring begins on a kilobyte. A ring that began forty floats
   --  in -- right after the table -- had every row of its states
   --  straddling a cache line more than it needs, and the rule read a
   --  third slower for it.
   State_Alignment : constant Element_Count := 256;
   State_Table_Room : constant Element_Count := State_Alignment;

   --  How many elements one slot of the ring takes on the device: the
   --  memories of every linear layer, then the states.
   function Device_Slot_Span (Item : Session) return Element_Count
   is (Conv_Room (Item.Owner.Settings) + State_Room (Item.Owner.Settings)
       + Record_Room (Item.Owner.Settings));

   --  How many elements a session's whole ring takes.
   function Device_Ring_Span (Item : Session) return Element_Count
   is ((Element_Count (Item.Kept_States) + 1
        + (if Item.Check_Slot then 1 else 0))
       * Device_Slot_Span (Item));

   --  Where a session's checkpoint slot lies on the device: past its ring.
   function Device_Check_At (Item : Session) return Element_Count
   is (Item.State_Base
       + (Element_Count (Item.Kept_States) + 1) * Device_Slot_Span (Item));

   --  What the slot a position reads holds, as Record_Of says: nought for
   --  a state, past the ring's first Ring_Most slots too.
   --  A slot the run after a rewind made a state of in its rule (Made_At)
   --  is one once that run is committed.
   function Record_At (Item : Session; Position : Natural) return Natural
   is (if State_Slot (Item, Position) >= Ring_Most then 0
       elsif Position = Item.Made_At and then Item.Committed > Position
         and then Item.Record_Of (Natural (State_Slot (Item, Position))) = Position
       then 0
       else Item.Record_Of (Natural (State_Slot (Item, Position))));

   --  Whether the ring still reaches a position: nothing written since
   --  has come round to its slot.
   --  And no further back than the ring has held states since it was
   --  last made from one: a ring made anew, adopted or restored from a
   --  checkpoint holds that one slot, the others nothing.
   --  An architecture whose linear layers read one state reaches only
   --  where it stands (One_State_Slot).
   function In_Reach (Item : Session; Position : Natural) return Boolean
   is (Position <= Item.Kept_Newest
       and then Position >= Item.Ring_Floor
       and then Item.Kept_Newest - Position <= Item.Kept_States
       and then (Item.Owner = null
                 or else not One_State_Slot (Item.Owner.Settings.Kind)
                 or else Position = Item.Committed));

   --  The position whose state the one a position reads is made from: the
   --  position itself where its slot holds a state, the nearest state
   --  below a run of records, or -1 where that is gone.
   function Replay_Base (Item : Session; Position : Natural) return Integer
   is
      Base : Natural := Position;
   begin
      if Record_At (Item, Position) = 0 then
         return Position;
      elsif Record_At (Item, Position) /= Position then
         return -1;
      end if;

      while Base > 0 and then Record_At (Item, Base) = Base loop
         Base := Base - 1;
      end loop;

      if Record_At (Item, Base) = 0 and then In_Reach (Item, Base) then
         return Base;
      end if;
      return -1;
   end Replay_Base;

   --  Make the states From's slot holds again through Count records on
   --  the device, the last or each written over its record.
   procedure Replay
     (Item      : in out Session;
      From      : Natural;
      Count     : Natural;
      All_Slots : Boolean;
      Ok        : out Boolean)
   is
      Settings : Configuration renames Item.Owner.Settings;
   begin
      Ok := False;

      if not Item.State_On_Device or else not Item.State_Seated then
         return;
      end if;

      Model_Runner.Backend.Device.Replay_States
        (Base      => Item.State_Base + Conv_Room (Settings),
         Records   => Item.State_Base + Conv_Room (Settings) + State_Room (Settings),
         Every     => Device_Slot_Span (Item),
         Slots     => Item.Kept_States + 1,
         From      => From,
         Count     => Count,
         Heads     =>
           Natural (State_Room (Settings)
                    / (Element_Count (Settings.State_Size)
                       * Element_Count (Settings.State_Size))),
         All_Slots => All_Slots,
         Ok        => Ok);
   end Replay;

   --  Whether the host's ring keeps records past its states: a ring with
   --  states kept, short enough to tell its slots apart, at the head
   --  width the device's records are laid out for too, so that a ring
   --  carried either way carries its records.
   function Recording (Item : Session) return Boolean
   is (Record_Room (Item.Owner.Settings) > 0
       and then Item.Kept_States in 1 .. Ring_Most - 1
       and then Item.Delta_State /= null
       and then Item.Delta_State.all'Length
                  >= (Element_Count (Item.Kept_States) + 1)
                     * (State_Room (Item.Owner.Settings)
                        + Record_Room (Item.Owner.Settings)));

   --  Where the host keeps the record a position's slot holds, for a
   --  linear layer's head nought: past every slot's states, a slot's
   --  records together, a head's three rows apart.
   function Host_Record_At
     (Item : Session; Position : Natural; Layer : Natural) return Element_Count
   is (Element_Count (Item.Kept_States + 1) * State_Room (Item.Owner.Settings)
       + State_Slot (Item, Position) * Record_Room (Item.Owner.Settings)
       + State_At (Item.Owner.Settings, Layer)
         / Element_Count (Item.Owner.Settings.State_Size) * 3);

   --  Make the state a position reads a state, where its slot holds a
   --  record; Ok is False where it cannot be made. On the device by the
   --  replay; on the host, where the ring is the host's, by Carry.
   procedure Make_Real
     (Item     : in out Session;
      Position : Natural;
      Ok       : out Boolean)
   is
      Base : constant Integer := Replay_Base (Item, Position);
   begin
      Ok := Base = Position;
      if Base < 0 or else Ok then
         return;
      end if;

      if Item.State_On_Device then
         Replay (Item, Natural (Base), Position - Natural (Base), False, Ok);
      elsif Recording (Item) then
         declare
            Settings : Configuration renames Item.Owner.Settings;
            Head     : constant Element_Count := Element_Count (Settings.State_Size);
            Square   : constant Element_Count := Head * Head;
            Every    : constant Element_Count := State_Room (Settings);
            Count    : constant Element_Count := Element_Count (Position - Natural (Base));
         begin
            for Layer in 0 .. Settings.Layers - 1 loop
               if Linear (Settings, Layer) then
                  for H in 0 .. Element_Count (Settings.Value_Heads) - 1 loop
                     declare
                        Notes : Model_Runner.Delta_Rule.Slot_Origins :=
                          [others => Model_Runner.Delta_Rule.Nowhere];
                     begin
                        for K in 0 .. Count - 1 loop
                           Notes (K) :=
                             Host_Record_At (Item, Natural (Base) + Natural (K) + 1, Layer)
                             + H * 3 * Head;
                        end loop;
                        Model_Runner.Delta_Rule.Carry
                          (State => Item.Delta_State.all,
                           From  => State_Slot (Item, Natural (Base)) * Every
                                    + State_At (Settings, Layer) + H * Square,
                           Into  => State_Slot (Item, Position) * Every
                                    + State_At (Settings, Layer) + H * Square,
                           Notes => Notes,
                           Count => Count,
                           Head  => Head);
                     end;
                  end loop;
               end if;
            end loop;
            Ok := True;
         end;
      end if;
      if Ok then
         Item.Record_Of (Natural (State_Slot (Item, Position))) := 0;
      end if;
   end Make_Real;

   --  Every record the ring reaches made a state again, before the host
   --  reads the ring or the device's copy stops being the one to read;
   --  a record whose state is gone is marked so.
   procedure Settle_Records (Item : in out Session) is
      Position : Natural;
      Last     : Natural;
      Base     : Integer;
      Made     : Boolean;
   begin
      if (for all Held of Item.Record_Of => Held in 0 | Lost_Record) then
         return;
      end if;

      Position := Natural'Max (1, Item.Kept_Newest - Natural'Min
                                     (Item.Kept_Newest, Item.Kept_States));
      while Position <= Item.Kept_Newest loop
         if Record_At (Item, Position) = Position then
            Last := Position;
            while Last < Item.Kept_Newest
              and then Record_At (Item, Last + 1) = Last + 1
            loop
               Last := Last + 1;
            end loop;

            Base := Replay_Base (Item, Position);
            Made := False;
            if Base >= 0 then
               Replay (Item, Natural (Base), Last - Natural (Base), True,
                       Made);
            end if;

            for Each in Position .. Last loop
               Item.Record_Of (Natural (State_Slot (Item, Each))) :=
                 (if Made then 0 else Lost_Record);
            end loop;
            Position := Last + 1;
         else
            Position := Position + 1;
         end if;
      end loop;

      --  Whatever is left the ring no longer reaches.
      for Held of Item.Record_Of loop
         if Held /= 0 then
            Held := Lost_Record;
         end if;
      end loop;
   end Settle_Records;

   --  Bring a session's ring home from the device, where the device's
   --  copy is the newer. A no-op otherwise, so it is asked wherever the
   --  host is about to read the ring.
   procedure Fetch_States (Item : Session_Access) is
      Read : Boolean := True;
   begin
      if Item = null or else not Item.State_On_Device
        or else not Item.State_Seated
        or else Item.Delta_State = null or else Item.Conv_State = null
      then
         return;
      end if;

      Settle_Records (Item.all);

      declare
         Settings   : Configuration renames Item.Owner.Settings;
         Every      : constant Element_Count := Device_Slot_Span (Item.all);
         Every_Conv : constant Element_Count := Conv_Room (Settings);
         Every_State : constant Element_Count := State_Room (Settings);
         Slots      : constant Element_Count :=
           Element_Count (Item.Kept_States) + 1;
      begin
         for Slot in 0 .. Slots - 1 loop
            Model_Runner.Backend.Device.Get_State
              (Item.State_Base + Slot * Every,
               Item.Conv_State.all
                 (Slot * Every_Conv .. (Slot + 1) * Every_Conv - 1),
               Read);
            exit when not Read;
            Model_Runner.Backend.Device.Get_State
              (Item.State_Base + Slot * Every + Every_Conv,
               Item.Delta_State.all
                 (Slot * Every_State .. (Slot + 1) * Every_State - 1),
               Read);
            exit when not Read;
         end loop;
      end;

      --  Read or not, the device's copy is not the one to read again: a
      --  read that failed leaves the host's as it was, and the next
      --  layer on the device starts from that.
      Item.State_On_Device := False;
   end Fetch_States;

   --  Give a session's seat back: at its close, and when its ring
   --  changes size. What the device held is not brought home here: a
   --  closing session's ring is nobody's, and a ring about to change
   --  size is fetched by the caller that will read it. Reading fifty
   --  megabytes back through the mapping at every close left the device
   --  idle long enough to drop its clock, and the next session's prompt
   --  ran a third slower for it.
   procedure Release_State_Room (Item : Session_Access) is
   begin
      if Item = null then
         return;
      end if;

      for Seat in State_Seats'Range loop
         if State_Seats (Seat) = Item then
            State_Seats (Seat) := null;
         end if;
      end loop;

      --  Records the seat held go with it: what they made is not here.
      --  Records the host holds, where its ring is the newer, stay.
      if Item.State_On_Device then
         for Held of Item.Record_Of loop
            if Held /= 0 then
               Held := Lost_Record;
            end if;
         end loop;
      end if;

      Item.State_Seated := False;
      Item.State_On_Device := False;

      --  A checkpoint the seat held goes with it.
      if Item.Check_On_Device then
         Item.Check_On_Device := False;
         Item.Check_At := 0;
      end if;

      --  And the room itself where nobody is seated in it: it grew to
      --  hold every seated ring and never shrank, so a hybrid session
      --  with states kept left tens of megabytes of the machine's own
      --  memory on the device until the engine closed. The next session
      --  to seat takes a room again and writes its ring into it, which
      --  is what seating is. Not where another session's split states
      --  are there (Qwen4_Holder, which holds no seat): a session that
      --  closes beside it, one never opened among them, took them away,
      --  and the holder's next call was refused for its states lost.
      if (for all Seated of State_Seats => Seated = null)
        and then (Qwen4_Holder = null or else Qwen4_Holder = Session_Reference (Item))
      then
         Model_Runner.Backend.Device.Release_State_Room;
      end if;
   end Release_State_Room;

   --  Give a session a seat: the first gap past the table that its ring
   --  fits, or the end of what is taken, with the room grown to reach
   --  it.
   --  Write a session's ring into the seat it holds, where its host copy
   --  says. Said by Send_States, which decides whether it is wanted, and
   --  by the compaction below, which has just moved the seat and must put
   --  the ring where it now is before anything reads it there.
   --
   --  Every slot of it, though only the slots a position has written say
   --  anything and a seat freshly taken is zeros. Sending the written
   --  ones alone was written and measured: a ring is as many slots as a
   --  draft is long and one more, so a session is past the last of them
   --  within six positions and every slot is live from there on. Nothing
   --  that can be run here showed the difference.
   procedure Write_Ring (Item : Session_Access; Ok : out Boolean) is
      Settings    : Configuration renames Item.Owner.Settings;
      Every       : constant Element_Count := Device_Slot_Span (Item.all);
      Every_Conv  : constant Element_Count := Conv_Room (Settings);
      Every_State : constant Element_Count := State_Room (Settings);
      Every_Records : constant Element_Count := Record_Room (Settings);
      Slots       : constant Element_Count :=
        Element_Count (Item.Kept_States) + 1;
      Written     : Boolean;
   begin
      Ok := True;

      for Slot in 0 .. Slots - 1 loop
         Model_Runner.Backend.Device.Put_State
           (Item.State_Base + Slot * Every,
            Item.Conv_State.all
              (Slot * Every_Conv .. (Slot + 1) * Every_Conv - 1),
            Written);
         if not Written then
            Ok := False;
            return;
         end if;
         Model_Runner.Backend.Device.Put_State
           (Item.State_Base + Slot * Every + Every_Conv,
            Item.Delta_State.all
              (Slot * Every_State .. (Slot + 1) * Every_State - 1),
            Written);
         if not Written then
            Ok := False;
            return;
         end if;

         --  And the records a check on the host left, where the device's
         --  rule may be the one to make a state from them.
         if Every_Records > 0
           and then Item.Delta_State.all'Length >= Slots * (Every_State + Every_Records)
         then
            Model_Runner.Backend.Device.Put_State
              (Item.State_Base + Slot * Every + Every_Conv + Every_State,
               Item.Delta_State.all
                 (Slots * Every_State + Slot * Every_Records
                  .. Slots * Every_State + (Slot + 1) * Every_Records - 1),
               Written);
            if not Written then
               Ok := False;
               return;
            end if;
         end if;
      end loop;
   end Write_Ring;

   --  The first place in the room a ring of Span elements fits: from the
   --  table's end, moved past every seated ring that overlaps, until
   --  nothing does, and rounded up to what a seat begins on.
   function First_Gap (Span : Element_Count) return Element_Count is
      Place : Element_Count := State_Table_Room;
   begin
      loop
         declare
            Moved : Boolean := False;
         begin
            for Seat in State_Seats'Range loop
               declare
                  Other : constant Session_Access := State_Seats (Seat);
               begin
                  if Other /= null
                    and then Place < Other.State_Base
                                  + Device_Ring_Span (Other.all)
                    and then Other.State_Base < Place + Span
                  then
                     Place :=
                       (Other.State_Base + Device_Ring_Span (Other.all)
                        + State_Alignment - 1)
                       / State_Alignment * State_Alignment;
                     Moved := True;
                  end if;
               end;
            end loop;
            exit when not Moved;
         end;
      end loop;

      return Place;
   end First_Gap;

   --  How much of the room below Upto no seated ring is using: what
   --  moving the seats to the front would recover.
   function Room_Below (Upto : Element_Count) return Element_Count is
      Taken : Element_Count := State_Table_Room;
   begin
      for Seat in State_Seats'Range loop
         if State_Seats (Seat) /= null
           and then State_Seats (Seat).State_Base < Upto
         then
            Taken :=
              Taken
              + (Device_Ring_Span (State_Seats (Seat).all)
                 + State_Alignment - 1)
                / State_Alignment * State_Alignment;
         end if;
      end loop;

      return (if Upto > Taken then Upto - Taken else 0);
   end Room_Below;

   --  Move seated rings to the front of the room until one of Span fits
   --  below what the room has already been reserved for, or until nothing
   --  is left to move.
   --
   --  The room is dealt a seat at a time, each placed at the first gap that
   --  holds it, and seats are given up in whatever order the sessions
   --  holding them close. Rings differ in size -- a session is asked how
   --  many states to keep -- so a seat given back in the middle leaves a
   --  gap that a larger ring cannot use, and the room grew at the end for
   --  every one of those while the gaps below it stayed empty. Nothing
   --  shrank it but the last seat going.
   --
   --  What a move costs is the ring read home and written again, which is
   --  what a session pays anyway when it is turned out of a seat; a ring
   --  whose place does not change pays nothing. So the rings are moved in
   --  the order they sit in and the walk stops at the first one that makes
   --  the room, rather than packing all sixteen to seat one session.
   --
   --  In that order and no other: a ring moves to where a ring below it
   --  used to be, so moving from the front means writing only over room
   --  already given up. Out of order -- seat by seat, as this did at
   --  first -- a ring could be written over one whose host copy was still
   --  the older, and what was read back for that one afterwards was the
   --  ring that had just been written over it.
   --
   --  @param Span What the asking session's ring needs room for.
   --  @param Ok False where a ring could not be read back or written, in
   --    which case nothing was moved that is not where the host says.
   procedure Compact_State_Room (Span : Element_Count; Ok : out Boolean) is
      Place : Element_Count := State_Table_Room;
   begin
      Ok := True;

      loop
         declare
            Next  : Session_Access := null;
            Where : Element_Count := 0;
         begin
            --  The lowest seat not yet packed.
            for Seat in State_Seats'Range loop
               declare
                  Other : constant Session_Access := State_Seats (Seat);
               begin
                  if Other /= null and then Other.State_Base >= Place
                    and then (Next = null or else Other.State_Base < Where)
                  then
                     Next  := Other;
                     Where := Other.State_Base;
                  end if;
               end;
            end loop;

            exit when Next = null;

            if Where > Place then
               --  Moved where it lies, as a block of the cache is: the
               --  ring came home to the host and went back again for
               --  this, which is tens of megabytes across the bus twice
               --  to shift a seat that the device can shift itself.
               declare
                  Went : Boolean;
               begin
                  Model_Runner.Backend.Device.Move_State
                    (From     => Where,
                     Into     => Place,
                     Elements => Device_Ring_Span (Next.all),
                     Ok       => Went);

                  if not Went then
                     Ok := False;
                     return;
                  end if;
               end;

               Next.State_Base := Place;

               Model_Runner.Backend.Device.Note_Moved (Ring => True);
            end if;

            Place :=
              (Place + Device_Ring_Span (Next.all) + State_Alignment - 1)
              / State_Alignment * State_Alignment;

            exit when Interfaces.Unsigned_64 (First_Gap (Span) + Span) * 4
                      <= Model_Runner.Backend.Device.State_Room_Bytes;
         end;
      end loop;
   end Compact_State_Room;

   procedure Seat_State
     (Item : Session_Access; Ok : out Boolean; Cleared : out Boolean)
   is
      Span : constant Element_Count := Device_Ring_Span (Item.all);
      Free : Integer := -1;
      Place : Element_Count := State_Table_Room;
   begin
      Cleared := False;

      Ok := Item.State_Seated;
      if Ok then
         return;
      end if;

      for Seat in State_Seats'Range loop
         if State_Seats (Seat) = null then
            Free := Seat;
            exit;
         end if;
      end loop;

      --  None free: the device's ring seats are all held, so this
      --  session runs its linear layers on the processor until a seat
      --  comes back. A seat is given up when its session closes, and a
      --  personal tool holds one or two.
      if Free < 0 then
         return;
      end if;

      --  The first gap: from the table's end, moved past every seated
      --  ring that overlaps, until nothing does.
      Place := First_Gap (Span);

      --  And where that gap is past the room already reserved while there
      --  is any gap below it, the seats are moved to the front instead of
      --  the room growing: rings differ in size, seats are given back in
      --  whatever order sessions close, and a gap a larger ring cannot use
      --  is room the room keeps for nobody. Only where the room would
      --  otherwise grow, because a move is a ring read home and written
      --  again.
      if Interfaces.Unsigned_64 (Place + Span) * 4
         > Model_Runner.Backend.Device.State_Room_Bytes
        and then Room_Below (Place) >= Span
      then
         declare
            Moved : Boolean;
         begin
            Compact_State_Room (Span, Moved);

            if Moved then
               Place := First_Gap (Span);
            end if;
         end;
      end if;

      Model_Runner.Backend.Device.Reserve_State (Place + Span, Ok);
      if not Ok then
         return;
      end if;

      State_Seats (Free) := Item;
      Item.State_Base := Place;
      Item.State_Seated := True;
      Item.State_On_Device := False;

      --  The seat zeroed on the device, which the session that had it
      --  before did not leave it: a ring is what it was written with,
      --  and a seat taken again holds the last session's. Zeroed here,
      --  a session with nothing committed has nothing to send -- twenty
      --  megabytes of nothing across the bus, six milliseconds a
      --  session, for a room the device can zero itself.
      Model_Runner.Backend.Device.Clear_State (Place, Span, Cleared);
   end Seat_State;

   --  Put a session's ring on the device, where the host's copy is the
   --  newer, in the seat it holds or takes.
   procedure Send_States (Item : Session_Access; Ok : out Boolean) is
   begin
      Ok := False;

      if Item = null or else Item.Owner = null
        or else Item.Delta_State = null or else Item.Conv_State = null
      then
         return;
      end if;

      declare
         Cleared : Boolean;
      begin
         Seat_State (Item, Ok, Cleared);
         if not Ok then
            return;
         end if;

         if Item.State_On_Device then
            return;
         end if;

         --  A ring of nothing into a seat the device has just zeroed:
         --  nothing to send. A session that has committed something has
         --  a ring that says so, and a seat it was already in holds
         --  whatever it left there, so both are sent as before.
         if Cleared and then Item.Committed = 0
           and then not Item.Ring_Written
         then
            Item.State_On_Device := True;
            return;
         end if;
      end;

      Write_Ring (Item, Ok);

      if Ok then
         Item.State_On_Device := True;
         Item.Ring_Written := False;
      end if;
   end Send_States;

   --  One run of a batch: a session's rows, one after another.
   type State_Run is record
      Whose : Session_Access := null;
      First : Natural := 0;
      Count : Natural := 0;
      Row   : Natural := 0;
   end record;
   type State_Runs is array (Positive range <>) of State_Run;

   --  Write the runs' table at the front of the room, as the kernels
   --  read it: five words a run, each a number as the bits of a float.
   --
   --  The slot count's top bit asks the rule for records where a run is
   --  a check the ring holds whole, its base included: every position
   --  but the last leaves the record that makes its state. A check whose
   --  drafts are all taken reads none of the others, and writing each was
   --  a sixth of the rule's time.
   --
   --  And past the five words a run, from word Replay_Words on, two a run:
   --  where a rewind left the slot a run reads a record, the position its
   --  records begin from and how many there are, and the rule makes the
   --  state it begins from itself. Made apart, it was six milliseconds a
   --  rewind on Saluki-27B, a submission waited for and the states read
   --  and written whole, two in a hundred of what generating cost.
   Replay_Words : constant Element_Count := 128;

   procedure Write_Runs (Runs : State_Runs; Ok : out Boolean) is
      Words : Real_Array
        (0 .. Replay_Words + Element_Count (Runs'Length) * 2 - 1) :=
        [others => 0.0];
      Place : Element_Count := 0;
      Which : Element_Count := 0;

      function Records (Run : State_Run) return Boolean
      is (Run.Count >= 2
          and then Run.Count <= Run.Whose.Kept_States
          and then Run.Whose.Kept_States < Ring_Most
          and then Model_Runner.Backend.Device.Replays_States
                     (Run.Whose.Owner.Settings.State_Size));
   begin
      for Run of Runs loop
         Words (Place) :=
           N.From_Bits (Interfaces.Unsigned_32 (Run.Whose.State_Base));
         Words (Place + 1) := N.From_Bits (Interfaces.Unsigned_32 (Run.First));
         Words (Place + 2) := N.From_Bits (Interfaces.Unsigned_32 (Run.Count));
         Words (Place + 3) := N.From_Bits (Interfaces.Unsigned_32 (Run.Row));
         Words (Place + 4) :=
           N.From_Bits
             (Interfaces."or"
                (Interfaces.Unsigned_32 (Run.Whose.Kept_States + 1),
                 (if Records (Run) then 16#8000_0000# else 0)));
         Place := Place + 5;

         declare
            Base : constant Integer := Replay_Base (Run.Whose.all, Run.First);
         begin
            if Run.First > 0
              and then Record_At (Run.Whose.all, Run.First) = Run.First
              and then Base >= 0 and then Base < Run.First
            then
               Words (Replay_Words + Which * 2) :=
                 N.From_Bits (Interfaces.Unsigned_32 (Base));
               Words (Replay_Words + Which * 2 + 1) :=
                 N.From_Bits (Interfaces.Unsigned_32 (Run.First - Natural (Base)));
               Run.Whose.Made_At := Run.First;
            end if;
         end;
         Which := Which + 1;
      end loop;

      Model_Runner.Backend.Device.Put_State (0, Words, Ok);

      --  What each slot the runs write will hold, as the rule decides
      --  which it writes.
      if Ok then
         for Run of Runs loop
            declare
               Slots : constant Natural := Run.Whose.Kept_States + 1;
               Lazy  : constant Boolean := Records (Run);
            begin
               for Step in 0 .. Run.Count - 1 loop
                  declare
                     Position : constant Natural := Run.First + Step + 1;
                     Slot     : constant Natural := Position mod Slots;
                  begin
                     if (Step = Run.Count - 1
                         or else Run.Count <= Slots
                         or else Step >= Run.Count - Slots)
                       and then Slot < Ring_Most
                     then
                        Run.Whose.Record_Of (Slot) :=
                          (if Lazy and then Step < Run.Count - 1
                           then Position else 0);

                        --  A record there now, whatever an earlier run's
                        --  rule made of the position: that state is gone.
                        if Run.Whose.Made_At = Position
                          and then Run.Whose.Record_Of (Slot) = Position
                        then
                           Run.Whose.Made_At := 0;
                        end if;
                     end if;
                  end;
               end loop;
            end;
         end loop;
      end if;
   end Write_Runs;

   --  And where its records lie: past every state, three rows a head.
   function Linear_Record_At (Item : Session; Index : Natural) return Natural
   is (Natural (Conv_Room (Item.Owner.Settings) + State_Room (Item.Owner.Settings)
                + State_At (Item.Owner.Settings, Index)
                  / Element_Count (Natural'Max (1, Item.Owner.Settings.State_Size)) * 3));

   --  A linear layer's geometry and its place in the ring, as the
   --  device's steps take them; the row steps are filled in there.
   function Linear_Shape_Of
     (Item : Session; Index : Natural; Runs : Positive)
      return Model_Runner.Backend.Device.Linear_Shape
   is
      Settings : Configuration renames Item.Owner.Settings;
   begin
      --  LFM3's gated convolution: B, C and x a row, blocks of a
      --  hundred and twenty-eight channels -- or the whole width as one
      --  where it is no multiple of that -- and no rule.
      if Is_Lfm3 (Settings.Kind) then
         return
           (Mix         => 3 * Settings.Embedding,
            Head        =>
              (if Settings.Embedding mod 128 = 0 then 128
               else Settings.Embedding),
            Taps        => Settings.Conv_Kernel,
            Region_At   => Natural (Conv_At (Settings, Index)),
            Every       => Natural (Device_Slot_Span (Item)),
            Record_At   => Linear_Record_At (Item, Index),
            Runs        => Runs,
            Epsilon     => Settings.Epsilon,
            Gated       => True,
            others      => <>);
      end if;

      return
        (Mix         => Mix_Width (Settings),
         Head        => Settings.State_Size,
         Taps        => Settings.Conv_Kernel,
         Unit_Blocks => 2 * Settings.Key_Heads,
         Key_Heads   => Settings.Key_Heads,
         Value_Heads => Settings.Value_Heads,
         Key_Width   => Key_Width (Settings),
         Region_At   => Natural (Conv_At (Settings, Index)),
         Every       => Natural (Device_Slot_Span (Item)),
         Record_At   => Linear_Record_At (Item, Index),
         Table_At    => 0,
         Runs        => Runs,
         Z_Step      => 0,
         Alpha_Step  => 0,
         Beta_Step   => 0,
         Scale       =>
           Real (1.0 / N.Sqrt (N.Wide_Real (Settings.State_Size))),
         Epsilon     => Settings.Epsilon,
         Gated       => False,
         Sigmoid_Gate => False);
   end Linear_Shape_Of;

   --  Where a linear layer's state lies within a slot on the device:
   --  after every layer's memories.
   function Linear_State_At (Item : Session; Index : Natural) return Natural
   is (Natural (Conv_Room (Item.Owner.Settings)
                + State_At (Item.Owner.Settings, Index)));

   --  A Mamba2 mixer as the device takes it, the session's seat in the
   --  state room included -- with the layer's normalization on the way in
   --  where the whole layer goes, residual and all.
   function Mamba2_Block_Of
     (Item      : Session;
      Current   : Layer;
      Index     : Natural;
      With_Norm : Boolean) return Model_Runner.Backend.Device.Mamba2_Block
   is
      Settings : Configuration renames Item.Owner.Settings;
      P : constant Mamba2_Places := Mamba2_Places_Of (Settings);

      --  z, x, B and C: the in-projection's rows before dt's.
      Main : constant Element_Count :=
        2 * Element_Count (Settings.Inner_Size)
        + 2 * Element_Count (Settings.Groups)
            * Element_Count (Settings.State_Size);

      --  Count rows of a matrix from row First on, as a view of their own.
      function Rows_Of (Whole : T.View; First, Count : Element_Count)
        return T.View
      is
         Result : T.View := Whole;
      begin
         Result.Rows := Count;
         Result.Offset :=
           Whole.Offset + B.Byte_Count (First) * T.Row_Bytes (Whole);
         return Result;
      end Rows_Of;
   begin
      return
        (Width     => Settings.Embedding,
         Inner     => Settings.Inner_Size,
         Heads     => Settings.Ssm_Heads,
         Head      => Settings.Head_Dim,
         State     => Settings.State_Size,
         Groups    => Settings.Groups,
         Taps      => Settings.Conv_Kernel,
         Pack      => Current.Ssm_Pack,
         Conv_At   => Natural (P.Conv),
         Bias_At   => Natural (P.Bias),
         Dt_At     => Natural (P.Dt),
         A_At      => Natural (P.A),
         D_At      => Natural (P.D),
         Gain_At   => Natural (P.Gain),
         In_Proj   =>
           (if Is_Mamba2 (Settings.Kind) then Rows_Of (Current.Ssm_In, 0, Main)
            else Current.Ssm_In),
         Dt_Proj   =>
           (if Is_Mamba2 (Settings.Kind)
            then Rows_Of (Current.Ssm_In, Main,
                          Element_Count (Settings.Ssm_Heads))
            else T.Empty_View),
         Out_Proj  => Current.Linear_Out,
         Memory_At => Natural (Item.State_Base + Conv_At (Settings, Index)),
         State_At  => Natural (Item.State_Base) + Linear_State_At (Item, Index),
         Epsilon   => Settings.Epsilon,
         Norm      => (if With_Norm then Current.Attention_Norm else null),
         Norm_Floor => Settings.Epsilon,
         Version   => (if Is_Mamba2 (Settings.Kind) then 2 else 1),
         Rank      => Settings.Time_Rank,
         X_Proj    => Current.Ssm_X,
         Dt_Up     => Current.Ssm_Dt,
         Dbc_Norm  => Current.Ssm_Dt_Norm /= null,
         Feed_Norm =>
           (if With_Norm and then Is_Jamba (Settings.Kind)
            then Current.Feed_Norm else null),
         Gate      => Current.Gate,
         Up        => Current.Up,
         Down      => Current.Down);
   end Mamba2_Block_Of;

   --  Whether a Mamba2 layer can go to the device whole: the device runs
   --  the mixer, the layer has its pack and a plain normalization, the
   --  shapes are the scan's, and the session keeps one state.
   function Mamba2_Fits (Item : Session; Current : Layer) return Boolean
   is ((Pure_SSM (Item.Owner.Settings.Kind)
        or else
          (Is_Jamba (Item.Owner.Settings.Kind)
           and then Current.Experts = null
           and then Current.Feed_Norm /= null
           and then Current.Feed_Norm_Bias = null
           and then T.Is_Present (Current.Gate)
           and then T.Is_Present (Current.Up)
           and then T.Is_Present (Current.Down)))
       and then Model_Runner.Backend."="
                  (Item.Owner.Able.Kind, Model_Runner.Backend.Backend_Device)
       and then Current.Ssm_Pack /= null
       and then Current.Attention_Norm /= null
       and then Current.Attention_Norm_Bias = null
       and then Item.Kept_States = 0
       and then Item.Delta_State /= null
       and then Item.Conv_State /= null
       and then
         (if Is_Mamba2 (Item.Owner.Settings.Kind)
          then Item.Owner.Settings.Head_Dim
                 = Model_Runner.Backend.Device.Mamba2_Head
               and then Item.Owner.Settings.State_Size
                        = Model_Runner.Backend.Device.Mamba2_State
               and then Item.Owner.Settings.Ssm_Heads
                        * Item.Owner.Settings.Head_Dim
                        = Item.Owner.Settings.Inner_Size
               and then Model_Runner.Backend.Device.Runs_Mamba2
          else Item.Owner.Settings.State_Size
                 <= Model_Runner.Backend.Device.Mamba_Most_State
               and then Item.Owner.Settings.Time_Rank > 0
               and then (Is_Jamba (Item.Owner.Settings.Kind)
                         or else Current.Ssm_Dt_Norm = null)
               and then T.Is_Present (Current.Ssm_X)
               and then T.Is_Present (Current.Ssm_Dt)
               and then Model_Runner.Backend.Device.Runs_Mamba));

   --  Give a session a block of the device's cache, and keep it there.
   --
   --  A session takes the lowest free block the first time it writes to the
   --  device's cache and holds it while anything else can be given one.
   --  Nothing moves while a round forms -- not when its members change --
   --  which is what makes a round free to form: its rows read the blocks
   --  their sessions were already in.
   --
   --  Where every block is held, none is given: the session attends on the
   --  processor until a session holding one closes. Taking the block from
   --  the session gone longest unasked went out with the several-sequences
   --  server; one user does not open seventeen sessions.
   --
   --  @param Item The session.
   --  @param Ok True when the block is the session's and holds its cache.
   procedure Take_Block (Item : Session_Access; Ok : out Boolean);

   --  Move feed-forward layers the device holds only until the cache wants
   --  their room to the processor, from the top, until a cache reaching
   --  Upto positions fits beside what is left (Model.Feed_Room). Nothing
   --  where the model holds none so.
   procedure Room_For_Cache (Item : Session; Upto : Natural);

   --  Read back whatever the device wrote that the host's copy has not
   --  got. Declared here because a session giving its block back must
   --  settle before the block goes; said where it is written, below.
   procedure Settle_Cache (Item : in out Session; Settled : out Boolean);

   --  The packed caches' layout, for the two precisions that pack: a row
   --  of Width elements takes Row_Bytes of the bytes and Blocks_Of scales,
   --  and an element -- numbered over the whole cache, a row after a row
   --  -- sits at Byte_Of, in the low half of its byte for an even offset
   --  in the row and the high half for an odd one where the cache is
   --  nibbles, with its scale at Scale_Of.
   Block : constant Element_Count := K.Nibble_Block;

   function Row_Bytes
     (Held : Cache_Precision; Width : Element_Count) return B.Byte_Count
   is (if Held in Fourth | Transformed_Fourth
       then B.Byte_Count ((Width + 1) / 2)
       else B.Byte_Count (Width));

   function Blocks_Of
     (Held : Cache_Precision; Width : Element_Count) return Element_Count
   is (if Held in Fourth | Transformed_Fourth
       then (Width + Block - 1) / Block else 1);

   function Byte_Of
     (Held : Cache_Precision; Element, Width : Element_Count) return B.Byte_Count
   is (if Held in Fourth | Transformed_Fourth
       then B.Byte_Count (Element / Width) * Row_Bytes (Held, Width)
            + B.Byte_Count ((Element mod Width) / 2)
       else B.Byte_Count (Element));

   function Scale_Of
     (Held : Cache_Precision; Element, Width : Element_Count) return Element_Count
   is (if Held in Fourth | Transformed_Fourth
       then (Element / Width) * Blocks_Of (Held, Width)
            + (Element mod Width) / Block
       else Element / Width);

   --  How a packed session's block is laid out in the device's cache, in
   --  words of four bytes from the block's base: the keys' bytes, the
   --  values' bytes, the key scales and the value scales, each a whole
   --  number of words along.
   type Packed_Block is record
      Key_Words       : Element_Count := 0;
      Value_Words     : Element_Count := 0;

      --  Where each region begins, in words from the block's base: the
      --  keys at nought, the values after the keys' words -- which are
      --  not the values' where the two sides are stored differently --
      --  and the scales after both.
      Values_At       : Element_Count := 0;
      Key_Scales_At   : Element_Count := 0;
      Value_Scales_At : Element_Count := 0;
      Span            : Element_Count := 0;
   end record;

   --  The most positions any layer holds.
   function Widest_Cells (Cells : Cell_Counts) return Element_Count is
      Most : Element_Count := 0;
   begin
      for Held of Cells loop
         Most := Element_Count'Max (Most, Held);
      end loop;
      return Most;
   end Widest_Cells;

   function Packed_Layout (Item : Session) return Packed_Block is
      Key_Words : constant Element_Count :=
        (if Item.Byte_Keys = null then 0
         else (Element_Count (Item.Byte_Keys.all'Length) + 3) / 4);
      Value_Words : constant Element_Count :=
        (if Item.Byte_Values = null then 0
         else (Element_Count (Item.Byte_Values.all'Length) + 3) / 4);
      Key_Scales : constant Element_Count :=
        (if Item.Key_Scales = null then 0 else Item.Key_Scales.all'Length);
      Value_Scales : constant Element_Count :=
        (if Item.Value_Scales = null then 0 else Item.Value_Scales.all'Length);

      --  And room enough that one layer's rows unpack into the block's
      --  own half-precision copy for the matrix attention. The copy is
      --  as many halves as the block is words; a layer's rows in halves
      --  are a fraction of a block that holds every layer's in bytes or
      --  nibbles, so they fit where the model has four layers or more in
      --  bytes and eight in nibbles, and a shallower model's block is
      --  padded out to the deepest layer's rows -- a fraction of a layer
      --  the model has not got, on a model small enough not to mind. The
      --  unpacking counts against this span before it asks.
      Halves : constant Element_Count :=
        (if Item.Owner = null or else Item.Cells = null then 0
         else Element_Count
                ((Key_Row_Width (Item.Owner.Settings) + Value_Row_Width (Item.Owner.Settings)))
              * Widest_Cells (Item.Cells.all));
   begin
      return (Key_Words       => Key_Words,
              Value_Words     => Value_Words,
              Values_At       => Key_Words,
              Key_Scales_At   => Key_Words + Value_Words,
              Value_Scales_At => Key_Words + Value_Words + Key_Scales,
              Span            =>
                Element_Count'Max
                  (Key_Words + Value_Words + Key_Scales + Value_Scales,
                   Halves));
   end Packed_Layout;

   --  How a packed session's page is laid out, in words of four bytes from
   --  the page's base -- the region-major page the paged packed kernels
   --  read. It is Packed_Layout at one page's worth of positions rather
   --  than the whole block, and it holds no half-precision copy: the copy
   --  a packed session unpacks into is the block's front, nobody's while
   --  the block is packed, and a page keeps only its four regions -- the
   --  keys' bytes, the values' bytes, the key scales and the value scales,
   --  each a whole number of words along, a position's row at its place
   --  inside the region. The keys and the values may hold different
   --  storages, so each region is sized by its own.
   function Packed_Page_Layout (Item : Session) return Packed_Block is
      KV_Width : constant Element_Count :=
        Element_Count (Key_Row_Width (Item.Owner.Settings));
      V_Width  : constant Element_Count :=
        Element_Count (Value_Row_Width (Item.Owner.Settings));
      Rows : constant Element_Count := Element_Count (Page_Positions);

      Key_Words : constant Element_Count :=
        (Rows * Element_Count (Row_Bytes (Item.Held, KV_Width)) + 3) / 4;
      Value_Words : constant Element_Count :=
        (Rows * Element_Count (Row_Bytes (Item.Held_Values, V_Width)) + 3) / 4;
      Key_Scales : constant Element_Count :=
        Rows * Blocks_Of (Item.Held, KV_Width);
      Value_Scales : constant Element_Count :=
        Rows * Blocks_Of (Item.Held_Values, V_Width);
   begin
      return (Key_Words       => Key_Words,
              Value_Words     => Value_Words,
              Values_At       => Key_Words,
              Key_Scales_At   => Key_Words + Value_Words,
              Value_Scales_At => Key_Words + Value_Words + Key_Scales,
              Span            =>
                Key_Words + Value_Words + Key_Scales + Value_Scales);
   end Packed_Page_Layout;

   --  Whether a session's storage is one the device's whole layer keeps:
   --  exact, packed, or a paged session's halves, whose device copy is
   --  the exact cache's.
   function Device_Held (Item : Session) return Boolean
   is (Item.Held in Exact | Eighth | Fourth | Float_Eighth
                    | Transformed_Fourth
       or else (Item.Paged and then Item.Held = Halved));

   --  How wide a session's block is, in elements: the exact cache's keys
   --  and values, or the packed cache's words.
   function Block_Span_Of (Item : Session) return Element_Count
   is (if Item.Inkling_Device_Extra > 0 then Packed_Layout (Item).Span + Item.Inkling_Device_Extra
       elsif Item.Held = Exact
       then (if Item.Keys = null or else Item.Values = null then 0
             elsif Item.Values_In_Keys then Item.Keys.all'Length
             else Item.Keys.all'Length + Item.Values.all'Length)
       elsif Item.Held in Eighth | Fourth | Float_Eighth | Transformed_Fourth
       then Packed_Layout (Item).Span
       else 0);

   --  How far into a session's block a half of an element is read, in
   --  elements from the block's base.
   --
   --  An exact session's block has a half of every element of it: the
   --  step that places a position writes both, and the matrix attention
   --  reads the halves. A packed session's block has no copy of itself --
   --  its keys and values are bytes or nibbles already -- and what it
   --  uses the copy for is the room a layer's rows unpack into for that
   --  same instruction, which is at the block's front and a fraction of
   --  it. A cache dealt to packed sessions used to keep two bytes for
   --  every element of every block, for elements no kernel would read a
   --  half of.
   function Copy_Span_Of (Item : Session) return Element_Count
   is (if Item.Inkling_Device_Extra > 0 then 0
       elsif Item.Held = Exact then Block_Span_Of (Item)
       elsif Item.Held in Eighth | Fourth | Float_Eighth | Transformed_Fourth
       then Element_Count
              ((Key_Row_Width (Item.Owner.Settings) + Value_Row_Width (Item.Owner.Settings)))
            * (if Item.Cells = null then 0 else Widest_Cells (Item.Cells.all))
       else 0);

   ------------------
   -- Context_Room --
   ------------------

   -----------------
   -- Device_Room --
   -----------------

   procedure Device_Room
     (Item  : Session;
      Why   : out Device_Limit;
      Asked : out Interfaces.Unsigned_64;
      Kept  : out Interfaces.Unsigned_64)
   is
      use type Model_Runner.Backend.Backend_Kind;
   begin
      Why := Device_Takes_All;
      Asked := 0;
      Kept := 0;

      if Item.Owner = null
        or else Item.Owner.Able.Kind /= Model_Runner.Backend.Backend_Device
      then
         return;
      end if;

      --  A model without an attention layer -- Mamba, Mamba2, RWKV6 -- has
      --  no heads for the device to keep room for; its head width is its
      --  model width, which said it attended on the processor when it
      --  attends nowhere.
      if (for all Index in 0 .. Item.Owner.Settings.Layers - 1 =>
            Linear (Item.Owner.Settings, Index))
      then
         return;
      end if;

      declare
         Settings : Configuration renames Item.Owner.Settings;

         Head_Size  : constant Natural := Settings.Head_Size;
         Value_Size : constant Natural := Settings.Value_Size;

         Room : constant Natural :=
           Model_Runner.Backend.Device.Attention_Head_Room;

         --  Where the model learned no sinks the device keeps only the
         --  half-precision copy -- two bytes an element, not the cache
         --  proper's four -- and past what one buffer holds it keeps the
         --  copy in two, so what a buffer must hold is a half, not the
         --  whole. The cache proper is on the host and bounded there.
         --  Counting the copy, and a half of it where it splits, is what
         --  lets a sinkless model attend on the device at a context the
         --  cache proper would not fit; the reserve is the real guard on
         --  each buffer.
         Sinkless : constant Boolean :=
           Sink_Footprint (Item.Owner.Settings) = 0;

         Bound : constant Interfaces.Unsigned_64 :=
           Model_Runner.Backend.Device.Cache_Bound;

         Copy_Bytes : constant Interfaces.Unsigned_64 :=
           Interfaces.Unsigned_64
             (Block_Span_Of (Item)
              + Element_Count (Model_Runner.Backend.Device.Table_Room)) * 2;

         Wanted : constant Interfaces.Unsigned_64 :=
           (if not Sinkless
            then Model_Runner.Backend.Device.Cache_Bytes_For
                   (Block_Span_Of (Item)
                    + Element_Count (Model_Runner.Backend.Device.Table_Room)
                    + Sink_Footprint (Item.Owner.Settings))
            elsif Bound > 0 and then Copy_Bytes > Bound
            then (Copy_Bytes + 1) / 2
            else Copy_Bytes);
      begin
         --  A head wider than the room a kernel keeps is attended on the
         --  processor whatever the cache holds, so it is asked first and
         --  the rest is not asked at all.
         if Room > 0
           and then (Head_Size > Room or else Value_Size > Room)
           and then not (Settings.Latent_Attention
                         and then Model_Runner.Backend.Device.Attends_Latent_Heads
                                    (Head_Size, Value_Size, Settings.Group_Size))
           and then not (Settings.Kind = Gemma4
                         and then Model_Runner.Backend.Device.Attends_Latent_Heads
                                    (Head_Size, Value_Size, Settings.Heads))
         then
            Why := Heads_Past_Room;
            Asked := Interfaces.Unsigned_64 (Natural'Max (Head_Size, Value_Size));
            Kept := Interfaces.Unsigned_64 (Room);
            return;
         end if;

         --  Then the packed kernel's own rule, for a session that packs.
         if Item.Held in Eighth | Fourth | Float_Eighth | Transformed_Fourth
           and then not Model_Runner.Backend.Device.Attends_Packed_Heads
                          (Head_Size, Value_Size)
         then
            Why := Packed_Heads_Unread;
            Asked := Interfaces.Unsigned_64 (Head_Size);
            Kept := Interfaces.Unsigned_64 (Value_Size);
            return;
         end if;

         --  Then the size rather than the shape.
         if Bound > 0 and then Wanted > Bound then
            Why := Context_Past_Bound;
            Asked := Wanted;
            Kept := Bound;
            return;
         end if;

         --  And last, the one that is neither: every block held by
         --  another session.
         --  Said only of a session that holds none itself, and true only
         --  of this moment -- a block given back is a block this session
         --  may have.
         if Item.Seat < 0
           and then Blocks_Held = Model_Runner.Backend.Device.Block_Limit
         then
            Why := Blocks_All_Held;
            Asked := Interfaces.Unsigned_64 (Blocks_Held);
            Kept := Interfaces.Unsigned_64
                      (Model_Runner.Backend.Device.Block_Limit);
         end if;
      end;
   end Device_Room;

   --  Write what the host holds of a session's cache into the block at
   --  Base, and only where it has committed something: a session with
   --  nothing committed has nothing to preserve, and a block it is taking
   --  for the first time was zeroed when the buffer was made.
   --
   --  A layer at a time, and only the cells it has written. The whole
   --  array in two writes was the shape of the cache rather than the shape
   --  of what is in it: a session of a 2,048-token context that has said
   --  twelve tokens holds twelve cells of every layer and forty-six
   --  megabytes of room for them, and the rest of it is the zeros the
   --  block already has. A layer holds its cells from the lowest position
   --  it still has, which a window slides forward, so what is written is
   --  that run.
   --
   --  Said where a session takes a block and where one it holds is moved,
   --  which is the same writing to the same end.
   --
   --  @param Item The session.
   --  @param Base Where its block begins, in elements.
   --  @param Written True when everything went.
   procedure Write_Block
     (Item : Session_Access; Base : Element_Count; Written : out Boolean) is
   begin
      Written := True;

      if Item.Committed = 0 then
         return;
      end if;

      if Item.Held = Exact then
         declare
            Settings : Configuration renames Item.Owner.Settings;

            KV_Width : constant Element_Count :=
              Element_Count (Key_Row_Width (Settings));
            V_Width  : constant Element_Count :=
              Element_Count (Value_Row_Width (Settings));

            Layers : constant Natural :=
              (if Item.Cells = null then 0 else Item.Cells.all'Length);
         begin
            for Layer in 0 .. Layers - 1 loop
               declare
                  Held : constant Element_Count :=
                    Element_Count'Min
                      (Item.Cells.all (Layer),
                       Cell_Of (Item.all, Layer,
                                Element_Count (Item.Committed)));
               begin
                  if Written and then Held > 0 then
                     Model_Runner.Backend.Device.Put_Cache
                       (Base + Keys_At (Item.all, Layer),
                        Item.Keys.all
                          (Keys_At (Item.all, Layer)
                           .. Keys_At (Item.all, Layer)
                              + Held * KV_Width - 1),
                        Written);
                  end if;

                  --  Values in the keys' rows went with them.
                  if Written and then Held > 0
                    and then not Item.Values_In_Keys
                  then
                     Model_Runner.Backend.Device.Put_Cache
                       (Base + Item.Keys.all'Length
                        + Values_At (Item.all, Layer),
                        Item.Values.all
                          (Values_At (Item.all, Layer)
                           .. Values_At (Item.all, Layer)
                              + Held * V_Width - 1),
                        Written);
                  end if;
               end;
            end loop;
         end;
      else
         --  A packed session's block: its bytes as they are, and its
         --  scales as floats, each where Packed_Block says.
         declare
            Laid : constant Packed_Block := Packed_Layout (Item.all);
         begin
            Model_Runner.Backend.Device.Put_Cache_Bytes
              (Interfaces.Unsigned_64 (Base) * 4, Item.Byte_Keys.all,
               Written);
            if Written then
               Model_Runner.Backend.Device.Put_Cache_Bytes
                 (Interfaces.Unsigned_64 (Base + Laid.Values_At) * 4,
                  Item.Byte_Values.all, Written);
            end if;
            if Written then
               Model_Runner.Backend.Device.Put_Cache
                 (Base + Laid.Key_Scales_At, Item.Key_Scales.all, Written);
            end if;
            if Written then
               Model_Runner.Backend.Device.Put_Cache
                 (Base + Laid.Value_Scales_At, Item.Value_Scales.all,
                  Written);
            end if;
         end;
      end if;
   end Write_Block;

   --  The first place in the buffer a block of Span elements fits: from
   --  the front, past every block held that overlaps, until nothing does.
   function First_Block_Gap (Span : Element_Count) return Element_Count is
      Base : Element_Count := 0;
   begin
      loop
         declare
            Moved : Boolean := False;
         begin
            for Which in Block_Holder'Range loop
               declare
                  Other : constant Session_Access := Block_Holder (Which);
               begin
                  if Other /= null
                    and then Base < Other.Cache_Base
                                    + Block_Span_Of (Other.all)
                    and then Other.Cache_Base < Base + Span
                  then
                     Base :=
                       (Other.Cache_Base + Block_Span_Of (Other.all)
                        + Block_Alignment - 1)
                       / Block_Alignment * Block_Alignment;
                     Moved := True;
                  end if;
               end;
            end loop;
            exit when not Moved;
         end;
      end loop;

      return Base;
   end First_Block_Gap;

   --  How many layers hold cells of a session's cache, which is how many
   --  runs of keys and values a move of its block has at most.
   function Block_Layers (Item : Session) return Natural
   is (if Item.Cells = null then 0 else Item.Cells.all'Length);

   --  Which stretches of a session's block hold anything, counted from
   --  the block's base: the cells each layer has written, keys and values
   --  apart, for an exact session; the whole of a packed one, whose bytes
   --  and scales are laid out as the host lays its own and whose unused
   --  room is a fraction of what an exact block's is.
   --
   --  @param Item The session.
   --  @param Runs Receives them.
   --  @param Last How many were written.
   procedure Held_Runs
     (Item : Session_Access;
      Runs : out Model_Runner.Backend.Device.Block_Runs;
      Last : out Natural) is
   begin
      Last := 0;

      if Item.Held /= Exact or else Item.Committed = 0 then
         Last := 1;
         Runs (1) := (At_Value => 0, Count => Block_Span_Of (Item.all));
         return;
      end if;

      declare
         Settings : Configuration renames Item.Owner.Settings;

         KV_Width : constant Element_Count :=
           Element_Count (Key_Row_Width (Settings));
         V_Width  : constant Element_Count :=
           Element_Count (Value_Row_Width (Settings));
      begin
         for Layer in 0 .. Block_Layers (Item.all) - 1 loop
            declare
               Held : constant Element_Count :=
                 Element_Count'Min
                   (Item.Cells.all (Layer),
                    Cell_Of (Item.all, Layer,
                             Element_Count (Item.Committed)));
            begin
               if Held > 0 then
                  Last := Last + 1;
                  Runs (Last) :=
                    (At_Value => Keys_At (Item.all, Layer),
                     Count    => Held * KV_Width);

                  --  Values in the keys' rows move with them.
                  if not Item.Values_In_Keys then
                     Last := Last + 1;
                     Runs (Last) :=
                       (At_Value =>
                          Item.Keys.all'Length + Values_At (Item.all, Layer),
                        Count    => Held * V_Width);
                  end if;
               end if;
            end;
         end loop;
      end;

      --  A session that has committed something but holds no cell of any
      --  layer -- a window that has slid past everything -- moves nothing.
      if Last = 0 then
         Last := 1;
         Runs (1) := (At_Value => 0, Count => 0);
      end if;
   end Held_Runs;

   --  Move blocks to the front until one of Span fits below where the
   --  buffer has already been dealt to, or until nothing is left to move.
   --
   --  Blocks are the size of the sessions in them and are given back in
   --  whatever order those sessions close, so a block given up between two
   --  others leaves a gap a larger block cannot use. Without this the
   --  buffer grew at the end for every one of those and shrank only when
   --  the last block went.
   --
   --  A block moved is the session's cache written again where it now is --
   --  what a session turned out of a block pays anyway -- so the blocks are
   --  moved in order from the front and the walk stops at the first one
   --  that makes the room. Moving every block would settle and rewrite
   --  sixteen caches to seat one session.
   --
   --  @param Span What the asking session needs room for.
   --  @param Ok False where a block could not be settled or written, in
   --    which case it is still where the host's copy says it is.
   procedure Compact_Blocks (Span : Element_Count; Ok : out Boolean) is
      Place : Element_Count := 0;
   begin
      Ok := True;

      --  In order of where they sit, which is the order that packs them.
      loop
         declare
            Next  : Session_Access := null;
            Where : Element_Count := 0;
         begin
            --  The lowest block not yet packed.
            for Which in Block_Holder'Range loop
               declare
                  Other : constant Session_Access := Block_Holder (Which);
               begin
                  if Other /= null and then Other.Cache_Base >= Place
                    and then (Next = null or else Other.Cache_Base < Where)
                  then
                     Next  := Other;
                     Where := Other.Cache_Base;
                  end if;
               end;
            end loop;

            exit when Next = null;

            if Where > Place then
               --  Moved where it lies. The host's copy is not read and
               --  not written: what the device holds of that session --
               --  including the positions it owes the host's copy, which
               --  had to be read back before the block could be written
               --  from the host -- goes down with the block.
               --
               --  And only the cells the session has written, a layer at
               --  a time, as the write from the host was: the rest of a
               --  block is the zeros it was made with, and at a long
               --  context that is most of it.
               declare
                  Went : Boolean;
                  Runs : Model_Runner.Backend.Device.Block_Runs
                           (1 .. 2 * Block_Layers (Next.all) + 1);
                  Last : Natural := 0;
               begin
                  Held_Runs (Next, Runs, Last);

                  Model_Runner.Backend.Device.Move_Cache
                    (From   => Where,
                     Into   => Place,
                     Runs   => Runs (1 .. Last),
                     Halves => Next.Held = Exact,
                     Ok     => Went);

                  if not Went then
                     Ok := False;
                     return;
                  end if;
               end;

               Next.Cache_Base := Place;

               Model_Runner.Backend.Device.Note_Moved;
            end if;

            Place :=
              (Place + Block_Span_Of (Next.all) + Block_Alignment - 1)
              / Block_Alignment * Block_Alignment;

            --  Enough moved: the asking session fits in what the packing
            --  has opened up, and the rest may stay where they are.
            exit when First_Block_Gap (Span) + Span <= Block_Taken;
         end;
      end loop;

      --  What the table sits past, which packing may have brought down.
      Block_Taken := 0;

      for Which in Block_Holder'Range loop
         if Block_Holder (Which) /= null then
            Block_Taken :=
              Element_Count'Max
                (Block_Taken,
                 Block_Holder (Which).Cache_Base
                 + Block_Span_Of (Block_Holder (Which).all));
         end if;
      end loop;
   end Compact_Blocks;

   procedure Take_Block (Item : Session_Access; Ok : out Boolean)
   is separate;

   ----------------
   -- Take_Pages --
   ----------------

   --  Write a layer's committed keys and values into the pages it holds,
   --  a page at a time: the host copy carried into a session's pages when
   --  it is given them, as Write_Block does for a block. Position P of the
   --  layer sits at cell P - Origin, in page (cell / Page_Positions) at
   --  (cell mod Page_Positions) inside it, the keys at the page's front
   --  and the values a run of keys in. From the position From on, where
   --  the pages hold the ones before it already.
   --  A run of a session's host keys or values into the device's cache
   --  and back, in whichever storage the host keeps them: binary32 as it
   --  is, or halves through binary32, which the device takes and gives
   --  in. A paged session asking for halves keeps them so on the host.
   function Page_Value_Base (Item : Session; Layer : Natural) return Element_Count;

   procedure Put_Host_Rows
     (Item   : Session;
      Where  : Element_Count;
      From   : Element_Count;
      Count  : Element_Count;
      Keys   : Boolean;
      Ok     : out Boolean) is
   begin
      if Item.Held = Halved then
         --  Straight from the host's halves where the device keeps the
         --  rows as halves alone, which a paged session's are.
         Model_Runner.Backend.Device.Put_Cache_Halves
           (Where,
            (if Keys then Item.Half_Keys.all (From .. From + Count - 1)
             else Item.Half_Values.all (From .. From + Count - 1)),
            Ok);
         if Ok then
            return;
         end if;

         declare
            Rows : Real_Array (0 .. Count - 1);
         begin
            for Index in Rows'Range loop
               Rows (Index) :=
                 N.To_Real
                   ((if Keys then Item.Half_Keys.all (From + Index)
                     else Item.Half_Values.all (From + Index)));
            end loop;
            Model_Runner.Backend.Device.Put_Cache (Where, Rows, Ok);
         end;
      elsif Keys then
         Model_Runner.Backend.Device.Put_Cache
           (Where, Item.Keys.all (From .. From + Count - 1), Ok);
      else
         Model_Runner.Backend.Device.Put_Cache
           (Where, Item.Values.all (From .. From + Count - 1), Ok);
      end if;
   end Put_Host_Rows;

   procedure Get_Host_Rows
     (Item   : in out Session;
      Where  : Element_Count;
      Into   : Element_Count;
      Count  : Element_Count;
      Keys   : Boolean;
      Ok     : out Boolean) is
   begin
      if Item.Held = Halved then
         if Keys then
            Model_Runner.Backend.Device.Get_Cache_Halves
              (Where, Item.Half_Keys.all (Into .. Into + Count - 1), Ok);
         else
            Model_Runner.Backend.Device.Get_Cache_Halves
              (Where, Item.Half_Values.all (Into .. Into + Count - 1), Ok);
         end if;
         if Ok then
            return;
         end if;

         declare
            Rows : Real_Array (0 .. Count - 1);
         begin
            Model_Runner.Backend.Device.Get_Cache (Where, Rows, Ok);
            if Ok then
               if Keys then
                  Model_Runner.Kernels.To_Halves
                    (Rows, Item.Half_Keys.all (Into .. Into + Count - 1));
               else
                  Model_Runner.Kernels.To_Halves
                    (Rows, Item.Half_Values.all (Into .. Into + Count - 1));
               end if;
            end if;
         end;
      elsif Keys then
         Model_Runner.Backend.Device.Get_Cache
           (Where, Item.Keys.all (Into .. Into + Count - 1), Ok);
      else
         Model_Runner.Backend.Device.Get_Cache
           (Where, Item.Values.all (Into .. Into + Count - 1), Ok);
      end if;
   end Get_Host_Rows;

   procedure Write_Pages_Layer
     (Item     : Session;
      Layer    : Natural;
      KV_Width : Element_Count;
      V_Width  : Element_Count;
      Upto     : Element_Count;
      Written  : out Boolean;
      From     : Element_Count := 0)
   is
      Cells : constant Element_Count := Cell_Of (Item, Layer, Upto);
      Start : constant Element_Count := Cell_Of (Item, Layer, From);
      First : constant Element_Count := Item.Page_First.all (Layer);

      Keys_Base : constant Element_Count := Keys_At (Item, Layer);
      Vals_Base : constant Element_Count := Values_At (Item, Layer);

      Packed : constant Boolean :=
        not Item.Values_In_Keys
        and then Packs_Values (Item.Owner.Settings, Layer, Item.Held, Item.Paged);
      Packed_At : constant Element_Count :=
        (if Packed then Page_Value_Base (Item, Layer) else 0);
      Packed_Width : constant Element_Count :=
        Element_Count
          (KV_Heads_Of (Item.Owner.Settings, Cache_Layer (Item.Owner.Settings, Layer))
           * Value_Of (Item.Owner.Settings, Cache_Layer (Item.Owner.Settings, Layer)));
   begin
      Written := True;

      --  A layer that holds no cell of the committed range -- a window
      --  layer whose origin has caught up with the position it is asked
      --  about -- writes nothing rather than counting from cell minus one.
      if Cells <= Start then
         return;
      end if;

      for Page in Natural (Start) / Page_Positions
                  .. Natural (Cells - 1) / Page_Positions
      loop
         declare
            Front : constant Element_Count :=
              Element_Count (Page) * Element_Count (Page_Positions);
            Low   : constant Element_Count := Element_Count'Max (Front, Start);
            Into  : constant Element_Count := Low - Front;
            Span  : constant Element_Count :=
              Element_Count'Min (Front + Element_Count (Page_Positions), Cells)
              - Low;
            Base  : constant Element_Count :=
              Item.Pages.all (Natural (First) + Page);
         begin
            Put_Host_Rows
              (Item, Base + Into * KV_Width, Keys_Base + Low * KV_Width,
               Span * KV_Width, Keys => True, Ok => Written);

            --  Packed (Packs_Values): each position's values past its
            --  keys in its own row, written over what the run of keys put
            --  there, so after it.
            if Written and then Packed then
               for Row in 0 .. Span - 1 loop
                  Put_Host_Rows
                    (Item,
                     Base + (Into + Row) * KV_Width + Packed_At,
                     Vals_Base + (Low + Row) * V_Width, Packed_Width,
                     Keys => False, Ok => Written);
                  exit when not Written;
               end loop;
            elsif Written and then not Item.Values_In_Keys then
               Put_Host_Rows
                 (Item,
                  Base + Element_Count (Page_Positions) * KV_Width
                  + Into * V_Width,
                  Vals_Base + Low * V_Width, Span * V_Width,
                  Keys => False, Ok => Written);
            end if;

            exit when not Written;
         end;
      end loop;
   end Write_Pages_Layer;

   --  Read a layer's cells [From, From + Span) back out of the pages they
   --  are scattered through, into the host's contiguous copy: what
   --  Settle_Cache does for a block by reading from its base, done a page
   --  at a time because a paged layer's positions are not one run on the
   --  device. A cell's page is From / Page_Positions and its place inside
   --  it the remainder; a run of cells that crosses a page boundary is
   --  read as the two pages it lies in.
   procedure Read_Pages_Layer
     (Item     : in out Session;
      Layer    : Natural;
      KV_Width : Element_Count;
      V_Width  : Element_Count;
      From     : Element_Count;
      Span     : Element_Count;
      Read     : out Boolean)
   is
      First : constant Element_Count := Item.Page_First.all (Layer);

      Keys_Base : constant Element_Count := Keys_At (Item, Layer);
      Vals_Base : constant Element_Count := Values_At (Item, Layer);

      P : constant Element_Count := Element_Count (Page_Positions);

      Packed : constant Boolean :=
        not Item.Values_In_Keys
        and then Packs_Values (Item.Owner.Settings, Layer, Item.Held, Item.Paged);
      Packed_At : constant Element_Count :=
        (if Packed then Page_Value_Base (Item, Layer) else 0);
      Packed_Width : constant Element_Count :=
        Element_Count
          (KV_Heads_Of (Item.Owner.Settings, Cache_Layer (Item.Owner.Settings, Layer))
           * Value_Of (Item.Owner.Settings, Cache_Layer (Item.Owner.Settings, Layer)));
   begin
      Read := True;

      --  Nothing owed is nothing to read, and counting to From plus span
      --  less one would go below zero.
      if Span = 0 then
         return;
      end if;

      for Page in Natural (From / P) .. Natural ((From + Span - 1) / P) loop
         declare
            Low   : constant Element_Count := Element_Count (Page) * P;
            Lo    : constant Element_Count := Element_Count'Max (Low, From);
            Hi    : constant Element_Count :=
              Element_Count'Min (Low + P, From + Span);
            Count : constant Element_Count := Hi - Lo;
            Base  : constant Element_Count :=
              Item.Pages.all (Natural (First) + Page);
         begin
            Get_Host_Rows
              (Item, Base + (Lo - Low) * KV_Width,
               Keys_Base + Lo * KV_Width, Count * KV_Width,
               Keys => True, Ok => Read);

            --  Packed: each position's values out of its key row. The run
            --  of keys above put them past the keys in the host's rows of
            --  keys too, where nothing reads.
            if Read and then Packed then
               for Row in 0 .. Count - 1 loop
                  Get_Host_Rows
                    (Item, Base + (Lo - Low + Row) * KV_Width + Packed_At,
                     Vals_Base + (Lo + Row) * V_Width, Packed_Width,
                     Keys => False, Ok => Read);
                  exit when not Read;
               end loop;
            elsif Read and then not Item.Values_In_Keys then
               Get_Host_Rows
                 (Item, Base + P * KV_Width + (Lo - Low) * V_Width,
                  Vals_Base + Lo * V_Width, Count * V_Width,
                  Keys => False, Ok => Read);
            end if;

            exit when not Read;
         end;
      end loop;
   end Read_Pages_Layer;

   --  Write a packed layer's committed rows into the pages it holds, the
   --  packed analog of Write_Pages_Layer: a page holds Page_Positions rows
   --  of packed keys and values and their scales, region by region, and the
   --  host keeps the same bytes and scales -- the block's read back, or
   --  packed on the host -- laid contiguously a layer at a time. A page's
   --  rows are a contiguous run of the host's, since the page begins on a
   --  page boundary; the byte and scale offsets are Byte_Of and Scale_Of,
   --  as Read_Back_Packed has them for a block.
   procedure Write_Packed_Pages_Layer
     (Item     : Session;
      Layer    : Natural;
      KV_Width : Element_Count;
      V_Width  : Element_Count;
      Upto     : Element_Count;
      Written  : out Boolean)
   is
      Cells  : constant Element_Count := Cell_Of (Item, Layer, Upto);
      First  : constant Element_Count := Item.Page_First.all (Layer);
      Held   : constant Cache_Precision := Item.Held;
      V_Held : constant Cache_Precision := Item.Held_Values;
      PL     : constant Packed_Block := Packed_Page_Layout (Item);
      K_El   : constant Element_Count := Keys_At (Item, Layer);
      V_El   : constant Element_Count := Values_At (Item, Layer);
      K_Row  : constant B.Byte_Count := Row_Bytes (Held, KV_Width);
      V_Row  : constant B.Byte_Count := Row_Bytes (V_Held, V_Width);
      K_Blk  : constant Element_Count := Blocks_Of (Held, KV_Width);
      V_Blk  : constant Element_Count := Blocks_Of (V_Held, V_Width);
   begin
      Written := True;
      if Cells = 0 then
         return;
      end if;

      for Page in 0 .. Natural (Cells - 1) / Page_Positions loop
         declare
            Low  : constant Element_Count :=
              Element_Count (Page) * Element_Count (Page_Positions);
            Span : constant Element_Count :=
              Element_Count'Min (Element_Count (Page_Positions), Cells - Low);
            Base : constant Element_Count :=
              Item.Pages.all (Natural (First) + Page);
            K_By : constant B.Byte_Count :=
              Byte_Of (Held, K_El + Low * KV_Width, KV_Width);
            V_By : constant B.Byte_Count :=
              Byte_Of (V_Held, V_El + Low * V_Width, V_Width);
            K_Sc : constant Element_Count :=
              Scale_Of (Held, K_El + Low * KV_Width, KV_Width);
            V_Sc : constant Element_Count :=
              Scale_Of (V_Held, V_El + Low * V_Width, V_Width);
         begin
            Model_Runner.Backend.Device.Put_Cache_Bytes
              (Interfaces.Unsigned_64 (Base) * 4,
               Item.Byte_Keys.all
                 (K_By .. K_By + B.Byte_Count (Span) * K_Row - 1),
               Written);
            if Written then
               Model_Runner.Backend.Device.Put_Cache_Bytes
                 (Interfaces.Unsigned_64 (Base + PL.Values_At) * 4,
                  Item.Byte_Values.all
                    (V_By .. V_By + B.Byte_Count (Span) * V_Row - 1),
                  Written);
            end if;
            if Written then
               Model_Runner.Backend.Device.Put_Cache
                 (Base + PL.Key_Scales_At,
                  Item.Key_Scales.all (K_Sc .. K_Sc + Span * K_Blk - 1),
                  Written);
            end if;
            if Written then
               Model_Runner.Backend.Device.Put_Cache
                 (Base + PL.Value_Scales_At,
                  Item.Value_Scales.all (V_Sc .. V_Sc + Span * V_Blk - 1),
                  Written);
            end if;

            exit when not Written;
         end;
      end loop;
   end Write_Packed_Pages_Layer;

   --  Read a packed layer's cells [From, From + Span) back out of their
   --  pages into the host's packed copy, the packed analog of
   --  Read_Pages_Layer: a run that crosses a page boundary is read as the
   --  pages it lies in, and a page's own run at the offset inside it.
   procedure Read_Packed_Pages_Layer
     (Item     : in out Session;
      Layer    : Natural;
      KV_Width : Element_Count;
      V_Width  : Element_Count;
      From     : Element_Count;
      Span     : Element_Count;
      Read     : out Boolean)
   is
      First  : constant Element_Count := Item.Page_First.all (Layer);
      Held   : constant Cache_Precision := Item.Held;
      V_Held : constant Cache_Precision := Item.Held_Values;
      PL     : constant Packed_Block := Packed_Page_Layout (Item);
      K_El   : constant Element_Count := Keys_At (Item, Layer);
      V_El   : constant Element_Count := Values_At (Item, Layer);
      K_Row  : constant B.Byte_Count := Row_Bytes (Held, KV_Width);
      V_Row  : constant B.Byte_Count := Row_Bytes (V_Held, V_Width);
      K_Blk  : constant Element_Count := Blocks_Of (Held, KV_Width);
      V_Blk  : constant Element_Count := Blocks_Of (V_Held, V_Width);
      P      : constant Element_Count := Element_Count (Page_Positions);
   begin
      Read := True;
      if Span = 0 then
         return;
      end if;

      for Page in Natural (From / P) .. Natural ((From + Span - 1) / P) loop
         declare
            Low   : constant Element_Count := Element_Count (Page) * P;
            Lo    : constant Element_Count := Element_Count'Max (Low, From);
            Hi    : constant Element_Count :=
              Element_Count'Min (Low + P, From + Span);
            Count : constant Element_Count := Hi - Lo;
            Base  : constant Element_Count :=
              Item.Pages.all (Natural (First) + Page);
            In_K  : constant B.Byte_Count := B.Byte_Count (Lo - Low) * K_Row;
            In_V  : constant B.Byte_Count := B.Byte_Count (Lo - Low) * V_Row;
            K_By  : constant B.Byte_Count :=
              Byte_Of (Held, K_El + Lo * KV_Width, KV_Width);
            V_By  : constant B.Byte_Count :=
              Byte_Of (V_Held, V_El + Lo * V_Width, V_Width);
            K_Sc  : constant Element_Count :=
              Scale_Of (Held, K_El + Lo * KV_Width, KV_Width);
            V_Sc  : constant Element_Count :=
              Scale_Of (V_Held, V_El + Lo * V_Width, V_Width);
         begin
            Model_Runner.Backend.Device.Get_Cache_Bytes
              (Interfaces.Unsigned_64 (Base) * 4 + Interfaces.Unsigned_64 (In_K),
               Item.Byte_Keys.all
                 (K_By .. K_By + B.Byte_Count (Count) * K_Row - 1),
               Read);
            if Read then
               Model_Runner.Backend.Device.Get_Cache_Bytes
                 (Interfaces.Unsigned_64 (Base + PL.Values_At) * 4
                  + Interfaces.Unsigned_64 (In_V),
                  Item.Byte_Values.all
                    (V_By .. V_By + B.Byte_Count (Count) * V_Row - 1),
                  Read);
            end if;
            if Read then
               Model_Runner.Backend.Device.Get_Cache
                 (Base + PL.Key_Scales_At + (Lo - Low) * K_Blk,
                  Item.Key_Scales.all (K_Sc .. K_Sc + Count * K_Blk - 1),
                  Read);
            end if;
            if Read then
               Model_Runner.Backend.Device.Get_Cache
                 (Base + PL.Value_Scales_At + (Lo - Low) * V_Blk,
                  Item.Value_Scales.all (V_Sc .. V_Sc + Count * V_Blk - 1),
                  Read);
            end if;

            exit when not Read;
         end;
      end loop;
   end Read_Packed_Pages_Layer;

   --  A page of one layer, in elements: the positions it holds times a
   --  row of keys and a row of values.
   --  A position's keys and values in a page, as the kernels read it:
   --  the key and value rows at the widest layer, which is KV_Heads by the
   --  head widths everywhere but Gemma4. There it is not: Gemma 4 26B
   --  counts eight key-value heads (its windowed layers') and 512-wide
   --  heads (its global layers'), and a page sized by their product held
   --  8,192 elements a position where the kernels read 4,096 -- half of
   --  every page empty, and three of its layers on the processor at 8k.
   function Page_Row (Item : Session) return Element_Count
   is (Element_Count
         (Key_Row_Width (Item.Owner.Settings)
          + (if Item.Values_In_Keys then 0
             else Value_Row_Width (Item.Owner.Settings))));

   --  The elements one page of a layer holds: its positions' keys and
   --  values, or their rows of keys alone where the values are packed in
   --  them (Packs_Values), or a packed cache's regions.
   function Page_Want (Item : Session; Layer : Natural) return Element_Count
   is (if Item.Held in Eighth | Fourth | Float_Eighth | Transformed_Fourth
       then Packed_Page_Layout (Item).Span
       elsif not Item.Values_In_Keys
         and then Packs_Values (Item.Owner.Settings, Layer, Item.Held, Item.Paged)
       then Element_Count (Page_Positions)
            * Element_Count (Key_Row_Width (Item.Owner.Settings))
       else Element_Count (Page_Positions) * Page_Row (Item));

   --  And the slots it takes: as many as it fills, one at the least.
   function Page_Units (Item : Session; Layer : Natural) return Natural
   is (if Page_Elements = 0 then 1
       else Natural
              (Element_Count'Max
                 (1, (Page_Want (Item, Layer) + Page_Elements - 1)
                     / Page_Elements)));

   --  Give every page a session holds back to the pool: its slots freed,
   --  the count of pages in use brought down, and where the buffer has been
   --  dealt recomputed to the pages that are left. Not cleared: a slot
   --  taken again is written over. What a session closing and a session
   --  turned out both do, so that the pool's count -- Page_Owner,
   --  Pages_In_Use, Pages_Taken kept in step -- is dealt with in one place
   --  and cannot drift between the two.
   procedure Release_Session_Pages (Item : Session_Access) is
   begin
      if Item.Page_Count = null or else Page_Elements = 0 then
         return;
      end if;

      --  Only the pages the session was dealt, which its Page_Count says a
      --  layer at a time -- not every entry of Pages, most of which a
      --  session that filled a fraction of its context never took.
      for Layer in Item.Page_Count.all'Range loop
         for Page in 0 .. Natural (Item.Page_Count.all (Layer)) - 1 loop
            declare
               First_Slot : constant Natural :=
                 Base_Slot
                   (Item.Pages.all
                      (Natural (Item.Page_First.all (Layer)) + Page));
            begin
               --  Every slot the page takes (Page_Units).
               for Slot in First_Slot .. First_Slot + Page_Units (Item.all, Layer) - 1 loop
                  if Slot in Page_Owner'Range
                    and then Page_Owner (Slot) = Item
                  then
                     Page_Owner (Slot) := null;
                     if Pages_In_Use > 0 then
                        Pages_In_Use := Pages_In_Use - 1;
                     end if;
                  end if;
               end loop;
            end;
         end loop;
      end loop;

      Item.Page_Count.all := [others => 0];
      Item.Paged_In := False;
      Item.Paged_Upto := 0;
      Item.Next_Device_Upto := 0;

      --  Taken again, the pages are written whole from the host's copy.
      Item.Device_Behind := Natural'Last;

      Item.Second_From := Natural'Last;

      Pages_Taken := 0;
      Pages_Taken_Second := 0;
      Pages_Sinks_At := 0;
      Pages_Sink_Room := 0;
      Pages_Expand_At := 0;
      Pages_Expand_Room := 0;
      for Slot in Page_Owner'Range loop
         if Page_Owner (Slot) /= null then
            if Slot < Page_Cap then
               Pages_Taken :=
                 Element_Count'Max
                   (Pages_Taken, Slot_Base (Slot) + Page_Elements);
            else
               Pages_Taken_Second :=
                 Element_Count'Max
                   (Pages_Taken_Second,
                    Slot_Base (Slot) + Page_Elements - Second_Copy);
            end if;
         end if;
      end loop;
   end Release_Session_Pages;

   --  Turn a paged session out: its host copy settled, then its pages
   --  given back.
   --
   --  What turning a paged session out costs: its scattered pages read into
   --  the host's copy -- which, the session mirroring, is already there --
   --  and then let go, so the slots are free for the session that asked.
   --  The session come back re-takes pages and writes its committed cache
   --  into them, a layer at a time, as it did the first time. A settle that
   --  cannot finish leaves the pages where they are, so nothing is lost.
   --  How many pages a layer holds once its cells reach Upto: the cells a
   --  position at index Upto sits at, rounded up to the page, and never
   --  more than the layer's whole context. A window layer holds fewer
   --  than a layer that keeps everything.
   function Pages_Wanted
     (Item : Session; Layer : Natural; Upto : Element_Count)
      return Element_Count
   is
      Cells : constant Element_Count :=
        Element_Count'Min
          (Cell_Of (Item, Layer, Upto) + 1,
           (if Item.Cells = null then 0 else Item.Cells.all (Layer)));
   begin
      return
        (Cells + Element_Count (Page_Positions) - 1)
        / Element_Count (Page_Positions);
   end Pages_Wanted;

   --  Give a paged session the pages it needs to hold positions up to Upto,
   --  taking each at the first free slot -- and no more, so a session holds
   --  as many pages as it has filled rather than as many as its context
   --  could hold. A block is taken once and is a session's whole context; a
   --  page is taken here the first time a position reaches it.
   --
   --  Called every layer with the highest position this pass will write.
   --  The pages a layer already holds are left where they are; only the
   --  ones a new position has just reached are dealt, at the front, past
   --  every slot held. What was committed before -- a session evicted and
   --  come back -- is written into the pages it is given again.
   procedure Take_Pages
     (Item         : Session_Access;
      Upto         : Element_Count;
      Ok           : out Boolean;
      Write_Tables : Boolean := True;
      Expand       : Element_Count := 0)
   is separate;

   -------------------
   -- Reserve_Ahead --
   -------------------

   procedure Reserve_Ahead (Item : in out Session; Upto : Natural) is
      Dealt : Boolean;
   begin
      if Upto = 0 or else Upto >= Capacity (Item) then
         return;
      end if;
      Take_Pages (Item'Unchecked_Access, Element_Count (Upto), Dealt);
      pragma Unreferenced (Dealt);
   end Reserve_Ahead;

   --  Where a page's values begin inside it: after its positions' keys,
   --  or past the first key's rotated slice where they are the keys' rows.
   --  Or, a layer whose values are packed into its key rows
   --  (Packs_Values), past the layer's own keys in each row.
   function Page_Value_Base (Item : Session; Layer : Natural) return Element_Count
   is (if Item.Values_In_Keys
       then Element_Count (Item.Owner.Settings.Head_Size
                           - Item.Owner.Settings.Value_Size)
       elsif Packs_Values (Item.Owner.Settings, Layer, Item.Held, Item.Paged)
       then Element_Count
              (KV_Heads_Of (Item.Owner.Settings,
                            Cache_Layer (Item.Owner.Settings, Layer))
               * Head_Of (Item.Owner.Settings,
                          Cache_Layer (Item.Owner.Settings, Layer)))
       else Element_Count (Page_Positions)
            * Element_Count (Key_Row_Width (Item.Owner.Settings)));

   --  And from one position's values to the next's in a page: a row of
   --  keys where they are packed into the key rows.
   function Page_Value_Stride (Item : Session; Layer : Natural) return Element_Count
   is (if not Item.Values_In_Keys
         and then Packs_Values (Item.Owner.Settings, Layer, Item.Held, Item.Paged)
       then Element_Count (Key_Row_Width (Item.Owner.Settings))
       else Value_Stride (Item));

   ------------------
   -- Holds_Block --
   ------------------

   --  A session's seat is set to minus one wherever its block is taken
   --  away -- at its close, and where another session turns it out -- so
   --  holding one is holding a number.
   function Holds_Block (Item : Session) return Boolean
   is (Item.Seat >= 0);

   function Holds_Pages (Item : Session) return Boolean
   is (Item.Paged_In);

   function Holds_Seat (Item : Session) return Boolean
   is (Item.State_Seated);

   -----------------
   -- Blocks_Held --
   -----------------

   function Blocks_Held return Natural is
      Held : Natural := 0;
   begin
      for Which in Block_Holder'Range loop
         if Block_Holder (Which) /= null then
            Held := Held + 1;
         end if;
      end loop;

      return Held;
   end Blocks_Held;

   function Pages_Held return Natural is
      Held : Natural := 0;
   begin
      for Slot in Page_Owner'Range loop
         if Page_Owner (Slot) /= null then
            Held := Held + 1;
         end if;
      end loop;

      return Held;
   end Pages_Held;

   procedure Set_Page_Size (Positions : Positive) is
      Bits : Natural := 0;
      N    : Positive := Positions;
   begin
      --  Refused while any page is held: the pool serves one page size at
      --  a time, since a slot the owner array counts is that size and a
      --  base divides back to a slot by it. And refused for a size that is
      --  not a power of two of at least sixteen: the kernels read a page
      --  and a place inside it by a shift and a mask, and a tile of the
      --  matrix instruction, sixteen wide, must not straddle a page.
      if Pages_In_Use > 0 or else Positions < 16 then
         return;
      end if;

      while N > 1 and then N mod 2 = 0 loop
         N := N / 2;
         Bits := Bits + 1;
      end loop;

      if N /= 1 then
         return;
      end if;

      Page_Positions  := Positions;
      Page_Shift_Bits := Bits;

      --  The page's element count is worked out afresh from the new size
      --  when the next session takes its first page.
      Page_Elements := 0;
      Page_Units_Most := 1;
   end Set_Page_Size;

   function Seats_Held return Natural is
      Held : Natural := 0;
   begin
      for Seat in State_Seats'Range loop
         if State_Seats (Seat) /= null then
            Held := Held + 1;
         end if;
      end loop;

      return Held;
   end Seats_Held;

   --  Where a layer's sinks sit, in elements: after a block cache's
   --  table, or where a paged cache's reserve put them. Zero where the
   --  cache holds no block, or no paged reserve, yet.
   function Sinks_Room_At (Paged : Boolean) return Element_Count
   is (if Paged then Pages_Sinks_At
       elsif Block_Taken > 0
       then Block_Taken + Element_Count (Model_Runner.Backend.Device.Table_Room)
       else 0);

   --  How many elements of sinks the cache keeps for a session of either
   --  kind, as reserved.
   function Sink_Room_Held (Paged : Boolean) return Element_Count
   is (if Paged then Pages_Sink_Room else Held_Sink_Room);

   --  Whether a layer's sinks can go to the device: the layer has them and
   --  the cache holds a slot for them at this layer's place, which is the
   --  room past the table divided into one span of heads a layer. Before
   --  the session has reserved anything -- its first token, which asks
   --  this before it takes its block or pages -- the room it is asked of
   --  is what that take reserves, Own: the first layer of a session's first
   --  token attended on the host, and a paged session's never took the
   --  pages this would have had it reserve, so every layer of it did.
   --
   --  @param Sinks The layer's sinks, or null.
   --  @param Layer Which layer, so its slot falls after the earlier ones'.
   --  @param Paged Whether the session's cache is paged.
   --  @param Own What the session's take reserves for sinks: its model's
   --    Sink_Footprint.
   --  @return True where Sinks_Ready will put them once the cache is taken.
   function Sinks_Fit
     (Sinks : Model_Runner.Tensors.Real_Array_Access;
      Layer : Natural := 0;
      Paged : Boolean := False;
      Own   : Element_Count := 0) return Boolean
   is (Sinks = null
       or else (Element_Count (Layer) + 1) * Sinks.all'Length
               <= (if Sink_Room_Held (Paged) > 0 then Sink_Room_Held (Paged)
                   else Own));

   --  A layer's sinks put where the device's attention reads them, a head
   --  each after the round's table and a slot on from the layer before, and
   --  where they went: what the attention step is told as Sinks_At. Zero for
   --  a layer without them, which is every layer of every architecture but
   --  one; and zero where they could not be put, which sends the layer to
   --  the host. Put every time rather than once, because every session of
   --  the model puts the same numbers and a copy of a few hundred bytes into
   --  a standing mapping is nothing beside the layer.
   --
   --  @param Sinks The layer's sinks, or null.
   --  @param Layer Which layer, so its slot falls after the earlier ones'.
   --  @param Paged Whether the session's cache is paged.
   --  @return Where they begin, in elements, or zero.
   function Sinks_Ready
     (Sinks : Model_Runner.Tensors.Real_Array_Access;
      Layer : Natural := 0;
      Paged : Boolean := False) return Natural
   is
      --  A slot a layer, so a token that chains its layers into one
      --  submission does not have every layer's sinks land on the last
      --  layer's: Put_Cache writes the mapping as the command buffer is
      --  built, before the device runs any of it, so a shared slot would
      --  hold whichever layer was written last by the time any attention
      --  read it. The layers past what the room holds go to the host.
      Span  : constant Element_Count :=
        (if Sinks = null then 0 else Sinks.all'Length);
      Where : constant Element_Count :=
        Sinks_Room_At (Paged) + Element_Count (Layer) * Span;
      Ok    : Boolean;
   begin
      --  The room as reserved, not as it will be: this is asked once the
      --  block or the pages are taken.
      if Sinks = null or else Sinks_Room_At (Paged) = 0
        or else (Element_Count (Layer) + 1) * Span > Sink_Room_Held (Paged)
      then
         return 0;
      end if;

      Model_Runner.Backend.Device.Put_Cache (Where, Sinks.all, Ok);
      return (if Ok then Natural (Where) else 0);
   end Sinks_Ready;

   --  Where a session's cache begins in the device's buffer.
   --  Where a session's block begins, in elements: where it was placed
   --  when it took one.
   function Block_Base (Item : Session) return Element_Count
   is (if Item.Seat < 0 then 0 else Item.Cache_Base);

   --  A layer's rows of a packed session, read back out of the device's
   --  block into the host's copy: the bytes the device packed and their
   --  scales, which are the same bytes the host would have packed. What
   --  Settle_Cache and the end of a token or a batch do for an exact
   --  session by reading floats.
   --
   --  @param Item Session whose block it is.
   --  @param Slot Where the first row begins, in elements of the host's
   --    flat keys.
   --  @param V_Slot The same for the values.
   --  @param Span How many rows, one after the other.
   --  @param KV_Width How wide a row of keys is.
   --  @param V_Width How wide a row of values is.
   --  @param Read True when every read succeeded.
   procedure Read_Back_Packed
     (Item     : in out Session;
      Slot     : Element_Count;
      V_Slot   : Element_Count;
      Span     : Element_Count;
      KV_Width : Element_Count;
      V_Width  : Element_Count;
      Read     : out Boolean)
   is
      Base : constant Element_Count := Block_Base (Item);
      Laid : constant Packed_Block := Packed_Layout (Item);
      Held : constant Cache_Precision := Item.Held;
      V_Held : constant Cache_Precision := Item.Held_Values;
      K_At : constant B.Byte_Count := Byte_Of (Held, Slot, KV_Width);
      V_At : constant B.Byte_Count := Byte_Of (V_Held, V_Slot, V_Width);
      K_Scale : constant Element_Count := Scale_Of (Held, Slot, KV_Width);
      V_Scale : constant Element_Count := Scale_Of (V_Held, V_Slot, V_Width);
   begin
      Model_Runner.Backend.Device.Get_Cache_Bytes
        (Interfaces.Unsigned_64 (Base) * 4 + Interfaces.Unsigned_64 (K_At),
         Item.Byte_Keys.all
           (K_At .. K_At + B.Byte_Count (Span) * Row_Bytes (Held, KV_Width) - 1),
         Read);
      if Read then
         Model_Runner.Backend.Device.Get_Cache_Bytes
           (Interfaces.Unsigned_64 (Base + Laid.Values_At) * 4
            + Interfaces.Unsigned_64 (V_At),
            Item.Byte_Values.all
              (V_At .. V_At + B.Byte_Count (Span) * Row_Bytes (V_Held, V_Width) - 1),
            Read);
      end if;
      if Read then
         Model_Runner.Backend.Device.Get_Cache
           (Base + Laid.Key_Scales_At + K_Scale,
            Item.Key_Scales.all
              (K_Scale .. K_Scale + Span * Blocks_Of (Held, KV_Width) - 1),
            Read);
      end if;
      if Read then
         Model_Runner.Backend.Device.Get_Cache
           (Base + Laid.Value_Scales_At + V_Scale,
            Item.Value_Scales.all
              (V_Scale .. V_Scale + Span * Blocks_Of (V_Held, V_Width) - 1),
            Read);
      end if;
   end Read_Back_Packed;

   --  Give the host's copy of the cache the positions the device wrote.
   --
   --  A device that computed a layer wrote its keys and values into its own
   --  block and nothing else. The host keeps a copy because three things
   --  read it -- attention on the processor, saving a context, and rolling
   --  one -- and none of those is what a run ordinarily does, so the copy is
   --  brought up to date when one of them is about to happen rather than at
   --  the end of every call.
   --
   --  What that is worth is the whole of the difference between reading a
   --  1419-token prompt on the device in 1.000 seconds and in 0.705: two
   --  reads a layer, twenty-two layers, sixty-four megabytes and a wait on
   --  each, for bytes nothing was going to look at.
   --
   --  @param Item Session whose copy may be behind.
   --  @param Settled True where the copy is up to date after this, whether
   --    because nothing was owed or because every owed position was read
   --    back; false where a read failed and the copy is still behind, which
   --    is what tells a caller about to give the block or the pages up not
   --    to -- the device still holds what the host did not get.
   procedure Settle_Cache (Item : in out Session; Settled : out Boolean) is
   begin
      Settled := True;

      if Item.Owed_Count = 0 then
         return;
      end if;

      --  Cleared first. A read that fails leaves the copy as wrong as it
      --  was and asking again would fail the same way; what a caller sees
      --  is the refusal the reader itself reports.
      declare
         Source : constant access Model'Class := Item.Owner;

         Settings : constant Configuration := Source.Settings;

         KV_Width : constant Element_Count :=
           Element_Count (Key_Row_Width (Settings));
         V_Width  : constant Element_Count :=
           Element_Count (Value_Row_Width (Settings));

         Owed  : constant Element_Count := Element_Count (Item.Owed_Count);
         First : constant Element_Count := Element_Count (Item.Owed_At);

         Read : Boolean := True;
      begin
         Item.Owed_Count := 0;

         for Index in Source.Layers.all'Range loop
            --  A linear layer keeps a state rather than keys and values,
            --  and its ring comes home by its own road; a layer reading
            --  another's cache keeps none.
            if Linear (Settings, Natural (Index))
              or else Cache_Layer (Settings, Natural (Index)) /= Natural (Index)
            then
               goto Next_Layer;
            end if;

            declare
               Layer_Keys : constant Element_Count :=
                 Keys_At (Item, Natural (Index));

               Layer_Vals : constant Element_Count :=
                 Values_At (Item, Natural (Index));

               --  The owed positions this layer still holds. A slide
               --  settles first, except a paged layer's, which turns its
               --  pages over and lets the oldest go owed or not: those
               --  are nobody's to read any more, and the rest are where
               --  the pages kept them.
               Low  : constant Element_Count :=
                 (if Item.Origin = null then First
                  else Element_Count'Max
                         (First, Item.Origin.all (Natural (Index))));
               Span : constant Element_Count :=
                 Element_Count'Max (0, First + Owed - Low);

               --  Where they sit in this layer: at their cells, which on
               --  a layer that has slid are not their numbers.
               Cell : constant Element_Count :=
                 Cell_Of (Item, Natural (Index), Low);

               Base : constant Element_Count := Layer_Keys + Cell * KV_Width;
               V_At : constant Element_Count := Layer_Vals + Cell * V_Width;
            begin
               if Span = 0 then
                  null;
               elsif Item.Paged and then Item.Held in Exact | Halved then
                  --  Out of the pages the layer's positions are scattered
                  --  through, a page at a time, into the host's contiguous
                  --  copy: the same positions the block reads back, found
                  --  through the page table rather than at a block's base.
                  Read_Pages_Layer
                    (Item, Natural (Index), KV_Width, V_Width,
                     Cell, Span, Read);
               elsif Item.Paged then
                  --  The packed pages read back into the host's bytes and
                  --  scales, the packed analog.
                  Read_Packed_Pages_Layer
                    (Item, Natural (Index), KV_Width, V_Width,
                     Cell, Span, Read);
               elsif Item.Held in Eighth | Fourth | Float_Eighth
                                     | Transformed_Fourth
               then
                  Read_Back_Packed
                    (Item, Base, V_At, Span, KV_Width, V_Width, Read);
               else
                  Model_Runner.Backend.Device.Get_Cache
                    (Block_Base (Item) + Base,
                     Item.Keys.all (Base .. Base + Span * KV_Width - 1), Read);

                  if Read and then not Item.Values_In_Keys then
                     Model_Runner.Backend.Device.Get_Cache
                       (Block_Base (Item) + Item.Keys.all'Length + V_At,
                        Item.Values.all (V_At .. V_At + Span * V_Width - 1),
                        Read);
                  end if;
               end if;

               exit when not Read;
            end;

            <<Next_Layer>>
         end loop;

         Settled := Read;
      end;
   end Settle_Cache;

   --  Put one position's keys and values where a device can read them.
   --
   --  Said by both evaluators, because a model must attend the same way
   --  whichever reads it: one that computes attention one way while
   --  generating and another while a draft's proposals are checked says two
   --  different things, and the suite says so.
   --
   --  A device that has no room is not a failure. Resident comes back False
   --  and everything is done on the processor as before, which is a slower
   --  run rather than a refused one.
   --
   --  @param Item Session whose cache this is.
   --  @param At_Key Where this position's keys go among the keys.
   --  @param Key_Row The keys, rotated.
   --  @param At_Value Where its values go among the values.
   --  @param Value_Row The values.
   --  @param Resident True when both reached the device.
   procedure Put_Position
     (Item      : Session_Access;
      At_Key    : Element_Count;
      Key_Row   : Real_Array;
      At_Value  : Element_Count;
      Value_Row : Real_Array;
      Resident  : out Boolean)
   is
      use type Model_Runner.Backend.Backend_Kind;
   begin
      Resident := False;

      if Item = null
        or else Item.Owner.Able.Kind /= Model_Runner.Backend.Backend_Device
        or else Item.Held /= Exact
      then
         return;
      end if;

      --  Said every position and done once: the block is asked for and,
      --  where it is already this session's, granted without a copy.
      Take_Block (Item, Resident);

      if not Resident then
         return;
      end if;

      declare
         Base : constant Element_Count := Block_Base (Item.all);
      begin
         Model_Runner.Backend.Device.Put_Cache
           (Base + At_Key, Key_Row, Resident);

         if Resident and then not Item.Values_In_Keys then
            --  The values follow the keys in the device's copy, which is one
            --  buffer because attention wants four arrays and the pipeline
            --  layout carries three.
            Model_Runner.Backend.Device.Put_Cache
              (Base + Item.Keys.all'Length + At_Value, Value_Row, Resident);
         end if;
      end;
   end Put_Position;

   --  A packed position's rows into the device's copy: the row's bytes and
   --  its scales, for the keys at Slot and the values at V_Slot, where the
   --  host has just packed them. What Put_Position is for the exact cache.
   --
   --  @param Item Session whose cache this is.
   --  @param Slot The keys' first element, numbered over the cache.
   --  @param V_Slot The values' first element.
   --  @param KV_Width Elements a row of keys.
   --  @param V_Width Elements a row of values.
   --  @param Resident True when the rows reached the device.
   procedure Put_Packed_Position
     (Item     : Session_Access;
      Slot     : Element_Count;
      V_Slot   : Element_Count;
      KV_Width : Element_Count;
      V_Width  : Element_Count;
      Resident : out Boolean)
   is
      use type Model_Runner.Backend.Backend_Kind;
   begin
      Resident := False;

      if Item = null
        or else Item.Owner.Able.Kind /= Model_Runner.Backend.Backend_Device
        or else Item.Held not in Eighth | Fourth | Float_Eighth
                                     | Transformed_Fourth
      then
         return;
      end if;

      Take_Block (Item, Resident);
      if not Resident then
         return;
      end if;

      declare
         Base : constant Element_Count := Block_Base (Item.all);
         Laid : constant Packed_Block := Packed_Layout (Item.all);
         Held : constant Cache_Precision := Item.Held;
         V_Held : constant Cache_Precision := Item.Held_Values;
         K_At : constant B.Byte_Count := Byte_Of (Held, Slot, KV_Width);
         V_At : constant B.Byte_Count := Byte_Of (V_Held, V_Slot, V_Width);
         K_Scale : constant Element_Count := Scale_Of (Held, Slot, KV_Width);
         V_Scale : constant Element_Count := Scale_Of (V_Held, V_Slot, V_Width);
      begin
         Model_Runner.Backend.Device.Put_Cache_Bytes
           (Interfaces.Unsigned_64 (Base) * 4 + Interfaces.Unsigned_64 (K_At),
            Item.Byte_Keys.all (K_At .. K_At + Row_Bytes (Held, KV_Width) - 1),
            Resident);
         if Resident then
            Model_Runner.Backend.Device.Put_Cache_Bytes
              (Interfaces.Unsigned_64 (Base + Laid.Values_At) * 4
               + Interfaces.Unsigned_64 (V_At),
               Item.Byte_Values.all (V_At .. V_At + Row_Bytes (V_Held, V_Width) - 1),
               Resident);
         end if;
         if Resident then
            Model_Runner.Backend.Device.Put_Cache
              (Base + Laid.Key_Scales_At + K_Scale,
               Item.Key_Scales.all
                 (K_Scale .. K_Scale + Blocks_Of (Held, KV_Width) - 1),
               Resident);
         end if;
         if Resident then
            Model_Runner.Backend.Device.Put_Cache
              (Base + Laid.Value_Scales_At + V_Scale,
               Item.Value_Scales.all
                 (V_Scale .. V_Scale + Blocks_Of (V_Held, V_Width) - 1),
               Resident);
         end if;
      end;
   end Put_Packed_Position;

   --  How many elements a session's exact keys are, which is where its
   --  exact values begin on the device -- and nought for a packed session,
   --  which holds no exact rows and whose values the packed kernel finds
   --  through Packed_Shape.
   --
   --  @param Item Session to ask.
   --  @return The keys' element count, or zero.
   function Exact_Keys (Item : Session) return Element_Count
   is (if Item.Keys = null then 0 else Item.Keys.all'Length);

   --  Where a session's exact values begin on the device, before a layer's
   --  own place (Values_At): past the keys, or at their front where the
   --  values are the keys' rows.
   function Values_Front (Item : Session) return Element_Count
   is (if Item.Values_In_Keys then 0 else Exact_Keys (Item));

   function Device_Codec_Of
     (Held : Cache_Precision) return Model_Runner.Backend.Device.Cache_Codec
   is (case Held is
         when Float_Eighth => Model_Runner.Backend.Device.OCP_E4M3_Cache,
         when Transformed_Fourth =>
           Model_Runner.Backend.Device.Transformed_Four_Bit_Cache,
         when others => Model_Runner.Backend.Device.Scaled_Integer_Cache);

   --  A packed session's block on the device, for this layer's rows: the
   --  rows' bases in bytes and the scales' in floats, each from where the
   --  layer's rows begin, and how many bits an element each side holds.
   --  What the packed kernel is told, whether it is called alone or as a
   --  step of a layer's sequence. Not_Packed for a session that is not.
   --
   --  @param Item Session whose block it is.
   --  @param K_Base Where this layer's keys begin, in elements of a row.
   --  @param V_Base Where this layer's values begin.
   --  @param KV_Width How far apart one position's keys are from the next.
   --  @param V_Width How far apart one position's values are from the next.
   --  @param Seated True for a round, whose rows each add their own
   --    block out of the table: the bases are then the layer's offsets
   --    alone, and this session's block is not in them.
   --  @return The block as the kernel reads it.
   function Packed_Shape
     (Item     : Session;
      K_Base   : Element_Count;
      V_Base   : Element_Count;
      KV_Width : Element_Count;
      V_Width  : Element_Count;
      Seated   : Boolean := False;
      Paged    : Boolean := False)
      return Model_Runner.Backend.Device.Packed_Cache
   is
      Base : constant Element_Count := (if Seated then 0 else Block_Base (Item));
      Laid : constant Packed_Block :=
        (if Paged then Packed_Page_Layout (Item) else Packed_Layout (Item));
   begin
      if Item.Held not in Eighth | Fourth | Float_Eighth
                               | Transformed_Fourth
      then
         return Model_Runner.Backend.Device.Not_Packed;
      end if;

      --  A cache in pages: the bytes and scales are a region's offset
      --  inside a page, and the attention adds the position's page and its
      --  place inside it. No block base, and no per-position offset -- the
      --  positions the batch attends are numbered from nought, and each
      --  reads its own page.
      if Paged then
         return
           (K_Codec  => Device_Codec_Of (Item.Held),
            V_Codec  => Device_Codec_Of (Item.Held_Values),
            K_Bits   =>
              (if Item.Held in Fourth | Transformed_Fourth then 4
               elsif Item.Held = Float_Eighth
               then Model_Runner.Backend.Device.E4M3_Cache_Code else 8),
            V_Bits   =>
              (if Item.Held_Values = Fourth then 4
               elsif Item.Held_Values = Float_Eighth
               then Model_Runner.Backend.Device.E4M3_Cache_Code else 8),
            K_Bytes  => 0,
            V_Bytes  => Interfaces.Unsigned_64 (Laid.Values_At) * 4,
            KS_At    => Natural (Laid.Key_Scales_At),
            VS_At    => Natural (Laid.Value_Scales_At),
            K_Blocks => Natural (Blocks_Of (Item.Held, KV_Width)),
            V_Blocks => Natural (Blocks_Of (Item.Held_Values, V_Width)));
      end if;

      return
        (K_Codec  => Device_Codec_Of (Item.Held),
         V_Codec  => Device_Codec_Of (Item.Held_Values),
         K_Bits   =>
           (if Item.Held in Fourth | Transformed_Fourth then 4
            elsif Item.Held = Float_Eighth
            then Model_Runner.Backend.Device.E4M3_Cache_Code else 8),
         V_Bits   =>
           (if Item.Held_Values = Fourth then 4
            elsif Item.Held_Values = Float_Eighth
            then Model_Runner.Backend.Device.E4M3_Cache_Code else 8),
         K_Bytes  => Interfaces.Unsigned_64 (Base) * 4
                     + Interfaces.Unsigned_64
                         (Byte_Of (Item.Held, K_Base, KV_Width)),
         V_Bytes  => Interfaces.Unsigned_64 (Base + Laid.Values_At) * 4
                     + Interfaces.Unsigned_64
                         (Byte_Of (Item.Held_Values, V_Base, V_Width)),
         KS_At    => Natural (Base + Laid.Key_Scales_At
                              + Scale_Of (Item.Held, K_Base, KV_Width)),
         VS_At    => Natural (Base + Laid.Value_Scales_At
                              + Scale_Of (Item.Held_Values, V_Base, V_Width)),
         K_Blocks => Natural (Blocks_Of (Item.Held, KV_Width)),
         V_Blocks => Natural (Blocks_Of (Item.Held_Values, V_Width)));
   end Packed_Shape;

   --  How a whole layer packs its keys, or its values, into a packed
   --  session's block on the device: the storage's bits, the bytes a row
   --  takes, where the first written row's bytes and scales go, and the
   --  scales a row has. Not_Packing for a session that is not packed.
   --
   --  @param Item Session whose block it is.
   --  @param Slot Where the first written row begins, in elements of the
   --    host's flat keys or values.
   --  @param Width How wide a row is.
   --  @param Keys True for the keys, False for the values.
   --  @param Seated True for a round, whose rows each add their own
   --    block and their own cell out of the table: Slot is then the
   --    layer's first row, and this session's block is not in it.
   --  @return The packing, as the placing step is told it.
   function Packing_Of
     (Item   : Session;
      Slot   : Element_Count;
      Width  : Element_Count;
      Keys   : Boolean;
      Seated : Boolean := False;
      Paged  : Boolean := False)
      return Model_Runner.Backend.Device.Packing_Shape
   is
      Base : constant Element_Count := (if Seated then 0 else Block_Base (Item));
      Laid : constant Packed_Block :=
        (if Paged then Packed_Page_Layout (Item) else Packed_Layout (Item));
      Held : constant Cache_Precision :=
        (if Keys then Item.Held else Item.Held_Values);
   begin
      if Item.Held not in Eighth | Fourth | Float_Eighth
                               | Transformed_Fourth
      then
         return Model_Runner.Backend.Device.Not_Packing;
      end if;

      --  A cache in pages: At_Byte and At_Scale are the region's offset in
      --  a page, and the pack step adds the position's page and its place.
      --  No block base, and no Slot -- First_Position and the shift place
      --  the row.
      if Paged then
         return
           (Codec     => Device_Codec_Of (Held),
            Bits      =>
              (if Held in Fourth | Transformed_Fourth then 4
               elsif Held = Float_Eighth
               then Model_Runner.Backend.Device.E4M3_Cache_Code else 8),
            Row_Bytes => Natural (Row_Bytes (Held, Width)),
            At_Byte   => Interfaces.Unsigned_64
                           (if Keys then 0 else Laid.Values_At) * 4,
            At_Scale  => Natural (if Keys then Laid.Key_Scales_At
                                  else Laid.Value_Scales_At),
            Blocks    => Natural (Blocks_Of (Held, Width)));
      end if;

      return
        (Codec     => Device_Codec_Of (Held),
         Bits      =>
           (if Held in Fourth | Transformed_Fourth then 4
            elsif Held = Float_Eighth
            then Model_Runner.Backend.Device.E4M3_Cache_Code else 8),
         Row_Bytes => Natural (Row_Bytes (Held, Width)),
         At_Byte   => Interfaces.Unsigned_64
                        (Base + (if Keys then 0 else Laid.Values_At)) * 4
                      + Interfaces.Unsigned_64 (Byte_Of (Held, Slot, Width)),
         At_Scale  => Natural (Base
                               + (if Keys then Laid.Key_Scales_At
                                  else Laid.Value_Scales_At)
                               + Scale_Of (Held, Slot, Width)),
         Blocks    => Natural (Blocks_Of (Held, Width)));
   end Packing_Of;

   --  The blends over the other two storages, named here ahead of the
   --  device fallback that reads whichever the session keeps; the bodies
   --  follow it.
   procedure Blend_Halved
     (Query      : Real_Array;
      Keys       : T.Half_Array;
      Values     : T.Half_Array;
      K_Base     : Element_Count;
      V_Base     : Element_Count;
      KV_Width   : Element_Count;
      V_Width    : Element_Count;
      Heads      : Element_Count;
      Head_Size  : Element_Count;
      Value_Size : Element_Count;
      Group_Size : Element_Count;
      First      : Element_Count;
      Last       : Element_Count;
      Scale      : Real;
      Cap        : Real;
      Max_Bias   : Real;
      Query_At   : Element_Count;

      --  One score a head that joins the softmax's denominator and takes
      --  none of the weight, or null for an architecture that states none.
      Sinks      : Model_Runner.Tensors.Real_Array_Access;

      --  The heads this call is to blend, and how far apart the rows of the
      --  score buffer are.
      --
      --  A head at a time was one buffer for all of them, which is right
      --  when one task walks the heads in order and wrong the moment two do
      --  it at once: the scores of a head are written, softmaxed and read
      --  back within its own iteration, so two heads sharing them is two
      --  heads answering with each other's arithmetic. A row apiece is what
      --  lets a share of the heads run beside another share.
      From_Head  : Element_Count;
      To_Head    : Element_Count;
      Score_Room : Element_Count;
      Scores     : in out Real_Array;
      Target     : out Real_Array;
      Ok         : out Boolean);

   procedure Blend_Eighth
     (Held       : Cache_Precision;
      V_Held     : Cache_Precision;
      Query      : Real_Array;
      Keys       : B.Byte_Array;
      Values     : B.Byte_Array;
      Key_Scales : Real_Array;
      Val_Scales : Real_Array;
      K_Base     : Element_Count;
      V_Base     : Element_Count;
      Rows       : Element_Count;
      KV_Width   : Element_Count;
      V_Width    : Element_Count;
      Heads      : Element_Count;
      Head_Size  : Element_Count;
      Value_Size : Element_Count;
      Group_Size : Element_Count;
      First      : Element_Count;
      Last       : Element_Count;
      Scale      : Real;
      Cap        : Real;
      Max_Bias   : Real;
      Query_At   : Element_Count;

      --  One score a head that joins the softmax's denominator and takes
      --  none of the weight, or null for an architecture that states none.
      Sinks      : Model_Runner.Tensors.Real_Array_Access;

      --  The heads this call is to blend, and how far apart the rows of the
      --  score buffer are.
      --
      --  A head at a time was one buffer for all of them, which is right
      --  when one task walks the heads in order and wrong the moment two do
      --  it at once: the scores of a head are written, softmaxed and read
      --  back within its own iteration, so two heads sharing them is two
      --  heads answering with each other's arithmetic. A row apiece is what
      --  lets a share of the heads run beside another share.
      From_Head  : Element_Count;
      To_Head    : Element_Count;
      Score_Room : Element_Count;
      Scores     : in out Real_Array;
      Target     : out Real_Array;
      Ok         : out Boolean);

   --  How a packed session's batch may attend through the matrix
   --  instruction: this layer's cells, from the first to the batch's
   --  last, unpacked into the half-precision copy where the exact copy
   --  of this block would have been -- nobody's while the block is
   --  packed -- and the attention pointed there. Not_Unpacked where the
   --  layer's rows in halves do not fit that room, which is half the
   --  block's bytes: a model of fewer than four layers in bytes, or eight
   --  in nibbles.
   --
   --  @param Item Session whose block it is.
   --  @param K_Base Where this layer's keys begin, in elements of the
   --    host's flat keys.
   --  @param V_Base The same for the values.
   --  @param KV_Width How wide a row of keys is.
   --  @param V_Width How wide a row of values is.
   --  @param Cells How many cells of the layer the batch reads, its own
   --    included.
   --  @return The unpacking, as the whole layer is told it.
   function Unpacking_Of
     (Item     : Session;
      K_Base   : Element_Count;
      V_Base   : Element_Count;
      KV_Width : Element_Count;
      V_Width  : Element_Count;
      Cells    : Element_Count;
      Paged    : Boolean := False)
      return Model_Runner.Backend.Device.Unpacking_Shape
   is
      Base : constant Element_Count := (if Paged then 0 else Block_Base (Item));
   begin
      if Item.Held not in Eighth | Fourth | Float_Eighth
                               | Transformed_Fourth
        or else Cells = 0
      then
         return Model_Runner.Backend.Device.Not_Unpacked;
      end if;

      --  A block's rows unpack into the room its own front holds, which is
      --  the block's bytes read as halves and a fraction of it; where they
      --  do not fit -- a shallow model's short block -- the layer stays
      --  packed and takes the row kernel. A paged session unpacks into the
      --  copy buffer instead, which the packed pages leave untouched, so
      --  the room is the whole of it and the check is not this one.
      if not Paged
        and then Cells * (KV_Width + V_Width) > Packed_Layout (Item).Span
      then
         return Model_Runner.Backend.Device.Not_Unpacked;
      end if;

      --  Paged: the keys and values are read out of their pages, a region's
      --  offset in a page, and laid one after another at the copy's front,
      --  where the matrix attention then reads them. A block reads from its
      --  own front.
      return
        (Keys   => Packing_Of (Item, K_Base, KV_Width, True, Paged => Paged),
         Values => Packing_Of (Item, V_Base, V_Width, False, Paged => Paged),
         Cells  => Natural (Cells),
         K_Base => Natural (Base),
         V_Base => Natural (Base + Cells * KV_Width));
   end Unpacking_Of;

   --  One position attending, on the device, to the cache it already holds.
   --
   --  The arguments the processor's own attention takes, in the same order,
   --  so that the two call sites read alike and a reader can see that they
   --  are asking for the same thing.
   --
   --  @param Item Session the position belongs to.
   --  @param Source Model, for the bound its architecture states.
   --  @param Query This position's queries.
   --  @param Heads How many heads.
   --  @param Head_Size How wide a query head is.
   --  @param Value_Size How wide a value head is.
   --  @param First First cached position that may be looked at.
   --  @param Last Last cached position that may be looked at.
   --  @param K_Base Where this layer's keys begin.
   --  @param V_Base Where this layer's values begin.
   --  @param KV_Width How far apart one position's keys are from the next.
   --  @param V_Width How far apart one position's values are from the next.
   --  @param Scale What a score is multiplied by.
   --  @param Target Receives the blend, one position after another.
   --  @param Usable False when the arithmetic went non-finite.
   --  @param Positions How many positions attend at once. One while
   --    generating; the whole batch while a prompt is evaluated.
   --  @param Window This layer's sliding window, or zero for none, which a
   --    batch needs because every position of it has its own first.
   procedure Attend_There
     (Item       : in out Session;
      Source     : Model'Class;
      Query      : Real_Array;
      Heads      : Element_Count;
      Head_Size  : Element_Count;
      Value_Size : Element_Count;
      First      : Element_Count;
      Last       : Element_Count;
      K_Base     : Element_Count;
      V_Base     : Element_Count;
      KV_Width   : Element_Count;
      V_Width    : Element_Count;
      Scale      : Real;
      Target     : out Real_Array;
      Usable     : out Boolean;
      Positions  : Element_Count := 1;
      Window     : Natural := 0;

      --  This layer's sinks, passed for the reason the window is: they
      --  belong to a layer and this procedure is told about one call
      --  rather than about a stack.
      Sinks      : Model_Runner.Tensors.Real_Array_Access := null)
   is
      --  What this model's attention is, asked of the model rather than
      --  passed in: a window is a property of a layer and changes down the
      --  stack, but whether a position may see what follows it is a
      --  property of the model and cannot differ between two calls about
      --  the same one.
      Causal : constant Boolean := Source.Settings.Causal;

      --  A head's worth of queries and of blend, which is how far apart one
      --  position of a batch is from the next in either array.
      Query_Span : constant Element_Count := Heads * Head_Size;
      Blend_Span : constant Element_Count := Heads * Value_Size;

      Took : Boolean;

      --  A settle that could not finish leaves the copy behind, which the
      --  read below then surfaces; nothing here can do better than that.
      Settled : Boolean;
   begin
      --  What the device wrote and the host was owed, before this reads it.
      Settle_Cache (Item, Settled);

      --  The device's attention has no sinks, so a layer with them is
      --  attended below, on the host, out of the same cache. It was asked
      --  regardless, and a mixture with sinks answered as if it had none:
      --  the fixture check said the sinks moved no logit.
      Took := False;

      if Sinks = null
        and then Item.Held in Eighth | Fourth | Float_Eighth
                              | Transformed_Fourth
      then
         --  Over the packed block: the rows' bases in bytes and the
         --  scales' in floats, each from where the layer's rows begin.
         declare
            Block : constant Model_Runner.Backend.Device.Packed_Cache :=
              Packed_Shape (Item, K_Base, V_Base, KV_Width, V_Width);
         begin
            Model_Runner.Backend.Device.Attend_Packed
              (Block.K_Bits, Block.V_Bits,
               Query, Natural (Heads), Natural (Head_Size), Natural (Value_Size),
               Source.Settings.Group_Size, Natural (First), Natural (Last),
               Block.K_Bytes, Block.V_Bytes,
               Natural (KV_Width), Natural (V_Width),
               Block.KS_At, Block.VS_At, Block.K_Blocks, Block.V_Blocks,
               Scale, Source.Settings.Attention_Cap, Target, Took,
               Positions => Natural (Positions), Window => Window,
               Causal => Causal, Max_Bias => Source.Settings.Max_Bias,
               K_Codec => Block.K_Codec, V_Codec => Block.V_Codec);
         end;
      elsif Sinks = null then
         Model_Runner.Backend.Device.Attend
           (Query, Natural (Heads), Natural (Head_Size), Natural (Value_Size),
            Source.Settings.Group_Size, Natural (First), Natural (Last),
            Block_Base (Item) + K_Base,
            Block_Base (Item) + Values_Front (Item) + V_Base,
            Natural (KV_Width), Natural (V_Width),
            Scale, Source.Settings.Attention_Cap, Target, Took,
            Positions => Natural (Positions), Window => Window,
            Causal => Causal, Max_Bias => Source.Settings.Max_Bias);
      end if;

      if Took then
         Usable := True;
         return;
      end if;

      --  A device that will not take it is not a wrong answer, only an
      --  absent one, and the processor has the same cache to read: the
      --  positions were written to both. Saying so here rather than at
      --  either call site keeps the two evaluators alike, and keeps a
      --  refusal from being reported as a tensor gone non-finite.
      Usable := True;

      for Slot in 0 .. Positions - 1 loop
         declare
            --  Position Slot of the batch looks to Last + Slot, and back to
            --  the window's start where there is one. The device works this
            --  out from the same two numbers, which is what makes the two
            --  paths comparable rather than merely similar.
            --
            --  Attending both ways, every position looks to Last itself:
            --  the text ends where the text ends, whichever position is
            --  asking.
            Ends  : constant Element_Count :=
              (if Causal then Last + Slot else Last);

            --  And where this slot's own query sits, which Ends is not for
            --  a model that reads both ways: there every slot shares Ends
            --  and only this differs between them.
            Asking : constant Element_Count :=
              (if Causal then Ends else Last - (Positions - 1) + Slot);
            Since : constant Element_Count :=
              (if Window = 0 then First
               elsif Ends + 1 > Element_Count (Window)
               then Ends + 1 - Element_Count (Window)
               else 0);

            Q_At : constant Element_Count := Slot * Query_Span;
            B_At : constant Element_Count := Slot * Blend_Span;

            Fine : Boolean;
         begin
            --  Out of whichever storage the session keeps: a packed
            --  session's bytes and scales, whose row scales begin a row
            --  a position from the layer's first row.
            if Item.Held in Eighth | Fourth | Float_Eighth
                              | Transformed_Fourth
            then
               Blend_Eighth
                 (Item.Held, Item.Held_Values,
                  Query (Query'First + Q_At .. Query'First + Q_At
                         + Query_Span - 1),
                  Item.Byte_Keys.all, Item.Byte_Values.all,
                  Item.Key_Scales.all, Item.Value_Scales.all,
                  K_Base, V_Base, K_Base / KV_Width, KV_Width, V_Width,
                  Heads, Head_Size, Value_Size,
                  Element_Count (Source.Settings.Group_Size),
                  Since, Ends, Scale, Source.Settings.Attention_Cap,
                  Source.Settings.Max_Bias, Asking, Sinks,
                  0, Heads - 1, Item.Score_Room, Item.Scores.all,
                  Target (Target'First + B_At .. Target'First + B_At
                          + Blend_Span - 1), Fine);
            elsif Item.Held = Halved then
               Blend_Halved
                 (Query (Query'First + Q_At .. Query'First + Q_At
                         + Query_Span - 1),
                  Item.Half_Keys.all, Item.Half_Values.all,
                  K_Base, V_Base, KV_Width, V_Width, Heads, Head_Size,
                  Value_Size, Element_Count (Source.Settings.Group_Size),
                  Since, Ends, Scale, Source.Settings.Attention_Cap,
                  Source.Settings.Max_Bias, Asking, Sinks,
                  0, Heads - 1, Item.Score_Room, Item.Scores.all,
                  Target (Target'First + B_At .. Target'First + B_At
                          + Blend_Span - 1), Fine);
            else
               Blend_Exact
                 (Query (Query'First + Q_At .. Query'First + Q_At
                         + Query_Span - 1),
                  Item.Keys.all, Item.Values.all,
                  K_Base, V_Base, KV_Width, V_Width, Heads, Head_Size,
                  Value_Size, Element_Count (Source.Settings.Group_Size),
                  Since, Ends, Scale, Source.Settings.Attention_Cap,
                  Source.Settings.Max_Bias, Asking, Sinks,
                  0, Heads - 1, Item.Score_Room, Item.Scores.all,
                  Target (Target'First + B_At .. Target'First + B_At
                          + Blend_Span - 1), Fine);
            end if;

            Usable := Usable and then Fine;
            exit when not Fine;
         end;
      end loop;
   end Attend_There;

   --  The same, over a cache held in half precision. Every element is
   --  widened where the exact one reads it; nothing else differs, and
   --  nothing here computes in half precision.
   --  One row of the cache, written as bytes with a scale of its own.
   --
   --  Symmetric around zero: the scale is the largest magnitude in the row
   --  divided by 127, so the largest element lands on the end of the range
   --  and zero stays zero. A row of zeros has no magnitude to scale by and
   --  keeps a scale of one, which reads back as the zeros it was.
   --
   --  The unit is a row rather than the whole cache because a row is what
   --  the evaluator writes at once and what it reads at once, and because
   --  one scale for a whole context would be set by whichever position had
   --  the largest key in it and would quantize every other position against
   --  that.
   --  One row of the cache rounded into its bytes and scales: a signed
   --  byte an element with the row's one scale, or a nibble an element
   --  with a scale a block of thirty-two -- the block's largest element,
   --  sign and all, over minus eight, and each element its share of that
   --  plus eight and a half cut to a whole number and held to fifteen,
   --  which is how the other runtime's four-bit cache rounds.
   procedure Pack_Row
     (Source : Real_Array;
      Into   : in out B.Byte_Array;
      Origin : Element_Count;
      Width  : Element_Count;
      Scales : in out Real_Array;
      Held   : Cache_Precision)
   is
      At_Byte  : constant B.Byte_Count := Byte_Of (Held, Origin, Width);
      At_Scale : constant Element_Count :=
        Scales'First + Scale_Of (Held, Origin, Width);
   begin
      if Held = Transformed_Fourth then
         declare
            Codes : Q4T.Byte_Array
              (0 .. Q4T.Code_Bytes (Element_Count (Source'Length)) - 1);
            Held_Scales : Real_Array
              (0 .. Q4T.Scale_Count (Element_Count (Source'Length)) - 1);
            Valid : Boolean;
         begin
            Q4T.Encode_Key (Source, Codes, Held_Scales, Valid,
                            Wide => Model_Runner.Backend.CPU.Byte_Products);
            if not Valid then
               raise Constraint_Error with "non-finite transformed cache row";
            end if;
            for Offset in Codes'Range loop
               Into
                 (At_Byte + B.Byte_Count (Offset - Codes'First)) :=
                    B.Byte (Codes (Offset));
            end loop;
            for Offset in Held_Scales'Range loop
               Scales (At_Scale + Offset - Held_Scales'First) :=
                 Held_Scales (Offset);
            end loop;
         end;
         return;
      end if;

      if Held = Float_Eighth then
         Scales (At_Scale) := 1.0;
         for Offset in 0 .. Element_Count (Source'Length) - 1 loop
            Into (At_Byte + B.Byte_Count (Offset)) :=
              B.Byte
                (Interfaces.Unsigned_8
                   (N.To_E4M3 (Source (Source'First + Offset))));
         end loop;
         return;
      end if;

      if Held = Fourth then
         declare
            Offset : Element_Count := 0;
         begin
            while Offset < Element_Count (Source'Length) loop
               declare
                  Span    : constant Element_Count :=
                    Element_Count'Min (Block, Element_Count (Source'Length) - Offset);
                  Largest : Real := 0.0;
                  Signed  : Real := 0.0;
                  Scale   : Real;
                  Inverse : Real;
               begin
                  for Index in Offset .. Offset + Span - 1 loop
                     if abs Source (Source'First + Index) > Largest then
                        Largest := abs Source (Source'First + Index);
                        Signed := Source (Source'First + Index);
                     end if;
                  end loop;
                  Scale := Signed / (-8.0);
                  Inverse := (if Scale /= 0.0 then 1.0 / Scale else 0.0);
                  Scales (At_Scale + Offset / Block) := Scale;

                  for Index in Offset .. Offset + Span - 1 loop
                     declare
                        Level : constant Real :=
                          N.Floor (Source (Source'First + Index) * Inverse + 8.5);
                        Nibble : constant B.Byte :=
                          B.Byte (Integer (Real'Max (0.0, Real'Min (15.0, Level))));
                        Where  : constant B.Byte_Count :=
                          At_Byte + B.Byte_Count (Index / 2);
                     begin
                        if Index mod 2 = 0 then
                           Into (Where) := Nibble;
                        else
                           Into (Where) := Into (Where) or (Nibble * 16);
                        end if;
                     end;
                  end loop;
               end;
               Offset := Offset + Block;
            end loop;
         end;
         return;
      end if;

      declare
         Largest : Real := 0.0;
         Scale   : Real;
      begin
         for Value of Source loop
            Largest := Real'Max (Largest, abs Value);
         end loop;

         Scale := (if Largest > 0.0 then Largest / 127.0 else 1.0);
         Scales (At_Scale) := Scale;

         for Offset in 0 .. Element_Count (Source'Length) - 1 loop
            declare
               Step : constant Real :=
                 Real'Rounding (Source (Source'First + Offset) / Scale);
               Held_Step : constant Real :=
                 Real'Max (-127.0, Real'Min (127.0, Step));
            begin
               Into (At_Byte + B.Byte_Count (Offset)) :=
                 B.Byte (Integer (Held_Step) + 128);
            end;
         end loop;
      end;
   end Pack_Row;

   --  One element back out of it, numbered over the whole cache.
   function Unpack
     (From    : B.Byte_Array;
      Element : Element_Count;
      Width   : Element_Count;
      Scales  : Real_Array;
      Held    : Cache_Precision) return Real
   is
      Scale : constant Real := Scales (Scales'First + Scale_Of (Held, Element, Width));
      Held_Byte : constant B.Byte := From (Byte_Of (Held, Element, Width));
   begin
      if Held = Float_Eighth then
         return
           N.To_Real
             (N.E4M3 (Interfaces.Unsigned_8 (Held_Byte)));
      elsif Held = Fourth then
         return Real (Integer (if (Element mod Width) mod 2 = 0
                               then Held_Byte and 15 else Held_Byte / 16)
                      - 8) * Scale;
      else
         return Real (Integer (Held_Byte) - 128) * Scale;
      end if;
   end Unpack;

   --  A complete packed row in the model's basis. Transformed_Fourth is
   --  stored in the fixed Hadamard basis, so its elements cannot be
   --  reconstructed independently as the other packed formats can.
   procedure Unpack_Row
     (From   : B.Byte_Array;
      Origin : Element_Count;
      Width  : Element_Count;
      Scales : Real_Array;
      Held   : Cache_Precision;
      Target : out Real_Array;
      Widen  : Boolean := False)
   is
   begin
      if Element_Count (Target'Length) /= Width then
         raise Constraint_Error with "packed cache row width mismatch";
      end if;

      --  Complete nibble blocks in their stored basis. The caller has
      --  validated vector support; snapshots retain their scalar contract.
      if Widen and then Held = Fourth and then Width > 0
        and then Width mod Block = 0 and then Origin mod Block = 0
      then
         declare
            At_Byte : constant B.Byte_Count := Byte_Of (Held, Origin, Width);
            At_Scale : constant Element_Count := Scales'First + Scale_Of (Held, Origin, Width);
            LF : constant Character := ASCII.LF;
         begin
            if not B.Has_Room (From, At_Byte - From'First, B.Byte_Count (Width / 2))
              or else At_Scale < Scales'First or else At_Scale + Width / Block - 1 > Scales'Last
            then
               raise Constraint_Error with "packed cache row outside storage";
            end if;
            System.Machine_Code.Asm
              (
                  "movq %0, %%r8" & LF
                & "movq %1, %%r9" & LF
                & "movq %2, %%r10" & LF
                & "movq %3, %%r11" & LF
                & "movl $0x0F0F0F0F, %%eax" & LF
                & "vmovd %%eax, %%xmm14" & LF
                & "vpbroadcastd %%xmm14, %%xmm14" & LF
                & "movl $0x41000000, %%eax" & LF
                & "vmovd %%eax, %%xmm15" & LF
                & "vbroadcastss %%xmm15, %%ymm15" & LF
                & "1:" & LF
                & "vmovdqu (%%r8), %%xmm0" & LF
                & "vpand %%xmm14, %%xmm0, %%xmm1" & LF
                & "vpsrlw $4, %%xmm0, %%xmm2" & LF
                & "vpand %%xmm14, %%xmm2, %%xmm2" & LF
                & "vpunpcklbw %%xmm2, %%xmm1, %%xmm4" & LF
                & "vpunpckhbw %%xmm2, %%xmm1, %%xmm5" & LF
                & "vpmovzxbd %%xmm4, %%ymm0" & LF
                & "vpsrldq $8, %%xmm4, %%xmm4" & LF
                & "vpmovzxbd %%xmm4, %%ymm1" & LF
                & "vpmovzxbd %%xmm5, %%ymm2" & LF
                & "vpsrldq $8, %%xmm5, %%xmm5" & LF
                & "vpmovzxbd %%xmm5, %%ymm3" & LF
                & "vbroadcastss (%%r10), %%ymm6" & LF
                & "vcvtdq2ps %%ymm0, %%ymm0" & LF
                & "vsubps %%ymm15, %%ymm0, %%ymm0" & LF
                & "vmulps %%ymm6, %%ymm0, %%ymm0" & LF
                & "vmovups %%ymm0, 0(%%r9)" & LF
                & "vcvtdq2ps %%ymm1, %%ymm1" & LF
                & "vsubps %%ymm15, %%ymm1, %%ymm1" & LF
                & "vmulps %%ymm6, %%ymm1, %%ymm1" & LF
                & "vmovups %%ymm1, 32(%%r9)" & LF
                & "vcvtdq2ps %%ymm2, %%ymm2" & LF
                & "vsubps %%ymm15, %%ymm2, %%ymm2" & LF
                & "vmulps %%ymm6, %%ymm2, %%ymm2" & LF
                & "vmovups %%ymm2, 64(%%r9)" & LF
                & "vcvtdq2ps %%ymm3, %%ymm3" & LF
                & "vsubps %%ymm15, %%ymm3, %%ymm3" & LF
                & "vmulps %%ymm6, %%ymm3, %%ymm3" & LF
                & "vmovups %%ymm3, 96(%%r9)" & LF
                & "addq $16, %%r8" & LF
                & "addq $128, %%r9" & LF
                & "addq $4, %%r10" & LF
                & "decq %%r11" & LF
                & "jnz 1b" & LF
                & "vzeroupper",
               Inputs => [System.Address'Asm_Input ("r", From (At_Byte)'Address),
                          System.Address'Asm_Input ("r", Target (Target'First)'Address),
                          System.Address'Asm_Input ("r", Scales (At_Scale)'Address),
                          Element_Count'Asm_Input ("r", Width / Block)],
               Clobber => "ymm0, ymm1, ymm2, ymm3, ymm4, ymm5, ymm6, ymm14, ymm15, "
                 & "rax, r8, r9, r10, r11, cc, memory", Volatile => True);
            return;
         end;
      end if;

      if Held = Transformed_Fourth then
         declare
            At_Byte : constant B.Byte_Count :=
              Byte_Of (Held, Origin, Width);
            At_Scale : constant Element_Count :=
              Scales'First + Scale_Of (Held, Origin, Width);
            Codes : Q4T.Byte_Array (0 .. Q4T.Code_Bytes (Width) - 1);
            Held_Scales : Real_Array
              (0 .. Q4T.Scale_Count (Width) - 1);
            Valid : Boolean;
         begin
            for Offset in Codes'Range loop
               Codes (Offset) :=
                 Q4T.Byte
                   (From (At_Byte + B.Byte_Count (Offset - Codes'First)));
            end loop;
            for Offset in Held_Scales'Range loop
               Held_Scales (Offset) :=
                 Scales (At_Scale + Offset - Held_Scales'First);
            end loop;
            Q4T.Decode_Key (Codes, Held_Scales, Target, Valid);
            if not Valid then
               raise Constraint_Error with "invalid transformed cache row";
            end if;
         end;
      else
         for Offset in 0 .. Width - 1 loop
            Target (Target'First + Offset) :=
              Unpack (From, Origin + Offset, Width, Scales, Held);
         end loop;
      end if;
   end Unpack_Row;

   --  Attention over a cache stored packed: bytes and row scales, or
   --  nibbles and block scales, as Held says.
   --
   --  The same arithmetic as the other two, reading through the packed
   --  kernels. Written out rather than shared with them: what differs is
   --  the innermost read of the innermost loop, and a storage chosen per
   --  session would put a branch there rather than around it.
   procedure Blend_Eighth
     (Held       : Cache_Precision;
      V_Held     : Cache_Precision;
      Query      : Real_Array;
      Keys       : B.Byte_Array;
      Values     : B.Byte_Array;
      Key_Scales : Real_Array;
      Val_Scales : Real_Array;
      K_Base     : Element_Count;
      V_Base     : Element_Count;
      Rows       : Element_Count;
      KV_Width   : Element_Count;
      V_Width    : Element_Count;
      Heads      : Element_Count;
      Head_Size  : Element_Count;
      Value_Size : Element_Count;
      Group_Size : Element_Count;
      First      : Element_Count;
      Last       : Element_Count;
      Scale      : Real;
      Cap        : Real;
      Max_Bias   : Real;
      Query_At   : Element_Count;

      --  One score a head that joins the softmax's denominator and takes
      --  none of the weight, or null for an architecture that states none.
      Sinks      : Model_Runner.Tensors.Real_Array_Access;

      --  The heads this call is to blend, and how far apart the rows of the
      --  score buffer are.
      --
      --  A head at a time was one buffer for all of them, which is right
      --  when one task walks the heads in order and wrong the moment two do
      --  it at once: the scores of a head are written, softmaxed and read
      --  back within its own iteration, so two heads sharing them is two
      --  heads answering with each other's arithmetic. A row apiece is what
      --  lets a share of the heads run beside another share.
      From_Head  : Element_Count;
      To_Head    : Element_Count;
      Score_Room : Element_Count;
      Scores     : in out Real_Array;
      Target     : out Real_Array;
      Ok         : out Boolean) is separate;

   procedure Blend_Halved
     (Query      : Real_Array;
      Keys       : T.Half_Array;
      Values     : T.Half_Array;
      K_Base     : Element_Count;
      V_Base     : Element_Count;
      KV_Width   : Element_Count;
      V_Width    : Element_Count;
      Heads      : Element_Count;
      Head_Size  : Element_Count;
      Value_Size : Element_Count;
      Group_Size : Element_Count;
      First      : Element_Count;
      Last       : Element_Count;
      Scale      : Real;
      Cap        : Real;
      Max_Bias   : Real;
      Query_At   : Element_Count;

      --  One score a head that joins the softmax's denominator and takes
      --  none of the weight, or null for an architecture that states none.
      Sinks      : Model_Runner.Tensors.Real_Array_Access;

      --  The heads this call is to blend, and how far apart the rows of the
      --  score buffer are.
      --
      --  A head at a time was one buffer for all of them, which is right
      --  when one task walks the heads in order and wrong the moment two do
      --  it at once: the scores of a head are written, softmaxed and read
      --  back within its own iteration, so two heads sharing them is two
      --  heads answering with each other's arithmetic. A row apiece is what
      --  lets a share of the heads run beside another share.
      From_Head  : Element_Count;
      To_Head    : Element_Count;
      Score_Room : Element_Count;
      Scores     : in out Real_Array;
      Target     : out Real_Array;
      Ok         : out Boolean) is

      --  As in Blend_Exact above, and for the reason written there: the
      --  overflow branch after every computed index, with the bounds check
      --  that catches a wrap left in place.
      pragma Suppress (Overflow_Check);
   begin
      Ok := True;

      for Head in From_Head .. To_Head loop
         declare
            Group    : constant Element_Count := Head / Group_Size;
            At_Score : constant Element_Count :=
              Scores'First + Head * Score_Room;
            Q_Origin : constant Element_Count := Query'First + Head * Head_Size;
            Usable   : Boolean;
         begin
            --  Four positions a call where four are left, the query read
            --  once for them and each score to the bit what one a call
            --  gave; one a call for the rest.
            declare
               Step : Element_Count := First;
               Dots : Real_Array (0 .. 3);
            begin
               while Step + 3 <= Last loop
                  K.Key_Dots_Halved_Four
                    (Left         => Query,
                     At_Left      => Q_Origin,
                     Right        => Keys,
                     At_Right     =>
                       Keys'First + K_Base + Step * KV_Width
                       + Group * Head_Size,
                     Right_Stride => KV_Width,
                     Span         => Head_Size,
                     Dots         => Dots);
                  for Which in Element_Count range 0 .. 3 loop
                     Scores (At_Score + Step + Which) := Dots (Which) * Scale;
                  end loop;
                  Step := Step + 4;
               end loop;

               while Step <= Last loop
                  Scores (At_Score + Step) :=
                    K.Head_Dot_Halved
                      (Left     => Query,
                       At_Left  => Q_Origin,
                       Right    => Keys,
                       At_Right =>
                         Keys'First + K_Base + Step * KV_Width
                         + Group * Head_Size,
                       Span     => Head_Size)
                    * Scale;
                  Step := Step + 1;
               end loop;
            end;

            --  As above: the bound in a loop of its own, and only when
            --  there is one.
            --  And the fall-off with distance, in a loop of its own for the
            --  same reason and under the same guard. Unsigned, because the
            --  one architecture that takes it reads a whole text and a
            --  position is as far from what follows it as from what came
            --  before.
            declare
               Slope : constant Real := Head_Slope (Max_Bias, Head, Heads);
            begin
               if Slope > 0.0 then
                  for Step in First .. Last loop
                     Scores (At_Score + Step) :=
                       Scores (At_Score + Step)
                       - Slope
                         * Real (abs (Integer (Step) - Integer (Query_At)));
                  end loop;
               end if;
            end;

            if Cap > 0.0 then
               for Step in First .. Last loop
                  Scores (At_Score + Step) :=
                    Capped (Scores (At_Score + Step), Cap);
               end loop;
            end if;

            --  With this head's sink where the architecture states one,
            --  which joins the denominator and takes none of the weight.
            if Sinks /= null then
               K.Softmax
                 (Scores (At_Score + First .. At_Score + Last),
                  Sinks.all (Sinks.all'First + Element_Count (Head)),
                  Usable);
            else
               K.Softmax
                 (Scores (At_Score + First .. At_Score + Last), Usable);
            end if;
            if not Usable then
               Ok := False;
               return;
            end if;

            --  A run of components at a time rather than one, and summed
            --  in binary32, for the reasons written out in Blend_Exact.
            declare
               Run : constant Element_Count := 64;
               At_Component : Element_Count := 0;
            begin
               while At_Component < Value_Size loop
                  declare
                     Here : constant Element_Count :=
                       Element_Count'Min (Run, Value_Size - At_Component);
                     Sums : Real_Array (0 .. Here - 1) := [others => 0.0];
                  begin
                     K.Blend_Run_Halved
                       (Sums      => Sums,
                        Weights   => Scores,
                        At_Weight => At_Score + First,
                        Values    => Values,
                        At_Value  =>
                          Values'First + V_Base + First * V_Width
                          + Group * Value_Size + At_Component,
                        Stride    => V_Width,
                        Steps     => Last - First + 1);

                     for Component in 0 .. Here - 1 loop
                        Target (Target'First + Head * Value_Size
                                + At_Component + Component) :=
                          Sums (Component);
                     end loop;

                     At_Component := At_Component + Here;
                  end;
               end loop;
            end;
         end;
      end loop;
   end Blend_Halved;

   --  Four queries' attention over the same keys, as Blend_Halved does one
   --  query's: a key read and converted once for the four, a value once.
   --  The four are consecutive positions of a batch, Q_Stride apart in
   --  Query and T_Stride apart in Target, each with its own range of
   --  cells; the block runs over the union of the ranges and a query's
   --  weights outside its own are nought. A prompt on the processor did
   --  one query at a time, every key it saw read and converted again:
   --  qwen3-8b's 3,863 tokens spent 46 s of 106 there.
   --  Over a cache kept in binary32 the same, with kernels that read it
   --  as it is (Blend_Exact_Four): one generic, the two caches' kernels
   --  given to it.
   type Cell_Quad is array (0 .. 7) of Element_Count;

   generic
      type Held is private;
      type Held_Array is
        array (Model_Runner.Numerics.Element_Index range <>) of Held;
      with procedure Dots_Four
        (Left        : Real_Array;
         At_Left     : Element_Count;
         Left_Stride : Element_Count;
         Right       : Held_Array;
         At_Right    : Element_Count;
         Span        : Element_Count;
         Dots        : out Real_Array);
      with procedure Dots_Eight
        (Left        : Real_Array;
         At_Left     : Element_Count;
         Left_Stride : Element_Count;
         Right       : Held_Array;
         At_Right    : Element_Count;
         Span        : Element_Count;
         Dots        : out Real_Array);
      with procedure Blend_Sixteen
        (Sums          : in out Real_Array;
         Weights       : Real_Array;
         At_Weight     : Element_Count;
         Weight_Stride : Element_Count;
         Values        : Held_Array;
         At_Value      : Element_Count;
         Stride        : Element_Count;
         Steps         : Element_Count);
   procedure Blend_Block_Four
     (Size       : Positive;
      Query      : Real_Array;
      Q_At       : Element_Count;
      Q_Stride   : Element_Count;
      Keys       : Held_Array;
      Values     : Held_Array;
      K_Base     : Element_Count;
      V_Base     : Element_Count;
      KV_Width   : Element_Count;
      V_Width    : Element_Count;
      Head_Size  : Element_Count;
      Value_Size : Element_Count;
      Group_Size : Element_Count;
      Heads      : Element_Count;
      Firsts     : Cell_Quad;
      Lasts      : Cell_Quad;
      Query_Ats  : Cell_Quad;
      Scale      : Real;
      Cap        : Real;
      Max_Bias   : Real;
      Sinks      : Model_Runner.Tensors.Real_Array_Access;
      From_Head  : Element_Count;
      To_Head    : Element_Count;
      Room       : Element_Count;
      Rows       : in out Real_Array;
      Target     : in out Real_Array;
      T_At       : Element_Count;
      T_Stride   : Element_Count;
      Ok         : out Boolean);

   procedure Blend_Block_Four
     (Size       : Positive;
      Query      : Real_Array;
      Q_At       : Element_Count;
      Q_Stride   : Element_Count;
      Keys       : Held_Array;
      Values     : Held_Array;
      K_Base     : Element_Count;
      V_Base     : Element_Count;
      KV_Width   : Element_Count;
      V_Width    : Element_Count;
      Head_Size  : Element_Count;
      Value_Size : Element_Count;
      Group_Size : Element_Count;
      Heads      : Element_Count;
      Firsts     : Cell_Quad;
      Lasts      : Cell_Quad;
      Query_Ats  : Cell_Quad;
      Scale      : Real;
      Cap        : Real;
      Max_Bias   : Real;
      Sinks      : Model_Runner.Tensors.Real_Array_Access;
      From_Head  : Element_Count;
      To_Head    : Element_Count;
      Room       : Element_Count;
      Rows       : in out Real_Array;
      Target     : in out Real_Array;
      T_At       : Element_Count;
      T_Stride   : Element_Count;
      Ok         : out Boolean)
   is
      pragma Suppress (Overflow_Check);

      Last_Row : constant Natural := Size - 1;

      function Lowest return Element_Count is
         Low : Element_Count := Firsts (0);
      begin
         for R in 1 .. Last_Row loop
            Low := Element_Count'Min (Low, Firsts (R));
         end loop;
         return Low;
      end Lowest;

      function Highest return Element_Count is
         High : Element_Count := Lasts (0);
      begin
         for R in 1 .. Last_Row loop
            High := Element_Count'Max (High, Lasts (R));
         end loop;
         return High;
      end Highest;

      Lo : constant Element_Count := Lowest;
      Hi : constant Element_Count := Highest;
      Dots : Real_Array (0 .. 7);
   begin
      Ok := True;

      for Head in From_Head .. To_Head loop
         declare
            Group : constant Element_Count := Head / Group_Size;
            Slope : constant Real := Head_Slope (Max_Bias, Head, Heads);
         begin
            for Step in Lo .. Hi loop
               if Size = 8 then
                  Dots_Eight
                    (Query, Q_At + Head * Head_Size, Q_Stride,
                     Keys, Keys'First + K_Base + Step * KV_Width
                           + Group * Head_Size,
                     Head_Size, Dots);
               else
                  Dots_Four
                    (Query, Q_At + Head * Head_Size, Q_Stride,
                     Keys, Keys'First + K_Base + Step * KV_Width
                           + Group * Head_Size,
                     Head_Size, Dots (0 .. 3));
               end if;
               for R in 0 .. Last_Row loop
                  Rows (Rows'First + Element_Count (R) * Room + Step) :=
                    Dots (Element_Count (R)) * Scale;
               end loop;
            end loop;

            for R in 0 .. Last_Row loop
               declare
                  Row   : constant Element_Count :=
                    Rows'First + Element_Count (R) * Room;
                  Usable : Boolean;
               begin
                  if Slope > 0.0 then
                     for Step in Firsts (R) .. Lasts (R) loop
                        Rows (Row + Step) :=
                          Rows (Row + Step)
                          - Slope
                            * Real (abs (Integer (Step)
                                         - Integer (Query_Ats (R))));
                     end loop;
                  end if;

                  if Cap > 0.0 then
                     for Step in Firsts (R) .. Lasts (R) loop
                        Rows (Row + Step) := Capped (Rows (Row + Step), Cap);
                     end loop;
                  end if;

                  if Sinks /= null then
                     K.Softmax
                       (Rows (Row + Firsts (R) .. Row + Lasts (R)),
                        Sinks.all (Sinks.all'First + Element_Count (Head)),
                        Usable);
                  else
                     K.Softmax
                       (Rows (Row + Firsts (R) .. Row + Lasts (R)), Usable);
                  end if;
                  if not Usable then
                     Ok := False;
                     return;
                  end if;

                  for Step in Lo .. Firsts (R) - 1 loop
                     Rows (Row + Step) := 0.0;
                  end loop;
                  for Step in Lasts (R) + 1 .. Hi loop
                     Rows (Row + Step) := 0.0;
                  end loop;
               end;
            end loop;

            declare
               At_Component : Element_Count := 0;
               Sums : Real_Array (0 .. 63);
            begin
               while At_Component < Value_Size loop
                  --  Four queries a pass: sixteen sums each is what the
                  --  registers hold.
                  for Quarter in 0 .. Last_Row / 4 loop
                     Sums := [others => 0.0];
                     Blend_Sixteen
                       (Sums          => Sums,
                        Weights       => Rows,
                        At_Weight     =>
                          Rows'First + Element_Count (4 * Quarter) * Room + Lo,
                        Weight_Stride => Room,
                        Values        => Values,
                        At_Value      =>
                          Values'First + V_Base + Lo * V_Width
                          + Group * Value_Size + At_Component,
                        Stride        => V_Width,
                        Steps         => Hi - Lo + 1);

                     for R in 0 .. 3 loop
                        declare
                           Q : constant Element_Count :=
                             Element_Count (4 * Quarter + R);
                        begin
                           Target (T_At + Q * T_Stride
                                   + Head * Value_Size + At_Component
                                   .. T_At + Q * T_Stride
                                      + Head * Value_Size + At_Component + 15)
                             := Sums (Element_Count (R) * 16
                                      .. Element_Count (R) * 16 + 15);
                        end;
                     end loop;
                  end loop;

                  At_Component := At_Component + 16;
               end loop;
            end;
         end;
      end loop;
   end Blend_Block_Four;

   procedure Blend_Halved_Four is new Blend_Block_Four
     (Held          => Model_Runner.Numerics.Half,
      Held_Array    => Model_Runner.Numerics.Half_Array,
      Dots_Four     => K.Head_Dots_Halved_Four,
      Dots_Eight    => K.Head_Dots_Halved_Eight,
      Blend_Sixteen => K.Blend_Sixteen_Halved_Four);

   procedure Blend_Exact_Four is new Blend_Block_Four
     (Held          => Real,
      Held_Array    => Real_Array,
      Dots_Four     => K.Head_Dots_Four,
      Dots_Eight    => K.Head_Dots_Eight,
      Blend_Sixteen => K.Blend_Sixteen_Four);

   --  Normalize each head of a projection in place.
   --
   --  The gain is one element per element of a head, shared across the
   --  heads: a head is normalized against itself and scaled by the same
   --  vector every other head is. Room for one head is passed in rather
   --  than taken, because this runs inside the evaluator and the evaluator
   --  does not allocate.
   procedure Normalize_Heads
     (Vector  : in out Real_Array;
      Heads   : Element_Count;
      Width   : Element_Count;
      Gain    : Real_Array;
      Epsilon : Real;
      Room    : in out Real_Array) is
   begin
      for Head in 0 .. Heads - 1 loop
         declare
            Origin : constant Element_Count := Vector'First + Head * Width;
         begin
            --  Plainly, and not the lifted convention: this normalizes a
            --  query or key head, which only Qwen3 does, and Qwen3 trains
            --  those weights around one like everything else here.
            K.RMS_Norm
              (Vector (Origin .. Origin + Width - 1), Gain, Epsilon, Room);
            Vector (Origin .. Origin + Width - 1) := Room;
         end;
      end loop;
   end Normalize_Heads;

   --  Normalize each head of a projection in place, centred and with a gain
   --  of its own for every head.
   --
   --  Command-R+ does this where Qwen3 does the plain one above: it centres
   --  each head -- subtracting the mean -- rather than dividing by the root
   --  mean square, and carries a gain a head rather than one shared across
   --  them, so the gain is as wide as the whole projection and a head's is
   --  the slice at its own offset. No shift, as its layer normalizations
   --  carry none.
   procedure Normalize_Heads_Centred
     (Vector  : in out Real_Array;
      Heads   : Element_Count;
      Width   : Element_Count;
      Gain    : Real_Array;
      Epsilon : Real;
      Room    : in out Real_Array)
   is
      No_Shift : constant Real_Array (0 .. Width - 1) := [others => 0.0];
   begin
      for Head in 0 .. Heads - 1 loop
         declare
            Origin  : constant Element_Count := Vector'First + Head * Width;
            Gain_At : constant Element_Count := Gain'First + Head * Width;
         begin
            K.Layer_Norm
              (Vector (Origin .. Origin + Width - 1),
               Gain (Gain_At .. Gain_At + Width - 1),
               No_Shift, Epsilon, Room);
            Vector (Origin .. Origin + Width - 1) := Room;
         end;
      end loop;
   end Normalize_Heads_Centred;

   --  The feed-forward block of one position, through the experts its router
   --  chose for it.
   --
   --  The router scores every expert, the softmax turns the scores into a
   --  distribution, the highest few are taken and their shares renormalized
   --  over that few, and each of them runs the same gate-up-silu-down block
   --  a dense model has one of. The outputs are summed in proportion to
   --  those shares.
   --
   --  Ties go to the lower-numbered expert, which is what the strict
   --  comparison below buys: two experts scoring the same must not make the
   --  answer depend on which one the search happened to reach first.
   --
   --  Input and Result must not be the same buffer: every expert reads the
   --  input after the sum has started being written.
   --  The expert every position of a mixture goes through as well, where
   --  the mixture has one: the same gated block an expert is, over the
   --  whole feed width the file states for it, scaled by the sigmoid of
   --  its own router row against the input, and added to what the chosen
   --  experts said. One position here, a batch below.
   procedure Shared_Expert
     (Item    : in out Session;
      Current : Layer;
      Input   : T.Real_Array_Access;
      Result  : in out Real_Array;
      Status  : out E.Error_Info)
   is
   begin
      Product_Group
        (Item, [Current.Shared_Gate, Current.Shared_Up], Input,
         [Item.Shared_Row, Item.Shared_Up_Row], Status);
      if E.Is_Error (Status) then
         return;
      end if;

      K.SiLU (Item.Shared_Row.all);
      K.Multiply (Item.Shared_Row.all, Item.Shared_Up_Row.all);

      Product
        (Item, Current.Shared_Down, Item.Shared_Row, Item.Shared_Out_Row,
         Status);
      if E.Is_Error (Status) then
         return;
      end if;

      declare
         Scale : constant Real :=
           Shared_Weight (Current.Shared_Router, Input.all, Input.all'First);
      begin
         for Index in Result'Range loop
            Result (Index) :=
              Result (Index) + Scale * Item.Shared_Out_Row.all (Index);
         end loop;
      end;
   end Shared_Expert;

   procedure Mixture_Batch
     (Item    : in out Session;
      Current : Layer;
      Rows    : T.Real_Array_Access;
      Count   : Element_Count;
      Ok      : out Boolean;
      Status  : out E.Error_Info);

   type Mixture_Observer is access procedure (Which : String; Values : Real_Array);

   procedure Mixture_Body
     (Item    : in out Session;
      Current : Layer;
      Input   : T.Real_Array_Access;
      Result  : T.Real_Array_Access;
      Status  : out E.Error_Info;
      Trace   : Mixture_Observer := null)
   is separate;

   --  The mixture, on the processor's pool where the device runs only the
   --  layers' front halves; as it always was otherwise.
   procedure Mixture
     (Item    : in out Session;
      Current : Layer;
      Input   : T.Real_Array_Access;
      Result  : T.Real_Array_Access;
      Status  : out E.Error_Info;
      Trace   : Mixture_Observer := null)
   is
      Was : constant Boolean := Item.Host_Feed;
   begin
      Item.Host_Feed := Was or else Item.Owner.all.Split_Feed;
      Mixture_Body (Item, Current, Input, Result, Status, Trace);
      Item.Host_Feed := Was;
   exception
      when others =>
         Item.Host_Feed := Was;
         raise;
   end Mixture;

   -------------------
   -- Mixture_Batch --
   -------------------

   --  A batch's mixture, gathered by expert rather than run by position.
   --
   --  A batch has no one matrix to multiply the whole of it by: each
   --  position routes to its own few experts, which is why this block ran a
   --  position at a time however many were handed in. What that costs is
   --  not the arithmetic -- an expert chosen by seven positions of a
   --  hundred and ten had its three matrices READ SEVEN TIMES, and on a
   --  model larger than the device will hold, read means uploaded.
   --
   --  Turned round, the batch is grouped by expert: every position that
   --  chose one is gathered into a run of vectors, the expert's matrices
   --  are read once and multiplied by all of them, and the answers are
   --  scattered back. llama.cpp calls the same idea `mul_mat_id`.
   --
   --  THE SUM IS IN THE ORDER IT WAS. A position adds its experts' answers
   --  best first, and grouping by expert would add them in expert order
   --  instead -- a different sum of the same numbers, and a different
   --  answer in the last bits. Each answer is written to its own place in
   --  Ranked, by position and by rank, and the sums are done afterwards in
   --  the order they were always done in. That is what the largest of these
   --  buffers is for.
   --
   --  @param Item Session, for its buffers and its backend.
   --  @param Current The layer.
   --  @param Rows Count positions of Width, normalized, read and written.
   --  @param Count How many positions.
   --  @param Ok False where the batch could not be gathered, which leaves
   --    the caller to run the positions one at a time as it did before.
   --  @param Status Success, or the first refusal.
   procedure Mixture_Batch_Body
     (Item    : in out Session;
      Current : Layer;
      Rows    : T.Real_Array_Access;
      Count   : Element_Count;
      Ok      : out Boolean;
      Status  : out E.Error_Info)
   is separate;

   procedure Mixture_Batch
     (Item    : in out Session;
      Current : Layer;
      Rows    : T.Real_Array_Access;
      Count   : Element_Count;
      Ok      : out Boolean;
      Status  : out E.Error_Info)
   is
      Was : constant Boolean := Item.Host_Feed;
   begin
      Item.Host_Feed := Was or else Item.Owner.all.Split_Feed;
      Mixture_Batch_Body (Item, Current, Rows, Count, Ok, Status);
      Item.Host_Feed := Was;
   exception
      when others =>
         Item.Host_Feed := Was;
         raise;
   end Mixture_Batch;

   -----------
   -- Enter --
   -----------

   --  Evaluating does not name a phase. It used to set Generating, whether
   --  the tokens being evaluated were a prompt being read or a reply being
   --  written, because the evaluator cannot tell the difference -- so a
   --  session reading a prompt said it was generating, and the state that
   --  meant "reading a prompt" was reachable by nobody.
   procedure Enter (Item : in out Session; Phase : Session_State) is
   begin
      --  A failed or closed session stays where it is. A phase recorded over
      --  a failure would lose the one fact worth keeping about it.
      if Item.Current in Ready | Evaluating_Prompt | Generating then
         Item.Current := Phase;
      end if;
   end Enter;

   procedure Expect_Prompt (Item : in out Session; Last : Natural) is
   begin
      if Item.Qwen4 /= null then
         Item.Qwen4.Prompt_End := Last;
      end if;
   end Expect_Prompt;

   procedure Close
     (Item   : in out Model;
      Status : out E.Error_Info) is
   begin
      if Item.Sessions > 0 or else Item.Borrowers > 0 then
         Status := E.Make (E.Lifecycle_Session_Active);
         E.Add_Integer (Status, "sessions", Long_Long_Integer (Item.Sessions));
         return;
      end if;

      Item.Ready := False;
      if Item.Settings.Kind = DFlash and then Item.Named /= null then
         declare
            procedure Free is new Ada.Unchecked_Deallocation (Named_View_List, Named_View_Access);
         begin
            Free (Item.Named);
            Item.Named_Up := 0;
         end;
      end if;
      if Item.DSpark_Target /= null then
         Item.DSpark_Target.Borrowers := Item.DSpark_Target.Borrowers - 1;
         Item.DSpark_Target := null;
      end if;
      if Item.DSpark_Views /= null then
         T.Free (Item.Embedding_Norm);
         for Context of Item.DSpark_Views.Contexts loop
            T.Free (Context.Mix);
            T.Free (Context.Norm);
            T.Free (Context.Key_Norm);
         end loop;
         T.Free (Item.DSpark_Views.Context_Mix);
         T.Free (Item.DSpark_Views.Context_Norm);
         T.Free (Item.DSpark_Views.Markov_Bias);
         T.Free (Item.DSpark_Views.Joint_Bias);
         declare
            procedure Free is new Ada.Unchecked_Deallocation
              (DSpark_Weights, DSpark_Weights_Access);
         begin
            Free (Item.DSpark_Views);
         end;
      end if;

      if Item.Runtime_Pairs /= null then
         for Pair of Item.Runtime_Pairs.all loop
            T.Free (Pair.Down);
            T.Free (Pair.Up);
         end loop;
         Free_Runtime_Pairs (Item.Runtime_Pairs);
         Mem.Record_Release (Item.Accounting, Mem.Converted_Weights, Runtime_Adapter_Bytes (Item));
      end if;
      Item.Runtime_Bytes := 0;
      Item.Runtime_Files := 0;
      Item.Runtime_Rank := 0;
      Item.Runtime_Rows := 0;
      Item.Adapted := 0;

      declare
         --  A layer's vectors, of the stack or past it.
         procedure Free_Layer (Which : in out Layer) is
         begin
            T.Free (Which.Attention_Norm);
            T.Free (Which.Post_Attention_Norm);
            T.Free (Which.Attention_Norm_Bias);
            T.Free (Which.Post_Feed_Norm);
            T.Free (Which.Feed_Norm);
            T.Free (Which.Feed_Norm_Bias);
            T.Free (Which.Attention_Norm_Pair);
            T.Free (Which.Feed_Norm_Pair);
            T.Free (Which.Post_Attention_Norm_Pair);
            T.Free (Which.Post_Feed_Norm_Pair);
            T.Free (Which.Linear_Numbers);
            T.Free (Which.Rwkv_Pack);
            T.Free (Which.Ssm_Pack);

            --  The attention biases, which nothing released: a qwen2 model
            --  held three vectors a layer past its own closing, and only
            --  that architecture has them, which is why closing a llama
            --  model looked clean.
            T.Free (Which.Query_Norm);
            T.Free (Which.Query_Head_Norm);
            T.Free (Which.Key_Head_Norm);
            T.Free (Which.Query_Whole_Norm);
            T.Free (Which.Query_Whole_Norm_Bias);
            T.Free (Which.Key_Whole_Norm);
            T.Free (Which.Key_Whole_Norm_Bias);
            T.Free (Which.Second_Attention_Norm);
            T.Free (Which.Second_Attention_Norm_Bias);
            T.Free (Which.Key_Norm);
            T.Free (Which.Query_Bias);
            T.Free (Which.Key_Bias);
            T.Free (Which.Value_Bias);
            T.Free (Which.KV_Bias);
            T.Free (Which.Out_Bias);
            T.Free (Which.Up_Bias);
            T.Free (Which.Down_Bias);

            --  The linear layer's, the shared expert's and the next
            --  block's, null for a layer without them.
            T.Free (Which.A_Log);
            T.Free (Which.DT_Bias);
            T.Free (Which.Conv);
            T.Free (Which.State_Norm);
            T.Free (Which.Ssm_Dt_Norm);
            T.Free (Which.Ssm_B_Norm);
            T.Free (Which.Ssm_C_Norm);
            T.Free (Which.Shared_Router);
            T.Free (Which.Select_Bias);
            --  GPT-OSS's router and expert biases, which went with nothing:
            --  four vectors a layer held past the model's closing.
            T.Free (Which.Router_Bias);
            T.Free (Which.Expert_Gate_Bias);
            T.Free (Which.Expert_Up_Bias);
            T.Free (Which.Expert_Down_Bias);
            B.Free (Which.KV_B_Built);
            T.Free (Which.KV_B_Dense);
            B.Free (Which.KV_B_Absorb_Bytes);
            B.Free (Which.Router_Folded);
            --  Gemma4's vectors a layer, which went with nothing as the
            --  router biases once did.
            T.Free (Which.Input_Post_Norm);
            T.Free (Which.Output_Scale);
            T.Free (Which.Scale_Row);
            T.Free (Which.Value_Gain);
            T.Free (Which.Expert_Scale_Rows);
            T.Free (Which.Pre_Feed_Norm_2);
            T.Free (Which.Post_Feed_Norm_1);
            T.Free (Which.Post_Feed_Norm_2);
            T.Free (Which.Expert_Down_Scale);
            T.Free (Which.Next_ENorm);
            T.Free (Which.Next_HNorm);
            T.Free (Which.Next_Head_Norm);
            for Vector of Which.Qwen4_Vectors loop
               T.Free (Vector);
            end loop;

            if Which.Experts /= null then
               Deallocate_Experts (Which.Experts);
            end if;
         end Free_Layer;
      begin
         if Item.Layers /= null then
            for Index in Item.Layers.all'Range loop
               Free_Layer (Item.Layers.all (Index));
            end loop;
            Deallocate_Layers (Item.Layers);
         end if;

         if Item.Next /= null then
            for Index in Item.Next.all'Range loop
               Free_Layer (Item.Next.all (Index));
            end loop;
            Deallocate_Layers (Item.Next);
         end if;
      end;

      T.Free (Item.Output_Norm);
      T.Free (Item.Output_Norm_Bias);
      T.Free (Item.Qwen4_Head_Norm);
      T.Free (Item.Layer_Projection_Norm);
      T.Free (Item.Output_Bias);
      T.Free (Item.Rope_Factors);
      T.Free (Item.Rope_Long);
      T.Free (Item.Rope_Short);

      --  The repacked arena goes with it, and after it: by then the device
      --  has been told to give everything back, so there is no address left
      --  for it to be wrong about.
      Release_Weights (Item);
      Model_Runner.Backend.Device.Forget_Model (Item.Device_Ticket);
      if Item.Panel_Writer /= null then
         while not Item.Panel_Writer'Terminated loop
            delay 0.01;
         end loop;
         declare
            procedure Release is new Ada.Unchecked_Deallocation
              (Model_Runner.Panel_Cache.Writing, Panel_Writing_Access);
         begin
            Release (Item.Panel_Writer);
         end;
      end if;
      B.Free (Item.Repacked);
      if Item.Panel_Map /= null then
         declare
            procedure Release is new Ada.Unchecked_Deallocation
              (Model_Runner.Byte_Sources.Files.File_Source, Panel_Map_Access);
         begin
            Model_Runner.Byte_Sources.Files.Close (Item.Panel_Map.all);
            Release (Item.Panel_Map);
         end;
      end if;
      if Item.Light_Head /= null then
         Mem.Record_Release
           (Item.Accounting, Mem.Converted_Weights,
            Interfaces.Unsigned_64 (Item.Light_Head.all'Length));
         B.Free (Item.Light_Head);
      end if;
      if Item.Draft_Head_Bytes /= null then
         Mem.Record_Release
           (Item.Accounting, Mem.Converted_Weights,
            Interfaces.Unsigned_64 (Item.Draft_Head_Bytes.all'Length));
         B.Free (Item.Draft_Head_Bytes);
      end if;
      for Bytes of Item.Next_Light loop
         if Bytes /= null then
            Mem.Record_Release
              (Item.Accounting, Mem.Converted_Weights,
               Interfaces.Unsigned_64 (Bytes.all'Length));
            B.Free (Bytes);
         end if;
      end loop;
      if Item.Layers_Light /= null then
         for Bytes of Item.Layers_Light.all loop
            if Bytes /= null then
               Mem.Record_Release
                 (Item.Accounting, Mem.Converted_Weights,
                  Interfaces.Unsigned_64 (Bytes.all'Length));
               B.Free (Bytes);
            end if;
         end loop;
         Free_Light_List (Item.Layers_Light);
      end if;
      Item.Draft_Head := T.Empty_View;
      Item.Embeddings := T.Empty_View;
      Item.Output := T.Empty_View;
      Item.Inkling_Output_Query := T.Empty_View;
      Item.Output_As_Stored := T.Empty_View;
      Item.Settings := (others => <>);
      Model_Runner.Tokenizer.Close (Item.Words);
      Model_Runner.Templates.Close (Item.Chat);
      Item.Chat_Present := False;
      Item.Chat_Status := E.Success;
      Status := E.Success;
   exception
      when others =>
         Item.Ready := False;
         Status := E.Success;
   end Close;

   --------------
   -- Finalize --
   --------------

   overriding procedure Finalize (Item : in out Model) is
      Ignored : E.Error_Info;
   begin
      Item.Sessions := 0;
      Close (Item, Ignored);
   end Finalize;

   --------------
   -- Is_Ready --
   --------------

   function Is_Ready (Item : Model) return Boolean is (Item.Ready);

   ------------
   -- Config --
   ------------

   function Config (Item : Model) return Configuration is (Item.Settings);

   ----------------
   -- Vocabulary --
   ----------------

   function Vocabulary
     (Item : Model) return access constant Model_Runner.Tokenizer.Vocabulary
   is (Item.Words'Unchecked_Access);

   -------------------
   -- Has_Template --
   -------------------

   function Has_Template (Item : Model) return Boolean is (Item.Chat_Present);

   ---------------------
   -- Template_Ready --
   ---------------------

   function Weights_Mapped (Item : Model) return Boolean
   is (not Item.Weights_Held
       and then Item.Weights_Base /= System.Null_Address);

   function Repacked_Bytes (Item : Model) return Interfaces.Unsigned_64
   is (if Item.Repacked = null then 0
       else Interfaces.Unsigned_64 (Item.Repacked.all'Length));

   function Panels_Cached (Item : Model) return Interfaces.Unsigned_64
   is (if Item.Panel_Map = null then 0
       else Interfaces.Unsigned_64
              (Model_Runner.Byte_Sources.Files.Size (Item.Panel_Map.all)));

   function Repack_Time (Item : Model) return Model_Runner.Clocks.Nanoseconds
   is (Item.Repack_Ns);

   function Template_Ready (Item : Model) return Boolean
   is (Item.Chat_Present and then Model_Runner.Templates.Is_Compiled (Item.Chat));

   -------------------------
   -- Template_Condition --
   -------------------------

   function Template_Condition (Item : Model) return E.Error_Info
   is (Item.Chat_Status);

   ---------------------
   -- Template_Format --
   ---------------------

   function Template_Format (Item : Model) return String
   is (Item.Chat_Format_Name (1 .. Item.Chat_Format_Used));

   -----------------------
   -- Template_Stood_In --
   -----------------------

   function Template_Stood_In (Item : Model) return Boolean
   is (Item.Chat_Stood_In);

   -------------------
   -- File_Sampling --
   -------------------

   function File_Sampling (Item : Model) return Model_Runner.Sampling.Configuration
   is (Item.Sampled_With);

   function File_Sampling_Keys (Item : Model) return Model_Runner.Sampling.Key_Set
   is (Item.Sampled_Keys);

   --------------
   -- Template --
   --------------

   function Template
     (Item : Model) return access constant Model_Runner.Templates.Compiled
   is (Item.Chat'Unchecked_Access);

   -------------
   -- Account --
   -------------

   function Account (Item : Model) return Mem.Account is (Item.Accounting);

   ---------------------------------------------------------------------------
   --  Sessions
   ---------------------------------------------------------------------------

   --------------------
   -- Merge_Adapter --
   --------------------

   procedure Merge_Adapter
     (Item   : in out Model;
      Source : Containers.Container;
      Bytes  : in out Model_Runner.Byte_Sources.Source'Class;
      Scale  : Real := 1.0;
      Status : out E.Error_Info)
   is separate;

   procedure Attach_Adapter
     (Item : in out Model; Source : Containers.Container;
      Bytes : in out Model_Runner.Byte_Sources.Source'Class;
      Scale : Real := 1.0; Status : out E.Error_Info;
      Bounds : Adapter_Limits := Default_Adapter_Limits;
      Cancel : Model_Runner.Cancellation.Token_Reference := null) is separate;

   ---------------------------------------------------------------------------
   --  Saved sessions
   ---------------------------------------------------------------------------

   --  What a saved session begins with, so that a file that is not one is
   --  refused before anything in it is believed.
   Session_Magic : constant := 16#4D52_5345_5353_0001#;

   --  The layout below. A file written by another version is refused rather
   --  than guessed at.
   --  Two, because a saved session now says where each layer's run
   --  begins. A layer that slides a window does not hold the positions
   --  before it, so one run a layer from position zero stopped being a
   --  faithful record of what a session has. A file written by the version
   --  before this is refused by version, as it always was.
   Session_Version : constant := 2;

   --  Added to a saved session's precision word where its caches are
   --  written as halves, two bytes an element: what an exact session on a
   --  device that keeps its cache in halves holds is a half already, and
   --  four bytes of it was twice the file. A reader from before this
   --  refuses such a file as another precision.
   Narrow_Elements : constant := 64;

   --  And beside it, a session whose values are its keys' rows
   --  (Values_In_Keys): its runs hold no values, and a file of one is
   --  adopted only by another.
   Values_In_Keys_Flag : constant := 128;

   --  And a session whose keys and values are both held at four bits: its
   --  runs written as the rows' own bytes and scales. Written as the
   --  numbers they stand for, a transformed-four-bit cache was eight
   --  times the bytes -- 1.3 GB for an Inkling prompt of 3,300 -- and
   --  read back through the transform again, which did not give the same
   --  codes: a run that found its prompt kept answered other than one
   --  that read it.
   Raw_Rows_Flag : constant := 256;

   ------------------
   -- Fingerprint --
   ------------------

   function Fingerprint (Item : Model) return Interfaces.Unsigned_64 is
      --  An ordinary multiply-and-mix. This identifies a model; it does not
      --  authenticate one, and a stronger function would only make it look
      --  as though it did.
      Digest : Interfaces.Unsigned_64 := 16#CBF2_9CE4_8422_2325#;

      procedure Mix (Value : Interfaces.Unsigned_64) is
      begin
         Digest := (Digest xor Value) * 16#0000_0100_0000_01B3#;
      end Mix;

      procedure Mix_Count (Value : Natural) is
      begin
         Mix (Interfaces.Unsigned_64 (Value));
      end Mix_Count;

      function Wide_Bits (Item : Wide_Real) return Interfaces.Unsigned_64
        renames Model_Runner.Numerics.Wide_Bits;
   begin
      if not Item.Ready then
         return 0;
      end if;

      --  How positions are turned, as the file states it or the command
      --  line asked: keys kept under one base or stretch are not the keys
      --  another reads, and a cache or session turned at the old rate was
      --  adopted under --rope-freq-base or --rope-scaling and read as noise.
      Mix (Wide_Bits (Item.Settings.Rope_Base));
      Mix_Count (K.Rotary_Scaling_Kind'Pos (Item.Settings.Scaling.Kind));
      Mix (Wide_Bits (Item.Settings.Scaling.Frequency));
      Mix_Count (Item.Settings.Scaling.Original);
      Mix (Wide_Bits (Item.Settings.Scaling.Beta_Fast));
      Mix (Wide_Bits (Item.Settings.Scaling.Beta_Slow));
      Mix (Wide_Bits (Item.Settings.Scaling.Attenuation));

      Mix_Count (Architecture'Pos (Item.Settings.Kind));
      Mix_Count (Item.Settings.Context_Length);
      Mix_Count (Item.Settings.Embedding);
      Mix_Count (Item.Settings.Feed_Forward);
      Mix_Count (Item.Settings.Layers);
      Mix_Count (Item.Settings.Heads);
      Mix_Count (Item.Settings.KV_Heads);
      Mix_Count (Item.Settings.Head_Size);
      Mix_Count (Item.Settings.Value_Size);
      Mix_Count (Item.Settings.Rotary);
      Mix_Count (Item.Settings.Vocabulary);
      Mix_Count (Item.Settings.Window);
      Mix_Count (Item.Settings.Experts);
      Mix_Count (Item.Settings.Experts_Used);
      Mix_Count (Repack_Mode'Pos (Item.Packing));

      if Item.Settings.Kind = Inkling2_Loop then
         declare
            Shape : Inkling_Configuration renames Item.Settings.Inkling;
            procedure Scalar (Value : Real) is
            begin
               Mix (Interfaces.Unsigned_64 (N.Bits (Value)));
            end Scalar;
         begin
            Mix_Count (Shape.First_Layer);
            Mix_Count (Shape.End_Layer);
            Mix_Count (Shape.Iterations);
            Mix_Count (Shape.Runtime_Layers);
            Mix_Count (Shape.Block_Size);
            Mix_Count (Shape.Gate_Rank);
            Mix_Count (Shape.Relative_Width);
            Mix_Count (Shape.Relative_Extent);
            Mix_Count (Shape.Convolution_Length);
            Mix_Count (Shape.Padded_Vocabulary);
            Mix_Count (Shape.Log_Scale_Floor);
            Scalar (Shape.QK_Clip);
            Scalar (Shape.Relative_Clip);
            Scalar (Shape.Log_Scale_Alpha);
            Scalar (Shape.Gate_Softcap);
            Scalar (Shape.Up_Softcap);
            Scalar (Item.Settings.Epsilon);
            Scalar (Item.Settings.Expert_Scale);
            Scalar (Item.Settings.Logit_Cap);
            for Index in 0 .. Item.Settings.Layers - 1 loop
               Mix_Count (Boolean'Pos (Item.Settings.Window_Layers (Index)));
            end loop;
         end;
      end if;

      --  And whatever has been merged into the weights since, because a
      --  model with an adapter in it is not the model its file describes.
      Mix (Item.Adapted);

      --  And the weights themselves, by their size and a sample. Reading
      --  all of them would be a second pass over a model at every load for
      --  a number only a saved session uses.
      if Item.Weights_Base /= System.Null_Address then
         Mix (Interfaces.Unsigned_64 (Item.Weights_Span));

         --  Sampled once a load: a saved session read at the start of a
         --  run and one written at its end ask the same.
         if Item.Samples /= null and then not Item.Samples.Taken then
            declare
               --  Through the weights wherever they are: the copy when
               --  there is one, the file's own pages when there is not.
               --  Reading the arena directly was what this did, and the
               --  arena is null for a model that was never copied.
               Held : B.Byte_Array (1 .. Item.Weights_Span)
                 with Import, Address => Item.Weights_Base;

               Step : constant B.Byte_Count :=
                 B.Byte_Count'Max (1, Item.Weights_Span / 4096);
               At_Byte : B.Byte_Count := 0;
               Count   : B.Byte_Count := 0;
            begin
               --  A page apiece and not the pages around it: the file's
               --  pages a device holds have gone back, and read as a
               --  mapping usually is, these four thousand bytes read half
               --  a gigabyte and took Qwen3 8B's saved session 14 s.
               Model_Runner.Zeroed_Storage.Expect_Scattered
                 (Item.Weights_Base,
                  System.Storage_Elements.Storage_Count (Item.Weights_Span),
                  Scattered => True);

               --  Every sample asked for at once, then read: one after
               --  another, each waited for the drive alone, 0.65 s of
               --  qwen3.6's start, and 0.03 asked together.
               declare
                  Ahead : B.Byte_Count := 0;
                  Asked : B.Byte_Count := 0;
               begin
                  while Ahead < Item.Weights_Span
                    and then Asked < Item.Samples.Bytes'Length
                  loop
                     Asked := Asked + 1;
                     Model_Runner.Zeroed_Storage.Fetch_Soon
                       (Held (Held'First + Ahead)'Address, 1);
                     Ahead := Ahead + Step;
                  end loop;
               end;

               while At_Byte < Item.Weights_Span
                 and then Count < Item.Samples.Bytes'Length
               loop
                  Count := Count + 1;
                  Item.Samples.Bytes (Count) := Held (Held'First + At_Byte);
                  At_Byte := At_Byte + Step;
               end loop;
               Model_Runner.Zeroed_Storage.Expect_Scattered
                 (Item.Weights_Base,
                  System.Storage_Elements.Storage_Count (Item.Weights_Span),
                  Scattered => False);
               Item.Samples.Count := Count;
               Item.Samples.Taken := True;
            end;
         end if;

         for Index in 1 .. Item.Samples.Count loop
            Mix (Interfaces.Unsigned_64 (Item.Samples.Bytes (Index)));
         end loop;
      end if;

      return Digest;
   end Fingerprint;

   --  Inkling caches also bind activation arithmetic. The rest of the
   --  established snapshot format and other architectures' identities stay
   --  unchanged; a precision change requires rebuilding the token prefix.
   function Cache_Identity (Source : Model'Class; Item : Session) return Interfaces.Unsigned_64 is
      Result : Interfaces.Unsigned_64 := Fingerprint (Source);
   begin
      if Source.Settings.Kind = Inkling2_Loop then
         for Rounded of Item.Arithmetic loop
            Result := (Result xor Interfaces.Unsigned_64 (Boolean'Pos (Rounded))) * 16#0000_0100_0000_01B3#;
         end loop;
      end if;
      return Result;
   end Cache_Identity;

   --------------
   -- Snapshot --
   --------------

   --  Make room in every layer that slides a window for the positions up
   --  to Upto.
   --
   --  A layer that slides holds the window and a margin. When a run of
   --  positions has passed the end of what it holds, what the window still
   --  needs is moved down to the front and the layer's origin moves with
   --  it. Nothing else in the engine knows this happened: a position is
   --  asked for by Cell_Of everywhere, and the blend takes cells rather
   --  than positions, so the arithmetic is the arithmetic it was.
   --
   --  How often, and how much: the margin is a window again or a batch,
   --  whichever is larger, so a layer slides about once every margin
   --  positions and moves at most a window of rows when it does. That is
   --  about one row moved for every row written, against the six hundred
   --  megabytes of weights a token reads.
   --  Positions a slide keeps past the window, for a rewind to land in:
   --  a drafted round's worth and more. A windowed layer's cells hold the
   --  window, these and a batch: kept to the window and a batch alone, a
   --  slide before a batch of more than 512 - 64 positions left the batch's
   --  last cells past the end -- gemma-3-4b stopped with a range check on
   --  any prompt whose last batch ran from 1,536 past 1,985.
   Rewind_Slack : constant := 64;

   --  And a page's worth more, the default page's: a paged layer slides
   --  by letting whole pages go, so it keeps what the window wants down
   --  to the page it begins in. A larger page than this slides as a
   --  block does, through the host.
   Slide_Page : constant := 16;

   --  Positions a windowed layer keeps past the window and the slack for
   --  a turn checkpoint to stay restorable (Inkling_Replay asks that every
   --  sliding layer still hold the window before it). Inkling's prompt
   --  checkpoints sit a tool result or more behind the newest position;
   --  kept to the slack alone, a slide left them out of reach whenever it
   --  fell just before an edit, and a 33,187-token session rebuilt all of
   --  its prefix for an edit 380 tokens from the end. Attention still
   --  reads the window only; the cost is the cells, 20 layers of 2,048
   --  positions (47 MB at Q4T, 168 MB at f16).
   function Checkpoint_Reach (Settings : Configuration) return Natural
   is (if Settings.Kind = Inkling2_Loop then 2048 else 0);

   procedure Make_Room
     (Item     : in out Session;
      Settings : Configuration;
      Upto     : Element_Count);

   procedure Make_Room
     (Item     : in out Session;
      Settings : Configuration;
      Upto     : Element_Count)
   is separate;

   --  The device's cache this session holds given back: its pages, its
   --  block and its seat, and the buffers once nobody holds any. What
   --  Close does, and what Adopt does before it fills the host's copy --
   --  a session that kept its seat took no block again, and the device
   --  attended over the conversation it had held before.
   procedure Give_Back_Device_Cache (Item : in out Session);

   procedure Snapshot
     (Item   : in out Session;
      Source : Model'Class;
      Into   : out B.Byte_Array_Access;
      Status : out E.Error_Info)
   is separate;

   -----------
   -- Adopt --
   -----------

   procedure Adopt
     (Item   : in out Session;
      Source : Model'Class;
      From   : B.Byte_Array;
      Status : out E.Error_Info)
   is separate;

   --  How many positions a layer holds at a capacity: none for a linear
   --  layer of the stack, which keeps a state; a window, a batch, the
   --  slack a slide keeps for a rewind and a page for a layer that
   --  slides; the whole context otherwise. Open lays the cache out by it and the plans count
   --  by it, so the two cannot drift: the plan's margin was a batch while
   --  Open's had the rewind slack beside it, and a windowed model planned
   --  sixty-four positions a sliding layer short.
   --
   --  The margin past the window is a batch, because a batch is written
   --  before anything reads it and the room has to hold one whole, and
   --  the slack a slide keeps for a rewind beside it. Not more: what a
   --  slide costs is a window of rows moved every margin positions, and
   --  a larger margin would buy fewer slides for a bigger cache, which is
   --  the trade this refuses.
   --
   --  Except in a hybrid. Its linear layers cannot be walked back, so a
   --  conversation's next turn rewinds to the checkpoint kept before the
   --  answer -- the whole answer behind, and the tool's reply after it
   --  -- and a sliding layer must still hold the window before that
   --  point. Slid, it did not: LFM3 read its whole conversation again at
   --  every step of an agent's task, 254,793 positions read and 7,763
   --  kept. Its windowed layers keep the whole context, as its others do;
   --  five of its eleven attention layers, under twice its cache.
   --  One bounded injection batch and an eight-position draft block.
   function DSpark_Work_Room (Settings : Configuration; Capacity : Natural) return Element_Count is
      H : constant Element_Count := Element_Count (Settings.Embedding);
      Q : constant Element_Count := Element_Count (Settings.Heads * Settings.Head_Size);
      KV : constant Element_Count := Element_Count (Settings.KV_Heads * Settings.Head_Size);
      F : constant Element_Count := Element_Count (Settings.Feed_Forward);
      V : constant Element_Count := Element_Count (Settings.Vocabulary);
      R : constant Element_Count := Element_Count (Settings.DSpark.Markov_Rank);
   begin
      return 8 * Element_Count (Settings.Head_Size) + 512 * H + 34 * H + 16 * Q + 16 * KV + 16 * F + 9 * V + 8 * R
        + 8 * Element_Count'Min (4, Element_Count (Settings.Group_Size))
          * (Element_Count (Capacity) + 8 + 64 * Element_Count (Settings.Head_Size));
   end DSpark_Work_Room;

   function Layer_Cells
     (Settings : Configuration;
      Capacity : Natural;
      Layer    : Natural) return Natural
   is (if Settings.Kind = DFlash then Capacity
       elsif Settings.Kind = Qwen4_Exp then 0
       elsif Layer < Settings.Layers and then Linear (Settings, Layer) then 0
       elsif Layer < Runtime_Layers (Settings) and then Settings.Window > 0
         and then Slides (Settings, Layer)
         and then Linear_Ordinal (Settings, Settings.Layers) = 0
       then Natural'Min
              (Capacity,
               Settings.Window + Window_Margin (Settings) + Rewind_Slack
               + Checkpoint_Reach (Settings) + Slide_Page)
       else Capacity);

   ------------------
   -- Plan_Session --
   ------------------

   procedure Plan_Session
     (Item : Model; Context : Natural; Plan : out Mem.Session_Plan; Status : out E.Error_Info;
      Cache : Cache_Precision := Exact; Values : Value_Precision := Same_As_Keys) is
   begin
      Plan_Session (Item, Context, Plan, Status, Cache, Values, Query_Rows => 8);
   end Plan_Session;

   procedure Plan_Session
     (Item    : Model;
      Context : Natural;
      Plan    : out Mem.Session_Plan;
      Status  : out E.Error_Info;
      Cache   : Cache_Precision := Exact;
      Values  : Value_Precision := Same_As_Keys;
      Query_Rows : Positive) is
   begin
      Plan_For (Item.Settings, Context, Plan, Status, Cache, Values, Query_Rows);
      if E.Is_Ok (Status) and then Item.Runtime_Pairs /= null then
         declare
            Extra : constant Interfaces.Unsigned_64 :=
              4 * Interfaces.Unsigned_64 (Runtime_Tile)
              * (Interfaces.Unsigned_64 (Item.Runtime_Rank) + Interfaces.Unsigned_64 (Item.Runtime_Rows));
         begin
            if Plan.Activation_Bytes > Interfaces.Unsigned_64'Last - Extra then
               Status := E.Make (E.Memory_Plan_Overflow);
               Plan.Valid := False;
               return;
            end if;
            Plan.Activation_Bytes := Plan.Activation_Bytes + Extra;
            Mem.Finalize_Session_Plan (Plan, Status);
         end;
      end if;
   end Plan_Session;

   ----------------------
   -- Cache_Compatible --
   ----------------------

   function Cache_Compatible
     (Settings : Configuration;
      Cache    : Cache_Precision) return Boolean
   is
   begin
      if Settings.Kind = DFlash and then Cache /= Exact then
         return False;
      end if;
      if Settings.Kind = Inkling2_Loop and then Cache not in Exact | Halved | Transformed_Fourth then
         return False;
      end if;
      if Cache /= Transformed_Fourth then
         return True;
      elsif Settings.Layers = 0 then
         return False;
      end if;

      for Layer in 0 .. Settings.Layers - 1 loop
         if Head_Of (Settings, Layer) mod Natural (Q4T.Group_Size) /= 0 then
            return False;
         end if;
      end loop;
      return True;
   end Cache_Compatible;

   ---------------
   -- Plan_For --
   ---------------

   procedure Plan_For
     (Settings : Configuration; Context : Natural; Plan : out Mem.Session_Plan; Status : out E.Error_Info;
      Cache : Cache_Precision := Exact; Values : Value_Precision := Same_As_Keys) is
   begin
      Plan_For (Settings, Context, Plan, Status, Cache, Values, Query_Rows => 8);
   end Plan_For;

   procedure Plan_For
     (Settings : Configuration;
      Context  : Natural;
      Plan     : out Mem.Session_Plan;
      Status   : out E.Error_Info;
      Cache    : Cache_Precision := Exact;
      Values   : Value_Precision := Same_As_Keys;
      Query_Rows : Positive)
   is
      Capacity : constant Natural :=
        (if Context = 0 then Settings.Context_Length else Context);

      --  How many positions the layers hold between them.
      --
      --  It was layers times capacity, because every layer held the whole
      --  context. A layer that slides a window holds the window and a
      --  margin instead, and this counts what Open will allocate rather
      --  than what it used to -- the two must agree, or a plan refuses a
      --  session that would have fitted or admits one that will not.
      --
      --  The rule is stated once, here and in Open, and the two are held
      --  together by a test that opens a session and compares what it took
      --  against what this said.
      function Cells_Of (Layer : Natural) return Natural
      is (Layer_Cells (Settings, Capacity, Layer));

      function Positions return Interfaces.Unsigned_64;

      function Positions return Interfaces.Unsigned_64 is
         Total : Interfaces.Unsigned_64 := 0;
      begin
         for Layer in 0 .. Runtime_Layers (Settings) + Settings.Next_Layers - 1 loop
            Total := Total + Interfaces.Unsigned_64 (Cells_Of (Layer));
         end loop;
         return Total;
      end Positions;

      --  What the linear layers hold instead: a state a value head and
      --  the convolution's memory, each layer, in binary32.
      function Linear_Bytes return Interfaces.Unsigned_64 is
         Count : Natural := 0;
      begin
         for Layer in 0 .. Settings.Layers - 1 loop
            if Linear (Settings, Layer) then
               Count := Count + 1;
            end if;
         end loop;
         return Interfaces.Unsigned_64 (Count)
           * (Interfaces.Unsigned_64 (Settings.Value_Heads)
              * Interfaces.Unsigned_64 (Settings.State_Size)
              * Interfaces.Unsigned_64 (Settings.State_Size)
              + Interfaces.Unsigned_64 (Natural'Max (Settings.Conv_Kernel, 1) - 1)
                * Interfaces.Unsigned_64 (Mix_Width (Settings)))
           * 4;
      end Linear_Bytes;

      --  positions * kv heads * head size * bytes * 2, entirely in checked
      --  arithmetic so that an implausible request is reported as an
      --  overflow rather than wrapping into a small allocation.
      --  The keys' side and the values', each at its own storage.
      Room : constant A.Checked :=
        (A.To_Checked (Positions)
         * A.To_Checked (Interfaces.Unsigned_64 (Key_Row_Width (Settings)))
         * A.To_Checked (Cache_Element_Sixteenths (Cache))
         + A.To_Checked (Positions)
           * A.To_Checked
               (Interfaces.Unsigned_64 (Stored_Values (Settings, Cache, Values)))
           * A.To_Checked (Cache_Element_Sixteenths (Values_Held (Cache, Values))))
        / A.To_Checked (Interfaces.Unsigned_64'(16));
   begin
      Plan := (others => <>);

      if Query_Rows not in 8 | 16 then
         Status := E.Make (E.Arch_Unsupported_Feature);
         E.Add_Text (Status, "feature", "inkling2_loop.query_rows", E.Param_Identifier);
         return;
      end if;

      if Settings.Kind = Inkling2_Loop
        and then (Cache not in Exact | Halved | Transformed_Fourth
                  or else (if Cache = Transformed_Fourth then Values_Held (Cache, Values) /= Fourth
                           else Values_Held (Cache, Values) not in Exact | Halved))
      then
         Status := E.Make (E.Arch_Unsupported_Feature);
         E.Add_Text (Status, "feature", "inkling2_loop.cache_precision", E.Param_Identifier);
         return;
      end if;

      --  The host experiment rotates flat query and key rows in groups of
      --  thirty-two. Keep every head boundary on a group boundary until an
      --  arbitrary-width session layout is specified. Plan and Open share
      --  this refusal so a plan never promises a session Open cannot make.
      if not Cache_Compatible (Settings, Cache) then
         Status := E.Make (E.Arch_Unsupported_Feature);
         E.Add_Text
           (Status, "feature",
            "q4t cache with a head width not divisible by 32",
            E.Param_Identifier);
         return;
      end if;

      if not A.Is_Valid (Room) then
         Status := E.Make (E.Memory_Plan_Overflow);
         return;
      end if;

      if Settings.Kind = DFlash and then
        (Cache /= Exact or else Values_Held (Cache, Values) /= Exact)
      then
         Status := E.Make (E.Arch_Unsupported_Feature);
         E.Add_Text (Status, "feature", "dflash.cache_precision", E.Param_Identifier);
         return;
      end if;

      Plan.KV_Cache_Bytes := A.Value (Room) + Linear_Bytes;

      --  Qwen4 keeps its states and caches apart (Open_Qwen4), in binary32.
      if Settings.Kind = Qwen4_Exp then
         for Which in Qwen4_Kept_Room loop
            Plan.KV_Cache_Bytes := Plan.KV_Cache_Bytes
              + 4 * Interfaces.Unsigned_64 (Qwen4_Room_Size (Settings, Capacity, Which));
         end loop;
      end if;
      Plan.Activation_Bytes :=
        Interfaces.Unsigned_64 (Settings.Embedding) * 4 * 4;
      if Settings.Kind = Inkling2_Loop then
         --  Convolution history and the rollback copy are independent of
         --  context length. Include the bounded adapter workspace as well.
         Plan.Activation_Bytes := Plan.Activation_Bytes
           --  Read-only per-visit expert descriptors coexist with the workers.
           + Interfaces.Unsigned_64 (Settings.Experts)
             * Interfaces.Unsigned_64 (Expert'Size / System.Storage_Unit)
           --  Each logical visit owns a bounded, exact-key CPU scheduling plan.
           + Interfaces.Unsigned_64 (Settings.Inkling.Runtime_Layers)
             * (Interfaces.Unsigned_64 (Inkling_Route_Plan'Size / System.Storage_Unit)
                + 4 * Interfaces.Unsigned_64 (96 * Settings.Experts_Used + 7 * Settings.Experts + 80))
           --  Extra score rows for the selected bounded compressed-attention tile.
           + Interfaces.Unsigned_64 (Settings.Heads) * Interfaces.Unsigned_64 (Capacity)
             * Interfaces.Unsigned_64 ((Query_Rows - 1) * 4)
           + Interfaces.Unsigned_64 (Inkling_Conv_Room (Settings)) * 8
           + 128 * 1024 * 1024 --  Bounded physical quantization scale tables.
           + Interfaces.Unsigned_64 (Settings.Layers)
             * Interfaces.Unsigned_64 (Inkling_Weight_Role'Pos (Inkling_Weight_Role'Last) + 1) * 16
           + Interfaces.Unsigned_64 (Settings.Layers) * Interfaces.Unsigned_64 (Settings.Experts) * 16
           --  Four additional call-boundary checkpoints and retained worker scratch.
           + Interfaces.Unsigned_64 (Inkling_Conv_Room (Settings)
               + 2 * Element_Count (Settings.Embedding) + Element_Count (Settings.Vocabulary)) * 16
           --  Two shared layer buffers coexist with worker/head packing.
           + 3 * Interfaces.Unsigned_64 (Max_Batch) * Interfaces.Unsigned_64 (Settings.Embedding)
           + 2 * Interfaces.Unsigned_64 (Workers_CPU.Packed_Rows'Size / System.Storage_Unit)
           --  Compact verification retains eight normalized rows and bounded output tiles.
           + 8 * Interfaces.Unsigned_64 (Settings.Embedding) * 4
           + Interfaces.Unsigned_64 (Workers_CPU.Max_Workers + 1) * 8 * 128 * 4
           --  Integer chunks hold up to 32 members. Reserve the four
           --  F32 rooms and coexisting packed input/down workspaces.
           + Interfaces.Unsigned_64 (Workers_CPU.Max_Workers + 1) * 2
             * Interfaces.Unsigned_64 (Workers_CPU.Packed_Rows'Size / System.Storage_Unit)
           + Interfaces.Unsigned_64 (Workers_CPU.Max_Workers + 1) * 32 * 12
             * Interfaces.Unsigned_64 (Settings.Embedding + Natural'Max (Settings.Expert_Feed, Settings.Shared_Feed))
           + Interfaces.Unsigned_64 (2 * Settings.Embedding + Settings.Vocabulary) * 4
           + Interfaces.Unsigned_64 (Settings.Embedding) * 4 * 48
           + Interfaces.Unsigned_64 (Settings.Heads)
             * Interfaces.Unsigned_64 (Settings.Head_Size + Settings.Inkling.Relative_Width) * 4 * 8
           + Interfaces.Unsigned_64 (Settings.Inkling.Gate_Rank) * 4 * 8
           --  Lazy physical-layer tables; independent of logical visits.
           + Interfaces.Unsigned_64 (Settings.Layers) * 4 *
             (4 * Interfaces.Unsigned_64 (Settings.Embedding)
              + Interfaces.Unsigned_64 (Settings.Heads)
                * Interfaces.Unsigned_64 (Settings.Head_Size + Settings.Inkling.Relative_Width)
              + Interfaces.Unsigned_64 (Settings.Inkling.Convolution_Length)
                * Interfaces.Unsigned_64 (2 * Settings.KV_Heads * Settings.Head_Size + 2 * Settings.Embedding)
              + Interfaces.Unsigned_64 (Natural'Min
                  (Capacity, Natural'Max (Settings.Window, Settings.Inkling.Relative_Extent)))
                * Interfaces.Unsigned_64 (Settings.Inkling.Relative_Width))
           + Interfaces.Unsigned_64 (Settings.Layers)
             * Interfaces.Unsigned_64 (Inkling_Weight_Role'Pos (Inkling_Weight_Role'Last) + 1) * 16
           + Interfaces.Unsigned_64 (Settings.Layers) * Interfaces.Unsigned_64 (Settings.Experts) * 16;
      end if;
      if Settings.Kind = DFlash then
         Plan.Activation_Bytes := Plan.Activation_Bytes
           + 24 * Interfaces.Unsigned_64
               (Natural'Max (Settings.Heads * Settings.Head_Size,
                             Natural'Max (Settings.Embedding, Settings.Feed_Forward)))
           + Interfaces.Unsigned_64 (Workers_CPU.Packed_Rows'Size / System.Storage_Unit)
           + 8 * 8 * 128 * 4 --  Bounded projection/residual worker tiles.
           + Interfaces.Unsigned_64 (Workers_CPU.Max_Workers + 1) * 512 * 4 --  Greedy correction tiles.
           + 4 * (Interfaces.Unsigned_64 (DSpark_Work_Room (Settings, Capacity))
                  + Interfaces.Unsigned_64 (Settings.Embedding)
                    * (2048 + Interfaces.Unsigned_64 (Capacity)));
      end if;
      Plan.Batch_Bytes :=
        Interfaces.Unsigned_64 (Feed_Width (Settings)) * 4 * 2
        + Interfaces.Unsigned_64 (Settings.Experts) * 4
        + (if Settings.Experts > 0
           then Interfaces.Unsigned_64 (Settings.Embedding) * 4 * 2
           else 0);
      Plan.Logits_Bytes := Interfaces.Unsigned_64 (Settings.Vocabulary) * 4;
      Plan.Sampling_Bytes := Plan.Logits_Bytes;
      Plan.Token_History_Bytes := Interfaces.Unsigned_64 (Capacity) * 4;
      if Settings.Kind = Inkling2_Loop then
         Plan.Token_History_Bytes := Plan.Token_History_Bytes * 2;
      end if;
      Plan.Decoder_Bytes := 64;
      Plan.Stop_Bytes := 4096;
      Plan.Rendering_Bytes := 0;

      Mem.Finalize_Session_Plan (Plan, Status);
   end Plan_For;

   --  The fewest positions a context nobody named is cut down to.
   Least_Context : constant := 1024;

   --  What the device keeps of a cache that holds every position as
   --  binary32 or halves, at a capacity: the copy and the tables' front
   --  for a paged session in halves; the binary32 rows beside them for one
   --  in binary32 or with sinks; both for a block, unless its binary32
   --  would not fit one buffer and the model has no sinks, when the copy
   --  alone. See Session_Needs.
   function Device_Copy_Bytes
     (Settings : Configuration;
      Capacity : Natural;
      Held     : Cache_Precision;
      Paged    : Boolean) return Interfaces.Unsigned_64
   is
      subtype U64 is Interfaces.Unsigned_64;

      Row   : constant U64 :=
        U64 (Key_Row_Width (Settings))
        + U64 (Stored_Values (Settings, Held));
      Sinks : constant U64 := U64 (Sink_Footprint (Settings));

      --  Every layer's cells by its own row: the keys' row alone where its
      --  values are packed into it (Packs_Values).
      Elements_Held : U64 := 0;
   begin
      for Layer in 0 .. Runtime_Layers (Settings) + Settings.Next_Layers - 1 loop
         declare
            Here : constant U64 := U64 (Layer_Cells (Settings, Capacity, Layer));
            Cells : constant U64 :=
              (if Paged
               then (Here + U64 (Page_Positions) - 1)
                    / U64 (Page_Positions) * U64 (Page_Positions)
               else Here);
         begin
            Elements_Held := Elements_Held
              + Cells
                * (if Packs_Values (Settings, Layer, Held, Paged)
                   then U64 (Key_Row_Width (Settings))
                   else Row);
         end;
      end loop;

      declare
         Elements : constant U64 := Elements_Held;
         Front    : constant U64 := (if Paged then U64 (Page_Front) else 0);
         Bound    : constant U64 := Model_Runner.Backend.Device.Cache_Bound;
         Tables   : constant U64 := U64 (Model_Runner.Backend.Device.Table_Room);
      begin
         return
           (if Paged
            then (if Sinks = 0 and then Held = Halved
                  then Front * 4 + (Front + Elements) * 2
                  else (Front + Elements + Sinks) * 4 + (Front + Elements) * 2)
            elsif Sinks = 0 and then Bound > 0
              and then (Elements + Tables) * 4 > Bound
            then Elements * 2
            else (Elements + Tables + Sinks) * 4 + Elements * 2);
      end;
   end Device_Copy_Bytes;

   --------------------
   -- Room_For_Cache --
   --------------------

   procedure Room_For_Cache (Item : Session; Upto : Natural) is
      subtype U64 is Interfaces.Unsigned_64;
      Owner : access Model'Class renames Item.Owner;

      function Bytes_Of (View : T.View) return U64
      is (U64 (View.Rows) * U64 (T.Row_Bytes (View)));
   begin
      if Owner = null
        or else Owner.Feed_Room = 0
        or else Owner.Layers = null
        or else Item.Held not in Exact | Halved
      then
         return;
      end if;

      declare
         --  What the cache will take at Upto, and what the device holds
         --  for it now: a reserve only grows, and a cache grown for a long
         --  conversation is still there after it.
         Need : constant U64 :=
           Device_Copy_Bytes (Owner.Settings, Upto, Item.Held, Item.Paged);
         Held : constant U64 := Model_Runner.Backend.Device.Cached_Bytes;

         --  And what a step up holds while it is made: the old cache and
         --  the new, with its room to grow, until the old is copied and
         --  given back. Counted as the cache, a step past the room would
         --  have failed its allocation and left the session attending on
         --  the processor; a layer goes first instead.
         Cache : constant U64 :=
           (if Need > Held then Held + Need + U64'Min (Need / 4, 2 ** 29)
            else Held);

         --  Room a layer must leave to come back, so that one coming back
         --  is not the next to go.
         Slack : constant U64 := 2 ** 29;
      begin
         --  Back to the device, lowest first -- the last that went -- where
         --  the cache the device holds now leaves its room and the slack:
         --  after a long conversation the cache is given back, and the
         --  layers that made room for it need not stay on the processor.
         for Index in Owner.Layers.all'Range loop
            declare
               L    : Layer renames Owner.Layers.all (Index);
               None : T.View;
               Size : constant U64 :=
                 (if L.Host_Feed and then T.Is_Present (L.File_Gate)
                  then Bytes_Of (L.File_Gate) + Bytes_Of (L.File_Up) + Bytes_Of (L.File_Down)
                  else 0);
            begin
               if Size > 0 then
                  --  Room for the cache held now and a step's copy of it,
                  --  so that a layer back is not the next step's to send.
                  exit when Owner.Feed_Weights + Size + Held * 2 + Slack
                              > Owner.Feed_Room;
                  L.Panel_Gate := L.Gate;
                  L.Panel_Up := L.Up;
                  L.Panel_Down := L.Down;
                  L.Gate := L.File_Gate;
                  L.Up := L.File_Up;
                  L.Down := L.File_Down;
                  L.File_Gate := None;
                  L.File_Up := None;
                  L.File_Down := None;
                  L.Host_Feed := False;
                  Owner.Feed_Weights := Owner.Feed_Weights + Size;
                  Model_Runner.Backend.Device.Fit_Budget (Owner.Feed_Weights);
                  Owner.Able := Model_Runner.Backend.Device.Describe;
               end if;
            end;
         end loop;

         --  From the top, as Prepare splits: one layer's feed-forward at a
         --  time to the processor, its file's matrices given back, until
         --  the cache and what is left fit.
         for Index in reverse Owner.Layers.all'Range loop
            exit when Owner.Feed_Weights + Cache <= Owner.Feed_Room;
            declare
               L    : Layer renames Owner.Layers.all (Index);
               None : T.View;
            begin
               if T.Is_Present (L.Panel_Gate) and then not L.Host_Feed then
                  L.File_Gate := L.Gate;
                  L.File_Up := L.Up;
                  L.File_Down := L.Down;
                  L.Gate := L.Panel_Gate;
                  L.Up := L.Panel_Up;
                  L.Down := L.Panel_Down;
                  L.Panel_Gate := None;
                  L.Panel_Up := None;
                  L.Panel_Down := None;
                  L.Host_Feed := True;
                  Model_Runner.Backend.Device.Give_Back (L.File_Gate);
                  Model_Runner.Backend.Device.Give_Back (L.File_Up);
                  Model_Runner.Backend.Device.Give_Back (L.File_Down);
                  Owner.Feed_Weights := Owner.Feed_Weights
                    - U64'Min (Owner.Feed_Weights,
                               Bytes_Of (L.File_Gate) + Bytes_Of (L.File_Up)
                               + Bytes_Of (L.File_Down));
                  Model_Runner.Backend.Device.Fit_Budget (Owner.Feed_Weights);
                  Owner.Able := Model_Runner.Backend.Device.Describe;
               end if;
            end;
         end loop;
      end;
   end Room_For_Cache;

   --  What a session planned so holds: the plan, which is the host's
   --  cache at the precision the host keeps it and everything beside it,
   --  and on a device the device's cache too -- an integrated part's
   --  memory is the host's, and both come out of it.
   --
   --  The device's is counted as the reserve will make it, buffer by
   --  buffer. A paged session asking for halves keeps the copy and the
   --  tables' front; one asking for binary32, or a model with sinks,
   --  keeps the binary32 rows beside the copy; a block keeps both unless
   --  its binary32 would not fit one buffer and the model has no sinks,
   --  when it keeps the copy alone. A packed cache keeps its bytes and
   --  the room a layer unpacks into. A paged cache is counted at its
   --  pages: the quarter more the reserve makes as it grows is taken only
   --  where the device's budget allows, and that budget is its guard.
   --  Counted as a half of the plan, the
   --  default paged session -- whose plan is in halves already -- was
   --  counted at half its device copy, and a block at a third of what it
   --  took.
   --  What the device holds for a session's cache, as Session_Needs counts
   --  it; see there.
   function Device_Cache_Bytes
     (Settings : Configuration;
      Plan     : Mem.Session_Plan;
      Capacity : Natural;
      Held     : Cache_Precision;
      Paged    : Boolean) return Interfaces.Unsigned_64
   is
      subtype U64 is Interfaces.Unsigned_64;

      Row   : constant U64 :=
        U64 (Key_Row_Width (Settings))
        + U64 (Stored_Values (Settings, Held));
      Sinks : constant U64 := U64 (Sink_Footprint (Settings));

      --  The widest layer's positions.
      Widest  : U64 := 0;
   begin
      if Settings.Kind = Inkling2_Loop then
         return 0;
      end if;
      for Layer in 0 .. Settings.Layers + Settings.Next_Layers - 1 loop
         Widest :=
           U64'Max (Widest, U64 (Layer_Cells (Settings, Capacity, Layer)));
      end loop;

      declare
         Front    : constant U64 := (if Paged then U64 (Page_Front) else 0);
         Tables   : constant U64 := U64 (Model_Runner.Backend.Device.Table_Room);
      begin
         return
           (case Held is
              when Eighth | Fourth | Float_Eighth | Transformed_Fourth =>
                --  The packed words in the binary32 buffer: paged, a copy
                --  of every page beside them and the tables' front in
                --  both; a block, the room a layer unpacks into.
                (if Paged
                 then Front * 6 + (Plan.KV_Cache_Bytes + Sinks * 4) * 3 / 2
                 else Plan.KV_Cache_Bytes + (Tables + Sinks) * 4 + Widest * Row * 2),
              when Exact | Halved =>
                Device_Copy_Bytes (Settings, Capacity, Held, Paged)
              );
      end;
   end Device_Cache_Bytes;

   function Session_Needs
     (Source   : Model'Class;
      Plan     : Mem.Session_Plan;
      Capacity : Natural;
      Held     : Cache_Precision;
      Paged    : Boolean) return Interfaces.Unsigned_64 is
   begin
      if Model_Runner.Backend."/="
           (Source.Able.Kind, Model_Runner.Backend.Backend_Device)
      then
         return Plan.Total_Resident;
      end if;

      return Plan.Total_Resident
        + Device_Cache_Bytes (Source.Settings, Plan, Capacity, Held, Paged);
   end Session_Needs;

   -----------------
   -- Device_Room --
   -----------------

   function Device_Kept_Back
     (Settings : Configuration;
      Context  : Natural;
      Cache    : Cache_Precision := Exact;
      Paged    : Boolean := True) return Interfaces.Unsigned_64
   is
      subtype U64 is Interfaces.Unsigned_64;

      --  A hybrid's states, five deep: a drafted round's rewind.
      State_Slots : constant := 5;

      Plan     : Mem.Session_Plan;
      Planning : E.Error_Info;

      States : constant U64 :=
        (if Hybrid (Settings.Kind)
         then U64 (State_Slots)
              * U64 (State_Room (Settings) + Conv_Room (Settings)) * 4
         else 0);
   begin
      if Context = 0 then
         return 0;
      end if;

      Plan_For (Settings, Context, Plan, Planning, Cache => Cache);
      if E.Is_Error (Planning) then
         return 0;
      end if;

      --  The device's own copy of the cache, which is not the host's plan:
      --  binary32 rows paged beside a half-precision copy are six bytes an
      --  element where the plan says four.
      return Device_Session_Margin + States
        + Device_Cache_Bytes (Settings, Plan, Context, Cache, Paged);
   end Device_Kept_Back;

   function Device_Room
     (Settings : Configuration;
      Context  : Natural;
      Cache    : Cache_Precision := Exact;
      Paged    : Boolean := True) return Interfaces.Unsigned_64
   is
      subtype U64 is Interfaces.Unsigned_64;

      Budget : constant U64 := Model_Runner.Backend.Device.Budget_Bytes;
      Heaps  : constant U64 :=
        (if Budget > 0
         then U64'Min (Budget, Model_Runner.Backend.Device.Heap_Bytes)
         else Model_Runner.Backend.Device.Heap_Bytes);
      Kept   : constant U64 :=
        Device_Kept_Back (Settings, Context, Cache, Paged);
   begin
      if Context = 0 or else Heaps = 0 or else Kept = 0
        or else Heaps <= Kept
      then
         return 0;
      end if;
      return Heaps - Kept;
   end Device_Room;

   ----------
   -- Open --
   ----------

   procedure Open
     (Item : in out Session; Source : in out Model'Class; Context : Natural := 0;
      Session_Bounds : Model_Runner.Limits.Session_Limits := Model_Runner.Limits.Default_Session_Limits;
      Workers : Workers_CPU.Pool_Reference := null; Cache : Cache_Precision := Exact;
      Status : out E.Error_Info; Values : Value_Precision := Same_As_Keys; Paged : Boolean := False) is
   begin
      Open (Item, Source, Context, Session_Bounds, Workers, Cache, Status, Values, Paged, Query_Rows => 8);
   end Open;

   procedure Open
     (Item           : in out Session;
      Source         : in out Model'Class;
      Context        : Natural := 0;
      Session_Bounds : Model_Runner.Limits.Session_Limits :=
        Model_Runner.Limits.Default_Session_Limits;
      Workers        : Workers_CPU.Pool_Reference := null;
      Cache          : Cache_Precision := Exact;
      Status         : out E.Error_Info;
      Values         : Value_Precision := Same_As_Keys;
      Paged          : Boolean := False;
      Query_Rows     : Positive)
   is separate;

   ----------------------------
   -- Give_Back_Device_Cache --
   ----------------------------

   procedure Give_Back_Device_Cache (Item : in out Session) is
   begin
      Item.Inkling_Device_Base := Element_Count'Last;
      if Item.Inkling_Device_Marks /= null then
         Item.Inkling_Device_Marks.all := [others => Element_Count'Last];
      end if;
      --  The pages of the device's cache this session held, given back --
      --  every slot it owns, wherever they are -- and the buffer let go
      --  once nobody holds a page, as a block does. Not cleared: a page
      --  taken again is written over or holds nothing committed.
      if Item.Paged_In and then Item.Pages /= null and then Page_Elements > 0
      then
         Release_Session_Pages (Item'Unchecked_Access);

         if (for all Owner of Page_Owner => Owner = null)
           and then (for all Holder of Block_Holder => Holder = null)
         then
            Model_Runner.Backend.Device.Release_Cache;
         end if;
      end if;

      --  The block of the device's cache this session held, given back. Not
      --  cleared: what is in it is a closed session's keys, and the next
      --  session to take the block writes its own over them or has nothing
      --  committed to write.
      if Item.Seat >= 0
        and then Item.Seat <= Block_Holder'Last
        and then Block_Holder (Item.Seat) = Item'Unchecked_Access
      then
         Block_Holder (Item.Seat) := null;

         --  And how far the buffer has been dealt, brought down to the
         --  blocks that are left: the table a round reads and a layer's
         --  sinks sit past that, so a block given back at the top of the
         --  buffer used to leave both where they were and every reserve
         --  after it asking for room nobody was in. A table that moved
         --  under a round already formed would be read where it is not,
         --  which is why this is said where a session closes and not
         --  while one is being served.
         Block_Taken := 0;

         for Which in Block_Holder'Range loop
            if Block_Holder (Which) /= null then
               Block_Taken :=
                 Element_Count'Max
                   (Block_Taken,
                    Block_Holder (Which).Cache_Base
                    + Block_Span_Of (Block_Holder (Which).all));
            end if;
         end loop;

         if (for all Holder of Block_Holder => Holder = null) then
            Block_Taken := 0;

            --  And the buffers themselves, which a reserve only ever
            --  grew: the last block given up is nobody holding the
            --  device's cache, and a run that read a long context and
            --  went on to short ones left the long one's cache there --
            --  on a part that shares the host's memory, the machine's
            --  memory held for a session that has closed.
            Model_Runner.Backend.Device.Release_Cache;
         end if;
      end if;

      Item.Seat := -1;
   end Give_Back_Device_Cache;

   -----------
   -- Close --
   -----------

   procedure Close (Item : in out Session) is
   begin
      if Item.Owner /= null and then Item.Current /= Closed then
         if Item.Owner.Sessions > 0 then
            Item.Owner.Sessions := Item.Owner.Sessions - 1;
         end if;
      end if;

      Give_Back_Device_Cache (Item);
      Model_Runner.Expert_Cache.Clear (Item.Expert_Policy);
      Item.Expert_Cache_Used := 0;
      Item.Expert_Cache_Admissions := 0;
      Item.Expert_Cache_Device_Runs := 0;
      Item.Inkling_Batched_Reductions := 0;

      --  What its replies learned of drafting is this model's, and the next
      --  session opened in its place may be another's.
      Item.Drafting_Memo := (others => <>);

      --  What the device owed the host is a closed session's, and the next
      --  session opened in this one's place settles from nothing: carried
      --  over, its first slide read back the closed session's range into
      --  the rows the window moved, and every windowed layer attended over
      --  them -- a perplexity's every chunk past the first read as noise.
      Item.Owed_Count := 0;
      Item.Owed_At := 0;
      Item.Device_Behind := Natural'Last;
      Item.Turned := False;
      Item.Check_Slot := False;

      Free_Cells (Item.Cells);
      Free_Cells (Item.At_Keys);
      Free_Cells (Item.At_Values);
      Free_Cells (Item.At_Rows);
      Free_Cells (Item.Origin);
      Free_Cells (Item.Pages);
      Free_Cells (Item.Page_First);
      Free_Cells (Item.Page_Count);
      Free_Cells (Item.Page_Table_At);
      Item.Paged := False;
      Item.Paged_In := False;

      --  Values that are the keys' rows are the keys' arrays, freed with
      --  them.
      if Item.Values_In_Keys then
         Item.Values := null;
         Item.Half_Values := null;
         Item.Values_In_Keys := False;
      end if;
      T.Free (Item.Keys);
      T.Free (Item.Values);
      B.Free (Item.Byte_Keys);
      B.Free (Item.Byte_Values);
      T.Free (Item.Key_Scales);
      T.Free (Item.Value_Scales);
      T.Free (Item.Half_Keys);
      T.Free (Item.Half_Values);
      T.Free (Item.Draft_Features);
      T.Free (Item.Draft_Work);
      T.Free (Item.Draft_Context);
      T.Free (Item.Activation);
      T.Free (Item.Adapter_Rank);
      T.Free (Item.Adapter_Output);
      if Item.Adapter_Charged > 0 then
         Mem.Record_Release (Item.Accounting, Mem.Activations, Item.Adapter_Charged);
         Item.Adapter_Charged := 0;
      end if;
      T.Free (Item.Normalized);
      T.Free (Item.Post_Room);
      T.Free (Item.Kept_Input);
      T.Free (Item.Query);
      T.Free (Item.Key_Row);
      T.Free (Item.Value_Row);
      T.Free (Item.Attention);
      T.Free (Item.MLA_Q_Lat);
      T.Free (Item.MLA_KV_Lat);
      T.Free (Item.MLA_C_Norm);
      T.Free (Item.MLA_KV);
      T.Free (Item.MLA_Q_Heads);
      T.Free (Item.MLA_Blend);
      T.Free (Item.Scores);
      T.Free (Item.Gate);
      T.Free (Item.Up);
      T.Free (Item.Head_Row);
      T.Free (Item.Layer_Inputs);
      T.Free (Item.Layer_Slice);
      T.Free (Item.Shared_Answer);
      T.Free (Item.Expert_Input);
      T.Free (Item.Layer_Room);
      T.Free (Item.Layer_Gate);
      T.Free (Item.Query_Full);
      T.Free (Item.Last_Final);
      T.Free (Item.Next_Input);
      T.Free (Item.Next_Keys);
      T.Free (Item.Next_Values);
      T.Free (Item.Head_Gate);
      T.Free (Item.Mix_Row);
      T.Free (Item.Z_Row);
      T.Free (Item.Mamba_XZ);
      T.Free (Item.Mamba_X);
      T.Free (Item.Mamba_DBC);
      T.Free (Item.Mamba_DTR);
      T.Free (Item.Mamba_DT);
      T.Free (Item.Mamba_Y);
      T.Free (Item.Mamba_Steps);
      T.Free (Item.Mamba_Decays);
      T.Free (Item.Mamba_Batch_XZ);
      T.Free (Item.Mamba_Batch_X);
      T.Free (Item.Mamba_Batch_Y);
      T.Free (Item.Rwkv_N1);
      T.Free (Item.Rwkv_Inp);
      T.Free (Item.Rwkv_N2);
      T.Free (Item.Rwkv_Mix);
      T.Free (Item.Rwkv_Lora);
      T.Free (Item.Rwkv_WLora);
      T.Free (Item.Rwkv_Rr);
      T.Free (Item.Rwkv_Kk);
      T.Free (Item.Rwkv_Vv);
      T.Free (Item.Rwkv_Gg);
      T.Free (Item.Rwkv_Ww);
      T.Free (Item.Rwkv_Y);
      T.Free (Item.Rwkv_CK);
      T.Free (Item.Alpha_Row);
      T.Free (Item.Beta_Row);
      T.Free (Item.Blend_Row);
      T.Free (Item.Shared_Row);
      T.Free (Item.Shared_Up_Row);
      T.Free (Item.Shared_Out_Row);
      T.Free (Item.Shared_Rows_A);
      T.Free (Item.Shared_Rows_B);
      T.Free (Item.Shared_Rows_Out);
      T.Free (Item.Shared_Given);
      Release_State_Room (Item'Unchecked_Access);
      T.Free (Item.Conv_State);
      Workers_CPU.Unpack (Item.Mixture_Super); Workers_CPU.Unpack (Item.Mixture_Plain);
      Workers_CPU.Unpack (Item.Draft_Residual_Packed); Item.Draft_Residual_Runs := 0;
      Item.Inkling_Plan_Slot := 0;
      T.Free (Item.Verify_Normals); Item.Verify_Count := 0; Item.Compact_Verify := False;
      for Packed of Item.Expert_Packed loop
         Workers_CPU.Unpack (Packed);
      end loop;
      for Room of Item.Expert_Work loop
         T.Free (Room);
      end loop;
      T.Free (Item.Inkling_Conv_Backup);
      T.Free (Item.Inkling_Workspace);
      Close_Qwen4 (Item);
      T.Free (Item.Inkling_Arena);
      T.Free (Item.Inkling_Check_Rows);
      for Buffer of Item.Inkling_Rewinds loop
         T.Free (Buffer);
      end loop;
      for Buffer of Item.Inkling_Rewind_Convs loop T.Free (Buffer); end loop;
      Item.Inkling_Check_Valid := False;
      Item.Inkling_Rewind_At := [others => 0];
      Item.Inkling_Replayed_Tokens := 0;
      Item.Inkling_Prefix_Held := False;
      if Item.Inkling_Scale_Data /= null then
         for Values of Item.Inkling_Scale_Data.all loop T.Free (Values); end loop;
         Free_Inkling_Decoded (Item.Inkling_Scale_Data);
      end if;
      Item.Inkling_Scale_Bytes := 0;
      Free_Scale_Totals (Item.Inkling_Layer_Scale_Bytes);
      Free_Scale_Totals (Item.Inkling_Scale_Priorities);
      Free_Cells (Item.Inkling_Device_Marks);
      Item.Inkling_Device_Runs := 0;
      Item.Inkling_Device_Extra := 0; Item.Inkling_Device_Base := Element_Count'Last;
      T.Free (Item.Inkling_Head_Rows);
      if Item.Inkling_Decoded /= null then
         for Values of Item.Inkling_Decoded.all loop
            T.Free (Values);
         end loop;
         Free_Inkling_Decoded (Item.Inkling_Decoded);
      end if;
      T.Free (Item.Delta_State);
      T.Free (Item.Check_State);
      T.Free (Item.Check_Conv);
      Item.Check_At := 0;
      T.Free (Item.Routing);
      T.Free (Item.Mixture);
      T.Free (Item.Expert_Row);
      T.Free (Item.Expert_Arms);
      T.Free (Item.Expert_Feeds);
      T.Free (Item.Expert_Outs);
      T.Free (Item.Mixed);
      T.Free (Item.Route_Rows);
      T.Free (Item.Pick_Share);
      T.Free (Item.Gather_In);
      T.Free (Item.Gather_A);
      T.Free (Item.Gather_B);
      T.Free (Item.Gather_Out);
      T.Free (Item.Ranked);

      declare
         procedure Release is
           new Ada.Unchecked_Deallocation (Choice_List, Choice_Access);
         procedure Release_Plans is new Ada.Unchecked_Deallocation
           (Inkling_Route_Plans, Inkling_Route_Plans_Access);
      begin
         if Item.Inkling_Plans /= null then
            for Plan of Item.Inkling_Plans.all loop
               Release (Plan.Choices); Release (Plan.Listed); Release (Plan.Starts); Release (Plan.Counts);
               Release (Plan.Active); Release (Plan.Chunk_Expert); Release (Plan.Chunk_Start);
               Release (Plan.Chunk_Count); Release (Plan.Ordering);
            end loop;
            Release_Plans (Item.Inkling_Plans);
         end if;
         Item.Inkling_Plan_Hits := 0; Item.Inkling_Plan_Misses := 0;
         if Item.Pick_Which /= null then
            Release (Item.Pick_Which);
         end if;

         if Item.Gathered /= null then
            Release (Item.Gathered);
         end if;
      end;
      T.Free (Item.Logit_Row);

      if Item.Marks /= null then
         Deallocate_Marks (Item.Marks);
         Item.Marked := 0;
      end if;
      if Item.History /= null then
         Deallocate_History (Item.History);
      end if;
      if Item.Notes /= null then
         Deallocate_Notes (Item.Notes);
      end if;

      Item.Owner := null;
      Item.Team := null;
      Item.Context := 0;
      Item.Committed := 0;
      Item.Current := Closed;
   exception
      when others =>
         Item.Current := Closed;
   end Close;

   --------------
   -- Finalize --
   --------------

   overriding procedure Finalize (Item : in out Session) is
   begin
      if Qwen4_Holder = Item'Unchecked_Access then
         Qwen4_Holder := null;
      end if;
      Close (Item);
   end Finalize;

   -----------
   -- State --
   -----------

   function State (Item : Session) return Session_State is (Item.Current);

   ----------------
   -- Precision --
   ----------------

   function Precision (Item : Session) return Cache_Precision
   is (if Item.Device_Halves then Halved else Item.Held);

   function Value_Precision_Of (Item : Session) return Cache_Precision
   is (if Item.Device_Halves then Halved else Item.Held_Values);

   -------------------
   -- Hidden_State --
   -------------------

   procedure Hidden_State
     (Item   : Session;
      Target : out Real_Array;
      Status : out E.Error_Info) is
   begin
      Target := [others => 0.0];

      if Item.Current not in Ready | Evaluating_Prompt | Generating
        or else Item.Committed = 0
        or else Item.Normalized = null
      then
         Status := E.Make (E.Lifecycle_Invalid_State);
         return;
      end if;

      if Target'Length /= Item.Normalized.all'Length then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         E.Add_Integer (Status, "output", Long_Long_Integer (Target'Length));
         E.Add_Integer
           (Status, "expected",
            Long_Long_Integer (Item.Normalized.all'Length));
         return;
      end if;

      Target := Item.Normalized.all;
      Status := E.Success;
   end Hidden_State;

   --------------
   -- Position --
   --------------

   function Position (Item : Session) return Natural is (Item.Committed);

   function Skipped (Item : Session) return Natural is (Item.Skipped_Count);

   procedure Set_Skipped (Item : in out Session; Count : Natural) is
   begin
      Item.Skipped_Count := Count;
   end Set_Skipped;

   --------------
   -- Capacity --
   --------------

   function Capacity (Item : Session) return Natural is (Item.Context);

   -------------
   -- Workers --
   -------------

   function Workers (Item : Session) return Workers_CPU.Pool_Reference
   is (Item.Team);

   ----------------------
   -- Committed_Token --
   ----------------------

   -------------------
   -- Reusable_From --
   -------------------

   function Reusable_From (Item : Session) return Natural is
      Lowest : Natural := 0;
   begin
      if Item.Origin = null or else Item.Owner = null then
         return 0;
      end if;

      declare
         Width : constant Natural := Item.Owner.Settings.Window;
      begin
         if Width = 0 then
            return 0;
         end if;

         for Layer in Item.Origin.all'Range loop
            declare
               Origin : constant Element_Count := Item.Origin.all (Layer);
            begin
               --  A layer still holding position zero holds everything, so
               --  any rewind is safe there. One that has slid holds from
               --  Origin, and the position rewound to has to leave a whole
               --  window above it.
               if Origin > 0 then
                  Lowest :=
                    Natural'Max
                      (Lowest, Natural (Origin) + Width - 1);
               end if;
            end;
         end loop;
      end;

      return Lowest;
   end Reusable_From;

   -----------
   -- Watch --
   -----------

   procedure Watch (Item : in out Session; By : Watcher_Access) is
   begin
      Item.Seen := By;
   end Watch;

   --  Which matrix this view is, or the empty string where nothing said.
   --
   --  A walk rather than a map: a model has a few hundred matrices and a
   --  product is a few million multiplies, so the walk is not measurable
   --  and a map would be a structure to keep in step with Resolve.
   function Named_As (Item : Model'Class; Which : T.View) return String is
   begin
      if Item.Named = null then
         return "";
      end if;

      for Index in 1 .. Item.Named_Up loop
         if Item.Named.all (Index).Base = Which.Base
           and then Item.Named.all (Index).Offset = Which.Offset
         then
            return Model_Runner.Text.To_String (Item.Named.all (Index).Name);
         end if;
      end loop;

      return "";
   end Named_As;

   ----------
   -- Tell --
   ----------

   procedure Tell
     (Item   : Session;
      Weight : T.View;
      Values : Real_Array;
      Rows   : Element_Count)
   is
      Owner : Model'Class renames Item.Owner.all;
   begin
      if Item.Seen = null or else Owner.Named = null then
         return;
      end if;

      --  An expert first: its slice begins where the stack does for the
      --  first of them, and that one is not the stack.
      for Index in 1 .. Owner.Named_Up loop
         declare
            Entry_Of : Named_View renames Owner.Named.all (Index);
         begin
            if Entry_Of.Experts > 0
              and then Entry_Of.Base = Weight.Base
              and then Weight.Offset >= Entry_Of.Offset
              and then Weight.Offset
                       < Entry_Of.Offset
                         + B.Byte_Count (Entry_Of.Experts) * Entry_Of.Slice
              and then B.Byte_Count (Weight.Rows) * T.Row_Bytes (Weight)
                       = Entry_Of.Slice
            then
               Item.Seen.Note_Expert
                 (Model_Runner.Text.To_String (Entry_Of.Name),
                  Natural ((Weight.Offset - Entry_Of.Offset)
                           / Entry_Of.Slice),
                  Entry_Of.Experts, Values, Rows);
               return;
            end if;
         end;
      end loop;

      declare
         Which : constant String := Named_As (Owner, Weight);
      begin
         if Which /= "" then
            Item.Seen.Note (Which, Values, Rows);
         end if;
      end;
   end Tell;

   function Committed_Token (Item : Session; Index : Natural) return Token_Id is
   begin
      if Item.History = null or else Index >= Item.Committed then
         return Model_Runner.Tokenizer.No_Token;
      else
         return Item.History.all (Index);
      end if;
   end Committed_Token;

   procedure Note_Row
     (Item     : in out Session;
      Position : Natural;
      Digest   : Interfaces.Unsigned_64) is
   begin
      if Item.Notes /= null and then Position in Item.Notes.all'Range
        and then Position < Item.Committed
      then
         Item.Notes.all (Position) := Digest;
      end if;
   end Note_Row;

   function Row_Note
     (Item : Session; Position : Natural) return Interfaces.Unsigned_64
   is (if Item.Notes /= null and then Position in Item.Notes.all'Range
         and then Position < Item.Committed
       then Item.Notes.all (Position) else 0);

   -----------
   -- Reset --
   -----------

   -----------
   -- Shift --
   -----------

   procedure Shift
     (Item   : in out Session;
      Source : Model'Class;
      Keep   : Natural;
      Drop   : Positive;
      Status : out E.Error_Info)
   is separate;

   ------------
   -- Rewind --
   ------------

   procedure Inkling_Replay (Item : in out Session; Position : Natural; Status : out E.Error_Info);

   procedure Rewind
     (Item     : in out Session;
      Position : Natural;
      Status   : out E.Error_Info) is
   begin
      Status := E.Success;

      if Item.Current = Closed or else Item.Current = Failed then
         Status := E.Make (E.Lifecycle_Invalid_State);
         E.Add_Text
           (Status, "state",
            Model_Runner.Text.To_Lower (Session_State'Image (Item.Current)),
            E.Param_Identifier);
         return;
      end if;

      if Position > Item.Committed then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         E.Add_Integer (Status, "input", Long_Long_Integer (Position));
         E.Add_Integer (Status, "expected", Long_Long_Integer (Item.Committed));
         return;
      end if;

      if Item.Owner /= null and then Item.Owner.Settings.Kind = Inkling2_Loop
        and then Position < Item.Committed
      then
         Inkling_Replay (Item, Position, Status);
         return;
      end if;

      --  Qwen4's states are kept in one place: walked back to the front,
      --  where they are cleared, or into the last check round.
      if Item.Owner /= null and then Item.Owner.Settings.Kind = Qwen4_Exp
        and then Position < Item.Committed
      then
         if Position > 0 then
            --  Into the last check round, or back to the conversation's
            --  checkpoint.
            if Item.Qwen4 /= null
              and then (Item.Qwen4.Check_At = Position or else Item.Qwen4.Front_At = Position)
              and then (Item.Qwen4.Round_Count = 0 or else Position < Item.Qwen4.Round_Start)
            then
               Qwen4_Restore_Checkpoint (Item, Position, Status);
            else
               Qwen4_Rewind (Item, Item.Owner.Settings, Position, Status);
            end if;
            if E.Is_Error (Status) then
               return;
            end if;
         else
            Clear_Qwen4 (Item);
         end if;
      end if;

      --  Not back into what a sliding window let go: a position it read
      --  again would find the window before it gone. The front is always
      --  reached -- the window begins again with nothing.
      if Position > 0 and then Position < Item.Committed
        and then Item.Owner /= null and then Item.Origin /= null
        and then Item.Owner.Settings.Window > 0
      then
         for Layer in Item.Origin.all'Range loop
            if Slides (Item.Owner.Settings, Natural (Layer))
              and then Item.Origin.all (Layer) > 0
              and then Natural (Item.Origin.all (Layer)) + Item.Owner.Settings.Window > Position
            then
               Status := E.Make (E.Tensor_Shape_Mismatch);
               E.Add_Integer (Status, "input", Long_Long_Integer (Position));
               E.Add_Integer (Status, "expected", Long_Long_Integer (Item.Committed));
               return;
            end if;
         end loop;
      end if;

      --  A linear layer's state is what it is now and cannot be walked
      --  back: it is restored from the ring where the ring reaches, nought
      --  again at the front, and refused past that.
      --  The ring holds it where the position is within Kept_States of
      --  the newest: the slot the position reads is the one the position
      --  before it wrote, and nothing since has come round to it.
      if Item.Delta_State /= null and then Position < Item.Committed then
         if Position = 0 then
            declare
               Settings : Configuration renames Item.Owner.Settings;
               Slot : constant Element_Count := State_Slot (Item, 0);
               Every_State : constant Element_Count := State_Room (Settings);
               Every_Conv  : constant Element_Count := Conv_Room (Settings);
            begin
               Item.Delta_State.all
                 (Slot * Every_State .. (Slot + 1) * Every_State - 1) :=
                 [others => 0.0];
               Item.Conv_State.all
                 (Slot * Every_Conv .. (Slot + 1) * Every_Conv - 1) :=
                 [others => 0.0];
            end;

            --  The slot the ring starts from again is the host's now;
            --  what the device holds in the others is not read again.
            Item.State_On_Device := False;
            Item.Kept_Newest := 0;
            Item.Ring_Floor := 0;
            Item.Record_Of := [others => 0];
            Item.Made_At := 0;
         elsif In_Reach (Item, Position)
           and then Replay_Base (Item, Position) >= 0
         then
            --  Kept_Newest stays: the slots past the position still hold
            --  what was written there, and what decides whether a later
            --  rewind's slot is intact is the highest position ever
            --  written, not the committed count. A slot a check left a
            --  record in is made a state by the next run's rule, which
            --  reads it (Write_Runs), or by whatever reads the ring first.
            null;
         elsif Item.Check_At > 0 and then Position = Item.Check_At
           and then Item.Check_On_Device and then Item.State_Seated
         then
            --  The checkpoint, copied on the device into the slot the
            --  position reads; the device's ring is the one to read from
            --  now, the others' contents past it never read again.
            declare
               Every : constant Element_Count := Device_Slot_Span (Item);
               Moved : Boolean;
            begin
               Model_Runner.Backend.Device.Copy_State
                 (From     => Device_Check_At (Item),
                  Into     =>
                    Item.State_Base + State_Slot (Item, Position) * Every,
                  Elements => Every,
                  Ok       => Moved);
               if not Moved then
                  Status := E.Make (E.Tensor_Shape_Mismatch);
                  E.Add_Integer
                    (Status, "input", Long_Long_Integer (Position));
                  E.Add_Integer
                    (Status, "expected",
                     Long_Long_Integer
                       (Natural'Max (0, Item.Kept_Newest - Item.Kept_States)));
                  return;
               end if;
            end;
            Item.State_On_Device := True;
            Item.Ring_Written := False;
            Item.Kept_Newest := Position;
            Item.Ring_Floor := Position;
            if State_Slot (Item, Position) < Ring_Most then
               Item.Record_Of (Natural (State_Slot (Item, Position))) := 0;
            end if;
         elsif Item.Check_At > 0 and then Position = Item.Check_At
           and then not Item.Check_On_Device
           and then Item.Check_State /= null and then Item.Check_Conv /= null
         then
            --  The checkpoint, into the slot the position reads; the
            --  host's ring is the one to send now, the others' contents
            --  past it never read again.
            declare
               Settings : Configuration renames Item.Owner.Settings;
               Slot : constant Element_Count := State_Slot (Item, Position);
               Every_State : constant Element_Count := State_Room (Settings);
               Every_Conv  : constant Element_Count := Conv_Room (Settings);
            begin
               Item.Delta_State.all
                 (Slot * Every_State .. (Slot + 1) * Every_State - 1) :=
                 Item.Check_State.all;
               Item.Conv_State.all
                 (Slot * Every_Conv .. (Slot + 1) * Every_Conv - 1) :=
                 Item.Check_Conv.all;
            end;
            Item.State_On_Device := False;
            Item.Ring_Written := True;
            Item.Kept_Newest := Position;
            Item.Ring_Floor := Position;
            if State_Slot (Item, Position) < Ring_Most then
               Item.Record_Of (Natural (State_Slot (Item, Position))) := 0;
            end if;
         else
            Status := E.Make (E.Tensor_Shape_Mismatch);
            E.Add_Integer (Status, "input", Long_Long_Integer (Position));
            E.Add_Integer
              (Status, "expected",
               Long_Long_Integer
                 (Natural'Max (0, Item.Kept_Newest - Item.Kept_States)));
            return;
         end if;
      end if;

      --  A checkpoint past where the session now stands describes a context
      --  it no longer holds.
      if Position < Item.Check_At then
         Item.Check_At := 0;
      end if;

      --  Nothing is cleared. What is past the position is not read: every
      --  attention reads the committed length and every write past it is a
      --  write to a slot that will be written again before it is read.
      --  Back to the front, every window begins again where it began.
      if Position = 0 and then Item.Origin /= null then
         Item.Origin.all := [others => 0];
      end if;
      --  But a position's note says what row it was given, and a row
      --  written there again before a note is -- a turn read part way and
      --  cancelled -- would be taken for the one noted.
      if Item.Notes /= null then
         for Index in Position .. Item.Notes.all'Last loop
            Item.Notes.all (Index) := 0;
         end loop;
      end if;
      Item.Committed := Position;
      Item.Marked := Natural'Min (Item.Marked, Position);
   end Rewind;

   procedure Keep_States
     (Item   : in out Session;
      Count  : Natural;
      Status : out E.Error_Info) is
   begin
      Status := E.Success;

      if Item.Current = Closed or else Item.Owner = null then
         Status := E.Make (E.Lifecycle_Invalid_State);
         return;
      end if;

      --  Nothing to keep where the linear layers read their state in one
      --  place: the ring's other slots would never be read, and the state
      --  carried into another slot would be read from none.
      if Item.Delta_State = null or else Count = Item.Kept_States
        or else One_State_Slot (Item.Owner.Settings.Kind)
      then
         return;
      end if;

      --  The ring on the device, home, and its seat given back: the
      --  ring made anew is another size. The slot carried over is a
      --  state, made so where a rewind left a record there.
      Fetch_States (Item'Unchecked_Access);
      declare
         Made : Boolean;
      begin
         Make_Real (Item, Item.Committed, Made);
      end;
      Release_State_Room (Item'Unchecked_Access);

      --  The ring made anew with Count + 1 slots, the state as it is
      --  now carried into the slot the committed count reads; what was
      --  behind it is not, so a rewind reaches back from here only.
      declare
         Settings : Configuration renames Item.Owner.Settings;
         Every_State : constant Element_Count := State_Room (Settings);
         Every_Conv  : constant Element_Count := Conv_Room (Settings);
         Slots  : constant Element_Count := Element_Count (Count) + 1;
         States : T.Real_Array_Access := null;
         Convs  : T.Real_Array_Access := null;
         From   : constant Element_Count := State_Slot (Item, Item.Committed);
         Into   : constant Element_Count :=
           Element_Count (Item.Committed) mod Slots;
      begin
         --  One number at least: LFM3's ring holds memories alone, and a
         --  state room of nothing is still the ring's sign of being.
         T.Allocate
           (Element_Count'Max (1, Slots * (Every_State + Record_Room (Settings))),
            States);
         T.Allocate (Slots * Every_Conv, Convs);

         if States = null or else Convs = null then
            T.Free (States);
            T.Free (Convs);
            Status := E.Make (E.Memory_Allocation_Failed);
            return;
         end if;

         States.all (Into * Every_State .. (Into + 1) * Every_State - 1) :=
           Item.Delta_State.all
             (From * Every_State .. (From + 1) * Every_State - 1);
         Convs.all (Into * Every_Conv .. (Into + 1) * Every_Conv - 1) :=
           Item.Conv_State.all
             (From * Every_Conv .. (From + 1) * Every_Conv - 1);

         T.Free (Item.Delta_State);
         T.Free (Item.Conv_State);
         Item.Delta_State := States;
         Item.Conv_State := Convs;
         Item.Kept_States := Count;
         Item.Record_Of := [others => 0];
         Item.Made_At := 0;
         Item.Kept_Newest := Item.Committed;
         Item.Ring_Floor := Item.Committed;
      end;
   end Keep_States;

   --  Qwen4's one state is walked back inside the last check round
   --  (Qwen4_Rewind), which is all a round asks.
   function QSA_Usage (Item : Session) return QSA_Statistics
   is (if Item.Qwen4 = null then (others => 0) else Item.Qwen4.Index_Usage);

   function Qwen4_On_Device (Item : Model) return Boolean is (Item.Qwen4_Device);

   function Round_Most (Item : Session) return Positive
   is (if Item.Qwen4 /= null and then Qwen4_Split_Going (Item) and then not Item.Qwen4.Memory_Short
       then Qwen4_Split_Ring - 1 else Max_Batch);

   function Rewinds_Drafts (Item : Model) return Boolean
   is (not One_State_Slot (Item.Settings.Kind) or else Item.Settings.Kind = Qwen4_Exp);

   function States_Kept (Item : Session) return Natural
   is (if Item.Delta_State = null then Natural'Last else Item.Kept_States);

   procedure Reset (Item : in out Session) is
   begin
      Item.Verify_Count := 0; Item.Compact_Verify := False;
      if Item.Draft_Features /= null then
         Item.Draft_Features.all := [others => 0.0];
      end if;
      if Item.Draft_Work /= null then
         Item.Draft_Work.all := [others => 0.0];
      end if;
      if Item.Draft_Context /= null then
         Item.Draft_Context.all := [others => 0.0];
      end if;
      Item.Inkling_Last_Row_Valid := False;
      Item.Inkling_Partial_Row := False;
      Item.Inkling_Head_Selection := null;
      Item.Inkling_Device_Runs := 0;
      Clear_Qwen4 (Item);
      if Item.Inkling_Device_Marks /= null then
         Item.Inkling_Device_Marks.all := [others => Element_Count'Last];
      end if;
      Item.Inkling_Check_Valid := False;
      Item.Inkling_Rewind_At := [others => 0];
      Item.Inkling_Replayed_Tokens := 0;
      Item.Inkling_Prefix_Held := False;
      Item.Skipped_Count := 0;
      Item.Next_Device_Upto := 0;

      if Item.Owner /= null then
         Model_Runner.Expert_Cache.Configure
           (Item.Expert_Policy,
            Layers   => Item.Owner.Settings.Layers,
            Experts  => Item.Owner.Settings.Experts,
            Capacity => Natural'Min
               (Item.Owner.Settings.Experts,
                2 * Item.Owner.Settings.Experts_Used));
      end if;

      --  A context dropped is a context nothing will read, so the
      --  device owes the host nothing for it, nor the host the device.
      Item.Owed_Count := 0;
      Item.Device_Behind := Natural'Last;

      --  Only the logical contents are invalidated. The cache and scratch
      --  buffers stay allocated so that a reset costs nothing and the next
      --  turn does not have to plan memory again.
      --
      --  Their contents do not stay. A reset is a caller saying the previous
      --  conversation is over, and the tokens of it sat in the history until
      --  something happened to write over them. Bytes.Wipe was written for
      --  this and its documentation said it was used on session reset; it
      --  was called by nothing.
      Item.Marked := 0;
      if Item.History /= null then
         Item.History.all := [others => Model_Runner.Tokenizer.No_Token];
      end if;
      if Item.Notes /= null then
         Item.Notes.all := [others => 0];
      end if;

      --  And every layer holds the front of the context again, which is
      --  where a session that has committed nothing begins.
      if Item.Origin /= null then
         Item.Origin.all := [others => 0];
      end if;

      --  A linear layer's memory of the context is its state and its
      --  convolution's last positions, and a context that is over is a
      --  state that is nought again.
      if Item.Conv_State /= null then
         Item.Conv_State.all := [others => 0.0];
      end if;
      if Item.Delta_State /= null then
         Item.Delta_State.all := [others => 0.0];
      end if;
      Item.State_On_Device := False;
      Item.Ring_Written := False;
      Item.Kept_Newest := 0;
      Item.Ring_Floor := 0;
      Item.Record_Of := [others => 0];
      Item.Made_At := 0;
      Item.Check_At := 0;
      Item.Check_On_Device := False;

      --  And the last state was the last of a context that is over.
      Item.Has_Final := False;

      Item.Committed := 0;
      if Item.Current /= Closed then
         Item.Current := Ready;
      end if;
   end Reset;

   --  The earliest position a query at Position may attend to.
   --
   --  Without a window that is the beginning; with one it is the window's
   --  worth of positions ending at Position, so a query at position ten
   --  with a window of four sees seven, eight, nine and ten. Positions
   --  before that are in the cache and are not read: the window narrows
   --  what may be seen, not what is held.
   function Earliest
     (Settings : Configuration;
      Position : Element_Count;

      --  Which layer is asking, because an architecture may window some of
      --  them and not others. Gemma2 windows every other one, starting with
      --  layer zero; every other architecture here windows all or none, and
      --  passes whatever it likes.
      Layer    : Natural := 0) return Element_Count
   is
      Width : constant Element_Count := Element_Count (Settings.Window);
   begin
      --  Which layers slide a window. Gemma2 alternates, so every second
      --  layer sees everything; Gemma3 windows five in six, so every sixth
      --  does. Written as one rule with the period the architecture states,
      --  because two rules that mean the same thing are two rules to get
      --  wrong.
      if Settings.Alternating and then not Windowed_Layer (Settings, Layer) then
         return 0;
      end if;

      if Settings.Window = 0 or else Position < Width then
         return 0;
      else
         return Position - Width + 1;
      end if;
   end Earliest;

   ------------------------
   -- The linear layers --
   ------------------------

   --  One position through one linear layer, on the host, from the
   --  normalized activation in Item.Normalized to the layer's answer in
   --  Item.Normalized, ready to be joined to the residual. The four
   --  projections go to whichever backend the session runs on; the
   --  convolution, the rule and the gated normalization are here.
   --
   --  The convolution: each component of the mixed projection is a
   --  weighted sum of its last Conv_Kernel positions' values, the taps
   --  laid one component at a time in the file, the newest position
   --  under the last tap; then a sigmoid-linear unit. The memory of the
   --  earlier positions is the session's, and moves up by one.
   --
   --  The rule, a value head at a time, its key head being its number
   --  modulo the key heads -- the file lays the value heads out for that
   --  -- with the queries and keys normalized to unit length first: the
   --  state decays by exp (g), the value's error against what the state
   --  already says of the key is taken at the rate beta, the key times
   --  that error is added to the state, and the query reads the state
   --  out, scaled by one over the root of the width. g is minus the
   --  exponential of A_Log times the softplus of the decay projection
   --  plus its bias; beta the sigmoid of the rate projection.
   --
   --  The blend is normalized a head at a time by root mean square with
   --  the layer's gain, and scaled by the sigmoid-linear unit of the
   --  gate projection, component by component, before the projection
   --  back.
   --  Where a linear layer's rows for one position are: a session's own
   --  for one token, a batch buffer's slice for one of many. Each is an
   --  array and the origin of the row in it.
   type Linear_Rows is record
      Mixed  : T.Real_Array_Access := null;
      Z_Gate : T.Real_Array_Access := null;
      Alpha  : T.Real_Array_Access := null;
      Beta   : T.Real_Array_Access := null;
      Blend  : T.Real_Array_Access := null;
      M0, Z0, A0, B0, O0 : Element_Count := 0;
   end record;

   --  Where a chunk of positions' rows are: Linear_Rows for the first,
   --  and how far apart the positions lie in each array.
   type Chunk_Rows is record
      First : Linear_Rows;
      Count : Element_Count := 0;
      Mix_Stride, Z_Stride, Head_Stride, Blend_Stride : Element_Count := 0;
   end record;

   --  The rule for a share of the value heads over a chunk of positions,
   --  reading the state once rather than once a position: what the
   --  kernel in Model_Runner.Delta_Rule does, a head at a time, with the
   --  decays and rates a position worked out here from the file's shape
   --  and bias. Heads are independent, so the team takes them in shares.
   type Rule_Share is limited new Workers_CPU.Task_Item with record
      State      : T.Real_Array_Access := null;
      States     : Element_Count := 0;
      Written    : Model_Runner.Delta_Rule.Slot_Origins :=
        [others => Model_Runner.Delta_Rule.Nowhere];

      --  Where a position leaves its record rather than its state, head
      --  nought's, a head's three rows apart (Delta_Rule.Chunk's Noted).
      Noted      : Model_Runner.Delta_Rule.Slot_Origins :=
        [others => Model_Runner.Delta_Rule.Nowhere];

      --  Where a rewind left the slot the chunk reads a record: the state
      --  to carry from, head nought's, and the records to carry it
      --  through, Carried of them; nought for none.
      Carry_From : Element_Count := 0;
      Carry_Notes : Model_Runner.Delta_Rule.Slot_Origins :=
        [others => Model_Runner.Delta_Rule.Nowhere];
      Carried    : Element_Count := 0;
      Head       : Element_Count := 0;
      Keys_Wide  : Element_Count := 0;
      Key_Heads  : Element_Count := 0;
      A_Log      : T.Real_Array_Access := null;
      DT_Bias    : T.Real_Array_Access := null;
      State_Norm : T.Real_Array_Access := null;
      Epsilon    : Real := 0.0;
      Scale      : Real := 0.0;
      Rows       : Chunk_Rows;

      --  False where a share found a row out of its array's reach and
      --  wrote nothing.
      Ok         : Boolean := True;
   end record;

   overriding procedure Run
     (Share : in out Rule_Share;
      From  : Element_Count;
      To    : Element_Count);

   overriding procedure Run
     (Share : in out Rule_Share;
      From  : Element_Count;
      To    : Element_Count)
   is
      Head   : constant Element_Count := Share.Head;
      Count  : constant Element_Count := Share.Rows.Count;
      Mixed  : Real_Array renames Share.Rows.First.Mixed.all;
      Z_Gate : Real_Array renames Share.Rows.First.Z_Gate.all;
      Blend  : Real_Array renames Share.Rows.First.Blend.all;
      Alpha  : Real_Array renames Share.Rows.First.Alpha.all;
      Beta   : Real_Array renames Share.Rows.First.Beta.all;
      M0     : constant Element_Count := Share.Rows.First.M0;
      Square : constant Element_Count := Head * Head;
      Decay  : Real_Array (0 .. Count - 1);
      Rate   : Real_Array (0 .. Count - 1);
      Last_Row : constant Element_Count :=
        M0 + (Count - 1) * Share.Rows.Mix_Stride;
   begin
      if From > To then
         return;
      end if;

      --  The reach proved once for the last head of the share; the
      --  kernel checks nothing.
      if Share.Key_Heads = 0 or else Count = 0
        or else Count > Model_Runner.Delta_Rule.Chunk_Most
        or else Share.States + (To + 1) * Square - 1 > Share.State.all'Last
        or else Last_Row + 2 * Share.Keys_Wide + (To + 1) * Head - 1
                > Mixed'Last
        or else Share.Rows.First.O0 + (Count - 1) * Share.Rows.Blend_Stride
                + (To + 1) * Head - 1 > Blend'Last
        or else Share.Rows.First.Z0 + (Count - 1) * Share.Rows.Z_Stride
                + (To + 1) * Head - 1 > Z_Gate'Last
        or else Share.Rows.First.A0 + (Count - 1) * Share.Rows.Head_Stride + To
                > Alpha'Last
        or else Share.Rows.First.B0 + (Count - 1) * Share.Rows.Head_Stride + To
                > Beta'Last
        or else To > Share.A_Log.all'Last
        or else To > Share.DT_Bias.all'Last
        or else Head - 1 > Share.State_Norm.all'Last
      then
         Share.Ok := False;
         return;
      end if;

      for T in 0 .. Count - 1 loop
         if (Share.Written (T) /= Model_Runner.Delta_Rule.Nowhere
             and then Share.Written (T) + (To + 1) * Square - 1
                      > Share.State.all'Last)
           or else (Share.Noted (T) /= Model_Runner.Delta_Rule.Nowhere
                    and then Share.Noted (T) + (To + 1) * 3 * Head - 1
                             > Share.State.all'Last)
         then
            Share.Ok := False;
            return;
         end if;
      end loop;
      for T in 0 .. Share.Carried - 1 loop
         if Share.Carry_Notes (T) + (To + 1) * 3 * Head - 1 > Share.State.all'Last
           or else Share.Carry_From + (To + 1) * Square - 1 > Share.State.all'Last
         then
            Share.Ok := False;
            return;
         end if;
      end loop;

      for H in From .. To loop
         declare
            KH : constant Element_Count := H mod Share.Key_Heads;
            Written : Model_Runner.Delta_Rule.Slot_Origins := Share.Written;
            Noted   : Model_Runner.Delta_Rule.Slot_Origins := Share.Noted;
         begin
            --  The state the chunk reads made first from the records, as
            --  the device's rule makes it.
            if Share.Carried > 0 then
               declare
                  Notes : Model_Runner.Delta_Rule.Slot_Origins := Share.Carry_Notes;
               begin
                  for T in 0 .. Share.Carried - 1 loop
                     Notes (T) := Notes (T) + H * 3 * Head;
                  end loop;
                  Model_Runner.Delta_Rule.Carry
                    (State => Share.State.all,
                     From  => Share.Carry_From + H * Square,
                     Into  => Share.States + H * Square,
                     Notes => Notes,
                     Count => Share.Carried,
                     Head  => Head);
               end;
            end if;

            --  The decays and rates: the file keeps minus the exponential
            --  of the decay's shape, not the shape, so what is stored is
            --  what multiplies.
            for T in 0 .. Count - 1 loop
               Decay (T) :=
                 Real (N.Exp (N.Wide_Real
                   (Share.A_Log.all (H)
                    * Softplus
                        (Alpha (Share.Rows.First.A0
                                + T * Share.Rows.Head_Stride + H)
                         + Share.DT_Bias.all (H)))));
               Rate (T) :=
                 Sigmoid (Beta (Share.Rows.First.B0
                                + T * Share.Rows.Head_Stride + H));
            end loop;

            for T in 0 .. Count - 1 loop
               if Written (T) /= Model_Runner.Delta_Rule.Nowhere then
                  Written (T) := Written (T) + H * Square;
               end if;
               if Noted (T) /= Model_Runner.Delta_Rule.Nowhere then
                  Noted (T) := Noted (T) + H * 3 * Head;
               end if;
            end loop;

            Model_Runner.Delta_Rule.Chunk
              (State        => Share.State.all,
               From         => Share.States + H * Square,
               Written      => Written,
               Head         => Head,
               Count        => Count,
               Mixed        => Mixed,
               Stride       => Share.Rows.Mix_Stride,
               Key_At       => M0 - Mixed'First + Share.Keys_Wide + KH * Head,
               Query_At     => M0 - Mixed'First + KH * Head,
               Value_At     => M0 - Mixed'First + 2 * Share.Keys_Wide + H * Head,
               Decay        => Decay,
               Rate         => Rate,
               Z_Gate       => Z_Gate,
               Z_At         => Share.Rows.First.Z0 + H * Head,
               Z_Stride     => Share.Rows.Z_Stride,
               Blend        => Blend,
               Blend_At     => Share.Rows.First.O0 + H * Head,
               Blend_Stride => Share.Rows.Blend_Stride,
               State_Norm   => Share.State_Norm.all,
               Epsilon      => Share.Epsilon,
               Scale        => Share.Scale,
               Noted        => Noted);
         end;
      end loop;
   end Run;

   --  The front of a linear layer for a share of the channel blocks over
   --  a chunk of positions: the convolution over each position and the
   --  ones remembered, the unit, and the queries and keys to unit length
   --  -- a block being a head's width, so a query or key head is one
   --  block. Positions go in order within a block, since each reads what
   --  the ones before left; blocks are independent, so the team takes
   --  them in shares.
   type Front_Share is limited new Workers_CPU.Task_Item with record
      Conv      : T.Real_Array_Access := null;
      Kept      : T.Real_Array_Access := null;
      Read      : Element_Count := 0;
      Written   : Model_Runner.Delta_Rule.Slot_Origins :=
        [others => Model_Runner.Delta_Rule.Nowhere];
      Mix       : Element_Count := 0;
      Taps      : Element_Count := 0;
      Head      : Element_Count := 0;
      Unit_Blocks : Element_Count := 0;
      Epsilon   : Real := 0.0;
      Rows      : Chunk_Rows;
      Ok        : Boolean := True;
   end record;

   overriding procedure Run
     (Share : in out Front_Share;
      From  : Element_Count;
      To    : Element_Count);

   overriding procedure Run
     (Share : in out Front_Share;
      From  : Element_Count;
      To    : Element_Count)
   is
      Head  : constant Element_Count := Share.Head;
      Count : constant Element_Count := Share.Rows.Count;
      Mix   : constant Element_Count := Share.Mix;
      Taps  : constant Element_Count := Share.Taps;
      Conv  : Real_Array renames Share.Conv.all;
      Kept  : Real_Array renames Share.Kept.all;
      Mixed : Real_Array renames Share.Rows.First.Mixed.all;
      M0    : constant Element_Count := Share.Rows.First.M0;

      --  What the block remembers: Taps - 1 positions' inputs, oldest
      --  first, and this position's on the way through.
      Memory : Real_Array (0 .. (Taps - 1) * Head - 1);
      Fresh  : Real_Array (0 .. Head - 1);
      Made    : Real_Array (0 .. Head - 1);

      --  The reach proved once for the last block of the share and the
      --  checks left out of the loops: with them in, a layer's
      --  convolution over six thousand components read 50 microseconds
      --  a position.
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Overflow_Check);
   begin
      if From > To then
         return;
      end if;

      if Count = 0 or else Taps < 2 or else Head = 0
        or else (To + 1) * Head > Mix
        or else Conv'Length /= Taps * Mix
        or else Share.Read + (Taps - 1) * Mix - 1 > Kept'Last
        or else M0 + (Count - 1) * Share.Rows.Mix_Stride + Mix - 1 > Mixed'Last
      then
         Share.Ok := False;
         return;
      end if;

      for T in 0 .. Count - 1 loop
         if Share.Written (T) /= Model_Runner.Delta_Rule.Nowhere
           and then Share.Written (T) + (Taps - 1) * Mix - 1 > Kept'Last
         then
            Share.Ok := False;
            return;
         end if;
      end loop;

      for B in From .. To loop
         declare
            C0 : constant Element_Count := B * Head;
         begin
            for K in 0 .. Taps - 2 loop
               Memory (K * Head .. (K + 1) * Head - 1) :=
                 Kept (Share.Read + K * Mix + C0
                       .. Share.Read + K * Mix + C0 + Head - 1);
            end loop;

            for T in 0 .. Count - 1 loop
               declare
                  R0 : constant Element_Count :=
                    M0 + T * Share.Rows.Mix_Stride + C0;
                  Last : constant Element_Count := (Taps - 1) * Mix + C0;
               begin
                  Fresh := Mixed (R0 .. R0 + Head - 1);

                  for C in 0 .. Head - 1 loop
                     Made (C) := Fresh (C) * Conv (Last + C);
                  end loop;

                  for K in 0 .. Taps - 2 loop
                     declare
                        Tap : constant Element_Count := K * Mix + C0;
                        Mem : constant Element_Count := K * Head;
                     begin
                        for C in 0 .. Head - 1 loop
                           Made (C) := Made (C) + Memory (Mem + C) * Conv (Tap + C);
                        end loop;
                     end;
                  end loop;

                  --  The memory moved up a position: the inputs but the
                  --  oldest, and this position's under the last.
                  for K in 0 .. Taps - 3 loop
                     Memory (K * Head .. (K + 1) * Head - 1) :=
                       Memory ((K + 1) * Head .. (K + 2) * Head - 1);
                  end loop;
                  Memory ((Taps - 2) * Head .. (Taps - 1) * Head - 1) := Fresh;

                  if Share.Written (T) /= Model_Runner.Delta_Rule.Nowhere then
                     for K in 0 .. Taps - 2 loop
                        Kept (Share.Written (T) + K * Mix + C0
                              .. Share.Written (T) + K * Mix + C0 + Head - 1) :=
                          Memory (K * Head .. (K + 1) * Head - 1);
                     end loop;
                  end if;

                  --  The unit -- the row times its own logistic, through
                  --  the kernel that takes the exponential in binary32 --
                  --  and a query or key head to unit length.
                  K.SiLU (Made);

                  if B < Share.Unit_Blocks then
                     declare
                        Sum : Real := 0.0;
                     begin
                        for C in 0 .. Head - 1 loop
                           Sum := Sum + Made (C) * Made (C);
                        end loop;

                        declare
                           Unit : constant Real :=
                             1.0 / Real'Max (Real (N.Sqrt (N.Wide_Real (Sum))),
                                             Share.Epsilon);
                        begin
                           for C in 0 .. Head - 1 loop
                              Made (C) := Made (C) * Unit;
                           end loop;
                        end;
                     end;
                  end if;

                  Mixed (R0 .. R0 + Head - 1) := Made;
               end;
            end loop;
         end;
      end loop;
   end Run;

   --  A chunk of positions of one linear layer past its projections: the
   --  front over the channel blocks, then the rule over the heads, each
   --  shared out. Within it a position's state and memory are kept where
   --  the ring reaches them -- the last Kept_States positions and the last
   --  of all -- and dropped otherwise. More positions than a chunk holds
   --  go a chunk at a time, each leaving its last state and memory where
   --  the next reads them.
   procedure Linear_Chunk
     (Item        : in out Session;
      Source      : Model'Class;
      Current     : Layer;
      Layer_Index : Natural;
      Position    : Natural;
      Rows        : Chunk_Rows;
      Status      : out E.Error_Info)
   is
      Settings : Configuration renames Source.Settings;
      Head     : constant Element_Count :=
        Element_Count (Settings.State_Size);
      Mix      : constant Element_Count := Element_Count (Mix_Width (Settings));
      Taps     : constant Element_Count :=
        Element_Count (Settings.Conv_Kernel);
      States   : constant Element_Count := State_At (Settings, Layer_Index);
      Memory   : constant Element_Count := Conv_At (Settings, Layer_Index);
      Every    : constant Element_Count := State_Room (Settings);
      Every_Conv : constant Element_Count := Conv_Room (Settings);
      Value_Heads : constant Element_Count :=
        Element_Count (Settings.Value_Heads);
      Taken    : Element_Count := 0;
   begin
      Status := E.Success;

      if Taps < 2 or else Head = 0 or else Mix mod Head /= 0
        or else Rows.First.Mixed = null or else Rows.First.Blend = null
        or else Rows.First.Z_Gate = null or else Rows.First.Alpha = null
        or else Rows.First.Beta = null
        or else Current.Conv = null or else Item.Conv_State = null
        or else Item.Delta_State = null
      then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         E.Add_Text (Status, "tensor", "ssm_conv1d", E.Param_Identifier);
         return;
      end if;

      --  The ring as the device left it, where a layer before this one
      --  went whole there.
      Fetch_States (Item'Unchecked_Access);
      Item.Ring_Written := True;

      --  Where a rewind left the slot the run reads a record, the state it
      --  reads is made from the state before the records, through them --
      --  decided at the batch's first linear layer, from the ring as the
      --  batch found it: each layer writes the ring's account as it goes,
      --  and the layers after the first would read the batch's own.
      if Linear_Ordinal (Settings, Layer_Index) = 0 then
         Item.Carry_At := Position;
         Item.Carry_Base := Position;
         if Position > 0 and then Record_At (Item, Position) = Position then
            if Replay_Base (Item, Position) not in 0 .. Position - 1 then
               Status := E.Make (E.Tensor_Shape_Mismatch);
               E.Add_Text (Status, "tensor", "ssm_state", E.Param_Identifier);
               return;
            end if;
            Item.Carry_Base := Natural (Replay_Base (Item, Position));
         end if;
      end if;

      while Taken < Rows.Count loop
         declare
            Here  : constant Element_Count :=
              Element_Count'Min
                (Model_Runner.Delta_Rule.Chunk_Most, Rows.Count - Taken);
            First : constant Natural := Position + Natural (Taken);
            Chunk : constant Chunk_Rows :=
              (First =>
                 (Mixed  => Rows.First.Mixed,
                  Z_Gate => Rows.First.Z_Gate,
                  Alpha  => Rows.First.Alpha,
                  Beta   => Rows.First.Beta,
                  Blend  => Rows.First.Blend,
                  M0 => Rows.First.M0 + Taken * Rows.Mix_Stride,
                  Z0 => Rows.First.Z0 + Taken * Rows.Z_Stride,
                  A0 => Rows.First.A0 + Taken * Rows.Head_Stride,
                  B0 => Rows.First.B0 + Taken * Rows.Head_Stride,
                  O0 => Rows.First.O0 + Taken * Rows.Blend_Stride),
               Count => Here,
               Mix_Stride => Rows.Mix_Stride,
               Z_Stride => Rows.Z_Stride,
               Head_Stride => Rows.Head_Stride,
               Blend_Stride => Rows.Blend_Stride);

            Written_State : Model_Runner.Delta_Rule.Slot_Origins :=
              [others => Model_Runner.Delta_Rule.Nowhere];
            Written_Conv  : Model_Runner.Delta_Rule.Slot_Origins :=
              [others => Model_Runner.Delta_Rule.Nowhere];
            Noted_State   : Model_Runner.Delta_Rule.Slot_Origins :=
              [others => Model_Runner.Delta_Rule.Nowhere];
            Carry_Notes   : Model_Runner.Delta_Rule.Slot_Origins :=
              [others => Model_Runner.Delta_Rule.Nowhere];
            Carry_From    : Element_Count := 0;
            Carried       : Element_Count := 0;

            --  A check the ring holds whole leaves records for every
            --  position but its last, as the device's does: a check whose
            --  drafts are all taken reads none of the others, and writing
            --  each was half the rule's time on the processor.
            Lazy : constant Boolean :=
              Recording (Item) and then Rows.Count = Here
              and then Here >= 2
              and then Here <= Element_Count (Item.Kept_States);
         begin
            if Taken = 0 and then Item.Carry_At = Position
              and then Item.Carry_Base < Position
            then
               declare
                  Base : constant Natural := Item.Carry_Base;
               begin
                  Carry_From := State_Slot (Item, Base) * Every + States;
                  Carried := Element_Count (Position - Base);
                  for K in 0 .. Carried - 1 loop
                     Carry_Notes (K) :=
                       Host_Record_At (Item, Base + Natural (K) + 1, Layer_Index);
                  end loop;
                  Item.Made_At := Position;
               end;
            end if;

            for T in 0 .. Here - 1 loop
               if Lazy and then T < Here - 1 then
                  Noted_State (T) :=
                    Host_Record_At (Item, First + Natural (T) + 1, Layer_Index);
                  Item.Record_Of
                    (Natural (State_Slot (Item, First + Natural (T) + 1))) :=
                    First + Natural (T) + 1;
                  if Item.Made_At = First + Natural (T) + 1 then
                     Item.Made_At := 0;
                  end if;
                  Written_Conv (T) :=
                    State_Slot (Item, First + Natural (T) + 1) * Every_Conv
                    + Memory;
               elsif T = Here - 1
                 or else (Item.Kept_States > 0
                          and then T + Element_Count (Item.Kept_States) + 1
                                   >= Here)
               then
                  Written_State (T) :=
                    State_Slot (Item, First + Natural (T) + 1) * Every + States;
                  if State_Slot (Item, First + Natural (T) + 1) < Ring_Most
                  then
                     Item.Record_Of
                       (Natural (State_Slot (Item, First + Natural (T) + 1))) :=
                       0;
                  end if;
                  Written_Conv (T) :=
                    State_Slot (Item, First + Natural (T) + 1) * Every_Conv
                    + Memory;
               end if;
            end loop;

            declare
               Front : aliased Front_Share :=
                 (Conv      => Current.Conv,
                  Kept      => Item.Conv_State,
                  Read      => State_Slot (Item, First) * Every_Conv + Memory,
                  Written   => Written_Conv,
                  Mix       => Mix,
                  Taps      => Taps,
                  Head      => Head,
                  Unit_Blocks => 2 * Element_Count (Settings.Key_Heads),
                  Epsilon   => Settings.Epsilon,
                  Rows      => Chunk,
                  Ok        => True);
            begin
               Workers_CPU.Dispatch_Shares
                 (Item.Team, Mix / Head, Front'Unchecked_Access, Status,
                  Cost => Mix * Taps * Here);
               if E.Is_Error (Status) then
                  return;
               end if;

               if not Front.Ok then
                  Status := E.Make (E.Tensor_Shape_Mismatch);
                  E.Add_Text
                    (Status, "tensor", "ssm_conv1d", E.Param_Identifier);
                  return;
               end if;
            end;

            declare
               Share : aliased Rule_Share :=
                 (State      => Item.Delta_State,
                  States     => State_Slot (Item, First) * Every + States,
                  Written    => Written_State,
                  Noted      => Noted_State,
                  Carry_From => Carry_From,
                  Carry_Notes => Carry_Notes,
                  Carried    => Carried,
                  Head       => Head,
                  Keys_Wide  => Element_Count (Key_Width (Settings)),
                  Key_Heads  => Element_Count (Settings.Key_Heads),
                  A_Log      => Current.A_Log,
                  DT_Bias    => Current.DT_Bias,
                  State_Norm => Current.State_Norm,
                  Epsilon    => Settings.Epsilon,
                  Scale      =>
                    Real (1.0 / N.Sqrt (N.Wide_Real (Settings.State_Size))),
                  Rows       => Chunk,
                  Ok         => True);
            begin
               Workers_CPU.Dispatch_Shares
                 (Item.Team, Value_Heads, Share'Unchecked_Access, Status,
                  Cost => Value_Heads * Head * Head * 3 * Here);
               if E.Is_Error (Status) then
                  return;
               end if;

               if not Share.Ok then
                  Status := E.Make (E.Tensor_Shape_Mismatch);
                  E.Add_Text
                    (Status, "tensor", "ssm_state", E.Param_Identifier);
                  return;
               end if;
            end;

            Taken := Taken + Here;
         end;
      end loop;

      --  The ring reaches from the last position back, and no further.
      Item.Kept_Newest :=
        Natural'Max (Item.Kept_Newest, Position + Natural (Rows.Count));
   end Linear_Chunk;

   --  Mamba's causal convolution over a batch, a share of the channels
   --  each: a channel's last Taps activations, oldest first and this one
   --  last, against its taps, biased, a position at a time, and its memory
   --  slid on after each. Channels share nothing, so the team takes them.
   --  Width is the channels convolved; a position's inputs are Width
   --  consecutive numbers Shift into its row of XZ, rows Stride apart.
   --  Mamba convolves its inner activation, the front of a row of the
   --  activation and the gate; Mamba2 the activation with B and C, past
   --  the gate at the front of its one projection in.
   type Mamba_Conv_Share is limited new Workers_CPU.Task_Item with record
      Count  : Element_Count := 0;
      Inner  : Element_Count := 0;
      Stride : Element_Count := 0;
      Shift  : Element_Count := 0;
      Taps   : Element_Count := 0;
      Base   : Element_Count := 0;
      Memory : T.Real_Array_Access := null;
      Conv   : T.Real_Array_Access := null;
      Bias   : T.Real_Array_Access := null;
      XZ     : T.Real_Array_Access := null;
      Xc     : T.Real_Array_Access := null;

      --  Whether the share puts each row it convolved through the
      --  logistic-weighted unit as well, rather than the calling task
      --  putting all of them through it after, alone, while the workers
      --  wait.
      Unit   : Boolean := False;
   end record;

   overriding procedure Run
     (Share : in out Mamba_Conv_Share;
      From  : Element_Count;
      To    : Element_Count);

   overriding procedure Run
     (Share : in out Mamba_Conv_Share;
      From  : Element_Count;
      To    : Element_Count)
   is
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Overflow_Check);

      Inner  : constant Element_Count := Share.Inner;
      Taps   : constant Element_Count := Share.Taps;
      Back   : constant Element_Count := Taps - 1;
      Base   : constant Element_Count := Share.Base;
      Count  : constant Element_Count := Share.Count;
      Memory : Real_Array renames Share.Memory.all;
      Conv   : Real_Array renames Share.Conv.all;

      --  Position Q's input to channel C, Q counted from the batch's first
      --  and signed: a position before it is in the memory, oldest first.
      function Input (C : Element_Count; Q : Long_Long_Integer) return Real
      is (if Q >= 0
          then Share.XZ (Element_Count (Q) * Share.Stride + Share.Shift + C)
          else Memory (Base + Element_Count (Q + Long_Long_Integer (Back))
                              * Inner + C));
   begin
      --  A position at a time and the share's channels within it, so that a
      --  position's inputs are read along its row rather than across rows.
      for P in 0 .. Count - 1 loop
         if P >= Back then
            --  Every input in the batch: read straight from its rows.
            declare
               First_Row : constant Element_Count :=
                 (P - Back) * Share.Stride + Share.Shift;
            begin
               for C in From .. To loop
                  declare
                     Acc : Real := Share.Bias (C);
                  begin
                     for K_At in 0 .. Taps - 1 loop
                        Acc := Acc
                          + Conv (C * Taps + K_At)
                            * Share.XZ (First_Row + K_At * Share.Stride + C);
                     end loop;
                     Share.Xc (P * Inner + C) := Acc;
                  end;
               end loop;
            end;
         else
            for C in From .. To loop
               declare
                  Acc : Real := Share.Bias (C);
               begin
                  for K_At in 0 .. Taps - 1 loop
                     Acc := Acc
                       + Conv (C * Taps + K_At)
                         * Input (C, Long_Long_Integer (P + K_At)
                                     - Long_Long_Integer (Back));
                  end loop;
                  Share.Xc (P * Inner + C) := Acc;
               end;
            end loop;
         end if;

         if Share.Unit then
            K.SiLU (Share.Xc.all (P * Inner + From .. P * Inner + To));
         end if;
      end loop;

      --  The memory taken on past the batch once, at its end: the last
      --  Back inputs, each read before it is overwritten -- a slot is
      --  filled from a later one, or from the batch.
      for J in 0 .. Back - 1 loop
         for C in From .. To loop
            Memory (Base + J * Inner + C) :=
              Input (C, Long_Long_Integer (Count + J)
                        - Long_Long_Integer (Back));
         end loop;
      end loop;
   end Run;

   --  The selective scan over a batch, a share of the channels each:
   --  channels are independent of each other, and within one the positions
   --  go in order, each reading the state the one before it left. For a
   --  channel and a position, the time step through the softplus; the
   --  state decayed by exp (dt * A) and driven by B times the input times
   --  the step; the answer C against the state, the skip D times the input
   --  added, and the gate applied.
   type Mamba_Scan_Share is limited new Workers_CPU.Task_Item with record
      Count  : Element_Count := 0;
      Inner  : Element_Count := 0;
      State  : Element_Count := 0;
      Rank   : Element_Count := 0;
      Base   : Element_Count := 0;
      H      : T.Real_Array_Access := null;
      A      : T.Real_Array_Access := null;
      D      : T.Real_Array_Access := null;
      Xc     : T.Real_Array_Access := null;
      DT     : T.Real_Array_Access := null;
      DBC    : T.Real_Array_Access := null;
      XZ     : T.Real_Array_Access := null;
      Y      : T.Real_Array_Access := null;

      --  A token's step sizes made here rather than before: each share
      --  projects its own channels' rows of the step projection from DTR
      --  and adds their bias, which saves a job of the pool a layer -- 17
      --  us of Jamba's, nearly all of it the job and not the bytes. An
      --  item is then sixteen channels, a whole number of panels.
      Fused   : Boolean := False;
      Dt_View : T.View := T.Empty_View;
      Dt_Bias : T.Real_Array_Access := null;
      DTR     : T.Real_Array_Access := null;
      Roles   : Workers_CPU.Role_Set := Workers_CPU.Integer_Activation_Roles;

      --  DTR packed once for every share, or null where it was not: a
      --  share packing it itself was four allocations and as many
      --  releases around a product of a few microseconds.
      Packed  : access constant Workers_CPU.Packed_Rows := null;

      --  The session's step sizes and decays, a channel's at the channel:
      --  the shares' channels do not overlap, so neither do their runs.
      Steps   : T.Real_Array_Access := null;
      Decays  : T.Real_Array_Access := null;
      Ok      : Boolean := True;
   end record;

   --  Channels an item of a fused scan holds.
   Fused_Channels : constant Element_Count := 16;

   overriding procedure Run
     (Share : in out Mamba_Scan_Share;
      From  : Element_Count;
      To    : Element_Count);

   overriding procedure Run
     (Share : in out Mamba_Scan_Share;
      From  : Element_Count;
      To    : Element_Count)
   is
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Overflow_Check);

      Inner : constant Element_Count := Share.Inner;
      State : constant Element_Count := Share.State;
      Rank  : constant Element_Count := Share.Rank;
      Wide  : constant Element_Count := Rank + 2 * State;

      H   : Real_Array renames Share.H.all;
      A   : Real_Array renames Share.A.all;

      Lo : constant Element_Count :=
        (if Share.Fused then From * Fused_Channels else From);
      Hi : constant Element_Count :=
        (if Share.Fused
         then Element_Count'Min ((To + 1) * Fused_Channels, Inner) - 1
         else To);

      Channels : constant Element_Count := Hi - Lo + 1;

      --  Every channel's step size and decays for a position, made before
      --  any channel reads them: the decays as one run through the kernels'
      --  binary32 exponential, as llama.cpp's scan takes it. It was a run
      --  of sixteen a channel, and the call and its constants were most of
      --  a token's scan -- 59 us a share of 1,024 channels of Jamba.
      Steps  : Real_Array renames Share.Steps.all;
      Decays : Real_Array renames Share.Decays.all;

      function Softplus (X : N.Wide_Real) return N.Wide_Real
      is (if X > 20.0 then X else N.Log (1.0 + N.Exp (X)));
   begin
      if Lo > Hi then
         return;
      end if;

      if Share.Fused then
         declare
            Slice  : constant T.View :=
              Row_Slice (Share.Dt_View, Lo, Channels);
            Local  : E.Error_Info := E.Success;
            Packed : Boolean := False;
         begin
            if Share.Packed /= null then
               Workers_CPU.Multiply_Packed_Whole
                 (Slice, Share.Packed.all, Steps (Lo .. Hi), Packed);
            end if;
            if not Packed then
               --  Its own answer, not the session's: the start of that is
               --  another share's channels.
               declare
                  Own : T.Real_Array_Access;
               begin
                  T.Allocate (Channels, Own);
                  if Own = null then
                     Share.Ok := False;
                     return;
                  end if;
                  Workers_CPU.Dispatch_Batch
                    (null, Slice, Share.DTR, 1, Own, Local,
                     Roles => Share.Roles);
                  if E.Is_Ok (Local) then
                     Steps (Lo .. Hi) := Own (0 .. Channels - 1);
                  end if;
                  T.Free (Own);
               end;
            end if;
            if E.Is_Error (Local) then
               Share.Ok := False;
               return;
            end if;
            for C in Lo .. Hi loop
               Share.DT (C) := Steps (C) + Share.Dt_Bias (C);
            end loop;
         end;
      end if;

      for P in 0 .. Share.Count - 1 loop
         for C in Lo .. Hi loop
            declare
               Dt_Soft : constant Real :=
                 Real (Softplus (N.Wide_Real (Share.DT (P * Inner + C))));
               At_C    : constant Element_Count := C * State;
            begin
               Steps (C) := Dt_Soft;
               for S in 0 .. State - 1 loop
                  Decays (At_C + S) := Dt_Soft * A (C * State + S);
               end loop;
            end;
         end loop;
         K.Exponentiate (Decays (Lo * State .. (Hi + 1) * State - 1), 0.0);

         for C in Lo .. Hi loop
            declare
               Cells   : constant Element_Count := Share.Base + C * State;
               At_C    : constant Element_Count := C * State;
               X       : constant Real := Share.Xc (P * Inner + C);
               X_Dt    : constant Real := X * Steps (C);
               Row     : constant Element_Count := P * Wide;
               Sum     : Real := 0.0;
               Z       : constant N.Wide_Real :=
                 N.Wide_Real (Share.XZ (P * 2 * Inner + Inner + C));
            begin
               for S in 0 .. State - 1 loop
                  declare
                     New_H : constant Real :=
                       H (Cells + S) * Decays (At_C + S)
                       + Share.DBC (Row + Rank + S) * X_Dt;
                  begin
                     H (Cells + S) := New_H;
                     Sum := Sum + Share.DBC (Row + Rank + State + S) * New_H;
                  end;
               end loop;

               Share.Y (P * Inner + C) :=
                 Real ((N.Wide_Real (Sum)
                        + N.Wide_Real (Share.D (C)) * N.Wide_Real (X))
                       * (Z / (1.0 + N.Exp (-Z))));
            end;
         end loop;
      end loop;
   end Run;

   --  Count positions through one Mamba layer: Rows holds their normalized
   --  inputs, Width apart, and is left holding the block's outputs in their
   --  place. Every projection is taken once over the batch; the causal
   --  convolution goes position by position, since each reads the ones
   --  before it, but it reads only the projection in and not the scan, so it
   --  is done whole before the scan begins; and the scan is the team's,
   --  a share of the channels each. A generated token is a batch of one.
   procedure Mamba_Batch
     (Item        : in out Session;
      Source      : Model'Class;
      Current     : Layer;
      Layer_Index : Natural;
      Rows        : T.Real_Array_Access;
      Count       : Element_Count;
      Status      : out E.Error_Info)
   is separate;

   --  A batch through one of LFM3's convolution layers, on the host. The
   --  normalized input in Rows is projected to B, C and x laid end to end;
   --  B times x is convolved over the last Conv_Kernel positions channel
   --  by channel, the session's memory standing for the positions before
   --  the batch and taking on the batch's last; the answer times C goes
   --  through the projection back into Rows, for the residual to read.
   --  A generated token is a batch of one. The memory is the ring's, as a
   --  hybrid's linear layer keeps it: read from the slot Position reads,
   --  and each of the batch's last positions the ring holds leaving its
   --  own in the slot the position after it reads, so a draft rewinds.
   procedure Shortconv_Batch
     (Item        : in out Session;
      Source      : Model'Class;
      Current     : Layer;
      Layer_Index : Natural;
      Position    : Natural;
      Rows        : T.Real_Array_Access;
      Count       : Element_Count;
      Status      : out E.Error_Info)
   is separate;

   --  One position through one Mamba layer, on the host: Mamba_Batch over a
   --  batch of one. It reads the layer's normalized input in
   --  Item.Normalized and leaves the block's output there for the residual
   --  to take, carrying the convolution's memory and the scan's state a
   --  session in the same ring a hybrid's linear layers use -- one slot,
   --  since Mamba neither drafts nor rewinds.
   --
   --  The block: the input projected to an inner activation and its gate; a
   --  depthwise causal convolution over the activation, biased and passed
   --  through a sigmoid-weighted unit; that projected to a time step and to
   --  B and C; the time step projected up and biased; the selective scan,
   --  channel by channel over the state; the skip added; the gate applied;
   --  and the projection back. The transition A is already the negative
   --  exponential the file stores, and the time step's softplus is taken
   --  here, in the scan, where the reference implementation takes it too.
   procedure Mamba_Step
     (Item    : in out Session;
      Source  : Model'Class;
      Current : Layer;
      Layer_Index : Natural;
      Status  : out E.Error_Info)
   is
   begin
      Mamba_Batch
        (Item, Source, Current, Layer_Index, Item.Normalized, 1, Status);
   end Mamba_Step;

   --  One position through one Mamba2 layer, on the host. Mamba's block
   --  restructured: one projection in lays out the gate, the inner
   --  activation, B and C and a time step a head end to end; the causal
   --  convolution runs over the activation with B and C beside it, all
   --  through a sigmoid-weighted unit; the scan is a head rather than a
   --  channel -- a scalar decay a head, B and C shared across the heads of
   --  a group -- and the skip is a head; and the answer is gated by the
   --  input's gate and normalized in groups before the projection back,
   --  where Mamba only gates. State and convolution memory carry a session
   --  in the same one-slot ring, since Mamba2 neither drafts nor rewinds.
   --  Mamba2's scan over a batch, a share of the heads each: a head
   --  decays by one scalar a position, reads its group's B and C, and its
   --  channels -- Head_Dim of them -- each keep a row of the state. Within
   --  a head the positions go in order.
   type Mamba2_Scan_Share is limited new Workers_CPU.Task_Item with record
      Count  : Element_Count := 0;
      Inner  : Element_Count := 0;
      State  : Element_Count := 0;
      Group  : Element_Count := 0;
      Per_G  : Element_Count := 0;
      Heads  : Element_Count := 0;
      Wide   : Element_Count := 0;
      DXBC   : Element_Count := 0;
      Base   : Element_Count := 0;
      H      : T.Real_Array_Access := null;
      D      : T.Real_Array_Access := null;
      Steps  : T.Real_Array_Access := null;
      Decays : T.Real_Array_Access := null;
      Xc     : T.Real_Array_Access := null;
      Y      : T.Real_Array_Access := null;
   end record;

   overriding procedure Run
     (Share : in out Mamba2_Scan_Share;
      From  : Element_Count;
      To    : Element_Count);

   --  A share is a run of channels rather than of heads: a head is Head_Dim
   --  channels, each with its own row of the state, and twenty-four heads
   --  on eight workers left a third of them idle for the last round. The
   --  head's step and decay a position are worked out once, before.
   overriding procedure Run
     (Share : in out Mamba2_Scan_Share;
      From  : Element_Count;
      To    : Element_Count)
   is
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Overflow_Check);

      Inner : constant Element_Count := Share.Inner;
      State : constant Element_Count := Share.State;
      DXBC  : constant Element_Count := Share.DXBC;
      Whole : constant Element_Count := State - State mod 8;
      H     : Real_Array renames Share.H.all;
      Xc    : Real_Array renames Share.Xc.all;
   begin
      --  A position at a time, the share's channels within it: a channel's
      --  positions still go in order, and a position's activations are read
      --  along its row.
      for P in 0 .. Share.Count - 1 loop
         declare
            Row : constant Element_Count := P * DXBC;
         begin
            for Ch in From .. To loop
               declare
                  Hd    : constant Element_Count := Ch / Share.Wide;
                  Cells : constant Element_Count := Share.Base + Ch * State;
                  G_At  : constant Element_Count :=
                    Row + Inner + (Hd / Share.Per_G) * State;
                  C_At  : constant Element_Count := G_At + Share.Group * State;
                  dA    : constant Real := Share.Decays (P * Share.Heads + Hd);
                  X     : constant Real := Xc (Row + Ch);
                  X_Dt  : constant Real :=
                    X * Share.Steps (P * Share.Heads + Hd);

                  --  Eight running sums rather than one: a single sum over
                  --  a head's 128 states is a chain of 128 dependent
                  --  additions, and that chain was the scan.
                  L0, L1, L2, L3, L4, L5, L6, L7 : Real := 0.0;
                  Sum : Real := 0.0;
               begin
                  --  The update and the answer in one walk of the row: the row
                  --  is read and written once rather than twice, each sum
                  --  taking the same terms in the same order.
                  for S in 0 .. Whole / 8 - 1 loop
                     declare
                        At_B : constant Element_Count := G_At + S * 8;
                        At_C : constant Element_Count := C_At + S * 8;
                        At_H : constant Element_Count := Cells + S * 8;
                        H0 : constant Real := H (At_H) * dA + Xc (At_B) * X_Dt;
                        H1 : constant Real :=
                          H (At_H + 1) * dA + Xc (At_B + 1) * X_Dt;
                        H2 : constant Real :=
                          H (At_H + 2) * dA + Xc (At_B + 2) * X_Dt;
                        H3 : constant Real :=
                          H (At_H + 3) * dA + Xc (At_B + 3) * X_Dt;
                        H4 : constant Real :=
                          H (At_H + 4) * dA + Xc (At_B + 4) * X_Dt;
                        H5 : constant Real :=
                          H (At_H + 5) * dA + Xc (At_B + 5) * X_Dt;
                        H6 : constant Real :=
                          H (At_H + 6) * dA + Xc (At_B + 6) * X_Dt;
                        H7 : constant Real :=
                          H (At_H + 7) * dA + Xc (At_B + 7) * X_Dt;
                     begin
                        H (At_H) := H0;
                        H (At_H + 1) := H1;
                        H (At_H + 2) := H2;
                        H (At_H + 3) := H3;
                        H (At_H + 4) := H4;
                        H (At_H + 5) := H5;
                        H (At_H + 6) := H6;
                        H (At_H + 7) := H7;
                        L0 := L0 + Xc (At_C) * H0;
                        L1 := L1 + Xc (At_C + 1) * H1;
                        L2 := L2 + Xc (At_C + 2) * H2;
                        L3 := L3 + Xc (At_C + 3) * H3;
                        L4 := L4 + Xc (At_C + 4) * H4;
                        L5 := L5 + Xc (At_C + 5) * H5;
                        L6 := L6 + Xc (At_C + 6) * H6;
                        L7 := L7 + Xc (At_C + 7) * H7;
                     end;
                  end loop;
                  for S in Whole .. State - 1 loop
                     H (Cells + S) := H (Cells + S) * dA + Xc (G_At + S) * X_Dt;
                     L0 := L0 + Xc (C_At + S) * H (Cells + S);
                  end loop;
                  Sum := ((L0 + L1) + (L2 + L3)) + ((L4 + L5) + (L6 + L7));
                  Share.Y (P * Inner + Ch) := Sum + Share.D (Hd) * X;
               end;
            end loop;
         end;
      end loop;
   end Run;

   --  Mamba2's gate and grouped normalization over a batch, a share of the
   --  positions each: the answer weighted by the sigmoid-weighted front of
   --  the position's projection in, then normalized by root mean square in
   --  groups -- the width B and C share -- and scaled by the gain.
   type Mamba2_Gate_Share is limited new Workers_CPU.Task_Item with record
      Inner   : Element_Count := 0;
      In_Out  : Element_Count := 0;
      Group   : Element_Count := 0;
      Epsilon : Real := 0.0;
      Gain    : T.Real_Array_Access := null;
      XZ      : T.Real_Array_Access := null;
      Y       : T.Real_Array_Access := null;
   end record;

   overriding procedure Run
     (Share : in out Mamba2_Gate_Share;
      From  : Element_Count;
      To    : Element_Count);

   overriding procedure Run
     (Share : in out Mamba2_Gate_Share;
      From  : Element_Count;
      To    : Element_Count)
   is
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Overflow_Check);

      Inner : constant Element_Count := Share.Inner;
      Grp_W : constant Element_Count := Inner / Share.Group;
      Y     : Real_Array renames Share.Y.all;
      Gate  : Real_Array (0 .. Inner - 1);
   begin
      for P in From .. To loop
         Gate := Share.XZ (P * Share.In_Out .. P * Share.In_Out + Inner - 1);
         K.SiLU (Gate);
         for C in 0 .. Inner - 1 loop
            Y (P * Inner + C) := Y (P * Inner + C) * Gate (C);
         end loop;

         for Grp in 0 .. Share.Group - 1 loop
            declare
               At_G : constant Element_Count := P * Inner + Grp * Grp_W;
               Sum  : N.Wide_Real := 0.0;
               Rms  : Real;
            begin
               for I in 0 .. Grp_W - 1 loop
                  Sum := Sum + N.Wide_Real (Y (At_G + I))
                               * N.Wide_Real (Y (At_G + I));
               end loop;
               Rms := Real (1.0 / N.Sqrt
                                    (Sum / N.Wide_Real (Grp_W)
                                     + N.Wide_Real (Share.Epsilon)));
               for I in 0 .. Grp_W - 1 loop
                  Y (At_G + I) :=
                    Y (At_G + I) * Rms * Share.Gain (Grp * Grp_W + I);
               end loop;
            end;
         end loop;
      end loop;
   end Run;

   --  Count positions through one Mamba2 layer, as Mamba_Batch takes
   --  them through a Mamba one: the projections in and out over the batch,
   --  the convolution and the scan the team's, and between them the gate
   --  and the grouped normalization, a position at a time.
   procedure Mamba2_Batch
     (Item        : in out Session;
      Source      : Model'Class;
      Current     : Layer;
      Layer_Index : Natural;
      Rows        : T.Real_Array_Access;
      Count       : Element_Count;
      Whole       : out Boolean;
      Status      : out E.Error_Info)
   is separate;

   procedure Mamba2_Step
     (Item        : in out Session;
      Source      : Model'Class;
      Current     : Layer;
      Layer_Index : Natural;
      Whole       : out Boolean;
      Status      : out E.Error_Info)
   is
   begin
      Mamba2_Batch
        (Item, Source, Current, Layer_Index, Item.Normalized, 1, Whole,
         Status);
   end Mamba2_Step;

   --  A small binary32 table against a batch of vectors, a share of the
   --  table's rows each: Out (P, J) := the unit of Tab (J) . X (P), the
   --  vector read Seg_Width further along for every Seg_Rows rows -- RWKV6's
   --  second shift projection reads each stream's own ranks. Kind 0 is no
   --  unit, 1 the hyperbolic tangent, 2 the decay exp (-exp (Bias + x)).
   type Table_Share is limited new Workers_CPU.Task_Item with record
      Tab        : T.Real_Array_Access := null;
      Width      : Element_Count := 0;
      X          : T.Real_Array_Access := null;
      X_Stride   : Element_Count := 0;
      Seg_Rows   : Element_Count := 1;
      Seg_Width  : Element_Count := 0;
      Count      : Element_Count := 0;
      Out_Rows   : T.Real_Array_Access := null;
      Out_Stride : Element_Count := 0;
      Kind       : Natural := 0;
      Bias       : T.Real_Array_Access := null;
   end record;

   overriding procedure Run
     (Share : in out Table_Share;
      From  : Element_Count;
      To    : Element_Count);

   overriding procedure Run
     (Share : in out Table_Share;
      From  : Element_Count;
      To    : Element_Count)
   is
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Overflow_Check);

      Width : constant Element_Count := Share.Width;
      Whole : constant Element_Count := Width - Width mod 8;
      Tab   : Real_Array renames Share.Tab.all;
      X     : Real_Array renames Share.X.all;
   begin
      for J in From .. To loop
         declare
            Row  : constant Element_Count := J * Width;
            Xoff : constant Element_Count :=
              (J / Share.Seg_Rows) * Share.Seg_Width;
         begin
            for P in 0 .. Share.Count - 1 loop
               declare
                  At_X : constant Element_Count := P * Share.X_Stride + Xoff;
                  L0, L1, L2, L3, L4, L5, L6, L7 : Real := 0.0;
                  Acc : N.Wide_Real;
               begin
                  for C in 0 .. Whole / 8 - 1 loop
                     declare
                        A : constant Element_Count := Row + C * 8;
                        B : constant Element_Count := At_X + C * 8;
                     begin
                        L0 := L0 + Tab (A) * X (B);
                        L1 := L1 + Tab (A + 1) * X (B + 1);
                        L2 := L2 + Tab (A + 2) * X (B + 2);
                        L3 := L3 + Tab (A + 3) * X (B + 3);
                        L4 := L4 + Tab (A + 4) * X (B + 4);
                        L5 := L5 + Tab (A + 5) * X (B + 5);
                        L6 := L6 + Tab (A + 6) * X (B + 6);
                        L7 := L7 + Tab (A + 7) * X (B + 7);
                     end;
                  end loop;
                  for C in Whole .. Width - 1 loop
                     L0 := L0 + Tab (Row + C) * X (At_X + C);
                  end loop;
                  Acc := N.Wide_Real (((L0 + L1) + (L2 + L3))
                                      + ((L4 + L5) + (L6 + L7)));
                  Share.Out_Rows (P * Share.Out_Stride + J) :=
                    (case Share.Kind is
                        when 1 => Real (N.Tanh (Acc)),
                        when 2 =>
                          Real (N.Exp (-N.Exp (N.Wide_Real (Share.Bias (J))
                                               + Acc))),
                        when others => Real (Acc));
               end;
            end loop;
         end;
      end loop;
   end Run;

   --  RWKV6's linear-attention recurrence over a batch, a share of the heads
   --  each: a head's state is its width by its width, and the positions go
   --  in order, each answer reading the state before the update with the
   --  bonus lifting the position's own key-value out of the decay.
   type Wkv_Share is limited new Workers_CPU.Task_Item with record
      Count : Element_Count := 0;
      RW    : Element_Count := 0;
      HN    : Element_Count := 0;
      Base  : Element_Count := 0;
      St    : T.Real_Array_Access := null;
      U     : T.Real_Array_Access := null;
      R     : T.Real_Array_Access := null;
      K_Row : T.Real_Array_Access := null;
      V     : T.Real_Array_Access := null;
      W     : T.Real_Array_Access := null;
      Y     : T.Real_Array_Access := null;
   end record;

   overriding procedure Run
     (Share : in out Wkv_Share;
      From  : Element_Count;
      To    : Element_Count);

   overriding procedure Run
     (Share : in out Wkv_Share;
      From  : Element_Count;
      To    : Element_Count)
   is
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Overflow_Check);

      HN : constant Element_Count := Share.HN;
      St : Real_Array renames Share.St.all;
      Y  : Real_Array renames Share.Y.all;
   begin
      for H in From .. To loop
         declare
            SB : constant Element_Count := Share.Base + H * HN * HN;
         begin
            for P in 0 .. Share.Count - 1 loop
               declare
                  At_Row : constant Element_Count := P * Share.RW + H * HN;
               begin
                  for J in 0 .. HN - 1 loop
                     Y (At_Row + J) := 0.0;
                  end loop;
                  --  A row of the state a key element, so the update and
                  --  the answer run along the value width.
                  for I in 0 .. HN - 1 loop
                     declare
                        Ki   : constant Real := Share.K_Row (At_Row + I);
                        Ri   : constant Real := Share.R (At_Row + I);
                        Ui   : constant Real := Share.U (H * HN + I);
                        Wi   : constant Real := Share.W (At_Row + I);
                        Cell : constant Element_Count := SB + I * HN;
                     begin
                        for J in 0 .. HN - 1 loop
                           declare
                              KV  : constant Real :=
                                Ki * Share.V (At_Row + J);
                              Old : constant Real := St (Cell + J);
                           begin
                              Y (At_Row + J) :=
                                Y (At_Row + J) + Ri * (Ui * KV + Old);
                              St (Cell + J) := Wi * Old + KV;
                           end;
                        end loop;
                     end;
                  end loop;
               end;
            end loop;
         end;
      end loop;
   end Run;

   --  The answer's per-head normalization -- centred, a floor of its own --
   --  scaled by the stored gain and shift, then weighted by the
   --  sigmoid-weighted gate, a share of the positions each.
   type Wkv_Out_Share is limited new Workers_CPU.Task_Item with record
      RW    : Element_Count := 0;
      HN    : Element_Count := 0;
      Gain  : T.Real_Array_Access := null;
      Shift : T.Real_Array_Access := null;
      G     : T.Real_Array_Access := null;
      Y     : T.Real_Array_Access := null;
   end record;

   overriding procedure Run
     (Share : in out Wkv_Out_Share;
      From  : Element_Count;
      To    : Element_Count);

   overriding procedure Run
     (Share : in out Wkv_Out_Share;
      From  : Element_Count;
      To    : Element_Count)
   is
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Overflow_Check);

      RW    : constant Element_Count := Share.RW;
      HN    : constant Element_Count := Share.HN;
      Floor : constant N.Wide_Real := 64.0e-5;
      Y     : Real_Array renames Share.Y.all;
      Gate  : Real_Array (0 .. RW - 1);
   begin
      for P in From .. To loop
         for H in 0 .. RW / HN - 1 loop
            declare
               Base : constant Element_Count := P * RW + H * HN;
               Mean : N.Wide_Real := 0.0;
               Var  : N.Wide_Real := 0.0;
               Inv  : Real;
               M    : Real;
            begin
               for I in 0 .. HN - 1 loop
                  Mean := Mean + N.Wide_Real (Y (Base + I));
               end loop;
               Mean := Mean / N.Wide_Real (HN);
               for I in 0 .. HN - 1 loop
                  Var := Var
                    + (N.Wide_Real (Y (Base + I)) - Mean)
                      * (N.Wide_Real (Y (Base + I)) - Mean);
               end loop;
               Inv := Real (1.0 / N.Sqrt (Var / N.Wide_Real (HN) + Floor));
               M := Real (Mean);
               for I in 0 .. HN - 1 loop
                  Y (Base + I) :=
                    (Y (Base + I) - M) * Inv * Share.Gain (H * HN + I)
                    + Share.Shift (H * HN + I);
               end loop;
            end;
         end loop;

         Gate := Share.G (P * RW .. P * RW + RW - 1);
         K.SiLU (Gate);
         for C in 0 .. RW - 1 loop
            Y (P * RW + C) := Y (P * RW + C) * Gate (C);
         end loop;
      end loop;
   end Run;

   --  Count positions through one RWKV6 block. Cur holds their ln1 outputs
   --  and Acts their residual stream, Width apart; Into receives the block's
   --  output -- both residuals taken, and the rescale -- and may be Acts. The
   --  token shifts are a subtraction a position; every projection, large or
   --  small, is taken once over the batch; the recurrence is the team's, a
   --  share of the heads each, its positions in order. A generated token is
   --  a batch of one.
   procedure RWKV6_Batch
     (Item        : in out Session;
      Source      : Model'Class;
      Current     : Layer;
      Layer_Index : Natural;
      Cur         : T.Real_Array_Access;
      Acts        : T.Real_Array_Access;
      Count       : Element_Count;
      Into        : T.Real_Array_Access;
      Whole       : out Boolean;
      Status      : out E.Error_Info)
   is separate;

   --  One position through one RWKV6 layer, on the host. Two sublayers each
   --  with its own residual, and no attention or feed-forward: a time mix
   --  where attention would be and a channel mix where the feed-forward
   --  would be, each shifted against the position before through a
   --  data-dependent interpolation, the time mix keeping a linear-attention
   --  state a head and the channel mix a squared-ReLU gate. Every
   --  normalization centres and carries a shift (LayerNorm, not root mean
   --  square). The block's output is halved every so many layers.
   --
   --  On entry Item.Normalized holds ln1 of the block input (the dispatch
   --  computed it); Item.Activation is the residual stream. The step owns
   --  both residuals and writes the block's output back into Item.Activation,
   --  so the dispatch does not join afterwards. It carries the two
   --  token-shift slots in the convolution memory and the state in the delta
   --  state, one slot, as Mamba does.
   procedure RWKV6_Step
     (Item        : in out Session;
      Source      : Model'Class;
      Current     : Layer;
      Layer_Index : Natural;
      Whole       : out Boolean;
      Status      : out E.Error_Info)
   is
   begin
      RWKV6_Batch
        (Item, Source, Current, Layer_Index, Item.Normalized,
         Item.Activation, 1, Item.Activation, Whole, Status);
   end RWKV6_Step;

   procedure Linear_Position
     (Item    : in out Session;
      Source  : Model'Class;
      Current : Layer;
      Layer_Index : Natural;
      Position : Natural;
      Status  : out E.Error_Info) is
   begin
      Product_Group
        (Item,
         [Current.Mix, Current.Z_Gate, Current.Alpha, Current.Beta],
         Item.Normalized,
         [Item.Mix_Row, Item.Z_Row, Item.Alpha_Row, Item.Beta_Row],
         Status);
      if E.Is_Error (Status) then
         return;
      end if;

      Linear_Chunk
        (Item, Source, Current, Layer_Index, Position,
         (First => (Mixed => Item.Mix_Row, Z_Gate => Item.Z_Row,
                    Alpha => Item.Alpha_Row, Beta => Item.Beta_Row,
                    Blend => Item.Blend_Row, others => 0),
          Count => 1, others => 0),
         Status);
      if E.Is_Error (Status) then
         return;
      end if;

      Product (Item, Current.Linear_Out, Item.Blend_Row, Item.Normalized, Status);
   end Linear_Position;

   --  The gate beside each head of a hybrid's full attention: the query
   --  projection wrote each head's query and then its gate, and this
   --  takes the gates out into Item.Head_Gate and closes the queries up.
   procedure Split_Head_Gates (Item : in out Session; Settings : Configuration)
   is
      Head : constant Element_Count := Element_Count (Settings.Head_Size);
      Full : Real_Array renames Item.Query_Full.all;
   begin
      for H in 0 .. Element_Count (Settings.Heads) - 1 loop
         for C in 0 .. Head - 1 loop
            Item.Query.all (H * Head + C) := Full (H * 2 * Head + C);
            Item.Head_Gate.all (H * Head + C) := Full (H * 2 * Head + Head + C);
         end loop;
      end loop;
   end Split_Head_Gates;

   --  And the blend scaled by the sigmoid of each gate, before the
   --  projection out.
   procedure Gate_Heads (Item : in out Session) is
   begin
      for C in Item.Attention.all'Range loop
         Item.Attention.all (C) :=
           Item.Attention.all (C) * Sigmoid (Item.Head_Gate.all (C));
      end loop;
   end Gate_Heads;

   --  LFM3's gate: a head's blend scaled by the sigmoid of the head's
   --  row of the table against the layer's normalized input, so the
   --  gate is a number a head where Qwen3.5's is one a component.
   procedure Gate_Rows
     (Table      : T.Real_Array;
      Input      : T.Real_Array;
      Input_At   : Element_Count;
      Blend      : in out T.Real_Array;
      Blend_At   : Element_Count;
      Heads      : Element_Count;
      Value_Size : Element_Count;
      Width      : Element_Count)
   is
   begin
      for H in 0 .. Heads - 1 loop
         declare
            Sum : Real := 0.0;
            G   : Real;
         begin
            for C in 0 .. Width - 1 loop
               Sum := Sum
                 + Table (Table'First + H * Width + C)
                   * Input (Input_At + C);
            end loop;
            G := Sigmoid (Sum);
            for C in 0 .. Value_Size - 1 loop
               Blend (Blend_At + H * Value_Size + C) :=
                 Blend (Blend_At + H * Value_Size + C) * G;
            end loop;
         end;
      end loop;
   end Gate_Rows;

   -----------------
   -- Layer_Bytes --
   -----------------

   --  The bytes a layer's matrices read for a token: every projection,
   --  and a mixture's stacks at the share of experts a token chooses.
   function Layer_Bytes (Item : Model; L : Layer) return Float is
      Total : Float := 0.0;

      procedure Add (View : T.View; Share : Float := 1.0) is
      begin
         if T.Is_Present (View) then
            Total := Total
              + Float (View.Rows) * Float (T.Row_Bytes (View)) * Share;
         end if;
      end Add;

      Used : constant Float :=
        (if Item.Settings.Experts > 0
         then Float (Item.Settings.Experts_Used)
              / Float (Item.Settings.Experts)
         else 1.0);
   begin
      Add (L.Query);
      Add (L.Q_A);
      Add (L.Q_B);
      Add (L.KV_A_MQA);
      Add (L.KV_B);
      Add (L.Key);
      Add (L.Value);
      Add (L.Attention_Out);
      Add (L.Gate);
      Add (L.Up);
      Add (L.Down);
      Add (L.Router);
      Add (L.Mix);
      Add (L.Z_Gate);
      Add (L.Alpha);
      Add (L.Beta);
      Add (L.Ssm_In);
      Add (L.Ssm_X);
      Add (L.Ssm_Dt);
      Add (L.Shared_Gate);
      Add (L.Shared_Up);
      Add (L.Shared_Down);
      Add (L.Gate_Stack, Used);
      Add (L.Up_Stack, Used);
      Add (L.Fused_Stack, Used);
      Add (L.Down_Stack, Used);
      for View of L.Qwen4_Weights loop
         Add (View);
      end loop;
      return Total;
   end Layer_Bytes;

   --  The output head: the output projection, or the embedding table where
   --  the two are tied.
   function Head_Of (Item : Model) return T.View
   is (if T.Is_Present (Item.Output) then Item.Output else Item.Embeddings);

   -----------------
   -- Token_Bytes --
   -----------------

   function Token_Bytes (Item : Model) return Float is
      Shared : constant T.View := Head_Of (Item);
      Total  : Float :=
        (if T.Is_Present (Shared)
         then Float (Shared.Rows) * Float (T.Row_Bytes (Shared))
         else 0.0);
   begin
      if Item.Layers = null then
         return 0.0;
      end if;

      for L of Item.Layers.all loop
         Total := Total + Layer_Bytes (Item, L);
      end loop;

      return Total;
   end Token_Bytes;

   -----------------
   -- Draft_Share --
   -----------------

   function Draft_Share (Item : Model) return Float is

      Shared : constant T.View := Head_Of (Item);

      --  The part of the head a draft reads.
      Drafted : constant Float :=
        (if T.Is_Present (Shared)
         then Float (Element_Count'Min (Shared.Rows, Draft_Vocabulary))
              * Float (T.Row_Bytes (Shared))
         else 0.0);

      Stack : constant Float := Token_Bytes (Item);
      Block : Float := Drafted;
   begin
      if Item.Next = null or else Item.Layers = null then
         return 1.0;
      end if;

      for L of Item.Next.all loop
         Block := Block + Layer_Bytes (Item, L);
      end loop;

      return (if Stack > 0.0 then Block / Stack else 1.0);
   end Draft_Share;

   function Draft_Memo_Of (Item : Session) return Draft_Memo
   is (Item.Drafting_Memo);

   procedure Keep_Draft_Memo (Item : in out Session; Memo : Draft_Memo) is
   begin
      Item.Drafting_Memo := Memo;
   end Keep_Draft_Memo;

   function Next_State_Width (Item : Model) return Natural
   is (if Item.Settings.Kind = Qwen4_Exp
       then Item.Settings.Qwen4.Streams * Item.Settings.Embedding
       else Item.Settings.Embedding);

   --  Qwen4's block keeps its cache beside the trunk's, in the session's
   --  own state (Open_Qwen4), on the processor.
   function Drafts_Next (Item : Session) return Boolean
   is (Item.Current not in Closed | Failed
       and then Item.Owner /= null
       and then Item.Owner.Runtime_Pairs = null
       and then Item.Owner.Next /= null
       and then (if Item.Owner.Settings.Kind = Qwen4_Exp
                 then Item.Qwen4 /= null
                 else Item.Next_Input /= null
                      and then (Item.Held = Exact or else Item.Next_Keys /= null)));

   function Last_State (Item : Session) return N.Real_Array
   is (if Item.Owner /= null and then Item.Owner.Settings.Kind = Qwen4_Exp
       then (if Item.Qwen4 /= null and then Item.Committed > 0
             then Item.Qwen4.Rooms (Q4_Last).all
             else N.Real_Array'(1 .. 0 => 0.0))
       elsif Item.Has_Final and then Item.Last_Final /= null
       then Item.Last_Final.all
       else N.Real_Array'(1 .. 0 => 0.0));

   ----------------
   -- Draft_Next --
   ----------------

   procedure Draft_Next
     (Item       : in out Session;
      Source     : Model'Class;
      Token      : Model_Runner.Tokenizer.Token_Id;
      State      : N.Real_Array;
      Position   : Natural;
      Logits     : out N.Real_Array;
      Next_State : out N.Real_Array;
      Status     : out E.Error_Info)
   is separate;

   ---------------
   -- Feed_Next --
   ---------------

   procedure Feed_Next
     (Item   : in out Session;
      Source : Model'Class;
      Tokens : Model_Runner.Tokenizer.Token_Array;
      States : N.Real_Array;
      First  : Natural;
      Status : out E.Error_Info)
   is separate;

   --  Gemma4's feed-forward on a layer with a mixture, for one position:
   --  its dense feed-forward on Item.Normalized (the residual through the
   --  layer's feed norm), normalized by Post_Feed_Norm_1; the residual
   --  normalized by Pre_Feed_Norm_2 for the experts, routed and run
   --  (Mixture) and their sum normalized by Post_Feed_Norm_2; the two
   --  added into Item.Mixture, which the caller joins as a mixture's.
   --
   --  @param Item Session whose buffers are used.
   --  @param Current The layer.
   --  @param Status Success, or why not.
   procedure Gemma4_Mixture_Body
     (Item    : in out Session;
      Current : Layer;
      Status  : out E.Error_Info)
   is
      Epsilon : constant Real := Item.Owner.Settings.Epsilon;
   begin
      Product_Group
        (Item, [Current.Gate, Current.Up], Item.Normalized, [Item.Gate, Item.Up], Status);
      if E.Is_Error (Status) then
         return;
      end if;
      declare
         Feed : constant Element_Count := Current.Gate.Rows;
         Gate : Real_Array renames Item.Gate.all (Item.Gate.all'First .. Item.Gate.all'First + Feed - 1);
         Up   : Real_Array renames Item.Up.all (Item.Up.all'First .. Item.Up.all'First + Feed - 1);
      begin
         K.GELU (Gate);
         K.Multiply (Gate, Up);
      end;
      Product (Item, Current.Down, Item.Gate, Item.Shared_Answer, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      K.RMS_Norm (Item.Shared_Answer.all, Current.Post_Feed_Norm_1.all, Epsilon, Item.Post_Room.all);
      Item.Shared_Answer.all := Item.Post_Room.all;

      K.RMS_Norm (Item.Activation.all, Current.Pre_Feed_Norm_2.all, Epsilon, Item.Expert_Input.all);
      Mixture (Item, Current, Item.Expert_Input, Item.Mixture, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      K.RMS_Norm (Item.Mixture.all, Current.Post_Feed_Norm_2.all, Epsilon, Item.Post_Room.all);
      Item.Mixture.all := Item.Post_Room.all;
      K.Add (Item.Mixture.all, Item.Shared_Answer.all);
   end Gemma4_Mixture_Body;

   --  On the processor's pool where the device runs only the layers' front
   --  halves, as Mixture is: the dense feed-forward's matrices are then the
   --  processor's, in its own layout, as the experts' are.
   procedure Gemma4_Mixture
     (Item    : in out Session;
      Current : Layer;
      Status  : out E.Error_Info)
   is
      Was : constant Boolean := Item.Host_Feed;
   begin
      Item.Host_Feed := Was or else Item.Owner.all.Split_Feed;
      Gemma4_Mixture_Body (Item, Current, Status);
      Item.Host_Feed := Was;
   exception
      when others =>
         Item.Host_Feed := Was;
         raise;
   end Gemma4_Mixture;

   --  Gemma4's embedding a layer for one position, worked out from the
   --  token's row of the table (Inputs) and the position's embedded row
   --  projected to every layer's width at once (Projected): the row scaled
   --  by the root of its width, the projection by one over the root of
   --  the model's width and normalized a layer's slice at a time, the two
   --  summed and scaled by one over the root of two, as the reference
   --  does. Written over Inputs.
   --
   --  @param Source Model whose norm and widths are read.
   --  @param Inputs The table's row in, the embedding a layer out.
   --  @param Projected The projection; changed.
   --  @param Room A layer's width of scratch.
   procedure Combine_Layer_Inputs
     (Source    : Model'Class;
      Inputs    : in out Real_Array;
      Projected : in out Real_Array;
      Room      : in out Real_Array)
   is
      Width   : constant Element_Count := Element_Count (Source.Settings.Layer_Input);
      Table   : constant Real := Real (N.Sqrt (N.Wide_Real (Width)));
      Project : constant Real :=
        Real (1.0 / N.Sqrt (N.Wide_Real (Source.Settings.Embedding)));
      Halve   : constant Real := Real (1.0 / N.Sqrt (2.0));
   begin
      for Layer in 0 .. Element_Count (Source.Settings.Layers) - 1 loop
         declare
            From : constant Element_Count := Projected'First + Layer * Width;
            Into : constant Element_Count := Inputs'First + Layer * Width;
         begin
            for Value of Projected (From .. From + Width - 1) loop
               Value := Value * Project;
            end loop;
            K.RMS_Norm
              (Projected (From .. From + Width - 1), Source.Layer_Projection_Norm.all,
               Source.Settings.Epsilon, Room);
            for Offset in 0 .. Width - 1 loop
               Inputs (Into + Offset) :=
                 (Room (Room'First + Offset) + Inputs (Into + Offset) * Table) * Halve;
            end loop;
         end;
      end loop;
   end Combine_Layer_Inputs;

   --  Gemma4's embedding a layer for one position, into Item.Layer_Inputs,
   --  from the token and the position's embedded row (Embedded), already
   --  scaled as the model scales it.
   --
   --  @param Item Session whose buffers are used.
   --  @param Source Model whose tables are read.
   --  @param Token The position's token.
   --  @param Embedded The position's embedded row.
   --  @param Status Success, or why not.
   procedure Embed_Layer_Inputs
     (Item     : in out Session;
      Source   : Model'Class;
      Token    : Token_Id;
      Embedded : T.Real_Array_Access;
      Status   : out E.Error_Info) is
   begin
      T.Dequantize_Row
        (Source.Layer_Embeddings, Element_Count (Token), Item.Layer_Inputs.all, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Product (Item, Source.Layer_Projection, Embedded, Item.Layer_Room, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Combine_Layer_Inputs
        (Source, Item.Layer_Inputs.all, Item.Layer_Room.all, Item.Layer_Gate.all);
   end Embed_Layer_Inputs;

   --  Gemma4's step at a layer's end: the layer's output gated down to its
   --  embedding a layer's width through the Gaussian unit, scaled by the
   --  layer's slice of Item.Layer_Inputs, projected back up, normalized
   --  and added to the residual; then the whole residual multiplied by the
   --  layer's output scale, where it carries one. Item.Normalized is the
   --  room the projection is made in.
   --
   --  @param Item Session whose residual is changed.
   --  @param Source Model the layer belongs to.
   --  @param Current The layer.
   --  @param Index The layer's place in the stack.
   --  @param Status Success, or why not.
   procedure Feed_Layer_Input
     (Item    : in out Session;
      Source  : Model'Class;
      Current : Layer;
      Index   : Natural;
      Status  : out E.Error_Info)
   is
   begin
      Status := E.Success;
      if Source.Settings.Layer_Input > 0 then
         declare
            Width : constant Element_Count := Element_Count (Source.Settings.Layer_Input);
            Gate  : Real_Array renames Item.Layer_Gate.all;
            From  : constant Element_Count :=
              Item.Layer_Inputs.all'First + Element_Count (Index) * Width;
         begin
            Product (Item, Current.Input_Gate, Item.Activation, Item.Layer_Gate, Status);
            if E.Is_Error (Status) then
               return;
            end if;
            K.GELU (Gate);
            for Offset in 0 .. Width - 1 loop
               Gate (Gate'First + Offset) :=
                 Gate (Gate'First + Offset) * Item.Layer_Inputs.all (From + Offset);
            end loop;
            Product (Item, Current.Input_Proj, Item.Layer_Gate, Item.Normalized, Status);
            if E.Is_Error (Status) then
               return;
            end if;
            Join_Residual
              (Source, Item.Normalized.all, Item.Activation.all,
               Current.Input_Post_Norm, null, Item.Post_Room);
         end;
      end if;

      if Current.Output_Scale /= null then
         declare
            Scale : constant Real := Current.Output_Scale.all (Current.Output_Scale.all'First);
         begin
            for Value of Item.Activation.all loop
               Value := Value * Scale;
            end loop;
         end;
      end if;
   end Feed_Layer_Input;

   --------------------
   -- Evaluate_Token --
   --------------------

   --  Evaluate's work, the logits written into Row, whose length the
   --  caller gives as Asked. Every way to success leaves through writing
   --  all of Row, so it is not cleared on the way in: a megabyte of zeros
   --  on a large vocabulary, on the serial stretch between one token's
   --  head and the next token's first layer. Evaluate clears it on a
   --  failure. Row is the session's own or the caller's: the head writes
   --  straight into the caller's where it can, a copy of the vocabulary
   --  fewer on that stretch.
   procedure Inkling_Evaluate
     (Item : in out Session; Source : Model'Class; Row : T.Real_Array_Access;
      Cancel : Model_Runner.Cancellation.Token_Reference; Status : out E.Error_Info;
      Batch_Count : Element_Count := 1; Embeddings : T.Real_Array_Access := null;
      States : T.Real_Array_Access := null; Every : T.Real_Array_Access := null;
      Normalized : Boolean := True; Transaction : Boolean := True)
   is separate;

   --  Positions of a Qwen4 model on the processor, together a layer at a
   --  time: Tokens at the session's committed count and on, the last
   --  one's distribution into Row where Row is not null, and every one's
   --  into Every from Every_At where Every is not null. The tokens are not
   --  committed here; the caller does that, as for every other
   --  architecture. At most Qwen4_Batch_Most of them. See
   --  docs/qwen4exp-forward-spec.md.
   --
   --  States, where given, takes every position's streams after the last
   --  layer from States_At, a row of Next_State_Width a position. Given
   --  Next_From, the call is the prediction block's instead (Draft_Next,
   --  Feed_Next): position I is the token beside row I of Next_From (from
   --  Next_From_At), written at the block's cache cell Cell + I; the
   --  trunk's states are not touched, States takes the block's own, and
   --  Row the last position's distribution over the first Head_Rows tokens
   --  (every one where nought).
   procedure Qwen4_Evaluate
     (Item : in out Session; Source : Model'Class; Tokens : Model_Runner.Tokenizer.Token_Array;
      Row : T.Real_Array_Access; Every : T.Real_Array_Access; Every_At : Element_Count;
      Status : out E.Error_Info;
      States : T.Real_Array_Access := null; States_At : Element_Count := 0;
      Next_From : T.Real_Array_Access := null; Next_From_At : Element_Count := 0;
      Cell : Natural := 0; Head_Rows : Element_Count := 0;
      Ahead : Model_Runner.Tokenizer.Token_Array := [];
      Front_Ready : Boolean := False;
      Front_Only : Boolean := False; Front_At : Natural := 0)
   is separate;

   --  Release a Qwen4 session's state, for Close.
   procedure Close_Qwen4 (Item : in out Session) is
      procedure Free is new Ada.Unchecked_Deallocation (Qwen4_State, Qwen4_State_Access);
      procedure Free is new Ada.Unchecked_Deallocation (Qwen4_Picks, Qwen4_Picks_Access);
   begin
      if Item.Qwen4 /= null then
         for Room of Item.Qwen4.Rooms loop
            T.Free (Room);
         end loop;
         T.Free (Item.Qwen4.Check_Delta);
         T.Free (Item.Qwen4.Check_Conv);
         T.Free (Item.Qwen4.Check_History);
         T.Free (Item.Qwen4.Front_Delta);
         T.Free (Item.Qwen4.Front_Conv);
         T.Free (Item.Qwen4.Front_History);
         T.Free (Item.Qwen4.Ahead_Streams);
         Free (Item.Qwen4.Picks);
         Free (Item.Qwen4);
      end if;
   end Close_Qwen4;

   --  What a Qwen4 session carries from one position to the next, cleared:
   --  the convolution memories and the states, for a session back at its
   --  front. The caches -- keys, values, the indexer's keys and pools --
   --  are written at a position before anything reads them there, so a
   --  long context's are left as they are rather than touched whole.
   procedure Clear_Qwen4 (Item : in out Session) is
   begin
      if Item.Qwen4 /= null then
         for Which in Qwen4_Room range Q4_Conv .. Q4_Hash_Conv loop
            Item.Qwen4.Rooms (Which).all := [others => 0.0];
         end loop;
         Item.Qwen4.Slot := 0;
         Item.Qwen4.Round_Start := 0;
         Item.Qwen4.Round_Count := 0;
         Item.Qwen4.Check_At := 0;
         Item.Qwen4.Front_At := 0;
         --  The device's copy is nothing the session reads any more, and
         --  the host's is the session's.
         Item.Qwen4.Device_States := False;
         Item.Qwen4.Device_Upto := 0;
         Item.Qwen4.Host_Behind := False;
         Item.Qwen4.Next_Upto := 0;
         Item.Qwen4.Next_Behind := False;
         Item.Qwen4.Device_Cells := 0;
         Item.Qwen4.Index_Usage := (Host_Bytes => Item.Qwen4.Index_Usage.Host_Bytes, others => 0);
      end if;
   end Clear_Qwen4;

   --  How long a Qwen4 room is: a kept one for Capacity positions, a
   --  batch's for one position of the batch.
   function Qwen4_Room_Size (Settings : Configuration; Capacity : Natural; Which : Qwen4_Room)
     return Element_Count
   is
      Q : Qwen4_Configuration renames Settings.Qwen4;
      H : constant Element_Count := Element_Count (Settings.Embedding);
      Streamed : constant Element_Count := Element_Count (Q.Streams) * H;
      Mix : constant Element_Count := Element_Count (2 * Q.Key_Heads * Q.State_Size + Q.Inner_Size);
      Heads_Wide : constant Element_Count := Element_Count (Settings.Heads * Settings.Head_Size);
      KV : constant Element_Count := Element_Count (Settings.KV_Heads * Settings.Head_Size);
      Index_Width : constant Element_Count := Element_Count (Q.Indexer_Width);
      Cells : constant Natural := Qwen4_Cells (Capacity);
      Pools : constant Element_Count := (if Q.Pool = 0 then 0 else Element_Count (Cells / Q.Pool));
      Attending : constant Natural := Qwen4_Attending (Settings);
      Square : constant Element_Count :=
        Element_Count (Q.Linear_Count * Q.Value_Heads) * Element_Count (Q.State_Size) * Element_Count (Q.State_Size);
      Kept : constant Element_Count := Element_Count ((Q.PLE_Kernel - 1) * Q.PLE_Ngram);
   begin
      return
        (case Which is
           when Q4_Conv => Element_Count'Max (1, Element_Count (Q.Linear_Count * (Q.Conv_Kernel - 1)) * Mix),
           when Q4_Delta =>
             Element_Count'Max (1, 2 * Square + Qwen4_Records (Settings)),
           when Q4_Hash_Conv => Element_Count'Max (1, Kept * Streamed),
           when Q4_Round_Conv =>
             Element_Count'Max (1, Element_Count (Q.Linear_Count * (Q.Conv_Kernel - 1 + Qwen4_Round_Most)) * Mix),
           when Q4_Round_Hash => Element_Count'Max (1, (Kept + Qwen4_Round_Most) * Streamed),
           when Q4_Last => Streamed,
           when Q4_Keys | Q4_Values => Element_Count'Max (1, Element_Count (Attending * Cells) * KV),
           when Q4_Index_Keys =>
             (if Q.Pool = 0 then 1 else Element_Count'Max (1, Element_Count (Attending * Cells) * Index_Width)),
           when Q4_Index_Pools => Element_Count'Max (1, Element_Count (Attending) * Pools * Index_Width),
           when Q4_Index_Scores => Element_Count'Max (1, Pools),
           when Q4_Next_In => 2 * Streamed,
           when Q4_Index_Query => Element_Count'Max (1, Element_Count (Q.Indexer_Heads) * Index_Width),
           when Q4_Index_Key => Element_Count'Max (1, Index_Width),
           when Q4_Streams | Q4_Normed | Q4_Gate | Q4_Hash_Key | Q4_Hash_Gated => Streamed,
           when Q4_Down_Out => Element_Count (Q.Stream_Rank + Q.Streams),
           when Q4_Low => Element_Count (Q.Stream_Rank),
           when Q4_Inject => Element_Count (Q.Streams),
           when Q4_Mixed | Q4_Output | Q4_Hash_Value => H,
           when Q4_Wide => Element_Count'Max (Mix + Element_Count (Q.Inner_Size), 2 * Heads_Wide),
           when Q4_Small => Element_Count (2 * Q.Value_Heads),
           when Q4_Query | Q4_Head_Gate => Heads_Wide,
           when Q4_Blend => Element_Count'Max (Element_Count (Q.Inner_Size),
                                            Element_Count (Settings.Heads * Settings.Value_Size)),
           when Q4_Key_Row | Q4_Value_Row => KV,
           when Q4_Hash_Row => Element_Count (Q.PLE_Heads * Q.PLE_Width));
   end Qwen4_Room_Size;

   --  A Qwen4 session's batch rooms made room for Rows positions, where
   --  they hold fewer: what a room too small held is not kept, and a room
   --  large enough is left as it is. A batch the device reads uses four of
   --  them -- the embedding, the streams, the prediction block's input and
   --  the hash embedding's rows (Device_Only) -- and the others, ~360 KB
   --  a position, 0.7 GB of the host's at a device call of 2,048 and 1.5
   --  at one of 4,096, stay at the processor's batch.
   procedure Fit_Qwen4 (Item : in out Session; Settings : Configuration; Rows : Element_Count;
                        Status : out E.Error_Info; Device_Only : Boolean := False) is
      procedure Free is new Ada.Unchecked_Deallocation (Qwen4_Picks, Qwen4_Picks_Access);
      Top : constant Element_Count :=
        (if Settings.Qwen4.Pool = 0 then 1 else Element_Count (Settings.Qwen4.Indexer_Top_K / Settings.Qwen4.Pool));
   begin
      Status := E.Success;
      if Item.Qwen4 = null then
         Status := E.Make (E.Lifecycle_Invalid_State);
         return;
      end if;
      if Item.Qwen4.Rows >= Rows then
         return;
      end if;
      for Which in Qwen4_Batch_Room loop
         if not Device_Only or else Which in Q4_Streams | Q4_Mixed | Q4_Next_In | Q4_Hash_Row then
            declare
               Wanted : constant Element_Count := Rows * Qwen4_Room_Size (Settings, Item.Qwen4.Capacity, Which);
            begin
               if Item.Qwen4.Rooms (Which) = null or else Item.Qwen4.Rooms (Which).all'Length < Wanted then
                  T.Free (Item.Qwen4.Rooms (Which));
                  T.Allocate (Wanted, Item.Qwen4.Rooms (Which));
                  if Item.Qwen4.Rooms (Which) = null then
                     Item.Qwen4.Rows := 0;
                     Status := E.Make (E.Memory_Allocation_Failed);
                     return;
                  end if;
                  Item.Qwen4.Rooms (Which).all := [others => 0.0];
               end if;
            end;
         end if;
      end loop;
      if Device_Only then
         return;
      end if;
      Free (Item.Qwen4.Picks);
      begin
         Item.Qwen4.Picks := new Qwen4_Picks (0 .. Rows * Element_Count'Max (1, Top) - 1);
      exception
         when Storage_Error =>
            Item.Qwen4.Rows := 0;
            Status := E.Make (E.Memory_Allocation_Failed);
            return;
      end;
      Item.Qwen4.Rows := Rows;
   end Fit_Qwen4;

   ----------------
   -- Qwen4_Home --
   ----------------

   procedure Qwen4_Home (Item : in out Session; Ok : out Boolean; Trunk : Boolean := True) is
      package Device renames Model_Runner.Backend.Device;
      Settings : Configuration renames Item.Owner.Settings;
      Q : Qwen4_Configuration renames Settings.Qwen4;
      S : Qwen4_State renames Item.Qwen4.all;
      State : constant Element_Count := Element_Count (Q.State_Size);
      Square : constant Element_Count := State * State;
      Value_Heads : constant Element_Count := Element_Count (Q.Value_Heads);
      Linear_Count : constant Element_Count := Element_Count (Q.Linear_Count);
      Full_Count : constant Element_Count := Element_Count (Q.Full_Count);
      Host_Layers : constant Natural := Qwen4_Host_Attention (Settings, S.Split_From);
      Attending_Count : constant Element_Count := Element_Count (Qwen4_Attending (Settings) - Host_Layers);
      Mix : constant Element_Count := Element_Count (2 * Q.Key_Heads * Q.State_Size + Q.Inner_Size);
      Memory_Room : constant Element_Count := (Element_Count (Q.Conv_Kernel) - 1) * Mix;
      Streams : constant Element_Count := Element_Count (Q.Streams);
      Streamed : constant Element_Count := Streams * Element_Count (Settings.Embedding);
      Hash_Kept : constant Element_Count := Element_Count ((Q.PLE_Kernel - 1) * Q.PLE_Ngram);
      Hash_Width : constant Element_Count := Element_Count (Q.PLE_Heads * Q.PLE_Width);
      Index_Width : constant Element_Count := Element_Count (Q.Indexer_Width);
      Pool : constant Element_Count := Element_Count'Max (1, Element_Count (Q.Pool));
      KV : constant Element_Count := Element_Count (Settings.KV_Heads * Settings.Head_Size);
      Cells : constant Element_Count := Element_Count (Qwen4_Cells (S.Capacity));
      Device_Cells : constant Element_Count := Element_Count (S.Device_Cells);
      Slot_Every : constant Element_Count := Linear_Count * Value_Heads * Square;
      Read_Slot : constant Element_Count := Element_Count (S.Slot) * Slot_Every;
      --  The device's state room, laid out as Qwen4_Evaluate lays it out:
      --  the ring's slots, the one the states are in that of the position
      --  they stand at.
      Table_Room : constant Element_Count := 256;
      Ring_Every : constant Element_Count := Linear_Count * (Memory_Room + Value_Heads * Square);
      Ring_At : constant Element_Count :=
        Element_Count (S.Device_States_At mod Qwen4_Ring_Slots (S)) * Ring_Every;
      Conv_From : constant Element_Count := Table_Room + Ring_At;
      Delta_From : constant Element_Count := Conv_From + Linear_Count * Memory_Room;
      History_From : constant Element_Count :=
        Table_Room + Element_Count (Qwen4_Ring_Slots (S)) * Ring_Every;
      --  The layers the device holds: in a split, from Split_From on.
      Linear_First, Full_First : Element_Count := 0;
      Gates_From : constant Element_Count := History_From + 2 * Hash_Kept * Streamed;
      Rows_From : constant Element_Count := Gates_From + Element_Count (Qwen4_Device_Most) * Streams;
      Raw_From : constant Element_Count := Rows_From + Element_Count (Qwen4_Device_Most) * Hash_Width;
      Pools_From : constant Element_Count := Raw_From + Attending_Count * Device_Cells * Index_Width;
      Layer_Cache : constant Element_Count := 2 * Device_Cells * KV;
      Stamp : constant Device.Room_Stamp := Device.Rooms_Stamp;
      function Room (Which : Qwen4_Room) return T.Real_Array_Access is (S.Rooms (Which));

      --  An attention layer's (Ordinal's) keys, values, raw indexer keys and
      --  pools of the positions From to Upto.
      procedure Fetch (Ordinal, From, Upto : Element_Count) is
         Slot : constant Element_Count := Ordinal - Full_First;
         Into : constant Element_Count := Ordinal * Cells * KV + From * KV;
         Span : constant Element_Count := (Upto - From) * KV;
         Raw_At : constant Element_Count := Ordinal * Cells * Index_Width;
         Pools_At : constant Element_Count := Ordinal * (Cells / Pool) * Index_Width;
         Raw_There : constant Element_Count := Slot * Device_Cells * Index_Width;
         Pools_There : constant Element_Count := Slot * (Device_Cells / Pool) * Index_Width;
         First_Pool : constant Element_Count := From / Pool;
         Last_Pool : constant Element_Count := Upto / Pool;
      begin
         if Upto <= From or else not Ok then
            return;
         end if;
         Device.Get_Cache (Slot * Layer_Cache + From * KV, Room (Q4_Keys).all (Into .. Into + Span - 1), Ok);
         if Ok then
            Device.Get_Cache (Slot * Layer_Cache + Device_Cells * KV + From * KV,
                              Room (Q4_Values).all (Into .. Into + Span - 1), Ok);
         end if;
         if not Ok or else Q.Pool = 0 then
            return;
         end if;
         Device.Get_State
           (Raw_From + Raw_There + From * Index_Width,
            Room (Q4_Index_Keys).all (Raw_At + From * Index_Width .. Raw_At + Upto * Index_Width - 1), Ok);
         if Ok then
            S.Index_Usage.Downloaded := S.Index_Usage.Downloaded
              + 4 * Interfaces.Unsigned_64 ((Upto - From) * Index_Width);
         end if;
         if Ok and then Last_Pool > First_Pool then
            Device.Get_State
              (Pools_From + Pools_There + First_Pool * Index_Width,
               Room (Q4_Index_Pools).all
                 (Pools_At + First_Pool * Index_Width .. Pools_At + Last_Pool * Index_Width - 1), Ok);
            if Ok then
               S.Index_Usage.Downloaded := S.Index_Usage.Downloaded
                 + 4 * Interfaces.Unsigned_64 ((Last_Pool - First_Pool) * Index_Width);
            end if;
         end if;
      end Fetch;
   begin
      Ok := True;
      if not (Trunk and then S.Host_Behind) and then not S.Next_Behind then
         return;
      end if;
      if Stamp.Writes /= S.Device_Writes or else Stamp.Runs /= S.Device_Runs
        or else (Trunk and then S.Host_Behind and then not S.Device_States)
      then
         Ok := False;
         return;
      end if;
      if S.Split_From > 0 then
         Qwen4_Split_Ordinals (Settings, S.Split_From, Linear_First, Full_First);
      end if;
      if Trunk and then S.Host_Behind then
         for Ordinal in Linear_First .. Linear_Count - 1 loop
            exit when not Ok;
            Device.Get_State
              (Conv_From + Ordinal * Memory_Room,
               Room (Q4_Conv).all (Ordinal * Memory_Room .. (Ordinal + 1) * Memory_Room - 1), Ok);
            exit when not Ok;
            Device.Get_State
              (Delta_From + Ordinal * Value_Heads * Square,
               Room (Q4_Delta).all (Read_Slot + Ordinal * Value_Heads * Square
                                    .. Read_Slot + (Ordinal + 1) * Value_Heads * Square - 1), Ok);
         end loop;
         if Ok and then Hash_Kept > 0 and then S.Split_From = 0 then
            Device.Get_State
              (History_From + Element_Count (S.Device_History) * Hash_Kept * Streamed,
               Room (Q4_Hash_Conv).all (0 .. Hash_Kept * Streamed - 1), Ok);
         end if;
         for Ordinal in Full_First .. Full_Count - 1 loop
            Fetch (Ordinal, Element_Count (S.Host_From), Element_Count (S.Device_Upto));
         end loop;
      end if;
      if S.Next_Behind then
         Fetch (Full_Count, Element_Count (S.Next_From), Element_Count (S.Next_Upto));
      end if;
      if Ok then
         if Trunk then
            S.Host_Behind := False;
         end if;
         S.Next_Behind := False;
      end if;
   end Qwen4_Home;

   function Qwen4_Split_Wanted return Boolean is (Qwen4_Split_Allowed);

   procedure Qwen4_Split_Ordinals
     (Settings : Configuration; From : Natural; Linear_First, Full_First : out Element_Count)
   is
      Q : Qwen4_Configuration renames Settings.Qwen4;
   begin
      Linear_First := 0;
      Full_First := 0;
      for Index in 0 .. Natural'Min (From, Settings.Layers) - 1 loop
         if Q.Recurrent (Index) then
            Linear_First := Linear_First + 1;
         else
            Full_First := Full_First + 1;
         end if;
      end loop;
   end Qwen4_Split_Ordinals;

   procedure Qwen4_Take_Device (Item : in out Session; Ok : out Boolean) is
      Holder : constant Session_Reference := Qwen4_Holder;
   begin
      Ok := True;
      if Holder = null or else Holder = Item'Unchecked_Access then
         return;
      end if;
      Qwen4_Holder := null;
      if Holder.Qwen4 /= null and then (Holder.Qwen4.Host_Behind or else Holder.Qwen4.Next_Behind) then
         Qwen4_Home (Session (Holder.all), Ok);
      end if;
      --  Brought home or not, nothing of the holder's is there any more.
      if Holder.Qwen4 /= null then
         Holder.Qwen4.Device_States := False;
         Holder.Qwen4.Device_Upto := 0;
         Holder.Qwen4.Next_Upto := 0;
      end if;
   end Qwen4_Take_Device;

   --------------------
   -- Qwen4_Snapshot --
   --------------------

   Qwen4_Snapshot_Magic : constant := 16#4D52_5134_5345_0001#;
   Qwen4_Snapshot_Version : constant := 1;

   procedure Qwen4_Snapshot
     (Item : in out Session; Source : Model'Class; Into : out B.Byte_Array_Access; Status : out E.Error_Info)
   is
      Settings : Configuration renames Source.Settings;
      Q : Qwen4_Configuration renames Settings.Qwen4;
      At_Byte : B.Byte_Count := 0;
      Home : Boolean;

      procedure Put (Value : Interfaces.Unsigned_64) is
      begin
         Into.all (Into.all'First + At_Byte .. Into.all'First + At_Byte + 7) := B.Put_U64 (Value);
         At_Byte := At_Byte + 8;
      end Put;

      procedure Put_Reals (Values : Real_Array) is
         use type Interfaces.Unsigned_32;
      begin
         for Value of Values loop
            declare
               Bits : constant Interfaces.Unsigned_32 := N.Bits (Value);
               At_First : constant B.Byte_Count := Into.all'First + At_Byte;
            begin
               Into.all (At_First) := B.Byte (Bits and 16#FF#);
               Into.all (At_First + 1) := B.Byte (Interfaces.Shift_Right (Bits, 8) and 16#FF#);
               Into.all (At_First + 2) := B.Byte (Interfaces.Shift_Right (Bits, 16) and 16#FF#);
               Into.all (At_First + 3) := B.Byte (Interfaces.Shift_Right (Bits, 24));
               At_Byte := At_Byte + 4;
            end;
         end loop;
      end Put_Reals;
   begin
      Into := null;
      Status := E.Success;
      if Item.Current not in Ready | Evaluating_Prompt | Generating or else Item.Owner = null
        or else Item.Qwen4 = null
      then
         Status := E.Make (E.Lifecycle_Invalid_State);
         return;
      end if;
      Qwen4_Home (Item, Home);
      if not Home then
         Status := E.Make (E.Backend_Device_Refused);
         return;
      end if;
      declare
         S : Qwen4_State renames Item.Qwen4.all;
         Held : constant Element_Count := Element_Count (Item.Committed);
         Attending : constant Element_Count := Element_Count (Qwen4_Attending (Settings));
         Cells : constant Element_Count := Element_Count (Qwen4_Cells (S.Capacity));
         KV : constant Element_Count := Element_Count (Settings.KV_Heads * Settings.Head_Size);
         Index_Width : constant Element_Count := Element_Count (Q.Indexer_Width);
         Pool : constant Element_Count := Element_Count'Max (1, Element_Count (Q.Pool));
         Pools_Held : constant Element_Count := Held / Pool;
         Every : constant Element_Count :=
           Element_Count (Q.Linear_Count * Q.Value_Heads) * Element_Count (Q.State_Size) * Element_Count (Q.State_Size);
         Memory : Real_Array renames S.Rooms (Q4_Conv).all;
         History : Real_Array renames S.Rooms (Q4_Hash_Conv).all;
         Ledger : Real_Array renames S.Rooms (Q4_Delta).all;
         Slot_At : constant Element_Count := Ledger'First + Element_Count (S.Slot) * Every;
         States : constant B.Byte_Count :=
           B.Byte_Count (Every + Memory'Length + History'Length) * 4;
         Length : constant B.Byte_Count :=
           6 * 8 + B.Byte_Count (Held) * 8
           + B.Byte_Count (Attending) * B.Byte_Count (2 * Held * KV + Held * Index_Width + Pools_Held * Index_Width) * 4
           + States
           + 8 + (if S.Check_At > 0 and then S.Check_At <= Item.Committed then States else 0)
           + 8 + (if S.Front_At > 0 and then S.Front_At <= Item.Committed then States else 0);
      begin
         begin
            Into := new B.Byte_Array (1 .. Length);
         exception
            when Storage_Error =>
               Into := null;
         end;
         if Into = null then
            Status := E.Make (E.Memory_Allocation_Failed);
            return;
         end if;
         Put (Qwen4_Snapshot_Magic);
         Put (Qwen4_Snapshot_Version);
         Put (Cache_Identity (Source, Item));
         Put (Interfaces.Unsigned_64 (Item.Context));
         Put (Interfaces.Unsigned_64 (Held));
         Put (Interfaces.Unsigned_64 (S.Slot));
         for Index in 0 .. Natural (Held) - 1 loop
            Put (Interfaces.Unsigned_64 (Item.History.all (Index)));
         end loop;
         for Ordinal in 0 .. Attending - 1 loop
            declare
               At_Row : constant Element_Count := Ordinal * Cells * KV;
               Raw_At : constant Element_Count := Ordinal * Cells * Index_Width;
               Pools_At : constant Element_Count := Ordinal * (Cells / Pool) * Index_Width;
            begin
               Put_Reals (S.Rooms (Q4_Keys).all (At_Row .. At_Row + Held * KV - 1));
               Put_Reals (S.Rooms (Q4_Values).all (At_Row .. At_Row + Held * KV - 1));
               Put_Reals (S.Rooms (Q4_Index_Keys).all (Raw_At .. Raw_At + Held * Index_Width - 1));
               Put_Reals (S.Rooms (Q4_Index_Pools).all (Pools_At .. Pools_At + Pools_Held * Index_Width - 1));
            end;
         end loop;
         Put_Reals (Ledger (Slot_At .. Slot_At + Every - 1));
         Put_Reals (Memory);
         Put_Reals (History);
         if S.Check_At > 0 and then S.Check_At <= Item.Committed then
            Put (Interfaces.Unsigned_64 (S.Check_At));
            Put_Reals (S.Check_Delta.all);
            Put_Reals (S.Check_Conv.all);
            Put_Reals (S.Check_History.all (S.Check_History.all'First .. S.Check_History.all'First
                                                                        + History'Length - 1));
         else
            Put (0);
         end if;
         if S.Front_At > 0 and then S.Front_At <= Item.Committed then
            Put (Interfaces.Unsigned_64 (S.Front_At));
            Put_Reals (S.Front_Delta.all);
            Put_Reals (S.Front_Conv.all);
            Put_Reals (S.Front_History.all (S.Front_History.all'First .. S.Front_History.all'First
                                                                        + History'Length - 1));
         else
            Put (0);
         end if;
         if At_Byte /= Length then
            B.Free (Into);
            Status := E.Make (E.Internal_Invariant_Violated);
         end if;
      end;
   end Qwen4_Snapshot;

   -----------------
   -- Qwen4_Adopt --
   -----------------

   procedure Qwen4_Adopt
     (Item : in out Session; Source : Model'Class; From : B.Byte_Array; Status : out E.Error_Info)
   is
      Settings : Configuration renames Source.Settings;
      Q : Qwen4_Configuration renames Settings.Qwen4;
      At_Byte : B.Byte_Count := 0;
      Trouble : Boolean := False;

      procedure Refuse (Code : E.Error_Code; What : String) is
      begin
         if not Trouble then
            Trouble := True;
            Status := E.Make (Code);
            E.Add_Text (Status, "reason", What, E.Param_Text);
         end if;
      end Refuse;

      function Get return Interfaces.Unsigned_64 is
         Ok : Boolean;
         Value : Interfaces.Unsigned_64;
      begin
         if Trouble then
            return 0;
         end if;
         Value := B.Get_U64 (From, At_Byte, Ok);
         if not Ok then
            Refuse (E.Lifecycle_Cache_Unreadable, "truncated");
            return 0;
         end if;
         At_Byte := At_Byte + 8;
         return Value;
      end Get;

      procedure Get_Reals (Into : out Real_Array) is
         Ok : Boolean;
      begin
         Into := [others => 0.0];
         if Trouble then
            return;
         end if;
         if B.Byte_Count (From'Length) - At_Byte < B.Byte_Count (Into'Length) * 4 then
            Refuse (E.Lifecycle_Cache_Unreadable, "truncated");
            return;
         end if;
         for Value of Into loop
            Value := N.From_Bits (B.Get_U32 (From, At_Byte, Ok));
            At_Byte := At_Byte + 4;
         end loop;
      end Get_Reals;
   begin
      Status := E.Success;
      if Item.Current not in Ready | Evaluating_Prompt | Generating or else Item.Owner = null
        or else Item.Qwen4 = null
      then
         Status := E.Make (E.Lifecycle_Invalid_State);
         return;
      end if;
      Reset (Item);
      declare
         S : Qwen4_State renames Item.Qwen4.all;
         Magic : constant Interfaces.Unsigned_64 := Get;
         Version : constant Interfaces.Unsigned_64 := Get;
         Mark : constant Interfaces.Unsigned_64 := Get;
         Room : constant Interfaces.Unsigned_64 := Get;
         Filled : constant Interfaces.Unsigned_64 := Get;
         Slot : constant Interfaces.Unsigned_64 := Get;
         Attending : constant Element_Count := Element_Count (Qwen4_Attending (Settings));
         Cells : constant Element_Count := Element_Count (Qwen4_Cells (S.Capacity));
         KV : constant Element_Count := Element_Count (Settings.KV_Heads * Settings.Head_Size);
         Index_Width : constant Element_Count := Element_Count (Q.Indexer_Width);
         Pool : constant Element_Count := Element_Count'Max (1, Element_Count (Q.Pool));
         Every : constant Element_Count :=
           Element_Count (Q.Linear_Count * Q.Value_Heads) * Element_Count (Q.State_Size) * Element_Count (Q.State_Size);
         Held : Element_Count := 0;
      begin
         if not Trouble and then Magic /= Qwen4_Snapshot_Magic then
            Refuse (E.Lifecycle_Cache_Unreadable, "not a saved session");
         end if;
         if not Trouble and then Version /= Qwen4_Snapshot_Version then
            Refuse (E.Lifecycle_Cache_Unreadable, "another version");
         end if;
         if not Trouble and then Mark /= Cache_Identity (Source, Item) then
            Refuse (E.Lifecycle_Cache_Mismatched, "another model");
         end if;
         if not Trouble and then Room /= Interfaces.Unsigned_64 (Item.Context) then
            Refuse (E.Lifecycle_Cache_Mismatched, "another context");
         end if;
         if not Trouble and then (Filled > Interfaces.Unsigned_64 (S.Capacity) or else Slot > 1) then
            Refuse (E.Lifecycle_Cache_Unreadable, "more than the context");
         end if;
         if not Trouble then
            Held := Element_Count (Filled);
            for Index in 0 .. Natural (Held) - 1 loop
               declare
                  Value : constant Interfaces.Unsigned_64 := Get;
               begin
                  exit when Trouble;
                  if Value >= Interfaces.Unsigned_64 (Settings.Vocabulary) then
                     Refuse (E.Lifecycle_Cache_Unreadable, "token out of range");
                     exit;
                  end if;
                  Item.History.all (Index) := Model_Runner.Tokenizer.Token_Id (Value);
               end;
            end loop;
         end if;
         for Ordinal in 0 .. Attending - 1 loop
            exit when Trouble;
            declare
               At_Row : constant Element_Count := Ordinal * Cells * KV;
               Raw_At : constant Element_Count := Ordinal * Cells * Index_Width;
               Pools_At : constant Element_Count := Ordinal * (Cells / Pool) * Index_Width;
            begin
               Get_Reals (S.Rooms (Q4_Keys).all (At_Row .. At_Row + Held * KV - 1));
               Get_Reals (S.Rooms (Q4_Values).all (At_Row .. At_Row + Held * KV - 1));
               Get_Reals (S.Rooms (Q4_Index_Keys).all (Raw_At .. Raw_At + Held * Index_Width - 1));
               Get_Reals (S.Rooms (Q4_Index_Pools).all (Pools_At .. Pools_At + (Held / Pool) * Index_Width - 1));
            end;
         end loop;
         if not Trouble then
            S.Slot := Natural (Slot);
            declare
               Ledger : Real_Array renames S.Rooms (Q4_Delta).all;
               Slot_At : constant Element_Count := Ledger'First + Element_Count (S.Slot) * Every;
            begin
               Get_Reals (Ledger (Slot_At .. Slot_At + Every - 1));
            end;
            Get_Reals (S.Rooms (Q4_Conv).all);
            Get_Reals (S.Rooms (Q4_Hash_Conv).all);
         end if;
         --  The two checkpoints, where kept.
         for Front in Boolean loop
            exit when Trouble;
            declare
               At_Position : constant Interfaces.Unsigned_64 := Get;
            begin
               if not Trouble and then At_Position > 0 then
                  if At_Position > Filled then
                     Refuse (E.Lifecycle_Cache_Unreadable, "a checkpoint past the end");
                  else
                     if Front then
                        if S.Front_Delta = null then
                           T.Allocate (Every, S.Front_Delta);
                        end if;
                        if S.Front_Conv = null then
                           T.Allocate (S.Rooms (Q4_Conv).all'Length, S.Front_Conv);
                        end if;
                        if S.Front_History = null then
                           T.Allocate (Element_Count'Max (1, S.Rooms (Q4_Hash_Conv).all'Length), S.Front_History);
                        end if;
                        Get_Reals (S.Front_Delta.all);
                        Get_Reals (S.Front_Conv.all);
                        Get_Reals (S.Front_History.all (S.Front_History.all'First .. S.Front_History.all'First
                                                         + S.Rooms (Q4_Hash_Conv).all'Length - 1));
                        S.Front_At := Natural (At_Position);
                     else
                        if S.Check_Delta = null then
                           T.Allocate (Every, S.Check_Delta);
                        end if;
                        if S.Check_Conv = null then
                           T.Allocate (S.Rooms (Q4_Conv).all'Length, S.Check_Conv);
                        end if;
                        if S.Check_History = null then
                           T.Allocate (Element_Count'Max (1, S.Rooms (Q4_Hash_Conv).all'Length), S.Check_History);
                        end if;
                        Get_Reals (S.Check_Delta.all);
                        Get_Reals (S.Check_Conv.all);
                        Get_Reals (S.Check_History.all (S.Check_History.all'First .. S.Check_History.all'First
                                                         + S.Rooms (Q4_Hash_Conv).all'Length - 1));
                        S.Check_At := Natural (At_Position);
                     end if;
                  end if;
               end if;
            end;
         end loop;
         if not Trouble and then At_Byte /= B.Byte_Count (From'Length) then
            Refuse (E.Lifecycle_Cache_Unreadable, "bytes past the end");
         end if;
         if Trouble then
            Reset (Item);
            return;
         end if;
         --  The host's copy is the session's; nothing the device holds is.
         S.Round_Count := 0;
         S.Host_Behind := False;
         S.Next_Behind := False;
         S.Device_States := False;
         S.Device_Upto := 0;
         S.Next_Upto := 0;
         for Index in 0 .. Natural (Held) - 1 loop
            Set_Mark (Item, Index);
         end loop;
         Item.Committed := Natural (Held);
      end;
   end Qwen4_Adopt;

   ---------------------------
   -- Qwen4_Keep_Checkpoint --
   ---------------------------

   procedure Qwen4_Keep_Checkpoint (Item : in out Session; Front : Boolean := False) is
      Settings : Configuration renames Item.Owner.Settings;
      Q : Qwen4_Configuration renames Settings.Qwen4;
      Every : constant Element_Count :=
        Element_Count (Q.Linear_Count * Q.Value_Heads) * Element_Count (Q.State_Size) * Element_Count (Q.State_Size);
      S : Qwen4_State renames Item.Qwen4.all;
      Ledger : Real_Array renames S.Rooms (Q4_Delta).all;
      Memory : Real_Array renames S.Rooms (Q4_Conv).all;
      History : Real_Array renames S.Rooms (Q4_Hash_Conv).all;
      From : constant Element_Count := Ledger'First + Element_Count (S.Slot) * Every;

      procedure Keep (Delta_Copy, Conv_Copy, History_Copy : in out T.Real_Array_Access; At_Position : out Natural) is
      begin
         At_Position := 0;
         if Delta_Copy = null then
            T.Allocate (Every, Delta_Copy);
         end if;
         if Conv_Copy = null then
            T.Allocate (Memory'Length, Conv_Copy);
         end if;
         if History_Copy = null then
            T.Allocate (Element_Count'Max (1, History'Length), History_Copy);
         end if;
         if Delta_Copy = null or else Conv_Copy = null or else History_Copy = null then
            return;
         end if;
         Delta_Copy.all := Ledger (From .. From + Every - 1);
         Conv_Copy.all := Memory;
         if History'Length > 0 then
            History_Copy.all := History;
         end if;
         At_Position := Item.Committed;
      end Keep;
   begin
      if Front then
         Keep (S.Front_Delta, S.Front_Conv, S.Front_History, S.Front_At);
      else
         Keep (S.Check_Delta, S.Check_Conv, S.Check_History, S.Check_At);
      end if;
   end Qwen4_Keep_Checkpoint;

   ------------------------------
   -- Qwen4_Restore_Checkpoint --
   ------------------------------

   procedure Qwen4_Restore_Checkpoint (Item : in out Session; Position : Natural; Status : out E.Error_Info) is
   begin
      Status := E.Success;
      if Item.Qwen4 = null or else Position = 0
        or else (Position /= Item.Qwen4.Check_At and then Position /= Item.Qwen4.Front_At)
        or else (Item.Qwen4.Host_Behind and then Item.Qwen4.Host_From < Position)
        or else (Item.Qwen4.Next_Behind and then Item.Qwen4.Next_From < Position)
      then
         Status := E.Make (E.Arch_Unsupported_Feature);
         E.Add_Text (Status, "feature", "qwen4exp.rewind", E.Param_Identifier);
         return;
      end if;
      declare
         Settings : Configuration renames Item.Owner.Settings;
         Q : Qwen4_Configuration renames Settings.Qwen4;
         Every : constant Element_Count :=
           Element_Count (Q.Linear_Count * Q.Value_Heads) * Element_Count (Q.State_Size)
           * Element_Count (Q.State_Size);
         S : Qwen4_State renames Item.Qwen4.all;
         Ledger : Real_Array renames S.Rooms (Q4_Delta).all;
         History : Real_Array renames S.Rooms (Q4_Hash_Conv).all;
         Into : constant Element_Count := Ledger'First + Element_Count (S.Slot) * Every;
         Main : constant Boolean := Position = S.Check_At;
      begin
         Ledger (Into .. Into + Every - 1) := (if Main then S.Check_Delta.all else S.Front_Delta.all);
         S.Rooms (Q4_Conv).all := (if Main then S.Check_Conv.all else S.Front_Conv.all);
         if History'Length > 0 then
            History := (if Main then S.Check_History.all else S.Front_History.all);
         end if;
         --  The host's copy is the session's now, and the device's from
         --  Position on is not: the next call there sends what it lacks.
         --  A checkpoint past where it went back is gone with what it saw.
         if S.Check_At > Position then
            S.Check_At := 0;
         end if;
         S.Round_Count := 0;
         S.Host_Behind := False;
         S.Next_Behind := False;
         S.Device_States := False;
         S.Device_Upto := Natural'Min (S.Device_Upto, Position);
         S.Next_Upto := Natural'Min (S.Next_Upto, Position);
      end;
   end Qwen4_Restore_Checkpoint;

   procedure Qwen4_Rewind (Item : in out Session; Settings : Configuration; Position : Natural;
                           Status : out E.Error_Info) is
      Q : Qwen4_Configuration renames Settings.Qwen4;
      Head : constant Element_Count := Element_Count (Q.State_Size);
      Square : constant Element_Count := Head * Head;
      Heads : constant Element_Count := Element_Count (Q.Linear_Count * Q.Value_Heads);
      Every : constant Element_Count := Heads * Square;
      Taps : constant Element_Count := Element_Count (Q.Conv_Kernel);
      Mix : constant Element_Count := Element_Count (2 * Q.Key_Heads * Q.State_Size + Q.Inner_Size);
      Streamed : constant Element_Count := Element_Count (Q.Streams * Settings.Embedding);
      Kept : constant Element_Count := Element_Count ((Q.PLE_Kernel - 1) * Q.PLE_Ngram);
   begin
      Status := E.Success;
      if Item.Qwen4 = null or else Item.Qwen4.Round_Count = 0
        or else Item.Committed /= Item.Qwen4.Round_Start + Item.Qwen4.Round_Count
        or else Position < Item.Qwen4.Round_Start or else Position >= Item.Committed
      then
         Status := E.Make (E.Arch_Unsupported_Feature);
         E.Add_Text (Status, "feature", "qwen4exp.rewind", E.Param_Identifier);
         return;
      end if;
      declare
         S : Qwen4_State renames Item.Qwen4.all;
         --  In a split whose round the device read its layers of, those
         --  layers' states are in its ring at every position of the round,
         --  and the host carries only its own (Qwen4_Split_Ring).
         Device_Part : constant Boolean := S.Split_From > 0 and then S.Host_Behind;
         Linear_First, Full_First : Element_Count := 0;
         Steps : constant Element_Count := Element_Count (Position - S.Round_Start);
         Ledger : Real_Array renames S.Rooms (Q4_Delta).all;
         Before : constant Element_Count := Ledger'First + Element_Count (1 - S.Slot) * Every;
         Into : constant Element_Count := Ledger'First + Element_Count (S.Slot) * Every;
         Records : constant Element_Count := Ledger'First + 2 * Every;

         --  A head's state a worker, carried through the kept positions'
         --  records as the round's rule carried it, to the bit.
         type Carry_Share is limited new Workers_CPU.Task_Item with null record;
         overriding procedure Run (Share : in out Carry_Share; From, To : Element_Count);
         overriding procedure Run (Share : in out Carry_Share; From, To : Element_Count) is
            pragma Unreferenced (Share);
            Notes : Model_Runner.Delta_Rule.Slot_Origins := [others => Model_Runner.Delta_Rule.Nowhere];
         begin
            for Which in From .. To loop
               for Step in 0 .. Steps - 1 loop
                  Notes (Step) := Records + (Step * Heads + Which) * 3 * Head;
               end loop;
               Model_Runner.Delta_Rule.Carry
                 (State => Ledger, From => Before + Which * Square, Into => Into + Which * Square,
                  Notes => Notes, Count => Steps, Head => Head);
            end loop;
         end Run;

         Share : aliased Carry_Share;
         Memory : Real_Array renames S.Rooms (Q4_Conv).all;
         Round_Conv : Real_Array renames S.Rooms (Q4_Round_Conv).all;
         History : Real_Array renames S.Rooms (Q4_Hash_Conv).all;
         Round_Hash : Real_Array renames S.Rooms (Q4_Round_Hash).all;
      begin
         if Device_Part then
            Qwen4_Split_Ordinals (Settings, S.Split_From, Linear_First, Full_First);
         end if;
         declare
            Host_Heads : constant Element_Count :=
              (if Device_Part then Linear_First * Element_Count (Q.Value_Heads) else Heads);
         begin
            if Host_Heads > 0 then
               Workers_CPU.Dispatch_Shares
                 (Item.Team, Host_Heads, Share'Unchecked_Access, Status,
                  Cost => Host_Heads * Square * (Steps + 1));
               if E.Is_Error (Status) then
                  return;
               end if;
            end if;
         end;
         for Ordinal in 0 .. (if Device_Part then Linear_First else Element_Count (Q.Linear_Count)) - 1 loop
            declare
               Memory_At : constant Element_Count := Memory'First + Ordinal * (Taps - 1) * Mix;
               Round_At : constant Element_Count :=
                 Round_Conv'First + Ordinal * (Taps - 1 + Qwen4_Round_Most) * Mix;
            begin
               Memory (Memory_At .. Memory_At + (Taps - 1) * Mix - 1) :=
                 Round_Conv (Round_At + Steps * Mix .. Round_At + (Steps + Taps - 1) * Mix - 1);
            end;
         end loop;
         if Kept > 0 then
            History (History'First .. History'First + Kept * Streamed - 1) :=
              Round_Hash (Round_Hash'First + Steps * Streamed .. Round_Hash'First + (Steps + Kept) * Streamed - 1);
         end if;
         if Device_Part then
            S.Device_States_At := Position;
            S.Device_Upto := Natural'Min (S.Device_Upto, Position);
            S.Host_From := Natural'Min (S.Host_From, Position);
         end if;
         S.Round_Count := 0;
      end;
   end Qwen4_Rewind;

   procedure Qwen4_Draft_Next
     (Item : in out Session; Source : Model'Class; Token : Token_Id; State : Real_Array; Position : Natural;
      Logits : out Real_Array; Next_State : out Real_Array; Status : out E.Error_Info)
   is
      Settings : Configuration renames Source.Settings;
      Width : constant Element_Count := Element_Count (Next_State_Width (Source));
      Vocab : constant Element_Count := Element_Count (Settings.Vocabulary);
      --  Rows of the head a draft reads; see Draft_Vocabulary. Not more:
      --  on a source file the whole head (Q6_K) kept 58 of 70 proposals
      --  and read 14.5-14.8 tokens a second, its first 65,536 rows at four
      --  bits 60 of 68 and 15.4-15.7.
      Rows : constant Element_Count := Element_Count'Min (Source.Output.Rows, Draft_Vocabulary);
      From, Made, Row : T.Real_Array_Access := null;
   begin
      Status := E.Success;
      Logits := [others => 0.0];
      Next_State := [others => 0.0];
      if State'Length /= Width or else Next_State'Length /= Width
        or else (Logits'Length /= Vocab and then Logits'Length /= 0)
        or else Item.Qwen4 = null or else Position >= Item.Qwen4.Capacity
        or else Natural (Token) >= Settings.Vocabulary
      then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         E.Add_Integer (Status, "input", Long_Long_Integer (Position));
         return;
      end if;
      T.Allocate (Width, From);
      T.Allocate (Width, Made);
      if Logits'Length > 0 then
         T.Allocate (Vocab, Row);
      end if;
      if From = null or else Made = null or else (Logits'Length > 0 and then Row = null) then
         T.Free (From);
         T.Free (Made);
         T.Free (Row);
         Status := E.Make (E.Memory_Allocation_Failed);
         return;
      end if;
      From.all := State;
      Qwen4_Evaluate
        (Item, Source, Model_Runner.Tokenizer.Token_Array'[1 => Token], Row, null, 0, Status,
         States => Made, States_At => Made.all'First, Next_From => From, Next_From_At => From.all'First,
         Cell => Position + 1, Head_Rows => Rows);
      if E.Is_Ok (Status) then
         Next_State := Made.all;
         if Row /= null then
            --  What the draft cannot say, it gives no chance at all.
            Logits := [others => -1.0e30];
            Logits (Logits'First .. Logits'First + Rows - 1) := Row.all (Row.all'First .. Row.all'First + Rows - 1);
            Finish_Logits (Source, Logits);
         end if;
      end if;
      T.Free (From);
      T.Free (Made);
      T.Free (Row);
   end Qwen4_Draft_Next;

   procedure Qwen4_Feed_Next
     (Item : in out Session; Source : Model'Class; Tokens : Model_Runner.Tokenizer.Token_Array;
      States : Real_Array; First : Natural; Status : out E.Error_Info)
   is
      Width : constant Element_Count := Element_Count (Next_State_Width (Source));
      --  The front's cell as llama.cpp fills it: the first token beside
      --  no state at all.
      Front : constant Boolean := First = 0 and then Item.Committed > 0;
      Lead : constant Natural := (if Front then 1 else 0);
      Count : constant Natural := Tokens'Length + Lead;
      All_Tokens : Model_Runner.Tokenizer.Token_Array (1 .. Count);
      From : T.Real_Array_Access := null;
      Done : Natural := 0;
   begin
      Status := E.Success;
      if Tokens'Length = 0 then
         return;
      end if;
      if States'Length /= Element_Count (Tokens'Length) * Width or else Item.Qwen4 = null
        or else First + Tokens'Length > Item.Qwen4.Capacity
      then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         E.Add_Integer (Status, "input", Long_Long_Integer (First));
         return;
      end if;
      T.Allocate (Element_Count (Count) * Width, From);
      if From = null then
         Status := E.Make (E.Memory_Allocation_Failed);
         return;
      end if;
      if Front then
         All_Tokens (1) := Item.History.all (0);
         From.all (From.all'First .. From.all'First + Width - 1) := [others => 0.0];
      end if;
      All_Tokens (1 + Lead .. Count) := Tokens;
      From.all (From.all'First + Element_Count (Lead) * Width .. From.all'Last) := States;
      while Done < Count loop
         declare
            --  As the trunk's prompt goes to the device, its feed does,
            --  the last batch left 64 positions at least; in a generation
            --  split, in the processor's batches as the trunk's are: the
            --  rooms of a call of 4,096 beside the held layers were more
            --  than the device had, and a 6,000-token prompt failed.
            Whole : constant Boolean := Source.Qwen4_Device and then not Qwen4_Split_Going (Item);
            Most : constant Natural :=
              Natural'Min ((if Whole then Qwen4_Device_Most else Qwen4_Batch_Most), Count - Done);
            Here : constant Natural :=
              (if Whole and then Count - Done - Most in 1 .. 63 and then Most >= 128
               then Most - 64 else Most);
         begin
            Qwen4_Evaluate
              (Item, Source, All_Tokens (1 + Done .. Done + Here), null, null, 0, Status,
               Next_From => From, Next_From_At => From.all'First + Element_Count (Done) * Width,
               Cell => First + 1 - Lead + Done);
            exit when E.Is_Error (Status);
            Done := Done + Here;
         end;
      end loop;
      T.Free (From);
   end Qwen4_Feed_Next;

   --  Allocate a Qwen4 session's state for Capacity positions, with batch
   --  rooms for one position: zero, as Allocate's pages are, and none of
   --  them touched here.
   procedure Open_Qwen4 (Item : in out Session; Settings : Configuration; Capacity : Natural;
                         Status : out E.Error_Info) is
   begin
      Status := E.Success;
      Close_Qwen4 (Item);
      Item.Qwen4 := new Qwen4_State;
      Item.Qwen4.Capacity := Capacity;
      for Which in Qwen4_Kept_Room loop
         T.Allocate (Qwen4_Room_Size (Settings, Capacity, Which), Item.Qwen4.Rooms (Which));
         if Item.Qwen4.Rooms (Which) = null then
            Close_Qwen4 (Item);
            Status := E.Make (E.Memory_Allocation_Failed);
            return;
         end if;
      end loop;
      if Settings.Qwen4.Pool > 0 then
         Item.Qwen4.Index_Usage.Host_Bytes := 4 *
           (Interfaces.Unsigned_64 (Item.Qwen4.Rooms (Q4_Index_Keys).all'Length)
            + Interfaces.Unsigned_64 (Item.Qwen4.Rooms (Q4_Index_Pools).all'Length));
      end if;
      Fit_Qwen4 (Item, Settings, 1, Status);
      if E.Is_Error (Status) then
         Close_Qwen4 (Item);
      end if;
   end Open_Qwen4;

   procedure Evaluate_Token_Body
     (Item   : in out Session;
      Source : Model'Class;
      Token  : Token_Id;
      Row    : T.Real_Array_Access;
      Asked  : Element_Count;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Status : out E.Error_Info)
   is separate;

   --  The most positions a call of a split mixture runs on the processor
   --  whole: a generated token, and a drafted round's few.
   Host_Call_Most : constant Element_Count := 4;

   --  Whether a call of Count positions runs on the processor whole rather
   --  than as the split's two halves.
   --
   --  A mixture split between the two (Split_Feed) runs each layer's front
   --  half on the device and its experts on the processor, which for a
   --  token is two hand-overs a layer for work the processor does as fast
   --  itself: Qwen3-30B-A3B Q4_K_M generated 17.4 tokens a second split and
   --  19.6 on the processor alone, where its prompt read 302 a second split
   --  and 93 alone. So a token and a round's few go to the processor whole
   --  while the context is short (Host_Depth_Most), attending over the
   --  host's copy of the cache, and a prompt to the split. Not a hybrid: Qwen3.6's linear layers are what the device
   --  saves it, 17.5 split against 14.3 alone.
   function On_Host_Here
     (Item : Session; Source : Model'Class; Count : Element_Count)
      return Boolean
   is (Source.Split_Feed
       and then Source.Host_Front_Raw
       and then Source.Settings.Experts > 0
       and then not Hybrid (Source.Settings.Kind)
       and then Count <= Host_Call_Most
       and then Element_Count (Item.Committed) + Count
                <= Element_Count (Host_Depth_Most)
       and then Item.Paged
       and then Item.Held in Exact | Halved
       and then Workers_CPU."/=" (Item.Team, null)
       and then Model_Runner.Backend."="
                  (Source.Able.Kind, Model_Runner.Backend.Backend_Device));

   --  Make the host's copy of the cache the one a call on the processor
   --  reads: what the device wrote and still owes read back, and where the
   --  session keeps its pages, the position this call writes from noted as
   --  one they lack, so the next pass on the device writes what the
   --  processor added and no more (Device_Behind). Given up and written
   --  whole again instead, Qwen3-30B-A3B's 15,805 positions read a turn of
   --  ten tokens in 1.9 s, against 1.3 kept. False where the copy could not be
   --  brought up to date; the call then runs on the split as before.
   procedure Enter_Host (Item : in out Session; Ok : out Boolean) is
   begin
      Settle_Cache (Item, Ok);
      if Ok and then Item.Paged_In then
         Item.Device_Behind := Natural'Min (Item.Device_Behind, Item.Committed);
      end if;
   end Enter_Host;

   --  Evaluate_Token_Body, on the processor whole where On_Host_Here says.
   procedure Evaluate_Token
     (Item   : in out Session;
      Source : Model'Class;
      Token  : Token_Id;
      Row    : T.Real_Array_Access;
      Asked  : Element_Count;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Status : out E.Error_Info)
   is
      Was    : constant Boolean := Item.Host_Feed;
      Hosted : Boolean := False;
      Busy   : Expecting_Work (Item.Team);
      pragma Unreferenced (Busy);
   begin
      if On_Host_Here (Item, Source, 1) then
         Enter_Host (Item, Hosted);
      end if;
      Item.On_Host := Hosted;
      Item.Host_Feed := Was or else Hosted;
      Evaluate_Token_Body (Item, Source, Token, Row, Asked, Cancel, Status);
      Item.On_Host := False;
      Item.Host_Feed := Was;
   exception
      when others =>
         Item.On_Host := False;
         Item.Host_Feed := Was;
         raise;
   end Evaluate_Token;

   procedure Inkling_Replay (Item : in out Session; Position : Natural; Status : out E.Error_Info) is
      Kept : Token_History_Access := null;
      Base : Natural := (if Item.Inkling_Check_Valid then Item.Inkling_Check_At else 0);
      Selected : Integer := -1;
      Reachable : Boolean;
      Previously : constant Interfaces.Unsigned_64 := Item.Inkling_Replayed_Tokens;
   begin
      if Base > Position then
         Base := 0;
      end if;
      for Index in Item.Inkling_Rewind_At'Range loop
         if Item.Inkling_Rewind_At (Index) > Position then
            Item.Inkling_Rewind_At (Index) := 0;

         elsif Item.Inkling_Rewind_At (Index) > Base then
            Base := Item.Inkling_Rewind_At (Index);
            Selected := Index;
         end if;
      end loop;
      Item.Inkling_Prefix_Held := Item.Inkling_Prefix_Held
        and then (Item.Inkling_Rewind_At (0) > 0 or else Item.Inkling_Rewind_At (1) > 0);
      Reachable := Base > 0;
      if Position = 0 then
         Reset (Item);
         Status := E.Success;
         return;
      end if;
      --  Restore the most recent call boundary while its KV history is
      --  still reachable. Otherwise reconstruct through the ordinary path.
      --  One bounded convolution checkpoint serves every logical visit.
      if Reachable and then Item.Origin /= null then
         for Origin of Item.Origin.all loop
            if Origin > 0 and then Origin + Element_Count (Item.Owner.Settings.Window) > Element_Count (Base) then
               Reachable := False;
            end if;
         end loop;
      end if;
      if Reachable then
         declare
            Width : constant Element_Count := Element_Count (Item.Owner.Settings.Embedding);
         begin
            if Selected >= 0 then
               declare
                  Buffer : Real_Array renames Item.Inkling_Rewinds (Selected).all;
               begin
                  Item.Conv_State.all := Item.Inkling_Rewind_Convs (Selected).all;
                  Item.Activation.all := Buffer (0 .. Width - 1);
                  Item.Normalized.all := Buffer (Width .. 2 * Width - 1);
                  Item.Logit_Row.all := Buffer (2 * Width .. Buffer'Last);
               end;
            else
               Item.Conv_State.all := Item.Inkling_Conv_Backup.all;
               Item.Activation.all := Item.Inkling_Check_Rows.all (0 .. Width - 1);
               Item.Normalized.all := Item.Inkling_Check_Rows.all (Width .. 2 * Width - 1);
               Item.Logit_Row.all := Item.Inkling_Check_Rows.all
                 (2 * Width .. Item.Inkling_Check_Rows.all'Last);
            end if;
            Item.Committed := Base;
            Item.Inkling_Last_Row_Valid := True;
            Item.Inkling_Partial_Row := False;
            Item.Inkling_Workspace.all (0 .. Width - 1) := Item.Activation.all;
         end;
         if Position = Base then
            if Item.Notes /= null then
               for Index in Position .. Item.Notes.all'Last loop
                  Item.Notes.all (Index) := 0;
               end loop;
            end if;
            Status := E.Success;
            return;
         end if;
      else
         Base := 0;
      end if;
      Kept := new Token_History'(Item.History.all (Base .. Position - 1));
      if not Reachable then
         Reset (Item);
         Item.Inkling_Replayed_Tokens := Previously;
      end if;
      declare
         First : Natural := Kept.all'First;
         Limit : constant Positive := Batch_Limit (Item.Owner.all);
      begin
         while First <= Kept.all'Last loop
            declare
               Last : constant Natural := Natural'Min (First + Limit - 1, Kept.all'Last);
               Tokens : Model_Runner.Tokenizer.Token_Array (1 .. Last - First + 1);
            begin
               for Index in Tokens'Range loop
                  Tokens (Index) := Kept.all (First + Index - 1);
               end loop;
               Evaluate_Batch (Item, Item.Owner.all, Tokens, Item.Logit_Row.all, Status => Status);
               exit when E.Is_Error (Status);
               Item.Inkling_Replayed_Tokens := Item.Inkling_Replayed_Tokens
                 + Interfaces.Unsigned_64 (Last - First + 1);
               First := Last + 1;
            end;
         end loop;
      end;
      Deallocate_History (Kept);
      if E.Is_Error (Status) then
         Item.Current := Failed;
      end if;
   exception
      when Storage_Error =>
         Deallocate_History (Kept);
         Status := E.Make (E.Memory_Allocation_Failed);
      when others =>
         Deallocate_History (Kept);
         Item.Current := Failed;
         Status := E.Make (E.Internal_Invariant_Violated);
   end Inkling_Replay;

   --------------
   -- Evaluate --
   --------------

   procedure Evaluate
     (Item   : in out Session;
      Source : Model'Class;
      Token  : Token_Id;
      Logits : out Real_Array;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Status : out E.Error_Info) is
   begin
      Evaluate_Token
        (Item, Source, Token, Item.Logit_Row, Logits'Length, Cancel, Status);
      if E.Is_Error (Status) then
         Logits := [others => 0.0];
      else
         Logits := Item.Logit_Row.all;
      end if;
   end Evaluate;

   procedure Evaluate
     (Item   : in out Session;
      Source : Model'Class;
      Token  : Token_Id;
      Logits : T.Real_Array_Access;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Status : out E.Error_Info) is
   begin
      Evaluate_Token
        (Item, Source, Token, Logits,
         (if Logits = null then 0 else Logits.all'Length), Cancel, Status);
      if E.Is_Error (Status) and then Logits /= null then
         Logits.all := [others => 0.0];
      end if;
   end Evaluate;

   function Loop_Device_Attention_Runs (Item : Session) return Natural is (Item.Inkling_Device_Runs);

   function Selected_Head_Available (Item : Session; Source : Model'Class) return Boolean is
     (Item.Current not in Closed | Failed and then Item.Owner /= null
      and then Item.Owner.Settings.Kind = Inkling2_Loop and then Source.Settings.Kind = Inkling2_Loop
      and then Source.Output.Base = Item.Owner.Output.Base and then Source.Output.Offset = Item.Owner.Output.Offset
      and then Model_Runner.Backend."=" (Source.Able.Kind, Model_Runner.Backend.Backend_CPU)
      and then (for some Role of Item.Arithmetic => Role) and then not Source.Output.Interleaved
      and then Source.Runtime_Pairs = null and then Item.Seen = null);

   procedure Evaluate_Selected
     (Item : in out Session; Source : Model'Class; Token : Token_Id;
      Selection : Model_Runner.Shares.Member_Rows; Logits : T.Real_Array_Access;
      Cancel : Model_Runner.Cancellation.Token_Reference := null; Status : out E.Error_Info) is
   begin
      Status := E.Make (E.Tensor_Invalid_Shape);
      if not Selected_Head_Available (Item, Source) or else Selection'Length not in 1 .. 256
        or else Logits = null or else Logits.all'Length /= Source.Settings.Vocabulary
      then
         return;
      end if;
      for I in Selection'Range loop
         if Selection (I) >= Source.Settings.Vocabulary
           or else (I > Selection'First and then Selection (I) <= Selection (I - 1))
         then
            return;
         end if;
      end loop;
      Item.Inkling_Head_Selection := Selection'Unrestricted_Access;
      Evaluate_Token (Item, Source, Token, Logits, Logits.all'Length, Cancel, Status);
      Item.Inkling_Head_Selection := null;
   exception
      when others => Item.Inkling_Head_Selection := null; raise;
   end Evaluate_Selected;

   procedure Evaluate_Greedy
     (Item : in out Session; Source : Model'Class; Token : Token_Id;
      Logits : T.Real_Array_Access; Winner : out Token_Id;
      Forbidden : Token_Id := Model_Runner.Tokenizer.No_Token;
      Cancel : Model_Runner.Cancellation.Token_Reference := null; Status : out E.Error_Info)
   is
      Best : Real := Real'First;
   begin
      Winner := Model_Runner.Tokenizer.No_Token;
      Status := E.Make (E.Tensor_Invalid_Shape);
      if not Selected_Head_Available (Item, Source) or else Logits = null
        or else Logits.all'Length /= Source.Settings.Vocabulary
        or else Forbidden >= Token_Id (Source.Settings.Vocabulary)
        or else (Source.Settings.Vocabulary = 1 and then Forbidden = 0)
      then
         return;
      end if;
      Item.Inkling_Greedy_Head := True;
      Item.Inkling_Greedy_Forbid := Forbidden;
      Item.Inkling_Greedy_Result := Model_Runner.Tokenizer.No_Token;
      Evaluate_Token (Item, Source, Token, Logits, Logits.all'Length, Cancel, Status);
      Item.Inkling_Greedy_Head := False;
      if E.Is_Error (Status) then
         return;
      end if;
      Winner := Item.Inkling_Greedy_Result;
      if Winner = Model_Runner.Tokenizer.No_Token then
         --  Unsupported output formats retain the ordinary projection.
         for I in Logits.all'Range loop
            if Token_Id (I - Logits.all'First) /= Forbidden
              and then (Winner = Model_Runner.Tokenizer.No_Token or else Logits (I) > Best)
            then
               Best := Logits (I);
               Winner := Token_Id (I - Logits.all'First);
            end if;
         end loop;
      end if;
   exception
      when others => Item.Inkling_Greedy_Head := False; raise;
   end Evaluate_Greedy;

   procedure Evaluate_Greedy_Batch
     (Item : in out Session; Source : Model'Class;
      Tokens : Model_Runner.Tokenizer.Token_Array; Logits : out Real_Array;
      Every : T.Real_Array_Access; Winners : in out Model_Runner.Tokenizer.Token_Array;
      Forbidden : Token_Id := Model_Runner.Tokenizer.No_Token;
      Cancel : Model_Runner.Cancellation.Token_Reference := null; Status : out E.Error_Info)
   is
      Vocab : constant Element_Count := Element_Count (Source.Settings.Vocabulary);
   begin
      Winners := [others => Model_Runner.Tokenizer.No_Token];
      Status := E.Make (E.Tensor_Invalid_Shape);
      if not Selected_Head_Available (Item, Source) or else Every = null or else Tokens'Length = 0
        or else Winners'Length /= Tokens'Length or else Logits'Length /= Vocab
        or else Element_Count (Tokens'Length) > Element_Count'Last / Element_Count'Max (1, Vocab)
        or else Every.all'Length < Element_Count (Tokens'Length) * Vocab
        or else Forbidden >= Token_Id (Vocab) or else (Vocab = 1 and then Forbidden = 0)
      then
         return;
      end if;
      Item.Inkling_Greedy_Head := True; Item.Inkling_Greedy_Forbid := Forbidden;
      Item.Inkling_Greedy_Rows := Winners'Unrestricted_Access;
      Evaluate_Batch (Item, Source, Tokens, Logits, Every => Every, Cancel => Cancel, Status => Status);
      Item.Inkling_Greedy_Head := False; Item.Inkling_Greedy_Rows := null;
      if E.Is_Error (Status) then
         Winners := [others => Model_Runner.Tokenizer.No_Token];
         return;
      end if;
      for Row in Winners'Range loop
         if Winners (Row) = Model_Runner.Tokenizer.No_Token then
            declare
               Base : constant Element_Count := Every.all'First + Element_Count (Row - Winners'First) * Vocab;
               Best : Real := Real'First;
            begin
               for I in Element_Count range 0 .. Vocab - 1 loop
                  if Token_Id (I) /= Forbidden
                    and then (Winners (Row) = Model_Runner.Tokenizer.No_Token or else Every (Base + I) > Best)
                  then
                     Winners (Row) := Token_Id (I);
                     Best := Every (Base + I);
                  end if;
               end loop;
            end;
         end if;
      end loop;
   exception
      when others => Item.Inkling_Greedy_Head := False; Item.Inkling_Greedy_Rows := null; raise;
   end Evaluate_Greedy_Batch;

   procedure Evaluate_Features
     (Item : in out Session; Source : Model'Class;
      Tokens : Model_Runner.Tokenizer.Token_Array; Layers : Feature_Layers;
      Features : T.Real_Array_Access; Logits : out Real_Array;
      Every : T.Real_Array_Access := null;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Status : out E.Error_Info)
   is
      Width : constant Element_Count := Element_Count (Source.Settings.Embedding);
      Needed : Element_Count;
      Last_Layer : Natural;
      procedure Release_Capture is
      begin
         Item.Feature_Request := null; Item.Feature_Rows := null; Item.Feature_Start := 0;
      end Release_Capture;
   begin
      Status := E.Make (E.Arch_Unsupported_Feature);
      if Source.Settings.Kind /= Inkling2_Loop then
         E.Add_Text (Status, "feature", "logical_target_features"); return;
      end if;
      Status := E.Make (E.Lifecycle_Invalid_State);
      if not Source.Ready or else Item.Current in Closed | Failed or else Item.Feature_Request /= null
      then
         return;
      end if;
      Status := E.Make (E.Tensor_Shape_Mismatch);
      if Features = null or else Layers'Length not in 1 .. 16 or else Tokens'Length = 0 or else Width = 0
        or else Tokens'Length > Batch_Limit (Source)
        or else Width > Element_Count'Last / Element_Count (Layers'Length) / Element_Count (Tokens'Length)
      then
         return;
      end if;
      Needed := Width * Element_Count (Layers'Length) * Element_Count (Tokens'Length);
      if Features.all'Length < Needed or else Features = Every
        or else (Logits'Length > 0 and then Features (Features.all'First)'Address = Logits (Logits'First)'Address)
      then
         return;
      end if;
      Last_Layer := Source.Settings.Layers + (Source.Settings.Inkling.Iterations - 1)
        * (Source.Settings.Inkling.End_Layer - Source.Settings.Inkling.First_Layer);
      for Index in Layers'Range loop
         if Layers (Index) > Last_Layer or else (Index > Layers'First and then Layers (Index - 1) >= Layers (Index))
         then
            return;
         end if;
      end loop;
      Item.Feature_Request := Layers'Unrestricted_Access;
      Item.Feature_Rows := Features; Item.Feature_Start := Item.Committed;
      Evaluate_Batch (Item, Source, Tokens, Logits, Every => Every, Cancel => Cancel, Status => Status);
      Release_Capture;
      if E.Is_Error (Status) then
         Features.all (Features.all'First .. Features.all'First + Needed - 1) := [others => 0.0];
      end if;
   exception
      when others =>
         Release_Capture;
         if Features /= null then
            Features.all := [others => 0.0];
         end if;
         raise;
   end Evaluate_Features;

   procedure Evaluate_Feature_Winners
     (Item : in out Session; Source : Model'Class;
      Tokens : Model_Runner.Tokenizer.Token_Array; Layers : Feature_Layers;
      Features : T.Real_Array_Access; Logits : out Real_Array;
      Winners : in out Model_Runner.Tokenizer.Token_Array;
      Forbidden : Token_Id := Model_Runner.Tokenizer.No_Token;
      Cancel : Model_Runner.Cancellation.Token_Reference := null; Status : out E.Error_Info)
   is
      procedure Release_Request is
      begin
         Item.Inkling_Greedy_Head := False; Item.Inkling_Greedy_Rows := null; Item.Compact_Verify := False;
      end Release_Request;
   begin
      Winners := [others => Model_Runner.Tokenizer.No_Token];
      Status := E.Make (E.Tensor_Invalid_Shape);
      if not Selected_Head_Available (Item, Source) or else Tokens'Length not in 1 .. 8
        or else Winners'Length /= Tokens'Length or else Logits'Length /= Source.Settings.Vocabulary
        or else Forbidden >= Token_Id (Source.Settings.Vocabulary)
        or else (Source.Settings.Vocabulary = 1 and then Forbidden = 0)
      then
         return;
      end if;
      Item.Verify_Count := 0;
      Item.Inkling_Greedy_Head := True; Item.Inkling_Greedy_Forbid := Forbidden;
      Item.Inkling_Greedy_Rows := Winners'Unrestricted_Access; Item.Compact_Verify := True;
      Evaluate_Features (Item, Source, Tokens, Layers, Features, Logits, Cancel => Cancel, Status => Status);
      Release_Request;
      if E.Is_Error (Status) then
         Item.Verify_Count := 0; Winners := [others => Model_Runner.Tokenizer.No_Token];
      else
         Item.Verify_Count := Tokens'Length;
      end if;
   exception
      when others => Release_Request; Item.Verify_Count := 0; raise;
   end Evaluate_Feature_Winners;

   procedure Verification_Logits
     (Item : in out Session; Source : Model'Class; Index : Natural;
      Logits : T.Real_Array_Access; Status : out E.Error_Info)
   is
      H : constant Element_Count := Element_Count (Source.Settings.Embedding);
   begin
      Status := E.Make (E.Tensor_Invalid_Shape);
      if not Selected_Head_Available (Item, Source) or else Index >= Item.Verify_Count
        or else Item.Verify_Normals = null or else Logits = null
        or else Logits.all'Length /= Source.Settings.Vocabulary
      then
         return;
      end if;
      declare
         Input : Real_Array renames Item.Verify_Normals.all
           (Element_Count (Index) * H .. (Element_Count (Index) + 1) * H - 1);
      begin
         Product (Item, Source.Output, Input'Unrestricted_Access, Logits, Status);
         if E.Is_Ok (Status) then
            Finish_Logits (Source, Logits.all, Reference_Arithmetic => True);
         end if;
      end;
   end Verification_Logits;

   procedure Complete_Logits
     (Item : in out Session; Source : Model'Class; Logits : T.Real_Array_Access; Status : out E.Error_Info) is
   begin
      Status := E.Success;
      if not Item.Inkling_Partial_Row then
         return;
      end if;
      if not Selected_Head_Available (Item, Source) or else Item.Committed = 0
        or else Logits = null or else Logits.all'Length /= Source.Settings.Vocabulary
      then
         Status := E.Make (E.Tensor_Invalid_Shape);
         return;
      end if;
      Product (Item, Source.Output, Item.Normalized, Item.Logit_Row, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Finish_Logits (Source, Item.Logit_Row.all, Reference_Arithmetic => True);
      if not K.All_Finite (Item.Logit_Row.all) then
         Status := E.Make (E.Tensor_Non_Finite_Value); return;
      end if;
      Logits.all := Item.Logit_Row.all;
      Item.Inkling_Partial_Row := False;
      Item.Inkling_Last_Row_Valid := True;
   end Complete_Logits;

   --  The fewest positions a batch on the device holds the part's clock
   --  up for: more than a drafted round checks.
   Prompt_Clock_Least : constant Element_Count := 16;

   ---------------------
   -- Evaluate_Batch --
   ---------------------

   procedure Evaluate_Batch_Body
     (Item   : in out Session;
      Source : Model'Class;
      Tokens : Model_Runner.Tokenizer.Token_Array;
      Logits : out Real_Array;
      States : T.Real_Array_Access := null;
      Every  : T.Real_Array_Access := null;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Given  : Given_Rows := No_Given_Rows;
      Normalized : Boolean := True;
      Status : out E.Error_Info)
   is separate;

   --  Evaluate_Batch_Body, on the processor whole where On_Host_Here says:
   --  a drafted round's few positions, which on the split would take the
   --  device's pages back after every token given them up.
   procedure Evaluate_Batch
     (Item   : in out Session;
      Source : Model'Class;
      Tokens : Model_Runner.Tokenizer.Token_Array;
      Logits : out Real_Array;
      States : T.Real_Array_Access := null;
      Every  : T.Real_Array_Access := null;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Given  : Given_Rows := No_Given_Rows;
      Normalized : Boolean := True;
      Status : out E.Error_Info)
   is
      Was    : constant Boolean := Item.Host_Feed;
      Hosted : Boolean := False;
      Busy   : Expecting_Work (Item.Team);
      pragma Unreferenced (Busy);
   begin
      if On_Host_Here (Item, Source, Element_Count (Tokens'Length)) then
         Enter_Host (Item, Hosted);
      end if;
      Item.On_Host := Hosted;
      Item.Host_Feed := Was or else Hosted;
      Evaluate_Batch_Body
        (Item, Source, Tokens, Logits, States, Every, Cancel, Given, Normalized, Status);
      Item.On_Host := False;
      Item.Host_Feed := Was;
   exception
      when others =>
         Item.On_Host := False;
         Item.Host_Feed := Was;
         raise;
   end Evaluate_Batch;

   ----------
   -- Rank --
   ----------

   procedure Rank
     (Item   : in out Session;
      Source : Model'Class;
      Pooled : Real_Array;
      Score  : out Real;
      Status : out E.Error_Info)
   is
      Width   : constant Element_Count :=
        Element_Count (Source.Settings.Embedding);
      Classes : constant Element_Count :=
        (if T.Is_Present (Source.Rank_Out) then Source.Rank_Out.Rows else 1);
      In_Row  : T.Real_Array_Access := new Real_Array'(Pooled);
      Dense   : T.Real_Array_Access := new Real_Array (0 .. Width - 1);
      Out_Row : T.Real_Array_Access := new Real_Array (0 .. Classes - 1);
   begin
      Score  := 0.0;
      Status := E.Success;

      if not T.Is_Present (Source.Rank_Out) then
         Status := E.Make (E.Arch_Missing_Tensor);
      else
         --  The dense of the pooled state, its bias, and the tanh the
         --  classifier puts between its two rows -- where the file has
         --  the dense; a head of one projection (jina-reranker-v1-tiny-en,
         --  Qwen3-Reranker) reads the pooled state itself.
         if T.Is_Present (Source.Rank_Dense) then
            Product (Item, Source.Rank_Dense, In_Row, Dense, Status);

            if E.Is_Ok (Status) then
               if Source.Rank_Dense_Bias /= null then
                  K.Add (Dense.all, Source.Rank_Dense_Bias.all);
               end if;

               for Index in Dense.all'Range loop
                  Dense.all (Index) :=
                    Real (N.Tanh (N.Wide_Real (Dense.all (Index))));
               end loop;
            end if;
         else
            Dense.all := In_Row.all;
         end if;

         --  And the rows down to the scores.
         if E.Is_Ok (Status) then
            Product (Item, Source.Rank_Out, Dense, Out_Row, Status);
         end if;

         if E.Is_Ok (Status) then
            if Source.Rank_Out_Bias /= null then
               K.Add (Out_Row.all, Source.Rank_Out_Bias.all);
            end if;

            --  Qwen3's head is its own vocabulary's "yes" and "no" rows,
            --  and the score the chance of "yes": a softmax over the two,
            --  as the other runtime takes it for that architecture.
            if Source.Settings.Kind in Qwen3 | Qwen3_VL and then Classes > 1 then
               declare
                  Most : Real := Out_Row.all (0);
                  Sum  : N.Wide_Real := 0.0;
               begin
                  for V of Out_Row.all loop
                     Most := Real'Max (Most, V);
                  end loop;
                  for V of Out_Row.all loop
                     Sum := Sum + N.Exp (N.Wide_Real (V - Most));
                  end loop;
                  Score :=
                    Real (N.Exp (N.Wide_Real (Out_Row.all (0) - Most)) / Sum);
               end;
            else
               Score := Out_Row.all (0);
            end if;
         end if;
      end if;

      T.Free (In_Row);
      T.Free (Dense);
      T.Free (Out_Row);
   end Rank;

   --------------------
   -- Panels_Unasked --
   --------------------

   function Panels_Unasked
     (Weights        : Interfaces.Unsigned_64;
      Max_Allocation : Interfaces.Unsigned_64;
      Available      : Interfaces.Unsigned_64) return Boolean
   is
   begin
      return Model_Runner.Quantization.Integers.Has_Integer_Kernel
               (Model_Runner.GGUF.Type_Q2_K, Interleaved => True)
        and then Weights > 0
        and then Weights + 2 ** 30 <= Available
        and then Weights <= Max_Allocation;
   end Panels_Unasked;

   function Device_Context (Item : Model) return Natural
   is (Item.Device_Context);

   ---------------------
   -- Mark_Checkpoint --
   ---------------------

   procedure Mark_Checkpoint
     (Item : in out Session; Fallback : Boolean := False; Front : Boolean := False;
      Tools : Boolean := False) is
   begin
      --  Qwen4's states, at the boundary and at the front: from the host's
      --  copy, brought home first where the device holds the newer.
      if Item.Current not in Closed | Failed and then Item.Owner /= null
        and then Item.Owner.Settings.Kind = Qwen4_Exp and then Item.Qwen4 /= null
      then
         if not Fallback and then not Tools and then Item.Committed > 0 then
            declare
               Home : Boolean := True;
            begin
               if Item.Qwen4.Host_Behind or else Item.Qwen4.Next_Behind then
                  Qwen4_Home (Item, Home);
               end if;
               if Home then
                  Qwen4_Keep_Checkpoint (Item, Front => Front);
               end if;
            end;
         end if;
         return;
      end if;
      if Item.Current not in Closed | Failed
        and then Item.Owner.Settings.Kind = Inkling2_Loop
        and then Item.Committed > 0 and then Item.Inkling_Last_Row_Valid
      then
         declare
            Slot : constant Natural :=
              (if Tools then Inkling_Tools_Slot elsif Front then Inkling_Front_Slot
               elsif Fallback then 1 else 0);
            Conv : constant Element_Count := Item.Conv_State.all'Length;
            Width : constant Element_Count := Item.Activation.all'Length;
            Length : constant Element_Count := 2 * Width + Item.Logit_Row.all'Length;
         begin
            --  The boundary being replaced moves to slot four. A continuation (a thought closed by the
            --  harness, a short turn) marks where its few tokens begin, inside
            --  a reply the next turn renders differently; that turn goes back
            --  to the boundary before the reply, and without it an Inkling
            --  /work turn replayed some 1,400 tokens (70 s).
            if Slot = 0
              and then Item.Inkling_Rewind_At (0) > 0
              and then Item.Inkling_Rewind_At (0) < Item.Committed
            then
               declare
                  Rows : constant T.Real_Array_Access := Item.Inkling_Rewinds (4);
                  Convs : constant T.Real_Array_Access := Item.Inkling_Rewind_Convs (4);
               begin
                  Item.Inkling_Rewinds (4) := Item.Inkling_Rewinds (0);
                  Item.Inkling_Rewind_Convs (4) := Item.Inkling_Rewind_Convs (0);
                  Item.Inkling_Rewind_At (4) := Item.Inkling_Rewind_At (0);
                  Item.Inkling_Rewinds (0) := Rows;
                  Item.Inkling_Rewind_Convs (0) := Convs;
                  Item.Inkling_Rewind_At (0) := 0;
               end;
            end if;
            --  An earlier fallback being replaced moves to slot four where it
            --  is the later of the two: a fallback is now also marked at an
            --  edit replayed from an older checkpoint, and that checkpoint --
            --  the latest before the edit -- still serves an edit above it.
            if Slot = 1
              and then Item.Inkling_Rewind_At (1) > 0
              and then Item.Inkling_Rewind_At (1) < Item.Committed
              and then Item.Inkling_Rewind_At (1) > Item.Inkling_Rewind_At (4)
            then
               declare
                  Rows : constant T.Real_Array_Access := Item.Inkling_Rewinds (4);
                  Convs : constant T.Real_Array_Access := Item.Inkling_Rewind_Convs (4);
               begin
                  Item.Inkling_Rewinds (4) := Item.Inkling_Rewinds (1);
                  Item.Inkling_Rewind_Convs (4) := Item.Inkling_Rewind_Convs (1);
                  Item.Inkling_Rewind_At (4) := Item.Inkling_Rewind_At (1);
                  Item.Inkling_Rewinds (1) := Rows;
                  Item.Inkling_Rewind_Convs (1) := Convs;
                  Item.Inkling_Rewind_At (1) := 0;
               end;
            end if;
            if Item.Inkling_Rewind_Convs (Slot) = null then
               T.Allocate (Conv, Item.Inkling_Rewind_Convs (Slot));
            end if;
            if Item.Inkling_Rewinds (Slot) = null then
               T.Allocate (Length, Item.Inkling_Rewinds (Slot));
            end if;
            if Item.Inkling_Rewinds (Slot) /= null and then Item.Inkling_Rewind_Convs (Slot) /= null then
               Item.Inkling_Rewind_Convs (Slot).all := Item.Conv_State.all;
               Item.Inkling_Rewinds (Slot).all (0 .. Width - 1) := Item.Activation.all;
               Item.Inkling_Rewinds (Slot).all (Width .. 2 * Width - 1) := Item.Normalized.all;
               Item.Inkling_Rewinds (Slot).all (2 * Width .. Length - 1) := Item.Logit_Row.all;
               Item.Inkling_Rewind_At (Slot) := Item.Committed;
               if Slot < 2 then
                  Item.Inkling_Prefix_Held := True;
                  if Item.Inkling_Rewind_Next < 2 then
                     Item.Inkling_Rewind_Next := 2;
                  end if;
               end if;
            end if;
         end;
         return;
      end if;
      if Item.Current in Closed | Failed
        or else Item.Delta_State = null or else Item.Conv_State = null
        or else Item.Committed = 0
      then
         return;
      end if;

      declare
         Settings    : Configuration renames Item.Owner.Settings;
         Every_State : constant Element_Count := State_Room (Settings);
         Every_Conv  : constant Element_Count := Conv_Room (Settings);
         Slot        : constant Element_Count :=
           State_Slot (Item, Item.Committed);
         Read        : Boolean := True;
      begin
         --  A record where the state should be is made the state first.
         if Record_At (Item, Item.Committed) /= 0 then
            Make_Real (Item, Item.Committed, Read);
            if not Read then
               Item.Check_At := 0;
               return;
            end if;
         end if;

         --  On the device, into the slot past the ring, where the session
         --  has one and the device holds the newer copy.
         if Item.Check_Slot and then Item.State_On_Device
           and then Item.State_Seated
         then
            declare
               Every : constant Element_Count := Device_Slot_Span (Item);
            begin
               Model_Runner.Backend.Device.Copy_State
                 (From     => Item.State_Base + Slot * Every,
                  Into     => Device_Check_At (Item),
                  Elements => Every,
                  Ok       => Read);
            end;
            Item.Check_On_Device := Read;
            Item.Check_At := (if Read then Item.Committed else 0);
            return;
         end if;
         Item.Check_On_Device := False;

         if Item.Check_State = null then
            T.Allocate (Every_State, Item.Check_State);
         end if;
         if Item.Check_Conv = null then
            T.Allocate (Every_Conv, Item.Check_Conv);
         end if;
         if Item.Check_State = null or else Item.Check_Conv = null then
            Item.Check_At := 0;
            return;
         end if;

         --  The one slot the next position reads, from wherever the newer
         --  copy is; the device's whole ring is not brought home for it.
         if Item.State_On_Device and then Item.State_Seated then
            declare
               Every : constant Element_Count := Device_Slot_Span (Item);
            begin
               Model_Runner.Backend.Device.Get_State
                 (Item.State_Base + Slot * Every, Item.Check_Conv.all, Read);
               if Read then
                  Model_Runner.Backend.Device.Get_State
                    (Item.State_Base + Slot * Every + Every_Conv,
                     Item.Check_State.all, Read);
               end if;
            end;
         else
            Item.Check_State.all :=
              Item.Delta_State.all
                (Slot * Every_State .. (Slot + 1) * Every_State - 1);
            Item.Check_Conv.all :=
              Item.Conv_State.all
                (Slot * Every_Conv .. (Slot + 1) * Every_Conv - 1);
         end if;

         Item.Check_At := (if Read then Item.Committed else 0);
      end;
   end Mark_Checkpoint;

   ----------------------
   -- Hold_Checkpoints --
   ----------------------

   procedure Hold_Checkpoints (Item : in out Session) is
   begin
      if Item.Check_Slot or else Item.Current in Closed | Failed
        or else Item.Delta_State = null or else Item.Conv_State = null
      then
         return;
      end if;

      --  A seat already taken is the ring's size; the ring comes home and
      --  the seat is taken again, the larger, when it is next sent.
      if Item.State_Seated then
         Fetch_States (Item'Unchecked_Access);
         Release_State_Room (Item'Unchecked_Access);
      end if;
      Item.Check_Slot := True;
   end Hold_Checkpoints;

   function Checkpoint_On_Device (Item : Session) return Boolean
   is (Item.Check_At > 0 and then Item.Check_On_Device);

   function Drafts_On_Device (Item : Session) return Boolean
   is (Item.Next_Device_Upto > 0);

   ------------------
   -- Rewind_Point --
   ------------------

   function Rewind_Point (Item : Session; Position : Natural) return Natural is
      Wanted : Natural := Natural'Min (Position, Item.Committed);
   begin
      if Item.Current in Closed | Failed then
         return 0;
      end if;

      --  Qwen4's states: within the last check round, or a checkpoint.
      if Item.Qwen4 /= null and then Wanted < Item.Committed and then Wanted > 0 then
         if Item.Qwen4.Round_Count > 0 and then Wanted >= Item.Qwen4.Round_Start then
            null;
         elsif Item.Qwen4.Check_At > 0 and then Item.Qwen4.Check_At <= Wanted then
            Wanted := Item.Qwen4.Check_At;
         elsif Item.Qwen4.Front_At > 0 and then Item.Qwen4.Front_At <= Wanted then
            Wanted := Item.Qwen4.Front_At;
         else
            return 0;
         end if;
      end if;

      --  A hybrid's linear states: within the ring, or the checkpoint.
      if Item.Delta_State /= null and then Wanted < Item.Committed
        and then Wanted > 0
      then
         if In_Reach (Item, Wanted) and then Replay_Base (Item, Wanted) >= 0
         then
            null;
         elsif Item.Check_At > 0 and then Item.Check_At <= Wanted then
            Wanted := Item.Check_At;
         else
            return 0;
         end if;
      end if;

      --  A sliding window holds the positions from its origin on, and a
      --  position read again needs the window before it.
      if Item.Owner /= null and then Item.Origin /= null
        and then Item.Owner.Settings.Window > 0 and then Wanted > 0
      then
         for Layer in Item.Origin.all'Range loop
            if Slides (Item.Owner.Settings, Natural (Layer))
              and then Item.Origin.all (Layer) > 0
              and then Natural (Item.Origin.all (Layer))
                         + Item.Owner.Settings.Window > Wanted
            then
               return 0;
            end if;
         end loop;
      end if;

      return Wanted;
   end Rewind_Point;

end Model_Runner.Llama;
