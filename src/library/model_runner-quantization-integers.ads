with Interfaces;

with Model_Runner.Bytes;
with Model_Runner.GGUF;
with Model_Runner.Numerics;
with Model_Runner.Shares;

--  Products of quantized weights with activations quantized to a byte.
--
--  What this is for. A weight in this file's formats is already a small
--  integer and a scale; the vector it is multiplied by is binary32. Widening
--  the weight to binary32 to meet it is what the floating-point path does,
--  and it costs two conversions and a binary64 multiply-add an element. If
--  the vector is rounded to a byte first, with a scale of its own for every
--  thirty-two of them, a block product becomes an integer sum of thirty-two
--  small products -- exact, since it cannot exceed 32 * 127 * 127 -- and one
--  multiply by the product of the two scales. That is the arithmetic every
--  fast runtime does, and it is the reason this one was an order of
--  magnitude behind on a prompt.
--
--  What it costs. The vector is rounded, once, before the product rather than
--  inside it. Nothing else is: the weights are read as the file holds them
--  and the block sums are exact, so this path is more accurate than the
--  floating-point one within a block and less accurate across the vector. The
--  bound it answers to is stated in the conformance suite beside the bounds
--  for the other lossy modes, and it is measured rather than assumed.
--
--  Quantizing is a pure function of the vector, which is what lets the task
--  submitting a matrix product do it once for every worker: a batch, a worker
--  count and a single token all see the same bytes, so a result does not
--  depend on how the work was cut up.
--
--  Task safety: pure functions on caller-supplied buffers, no state.
package Model_Runner.Quantization.Integers is
   --  Products of quantized weights with activations quantized to a byte.

   use type Model_Runner.Numerics.Real;

   --  Shared numerical element count type.
   subtype Element_Count is Model_Runner.Numerics.Element_Count;
   --  Shared numerical element index type.
   subtype Element_Index is Model_Runner.Numerics.Element_Index;

   --  Elements one activation block holds.
   --
   --  Thirty-two, because that is what the eight-bit and four-bit block
   --  formats hold and what a 256-element super-block divides into: a weight
   --  block and a whole number of activation blocks line up, so a block
   --  product is one integer sum times one product of two scales. A width
   --  that did not divide every weight block would leave a partial sum at a
   --  block boundary, which is what made folding the multiply into the
   --  four-bit decode 1.79 times slower and is written out above
   --  Accumulate_Dot.
   Activation_Block : constant := 32;

   --  And the super-block the k-quants are quantized against.
   --
   --  A four-bit or five-bit k-quant weight holds a scale and a minimum for
   --  each of eight thirty-two element sub-blocks, and the minimum's term of
   --  the product is the sub-block's minimum against the activation's sum
   --  over the same thirty-two. With a scale for every thirty-two
   --  activations that term is eight floating-point multiply-adds a
   --  super-block, each of them widening a byte and a sum; with one scale
   --  for all two hundred and fifty-six the activation's scale comes out of
   --  the sum, what is left is a dot product of eight whole numbers against
   --  eight whole numbers, and the whole of it converts once.
   --
   --  This is what llama.cpp's Q8_K is for and is the only reason it exists:
   --  the same bytes, quantized against a coarser scale, so that a k-quant's
   --  minimum term is integer arithmetic.
   --
   --  It is not used for every format, because it is not free: one scale
   --  over two hundred and fifty-six values is a coarser quantization than
   --  eight over thirty-two each, and the eight-bit format gains nothing
   --  from it -- its kernel has no minimum term and is waiting for memory
   --  rather than for arithmetic. Supers_Vectors says who gets it.
   Activation_Super : constant := 256;

   --  And the sixteen a six-bit k-quant's scale covers.
   --
   --  Q6_K keeps a scale for every sixteen elements where every other
   --  format here keeps one for every thirty-two, so its insertion wants
   --  the activation summed over sixteen as well. That sum is a pass over
   --  the activation and nothing else, and it used to be taken inside the
   --  kernel -- which is called once for every row tile, so a thirty-two
   --  thousand row output projection formed the same hundred and twenty
   --  eight sums a thousand times. The quantizer already walks every byte
   --  and already carries a running total; it now writes the total out at
   --  the halfway point as well, which costs one store for every thirty-two
   --  elements and removes the loop rather than moving it.
   Activation_Half : constant := 16;

   --  One quantized activation.
   type Byte_Signed is range -128 .. 127 with Size => 8;

   --  A run of quantized activations, indexed from zero as Real_Array is.
   type Signed_Array is array (Element_Index range <>) of Byte_Signed
     with Component_Size => 8;

   --  A run of exact block sums.
   type Sum_Array is array (Element_Index range <>) of Interfaces.Integer_32;

   --  Whether a run of vectors of this width can be quantized at all.
   --
   --  It cannot when the width is not a whole number of blocks. There is no
   --  partial-block arithmetic here on purpose: a tensor whose width is not a
   --  multiple of the block takes the floating-point path, decided once when
   --  a model is prepared rather than once per product.
   --
   --  @param Columns Width of one vector.
   --  @return True when the width is a positive multiple of the block.
   function Is_Packable (Columns : Element_Count) return Boolean
   is (Columns > 0 and then Columns mod Activation_Block = 0);

   --  Whether a product of this format, with this many vectors, will
   --  actually reach the integer path.
   --
   --  Has_Integer_Kernel is a pure function of the format and says what a
   --  format could be multiplied as; this says what it will be. The two
   --  used to differ for the k-quants, which had a kernel for one vector
   --  and a kernel for a strip of four and nothing between, and the
   --  difference mattered to exactly one caller and a great deal to it:
   --  quantizing the activations for a product that then declines to use
   --  them is the whole cost of the packing and none of its benefit, and it
   --  measured forty per cent of a generated token before this was asked.
   --
   --  The strip has since learned to carry fewer than four vectors -- the
   --  lanes past the last real one recompute it and drop the answer -- and
   --  the gap between one and four was still sent to the floating-point
   --  path by the rule here and by the kernels' own floor. It was found
   --  by a drafted round on a mixture of experts: a verification batch of
   --  two or three positions is exactly that gap, and an expert two of
   --  them chose cost seven times what one choosing it did. Every count
   --  goes the integer way now, and the two agree again.
   --
   --  @param Format Weight format.
   --  @param Count Vectors in the product.
   --  @param Interleaved Whether the weights are laid out a panel of rows
   --    at a time, which the four-bit k-quant's panel kernel answers every
   --    count from -- and has to, because a matrix in panels has no other
   --    kernel to fall to but the floating-point one.
   --  @return Whether to quantize the activations for it.
   --  @param Reference_Arithmetic Use the model-defined reference reduction,
   --    including row-major Q5_0 on a supported vector host.
   function Packs_Vectors
     (Format : Model_Runner.GGUF.Tensor_Type;
      Count  : Element_Count;
      Interleaved : Boolean := False;
      Reference_Arithmetic : Boolean := False) return Boolean;

   --  Whether this format's activations are quantized a super-block at a
   --  time rather than a block at a time.
   --
   --  The four-bit and five-bit k-quants, and nothing else: they are the
   --  formats with a minimum term, and the term is what the coarser scale
   --  buys. No condition on the width is needed, because a k-quant weight
   --  block is two hundred and fifty-six elements and a row is a whole
   --  number of them -- so a row of one of these is always a whole number
   --  of super-blocks.
   --
   --  Scales and Totals keep their shapes either way: a super-block writes
   --  its one scale into all eight of its blocks' slots and its sums are
   --  still one for every thirty-two. Every other reader of them is
   --  unchanged, and the kernels that know the eight are equal are the only
   --  ones that read one of them and skip seven.
   --
   --  @param Format Weight format.
   --  @return Whether to quantize its activations by super-block.
   function Supers_Vectors
     (Format : Model_Runner.GGUF.Tensor_Type) return Boolean;

   --  Whether this package multiplies a weight format without decoding it
   --  into binary32 first.
   --
   --  A pure function of the format and the layout, so it can be asked
   --  rather than told: nothing about it depends on the host, and a format
   --  this answers False for is one the caller computes the other way.
   --
   --  The layout is a parameter because three formats have a kernel only in
   --  panels. Q4_1 and Q5_1 keep a minimum a block and the row-major tile
   --  has no place to put its term -- the tile's one correction is an
   --  integer shared by every row of it, and these formats' is a different
   --  number for each -- where the panel kernel has eight lanes and a lane
   --  is a row. Q5_0 has a centring the tile could carry but a fifth bit it
   --  could not: the file keeps that bit as bit J of a word, so the shift
   --  varies with the element, and only a layout that decides the shift at
   --  load time makes it an immediate. Answering True for the row-major
   --  layout would quantize the activations for a product that then
   --  declines to use them, which is the whole cost of the packing and none
   --  of its benefit.
   --
   --  @param Format Weight format.
   --  @param Interleaved Whether the weights are laid out a panel of rows
   --    at a time.
   --  @return True when Accumulate_Rows implements it -- which for a
   --    panel is only where the deepest compilation may be entered.
   --  @param Reference_Arithmetic Select the reference arithmetic kernels.
   function Has_Integer_Kernel
     (Format      : Model_Runner.GGUF.Tensor_Type;
      Interleaved : Boolean := False;
      Reference_Arithmetic : Boolean := False) return Boolean;

   --  Allow the product built for the wider instruction set.
   --
   --  Told rather than asked, and told once before any product is
   --  dispatched: this package interprets what a model file holds and may
   --  not reach a host, so the question is asked where a host may be
   --  reached and the answer pushed here.
   --
   --  @param Allowed True where the host has the wider instructions.
   procedure Use_Wide_Rows (Allowed : Boolean);

   --  Whether the deepest compilation may be entered.
   --
   --  A narrower promise than the wide one and a separate question: it needs
   --  the byte dot product, which is an AVX-512 instruction, and the
   --  compilation carrying it is built for the whole of that set. Told the
   --  same way and for the same reason.
   --
   --  @param Allowed True only where the host answered plainly.
   procedure Use_Deep_Rows (Allowed : Boolean);

   --  Whether one vector's product in this format costs its kernel more
   --  than the memory takes to bring the bytes -- the k-quants' unpacking,
   --  the grid formats' lookups -- so that every share there is pays,
   --  where a format the memory answers saturates it with a few.
   --
   --  @param Format The weights' format.
   --  @return True for Q4_K, Q5_K, Q6_K and the grid formats.
   function Decodes_Dearly (Format : Model_Runner.GGUF.Tensor_Type) return Boolean;

   --  Whether a product of two to four vectors in this format has a kernel
   --  of its own here, which reads each weight once for them all: Q4_K and
   --  the grid formats, where the deepest compilation runs. Elsewhere a caller does better
   --  taking a few vectors one at a time than on the tile meant for many.
   --
   --  @param Format The weights' format.
   --  @return True where the few vectors go together.
   function Takes_Few_Together
     (Format : Model_Runner.GGUF.Tensor_Type) return Boolean;

   --  Quantize a run of vectors to one byte an element.
   --
   --  Symmetric and per block: the scale is the block's largest magnitude
   --  over 127, and an element is its value over that scale rounded to
   --  nearest with ties away from zero. A block of zeros gets a scale of zero
   --  and bytes of zero, which multiplies out to zero as it should, and a
   --  block holding anything that is not finite is refused rather than
   --  rounded -- a not-a-number has no nearest byte, and a caller reading Ok
   --  takes the floating-point path where the value will be reported by the
   --  finiteness checks that already exist.
   --
   --  Totals carries the sum of each block's bytes. Nothing reads it for a
   --  format whose block is a scale and no offset; every format that carries
   --  a minimum as well needs it, because the product of a weight d*q + m
   --  with an activation da*qa is d*da*sum(q*qa) + m*da*sum(qa), and the
   --  second term is this table. It costs four bytes a block to keep and a
   --  redesign to add later.
   --
   --  @param Vectors Count vectors laid end to end, each Columns wide.
   --  @param Count Number of vectors.
   --  @param Columns Width of one vector.
   --  @param Values Quantized elements, Count * Columns of them from
   --    Values'First.
   --  @param Scales One scale for every Activation_Block elements of Values,
   --    from Scales'First.
   --  @param Totals One sum for every Activation_Block elements of Values,
   --    from Totals'First.
   --  @param Ok True when the shape is packable, every buffer had room, and
   --    every element read was finite. False leaves the three outputs as they
   --    were rather than half filled.
   --  @param Halves One sum for every Activation_Half elements, from
   --    Halves'First. Two of these add up to the block's own total; the
   --    six-bit k-quant is the only reader and wants them at that width.
   --  @param Super Quantize by super-block rather than by block, which
   --    Supers_Vectors decides from the weight format. The width must be a
   --    whole number of super-blocks, and a shape that is not is refused.
   --  @param Reference_Rounding Use direct reciprocal scaling and ties-to-even
   --    rounding; use signed maxima for Q8_K super-blocks. Block scales stay
   --    binary32 unless Half_Scales selects binary16 storage.
   --  @param Half_Scales Round stored reference scales to binary16.
   procedure Quantize_Vectors
     (Vectors : Model_Runner.Numerics.Real_Array;
      Count   : Element_Count;
      Columns : Element_Count;
      Values  : out Signed_Array;
      Scales  : out Model_Runner.Numerics.Real_Array;
      Totals  : out Sum_Array;
      Halves  : out Sum_Array;
      Ok      : out Boolean;
      Super   : Boolean := False;
      Reference_Rounding : Boolean := False;
      Half_Scales : Boolean := False);

   --  How many blocks such a run is cut into.
   --
   --  A caller that means to quantize a run in pieces asks this first, so
   --  that the pieces are counted the same way the quantizer counts them
   --  rather than by arithmetic repeated at the call site.
   --
   --  @param Count Number of vectors.
   --  @param Columns Width of one vector.
   --  @return The block count, or zero for a shape this cannot pack.
   function Packed_Blocks
     (Count : Element_Count; Columns : Element_Count) return Element_Count;

   --  Quantize the blocks from First to Last and no others.
   --
   --  Exactly what Quantize_Vectors does, over a range of its blocks. A
   --  block is independent of every other -- its own scale, its own bytes,
   --  its own total -- so the same run cut into pieces and quantized in any
   --  order writes the same bytes as quantizing it whole, which is what
   --  lets this be shared between tasks.
   --
   --  Why it exists. Quantizing a batch runs on the task that submits the
   --  product, before the workers are woken, because every worker needs all
   --  of the activation and none can start without it. Profiled by thread
   --  on a 1419-token prompt, that is one and a half per cent of the
   --  program's samples on one thread of eight -- small in a profile and
   --  about nine per cent of the clock, for the reason `### The serial
   --  half` in the README gives.
   --
   --  @param Vectors Count vectors laid end to end, each Columns wide.
   --  @param Count Number of vectors.
   --  @param Columns Width of one vector.
   --  @param First First block to quantize, zero based.
   --  @param Last Last block to quantize; Last < First does nothing.
   --  @param Values Quantized elements; only this range's are written.
   --  @param Scales One scale for every Activation_Block elements.
   --  @param Totals One sum for every Activation_Block elements.
   --  @param Ok True when the shape is packable, every buffer had room, and
   --    every element this range read was finite.
   --  @param Halves One sum for every Activation_Half elements; only this
   --    range's are written.
   --  @param Super Quantize by super-block rather than by block, which
   --    requires First to begin one and Last to end one -- eight blocks to
   --    a super-block -- and is refused otherwise.
   --  @param Reference_Rounding Use reference block or super-block rounding.
   --  @param Half_Scales Round stored reference scales to binary16.
   procedure Quantize_Blocks
     (Vectors : Model_Runner.Numerics.Real_Array;
      Count   : Element_Count;
      Columns : Element_Count;
      First   : Element_Count;
      Last    : Element_Count;
      Values  : out Signed_Array;
      Scales  : out Model_Runner.Numerics.Real_Array;
      Totals  : out Sum_Array;
      Halves  : out Sum_Array;
      Ok      : out Boolean;
      Super   : Boolean := False;
      Reference_Rounding : Boolean := False;
      Half_Scales : Boolean := False);

   --  How many rows one call of Accumulate_Rows computes at once.
   --
   --  Four, and measured rather than reasoned: a 110-token prompt takes
   --  2.120 s at two rows, 1.948 s at four and 2.122 s at eight. Four sets
   --  of accumulators and one activation block are what fit in registers
   --  together, and four is enough chains to interleave against a
   --  multiply-add latency. A caller with fewer rows left than this passes
   --  fewer; the kernel is written for the general count and this is only
   --  the largest tile it will take.
   --
   --  Eight rather than the four it was, and what changed is not this
   --  kernel but how many vectors reach it. A tile reads the activation
   --  once and the activation is re-read once per tile, so the traffic it
   --  saves grows with the batch: at the thirty-two vectors a pass that was
   --  the default when four was chosen, eight measured worse -- 2.122 s
   --  against 1.948 -- and at the hundred and twenty-eight that a prompt is
   --  read in now it measures better, 1.281 s against 1.379.
   --
   --  Which is why Wanted_Tile exists rather than this deciding alone: a
   --  generated token is one vector, where the activation is two kilobytes
   --  and in the nearest cache whatever the tile, and there eight is
   --  slightly worse than four -- 2.593 s against 2.545. The tile that
   --  suits a prompt is not the tile that suits a token.
   Row_Tile : constant := 32;

   --  How many rows to ask for, given how many vectors are being multiplied.
   --
   --  @param Count Vectors in the pass.
   --  @return The tile to ask Accumulate_Rows for.
   function Wanted_Tile (Count : Element_Index) return Element_Index
   is (if Count > 1 then Row_Tile else 4);

   --  The same product over several consecutive rows at once.
   --
   --  A row at a time reads the activation once per row: for a matrix of two
   --  thousand rows that is two thousand passes over the same bytes, which
   --  sit in the nearest cache and are still loaded two thousand times.
   --  Reading it once for four rows is the whole of what this adds, and the
   --  four rows also give the processor four independent chains where one
   --  gave it one.
   --
   --  A row's blocks are accumulated first to last whatever the tile, so a
   --  row's value does not depend on how many rows were computed beside it
   --  -- which is what lets a share of a matrix be cut anywhere.
   --
   --  @param Format Weight format; one Has_Integer_Kernel answers True for.
   --  @param Data Buffer holding the weight blocks.
   --  @param Offset Byte position of the first row's first block.
   --  @param Row_Bytes Distance in bytes from one row to the next.
   --  @param Rows Rows to compute, at most Row_Tile.
   --  @param Blocks Blocks in one row.
   --  @param Values Quantized activations, as Quantize_Vectors wrote them.
   --  @param Scales Activation scales, one per block of Values.
   --  @param Totals Activation block sums, one per block of Values.
   --  @param Halves Activation sums, one for every Activation_Half
   --    elements of Values.
   --  @param First Index in Values of the first element of vector zero.
   --  @param Stride Distance in Values from one vector to the next.
   --  @param Count Number of vectors.
   --  @param Sums Rows * Count accumulators from Sums'First, row major:
   --    row R vector K is at R * Count + K. Added to, and left as they were
   --    when Ok is False.
   --  @param Ok True when the format has an integer kernel, every row lay
   --    wholly inside Data, and every element the call would read lay inside
   --    Values and its two tables.
   --  @param Interleaved Whether Data holds the weights a panel of rows at
   --    a time rather than a row at a time, which the pass that writes such
   --    a copy sets and nothing else does. See
   --    Model_Runner.Quantization.Interleave.
   --  @param Reference_Arithmetic Use the reference binary32 lane reduction
   --    for supported row-major formats; other formats retain their kernel.
   --  @param Metadata Optional immutable native header scales in row/block order.
   --  @param Tiled Whether the weight's model asked for llama.cpp's tiled
   --    byte products (Model_Runner.Tensors.View.Tiled): a batch of eight
   --    and more of the formats they cover is summed in their order, which
   --    is not the other kernels'.
   procedure Accumulate_Rows
     (Format    : Model_Runner.GGUF.Tensor_Type;
      Data      : Model_Runner.Bytes.Byte_Array;
      Offset    : Model_Runner.Bytes.Byte_Count;
      Row_Bytes : Model_Runner.Bytes.Byte_Count;
      Rows      : Element_Count;
      Blocks    : Element_Count;
      Values    : Signed_Array;
      Scales    : Model_Runner.Numerics.Real_Array;
      Totals    : Sum_Array;
      Halves    : Sum_Array;
      First     : Element_Count;
      Stride    : Element_Count;
      Count     : Element_Count;
      Sums      : in out Model_Runner.Numerics.Wide_Real_Array;
      Ok        : out Boolean;
      Interleaved : Boolean := False;
      Reference_Arithmetic : Boolean := False;
      Metadata : Model_Runner.Numerics.Real_Array := [];
      Tiled : Boolean := False);

   --  Reference products written directly in vector-major output order.
   --  An optional same-shape native partner shares each activation read.
   --  Unsupported profiles or malformed ranges return before output writes.
   --  @param Format Shared quantization format.
   --  @param Data Native or interleaved weight bytes.
   --  @param Offset First weight byte.
   --  @param Row_Bytes Native row stride.
   --  @param Rows Number of output rows.
   --  @param Blocks Quantization blocks per row.
   --  @param Values Packed activation bytes.
   --  @param Scales Activation scales.
   --  @param Totals Activation block totals.
   --  @param Halves Activation half-block totals.
   --  @param First First activation coordinate.
   --  @param Stride Activation vector stride.
   --  @param Count Number of vectors.
   --  @param Target Receives completed binary32 products.
   --  @param Result_First First output row within each vector.
   --  @param Result_Stride Output vector stride.
   --  @param Ok True after all products are written.
   --  @param Interleaved Whether Data uses eight-row panels.
   --  @param Metadata Optional compact physical weight coefficients.
   --  @param Partner Optional second native weight matrix.
   --  @param Partner_Offset First partner byte.
   --  @param Partner_Metadata Optional partner coefficients.
   --  @param Partner_Target Receives partner products; must not alias Target.
   --  @param Result_Members Optional destination vector index for each input; distinct and in range.
   --  @param Input_Members Optional source vector indices; repeated indices are permitted.
   procedure Reference_Products
     (Format : Model_Runner.GGUF.Tensor_Type; Data : Model_Runner.Bytes.Byte_Array;
      Offset, Row_Bytes : Model_Runner.Bytes.Byte_Count; Rows, Blocks : Element_Count;
      Values : Signed_Array; Scales : Model_Runner.Numerics.Real_Array; Totals, Halves : Sum_Array;
      First, Stride, Count : Element_Count; Target : access Model_Runner.Numerics.Real_Array;
      Result_First, Result_Stride : Element_Count; Ok : out Boolean;
      Interleaved : Boolean := False; Metadata : Model_Runner.Numerics.Real_Array := [];
      Partner : Model_Runner.Bytes.Byte_Array := []; Partner_Offset : Model_Runner.Bytes.Byte_Count := 0;
      Partner_Metadata : Model_Runner.Numerics.Real_Array := [];
      Partner_Target : access Model_Runner.Numerics.Real_Array := null;
      Result_Members : Model_Runner.Shares.Member_Rows := [];
      Input_Members : Model_Runner.Shares.Member_Rows := []);

   --  Decode compact immutable K-block group coefficients without weight expansion.
   --  @param Format Q4_K, Q5_K or Q6_K.
   --  @param Data Native block storage.
   --  @param Offset Position of the block in Data.
   --  @param Into Sixteen coefficient bytes.
   --  @param Ok True when both buffers fit.
   procedure Reference_Coefficients
     (Format : Model_Runner.GGUF.Tensor_Type; Data : Model_Runner.Bytes.Byte_Array;
      Offset : Model_Runner.Bytes.Byte_Count; Into : out Model_Runner.Bytes.Byte_Array;
      Ok : out Boolean);

   --  Pack one transformed block using an optional peak measured while producing it.
   --  @param Vectors Thirty-two finite activation candidates.
   --  @param Values Receives their reference bytes.
   --  @param Scale Receives the stored activation scale.
   --  @param Earlier First sixteen-byte sum.
   --  @param Total Complete block sum.
   --  @param Ok True when shape and values are supported.
   --  @param Half_Scales Round only the stored scale to binary16.
   --  @param Known_Peak Nonnegative finite peak already measured by the producer;
   --    a negative value requests ordinary measurement and finite checking.
   procedure Pack_Reference_Block
     (Vectors : Model_Runner.Numerics.Real_Array; Values : out Signed_Array;
      Scale : out Model_Runner.Numerics.Real; Earlier, Total : out Interfaces.Integer_32;
      Ok : out Boolean; Half_Scales : Boolean := False;
      Known_Peak : Model_Runner.Numerics.Real := Model_Runner.Numerics.Real'(-1.0));

   --  Rows a call takes at once when the weights are laid out in panels.
   --
   --  A tile has to be a whole number of panels, and past that nothing
   --  decides it: the kernel walks a panel at a time and a row's blocks
   --  first to last, so unlike the row-major tile this one changes no
   --  answer. Thirty-two is four panels and is what a share boundary
   --  already falls on; one panel, which is the reading Wanted_Tile makes
   --  for a single vector, measured level with it.
   Panel_Tile : constant := 32;

end Model_Runner.Quantization.Integers;
