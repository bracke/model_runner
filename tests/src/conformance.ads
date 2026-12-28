with Tiny_Model;

--  Conformance of the engine against the independent reference.
--
--  The engine and Reference_Transformer compute the same logits by different
--  routes, in different arithmetic. Agreement between them is the strongest
--  correctness evidence available without an external model, because a shared
--  mistake would have to be made twice, differently.
--
--  Tolerance. The engine stores weights as binary32 and accumulates
--  length-dependent reductions in binary64; the reference computes entirely in
--  binary64. The two therefore agree closely but not bit for bit, and the
--  comparison is relative with an absolute floor for logits near zero.
--
--  Task safety: a run uses one task.
package Conformance is

   --  Largest accepted relative difference between an engine logit and the
   --  reference logit for the same token.
   Relative_Tolerance : constant := 1.0E-3;

   --  Absolute floor, so that a logit near zero is not judged by a relative
   --  difference that has no meaning there.
   Absolute_Tolerance : constant := 1.0E-4;

   --  What repacking to brain floats is allowed to move a logit by.
   --
   --  A brain float keeps eight mantissa bits where binary32 keeps
   --  twenty-three, so a weight rounded into one carries about a thousandth
   --  of relative error, and a matrix product over thousands of them
   --  accumulates. It is the one lossy thing this program does, and it had
   --  no number attached to it: the README said it "can change what the
   --  model says" and reported that the text happened not to change, which
   --  is an anecdote. These are what the comparison measured, rounded up to
   --  the next round figure.
   --  Raised from 1.0E-1 when the three-bit superblock arrived: its weights
   --  are the coarsest here, so rounding them again into eight mantissa bits
   --  moves a logit furthest. It read 0.254 then and 0.137 once the widest
   --  fixtures were narrowed, which is a reminder that the figure describes
   --  the fixture as much as the flag. The bound is what has been measured,
   --  rounded up, and left there rather than tightened after every change.
   Lossy_Relative_Tolerance : constant := 5.0E-2;
   Lossy_Absolute_Tolerance : constant := 3.0E-1;

   --  What storing the context in half precision is allowed to move a logit
   --  by. A binary16 keeps ten mantissa bits where binary32 keeps
   --  twenty-three, and what is rounded is not a weight but a key or a value
   --  that attention reads back, so the error enters once per position
   --  rather than once per product. Measured over this sweep and rounded up,
   --  as the repacking bound was.
   Cached_Relative_Tolerance : constant := 5.0E-2;
   Cached_Absolute_Tolerance : constant := 1.0E-1;

   --  And what the device's tile kernels are allowed to move a logit by,
   --  over a batch long enough to take them: the operand is half
   --  precision for every product of the layer, and the attention over
   --  the exact cache reads a half-precision copy of it. The halved
   --  cache's pair, since the rounding is the same rounding; measured
   --  over this sweep well inside it.
   Tiled_Relative_Tolerance : constant := 5.0E-2;
   Tiled_Absolute_Tolerance : constant := 1.0E-1;

   --  And what storing it in one byte an element is allowed to move a logit
   --  by. A byte with a scale for its row keeps about seven bits of a
   --  number where a binary16 keeps eleven, and what is rounded is a key or
   --  a value that attention reads back at every later position -- so this
   --  is the loosest bound here by some way. Measured over this sweep and
   --  rounded up, as the two above were.
   Eighth_Relative_Tolerance : constant := 5.0E-2;
   Eighth_Absolute_Tolerance : constant := 4.0E-1;

   --  And what storing it in four bits an element is allowed to move a
   --  logit by -- against the independent implementation rounding its
   --  keys and values the same way, not against the exact one: sixteen
   --  levels over these fixtures' rows of four move a logit by whole
   --  units, which measures the rounding and says nothing about the
   --  cache, where holding the cache to the same rounding done twice
   --  says whether it does what it claims. What is left between the two
   --  is binary32 against binary64 at the rounding's edges -- an element
   --  a level off where its share sits on a half -- measured over this
   --  sweep and rounded up.
   Fourth_Relative_Tolerance : constant := 5.0E-2;
   Fourth_Absolute_Tolerance : constant := 1.0E-1;

   --  And what quantizing the activations to one byte an element is allowed
   --  to move a logit by.
   --
   --  What is rounded here is neither a weight nor a cached key but the
   --  vector a weight is multiplied by, once per matrix product, with a
   --  scale for every thirty-two of them. Inside a block this path is the
   --  more accurate of the two -- thirty-two byte products summed into an
   --  integer round nothing at all, where the floating-point path rounds
   --  every one of them -- and across a row it is the less accurate,
   --  because the input arrived rounded and every layer's output is the
   --  next layer's input.
   --
   --  Measured over this sweep and rounded up, as the three above were:
   --  0.426 worst absolute and 1.92 worst relative, on fixtures whose
   --  dimensions are small enough that a logit near zero is common and a
   --  ratio there says little -- which is what the absolute floor is for
   --  and why it is the wider half of this pair. On a published model the
   --  same change leaves greedy output character for character where it
   --  was over the first two dozen tokens, which is an anecdote and is why
   --  the bound is set from the sweep instead.
   Integer_Relative_Tolerance : constant := 5.0E-2;
   Integer_Absolute_Tolerance : constant := 5.0E-1;

   --  What a comparison found.
   --  What the reference cost on each of the four sequences.
   type Sequence_Cost is array (1 .. 5) of Duration;

   type Report is record
      Sequences  : Natural := 0;
      Compared   : Natural := 0;
      Worst_Abs  : Long_Float := 0.0;
      Worst_Rel  : Long_Float := 0.0;

      --  The same, for the comparisons where the weights were rounded into
      --  brain floats. Kept apart because mixing them would let the lossy
      --  path's error hide the exact path's.
      Lossy_Compared  : Natural := 0;
      Lossy_Worst_Abs : Long_Float := 0.0;
      Lossy_Worst_Rel : Long_Float := 0.0;

      --  And again for the comparisons where the session stored what it had
      --  committed in half precision. A third bucket rather than a share of
      --  the second, because rounding the weights and rounding the context
      --  are different things to have measured: one is decided at load and
      --  affects every product, the other is decided per session and affects
      --  what attention reads back.
      Cached_Compared  : Natural := 0;
      Cached_Worst_Abs : Long_Float := 0.0;
      Cached_Worst_Rel : Long_Float := 0.0;

      --  And again for the device's batches long enough to take the tile
      --  kernels -- forty-one positions in one batch, and in chunks of
      --  seventeen across a seam -- whose operand is half precision
      --  where the exact cache's rows are not: the same physics as the
      --  halved cache, entered per product rather than per position. A
      --  bucket of its own because its count is what says the tile was
      --  under the sweep at all: three device bugs in a day were found
      --  by a test written for one of them, on a path no sequence of
      --  eight tokens reaches.
      Tiled_Compared  : Natural := 0;
      Tiled_Worst_Abs : Long_Float := 0.0;
      Tiled_Worst_Rel : Long_Float := 0.0;

      --  And again for the comparisons where the activations were quantized
      --  to a byte an element. A bucket of its own for the same reason the
      --  others have one: what is rounded here is neither a weight nor a
      --  cached key but the vector a product multiplies, and a count of
      --  zero says the sweep ran none of them -- which is what a pass that
      --  silently fell back to the floating-point path would look like.
      Integer_Compared  : Natural := 0;
      Integer_Worst_Abs : Long_Float := 0.0;
      Integer_Worst_Rel : Long_Float := 0.0;

      Failures   : Natural := 0;

      --  Comparisons whose evaluation ended in a diagnostic rather than in
      --  logits. These used to be passed over in silence: the sequence was
      --  not counted, nothing was compared, and the only trace was that the
      --  total came up short against what the sweep expected to run. Three
      --  hundred of them hid a null buffer in a new architecture for an
      --  afternoon, so they are counted and reported now, and a run with
      --  any of them is not clean.
      Refused    : Natural := 0;

      --  Fixtures the independent implementation would not load or would not
      --  run. A comparison whose reference has no answer returns before it
      --  compares anything, so an architecture the reference could not read
      --  was skipped in silence and the totals came out to the digit of a
      --  run without it -- which is how an architecture's first sweep
      --  reported the figures of the sweep before it, and read as a pass.
      --  The same, for the comparisons where the context was stored in one
      --  byte an element. Kept apart from the halved ones for the reason
      --  those are kept apart from the exact ones: one bound must not be
      --  read as evidence for another.
      Eighth_Compared  : Natural := 0;
      Eighth_Worst_Abs : Long_Float := 0.0;
      Eighth_Worst_Rel : Long_Float := 0.0;

      --  And in four bits an element, kept apart for the same reason.
      Fourth_Compared  : Natural := 0;
      Fourth_Worst_Abs : Long_Float := 0.0;
      Fourth_Worst_Rel : Long_Float := 0.0;

      --  And with the keys in one packed storage and the values in the
      --  other, each way, against the reference rounding each side its
      --  way; held to the nibble bucket's bound.
      Mixed_Compared  : Natural := 0;
      Mixed_Worst_Abs : Long_Float := 0.0;
      Mixed_Worst_Rel : Long_Float := 0.0;

      --  Where the sweep's time goes, in seconds. Building fixtures,
      --  loading and running the independent implementation, and everything
      --  else -- which is the engine loading each fixture and evaluating it.
      --  Measured because the sweep is most of the gate and nobody knew
      --  which part of it was most of the sweep.
      Built      : Duration := 0.0;

      --  What the reference cost on each sequence. It answered its question
      --  and now answers a different one: since one load computes all four,
      --  the whole of a fixture's cost lands on whichever sequence was asked
      --  for first. Kept because the split is still the way to find out that
      --  something is per-fixture rather than per-sequence, and that is what
      --  it found.
      Per_Length : Sequence_Cost := [others => 0.0];

      --  And what the reference spends on decoding a fixture into binary64
      --  against what it spends computing with it. The four-times load is
      --  gone; this says what the one remaining load costs beside the work
      --  it enables.
      Decoded    : Duration := 0.0;
      Computed   : Duration := 0.0;
      Learned    : Duration := 0.0;
      Evaluated  : Duration := 0.0;

      --  The shape of the sweep behind its totals: how many formats,
      --  architectures and shapes were crossed, and how many of the
      --  sequences ran on a device. A total of twenty-four thousand says
      --  nothing about what it covers, and what it covers is the claim.
      Formats       : Natural := 0;
      Architectures : Natural := 0;
      Shapes        : Natural := 0;
      On_Device     : Natural := 0;

      --  Comparisons the sweep asked for that the architecture has no such
      --  thing to compare. A model that attends both ways has no
      --  single-token evaluation and no way to take a text in pieces: a
      --  position cannot be computed before the text it reads exists.
      --
      --  Counted rather than passed over, for the reason the refusals are:
      --  a sweep that quietly runs fewer comparisons for one architecture
      --  than for the others reports the same clean totals either way, and
      --  the count is what says which of those happened.
      Not_Applicable : Natural := 0;

      Unlearned  : Natural := 0;

      --  Sequences the sweep's own arithmetic says it should have run. Kept
      --  so that a run which came up short can say by how much: "compared
      --  nothing" was all the gate could report, whatever the shortfall.
      Wanted     : Natural := 0;

      --  Comparisons the sweep actually asked for: one for every time the
      --  comparison was called, counted before it can answer that there is
      --  nothing to compare, fail to prepare, or decline. What a short
      --  sweep holds itself to, since its asks are a subset of the full
      --  cross product that the full sweep's own arithmetic describes.
      Requested  : Natural := 0;
      Ran        : Boolean := False;
   end record;

   --  Whether a sweep crosses weights of this format: every format for
   --  the full sweep, binary32 alone for the short one -- on the
   --  processor's arm and the device's alike.
   --
   --  @param Format Weight format.
   --  @param Short_Sweep Whether the sweep is the short one.
   --  @return True when the sweep builds and compares that format.
   function Crosses
     (Format : Tiny_Model.Weight_Format; Short_Sweep : Boolean)
      return Boolean
   is (not Short_Sweep or else Tiny_Model."=" (Format, Tiny_Model.F32));

   --  Whether every comparison asked for is accounted for: made, or
   --  counted as one the architecture has nothing to compare for.
   --
   --  @param Item Report to classify.
   --  @return True when the sequences and the inapplicable ones together
   --    are the ones wanted.
   function Accounted (Item : Report) return Boolean
   is (Item.Sequences + Item.Not_Applicable = Item.Wanted);

   --  Report whether every compared logit was within tolerance.
   --
   --  @param Item Report to classify.
   --  @return True when the run completed and nothing exceeded tolerance.
   function Is_Clean (Item : Report) return Boolean
   is (Item.Ran and then Item.Failures = 0 and then Item.Refused = 0
       and then Item.Unlearned = 0);

   --  How many architectures the sweep crosses: the most parts it can be
   --  split into, one an architecture.
   Architecture_Count : constant := 32;

   --  @param Architecture Index in the sweep inventory.
   --  @return Whether this architecture has a mixture fixture.
   function Holds_Mixture (Architecture : Positive) return Boolean;

   --  Stable identity for one host comparison across shapes and backends.
   --  @param Architecture Index in the independently maintained sweep inventory.
   --  @param Format Fixture weight encoding.
   --  @return Canonical architecture and format names.
   function Case_Name (Architecture : Positive; Format : Tiny_Model.Weight_Format) return String;

   --  Whether this run was asked for the quantized arithmetic, from the
   --  command line and from nothing else.
   --
   --  @return Whether --arith int8 was given.
   function Wanted_Integers return Boolean;

   --  Compare the engine against the reference on the synthetic model.
   --
   --  Several token sequences of different lengths are evaluated, so that the
   --  comparison covers a single token, a short context and a context long
   --  enough to exercise attention over several past positions -- and, on
   --  the device alone, one long enough for its tile kernels.
   --
   --  @param Result Totals, including the worst differences observed.
   --  @param Short_Sweep Cross binary32 weights alone, on the processor's
   --    arm and the device's -- every architecture, shape, backend,
   --    repacking and cache still -- for a runner that cannot spend the
   --    hours the whole takes. Its completeness is held to the comparisons
   --    it asked for, where the full sweep's is held to its own arithmetic.
   --  @param Part Which part of the architectures to cross, from one.
   --  @param Parts How many parts the sweep is split into; one for the
   --    whole. A part crosses every Parts-th of each architecture's
   --    formats, dealt across the architectures, through every shape,
   --    backend, repacking, cache and the device, and its report counts what it crossed; the parts' reports
   --    added up are the whole sweep's.
   --  @param Device_Done Receives each completed device group in inventory order.
   --  @param Completed Receives each completed host group in inventory order.
   --  @param Selection One host case for repair feedback. Empty runs the normal sweep.
   procedure Run
     (Result      : out Report;
      Short_Sweep : Boolean := False;
      Part        : Positive := 1;
      Parts       : Positive := 1;
      Selection   : String := "";
      Completed   : access procedure (Name : String) := null;
      Device_Done : access procedure (Name : String) := null);

end Conformance;
