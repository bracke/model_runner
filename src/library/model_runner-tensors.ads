with System;
with Model_Runner.Bytes;
with Model_Runner.Shares;
with Model_Runner.Errors;
with Model_Runner.GGUF;
with Model_Runner.Numerics;
with Model_Runner.Quantization.Integers;
with Model_Runner.Zeroed_Storage;

--  Read-only tensor views over model bytes.
--
--  Dimension convention. This crate uses one internal convention and converts
--  to it exactly once, when a descriptor is turned into a view. GGUF writes
--  dimension 1 first and that dimension is contiguous in memory. Here a
--  two-dimensional weight is therefore a matrix of Rows rows, each holding
--  Columns contiguous elements, where Columns is GGUF dimension 1 and Rows is
--  the product of the remaining dimensions.
--
--  For every weight in the supported architecture, Columns is the input width
--  and Rows is the output width, so a matrix-vector product reads each row
--  contiguously:
--
--     Y (r) = sum over c of W (r, c) * X (c)
--
--  Storage and lifetime. A view is a non-owning reference into a buffer that
--  the prepared model owns. A view must not outlive that buffer. Views are
--  read-only: model weights are immutable once preparation completes, and
--  there is no operation here that writes through one.
--
--  Quantized formats. A row of a quantized tensor is a whole number of blocks.
--  Row_Dot and Dequantize_Row decode one block at a time into a small fixed
--  buffer, so no operation ever materializes an unquantized copy of a whole
--  tensor, let alone of the model.
--
--  Task safety: views are immutable and may be read concurrently.
package Model_Runner.Tensors is
   --  Read-only tensor views over model bytes.

   --  Binary32 activation and result element type used by numerical kernels.
   subtype Real is Model_Runner.Numerics.Real;
   --  Wide accumulation element type used by reference tensor arithmetic.
   subtype Wide_Real is Model_Runner.Numerics.Wide_Real;
   --  Index and count type shared with numerical tensor kernels.
   subtype Element_Count is Model_Runner.Numerics.Element_Count;
   --  Unconstrained array of binary32 activation or result elements.
   subtype Real_Array is Model_Runner.Numerics.Real_Array;

   --  Heap storage for activations, caches and borrowed immutable scale tables.
   --  Kept here so the numeric package remains free of allocation.
   type Real_Array_Access is access Real_Array
     with Storage_Pool => Model_Runner.Zeroed_Storage.Arrays;

   --  A read-only matrix view.
   --
   --  Data is the buffer the elements live in; Offset is the byte position of
   --  the first element within it. A default view is empty and every operation
   --  on it reports a shape mismatch.
   --  What a weight matrix is to the model that reads it, by the name the
   --  file gives it: an attention projection, a feed-forward projection,
   --  the output head, or something else. A backend that chooses how to
   --  multiply by the role -- quantizing the activations of one class and
   --  not another -- reads it here, so the choice is a property of the
   --  matrix and not of the shape that happens to be its.
   --  @enum Role_Other Weight outside the named projection families.
   --  @enum Role_Attention Attention projection weight.
   --  @enum Role_Feed_Forward Feed-forward projection weight.
   --  @enum Role_Output Output-head projection weight.
   type Weight_Role is
     (Role_Other, Role_Attention, Role_Feed_Forward, Role_Output);

   --  Immutable matrix description borrowing model bytes and optional caller-owned scale storage.
   --  @field Format Tensor encoding of the borrowed weight bytes.
   --  @field Rows Matrix row count.
   --  @field Columns Matrix column count.
   --  @field Role Projection role used by backend arithmetic policy.
   --  @field Span Byte length of the complete borrowed buffer.
   --  @field Offset Byte offset of this tensor within the borrowed buffer.
   --  @field Length Byte length occupied by this tensor.
   type View is record
      Format  : Model_Runner.GGUF.Tensor_Type := Model_Runner.GGUF.Type_F32;
      Rows    : Element_Count := 0;
      Columns : Element_Count := 0;
      Role    : Weight_Role := Role_Other;

      --  Use the reference block encoding for byte activations: a half
      --  scale for Q8_0 and signed-maximum Q8_K super-block packing.
      --  The default preserves existing native arithmetic. This selects
      --  a numerical representation, without invoking another runtime.
      Reference_Activations : Boolean := False;

      --  Take llama.cpp's tiled byte products for a batch, where the format
      --  has them: another order of summing than every other kernel's, so
      --  set only by a model that asked for it (Qwen4). See
      --  Model_Runner.Quantization.Integers.Accumulate_Rows.
      Tiled : Boolean := False;

      --  Sum each vector of a few (at most Row_Exact_Most) as a vector
      --  alone is summed, a tile of rows at a time: a check round whose
      --  every position is compared with a token read alone (Qwen4's) then
      --  chooses what the token chooses, the tile read from memory once.
      Row_Exact : Boolean := False;

      --  Where the buffer begins and how much of it there is, rather than an
      --  access to it. An access to an unconstrained array carries its
      --  bounds with it and can only be made by allocating, which is exactly
      --  what a weight read from a mapped file must not do: the bytes are
      --  already in memory, at an address this program did not allocate and
      --  may not free. An address and a length can describe either, and the
      --  overlay each reader declares over them costs nothing.
      Base    : System.Address := System.Null_Address;
      Span    : Model_Runner.Bytes.Byte_Count := 0;

      Offset  : Model_Runner.Bytes.Byte_Count := 0;
      Length  : Model_Runner.Bytes.Byte_Count := 0;

      --  Whether the bytes are laid out a panel of rows at a time rather
      --  than a row at a time.
      --
      --  Set only by the pass that writes such a copy, and only for a
      --  format and a shape Model_Runner.Quantization.Interleave accepts.
      --  Everything about the view but the order of the bytes is what it
      --  was: the same format, the same shape, the same length, and the
      --  same values decoded out of it -- so this is not a second kind of
      --  view but a note about where inside it a row is.
      --
      --  Make cannot set it, because a view is made from a file's bytes and
      --  a file never holds this order.
      Interleaved : Boolean := False;

      --  Optional immutable row/block scale table. The view never frees it;
      --  its session owner must keep it alive through all submitted work.
      Scales : Real_Array_Access := null;
   end record;

   --  Default empty matrix view; operations report a shape mismatch.
   Empty_View : constant View := (others => <>);

   --  Several matrices, and somewhere to put what each produces.
   --
   --  For the places a model reads more than one matrix against the same
   --  activation with nothing between them -- a block's queries, keys and
   --  values; the gate and the up projection of a gated feed-forward. A
   --  backend that can do something with that knowledge is told; one that
   --  cannot does them in order and is none the wiser.
   type View_Group is array (Positive range <>) of View;

   --  Borrowed result buffers corresponding to a group of matrix views.
   type Target_Group is
     array (Positive range <>) of Real_Array_Access;

   --  Somewhere to keep a group's targets between calls.
   --
   --  A Target_Group is an array of accesses and says nothing about who
   --  owns them; this is the owner, for a caller whose group is the same
   --  shape every time and would otherwise allocate it a layer.
   type Group_Room is array (Positive range <>) of Real_Array_Access;
   --  Owner reference for a reusable group of target buffers.
   type Group_Room_Access is access Group_Room;

   --  Unconstrained array of raw binary16 element representations.
   subtype Half_Array is Model_Runner.Numerics.Half_Array;
   --  Owned zero-initialized binary16 buffer using the shared array storage pool.
   type Half_Array_Access is access Half_Array
     with Storage_Pool => Model_Runner.Zeroed_Storage.Arrays;

   --  Allocate a zero-filled vector.
   --
   --  @param Length Number of elements.
   --  @param Result Allocated vector indexed from 0, or null on failure.
   procedure Allocate (Length : Element_Count; Result : out Real_Array_Access);

   --  Allocate a zero-filled half-precision vector.
   --
   --  Zero here is the bit pattern zero, which is what binary16 zero is, so
   --  the buffer reads as zeros before anything writes to it.
   --
   --  @param Length Number of elements.
   --  @param Result Allocated vector indexed from 0, or null on failure.
   procedure Allocate (Length : Element_Count; Result : out Half_Array_Access);

   --  Release a vector and clear the reference. Idempotent.
   --
   --  @param Item Reference to release.
   procedure Free (Item : in out Real_Array_Access);

   --  Release a half-precision vector and clear the reference. Idempotent.
   --
   --  @param Item Reference to release.
   procedure Free (Item : in out Half_Array_Access);

   --  Release a group's room and every array in it.
   --
   --  @param Item Room to release; null afterwards.
   procedure Free (Item : in out Group_Room_Access);

   --  Build a view and validate that it fits inside its buffer.
   --
   --  @param Format Element format.
   --  @param Rows Number of rows.
   --  @param Columns Contiguous elements per row.
   --  @param Data Buffer holding the elements.
   --  @param Offset Byte position of the first element.
   --  @param Result Constructed view; empty on failure.
   --  @param Status Success, Tensor_Invalid_Shape, Tensor_Block_Misaligned,
   --    Tensor_Format_Unsupported or Tensor_Out_Of_Bounds.
   procedure Make
     (Format  : Model_Runner.GGUF.Tensor_Type;
      Rows    : Element_Count;
      Columns : Element_Count;
      Data    : Model_Runner.Bytes.Byte_Array_Access;
      Offset  : Model_Runner.Bytes.Byte_Count;
      Result  : out View;
      Status  : out Model_Runner.Errors.Error_Info);

   --  The same, over a buffer this program did not allocate.
   --
   --  What a mapped model's weights are: bytes at an address the host gave
   --  back, which nothing here owns, frees or may write to. The view records
   --  where they are and how far they go and is otherwise the same view.
   --
   --  @param Format Element format.
   --  @param Rows Number of rows.
   --  @param Columns Contiguous elements per row.
   --  @param Base First byte of the buffer.
   --  @param Span Bytes the buffer holds.
   --  @param Offset Byte position of the first element within it.
   --  @param Result Constructed view; empty on failure.
   --  @param Status As above.
   procedure Make
     (Format  : Model_Runner.GGUF.Tensor_Type;
      Rows    : Element_Count;
      Columns : Element_Count;
      Base    : System.Address;
      Span    : Model_Runner.Bytes.Byte_Count;
      Offset  : Model_Runner.Bytes.Byte_Count;
      Result  : out View;
      Status  : out Model_Runner.Errors.Error_Info);

   --  Build a view over weights written a panel of rows at a time.
   --
   --  The same view the other two make, over the layout
   --  Model_Runner.Quantization.Interleave describes: the same format, the
   --  same shape, the same values -- and a different number of bytes and a
   --  different place inside them for a row, which is why it is a
   --  constructor of its own rather than a flag on one of theirs. Nothing
   --  reading a file can produce this, so nothing that reads a file calls
   --  it.
   --
   --  @param Format Element format; the four-bit k-quant and nothing else.
   --  @param Rows Number of rows; a whole number of panels.
   --  @param Columns Contiguous elements per row.
   --  @param Data Buffer holding the panels.
   --  @param Offset Byte position of the first panel.
   --  @param Result Constructed view; empty on failure.
   --  @param Status Success, Tensor_Invalid_Shape,
   --    Tensor_Format_Unsupported or Tensor_Out_Of_Bounds.
   procedure Make_Panels
     (Format  : Model_Runner.GGUF.Tensor_Type;
      Rows    : Element_Count;
      Columns : Element_Count;
      Data    : Model_Runner.Bytes.Byte_Array_Access;
      Offset  : Model_Runner.Bytes.Byte_Count;
      Result  : out View;
      Status  : out Model_Runner.Errors.Error_Info);

   --  Build a view over panels that lie at an address this program did not
   --  allocate -- a mapped panel cache -- as Make_Panels does over a buffer.
   --
   --  @param Format Element format.
   --  @param Rows Number of rows; a whole number of panels.
   --  @param Columns Contiguous elements per row.
   --  @param Base First byte of the storage the panels lie in.
   --  @param Span Bytes that storage holds.
   --  @param Offset Byte position of the first panel.
   --  @param Result Constructed view; empty on failure.
   --  @param Status Success, Tensor_Format_Unsupported or
   --    Tensor_Out_Of_Bounds.
   procedure Make_Panels_At
     (Format  : Model_Runner.GGUF.Tensor_Type;
      Rows    : Element_Count;
      Columns : Element_Count;
      Base    : System.Address;
      Span    : Model_Runner.Bytes.Byte_Count;
      Offset  : Model_Runner.Bytes.Byte_Count;
      Result  : out View;
      Status  : out Model_Runner.Errors.Error_Info);

   --  Report whether a view refers to storage.
   --
   --  @param Item View to inspect.
   --  @return True when the view has a buffer and a non-zero shape.
   function Is_Present (Item : View) return Boolean;

   --  Where a view's storage lies: its buffer and its offset into it.
   --  @field Base Beginning address of the borrowed storage buffer.
   --  @field Offset Byte offset of the tensor view within Base.
   type Storage_Place is record
      Base   : System.Address := System.Null_Address;
      Offset : Model_Runner.Bytes.Byte_Count := 0;
   end record;

   --  Ordered storage identities used to recognize tied tensor weights.
   type Storage_Places is array (Positive range <>) of Storage_Place;
   --  Flags identifying the first occurrence of each buffer and offset pair.
   type Storage_Firsts is array (Positive range <>) of Boolean;

   --  Which of a list of places is the first to name its storage -- the
   --  same base and offset, as a tied output names its embedding's.
   --  Sorted rather than each compared with every one before it: Qwen3.6-
   --  35B-A3B's thirty thousand expert views took a second and a half of
   --  every load that way.
   --
   --  @param Places The places, in the order that decides which is first.
   --  @return True at each place no earlier one shares.
   function First_Of_Storage (Places : Storage_Places) return Storage_Firsts;

   --  Serialized size of one row.
   --
   --  @param Item View to inspect.
   --  @return Bytes per row.
   function Row_Bytes (Item : View) return Model_Runner.Bytes.Byte_Count;

   --  Total element count.
   --
   --  @param Item View to inspect.
   --  @return Rows multiplied by Columns.
   function Elements (Item : View) return Element_Count;

   --  Dot product of one row with a vector.
   --
   --  Quantized rows are decoded one block at a time into a fixed-size local
   --  buffer. Accumulation is in Wide_Real and the result is rounded to Real
   --  once, so the result does not depend on how the row was split into
   --  blocks.
   --
   --  @param Item Weight view.
   --  @param Row Row index, zero based.
   --  @param Vector Input vector of length Columns, indexed from 0.
   --  @return Dot product; 0.0 when the row or the length is out of range.
   function Row_Dot
     (Item   : View;
      Row    : Element_Count;
      Vector : Real_Array) return Real;

   --  Decode one row into a caller-owned buffer.
   --
   --  Used for embedding lookup, where the row is the token's embedding, and
   --  by the tests to compare a quantized row against its reference values.
   --
   --  @param Item Weight view.
   --  @param Row Row index, zero based.
   --  @param Target Buffer of length Columns, indexed from 0.
   --  @param Status Success or Tensor_Out_Of_Bounds.
   procedure Dequantize_Row
     (Item   : View;
      Row    : Element_Count;
      Target : out Real_Array;
      Status : out Model_Runner.Errors.Error_Info);

   --  Matrix-vector product over a range of rows.
   --
   --  Restricting the row range is how the worker pool partitions the work:
   --  each worker owns a disjoint range, so the result never depends on how
   --  many workers ran.
   --
   --  @param Item Weight view.
   --  @param Vector Input vector of length Columns, indexed from 0.
   --  @param Target Output vector of length Rows, indexed from 0.
   --  @param First First row to compute, zero based.
   --  @param Last Last row to compute, zero based.
   procedure Mat_Vec_Range
     (Item   : View;
      Vector : Real_Array;
      Target : in out Real_Array;
      First  : Element_Count;
      Last   : Element_Count);

   --  Matrix-vector product over every row.
   --
   --  @param Item Weight view.
   --  @param Vector Input vector of length Columns, indexed from 0.
   --  @param Target Output vector of length Rows, indexed from 0.
   --  @param Status Success or Tensor_Shape_Mismatch.
   procedure Mat_Vec
     (Item   : View;
      Vector : Real_Array;
      Target : in out Real_Array;
      Status : out Model_Runner.Errors.Error_Info);

   --  Count the immutable scale table for row-major Q4_K/Q5_K/Q6_K weights.
   --  @param Item Physical tensor view; unsupported layouts return zero.
   --  @return Sixteen Real values per 256-element block, or zero.
   function Scale_Count (Item : View) return Element_Count;

   --  Count raw header scales for reference integer products; weights stay quantized.
   --  @param Item Physical tensor; unsupported formats return zero.
   --  @return Six aligned words per Q4_K/Q5_K block, five per Q6_K block.
   --    Header Reals are followed by sixteen opaque coefficient bytes.
   function Reference_Scale_Count (Item : View) return Element_Count;

   --  Decode immutable header scales for the existing bounded session cache.
   --  @param Item Physical tensor in native or panel layout.
   --  @param Into Receives Reference_Scale_Count values in row/block order.
   --  @param Status Success or a structured shape/data failure.
   procedure Decode_Reference_Scales
     (Item : View; Into : out Real_Array; Status : out Model_Runner.Errors.Error_Info);

   --  Decode only block scale metadata without decoding any weight rows.
   --  @param Item Physical tensor view.
   --  @param Into Receives Scale_Count elements in row/block order.
   --  @param Status Success or a structured shape/data refusal.
   procedure Decode_Scales
     (Item : View; Into : out Real_Array; Status : out Model_Runner.Errors.Error_Info);

   --  Matrix product against several input vectors at once, over a range of
   --  rows.
   --
   --  This is what makes batched prefill worth doing. The cost of a row is
   --  dominated by decoding its weights, not by the arithmetic that consumes
   --  them, so a row decoded once and applied to Count inputs costs far less
   --  than the same row decoded Count times. Count of one is the same work as
   --  Mat_Vec_Range, arranged the same way.
   --
   --  Each input vector is computed independently and in the same order as it
   --  would be alone, so a batch produces exactly the values the same tokens
   --  produce one at a time -- not merely close ones.
   --
   --  @param Item Weight view.
   --  @param Vectors Count input vectors laid end to end, each of length
   --    Columns; vector K starts at Vectors'First + K * Columns.
   --  @param Count Number of input vectors.
   --  @param Target Count output vectors laid end to end, each of length
   --    Rows; vector K starts at Target'First + K * Rows.
   --  @param First First row to compute, zero based.
   --  @param Last Last row to compute, zero based.
   --  @param Members Optional source-row indices, in output order. Empty
   --    selects the ordinary contiguous input layout; indices are checked
   --    before computation and never change the weight or reduction order.
   procedure Mat_Mul_Range
     (Item    : View;
      Vectors : Real_Array;
      Count   : Element_Count;
      Target  : in out Real_Array;
      First   : Element_Count;
      Last    : Element_Count;
      Members : Model_Runner.Shares.Member_Rows := []);

   --  Mat_Mul_Range for a matrix of floats -- binary16, bfloat16 or
   --  binary32 -- in binary32 by the vector instructions: eight elements
   --  widened at a time and multiplied into four vectors at once, two rows
   --  together, where Mat_Mul_Range widens a row into memory and sums it in
   --  binary64 an element at a time, four to five times slower on an
   --  embedding model. For the roles a run lets compute inexactly, as the
   --  integer kernels are for the quantized formats.
   --
   --  @param Item A matrix of one of the three float formats, in rows.
   --  @param Vectors Count vectors of Item.Columns each, one after another.
   --  @param Count How many vectors.
   --  @param Target Count runs of Item.Rows answers, as Mat_Mul_Range
   --    writes them.
   --  @param First The first row to compute.
   --  @param Last The last row to compute.
   --  @param Handled False where it is not one, or the processor has not
   --    the instructions (Use_Wide_Halves), and nothing was written.
   procedure Mat_Mul_Range_Float
     (Item    : View;
      Vectors : Real_Array;
      Count   : Element_Count;
      Target  : in out Real_Array;
      First   : Element_Count;
      Last    : Element_Count;
      Handled : out Boolean);

   --  Enable pair-of-row floating-point products after validating AVX-512
   --  and the operating system's extended register state.
   --  @param Allowed True only on a validated supporting processor.
   procedure Use_Deep_Products (Allowed : Boolean);

   --  Configure the independently guarded BF16 pair-dot capability as well.
   --  @param Allowed True only with validated deep-vector CPU and OS support.
   --  @param Brain True only with independently validated AVX-512 BF16 support.
   procedure Use_Deep_Products (Allowed : Boolean; Brain : Boolean);

   --  Whether the processor widens halves and fuses multiply-adds (the
   --  x86-64-v3 set), said once by the backend that knows.
   --
   --  @param Allowed True where it does; False leaves every float matrix
   --    to Mat_Mul_Range.
   procedure Use_Wide_Halves (Allowed : Boolean);

   --  How many rows were read out of their panels to be computed the
   --  ordinary way -- the readers' fallback, a missing kernel where it
   --  happens in a token -- since the program started.
   --
   --  @return The count; zero where every product had its kernel.
   function Fallback_Rows return Natural;

   --  The same product with the activations already quantized to a byte.
   --
   --  Row for row this computes what Mat_Mul_Range computes against
   --  activations rounded to one byte apiece with a scale for every
   --  thirty-two of them: within a block it is more accurate, since the
   --  block's product is an exact integer where the other path rounds every
   --  element, and across the vector it is less, since the input was
   --  rounded once before it arrived. What the difference is allowed to be
   --  is stated and measured in the conformance suite.
   --
   --  Refused rather than approximated when the format has no integer
   --  kernel or the shapes do not line up: Handled comes back False and the
   --  caller runs Mat_Mul_Range, which is what every caller does.
   --
   --  @param Item Weight view.
   --  @param Values Quantized activations, Count vectors of Columns.
   --  @param Scales One scale per thirty-two elements of Values.
   --  @param Totals One block sum per thirty-two elements of Values.
   --  @param Halves One sum per sixteen elements of Values, which the
   --    six-bit k-quant's kernels want beside the block sums.
   --  @param Count Number of input vectors.
   --  @param Target Count output vectors laid end to end, each of length
   --    Rows; vector K starts at Target'First + K * Rows.
   --  @param First First row to compute, zero based.
   --  @param Last Last row to compute, zero based.
   --  @param Handled True when every row in the range was computed here.
   --  @param Result_Members Optional distinct destination-vector indices; reference integer path only.
   procedure Mat_Mul_Range_Packed
     (Item    : View;

      Values  : Model_Runner.Quantization.Integers.Signed_Array;
      Scales  : Real_Array;
      Totals  : Model_Runner.Quantization.Integers.Sum_Array;
      Halves  : Model_Runner.Quantization.Integers.Sum_Array;
      Count   : Element_Count;
      Target  : in out Real_Array;
      First   : Element_Count;
      Last    : Element_Count;
      Handled : out Boolean;
      Result_Members : Model_Runner.Shares.Member_Rows := []);

   --  Two same-shape native reference matrices against one packed batch.
   --  @param Left First quantized matrix.
   --  @param Right Same-format partner matrix.
   --  @param Values Packed activation bytes.
   --  @param Scales Activation scales.
   --  @param Totals Activation block totals.
   --  @param Halves Activation half-block totals.
   --  @param Count Number of activation vectors.
   --  @param A First vector-major output; must not alias B.
   --  @param B Second vector-major output.
   --  @param Input_Members Optional source indices into the packed batch; no gathering is required.
   --  @param Handled False before output writes for an unsupported pair.
   procedure Mat_Mul_Packed_Pair
     (Left, Right : View; Values : Model_Runner.Quantization.Integers.Signed_Array;
      Scales : Real_Array; Totals, Halves : Model_Runner.Quantization.Integers.Sum_Array;
      Count : Element_Count; A, B : Real_Array_Access; Handled : out Boolean;
      Input_Members : Model_Runner.Shares.Member_Rows := []);

end Model_Runner.Tensors;
