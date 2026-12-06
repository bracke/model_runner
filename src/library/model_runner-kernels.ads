with Model_Runner.Bytes;
with Model_Runner.Numerics;

--  Portable scalar reference kernels.
--
--  These are the definition of what this crate computes. Any optimized kernel
--  added later has to agree with them within a documented tolerance, and the
--  differential tests compare against them. They stay available and reachable
--  after such a kernel exists, so a numerical disagreement can always be
--  bisected against a known-good implementation.
--
--  Numerical contract. Element-wise operations accumulate in Real. Reductions
--  whose length grows with a model dimension accumulate in Wide_Real and round
--  to Real once, at the end, so the result does not depend on how the input
--  was partitioned between workers.
--
--  Aliasing. No operation here permits Target to overlap an input other than
--  where the signature says the operation is in place. Residual additions are
--  in place by design and are documented as such.
--
--  Task safety: every operation is a pure function of its arguments plus its
--  output, so disjoint slices may be computed concurrently.
package Model_Runner.Kernels is
   --  Portable scalar reference kernels.

   --  Binary32 numerical element type.
   subtype Real is Model_Runner.Numerics.Real;
   --  Binary64 accumulation element type.
   subtype Wide_Real is Model_Runner.Numerics.Wide_Real;
   --  Shared numerical element index and count type.
   subtype Element_Count is Model_Runner.Numerics.Element_Count;
   --  Unconstrained binary32 element array.
   subtype Real_Array is Model_Runner.Numerics.Real_Array;
   --  Unconstrained array of raw binary16 representations.
   subtype Half_Array is Model_Runner.Numerics.Half_Array;
   --  Unconstrained binary64 element array.
   subtype Wide_Real_Array is Model_Runner.Numerics.Wide_Real_Array;

   --  Add Addend into Target element-wise.
   --
   --  This is the residual addition. Target is both an input and the output,
   --  which is the intended aliasing.
   --
   --  @param Target Accumulator, updated in place.
   --  @param Addend Values to add; must have Target's length.
   procedure Add (Target : in out Real_Array; Addend : Real_Array);

   --  Multiply Target by Factor element-wise.
   --
   --  @param Target Accumulator, updated in place.
   --  @param Factor Values to multiply by; must have Target's length.
   procedure Multiply (Target : in out Real_Array; Factor : Real_Array);

   --  Multiply Target by a scalar.
   --
   --  @param Target Values to scale, updated in place.
   --  @param Factor Scalar factor.
   procedure Scale (Target : in out Real_Array; Factor : Real);

   --  Sum weighted expert rows in rank order, starting at positive zero.
   --  Values contains Weights'Length contiguous rows of Target'Length.
   --  Each multiplication rounds to Real before addition; there is no FMA.
   --  Input arrays are read only and must not overlap Target. Invalid lengths
   --  leave Target untouched. Zero expert rows produce a zero target.
   --  @param Target Weighted sum, replaced in place.
   --  @param Values Contiguous expert outputs, in their original rank order.
   --  @param Weights One scalar per expert row, with arbitrary array bounds.
   procedure Weighted_Sum (Target : in out Real_Array; Values, Weights : Real_Array);

   --  Dot product of two vectors.
   --
   --  Accumulates in Wide_Real and rounds once.
   --
   --  @param Left Left vector.
   --  @param Right Right vector; must have Left's length.
   --  @return Dot product, or 0.0 when the lengths differ.
   function Dot (Left, Right : Real_Array) return Real;

   --  Dot product of one span out of each of two vectors, for the attention
   --  scores: a query head against a key row.
   --
   --  Accumulates in Real rather than Wide_Real, over eight lanes at a time
   --  where the host has them, which is why it is not Dot above. Dot is the
   --  exact one and rounds once; this one is what the attention scores are
   --  measured against the sweep's bound in, and is what the device has
   --  always computed them in.
   --
   --  Why this is not written as Ada. The shape is a reduction, and a
   --  reduction is the one shape GNAT will not vectorize at -O3 however it
   --  is written: the value blend beside this in the evaluator, which is a
   --  map, comes out as mulpd and addpd, and this came out as mulsd and
   --  addsd. Written as eight independent lanes -- a map by construction --
   --  it still came out as eight scalar chains, and renaming the operands
   --  into slices so the addresses were plainly contiguous did not change
   --  one instruction. This loop is a quarter of a processor prompt.
   --
   --  @param Left Vector the left span is taken from.
   --  @param At_Left First index of the left span.
   --  @param Right Vector the right span is taken from.
   --  @param At_Right First index of the right span.
   --  @param Span Length of both spans.
   --  @return The dot product, or 0.0 when either span leaves its vector.
   function Head_Dot
     (Left     : Real_Array;
      At_Left  : Element_Count;
      Right    : Real_Array;
      At_Right : Element_Count;
      Span     : Element_Count) return Real;

   --  A run of one head's attention scores: a query against many keys.
   --
   --  Scores (At_Score + j) becomes the dot product of the query head with
   --  key row j, times Scale, for j in 0 .. Steps - 1. Key rows are Stride
   --  elements apart, which is the cache's width rather than the head's.
   --
   --  Why this exists when Head_Dot already computes one of these. Head_Dot
   --  ends every dot product with a horizontal fold -- extract the high
   --  half, add, two pairwise adds, move out -- and that fold is a serial
   --  chain of about twenty cycles standing behind eight fused
   --  multiply-adds worth eight. Removing it entirely, which gives wrong
   --  answers, takes four per cent off a 1419-token prompt, so it is worth
   --  about that much to stop paying it once a score.
   --
   --  Eight keys at a time is what stops it. Eight accumulators, one a key,
   --  and the whole query head held in eight more registers across all of
   --  them: a key then costs eight fused multiply-adds reading it where it
   --  lies and nothing else, and the eight folds become one twelve
   --  instruction reduction of all eight accumulators together. The query
   --  is loaded once for the run rather than once a score.
   --
   --  Bit for bit with Head_Dot it is not, and cannot be: a lane's products
   --  are summed in the same order but the eight lanes are folded in a
   --  different one. The conformance sweep is what decides about that, as
   --  it did for Head_Dot itself.
   --
   --  A run shorter than eight keys, or a head that is not sixty-four wide,
   --  goes to Head_Dot a score at a time -- which is what every host
   --  without the wide lanes does with all of them.
   --
   --  @param Query Vector the query head is taken from.
   --  @param At_Query Index of the head's first component.
   --  @param Keys Vector the key rows are taken from.
   --  @param At_Key Index of the first key row's first component.
   --  @param Stride Elements between one key row and the next.
   --  @param Steps How many keys.
   --  @param Span Width of the head.
   --  @param Scale Multiplied into every score.
   --  @param Scores Receives the run.
   --  @param At_Score Index of the first score.
   procedure Head_Scores
     (Query    : Real_Array;
      At_Query : Element_Count;
      Keys     : Real_Array;
      At_Key   : Element_Count;
      Stride   : Element_Count;
      Steps    : Element_Count;
      Span     : Element_Count;
      Scale    : Real;
      Scores   : in out Real_Array;
      At_Score : Element_Count);

   --  The same, for every head of a share against one block of keys.
   --
   --  Head_Scores is sixty-four multiply-adds behind ten arguments and six
   --  reach comparisons, and a caller that walks thirty-two heads over a
   --  block of eight keys pays that thirty-two times for arithmetic that is
   --  one turn of the loop inside. Here the reach is proved once for the
   --  whole head range and the run is issued in place, head after head.
   --
   --  Head H reads its query at At_Query + H * Span, its keys at At_Key +
   --  (H / Share) * Span -- Share being how many heads share a group of
   --  keys -- and writes its scores at At_Score + H * Room. Every score is
   --  bit for bit what Head_Scores gives for the same head.
   --
   --  @param Query Vector the query heads are taken from.
   --  @param At_Query Index head zero's first component would have.
   --  @param Keys Vector the key rows are taken from.
   --  @param At_Key Index of the block's first key row, group zero.
   --  @param Stride Elements between one key row and the next.
   --  @param Steps How many keys in the block.
   --  @param Span Width of a head.
   --  @param From_Head First head to score.
   --  @param To_Head Last head to score.
   --  @param Share How many heads share a group of keys.
   --  @param Room Elements between one head's scores and the next.
   --  @param Scale Multiplied into every score.
   --  @param Scores Receives the runs.
   --  @param At_Score Index head zero's first score would have.
   procedure Head_Scores_Across
     (Query     : Real_Array;
      At_Query  : Element_Count;
      Keys      : Real_Array;
      At_Key    : Element_Count;
      Stride    : Element_Count;
      Steps     : Element_Count;
      Span      : Element_Count;
      From_Head : Element_Count;
      To_Head   : Element_Count;
      Share     : Element_Count;
      Room      : Element_Count;
      Scale     : Real;
      Scores    : in out Real_Array;
      At_Score  : Element_Count);

   --  One run of an attention head's output: a span of components summed
   --  over a span of positions, each position's values scaled by its score.
   --
   --  Sums is added to rather than set, so a caller that wants only these
   --  positions starts it at zero. Values holds one position's components
   --  contiguously and Stride is how far apart two positions are; Weights
   --  holds one score a position, contiguously.
   --
   --  Why this is not written as Ada either, and it is not the reason
   --  Head_Dot is. This shape is a map and -O3 does vectorize it, eight
   --  lanes of mulps and addps. What it cannot do is keep Sums in
   --  registers across the positions, because Sums is an array the loop
   --  writes: so every position pays a load and a store of the whole run
   --  as well as its arithmetic, five instructions where the arithmetic is
   --  two. A run of sixty-four components is eight registers, and held
   --  there a position costs one broadcast and eight fused multiply-adds
   --  reading the values where they lie -- nine instructions against
   --  forty.
   --
   --  The multiply and the add are fused, so a product is rounded once
   --  where the portable form rounds it twice. That is the more accurate
   --  of the two and it is still a different answer, which the conformance
   --  sweep is what decides about.
   --
   --  @param Sums Run of sums, added to in place.
   --  @param Weights Vector the scores are taken from.
   --  @param At_Weight Index of the first position's score.
   --  @param Values Vector the values are taken from.
   --  @param At_Value Index of the first position's first component.
   --  @param Stride Elements between one position's values and the next's.
   --  @param Steps How many positions.
   procedure Blend_Run
     (Sums      : in out Real_Array;
      Weights   : Real_Array;
      At_Weight : Element_Count;
      Values    : Real_Array;
      At_Value  : Element_Count;
      Stride    : Element_Count;
      Steps     : Element_Count);

   --  What Head_Dot and Blend_Run do, reading a context kept as one byte
   --  an element with a scale for every row. A byte holds its value biased
   --  by a hundred and twenty-eight, so eight of them are widened, unbiased,
   --  converted and multiplied -- four instructions for eight components
   --  against the exact path's one, and a quarter of the bytes.
   --
   --  Written for the reason the halved pair was: the storage was here and
   --  nothing wide read it, so a quarter of the memory cost nearly three
   --  times the time.
   --
   --  @param Left Vector the query is taken from.
   --  @param At_Left Index of the query's first component.
   --  @param Right Bytes the key is taken from.
   --  @param At_Right Index of the key's first byte.
   --  @param Scale What a byte of this row is worth.
   --  @param Span How many components.
   --  @return The dot product of the two.
   function Head_Dot_Eighth
     (Left     : Real_Array;
      At_Left  : Element_Count;
      Right    : Model_Runner.Bytes.Byte_Array;
      At_Right : Model_Runner.Bytes.Byte_Index;
      Scale    : Real;
      Span     : Element_Count) return Real;

   --  Accumulate an attention value run from scaled eight-bit cache rows.
   --  @param Sums Run of sums, added to in place.
   --  @param Weights Vector the scores are taken from.
   --  @param At_Weight Index of the first position's score.
   --  @param Scales One scale for every position's row.
   --  @param At_Scale Index of the first position's scale.
   --  @param Values Bytes the values are taken from.
   --  @param At_Value Index of the first position's first byte.
   --  @param Stride Elements between one position's values and the next's.
   --  @param Steps How many positions.
   procedure Blend_Run_Eighth
     (Sums      : in out Real_Array;
      Weights   : Real_Array;
      At_Weight : Element_Count;
      Scales    : Real_Array;
      At_Scale  : Element_Count;
      Values    : Model_Runner.Bytes.Byte_Array;
      At_Value  : Model_Runner.Bytes.Byte_Index;
      Stride    : Element_Count;
      Steps     : Element_Count);

   --  Elements a scale in the nibble cache: the other runtime's block.
   Nibble_Block : constant Element_Count := 32;

   --  What Head_Dot does, reading a key cache kept as nibbles with a
   --  scale a block of Nibble_Block: two elements to a byte, the even
   --  offset in the row in the low half and the odd in the high, each
   --  eight less than its nibble times the block's scale.
   --
   --  @param Left Vector the query is taken from.
   --  @param At_Left Index of the query's first component.
   --  @param Right Bytes the key's row is in.
   --  @param At_Row Index of the row's first byte.
   --  @param Offset The key's first element, counted within the row.
   --  @param Scales The block scales.
   --  @param At_Scale Index of the row's first block's scale.
   --  @param Span How many components.
   --  @return The dot product of the two.
   function Head_Dot_Fourth
     (Left     : Real_Array;
      At_Left  : Element_Count;
      Right    : Model_Runner.Bytes.Byte_Array;
      At_Row   : Model_Runner.Bytes.Byte_Index;
      Offset   : Element_Count;
      Scales   : Real_Array;
      At_Scale : Element_Count;
      Span     : Element_Count) return Real;

   --  What Blend_Run_Eighth does, reading a value cache kept as nibbles
   --  with a scale a block, laid out as Head_Dot_Fourth reads it.
   --
   --  @param Sums Run of sums, added to in place.
   --  @param Weights Vector the scores are taken from.
   --  @param At_Weight Index of the first position's score.
   --  @param Scales The block scales.
   --  @param At_Scale Index of the first position's row's first scale.
   --  @param Blocks Scales a row.
   --  @param Values Bytes the values are taken from.
   --  @param At_Row Index of the first position's row's first byte.
   --  @param Row_Bytes Bytes between one position's row and the next's.
   --  @param Offset The run's first element, counted within the row.
   --  @param Steps How many positions.
   procedure Blend_Run_Fourth
     (Sums      : in out Real_Array;
      Weights   : Real_Array;
      At_Weight : Element_Count;
      Scales    : Real_Array;
      At_Scale  : Element_Count;
      Blocks    : Element_Count;
      Values    : Model_Runner.Bytes.Byte_Array;
      At_Row    : Model_Runner.Bytes.Byte_Index;
      Row_Bytes : Model_Runner.Bytes.Byte_Count;
      Offset    : Element_Count;
      Steps     : Element_Count);

   --  What Head_Dot does, reading a key cache kept at half precision.
   --  Same shape, same fold, one convert for every eight pairs and half the
   --  bytes read on the key side.
   --
   --  @param Left Vector the query is taken from.
   --  @param At_Left Index of the query's first component.
   --  @param Right Half-precision vector the key is taken from.
   --  @param At_Right Index of the key's first component.
   --  @param Span How many components.
   --  @return The dot product of the two.
   function Head_Dot_Halved
     (Left     : Real_Array;
      At_Left  : Element_Count;
      Right    : Half_Array;
      At_Right : Element_Count;
      Span     : Element_Count) return Real;

   --  One query's dot products with four half-precision keys, Right_Stride
   --  apart from At_Right, Dots receiving them in order: what a generated
   --  token's scores take four positions at a time, the query read once
   --  for the four and each folded as Head_Dot_Halved folds its one, so
   --  every score is the same to the bit.
   --
   --  @param Left Vector the query is taken from.
   --  @param At_Left Index of the query's first component.
   --  @param Right Half-precision vector the keys are taken from.
   --  @param At_Right Index of the first key's first component.
   --  @param Right_Stride Elements from one key to the next.
   --  @param Span How many components the query and a key have.
   --  @param Dots Receives the four dot products, from its first index.
   procedure Key_Dots_Halved_Four
     (Left         : Real_Array;
      At_Left      : Element_Count;
      Right        : Half_Array;
      At_Right     : Element_Count;
      Right_Stride : Element_Count;
      Span         : Element_Count;
      Dots         : out Real_Array)
   with Pre => Dots'Length = 4;

   --  Four queries' dot products with one half-precision key, the key
   --  converted once for the four: the queries Left_Stride apart from
   --  At_Left, Dots receiving them in order. What a prompt's attention on
   --  the processor does a block of positions at a time -- one at a time,
   --  each read and converted every key it saw again, and a 3,863-token
   --  prompt on qwen3-8b spent 43 per cent of itself there.
   --
   --  @param Left Vector the queries are taken from.
   --  @param At_Left Index of the first query's first component.
   --  @param Left_Stride Elements from one query to the next.
   --  @param Right Half-precision vector the key is taken from.
   --  @param At_Right Index of the key's first component.
   --  @param Span How many components a query and the key have.
   --  @param Dots Receives the four dot products, from its first index.
   procedure Head_Dots_Halved_Four
     (Left        : Real_Array;
      At_Left     : Element_Count;
      Left_Stride : Element_Count;
      Right       : Half_Array;
      At_Right    : Element_Count;
      Span        : Element_Count;
      Dots        : out Real_Array)
   with Pre => Dots'Length = 4;

   --  Eight queries' dot products with one half-precision key, as
   --  Head_Dots_Halved_Four's four: the key converted once for eight.
   --
   --  @param Left Vector the queries are taken from.
   --  @param At_Left Index of the first query's first component.
   --  @param Left_Stride Elements from one query to the next.
   --  @param Right Half-precision vector the key is taken from.
   --  @param At_Right Index of the key's first component.
   --  @param Span How many components a query and the key have.
   --  @param Dots Receives the eight dot products, from its first index.
   procedure Head_Dots_Halved_Eight
     (Left        : Real_Array;
      At_Left     : Element_Count;
      Left_Stride : Element_Count;
      Right       : Half_Array;
      At_Right    : Element_Count;
      Span        : Element_Count;
      Dots        : out Real_Array)
   with Pre => Dots'Length = 8;

   --  Four queries' weighted sums of sixteen components of a
   --  half-precision value cache, each value converted once for the four.
   --  Sums holds the four runs one after another, sixteen each, and is
   --  added to; the queries' weights are rows Weight_Stride apart from
   --  At_Weight.
   --
   --  @param Sums Four runs of sixteen sums, added to in place.
   --  @param Weights Vector the weights are taken from.
   --  @param At_Weight Index of the first query's first position's weight.
   --  @param Weight_Stride Elements from one query's weights to the next's.
   --  @param Values Half-precision vector the values are taken from.
   --  @param At_Value Index of the first position's first component.
   --  @param Stride Elements between one position's values and the next's.
   --  @param Steps How many positions.
   procedure Blend_Sixteen_Halved_Four
     (Sums          : in out Real_Array;
      Weights       : Real_Array;
      At_Weight     : Element_Count;
      Weight_Stride : Element_Count;
      Values        : Half_Array;
      At_Value      : Element_Count;
      Stride        : Element_Count;
      Steps         : Element_Count)
   with Pre => Sums'Length = 64;

   --  Head_Dots_Halved_Four over a binary32 cache: the same block, the
   --  key read as it is rather than converted, and each dot product
   --  Head_Dot's to the bit. A prompt on the processor with --kv-cache
   --  f32 takes its attention a block of positions at a time with these:
   --  qwen3-8b's 3,871 tokens 30.5 -> 38.0 t/s.
   --
   --  @param Left Vector the queries are taken from.
   --  @param At_Left Index of the first query's first component.
   --  @param Left_Stride Elements from one query to the next.
   --  @param Right Vector the key is taken from.
   --  @param At_Right Index of the key's first component.
   --  @param Span How many components a query and the key have.
   --  @param Dots Receives the four dot products, from its first index.
   procedure Head_Dots_Four
     (Left        : Real_Array;
      At_Left     : Element_Count;
      Left_Stride : Element_Count;
      Right       : Real_Array;
      At_Right    : Element_Count;
      Span        : Element_Count;
      Dots        : out Real_Array)
   with Pre => Dots'Length = 4;

   --  Head_Dots_Four for eight queries.
   --
   --  @param Left Vector the queries are taken from.
   --  @param At_Left Index of the first query's first component.
   --  @param Left_Stride Elements from one query to the next.
   --  @param Right Vector the key is taken from.
   --  @param At_Right Index of the key's first component.
   --  @param Span How many components a query and the key have.
   --  @param Dots Receives the eight dot products, from its first index.
   procedure Head_Dots_Eight
     (Left        : Real_Array;
      At_Left     : Element_Count;
      Left_Stride : Element_Count;
      Right       : Real_Array;
      At_Right    : Element_Count;
      Span        : Element_Count;
      Dots        : out Real_Array)
   with Pre => Dots'Length = 8;

   --  Blend_Sixteen_Halved_Four over a binary32 cache, each sum
   --  Blend_Run's to the bit.
   --
   --  @param Sums Four runs of sixteen sums, added to in place.
   --  @param Weights Vector the weights are taken from.
   --  @param At_Weight Index of the first query's first position's weight.
   --  @param Weight_Stride Elements from one query's weights to the next's.
   --  @param Values Vector the values are taken from.
   --  @param At_Value Index of the first position's first component.
   --  @param Stride Elements between one position's values and the next's.
   --  @param Steps How many positions.
   procedure Blend_Sixteen_Four
     (Sums          : in out Real_Array;
      Weights       : Real_Array;
      At_Weight     : Element_Count;
      Weight_Stride : Element_Count;
      Values        : Real_Array;
      At_Value      : Element_Count;
      Stride        : Element_Count;
      Steps         : Element_Count)
   with Pre => Sums'Length = 64;

   --  What Blend_Run does, reading a value cache kept at half precision.
   --
   --  The narrow cache existed before this and nothing wide read it: a
   --  prompt with --kv-cache f16 spent eighty-one per cent of itself in one
   --  scalar loop and took four times as long as the same prompt at full
   --  precision, which is a storage saving nobody could afford to take.
   --
   --  A position is a hundred and twenty-eight bytes here rather than two
   --  hundred and fifty-six, which is the point: the value blend is two
   --  thirds of everything this program fetches from memory. It pays one
   --  convert for every eight components to get them, so the instruction
   --  count a position goes from twelve to twenty and the bytes halve.
   --
   --  @param Sums Run of sums, added to in place.
   --  @param Weights Vector the scores are taken from.
   --  @param At_Weight Index of the first position's score.
   --  @param Values Half-precision vector the values are taken from.
   --  @param At_Value Index of the first position's first component.
   --  @param Stride Elements between one position's values and the next's.
   --  @param Steps How many positions.
   procedure Blend_Run_Halved
     (Sums      : in out Real_Array;
      Weights   : Real_Array;
      At_Weight : Element_Count;
      Values    : Half_Array;
      At_Value  : Element_Count;
      Stride    : Element_Count;
      Steps     : Element_Count);

   --  Every element of a run replaced by e raised to it, less a constant.
   --
   --  Target (i) becomes exp (Target (i) - Less), which is the shape a
   --  softmax wants: the largest score subtracted so that nothing overflows
   --  and the largest term is one.
   --
   --  Why this is here rather than a call to the library's exponential. A
   --  softmax over an attention row calls that once an element, and a
   --  processor prompt is heads times positions times positions of them: a
   --  profile puts the exponential and the softmax around it at eight and a
   --  half per cent of a 1419-token prompt, nearly all of it inside
   --  __ieee754_exp. One call cannot be vectorized and this shape can --
   --  it is a map, every element independent of every other, which is what
   --  -O3 turns into eight lanes without being asked.
   --
   --  What replaces the call is the standard decomposition: e^x is two
   --  raised to x over the natural logarithm of two, split into a whole
   --  part done by building an exponent and a fraction done by a degree
   --  five polynomial. It is computed in binary32, where the library's is
   --  binary64, and both of those change the answer -- which is what the
   --  conformance sweep is for, as it was for the two insertions above.
   --
   --  The floor at eighty-eight is not a nicety. Below it the true value is
   --  smaller than binary32 holds, and the exponent this builds would wrap
   --  rather than saturate, so a score far behind the leader would come
   --  back as a large number instead of nothing at all.
   --
   --  @param Target Run to replace in place.
   --  @param Less Subtracted from every element before the exponential.
   procedure Exponentiate (Target : in out Real_Array; Less : Real);

   --  Whether Head_Dot and Blend_Run above may use the wide lanes and the
   --  fused multiply-add, which is a fraction of the instructions for the
   --  same arithmetic.
   --
   --  It is told rather than asked, for the reason Quantization's
   --  Use_Wide_Decoders is told: this package interprets what a model file
   --  holds and may not reach a host. The backend that runs it asks and
   --  says so here, once, before any model is read. A caller that never
   --  says leaves both on the loops they had before this existed.
   --
   --  @param Allowed True where the host has the wider instructions.
   procedure Use_Wide_Lanes (Allowed : Boolean);

   --  Admit exact vector transcendental operations after the host backend probes its instruction set.
   --  @param Allowed True only where the host supports the required byte-product instruction set.
   procedure Use_Deep_Lanes (Allowed : Boolean);

   --  Finish eight consecutive attention scores with learned relative bias.
   --  Each lane retains scalar channel accumulation and separate multiply/add.
   --  Unsupported shapes or hosts leave Scores unchanged and return False.
   --
   --  @param Scores Eight dot products, replaced by finished scores.
   --  @param Relative Learned coefficients for one attention head.
   --  @param Table Row-major relative features, Extent rows of Relative'Length.
   --  @param Distance Distance of the first score; subsequent lanes are nearer.
   --  @param Extent Number of valid relative positions; farther lanes have zero bias.
   --  @param Scale Multiplier for each dot product.
   --  @param Sink Learned sink subtracted from each bias.
   --  @param Handled True only when all eight scores were written.
   procedure Relative_Scores_Eight
     (Scores : in out Real_Array; Relative, Table : Real_Array;
      Distance, Extent : Element_Count; Scale, Sink : Real; Handled : out Boolean);

   --  Values into binary16, as To_Half writes each of them: eight a step
   --  through the conversion instruction where Use_Wide_Lanes allowed it
   --  and every one of the eight is finite and either zero or at least the
   --  smallest binary16 subnormal -- where the instruction's rounding, to
   --  nearest and ties to even, is To_Half's to the bit -- and through
   --  To_Half where any is not. A cache's keys and values are written
   --  through this a position at a time.
   --
   --  @param Values What to convert.
   --  @param Halves Receives them, as many as Values holds.
   procedure To_Halves (Values : Real_Array; Halves : out Half_Array)
   with Pre => Halves'Length = Values'Length;

   --  Expand binary16 storage, preserving To_Real's exceptional encodings.
   --  @param Halves Stored values, with arbitrary array bounds.
   --  @param Values Expanded values, with the same length.
   procedure From_Halves (Halves : Half_Array; Values : out Real_Array)
   with Pre => Halves'Length = Values'Length;

   --  Precision of the intermediate stages in RMS normalization.
   --  Binary32_Stages rounds squares, mean and reciprocal root to binary32;
   --  both modes accumulate the reduction in Wide_Real.
   --  @enum Extended_Stages Keep normalization intermediate stages in wide precision.
   --  @enum Binary32_Stages Round squares, mean and reciprocal root to binary32 with a wide reduction.
   type RMS_Arithmetic is (Extended_Stages, Binary32_Stages);

   --  Measure the Binary32_Stages learned-row normalization without writing it.
   --  @param Value Complete input row; squares round before wide accumulation.
   --  @param Epsilon Stabilizer added after rounding the mean.
   --  @return Binary32 multiplier, or zero for an empty row.
   function RMS_Scale (Value : Real_Array; Epsilon : Real) return Real;

   --  Normalize a learned binary32 row in place. Squares round to Real,
   --  the sum is sequential Wide_Real, then scale and weight round separately.
   --  @param Value Row to replace after its complete norm has been measured.
   --  @param Weight Learned gains, with the same length as Value.
   --  @param Epsilon Stabilizer added to the binary32 mean.
   --  @param Finite Optional output validity, checked while writing values.
   --    Null retains the preceding unchecked output loop.
   procedure RMS_Norm_In_Place
     (Value : in out Real_Array; Weight : Real_Array; Epsilon : Real;
      Finite : access Boolean := null);

   --  Root-mean-square normalization with a per-element gain.
   --
   --  Computes Target (i) = Source (i) / sqrt (mean of squares + Epsilon)
   --  multiplied by Weight (i). The mean of squares accumulates in Wide_Real,
   --  which keeps the result stable for the embedding widths this crate
   --  supports.
   --
   --  @param Source Input vector.
   --  @param Weight Per-element gain; must have Source's length.
   --  @param Epsilon Positive stabilizer from the model metadata.
   --  @param Target Output vector; must have Source's length. May alias
   --    Source.
   --  @param Arithmetic Precision of squares, mean and normalization scale.
   procedure RMS_Norm
     (Source  : Real_Array;
      Weight  : Real_Array;
      Epsilon : Real;
      Target  : out Real_Array;
      Arithmetic : RMS_Arithmetic := Extended_Stages);

   --  Unweighted RMS normalization using the Binary32_Stages contract.
   --  Squares round to binary32, accumulate in binary64, then the mean,
   --  scale and output round as in the weighted overload with unit gains.
   --  @param Source Input vector, which may alias Target.
   --  @param Epsilon Stabilizer added to the binary32 mean.
   --  @param Target Output; zeroed when lengths disagree or Source is empty.
   procedure RMS_Norm (Source : Real_Array; Epsilon : Real; Target : out Real_Array);

   --  Layer normalization: centre, scale, then gain and bias.
   --
   --  Not the root-mean-square normalization above with extra steps. That
   --  one divides by the root mean square and leaves the mean where it is;
   --  this one subtracts the mean first, divides by the standard deviation,
   --  and adds a bias afterwards. A model trained with one and read with the
   --  other answers, and answers wrongly.
   --
   --  Falcon and the models shaped like it use this. Everything else here
   --  uses the root-mean-square form, which is why that one is the default
   --  and this one is asked for.
   --
   --  @param Source Values to normalize.
   --  @param Weight Gain, one per element.
   --  @param Bias Added after the gain, one per element.
   --  @param Epsilon Added to the variance before the square root.
   --  @param Target Receives the result; zeroed when the lengths disagree.
   procedure Layer_Norm
     (Source  : Real_Array;
      Weight  : Real_Array;
      Bias    : Real_Array;
      Epsilon : Real;
      Target  : out Real_Array);

   --  Softmax over a vector, in place.
   --
   --  The maximum is subtracted before exponentiation. A non-finite input, a
   --  non-finite sum or a zero sum is reported through Ok rather than
   --  producing a silently meaningless distribution.
   --
   --  @param Target Values to normalize, updated in place.
   --  @param Ok True when the result is a usable distribution.
   procedure Softmax (Target : in out Real_Array; Ok : out Boolean);

   --  The same, with one score that joins the denominator and takes none of
   --  the weight.
   --
   --  A head with a sink can attend to nothing. The sink enters the maximum
   --  and the total exactly as a score would, so it competes with every
   --  real score for the weight -- but nothing is written for it and no
   --  value stands behind it, so when no real score is large the weights
   --  all come out small rather than being forced to sum to one over
   --  whatever happens to be there.
   --
   --  @param Target Scores to normalize, updated in place.
   --  @param Sink The score that joins the denominator and takes no weight.
   --  @param Ok True when the result is a usable distribution.
   procedure Softmax
     (Target : in out Real_Array; Sink : Real; Ok : out Boolean);

   --  SiLU activation, in place: x multiplied by the logistic of x.
   --
   --  @param Target Values to activate, updated in place.
   procedure SiLU (Target : in out Real_Array);

   --  Reference SiTU: softcap both arms, sigmoid the raw gate, and multiply.
   --  Every stage rounds to binary32. SIMD preserves the scalar tanhf/expf
   --  contract; unsupported hosts and tails use scalar platform math.
   --  @param Gate Gate projection, replaced by the activation.
   --  @param Up Up projection, at least as long as Gate and read only.
   --  @param Gate_Cap Positive finite gate softcap.
   --  @param Up_Cap Positive finite up softcap.
   --  @exception Constraint_Error Invalid lengths or softcaps, before writes.
   procedure Reference_SiTU
     (Gate : in out Real_Array; Up : Real_Array; Gate_Cap, Up_Cap : Real);

   --  The platform's tanhf of each element, in place and bit for bit:
   --  sixteen at a time where the processor has AVX-512 and the sixteen
   --  are finite, the C library's tanhf otherwise.
   --  @param Values Values replaced by their hyperbolic tangents.
   procedure Reference_Tanh (Values : in out Real_Array);

   --  The logistic of each element in place, 1 / (1 + e**-x): what SiLU is
   --  without the multiply by the input, for a router that weights its
   --  experts by a sigmoid a score rather than a softmax over them.
   --
   --  @param Target Values to take the logistic of, updated in place.
   procedure Sigmoid (Target : in out Real_Array);

   --  The gate unit one architecture here clamps, in place over the gate.
   --
   --  GPT_OSS does not activate the gate and then multiply by the up
   --  projection, which is what every other architecture here does and what
   --  SiLU above is for. It holds both at a limit first, takes the logistic
   --  at a steeper slope, and adds one to the up projection:
   --
   --     x = min (Gate, Limit)
   --     y = max (-Limit, min (Up, Limit))
   --     Gate = x / (1 + exp (-Alpha * x)) * (y + 1)
   --
   --  So it cannot be written as an activation followed by a multiply: the
   --  clamp reaches both vectors and the one reaches only the second. It is
   --  one procedure for that reason rather than for speed.
   --
   --  @param Gate Gate projection, replaced by the unit's output.
   --  @param Up Up projection, read and not written.
   --  @param Alpha Slope of the logistic.
   --  @param Limit Bound both projections are held to.
   procedure Clamped_Gate
     (Gate  : in out Real_Array;
      Up    : Real_Array;
      Alpha : Real;
      Limit : Real);

   --  Gaussian error unit, in place, in the form the models that want it
   --  were trained with.
   --
   --  The exact function is x times the normal distribution's cumulative
   --  value at x, which needs an error function; what every implementation
   --  of these models uses instead is the hyperbolic-tangent approximation
   --  below, and a model trained against that approximation wants that
   --  approximation rather than the exact function it approximates.
   --
   --  It is close to SiLU and not close enough: the two differ by about a
   --  hundredth of the input at its worst, which is a model that answers
   --  plausibly and not the same way twice.
   --
   --  @param Target Values to transform, updated in place.
   procedure GELU (Target : in out Real_Array);

   --  Each value held under a bound: Cap times the hyperbolic tangent of
   --  the value over Cap, in binary32 through the exponential SiLU and
   --  GELU use. What Gemma2 does to its 256,000 logits a token, which one
   --  at a time through the library's binary64 tangent took longer than
   --  the device took for the token's last layers.
   --
   --  @param Target Values to bound, updated in place.
   --  @param Cap The bound; positive.
   procedure Soft_Cap (Target : in out Real_Array; Cap : Real);

   --  The Gaussian error linear unit itself, x times the normal
   --  distribution's value at x, for the one place a model was trained
   --  against the function rather than its approximation: the merger of
   --  the Qwen3-VL encoder, which the reference writes as torch's GELU
   --  with no approximation named. The two differ by a thousandth of an
   --  input near one, which is a thousandth of a picture's row.
   --
   --  The error function is computed by Abramowitz and Stegun's 7.1.26,
   --  whose error is under 1.5e-7 everywhere -- below what a binary32
   --  output can hold.
   --
   --  @param Target Values to transform, updated in place.
   procedure Exact_GELU (Target : in out Real_Array);

   --  The quick Gaussian unit, x times the logistic of 1.702 x: the one
   --  Qwen2-VL's and CLIP's encoders were trained with, which llama.cpp
   --  computes as its FFN_GELU_QUICK. Within about two hundredths of the
   --  exact unit near one, so not a stand-in for it either way.
   --
   --  @param Target Values to transform, updated in place.
   procedure Quick_GELU (Target : in out Real_Array);

   --  How a head's elements are paired for the rotation.
   --
   --  Interleaved rotates element 2i against element 2i + 1 within a head,
   --  which is what a Llama file's weights are laid out for. Split rotates
   --  element i against element i + Rotary / 2, which is what a Qwen2
   --  file's are. Both are the same rotation by the same angle over
   --  different elements, and a model rotated the wrong way writes
   --  grammatical sentences that do not mean what it meant -- which is how
   --  this came to be told apart.
   --  @enum Interleaved Rotate adjacent component pairs.
   --  @enum Split Rotate matching components from the two half-head regions.
   type Rotary_Pairing is (Interleaved, Split);

   --  How a model stretches the rotation to reach past the context it was
   --  trained on.
   --
   --  Unscaled is the rotation as trained. Linear divides every position by
   --  the factor, which reaches further at the cost of resolution between
   --  neighbouring positions everywhere. Yarn divides the low frequencies,
   --  which carry position over long distances, and leaves the high ones --
   --  which tell neighbours apart -- alone, ramping between the two across a
   --  band of dimensions; it also scales the rotated vector, because
   --  interpolating the angles shrinks the attention scores they produce.
   --  @enum Unscaled Use the rotation at its trained position scale.
   --  @enum Linear Scale positions uniformly by Frequency.
   --  @enum Yarn Blend frequency interpolation across the configured ramp and apply attenuation.
   type Rotary_Scaling_Kind is (Unscaled, Linear, Yarn);

   --  Everything the rotation needs about that stretch.
   --
   --  Frequency is the reciprocal of the factor the file states, so 0.25 is
   --  a model stretched fourfold. Original is the context the model was
   --  trained on, which is what the band of ramped dimensions is derived
   --  from. Beta_Fast and Beta_Slow name that band by how many turns a
   --  dimension makes over the original context: dimensions faster than
   --  Beta_Fast are left as trained, dimensions slower than Beta_Slow are
   --  fully interpolated, and the rest are mixed. Attenuation is the file's
   --  own multiplier on the rotated vector.
   --
   --  The defaults are a model that says nothing, which is the rotation as
   --  trained.
   --  @field Kind Position-scaling algorithm selected by the model.
   --  @field Frequency Reciprocal context extension factor.
   --  @field Original Original training context length used to derive the ramp.
   --  @field Beta_Fast Rotation count marking the unchanged fast-frequency side of the ramp.
   --  @field Beta_Slow Rotation count marking the fully interpolated slow-frequency side of the ramp.
   --  @field Attenuation Multiplier applied to the rotated vector.
   type Rotary_Scaling is record
      Kind        : Rotary_Scaling_Kind := Unscaled;
      Frequency   : Wide_Real := 1.0;
      Original    : Natural := 0;
      Beta_Fast   : Wide_Real := 32.0;
      Beta_Slow   : Wide_Real := 1.0;
      Attenuation : Wide_Real := 1.0;
   end record;

   --  Default rotary position settings with no context extension.
   No_Scaling : constant Rotary_Scaling := (others => <>);

   --  Per-dimension divisors for the rotation's frequencies, when a model
   --  carries them. A model that does not is every element one.
   No_Factors : constant Real_Array (1 .. 0) := [others => 0.0];

   --  A position in three parts, for a rotation that turns some pairs by
   --  where a token stands in time, some by its row and some by its
   --  column: the multimodal rotation of the Qwen-VL family, whose text
   --  tokens have the three equal and whose picture rows do not. A pair
   --  turns by one of the three; which one, the sections say.
   --  @field T Temporal or ordinary text position.
   --  @field H Vertical image position.
   --  @field W Horizontal image position.
   type Rotary_Place is record
      T, H, W : Natural := 0;
   end record;

   --  The same position in every part, which is every text token.
   --
   --  @param Position The position.
   --  @return The place with the three parts equal to it.
   function Everywhere (Position : Natural) return Rotary_Place
   is ((T => Position, H => Position, W => Position));

   --  How the pairs of a head are dealt among the three parts: T pairs to
   --  time, H to the row, W to the column, E to a fourth part that turns
   --  by time here, dealt round in that order until the pairs run out.
   --  Interleaved deals them one at a time -- time, row, column, time,
   --  row, column ... -- for as many rounds as each part has, which is the
   --  Qwen3-VL and Qwen3.5 arrangement; not interleaved deals them in
   --  runs, the Qwen2-VL one. All zero is no dealing at all: every pair
   --  turns by time, which is the ordinary rotation.
   --  @field T Rotary pairs assigned to the temporal position.
   --  @field H Rotary pairs assigned to the vertical position.
   --  @field W Rotary pairs assigned to the horizontal position.
   --  @field E Additional pairs assigned to the temporal position.
   --  @field Interleaved Deal pairs round-robin among the active sections rather than in contiguous runs.
   type Rotary_Sections is record
      T, H, W, E  : Natural := 0;
      Interleaved : Boolean := False;
   end record;

   --  Ordinary rotary position encoding with every pair using the temporal position.
   No_Sections : constant Rotary_Sections := (others => <>);

   --  Which part a pair turns by, under the sections.
   --
   --  @param Pair The pair, from zero.
   --  @param Sections How the pairs are dealt.
   --  @param Place The position in its three parts.
   --  @return The part's position.
   function Part_Of
     (Pair : Element_Count; Sections : Rotary_Sections; Place : Rotary_Place)
      return Natural;

   --  The cosines and the sines a position turns by, tabulated.
   --
   --  What Apply_Rotary_Pair computes before it touches a vector, exposed
   --  because a caller that means to rotate somewhere else needs the table
   --  and not the loop: everything an architecture varies -- the stretch,
   --  its ramp across a band of dimensions, the per-dimension divisors, the
   --  attenuation -- is in these two numbers a pair, and nothing after them
   --  is architecture at all. A device kernel handed this table rotates
   --  every model this program reads without knowing what any of them is.
   --
   --  Kept in the wide format for the same reason the rotation keeps it:
   --  rounding the table would round twice where the rotation rounds once,
   --  and move every rotated vector off the bits every other path produces.
   --
   --  @param Rotary How many components of a head turn.
   --  @param Position The position being turned to.
   --  @param Base The frequency base the model states.
   --  @param Scaling How the model stretches the rotation.
   --  @param Factors The per-dimension divisors, or none.
   --  @param Backwards True to turn back rather than forward.
   --  @param First_Pair Which pair the two arrays begin at, so that a
   --    caller holding a run of the table on the stack may fill it a run at
   --    a time. Zero for the whole of it.
   --  @param Cosines Receives one cosine a pair, as many as it holds.
   --  @param Sines Receives one sine a pair, the same count.
   --  @param Sections How the pairs are dealt among the parts of Place;
   --    none for a rotation by Position alone.
   --  @param Place The position in three parts, read where Sections deal
   --    the pairs; Position otherwise.
   procedure Rotary_Table
     (Rotary     : Element_Count;
      Position   : Natural;
      Base       : Wide_Real;
      Scaling    : Rotary_Scaling := No_Scaling;
      Factors    : Real_Array := No_Factors;
      Backwards  : Boolean := False;
      First_Pair : Element_Count := 0;
      Cosines    : out Wide_Real_Array;
      Sines      : out Wide_Real_Array;
      Sections   : Rotary_Sections := No_Sections;
      Place      : Rotary_Place := (others => 0));

   --  Two vectors rotated at one position, by one table of angles.
   --
   --  A position rotates its queries and its keys, and the angles are the
   --  same for both: they depend on the pair and the position and on
   --  nothing else. Rotating them apart computed the table twice, and a
   --  power, a cosine and a sine a pair are the most expensive arithmetic
   --  in this package -- a third of what the rotation costs, measured by
   --  taking the transcendentals out.
   --
   --  Bit for bit what two separate calls give: the same angles by the same
   --  expressions, and a pair touches two elements of one head that no
   --  other pair or head touches.
   --
   --  @param Vector First vector, rotated in place.
   --  @param Heads Heads it holds.
   --  @param Second Second vector, rotated in place; may hold no heads.
   --  @param Second_Heads Heads it holds, or zero for none.
   --  @param Head_Size Elements a head holds in either.
   --  @param Rotary Elements of a head the rotation reaches.
   --  @param Position Where in the context both vectors sit.
   --  @param Base The angle base the architecture states.
   --  @param Scaling How the context was stretched, if it was.
   --  @param Factors A frequency divisor a pair, where the file carries one.
   --  @param Pairing Whether a pair is adjacent or half a head apart.
   --  @param Backwards Whether to turn the other way.
   --  @param Sections How the pairs are dealt among the parts of Place;
   --    none for a rotation by Position alone.
   --  @param Place The position in three parts, read where Sections deal
   --    the pairs.
   --  @param Offset Where in a head the rotated slice begins: nought to
   --    rotate a head from its first element, DeepSeek's nope width to
   --    rotate the trailing slice.
   procedure Apply_Rotary_Pair
     (Vector          : in out Real_Array;
      Heads           : Element_Count;
      Second          : in out Real_Array;
      Second_Heads    : Element_Count;
      Head_Size       : Element_Count;
      Rotary          : Element_Count;
      Position        : Natural;
      Base            : Wide_Real;
      Scaling         : Rotary_Scaling := No_Scaling;
      Factors         : Real_Array := No_Factors;
      Pairing         : Rotary_Pairing := Interleaved;
      Backwards       : Boolean := False;
      Sections        : Rotary_Sections := No_Sections;
      Place           : Rotary_Place := (others => 0);
      Offset          : Element_Count := 0);

   --  Rotary positional encoding, in place.
   --
   --  Elements beyond Rotary are left unchanged.
   --
   --  @param Vector Head-major vector holding Heads heads of Head_Size
   --    elements each, updated in place.
   --  @param Heads Number of heads in Vector.
   --  @param Head_Size Elements per head.
   --  @param Rotary Number of leading elements per head to rotate; must be
   --    even and at most Head_Size.
   --  @param Position Absolute token position.
   --  @param Base RoPE frequency base from the model metadata.
   --  @param Scaling How the model stretches the rotation, if it does.
   --  @param Factors One divisor per rotated pair, indexed from its own
   --    first element, or an empty array when the model carries none. A
   --    wrong length is ignored rather than applied part way.
   --  @param Pairing Which elements of a head are rotated against which.
   --  @param Backwards Rotate the other way, by the same angle.
   --
   --    What it is for is moving a key that was rotated at one position to
   --    another: the angle is linear in the position, so undoing a shift of
   --    N positions is a rotation by the angle N stands for, the other way
   --    round. A context that drops its oldest tokens and slides the rest
   --    down needs exactly that, and without it the keys would describe
   --    positions the text no longer has.
   --  @param Sections How the pairs are dealt among the parts of Place;
   --    none for a rotation by Position alone.
   --  @param Place The position in three parts, read where Sections deal
   --    the pairs.
   --  @param Offset Where in a head the rotated slice begins: nought to
   --    rotate a head from its first element, DeepSeek's nope width to
   --    rotate the trailing slice.
   procedure Apply_Rotary
     (Vector          : in out Real_Array;
      Heads           : Element_Count;
      Head_Size       : Element_Count;
      Rotary          : Element_Count;
      Position        : Natural;
      Base            : Wide_Real;
      Scaling         : Rotary_Scaling := No_Scaling;
      Factors         : Real_Array := No_Factors;
      Pairing         : Rotary_Pairing := Interleaved;
      Backwards       : Boolean := False;
      Sections        : Rotary_Sections := No_Sections;
      Place           : Rotary_Place := (others => 0);
      Offset          : Element_Count := 0);

   --  Rotary positional encoding by a table Rotary_Table made, in place.
   --
   --  Apply_Rotary's rotation with its angles worked out beforehand: every
   --  layer of a token turns by the same angles where it has the same base
   --  and stretch, and the table is a power, a sine and a cosine a pair in
   --  double precision -- made once, it is not made forty-four times.
   --
   --  @param Vector Head-major vector holding Heads heads of Head_Size
   --    elements each, updated in place.
   --  @param Heads Number of heads in Vector.
   --  @param Head_Size Elements per head.
   --  @param Rotary Number of leading elements per head to rotate.
   --  @param Cosines A cosine a pair, Rotary / 2 of them.
   --  @param Sines A sine a pair, as many.
   --  @param Pairing Which elements of a head are rotated against which.
   --  @param Offset Where in a head the rotated slice begins.
   procedure Apply_Rotary_Table
     (Vector    : in out Real_Array;
      Heads     : Element_Count;
      Head_Size : Element_Count;
      Rotary    : Element_Count;
      Cosines   : Wide_Real_Array;
      Sines     : Wide_Real_Array;
      Pairing   : Rotary_Pairing := Interleaved;
      Offset    : Element_Count := 0);

   --  Report whether every element is finite.
   --
   --  @param Item Values to test.
   --  @return True when no element is infinite or NaN.
   function All_Finite (Item : Real_Array) return Boolean;

end Model_Runner.Kernels;
