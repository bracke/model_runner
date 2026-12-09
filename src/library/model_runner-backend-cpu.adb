with Model_Runner.Bytes;
with Interfaces;
with Ada.Unchecked_Deallocation;

with System.Atomic_Operations.Integer_Arithmetic;
with System.Machine_Code;

with Model_Runner.GGUF;
with Model_Runner.Sampling;
with Model_Runner.Kernels;
with Model_Runner.Delta_Rule;
with Model_Runner.Float_Panels;
with Model_Runner.Platform;
with Model_Runner.Quantization;
with Model_Runner.Race_Points;

package body Model_Runner.Backend.CPU is

   use type Model_Runner.Numerics.Element_Count;
   use type Model_Runner.Tensors.Real_Array_Access;

   package AC renames System.Atomic_Counters;

   use type AC.Atomic_Unsigned;
   package E renames Model_Runner.Errors;
   package T renames Model_Runner.Tensors;

   use type Model_Runner.Shares.Work_Access;

   --  __atomic_thread_fence: reads before it are done before reads after
   --  it. On x86 no instruction, only an order the compiler keeps.
   procedure Acquire_Fence (Order : Integer)
     with Import, Convention => Intrinsic, External_Name => "__atomic_thread_fence";
   Acquire_Order : constant Integer := 2;

   --  How long a task looks before it blocks.
   --
   --  Cover the short gap between products, then park through the existing
   --  lost-wakeup-safe gate. Twenty thousand pause instructions consumed
   --  roughly a third of the complete suite's sampled CPU time in idle
   --  workers. Keep only a brief speculative wait; callers that explicitly
   --  Rouse a pool retain the held-worker policy for longer device gaps.
   Spin_Budget : constant := 512;
   Held_Spin_Budget : constant := 20_000;

   --  Whether a held worker may wait on its ticket's line at low power --
   --  MONITORX and MWAITX, AMD's pair -- rather than spin on it. Asked once,
   --  at elaboration below: executed where the processor has not got them
   --  -- any Intel part, an AMD guest whose hypervisor hides them -- they
   --  fault the program in the middle of a token.
   Low_Power : Boolean := False;

   --  Wait for a job without leaving the processor, for a while.
   procedure Watch
     (Waking   : Wake_Access;
      Position : Worker_Count;
      Mine     : AC.Atomic_Unsigned;
      Closing  : Boolean);

   --  Wait for the shares to report without leaving the processor, for a
   --  while.
   procedure Settle (Waking : Wake_Access);

   --  Say that a job of this many shares has been posted.
   procedure Announce
     (Waking : Wake_Access; Work : Job; Shares : Natural);

   package Chunks is new System.Atomic_Operations.Integer_Arithmetic
     (Chunk_Counter);

   --  The two tallies Integer_Shares and Float_Shares read. Counted a
   --  chunk of rows at a time -- tens of thousands a token -- so 64 bits:
   --  a 32-bit tally passed 2**31 some forty thousand tokens into a long
   --  session and the statistics raised.
   type Tally is range 0 .. Long_Long_Integer'Last with Atomic;

   package Tallies is new System.Atomic_Operations.Integer_Arithmetic (Tally);

   Integer_Tally : aliased Tally := 0;
   Float_Tally   : aliased Tally := 0;

   function Integer_Shares return Long_Long_Integer is (Long_Long_Integer (Integer_Tally));
   function Float_Shares return Long_Long_Integer is (Long_Long_Integer (Float_Tally));

   --  A share of a product counted by how it was answered, where its
   --  weight is quantized; a binary32 or half-precision weight has no
   --  integer kernel to miss.
   procedure Count_Share
     (Format : Model_Runner.GGUF.Tensor_Type; Handled : Boolean)
   is
      use type Model_Runner.GGUF.Tensor_Type;
   begin
      if Format not in Model_Runner.GGUF.Type_F32
                     | Model_Runner.GGUF.Type_F16
                     | Model_Runner.GGUF.Type_BF16
      then
         if Handled then
            Tallies.Atomic_Add (Integer_Tally, 1);
         else
            Tallies.Atomic_Add (Float_Tally, 1);
         end if;
      end if;
   end Count_Share;

   --  Every tile of a product this task can get, one at a time.
   --
   --  The grid is anchored at row zero and a tile is never split, so which
   --  task computes a row does not change how its row is summed and the
   --  answer is bit for bit what a fixed cut produced. What changes is only
   --  who does it.
   procedure Take_Chunks
     (Waking : Wake_Access;
      Work   : Job;
      Grain  : Element_Count);

   --  A Work job's items, Work_Grain at a time, until none are left.
   procedure Take_Work_Chunks (Waking : Wake_Access; Work : Job);

   -----------
   -- Watch --
   -----------

   procedure Watch
     (Waking   : Wake_Access;
      Position : Worker_Count;
      Mine     : AC.Atomic_Unsigned;
      Closing  : Boolean)
   is
   begin
      if Waking = null then
         return;
      end if;

      declare
         Turn : Natural := 0;
      begin
         loop
            exit when Waking.Ticket /= Mine;
            exit when Waking.Bench /= 0
              and then Chunk_Counter (Position) >= Waking.Bench;
            Turn := Turn + 1;
            if Turn > Spin_Budget then
               --  Rouse bridges a short device gap; it cannot keep idle
               --  workers charged to a core throughout a long operation.
               --  The ordinary gate still wakes a parked worker on Post.
               exit when (Waking.Hold = 0 and then Waking.Busy = 0)
                 or else Waking.Shut /= 0
                 or else Turn > Held_Spin_Budget;

               if not Low_Power then
                  --  Held, on a processor without the pair: spun on, as
                  --  every x86-64 can.
                  System.Machine_Code.Asm ("pause", Volatile => True);
               else
                  --  Held: watch the ticket's line and wait on it at low
                  --  power, a write to it or a few microseconds ending the
                  --  wait, rather than spinning a core hot while the device
                  --  works -- which took the device's clock with it.
                  System.Machine_Code.Asm
                    ("monitorx",
                     Inputs =>
                       [System.Address'Asm_Input
                          ("a", Waking.Ticket'Address),
                        Interfaces.Unsigned_32'Asm_Input ("c", 0),
                        Interfaces.Unsigned_32'Asm_Input ("d", 0)],
                     Volatile => True);
                  if Waking.Ticket = Mine then
                     System.Machine_Code.Asm
                       ("mwaitx",
                        Inputs =>
                          [Interfaces.Unsigned_32'Asm_Input ("a", 0),
                           Interfaces.Unsigned_32'Asm_Input ("c", 2),
                           Interfaces.Unsigned_32'Asm_Input ("b", 20_000)],
                        Volatile => True);
                  end if;
               end if;
            else
               --  The instruction that tells the processor this is a spin:
               --  it frees the pipeline for the other thread on the core
               --  and takes the memory-order penalty out of the loop's
               --  exit.
               System.Machine_Code.Asm ("pause", Volatile => True);
            end if;
         end loop;
      end;

      --  Nothing came, so sleep -- and say so first. A poster reads that
      --  announcement after it has raised the ticket, and this re-reads the
      --  ticket after making it, so the two cannot both miss: either this
      --  sees the job, or the poster sees a worker to wake.
      if Waking.Ticket = Mine and then not Closing then
         Waking.Sleeping (Position) := 1;
         Model_Runner.Race_Points.Here
           (Model_Runner.Race_Points.CPU_Worker_Pre_Sleep);

         if Waking.Ticket = Mine then
            Ada.Synchronous_Task_Control.Suspend_Until_True
              (Waking.Gate (Position));
         end if;

         Waking.Sleeping (Position) := 0;

         --  A wake-up nobody needed leaves the gate closed for the next
         --  one, which is why this is set false here rather than trusted to
         --  have been consumed.
         Ada.Synchronous_Task_Control.Set_False (Waking.Gate (Position));
      end if;
   end Watch;

   ------------
   -- Settle --
   ------------

   procedure Settle (Waking : Wake_Access) is
   begin
      if Waking = null then
         return;
      end if;

      --  The longer wait while a model is evaluated: a share left over
      --  takes a worker more than the short one to finish.
      for Turn in 1 .. (if Waking.Hold = 0 and then Waking.Busy = 0 then Spin_Budget else Held_Spin_Budget) loop
         exit when Waking.Left = 0;
         System.Machine_Code.Asm ("pause", Volatile => True);
      end loop;
   end Settle;

   --------------
   -- Announce --
   --------------

   procedure Announce
     (Waking : Wake_Access; Work : Job; Shares : Natural)
   is
   begin
      if Waking = null then
         return;
      end if;

      --  The job, the count and the tile counter first and the ticket
      --  second, so a worker that wakes on the ticket cannot see any of
      --  them belonging to the job before it. This is the whole of what
      --  publishing a job is now: what a worker reads, it reads from here.
      AC.Increment (Waking.Writing);
      Waking.Held := Work;
      Waking.Crew := Chunk_Counter (Work.Team);
      Waking.Held_For := AC.Atomic_Unsigned (Interfaces."+" (Interfaces.Unsigned_32 (Waking.Ticket), 1));
      Waking.Failed := 0;
      Waking.Left := AC.Atomic_Unsigned (Shares);
      Waking.Chunk := 0;
      AC.Increment (Waking.Writing);
      AC.Increment (Waking.Ticket);

      --  And then wake whoever had given up waiting. The order matters: a
      --  worker announces that it is going to sleep and then re-reads the
      --  ticket, so either it sees the ticket this raised, or this sees the
      --  announcement it made. Both can happen, which costs a wake-up
      --  nobody needed; neither happening is what would lose a worker, and
      --  the two orders make that impossible.
      for Index in 1 .. Waking.Workers loop
         if Waking.Sleeping (Index) /= 0
           and then Share_Count (Index) < Work.Team
         then
            Ada.Synchronous_Task_Control.Set_True (Waking.Gate (Index));
         end if;
      end loop;
   end Announce;

   --------------
   -- Describe --
   --------------

   --  These capabilities are stable for the process and every selected
   --  kernel was already configured once at elaboration. Re-reading CPUID
   --  in each scalar attention exponential or value accumulation serialized
   --  the block hundreds of thousands of times.
   Host_Wide : constant Boolean := Model_Runner.Platform.Wide_Vectors;
   Host_Bytes : constant Boolean := Model_Runner.Platform.Byte_Products;

   function Wide_Vectors return Boolean is (Host_Wide);

   function Byte_Products return Boolean is (Host_Bytes);

   function Describe (Workers : Worker_Count := 1) return Capabilities is
      Result : Capabilities;
   begin
      Result.Kind := Backend_CPU;
      --  Whatever the decoder decodes. This was a list written out by hand
      --  and it was wrong the moment two formats were added: the decoder
      --  decoded them, the reference backend said so of itself, and this one
      --  refused every model carrying them while nothing in the build had
      --  changed to say why. A capability answered from the code that
      --  provides it cannot drift from it.
      for Format in Model_Runner.GGUF.Tensor_Type loop
         Result.Formats (Format) :=
           Model_Runner.Quantization.Is_Decodable (Format);
      end loop;

      Result.Alignment := 4;
      Result.Supports_Matrix_Vector := True;
      --  Dispatch_Batch is how prefill evaluates several tokens against one
      --  reading of the weights, and Llama calls it. This said False for as
      --  long as that had been true; nothing consults it, which is why the
      --  two could disagree without anything going wrong -- but Supports is
      --  public, and a caller asking whether this backend batches was told
      --  the wrong thing.
      Result.Supports_Batched := True;

      Result.Supports_Parallel := Workers > 1;
      Result.Max_Workers := Max_Workers;
      return Result;
   end Describe;

   ----------------------
   -- Default_Workers --
   ----------------------

   function Default_Workers (Cores : Positive) return Worker_Count is
      Wanted : constant Positive := (if Cores <= 2 then Cores else Cores - 1);
   begin
      return Worker_Count (Positive'Min (Wanted, Max_Workers));
   end Default_Workers;

   ---------------
   -- Partition --
   ---------------

   --  Which roles of weight quantize their activations by default: what a
   --  session copies as it opens and what a product asked without roles of
   --  its own takes. Behind a lock, because a caller may tell it while
   --  another task opens a session or asks a product -- which was a read
   --  racing a write of the same array when every product read it as it
   --  ran.
   protected Default_Policy is
      procedure Set (Roles : Role_Set);
      function Get return Role_Set;
   private
      Quantized : Role_Set := No_Role;
   end Default_Policy;

   protected body Default_Policy is
      procedure Set (Roles : Role_Set) is
      begin
         Quantized := Roles;
      end Set;

      function Get return Role_Set is (Quantized);
   end Default_Policy;

   -------------------------------
   -- Use_Integer_Activations --
   -------------------------------

   procedure Use_Integer_Activations (Allowed : Boolean) is
   begin
      Default_Policy.Set (if Allowed then Every_Role else No_Role);
   end Use_Integer_Activations;

   procedure Use_Integer_Activations (Roles : Role_Set) is
   begin
      Default_Policy.Set (Roles);
   end Use_Integer_Activations;

   ---------------------------
   -- Integer_Activations --
   ---------------------------

   function Integer_Activations return Boolean is
      Roles : constant Role_Set := Default_Policy.Get;
   begin
      return (for some Role in Roles'Range => Roles (Role));
   end Integer_Activations;

   function Integer_Activation_Roles return Role_Set is (Default_Policy.Get);

   --  Shares for a product of one vector, which is what a generated token
   --  is. Fewer than the machine has, on purpose.
   --
   --  A generated token reads every weight of the model once and multiplies
   --  each of them once, so it is the memory path that answers rather than
   --  the arithmetic -- and that path is saturated before the cores are.
   --
   --  It was four, and four was measured against a pool that cut a job into
   --  one fixed range for every share. Under that pool a fifth and a sixth
   --  share bought nothing and cost a straggler: 2.303 s at three, 2.123 at
   --  four, 2.144 at five and 2.187 at eight, over three rounds of
   --  sixty-four tokens. With the shares handed out a tile at a time
   --  instead, the same sweep reads
   --
   --    three   2.047 s   6.77 s of processor time
   --    four    1.872     7.91
   --    five    1.812     9.35
   --    six     1.794    10.88
   --    eight   1.790    14.08
   --
   --  -- and five is the one to take. Alternated against four over three
   --  rounds, with every reading of one arm below every reading of the
   --  other, five reads 1.800 s against 1.849 for 9.29 seconds of processor
   --  time against 7.87: two and seven tenths per cent of the wall for
   --  eighteen more of the processor. Six reads 1.790 against the same
   --  1.847 for 10.84 -- three and a tenth for thirty-eight -- and eight is
   --  level with six again for fifty. Five takes seven eighths of what
   --  there is to take for less than half of what six spends on it, and on
   --  a part sharing fifteen watts with a device that is the same trade the
   --  worker default is chosen on.
   --
   --  A prompt is the other case and keeps every share: a batch shares one
   --  reading of the weights between its tokens and is bound by the
   --  arithmetic instead. So the share count follows the batch, as the row
   --  tile beside it already does.
   --
   --  And then the whole team after all, because the machine this is for
   --  is rarely quiet: Qwen4-35B-A3B's token reads a gigabyte of eight-bit
   --  rows a token, and with other work on the cores five shares left the
   --  memory short -- 11.31, 10.94 and 11.32 tok/s at five against 11.55,
   --  11.55 and 11.39 with every worker, alternated, identical output (a
   --  share boundary falls on a tile, so the answer does not move). The
   --  sweep above put eight level with six on a quiet machine.
   Vector_Team : constant Share_Count := 9;

   --  And the whole team for a k-quant, whose single-vector kernels are
   --  not answered by the memory at five: unpacking a six-bit or a
   --  four-bit block costs enough that one share reads it at four to
   --  eight gigabytes a second, and five of those are under the memory
   --  where five shares of the eight-bit kernel are at it. Measured on
   --  Qwen3.6-35B-A3B's Q6_K head, 11.0 -> 9.6 ms a read, and on
   --  Qwen3-8B Q4_K_M whole: 2.83 -> 2.62 s over twenty-four tokens,
   --  alternated twice each way. And the grid formats, whose decoding is
   --  dearer still: at five an IQ2 mix of a 27B model stopped at 2.10
   --  tokens a second from four workers on, where llama.cpp went on to 2.92
   --  at seven.
   Quant_Team : constant Share_Count := 9;

   --  Rows a worker takes from the counter at a time.
   --
   --  A multiple of the kernel's row tile, because a share boundary has to
   --  fall where the tile does or the answer would depend on how the work
   --  was divided. Past that the grain decides two things that pull against
   --  each other: how evenly the last worker finishes, and how long a run
   --  of rows each worker walks before it asks for another.
   --
   --  The second of those only started to matter when a share began walking
   --  a stretch of its own -- before that every worker was a tile apart
   --  from every other and the run length was one tile whatever this said.
   --  So this is a constant whose meaning the change beside it altered, and
   --  it was swept again for that reason.
   --
   --  Two tiles: a token on Qwen4's processor path made some 78,000 calls a
   --  token at one tile, each paying the product's checks and its row
   --  copies, and two tiles halved that for 13.43 -> 13.48 tok/s undrafted
   --  (three alternated pairs; drafted and a 2,425-token prompt level).
   --  Four tiles left the last workers short and measured 13.37.
   Chunk_Grain : constant Element_Count :=
     2 * Model_Runner.Quantization.Integers.Row_Tile;

   --  The grain a job is cut at: the tile for the integer kernels, whose
   --  rows are summed a tile together, and finer for the floating-point
   --  path, which sums every row alone -- so a small product there is cut
   --  into enough runs for its whole team rather than into a tile apiece.
   --  A mixture's router is a hundred and twenty-eight binary32 rows a
   --  layer: four tiles, so four of eight cores, and 2.5 ms of a 37 ms
   --  token where its fifty megabytes are one at the memory's rate.
   function Grain_Of (Work : Job) return Element_Count
   is (if Work.Values /= null or else Work.Work /= null
         or else Work.Rows_Two > 0
       then Chunk_Grain
       else Element_Count'Max
              (1,
               Element_Count'Min
                 (Chunk_Grain,
                  Work.Rows
                  / Element_Count'Max (1, 4 * Element_Count (Work.Team)))));

   --  Below this much arithmetic a job is done by the task that submits it
   --  rather than shared out.
   --
   --  A generated token's small work -- two normalizations, two residual
   --  joins and the gated middle of the feed-forward -- is one position
   --  each, a few thousand elements, against a wake and a settle. Five of
   --  those a layer, twenty-two layers, is a hundred and ten jobs a token
   --  whose arithmetic is a fraction of what posting them costs. Measured
   --  rather than reasoned: see `### The jobs that were not worth waking
   --  anyone for` in the README.
   --
   --  IT WAS A MILLION AND IT IS A THIRTY-SECOND OF THAT, because what a
   --  wake costs was measured rather than assumed. A worker that finds its
   --  job by spinning sees the ticket 0.7 microseconds after it is raised
   --  -- timed inside the worker, against the stamp the poster left -- and
   --  the barrier at the other end is about a microsecond more. The old
   --  bound was written when a wake went through a protected entry and
   --  cost tens of microseconds, and it kept a token's attention on the
   --  submitting task while four workers watched.
   --
   --  What the bound admits is a generated token's attention -- heads
   --  times positions times the head, which passes this at a context of
   --  sixteen -- and its gated middle, which is an exponential and a
   --  multiply over the wide half of the feed-forward. Swept on the four
   --  and eight-bit models at a million, 65,536, 32,768, 8,192 and 2,048,
   --  and this is where it stops paying: the two smaller bounds admit the
   --  residual joins as well and measure no better, and the two larger
   --  ones leave the gated middle here and measure worse.
   Inline_Floor : constant Element_Count := 32_768;

   procedure Partition
     (Rows    : Element_Count;
      Workers : Share_Count;
      Index   : Share_Count;
      First   : out Element_Count;
      Last    : out Element_Count;
      Grain   : Element_Count := 1)
   is
      --  Rows counted in whole grains, the last of them short where the
      --  matrix does not end on one.
      --
      --  A product is computed a tile of rows at a time and a tile of an odd
      --  size takes a different kernel from a full one, which sums the same
      --  products in a different order. Cutting the rows without regard to
      --  the tile put a short tile at the end of every share, so a row's
      --  answer depended on how many shares there were: the same model, the
      --  same prompt and the same seed generated different text at
      --  --threads 4 than at 3 or 7, from the forty-third token, and the
      --  claim beside this that a result is bit-identical whatever the
      --  worker count was false for a batched prompt.
      --
      --  So a boundary falls on a grain. Every share but the last holds a
      --  whole number of tiles, the tile grid is anchored at row zero
      --  wherever the share boundaries land, and the only short tile in a
      --  product is the one the matrix's own row count leaves -- which is
      --  the same short tile the serial path has.
      Units : constant Element_Count :=
        (if Grain <= 1 then Rows else (Rows + Grain - 1) / Grain);

      Share : constant Element_Count := Units / Element_Count (Workers);
      Extra : constant Element_Count := Units mod Element_Count (Workers);
      Position : constant Element_Count := Element_Count (Index) - 1;

      Step : constant Element_Count :=
        (if Grain <= 1 then 1 else Grain);
   begin
      --  An empty range is reported as Last < First. It is produced without
      --  ever computing First + Share - 1 for Share = 0, which would underflow
      --  the unsigned element count.
      First := 1;
      Last := 0;

      --  A worker numbered past the end of the team has nothing to do.
      --  That used to be impossible, because every job was cut into one
      --  share for every worker there was; a job that asks for fewer makes
      --  it ordinary, and without this the arithmetic below would hand such
      --  a worker a range past the last row rather than an empty one.
      if Rows = 0 or else Index > Workers then
         return;
      end if;

      --  The first Extra workers take one row more than the rest. The ranges
      --  are contiguous and depend only on the indices, so the same worker
      --  count always produces the same split.
      if Position < Extra then
         First := Position * (Share + 1) * Step;
         Last := First + (Share + 1) * Step - 1;
      elsif Share > 0 then
         First :=
           (Extra * (Share + 1) + (Position - Extra) * Share) * Step;
         Last := First + Share * Step - 1;
      end if;

      --  The grain the matrix's own row count leaves short.
      if Last > Rows - 1 then
         Last := Rows - 1;
      end if;
   end Partition;

   -----------------
   -- Coordinator --
   -----------------

   protected body Coordinator is

      procedure Post (Item : Job; Accepted : out Boolean) is
         pragma Unreferenced (Item);
      begin
         if Closing then
            --  Work submitted while closing is rejected, never queued.
            Accepted := False;
            return;
         end if;

         Generation := Interfaces."+" (Generation, 1);
         Accepted := True;
      end Post;

      procedure Report (Stamp : Interfaces.Unsigned_32) is
         use type Interfaces.Unsigned_32;
      begin
         --  The latest report wins and an older one is ignored, which is
         --  what makes a report that arrives after its submitter has
         --  already gone on harmless: it cannot open the barrier for the
         --  job after the one it belongs to. Later is ahead within half
         --  the counter's round, past the wrap as before it.
         if Stamp - Reported in 1 .. 16#8000_0000# then
            Reported := Stamp;
         end if;
      end Report;

      entry Await when Closing or else Interfaces."<" (Interfaces."-" (Reported, Generation), 16#8000_0000#) is
      begin
         null;
      end Await;

      procedure Shut_Down is
      begin
         Closing := True;
      end Shut_Down;

      function Accepting return Boolean is (not Closing);

   end Coordinator;

   ------------
   -- Worker --
   ------------

   --  Give back the pool's quantization buffers.
   procedure Free_Packed (Item : in out Pool) is
      procedure Release is new Ada.Unchecked_Deallocation
        (Model_Runner.Quantization.Integers.Signed_Array,
         Signed_Array_Access);
      procedure Release is new Ada.Unchecked_Deallocation
        (Model_Runner.Quantization.Integers.Sum_Array, Sum_Array_Access);
   begin
      Release (Item.Values);
      Release (Item.Totals);
      Release (Item.Halves);
      T.Free (Item.Scales);
   end Free_Packed;

   --  Quantize a job's activations into the pool's own buffers.
   --
   --  Once per matrix product, by the task that submits it, before the
   --  workers are told there is one -- not once per share. Quantizing per
   --  share would be a copy of the vector for every worker and the same
   --  answer, since this is a pure function of its input; doing it here is
   --  also what keeps a result independent of the worker count, of the batch
   --  width and of whether a pool exists at all.
   --
   --  Answers False when the arithmetic was not asked for, when the format
   --  has no integer kernel, when the width is not a whole number of blocks,
   --  or when the vector holds a value that has no nearest byte. The job
   --  then carries no quantized activations and every share runs the
   --  floating-point path.
   --  A share of the packing, for the dispatch below.
   --
   --  Ok is set by every share and only ever to False, so the shares race
   --  to write the same value and a caller reading it after they are all
   --  collected sees True only where none of them refused.
   type Packing_Share is limited new Task_Item with record
      Vectors : Model_Runner.Tensors.Real_Array_Access;
      Count   : Element_Count;
      Columns : Element_Count;
      Values  : Signed_Array_Access;
      Scales  : Model_Runner.Tensors.Real_Array_Access;
      Totals  : Sum_Array_Access;
      Halves  : Sum_Array_Access;

      --  Whether the run is cut into super-blocks rather than blocks. When
      --  it is, From and To below count super-blocks, because a super-block
      --  is quantized whole or not at all.
      Super   : Boolean;
      Reference_Rounding : Boolean;
      Half_Scales : Boolean;
      Ok      : Boolean;
   end record;

   overriding procedure Run
     (Share : in out Packing_Share;
      From  : Element_Count;
      To    : Element_Count);

   --  Blocks to a super-block, which is what a share counts in when the
   --  format asks for them.
   Deep_Blocks : constant Element_Count :=
     Model_Runner.Quantization.Integers.Activation_Super
     / Model_Runner.Quantization.Integers.Activation_Block;

   overriding procedure Run
     (Share : in out Packing_Share;
      From  : Element_Count;
      To    : Element_Count)
   is
      Done : Boolean;
   begin
      if From > To then
         return;
      end if;

      Model_Runner.Quantization.Integers.Quantize_Blocks
        (Vectors => Share.Vectors.all,
         Count   => Share.Count,
         Columns => Share.Columns,
         First   =>
           (if Share.Super then From * Deep_Blocks else From),
         Last    =>
           (if Share.Super
            then To * Deep_Blocks + Deep_Blocks - 1
            else To),
         Values  => Share.Values.all,
         Scales  => Share.Scales.all,
         Totals  => Share.Totals.all,
         Halves  => Share.Halves.all,
         Ok      => Done,
         Super   => Share.Super,
         Reference_Rounding => Share.Reference_Rounding,
         Half_Scales => Share.Half_Scales);

      if not Done then
         Share.Ok := False;
      end if;
   end Run;

   function Prepare_Packed
     (Item   : in out Pool;
      Weight : T.View;
      Vector : T.Real_Array_Access;
      Count  : Element_Count;
      Roles  : Role_Set) return Boolean
   is
      package QI renames Model_Runner.Quantization.Integers;

      Columns  : constant Element_Count := Weight.Columns;
      Elements : constant Element_Count := Count * Columns;
      Blocks   : constant Element_Count :=
        (if Columns = 0 then 0 else Elements / QI.Activation_Block);
      Ok       : Boolean;

   begin
      if not Roles (Weight.Role)
        or else Vector = null
        or else Count = 0
        or else not QI.Packs_Vectors
                     (Weight.Format, Count, Weight.Interleaved, Weight.Reference_Activations)
        or else not QI.Is_Packable (Columns)
        or else Vector.all'Length < Elements
      then
         return False;
      end if;

      if Item.Values = null or else Item.Values.all'Length < Elements then
         Free_Packed (Item);
         Item.Values := new QI.Signed_Array (0 .. Elements - 1);
         Item.Totals := new QI.Sum_Array (0 .. Blocks - 1);
         Item.Halves :=
           new QI.Sum_Array
             (0 .. Blocks * (QI.Activation_Block / QI.Activation_Half) - 1);
         T.Allocate (Blocks, Item.Scales);
      end if;

      if Item.Values = null or else Item.Scales = null
        or else Item.Totals = null or else Item.Halves = null
      then
         return False;
      end if;

      --  Shared where there is enough of it to be worth a dispatch.
      --
      --  This runs before the workers are woken and cannot be folded into
      --  the product's own shares: that job is cut by rows of the weight
      --  matrix and every worker needs all of the activation, so none of
      --  them can start until the whole of it is packed. Profiled by
      --  thread on a 1419-token prompt it is one and a half per cent of
      --  the program's samples and all of them on one thread of eight,
      --  which is about nine per cent of the clock.
      --
      --  So it is a dispatch of its own, before the product's. A block is
      --  independent of every other -- its own scale, its own bytes, its
      --  own total -- so the split is exact and no digest moves.
      --
      --  The bound is what stops this costing more than it saves. A wake
      --  and a barrier are not free, and a run of a few blocks is packed
      --  faster than a pool can be told about it; a generated token is one
      --  vector and is the case that bound is really keeping out.
      declare
         Blocks : constant Element_Count :=
           QI.Packed_Blocks (Count, Columns);

         Super : constant Boolean :=
           QI.Supers_Vectors (Weight.Format)
           and then Columns mod QI.Activation_Super = 0;

         --  Shares of super-blocks where the format asks for them, so that
         --  no share begins or ends inside one.
         Cuts : constant Element_Count :=
           (if Super then Blocks / Deep_Blocks else Blocks);

         Least : constant Element_Count := 256;

         Share : aliased Packing_Share :=
           (Vectors => Vector,
            Count   => Count,
            Columns => Columns,
            Values  => Item.Values,
            Scales  => Item.Scales,
            Totals  => Item.Totals,
            Halves  => Item.Halves,
            Super   => Super,
            Reference_Rounding => Weight.Reference_Activations,
            Half_Scales => Weight.Reference_Activations
              and then Weight.Format in Model_Runner.GGUF.Type_Q8_0 | Model_Runner.GGUF.Type_Q5_0
                | Model_Runner.GGUF.Type_IQ4_NL | Model_Runner.GGUF.Type_Q2_0,
            Ok      => True);

         Sent : E.Error_Info;
      begin
         if Blocks >= Least then
            Dispatch_Shares
              (Item   => Item'Unchecked_Access,
               Items  => Cuts,
               Work   => Share'Unchecked_Access,
               Status => Sent);

            if E.Is_Error (Sent) then
               return False;
            end if;

            return Share.Ok;
         end if;

         QI.Quantize_Vectors
           (Vectors => Vector.all,
            Count   => Count,
            Columns => Columns,
            Values  => Item.Values.all,
            Scales  => Item.Scales.all,
            Totals  => Item.Totals.all,
            Halves  => Item.Halves.all,
            Ok      => Ok,
            Super   => Super,
            Reference_Rounding => Weight.Reference_Activations,
            Half_Scales => Weight.Reference_Activations
              and then Weight.Format in Model_Runner.GGUF.Type_Q8_0 | Model_Runner.GGUF.Type_Q5_0
                | Model_Runner.GGUF.Type_IQ4_NL | Model_Runner.GGUF.Type_Q2_0);
      end;

      return Ok;
   end Prepare_Packed;

   --  One product on the calling task, by whichever arithmetic is in force.
   --
   --  The serial path has no pool to keep buffers on, so it quantizes into
   --  buffers of its own and gives them back. That is one pass over the
   --  activation and one allocation per product, against a pass over every
   --  row of the weights -- and the alternative was worse than the cost:
   --  this path used to run the floating-point arithmetic whatever the run
   --  had asked for, silently, so a single-threaded run got none of what it
   --  asked for and a sweep that compared through it compared nothing.
   procedure Serially
     (Weight : T.View;
      Vector : T.Real_Array_Access;
      Count  : Element_Count;
      Target : T.Real_Array_Access;
      Roles  : Role_Set)
   is
      package QI renames Model_Runner.Quantization.Integers;

      procedure Release is new Ada.Unchecked_Deallocation
        (QI.Signed_Array, Signed_Array_Access);
      procedure Release is new Ada.Unchecked_Deallocation
        (QI.Sum_Array, Sum_Array_Access);

      Columns  : constant Element_Count := Weight.Columns;
      Elements : constant Element_Count := Count * Columns;

      Values  : Signed_Array_Access := null;
      Scales  : T.Real_Array_Access := null;
      Totals  : Sum_Array_Access := null;
      Halves  : Sum_Array_Access := null;
      Handled : Boolean := False;
      Ok      : Boolean := False;
   begin
      if Vector = null or else Target = null
        or else Weight.Rows = 0 or else Count = 0
      then
         return;
      end if;

      if Roles (Weight.Role)
        and then QI.Packs_Vectors
                   (Weight.Format, Count, Weight.Interleaved, Weight.Reference_Activations)
        and then QI.Is_Packable (Columns)
        and then Vector.all'Length >= Elements
      then
         declare
            Blocks : constant Element_Count :=
              Elements / QI.Activation_Block;
         begin
            Values := new QI.Signed_Array (0 .. Elements - 1);
            Totals := new QI.Sum_Array (0 .. Blocks - 1);
            Halves :=
              new QI.Sum_Array
                (0 .. Blocks * (QI.Activation_Block / QI.Activation_Half)
                      - 1);
            T.Allocate (Blocks, Scales);

            if Values /= null and then Totals /= null and then Scales /= null
              and then Halves /= null
            then
               QI.Quantize_Vectors
                 (Vector.all, Count, Columns, Values.all, Scales.all,
                  Totals.all, Halves.all, Ok,
                  Super =>
                    QI.Supers_Vectors (Weight.Format)
                    and then Columns mod QI.Activation_Super = 0,
                  Reference_Rounding => Weight.Reference_Activations,
            Half_Scales => Weight.Reference_Activations
              and then Weight.Format in Model_Runner.GGUF.Type_Q8_0 | Model_Runner.GGUF.Type_Q5_0
                | Model_Runner.GGUF.Type_IQ4_NL | Model_Runner.GGUF.Type_Q2_0);
            end if;

            if Ok then
               T.Mat_Mul_Range_Packed
                 (Weight, Values.all, Scales.all, Totals.all, Halves.all,
                  Count, Target.all, 0, Weight.Rows - 1, Handled);
            end if;
         end;

         Release (Values);
         Release (Totals);
         Release (Halves);
         T.Free (Scales);
      end if;

      Count_Share (Weight.Format, Handled);

      --  A float weight of a role computed inexactly, as Take_Share runs
      --  it: the serial answer is the pool's, bit for bit.
      if not Handled and then Roles (Weight.Role) then
         T.Mat_Mul_Range_Float
           (Weight, Vector.all, Count, Target.all, 0, Weight.Rows - 1,
            Handled);
      end if;

      if not Handled then
         T.Mat_Mul_Range
           (Weight, Vector.all, Count, Target.all, 0, Weight.Rows - 1);
      end if;
   end Serially;

   ------------
   -- Divide --
   ------------

   overriding procedure Divide
     (Item  : in out Crew;
      Count : Element_Count;
      Over  : Model_Runner.Shares.Work_Access;
      Whole : out Boolean;
      Cost  : Element_Count := 0)
   is
      Sent : E.Error_Info;
   begin
      Dispatch_Shares (Item.Held, Count, Over, Sent, Cost);
      Whole := E.Is_Ok (Sent);
   end Divide;

   -------------
   -- Sharing --
   -------------

   function Sharing
     (Item : Pool_Reference) return Model_Runner.Shares.Team_Access is
   begin
      if Item = null then
         return null;
      end if;

      --  The pool is not opened here, deliberately. Opening rendezvouses
      --  with the workers, and a caller that asked for a team in the same
      --  declarative part that declares the pool would be waiting for tasks
      --  the language has not activated yet -- the hazard Open's own
      --  comment describes, and one this walked into the first time. What a
      --  team needs is the reference, which is the argument; nothing is
      --  started until a job is posted, where Dispatch_Shares opens the
      --  pool as it always did.
      Item.all.Divider.Held := Item;
      return Item.all.Divider'Unchecked_Access;
   end Sharing;

   ------------------------
   -- Dispatch_Shares --
   ------------------------

   function Capped (Item : Pool; Team : Share_Count) return Share_Count is
     (if Item.Cap > 0 and then Natural (Team) > Item.Cap then Share_Count (Item.Cap) else Team);

   procedure Hold_To_Cores (Item : Pool_Reference; Held : Boolean) is
   begin
      if Item = null then
         return;
      end if;
      if Item.Physical = 0 then
         Item.Physical := Model_Runner.Platform.Affinity.Physical_Cores;
      end if;
      --  Free, a pool larger than the cores and one more is held to that:
      --  a share beyond it only shares a core, and every spinning thread
      --  past the hardware's left the jobs waiting on whichever was put
      --  off the processor (Inkling, 16 threads on 16 hardware threads:
      --  2.4 tok/s generated against 10.2 on 9).
      if not Held then
         Item.Cap :=
           (if Item.Physical >= 1 and then Item.Physical + 1 <= Natural (Item.Workers)
            then Item.Physical + 1 else 0);
         Item.Waking.Bench := Chunk_Counter (Item.Cap);
         return;
      end if;
      Item.Cap :=
        (if Item.Physical in 1 .. Natural (Item.Workers) then Item.Physical else 0);
      --  Shares are numbered from zero and the submitting task takes the
      --  last, so workers Cap and past it are on no bounded job.
      Item.Waking.Bench := Chunk_Counter (Item.Cap);
   end Hold_To_Cores;

   procedure Dispatch_Shares
     (Item   : Pool_Reference;
      Items  : Element_Count;
      Work   : Task_Item_Access;
      Status : out E.Error_Info;
      Cost   : Element_Count := 0;
      Alongside : Concurrent_Work := null; Team_Size : Natural := 0;
      Grain : Element_Count := 0)
   is
      Placement : Model_Runner.Platform.Affinity.Binding;
      Job_Of : Job;
      Taken  : Boolean;
      Failed : Boolean;
      Mine   : Boolean := False;
      Side : E.Error_Info := E.Success;
   begin
      Status := E.Success;

      if Work = null or else Items = 0 then
         if Alongside /= null then
            Alongside (Status);
         end if;
         return;
      end if;

      --  No pool, or one worker: the calling task does the whole of it,
      --  which is what the serial matrix path does beside this.
      --
      --  And a job too small to be worth waking anyone for, which is the
      --  same answer by the same code: every item of these jobs is
      --  independent of every other, so one task running the whole range
      --  computes what the shares would have computed, element for element.
      if Item = null
        or else (Cost /= 0 and then Cost < Inline_Floor)
      then
         if Alongside /= null then
            Alongside (Side);
         end if;
         Work.all.Run (0, Items - 1);
         Status := Side;
         return;
      end if;

      Open (Item.all);
      if not Is_Open (Item.all) then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;

      Model_Runner.Platform.Affinity.Pin (Placement, Item.all.Cores (0));

      Job_Of :=
        (Weight => <>,
         Count  => 1,
         Vector => null,
         Target => null,
         Rows   => Items,

         --  As many shares as the last matrix product was cut into, and
         --  not the whole pool.
         --
         --  A generated token's products take Vector_Team shares, so the
         --  workers past that team are never on one and their spin runs
         --  out: they are asleep on their gates for the whole of a
         --  generation. A job cut into more shares than that has to wake
         --  them, and a suspension object costs what the spin was built to
         --  avoid -- the barrier of a token's attention measured 6.9
         --  microseconds against 1.0 once this stopped asking for them,
         --  which is the whole of why sharing that work out was a wash
         --  before and is a gain now.
         --
         --  ASKING FOR THE VECTOR TEAM ALWAYS WAS WRONG AND THE PROMPT SAID
         --  SO. A batched product takes the whole pool and the activation
         --  it packs is a share of real work rather than a wake: cutting
         --  that packing into five shares where eight were awake cost the
         --  1419-token prompt nine per cent, 4.58 s against 5.03, every
         --  round of three alternated. So this follows the products instead
         --  of naming a constant, which is the same question asked of the
         --  thing that actually answers it -- which workers are awake.
         Team   => Capped
                     (Item.all,
                      (if Team_Size > 0 then Share_Count (Natural'Min (Team_Size, Natural (Item.Workers) + 1))
                       else Item.Latest)),
         Values => null,
         Scales => null,
         Totals => null,
         Work   => Work,
         Work_Grain => Grain,
         others => <>);

      if Team_Size > 0 then
         Item.Latest := Job_Of.Team;
      end if;

      Item.Control.Post (Job_Of, Taken);
      if not Taken then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;

      Announce
        (Item.Waking'Unchecked_Access, Job_Of,
         Natural (Share_Count'Min (Share_Count (Item.Workers),
                                  Job_Of.Team - 1)));

      --  The submitting task takes the last share rather than waiting, for
      --  the reason written out above Mat_Vec.
      declare
         First, Last : Element_Count;
      begin
         if Alongside /= null then
            Alongside (Side);
         end if;
         if Grain > 0 then
            Take_Work_Chunks (Item.Waking'Unchecked_Access, Job_Of);
         else
            Partition (Items, Job_Of.Team, Job_Of.Team, First, Last);
            if First <= Last then
               Work.all.Run (First, Last);
            end if;
         end if;
      exception
         when others =>
            Mine := True;
      end;

      --  Spin for the shares to report, and only ask the coordinator when
      --  the spin gave up: a job that finishes while this is still spinning
      --  costs no protected action at all, and one that does not is waited
      --  for exactly as it used to be.
      Settle (Item.Waking'Unchecked_Access);
      if Item.Waking.Left /= 0 then
         Item.Control.Await;
      end if;

      Failed := Item.Waking.Failed /= 0;

      if Failed or else Mine then
         Status := E.Make (E.Backend_Worker_Failed);
      else
         Status := Side;
      end if;
   end Dispatch_Shares;

   --  One share of a job, by whichever arithmetic the job carries.
   --
   --  The integer path is asked first and may refuse -- a format without an
   --  integer kernel, a width that is not a whole number of blocks -- and a
   --  refusal is a share nobody has computed, so the floating-point path
   --  runs it instead. Refusing is all or nothing over the range, so no row
   --  is computed twice and none is left at zero.
   procedure Take_Share
     (Work : Job; First : Element_Count; Last : Element_Count)
   is
      Handled : Boolean := False;
   begin
      if First > Last then
         return;
      end if;

      --  Work that is not a matrix product, and nothing else if so.
      if Work.Work /= null then
         Work.Work.all.Run (First, Last);
         return;
      end if;

      if Work.Vector = null or else Work.Target = null then
         return;
      end if;

      if Work.Values /= null
        and then Work.Scales /= null
        and then Work.Totals /= null
        and then Work.Halves /= null
      then
         T.Mat_Mul_Range_Packed
           (Work.Weight, Work.Values.all, Work.Scales.all, Work.Totals.all,
            Work.Halves.all, Work.Count, Work.Target.all, First, Last,
            Handled);
      end if;

      Count_Share (Work.Weight.Format, Handled);

      if not Handled
        and then Work.Roles (Work.Weight.Role)
      then
         T.Mat_Mul_Range_Float
           (Work.Weight, Work.Vector.all, Work.Count, Work.Target.all,
            First, Last, Handled);
      end if;

      if not Handled then
         T.Mat_Mul_Range
           (Work.Weight, Work.Vector.all, Work.Count,
            Work.Target.all, First, Last);
      end if;
   end Take_Share;

   -----------------
   -- Take_Chunks --
   -----------------

   ----------------------
   -- Take_Work_Chunks --
   ----------------------

   --  Numbered as Take_Chunks numbers its tiles: each share walks a
   --  stretch of its own first and then takes whatever is left.
   procedure Take_Work_Chunks (Waking : Wake_Access; Work : Job) is
      Step  : constant Element_Count := Element_Count'Max (1, Work.Work_Grain);
      Tiles : constant Element_Count := (Work.Rows + Step - 1) / Step;
      Runs  : constant Element_Count := Element_Count'Max (1, Element_Count (Work.Team));
      Per   : constant Element_Count := (Tiles + Runs - 1) / Runs;
      Whole : constant Element_Count := Runs * Per;
   begin
      if Waking = null or else Work.Work = null or else Work.Rows = 0 then
         return;
      end if;
      loop
         declare
            Mine : constant Chunk_Counter := Chunks.Atomic_Fetch_And_Add (Waking.Chunk, 1);
         begin
            exit when Mine < 0 or else Element_Count (Mine) >= Whole;
            declare
               Tile : constant Element_Count :=
                 (Element_Count (Mine) mod Runs) * Per + Element_Count (Mine) / Runs;
            begin
               if Tile < Tiles then
                  Work.Work.all.Run
                    (Tile * Step, Element_Count'Min (Work.Rows, (Tile + 1) * Step) - 1);
               end if;
            end;
         end;
      end loop;
   end Take_Work_Chunks;

   procedure Take_Chunks
     (Waking : Wake_Access;
      Work   : Job;
      Grain  : Element_Count)
   is
      Step   : constant Element_Count :=
        (if Grain <= 1 then 1 else Grain);

      --  Tiles a part holds, each part beginning at a tile of its own so
      --  that no chunk crosses from one matrix into the next. That is what
      --  makes a grouped job the same arithmetic as the products run one at
      --  a time: a part's rows are cut where they would have been cut
      --  alone.
      One   : constant Element_Count := (Work.Rows + Step - 1) / Step;
      Two   : constant Element_Count := (Work.Rows_Two + Step - 1) / Step;
      Three : constant Element_Count := (Work.Rows_Three + Step - 1) / Step;

      Tiles : constant Element_Count := One + Two + Three;

      --  A run of tiles a share, taken in an order that keeps each share
      --  walking its own stretch of the job.
      --
      --  The counter hands out tile numbers in order, so the first workers
      --  to arrive all start at the front of the job and walk it a tile
      --  apart. That is one narrow stream of reads for the memory to serve.
      --  Numbered as below, worker w takes counter values w, w + Runs,
      --  w + 2 Runs, which are tiles Per w, Per w + 1, Per w + 2 -- so each
      --  worker walks a contiguous stretch of its own and the memory sees
      --  as many streams as there are workers, while the counter still
      --  balances: a worker that finishes its stretch takes whatever is
      --  left wherever it is.
      --
      --  Nothing about a value changes. A chunk computes the same rows from
      --  the same weights whenever it is taken, and no chunk is taken
      --  twice.
      Runs  : constant Element_Count :=
        Element_Count'Max (1, Element_Count (Work.Team));
      Per   : constant Element_Count := (Tiles + Runs - 1) / Runs;
      Whole : constant Element_Count := Runs * Per;
   begin
      if Waking = null or else Work.Rows = 0
        or else Work.Vector = null or else Work.Target = null
      then
         return;
      end if;

      loop
         declare
            Mine : constant Chunk_Counter :=
              Chunks.Atomic_Fetch_And_Add (Waking.Chunk, 1);
         begin
            exit when Mine < 0
              or else Element_Count (Mine) >= Whole;

            declare
               Tile : constant Element_Count :=
                 (Element_Count (Mine) mod Runs) * Per
                 + Element_Count (Mine) / Runs;

               --  Which part this tile belongs to, and the tile's place
               --  inside it.
               Part  : Job := Work;
               Local : Element_Count;
            begin
               if Tile < One then
                  Local := Tile;
               elsif Tile < One + Two then
                  Local := Tile - One;
                  Part.Weight := Work.Weight_Two;
                  Part.Target := Work.Target_Two;
                  Part.Rows := Work.Rows_Two;
               else
                  Local := Tile - One - Two;
                  Part.Weight := Work.Weight_Three;
                  Part.Target := Work.Target_Three;
                  Part.Rows := Work.Rows_Three;
               end if;

               --  A number the rounding invented: the runs cover a little
               --  more than the job where the tiles do not divide evenly,
               --  and what lies past the end belongs to nobody.
               if Tile < Tiles then
                  declare
                     First : constant Element_Count := Local * Step;
                     Last  : constant Element_Count :=
                       Element_Count'Min (First + Step - 1, Part.Rows - 1);
                  begin
                     Take_Share (Part, First, Last);
                  end;
               end if;
            end;
         end;
      end loop;
   end Take_Chunks;

   task body Worker is
      Placement : Model_Runner.Platform.Affinity.Binding;
      Processor : Integer := -1;
      Position : Worker_Count := 1;
      Control  : Coordinator_Access := null;
      Waking   : Wake_Access := null;
      Current  : Job;
      Closing  : Boolean := False;
      Failed   : Boolean;

      --  The ticket this worker last saw a job under, so the spin below
      --  knows what a new one looks like.
      Mine     : AC.Atomic_Unsigned := 0;
   begin
      --  A pool can be created and then never used -- a command that fails
      --  while loading the model, for instance. The terminate alternative lets
      --  such a worker end with its master instead of waiting for a Start that
      --  will never come, which would hang the frame that declared the pool.
      select
         accept Start
           (Index  : Worker_Count;
            Owner  : Coordinator_Access;
            Waking : Wake_Access;
            Processor : Integer)
         do
            Position := Index;
            Control := Owner;
            Worker.Waking := Waking;
            Worker.Processor := Processor;
         end Start;
      or
         terminate;
      end select;
      Model_Runner.Platform.Affinity.Pin (Placement, Processor);

      loop
         --  Wait for the next job without a lock. Watch spins on the
         --  ticket and, only when nothing comes, sleeps on this worker's
         --  own gate -- so a pool that is busy never enters the runtime at
         --  all and one that is idle still stops burning a core.
         Watch (Waking, Position, Mine, Closing);

         Closing := Waking.Shut /= 0;
         exit when Closing;

         --  Nothing new: the spin timed out and the sleep was woken by
         --  something else. Ask again.
         declare
            Posted : constant AC.Atomic_Unsigned := Waking.Ticket;
            Crew   : Chunk_Counter;
            Before, After, For_Job : AC.Atomic_Unsigned;
         begin
            if Posted = Mine then
               goto Continue;
            end if;

            Mine := Posted;
            Waking.Seen (Position) := Mine;

            --  The job's team and work, and then the ticket again: read
            --  apart, a worker held up between them read the next job's
            --  team under this one's ticket, took the next job twice and
            --  counted it off twice. A ticket moved on means this one was
            --  done without this worker -- it was on no team that waited.
            Before := Waking.Writing;
            Crew := Waking.Crew;
            Current := Waking.Held;
            For_Job := Waking.Held_For;
            --  The plain reads above ordered before the second read of the
            --  count: the language orders atomic reads among themselves and
            --  nothing else, so Held could be read after it.
            Acquire_Fence (Acquire_Order);
            After := Waking.Writing;
            if Before /= After
              or else Interfaces."/=" (Interfaces."and" (Interfaces.Unsigned_32 (Before), 1), 0)
              or else For_Job /= Posted
            then
               goto Continue;
            end if;

            --  Not on this job's team: it is taken, and there is nothing to
            --  report for it.
            if Share_Count (Position) >= Share_Count (Crew) then
               goto Continue;
            end if;
         end;

         Failed := False;

         begin
            declare
               First, Last : Element_Count;
            begin
               if Current.Work = null then
                  Take_Chunks
                    (Waking, Current,
                     Grain_Of (Current));
               elsif Current.Work_Grain > 0 then
                  Take_Work_Chunks (Waking, Current);
               else
                  Partition
                    (Current.Rows, Current.Team, Position, First, Last,
                     Grain => 1);

                  Take_Share (Current, First, Last);
               end if;
            end;
         exception
            --  A worker failure is reported to the submitting task rather
            --  than killing the task, so the pool stays usable and the
            --  submitter learns about it.
            when others =>
               Failed := True;
         end;

         if Failed then
            Waking.Failed := 1;
         end if;

         --  The share is reported by taking one off the count, which is
         --  what the submitting task is spinning on. Only the worker whose
         --  share was the last says so through the coordinator, and only so
         --  that a submitter which gave up spinning and slept is woken:
         --  one protected action for a whole job rather than two for every
         --  share of it.
         if AC.Decrement (Waking.Left) then
            Control.Report (Interfaces.Unsigned_32 (Mine));
         end if;

         <<Continue>>
      end loop;
   exception
      when others =>
         --  So that a task dying here does not leave a submitting task
         --  spinning its whole budget against a count that will never
         --  reach zero.
         if Waking /= null then
            Waking.Failed := 1;
            if AC.Decrement (Waking.Left) then
               Control.Report (Interfaces.Unsigned_32 (Waking.Ticket));
            end if;
         end if;
   end Worker;

   ----------
   -- Open --
   ----------

   procedure Open (Item : in out Pool) is
   begin
      if Item.State /= Fresh then
         return;
      end if;

      Item.Cores := Model_Runner.Platform.Affinity.Choose (Item.Workers + 1);
      for Index in 1 .. Item.Workers loop
         Item.Team (Index).Start
           (Index, Item.Control'Unchecked_Access,
            Item.Waking'Unchecked_Access, Item.Cores (Index));
      end loop;
      Item.State := Opened;
   end Open;

   --------------
   -- Finalize --
   --------------

   overriding procedure Finalize (Item : in out Pool) is
   begin
      Close (Item);
   end Finalize;

   -------------------
   -- Worker_Total --
   -------------------

   function Worker_Total (Item : Pool) return Worker_Count is (Item.Workers);

   -------------
   -- Is_Open --
   -------------

   function Is_Open (Item : Pool) return Boolean
   is (Item.State = Opened and then Item.Control.Accepting);

   -----------
   -- Close --
   -----------

   -----------
   -- Rouse --
   -----------

   procedure Rouse (Item : in out Pool) is
   begin
      Item.Waking.Hold := 1;

      --  And up, whoever is asleep: a worker woken with no job looks
      --  again, and now spins.
      for Index in 1 .. Item.Workers loop
         if Item.Waking.Sleeping (Index) /= 0 then
            Ada.Synchronous_Task_Control.Set_True (Item.Waking.Gate (Index));
         end if;
      end loop;
   end Rouse;

   ----------
   -- Rest --
   ----------

   procedure Rest (Item : in out Pool) is
   begin
      Item.Waking.Hold := 0;
   end Rest;

   -----------------
   -- Expect_Work --
   -----------------

   procedure Expect_Work (Item : in out Pool) is
   begin
      Item.Waking.Busy := Item.Waking.Busy + 1;
   end Expect_Work;

   -----------------
   -- Expect_None --
   -----------------

   procedure Expect_None (Item : in out Pool) is
   begin
      if Item.Waking.Busy > 0 then
         Item.Waking.Busy := Item.Waking.Busy - 1;
      end if;
   end Expect_None;

   ---------------------
   -- Pause_Expecting --
   ---------------------

   procedure Pause_Expecting (Item : in out Pool; Held : out Natural) is
   begin
      Held := Natural (Item.Waking.Busy);
      Item.Waking.Busy := 0;
   end Pause_Expecting;

   ---------------
   -- Expecting --
   ---------------

   function Expecting (Item : Pool) return Natural is (Natural (Item.Waking.Busy));

   ----------------------
   -- Resume_Expecting --
   ----------------------

   procedure Resume_Expecting (Item : in out Pool; Held : Natural) is
   begin
      Item.Waking.Busy := Item.Waking.Busy + Chunk_Counter (Held);
   end Resume_Expecting;

   procedure Close (Item : in out Pool) is
   begin
      --  Close is also called by controlled finalization.  A caller that
      --  closed explicitly has already joined and finalized these task
      --  objects; asking 'Terminated of them again is not a second join.
      if Item.State = Closed then
         Free_Packed (Item);
         return;
      end if;

      if Item.State = Fresh then
         Free_Packed (Item);
         Item.State := Closed;
         return;
      end if;

      --  Closing may be entered again if a cleanup exception interrupted an
      --  earlier attempt.  It never means that the worker storage is safe to
      --  free; only the completed join below establishes Closed.
      Item.State := Closing;

      Item.Waking.Hold := 0;
      Item.Control.Shut_Down;

      --  Say so where a worker will see it without a lock, and then open
      --  every gate: a worker asleep on one is waiting for a job that will
      --  never come, and the flag is what tells it so when it wakes.
      Item.Waking.Shut := 1;

      --  Publish a new ticket as well as opening the sleeping workers'
      --  gates.  A worker may be between its last gate wake and the next
      --  Watch call; without a changed ticket it can consume the gate's
      --  one wake while leaving that call still looking at an old, idle
      --  generation.  The shutdown ticket makes every spin and every
      --  pre-sleep recheck observe a change and return to the loop, where
      --  Shut ends the task.
      AC.Increment (Item.Waking.Ticket);
      for Index in 1 .. Item.Workers loop
         Ada.Synchronous_Task_Control.Set_True (Item.Waking.Gate (Index));
      end loop;
      Model_Runner.Race_Points.Here
        (Model_Runner.Race_Points.CPU_Shutdown_Published);

      --  Most pools live in a declaring frame, whose master waits for the
      --  worker tasks.  An embedded inference session owns its pool through
      --  an access value, however, so Close must also be a join point before
      --  that storage can be reclaimed or reused by another pool.
      for Index in 1 .. Item.Workers loop
         while not Item.Team (Index)'Terminated loop
            delay 0.0;
         end loop;
      end loop;
      Free_Packed (Item);
      Item.State := Closed;
   end Close;

   --------------
   -- Mat_Vec --
   --------------

   procedure Mat_Vec
     (Item   : in out Pool;
      Weight : T.View;
      Vector : T.Real_Array_Access;
      Target : T.Real_Array_Access;
      Status : out E.Error_Info;
      Roles   : Role_Set := Integer_Activation_Roles)
   is
      Placement : Model_Runner.Platform.Affinity.Binding;
      Work        : Job;
      Accepted    : Boolean;
      Failed      : Boolean;
      Mine_Failed : Boolean := False;
   begin
      Status := E.Success;

      --  Bind the workers on first use. Doing it here rather than during
      --  initialization is what keeps the rendezvous after task activation.
      Open (Item);

      if not Is_Open (Item) then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;

      Model_Runner.Platform.Affinity.Pin (Placement, Item.Cores (0));

      Work :=
        (Weight => Weight,
         Count  => 1,
         Vector => Vector,
         Target => Target,
         Rows   => Weight.Rows,
         Team   => Item.Workers + 1,
         Values => null,
         Scales => null,
         Totals => null,
         Work   => null,
         Roles  => Roles,
         others => <>);

      if Prepare_Packed (Item, Weight, Vector, 1, Roles) then
         Work.Values := Item.Values;
         Work.Scales := Item.Scales;
         Work.Totals := Item.Totals;
         Work.Halves := Item.Halves;

         --  And now, and only now, the smaller team.
         --
         --  The share count is asked after the arithmetic is known because
         --  the two cases want different answers and asking before gets one
         --  of them wrong. The byte path reads every weight once and
         --  multiplies it once, so it is the memory that answers and four
         --  shares saturate it; the floating-point path does four times the
         --  arithmetic on the same bytes and is not memory-bound at all --
         --  cutting its team measured twelve tokens at 1.806 s against
         --  1.365, a third slower, which is what said this test belongs
         --  here rather than above.
         Work.Team :=
           Share_Count'Min
             (Item.Workers + 1,
              --  Reference-arithmetic weights (Inkling's) take the whole
              --  team whatever their format: their Q8_0 rows on five
              --  shares cost a generated token 1% (10.19 to 10.32 tok/s).
              (if Model_Runner.Quantization.Integers.Decodes_Dearly (Weight.Format)
                 or else Weight.Reference_Activations
               then Quant_Team else Vector_Team));
      end if;

      if Weight.Reference_Activations and then Roles (T.Role_Output)
        and then T."=" (Weight.Role, T.Role_Output) and then Weight.Rows >= 32_768
      then
         Work.Team := Share_Count'Min (Item.Workers + 1, 7);
      end if;

      Work.Team := Capped (Item, Work.Team);
      Item.Latest := Work.Team;

      --  Exactly one job is outstanding at a time, so the queue is bounded by
      --  construction and there is nothing for a hostile input to grow.
      Item.Control.Post (Work, Accepted);
      if not Accepted then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;

      Announce
        (Item.Waking'Unchecked_Access, Work,
         Natural (Share_Count'Min (Share_Count (Item.Workers),
                                  Work.Team - 1)));

      --  The submitting task takes the last share rather than waiting for
      --  the workers to finish it. Waiting is what it used to do, and it
      --  cost a core: with one worker per core, the waiting task and the
      --  workers together are one more runnable task than there are cores,
      --  so the operating system takes a core away from a worker and the
      --  whole job waits for it. Pinned to one processor per core, eight
      --  workers measured 3.7x where seven measured 5.0x, which is that
      --  effect with nowhere to hide.
      begin
         Take_Chunks
           (Item.Waking'Unchecked_Access, Work,
            Grain_Of (Work));
      exception
         --  Reported the way a worker's failure is, after the workers are
         --  collected: leaving before they finish would free the vector and
         --  the target under them.
         --
         --  Nothing reaches this through this package. Mat_Mul_Range checks
         --  every shape it is given and returns rather than raising, so a
         --  malformed request does no work instead of failing, and this is a
         --  net for what nobody thought of rather than a path anything
         --  travels. Shares_Cannot_Raise in the tests holds those checks, and
         --  fails if one is removed, which is the warning that this handler
         --  has become reachable and now wants a test of its own.
         when others =>
            Mine_Failed := True;
      end;

      --  Spin for the shares to report, and only ask the coordinator when
      --  the spin gave up: a job that finishes while this is still spinning
      --  costs no protected action at all, and one that does not is waited
      --  for exactly as it used to be.
      Settle (Item.Waking'Unchecked_Access);
      if Item.Waking.Left /= 0 then
         Item.Control.Await;
      end if;

      Failed := Item.Waking.Failed /= 0;

      if Failed or else Mine_Failed then
         Status := E.Make (E.Backend_Worker_Failed);
         E.Add_Integer (Status, "workers", Long_Long_Integer (Item.Workers));
      end if;
   end Mat_Vec;

   -------------------
   -- Mat_Vec_Group --
   -------------------

   procedure Mat_Vec_Group
     (Item    : in out Pool;
      Weights : T.View_Group;
      Vector  : T.Real_Array_Access;
      Into    : T.Target_Group;
      Status  : out E.Error_Info;
      Roles   : Role_Set;
      Count   : Element_Count)
   is
      Placement : Model_Runner.Platform.Affinity.Binding;
      Work        : Job;
      Accepted    : Boolean;
      Failed      : Boolean;
      Mine_Failed : Boolean := False;
   begin
      Status := E.Success;

      Open (Item);

      if not Is_Open (Item) then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;

      Model_Runner.Platform.Affinity.Pin (Placement, Item.Cores (0));

      Work :=
        (Weight => Weights (Weights'First),
         Count  => Count,
         Vector => Vector,
         Target => Into (Into'First),
         Rows   => Weights (Weights'First).Rows,
         Team   => Item.Workers + 1,
         Values => null,
         Scales => null,
         Totals => null,
         Work   => null,
         Roles  => Roles,
         others => <>);

      if Weights'Length >= 2 then
         Work.Weight_Two := Weights (Weights'First + 1);
         Work.Target_Two := Into (Into'First + 1);
         Work.Rows_Two := Weights (Weights'First + 1).Rows;
      end if;

      if Weights'Length >= 3 then
         Work.Weight_Three := Weights (Weights'First + 2);
         Work.Target_Three := Into (Into'First + 2);
         Work.Rows_Three := Weights (Weights'First + 2).Rows;
      end if;

      if Prepare_Packed (Item, Work.Weight, Vector, Count, Roles) then
         Work.Values := Item.Values;
         Work.Scales := Item.Scales;
         Work.Totals := Item.Totals;
         Work.Halves := Item.Halves;

         --  The smaller team, as a single product asks for it and for the
         --  same reason: the byte path is answered by the memory -- and
         --  the whole team for a k-quant, for the same reason again. The
         --  group agrees on a format, so the first matrix speaks for it.
         --  A batch keeps the full team, just as Mat_Mul does.
         if Count = 1 then
            Work.Team :=
              Share_Count'Min
                (Item.Workers + 1,
                 (if Model_Runner.Quantization.Integers.Decodes_Dearly (Work.Weight.Format)
                  then Quant_Team else Vector_Team));
         end if;
      end if;

      Work.Team := Capped (Item, Work.Team);
      Item.Latest := Work.Team;
      Item.Control.Post (Work, Accepted);
      if not Accepted then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;

      Announce
        (Item.Waking'Unchecked_Access, Work,
         Natural (Share_Count'Min (Share_Count (Item.Workers),
                                  Work.Team - 1)));

      begin
         Take_Chunks
           (Item.Waking'Unchecked_Access, Work,
            Grain_Of (Work));
      exception
         when others =>
            Mine_Failed := True;
      end;

      --  Spin for the shares to report, and only ask the coordinator when
      --  the spin gave up: a job that finishes while this is still spinning
      --  costs no protected action at all, and one that does not is waited
      --  for exactly as it used to be.
      Settle (Item.Waking'Unchecked_Access);
      if Item.Waking.Left /= 0 then
         Item.Control.Await;
      end if;

      Failed := Item.Waking.Failed /= 0;

      if Failed or else Mine_Failed then
         Status := E.Make (E.Backend_Worker_Failed);
         E.Add_Integer (Status, "workers", Long_Long_Integer (Item.Workers));
      end if;
   end Mat_Vec_Group;

   -----------------
   -- Packs_Alike --
   -----------------

   --  Whether two weights read one packing of the same vector: the same
   --  format, or two whose kernels take the vector packed alike. A layer's
   --  query and key in Q4_K and its value in Q6_K -- a "_M" file -- were
   --  three jobs, the vector packed for each and the pool woken and
   --  settled three times, where they are one product of one vector.
   function Packs_Alike (Left, Right : T.View) return Boolean is
      package QI renames Model_Runner.Quantization.Integers;
      use type Model_Runner.GGUF.Tensor_Type;
   begin
      if Left.Reference_Activations /= Right.Reference_Activations then
         return False;
      end if;
      if Left.Format = Right.Format then
         return True;
      end if;
      if Left.Reference_Activations
        and then (Left.Format in Model_Runner.GGUF.Type_Q8_0 | Model_Runner.GGUF.Type_Q5_0
                    | Model_Runner.GGUF.Type_IQ4_NL | Model_Runner.GGUF.Type_Q2_0)
              /= (Right.Format in Model_Runner.GGUF.Type_Q8_0 | Model_Runner.GGUF.Type_Q5_0
                    | Model_Runner.GGUF.Type_IQ4_NL | Model_Runner.GGUF.Type_Q2_0)
      then
         return False;
      end if;

      return QI.Packs_Vectors (Left.Format, 1, Left.Interleaved, Left.Reference_Activations)
        and then QI.Packs_Vectors (Right.Format, 1, Right.Interleaved, Right.Reference_Activations)
        and then QI.Supers_Vectors (Left.Format)
                 = QI.Supers_Vectors (Right.Format);
   end Packs_Alike;

   --------------------
   -- Dispatch_Group --
   --------------------

   --  Apply the existing inline-work bound to matrix products as well as
   --  arbitrary shares. Division keeps the decision defined even for a
   --  hostile view whose dimensions would overflow when multiplied.
   function Small_Product (Weight : T.View; Count : Element_Count) return Boolean is
     (Count > 0 and then Weight.Rows > 0 and then Weight.Columns > 0
      and then Count < Inline_Floor
      and then Weight.Rows <= (Inline_Floor - 1) / Count
      and then Weight.Columns <= (Inline_Floor - 1) / Count / Weight.Rows);

   --  Preserve the pool lifecycle and normalized worker-failure contract
   --  while the submitting task computes a product too small to share.
   procedure Serial_In_Pool
     (Item : in out Pool;
      Weight : T.View;
      Vectors : T.Real_Array_Access;
      Count : Element_Count;
      Target : T.Real_Array_Access;
      Status : out E.Error_Info;
      Roles : Role_Set)
   is
   begin
      Open (Item);
      if not Is_Open (Item) then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;
      Serially (Weight, Vectors, Count, Target, Roles);
      Status := E.Success;
   exception
      when others =>
         Status := E.Make (E.Backend_Worker_Failed);
   end Serial_In_Pool;

   procedure Dispatch_Group
     (Item    : Pool_Reference;
      Weights : T.View_Group;
      Vector  : T.Real_Array_Access;
      Into    : T.Target_Group;
      Status  : out E.Error_Info;
      Roles   : Role_Set := Integer_Activation_Roles;
      Count   : Element_Count := 1)
   is
      --  What may be run as one job: at most three matrices, as many
      --  answers as matrices, and every one of them agreeing on the width
      --  and on how the activation is packed for them -- because it is
      --  quantized once for the whole job. Anything else is what it was,
      --  one product at a time.
      Together : Boolean :=
        Item /= null
        and then Weights'Length in 2 .. 3
        and then Into'Length = Weights'Length;
   begin
      Status := E.Success;

      --  Reuse the pool's bounded three-matrix job for long expert groups
      --  instead of waking and settling the pool once for every matrix.
      if Item /= null and then Weights'Length > 3
        and then Into'Length = Weights'Length
      then
         declare
            Done : Natural := 0;
         begin
            while Done < Weights'Length loop
               declare
                  Left : constant Natural := Weights'Length - Done;
                  Take : constant Natural := (if Left = 4 then 2 else Natural'Min (3, Left));
               begin
                  Dispatch_Group
                    (Item, Weights (Weights'First + Done .. Weights'First + Done + Take - 1),
                     Vector, Into (Into'First + Done .. Into'First + Done + Take - 1), Status, Roles, Count);
                  exit when E.Is_Error (Status);
                  Done := Done + Take;
               end;
            end loop;
         end;
         return;
      end if;

      if Together then
         for Index in Weights'Range loop
            declare
               Which : T.View renames Weights (Index);
            begin
               if not Packs_Alike (Which, Weights (Weights'First))
                 or else Which.Columns /= Weights (Weights'First).Columns
                 or else Which.Rows = 0
                 or else Into (Into'First + (Index - Weights'First)) = null
               then
                  Together := False;
               end if;
            end;
         end loop;
      end if;

      if Together then
         --  A small fused group must fit as a whole. Multiplying Count by
         --  at most three is safe here because Count is bounded first.
         if Count < Inline_Floor
           and then (for all Weight of Weights =>
                       Small_Product (Weight, Count * Element_Count (Weights'Length)))
         then
            Together := False;
         end if;
      end if;

      if Together then
         Mat_Vec_Group (Item.all, Weights, Vector, Into, Status, Roles, Count);
         return;
      end if;

      for Index in Weights'Range loop
         if Count = 1 then
            Dispatch
              (Item, Weights (Index), Vector,
               Into (Into'First + (Index - Weights'First)), Status, Roles);
         else
            Dispatch_Batch
              (Item, Weights (Index), Vector, Count,
               Into (Into'First + (Index - Weights'First)), Status, Roles);
         end if;
         exit when E.Is_Error (Status);
      end loop;
   end Dispatch_Group;

   ---------------
   -- Dispatch --
   ---------------

   procedure Dispatch
     (Item   : Pool_Reference;
      Weight : T.View;
      Vector : T.Real_Array_Access;
      Target : T.Real_Array_Access;
      Status : out E.Error_Info;
      Roles   : Role_Set := Integer_Activation_Roles) is
   begin
      if Item = null then
         --  Serial path, on the calling task. Identical results to the
         --  parallel path, because the partition never changes a row's value.
         Status := E.Success;
         Serially (Weight, Vector, 1, Target, Roles);
      elsif Small_Product (Weight, 1) then
         Serial_In_Pool (Item.all, Weight, Vector, 1, Target, Status, Roles);
      else
         Mat_Vec (Item.all, Weight, Vector, Target, Status, Roles);
      end if;
   end Dispatch;

   ---------------
   -- Mat_Mul --
   ---------------

   procedure Mat_Mul
     (Item    : in out Pool;
      Weight  : T.View;
      Vectors : T.Real_Array_Access;
      Count   : Element_Count;
      Target  : T.Real_Array_Access;
      Status  : out E.Error_Info;
      Roles   : Role_Set := Integer_Activation_Roles)
   is
      Placement : Model_Runner.Platform.Affinity.Binding;
      Work        : Job;
      Accepted    : Boolean;
      Failed      : Boolean;
      Mine_Failed : Boolean := False;
   begin
      Status := E.Success;

      Open (Item);

      if not Is_Open (Item) then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;

      Model_Runner.Platform.Affinity.Pin (Placement, Item.Cores (0));

      Work :=
        (Weight => Weight,
         Count  => Count,
         Vector => Vectors,
         Target => Target,
         Rows   => Weight.Rows,
         Team   => Item.Workers + 1,
         Values => null,
         Scales => null,
         Totals => null,
         Work   => null,
         Roles  => Roles,
         others => <>);

      if Prepare_Packed (Item, Weight, Vectors, Count, Roles) then
         Work.Values := Item.Values;
         Work.Scales := Item.Scales;
         Work.Totals := Item.Totals;
         Work.Halves := Item.Halves;
      end if;

      --  A float matrix far smaller than the vectors it multiplies -- a
      --  prompt's 1,082 vectors of 4,608 against 64 rows, 20 MB against
      --  1.2 -- is cut by vectors rather than rows: a share by rows read
      --  every vector, all of them for each share. Each product is the
      --  same row against the same vector by the same kernel either way.
      if Work.Values = null
        and then Weight.Format in Model_Runner.GGUF.Type_F32 | Model_Runner.GGUF.Type_F16
                                | Model_Runner.GGUF.Type_BF16
        and then not Weight.Interleaved
        and then Count >= 64 and then Count > 4 * Weight.Rows
        and then Vectors /= null and then Target /= null
        and then Vectors.all'Length >= Count * Weight.Columns
        and then Target.all'Length >= Count * Weight.Rows
      then
         declare
            type Vector_Share is limited new Task_Item with null record;
            overriding procedure Run (Share : in out Vector_Share; From, To : Element_Count);
            overriding procedure Run (Share : in out Vector_Share; From, To : Element_Count) is
               pragma Unreferenced (Share);
               Columns : constant Element_Count := Weight.Columns;
               Rows : constant Element_Count := Weight.Rows;
               Handled : Boolean := False;
            begin
               if Roles (Weight.Role) then
                  T.Mat_Mul_Range_Float
                    (Weight, Vectors.all (Vectors.all'First + From * Columns
                                          .. Vectors.all'First + (To + 1) * Columns - 1),
                     To - From + 1,
                     Target.all (Target.all'First + From * Rows .. Target.all'First + (To + 1) * Rows - 1),
                     0, Rows - 1, Handled);
               end if;
               if not Handled then
                  T.Mat_Mul_Range
                    (Weight, Vectors.all (Vectors.all'First + From * Columns
                                          .. Vectors.all'First + (To + 1) * Columns - 1),
                     To - From + 1,
                     Target.all (Target.all'First + From * Rows .. Target.all'First + (To + 1) * Rows - 1),
                     0, Rows - 1);
               end if;
            end Run;
            Share : aliased Vector_Share;
         begin
            Dispatch_Shares
              (Item'Unchecked_Access, Count, Share'Unchecked_Access, Status,
               Team_Size => Natural (Item.Workers) + 1);
            return;
         end;
      end if;

      Work.Team := Capped (Item, Work.Team);
      Item.Latest := Work.Team;
      Item.Control.Post (Work, Accepted);
      if not Accepted then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;

      Announce
        (Item.Waking'Unchecked_Access, Work,
         Natural (Share_Count'Min (Share_Count (Item.Workers),
                                  Work.Team - 1)));

      --  The submitting task takes the last share rather than waiting for
      --  the workers to finish it. Waiting is what it used to do, and it
      --  cost a core: with one worker per core, the waiting task and the
      --  workers together are one more runnable task than there are cores,
      --  so the operating system takes a core away from a worker and the
      --  whole job waits for it. Pinned to one processor per core, eight
      --  workers measured 3.7x where seven measured 5.0x, which is that
      --  effect with nowhere to hide.
      begin
         Take_Chunks
           (Item.Waking'Unchecked_Access, Work,
            Grain_Of (Work));
      exception
         --  Reported the way a worker's failure is, after the workers are
         --  collected: leaving before they finish would free the vector and
         --  the target under them.
         --
         --  Nothing reaches this through this package. Mat_Mul_Range checks
         --  every shape it is given and returns rather than raising, so a
         --  malformed request does no work instead of failing, and this is a
         --  net for what nobody thought of rather than a path anything
         --  travels. Shares_Cannot_Raise in the tests holds those checks, and
         --  fails if one is removed, which is the warning that this handler
         --  has become reachable and now wants a test of its own.
         when others =>
            Mine_Failed := True;
      end;

      --  Spin for the shares to report, and only ask the coordinator when
      --  the spin gave up: a job that finishes while this is still spinning
      --  costs no protected action at all, and one that does not is waited
      --  for exactly as it used to be.
      Settle (Item.Waking'Unchecked_Access);
      if Item.Waking.Left /= 0 then
         Item.Control.Await;
      end if;

      Failed := Item.Waking.Failed /= 0;

      if Failed or else Mine_Failed then
         Status := E.Make (E.Backend_Worker_Failed);
      end if;
   end Mat_Mul;

   ---------------------
   -- Dispatch_Batch --
   ---------------------

   procedure Dispatch_Batch
     (Item    : Pool_Reference;
      Weight  : T.View;
      Vectors : T.Real_Array_Access;
      Count   : Element_Count;
      Target  : T.Real_Array_Access;
      Status  : out E.Error_Info;
      Roles   : Role_Set := Integer_Activation_Roles) is
   begin
      if Item = null then
         Status := E.Success;
         Serially (Weight, Vectors, Count, Target, Roles);
      elsif Small_Product (Weight, Count) then
         Serial_In_Pool (Item.all, Weight, Vectors, Count, Target, Status, Roles);
      else
         Mat_Mul (Item.all, Weight, Vectors, Count, Target, Status, Roles);
      end if;
   end Dispatch_Batch;

   ----------
   -- Pack --
   ----------

   procedure Reserve_Packed (Item : in out Packed_Rows; Elements, Blocks : Element_Count) is
      package QI renames Model_Runner.Quantization.Integers;
   begin
      if Item.Values /= null and then Item.Values.all'Length >= Elements
        and then Item.Scales /= null and then Item.Scales.all'Length >= Blocks
        and then Item.Totals /= null and then Item.Totals.all'Length >= Blocks
        and then Item.Halves /= null and then Item.Halves.all'Length >= Blocks * 2
      then
         Item.Count := 0;
         return;
      end if;
      Unpack (Item);
      Item.Values := new QI.Signed_Array (0 .. Elements - 1);
      Item.Totals := new QI.Sum_Array (0 .. Blocks - 1);
      Item.Halves := new QI.Sum_Array (0 .. Blocks * 2 - 1);
      T.Allocate (Blocks, Item.Scales);
   exception
      when others => Unpack (Item); raise;
   end Reserve_Packed;

   procedure Pack
     (Item    : in out Packed_Rows;
      Vectors : T.Real_Array_Access;
      Count   : Element_Count;
      Columns : Element_Count;
      Super   : Boolean;
      Ok      : out Boolean;
      Roles   : Role_Set := Integer_Activation_Roles;
      Reference_Arithmetic : Boolean := False;
      Half_Scales : Boolean := False;
      Activate : Packed_Activation := null;
      Up : T.Real_Array_Access := null;
      Measure : Measured_Packed_Activation := null;
      Produce : Block_Peak_Activation := null;
      Transform : Packed_Input_Transform := null;
      Team : Pool_Reference := null)
   is
      package QI renames Model_Runner.Quantization.Integers;
      use type Model_Runner.Numerics.Real;
      use type Interfaces.Integer_32;

      Elements : constant Element_Count := Count * Columns;
   begin
      Item.Count := 0;
      Ok := False;

      --  The rows packed here are read against experts, which are the
      --  feed-forward of a mixture, so that is the role asked.
      if not Roles (T.Role_Feed_Forward)
        or else Vectors = null
        or else Count = 0
        or else not QI.Is_Packable (Columns)
        or else Vectors.all'Length < Elements
        or else (Super and then Columns mod QI.Activation_Super /= 0)
        or else ((Activate /= null or else Measure /= null or else Produce /= null)
                 and then (Super or else Up = null or else Up.all'Length < Elements))
        or else (Transform /= null and then (not Reference_Arithmetic
          or else Activate /= null or else Measure /= null or else Produce /= null))
        or else (Activate /= null and then Measure /= null)
        or else (Produce /= null and then
          (not Reference_Arithmetic or else Activate /= null or else Measure /= null))
      then
         Unpack (Item);
         return;
      end if;

      declare
         Blocks : constant Element_Count := Elements / QI.Activation_Block;
      begin
         Reserve_Packed (Item, Elements, Blocks);

         if Item.Values = null or else Item.Totals = null
           or else Item.Halves = null or else Item.Scales = null
         then
            Unpack (Item);
            return;
         end if;

         if Produce /= null then
            Produce (Vectors.all (Vectors.all'First .. Vectors.all'First + Elements - 1),
                     Up.all (Up.all'First .. Up.all'First + Elements - 1), Item.Scales.all (0 .. Blocks - 1));
         end if;

         if Transform /= null then
            declare
               Unit : constant Element_Count := (if Super then QI.Activation_Super else QI.Activation_Block);
               type Preparation is limited new Task_Item with record
                  Valid : Boolean := True with Atomic;
               end record;
               overriding procedure Run (Work : in out Preparation; From, To : Element_Count);
               overriding procedure Run (Work : in out Preparation; From, To : Element_Count) is
                  Block : Model_Runner.Numerics.Real_Array (0 .. Unit - 1);
                  Done : Boolean;
                  Earlier, Total : Interfaces.Integer_32;
               begin
                  for Row in From .. To loop
                     for Group in 0 .. Columns / Unit - 1 loop
                        declare
                           First : constant Element_Count := Row * Columns + Group * Unit;
                        begin
                           Transform (First, Block);
                           if Super then
                              QI.Quantize_Vectors
                                (Block, 1, Unit, Item.Values.all (First .. First + Unit - 1),
                                 Item.Scales.all (First / 32 .. (First + Unit) / 32 - 1),
                                 Item.Totals.all (First / 32 .. (First + Unit) / 32 - 1),
                                 Item.Halves.all (First / 16 .. (First + Unit) / 16 - 1),
                                 Done, Super => True, Reference_Rounding => True, Half_Scales => Half_Scales);
                           else
                              QI.Pack_Reference_Block
                                (Block, Item.Values.all (First .. First + 31), Item.Scales (First / 32),
                                 Earlier, Total, Done, Half_Scales);
                              Item.Totals (First / 32) := Total;
                              Item.Halves (First / 16) := Earlier;
                              Item.Halves (First / 16 + 1) := Total - Earlier;
                           end if;
                           if not Done then
                              Work.Valid := False;
                              return;
                           end if;
                        end;
                     end loop;
                  end loop;
               end Run;
               Work : aliased Preparation;
               Sent : E.Error_Info;
            begin
               if Team /= null and then Count >= 8 then
                  Dispatch_Shares (Team, Count, Work'Unchecked_Access, Sent, Cost => Elements * 4);
                  Ok := E.Is_Ok (Sent) and then Work.Valid;
               else
                  Work.Run (0, Count - 1); Ok := Work.Valid;
               end if;
            end;
         elsif Activate = null and then Measure = null and then Produce = null then
            QI.Quantize_Vectors
              (Vectors.all, Count, Columns, Item.Values.all, Item.Scales.all,
               Item.Totals.all, Item.Halves.all, Ok, Super => Super,
               Reference_Rounding => Reference_Arithmetic,
               Half_Scales => Reference_Arithmetic and then Half_Scales);
         else
            for Block in 0 .. Blocks - 1 loop
               declare
                  From : constant Element_Count := Block * QI.Activation_Block;
               begin
                  declare
                     Peak : Model_Runner.Numerics.Real := -1.0;
                     Earlier, Total : Interfaces.Integer_32;
                  begin
                     if Produce /= null then
                        Peak := Item.Scales (Block);
                        if Peak < 0.0 or else not Model_Runner.Numerics.Is_Finite (Peak) then
                           Ok := False; Unpack (Item); return;
                        end if;
                     elsif Measure /= null then
                        Measure
                          (Vectors.all (Vectors.all'First + From .. Vectors.all'First + From + 31),
                           Up.all (Up.all'First + From .. Up.all'First + From + 31), Peak);
                        if Peak < 0.0 then
                           Ok := False;
                           Unpack (Item);
                           return;
                        end if;
                     else
                        Activate
                          (Vectors.all (Vectors.all'First + From .. Vectors.all'First + From + 31),
                           Up.all (Up.all'First + From .. Up.all'First + From + 31));
                     end if;
                     if Reference_Arithmetic then
                        QI.Pack_Reference_Block
                          (Vectors.all (Vectors.all'First + From .. Vectors.all'First + From + 31),
                           Item.Values.all (From .. From + 31), Item.Scales (Block), Earlier, Total, Ok,
                           Half_Scales, Peak);
                        Item.Totals (Block) := Total;
                        Item.Halves (Block * 2) := Earlier;
                        Item.Halves (Block * 2 + 1) := Total - Earlier;
                     else
                        QI.Quantize_Blocks
                          (Vectors.all, Count, Columns, Block, Block, Item.Values.all,
                           Item.Scales.all, Item.Totals.all, Item.Halves.all, Ok);
                     end if;
                  end;
                  exit when not Ok;
               end;
            end loop;
         end if;
      end;

      if not Ok then
         Unpack (Item);
         return;
      end if;

      Item.Count := Count;
      Item.Columns := Columns;
      Item.Super := Super;
      Item.Reference_Arithmetic := Reference_Arithmetic;
      Item.Half_Scales := Reference_Arithmetic and then Half_Scales;
   exception
      when others => Unpack (Item); raise;
   end Pack;

   ------------
   -- Unpack --
   ------------

   procedure Unpack (Item : in out Packed_Rows) is
      procedure Release is new Ada.Unchecked_Deallocation
        (Model_Runner.Quantization.Integers.Signed_Array,
         Signed_Array_Access);
      procedure Release is new Ada.Unchecked_Deallocation
        (Model_Runner.Quantization.Integers.Sum_Array, Sum_Array_Access);
   begin
      Release (Item.Values);
      Release (Item.Totals);
      Release (Item.Halves);
      T.Free (Item.Scales);
      Item.Count := 0;
      Item.Columns := 0;
      Item.Reference_Arithmetic := False;
      Item.Half_Scales := False;
   end Unpack;

   ---------------------------
   -- Multiply_Packed_Whole --
   ---------------------------

   procedure Multiply_Packed_Whole
     (Weight : T.View;
      Rows   : Packed_Rows;
      Target : in out T.Real_Array;
      Ok     : out Boolean;
      Result_Members : Model_Runner.Shares.Member_Rows := [];
      First_Row : Element_Count := 0; Last_Row : Element_Count := Element_Count'Last)
   is
      package QI renames Model_Runner.Quantization.Integers;
      High : constant Element_Count :=
        (if Last_Row = Element_Count'Last then (if Weight.Rows = 0 then 0 else Weight.Rows - 1) else Last_Row);
   begin
      Ok := False;

      if Weight.Rows = 0 or else First_Row >= Weight.Rows or else High >= Weight.Rows or else High < First_Row
        or else Rows.Count = 0
        or else Rows.Reference_Arithmetic /= Weight.Reference_Activations
        or else (Rows.Reference_Arithmetic
                 and then Rows.Half_Scales /=
                   (Weight.Format in Model_Runner.GGUF.Type_Q8_0 | Model_Runner.GGUF.Type_Q5_0
                | Model_Runner.GGUF.Type_IQ4_NL | Model_Runner.GGUF.Type_Q2_0))
        or else Weight.Columns /= Rows.Columns
        or else Target'Length < Rows.Count * Weight.Rows
        or else not QI.Packs_Vectors
                      (Weight.Format, Rows.Count, Weight.Interleaved, Weight.Reference_Activations)
        or else QI.Supers_Vectors (Weight.Format) /= Rows.Super
      then
         return;
      end if;

      T.Mat_Mul_Range_Packed
        (Weight, Rows.Values.all, Rows.Scales.all, Rows.Totals.all,
         Rows.Halves.all, Rows.Count, Target, First_Row, High, Ok, Result_Members);

      if Ok then
         Count_Share (Weight.Format, Handled => True);
      end if;
   end Multiply_Packed_Whole;

   ---------------------
   -- Multiply_Packed --
   ---------------------

   procedure Multiply_Packed_Pair
     (Left, Right : T.View; Rows : Packed_Rows;
      Members : Model_Runner.Shares.Member_Rows; A, B : T.Real_Array_Access;
      Scratch : in out Packed_Rows; Ok : out Boolean)
   is
      package QI renames Model_Runner.Quantization.Integers;
      Count : constant Element_Count := Element_Count (Members'Length);
      Blocks : constant Element_Count := Rows.Columns / QI.Activation_Block;
      function Matches (Weight : T.View; Output : T.Real_Array_Access) return Boolean is
        (Rows.Count > 0 and then Count > 0 and then Output /= null
         and then Weight.Columns = Rows.Columns and then Output.all'Length >= Count * Weight.Rows
         and then Weight.Reference_Activations = Rows.Reference_Arithmetic
         and then (not Rows.Reference_Arithmetic or else Rows.Half_Scales =
                     (Weight.Format in Model_Runner.GGUF.Type_Q8_0 | Model_Runner.GGUF.Type_Q5_0
                | Model_Runner.GGUF.Type_IQ4_NL | Model_Runner.GGUF.Type_Q2_0))
         and then QI.Supers_Vectors (Weight.Format) = Rows.Super
         and then QI.Packs_Vectors (Weight.Format, Count, Weight.Interleaved, Weight.Reference_Activations));
   begin
      Ok := False;
      if System."=" (Rows'Address, Scratch'Address)
        or else not Matches (Left, A) or else not Matches (Right, B)
      then
         return;
      end if;
      for Member of Members loop
         if Element_Count (Member) >= Rows.Count then
            return;
         end if;
      end loop;
      if Rows.Reference_Arithmetic and then Count >= 8 then
         T.Mat_Mul_Packed_Pair
           (Left, Right, Rows.Values.all, Rows.Scales.all, Rows.Totals.all, Rows.Halves.all,
            Count, A, B, Ok, Input_Members => Members);
         if Ok then
            Count_Share (Left.Format, Handled => True);
            Count_Share (Right.Format, Handled => True);
            return;
         end if;
      end if;
      Reserve_Packed (Scratch, Count * Rows.Columns, Count * Blocks);
      if Scratch.Scales = null then
         Unpack (Scratch);
         return;
      end if;
      for Index in Members'Range loop
         declare
            Row : constant Element_Count := Element_Count (Index - Members'First);
            From : constant Element_Count := Element_Count (Members (Index));
         begin
            Scratch.Values.all (Row * Rows.Columns .. (Row + 1) * Rows.Columns - 1) :=
              Rows.Values.all (From * Rows.Columns .. (From + 1) * Rows.Columns - 1);
            Scratch.Scales.all (Row * Blocks .. (Row + 1) * Blocks - 1) :=
              Rows.Scales.all (From * Blocks .. (From + 1) * Blocks - 1);
            Scratch.Totals.all (Row * Blocks .. (Row + 1) * Blocks - 1) :=
              Rows.Totals.all (From * Blocks .. (From + 1) * Blocks - 1);
            Scratch.Halves.all (Row * Blocks * 2 .. (Row + 1) * Blocks * 2 - 1) :=
              Rows.Halves.all (From * Blocks * 2 .. (From + 1) * Blocks * 2 - 1);
         end;
      end loop;
      Scratch.Count := Count; Scratch.Columns := Rows.Columns;
      Scratch.Super := Rows.Super;
      Scratch.Reference_Arithmetic := Rows.Reference_Arithmetic;
      Scratch.Half_Scales := Rows.Half_Scales;
      if Rows.Reference_Arithmetic then
         T.Mat_Mul_Packed_Pair
           (Left, Right, Scratch.Values.all, Scratch.Scales.all, Scratch.Totals.all, Scratch.Halves.all,
            Count, A, B, Ok);
         if Ok then
            Count_Share (Left.Format, Handled => True);
            Count_Share (Right.Format, Handled => True);
            return;
         end if;
      end if;
      Multiply_Packed_Whole (Left, Scratch, A.all, Ok);
      if Ok then
         Multiply_Packed_Whole (Right, Scratch, B.all, Ok);
      end if;
   exception
      when others => Unpack (Scratch); raise;
   end Multiply_Packed_Pair;

   procedure Multiply_Packed
     (Weight  : T.View;
      Rows    : Packed_Rows;
      Members : Model_Runner.Shares.Member_Rows;
      Target  : T.Real_Array_Access;
      Ok      : out Boolean)
   is
      package QI renames Model_Runner.Quantization.Integers;

      procedure Release is new Ada.Unchecked_Deallocation
        (QI.Signed_Array, Signed_Array_Access);
      procedure Release is new Ada.Unchecked_Deallocation
        (QI.Sum_Array, Sum_Array_Access);

      Held    : constant Element_Count := Element_Count (Members'Length);
      Columns : constant Element_Count := Rows.Columns;

      --  Blocks a row is cut into, and halves a block.
      Per_Row  : constant Element_Count :=
        (if Columns = 0 then 0 else Columns / QI.Activation_Block);
      Per_Half : constant := QI.Activation_Block / QI.Activation_Half;

      Values : Signed_Array_Access := null;
      Scales : T.Real_Array_Access := null;
      Totals : Sum_Array_Access := null;
      Halves : Sum_Array_Access := null;
   begin
      Ok := False;

      if Rows.Count = 0 or else Held = 0 or else Target = null
        or else Rows.Reference_Arithmetic /= Weight.Reference_Activations
        or else (Rows.Reference_Arithmetic
                 and then Rows.Half_Scales /=
                   (Weight.Format in Model_Runner.GGUF.Type_Q8_0 | Model_Runner.GGUF.Type_Q5_0
                | Model_Runner.GGUF.Type_IQ4_NL | Model_Runner.GGUF.Type_Q2_0))
        or else Weight.Columns /= Columns
        or else Target.all'Length < Held * Weight.Rows
        or else not QI.Packs_Vectors (Weight.Format, Held, Weight.Interleaved, Weight.Reference_Activations)
        or else QI.Supers_Vectors (Weight.Format) /= Rows.Super
      then
         return;
      end if;

      for Member of Members loop
         if Element_Count (Member) >= Rows.Count then
            return;
         end if;
      end loop;

      --  Native indexed products avoid allocating and copying four packed
      --  tables for each selected expert. Refusal keeps the existing gather.
      if Weight.Reference_Activations and then T.Is_Present (Weight) and then not Weight.Interleaved then
         declare
            Data : Model_Runner.Bytes.Byte_Array (1 .. Weight.Span) with Import, Address => Weight.Base;
            Per : constant Element_Count := Element_Count (Model_Runner.GGUF.Block_Elements (Weight.Format));
         begin
            if Per /= 0 and then Columns mod Per = 0 then
               QI.Reference_Products
                 (Weight.Format, Data, Weight.Offset, T.Row_Bytes (Weight), Weight.Rows, Columns / Per,
                  Rows.Values.all, Rows.Scales.all, Rows.Totals.all, Rows.Halves.all, 0, Columns, Held,
                  Target, 0, Weight.Rows, Ok,
                  Metadata => (if Weight.Scales = null then [] else Weight.Scales.all), Input_Members => Members);
               if Ok then
                  Count_Share (Weight.Format, Handled => True);
                  return;
               end if;
            end if;
         end;
      end if;

      --  An allocator that fails raises rather than answering null, so
      --  the three below are not tested; the one made through Tensors is.
      Values := new QI.Signed_Array (0 .. Held * Columns - 1);
      Totals := new QI.Sum_Array (0 .. Held * Per_Row - 1);
      Halves := new QI.Sum_Array (0 .. Held * Per_Row * Per_Half - 1);
      T.Allocate (Held * Per_Row, Scales);

      if Scales /= null then
         --  The members' rows, gathered out of the packed batch: a row is
         --  Columns bytes, Per_Row scales and totals, twice that many
         --  halves, each run contiguous per row.
         for Index in Members'Range loop
            declare
               Row  : constant Element_Count :=
                 Element_Count (Index - Members'First);
               From : constant Element_Count :=
                 Element_Count (Members (Index));
            begin
               Values.all (Row * Columns .. Row * Columns + Columns - 1) :=
                 Rows.Values.all
                   (From * Columns .. From * Columns + Columns - 1);
               Scales.all (Row * Per_Row .. Row * Per_Row + Per_Row - 1) :=
                 Rows.Scales.all
                   (From * Per_Row .. From * Per_Row + Per_Row - 1);
               Totals.all (Row * Per_Row .. Row * Per_Row + Per_Row - 1) :=
                 Rows.Totals.all
                   (From * Per_Row .. From * Per_Row + Per_Row - 1);
               Halves.all
                 (Row * Per_Row * Per_Half
                  .. Row * Per_Row * Per_Half + Per_Row * Per_Half - 1) :=
                 Rows.Halves.all
                   (From * Per_Row * Per_Half
                    .. From * Per_Row * Per_Half + Per_Row * Per_Half - 1);
            end;
         end loop;

         T.Mat_Mul_Range_Packed
           (Weight, Values.all, Scales.all, Totals.all, Halves.all,
            Held, Target.all, 0, Weight.Rows - 1, Ok);
      end if;

      Release (Values);
      Release (Totals);
      Release (Halves);
      T.Free (Scales);
   end Multiply_Packed;

begin
   --  Asked here and not where it is used. The decoders interpret what a
   --  model file holds and may not reach a host; this backend runs them and
   --  may, so the question is asked once, at elaboration, before any
   --  container has been opened.
   Model_Runner.Quantization.Use_Wide_Decoders
     (Model_Runner.Platform.Wide_Vectors);
   Model_Runner.Quantization.Integers.Use_Wide_Rows
     (Model_Runner.Platform.Wide_Vectors);
   Model_Runner.Quantization.Integers.Use_Deep_Rows
     (Model_Runner.Platform.Byte_Products);
   Model_Runner.Kernels.Use_Wide_Lanes
     (Model_Runner.Platform.Wide_Vectors);
   Model_Runner.Kernels.Use_Deep_Lanes
     (Model_Runner.Platform.Byte_Products);
   Model_Runner.Tensors.Use_Deep_Products
     (Model_Runner.Platform.Byte_Products, Brain => Model_Runner.Platform.Brain_Products);
   Model_Runner.Tensors.Use_Wide_Halves
     (Model_Runner.Platform.Wide_Vectors);
   Model_Runner.Float_Panels.Use_Kernel
     (if Model_Runner.Platform.Byte_Products then Model_Runner.Float_Panels.Widest
      elsif Model_Runner.Platform.Wide_Vectors then Model_Runner.Float_Panels.Wide
      else Model_Runner.Float_Panels.Plain);
   Model_Runner.Delta_Rule.Use_Wide
     (Model_Runner.Platform.Wide_Vectors);
   Model_Runner.Sampling.Use_Wide_Walks
     (Model_Runner.Platform.Byte_Products);
   Low_Power := Model_Runner.Platform.Low_Power_Waits;
end Model_Runner.Backend.CPU;
