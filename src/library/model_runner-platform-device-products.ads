with Interfaces;
with Interfaces.C;
with System;

with Model_Runner.Bytes;
with Model_Runner.Cancellation;
with Model_Runner.Numerics;
with Model_Runner.Platform.Device.Tuning;

--  Matrix-vector products on a device.
--
--  One operation, because one is what an evaluation is made of: a matrix of
--  rows by columns against a vector of columns, giving a vector of rows.
--  Everything else the engine does is that, repeated.
--
--  An Engine holds what is expensive to make -- the pipeline, the layout,
--  the command pool -- and makes what is cheap per call. Buffers are cheap
--  and are made per call in this piece; keeping a model resident on the
--  device is what the piece after this one is for, and it is the difference
--  between a device that helps and one that spends its time being handed
--  the same weights again.
--
--  Availability. Everything here reports failure rather than raising. A
--  machine with no device, a driver that refuses, a shader that will not
--  load: each is a False, and the caller runs on the processor instead.
--
--  Arithmetic. The shader accumulates in binary32 where the processor's
--  kernels accumulate a row in binary64 and round once. The two agree to
--  the precision binary32 carries and not beyond it, which is a thing to
--  measure rather than to assume.
--
--  Task safety: one open Engine per process, used by one task at a time. The
--  implementation owns background copier and keeper tasks and process-wide
--  Vulkan dispatch state, so a second Engine is refused until the first is
--  closed rather than sharing that state unsafely.
package Model_Runner.Platform.Device.Products is
   --  Matrix-vector products on a device.

   --  Largest product this will attempt, in elements.
   --
   --  A bound so that a request the caller got wrong is refused rather than
   --  handed to a driver, and nothing more than that: what a device will
   --  actually take is the device's own answer and is asked for, matrix by
   --  matrix, against Byte_Limit below.
   --
   --  This was two hundred and sixty-eight million and was described as
   --  smaller than any device's own limit. It was not. A model's widest
   --  matrix is its output projection, which is the vocabulary by the
   --  embedding: 151936 by 4096 is six hundred and twenty-two million, so
   --  every Qwen3 above the smallest, every Falcon-7B and every published
   --  mixture was refused by this line -- and refused as though the device
   --  lacked a capability, because that is the only answer the layer above
   --  had for a product that would not run. Four thousand million is past
   --  what any file this reads can hold and short of what a thirty-two bit
   --  index in a shader can address.
   Max_Elements : constant Interfaces.Unsigned_64 := 4_294_967_296;

   --  Vectors one dispatch carries, which is what the shader declares an
   --  invocation to hold. A longer batch is several dispatches in the one
   --  command buffer, not several submissions.
   Batch_Group : constant := 8;

   --  And what the wider compilation carries. Between Batch_Group and
   --  Tile_Least a batch is served by neither of the other two well: too
   --  many vectors for one dispatch of eight, too few to fill a tile of a
   --  hundred and twenty-eight. Sixteen halves the passes over the weights
   --  there.
   Wide_Group : constant := 16;

   --  A pipeline for every count the row kernel answers directly.
   --
   --  The eight-wide kernel carries eight accumulators whatever it is given,
   --  so a round of five paid for eight: 33.3 milliseconds against the 27.7
   --  the columns are worth, and five sequences came out slower than four.
   --  llama.cpp compiles its mat-vec once for every count from one to eight
   --  and indexes them by it; with the width a specialization constant here
   --  the same thing is a pipeline each and no more words.
   type Row_Line_Array is array (1 .. Batch_Group) of System.Address;

   --  The vector counts the Q8_0 subgroup kernel takes several at a time.
   subtype Multi_Count is Positive range 2 .. 4;

   --  How many positions a check round's K-quant products carry at once
   --  through the subgroup kernels: a drafted round's target and its
   --  proposals, up to a row group's worth.
   subtype Many_Count is Positive range 2 .. Batch_Group;
   --  Pipeline addresses indexed by batched vector counts from two through Batch_Group.
   type Many_Array is array (Many_Count) of System.Address;
   --  Q8_0 subgroup pipeline addresses indexed by vector counts from two through four.
   type Multi_Array is array (Multi_Count) of System.Address;

   --  And Q8_0's plain walks, which go to eight.
   subtype Q8_Count is Positive range 2 .. 8;
   --  Plain Q8_0 pipeline addresses indexed by vector counts from two through eight.
   type Q8_Array is array (Q8_Count) of System.Address;

   --  Query positions one workgroup of the tiled attention kernel answers.
   --  attention.comp declares the same number as QUERIES under QUERY_TILE
   --  and the two have to agree: this decides how many workgroups the
   --  dispatch asks for and that one decides how many each does.
   Query_Block : constant := 8;

   --  Heads one workgroup of the bundled attending kernel answers.
   --  attention.comp declares the same number as HEADS under GROUPED and
   --  the two have to agree: this decides how many workgroups the dispatch
   --  asks for down the first axis and that one decides how many heads each
   --  reads. Four rather than eight so that a model whose group is four is
   --  served as well as one whose group is eight.
   Head_Bundle : constant := 4;

   --  And the narrowest, a pair, for a group of two or of any even size
   --  the others do not take -- Gemma's, whose heads of 256 are past what
   --  the four-at-a-time path lays out. It reads a word at a time, so it
   --  asks nothing of the bases and widths.
   Pair_Bundle : constant := 2;

   --  And a bundle the width of a whole group, for a group of five, six
   --  or seven -- the Qwen2.5 family's: fourteen and thirty-two billion
   --  give five heads a group, seven and a half billion seven, one and a
   --  half six -- which neither four nor eight divides. A head a
   --  workgroup read its group's keys and values once for every head of
   --  it; bundled, once. The four-at-a-time compilation, told the width
   --  through the same constant as the bundle of eight.
   Whole_Least : constant := 5;
   --  Largest head-group size supported by a whole-group attention bundle.
   Whole_Most  : constant := 8;

   --  And the span from which a group of Whole_Least .. Whole_Most heads is
   --  one bundle whatever divides it: a cache deep enough that reading it
   --  once for the group outweighs the workgroups two bundles are.
   Whole_Span  : constant := 4_096;

   --  Only for heads this wide or narrower: a bundle of eight of Qwen3.6's
   --  heads of 256 read its cache 4,093 deep 0.8 per cent slower.
   Whole_Head_Most : constant := 128;

   --  Attention pipeline addresses indexed by whole-group head counts.
   type Whole_Lines is
     array (Whole_Least .. Whole_Most) of System.Address;

   --  A token's attention by attention_token.comp: its groups and its two
   --  head widths, 64 and 128.
   Token_Group_Most : constant := 8;
   --  The most positions attention_token.comp answers at once: a token, or
   --  a check round's few, a workgroup each.
   Token_Positions_Most : constant := 8;
   --  Heads 64, 128, 192 and 256 wide; the two wider only for groups
   --  whose rows times sixty-fours stay within eight, which is what a
   --  lane's registers hold. And 512 (a width of eight), whose lanes take
   --  a position four times as many to it, for up to four heads.
   Token_Width_Most : constant := 8;
   --  Token-attention pipeline addresses indexed by head widths in units of sixty-four elements.
   type Token_Widths is array (1 .. Token_Width_Most) of System.Address;
   --  Token-attention pipelines indexed by head-group size and head width.
   type Token_Line_Array is array (1 .. Token_Group_Most) of Token_Widths;

   --  And the fewest cached positions the exact bundle is bound over: a
   --  short cache is a few workgroups doing little each, and a head a
   --  workgroup is more workgroups.
   Bundle_Least : constant := 256;

   --  Most slices a long cache is cut into for a generated token, and the
   --  fewest positions a slice is worth: attention.comp takes a slice a
   --  workgroup down its third axis and merge.comp puts them together.
   --  A part with a dozen compute units and eight bundles of heads wants
   --  more workgroups than eight, and a slice shorter than a tile or two
   --  is a workgroup that does less than its start costs.
   Slice_Limit : constant := 16;

   --  Most rows and most vectors a binary32 product goes to thin.comp
   --  with, a workgroup a row and vector: past either the row kernel's
   --  economy -- a row read once for every vector an invocation carries
   --  -- is the better one.
   Thin_Rows    : constant := 512;
   --  Largest vector count selected for the thin binary32 product kernel.
   Thin_Vectors : constant := 8;

   --  And any number of vectors where the matrix is this few rows: a
   --  qwen35 linear layer's two projections of forty-eight rows, a
   --  megabyte that stays in the cache across vectors, which the row kernel
   --  read again every eight vectors and the binary32 tile gave two
   --  workgroups.
   Thin_Matrix_Rows : constant := 64;

   --  Most experts a batch's routing is inverted over, which is what
   --  invert.comp keeps counters for in shared memory.
   Max_Experts : constant := 512;
   --  Minimum cache positions assigned to an attention slice.
   Slice_Least : constant := 256;

   --  Whole numbers written into the cache buffer for a kernel to read
   --  back with floatBitsToUint. A round's per-row table is two of them a
   --  row -- where the row has got to and where its cache begins -- and it
   --  lives at the end of the cache rather than in the push constants,
   --  which is what lets a round have more rows than a push block has room
   --  for words.
   type Word_List is array (Positive range <>) of Natural;

   --  And how many the matrix kernel answers, which is what its tile is
   --  tall. Below this a block is mostly rows the batch does not have.
   --
   --  Sixteen rather than thirty-two, measured: thirty-two holds twice the
   --  answer in registers and needs two hundred and fifty-six of them,
   --  which is four subgroups a SIMD, where sixteen needs ninety-six and
   --  gets ten. The prompt reads 1.212 s against 1.237, better in each of
   --  three rounds. Sixteen is also the floor -- it is what the
   --  instruction's own tile is.
   Matrix_Queries : constant := 16;

   --  And how many a deep pipeline's workgroup answers, four subgroups of
   --  sixteen reading the same keys and values in step, taken where a
   --  batch attends across Deep_Span cached positions or more: there a
   --  workgroup of sixteen read a head's keys and values four times as
   --  often, and that was the time. Qwen3 8B's prompt of 16,447 read in
   --  101 s this way where sixteen took 182 (two subgroups 102, thirty-two
   --  queries in one 111); ThinkingCap's in 206 where it took 274. Below
   --  Deep_Span sixteen is the faster, 3.98 s over a prompt of 1,500
   --  against 4.15 always deep.
   Matrix_Deep_Queries : constant := 64;

   --  And for a head no wider than Matrix_Mid_Head, which holds its
   --  queries in registers (attention_matrix.comp's QREG) and so has the
   --  shared memory for twice the subgroups. Not a head of 128, which
   --  holds them too: qwen3-8b's prompt of 16,214 read 188 tokens a second
   --  on eight subgroups and 194 on four, where gpt-oss-20b's heads of 64
   --  read 400-404 on eight and 352 on four. Again with the pairs and the
   --  inside tiles: 201.1 on eight against 208.8 on four.
   Matrix_Deep_Queries_Held : constant := 128;
   --  Cache depth at which deep matrix-attention pipelines become eligible.
   Deep_Span           : constant := 2_048;

   --  The widest head that kernel takes, which is what the shared memory
   --  its queries are staged into is sized for; and the widest its second
   --  compilation takes, for the models whose heads are a hundred and
   --  twenty-eight. A model with heads wider still attends through the
   --  scalar kernel.
   Matrix_Head : constant := 64;
   --  Head width accepted by the wide matrix-attention compilation.
   Matrix_Wide_Head : constant := 128;

   --  And a fourth compilation's, between the first two: a picture
   --  encoder's heads, spread to eighty.
   Matrix_Mid_Head : constant := 80;

   --  And the third compilation's, Gemma's width.
   Matrix_Wider_Head : constant := 256;

   --  The one head width the delta rule's register-held compilation takes;
   --  every other width goes through the one that reads the state a chunk
   --  at a time.
   Held_Rule_Head : constant := 128;

   --  The most positions a batch walks one at a time through the rule's
   --  single-position compilation rather than in chunks: a drafted
   --  round's check -- four drafts and the token before them, the large
   --  dense default since 1714f27f. At four, Swift's five-position checks
   --  went through the chunked compilation on half the lanes: 272 against
   --  214 us a layer at 6k.
   Single_Rule_Most : constant := 5;

   --  How a matrix's bytes are packed. The device decodes every one of these
   --  itself, which is every format this program reads: nothing has to be
   --  repacked to reach a device any more, and repacking is what it always
   --  was -- four bytes a weight, and the caller's decision.
   --
   --  The order is the definition. The shader is given Weight_Packing'Pos
   --  and switches on it, so its constants are a copy of this list and
   --  reordering here silently changes what every branch there decodes. The
   --  conformance sweep multiplies a matrix in each of these on the device
   --  and against the reference transformer, which is what would catch it.
   --
   --  MXFP4 is last rather than beside the other thirty-two-element
   --  formats because it arrived last: the shader's constants are the
   --  positions, and a format slotted into the middle would renumber every
   --  branch after it.
   --  @enum Values_F32 Unpacked IEEE binary32 weights.
   --  @enum Values_F16 Unpacked IEEE binary16 weights.
   --  @enum Values_BF16 Unpacked bfloat16 weights.
   --  @enum Packed_Q4_0 Weights stored in the Q4_0 block encoding.
   --  @enum Packed_Q4_1 Weights stored in the Q4_1 block encoding.
   --  @enum Packed_Q5_0 Weights stored in the Q5_0 block encoding.
   --  @enum Packed_Q5_1 Weights stored in the Q5_1 block encoding.
   --  @enum Packed_Q8_0 Weights stored in the Q8_0 block encoding.
   --  @enum Packed_IQ4_NL Weights stored in the IQ4_NL block encoding.
   --  @enum Packed_Q2_K Weights stored in the Q2_K block encoding.
   --  @enum Packed_Q3_K Weights stored in the Q3_K block encoding.
   --  @enum Packed_Q4_K Weights stored in the Q4_K block encoding.
   --  @enum Packed_Q5_K Weights stored in the Q5_K block encoding.
   --  @enum Packed_Q6_K Weights stored in the Q6_K block encoding.
   --  @enum Packed_IQ4_XS Weights stored in the IQ4_XS block encoding.
   --  @enum Packed_MXFP4 Weights stored in the MXFP4 block encoding.
   --  @enum Packed_IQ3_S Weights stored in the IQ3_S block encoding.
   --  @enum Packed_IQ2_XXS Weights stored in the IQ2_XXS block encoding.
   --  @enum Packed_IQ2_XS Weights stored in the IQ2_XS block encoding.
   --  @enum Packed_IQ2_S Weights stored in the IQ2_S block encoding.
   --  @enum Packed_IQ3_XXS Weights stored in the IQ3_XXS block encoding.
   --  @enum Packed_IQ1_S Weights stored in the IQ1_S block encoding.
   --  @enum Packed_IQ1_M Weights stored in the IQ1_M block encoding.
   --  @enum Packed_TQ1_0 Weights stored in the TQ1_0 block encoding.
   --  @enum Packed_TQ2_0 Weights stored in the TQ2_0 block encoding.
   --  @enum Packed_Q1_0 Weights stored in the Q1_0 block encoding.
   --  @enum Packed_Q2_0 Weights stored in the Q2_0 block encoding.
   --  @enum Packed_NVFP4 Weights stored in the NVFP4 block encoding.
   type Weight_Packing is
     (Values_F32, Values_F16, Values_BF16,
      Packed_Q4_0, Packed_Q4_1, Packed_Q5_0, Packed_Q5_1, Packed_Q8_0,
      Packed_IQ4_NL,
      Packed_Q2_K, Packed_Q3_K, Packed_Q4_K, Packed_Q5_K, Packed_Q6_K,
      Packed_IQ4_XS,
      Packed_MXFP4,
      Packed_IQ3_S, Packed_IQ2_XXS, Packed_IQ2_XS, Packed_IQ2_S,
      Packed_IQ3_XXS, Packed_IQ1_S, Packed_IQ1_M,
      Packed_TQ1_0, Packed_TQ2_0, Packed_Q1_0, Packed_Q2_0, Packed_NVFP4);

   --  The low-bit packings, which the row product decodes in a compilation
   --  of their own (row_product.comp built with LOW_BITS): a branch costs
   --  every format beside it registers whether taken or not, so the sixteen
   --  above keep their words and these twelve take a pipeline apart. Their
   --  batches take tiles of their own as well, matrix_product.comp built
   --  with LOW_BITS (Shaders.Low_Tiles).
   subtype Low_Packing is Weight_Packing range Packed_IQ3_S .. Packed_NVFP4;

   --  One handle for each low-bit packing.
   type Low_Address_Array is array (Low_Packing) of System.Address;

   --  ggml's four older formats, which generate on the subgroup kernel too.
   subtype Legacy_Packing is Weight_Packing range Packed_Q4_0 .. Packed_Q5_1;
   --  Pipeline handles indexed by the four legacy Q4 and Q5 weight encodings.
   type Legacy_Address_Array is array (Legacy_Packing) of System.Address;

   --  The two sixteen-bit formats, which generate on a walk of their own.
   subtype Half_Packing is Weight_Packing range Values_F16 .. Values_BF16;
   --  Pipeline handles indexed by binary16 and bfloat16 weight encodings.
   type Half_Address_Array is array (Half_Packing) of System.Address;

   --  A few-vector pipeline a format and a count; see Wave_Multi_Lines.
   type Wave_Multi_Table is array (Weight_Packing) of Many_Array;

   --  A module a format.
   type Packing_Address_Array is array (Weight_Packing) of System.Address;

   --  The packings whose blocks hold two hundred and fifty-six elements
   --  rather than thirty-two. A row in one of these is a whole number of
   --  super-blocks, so a width that is not a multiple of 256 is refused
   --  rather than rounded.
   --  The super-block formats are kept together for this: IQ4_XS shares its
   --  levels with IQ4_NL and its shape with the k-quants, and it is the shape
   --  that decides what a width has to be.
   subtype Super_Packing is Weight_Packing range Packed_Q2_K .. Packed_IQ4_XS;

   --  What holds a device's pipeline for the product.
   type Engine is limited private;

   --  Give back every matrix the device is holding, and keep the pipeline.
   --
   --  A resident matrix is remembered by where its bytes lie, what shape
   --  they have and what format they are in. That names a matrix for as long
   --  as it exists, and no longer: once the storage is freed, another matrix
   --  of the same shape and format can be put at the same address, and the
   --  device would answer for the second with the first one's weights.
   --
   --  So whoever frees the storage has to say so, and a model closing is
   --  exactly that moment. It is not a hypothetical: the conformance sweep
   --  opens and closes a model per format and architecture with the device
   --  open across all of them, and the allocator returns the address it has
   --  just taken often enough that a run in every three or four came out
   --  wrong -- by a fifth of a logit, which is a wrong answer and not a
   --  rounding difference.
   --
   --  @param Item Engine to empty; harmless on one that holds nothing.
   procedure Forget_Matrices (Item : in out Engine);

   --  How many slices the last product spent waiting for the device.
   --
   --  One is a product the device answered at once. More than one means the
   --  engine went round waiting for it, which is where a stop request made
   --  while a product is running is seen -- so this is how a test can tell
   --  that a cancelled product was cancelled there rather than by the check
   --  before anything was submitted.
   --
   --  Turns rather than slices since the engine asks a fence whether it is
   --  finished before it waits for one: a short product is answered inside
   --  the asking and never reaches the wait at all, and both places count
   --  here and both notice a request. Counting only the slices would say a
   --  product that the asking answered had not waited, which is the thing
   --  this exists to distinguish and would have been false.
   --
   --  @param Item Engine to ask about.
   --  @return Turns taken by the last product, or zero before any.
   function Waited (Item : Engine) return Natural;

   --  How many products of a batch -- a batch big enough to want the
   --  matrix tile -- a sequence has recorded on the tile, and how many on
   --  the row kernel, which reads the weights again for every few vectors
   --  and runs at an eighth of the tile's rate. A model whose prompts put
   --  products on the row kernel has a format or a width the tile does not
   --  take; Falcon-7B's 4544 columns were one. Counted since the process
   --  began, for the statistics a run reports.
   --
   --  @return Batched products recorded on the tile.
   function Tiled_Products return Natural;

   --  Return batched products recorded on the row kernel.
   --  @return Batched products recorded on the row kernel.
   function Untiled_Products return Natural;

   --  Whether a dispatch was left unfinished on this engine.
   --
   --  A device that stopped answering keeps the buffers it was given, and
   --  there is no way to take work back off it. So the engine stops rather
   --  than recording over a buffer the device may still be reading.
   --
   --  @param Item Engine to ask about.
   --  @return True once a dispatch has exceeded the whole bound.
   function Is_Stalled (Item : Engine) return Boolean;

   --  Whether the driver explicitly reported VK_ERROR_DEVICE_LOST.
   --  @param Item Engine to inspect.
   --  @return True for confirmed loss, never for a patience timeout alone.
   function Is_Lost (Item : Engine) return Boolean;

   --  Prepare a device to compute products.
   --
   --  @param Item Engine to fill; released first.
   --  @param On Open device.
   --  @param Ready True when the device took the shader and the pipeline;
   --    False when another Engine is already open.
   --  @param Budget Bytes of device memory the resident matrices may take,
   --    or zero for the share of the device's own heap described below. A
   --    caller that knows the device is doing something else can say so, and
   --    a caller that wants to see what a model does when it does not fit
   --    can make it not fit.
   --  @param Share_Host Whether to hand the device the host's own memory
   --    rather than copy the weights into its own, where the device will
   --    take a pointer at all. It holds the model once instead of twice,
   --    and the device reads it more slowly for the rest of the run:
   --    measured on this machine at 0.80 tokens a second against 9.95 for
   --    the same model copied in. A memory decision, not a speed one.
   --  @param Slice How long one wait for the device to finish lasts before
   --    the caller's stop request is asked about again. The default is what
   --    a caller wants; a test naming a tiny one is how the loop below can
   --    be reached at all, because a product that finishes inside the first
   --    slice never gets to a second.
   --  @param Patience How long to wait in all before giving up on a device
   --    that has stopped answering. Zero waits not at all, which is how a
   --    test reaches the giving-up path without a device that has genuinely
   --    stopped -- there is no way to arrange one of those on demand.
   procedure Open
     (Item       : in out Engine;
      On         : Context;
      Ready      : out Boolean;
      Budget     : Interfaces.Unsigned_64 := 0;
      Share_Host : Boolean := False;
      Slice      : Duration := 0.020;
      Patience   : Duration := 60.0);

   --  Release everything the device was holding. Idempotent.
   --
   --  @param Item Engine to release.
   procedure Close (Item : in out Engine);

   --  Report whether an engine has a device behind it.
   --
   --  @param Item Engine to inspect.
   --  @return True when it is ready to compute.
   function Is_Ready (Item : Engine) return Boolean;

   --  Whether accurate native controller arithmetic has a device pipeline.
   --  @param Item Engine to inspect.
   --  @return True when the existing double-precision device path is usable.
   function Native_Controls (Item : Engine) return Boolean;

   --  Native products reusing the preceding compatible packed activation.
   --  @param Item Existing product engine.
   --  @return Reuses recorded since the engine opened.
   function Reference_Packing_Reuses (Item : Engine) return Natural;

   --  Redundant pre-pack barriers avoided through existing compute dependencies.
   --  @param Item Existing product engine.
   --  @return Barriers avoided since the engine opened.
   function Reference_Packing_Barriers_Saved (Item : Engine) return Natural;

   --  Whether reference SiTU and ordered weighted merges have a native pipeline.
   --  @param Item Engine to inspect.
   --  @return True when reference integer products, packing and activation can chain.
   function Takes_Reference_SiTU (Item : Engine) return Boolean;

   --  Select one of the launch policies whose pipelines and buffer geometry
   --  this build already carries. Unsupported values are refused as a
   --  whole, leaving the previous policy in place.
   --
   --  @param Item Ready engine to configure.
   --  @param Choices Proposed launch choices.
   --  @param Accepted True when every choice is supported.
   procedure Use_Tuning
     (Item     : in out Engine;
      Choices  : Model_Runner.Platform.Device.Tuning.Launch_Choices;
      Accepted : out Boolean);

   --  Return the device engine's current product-launch choices.
   --  @param Item Engine to inspect.
   --  @return Its current launch choices.
   function Tuning_Of
     (Item : Engine)
      return Model_Runner.Platform.Device.Tuning.Launch_Choices;

   --  Whether this engine may dispatch the heads step, which a device
   --  that refused its pipeline cannot: the caller records the three steps
   --  it stands for instead.
   --
   --  @param Item Engine to ask.
   --  @return True when Add_Heads will be run rather than refused.
   function Readies_Heads (Item : Engine) return Boolean;

   --  Put one matrix on the device and keep it, computing nothing.
   --
   --  What a product does before it dispatches, without the dispatch: the
   --  matrix is uploaded if it is not there and kept under its key, so a
   --  product that names it later finds it. A mixture's experts are
   --  touched by the tokens that route to them, so a fresh process ran
   --  its first hundred tokens at half speed while it uploaded five
   --  gigabytes a few matrices at a time; holding every stack at load is
   --  the same bytes crossing once, before anyone is waiting.
   --
   --  @param Item Ready engine.
   --  @param Weights The storage the matrix lives in, as for Multiply.
   --  @param At_Byte Where the matrix begins in that storage.
   --  @param Packing How those bytes are packed.
   --  @param Rows Number of rows.
   --  @param Columns Number of columns.
   --  @param Key Where these weights live; what a product will name.
   --  @param Ok True when the device holds it now.
   --  @param Ahead True to hold it while a sequence may be in flight: the
   --    device is not settled, and a matrix the budget has no room for
   --    beside what is kept is not held, since making room would give back
   --    one the sequence may be reading. The next block's matrices, put
   --    there while the device works through this block's.
   procedure Hold
     (Item    : in out Engine;
      Weights : Model_Runner.Bytes.Byte_Array;
      At_Byte : Model_Runner.Bytes.Byte_Count;
      Packing : Weight_Packing;
      Rows    : Natural;
      Columns : Natural;
      Key     : System.Address;
      Ok      : out Boolean;
      Ahead   : Boolean := False);

   --  One matrix against a batch of vectors.
   --
   --  Weights are read row by row, which is the layout every weight in this
   --  program already has: element (row, column) is at row * columns +
   --  column, however the row is packed.
   --
   --  The batch is where a device earns its place. Each weight is read once
   --  for every vector of the batch rather than once for each, so a prompt
   --  costs one pass over the model instead of a pass a token -- which is
   --  the difference between a backend that helps with a prompt and one that
   --  only helps with what comes after it.
   --
   --  @param Item Ready engine.
   --  @param Weights The storage the matrix lives in, which is the model's
   --    own bytes rather than the matrix alone: what a device is handed when
   --    it reads the weights where they lie is a page-aligned range, and
   --    pages are larger than tensors, so the range reaches either side of
   --    the matrix and both ends have to be inside memory this process owns.
   --  @param At_Byte Where the matrix begins in that storage.
   --  @param Packing How those bytes are packed. Columns must be a whole
   --    number of thirty-two element blocks for anything but Values_F32.
   --  @param Rows Number of rows, which is the length of one result.
   --  @param Columns Number of columns.
   --  @param Vectors Count runs of Columns values, one after another.
   --  @param Count How many vectors; one is a batch of one.
   --  @param Target Receives Count runs of Rows values.
   --  @param Key Where these weights live, which is what makes a second
   --    product with the same matrix cost nothing to set up. Null_Address
   --    keeps nothing, which is what a caller with a matrix it will not use
   --    again should pass.
   --  @param Ok True when the device computed it.
   --  @param Cancelled True when the caller asked to stop. The product
   --    finished on the device -- a dispatch cannot be taken back, and its
   --    buffers belong to the device until the fence says otherwise -- and
   --    its result is not written out.
   --  @param Key Address identifying the matrix, so that a matrix already
   --    on the device is used where it lies rather than uploaded again.
   --  @param Cancel Stop request to watch, or null for none. Asked before
   --    anything reaches the device and between slices of the wait for it.
   procedure Multiply
     (Item    : in out Engine;
      Weights : Model_Runner.Bytes.Byte_Array;
      At_Byte : Model_Runner.Bytes.Byte_Count;
      Packing : Weight_Packing;
      Rows    : Natural;
      Columns : Natural;
      Vectors : Model_Runner.Numerics.Real_Array;
      Count   : Positive;
      Target  : out Model_Runner.Numerics.Real_Array;
      Ok      : out Boolean;

      Cancelled : out Boolean;
      Key     : System.Address := System.Null_Address;
      Cancel  : Model_Runner.Cancellation.Token_Reference := null);

   --  The same, for one vector of binary32 weights already decoded.
   --
   --  @param Item Ready engine.
   --  @param Weights Rows * Columns values, row by row.
   --  @param Vector Columns values.
   --  @param Rows Number of rows, which is the length of the result.
   --  @param Columns Number of columns.
   --  @param Target Receives Rows values.
   --  @param Ok True when the device computed it.
   --  @param Key As above.
   procedure Multiply
     (Item    : in out Engine;
      Weights : Model_Runner.Numerics.Real_Array;
      Vector  : Model_Runner.Numerics.Real_Array;
      Rows    : Natural;
      Columns : Natural;
      Target  : out Model_Runner.Numerics.Real_Array;
      Ok      : out Boolean;
      Key     : System.Address := System.Null_Address);

   --  A run of products the engine performs in order.
   --
   --  Every product today is its own call: the activation goes to the device,
   --  one matrix runs, and the result comes back before the next matrix is
   --  named. For a matrix of any size that upload and download disappear
   --  beside the arithmetic, and for the small operations of a layer --
   --  normalizations, softmaxes, rotations -- they would not: the round trip
   --  costs more than the work. Naming several products before any of them
   --  runs is what lets an activation stay where it is between them.
   --
   --  This is the recording half. A sequence of one behaves exactly as the
   --  single call it replaces, which is what makes the change to the caller
   --  provable before anything new is built on it; a sequence of several
   --  still returns each result to the host today, and hoisting that is the
   --  next change rather than this one.
   --
   --  Task safety: a sequence belongs to the task that opened it.

   --  Steps one sequence may hold. A layer of a large model names fewer
   --  than a dozen matrices, but its steps are more: DeepSeek's mixture
   --  layer read absorbed -- its latent folded and taken out, its routed
   --  and shared experts -- is thirty-three, past the thirty-two this was.
   Sequence_Limit : constant := 40;

   --  What the device's own clock said each step of a sequence took.
   --
   --  Microseconds, from the device's timestamp counter: a stamp is
   --  written before the first dispatch and after each step's last, and a
   --  step's figure is the interval between its stamp and the one before
   --  it. A stamp says when everything recorded before it had finished, so
   --  where two steps run side by side -- the two arms of a gated
   --  feed-forward share no barrier and do -- the second is charged with
   --  the overlap and the first with what finished before it started.
   --  Whole is the first stamp to the last, which is what the sequence
   --  cost the device however the steps overlapped.
   type Step_Times is array (1 .. Sequence_Limit) of Float;

   --  Device timestamp intervals for the most recently timed sequence, in microseconds.
   --  @field Held Number of step timing entries retained.
   --  @field Whole Elapsed device time from the first to last sequence timestamp.
   --  @field Steps Per-step device intervals; overlapping work is charged according to timestamp completion order.
   type Timeline is record
      Held  : Natural := 0;
      Whole : Float := 0.0;
      Steps : Step_Times := [others => 0.0];
   end record;

   --  Ask the device to stamp every step of every sequence, or stop.
   --
   --  What it costs is the wait: a timed sequence is waited for before Run
   --  returns, so that its stamps can be read, where an untimed one that
   --  leaves its answer on the device is handed over and left. The device
   --  side of the figures is unchanged by that -- the stamps are between
   --  dispatches the device runs back to back either way -- but the token
   --  rate measured alongside is the rate with the wait in it.
   --
   --  @param Item Ready engine.
   --  @param On True to stamp, False to stop.
   --  @param Ok True when the device can do it: a device whose compute
   --    queue writes no timestamps refuses, and the engine goes on untimed.
   procedure Time_Steps (Item : in out Engine; On : Boolean; Ok : out Boolean);

   --  Attend a generated token out of the half-precision copy of the
   --  cache, or out of the cache proper.
   --
   --  place.comp and heads.comp write every position twice, as it is and
   --  as half precision; the matrix kernel reads the copy for a prompt
   --  and a round's kernel reads it for a row, and a token read the cache
   --  proper, at the precision its answer is published in. At thirteen
   --  hundred positions a token's attention is the bytes of keys and
   --  values it reads, and the copy is half of them. What it costs is the
   --  last bits of a long context's attention, which is what --kv-cache
   --  f16 asks for on the processor too.
   --
   --  @param Item Ready engine.
   --  @param On True to read the copy, False the cache proper.
   procedure Prefer_Halves (Item : in out Engine; On : Boolean);

   --  Which of a check round's K-quant and Q8_0 walks round their activations to
   --  eight-bit integers and multiply them as integers: none, the
   --  feed-forward's gate and up only, or every one.
   --  @enum Rounds_None Keep all eligible few-position products on binary32 activation arithmetic.
   --  @enum Rounds_Feed_Forward Round feed-forward gate and up activations to scaled integer bytes.
   --  @enum Rounds_Every Round every eligible K-quant and Q8_0 few-position activation product.
   type Walk_Rounding is (Rounds_None, Rounds_Feed_Forward, Rounds_Every);

   --  Have a few positions' Q4_K, Q5_K, Q6_K and Q8_0 walks multiply as
   --  integers.
   --
   --  A walk of two to eight positions is bound by its arithmetic, not by
   --  the weights it reads, and the integer dot does four multiplies and
   --  their sum in one instruction on bytes the weights already are.
   --  What it costs is the rounding: each position is rounded to a byte a
   --  value with a scale for every thirty-two, as --arith int8 rounds it
   --  on the processor, so a drafted run no longer answers exactly what
   --  an undrafted one does. A device without the integer dot, or opened
   --  without it, keeps the binary32 walks whatever is asked.
   --
   --  @param Item Ready engine.
   --  @param Rounding Which walks round.
   procedure Round_Walks (Item : in out Engine; Rounding : Walk_Rounding);

   --  Which walks round, as the device can honour it.
   --
   --  @param Item Engine to ask.
   --  @return Rounds_None where the device has no integer walks.
   function Rounds_Walks (Item : Engine) return Walk_Rounding;

   --  Whether the reference integer row pipeline is available on this engine.
   --  @param Item Open native engine.
   --  @param Device_Packing Require native reference activation packing on the device too.
   --  @return True when integer-dot reference products can be dispatched.
   function Takes_Reference_Integers
     (Item : Engine; Device_Packing : Boolean := False) return Boolean;

   --  Native reference IQ3_S/IQ3_XXS/IQ4_NL/Q2_0 products, with wide grid folds.
   --  @param Item Open native engine.
   --  @return True only after the optional GSQ pipeline was created successfully.
   function Takes_Reference_GSQ (Item : Engine) return Boolean;

   --  Whether a token's attention reads the half-precision copy.
   --
   --  @param Item Engine to ask.
   --  @return True after Prefer_Halves said so, where the device has the
   --    kernels for it.
   function Prefers_Halves (Item : Engine) return Boolean;

   --  Keep a batch's attention off the matrix instruction, whose operand
   --  is half precision: every batch then attends through the kernel that
   --  reads the cache proper, in binary32, as a head the instruction cannot
   --  take does anyway. For a caller whose blends go through many blocks
   --  in a row, where the halves compound -- a picture encoder, where the
   --  matrix kernel's halves moved a row by a thousandth of its norm and
   --  the cache proper by a millionth. What it costs is the instruction's
   --  speed on that batch.
   --
   --  @param Item Ready engine.
   --  @param On True to attend in binary32, False as the device prefers.
   procedure Prefer_Exact_Attention (Item : in out Engine; On : Boolean);

   --  Whether a packed session's kernels -- the attention over its block
   --  and the packing into it -- go through shared memory alone rather
   --  than subgroup operations, which is what a device without those
   --  operations gets and what a test asks for on a device that has
   --  them, so the compilation the other devices run is run here too.
   --  Both compilations are made; this says which is bound.
   --
   --  @param Item Ready engine.
   --  @param On True to bind the shared-memory compilations, False to
   --    bind whichever the device can run best.
   procedure Prefer_Plain_Packing (Item : in out Engine; On : Boolean);

   --  Whether a batch's attention is kept off the matrix instruction.
   --
   --  @param Item Engine to ask.
   --  @return True after Prefer_Exact_Attention said so.
   function Prefers_Exact_Attention (Item : Engine) return Boolean;

   --  Whether steps are being stamped.
   --
   --  @param Item Engine to ask.
   --  @return True after Time_Steps said yes and before it was told to stop.
   function Timed (Item : Engine) return Boolean;

   --  What the last Run's stamps said.
   --
   --  @param Item Engine to ask.
   --  @return The timeline, with Held zero before any timed run.
   function Last_Timeline (Item : Engine) return Timeline;

   --  How many experts one gathered product may read at once, which is
   --  the third dimension of its dispatch. Sixteen is what the shader's
   --  push block has room for, and twice what any mixture this program
   --  has been shown chooses.
   Max_Gather : constant := 16;

   --  How many experts one route may choose. Larger than Max_Gather -- the
   --  route buffer holds the whole chosen set for the gather to read in
   --  chunks of Max_Gather -- and matched by the route shader's own arrays.
   Max_Route : constant := 64;

   --  Selected expert indices for one gathered product dispatch.
   type Member_List is array (1 .. Max_Gather) of Natural;

   --  Caller-built bounded sequence of device operations executed by one engine.
   type Sequence is limited private;

   --  A packed session's block on the device, for an attention step of a
   --  sequence: where its rows begin in bytes of the cache buffer and its
   --  scales in floats, how many scales a row has, and how many bits an
   --  element for the keys and for the values -- what Attend_Packed is
   --  told, carried into a sequence so the step binds that kernel rather
   --  than the exact one. Four and eight name scaled q4 and q8; nine names
   --  an unscaled OCP E4M3FN byte. K_Bits zero is a cache the exact kernels
   --  read.
   E4M3_Cache_Code : constant Positive := 9;

   --  What the packed bytes mean, independently of how many bits one code
   --  occupies. A future codec must not masquerade as scaled Q4 merely
   --  because both use four bits. These identifiers are carried through the
   --  host-side shapes and the packed shader push layouts.
   --  @enum Scaled_Integer_Cache Scaled integer codes with explicit row or block scales.
   --  @enum OCP_E4M3_Cache Unscaled OCP E4M3FN byte codes.
   --  @enum Transformed_Four_Bit_Cache Four-bit transformed cache codes rather than scaled integer Q4.
   --  @enum Inferred_From_Bits_Cache Compatibility sentinel resolved before a shape reaches a shader.
   type Cache_Codec is
     (Scaled_Integer_Cache, OCP_E4M3_Cache, Transformed_Four_Bit_Cache,
      Inferred_From_Bits_Cache);
   --  Positions of the first three are part of the device ABI; never
   --  reorder them. Inferred_From_Bits_Cache is an API compatibility
   --  sentinel and is resolved before a shape reaches a shader.

   --  Independent key and value byte encodings and row locations in a device cache block.
   --  @field K_Codec Encoding of packed keys.
   --  @field V_Codec Encoding of packed values.
   --  @field K_Bits Key code width; zero selects the exact cache path.
   --  @field V_Bits Value code width under the selected codec.
   --  @field K_Bytes Byte offset of the first packed key row.
   --  @field V_Bytes Byte offset of the first packed value row.
   --  @field KS_At Float offset of the first key scale.
   --  @field VS_At Float offset of the first value scale.
   --  @field K_Blocks Number of key scales per row.
   --  @field V_Blocks Number of value scales per row.
   type Packed_Cache is record
      K_Codec  : Cache_Codec := Scaled_Integer_Cache;
      V_Codec  : Cache_Codec := Scaled_Integer_Cache;
      K_Bits   : Natural := 0;
      V_Bits   : Natural := 0;
      K_Bytes  : Interfaces.Unsigned_64 := 0;
      V_Bytes  : Interfaces.Unsigned_64 := 0;
      KS_At    : Natural := 0;
      VS_At    : Natural := 0;
      K_Blocks : Natural := 0;
      V_Blocks : Natural := 0;
   end record;

   --  A cache the exact kernels read.
   Not_Packed : constant Packed_Cache := (others => <>);

   --  How a placing step packs the rows it writes, for a packed session's
   --  block: how many bits an element, the bytes from one row to the
   --  next, where the first row's bytes and scales go, and how many
   --  scales a row has. Bits uses the same four, eight and nine codes as
   --  Packed_Cache. Zero is a row placed as it is, into the exact cache.
   --  @field Codec Encoding applied when placing the row.
   --  @field Bits Code width; zero places an exact row.
   --  @field Row_Bytes Byte stride between packed rows.
   --  @field At_Byte Byte offset of the first packed destination row.
   --  @field At_Scale Float offset of the first destination scale.
   --  @field Blocks Number of scales stored for each row.
   type Packing_Shape is record
      Codec     : Cache_Codec := Scaled_Integer_Cache;
      Bits      : Natural := 0;
      Row_Bytes : Natural := 0;
      At_Byte   : Interfaces.Unsigned_64 := 0;
      At_Scale  : Natural := 0;
      Blocks    : Natural := 0;
   end record;

   --  A row placed as it is.
   Not_Packing : constant Packing_Shape := (others => <>);

   --  A packed layer's keys or values unpacked into the half-precision
   --  copy for a batch, so that the matrix kernel attends over them as
   --  it does over an exact session's: how the rows are packed and where
   --  the first is, how many positions from it, and where the halves go
   --  -- an element index the attention step is given as its K_Base or
   --  V_Base, into the copy. Cells zero asks for no unpacking.
   --  @field Keys Packed key layout to unpack.
   --  @field Values Packed value layout to unpack.
   --  @field Cells Number of cached positions to unpack; zero disables unpacking.
   --  @field K_Base Element offset of unpacked keys in the half-precision cache copy.
   --  @field V_Base Element offset of unpacked values in the half-precision cache copy.
   type Unpacking_Shape is record
      Keys   : Packing_Shape := Not_Packing;
      Values : Packing_Shape := Not_Packing;
      Cells  : Natural := 0;
      K_Base : Natural := 0;
      V_Base : Natural := 0;
   end record;

   --  No unpacking.
   Not_Unpacked : constant Unpacking_Shape := (others => <>);

   --  Empty a sequence so that products may be added to it.
   --
   --  @param Steps Sequence to empty.
   procedure Open_Sequence (Steps : out Sequence);

   --  How many products a sequence holds.
   --
   --  @param Steps Sequence to read.
   --  @return The count, which is zero for a sequence just opened.
   function Length (Steps : Sequence) return Natural;

   --  What one step of a sequence is, in a word and a shape.
   --
   --  The kind first -- norm, product, gather, join, combine, rotate,
   --  place, attend, heads, route, mix -- then the rows and columns and
   --  the packing where the step has a matrix, so that a timeline can say
   --  which of thirty steps a figure belongs to without the caller having
   --  named them.
   --
   --  @param Steps Sequence to read.
   --  @param Index Which step, from 1 to Length.
   --  @return The description, or the empty string past Length.
   function Describe (Steps : Sequence; Index : Positive) return String;

   --  Name one product for a sequence to perform.
   --
   --  The weights are held by reference: a sequence names matrices the model
   --  already has and copies none of them, which is the same arrangement the
   --  single call has and the reason a device reads a model's own storage.
   --
   --  @param Steps Sequence to add to.
   --  @param Base First byte of the storage the matrix lies in.
   --  @param Span Bytes that storage holds.
   --  @param At_Byte Where in that storage the matrix begins.
   --  @param Packing How each row is packed.
   --  @param Rows Number of rows.
   --  @param Columns Number of columns.
   --  @param Key Identifies the matrix so the device may keep it, as it does
   --    for a single product.
   --  @param Added False when the sequence is full, which is a refusal to
   --    record rather than a silent truncation.
   --  @param Kept False when nothing on the host reads this step's answer,
   --    which saves Run the copy back and leaves it where the step after it
   --    will read it.
   --  @param At_Vector Where in the caller's activation this product's
   --    vector begins, in elements. Zero is the front of it, which is what
   --    every product reading one whole activation means.
   --
   --    It is here for a mixture. Its chosen experts each project a vector
   --    of their own down, so the products differ in their input as well as
   --    their matrix, and a sequence has one activation. Laid end to end in
   --    that one activation each product reads its own stretch, and the
   --    eight go over as one submission.
   --  @param Exact True keeps the product off the tile kernel: its
   --    activations are read in binary32 by the row kernel, at the row
   --    kernel's cost.
   --  @param Reference_Integer Use native reference activation packing and quantized integer lanes.
   procedure Add_Product
     (Steps   : in out Sequence;
      Base    : System.Address;
      Span    : Model_Runner.Bytes.Byte_Count;
      At_Byte : Model_Runner.Bytes.Byte_Count;
      Packing : Weight_Packing;
      Rows    : Natural;
      Columns : Natural;
      Added   : out Boolean;
      Key     : System.Address := System.Null_Address;
      Kept    : Boolean := True;
      At_Vector : Natural := 0;
      Exact   : Boolean := False;
      Reference_Integer : Boolean := False);

   --  Name a 3x3's nine taps as one product of the activation.
   --
   --  The activation is a band of pixels padded a pixel round, Row values
   --  a padded row; the nine matrices -- Rows by Columns each, Columns a
   --  pixel's values -- lie one after another from At_Byte, tap t the
   --  one for the neighbour t / 3 rows down and t mod 3 across. Answer p
   --  is the sum over the taps of tap t times the Columns values from
   --  (t / 3) * Row + (t mod 3 + p) * Columns: the band's pixel p's 3x3,
   --  p counted along the padded rows. Made on the matrix tile, the nine
   --  summed where they are made and stored once; a batch the tile does
   --  not take is refused when the sequence runs (Takes_Taps says which
   --  do).
   --
   --  @param Steps The sequence.
   --  @param Base First byte of the storage the taps lie in.
   --  @param Span Bytes that storage holds.
   --  @param At_Byte Where the first tap begins.
   --  @param Packing How each row is packed.
   --  @param Rows Rows of one tap.
   --  @param Columns Columns of one tap.
   --  @param Row Values a padded row of the band holds.
   --  @param Added False when the sequence is full.
   --  @param Key Identifies the nine so the device may keep them.
   --  @param Kept Whether the host reads the answer.
   --  @param Normed Whether each of the band's pixels is normed and taken
   --    through the SiLU on its way in: scaled by the root of its mean
   --    square plus Epsilon, times the gain -- Columns binary32 values
   --    lying past the ninth tap, in Gain_Rows (Packing, Columns) rows'
   --    bytes the storage holds there.
   --  @param Epsilon The norm's epsilon.
   procedure Add_Tap_Product
     (Steps   : in out Sequence;
      Base    : System.Address;
      Span    : Model_Runner.Bytes.Byte_Count;
      At_Byte : Model_Runner.Bytes.Byte_Count;
      Packing : Weight_Packing;
      Rows    : Natural;
      Columns : Natural;
      Row     : Natural;
      Added   : out Boolean;
      Key     : System.Address := System.Null_Address;
      Kept    : Boolean := True;
      Normed  : Boolean := False;
      Epsilon : Float := 1.0E-12);

   --  Rows of a tap's packing the gain of a normed tap product takes past
   --  the nine (Add_Tap_Product): Columns binary32 values, rounded up to
   --  whole rows.
   --
   --  @param Packing How each row is packed.
   --  @param Columns Columns of one tap.
   --  @return The rows.
   function Gain_Rows (Packing : Weight_Packing; Columns : Natural) return Natural;

   --  Whether a batch of Count goes to the matrix tile, which a tap
   --  product needs.
   --
   --  @param Item The engine.
   --  @param Packing How each row is packed.
   --  @param Rows Rows of one tap.
   --  @param Columns Columns of one tap.
   --  @param Count Vectors in the batch.
   --  @return True where Add_Tap_Product's step would run.
   function Takes_Taps
     (Item    : Engine;
      Packing : Weight_Packing;
      Rows    : Natural;
      Columns : Natural;
      Count   : Natural) return Boolean;

   --  Name one product over a few slices of a stack of matrices.
   --
   --  A mixture of experts stores every expert's matrix of one kind in one
   --  tensor, the expert axis outermost, and a token reads a few of them.
   --  Read an expert at a time, each slice is a matrix of its own to the
   --  device -- its own upload, its own residency, its own dispatch -- and
   --  a generated token dispatches twenty-four of them a layer. Read as a
   --  gather, the stack is one buffer the device keeps once, and the
   --  members are the third dimension of one dispatch: the shader is told
   --  which expert each workgroup reads and how many bytes a slice is.
   --
   --  The stack is named as a whole -- Base, Span, At_Byte, and Stack rows
   --  of Columns -- because that is what is uploaded and kept; Each is the
   --  rows of one slice, and the step's answer is Members'Length slices of
   --  Each rows, one after another, which is what the caller reads back.
   --
   --  Apart is where each member's own vector begins in what the step
   --  reads, in elements: zero when every member reads the same vector,
   --  as a gate and an up projection do, and Columns when each reads its
   --  own stretch of one activation laid end to end, as a projection down
   --  does. Chained, the step reads the result of the step it names, or
   --  the one before it, whose rows must then be Columns times the members
   --  where Apart is set and Columns where it is not.
   --
   --  A gather of one member at any batch is a plain product on the slice
   --  it names, and is what a batch's expert takes so that a prompt and a
   --  token keep the same stack resident rather than one each.
   --
   --  @param Steps Sequence to add to.
   --  @param Base First byte of the storage the stack lies in.
   --  @param Span Bytes that storage holds.
   --  @param At_Byte Where in that storage the stack begins.
   --  @param Packing How each row is packed.
   --  @param Stack Rows the whole stack holds.
   --  @param Each Rows one expert's slice holds.
   --  @param Columns Number of columns.
   --  @param Members Which slices to read, in the order their answers are
   --    wanted; one to Max_Gather of them.
   --  @param Count How many of Members are meant.
   --  @param Added False when the sequence is full, when there are no
   --    members or too many, when a member is past the stack, or when a
   --    chained gather has nothing to chain to.
   --  @param Key Identifies the stack so the device may keep it.
   --  @param Kept False when nothing on the host reads this step's answer.
   --  @param Chained Whether this reads a step's result rather than the
   --    caller's activation.
   --  @param From_Step Which step's result to read when chained, or zero
   --    for the one before.
   --  @param Apart How far apart the members' own vectors begin, or zero.
   --  @param Routed A routing step whose choice replaces Members, so that
   --    the experts a token reads are decided where the router ran; or
   --    zero for Members. Count is then how many that step chose.
   --  @param Region_At Bytes past At_Byte the stack's own rows begin, where
   --    Stack counts a region it shares -- a gate and up stack uploaded
   --    once, as Add_Gathered_Pair uploads them -- or zero.
   --  @param Transposed Each slice read down its columns rather than
   --    along its rows: a member's answer is Columns wide, the sum of its
   --    slice's Each rows each weighted by an element of its vector, which
   --    is Each wide -- Apart, where set, is then at least Each, a member's
   --    vector the front of its stretch. An absorbed
   --    latent's queries folded through the up projection's key rows as
   --    they lie in the file. Where Folds_Down says so.
   --  @param Slice_Rows How far apart two experts' slices begin, in rows,
   --    where it is not Each: Gemma4 keeps an expert's gate rows and then
   --    its up rows as one stack, so each arm's slices are twice Each
   --    apart, the up arm's Region_At its gate rows' bytes in. Zero for
   --    Each.
   procedure Add_Gathered_Product
     (Steps     : in out Sequence;
      Base      : System.Address;
      Span      : Model_Runner.Bytes.Byte_Count;
      At_Byte   : Model_Runner.Bytes.Byte_Count;
      Packing   : Weight_Packing;
      Stack     : Natural;
      Each      : Natural;
      Columns   : Natural;
      Members   : Member_List;
      Count     : Positive;
      Added     : out Boolean;
      Key       : System.Address := System.Null_Address;
      Kept      : Boolean := True;
      Chained   : Boolean := False;
      From_Step : Natural := 0;
      Apart     : Natural := 0;
      Routed    : Natural := 0;
      Region_At : Natural := 0;
      Transposed : Boolean := False;
      Slice_Rows : Natural := 0);

   --  Whether the engine takes a gather read down its columns -- see
   --  Add_Gathered_Product's Transposed -- for a batch of Count, of slices
   --  Each rows of Columns in this format: Q4_K, Q6_K and Q8_0, a few
   --  positions.
   --
   --  @param Item The engine.
   --  @param Packing The stack's format.
   --  @param Each Rows a slice holds.
   --  @param Columns Elements a row holds.
   --  @param Count Positions in the batch.
   --  @return True where the step can run.
   function Folds_Down
     (Item    : Engine;
      Packing : Weight_Packing;
      Each    : Natural;
      Columns : Natural;
      Count   : Natural) return Boolean;

   --  Whether the engine takes a feed-forward's gate and up projections
   --  as one step for a batch of Count, as Add_Gated_Pair names it: Q4_K
   --  rows shorter than the long-row kernel's, one position or up to
   --  eight; Q8_0 rows, one position or up to four.
   --
   --  @param Item The engine.
   --  @param Packing The two matrices' format.
   --  @param Count Positions in the batch.
   --  @param Columns Elements a row holds.
   --  @return True where Add_Gated_Pair's step can run.
   function Pairs_Gate
     (Item    : Engine;
      Packing : Weight_Packing;
      Count   : Natural;
      Columns : Natural) return Boolean;

   --  Bytes one row of a gated pair's matrices holds, in their format.
   --
   --  @param Packing Q4_K, Q8_0 or MXFP4.
   --  @param Columns Elements a row holds.
   --  @return The row's bytes.
   function Pair_Row_Bytes
     (Packing : Weight_Packing;
      Columns : Natural) return Model_Runner.Bytes.Byte_Count;

   --  The rows a gate and up region holds, ending at the up's last
   --  row, the up's beginning Pair_At bytes past the gate's: what
   --  Add_Gated_Pair uploads, and what the two plain products name as
   --  their region so that all three share one upload. Whole rows from
   --  the up's end back, so the region begins Pair_Pad bytes before the
   --  gate -- never past the end of a file whose last tensor is the up.
   --
   --  @param Pair_At Bytes from the gate's first row to the up's.
   --  @param Rows Rows each matrix holds.
   --  @param Columns Elements a row holds.
   --  @param Packing The two matrices' format, Q4_K, Q8_0 or MXFP4.
   --  @param Lead Bytes before the gate's first row the region must hold
   --    as well: a mixture's gate biases, where they lie just before it.
   --  @return The region's rows, rounded up.
   function Pair_Rows
     (Pair_At : Model_Runner.Bytes.Byte_Count;
      Rows    : Natural;
      Columns : Natural;
      Packing : Weight_Packing := Packed_Q4_K;
      Lead    : Natural := 0) return Natural;

   --  How far before the gate's first row the region Pair_Rows counts
   --  begins, in bytes: what rounding it to whole rows from the up's end
   --  adds at its front.
   --
   --  @param Pair_At Bytes from the gate's first row to the up's.
   --  @param Rows Rows each matrix holds.
   --  @param Columns Elements a row holds.
   --  @param Packing The two matrices' format, Q4_K, Q8_0 or MXFP4.
   --  @param Lead As Pair_Rows takes it: the pad is at least this.
   --  @return Bytes the region begins before the gate.
   function Pair_Pad
     (Pair_At : Model_Runner.Bytes.Byte_Count;
      Rows    : Natural;
      Columns : Natural;
      Packing : Weight_Packing := Packed_Q4_K;
      Lead    : Natural := 0) return Natural;

   --  Name a feed-forward's gate and up projections as one step, with the
   --  unit on the gate and the two multiplied -- what two
   --  products and a combination make, the same bits, without the
   --  combination's dispatch and the barrier before it.
   --
   --  The two matrices lie in one region, the up's rows Pair_At bytes past
   --  the gate's; the region from the gate's first row to the up's last is
   --  what goes to the device.
   --
   --  @param Steps Sequence to add to.
   --  @param Base Where the region that holds both begins.
   --  @param Span Bytes it holds.
   --  @param At_Byte Where the region begins in it: Pair_Pad bytes before
   --    the gate's rows.
   --  @param Pair_At How far past them the up's rows begin, in bytes.
   --  @param Packing The two matrices' format.
   --  @param Rows Rows each holds, which is how wide the answer is.
   --  @param Columns Elements a row holds.
   --  @param Added False when the sequence is full or the shape does not
   --    hold together.
   --  @param Key What the region is known by on the device.
   --  @param Kept False when nothing on the host reads the answer.
   --  @param From_Step Step whose answer is the activation, or zero for the
   --    step before this one.
   --  @param Unit The unit on the gate, numbered as Add_Combination numbers
   --    it: nought for the sigmoid-weighted one, one for the Gaussian.
   procedure Add_Gated_Pair
     (Steps     : in out Sequence;
      Base      : System.Address;
      Span      : Model_Runner.Bytes.Byte_Count;
      At_Byte   : Model_Runner.Bytes.Byte_Count;
      Pair_At   : Model_Runner.Bytes.Byte_Count;
      Packing   : Weight_Packing;
      Rows      : Natural;
      Columns   : Natural;
      Added     : out Boolean;
      Key       : System.Address := System.Null_Address;
      Kept      : Boolean := True;
      From_Step : Natural := 0;
      Unit      : Natural := 0);

   --  Name a mixture's gate and up gathers as one step, routed on the
   --  device, with the unit on the gate and the two multiplied -- what two
   --  gathered products and a combination make, the same bits, without
   --  the combination's dispatch and the barrier before it. One position.
   --
   --  The two stacks lie in one region, the up's rows Pair_At bytes past
   --  the gate's, an expert a slice of Each rows in each; the region from
   --  Pair_Pad bytes before the gate's first row to the up's last is what
   --  goes to the device, as Add_Gated_Pair has it.
   --
   --  @param Steps Sequence to add to.
   --  @param Base Where the region that holds both begins.
   --  @param Span Bytes it holds.
   --  @param At_Byte Where the region begins in it: Pair_Pad bytes before
   --    the gate's rows.
   --  @param Pair_At How far past them the up's rows begin, in bytes.
   --  @param Packing The two stacks' format; Q4_K.
   --  @param Stack Rows each stack holds.
   --  @param Each Rows an expert's slice holds.
   --  @param Columns Elements a row holds.
   --  @param Count How many experts the routing step chose.
   --  @param Routed The routing step whose choice is read.
   --  @param Added False when the sequence is full or the shape does not
   --    hold together.
   --  @param Key What the region is known by on the device.
   --  @param Kept False when nothing on the host reads the answer.
   --  @param From_Step Step whose answer is the activation, or zero for the
   --    step before this one.
   --  @param Unit The unit on the gate, numbered as Add_Combination numbers
   --    it: nought for the sigmoid-weighted one, one for the Gaussian, and
   --    for MXFP4 stacks three, gpt-oss's clamped gate, at Alpha and Limit.
   --  @param Lead Bytes before the gate's rows the region holds, as
   --    Pair_Rows takes them.
   --  @param Gate_Bias_Back Where the gate's expert biases lie, in bytes
   --    before its first row, or zero for none: binary32, an expert's
   --    Each together, added to the gate's answer before the unit.
   --  @param Up_Bias_At And the up's, in bytes past the gate's first row,
   --    or zero for none. MXFP4 stacks only.
   --  @param Alpha The clamped gate's slope.
   --  @param Limit And its limit.
   procedure Add_Gathered_Pair
     (Steps     : in out Sequence;
      Base      : System.Address;
      Span      : Model_Runner.Bytes.Byte_Count;
      At_Byte   : Model_Runner.Bytes.Byte_Count;
      Pair_At   : Model_Runner.Bytes.Byte_Count;
      Packing   : Weight_Packing;
      Stack     : Natural;
      Each      : Natural;
      Columns   : Natural;
      Count     : Positive;
      Routed    : Positive;
      Added     : out Boolean;
      Key       : System.Address := System.Null_Address;
      Kept      : Boolean := True;
      From_Step : Natural := 0;
      Unit      : Natural := 0;
      Lead      : Natural := 0;
      Gate_Bias_Back : Natural := 0;
      Up_Bias_At     : Natural := 0;
      Alpha     : Model_Runner.Numerics.Real := 0.0;
      Limit     : Model_Runner.Numerics.Real := 0.0);

   --  Whether the routing steps of the model now open leave the chosen
   --  experts' shares as the softmax gave them, rather than putting them
   --  back on a scale where they sum to one. DeepSeek-V2 leaves them; every
   --  other mixture here renormalizes. Set when a model prepares, before
   --  any sequence routes.
   --
   --  @param Item Engine whose routing policy changes.
   --  @param Keep True to leave them.
   procedure Keep_Route_Shares
     (Item : in out Engine;
      Keep : Boolean);

   --  Name a mixture's routing for a sequence to perform.
   --
   --  Reads the step it names -- a router's product, Experts scores a
   --  position -- and writes, for each position, the Used experts chosen
   --  and their shares: a softmax over every expert, the largest Used in
   --  order, the shares put back on a scale where they sum to one, which
   --  is what every mixture this program runs does on the host. The words
   --  it writes are what a gathered product routed on it and the mixing
   --  step after read.
   --
   --  @param Steps Sequence to add to.
   --  @param Experts Scores a position holds.
   --  @param Used How many to choose.
   --  @param Added False when the sequence is full, when there is nothing
   --    to read, or when Used is more than a gather may take.
   --  @param From_Step Which step's result to read, or zero for the one
   --    before.
   --  @param Kept False when nothing on the host reads the choice.
   --  @param Bias Where a bias added before the choosing begins, or null.
   --  @param Bias_Span Bytes the storage the bias lies in holds.
   --  @param Bias_At Where in that storage the bias begins.
   procedure Add_Route
     (Steps     : in out Sequence;
      Experts   : Natural;
      Used      : Natural;
      Added     : out Boolean;
      From_Step : Natural := 0;
      Kept      : Boolean := True;
      Bias      : System.Address := System.Null_Address;
      Bias_Span : Model_Runner.Bytes.Byte_Count := 0;
      Bias_At   : Model_Runner.Bytes.Byte_Count := 0);

   --  Name the inversion of a batch's routing for a sequence to perform.
   --
   --  invert.comp turns what the routing step wrote -- each position's
   --  experts and shares -- into each expert's run of positions and
   --  shares, with a count and a start an expert and, for each position
   --  and rank, the slot it was given: what a listed product walks and a
   --  listed mix reads back. A token's mixture gathers its few experts
   --  straight from the routing and needs none of this; a batch's runs
   --  every expert over the positions that chose it, one dispatch a
   --  matrix, and this is what tells each expert's workgroups which.
   --
   --  @param Steps Sequence to add to.
   --  @param Experts How many experts the routing chose among.
   --  @param Used How many each position chose.
   --  @param Route_Step The routing step.
   --  @param Added False when the sequence is full or the step named is
   --    not a routing step of that shape.
   --  @param Kept False when nothing on the host reads the lists.
   procedure Add_Invert
     (Steps      : in out Sequence;
      Experts    : Natural;
      Used       : Natural;
      Route_Step : Positive;
      Added      : out Boolean;
      Kept       : Boolean := False);

   --  The room an inversion's lists take a position, in words: two an
   --  expert, three a position and rank, thirty an expert for the padding
   --  of the runs, and one an expert and a count for which experts have a
   --  run.
   --
   --  @param Experts The mixture's experts.
   --  @param Used How many a position chooses.
   --  @return Words a position.
   function Invert_Rows (Experts, Used : Natural) return Natural
   is (33 * Experts + 1 + 3 * Used);

   --  Slots a position takes in a batch's expert runs, the padding the
   --  matrix kernel needs included where the batch reaches it.
   --
   --  @param Experts The mixture's experts.
   --  @param Used How many a position chooses.
   --  @param Count Positions in the batch.
   --  @return The slots a position.
   function Run_Slots
     (Experts : Natural;
      Used    : Natural;
      Count   : Natural) return Natural;

   --  Name one product of every expert of a stack over the positions that
   --  chose it, for a sequence to perform.
   --
   --  The batch's counterpart of Add_Gathered_Product: the third
   --  dimension of the dispatch is the expert, and each expert's
   --  workgroups walk the run of positions the inverted routing in
   --  Invert_Step gives it, a group of vectors at a time, writing every
   --  answer at the position's slot in the runs -- Each rows a slot, Used
   --  slots a position, laid run after run -- rather than at the
   --  position. Reading by position takes each vector from the step in
   --  From_Step at the position the list names, which is what the gate
   --  and the up do; reading by slot takes it at the slot, which is what
   --  the down does with the combined arms before it.
   --
   --  @param Steps Sequence to add to.
   --  @param Base Storage the stack lies in, as for Add_Gathered_Product.
   --  @param Span Bytes that storage holds.
   --  @param At_Byte Where the stack begins in it.
   --  @param Packing How the rows are packed.
   --  @param Stack Rows the whole stack holds.
   --  @param Each Rows each expert's slice holds.
   --  @param Columns Columns of every row.
   --  @param Experts How many experts the stack holds and the dispatch
   --    covers; Each times Experts may not exceed Stack.
   --  @param Used How many experts each position chose, which is how
   --    many slots a position has in the runs.
   --  @param Invert_Step The inversion of the routing.
   --  @param Count Positions the batch holds, which with Used and Experts
   --    bounds the slots the runs take: each expert's run is padded to
   --    sixteen, and the step's room is sized for the most padding there
   --    can be.
   --  @param Added False when the sequence is full or a step named is not
   --    what it should be.
   --  @param Key Where these weights live; what later products name.
   --  @param Kept False when nothing on the host reads the answer.
   --  @param From_Step The step whose result the vectors are read from.
   --  @param By_Slot True to read a vector at its slot rather than at the
   --    position the list names.
   --  @param Chained False to read the vectors from the activation the
   --    caller supplied rather than from a step.
   --  @param Region_At Bytes past At_Byte the stack's own rows begin, where
   --    Stack counts a region it shares -- a gate and up stack uploaded
   --    once, as Add_Gathered_Pair uploads them -- or zero.
   --  @param Slice_Rows How far apart two experts' slices begin, in rows,
   --    where it is not Each, as Add_Gathered_Product's; zero for Each.
   procedure Add_Listed_Product
     (Steps       : in out Sequence;
      Base        : System.Address;
      Span        : Model_Runner.Bytes.Byte_Count;
      At_Byte     : Model_Runner.Bytes.Byte_Count;
      Packing     : Weight_Packing;
      Stack       : Natural;
      Each        : Natural;
      Columns     : Natural;
      Experts     : Natural;
      Used        : Natural;
      Invert_Step : Positive;
      Count       : Positive;
      Added       : out Boolean;
      Key         : System.Address := System.Null_Address;
      Kept        : Boolean := True;
      From_Step   : Natural := 0;
      By_Slot     : Boolean := False;
      Chained     : Boolean := True;
      Region_At   : Natural := 0;
      Slice_Rows  : Natural := 0);

   --  Name a mixture's weighted sum for a sequence to perform.
   --
   --  Reads the gathered projection down in Downs_Step -- Used slices of
   --  Width a position -- and the shares the routing step in Route_Step
   --  wrote, and writes each position's sum, best expert first, with the
   --  residual in Residual_Step added after: the layer's second join,
   --  folded in. Where Route_Step names an inversion and Downs_Step a
   --  listed product, each position's answers are found by their slots
   --  and weighed by the shares the inversion laid beside them.
   --
   --  @param Steps Sequence to add to.
   --  @param Width Components a position's answer holds.
   --  @param Used How many slices are summed.
   --  @param Downs_Step The gathered projection down.
   --  @param Route_Step The routing step.
   --  @param Added False when the sequence is full or a step named is not
   --    there or not what it should be.
   --  @param Residual_Step The step whose result is added, or zero for
   --    none.
   --  @param Kept False when nothing on the host reads the answer.
   procedure Add_Mix
     (Steps         : in out Sequence;
      Width         : Natural;
      Used          : Natural;
      Downs_Step    : Positive;
      Route_Step    : Positive;
      Added         : out Boolean;
      Residual_Step : Natural := 0;
      Kept          : Boolean := True);

   --  Name a step that adds each expert's bias to what a gathered product
   --  made of a position: the answer of every member with the slice of
   --  the bias stack belonging to the expert that member is, as the host
   --  adds a projection's bias before the gate and after the projection
   --  down. Which expert each member is comes from the routing the
   --  product was gathered by -- a token's routing step, or a batch's
   --  inversion, whose slots the members lie in. The stack is Experts
   --  slices of Each, resident as a norm's weight is, and the answers
   --  written are laid out as the product's were, so what read the
   --  product reads this instead.
   --
   --  @param Steps Sequence to add to.
   --  @param Base First byte of the storage the stack lies in.
   --  @param Span Bytes that storage holds.
   --  @param At_Byte Where in that storage the stack begins.
   --  @param Experts How many slices the stack holds.
   --  @param Each Elements a slice holds, which is a member's answer.
   --  @param Source_Step The gathered or listed product whose answers
   --    the biases are added to.
   --  @param Route_Step The routing step, or the inverting step, the
   --    product was gathered by -- or zero for a bias that is no
   --    expert's: one slice of Each, added to every row the source made,
   --    which is what a projection's bias is. Experts is one then, and
   --    the source a product of Each rows. Or zero with Members given,
   --    for a gather whose members the host chose.
   --  @param Added False when the sequence is full, when the source is
   --    not a gathered product of Each a member, or when the routing
   --    step is not one.
   --  @param Key Identifies the stack so the device may keep it.
   --  @param Kept False when nothing on the host reads this step's answer.
   --  @param Members Which experts the source's members are, in the
   --    source's own order, where the host chose them: member m of the
   --    source is expert Members (1 + m mod Count). Count zero reads the
   --    routing step, or none.
   --  @param Count How many of Members are meant.
   --  @param Source_At Row where the fused source this biases begins. With
   --    Source_Stride it slices a fused source: a projection bias over Each
   --    of the source's rows, its own rows lying at Source_At.
   --  @param Source_Stride Gap between the fused source's rows, so every
   --    Source_Stride after Source_At. Both zero is a bias over the whole
   --    source.
   --  @param Cap Where positive, each answer is taken to Cap times the
   --    tanh of it over Cap after the bias -- the bound some architectures
   --    put on their logits. Base may then be null, for a bound alone over
   --    a projection's rows.
   --  @param Fold A projection's bias added in its product's own store
   --    rather than by a dispatch of its own, where the source is the
   --    plain product just named, nothing reads that product alone and
   --    nothing is folded into it yet: the product binds the bias where a
   --    folded join's residual goes, which for one position is the bias
   --    row for row. The step is still counted, and names the product's
   --    answer biased. A run of more than one position, or on a device
   --    whose storage alignment the bias does not keep, refuses the
   --    sequence; the caller names it again without.
   --  @param Multiply A projection's weight that multiplies each answer
   --    rather than adding to it: Gemma4's scale on its residual, and its
   --    embedding a layer on the gate that reads it.
   --  @param Per_Member With Multiply, a projection's weight that holds a
   --    slice of Each for every position rather than one for all of them;
   --    Experts is then how many positions, which the run's must be.
   --  @param Fresh A projection's weight that changes every run, read out
   --    of Base when the run is recorded and carried beside the angle
   --    tables rather than kept: nothing is acquired or given back for it,
   --    so it leaves the run as free of waiting as a step without one.
   --    Key is then null.
   procedure Add_Bias
     (Steps       : in out Sequence;
      Base        : System.Address;
      Span        : Model_Runner.Bytes.Byte_Count;
      At_Byte     : Model_Runner.Bytes.Byte_Count;
      Experts     : Natural;
      Each        : Natural;
      Source_Step : Positive;
      Route_Step  : Natural;
      Added       : out Boolean;
      Key         : System.Address := System.Null_Address;
      Kept        : Boolean := True;
      Members     : Member_List := [others => 0];
      Count       : Natural := 0;
      Source_At     : Natural := 0;
      Source_Stride : Natural := 0;
      Cap           : Model_Runner.Numerics.Real := 0.0;
      Fold          : Boolean := False;
      Multiply      : Boolean := False;
      Per_Member    : Boolean := False;
      Fresh         : Boolean := False);

   --  What an RWKV6 step does: see Add_Rwkv.
   --  @enum Shift Mix each stream with its preceding position and optional low-rank adjustment.
   --  @enum Decay Compute the nested-exponential decay from its bias and low-rank map.
   --  @enum Tanh Apply the hyperbolic tangent elementwise.
   --  @enum Squared_Relu Square each rectified positive input.
   --  @enum Finish Combine the residual with the gated value arm and apply the configured scale.
   --  @enum Save Save final position rows into their recurrent state slots and fence prior readers.
   type Rwkv_Mode is (Shift, Decay, Tanh, Squared_Relu, Finish, Save);

   --  An RWKV6 step's shape. Offsets into the pack are in elements; the
   --  state offsets are in elements of the state buffer.
   --  @field C_Step Value arm used by Finish; B_Step supplies its logistic gate.
   type Rwkv_Shape is record
      --  What the step does.
      Mode      : Rwkv_Mode := Shift;
      --  Elements a position of the step read holds, and of every other
      --  step it reads but the low-rank one.
      Width     : Natural := 0;
      --  Streams a shift writes, each Width a position.
      Streams   : Natural := 1;
      --  The low rank a shift or decay maps from, or nought for none.
      Low       : Natural := 0;
      --  The step holding the low-rank rows: Streams stretches of Low a
      --  position for a shift, one for a decay.
      Low_Step  : Natural := 0;
      --  Where a shift's mix lies in the pack, Streams by Width.
      Lerp_At   : Natural := 0;
      --  Where the low-rank map lies, a row of Low an output element.
      Map_At    : Natural := 0;
      --  Where a decay's bias lies.
      Bias_At   : Natural := 0;
      --  The finish's logistic arm and its value arm; the save's second
      --  row.
      B_Step    : Natural := 0;
      C_Step    : Natural := 0;
      --  The state slot a shift reads its first position's row before
      --  from, and the one a save writes the step read's last row into.
      State_At  : Natural := 0;
      --  The slot a save writes B's last row into.
      State_Two : Natural := 0;
      --  What the finish multiplies by: one, or a half where the model
      --  rescales.
      Scale     : Model_Runner.Numerics.Real := 1.0;
   end record;

   --  Name one of the small steps of an RWKV6 block, which go around its
   --  products so the block is one submission.
   --
   --  Shift writes Streams rows of Width a position: stream s of channel c
   --  is the position moved toward the one before it -- the batch's first
   --  toward the row in the state slot -- by the stream's mix in the pack,
   --  plus, with a low rank, the stream's map of its stretch of the
   --  low-rank step's row. Decay writes exp (-exp (bias + map . low)) a
   --  channel. Tanh and Squared_Relu are elementwise on the step read.
   --  Finish writes (read + logistic (B) * C) * Scale. Save writes the
   --  last position's rows of the step read and of B into the two state
   --  slots, and fences everything before it, since it overwrites what the
   --  shifts read.
   --
   --  @param Steps Sequence to add to.
   --  @param Base First byte of the layer's pack of small tables, the
   --    weight every RWKV step binds.
   --  @param Span Bytes the pack holds.
   --  @param Shape What the step does and where it reads.
   --  @param Added False when the sequence is full, when the shape does
   --    not hold together, or when a step named is not there or not of
   --    the width it should be.
   --  @param From_Step The step read, or zero for the one before.
   --  @param Key Identifies the pack so the device may keep it.
   --  @param Kept False when nothing on the host reads this step's answer.
   procedure Add_Rwkv
     (Steps     : in out Sequence;
      Base      : System.Address;
      Span      : Model_Runner.Bytes.Byte_Count;
      Shape     : Rwkv_Shape;
      Added     : out Boolean;
      From_Step : Natural := 0;
      Key       : System.Address := System.Null_Address;
      Kept      : Boolean := True);

   --  The shape of RWKV6's linear attention over a batch.
   --  @field Head Elements in each attention head.
   --  @field V_Step Step holding value rows.
   --  @field W_Step Step holding decay rows.
   --  @field G_Step Step holding gate rows.
   --  @field Gain_At Element offset of normalization gain in the layer pack.
   --  @field Shift_At Element offset of normalization shift in the layer pack.
   type Wkv_Shape is record
      --  Heads, and the width of each, which the kernel takes as 64.
      Heads    : Natural := 0;
      Head     : Natural := 0;
      --  The key, value, decay and gate steps, each Heads by Head a
      --  position.
      K_Step   : Natural := 0;
      V_Step   : Natural := 0;
      W_Step   : Natural := 0;
      G_Step   : Natural := 0;
      --  Where the bonus, the normalization's gain and its shift lie in
      --  the pack.
      U_At     : Natural := 0;
      Gain_At  : Natural := 0;
      Shift_At : Natural := 0;
      --  Where the layer's state lies in the state buffer.
      State_At : Natural := 0;
      --  The floor under a head's variance.
      Floor    : Model_Runner.Numerics.Real := 0.0;
   end record;

   --  The width of a head the linear-attention kernel takes.
   Wkv_Head : constant := 64;

   --  Name RWKV6's linear attention: the receptance read from the step
   --  named, the key, value, decay and gate from the steps the shape names,
   --  the state from and back into the state buffer, a head a workgroup
   --  over the positions in order; each answer normalized a head, scaled
   --  and shifted, and gated through the logistic-weighted unit.
   --
   --  @param Steps Sequence to add to.
   --  @param Base First byte of the layer's pack.
   --  @param Span Bytes the pack holds.
   --  @param Shape The heads, the steps read and the offsets.
   --  @param Added False when the sequence is full, when a head is not
   --    Wkv_Head wide, or when a step named is not there or not as wide
   --    as the heads.
   --  @param From_Step The receptance's step, or zero for the one before.
   --  @param Key Identifies the pack so the device may keep it.
   --  @param Kept False when nothing on the host reads this step's answer.
   procedure Add_Wkv
     (Steps     : in out Sequence;
      Base      : System.Address;
      Span      : Model_Runner.Bytes.Byte_Count;
      Shape     : Wkv_Shape;
      Added     : out Boolean;
      From_Step : Natural := 0;
      Key       : System.Address := System.Null_Address;
      Kept      : Boolean := True);

   --  Whether the engine has the RWKV6 kernels: a device that would not
   --  build them has no RWKV block to run.
   --
   --  @param Item The engine.
   --  @return True where Add_Rwkv's and Add_Wkv's steps can run.
   function Runs_Rwkv (Item : Engine) return Boolean;

   --  What a Mamba2 step does: see Add_Mamba2.
   --  @enum Conv Convolve and activate the projected input using retained preceding positions.
   --  @enum Save Save preceding convolution inputs into recurrent memory and fence prior readers.
   --  @enum Scan Evaluate the state-space recurrence over the batch.
   --  @enum Gate Gate and normalize the scan result.
   --  @enum Dbc_Norm Normalize Mamba 1 time-step, B and C projection rows.
   type Mamba2_Mode is (Conv, Save, Scan, Gate, Dbc_Norm);

   --  A Mamba2 step's shape. Offsets into the pack are in elements; the
   --  state offsets are in elements of the state buffer.
   --  @field DXBC Width of the projected block supplied to the causal convolution.
   --  @field In_Out Total in-projection row width including the gate.
   --  @field Head Channels per state-space head.
   --  @field State State elements per channel.
   --  @field Groups Groups sharing B, C and normalization parameters.
   --  @field Dt_Step Step holding time-step projection rows.
   --  @field Bias_At Element offset of convolution bias in the pack.
   --  @field Dt_At Element offset of time-step bias in the pack.
   --  @field A_At Element offset of transition parameters in the pack.
   --  @field D_At Element offset of direct-path parameters in the pack.
   --  @field Gain_At Element offset of normalization gain in the pack.
   --  @field State_At Element offset of the recurrence state within the state buffer.
   --  @field Rank Rank of the Mamba 1 time-step projection.
   type Mamba2_Shape is record
      --  What the step does.
      Mode      : Mamba2_Mode := Conv;
      --  The inner width, the block past the gate -- x, B and C -- that
      --  is convolved, and the in-projection's row: z, then that block.
      Inner     : Natural := 0;
      DXBC      : Natural := 0;
      In_Out    : Natural := 0;
      --  Positions the convolution reaches over, this one included.
      Taps      : Natural := 0;
      --  The heads, each Head channels, the state a channel, and the
      --  groups B, C and the normalization are taken in.
      Heads     : Natural := 0;
      Head      : Natural := 0;
      State     : Natural := 0;
      Groups    : Natural := 1;
      --  The in-projection's step, and dt's, a number a head.
      XZ_Step   : Natural := 0;
      Dt_Step   : Natural := 0;
      --  Where the taps, their biases, dt's bias, A, D and the gain lie
      --  in the pack.
      Conv_At   : Natural := 0;
      Bias_At   : Natural := 0;
      Dt_At     : Natural := 0;
      A_At      : Natural := 0;
      D_At      : Natural := 0;
      Gain_At   : Natural := 0;
      --  Where the convolution's memory and the state lie in the state
      --  buffer.
      Memory_At : Natural := 0;
      State_At  : Natural := 0;
      --  The normalization's floor.
      Epsilon   : Model_Runner.Numerics.Real := 0.0;

      --  Which Mamba: 2, as above, or 1 -- whose in-projection is x then
      --  z, whose convolved block is x alone (DXBC the inner width, In_Out
      --  twice it), whose x-projection gives dt's rank and then B and C,
      --  whose dt is its own up-projection a channel, and whose transition
      --  is a channel's and a state's own, A Inner by State in the pack.
      Version   : Positive := 2;
      --  Where the convolved block begins in the in-projection's row.
      X_At      : Natural := 0;
      --  Mamba 1: the x-projection's step, Rank + 2 * State a position,
      --  and dt's rank.
      Dbc_Step  : Natural := 0;
      Rank      : Natural := 0;
   end record;

   --  The most states a channel the Mamba 1 scan holds.
   Mamba_Most_State : constant := 64;

   --  The head width and the state the scan kernel takes.
   Mamba2_Head  : constant := 64;
   --  State elements per channel accepted by the Mamba2 scan kernel.
   Mamba2_State : constant := 128;

   --  Name one step of a Mamba2 mixer, which go around its two products
   --  so the mixer is one submission.
   --
   --  Conv reads the in-projection's rows and writes DXBC a position: the
   --  block convolved over the last Taps positions -- the ones before the
   --  batch from the memory -- biased and through the logistic-weighted
   --  unit. Save writes the last Taps - 1 positions' inputs into the
   --  memory, and fences everything before it. Scan reads the convolved
   --  rows and dt and writes Inner a position, a head a workgroup with the
   --  state in registers, Head and State as the kernel takes them. Gate
   --  reads the scan's rows and z and writes them gated and normalized a
   --  group. Dbc_Norm, Mamba 1's only, reads the x-projection's rows and
   --  writes them with dt's rank, B and C each normalized by its own gain,
   --  the three gains one after another at Gain_At, as Jamba asks.
   --
   --  @param Steps Sequence to add to.
   --  @param Base First byte of the layer's pack.
   --  @param Span Bytes the pack holds.
   --  @param Shape What the step does and where it reads.
   --  @param Added False when the sequence is full, when the shape does
   --    not hold together, or when a step named is not there or not as
   --    wide as it should be.
   --  @param From_Step The step read, or zero for the one before: the
   --    in-projection for Conv and Save, the convolution for Scan, the
   --    scan for Gate.
   --  @param Key Identifies the pack so the device may keep it.
   --  @param Kept False when nothing on the host reads this step's answer.
   procedure Add_Mamba2
     (Steps     : in out Sequence;
      Base      : System.Address;
      Span      : Model_Runner.Bytes.Byte_Count;
      Shape     : Mamba2_Shape;
      Added     : out Boolean;
      From_Step : Natural := 0;
      Key       : System.Address := System.Null_Address;
      Kept      : Boolean := True);

   --  Whether the engine has the Mamba2 kernels.
   --
   --  @param Item The engine.
   --  @return True where Add_Mamba2's steps can run.
   function Runs_Mamba2 (Item : Engine) return Boolean;

   --  Whether the engine has the Mamba 1 scan beside the Mamba2 kernels.
   --
   --  @param Item The engine.
   --  @return True where Add_Mamba2's steps of version 1 can run.
   function Runs_Mamba (Item : Engine) return Boolean;

   --  What a Qwen4 hyper-connection step does: see Add_Qwen4.
   --  @enum Stream_Norm Normalize each residual stream with its gain.
   --  @enum Lower Project the mixer down and prepare its low-rank gates.
   --  @enum Average Form a gated average of the residual streams.
   --  @enum Combine Inject a block result into the residual streams.
   --  @enum Index_Keys Normalize and retain lightning-indexer keys.
   --  @enum Index_Queries Normalize lightning-indexer queries.
   --  @enum Index_Scores Score pooled keys for sparse attention.
   --  @enum Index_Select Select the highest-scoring visible pools.
   --  @enum Sparse_Attend Attend over the selected key/value pools.
   --  @enum Hash_Load Load gathered n-gram hash-embedding rows.
   --  @enum Hash_Gate Apply hash-embedding gates.
   --  @enum Hash_Conv Apply the dilated hash-embedding convolution.
   type Qwen4_Mode is
     (Stream_Norm, Lower, Average, Combine,
      Index_Keys, Index_Queries, Index_Scores, Index_Select, Sparse_Attend,
      Hash_Load, Hash_Gate, Hash_Conv);

   --  A Qwen4 hyper-connection step's shape (docs/qwen4exp-forward-spec.md
   --  section 2): the residual is Streams streams of Width a position.
   --  @field Mode Operation represented by this sequence step.
   --  @field Width Width of one residual stream.
   --  @field Streams Number of residual streams.
   --  @field Down_Rows Rows produced by the mixer's down projection.
   --  @field Inject_Step Sequence step containing the mixer's injections.
   --  @field Epsilon Normalization floor.
   --  @field Index_At Offset of raw indexer keys in the state room.
   --  @field Pools_At Offset of pooled indexer keys in the state room.
   --  @field Turn_At Offset of the rotation table in the state room.
   --  @field Turn_Base First position represented by the rotation table.
   --  @field Pairs Rotation pairs represented per position.
   --  @field Pool Positions combined in an attention pool.
   --  @field Halve Whether retained indexer keys use half precision.
   --  @field Heads Indexer or attention heads used by this operation.
   --  @field Group Query heads served by each key head.
   --  @field Top Pools selected per position.
   --  @field Visible Most pools visible to a position in the batch.
   --  @field V_Base Layer value-cache base in elements.
   --  @field KV_Width Cached key/value row width.
   --  @field Dilation Hash-convolution dilation.
   --  @field Taps Number of hash-convolution taps.
   --  @field Gates_At State-room offset of hash gates.
   --  @field History_At State-room offset of input hash-convolution history.
   --  @field History_Into State-room offset of output hash-convolution history.
   type Qwen4_Shape is record
      Mode      : Qwen4_Mode := Stream_Norm;
      Width     : Natural := 0;
      Streams   : Natural := 0;

      --  The mixer's low rank, and the rows its projection down makes a
      --  position: the low rank and an injection a stream.
      Rank      : Natural := 0;
      Down_Rows : Natural := 0;

      --  The other steps read: the normalized streams an average gates,
      --  or the block's answer a combine adds; and the projection down
      --  whose injections a combine weighs by.
      Other_Step  : Natural := 0;
      Inject_Step : Natural := 0;

      --  What a lowering, an average or an injection is scaled by (one
      --  over the streams), and the norm's floor.
      Scale     : Model_Runner.Numerics.Real := 1.0;
      Epsilon   : Model_Runner.Numerics.Real := 0.0;

      --  Where the norm's gain lies in the pack, Streams times Width.
      Gain_At   : Natural := 0;

      --  The selective attention's and the hash embedding's (the modes
      --  from Index_Keys on; see Add_Qwen4): the batch's first position;
      --  where the indexer's raw keys (Width a position) and pooled keys
      --  (Width a pool) lie in the state room; where the rotation's table
      --  lies there (a cosine and a sine a pair a position, binary64 as
      --  two binary32 words each) and the first position it holds, and
      --  its pairs; the pool; whether the indexer's keys are kept as
      --  halves; the indexer's heads or the attention's, the query heads
      --  a key head serves, the pools a position picks, the most visible
      --  pools of a position of the batch.
      Position   : Natural := 0;
      Index_At   : Natural := 0;
      Pools_At   : Natural := 0;
      Turn_At    : Natural := 0;
      Turn_Base  : Natural := 0;
      Pairs      : Natural := 0;
      Pool       : Natural := 0;
      Halve      : Boolean := False;
      Heads      : Natural := 0;
      Group      : Natural := 0;
      Top        : Natural := 0;
      Visible    : Natural := 0;

      --  A third step read: the picks the sparse attention reads, or the
      --  hash embedding's values.
      Extra_Step : Natural := 0;

      --  The sparse attention's cache: where the layer's keys and values
      --  begin, in elements, and a position's row.
      K_Base     : Natural := 0;
      V_Base     : Natural := 0;
      KV_Width   : Natural := 0;

      --  The hash embedding's convolution: the positions of history it
      --  keeps, its dilation and taps; where its gates go a position, and
      --  where the history is read from and the next written, in the
      --  state room.
      Kept_Rows  : Natural := 0;
      Dilation   : Natural := 0;
      Taps       : Natural := 0;
      Gates_At   : Natural := 0;
      History_At : Natural := 0;
      History_Into : Natural := 0;
   end record;

   --  Name one of the steps of a Qwen4 layer around its products, so that
   --  the layer is one submission with the residual streams on the device.
   --
   --  Stream_Norm reads the residual (Streams times Width a position) and
   --  writes each stream scaled to unit root mean square and by its own
   --  stretch of the gain. Lower reads the projection down (Down_Rows a
   --  position) and writes its first Rank scaled by Scale through the
   --  logistic-weighted unit. Average reads the projection up (Streams
   --  times Width) and the normalized streams in Other_Step, and writes
   --  Width a position: the streams gated by the logistic of the
   --  projection up, summed and scaled. Combine reads the residual and
   --  writes it with the block's answer in Other_Step (Width a position)
   --  added to each stream, weighted by twice the logistic of the stream's
   --  injection -- row Rank + stream of Inject_Step, scaled.
   --
   --  The selective attention's (spec section 4.4), Width the indexer's:
   --  Index_Keys reads the indexer's key projection and writes each
   --  position's raw key into the state room (and as its answer), a half
   --  where Halve, and the pooled key of every pool the batch completes
   --  -- the mean of its members, normalized by the pack's gain, turned to
   --  its first position, a half where Halve. Index_Queries reads the
   --  query projection (Heads of Width) and writes each head normalized
   --  and turned. Index_Scores reads those and writes Visible scores a
   --  position, a pool's the rectified products with each head summed and
   --  scaled. Index_Select reads the scores and writes the Top best pools
   --  of each position that sees more than Top, in ascending order, ties
   --  at the edge to the earlier pool, as words. Sparse_Attend reads the
   --  turned queries (Heads of Width) and the picks (Extra_Step) and
   --  writes each head's blend over the cache: the picked pools' members
   --  and the position's own unfinished pool, or every position up to it
   --  where it picks nothing.
   --
   --  The hash embedding's (spec section 6), Width the model's: Hash_Load
   --  writes the gathered rows the host put in the state room at
   --  Index_At, Width a position. Hash_Gate reads the residual, the key
   --  projection (Other_Step) and the value projection (Extra_Step), and
   --  writes each stream's gated value normalized and held to a half, its
   --  gate into the state room at Gates_At. Hash_Conv reads the residual
   --  and adds each stream's gated value and the convolution of the
   --  normalized ones (Other_Step) with the history read at History_At,
   --  and writes the history the batch leaves at History_Into. The pack
   --  holds the key's gain, the query's, the convolution's, then the taps.
   --
   --  @param Steps Sequence to add to.
   --  @param Base First byte of the layer's pack of gains, which every
   --    step binds; at least one value.
   --  @param Span Bytes the pack holds.
   --  @param Shape What the step does and where it reads.
   --  @param Added False when the sequence is full, when the shape does
   --    not hold together, or when a step named is not there or not of
   --    the width it should be.
   --  @param From_Step The step read, or zero for the one before.
   --  @param From_Activation True to read the caller's activation -- the
   --    residual carried in -- rather than a step; From_Step goes unread.
   --  @param Key Identifies the pack so the device may keep it.
   --  @param Kept False when nothing on the host reads this step's answer.
   procedure Add_Qwen4
     (Steps     : in out Sequence;
      Base      : System.Address;
      Span      : Model_Runner.Bytes.Byte_Count;
      Shape     : Qwen4_Shape;
      Added     : out Boolean;
      From_Step : Natural := 0;
      From_Activation : Boolean := False;
      Key       : System.Address := System.Null_Address;
      Kept      : Boolean := True);

   --  Whether the engine has the Qwen4 kernel.
   --
   --  @param Item The engine.
   --  @return True where Add_Qwen4's steps can run.
   function Runs_Qwen4 (Item : Engine) return Boolean;

   --  Whether the engine has the Qwen4 selection's kernel too (the modes
   --  Index_Scores, Index_Select and Sparse_Attend).
   --
   --  @param Item The engine.
   --  @return True where those steps can run.
   function Runs_Qwen4_Select (Item : Engine) return Boolean;

   --  The eight numbers an assembling step is shaped by: A's stretch
   --  width, offset in a head, head stride and position stride, then B's.
   type Assemble_Shape is array (1 .. 8) of Natural;

   --  Add a step that writes Heads heads a position, each A's stretch then
   --  B's, read from the steps A_Step and B_Step where they lie: what
   --  DeepSeek's latent attention needs to lay its queries, keys and values
   --  out as heads with the rotated slice first. A stretch's head stride
   --  of nought is one every head shares.
   --
   --  @param Steps Sequence to append to.
   --  @param Heads Heads a position.
   --  @param A_Step The step A's stretches are read from.
   --  @param B_Step The step B's stretches are read from.
   --  @param Shape A's and B's stretch width, offset, head stride and
   --    position stride, in that order.
   --  @param Added False when the sequence or the shape will not take it.
   --  @param Kept Whether the host reads the assembled heads back.
   procedure Add_Assemble
     (Steps  : in out Sequence;
      Heads  : Natural;
      A_Step : Natural;
      B_Step : Natural;
      Shape  : Assemble_Shape;
      Added  : out Boolean;
      Kept   : Boolean := True);

   --  Name a step that picks every other stretch of a row.
   --
   --  The hybrid architecture projects each head's queries and a gate for
   --  the head in one tensor, the queries and then the gate, head after
   --  head; the host takes the row apart before anything reads it. This
   --  is that taking apart, on the device: the step reads a row of Among
   --  stretches a group, each Each wide, and writes the Which'th of every
   --  group one after another, a row of Rows -- one call for the queries
   --  and one for the gates.
   --
   --  @param Steps Sequence to add to.
   --  @param Rows Elements a position holds on the way out.
   --  @param Each Elements one stretch holds; Rows is a whole number of
   --    them.
   --  @param Which Which stretch of each group to take, from nought.
   --  @param Among How many stretches a group holds on the way in.
   --  @param Added False when the sequence is full, when the shape does
   --    not hold together, or when the step named does not hold Rows
   --    times Of elements a position.
   --  @param From_Step Step whose result to read, or zero for the step
   --    before this one.
   --  @param Kept False when nothing on the host reads this step's answer.
   procedure Add_Pick
     (Steps     : in out Sequence;
      Rows      : Natural;
      Each      : Natural;
      Which     : Natural;
      Among     : Positive;
      Added     : out Boolean;
      From_Step : Natural := 0;
      Kept      : Boolean := True);

   --  What a convolving step and a rule step are told about the linear
   --  layer they are part of, beyond the step's own rows and columns.
   --  @field Head Width of one recurrent state head.
   --  @field Unit_Blocks Number of convolution output blocks normalized to unit length.
   --  @field Value_Heads Number of value heads.
   --  @field Key_Width Elements occupied by query or key heads in one mixed row.
   --  @field Every Element stride between successive slots of the session ring.
   --  @field Runs Number of session runs described by the state-buffer run table.
   --  @field Alpha_Step Step holding the delta-rule alpha rows.
   --  @field Beta_Step Step holding the delta-rule beta rows.
   --  @field Epsilon Stabilizer under the mean square used by normalization.
   type Linear_Shape is record
      --  Elements a mixed row holds, and the state's width, which is a
      --  block of the row and a head of the state.
      Mix        : Natural := 0;
      Head       : Natural := 0;

      --  The convolution's taps, and the blocks scaled to unit length.
      Taps       : Natural := 0;
      Unit_Blocks : Natural := 0;

      --  The key heads and the value heads, and the elements the queries
      --  or the keys take in a row.
      Key_Heads   : Natural := 0;
      Value_Heads : Natural := 0;
      Key_Width   : Natural := 0;

      --  The ring: where the layer's memory or state begins within a
      --  slot, and how many elements a slot holds, in elements of the
      --  state buffer.
      Region_At  : Natural := 0;
      Every      : Natural := 0;

      --  Where the layer's records lie within a slot: three rows a head,
      --  past every state, that a check leaves for the positions it does
      --  not write a state for (rule_held.comp).
      Record_At  : Natural := 0;

      --  The runs of the batch, each one session's: where the table
      --  begins in the state buffer, in elements, and how many runs it
      --  names. Five words a run, as the bits of floats: where the
      --  session's ring begins, the position the run starts at, how
      --  many rows it has, which row of the batch is its first, and how
      --  many slots the ring has. A batch is one run; a round of
      --  sessions is one a member.
      Table_At   : Natural := 0;
      Runs       : Positive := 1;

      --  The rule's other rows, named as steps: the gate, the alphas
      --  and the betas.
      Z_Step     : Natural := 0;
      Alpha_Step : Natural := 0;
      Beta_Step  : Natural := 0;

      --  The scale on the rule's answer and the stabilizer under its
      --  mean square, which is the unit length's floor for the front.
      Scale      : Model_Runner.Numerics.Real := 0.0;
      Epsilon    : Model_Runner.Numerics.Real := 0.0;

      --  LFM3's gated convolution: the row is B, C and x, B times x is
      --  convolved and remembered, C times that is the answer, a third
      --  of the row wide, and the taps are a channel's run (conv.comp).
      Gated      : Boolean := False;

      --  Qwen4's rule: the answer gated by the logistic of z alone rather
      --  than by the logistic-weighted unit of it (rule.comp).
      Sigmoid_Gate : Boolean := False;
   end record;

   --  The channels a convolution takes of a mixed row: the row, or a
   --  third of it gated.
   --
   --  @param Shape The layer's geometry.
   --  @return The channels convolved, which is the step's answer's width.
   function Conv_Width (Shape : Linear_Shape) return Natural
   is (if Shape.Gated then Shape.Mix / 3 else Shape.Mix);

   --  Name the front of a hybrid's linear layer: the causal convolution
   --  over each position and the ones remembered, the unit, and the
   --  query and key heads to unit length.
   --
   --  The step reads the mixed rows of the step it names, the taps as a
   --  weight the device keeps -- Taps rows of Mix, the oldest tap first,
   --  named in Base, Span and At_Byte -- and the memory of Taps - 1 rows
   --  the layer left in the slot of the state buffer the ring says, and
   --  writes the convolved rows as its answer and each position's memory
   --  into the slot the position after it reads. The ring's arithmetic
   --  is the host's: a run's ring is slots of Every elements from the
   --  base the table names, a position's slot being the position modulo
   --  the slots, the memory of this layer at Region_At within one.
   --
   --  @param Steps Sequence to add to.
   --  @param Base First byte of the storage the taps lie in.
   --  @param Span Bytes that storage holds.
   --  @param At_Byte Where in that storage the taps begin.
   --  @param Shape The layer's geometry and the ring.
   --  @param Added False when the sequence is full, when the shape does
   --    not hold together, or when the step named does not hold Mix
   --    elements a position.
   --  @param From_Step Step whose rows to convolve, or zero for the step
   --    before this one.
   --  @param Key Identifies the taps so the device may keep them.
   --  @param Kept False when nothing on the host reads this step's answer.
   procedure Add_Conv
     (Steps     : in out Sequence;
      Base      : System.Address;
      Span      : Model_Runner.Bytes.Byte_Count;
      At_Byte   : Model_Runner.Bytes.Byte_Count;
      Shape     : Linear_Shape;
      Added     : out Boolean;
      From_Step : Natural := 0;
      Key       : System.Address := System.Null_Address;
      Kept      : Boolean := True);

   --  Name the gated delta rule of a hybrid's linear layer, a value head
   --  at a time over the batch in order.
   --
   --  The step reads the convolved rows of the step it names, the gate,
   --  alpha and beta rows of the steps Shape names, the weight the
   --  device keeps -- A_log a value head, dt's bias a value head, then
   --  the gain a column, in Base, Span and At_Byte -- and the state of
   --  every value head in the slot of the state buffer the ring says; it
   --  writes each position's answer, Value_Heads heads of Head, and the
   --  states the ring keeps -- a run's last Slots positions', each into
   --  the slot the position after it reads. The run goes in chunks of
   --  sixteen positions unrolled from the state each began with, as the
   --  host's rule goes: the same numbers, associated as its triangles
   --  are.
   --
   --  @param Steps Sequence to add to.
   --  @param Base First byte of the storage the weight lies in.
   --  @param Span Bytes that storage holds.
   --  @param At_Byte Where in that storage the weight begins.
   --  @param Shape The layer's geometry, the ring and the other rows.
   --  @param Added False when the sequence is full, when the shape does
   --    not hold together, or when a step named holds the wrong rows.
   --  @param From_Step Step whose rows the rule reads, or zero for the
   --    step before this one.
   --  @param Key Identifies the weight so the device may keep it.
   --  @param Kept False when nothing on the host reads this step's answer.
   procedure Add_Rule
     (Steps     : in out Sequence;
      Base      : System.Address;
      Span      : Model_Runner.Bytes.Byte_Count;
      At_Byte   : Model_Runner.Bytes.Byte_Count;
      Shape     : Linear_Shape;
      Added     : out Boolean;
      From_Step : Natural := 0;
      Key       : System.Address := System.Null_Address;
      Kept      : Boolean := True);

   --  Name one product that reads what the product before it produced.
   --
   --  This is the point of a sequence rather than a convenience on top of it.
   --  Products of the same activation save submissions because they may all
   --  go at once; a chained product saves something different and larger --
   --  what it reads never leaves the device. Without chaining, the only way
   --  to feed one product's result to the next is to bring it back, hand it
   --  to the caller, and send it again.
   --
   --  A barrier stands between a chained product and the one before it,
   --  because the second reads what the first wrote. Products that are not
   --  chained have no barrier between them and do not need one.
   --
   --  The activation this reads is the previous product's whole result, so
   --  its column count must be that product's row count. A sequence whose
   --  first product is chained has nothing to chain to and is refused.
   --
   --  @param Steps Sequence to add to.
   --  @param Base First byte of the storage the matrix lies in.
   --  @param Span Bytes that storage holds.
   --  @param At_Byte Where in that storage the matrix begins.
   --  @param Packing How each row is packed.
   --  @param Rows Number of rows.
   --  @param Columns Number of columns, which must be the previous
   --    product's row count.
   --  @param Added False when the sequence is full, when there is nothing to
   --    chain to, or when the widths do not meet.
   --  @param Key Identifies the matrix so the device may keep it.
   --  @param Kept False when nothing on the host reads this step's answer,
   --    which saves Run the copy back and leaves it where the step after it
   --    will read it.
   --  @param From_Step Which step's result to read, counting from one, or
   --    zero for the step immediately before this one. A layer's
   --    feed-forward reads the normalization twice, and its second arm is
   --    not the step before it.
   --  @param Rounded Whether a binary32 matrix may go to the prompt tile,
   --    rounded once to the half it holds as every other format's weights
   --    are. Off, binary32 keeps binary32 -- what a model stored that way
   --    asks; on, for a small table feeding a unit where the rounding is
   --    below what the unit lets through, and the row kernel at a batch is
   --    the slow part of the layer.
   --  @param Region_Rows Rows of the region the matrix is uploaded as part
   --    of, from At_Byte -- a gate and up shared with a gated pair, see
   --    Pair_Rows -- or nought for the matrix alone.
   --  @param Region_At Bytes into that region where this matrix's rows
   --    begin.
   --  @param Streamed Whether the matrix is uploaded for this run alone,
   --    into a buffer kept back for the next of its size, rather than kept
   --    -- as an expert stack is where the device does not hold the
   --    experts: nothing resident is given back to make room for it.
   --  @param Exact True keeps the product off the tile kernel, as
   --    Add_Product's does: its activations read in binary32, for an
   --    activation no normalization holds within half precision's range.
   --  @param Reference_Integer Preserve reference packing and native integer lane order when chained.
   procedure Add_Chained_Product
     (Steps     : in out Sequence;
      Base      : System.Address;
      Span      : Model_Runner.Bytes.Byte_Count;
      At_Byte   : Model_Runner.Bytes.Byte_Count;
      Packing   : Weight_Packing;
      Rows      : Natural;
      Columns   : Natural;
      Added     : out Boolean;
      Key       : System.Address := System.Null_Address;
      Kept      : Boolean := True;
      From_Step : Natural := 0;
      Rounded   : Boolean := False;
      Region_Rows : Natural := 0;
      Region_At   : Natural := 0;
      Streamed    : Boolean := False;
      Exact       : Boolean := False;
      Reference_Integer : Boolean := False);

   --  Name a step that combines the two results before it.
   --
   --  The middle of a gated feed-forward: a unit on the first arm, multiplied
   --  elementwise by the second. On its own this is nothing -- a few thousand
   --  multiplications beside matrix products of millions -- and it is here for
   --  what it lets stand around it. With the combining on the device, the
   --  projection that reads the combined value can be chained to it, so a
   --  gated block's three matrices reach the device in one submission rather
   --  than two, and neither arm ever comes back.
   --
   --  The two steps before this must have the same row count, since they are
   --  combined elementwise. A sequence with fewer than two steps behind it
   --  has nothing to combine and is refused.
   --
   --  @param Steps Sequence to add to.
   --  @param Unit Which unit to apply to the first arm: zero for the
   --    sigmoid-weighted one, one for the Gaussian one in its tanh form,
   --    three for the clamped gate that reaches the second arm too -- the
   --    first held at Limit and passed through the logistic at a slope of
   --    Alpha, the second held at the limit either side and raised by one,
   --    the two multiplied. Four and five are the first two alone, on the
   --    one step before this and multiplied by nothing, which is the
   --    feed-forward of an architecture without a gate; one step behind
   --    is enough for those. Six is the logistic of the first arm
   --    multiplied by the second, elementwise: the gate beside each head
   --    that the hybrid architecture puts on what attention produced.
   --    Seven is the first arm scaled by the logistic of one number a
   --    position, read from a second arm that holds one element a
   --    position: a hybrid mixture's shared expert, by its own router's
   --    score. Eight is the two arms multiplied, nothing applied; nine the
   --    quick Gaussian unit alone, x times the logistic of 1.702 x, as four
   --    and five are alone; ten the Gaussian unit alone in its error
   --    function form, as Whisper states it.
   --  @param Added False when the sequence is full, when there are not two
   --    steps to combine, or when their rows do not match.
   --  @param Kept False when nothing on the host reads this step's answer,
   --    which saves Run the copy back and leaves it where the step after it
   --    will read it.
   --  @param Alpha The clamped gate's slope; unread by the other units.
   --  @param Limit The clamped gate's limit; unread by the other units.
   --  @param From_Step The first arm, named, or zero for the step two
   --    before this one -- the one before, for a unit alone.
   --  @param Other_Step The second arm, named, or zero for the step
   --    before this one. Both named or neither.
   --  Unit14 is reference SiTU with positive gate/up softcaps in Alpha/Limit.
   --  Unit15 is an ordered weighted merge: Other + Alpha*First; positive Limit starts from zero.
   --  @param Payload Caller activation offset of per-token shares for reference unit19.
   --  @param Payload_Elements Share count, equal to execution token count for unit19.
   procedure Add_Combination
     (Steps : in out Sequence;
      Unit  : Natural;
      Added : out Boolean;
      Kept  : Boolean := True;
      Alpha : Model_Runner.Numerics.Real := 0.0;
      Limit : Model_Runner.Numerics.Real := 0.0;
      From_Step  : Natural := 0;
      Other_Step : Natural := 0;
      Payload : Natural := 0; Payload_Elements : Natural := 0);

   --  Name a residual join for a sequence to perform.
   --
   --  The same two arms in and one out that a combination has, adding them
   --  rather than putting a unit on the first: a layer joins twice and each
   --  of those is what the host used to do between one submission and the
   --  next. One arm is a step's result and the other is the residual, which
   --  travels beside the activation the caller supplies rather than in a
   --  buffer of its own.
   --
   --  @param Steps Sequence to add to.
   --  @param From_Step Step whose result is the second arm, or zero for the
   --    step before this one.
   --  @param From_Vector Where the residual begins in the caller's
   --    activation, in elements, when Residual_Step is zero.
   --  @param Residual_Step Step whose result is the residual, or zero to
   --    take it from the caller's activation.
   --  @param Added False when the sequence is full or there is nothing to
   --    join.
   --  @param Kept False when nothing on the host reads this step's answer.
   --  @param Bias_Too Where the arm is a bias already folded into the
   --    product before it, fold the join there too: the product's store
   --    adds the bias and the residual both, one dispatch where there were
   --    two. Only a half-precision product of one position on the wave
   --    kernel adds both; any other is refused when the sequence runs, so
   --    a caller asks it only of such a product.
   --  @param Unit Two adds the arms. Eleven multiplies the caller's arm
   --    by the other arm's logistic using the native binary32 polynomial.
   --    Twelve applies native gain/forget controls to value/message payloads;
   --    thirteen applies a causal short convolution using tap/history payloads.
   --    Fourteen applies reference SiTU, with gate/up softcaps in Alpha/Limit.
   --    Sixteen applies the reference sigmoid gate, seventeen the reference fused
   --    convolution, and eighteen adds the final residual without contraction.
   --  @param Payload Offset of additional caller data for native units.
   --  @param Payload_Elements Elements available at Payload, validated at Run.
   --  @param Alpha Output scale for the three-tap convolution unit.
   --  @param Limit Tap count, three or four, for the convolution unit.
   procedure Add_Join
     (Steps         : in out Sequence;
      Added         : out Boolean;
      From_Step     : Natural := 0;
      From_Vector   : Natural := 0;
      Residual_Step : Natural := 0;
      Kept          : Boolean := True;
      Bias_Too      : Boolean := False;
      Unit          : Natural := 2;
      Payload       : Natural := 0;
      Payload_Elements : Natural := 0;
      Alpha         : Model_Runner.Numerics.Real := 0.0;
      Limit         : Model_Runner.Numerics.Real := 0.0);

   --  How a model pairs the components a rotation turns.
   --  @enum Interleaved Pair adjacent components within the rotary region.
   --  @enum Split Pair corresponding components from the two halves of the rotary region.
   type Rotary_Pairing is (Interleaved, Split);

   --  Name a rotary position encoding for a sequence to perform.
   --
   --  The turning only. Every architecture turns by a different angle -- the
   --  stretch a file states, its ramp, a divisor table, an attenuation --
   --  and none of that is on the device: the caller tabulates a cosine and
   --  a sine for each pair of each position, which is thirty-two numbers a
   --  position against the couple of thousand multiply-adds done with them,
   --  and hands the table over with the step. What varies between models
   --  stays written once, on the host.
   --
   --  The table is two numbers a pair a position, wide ones, a cosine and
   --  the sine after it, positions in the order the batch holds them.
   --
   --  @param Steps Sequence to add to.
   --  @param Base First byte of the storage the table lies in.
   --  @param Span Bytes that storage holds.
   --  @param At_Byte Where in that storage the table begins.
   --  @param Width Components a position holds.
   --  @param Heads How many heads that is.
   --  @param Rotary How many components of a head turn.
   --  @param Pairing Which two components make a pair.
   --  @param Added False when the sequence is full, when the shape does not
   --    hold together, or when there is nothing to turn.
   --  @param From_Step Which step's result to turn, or zero for the step
   --    before this one -- and for a rotation first in a sequence, the
   --    caller's own activation.
   --  @param Kept False when nothing on the host reads this step's answer.
   procedure Add_Rotation
     (Steps     : in out Sequence;
      Base      : System.Address;
      Span      : Model_Runner.Bytes.Byte_Count;
      At_Byte   : Model_Runner.Bytes.Byte_Count;
      Width     : Natural;
      Heads     : Natural;
      Rotary    : Natural;
      Pairing   : Rotary_Pairing;
      Added     : out Boolean;
      From_Step : Natural := 0;
      Kept      : Boolean := True);

   --  Name a heads step for a sequence to perform.
   --
   --  The queries or the keys of a layer, made ready between their
   --  projection and the attention in one dispatch instead of three or
   --  six: each head normalized over its own mean square and by a weight
   --  one head wide where the architecture states one, turned by the
   --  caller's table as Add_Rotation turns, and -- for the keys -- placed
   --  in the cache as Add_Place places, the values placed beside them as
   --  they are. A workgroup to a head of a position, and the arithmetic
   --  is the arithmetic of the three steps it stands for, in the same
   --  order and the same precision.
   --
   --  @param Steps Sequence to add to.
   --  @param From_Step The projection to read: the queries, or the keys.
   --  @param Heads How many heads that projection holds.
   --  @param Head_Size How wide a head is; at most 256.
   --  @param Rotary How many components of a head turn; nought for none,
   --    which reads no table.
   --  @param Pairing Which two components make a pair.
   --  @param Table First byte of the angle table, as Add_Rotation takes it.
   --  @param Table_Span Bytes that table holds.
   --  @param Epsilon The floor under the mean square, where normalized.
   --  @param Added False when the sequence is full or the shape does not
   --    hold together.
   --  @param Weight First byte of the storage the head weight lies in, or
   --    null for heads that are not normalized.
   --  @param Weight_Span Bytes that storage holds.
   --  @param Weight_At Where in that storage the weight begins.
   --  @param Key Identifies the weight so the device may keep it.
   --  @param Into_Cache Whether the answer goes into the cache rather
   --    than the step's own room -- the keys -- at At_First, Stride
   --    apart, in both precisions.
   --  @param At_First Where the first position's keys go in the cache.
   --  @param Stride How far apart positions' keys are in the cache.
   --  @param V_Step The values' projection, placed beside the keys, or
   --    zero for none.
   --  @param V_At_First Where the first position's values go.
   --  @param V_Stride How far apart positions' values are.
   --  @param Kept False when nothing on the host reads the answer, which
   --    for keys placed in the cache is always.
   --  @param Pages_At A cache in pages: where the batch's page table for
   --    this layer begins, in elements. At_First and V_At_First are then
   --    offsets inside a page. Zero with Page_Shift for a cache in
   --    blocks.
   --  @param Page_Shift The page's width in positions, as a shift; zero
   --    for a cache in blocks.
   --  @param First_Position Which position of its session the batch's
   --    first row is, for a cache in pages.
   --  @param Source_At Where this step's main stream begins in From_Step,
   --    in rows, when From_Step is a fused product of the three projections;
   --    zero reads it from the front.
   --  @param Source_Stride How far apart two positions lie in a fused
   --    From_Step, in rows -- the whole fused row count, not this stream's;
   --    zero is the ordinary source, a position Heads * Head_Size apart.
   --  @param V_Source_At Where the values begin in a fused V_Step, in rows.
   --  @param V_Source_Stride A fused V_Step's per-position stride, in rows;
   --    zero reads the values a width apart from their own step.
   --  @param V_Row_Count The values' own row count where V_Step is a fused
   --    slice and its whole row count is not the values'; zero takes it from
   --    the step.
   --  @param Bias_Width Where Weight is the projections' bias rather than
   --    a gain: how many binary32 values it holds, the heads' bias first
   --    and then the values'; the step adds them as it reads and
   --    normalizes nothing. Zero for a gain or nothing.
   --  @param V_Bias_At Where the values' bias begins in it, in elements.
   procedure Add_Heads
     (Steps       : in out Sequence;
      From_Step   : Positive;
      Heads       : Positive;
      Head_Size   : Positive;
      Rotary      : Natural;
      Pairing     : Rotary_Pairing;
      Table       : System.Address;
      Table_Span  : Model_Runner.Bytes.Byte_Count;
      Epsilon     : Model_Runner.Numerics.Real;
      Added       : out Boolean;
      Weight      : System.Address := System.Null_Address;
      Weight_Span : Model_Runner.Bytes.Byte_Count := 0;
      Weight_At   : Model_Runner.Bytes.Byte_Count := 0;
      Key         : System.Address := System.Null_Address;
      Into_Cache  : Boolean := False;
      At_First    : Model_Runner.Numerics.Element_Count := 0;
      Stride      : Natural := 0;
      V_Step      : Natural := 0;
      V_At_First  : Model_Runner.Numerics.Element_Count := 0;
      V_Stride    : Natural := 0;
      Kept        : Boolean := True;
      Pages_At       : Natural := 0;
      Page_Shift     : Natural := 0;
      First_Position : Natural := 0;
      Source_At       : Natural := 0;
      Source_Stride   : Natural := 0;
      V_Source_At     : Natural := 0;
      V_Source_Stride : Natural := 0;
      V_Row_Count     : Natural := 0;
      Bias_Width      : Natural := 0;
      V_Bias_At       : Natural := 0);

   --  Name a write into the device's cache for a sequence to perform.
   --
   --  The keys and the values a layer produced belong in the cache before
   --  anything attends to them, and the host used to put them there --
   --  which is what makes a layer two submissions rather than one, since
   --  nothing between them can be recorded until the host has been round.
   --
   --  The host still reads them back for its own arrays. What this saves is
   --  the round trip, not the copy.
   --
   --  @param Steps Sequence to add to.
   --  @param Width Elements a position holds.
   --  @param Stride How far apart one position is from the next in the
   --    cache, which is every head's worth and not just this layer's.
   --  @param At_First Where the first position goes, in elements.
   --  @param Added False when the sequence is full, when the shape does not
   --    hold together, or when the engine holds no cache.
   --  @param From_Step Which step's result to write, or zero for the step
   --    before this one.
   --  @param Packed How the rows are packed, for a packed session's block:
   --    the step then rounds each row to bytes or nibbles and a scale as
   --    the host rounds it, through pack.comp, and At_First and Stride go
   --    unread; a round's rows go each to its own block, out of the
   --    table. Run refuses the sequence where the device has no such
   --    kernel.
   --  @param Unpack True to read packed rows and write them as halves
   --    into the copy instead: Packed says how the rows are packed and
   --    where the first is, Width how wide a row is, Half_At where the
   --    first row's halves go, and Count -- given to Run -- is not how
   --    many rows; Cells is. The step reads the cache alone, so From_Step
   --    names the step whose writing it must wait for; At_First and
   --    Stride go unread.
   --  @param Cells How many rows an unpacking step unpacks.
   --  @param Half_At Where an unpacking step writes the first row, in
   --    halves of the cache buffer.
   --  @param Pages_At A cache in pages: where the batch's page table for
   --    this layer begins, in elements, and At_First then the layer's
   --    offset inside a page. A round's rows carry their own tables in
   --    the per-row table, where a block's base was. Zero with
   --    Page_Shift for a cache in blocks.
   --  @param Page_Shift The page's width in positions, as a shift; zero
   --    for a cache in blocks.
   --  @param First_Position Which position of its session a batch's
   --    first row is, for a cache in pages.
   procedure Add_Place
     (Steps     : in out Sequence;
      Width     : Natural;
      Stride    : Natural;
      At_First  : Model_Runner.Numerics.Element_Count;
      Added     : out Boolean;
      From_Step : Natural := 0;
      Packed    : Packing_Shape := Not_Packing;
      Unpack    : Boolean := False;
      Cells     : Natural := 0;
      Half_At   : Interfaces.Unsigned_64 := 0;
      Pages_At       : Natural := 0;
      Page_Shift     : Natural := 0;
      First_Position : Natural := 0);

   --  Name a read of the device's cache for a sequence to perform: a row
   --  a position, Width elements of it, into the step's own room -- what
   --  Add_Place wrote, read back, out of the half-precision copy where
   --  the device keeps one. It reads nothing a step made, so it may open
   --  a sequence; Count positions from First_Position, or from At_First
   --  in blocks.
   --
   --  @param Steps Sequence to add to.
   --  @param Width Elements a row of the step holds.
   --  @param Stride How far apart two positions are in the cache.
   --  @param At_First Where the first row is, in elements; a cache in
   --    pages, the layer's offset inside a page.
   --  @param Added False when the sequence is full or the shape does not
   --    hold together.
   --  @param Pages_At As Add_Place takes it.
   --  @param Page_Shift As Add_Place takes it.
   --  @param First_Position As Add_Place takes it.
   procedure Add_Fetch
     (Steps          : in out Sequence;
      Width          : Natural;
      Stride         : Natural;
      At_First       : Model_Runner.Numerics.Element_Count;
      Added          : out Boolean;
      Pages_At       : Natural := 0;
      Page_Shift     : Natural := 0;
      First_Position : Natural := 0);

   --  Whether the engine has the kernel Add_Fetch's step runs on.
   --
   --  @param Item The engine.
   --  @return True where it has.
   function Fetches_Cache (Item : Engine) return Boolean;

   --  Name a root-mean-square normalization for a sequence to perform.
   --
   --  It is here for the submission it saves rather than for itself: a
   --  layer normalizes twice, each of a few thousand elements against
   --  products of millions, and the host doing them is the host needing the
   --  products back. The weight is a tensor of the model and is named the
   --  way a matrix is, so the device keeps it resident the same way.
   --
   --  The sum is walked in order and accumulated in binary64, which is what
   --  the processor's does: a tree reduction would associate differently
   --  and a layer's normalization feeds everything after it.
   --
   --  @param Steps Sequence to add to.
   --  @param Base First byte of the storage the weight lies in.
   --  @param Span Bytes that storage holds.
   --  @param At_Byte Where in that storage the weight begins.
   --  @param Width Components a position holds.
   --  @param Epsilon The floor under the mean square.
   --  @param Added False when the sequence is full.
   --  @param Groups How many stretches of Width / Groups a position is
   --    normalized as, each over its own mean square and by the same
   --    weight of that length. One is the whole position, which is what a
   --    layer's two normalizations want; a head at a time is what an
   --    architecture that normalizes its queries and keys wants, and the
   --    weight it carries is one head wide.
   --  @param From_Step Step whose result to normalize, or zero for the step
   --    before this one.
   --  @param Key Identifies the weight so the device may keep it.
   --  @param Kept False when nothing on the host reads this step's answer.
   --  @param Shift True for the centred normalization with a shift that
   --    GPT-2, Phi-2, Falcon and Bert state: the position's mean is taken
   --    off before the mean square, and the weight is two stretches, the
   --    gain and then the shift, added after the gain. Refused with
   --    Groups other than one.
   procedure Add_Norm
     (Steps     : in out Sequence;
      Base      : System.Address;
      Span      : Model_Runner.Bytes.Byte_Count;
      At_Byte   : Model_Runner.Bytes.Byte_Count;
      Width     : Natural;
      Epsilon   : Model_Runner.Numerics.Real;
      Added     : out Boolean;
      From_Step : Natural := 0;
      Key       : System.Address := System.Null_Address;
      Kept      : Boolean := True;
      Groups    : Positive := 1;
      Shift     : Boolean := False);

   --  Name an attention step for a sequence to perform.
   --
   --  This is what lets a layer's attention stop being a submission of its
   --  own. A call to a device costs 82.7 microseconds before it computes
   --  anything -- measured at a shape whose arithmetic runs at 0.05 Gflop/s
   --  and is therefore nearly all call -- and attention submitted alone pays
   --  that once a layer on top of what the products around it pay. Recorded
   --  here, the blend it writes never leaves the device either: the
   --  projection that reads it chains to it.
   --
   --  The queries are the activations given to Run, one position after
   --  another, and Run's Count is how many positions attend -- so a batch
   --  evaluates as one dispatch, as it does through Attend_Resident. The
   --  cache is the one the device already holds, which Reserve made room for
   --  and Put_Cache wrote; a sequence with an attention step and no cache is
   --  refused rather than run against nothing.
   --
   --  @param Steps Sequence to add to.
   --  @param Heads How many heads.
   --  @param Head_Size How wide a query head is.
   --  @param Value_Size How wide a value head is.
   --  @param Group_Size How many heads share one group of keys and values.
   --  @param First First cached position the first of them may look at.
   --  @param Last Last cached position the first of them may look at.
   --    Position p of a batch looks to Last + p.
   --  @param K_Base Where the keys begin.
   --  @param V_Base Where the values begin.
   --  @param KV_Width How far apart one position's keys are from the next.
   --  @param V_Width How far apart one position's values are from the next.
   --  @param Scale What a score is multiplied by.
   --  @param Cap The bound on a score, or zero for none.
   --  @param Max_Bias How steeply a head's attention falls off with
   --    distance, or zero for a model told where a token is otherwise.
   --  @param Added False when the sequence is full or the shape is refused.
   --  @param Window This layer's sliding window, or zero where it does not
   --    slide one, which a batch needs because First can only speak for one
   --    position and a window moves with each of them.
   --  @param Chained True to read the queries from what the step before it
   --    wrote rather than from the activation given to Run, so they never
   --    leave the device. The engine cannot use this yet -- it rotates the
   --    queries and writes the position's keys and values on the processor,
   --    between the product that makes them and the attention that reads
   --    them -- and it is here to measure what moving that work would be
   --    worth before it is moved.
   --  @param Causal True where a position may see only what precedes it,
   --    which is every model that generates. False where it sees the whole
   --    text, and every position then attends to Last rather than to Last
   --    plus its own place in the batch.
   --  @param Kept False when nothing on the host reads this step's answer,
   --    which saves Run the copy back and leaves it where the step after it
   --    will read it.
   --  @param From_Step Which step the queries come from, or zero for the
   --    step before this one. A layer named whole rotates them several
   --    steps before it attends with them.
   --  @param Packed The session's packed block, where it has one: the
   --    step then binds the packed kernel over it, with K_Base and V_Base
   --    unread, and Run refuses the sequence where the device has no such
   --    kernel or the block's bases and widths are not multiples of four.
   --  @param Sinks_At Where the heads' sinks begin in the cache, counted
   --    in elements, for an architecture that learned one a head: a score
   --    that joins the softmax's denominator and takes no value. Zero for
   --    a layer without them. The caller puts Heads of them there before
   --    the sequence runs, as it puts a round's table.
   --  @param Pages_At A cache in pages: where a batch's page table for
   --    this layer begins, in elements -- a word a page, each the element
   --    that page starts at -- and K_Base and V_Base then offsets inside
   --    a page. A round's rows carry their own tables in the per-row
   --    table, where a block's base was. Zero with Page_Shift for a
   --    cache in blocks.
   --  @param Page_Shift The page's width in positions, as a shift; zero
   --    for a cache in blocks.
   --  @param Rows_As_Heads The batch's rows are not positions of one text
   --    but texts at one position -- a window's candidates drawn together
   --    -- each with its own keys and values: the step attends as one
   --    position of Heads times the batch's heads, row r's head h reading
   --    the cache's head r * Heads + h, so each text's keys and values lie
   --    in its own heads of a row KV_Width wide, and Last is the position.
   --    Causal, no window, slopes, cap, sinks, packing or pages, a group of
   --    one; Run refuses it where the token kernel cannot take it.
   --  @param At_Vector Query offset in the caller activation for an unchained step.
   --  @param Relative_At Validated Q4T relative-attention metadata, as Attend_Packed takes it.
   procedure Add_Attention
     (Steps      : in out Sequence;
      Heads      : Natural;
      Head_Size  : Natural;
      Value_Size : Natural;
      Group_Size : Natural;
      First      : Natural;
      Last       : Natural;
      K_Base     : Model_Runner.Numerics.Element_Count;
      V_Base     : Model_Runner.Numerics.Element_Count;
      KV_Width   : Natural;
      V_Width    : Natural;
      Scale      : Model_Runner.Numerics.Real;
      Cap        : Model_Runner.Numerics.Real;
      Added      : out Boolean;
      Window     : Natural := 0;
      Chained    : Boolean := False;
      Causal     : Boolean := True;
      Max_Bias   : Model_Runner.Numerics.Real := 0.0;
      Kept       : Boolean := True;
      From_Step  : Natural := 0;
      Packed     : Packed_Cache := Not_Packed;
      Sinks_At   : Natural := 0;
      Pages_At   : Natural := 0;
      Page_Shift : Natural := 0;
      Rows_As_Heads : Boolean := False;
      At_Vector : Natural := 0; Relative_At : Natural := 0);

   --  Where a caller's rows begin, one for each answer a sequence keeps.
   type Address_List is array (Positive range <>) of System.Address;

   --  Empty host-address list when no retained outputs are requested.
   No_Places : constant Address_List (1 .. 0) := [others => System.Null_Address];

   --  Perform every product a sequence holds, in the order they were named.
   --
   --  An unchained product reads the activation given here; a chained one
   --  reads what the product before it produced, without that ever leaving
   --  the device. Each writes its own result, one after another into Target:
   --  a sequence naming two matrices of R rows fills the first R values from
   --  the first and the next R from the second. A sequence of one fills
   --  Target exactly as the single call does.
   --
   --  @param Item Ready engine.
   --  @param Steps Sequence to perform.
   --  @param Vectors Count activations, one after another.
   --  @param Count How many activations each product is given.
   --  @param Target Receives every product's rows, product by product.
   --  @param Ok True when the device computed all of them.
   --  @param Cancelled True when a caller asked to stop partway.
   --  @param Cancel Token a caller may set to ask for a stop.
   --  @param Carry_In True where the activation this sequence reads is
   --    the one the sequence before it left on the device, rather than
   --    Vectors. Vectors is then not sent over at all.
   --  @param Carry_Out True where the last step's answer is to be left on
   --    the device for the next sequence to read, rather than copied back
   --    into Target.
   --  @param Kept_Into Where given, one place for each step the sequence
   --    keeps, in order: each kept answer is copied out of the mapping
   --    straight to its place, with room for its rows times Count, and
   --    Target is not written and need hold nothing. A caller that would
   --    only copy Target on to rows of its own saves that copy -- the
   --    vocabulary's logits, a token's widest answer. Any other count of
   --    places is refused.
   --  @param Leave_Kept True to copy no kept answer anywhere and leave it
   --    in the mapped result buffer, where Kept_Answer says the first lies
   --    and the host reads it in place; Target then need hold nothing.
   --  @param Origin Bytes into the result buffer this sequence's room
   --    begins at: the activation it carries in and out, and its answers
   --    past that. Two sequences at origins a room apart leave each
   --    other's answers alone, so the host can read one's while the
   --    device makes the other's.
   --  @param Hold With Leave_Kept, return once the sequence is handed
   --    over rather than once it has run: Kept_Answer says where its
   --    answer will be, and the caller waits (Finish_All) before reading
   --    it. Nothing borrowed or timed is held so.
   --
   --  A layer's answer is the next layer's activation, and between them it
   --  went to the host and came back: a megabyte a layer out of the mapped
   --  result buffer and the same megabyte over again. Carried, neither
   --  happens -- the answer stays where the device wrote it, in room the
   --  result buffer keeps at its front for exactly this, and the next
   --  sequence reads it there.
   procedure Run
     (Item      : in out Engine;
      Steps     : Sequence;
      Vectors   : Model_Runner.Numerics.Real_Array;
      Count     : Positive;
      Target    : out Model_Runner.Numerics.Real_Array;
      Ok        : out Boolean;
      Cancelled : out Boolean;
      Cancel    : Model_Runner.Cancellation.Token_Reference := null;
      Carry_In  : Boolean := False;
      Carry_Out : Boolean := False;
      Kept_Into : Address_List := No_Places;
      Leave_Kept : Boolean := False;
      Origin     : Interfaces.Unsigned_64 := 0;
      Hold       : Boolean := False);

   --  Where the first answer the last Run kept lies in the mapped result
   --  buffer, where that Run was told to leave its answers there: the host
   --  reads it in place, until the next Run.
   --
   --  @param Item Engine to ask.
   --  @return The address, or Null_Address where the last Run left none.
   function Kept_Answer (Item : Engine) return System.Address;

   --  How many bytes the result buffer holds now: past them, an origin is
   --  room no sequence run so far has written.
   --
   --  @param Item Engine to ask.
   --  @return The bytes, nought before any sequence ran.
   function Result_Room (Item : Engine) return Interfaces.Unsigned_64;

   --  The positions the rooms that grow with a call are made for where a
   --  sequence's call has to grow them, nought for the call's own: a
   --  caller that knows how long its calls will run up to (Qwen4's prompt
   --  calls) has each made once at that length, not again at every longer
   --  call -- each fresh allocation of the driver's has the host's reclaim
   --  give up page cache several times its size.
   --
   --  @param Item Engine.
   --  @param Positions The positions, or nought.
   procedure Set_Room_Floor (Item : in out Engine; Positions : Natural);

   --  The bytes those rooms hold now: the activation, the angles, the
   --  halves and the results.
   --
   --  @param Item Engine to ask.
   --  @return The bytes.
   function Call_Rooms (Item : Engine) return Interfaces.Unsigned_64;

   --  Room for a sequence's activation, mapped, at the front of the result
   --  buffer, where a sequence carrying in reads it: the caller writes the
   --  activation there itself -- from many tasks at once, say -- and runs
   --  the sequence with Carry_In, which then copies nothing over. Waits for
   --  what is in flight first, which may be reading it.
   --
   --  @param Item Ready engine.
   --  @param Bytes How much room.
   --  @param Where The room, or Null_Address with Ok False.
   --  @param Ok False where the room could not be had.
   --  @param Origin Bytes into the result buffer the room begins at, as
   --    Run takes it.
   --  @param Wait False to wait for nothing in flight, where the buffer
   --    already holds the room: the caller knows nothing running reads
   --    it -- a sequence at another origin. Where it would have to grow,
   --    it waits all the same.
   procedure Activation_Room
     (Item   : in out Engine;
      Bytes  : Interfaces.Unsigned_64;
      Where  : out System.Address;
      Ok     : out Boolean;
      Origin : Interfaces.Unsigned_64 := 0;
      Wait   : Boolean := True);

   --  The activation the last sequence left on the device, read back.
   --
   --  A sequence that carries out leaves the host's copy of the activation
   --  behind, and a sequence that then cannot run -- a matrix the budget
   --  has no room for while the one before is still reading the others --
   --  hands the layer back to the host, which must start from what the
   --  device holds and not from what it last saw. Everything in flight is
   --  waited for first.
   --
   --  @param Item Ready engine.
   --  @param Target Receives the activation, as many elements as it holds.
   --  @param Ok True when it was read.
   procedure Fetch_Carried
     (Item   : in out Engine;
      Target : out Model_Runner.Numerics.Real_Array;
      Ok     : out Boolean);

   --  Start copying a matrix the device does not hold into a buffer of its
   --  own, in the background, for the sequence that will read it next: an
   --  expert stack of a mixture the device streams rather than keeps. The
   --  copy runs on a task of its own while the device works on what it was
   --  already given, and the sequence that names the matrix by Key takes
   --  the buffer, waiting for the copy only if it has not finished.
   --
   --  @param Item Ready engine.
   --  @param Base Where the storage the matrix lies in begins.
   --  @param Span Bytes that storage holds.
   --  @param At_Byte Where in it the matrix begins.
   --  @param Packing How it is packed.
   --  @param Rows Its rows.
   --  @param Columns Its columns.
   --  @param Key What the sequence names it by.
   --  @param Fit Whether a spare buffer larger than the matrix may take
   --    it, the spares smaller given up where none is large enough: for
   --    stacks whose size differs from layer to layer; and a piece of it
   --    copied out of the mapping only where the host's cache holds every
   --    page of it.
   --  @param Cache Whether the pieces the cache does not hold are read
   --    through it, by eight copiers, and kept there (Pages.Read_Cached),
   --    rather than past it (Pages.Read_Direct): for a caller whose host
   --    has room to keep them, and whose processor reads them next.
   --  @param Class With Fit, the size of the buffer a matrix of half of it
   --    to all of it is copied into: the largest of the stacks, so that
   --    every stack takes any other's buffer.
   procedure Prefetch
     (Item    : in out Engine;
      Base    : System.Address;
      Span    : Model_Runner.Bytes.Byte_Count;
      At_Byte : Model_Runner.Bytes.Byte_Count;
      Packing : Weight_Packing;
      Rows    : Natural;
      Columns : Natural;
      Key     : System.Address;
      Fit     : Boolean := False;
      Cache   : Boolean := False;
      Class   : Interfaces.Unsigned_64 := 0);

   --  Hand the copies Prefetch set up to the copier, all at once: one
   --  handing a layer, so that the host goes back to the device rather
   --  than waiting on the copier for each of a layer's matrices.
   --
   --  @param Item Engine.
   procedure Prefetch_Go (Item : in out Engine);

   --  One position attending to everything a cache holds.
   --
   --  The scores against every key in range, the bound where the architecture
   --  states one, the softmax across them, and the values weighted by what
   --  comes out. This is the piece of a layer that stands between two matrix
   --  products; while it is on the processor the products on either side of
   --  it cannot be sent together.
   --
   --  Keys and values are given as one array because the kernel reads them
   --  from one buffer: attention wants four arrays and the layout carries
   --  three. Where they lie inside it is said by K_Base and V_Base.
   --
   --  This uploads the cache on every call, so it is not yet faster than
   --  doing it on the processor -- it exists to be checked against the
   --  processor first. What makes it worth having is the cache staying on the
   --  device between calls, which is a change to where the cache lives rather
   --  than to this.
   --
   --  @param Item Ready engine.
   --  @param Cache Keys and values, in one array.
   --  @param Query This position's queries, one head after another.
   --  @param Heads How many heads.
   --  @param Head_Size How wide a query head is.
   --  @param Value_Size How wide a value head is.
   --  @param Group_Size How many heads share one group of keys and values.
   --  @param First First cached position that may be looked at.
   --  @param Last Last cached position that may be looked at.
   --  @param K_Base Where the keys begin in Cache.
   --  @param V_Base Where the values begin in Cache.
   --  @param KV_Width How far apart one position's keys are from the next.
   --  @param V_Width How far apart one position's values are from the next.
   --  @param Scale What a score is multiplied by before the bound.
   --  @param Cap The bound on a score, or zero for none.
   --  @param Max_Bias How steeply a head's attention falls off with
   --    distance, or zero for a model told where a token is otherwise.
   --  @param Target Receives Positions * Heads * Value_Size values.
   --  @param Ok True when the device computed it.
   --  @param Positions How many positions attend in this call, whose
   --    queries follow one another in Query and whose blends follow one
   --    another in Target. Position p looks back to Last + p.
   --  @param Window This layer's sliding window, or zero where it does not
   --    slide one, which a batch needs because First can only speak for one
   --    position and a window moves with each of them.
   --  @param Causal True where a position may see only what precedes it,
   --    which is every model that generates. False where it sees the whole
   --    text, and every position then attends to Last rather than to Last
   --    plus its own place in the batch.
   procedure Attend
     (Item       : in out Engine;
      Cache      : Model_Runner.Numerics.Real_Array;
      Query      : Model_Runner.Numerics.Real_Array;
      Heads      : Natural;
      Head_Size  : Natural;
      Value_Size : Natural;
      Group_Size : Natural;
      First      : Natural;
      Last       : Natural;
      K_Base     : Model_Runner.Numerics.Element_Count;
      V_Base     : Model_Runner.Numerics.Element_Count;
      KV_Width   : Natural;
      V_Width    : Natural;
      Scale      : Model_Runner.Numerics.Real;
      Cap        : Model_Runner.Numerics.Real;
      Target     : out Model_Runner.Numerics.Real_Array;
      Ok         : out Boolean;
      Positions  : Natural := 1;
      Window     : Natural := 0;
      Causal     : Boolean := True;
      Max_Bias   : Model_Runner.Numerics.Real := 0.0);

   --  Make room on the device for a cache and keep it between calls.
   --
   --  Uploading the whole cache for every call is most of what an attention
   --  call costs -- a per-call floor of 0.42 ms against a processor that does
   --  the whole layer in 0.85 ms -- and a cache written a position at a time
   --  and read where it lies removes it.
   --
   --  @param Item Ready engine.
   --  @param Elements How many values, keys and values together.
   --  @param Copy_Upto How far into that the half-precision copy must
   --    reach, in elements: the highest element anything on this device
   --    will read a half of. A block whose session keeps an exact cache
   --    has a half of every element of it; one kept packed has no copy of
   --    itself, and what it uses the copy for is the room a layer's rows
   --    unpack into for the matrix instruction, which is a fraction of
   --    the block at its front. Nought where nothing reads halves at all,
   --    and then no copy is taken.
   --  @param Ok True when the room is there. False where the device has
   --    no room, and where the cache with its half-precision copy --
   --    six bytes an element -- would be larger than what the device
   --    says one storage buffer may hold, which Byte_Limit reports: a
   --    descriptor naming a range past that bound reads undefined
   --    values rather than being refused by the driver.
   --  @param Allow_Copy_Only Where the cache proper alone would not fit one
   --    storage buffer but its half-precision copy would, keep only the
   --    copy: the caller states this where nothing reads the cache proper
   --    -- a model with no sinks, whose attention is the matrix kernel and
   --    reads only the copy. The copy is two bytes an element to the
   --    cache's four, so a context past what six bytes fits is held where
   --    two do, and the kernels that write the cache proper are told to
   --    skip it. False keeps the old both-or-neither rule.
   --  @param Keys_Upto Where the keys end and the values begin in the
   --    copy, in halves: past it the split copy keeps a buffer of its own,
   --    so that neither half is past what one may hold. Zero asks for no
   --    split.
   --  @param Front Elements at the front of the cache that hold no rows --
   --    a paged session's page tables -- and are read as binary32 words
   --    whatever else is kept. Where it is given, the copy is allowed, and
   --    the device's attention reads halves, only the copy and this front
   --    are kept: a paged cache's rows in two bytes an element rather than
   --    six. Nought keeps the rule above. Once a paged cache is kept so,
   --    a call without a front (a picture's attention, a block) keeps it
   --    so too, and a call with a front that may not is refused.
   procedure Reserve
     (Item            : in out Engine;
      Elements        : Model_Runner.Numerics.Element_Count;
      Copy_Upto       : Model_Runner.Numerics.Element_Count;
      Ok              : out Boolean;
      Allow_Copy_Only : Boolean := False;
      Keys_Upto       : Model_Runner.Numerics.Element_Count := 0;
      Front           : Model_Runner.Numerics.Element_Count := 0);

   --  Write bytes into that cache, as they are.
   --
   --  A packed session's rows: its keys and values as the bytes and
   --  nibbles the host rounded them to, and its scales as floats, which
   --  the packed attention kernel reads back. Nothing is converted and
   --  no half-precision copy is written, since the copy is the exact
   --  cache's and a packed block has none.
   --
   --  @param Item Ready engine.
   --  @param At_Byte Where in the cache the bytes go, in bytes.
   --  @param Data What to write.
   --  @param Ok True when it was written.
   procedure Put_Bytes
     (Item    : in out Engine;
      At_Byte : Interfaces.Unsigned_64;
      Data    : Model_Runner.Bytes.Byte_Array;
      Ok      : out Boolean);

   --  Whether a batch of this many positions with heads these wide
   --  attends through the matrix instruction, over the half-precision
   --  copy: what an exact session's batch takes where the device has the
   --  instruction and the batch is long enough for its tile, and what a
   --  packed session's may take over its layer unpacked into the copy.
   --
   --  @param Item Engine to ask.
   --  @param Positions How many positions attend at once.
   --  @param Head_Size How wide a query head is.
   --  @param Value_Size How wide a value head is.
   --  @return True where the matrix kernel would be bound.
   function Attends_By_Matrix
     (Item       : Engine;
      Positions  : Natural;
      Head_Size  : Natural;
      Value_Size : Natural) return Boolean;

   --  The window word that says an attention step's queries attend in
   --  segments rather than over its span: this added to where, in the
   --  cache's floats, a table of each query's first and last key begins,
   --  two a query in order. Read only by attention_split.comp.
   Segmented_Window : constant := 2 ** 30;

   --  Whether a batch of this shape, attending both ways, is taken by a
   --  kernel that reads segments -- the one a short span's heads go to,
   --  which every step that attends in segments is held to.
   --
   --  @param Item Engine to ask.
   --  @param Positions How many queries the batch has.
   --  @param Head_Size How wide a query head is.
   --  @param Value_Size How wide a value head is.
   --  @return True where the step may attend in segments.
   function Attends_In_Segments
     (Item       : Engine;
      Positions  : Natural;
      Head_Size  : Natural;
      Value_Size : Natural) return Boolean;

   --  Where the half-precision copy begins, in halves of the buffer it
   --  is in. Nought, the copy having a buffer of its own; kept as a
   --  question rather than written down as nought by its callers,
   --  because where the copy begins is the copy's business and it has
   --  been two things already.
   --
   --  @param Item Engine to ask.
   --  @return The copy's first half, in halves.
   function Copy_At (Item : Engine) return Interfaces.Unsigned_64;

   --  And bytes back out of it, as they are: a packed session's rows and
   --  scales the device packed itself, which is how the host's copy of a
   --  packed block is brought up to date at the end of a token or a batch.
   --
   --  @param Item Ready engine.
   --  @param At_Byte Where in the cache the bytes begin, in bytes.
   --  @param Data Receives what is there.
   --  @param Ok False where there is no cache or it is too small.
   procedure Get_Bytes
     (Item    : Engine;
      At_Byte : Interfaces.Unsigned_64;
      Data    : out Model_Runner.Bytes.Byte_Array;
      Ok      : out Boolean);

   --  Attend, on the device, over a cache kept packed: a byte an element
   --  with a scale a row, or a nibble an element with a scale a block of
   --  thirty-two, laid out in the cache buffer as the host lays its own --
   --  the keys' bytes, the values' bytes, the key scales and the value
   --  scales, each where the caller says. The arguments Attend_Resident
   --  takes, with the bases in bytes for the rows and in floats for the
   --  scales, and how many bits an element.
   --
   --  Through one kernel of its own: a workgroup eight rows sharing one
   --  group's keys and values -- heads of a position, or positions of a
   --  head -- the positions a tile of sixty-four at a time with the
   --  softmax carried along, a row read a word at a time. One slice and
   --  no round here; a sequence's step cuts a token's long cache into
   --  slices and merges them, and reads a round's table. The caller keeps
   --  a value head wider than Attention_Room, a layer with sinks, and a
   --  base or width that is not a multiple of four on the host. The kernel joins a tile through
   --  subgroup operations, so a device without them has no kernel and
   --  Attends_Packed says so.
   --
   --  @param Item Ready engine.
   --  @param K_Bits Eight or four, for the keys.
   --  @param V_Bits The same for the values, which may differ.
   --  @param Query The queries, Positions of them, a head after the other.
   --  @param Heads How many heads.
   --  @param Head_Size How wide a query head is.
   --  @param Value_Size How wide a value head is.
   --  @param Group_Size How many heads share one group of keys and values.
   --  @param First First cached position the first of them may look at.
   --  @param Last Last cached position the first of them may look at.
   --    Position p of a batch looks to Last + p.
   --  @param K_Bytes Where the packed keys begin, in bytes.
   --  @param V_Bytes Where the packed values begin, in bytes.
   --  @param KS_At Where the key scales begin, in floats.
   --  @param VS_At Where the value scales begin, in floats.
   --  @param KV_Width How wide a row of keys is, in elements.
   --  @param V_Width How wide a row of values is, in elements.
   --  @param K_Blocks Scales a row of keys.
   --  @param V_Blocks Scales a row of values.
   --  @param Scale What a score is multiplied by.
   --  @param Cap The bound on a score, or zero for none.
   --  @param Target Receives the blend, Positions of them.
   --  @param Ok True when the blend was computed, False where the kernel
   --    is not there or the shape is one it does not take.
   --  @param Positions How many queries, one after the other.
   --  @param Window This layer's sliding window, or zero where it does not
   --    slide one.
   --  @param Causal True where a position may see only what precedes it.
   --  @param Max_Bias How steeply a head's attention falls off with
   --    distance, or zero for a model told where a token is otherwise.
   --  @param K_Codec Meaning of the key codes. The default preserves the
   --    legacy four/eight/E4M3 call surface.
   --  @param V_Codec Meaning of the value codes.
   --  @param Relative_At Optional cache metadata: four uint32 words (relative
   --    width, extent, cache origin, absolute table offset), followed by
   --    Positions*Heads coefficient rows then Positions*Heads sink values.
   --    Zero preserves ordinary packed attention. Sinks join with score zero
   --    while learned sinks are subtracted from position scores.
   procedure Attend_Packed
     (Item       : in out Engine;
      K_Bits     : Positive;
      V_Bits     : Positive;
      Query      : Model_Runner.Numerics.Real_Array;
      Heads      : Natural;
      Head_Size  : Natural;
      Value_Size : Natural;
      Group_Size : Natural;
      First      : Natural;
      Last       : Natural;
      K_Bytes    : Interfaces.Unsigned_64;
      V_Bytes    : Interfaces.Unsigned_64;
      KV_Width   : Natural;
      V_Width    : Natural;
      KS_At      : Natural;
      VS_At      : Natural;
      K_Blocks   : Natural;
      V_Blocks   : Natural;
      Scale      : Model_Runner.Numerics.Real;
      Cap        : Model_Runner.Numerics.Real;
      Target     : out Model_Runner.Numerics.Real_Array;
      Ok         : out Boolean;
      Positions  : Natural := 1;
      Window     : Natural := 0;
      Causal     : Boolean := True;
      Max_Bias   : Model_Runner.Numerics.Real := 0.0;
      K_Codec    : Cache_Codec := Inferred_From_Bits_Cache;
      V_Codec    : Cache_Codec := Inferred_From_Bits_Cache;
      Relative_At : Natural := 0);

   --  Whether the packed attention kernel was made.
   --
   --  @param Item Engine to ask.
   --  @return True when Attend_Packed can run.
   function Attends_Packed (Item : Engine) return Boolean;

   --  Whether this device keeps the cache's half-precision copy: the
   --  matrix attention reads it, a round's attention reads it, and a
   --  token reads it where the copy is preferred, so a device with any
   --  of those kernels keeps one and a device with none of them does
   --  not. Two bytes an element against the cache proper's four, which
   --  is a third of what a context takes on the device and was taken
   --  there for nobody.
   --
   --  @param Item Engine.
   --  @return True where a reserved cache has a copy beside it.
   function Keeps_Copy (Item : Engine) return Boolean;

   --  Whether the packed kernel reads heads of this shape, which is the
   --  part of its rule a model decides rather than a session's layout:
   --  it reads four elements of a row at a time out of one word, so a
   --  head is a whole number of fours, and it keeps room for a value
   --  head of Attention_Room at most. A caller that asks before it packs
   --  a cache knows the answer for every layer of the model, since a
   --  model's heads are one shape.
   --
   --  @param Item Engine.
   --  @param Head_Size Elements a key head holds.
   --  @param Value_Size Elements a value head holds.
   --  @return True where the kernel is here and reads them.
   function Takes_Packed_Heads
     (Item       : Engine;
      Head_Size  : Natural;
      Value_Size : Natural) return Boolean;

   --  Whether this engine attends an absorbed latent of this shape: one
   --  key-value head wider than the matrix kernels stage, read by Group_Size
   --  query heads at once (attention_latent.comp).
   --
   --  @param Item The engine.
   --  @param Head_Size Elements the latent's key holds.
   --  @param Value_Size Elements its value holds.
   --  @param Group_Size Query heads reading it.
   --  @return True where the kernel is here and takes the shape.
   function Takes_Latent
     (Item       : Engine;
      Head_Size  : Natural;
      Value_Size : Natural;
      Group_Size : Natural) return Boolean;

   --  Write whole numbers into that cache.
   --
   --  A round's per-row table, which a kernel reads back with
   --  floatBitsToUint. It goes in the cache because the cache is a buffer
   --  attention already has bound, and a table of two words a row does not
   --  earn a fourth buffer and a descriptor a step.
   --
   --  @param Item Ready engine.
   --  @param At_Value Where in the cache the table begins, in elements.
   --  @param Words What to write.
   --  @param Ok True when it was written.
   procedure Put_Words
     (Item     : in out Engine;
      At_Value : Model_Runner.Numerics.Element_Count;
      Words    : Word_List;
      Ok       : out Boolean);

   --  Give the cache back, both buffers of it.
   --
   --  A reserve only ever grows: a caller that asked for a long context
   --  and then for short ones left the device holding the long one's
   --  cache, which on a part that shares the host's memory is the
   --  machine's memory held for a session that has closed. The engine
   --  cannot know when that is -- a block is dealt out and kept, and a
   --  session that comes back writes into the one it had -- so the
   --  caller says, when the last block of it has been given up.
   --
   --  Waits for what is in flight, since a buffer a submission is
   --  reading may not be freed under it. The next Reserve makes a new
   --  one and zeroes it, so nothing of what was held is read again.
   --
   --  @param Item Engine.
   procedure Release_Cache (Item : in out Engine);

   --  Wait for everything in flight, as the host must before it writes
   --  what a submission may still be reading -- the cache, through
   --  Cache_Places, while a carried sequence runs on.
   --
   --  @param Item Ready engine.
   --  @param Ok False where a submission failed or the device stalled.
   procedure Finish_All (Item : in out Engine; Ok : out Boolean);

   --  Where Put_Cache would write a run of Count values: the cache
   --  proper's room in binary32 and the half-precision copy's, each
   --  Null_Handle where that place does not hold the run. For a caller
   --  that writes a long run itself, from many tasks at once, rather than
   --  through Put_Cache on one: the rooms are mapped memory, written with
   --  no call to the driver, and what is in flight is the caller's to have
   --  waited for, as it is before Put_Cache.
   --
   --  @param Item Ready engine with a cache reserved.
   --  @param At_Value Where in the cache the run begins.
   --  @param Count How many values.
   --  @param Proper Count binary32 values, or Null_Handle.
   --  @param Copy Count halves, or Null_Handle.
   procedure Cache_Places
     (Item     : Engine;
      At_Value : Model_Runner.Numerics.Element_Count;
      Count    : Model_Runner.Numerics.Element_Count;
      Proper   : out System.Address;
      Copy     : out System.Address);

   --  Write a run of values into that cache.
   --
   --  @param Item Ready engine with a cache reserved.
   --  @param At_Value Where in the cache the run begins.
   --  @param Values What to write there.
   --  @param Ok True when it was written.
   procedure Put_Cache
     (Item     : in out Engine;
      At_Value : Model_Runner.Numerics.Element_Count;
      Values   : Model_Runner.Numerics.Real_Array;
      Ok       : out Boolean);

   --  A paged cache whose copy is past what one storage buffer holds keeps
   --  some of its layers' pages in a second copy: the halves at or past
   --  Second_Copy in the numbering Put_Cache and Get_Cache take are the
   --  second copy's, from its front. A step whose page table is named
   --  with Second_Table added reads and writes the second copy where it
   --  would the first. Qwen3 8B's 36 layers held 29,127 positions in one.
   Second_Copy  : constant := 2 ** 32;
   --  Page-table marker selecting the second half-precision cache copy.
   Second_Table : constant := 2 ** 30;

   --  Make the second copy hold at least Copy_Upto halves, keeping what it
   --  holds.
   --
   --  @param Item Engine.
   --  @param Copy_Upto Halves the second copy must hold, from its front.
   --  @param Ok True when it does.
   procedure Reserve_Second
     (Item      : in out Engine;
      Copy_Upto : Model_Runner.Numerics.Element_Count;
      Ok        : out Boolean);

   --  Whether a matrix copied to the device keeps its file's pages in the
   --  host's memory rather than letting them go. Let go, the next run
   --  reads them from the disk again -- 4.2 s of Qwen3 8B's every prompt
   --  -- and kept, a model that is most of the memory holds itself twice,
   --  which sent ThinkingCap's device pages to swap. The loader says
   --  which, by the model's size against the device's, for every model
   --  it loads; one told to let them go lets them go for the rest, so a
   --  small draft loaded after a large model does not keep the large
   --  one's pages.
   --
   --  @param Item Engine.
   --  @param Keep True to keep them.
   procedure Keep_File_Pages (Item : in out Engine; Keep : Boolean);

   --  Halves into and out of the cache's copy as they are, where only the
   --  copy holds those rows -- a paged cache kept as its copy, or the
   --  second copy -- so a host keeping its own copy in halves moves them
   --  without a conversion each way. Ok is False where the rows are also
   --  the cache proper's, and the caller goes through Put_Cache.
   --
   --  @param Item Engine.
   --  @param At_Value Where in the cache's numbering the run begins.
   --  @param Halves The run.
   --  @param Ok True when it was moved.
   procedure Put_Cache_Halves
     (Item     : in out Engine;
      At_Value : Model_Runner.Numerics.Element_Count;
      Halves   : Model_Runner.Numerics.Half_Array;
      Ok       : out Boolean);

   --  And out of it, as they are.
   --
   --  @param Item Engine.
   --  @param At_Value Where in the cache's numbering the run begins.
   --  @param Halves The run read.
   --  @param Ok True when it was read.
   procedure Get_Cache_Halves
     (Item     : Engine;
      At_Value : Model_Runner.Numerics.Element_Count;
      Halves   : out Model_Runner.Numerics.Half_Array;
      Ok       : out Boolean);

   --  And back out of it, which is how the host's own copy of the cache is
   --  brought up to date without the device sending it a layer at a time.
   --
   --  The keys and the values a layer writes used to come back through the
   --  result buffer, step by step, because the host keeps a copy for a
   --  session that later runs on the processor. They are already in the
   --  cache the device holds, and this reads them from there in one go at
   --  the end of a batch instead -- the same bytes and none of the waiting,
   --  and the waiting is what a chained submission cannot do.
   --
   --  @param Item Ready engine with a cache reserved.
   --  @param At_Value Where in the cache to read from, in elements.
   --  @param Values Receives what is there.
   --  @param Ok False where there is no cache or it is too small.
   procedure Get_Cache
     (Item     : Engine;
      At_Value : Model_Runner.Numerics.Element_Count;
      Values   : out Model_Runner.Numerics.Real_Array;
      Ok       : out Boolean);

   --  Make room on the device for a hybrid's linear states and keep it
   --  between calls, as Reserve does for the cache: what is there is
   --  carried over when it grows.
   --
   --  @param Item Ready engine.
   --  @param Elements How many binary32 values, states and memories
   --    together.
   --  @param Ok True when the room is there.
   procedure Reserve_State
     (Item     : in out Engine;
      Elements : Model_Runner.Numerics.Element_Count;
      Ok       : out Boolean);

   --  A stretch inside a block that holds something: where it begins,
   --  counted from the block's base in elements, and how long it is.
   --  @field At_Value Beginning element offset relative to the cache block base.
   --  @field Count Number of occupied elements in the stretch.
   type Block_Run is record
      At_Value : Model_Runner.Numerics.Element_Count := 0;
      Count    : Model_Runner.Numerics.Element_Count := 0;
   end record;

   --  Occupied element stretches used when relocating a packed cache block.
   type Block_Runs is array (Positive range <>) of Block_Run;

   --  Move a block of the cache to another place in it, on the device.
   --
   --  What a block of the cache is moved with when the blocks are packed
   --  forward to close a gap. The host's copy of a session's cache is
   --  what the engine used to write into the new place, which is the
   --  slowest thing per byte this program does and needs the device's own
   --  copy read home first; vkCmdCopyBuffer moves it where it lies, and
   --  the half-precision copy beside it in the same submission.
   --
   --  Only the stretches of it that hold anything: a session of a
   --  2,048-token context that has said twelve tokens holds twelve cells
   --  of every layer, and the rest of its block is the zeros it was made
   --  with. The caller says which stretches those are, since only it
   --  knows how its cache is laid out; one run of the whole block is what
   --  a caller that cannot say asks for.
   --
   --  Source and destination may overlap -- a block moved down by less
   --  than its own width does -- so each run is recorded as regions of
   --  the distance between the two places, front to back, none of which
   --  overlaps its own source.
   --
   --  @param Item Ready engine with a cache reserved.
   --  @param From Where the block begins now, in elements.
   --  @param Into Where it is to begin, which must be below From.
   --  @param Runs What inside it to move, from the block's base.
   --  @param Halves True to move the same runs of the half-precision copy
   --    beside it: a block whose session keeps an exact cache has a half
   --    of every element of it, a packed one uses the copy only as the
   --    room a layer unpacks into, which the next layer writes again.
   --  @param Ok True when the move was recorded and ran.
   procedure Move_Cache
     (Item   : in out Engine;
      From   : Model_Runner.Numerics.Element_Count;
      Into   : Model_Runner.Numerics.Element_Count;
      Runs   : Block_Runs;
      Halves : Boolean;
      Ok     : out Boolean);

   --  The same for the room a hybrid's rings are seated in: a seat moved
   --  to close a gap below it, without the ring coming home and going
   --  back.
   --
   --  @param Item Ready engine with a room reserved.
   --  @param From Where the ring begins now, in elements.
   --  @param Into Where it is to begin, below From.
   --  @param Elements How long the ring is.
   --  @param Ok True when the move was recorded and ran.
   procedure Move_State
     (Item     : in out Engine;
      From     : Model_Runner.Numerics.Element_Count;
      Into     : Model_Runner.Numerics.Element_Count;
      Elements : Model_Runner.Numerics.Element_Count;
      Ok       : out Boolean);

   --  Copy a run of that room to another part of it, on the device: a
   --  hybrid session's checkpoint, a slot of its ring kept beside the
   --  ring, where reading it home through the mapping took 0.67 s of
   --  ThinkingCap's turn for 150 MB.
   --
   --  @param Item The engine.
   --  @param From Where the run begins, in elements.
   --  @param Into Where the copy is to begin; the two do not overlap.
   --  @param Elements How long the run is.
   --  @param Ok True when the copy was recorded and ran.
   procedure Copy_State
     (Item     : in out Engine;
      From     : Model_Runner.Numerics.Element_Count;
      Into     : Model_Runner.Numerics.Element_Count;
      Elements : Model_Runner.Numerics.Element_Count;
      Ok       : out Boolean);

   --  Zero a run of that room, on the device.
   --
   --  A seat is a stretch of the room a session's ring lives in, and a
   --  seat given up is taken again by the next session that needs one --
   --  holding the ring the session before it left. A session with
   --  nothing committed has a ring of nothing, and writing twenty
   --  megabytes of nothing across the bus to say so is six milliseconds
   --  a session here; the device writes its own memory instead, and the
   --  ring is not sent at all.
   --
   --  Waits for what is in flight, since a kernel may be reading the
   --  room.
   --
   --  @param Item Engine with a room reserved.
   --  @param At_Value Where the run begins, in elements.
   --  @param Count How many elements.
   --  @param Ok True when it was zeroed.
   procedure Clear_State
     (Item     : in out Engine;
      At_Value : Model_Runner.Numerics.Element_Count;
      Count    : Model_Runner.Numerics.Element_Count;
      Ok       : out Boolean);

   --  Give that room back, once no session is seated in it.
   --
   --  As the cache is: a room grows to hold every seated session's ring
   --  and never shrank, so a hybrid session with many states kept left
   --  its room on the device until the engine closed -- the machine's
   --  own memory, on a part that shares it. The engine says when the
   --  last seat is given up; nothing here can tell, a seat being kept
   --  for a session that may run again.
   --
   --  Waits for what is in flight, since a buffer a submission is
   --  reading may not be freed under it.
   --
   --  @param Item Engine.
   procedure Release_State_Room (Item : in out Engine);

   --  Write values into that room.
   --
   --  @param Item Ready engine with the room reserved.
   --  @param At_Value Where in the room, in elements.
   --  @param Values What to write.
   --  @param Ok False where there is no room or it is too small.
   procedure Put_State
     (Item     : in out Engine;
      At_Value : Model_Runner.Numerics.Element_Count;
      Values   : Model_Runner.Numerics.Real_Array;
      Ok       : out Boolean);

   --  And read them out of it.
   --
   --  @param Item Ready engine with the room reserved.
   --  @param At_Value Where in the room, in elements.
   --  @param Values Receives what is there.
   --  @param Ok False where there is no room or it is too small.
   procedure Get_State
     (Item     : in out Engine;
      At_Value : Model_Runner.Numerics.Element_Count;
      Values   : out Model_Runner.Numerics.Real_Array;
      Ok       : out Boolean);

   --  Whether the engine made the convolving and rule pipelines.
   --
   --  @param Item Ready engine.
   --  @return True where a hybrid's linear layer may go whole.
   function Runs_Linear (Item : Engine) return Boolean;

   --  Make linear states again from the records a check left in their
   --  place: see rule_replay.comp.
   --
   --  A check run whose ring slots are marked for records writes its
   --  last state whole and, for every other position the ring reaches,
   --  what carries one state to the next in the first rows of the slot.
   --  This carries the state in the slot of From through Count of those
   --  records, writing the last -- or each, where All_Slots -- over the
   --  record in its slot. Waits for what is in flight, and for itself.
   --
   --  @param Item Engine with a room reserved.
   --  @param Base Where slot nought's states begin, in elements.
   --  @param Records Where slot nought's records begin, in elements.
   --  @param Every How far apart the ring's slots are, in elements.
   --  @param Slots How many slots the ring has.
   --  @param From The position whose slot holds the state to begin from.
   --  @param Count How many records to carry it through.
   --  @param Heads How many heads of a hundred and twenty-eight a slot's
   --  states are, every linear layer's together.
   --  @param All_Slots Whether every state made is written, or the last.
   --  @param Ok True when it ran.
   procedure Replay_States
     (Item  : in out Engine;
      Base  : Model_Runner.Numerics.Element_Count;
      Records : Model_Runner.Numerics.Element_Count;
      Every : Model_Runner.Numerics.Element_Count;
      Slots : Natural;
      From  : Natural;
      Count : Natural;
      Heads : Natural;
      All_Slots : Boolean;
      Ok    : out Boolean);

   --  Whether a check may leave records rather than states: the engine
   --  made the register-held rule both ways and the replay.
   --
   --  @param Item Ready engine.
   --  @return True where Replay_States can make the states again.
   function Replays_States (Item : Engine) return Boolean;

   --  How many submissions the engine has recorded: a caller that leaves
   --  an answer on the device to fetch later asks whether anything went
   --  over since, which would have written where the answer lies.
   --
   --  @param Item Engine.
   --  @return A count that grows by one a submission.
   function Submissions (Item : Engine) return Interfaces.Unsigned_64;

   --  Why the last sequence was refused, where it was: its shape is not
   --  one the steps take; an attention step's packed block is not a
   --  shape the packed kernel reads -- a row, a head or a scale run that
   --  is not a whole number of the words it reads at a time -- or the
   --  context is not on the device at all; or the room for it was not
   --  there. A refusal says False and nothing else at every one of its
   --  many doors, and a layer handed back to the processor for a reason
   --  nobody could read was the whole of a token's cost on a fixture
   --  whose keys are four nibbles wide.
   --  @enum Not_Refused No product-sequence refusal is recorded.
   --  @enum Shape_Refused The requested sequence shape is unsupported or inconsistent.
   --  @enum Packed_Refused The packed cache layout cannot be read by the selected kernel.
   --  @enum Cache_Refused Required context cache storage is unavailable on the device.
   --  @enum Room_Refused Required device working storage could not be reserved.
   type Refusal is
     (Not_Refused, Shape_Refused, Packed_Refused, Cache_Refused,
      Room_Refused);

   --  Return the last product-sequence refusal, or Not_Refused after a successful run.
   --  @param Item Engine.
   --  @return Why the last Run said False, or Not_Refused after one that
   --    said True.
   function Last_Refusal (Item : Engine) return Refusal;

   --  Forget it, before a caller builds a sequence it may not get to run:
   --  a sequence refused while it is built never reaches Run, and the
   --  answer standing there is the one before's.
   --
   --  @param Item Engine.
   procedure Forget_Refusal (Item : in out Engine);

   --  Whether the packed kernel reads a block of this shape -- the rows,
   --  the heads and the scale runs each a whole number of the words it
   --  reads at a time. A caller that finds it does not knows its layer
   --  will be refused and why, which is the one refusal a reader can act
   --  on: the cache was asked for in a shape this device will not read.
   --
   --  @param Item Engine.
   --  @param Packed How the block is packed.
   --  @param Head_Size Elements a key head holds.
   --  @param Value_Size Elements a value head holds.
   --  @param KV_Width Elements a position's keys hold.
   --  @param V_Width Elements a position's values hold.
   --  @return True where the packed kernel takes it.
   function Takes_Packed
     (Item       : Engine;
      Packed     : Packed_Cache;
      Head_Size  : Natural;
      Value_Size : Natural;
      KV_Width   : Natural;
      V_Width    : Natural) return Boolean;

   --  Attend against the cache the device already holds.
   --
   --  As Attend, without the cache crossing the interface: only the queries
   --  go over and only the blend comes back.
   --
   --  @param Item Ready engine with a cache reserved and written.
   --  @param Query This position's queries, one head after another.
   --  @param Heads How many heads.
   --  @param Head_Size How wide a query head is.
   --  @param Value_Size How wide a value head is.
   --  @param Group_Size How many heads share one group of keys and values.
   --  @param First First cached position that may be looked at.
   --  @param Last Last cached position that may be looked at.
   --  @param K_Base Where the keys begin.
   --  @param V_Base Where the values begin.
   --  @param KV_Width How far apart one position's keys are from the next.
   --  @param V_Width How far apart one position's values are from the next.
   --  @param Scale What a score is multiplied by.
   --  @param Cap The bound on a score, or zero for none.
   --  @param Max_Bias How steeply a head's attention falls off with
   --    distance, or zero for a model told where a token is otherwise.
   --  @param Target Receives Positions * Heads * Value_Size values.
   --  @param Ok True when the device computed it.
   --  @param Positions How many positions attend in this call. One while
   --    generating; a prompt's worth while evaluating a batch, whose
   --    queries follow one another in Query and whose blends follow one
   --    another in Target. Position p looks back to Last + p.
   --  @param Window How wide this layer's sliding window is, or zero where
   --    it does not slide one. A batch needs it because every position has
   --    its own first, which First cannot say for more than one of them.
   --  @param Causal True where a position may see only what precedes it,
   --    which is every model that generates. False where it sees the whole
   --    text, and every position of the batch then attends to Last rather
   --    than to Last plus its own place in the batch.
   procedure Attend_Resident
     (Item       : in out Engine;
      Query      : Model_Runner.Numerics.Real_Array;
      Heads      : Natural;
      Head_Size  : Natural;
      Value_Size : Natural;
      Group_Size : Natural;
      First      : Natural;
      Last       : Natural;
      K_Base     : Model_Runner.Numerics.Element_Count;
      V_Base     : Model_Runner.Numerics.Element_Count;
      KV_Width   : Natural;
      V_Width    : Natural;
      Scale      : Model_Runner.Numerics.Real;
      Cap        : Model_Runner.Numerics.Real;
      Target     : out Model_Runner.Numerics.Real_Array;
      Ok         : out Boolean;
      Positions  : Natural := 1;
      Window     : Natural := 0;
      Causal     : Boolean := True;
      Max_Bias   : Model_Runner.Numerics.Real := 0.0);

   --  The widest value head this kernel will take. One wider is refused, and
   --  the caller does it on the processor: a kernel that wrote past what it
   --  kept would be worse than one that says no.
   --
   --  It is the kernel's own `room`, which went from two hundred and
   --  fifty-six to a hundred and twenty-eight when eight queries a block
   --  landed -- the two multiply into a lane's registers -- and this number
   --  stayed behind. For a hundred days a Gemma, whose value heads are two
   --  hundred and fifty-six wide, passed this guard and had the kernel
   --  write past what it kept: the device answered every Gemma in nonsense
   --  while every fixture, four wide, agreed with the processor to the bit.
   --  The shader check proves the words came from the source; nothing
   --  proved this constant did, which is why it now says where it comes
   --  from. Two hundred and fifty-six again now: the kernel's loops stop
   --  at the width they are given and its reduction takes fewer heads a
   --  turn where the head is wide, so a Gemma's heads fit and a narrower
   --  head costs what it cost. The path four at a time keeps its own
   --  bound of a hundred and twenty-eight, `vroom`, and a wider head goes
   --  a word at a time.
   Attention_Room : constant := 256;

   --  Bytes one row of a matrix takes.
   --
   --  @param Packing How the row is packed.
   --  @param Columns Number of columns.
   --  @return The byte count, or zero when the columns do not divide into
   --    blocks the packing is made of.
   function Row_Bytes
     (Packing : Weight_Packing; Columns : Natural)
      return Interfaces.Unsigned_64;

   --  How many matrices the device is holding.
   --
   --  @param Item Engine to inspect.
   --  @return Count of matrices kept.
   function Resident (Item : Engine) return Natural;

   --  How many of the read-ahead's slots hold a copy no sequence has taken
   --  yet: nought once every matrix fetched ahead was named as it was
   --  fetched.
   --
   --  @return Slots in use.
   function Prefetches_Held return Natural;

   --  Whether the device keeps a matrix of this shape under this key: what
   --  a product naming it would find rather than copy.
   --
   --  @param Item Engine to inspect.
   --  @param Key What the matrix is known by.
   --  @param Packing Its format.
   --  @param Rows Rows it holds.
   --  @param Columns Elements a row holds.
   --  @return True where it is kept.
   function Holds
     (Item    : Engine;
      Key     : System.Address;
      Packing : Weight_Packing;
      Rows    : Natural;
      Columns : Natural) return Boolean;

   --  How many bytes those matrices take on the device.
   --
   --  @param Item Engine to inspect.
   --  @return Bytes held.
   function Resident_Bytes (Item : Engine) return Interfaces.Unsigned_64;

   --  How many bytes this engine will hold before it starts giving matrices
   --  back.
   --
   --  A fraction of the largest heap the device reports, because a device is
   --  not the only thing using its memory -- on an integrated part it is the
   --  host's memory and the model is already in it once. Zero when no device
   --  is open, which is also what a caller gets for asking a closed engine
   --  how much it can hold.
   --
   --  @param Item Engine to inspect.
   --  @return Byte budget for resident matrices.
   function Capacity (Item : Engine) return Interfaces.Unsigned_64;

   --  What both heaps the matrices may be held in add up to, whole: the
   --  most the device has for the matrices and everything beside them.
   --
   --  @param Item Engine to inspect.
   --  @return Bytes, or zero for a closed engine.
   function Heaps (Item : Engine) return Interfaces.Unsigned_64;

   --  What the host said at the open the device may take of them, or zero
   --  where it said nothing; see Platform.Device.Budget_Bytes.
   --
   --  @param Item Engine to inspect.
   --  @return Bytes, or zero.
   function Heap_Budget (Item : Engine) return Interfaces.Unsigned_64;

   --  Let the matrices take Bytes, more or less than the budget the engine
   --  opened with: the second heap first, up to all of it, and the first
   --  for the rest, up to all of that. For a caller that has counted what
   --  else the device will hold -- a session's context and states -- in
   --  place of the fixed share's guess.
   --
   --  @param Item Engine to fit.
   --  @param Bytes The budget asked for.
   procedure Fit_Budget
     (Item : in out Engine; Bytes : Interfaces.Unsigned_64);

   --  Give back every buffer kept for reuse: after a batch that streamed
   --  matrices, whose buffers wait for the next of their size, where the
   --  tokens that follow stream none.
   --
   --  @param Item Engine to empty of spares.
   procedure Drop_Spares (Item : in out Engine);

   --  The bytes of the buffers kept for reuse.
   --
   --  @param Item Engine to inspect.
   --  @return Bytes.
   function Spare_Bytes (Item : Engine) return Interfaces.Unsigned_64;

   --  The largest buffer this device will read, in bytes.
   --
   --  The device's own answer, and the bound a single matrix has to fit:
   --  one product's weights reach a shader as one buffer. A caller that
   --  wants to say why a product cannot run -- rather than that it did not
   --  -- asks this and compares.
   --
   --  @param Item Engine to inspect.
   --  @return Bytes, or zero when no device is open.
   function Byte_Limit (Item : Engine) return Interfaces.Unsigned_64;

   --  How many matrices the device is reading where they already are.
   --
   --  A device that shares the host's memory can be handed a pointer to the
   --  weights instead of a copy of them, which is a gigabyte not copied and
   --  a gigabyte not held twice for a model of that size. Not every device
   --  will, and not every pointer can be taken, so this is what actually
   --  happened rather than what was asked for.
   --
   --  @param Item Engine to inspect.
   --  @return Count of matrices taken where they lie.
   function Imported (Item : Engine) return Natural;

   --  Give back every copy the device holds of one matrix, once nothing in
   --  flight reads it: for a matrix the caller will not ask for again,
   --  whose room is wanted for something else now rather than when the
   --  budget next runs short and the least used goes.
   --
   --  @param Item The engine.
   --  @param Key Where the matrix's bytes lie, as it was taken by.
   procedure Give_Back_Matrix (Item : in out Engine; Key : System.Address);

   --  How many matrices have been given back to make room for others.
   --
   --  Zero for a model that fits, and a number that rises with every token
   --  for one that does not: a matrix given back is a matrix uploaded again
   --  the next time a token needs it. It is the difference between a device
   --  that is computing and one that is being handed the same weights over
   --  and over, and it was silent before it was counted.
   --
   --  @param Item Engine to inspect.
   --  @return Count of matrices released to make room.
   function Given_Back (Item : Engine) return Natural;

   --  How many matrices have been copied to the device for one run alone
   --  and given back after it: a mixture's stack the budget leaves to be
   --  streamed, or one a step names other than as it was held -- the same
   --  weights under a second shape, copied again every token.
   --
   --  @param Item Engine to inspect.
   --  @return Count of such copies since the engine opened.
   function Streamed_Copies (Item : Engine) return Natural;

   --  How many times a weight was copied to the device since it opened:
   --  once a matrix for a model the device holds, and again only for what
   --  is streamed.
   --
   --  @param Item Engine.
   --  @return Count of copies.
   function Weight_Copies (Item : Engine) return Natural;

   --  How many bytes of context the device is holding.
   --
   --  Zero when the device holds none, which is a different thing from
   --  holding no weights and is the one this program could not say. A
   --  device that has the weights and not the context computes the products
   --  there and attends here, and the only sign of it from outside is that
   --  a run spends processor time it should not need.
   --
   --  @param Item Engine to ask.
   --  @return Bytes of key and value cache resident, or zero for none.
   function Cached_Bytes (Item : Engine) return Interfaces.Unsigned_64;

   --  And how many bytes the room a hybrid's rings of states are seated
   --  in takes, which is the other thing a session holds on the device
   --  and the one a run said nothing about: a ring is every linear
   --  layer's memories and states for as many slots as a session keeps,
   --  tens of megabytes on a model of a few hundred million weights, and
   --  a round of sessions holds one apiece.
   --
   --  @param Item Engine to ask.
   --  @return Bytes of that room, or zero where none is taken.
   function State_Room_Bytes (Item : Engine) return Interfaces.Unsigned_64;

   --  How many values that cache holds room for: the count Reserve was
   --  last asked for and met, keys and values together. The bytes are
   --  more than four times it, since a half-precision copy of every
   --  value lies past the values, so a caller placing something in the
   --  cache by element counts from this and not from the bytes.
   --
   --  @param Item Engine to ask.
   --  @return Values the cache holds room for, or zero for none.
   function Cached_Elements
     (Item : Engine) return Model_Runner.Numerics.Element_Count;

   --  How many matrices one engine will keep, as a count.
   --
   --  Two bounds decide residency and the tighter one wins: this count, and
   --  the byte budget. IT WAS 4,096, AND THE COMMENT HERE SAID THAT WAS
   --  HIGH ENOUGH FOR THE BYTE BUDGET TO BE WHAT ACTUALLY DECIDES. It was
   --  not. A dense model of a few dozen layers has some hundreds of
   --  matrices; a mixture of experts has three a layer FOR EVERY EXPERT,
   --  and the engine takes each expert as its own matrix because that is
   --  what reading eight of a hundred and twenty-eight means. Forty-eight
   --  layers of a hundred and twenty-eight experts is eighteen thousand
   --  four hundred and thirty-two, and at four thousand the count bound
   --  first with two and a half gigabytes of a six-gigabyte budget unspent.
   --  See the README's `### A mixture of experts and a bound on a count`.
   --
   --  It is reported beside the count held, so that a run the count stops
   --  says so rather than printing a number that happens to be its own
   --  bound.
   Max_Resident : constant := 32_768;

   --  Keeping the device's clock up while the processor works.
   --
   --  An integrated part clocks itself by how busy it has lately been. A
   --  split mixture leaves the device idle while the processor takes each
   --  layer's experts, so the part never leaves its lowest clock, and the
   --  half of every layer the device does runs there: qwen3.6-35b-a3b's
   --  device sat at 800 MHz of 2,700 for a whole run. The keeper is a
   --  second device on the same part, with one small kernel of arithmetic
   --  it submits again and again while the engine has lately said it is
   --  working, and not otherwise; a device of its own, so that its work
   --  never waits in the engine's queue.

   --  Make the keeper on a context of its own, opened on the same part as
   --  the engine's. Ready is False where the device would not have it,
   --  and then nothing is kept.
   --
   --  @param On Open context of the keeper's own, on the engine's part.
   --  @param Ready True when the keeper was made.
   procedure Open_Keeper (On : Context; Ready : out Boolean);

   --  Stop it, wait for its last round, and give back what it holds.
   procedure Close_Keeper;

   --  The engine is working: keep the clock up for a little while.
   --  Nothing when there is no keeper. Cheap enough to say every layer.
   procedure Keep_Clock;

   --  How many rounds the keeper has run since it was opened.
   --
   --  @return The count, from nought at Open_Keeper.
   function Keeper_Rounds return Natural;

private

   --  One descriptor set for every product a sequence may hold.
   --
   --  A descriptor update is not recorded into a command buffer: it takes
   --  effect when the buffer is submitted. With one set, two dispatches
   --  recorded together would both read whatever the last update named, so
   --  a sequence could never be more than a run of separate submissions.
   --  A set per step is what lets one command buffer hold them all, and
   --  they are allocated once with the engine rather than per sequence
   --  because allocating from a pool is the kind of work this exists to
   --  keep out of a layer.
   type Set_Array is array (1 .. Sequence_Limit) of System.Address;

   --  What fraction of each heap the resident matrices may take, as a
   --  numerator over a denominator. Seven eighths: the rest is for the
   --  cache, the vector and result buffers, the rings and the driver's own
   --  allocations, none of which this measures -- two gigabytes on the
   --  780M's two heaps of 5.3 and 10.5 GiB. It was three quarters, which
   --  left four, and a 14 GB mixture (qwen3.6-35B-A3B at IQ3_XXS) went
   --  piecemeal for want of the difference: 17.2 tokens a second with its
   --  experts on the processor, 33.3 whole on the device.
   Budget_Share : constant := 7;
   Budget_Whole : constant := 8;

   --  The heaps the weights may be held in: the one the upload kind draws
   --  from, and a second the device may offer, as Context.Second_Kind
   --  describes it. Each has its own share of its own heap, and a matrix
   --  is taken out of the first that has room for it.
   type Tier_Index is range 1 .. 2;
   type Tier_Bytes_Array is array (Tier_Index) of Interfaces.Unsigned_64;

   type Held_Matrix is record
      Key    : System.Address := System.Null_Address;
      Buffer : System.Address := System.Null_Address;
      Memory : System.Address := System.Null_Address;
      Bytes  : Interfaces.Unsigned_64 := 0;

      --  What was uploaded, not just how much of it. An address and a byte
      --  count do not name a matrix: a twelve by two hundred and fifty-six
      --  matrix of half-precision values and one of brain floats are the
      --  same length at the same place and decode to different numbers, and
      --  so are a twelve by two hundred and fifty-six and a six by five
      --  hundred and twelve of the same format.
      --
      --  Found by a test that ran every format in turn through storage of
      --  the same size: the allocator handed back the address it had just
      --  taken, and the device answered the second format with the first
      --  one's weights. What is still not covered, and cannot be from here,
      --  is a caller that frees a matrix and puts another of exactly this
      --  shape and format at the same address. In this program the weights
      --  live as long as the model does, so that does not arise; a caller
      --  for whom it would has to say so by passing a null key.
      Packing : Weight_Packing := Values_F32;
      Rows    : Natural := 0;
      Columns : Natural := 0;

      --  When this was last multiplied by, as a count of products. What
      --  makes the one given back the one least recently wanted, rather
      --  than whichever happens to be first.
      Used_At : Interfaces.Unsigned_64 := 0;

      --  Where the matrix begins inside the buffer. Zero for a matrix
      --  copied in, and the distance from a page boundary for one the
      --  device took where it already was -- which can also be zero, when
      --  the weights happen to start on one, so the flag below says which
      --  of the two this is rather than the number.
      Base    : Interfaces.Unsigned_64 := 0;
      Own     : Boolean := False;

      --  Which of the two heaps the memory came out of, one or two, so
      --  that giving it back returns the bytes to the heap that lent them.
      --  Meaningless for an imported matrix, which took neither.
      Tier    : Tier_Index := 1;

      --  Where the host may write it, kept rather than asked for.
      --
      --  The upload mapped the memory, copied and unmapped it, once for
      --  every matrix: three hundred and ninety times a generated token on
      --  a model that does not fit, on the same memory objects over and
      --  over now that a buffer given back is kept. The cache has been
      --  mapped once and held since it was written; this is the same, for
      --  the one thing that still asked the driver every time.
      --
      --  Null for an imported matrix, which is the host's own memory and
      --  was never mapped.
      Mapped  : System.Address := System.Null_Address;

      --  Where this entry sits in the order of last use, and in the chain
      --  of slots nothing is in.
      --
      --  Both were a walk of the whole table: the lookup asked every entry
      --  whether it was the one wanted, and the eviction asked every entry
      --  whether it was the oldest. A mixture's prompt does eighteen
      --  thousand of each over a table twelve thousand long, and the
      --  measurement that found it is that THE PROMPT GOT FASTER AS THE
      --  BUDGET SHRANK -- 23.57 tokens a second at two gigabytes against
      --  18.25 at eight, with more of the model resident. Nothing about
      --  memory does that; a list walked from one end does.
      --
      --  Newer and Older put the entries in one order of use, so the
      --  oldest is where the chain ends rather than where a walk finds it.
      --  Next_Free chains the slots nothing is in, so an entry keeps its
      --  slot for as long as it lives and the index below never has to be
      --  told that something moved.
      Newer     : Natural := 0;
      Older     : Natural := 0;
      Next_Free : Natural := 0;
   end record;

   type Held_Array is array (1 .. Max_Resident) of Held_Matrix;

   --  How many buffers may be held back for reuse.
   --
   --  Small on purpose: the loop this exists for gives one back and takes
   --  one, so what it needs is a handful and what a larger number would buy
   --  is device memory sitting idle. A model whose matrices are all
   --  different sizes finds nothing to reuse and pays what it always paid.
   --  A model that streams every matrix of its layers (Qwen4 on the device,
   --  Prefetch's Fit) keeps two layers' worth, some forty, up to Max_Spare;
   --  any other buffer is kept while fewer than Plain_Spare are.
   Max_Spare   : constant := 128;
   Plain_Spare : constant := 64;

   type Spare_Buffer is record
      Buffer : System.Address := System.Null_Address;
      Memory : System.Address := System.Null_Address;
      Bytes  : Interfaces.Unsigned_64 := 0;
      Mapped : System.Address := System.Null_Address;
      Tier   : Tier_Index := 1;
   end record;

   type Spare_Array is array (1 .. Max_Spare) of Spare_Buffer;

   --  Where a matrix is held, found by what identifies it.
   --
   --  Open addressing over the key's own address, twice the table so it is
   --  never more than half full and a probe is short. Zero is an empty
   --  slot; anything else is a place in Kept.
   Index_Slots : constant := 2 * Max_Resident;

   type Index_Array is array (0 .. Index_Slots - 1) of Natural;

   --  The few-position pipelines, by head width (sixty-four, eighty, a
   --  hundred and twenty-eight, two hundred and fifty-six) and by
   --  subgroups a workgroup (one, two, four).
   type Few_Lines is
     array (1 .. 4, 1 .. 3) of System.Address;

   --  Room for the tiles made for one format each.
   Special_Most : constant := 192;
   type Special_Lines is array (1 .. Special_Most) of System.Address;
   type Special_Packings is array (1 .. Special_Most) of Weight_Packing;

   type Tile_Policy_State is record
      Mid_Ready      : Boolean := False;
      Mid_Wide_Ready : Boolean := False;
      Wider_Ready    : Boolean := False;
      Narrow_Run     : Boolean := False;
      Route_Keeps    : Boolean := False;
   end record;

   type Engine is limited record
      Reference_Packing_Reused : Natural := 0;
      Reference_Packing_Barriers_Avoided : Natural := 0;
      --  Authority over the package-wide Vulkan and worker state. Only the
      --  Engine that owns the slot may operate or release that state.
      Owns_Slot : Boolean := False;

      Launch : Model_Runner.Platform.Device.Tuning.Launch_Choices :=
        Model_Runner.Platform.Device.Tuning.Default_Choices;
      Tile_Plan : Tile_Policy_State;

      --  Where the last Run told to leave its answers left the first.
      Kept_At : System.Address := System.Null_Address;

      --  The instance every entry point this engine uses is found through.
      --  An engine outlives no instance and each names its own.
      Instance : System.Address := System.Null_Address;

      --  The device this belongs to, and the queue work goes to. Copies of
      --  what the context holds: an engine outlives no context, and holding
      --  them saves reaching back through one on every call.
      Logical : System.Address := System.Null_Address;
      Queue   : System.Address := System.Null_Address;
      Family  : Natural := 0;
      Upload  : Natural := 0;

      --  Why the last sequence was refused, as Last_Refusal says.
      Refused : Refusal := Not_Refused;

      --  The kind a buffer the processor reads back is allocated out of.
      --  What the context chose, and the same as Upload on a device with no
      --  cached kind to choose.
      Download : Natural := 0;

      --  Made once, in this order, and released in the reverse of it.
      Shader     : System.Address := System.Null_Address;

      --  The second kernel: the middle of a gated feed-forward. It takes the
      --  same descriptor layout and the same push constants as the first --
      --  three storage buffers and a block of six words -- so it shares the
      --  pipeline layout and needs only its own module and pipeline.
      Blender    : System.Address := System.Null_Address;
      Native_Blender : System.Address := System.Null_Address;

      --  The third kernel: one position attending to everything the cache
      --  holds. It shares the layout too -- three storage buffers, with the
      --  keys and values in one of them, and the same push-constant range.
      Attender   : System.Address := System.Null_Address;

      --  The packed attention kernel, over a cache of bytes or nibbles
      --  and scales, and its pipeline. Allowed to fail on their own: a
      --  device without them attends a packed session on the host.
      Packed_Attend : System.Address := System.Null_Address;
      Packed_Line   : System.Address := System.Null_Address;
      --  Fixed one-row subgroup compilation, for relative attention whose
      --  workgroup has exactly one live query/head row.
      Packed_Single : System.Address := System.Null_Address;
      Packed_Single_Line : System.Address := System.Null_Address;
      Packed_Head_128 : System.Address := System.Null_Address;
      Packed_Head_128_Line : System.Address := System.Null_Address;
      Packed_Wave_128 : System.Address := System.Null_Address;
      Packed_Wave_128_Line : System.Address := System.Null_Address;

      --  And the kernel that packs a step's rows into such a cache, with
      --  its pipeline: the placing step of a packed session's sequence.
      Packer        : System.Address := System.Null_Address;
      Pack_Line     : System.Address := System.Null_Address;

      --  The two again compiled without subgroup operations, for a device
      --  that offers none to a compute shader -- and for a test on one
      --  that does. Plain_Packing says which pair is bound.
      Packed_Plain      : System.Address := System.Null_Address;
      Packed_Plain_Line : System.Address := System.Null_Address;
      Packer_Plain      : System.Address := System.Null_Address;
      Pack_Plain_Line   : System.Address := System.Null_Address;
      Plain_Packing     : Boolean := False;

      --  And the one that unpacks a layer of it into the half-precision
      --  copy for a batch, with its pipeline.
      Unpacker      : System.Address := System.Null_Address;
      Unpack_Line   : System.Address := System.Null_Address;

      --  The same kernel compiled with SUBGROUPS, where the device says a
      --  compute shader may reduce across a subgroup. Its tile reductions
      --  are one instruction each instead of sixty-four serial reads a
      --  lane; everything else in it is the same text. Null where the
      --  device said no, and the third kernel then answers every call.
      Grouped    : System.Address := System.Null_Address;

      --  And the same source again with QUERY_TILE, where a workgroup
      --  answers a block of query positions rather than one and the key it
      --  reads is multiplied into every query of the block. Bound only
      --  where there are at least Query_Block positions to answer; below
      --  that a block is mostly padding and the kernel above is better.
      Query_Tile : System.Address := System.Null_Address;

      --  And attention through the matrix instruction, where the device
      --  offers it. Null on a device that does not.
      Attend_Matrix : System.Address := System.Null_Address;
      Attend_Matrix_Wide : System.Address := System.Null_Address;
      Attend_Matrix_Mid : System.Address := System.Null_Address;
      Attend_Matrix_Wider : System.Address := System.Null_Address;
      Attend_Split : System.Address := System.Null_Address;
      Attend_Split_Narrow : System.Address := System.Null_Address;
      Attend_Split_Mid : System.Address := System.Null_Address;
      Attend_Split_Wider : System.Address := System.Null_Address;

      --  And attention_latent.comp: an absorbed latent's one key-value
      --  head, past the matrix kernels' widest, read by every query head
      --  of its group at once.
      Attend_Latent : System.Address := System.Null_Address;
      Attend_Latent_Batch : System.Address := System.Null_Address;
      Attend_Latent_Split : System.Address := System.Null_Address;
      Attend_Latent_Packed : System.Address := System.Null_Address;

      --  The fourth and fifth kernels, which go together and are made only
      --  where the device offers the matrix instruction: a tile of the
      --  answer at a time, and the copy of the batch in half precision that
      --  its operand has to be. Null everywhere else, and every product
      --  then goes to the first kernel as it always did.
      Matrix     : System.Address := System.Null_Address;
      Halver     : System.Address := System.Null_Address;

      --  The row product again, compiled from the same source with SINGLE,
      --  which sets its group to one. A generated token is one vector, and
      --  the wide kernel carries eight accumulators and eight kilobytes of
      --  shared memory for a reduction seven eighths of which is discarded.
      --  Null if the device refused it, which leaves a batch of one on the
      --  wide kernel exactly as before.

      --  And a third time with WIDER, which sets its group to sixteen. A
      --  round of nine to thirty-one sequences is two dispatches on the
      --  eight-wide kernel and therefore two passes over every weight in
      --  the model, which is what made a round of nine cost what a round of
      --  sixteen costs. Null if the device refused it, which puts those
      --  counts back on two passes and changes nothing else.

      --  And the four-wide one, for the counts between the single kernel
      --  and the eight-wide one.

      --  And the sixth: the same tile, compiled from the same source with
      --  MORE_FORMATS, decoding the nine formats the fourth leaves out.
      --  Two pipelines rather than one that decodes them all, because a
      --  pipeline's registers are allocated for every branch in it and the
      --  fourteen-branch shader cost the six formats a fifth of their speed
      --  with the other eight unreachable. Null if the device took the
      --  first and refused this one, which leaves the eight where they
      --  were and does not disturb the six.
      Extra      : System.Address := System.Null_Address;

      --  And the same two again with a tile a quarter as wide, for a batch
      --  too small to fill the one above. A tile costs what its width
      --  costs whether the batch fills it or not, so a round of seventeen
      --  sequences through a hundred-and-twenty-eight-wide tile pays for a
      --  hundred and eleven vectors of zeros. Null if the device refused
      --  them, which leaves those counts on the wide tile.
      --  Attention again, compiled to read the half-precision copy of the
      --  cache that place.comp already writes. It is what a round binds:
      --  the matrix kernel reads that copy and a round cannot use it, so
      --  until now a round read a cache twice the size it needed to.
      Halver_Attend : System.Address := System.Null_Address;

      --  And once more with GROUPED, where a workgroup answers a bundle of
      --  heads rather than one. A model with grouped queries gives several
      --  heads one group of keys and values, and a workgroup a head reads
      --  that group's slice once for each head that wants it.
      Bundled_Attend : System.Address := System.Null_Address;

      --  attention_token.comp: a token's group of heads, a lane its own
      --  positions, as llama.cpp's flash attention reads them.
      Token_Attend : System.Address := System.Null_Address;
      Packed_Token_Attend : System.Address := System.Null_Address;

      --  And GROUPED over the cache proper, for a generated token. A
      --  token's workgroup was a head, and a head reads its group's keys
      --  and values whole: with eight heads to a group the cache crossed
      --  eight times a layer, and the device's clock put attention at a
      --  third of a layer at thirteen hundred positions. A bundle reads
      --  it twice, in the precision the token's answer is published in.
      Exact_Bundled_Attend : System.Address := System.Null_Address;
      Exact_Paired_Attend  : System.Address := System.Null_Address;

      Narrow     : System.Address := System.Null_Address;

      --  And the wider tile's three, for a batch past a hundred and
      --  twenty-eight vectors: two hundred and fifty-six a tile.
      Wider       : System.Address := System.Null_Address;
      Wider_More  : System.Address := System.Null_Address;
      Wider_Low   : System.Address := System.Null_Address;
      Wider_Line      : System.Address := System.Null_Address;
      Wider_More_Line : System.Address := System.Null_Address;
      Wider_Low_Line  : System.Address := System.Null_Address;

      --  And the narrow tile's three at sixty-four vectors, for a batch of
      --  thirty-three to sixty-four: all three or none in use.
      Mid       : System.Address := System.Null_Address;
      Mid_More  : System.Address := System.Null_Address;
      Mid_Low   : System.Address := System.Null_Address;
      Mid_Line      : System.Address := System.Null_Address;
      Mid_More_Line : System.Address := System.Null_Address;
      Mid_Low_Line  : System.Address := System.Null_Address;

      --  And at ninety-six, for a batch of sixty-five to ninety-six.
      Mid_Wide       : System.Address := System.Null_Address;
      Mid_Wide_More  : System.Address := System.Null_Address;
      Mid_Wide_Low   : System.Address := System.Null_Address;
      Mid_Wide_Line      : System.Address := System.Null_Address;
      Mid_Wide_More_Line : System.Address := System.Null_Address;
      Mid_Wide_Low_Line  : System.Address := System.Null_Address;

      --  And the taps' two heights of the first tile; see Tap_Line.
      Tap_Short      : System.Address := System.Null_Address;
      Tap_Tall       : System.Address := System.Null_Address;
      Tap_Short_Line : System.Address := System.Null_Address;
      Tap_Tall_Line  : System.Address := System.Null_Address;
      Narrow_More : System.Address := System.Null_Address;
      Listed_Tile : System.Address := System.Null_Address;
      Listed_Tile_More : System.Address := System.Null_Address;
      --  And the same compiled to read Q5_0 a step ahead (Q50_AHEAD).
      Listed_Tile_Five : System.Address := System.Null_Address;
      Listed_Tile_Wide : System.Address := System.Null_Address;
      Listed_Tile_Wide_More : System.Address := System.Null_Address;

      --  And the normalization, which is here for the submission it saves
      --  rather than for itself: a layer normalizes twice and the host
      --  doing it is the host needing the products back.
      Normer     : System.Address := System.Null_Address;

      --  The normalization again, writing its answer rounded to bytes as
      --  well, for the integer walks that read it; see Round_Walks.
      Round_Normer : System.Address := System.Null_Address;
      Turner     : System.Address := System.Null_Address;
      Placer     : System.Address := System.Null_Address;

      --  place.comp compiled with FETCH: cached rows read back.
      Fetcher    : System.Address := System.Null_Address;

      --  A mixture's routing and its weighted sum, the two steps that let
      --  a mixture layer be one submission: without them the host chose
      --  the experts between two and summed them after a third.
      Router     : System.Address := System.Null_Address;
      Mixer      : System.Address := System.Null_Address;

      --  And the one that adds each expert's bias to a gathered product's
      --  answers, for the mixture that carries them.
      Biaser     : System.Address := System.Null_Address;
      Picker     : System.Address := System.Null_Address;
      Assembler  : System.Address := System.Null_Address;
      Conver     : System.Address := System.Null_Address;
      Rwkver     : System.Address := System.Null_Address;
      Wkver      : System.Address := System.Null_Address;
      Mambaer    : System.Address := System.Null_Address;
      Qwen4er    : System.Address := System.Null_Address;
      Qwen4_Selecter : System.Address := System.Null_Address;
      Scanner    : System.Address := System.Null_Address;
      Scanner1   : System.Address := System.Null_Address;
      Ruler      : System.Address := System.Null_Address;
      Held_Ruler : System.Address := System.Null_Address;
      Single_Ruler : System.Address := System.Null_Address;
      Replayer     : System.Address := System.Null_Address;

      --  The heads of a layer's queries or keys made ready in one step --
      --  normalized where the architecture says, turned, and the keys and
      --  values placed in the cache -- which is six dispatches a layer as
      --  two.
      Header     : System.Address := System.Null_Address;

      --  merge.comp: the slices of a split attention put together.
      Merger     : System.Address := System.Null_Address;

      --  invert.comp: a batch's routing turned into each expert's run.
      Inverter   : System.Address := System.Null_Address;

      --  thin.comp: a few binary32 rows against a few vectors, a
      --  workgroup a row.
      Thinner    : System.Address := System.Null_Address;
      F32_Tiler  : System.Address := System.Null_Address;

      --  fold.comp: a gathered product read down its columns.
      Folder     : System.Address := System.Null_Address;

      Set_Layout : System.Address := System.Null_Address;
      Layout     : System.Address := System.Null_Address;
      Pipeline   : System.Address := System.Null_Address;
      Blend_Line : System.Address := System.Null_Address;
      Native_Blend_Line : System.Address := System.Null_Address;
      Attend_Line : System.Address := System.Null_Address;
      Matrix_Line : System.Address := System.Null_Address;
      Halve_Line  : System.Address := System.Null_Address;
      Extra_Line  : System.Address := System.Null_Address;
      Halved_Line : System.Address := System.Null_Address;
      Bundle_Line : System.Address := System.Null_Address;
      Exact_Bundle_Line : System.Address := System.Null_Address;
      Pair_Bundle_Line  : System.Address := System.Null_Address;
      Whole_Bundle_Line : Whole_Lines := [others => System.Null_Address];

      --  And at a whole group of five, six or seven, as the exact bundle
      --  has: a group neither four nor eight divides read its keys and
      --  values once a head out of the copy.
      Whole_Halved_Line : Whole_Lines := [others => System.Null_Address];

      --  And its pipelines, a group of one to eight heads at a head of 64
      --  or 128.
      Token_Lines : Token_Line_Array := [others => [others => System.Null_Address]];
      Packed_Token_Lines : Token_Line_Array :=
        [others => [others => System.Null_Address]];
      Halves : Boolean := False;

      --  And whether a batch is kept off the matrix instruction, as
      --  Prefer_Exact_Attention says.
      Exact_Attention : Boolean := False;
      Narrow_Line : System.Address := System.Null_Address;
      Narrow_More_Line : System.Address := System.Null_Address;

      --  The wide tile compiled once more at thirty-two vectors a tile,
      --  for listed products: a run of thirty-two in a tile of a hundred
      --  and twenty-eight is three quarters padding the instruction
      --  multiplies all the same.
      Listed_Line : System.Address := System.Null_Address;
      Listed_More_Line : System.Address := System.Null_Address;
      Listed_Five_Line : System.Address := System.Null_Address;

      --  And again at sixty-four, for runs long enough to fill it, in the
      --  two compilations that are not the low-bit one.
      Listed_Wide_Line : System.Address := System.Null_Address;
      Listed_Wide_More_Line : System.Address := System.Null_Address;

      --  The tile's LOW_BITS compilation, in the three widths the others
      --  come in, for the twelve low-bit packings; each null leaves those
      --  formats' batches on the row product.
      Low_Tile        : System.Address := System.Null_Address;
      Narrow_Low      : System.Address := System.Null_Address;
      Listed_Tile_Low : System.Address := System.Null_Address;
      Low_Tile_Line   : System.Address := System.Null_Address;
      Narrow_Low_Line : System.Address := System.Null_Address;
      --  The tiles made again for one format each, as they are first
      --  asked for: see Specialized_Tile.
      Special_Base    : Special_Lines := [others => System.Null_Address];
      Special_Line    : Special_Lines := [others => System.Null_Address];
      Special_Packing : Special_Packings := [others => Values_F32];
      Special_Count   : Natural := 0;
      Listed_Low_Line : System.Address := System.Null_Address;
      --  One for every count a round may bring, up to the eight-wide
      --  kernel, indexed by that count. A pipeline is cheap now the words
      --  are one module and the width is a constant it is told; what these
      --  buy is that a round of five stops paying for eight.
      Row_Lines : Row_Line_Array := [others => System.Null_Address];

      Half_Group_Line : System.Address := System.Null_Address;

      --  The super-block row product -- a workgroup of thirty-two, llama.cpp's
      --  vectorized k-quant decode -- and its own module, made only where the
      --  device runs a compute shader at a subgroup of thirty-two. Bound for a
      --  Q4_K generating a token; null elsewhere.
      Wave_Shader : System.Address := System.Null_Address;
      Wave_Line   : System.Address := System.Null_Address;

      --  The same for Q5_K, whose decode carries the fifth-bit mask.
      Wave_Shader5 : System.Address := System.Null_Address;
      Wave_Line5   : System.Address := System.Null_Address;

      --  And for Q6_K, six bits an element and a signed scale a sub-block.
      Wave_Shader6 : System.Address := System.Null_Address;
      Wave_Line6   : System.Address := System.Null_Address;

      --  Q4_K's, Q5_K's and Q6_K's compilations over a few positions at
      --  once, a pipeline a count: a check round's products, each weight
      --  decoded once for every position.
      Many_Shader4 : System.Address := System.Null_Address;
      Many_Shader5 : System.Address := System.Null_Address;
      Many_Shader6 : System.Address := System.Null_Address;
      Many_Lines4  : Many_Array := [others => System.Null_Address];
      Many_Lines5  : Many_Array := [others => System.Null_Address];
      Many_Lines6  : Many_Array := [others => System.Null_Address];

      --  Q4_K's gate and up at once with the unit between them, for one
      --  position and for a few; see Add_Gated_Pair.
      Glu_Shader       : System.Address := System.Null_Address;
      Glu_Line         : System.Address := System.Null_Address;
      Glu_Many_Shader  : System.Address := System.Null_Address;
      Glu_Many_Lines   : Many_Array := [others => System.Null_Address];

      --  The two few-position Q4_K walks again over activations rounded to
      --  bytes, and the kernel that rounds them; see Round_Walks. Made
      --  where the device has the integer dot.
      Dots_Shader      : System.Address := System.Null_Address;
      Dots_Lines       : Many_Array := [others => System.Null_Address];
      Dots_Shader5     : System.Address := System.Null_Address;
      Dots_Lines5      : Many_Array := [others => System.Null_Address];
      Dots_Shader6     : System.Address := System.Null_Address;
      Dots_Lines6      : Many_Array := [others => System.Null_Address];
      Glu_Dots_Shader  : System.Address := System.Null_Address;
      Glu_Dots_Lines   : Many_Array := [others => System.Null_Address];
      Reference_Shader : System.Address := System.Null_Address;
      Reference_Line : System.Address := System.Null_Address;
      --  Four prompt queries reuse each decoded native reference block.
      --  A missing pipeline keeps the original one-query product path.
      Reference_Batch_Shader : System.Address := System.Null_Address;
      Reference_Batch_Line : System.Address := System.Null_Address;
      Reference_GSQ_Shader : System.Address := System.Null_Address;
      Reference_GSQ_Line : System.Address := System.Null_Address;
      Reference_IQ3_S_Shader : System.Address := System.Null_Address;
      Reference_IQ3_S_Line : System.Address := System.Null_Address;
      Reference_Round_Shader : System.Address := System.Null_Address;
      Reference_Round_Line : System.Address := System.Null_Address;
      Reference_Activation_Shader : System.Address := System.Null_Address;
      Reference_Activation_Line : System.Address := System.Null_Address;
      Round_Shader     : System.Address := System.Null_Address;
      Round_Line       : System.Address := System.Null_Address;
      Rounding         : Walk_Rounding := Rounds_None;

      --  Where the rounded activations lie: eight positions' bytes and
      --  their scales, nine bytes a column. Taken the first time a
      --  sequence rounds.
      Round_Buffer     : System.Address := System.Null_Address;
      Round_Memory     : System.Address := System.Null_Address;
      Long_Shader6 : System.Address := System.Null_Address;
      Long_Line6   : System.Address := System.Null_Address;
      Mid_Shader6  : System.Address := System.Null_Address;
      Mid_Line6    : System.Address := System.Null_Address;
      Long_Shader  : System.Address := System.Null_Address;
      Long_Line    : System.Address := System.Null_Address;
      Long_Shader5 : System.Address := System.Null_Address;
      Long_Line5   : System.Address := System.Null_Address;

      --  And the twelve low-bit formats: one source, row_product_wave_low,
      --  compiled once a format, each with its decode and codebook alone.
      Low_Wave_Shaders : Low_Address_Array := [others => System.Null_Address];
      Low_Wave_Lines   : Low_Address_Array := [others => System.Null_Address];

      --  Every one of those compilations, and the two IQ4 formats', Q2_K's,
      --  Q3_K's and the four older formats', made again over two, three or
      --  four vectors at once -- a drafted round's check -- by its second
      --  constant.
      Wave_Multi_Lines : Wave_Multi_Table :=
        [others => [others => System.Null_Address]];

      --  IQ4_NL's, IQ4_XS's and MXFP4's few-vector walks again as integers,
      --  their table's values being whole numbers a byte holds; see
      --  Round_Walks.
      Dots_Wave_Shaders : Packing_Address_Array := [others => System.Null_Address];
      Dots_Multi_Lines  : Wave_Multi_Table :=
        [others => [others => System.Null_Address]];

      --  And Q8_0, on the same kernel compiled for it.
      Q8_Wave_Shader : System.Address := System.Null_Address;
      --  And its four-row compilation, which short rows take.
      Q8_Short_Shader : System.Address := System.Null_Address;
      Q8_Short_Line   : System.Address := System.Null_Address;
      Q8_Wave_Line   : System.Address := System.Null_Address;

      --  And the same walk over two, three or four vectors at once, for a
      --  drafted round's check.
      Q8_Multi_Shaders : Q8_Array := [others => System.Null_Address];
      Q8_Multi_Lines   : Q8_Array := [others => System.Null_Address];

      --  Q8_0's gate and up at once, for one position -- long rows and
      --  short -- and for a few; see Add_Gated_Pair.
      Q8_Glu_Shader       : System.Address := System.Null_Address;
      Q8_Glu_Line         : System.Address := System.Null_Address;
      Q8_Glu_Short_Shader : System.Address := System.Null_Address;
      Q8_Glu_Short_Line   : System.Address := System.Null_Address;
      Q8_Glu_Multi_Shaders : Multi_Array := [others => System.Null_Address];
      Q8_Glu_Multi_Lines   : Multi_Array := [others => System.Null_Address];

      --  And both again over activations rounded to bytes; see Round_Walks.
      Q8_Dots_Shaders     : Q8_Array := [others => System.Null_Address];
      Q8_Dots_Lines       : Q8_Array := [others => System.Null_Address];
      Q8_Glu_Dots_Shaders : Multi_Array := [others => System.Null_Address];
      Q8_Glu_Dots_Lines   : Multi_Array := [others => System.Null_Address];

      --  And the two IQ4 formats, the same way: each read through its table
      --  of sixteen values, IQ4_XS with its sub-block scales beside.
      NL_Wave_Shader : System.Address := System.Null_Address;
      NL_Wave_Line   : System.Address := System.Null_Address;
      MX_Wave_Shader : System.Address := System.Null_Address;
      MX_Wave_Line   : System.Address := System.Null_Address;

      --  And MXFP4's gathered gate and up at once, for one position: a
      --  mixture's two arms, their biases and its unit as one step.
      MX_Glu_Shader : System.Address := System.Null_Address;
      MX_Glu_Line   : System.Address := System.Null_Address;
      XS_Wave_Shader : System.Address := System.Null_Address;
      XS_Wave_Line   : System.Address := System.Null_Address;

      --  And Q2_K and Q3_K, a lane a sub-block: the generic row kernel's
      --  eight lanes a row read a Q2_K model seven per cent behind
      --  llama.cpp's generation, three quarters of it Q3_K.
      Q2K_Wave_Shader : System.Address := System.Null_Address;
      Q2K_Wave_Line   : System.Address := System.Null_Address;
      Q3K_Wave_Shader : System.Address := System.Null_Address;
      Q3K_Wave_Line   : System.Address := System.Null_Address;

      --  And Q4_0, Q4_1, Q5_0 and Q5_1, read as IQ4_NL is: the generic row
      --  kernel read falcon's Q5_0 and Q5_1 at four fifths of llama.cpp's
      --  rate.
      Legacy_Wave_Shaders : Legacy_Address_Array :=
        [others => System.Null_Address];
      Legacy_Wave_Lines   : Legacy_Address_Array :=
        [others => System.Null_Address];

      --  And binary16 and brain float, a sixteen-byte load a lane
      --  (row_product_half.comp): the generic kernel's two bytes at
      --  a time read LFM3's BF16 feed-forward at 44 GB/s.
      Half_Wave_Shaders : Half_Address_Array :=
        [others => System.Null_Address];
      Half_Wave_Lines   : Half_Address_Array :=
        [others => System.Null_Address];

      Wide_Line   : System.Address := System.Null_Address;

      --  The row product's LOW_BITS compilation and its pipelines, one for
      --  each the first compilation has -- the plain one, one a count, and
      --  the wide one -- so a low-bit product binds the same shape of
      --  kernel a sixteen-format one would.
      Low_Shader    : System.Address := System.Null_Address;
      Low_Pipeline  : System.Address := System.Null_Address;
      Low_Row_Lines : Row_Line_Array := [others => System.Null_Address];
      Low_Wide_Line : System.Address := System.Null_Address;

      Group_Line  : System.Address := System.Null_Address;
      Tile_Line   : System.Address := System.Null_Address;
      Matrix_Attend : System.Address := System.Null_Address;
      Matrix_Wide_Attend : System.Address := System.Null_Address;
      Matrix_Split_Attend : System.Address := System.Null_Address;
      Matrix_Split_Narrow_Attend : System.Address := System.Null_Address;
      Matrix_Split_Mid_Attend : System.Address := System.Null_Address;
      Matrix_Split_Wider_Attend : System.Address := System.Null_Address;
      Matrix_Mid_Attend : System.Address := System.Null_Address;
      Matrix_Wider_Attend : System.Address := System.Null_Address;
      Latent_Attend : System.Address := System.Null_Address;
      Latent_Batch_Attend : System.Address := System.Null_Address;
      Latent_Split_Attend : System.Address := System.Null_Address;
      Latent_Packed_Attend : System.Address := System.Null_Address;

      --  The same four at Matrix_Deep_Queries a workgroup, for a batch
      --  attending far.
      Matrix_Deep_Attend : System.Address := System.Null_Address;
      Matrix_Wide_Deep_Attend : System.Address := System.Null_Address;
      --  And the same at eight subgroups, for attention every position of
      --  which sees every other: a picture's (Products.Deep_Queries).
      Matrix_Wide_Deep8_Attend : System.Address := System.Null_Address;
      Matrix_Mid_Deep_Attend : System.Address := System.Null_Address;
      Matrix_Wider_Deep_Attend : System.Address := System.Null_Address;

      --  And each of the four for a few positions at once, at one, two
      --  and four subgroups: see FEW in attention_matrix.comp.
      Few_Attend : Few_Lines := [others => [others => System.Null_Address]];
      Norm_Line   : System.Address := System.Null_Address;
      Norm_Round_Line : System.Address := System.Null_Address;
      Turn_Line   : System.Address := System.Null_Address;
      Place_Line  : System.Address := System.Null_Address;
      Fetch_Line  : System.Address := System.Null_Address;
      Route_Line  : System.Address := System.Null_Address;
      Mix_Line    : System.Address := System.Null_Address;
      Bias_Line   : System.Address := System.Null_Address;
      Pick_Line   : System.Address := System.Null_Address;
      Assemble_Line : System.Address := System.Null_Address;
      Conv_Line   : System.Address := System.Null_Address;
      Rule_Line   : System.Address := System.Null_Address;
      Rwkv_Line   : System.Address := System.Null_Address;
      Wkv_Line    : System.Address := System.Null_Address;
      Mamba_Line  : System.Address := System.Null_Address;
      Qwen4_Line  : System.Address := System.Null_Address;
      Qwen4_Select_Line : System.Address := System.Null_Address;
      Scan_Line   : System.Address := System.Null_Address;
      Scan1_Line  : System.Address := System.Null_Address;
      Held_Rule_Line : System.Address := System.Null_Address;
      Single_Rule_Line : System.Address := System.Null_Address;
      Replay_Line : System.Address := System.Null_Address;
      Merge_Line  : System.Address := System.Null_Address;
      Invert_Line : System.Address := System.Null_Address;
      Thin_Line   : System.Address := System.Null_Address;
      Fold_Line   : System.Address := System.Null_Address;
      F32_Tile_Line : System.Address := System.Null_Address;
      Heads_Line  : System.Address := System.Null_Address;

      --  Whether this engine may dispatch the matrix product at all, which
      --  is what the device said when it was opened.
      Matrices    : Boolean := False;
      Pool       : System.Address := System.Null_Address;
      Descriptor : System.Address := System.Null_Address;

      --  The sets a sequence binds, one per product. Null until a device is
      --  open, and given back with the pool rather than one at a time.
      Sets       : Set_Array := [others => System.Null_Address];

      --  And a second of everything a submission holds while it runs, so
      --  that the host may record and submit the next sequence while the
      --  device is still on this one.
      --
      --  A layer used to wait on its own fence before the host would start
      --  the next: the device finished, the host woke, recorded, submitted,
      --  and the device started again. That gap is sixty-eight
      --  milliseconds of a fourteen-hundred-token prompt -- six per cent of
      --  it -- and nothing computes during it. Two of each means the host
      --  is always a sequence ahead.
      --
      --  Two command buffers because one may not be re-recorded while it
      --  executes; two sets of descriptors because they may not be written
      --  while a submission reads them; and two fences to tell the two
      --  apart. The second reads what the first wrote, which the barrier
      --  at the head of its command buffer orders.
      Sets_Two   : Set_Array := [others => System.Null_Address];
      Commands   : System.Address := System.Null_Address;
      Buffer     : System.Address := System.Null_Address;
      Buffer_Two : System.Address := System.Null_Address;

      --  Whether the fence beside each of those has a submission behind it
      --  that nothing has waited for yet.
      Pending     : Boolean := False;
      Pending_Two : Boolean := False;

      --  The clock reading each slot's sequence began at, so that the
      --  matrices it is still reading -- every one used at or after that
      --  reading -- can be pinned while it runs. The clock ticks once for
      --  every matrix acquired, so a sequence that acquires several sits
      --  several ticks below the clock, and a pin one tick below the clock
      --  left all but its last matrix free to be given back under it.
      Began     : Interfaces.Unsigned_64 := 0;
      Began_Two : Interfaces.Unsigned_64 := 0;

      --  What says each slot's submission has finished. What orders one
      --  submission after the one before is a barrier at the head of its
      --  command buffer, not a semaphore between them.
      Fence      : System.Address := System.Null_Address;
      Fence_Two  : System.Address := System.Null_Address;

      --  A pool of timestamp queries a slot, made when Time_Steps is first
      --  asked and kept until Close; the nanoseconds one tick of them is,
      --  which is zero on a device that writes none; whether Run stamps
      --  its steps; and what the stamps of the last run said.
      Queries     : System.Address := System.Null_Address;
      Queries_Two : System.Address := System.Null_Address;
      Tick        : Float := 0.0;
      Timing      : Boolean := False;
      Line        : Timeline;

      --  What the device says its largest heap is, and the share of it these
      --  matrices may take -- the sum over both tiers, where there are two.
      Heap       : Interfaces.Unsigned_64 := 0;
      Budget     : Interfaces.Unsigned_64 := 0;

      --  The second heap's memory kind, or -1 for a device with one heap,
      --  and per tier: what each may hold, what the matrices kept in it
      --  take, and what the buffers kept back for reuse in it take. The
      --  sums over the tiers are Kept_Bytes and Spare_Bytes, and each is
      --  moved wherever its sum is; the tiers exist so that a matrix is
      --  taken from a heap that has room rather than from one that only
      --  the total says has.
      Second     : Integer := -1;
      Second_Heap : Interfaces.Unsigned_64 := 0;
      Budget_Heaps : Interfaces.Unsigned_64 := 0;
      Tier_Limit : Tier_Bytes_Array := [others => 0];
      Tier_Kept  : Tier_Bytes_Array := [others => 0];
      Tier_Spare : Tier_Bytes_Array := [others => 0];

      --  And what it says one buffer may hold, which is the bound on a
      --  single matrix rather than on all of them.
      Storage    : Interfaces.Unsigned_64 := 0;
      --  The device's storage binding alignment (Storage_Alignment): a
      --  bias folded into a product is bound at its own offset.
      Aligned    : Interfaces.Unsigned_64 := 0;

      --  Whether this device will take the host's own memory as a buffer,
      --  and what a pointer to it has to be aligned to.
      Imports    : Boolean := False;
      Import_To  : Interfaces.Unsigned_64 := 0;
      Plain      : Interfaces.Unsigned_32 := 0;

      --  Whether this engine was asked to read the weights where they lie
      --  rather than copy them.
      Share      : Boolean := False;

      --  The matrices this device is holding, and the two buffers that
      --  change every call.
      Kept       : Held_Array;
      Used       : Natural := 0;
      Kept_Bytes : Interfaces.Unsigned_64 := 0;

      --  Buffers given back but not given up.
      --
      --  A model larger than the device's budget gives a matrix back for
      --  every matrix it takes, and a mixture of experts does that four
      --  hundred times a generated token: each one was a vkDestroyBuffer
      --  and a vkFreeMemory followed by a vkCreateBuffer, a
      --  vkAllocateMemory and a vkBindBufferMemory, which is the call every
      --  guide to this interface says not to put in a loop.
      --
      --  A mixture's expert matrices are all one size, so a buffer given
      --  back is the right shape for the next one taken. Kept here by byte
      --  count, the driver is asked once and the loop reuses what it has.
      --  The bytes stay spent -- the device has not had them back -- so
      --  they count against the budget beside the matrices themselves.
      --  The order of last use, newest first, and the slots nothing is in.
      Newest      : Natural := 0;
      Oldest      : Natural := 0;
      Free_Head   : Natural := 0;

      --  How many slots have ever been given out, so that the ones past it
      --  need no chaining to be known free.
      Slots_Given : Natural := 0;

      --  Key to slot, so a lookup is a probe rather than a walk.
      Index_Of  : Index_Array := [others => 0];

      Spare       : Spare_Array := [others => <>];
      Spare_Used  : Natural := 0;
      Spare_Bytes : Interfaces.Unsigned_64 := 0;

      --  Products so far, which is the clock the eviction reads, and how
      --  many matrices have been given back to make room.
      Clock      : Interfaces.Unsigned_64 := 0;
      Released   : Natural := 0;
      Streamed   : Natural := 0;
      Copies     : Natural := 0;

      --  How many of the resident matrices are the host's own memory rather
      --  than a copy of it.
      Taken      : Natural := 0;

      --  How long one wait lasts and how long to wait in all, as the
      --  engine was opened for.
      Slice      : Duration := 0.020;
      Patience   : Duration := 60.0;

      --  Slices taken waiting for the last product. One means the device
      --  answered inside the first, which is what every product on this
      --  machine does; more means the wait went round and asked the caller
      --  whether to stop, which is the only thing that makes a stop
      --  request during a product visible at all.
      Waited     : Natural := 0;

      --  Set when a dispatch did not finish inside the whole bound. The
      --  command buffer is still the device's, so nothing here may reset or
      --  record over it again, and the engine refuses every further product
      --  rather than reusing what it cannot take back.
      Stalled    : Boolean := False;
      Device_Lost : Boolean := False;

      Vector_Buffer : System.Address := System.Null_Address;
      Vector_Memory : System.Address := System.Null_Address;
      Vector_Bytes  : Interfaces.Unsigned_64 := 0;

      --  And the same for the angles a rotating step turns by. They change
      --  every call, as the activation does, so they are kept the way the
      --  activation is kept rather than acquired the way a matrix is: a
      --  buffer that grows when it has to and a copy into a standing
      --  mapping. Acquired as a matrix instead, a table cost an allocation
      --  and a release a layer, which a batch amortizes over its positions
      --  and a generated token pays whole.
      Turn_Buffer   : System.Address := System.Null_Address;
      Turn_Memory   : System.Address := System.Null_Address;
      Turn_Bytes    : Interfaces.Unsigned_64 := 0;
      Turn_At       : System.Address := System.Null_Address;

      --  And a second of it, swapped with the command buffer: a sequence
      --  is handed over and the next recorded while it runs, and the next
      --  writes its angles before anything waits. One table served every
      --  model whose layers turn on one base, since every layer wrote the
      --  same numbers over the last; Gemma 3's windowed layers turn on a
      --  base of their own, and the layer still running read the next
      --  one's angles.
      Turn_Buffer_Two : System.Address := System.Null_Address;
      Turn_Memory_Two : System.Address := System.Null_Address;
      Turn_Bytes_Two  : Interfaces.Unsigned_64 := 0;
      Turn_At_Two     : System.Address := System.Null_Address;

      --  Where that memory is mapped, kept from one call to the next, for
      --  the reason written against Result_At below.
      Vector_At     : System.Address := System.Null_Address;

      --  The batch in half precision, which the matrix product reads and
      --  nothing else does. Grown with the batch, like the two below, and
      --  never allocated on a device without the instruction.
      Half_Buffer : System.Address := System.Null_Address;
      Half_Memory : System.Address := System.Null_Address;
      Half_Bytes  : Interfaces.Unsigned_64 := 0;

      --  And how much of it one region is. The buffer holds two: a gated
      --  feed-forward has two arms alive at once, so the products that make
      --  them cannot both write at the front of it. Everything else uses
      --  the first region and the second stands empty.
      Half_Region : Interfaces.Unsigned_64 := 0;

      Result_Buffer : System.Address := System.Null_Address;
      Result_Memory : System.Address := System.Null_Address;
      Result_Bytes  : Interfaces.Unsigned_64 := 0;

      --  And where the results are mapped, for the same reason.
      Result_At     : System.Address := System.Null_Address;

      --  The positions the rooms above that grow with a call -- the
      --  activation, the angles, the halves and the results -- are made
      --  for when a sequence's call has to grow them (Set_Room_Floor):
      --  nought for the call's own.
      Room_Floor    : Natural := 0;

      --  Where a cache goes when attention is done here. Grown when it has
      --  to and kept between calls, like the two above.
      Cache_Buffer : System.Address := System.Null_Address;
      Cache_Memory : System.Address := System.Null_Address;
      Cache_Bytes  : Interfaces.Unsigned_64 := 0;

      --  And the half-precision copy of it, which the matrix kernel
      --  attends out of and nothing else reads: a buffer of its own
      --  rather than the back half of that one.
      --
      --  A device states how much of one storage buffer a shader may be
      --  given and how large one allocation may be, and this part states
      --  four gigabytes for both. Kept together, a context of more than
      --  seven hundred million values was past the first number and a
      --  context of more than a thousand million past the second, so
      --  Phi-3 mini at its own four thousand and ninety-six -- 4.8 GB of
      --  the two together -- was refused the device and attended on the
      --  processor. Apart, the cache proper is four bytes an element and
      --  the copy two, and each is under both numbers where the two
      --  together were not.
      Copy_Buffer : System.Address := System.Null_Address;
      Copy_Memory : System.Address := System.Null_Address;
      Copy_Bytes  : Interfaces.Unsigned_64 := 0;
      Copy_At     : System.Address := System.Null_Address;

      --  How many binary32 elements the cache proper holds, which is how
      --  many halves the copy holds.
      Cache_Elements : Interfaces.Unsigned_64 := 0;

      --  The cache proper was not kept: only the half-precision copy is,
      --  which the matrix kernel attends out of. A sinkless model whose
      --  binary32 cache would not fit one storage buffer keeps just the
      --  copy -- two bytes an element rather than six -- and the kernels
      --  that would write the cache proper skip it, told so by a copy-only
      --  code in their push block. Nothing here reads the cache proper for
      --  such a model: the matrix kernel reads the copy, and only a sink
      --  or a round reads the binary32, neither of which this holds.
      Copy_Only : Boolean := False;

      --  Where only the copy is kept, the elements at the front the cache
      --  proper still holds as binary32 -- a paged cache's tables -- and
      --  its buffer is no longer than they are. Nought where there is no
      --  such front, which is a block's copy-only cache.
      Cache_Front : Interfaces.Unsigned_64 := 0;

      --  The copy split in two, keys in Copy_Buffer above and values here,
      --  because at a wide enough context even the copy -- two bytes an
      --  element -- is past what one storage buffer may hold, where its
      --  keys and its values apart are not. Only a copy-only session
      --  splits, and only where the whole would not fit: the values kernel
      --  reads and writes this buffer, the keys kernel the one above, and
      --  the values' base is taken from the front of this rather than from
      --  the keys' end. Copy_Keys_Halves is where that end is, in halves.
      Copy_Split         : Boolean := False;
      Copy_Values_Buffer : System.Address := System.Null_Address;
      Copy_Values_Memory : System.Address := System.Null_Address;
      Copy_Values_Bytes  : Interfaces.Unsigned_64 := 0;
      Copy_Values_At     : System.Address := System.Null_Address;
      Copy_Keys_Halves   : Interfaces.Unsigned_64 := 0;

      --  The second copy of a paged cache; see Second_Copy. Use_Second
      --  says the step whose descriptors are being written reads it.
      Second_Buffer : System.Address := System.Null_Address;
      Second_Memory : System.Address := System.Null_Address;
      Second_Bytes  : Interfaces.Unsigned_64 := 0;
      Second_At     : System.Address := System.Null_Address;
      Use_Second    : Boolean := False;

      --  See Keep_File_Pages; Pages_Told says whether a model has.
      Keep_Pages    : Boolean := False;
      Pages_Told    : Boolean := False;

      --  The cache mapped once and left mapped. A position is written every
      --  layer of every token -- hundreds of writes a run, at a millisecond
      --  and a half apiece when each maps and unmaps around itself -- and the
      --  memory a device is chosen for is host-coherent, so what is written
      --  through a standing mapping is seen without a flush. That is the
      --  condition; it is required where the memory kind is picked.
      Cache_At     : System.Address := System.Null_Address;

      --  And where a hybrid's linear states and convolution memories go,
      --  as the cache does: a buffer grown when it has to be and kept,
      --  mapped once and left mapped. A convolving step and a rule step
      --  read and write it where the caller says.
      State_Buffer : System.Address := System.Null_Address;
      State_Memory : System.Address := System.Null_Address;
      State_Bytes  : Interfaces.Unsigned_64 := 0;
      State_At     : System.Address := System.Null_Address;
   end record;

   type Step is record
      --  Where the matrix lies and how much of it there is, rather than an
      --  access to it: a mapped model's weights are at an address this
      --  program did not allocate, and an access to an unconstrained array
      --  cannot be made to point at one.
      Base    : System.Address := System.Null_Address;
      Span    : Model_Runner.Bytes.Byte_Count := 0;
      At_Byte : Model_Runner.Bytes.Byte_Count := 0;
      Packing : Weight_Packing := Weight_Packing'First;
      Rows    : Natural := 0;
      Columns : Natural := 0;
      Key     : System.Address := System.Null_Address;

      --  Whether this reads what the product before it wrote, rather than
      --  the activation the caller supplied.
      --  Independent host-fed product; each group member has its own packed region.
      Reference_Integer : Boolean := False;

      Chained : Boolean := False;

      --  Which step's result this reads, where that is not the one before
      --  it. Zero means what Chained says: the step before, or the
      --  caller's activation.
      --
      --  A layer fused into one sequence needs this. Both arms of its
      --  gated feed-forward read the normalization several steps back, and
      --  its second residual join reads the first one -- neither of which
      --  is the step before, and neither of which can leave the device
      --  without costing the submission the fusing is for.
      Reads     : Natural := 0;

      --  And which step the second arm of a blending step reads, where that
      --  is not the one before it either. Zero means the step before.
      Reads_Two : Natural := 0;

      --  Where in the caller's activation a step that reads it begins, in
      --  elements. A residual join reads the residual, which travels beside
      --  the queries in one array rather than in a buffer of its own.
      At_Vector : Natural := 0;
      Relative_At : Natural := 0;
      Payload : Natural := 0;
      Payload_Elements : Natural := 0;

      --  A slice of the step this one reads, rather than the whole of it.
      --  Where three projections were made by one fused product -- the
      --  queries, keys and values in a single matrix against one
      --  normalization -- each reader takes its own rows out of the fused
      --  answer: Reads_At is the first row it wants, in elements, and
      --  Reads_Stride is how far apart two positions lie in the fused answer,
      --  which is the fused product's whole row count and not the reader's.
      --  Both zero is the ordinary case, a reader over the whole of its
      --  source with the source's own width for a stride.
      Reads_At     : Natural := 0;
      Reads_Stride : Natural := 0;

      --  The same slice for a step's second source -- the values a heads
      --  step places while it turns the keys: where the values begin in the
      --  fused answer and its whole row count for a stride. Both zero is the
      --  ordinary case, the values read whole from their own step.
      V_Reads_At     : Natural := 0;
      V_Reads_Stride : Natural := 0;

      --  A join folded into the product it followed, and the two sides of
      --  that folding.
      --
      --  A layer adds its input back twice -- to what attention made and to
      --  what the feed-forward made -- and each of those used to be a
      --  dispatch: two arms read, a third buffer written, and the
      --  normalization after it reading that third buffer back. Where the
      --  arm is the product immediately before the join and nothing else
      --  reads that product alone, the product stores the sum instead and
      --  the join stops being dispatched at all. Its step stays in the
      --  sequence so that every index a caller wrote keeps meaning what it
      --  meant, and its place is the product's place, so a later step
      --  naming the join reads what the product wrote.
      --
      --  Joins and Joined are on the product: whether it adds a residual,
      --  and which step's join said so. Folded is on the join.
      Joins     : Boolean := False;
      Joined    : Natural := 0;
      Folded    : Boolean := False;
      --  And a bias folded into the product before a join was: the bias
      --  step, whose rows the product's store adds beside the residual
      --  (Add_Join's Bias_Too). Joined is then the join.
      Bias_Too  : Natural := 0;

      --  A normalizing step rather than a product: it reads one step's
      --  result, or the caller's activation, and scales every position of
      --  it by the root of its own mean square and then by a weight the
      --  device keeps as it keeps a matrix. The weight is named by the
      --  Base, Span, At_Byte and Key above.
      Norms   : Boolean := False;

      --  How many stretches a position is normalized as, each its own
      --  Rows / Groups wide, as Add_Norm describes it. One for a whole
      --  position.
      Groups  : Positive := 1;

      --  Whether the normalization is the centred one with a shift: the
      --  mean taken off first, and the weight a gain and then a shift of
      --  the same width, added after the gain.
      Shifts  : Boolean := False;

      --  The floor under the mean square, as the architecture states it.
      Epsilon : Model_Runner.Numerics.Real := 0.0;

      --  A rotating step rather than a product: it turns each pair of a
      --  head by an angle the caller tabulated, and the table is named by
      --  the Base, Span and At_Byte above. It says how many heads the width
      --  holds in the Heads an attention step uses, because it means the
      --  same thing; Turns is how many components of a head turn, and Pairs
      --  which two of them make a pair.
      Rotates : Boolean := False;
      Turns   : Natural := 0;
      Pairs   : Rotary_Pairing := Interleaved;

      --  A placing step rather than a product: it writes what it reads into
      --  the cache the engine holds, a position at a time, at At_First and
      --  every Stride after it.
      Places   : Boolean := False;
      Stride   : Natural := 0;
      At_First : Model_Runner.Numerics.Element_Count := 0;

      --  Whether the caller wants this step's answer back. A step whose
      --  only reader is the step after it -- an arm of a gate, a blend a
      --  projection consumes -- has an answer that belongs on the device,
      --  and copying it to the host is a copy nobody reads. Run leaves the
      --  room for it in the target either way, so what a caller indexes
      --  does not depend on what it keeps.
      Kept    : Boolean := True;

      --  A combining step rather than a product: it takes the two results
      --  before it, puts a unit on the first and multiplies by the second.
      Blends  : Boolean := False;

      --  Which unit a combining step applies, and the clamped gate's
      --  slope and limit where it is that one. Meaningless otherwise.
      Unit    : Natural := 0;
      Alpha   : Model_Runner.Numerics.Real := 0.0;
      Limit   : Model_Runner.Numerics.Real := 0.0;

      --  An attention step rather than a product: it reads the queries the
      --  caller supplied and the cache the device holds, and writes a blend
      --  the step after it may chain to. Meaningless for anything else, and
      --  the fields below with it.
      Attends    : Boolean := False;

      --  Whether that step's positions see only what precedes them. Carried
      --  on the step rather than on the sequence, because a sequence holds
      --  the products around the attention as well and they have no opinion
      --  about it.
      Causal     : Boolean := True;
      --  Whether the batch's rows attend as heads of one position; see
      --  Add_Attention.
      Rows_As_Heads : Boolean := False;
      Heads      : Natural := 0;
      Head_Size  : Natural := 0;
      Value_Size : Natural := 0;
      Group_Size : Natural := 1;
      First      : Natural := 0;
      Last       : Natural := 0;
      K_Base     : Model_Runner.Numerics.Element_Count := 0;
      V_Base     : Model_Runner.Numerics.Element_Count := 0;
      KV_Width   : Natural := 0;
      V_Width    : Natural := 0;
      Window     : Natural := 0;
      Scale      : Model_Runner.Numerics.Real := 1.0;
      --  An attention's bound on its scores; a biasing step's on what it
      --  writes, after the bias, where it may carry no bias at all.
      Cap        : Model_Runner.Numerics.Real := 0.0;
      Max_Bias   : Model_Runner.Numerics.Real := 0.0;

      --  A packed session's block, where the attention reads one.
      Packed     : Packed_Cache := Not_Packed;

      --  Where the heads' sinks begin in the cache, in elements, or zero
      --  for a layer without them.
      Sinks      : Natural := 0;

      --  A cache in pages rather than in blocks, for a step that reads
      --  or writes one: where the batch's page table for this layer
      --  begins, in elements, a word a page; the page's width in
      --  positions as a shift; and which position of its session the
      --  batch's first row is. The bases a step is given are then
      --  offsets inside a page. A shift of zero is a cache in blocks,
      --  which is what every step read before there were pages, and a
      --  round's rows each carry their own table in the per-row table.
      Pages_At       : Natural := 0;
      Page_Shift     : Natural := 0;
      First_Position : Natural := 0;

      --  And how a placing step packs its rows into one -- or, where
      --  Unpacks, how the rows it unpacks into the half-precision copy
      --  are packed, and where in halves it writes them.
      Pack       : Packing_Shape := Not_Packing;
      Unpacks    : Boolean := False;
      Cells      : Natural := 0;
      Half_At    : Interfaces.Unsigned_64 := 0;

      --  A gathered product, as Add_Gathered_Product describes it: how
      --  many members, which slices they are, the rows of the whole stack
      --  and of one slice, and how far apart the members' vectors begin.
      --  Zero members is a plain product. Rows is then the answer's rows,
      --  Members' worth of Each, and Stack is what is uploaded.
      Gathers : Natural := 0;
      Members : Member_List := [others => 0];
      Stack   : Natural := 0;
      Each    : Natural := 0;
      Apart   : Natural := 0;

      --  A gather read down its columns (Add_Gathered_Product's
      --  Transposed): each member's answer Columns wide, its slice's Each
      --  rows weighted by its own vector of Each.
      Transposed : Boolean := False;

      --  A placing step the other way about (Add_Fetch): the cache's rows
      --  read into the step's own room.
      Fetches : Boolean := False;

      --  Which routing step a gathered product takes its members from,
      --  or zero for the Members above.
      Routed  : Natural := 0;

      --  A routing step rather than a product: it reads a router's scores
      --  for every position, Columns an expert, and writes Rows words a
      --  position -- Used expert numbers and Used shares. A bias to add
      --  before choosing is named by Base, Span, At_Byte and Key, and
      --  Joins says whether there is one.
      Routes  : Boolean := False;
      Used    : Natural := 0;

      --  A mixing step rather than a product: it reads a gathered
      --  projection down, Used slices of Rows a position, weights each by
      --  the share the routing step it names in Reads_Two wrote, sums
      --  them best first, and adds the residual the step in Joined made.
      Mixes   : Boolean := False;

      --  An inverting step, as Add_Invert describes it: the routing in
      --  Reads turned into each of Experts experts' runs of positions.
      --  And a listed product, as Add_Listed_Product describes it: Gathers
      --  is then Experts, Routed the inverting step, and By_Slot says
      --  where a vector is read.
      Inverts : Boolean := False;
      Listed  : Boolean := False;
      By_Slot : Boolean := False;

      --  A product whose matrix is uploaded for the run and not kept; see
      --  Add_Chained_Product.
      Streams : Boolean := False;

      --  A biasing step, as Add_Bias describes it: the stack in Base,
      --  Span, At_Byte and Key, Stack slices of Each, added to the
      --  answers of the step in Reads by the routing in Reads_Two.
      Biases  : Boolean := False;

      --  A biasing step whose weight multiplies (Scales) and holds a slice
      --  a position (Per_Member); see Add_Bias.
      Scales     : Boolean := False;
      Per_Member : Boolean := False;
      Fresh      : Boolean := False;

      --  A gathered or listed product's rows between two experts' slices,
      --  where it is not Each (Add_Gathered_Product's Slice_Rows).
      Slice_Rows : Natural := 0;

      --  A picking step, as Add_Pick describes it: of every Among
      --  stretches of Each in the step in Reads, the Which'th, written
      --  one after another as a row of Rows.
      Picks   : Boolean := False;
      Which   : Natural := 0;
      Among   : Positive := 1;

      --  An assembling step, as Add_Assemble describes it: a picking step
      --  that reads two steps, Reads and Reads_Two, and writes Which heads
      --  of A's stretch then B's; Shapes holds the two stretches' widths,
      --  offsets, head strides and position strides.
      Assembles : Boolean := False;
      Shapes    : Assemble_Shape := [others => 0];

      --  A convolving step or a rule step, as Add_Conv and Add_Rule
      --  describe them: the front and the middle of a hybrid's linear
      --  layer, over the state buffer. The weight is in Base, Span,
      --  At_Byte and Key as a norm's is; the rest is in Linear.
      Convolves : Boolean := False;
      Rules     : Boolean := False;
      Linear    : Linear_Shape;

      --  An RWKV6 step or its linear attention, as Add_Rwkv and Add_Wkv
      --  describe them, over the layer's pack and the state buffer.
      Rwkvs     : Boolean := False;
      Rwkv      : Rwkv_Shape;
      Wkvs      : Boolean := False;
      Wkv       : Wkv_Shape;

      --  A Mamba2 step, as Add_Mamba2 describes it.
      Mambas    : Boolean := False;
      Mamba     : Mamba2_Shape;

      --  A Qwen4 step, as Add_Qwen4 describes it.
      Qwen4s    : Boolean := False;
      Qwen4     : Qwen4_Shape;

      --  A product kept off the tile whatever the count: the row kernel
      --  reads its activations in binary32 where the tile's operand is
      --  half precision, and a caller whose activations go through many
      --  products in a row -- a picture encoder's, through four a block
      --  over twenty-seven blocks -- asks for the row kernel and pays its
      --  reading of the weights once a group of vectors.
      Exact   : Boolean := False;

      --  A binary32 product the caller lets the tile round; see
      --  Add_Chained_Product.
      Rounded : Boolean := False;

      --  A heads step rather than a product, as Add_Heads describes it:
      --  the queries or keys in Reads, Heads of Head_Size, each head
      --  normalized by the weight the Base, Span, At_Byte and Key above
      --  name where there is one, turned by Turns components with the
      --  table at Turn_Table, and written to the step's own room or -- into
      --  the cache -- at At_First, Stride apart, with the values in
      --  Reads_Two placed beside them.
      Readies    : Boolean := False;
      Turn_Table : System.Address := System.Null_Address;
      --  The table's bytes, as the caller said them: Run copies what the
      --  batch's positions need of it only where they are there.
      Turn_Span  : Model_Runner.Bytes.Byte_Count := 0;
      Into_Cache : Boolean := False;
      V_Rows     : Natural := 0;
      V_At_First : Model_Runner.Numerics.Element_Count := 0;
      V_Stride   : Natural := 0;

      --  A heads step whose weight is the projections' bias rather than a
      --  normalization's gain: how many binary32 values it holds -- the
      --  heads' bias, then the values' from V_Bias_At on -- or nought for
      --  none.
      Bias_Width : Natural := 0;
      V_Bias_At  : Natural := 0;

      --  A product of a gate and an up projection at once, as
      --  Add_Gated_Pair describes it: the up's rows begin Pair_At bytes
      --  past the gate's, and the answer is the unit on the gate times the
      --  up, Rows wide.
      Glu     : Boolean := False;
      Pair_At : Natural := 0;

      --  A gathered pair's expert biases, where it carries them: the
      --  gate's in bytes before its first row, the up's past it; zero for
      --  none.
      Gate_Bias_Back : Natural := 0;
      Up_Bias_At     : Natural := 0;

      --  A product whose matrix is uploaded as part of a larger region --
      --  a feed-forward's gate and up as one, which the gated pair and the
      --  two plain products then share on the device: the region's rows,
      --  counted from At_Byte, and how many bytes in this step's own rows
      --  begin. Nought rows is the matrix alone.
      Region_Rows : Natural := 0;
      Region_At   : Natural := 0;

      --  A 3x3's nine taps as one product (Add_Tap_Product): the values
      --  a padded row of its band holds, or nought for a plain product;
      --  and whether the band is normed on its way in, by the gain kept
      --  past the nine.
      Tap_Row     : Natural := 0;
      Tap_Normed  : Boolean := False;
      Tap_Epsilon : Float := 0.0;
   end record;

   type Step_Array is array (1 .. Sequence_Limit) of Step;

   type Sequence is limited record
      Held  : Natural := 0;
      Items : Step_Array;
   end record;

   --  Record a native failure without treating timeouts or allocation refusal as device loss.
   --  @param Item Engine whose native operation returned.
   --  @param Result Native Vulkan result to classify.
   procedure Note_Failure (Item : in out Engine; Result : Interfaces.C.int);

end Model_Runner.Platform.Device.Products;
