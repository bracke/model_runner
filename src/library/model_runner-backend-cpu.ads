with Model_Runner.Platform.Affinity;
private with Ada.Finalization;
private with Ada.Synchronous_Task_Control;
private with System.Atomic_Counters;

with Model_Runner.Errors;
with Model_Runner.Numerics;
with Model_Runner.Shares;
with Model_Runner.Quantization.Integers;
with Model_Runner.Tensors;

--  The mandatory CPU backend and its Ada worker pool.
--
--  Concurrency uses Ada tasking and protected objects only. There is no
--  foreign thread pool, and no task is created per row, per block or per
--  token: the workers are created once with the pool and reused for every
--  matrix-vector product.
--
--  Determinism. Work is partitioned by a fixed formula over row indices, each
--  worker writes a disjoint range of the output, every reduction accumulates
--  in the wide format, and a share boundary falls on a multiple of the row
--  tile. A result is therefore bit-identical whatever the worker count,
--  which is what makes `--threads` safe to change without changing what a
--  model produces. The tests assert this directly.
--
--  The tile is the part that was learned rather than designed. A batch is
--  computed a tile of rows at a time and a tile of an odd size takes a
--  different kernel from a full one, so cutting the rows without regard to
--  the tile left a short tile at the end of every share and a batched prompt
--  answered differently at four threads than at three or seven. The claim
--  above stood for as long as the integer tile kernel did, and the test that
--  asserted it used a binary32 weight and one vector, which is the one shape
--  that kernel is never asked for.
--
--  Bounded queue. The pool holds exactly one job at a time and the caller
--  blocks until it completes, so there is no queue that untrusted input can
--  grow. Submitting while the pool is closing is rejected rather than queued.
--
--  Lifetime. A Pool is a discriminated limited object: declare it in the frame
--  that owns it and the language waits for its workers to terminate when that
--  frame exits. Close asks the workers to finish and is idempotent.
--
--  Close must be called explicitly before the pool leaves scope. A worker
--  leaves its loop only when Close raises the shutdown flag, and the language
--  awaits a master's dependent tasks before it finalizes the object they
--  belong to (RM 7.6.1) -- so a pool left to its own Finalize is awaited by a
--  master that then blocks on workers Finalize was going to stop but never
--  gets to, and every task of the pool sleeps forever. The Finalize is a
--  backstop for an already-closed pool, not a substitute for closing one.
--
--  Task safety: one task submits work at a time. The workers synchronize
--  through the protected coordinator and share nothing else.
package Model_Runner.Backend.CPU is
   --  The mandatory CPU backend and its Ada worker pool.

   --  Shared numerical element index and count type.
   subtype Element_Count is Model_Runner.Numerics.Element_Count;
   --  Unconstrained binary32 input and result array.
   subtype Real_Array is Model_Runner.Numerics.Real_Array;

   --  Largest worker count this backend accepts.
   Max_Workers : constant := 64;

   --  Admitted worker-task count from one through Max_Workers.
   subtype Worker_Count is Positive range 1 .. Max_Workers;

   --  How many pieces a job is cut into.
   --
   --  One more than the worker count, because the task that submits a job
   --  takes a piece of it rather than waiting for the workers to finish. It
   --  has a core either way, and using it to wait was costing one.
   subtype Share_Count is Positive range 1 .. Max_Workers + 1;

   --  Capabilities of the CPU backend at a given worker count.
   --
   --  @param Workers Number of workers the pool was opened with.
   --  @return Capability record.
   function Describe (Workers : Worker_Count := 1) return Capabilities;

   --  Whether host vector instructions are available to native execution.
   --  Model interpreters ask the backend rather than access the host.
   --
   --  @return True when the host and operating system support wide vectors.
   function Wide_Vectors return Boolean;

   --  Whether the host supports the deepest native vector kernels.
   --  @return True when byte products and their vector instruction set are available.
   function Byte_Products return Boolean;

   --  A pool of reusable worker tasks.
   --  @field Workers Worker-task count fixed when the caller declares the pool.
   type Pool (Workers : Worker_Count) is tagged limited private;

   --  Borrowed access to a caller-owned CPU worker pool.
   type Pool_Reference is access all Pool;

   --  Report the worker count a pool was created with.
   --
   --  @param Item Pool to inspect.
   --  @return Worker count.
   function Worker_Total (Item : Pool) return Worker_Count;

   --  Bind the workers to their pool positions.
   --
   --  This cannot happen when the object is created: the language activates a
   --  record's task components at the end of the declaration that creates the
   --  object, so a rendezvous attempted during initialization would wait for a
   --  task that has not started yet. Mat_Vec calls Open on first use, so a
   --  caller cannot forget it; calling it explicitly after declaring the pool
   --  is equivalent. Idempotent.
   --
   --  @param Item Pool to start.
   procedure Open (Item : in out Pool);

   --  Report whether a pool is accepting work.
   --
   --  @param Item Pool to inspect.
   --  @return True until Close is called.
   function Is_Open (Item : Pool) return Boolean;

   --  Ask the workers to finish and stop accepting work. Idempotent.
   --
   --  @param Item Pool to close.
   procedure Close (Item : in out Pool);

   --  Extend the workers' bounded active wait until Rest: for a caller
   --  expecting work after a short device gap. Workers still park when the
   --  extended budget expires; posting a job wakes them through the same
   --  gate as an ordinary idle worker. A long device operation therefore
   --  cannot keep unused CPU workers consuming cores indefinitely.
   --
   --  @param Item Pool to rouse.
   procedure Rouse (Item : in out Pool);

   --  Let the workers sleep again once they have spun their usual while.
   --
   --  @param Item Pool to let rest.
   procedure Rest (Item : in out Pool);

   --  Say that products follow one another closely until Expect_None: a
   --  model's evaluation, whose host work between products is a few
   --  microseconds. Workers and the submitting task then keep the longer,
   --  still bounded active wait (low-power where the processor has it)
   --  rather than parking after the short one, which parked and woke every
   --  worker at nearly every product and cost Qwen4's generation 9%. Calls
   --  nest; each Expect_Work wants its Expect_None.
   --
   --  @param Item Pool about to be given work.
   procedure Expect_Work (Item : in out Pool);

   --  End what Expect_Work began: once the count is back at nought, an
   --  idle worker parks after the short wait again.
   --
   --  @param Item Pool whose run of work is over.
   procedure Expect_None (Item : in out Pool);

   --  Set aside every Expect_Work standing, and give them back: a run of
   --  work done elsewhere -- a split model's layers on the device -- in the
   --  middle of an evaluation, whose idle workers park meanwhile rather
   --  than wait active, beside a device that shares the processor's power.
   --
   --  @param Item Pool.
   --  @param Held The Expect_Work calls set aside, for Resume_Expecting.
   procedure Pause_Expecting (Item : in out Pool; Held : out Natural);

   --  Restore the work expectations temporarily set aside by Pause_Expecting.
   --  @param Item Pool.
   --  @param Held What Pause_Expecting set aside.
   procedure Resume_Expecting (Item : in out Pool; Held : Natural);

   --  How many Expect_Work calls stand.
   --
   --  @param Item Pool.
   --  @return Their count.
   function Expecting (Item : Pool) return Natural;

   --  Allow the products that quantize their activations to a byte.
   --
   --  The process's default, which a product asked without its own roles
   --  takes. A session takes a copy of it as it opens and hands that to
   --  every product it asks for, so two sessions may run side by side in
   --  two arithmetics and telling this again changes no session already
   --  open -- which it did while every product read it as it ran, the
   --  arithmetic of one session moving under it when another was set up.
   --  A format without an integer kernel, or a width that is not a whole
   --  number of blocks, takes the floating-point path whatever this says.
   --
   --  @param Allowed True to quantize activations before a matrix product.
   procedure Use_Integer_Activations (Allowed : Boolean);

   --  Which roles of weight may quantize their activations.
   type Role_Set is array (Model_Runner.Tensors.Weight_Role) of Boolean;

   --  Permit every weight role to use activation quantization when that arithmetic policy is enabled.
   Every_Role : constant Role_Set := [others => True];
   --  Prevent every weight role from using activation quantization.
   No_Role    : constant Role_Set := [others => False];

   --  The same telling, by the role a weight plays.
   --
   --  A product quantizes its activations when the weight's role is
   --  allowed. What the choice is for: the error the rounding leaves is
   --  tolerable in one class of product and not, compounded with another,
   --  in the next -- Gemma 2 answers its tool tasks with either its
   --  attention or its feed-forward quantized and not with both -- and the
   --  role is the model's own division, not a shape that happens to match.
   --
   --  @param Roles True for each role whose products quantize.
   procedure Use_Integer_Activations (Roles : Role_Set);

   --  Report what the last such telling said.
   --
   --  @return True when any product quantizes its activations.
   function Integer_Activations return Boolean;

   --  Report it by role.
   --
   --  @return The roles whose products quantize.
   function Integer_Activation_Roles return Role_Set;

   --  Compute a matrix-vector product across the workers.
   --
   --  Every row of Weight is computed exactly once, by exactly one worker,
   --  into its own slot of Target. With one worker this is the same sequence
   --  of operations as the serial path.
   --
   --  @param Item Pool to run on.
   --  @param Weight Weight view with Target'Length rows.
   --  @param Vector Input vector of Weight's column width.
   --  @param Target Output vector of Weight's row count.
   --  @param Status Success, Backend_Closed or Backend_Worker_Failed.
   --  @param Roles The roles whose products quantize their activations:
   --    the asking session's own, or the process's default where it names
   --    none.
   procedure Mat_Vec
     (Item   : in out Pool;
      Weight : Model_Runner.Tensors.View;
      Vector : Model_Runner.Tensors.Real_Array_Access;
      Target : Model_Runner.Tensors.Real_Array_Access;
      Status : out Model_Runner.Errors.Error_Info;
      Roles   : Role_Set := Integer_Activation_Roles);

   --  Compute a matrix-vector product on a possibly absent pool.
   --
   --  A null reference computes serially on the calling task, which is what a
   --  caller that did not ask for parallel execution expects and what every
   --  test that does not exercise the pool uses.
   --
   --  @param Item Pool reference, possibly null.
   --  @param Weight Weight view.
   --  @param Vector Input vector.
   --  @param Target Output vector.
   --  @param Status Success or a backend diagnostic.
   --  @param Roles The roles whose products quantize their activations:
   --    the asking session's own, or the process's default where it names
   --    none.
   procedure Dispatch
     (Item   : Pool_Reference;
      Weight : Model_Runner.Tensors.View;
      Vector : Model_Runner.Tensors.Real_Array_Access;
      Target : Model_Runner.Tensors.Real_Array_Access;
      Status : out Model_Runner.Errors.Error_Info;
      Roles   : Role_Set := Integer_Activation_Roles);

   --  Several matrix products against one input vector, in one job.
   --
   --  The same answers `Dispatch` gives for each of them in turn, to the
   --  bit: the parts share the chunk counter but not their tiles, so every
   --  part's rows are partitioned exactly as they would be alone. What is
   --  saved is the wake and the settle of each product after the first,
   --  which a generated token pays a hundred and fifty-five times.
   --
   --  Up to three matrices; more than that, or matrices that do not agree
   --  on their format and width, are run one at a time as they were.
   --
   --  @param Item Pool to run on.
   --  @param Weights The matrices, in the order their answers are wanted.
   --  @param Vector The input every one of them reads.
   --  @param Into Where each one's answer goes, in the same order.
   --  @param Status Success, Backend_Closed or Backend_Worker_Failed.
   --  @param Roles The roles whose products quantize their activations:
   --    the asking session's own, or the process's default where it names
   --    none.
   --  @param Count Contiguous input vectors; defaults to one. Each target
   --    receives Count rows of outputs, preserving ordinary batched math.
   procedure Dispatch_Group
     (Item    : Pool_Reference;
      Weights : Model_Runner.Tensors.View_Group;
      Vector  : Model_Runner.Tensors.Real_Array_Access;
      Into    : Model_Runner.Tensors.Target_Group;
      Status  : out Model_Runner.Errors.Error_Info;
      Roles   : Role_Set := Integer_Activation_Roles;
      Count   : Model_Runner.Numerics.Element_Count := 1);

   --  Matrix product against several input vectors at once.
   --
   --  The rows are partitioned across workers exactly as Mat_Vec partitions
   --  them, on boundaries that fall where the row tile does, so the result
   --  does not depend on the worker count, and a batch of one is the same
   --  computation as Mat_Vec.
   --
   --  @param Item Pool to run on.
   --  @param Weight Weight view.
   --  @param Vectors Count input vectors laid end to end.
   --  @param Count Number of input vectors.
   --  @param Target Count output vectors laid end to end.
   --  @param Status Success, Backend_Closed or Backend_Worker_Failed.
   --  @param Roles The roles whose products quantize their activations:
   --    the asking session's own, or the process's default where it names
   --    none.
   procedure Mat_Mul
     (Item    : in out Pool;
      Weight  : Model_Runner.Tensors.View;
      Vectors : Model_Runner.Tensors.Real_Array_Access;
      Count   : Element_Count;
      Target  : Model_Runner.Tensors.Real_Array_Access;
      Status  : out Model_Runner.Errors.Error_Info;
      Roles   : Role_Set := Integer_Activation_Roles);

   --  Run a batched product on a pool that may be absent.
   --
   --  @param Item Pool, or null to compute in the calling task.
   --  @param Weight Weight view.
   --  @param Vectors Input vectors.
   --  @param Count Number of input vectors.
   --  @param Target Output vectors.
   --  @param Status Success or a backend error.
   --  @param Roles The roles whose products quantize their activations:
   --    the asking session's own, or the process's default where it names
   --    none.
   procedure Dispatch_Batch
     (Item    : Pool_Reference;
      Weight  : Model_Runner.Tensors.View;
      Vectors : Model_Runner.Tensors.Real_Array_Access;
      Count   : Element_Count;
      Target  : Model_Runner.Tensors.Real_Array_Access;
      Status  : out Model_Runner.Errors.Error_Info;
      Roles   : Role_Set := Integer_Activation_Roles);

   --  Workers to open a pool with on a machine of a given size.
   --
   --  One fewer than the cores, because a job is cut into one more share than
   --  there are workers and the task that submits it takes the last one.
   --  Asking for a worker per core instead leaves one more runnable task than
   --  there are cores, the operating system takes a core from a worker, and
   --  the whole job waits for it, because a job is not finished until its
   --  slowest share is.
   --
   --  Two cores are the exception: one worker there is the serial path, which
   --  gives up half the machine, so both are used and the submitting task
   --  competes. That case was not measurable where this was written and is
   --  left as it was rather than changed on reasoning alone.
   --
   --  @param Cores Cores the machine has.
   --  @return Workers to open, never above Max_Workers.
   function Default_Workers (Cores : Positive) return Worker_Count;

   --  How many shares of a quantized product this process has answered on
   --  the integer kernels, the panel ones among them, and how many went to
   --  the floating-point path -- which decodes every weight to binary32
   --  and is several times slower. A model whose run sends shares there is
   --  one a kernel misses: a format or a shape the integer path refuses.
   --  Counted since the process began, for the statistics a run reports.
   --
   --  @return Shares answered by an integer kernel.
   function Integer_Shares return Long_Long_Integer;

   --  Return the count of quantized-product shares executed through the floating-point fallback.
   --  @return Shares of a quantized product taken by the floating-point
   --    path.
   function Float_Shares return Long_Long_Integer;

   --  Row range one share of a job covers.
   --
   --  Exposed so that the tests can assert the partition is a disjoint cover
   --  of the rows for every share count.
   --
   --  @param Rows Total number of rows.
   --  @param Workers Number of shares the rows are cut into.
   --  @param Index Share position in 1 .. Workers.
   --  @param First First row, zero based.
   --  @param Last Last row, zero based; Last < First when the worker has no
   --    rows, which happens when there are fewer rows than workers.
   --  @param Grain Rows a boundary must fall on. Every share but the last
   --    holds a whole number of these, so a row's position inside its tile
   --    does not depend on how many shares there are.
   procedure Partition
     (Rows    : Element_Count;
      Workers : Share_Count;
      Index   : Share_Count;
      First   : out Element_Count;
      Last    : out Element_Count;
      Grain   : Element_Count := 1);

   --  Something a share of an indexed job can be asked to do.
   --
   --  The pool cuts a count of items into shares the way it cuts the rows of
   --  a matrix, hands each worker its range, and knows nothing else about
   --  the work. It exists because attention is the one part of a forward
   --  pass that ran entirely on the calling task while the workers sat idle,
   --  and because dragging a blend's twenty parameters into this package to
   --  fix that would put the engine's arithmetic in the backend.
   --
   --  IT IS DECLARED IN MODEL_RUNNER.SHARES AND NAMED HERE. A caller that
   --  wants work shared out used to have to depend on this package, which
   --  is the one that asks the platform what it has and creates tasks --
   --  fine for the engine, which runs on a backend by definition, and wrong
   --  for a package that decides what a model says. Both sides name the
   --  interface instead, and Sharing below is how a caller that has a pool
   --  hands it to one that may not know what a pool is.
   --  A batch of activations quantized once, for products that read a few
   --  of its rows each.
   --
   --  A product quantizes its activation before it multiplies, which is
   --  a pass over the vectors at about two nanoseconds an element. A
   --  mixture's prompt hands each expert the rows of the positions that
   --  chose it -- every row to eight experts, and to a gate and an up
   --  projection each -- so the same row was quantized sixteen times a
   --  layer, which came to a quarter of the prompt. Packed once here, the
   --  products gather the packed rows instead.
   --
   --  The quantization differs by the format that will read it -- the
   --  k-quants want their sums over a super-block -- so a batch is packed
   --  for one answer to that, and a caller with matrices of both kinds
   --  packs twice. Where the pool does not quantize at all, Pack says so
   --  and the caller multiplies the rows as they are.
   type Packed_Rows is limited private;

   --  Synchronous model activation over one native 32-coordinate packing block.
   --  @param Gate Gate block, replaced with activated values.
   --  @param Up Matching up-projection block.
   type Packed_Activation is access procedure
     (Gate : in out Model_Runner.Tensors.Real_Array; Up : Model_Runner.Tensors.Real_Array);

   --  Activation producer that measures the finite peak during its existing pass.
   --  @param Gate Replaced with activated values.
   --  @param Up Matching up-projection values.
   --  @param Peak Receives the largest magnitude, or negative for a nonfinite result.
   type Measured_Packed_Activation is access procedure
     (Gate : in out Model_Runner.Tensors.Real_Array; Up : Model_Runner.Tensors.Real_Array;
      Peak : out Model_Runner.Numerics.Real);

   --  Synchronous whole-run producer with one finite peak per 32 values.
   --  @param Gate Replaced with activated values.
   --  @param Up Matching up-projection values.
   --  @param Peaks Receives each block's maximum magnitude; negative rejects the run.
   type Block_Peak_Activation is access procedure
     (Gate : in out Model_Runner.Tensors.Real_Array; Up : Model_Runner.Tensors.Real_Array;
      Peaks : out Model_Runner.Numerics.Real_Array);

   --  Produce one complete native activation block without a batch-sized temporary.
   --  @param First Offset in the untransformed input, counting from zero.
   --  @param Into Complete 32- or 256-element block to quantize immediately.
   type Packed_Input_Transform is access procedure
     (First : Element_Count; Into : out Model_Runner.Numerics.Real_Array);

   --  Quantize Count rows of Columns.
   --
   --  @param Item Receives the packed rows; sufficient storage is reused.
   --  @param Vectors Count runs of Columns values.
   --  @param Count How many.
   --  @param Columns How wide.
   --  @param Super Whether the sums are wanted over a super-block, which
   --    is what Supers_Vectors says of the format that will read them.
   --  @param Ok True when the rows are packed; False where the pool does
   --    not quantize, the width cannot be packed, or there was no room.
   --  @param Roles The roles whose products quantize their activations:
   --    the asking session's own, or the process's default where it names
   --    none.
   --  @param Reference_Arithmetic Use nearest-even reference activation packing.
   --  @param Half_Scales Round Q8_0/Q5_0 activation scales to binary16.
   --  @param Activate Optional activation, fused with non-super-block packing.
   --  @param Up Matching activation input when Activate is present.
   --  @param Measure Optional producer that also supplies the peak; exclusive with Activate.
   --  @param Produce Optional whole-run reference producer; exclusive with other producers.
   --  @param Transform Optional reference-only block producer, exclusive of activation callbacks.
   --  @param Team Existing pool for independent transformed rows; null retains serial preparation.
   procedure Pack
     (Item    : in out Packed_Rows;
      Vectors : Model_Runner.Tensors.Real_Array_Access;
      Count   : Element_Count;
      Columns : Element_Count;
      Super   : Boolean;
      Ok      : out Boolean;
      Roles   : Role_Set := Integer_Activation_Roles;
      Reference_Arithmetic : Boolean := False;
      Half_Scales : Boolean := False;
      Activate : Packed_Activation := null;
      Up : Model_Runner.Tensors.Real_Array_Access := null;
      Measure : Measured_Packed_Activation := null;
      Produce : Block_Peak_Activation := null;
      Transform : Packed_Input_Transform := null;
      Team : Pool_Reference := null);

   --  Give the packed rows back.
   --
   --  @param Item Packed rows to release; empty afterwards.
   procedure Unpack (Item : in out Packed_Rows);

   --  One matrix against some of the packed rows, on the calling task.
   --
   --  The rows named in Members, in that order, gathered out of the packed
   --  batch and multiplied serially -- which is what a worker that has an
   --  expert to itself does. The answer is Members'Length runs of the
   --  matrix's rows.
   --
   --  @param Weight The matrix; its format must be one the packed rows
   --    were made for.
   --  @param Rows The packed batch.
   --  @param Members Which rows of it, counting from zero.
   --  @param Target Receives Members'Length results of Weight's row count.
   --  @param Ok False where the format cannot read packed rows or a member
   --    is past the batch; the caller multiplies the rows as they are.
   procedure Multiply_Packed
     (Weight  : Model_Runner.Tensors.View;
      Rows    : Packed_Rows;
      Members : Model_Runner.Shares.Member_Rows;
      Target  : Model_Runner.Tensors.Real_Array_Access;
      Ok      : out Boolean);

   --  One matrix against every packed row, on the calling task, with
   --  nothing gathered: what Dispatch_Batch without a pool answers for the
   --  same rows, packed once by the caller where several tasks each ask a
   --  slice of the matrix against them.
   --
   --  @param Weight The matrix; its format must be one the packed rows
   --    were made for.
   --  @param Rows The packed batch.
   --  @param Target Receives Rows' count of results of Weight's row
   --    count, the first at Target'First.
   --  @param Ok False where the format cannot read packed rows; Target is
   --    then untouched and the caller multiplies the rows as they are.
   --  @param Result_Members Optional distinct destination slots for reference integer products.
   --  @param First_Row First output row to compute; other rows remain untouched.
   --  @param Last_Row Last output row, inclusive; the default takes the full matrix.
   procedure Multiply_Packed_Whole
     (Weight : Model_Runner.Tensors.View;
      Rows   : Packed_Rows;
      Target : in out Model_Runner.Tensors.Real_Array;
      Ok     : out Boolean;
      Result_Members : Model_Runner.Shares.Member_Rows := [];
      First_Row : Element_Count := 0; Last_Row : Element_Count := Element_Count'Last);

   --  Compute paired expert arms from one gathering of already packed rows.
   --  @param Left First physical matrix.
   --  @param Right Second physical matrix with the same packing contract.
   --  @param Rows Source packed batch.
   --  @param Members Selected source rows in their requested order.
   --  @param A First output room.
   --  @param B Second output room.
   --  @param Scratch Reusable gathering workspace, released with Unpack.
   --  @param Ok True when both products complete; False before either for incompatible inputs.
   procedure Multiply_Packed_Pair
     (Left, Right : Model_Runner.Tensors.View; Rows : Packed_Rows;
      Members : Model_Runner.Shares.Member_Rows;
      A, B : Model_Runner.Tensors.Real_Array_Access;
      Scratch : in out Packed_Rows; Ok : out Boolean);

   --  Caller-defined work interface executed over pool shares.
   subtype Task_Item is Model_Runner.Shares.Work;
   --  Borrowed work reference that must remain alive until every submitted share settles.
   subtype Task_Item_Access is Model_Runner.Shares.Work_Access;

   --  Independent work for the submitting thread while pool shares run.
   --  @param Status Structured failure, retained after all workers settle.
   type Concurrent_Work is access procedure (Status : out Model_Runner.Errors.Error_Info);

   --  Cut Items into shares and run Work over each of them.
   --
   --  The submitting task takes the last share itself, exactly as the matrix
   --  product does and for the same reason. Work is referenced rather than
   --  copied and the caller blocks until every worker has finished, so it
   --  stays alive for the whole job.
   --
   --  Cost is how much arithmetic the whole job is, in elements, and it is
   --  what decides whether the pool is woken for it at all. A job smaller
   --  than the wake and the settle it would cost is done here instead --
   --  which is the same answer to the bit, since every item of these jobs is
   --  independent of every other and a share is a range of them. A generated
   --  token's normalizations, joins and gated middles are one position each,
   --  a few thousand elements against a wake of tens of microseconds, and a
   --  layer posts five of them.
   --
   --  Zero means the caller has not said, and the pool is woken as it always
   --  was.
   --
   --  @param Item Pool to run on, or null to run the whole of it here.
   --  @param Items How many items there are.
   --  @param Work What to do with a share of them.
   --  @param Status Success, or the pool refusing.
   --  @param Cost Elements the whole job touches, or zero for unsaid.
   --  @param Alongside Optional caller work; all started shares settle even when it fails.
   --  @param Team_Size Bounded share count; zero follows the preceding product.
   --  @param Grain Where not nought, the items are taken this many at a
   --    time by whichever share is free, rather than cut into one equal
   --    range a share: for work whose items cost unequally, or whose
   --    shares start unequally late. Run is then called more than once a
   --    share, so Work must not take anything once a call (the mixture's
   --    scratch rooms are one a share). Every cut falls at a multiple of
   --    Grain, whatever the team.
   procedure Dispatch_Shares
     (Item   : Pool_Reference;
      Items  : Element_Count;
      Work   : Task_Item_Access;
      Status : out Model_Runner.Errors.Error_Info;
      Cost   : Element_Count := 0;
      Alongside : Concurrent_Work := null;
      Team_Size : Natural := 0;
      Grain : Element_Count := 0);

   --  The pool as something that can be handed to a package that must not
   --  know what a pool is.
   --
   --  Null in, null out, which is what a caller with no pool already
   --  handles: Model_Runner.Shares says a team that answers False to Whole
   --  and a team that is not there put the caller in the same position, so
   --  there is one path rather than two.
   --
   --  The access it returns lives as long as the pool does -- it points
   --  into the pool itself -- so a caller that keeps it must not outlive
   --  the frame that declared the pool, which is the same rule
   --  Pool_Reference already has.
   --
   --  @param Item Pool to share out through, or null.
   --  @return A team, or null.
   function Sharing
     (Item : Pool_Reference) return Model_Runner.Shares.Team_Access;

   --  Whether the jobs that follow are cut into no more shares than there
   --  are physical cores. A prompt batch's work is arithmetic, and two of
   --  its shares on one core's hardware threads both run slow while the
   --  rest wait for them (Inkling: 1,082 tokens 31.9 tok/s on nine shares
   --  of eight cores, 33.0 on eight); a generated token's products wait
   --  on memory and gain from a worker past the cores (10.1 against 9.5),
   --  but no more: freed, a larger pool is held to the cores and one (16
   --  threads on 16 hardware threads generated at a quarter of 9's
   --  speed). Unbounded until asked; a host whose cores are unknown is
   --  never bounded.
   --
   --  @param Item Pool, or null for none.
   --  @param Held True to bound the jobs that follow, False to free them.
   procedure Hold_To_Cores (Item : Pool_Reference; Held : Boolean);

private

   --  One unit of work. The vector and the target are referenced rather than
   --  copied; the caller blocks until every worker has finished, so both stay
   --  alive and unchanged for the whole job.
   type Signed_Array_Access is
     access Model_Runner.Quantization.Integers.Signed_Array;
   type Sum_Array_Access is
     access Model_Runner.Quantization.Integers.Sum_Array;

   type Packed_Rows is limited record
      Reference_Arithmetic : Boolean := False;
      Half_Scales : Boolean := False;
      Count   : Element_Count := 0;
      Columns : Element_Count := 0;
      Super   : Boolean := False;
      Values  : Signed_Array_Access := null;
      Scales  : Model_Runner.Tensors.Real_Array_Access := null;
      Totals  : Sum_Array_Access := null;
      Halves  : Sum_Array_Access := null;
   end record;

   type Job is record
      Count  : Element_Count := 1;
      Weight : Model_Runner.Tensors.View;
      Vector : Model_Runner.Tensors.Real_Array_Access := null;
      Target : Model_Runner.Tensors.Real_Array_Access := null;
      Rows   : Element_Count := 0;
      Team   : Share_Count := 1;

      --  The activations quantized, when they were. Null means the share
      --  runs the floating-point path, so a job carries which arithmetic it
      --  is rather than reading a flag a worker might see change.
      Values : Signed_Array_Access := null;
      Scales : Model_Runner.Tensors.Real_Array_Access := null;
      Totals : Sum_Array_Access := null;
      Halves : Sum_Array_Access := null;

      --  Indexed work that is not a matrix product. When it is there the
      --  share runs it and nothing else, so a job that never carries one
      --  leaves the product's own path exactly as it was.
      Work   : Task_Item_Access := null;

      --  Where not nought, Work's items are taken this many at a time from
      --  the job's counter by whoever is free, rather than cut into one
      --  equal range a share (Dispatch_Shares' Grain).
      Work_Grain : Element_Count := 0;

      --  Which roles the run lets compute inexactly: a float weight of one
      --  of them -- binary16, bfloat16 or binary32 -- is multiplied in
      --  binary32 by the vector kernel, where otherwise it takes the exact
      --  binary64 path every format without a kernel takes.
      Roles  : Role_Set := [others => False];

      --  Two further matrices the same input is multiplied by, each with
      --  its own answer.
      --
      --  A layer multiplies one normalized input by three matrices for
      --  attention -- the queries, the keys and the values -- and by two
      --  more for the gated middle, and each of those was a job of its own:
      --  a wake, a chunk counter and a settle apiece, five times a layer
      --  where two would do. A generated token is a hundred and fifty-five
      --  products and eighty-nine jobs is what those five become.
      --
      --  The rows of the parts are one space the chunk counter walks, and a
      --  chunk never crosses from one part into the next -- each part's
      --  tiles begin at a tile boundary of their own. So a part's rows are
      --  partitioned exactly as they were when it was a job alone, and no
      --  answer moves.
      Weight_Two   : Model_Runner.Tensors.View;
      Target_Two   : Model_Runner.Tensors.Real_Array_Access := null;
      Rows_Two     : Element_Count := 0;

      Weight_Three : Model_Runner.Tensors.View;
      Target_Three : Model_Runner.Tensors.Real_Array_Access := null;
      Rows_Three   : Element_Count := 0;
   end record;

   --  How many tiles of a product have been handed out so far.
   --
   --  A job used to be cut into one contiguous range for every worker,
   --  decided before any of them started. That is right when the workers
   --  run at the same speed and wrong when they do not: the job is not
   --  done until its slowest share is, and on a fifteen-watt part sharing
   --  its boost between eight cores they do not. This counter is what a
   --  worker takes its next tile from instead, so a core that finishes
   --  early takes more and the job ends when the work does rather than
   --  when the unluckiest range does.
   type Chunk_Counter is new Integer with Atomic;

   type Ticket_Array is
     array (Worker_Count range <>) of aliased
       System.Atomic_Counters.Atomic_Unsigned;

   type Sleeping_Array is
     array (Worker_Count range <>) of aliased Chunk_Counter;

   type Gate_Array is
     array (Worker_Count range <>) of
       Ada.Synchronous_Task_Control.Suspension_Object;

   --  Everything the handover needs, and nothing that takes a lock.
   --
   --  A worker used to reach the next job through a protected entry: it
   --  spun here first and then called the entry whether the spin had found
   --  anything or not, so every job cost the team a protected action each
   --  to take the work and another each to report it. Nine or sixteen lock
   --  acquisitions on one object for a job that is a couple of hundred
   --  microseconds long, and a park in the kernel whenever the spin ran out
   --  -- which is what capped the generating team at five shares, because
   --  the sixth cost more in handover than it brought in arithmetic.
   --
   --  This is the whole handover now. Held carries the job, Ticket counts
   --  jobs posted, Seen says which one each worker has taken, Left counts
   --  the shares still to report and Chunk hands out tiles. A worker that
   --  finds work by spinning touches no lock at all.
   --
   --  Sleeping and Gate are what remain of the old blocking path, for a
   --  pool with nothing coming: a worker announces that it is about to
   --  sleep, re-reads the ticket, and sleeps only if nothing arrived in
   --  between; the poster reads the announcement and wakes it. The order of
   --  those two pairs is what makes the sleep safe, and it is the only
   --  thing here that is subtle.
   type Wake_Signal (Workers : Worker_Count) is limited record
      Ticket : aliased System.Atomic_Counters.Atomic_Unsigned := 0;
      Left   : aliased System.Atomic_Counters.Atomic_Unsigned := 0;

      --  Odd while a job is being written, even once it is; and the ticket
      --  the job written belongs to. A worker takes a job only where both
      --  say it read one whole, and the one its ticket names: one held up
      --  between the ticket and the job read the next job's team and work
      --  under the last one's ticket, and took the next job twice.
      Writing  : aliased System.Atomic_Counters.Atomic_Unsigned := 0;
      Held_For : aliased System.Atomic_Counters.Atomic_Unsigned := 0;
      Chunk  : aliased Chunk_Counter := 0;

      --  Set by a worker whose share raised, read by the submitting task
      --  once every share has reported.
      Failed : aliased Chunk_Counter := 0;

      --  Set when the pool closes, so a worker sees it without asking the
      --  coordinator. A worker that reads this every time round its loop
      --  costs nothing; one that asked a protected function instead took a
      --  lock for every job it waited through.
      Shut   : aliased Chunk_Counter := 0;

      --  Set while a caller has roused the pool: a worker uses the longer,
      --  still bounded active-wait budget before parking.
      Hold   : aliased Chunk_Counter := 0;

      --  Raised while a caller is evaluating a model (Expect_Work), so the
      --  short gaps between one product and the next do not park the
      --  workers; counted, as evaluations nest. Only the submitting task
      --  writes it.
      Busy   : aliased Chunk_Counter := 0;

      --  The job itself, written before the ticket that publishes it.
      Held   : Job;
      Crew   : aliased Chunk_Counter := 0;

      --  Workers at this position and past it are on no job while
      --  Hold_To_Cores bounds the teams, and sleep rather than spin: a
      --  spinning one shares a core with a worker that is on the job.
      --  Zero for none.
      Bench  : aliased Chunk_Counter := 0;

      Seen     : Ticket_Array (1 .. Workers) := [others => 0];
      Sleeping : Sleeping_Array (1 .. Workers) := [others => 0];
      Gate     : Gate_Array (1 .. Workers);
   end record;

   type Wake_Access is access all Wake_Signal;

   --  Rendezvous between the submitting task and the workers.
   protected type Coordinator (Team : Worker_Count) is

      --  Publish a job to every worker.
      --
      --  What this does now is bookkeeping: the job itself reaches the
      --  workers through Wake_Signal, and this counts the job so that a
      --  report stamped with an older one cannot open the barrier below.
      procedure Post (Item : Job; Accepted : out Boolean);

      --  Say that every share of job number Stamp has reported.
      --
      --  Called by whichever worker's share was the last, and only when the
      --  submitting task might be asleep below. The stamp is what makes a
      --  late report from a finished job harmless: it opens the barrier for
      --  that job and not for the one after it.
      procedure Report (Stamp : Interfaces.Unsigned_32);

      --  Wait until every share of the job now outstanding has reported.
      --
      --  No parameter, because exactly one job is outstanding at a time and
      --  the barrier is therefore about the latest: a report stamped with
      --  an older job cannot open it.
      entry Await;

      --  Stop accepting work and release the workers.
      procedure Shut_Down;

      --  Report whether the pool still accepts work.
      function Accepting return Boolean;

   private
      --  Counted as the tickets are, round 2**32: a run of days posts more
      --  jobs than a Natural holds, and the comparisons below are made
      --  round the wrap.
      Generation : Interfaces.Unsigned_32 := 0;
      Reported   : Interfaces.Unsigned_32 := 0;
      Closing    : Boolean := False;
   end Coordinator;

   type Coordinator_Access is access all Coordinator;

   --  The wake path, and nothing else.
   --
   --  A worker that blocks on the coordinator between jobs is asleep in the
   --  kernel, and a job that only takes a couple of hundred microseconds
   --  spends a tenth of that being woken. Generating a token is a hundred
   --  and fifty-five products, so the wake is paid a hundred and fifty-five
   --  times a token, which is what stopped this pool using more than four
   --  shares to generate: past four the wakes cost more than the extra core
   --  brings.
   --
   --  So a worker looks here first, and only blocks when nothing has come
   --  for a while. Ticket counts jobs posted and Left counts the shares of
   --  the current one that have yet to report. Neither decides anything:
   --  the coordinator is still what opens the barrier and what says the job
   --  is done, and a run with the spin never taken is the run this had
   --  before.

   --  A reusable worker. It blocks on the coordinator between jobs, so no task
   --  is created per unit of work.
   task type Worker is
      --  Bind the worker to its pool position. Called once, by the pool.
      entry Start
        (Index  : Worker_Count;
         Owner  : Coordinator_Access;
         Waking : Wake_Access;
         Processor : Integer);
   end Worker;

   type Worker_Array is array (Worker_Count range <>) of Worker;

   --  Closing is deliberately distinct from Closed.  Storage containing
   --  workers may be reclaimed only after every task has terminated; marking
   --  it closed before that join made a cleanup exception turn a live pool
   --  into one whose next Close returned immediately.
   type Pool_State is (Fresh, Opened, Closing, Closed);

   --  Derived from Limited_Controlled so that finalization asks the workers to
   --  finish even when a caller forgets to close the pool. The language waits
   --  for the workers at the end of the frame that declares the pool, so there
   --  is no task to deallocate.
   --  The pool wearing the interface Model_Runner.Shares declares, so that
   --  a caller can be shared out without naming this package. It holds the
   --  pool rather than being held by it, and lives inside it so that the
   --  access Sharing returns needs no allocation and no lifetime of its
   --  own.
   type Crew is limited new Model_Runner.Shares.Team with record
      Held : Pool_Reference := null;
   end record;

   --  Run the shared-work interface through the held CPU pool and retain whether every item completed.
   --  @param Item Sharing interface borrowing the pool.
   --  @param Count Number of items to process.
   --  @param Over Caller-owned job that remains alive for the complete dispatch.
   --  @param Whole Whether all items completed without a dispatch failure.
   --  @param Cost Estimated arithmetic element count, or zero when unspecified.
   overriding procedure Divide
     (Item  : in out Crew;
      Count : Element_Count;
      Over  : Model_Runner.Shares.Work_Access;
      Whole : out Boolean;
      Cost  : Element_Count := 0);

   type Pool (Workers : Worker_Count) is
     limited new Ada.Finalization.Limited_Controlled with record
      Control : aliased Coordinator (Workers);

      --  Set when the pool is opened, because a record cannot point at
      --  itself while it is being created.
      Divider : aliased Crew;
      Waking  : aliased Wake_Signal (Workers);

      --  How many shares the last matrix product was cut into, which is the
      --  same thing as which workers are awake. Work that is not a matrix
      --  product follows it rather than asking for the whole pool: see
      --  Dispatch_Shares.
      Cores : Model_Runner.Platform.Affinity.Core_List (0 .. Workers) := [others => -1];
      Latest  : Share_Count := Workers + 1;

      --  The most shares a job may be cut into, zero for no bound, and the
      --  physical cores it is bounded to when Hold_To_Cores asks.
      Cap      : Natural := 0;
      Physical : Natural := 0;
      Team    : Worker_Array (1 .. Workers);
      State   : Pool_State := Fresh;

      --  Where the submitting task leaves the activations it quantized
      --  before it posted the job. One set for the pool, because exactly one
      --  job is outstanding at a time and it is filled before the workers
      --  are told there is one. Grown when a wider batch arrives and never
      --  shrunk.
      Values : Signed_Array_Access := null;
      Scales : Model_Runner.Tensors.Real_Array_Access := null;
      Totals : Sum_Array_Access := null;
      Halves : Sum_Array_Access := null;
   end record;

   --  Request worker shutdown as the pool finalization backstop.
   --  @param Item Pool being finalized; callers still close pools explicitly before leaving their declaring frame.
   overriding procedure Finalize (Item : in out Pool);

end Model_Runner.Backend.CPU;
