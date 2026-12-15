with Interfaces;
with System;

with Model_Runner.Bytes;

with Model_Runner.Backend.Device_Ownership;
with Model_Runner.Cancellation;
with Model_Runner.Errors;
with Model_Runner.Numerics;
with Model_Runner.Platform.Device.Products;
with Model_Runner.Tensors;

--  The backend that runs on a device.
--
--  It computes what an evaluation spends its time on -- a matrix against a
--  vector, and the attention that reads a cache -- on whatever compute
--  device the host has, and it is refused work it cannot take rather than
--  approximating it.
--
--  Every format, decoded where the weights lie. The shader has a branch for
--  each of the twenty-eight formats this program reads -- the twelve
--  low-bit ones in a compilation of their own -- and decodes the file's own
--  bytes, so nothing has to be repacked to reach a device. It was three --
--  binary32, Q8_0 and Q4_0 -- and the other twelve arrived through
--  `--repack f32`: a pass over the whole model at load and four bytes a
--  weight afterwards, which for a k-quant model is four times the memory it
--  was quantized to avoid. What this backend declares is read from
--  GGUF.Is_Supported rather than listed again here, because the two lists
--  that have to agree are the shader's branches and that one.
--
--  Availability. A machine with no device, or a device that will not take
--  the shader, reports itself unready. A caller that asked for this backend
--  is told so rather than quietly given another one: choosing a backend is a
--  decision, and silently substituting would make it a suggestion.
--
--  One device, opened once. A second call to Open on an open backend is the
--  same device; Close gives back everything the device is holding, which is
--  every weight of the model that was run on it.
--
--  Task safety: one task at a time. The device is a single queue and this
--  makes no attempt to feed it from several.
package Model_Runner.Backend.Device is
   --  The backend that runs on a device.

   --  Result of resolving launch tuning while the device was opened.
   --  @enum Tuning_Defaults Launch tuning used the built-in defaults.
   --  @enum Tuning_Disabled Launch tuning was explicitly disabled.
   --  @enum Tuning_Applied An accepted tuning record was applied.
   --  @enum Tuning_Refused The requested tuning record was refused.
   type Tuning_Disposition is
     (Tuning_Defaults, Tuning_Disabled, Tuning_Applied, Tuning_Refused);

   --  Why an ordinary Open did or did not make the device available.
   --  @enum Open_Ready The device opened successfully.
   --  @enum Open_Unavailable No usable device could be opened.
   --  @enum Open_Owned Another exclusive acquisition already owns the device.
   --  @enum Open_Tuning_Refused Opening was refused because the requested launch tuning was invalid.
   type Open_Disposition is
     (Open_Ready, Open_Unavailable, Open_Owned, Open_Tuning_Refused);

   --  Unforgeable authority to release one exclusive acquisition.  A lease
   --  becomes invalid when it is closed; a copied stale lease cannot release
   --  a later acquisition.
   subtype Exclusive_Lease is Model_Runner.Backend.Device_Ownership.Lease;

   --  Blocks the device's cache is dealt out in.
   --
   --  One session's keys and values apiece. A session takes one and keeps
   --  it for its life; a round's rows read the blocks their sessions hold.
   --
   --  What bounds this is memory rather than any kernel, which is the whole
   --  point of a table the kernel reads out of the cache rather than out of
   --  its push constants -- those held eight. Sixteen blocks of a
   --  1.1-billion-parameter model at two thousand positions is two
   --  gigabytes, which is what an integrated part will give; a round with
   --  more members than this attends on the host, as every round did
   --  before.
   Block_Limit : constant := 16;

   --  Rows a round's per-row table holds.
   --
   --  Rows and not members: a round whose members are all generating has one
   --  row apiece, and one that carries a joining member's prompt has that
   --  member's whole prompt in it. Sixteen kilobytes of a cache measured in
   --  gigabytes, so the number is chosen to be past anything rather than to
   --  be tight.
   Table_Rows : constant := 2048;

   --  Words that table holds: two a row.
   Table_Room : constant := 2 * Table_Rows;

   --  The sinks sit past the table, one a head and a slot a layer where an
   --  architecture learned them -- a token chains its layers into one
   --  submission and each layer's sinks are written to the mapping as it is
   --  built, so they need a slot apiece or the last layer's win. The room
   --  they take is sized to the model rather than capped here, so a sink
   --  model of any depth or width keeps every layer on the device: the
   --  caller adds Sink_Footprint of the model to the cache it reserves and
   --  writes each layer's slot within it.

   --  A round's per-row table: where each row has got to and where its
   --  cache begins, a row at a time in the rows' order.
   type Word_List is array (Positive range <>) of Natural;

   --  What this backend can do.
   --
   --  @return The capability record.
   function Describe return Capabilities;

   --  Open the first device the host names.
   --
   --  @param Ready True when a device took the shader and is ready for work.
   --  @param Budget Bytes of device memory the model's matrices may take, or
   --    zero for the share of the device's own heap the product engine
   --    chooses. What does not fit is given back and uploaded again when it
   --    is next wanted, so a budget is a speed decision rather than a limit
   --    on what will run.
   --  @param Share_Host Whether to read the weights where they lie rather
   --    than copy them to the device. It holds the model once instead of
   --    twice and runs slower, measurably; the statistics report how many
   --    matrices it applied to.
   --  @param Slice How long one wait for the device lasts before a stop
   --    request is asked about again.
   --  @param Patience How long to wait in all before giving up on a device
   --    that has stopped answering. Zero waits not at all.
   --  @param Which Which of the host's devices to open, counting from one in
   --    the order the host names them -- which is the order `inspect` lists
   --    them in. Out of range is a refusal rather than a fallback: a caller
   --    that named a device and got another one would be told the wrong
   --    thing about what ran.
   --  @param Tuning_Profile Empty loads this build's exact automatic profile;
   --    "none" keeps the compiled defaults; any other value names a profile
   --    whose absence, corruption or key mismatch refuses the open.
   --  @param Allow_Software Explicitly allow a processor-backed Vulkan
   --    implementation. False by default so requesting a device never
   --    silently selects a much slower second processor backend.
   procedure Open
     (Ready      : out Boolean;
      Budget     : Interfaces.Unsigned_64 := 0;
      Share_Host : Boolean := False;
      Slice      : Duration := 0.020;
      Patience   : Duration := 60.0;
      Which      : Positive := 1;
      Tuning_Profile : String := "";
      Allow_Software : Boolean := False);

   --  Open as above and report whether failure was availability, ownership,
   --  or tuning-policy refusal.
   --
   --  @param Ready True when a device is ready for work.
   --  @param Disposition Exact result of the acquisition attempt.
   --  @param Budget Bytes of device memory available for model matrices.
   --  @param Share_Host Whether weights may remain in host memory.
   --  @param Slice Maximum duration of one cancellable device wait.
   --  @param Patience Total duration allowed for an unresponsive device.
   --  @param Which Device index, counting from one.
   --  @param Tuning_Profile Automatic, disabled, or explicitly named tuning.
   --  @param Allow_Software Explicitly allow a processor-backed device.
   procedure Open
     (Ready       : out Boolean;
      Disposition : out Open_Disposition;
      Budget      : Interfaces.Unsigned_64 := 0;
      Share_Host  : Boolean := False;
      Slice       : Duration := 0.020;
      Patience    : Duration := 60.0;
      Which       : Positive := 1;
      Tuning_Profile : String := "";
      Allow_Software : Boolean := False);

   --  Open the process-global device for one exclusive owner. Ordinary Open
   --  calls are refused until that owner calls Close_Exclusive. Conversely,
   --  an existing ordinary owner prevents this call from acquiring the
   --  device. This is the ownership boundary used by reusable sessions.
   --
   --  @param Ready True when the exclusively owned device is ready.
   --  @param Granted True when no other device owner existed.
   --  @param Lease Authority to release this acquisition; invalid on failure.
   --  @param Budget Bytes of device memory the model's matrices may take.
   --  @param Share_Host Whether weights may remain in host memory.
   --  @param Slice Maximum duration of one cancellable device wait.
   --  @param Patience Total duration allowed for an unresponsive device.
   --  @param Which Device index, counting from one.
   --  @param Tuning_Profile Automatic, disabled, or explicitly named tuning.
   --  @param Allow_Software Explicitly allow a processor-backed device.
   procedure Open_Exclusive
     (Ready      : out Boolean;
      Granted    : out Boolean;
      Lease      : out Exclusive_Lease;
      Budget     : Interfaces.Unsigned_64 := 0;
      Share_Host : Boolean := False;
      Slice      : Duration := 0.020;
      Patience   : Duration := 60.0;
      Which      : Positive := 1;
      Tuning_Profile : String := "";
      Allow_Software : Boolean := False);

   --  Return how the current or most recently refused open resolved tuning.
   --  @return How the current or most recently refused open resolved tuning.
   function Tuning_Status return Tuning_Disposition;

   --  Return applied profile path, or the explicit path that was refused.
   --  @return Applied profile path, or the explicit path that was refused.
   function Tuning_Profile return String;

   --  Release the device and everything it holds. Idempotent.
   procedure Close;

   --  Release a device acquired by Open_Exclusive. An invalid or stale lease
   --  cannot release another acquisition. A failed release keeps the exclusive
   --  claim so another caller cannot use uncertain state.
   --
   --  @param Lease Authority returned by Open_Exclusive; invalidated on close.
   procedure Close_Exclusive (Lease : in out Exclusive_Lease);

   --  Whether the current engine received an explicit native device-loss result.
   --  @return True for confirmed loss; a timeout alone is not loss.
   function Is_Lost return Boolean;

   --  Retire a confirmed lost ordinary context and all its allocations.
   --  Healthy, timed-out and exclusively owned contexts are left to their owners.
   --  @param Retired True only after the lost ordinary context was fully closed.
   procedure Retire_Lost (Retired : out Boolean);

   --  Slices the last product spent waiting for the device.
   --
   --  One is a product answered inside the first slice, which is what every
   --  product on this machine is. More says the wait went round and asked
   --  whether the caller wanted to stop.
   --
   --  @return Slices taken by the last product, or zero before any.
   function Waited return Natural;

   --  How many queues the open device's family offers.
   --
   --  The engine submits to one and waits on it. Whether it could submit to
   --  two is a fact about the host rather than a plan, and a run that used a
   --  device says what it found rather than leaving the number where only a
   --  test can see it.
   --
   --  @return Queues the family has, or zero when no device is open.
   function Queues return Natural;

   --  Give back every matrix the device holds, and stay open.
   --
   --
   --  Called when a model closes, because a resident matrix is remembered by
   --  where its bytes lie: once that storage is freed, another matrix of the
   --  same shape and format can take the address and the device would answer
   --  for the second with the first one's weights. Safe to call with no
   --  device, or with one holding nothing.
   procedure Forget_Matrices;

   --  Give back what the device holds of one matrix, which will not be
   --  asked for again: a feed-forward moved to the processor to make room
   --  for the cache.
   --
   --  @param Weight The matrix.
   procedure Give_Back (Weight : Model_Runner.Tensors.View);

   --  Give back a mixture's gate and up stacks as Hold_Pair held them:
   --  their shared region where the two were paired, and each.
   --
   --  @param Gates The gate stack, whole.
   --  @param Ups The up stack, whole.
   procedure Give_Back_Pair (Gates, Ups : Model_Runner.Tensors.View);

   --  Give back what the device holds of one matrix whose storage is
   --  about to go -- a projector closing -- not counted as moved over.
   --
   --  @param Weight The matrix.
   procedure Forget (Weight : Model_Runner.Tensors.View);

   --  And what it holds of an array of binary32 values -- a bias, a norm's
   --  gain, a padded copy of one -- before the caller frees it: the device
   --  knows these by where they lie too, and an array made at the same
   --  place later would be answered with this one's values.
   --
   --  @param Values The array about to be freed; null for nothing.
   procedure Forget_Values (Values : Model_Runner.Tensors.Real_Array_Access);

   --  How many matrices Give_Back was asked to give back this run.
   --
   --  @return The count.
   function Moved_Over return Natural;

   --  Report whether a device is open and ready.
   --
   --  @return True when Dispatch can succeed.
   function Is_Ready return Boolean;

   --  The device's turn, between the conversation's model and a model
   --  heard beside it. This backend is fed from one task at a time and
   --  keeps the conversation's state between its calls, so a second user
   --  takes it only while the first lends it: an interactive session lends
   --  it while it waits for a line -- when nothing of its own runs -- and
   --  takes it back before the line is answered, waiting for a borrower
   --  to give it back. Nothing lends or holds it outside a session, where
   --  it starts lent.

   --  The conversation's: lend the turn.
   procedure Lend_Turn;

   --  The conversation's: take the turn back, waiting while it is
   --  borrowed.
   procedure Take_Turn;

   --  A borrower's: take the turn where it is lent and nobody has it.
   --
   --  @param Got True when the caller has the turn and must give it back.
   procedure Borrow_Turn (Got : out Boolean);

   --  A borrower's: give the turn back.
   procedure Return_Turn;

   --  What the device is called, for a report.
   --
   --  @return The device's own name, or an empty string when none is open.
   function Name return String;

   --  How many of a model's matrices the device is holding.
   --
   --  A model handed over once stays there; this is how much of it has
   --  arrived. It is what tells a reader that the device is computing rather
   --  than being handed the same weights again.
   --
   --  @return Count of matrices resident.
   function Resident return Natural;

   --  The most matrices this engine will hold, as a count.
   --
   --  There are two bounds on residency and the tighter one wins: this
   --  count, and the byte budget. The count is a table size and cannot be
   --  unbounded; it is reported beside the count held so that a run where
   --  the count is what stopped it says so, which one where the count sat
   --  at exactly its bound for a mixture of experts did not.
   --
   --  @return The bound, as a count of matrices.
   function Resident_Limit return Natural;

   --  How many bytes of the model the device is holding.
   --
   --  @return Bytes resident.
   function Resident_Bytes return Interfaces.Unsigned_64;

   --  Both heaps the matrices may be held in, whole; zero with no device.
   --
   --  @return Bytes.
   function Heap_Bytes return Interfaces.Unsigned_64;

   --  What the host said at the open the device may take of those heaps,
   --  or zero where it said nothing.
   --
   --  @return Bytes.
   function Budget_Bytes return Interfaces.Unsigned_64;

   --  Whether the open device's budget was named when it was opened -- a
   --  run's --device-memory -- rather than taken as its heaps' share, which
   --  leaves a session its room already.
   --
   --  @return True where Open was given a budget.
   function Budget_Named return Boolean;

   --  Let the matrices take Bytes in place of the budget the device opened
   --  with; see Products.Fit_Budget. Nothing with no device, or for a
   --  budget the caller named.
   --
   --  @param Bytes The budget asked for.
   procedure Fit_Budget (Bytes : Interfaces.Unsigned_64);

   --  A model prepared for the device, said to it: the first is the one
   --  whose room the budget is fitted to; one prepared beside it -- a
   --  draft -- adds its matrices' bytes to whatever budget is fitted, now
   --  and at every later fitting, until it is forgotten. Fitted to its own
   --  room instead, a draft's load dropped the target's reservation for
   --  its context, and the target's next fitting -- its own weights alone
   --  -- left the draft's matrices given back and uploaded again.
   --
   --  @param Ticket What Forget_Model is given back: which opening of the
   --    device it was made in, and the model's place beside the first, or
   --    none for the first. Nought where no device is open.
   procedure Note_Model (Ticket : out Natural);

   --  Whether a ticket is for a model prepared beside the first.
   --
   --  @param Ticket A ticket from Note_Model.
   --  @return True for a model beside the first, in this opening.
   function Is_Beside (Ticket : Natural) return Boolean;

   --  The bytes a model beside the first adds to the budget: added to the
   --  budget fitted now, and to every later fitting.
   --
   --  @param Ticket The model's ticket.
   --  @param Bytes Its matrices' bytes.
   procedure Add_Beside (Ticket : Natural; Bytes : Interfaces.Unsigned_64);

   --  The first model's room on the device, and what it takes of it: its
   --  matrices where they fit, the budget it was split to where they do
   --  not. What is left is what a model beside it may take, and a draft
   --  bigger than that is refused where it was stacked on top and ran the
   --  part out of memory at the first submission.
   --
   --  @param Room The room counted for the first model's matrices.
   --  @param Claimed What the first model's matrices take of it.
   procedure Claim (Room, Claimed : Interfaces.Unsigned_64);

   --  What a model beside the first may take: the room the first claimed
   --  from, less what it and the models beside it already take; the
   --  largest number where nothing was claimed, or the caller named the
   --  budget.
   --
   --  @return Bytes.
   function Room_Beside return Interfaces.Unsigned_64;

   --  A model closed: its bytes come off every later fitting, and the next
   --  model prepared is the first again once every model is gone. Nothing
   --  for a ticket of an earlier opening.
   --
   --  @param Ticket The model's ticket; nought after.
   procedure Forget_Model (Ticket : in out Natural);

   --  Whether a matrix copied to the device keeps its file's pages in the
   --  host's memory: see Products.Keep_File_Pages.
   --
   --  @param Keep True to keep them.
   procedure Keep_File_Pages (Keep : Boolean);

   --  Halves into the cache's copy as they are; see
   --  Products.Put_Cache_Halves. Ok False where the caller must go
   --  through Put_Cache.
   --
   --  @param At_Value Where in the cache's numbering the run begins.
   --  @param Halves The run.
   --  @param Ok True when it was moved.
   procedure Put_Cache_Halves
     (At_Value : Model_Runner.Numerics.Element_Count;
      Halves   : Model_Runner.Numerics.Half_Array;
      Ok       : out Boolean);

   --  And out of it; Ok False where the caller must go through Get_Cache.
   --
   --  @param At_Value Where in the cache's numbering the run begins.
   --  @param Halves The run read.
   --  @param Ok True when it was read.
   procedure Get_Cache_Halves
     (At_Value : Model_Runner.Numerics.Element_Count;
      Halves   : out Model_Runner.Numerics.Half_Array;
      Ok       : out Boolean);

   --  Give back every buffer kept for reuse; see Products.Drop_Spares.
   procedure Drop_Spares;

   --  How many matrices the device is reading where they already are.
   --
   --  @return Count taken rather than copied.
   function Imported return Natural;

   --  Whether this device was opened to read the weights where they lie.
   --
   --  Asked by the preparation, because the two ways of not copying a model
   --  are exclusive on the hardware this runs on: a device that takes the
   --  host's own pointer cannot be handed one into a mapped file -- the
   --  driver will not import pages it cannot pin -- so a caller who asked
   --  for that gets a model read into memory the device can take, and a
   --  caller who did not gets the file's pages and no copy at all.
   --
   --  @return True when the device was opened sharing the host's memory.
   function Shares_Host return Boolean;

   --  How many matrices have been given back to make room for others.
   --
   --  Zero for a model the device can hold. A number that rises with every
   --  token means the model does not fit and is being uploaded again as it
   --  is needed, which is correct and slow.
   --
   --  @return Count of matrices released to make room.
   function Given_Back return Natural;

   --  How many matrices have been copied to the device for one run alone
   --  and given back after it.
   --
   --  Zero for a model the device holds, and for every step that names a
   --  matrix as it was held; see Hold_Pair.
   --
   --  @return Count of such copies since the device opened.
   function Streamed_Copies return Natural;

   --  How many times a weight was copied to the device since it opened;
   --  see Products.Weight_Copies.
   --
   --  @return Count of copies.
   function Weight_Copies return Natural;

   --  How many layers went over as one sequence and how many did not,
   --  and why the first of those did not.
   --
   --  A layer the device will not take whole goes over in pieces instead
   --  -- a submission a step, its activation home between them -- or on
   --  the processor, and nothing said so: a session whose rows are
   --  narrower than the word the packing writes had every layer refused,
   --  and the run reported a device with the weights and the context on
   --  it, which is what it reports when the whole model runs there. The
   --  engine notes every layer's outcome; the run's report shows the
   --  counts, and the reason where any were refused.
   --  @enum Not_Handed No layer fallback reason has been recorded.
   --  @enum Shape_Handed The engine could not build an eligible whole-layer sequence.
   --  @enum Packed_Handed The packed cache layout prevented the whole-layer sequence.
   --  @enum Cache_Handed The required context cache was not resident on the device.
   --  @enum Blocks_Handed Other sessions held the cache blocks needed by this layer.
   --  @enum Room_Handed The device lacked room for the whole-layer sequence.
   --  @enum Refused_Handed The device sequence rejected the layer shape.
   type Handing is
     (Not_Handed, Shape_Handed, Packed_Handed, Cache_Handed, Blocks_Handed,
      Room_Handed, Refused_Handed);

   --  Hold the part's clock up for the next tenth of a second: a prompt
   --  is about to be read, and a part that has been idle sits at its lowest
   --  clock and takes longer than a short prompt does to climb out of it.
   --  The keeper is the one a split mixture uses; it is opened here the
   --  first time either asks, and asking again before it stops keeps it.
   procedure Hold_Clock;

   --  Hold_Clock for a prompt, but only the first the engine reads: then
   --  the part comes from its lowest clock with every pipeline still to be
   --  made, and Gemma 4 E4B's cold 110-token prompt read in 0.605 s held
   --  against 0.620. Every prompt after it is quicker left alone -- the
   --  keeper's rounds beside it cost more than the climb they save: E4B's
   --  22 tokens 0.088 s against 0.092 held, qwen3-8b's 21 0.151 against
   --  0.159, TinyLlama's 23 0.032 against 0.034, alternated.
   procedure Hold_Clock_For_Prompt;

   --  Record a whole-layer execution or its first fallback reason for reporting.
   --  @param Whole True where the whole layer went over as one sequence.
   --  @param Asked True where the device was asked, False where the
   --    engine's own check kept the layer back.
   --  @param Cache True where what kept it back was the context not being
   --    on the device -- a context past what one storage buffer holds
   --    there, or a device with no room for one -- which the engine knows
   --    and the sequence never hears about, having never been built.
   --  @param Held True where the context is not there for a reason of its
   --    own: every block of the cache is another session's, and none was
   --    cold enough to turn out. A run whose layers were handed back for
   --    that is one the device could have taken had it been asked sooner,
   --    which is a different thing from a context it will not hold at
   --    all, and the report said the same for both.
   --  @param Split True where the device ran the layer's front half and
   --    the processor its mixture of experts: the model's experts do not
   --    fit the device, the rest of it does.
   procedure Note_Layer
     (Whole : Boolean;
      Asked : Boolean := False;
      Cache : Boolean := False;
      Held  : Boolean := False;
      Split : Boolean := False);

   --  Batched products the device took on its matrix tile; see
   --  Platform.Device.Products.Tiled_Products.
   --
   --  @return Products recorded on the tile since the process began.
   function Tiled_Products return Natural;

   --  Batched products the device took on its row kernel, the tile
   --  refusing them.
   --
   --  @return Products recorded on the row kernel since the process began.
   function Untiled_Products return Natural;

   --  Return the number of layers recorded wholly on the device since its last open.
   --  @return Layers noted whole since the device was opened.
   function Layers_Whole return Natural;

   --  Return the number of layers handed back to the processor since the device was opened.
   --  @return Layers noted not whole since then.
   function Layers_Handed return Natural;

   --  Return the number of layers split between device attention and processor mixtures.
   --  @return Layers noted split since then: the front half on the
   --    device, the mixture on the processor.
   function Layers_Split return Natural;

   --  Return the first layer-handoff reason, or Not_Handed when no layer was handed back.
   --  @return Why the first of those was, or Not_Handed for none.
   function First_Handing return Handing;

   --  A stretch inside a block that holds something, and a list of them:
   --  the engine's names for what the products call the same.
   subtype Block_Run is
     Model_Runner.Platform.Device.Products.Block_Run;
   --  Occupied cache-block stretches passed to the platform device relocation operations.
   subtype Block_Runs is
     Model_Runner.Platform.Device.Products.Block_Runs;

   --  Move a block of the cache to another place in it, on the device.
   --
   --  What the packing moves a block with. The engine used to write the
   --  session's cache into the new place out of the host's copy, which
   --  meant reading back whatever the device owed that copy first and
   --  then sending the whole of what the session holds across the bus;
   --  the device copies it where it lies instead, and the
   --  half-precision copy beside it in the same submission.
   --
   --  Only the stretches of it that hold anything, which the caller says
   --  because only it knows how its cache is laid out: a session of a
   --  2,048-token context that has said twelve tokens holds twelve cells
   --  of every layer, and the rest of the block is the zeros it was made
   --  with.
   --
   --  @param From Where the block begins now, in elements.
   --  @param Into Where it is to begin, which must be below From.
   --  @param Runs What inside it to move, counted from the block's base.
   --  @param Halves True to move the same runs of the half-precision copy
   --    beside it, which an exact session's block has and a packed one
   --    uses only as scratch.
   --  @param Ok True when the move ran.
   procedure Move_Cache
     (From   : Model_Runner.Numerics.Element_Count;
      Into   : Model_Runner.Numerics.Element_Count;
      Runs   : Block_Runs;
      Halves : Boolean;
      Ok     : out Boolean);

   --  The same for a seat in the room of rings.
   --
   --  @param From Where the ring begins now, in elements.
   --  @param Into Where it is to begin, below From.
   --  @param Elements How long the ring is.
   --  @param Ok True when the move ran.
   procedure Move_State
     (From     : Model_Runner.Numerics.Element_Count;
      Into     : Model_Runner.Numerics.Element_Count;
      Elements : Model_Runner.Numerics.Element_Count;
      Ok       : out Boolean);

   --  Copy a run of the room of rings to another part of it, on the
   --  device: a hybrid session's checkpoint, kept beside its ring.
   --
   --  @param From Where the run begins, in elements.
   --  @param Into Where the copy is to begin; the two do not overlap.
   --  @param Elements How long the run is.
   --  @param Ok True when the copy ran.
   procedure Copy_State
     (From     : Model_Runner.Numerics.Element_Count;
      Into     : Model_Runner.Numerics.Element_Count;
      Elements : Model_Runner.Numerics.Element_Count;
      Ok       : out Boolean);

   --  Make linear states again from the records a check left in their
   --  place, as Products.Replay_States says.
   --
   --  @param Base Where slot nought's states begin, in elements.
   --  @param Records Where slot nought's records begin, in elements.
   --  @param Every How far apart the ring's slots are, in elements.
   --  @param Slots How many slots the ring has.
   --  @param From The position whose slot holds the state to begin from.
   --  @param Count How many records to carry it through.
   --  @param Heads How many heads of a hundred and twenty-eight a slot's
   --    states are.
   --  @param All_Slots Whether every state made is written, or the last.
   --  @param Ok True when it ran.
   procedure Replay_States
     (Base      : Model_Runner.Numerics.Element_Count;
      Records   : Model_Runner.Numerics.Element_Count;
      Every     : Model_Runner.Numerics.Element_Count;
      Slots     : Natural;
      From      : Natural;
      Count     : Natural;
      Heads     : Natural;
      All_Slots : Boolean;
      Ok        : out Boolean);

   --  Report whether the device can replay recorded recurrent states during checking.
   --  @param Head The linear layers' head width.
   --  @return Whether a check on the device may leave records in place of
   --    the states it passes: the device can make them again.
   function Replays_States (Head : Natural) return Boolean;

   --  Note that a block of the cache, or a seat in the room of rings, was
   --  moved to close a gap below it.
   --
   --  Both are placed at the first gap that holds them and given back in
   --  whatever order the sessions holding them close, so a gap a larger
   --  one cannot use is room kept for nobody. Rather than grow, the
   --  places are packed forward -- which costs the cache or the ring
   --  written where it now is, as a session turned out of one pays.
   --
   --  @param Ring True for a seat in the room of rings, False for a block
   --    of the cache.
   procedure Note_Moved (Ring : Boolean := False);

   --  Return the number of cache blocks moved since the device was opened.
   --  @return Blocks of the cache moved since the device was opened.
   function Blocks_Moved return Natural;

   --  Return the number of recurrent-state ring slots moved since the device was opened.
   --  @return Seats in the room of rings moved since then.
   function Rings_Moved return Natural;

   --  Attend a generated token out of the half-precision copy of the
   --  cache, or out of the cache proper.
   --
   --  What --kv-cache f16 means on the device: the device keeps every
   --  position in both precisions already, and a token's attention at a
   --  long context is the bytes of keys and values it reads. The host's
   --  copy of record stays exact. Off, a token reads the cache proper,
   --  at the precision its answer is published in.
   --
   --  Task safety: run from one task, before the sequences it should
   --  govern.
   --
   --  @param On True to read the copy.
   procedure Attend_In_Halves (On : Boolean);

   --  Have a check round's Q4_K walks multiply as integers, over their
   --  activations rounded to bytes, as --arith int8 has the processor's
   --  products do; Rounds_Feed_Forward does so for the gate and up only,
   --  as --arith mixed leaves the attention whole. See
   --  Products.Round_Walks.
   --
   --  Task safety: run from one task, before the sequences it should
   --  govern.
   --
   --  @param Rounding Which walks round.
   procedure Round_Walks
     (Rounding : Model_Runner.Platform.Device.Products.Walk_Rounding);

   --  Which walks round, as the device can honour it.
   --
   --  @return Rounds_None where the device is not open or has no integer
   --    walks.
   function Rounds_Walks
     return Model_Runner.Platform.Device.Products.Walk_Rounding;

   --  Whether a generated token attends out of the half-precision copy.
   --
   --  @return True after Attend_In_Halves said so, where the device has
   --    the kernels for it.
   function Attends_In_Halves return Boolean;

   --  Whether a batch attends in binary32, off the matrix instruction
   --  whose operand is half precision: through the kernel that reads the
   --  cache proper, as a head the instruction cannot take does anyway.
   --  For a caller whose blends go through many blocks in a row, where
   --  the halves compound. Costs the instruction's speed on the batch.
   --
   --  Task safety: run from one task, around the calls it should govern,
   --  and set back after them: a session's prompt wants the instruction.
   --
   --  @param On True to attend in binary32.
   procedure Attend_Exactly (On : Boolean);

   --  Whether a batch attends off the matrix instruction.
   --
   --  @return True after Attend_Exactly said so and a device is open.
   function Attends_Exactly return Boolean;

   --  Keep a timeline of every sequence the device runs, or stop.
   --
   --  Every sequence from then on is stamped by the device's own clock,
   --  step by step, and the intervals are summed by the shape of the
   --  sequence -- the same steps at the same widths, run for a number of
   --  positions within the same doubling -- so that a layer run forty
   --  times a token and a hundred tokens over is one line a step rather
   --  than four thousand.
   --  Timeline_Report says what was summed. Turning it on empties the sums.
   --
   --  A device whose compute queue writes no timestamps keeps none, and
   --  the report says so.
   --
   --  Task safety: run from one task, before the sequences it should see.
   --
   --  @param On True to keep one, False to stop.
   procedure Keep_Timeline (On : Boolean);

   --  What the timeline kept, one shape at a time.
   --
   --  A heading a shape -- how many runs, how many steps, how many
   --  positions or what range of them, and the mean microseconds a run
   --  cost the device from its first dispatch to its last -- then a line
   --  a step with the mean microseconds and the share of the run it was,
   --  and last the whole: the milliseconds the device was busy across
   --  every run, which against a wall clock is the host's share. See
   --  Products.Timeline for what a step's interval means where steps
   --  overlap.
   --
   --  @return The report, or a line saying nothing was kept.
   function Timeline_Report return String;

   --  How many bytes of context the device is holding.
   --
   --  A device holding the weights and not the context is a device that
   --  computes the products there and hands attention back, and the only
   --  sign of it from outside is a run spending processor time it should
   --  not need. This program could report the first and not the second, and
   --  a figure that halved with no cause found is what made that a gap
   --  worth closing rather than an omission.
   --
   --  @return Bytes of key and value cache resident, or zero for none.
   function Cached_Bytes return Interfaces.Unsigned_64;

   --  And the room a hybrid's rings of states are seated in, which is
   --  the other thing a session holds there: every linear layer's
   --  memories and states for as many slots as it keeps, a ring a
   --  session, and nothing said how much.
   --
   --  @return Bytes of that room, or zero where none is taken.
   function State_Room_Bytes return Interfaces.Unsigned_64;

   --  How many values that cache holds room for, keys and values
   --  together: what Reserve_Cache was last asked for and met. Not the
   --  bytes over four -- the bytes hold a half-precision copy past the
   --  values as well -- so a caller placing something of its own past
   --  what the sessions hold counts from this.
   --
   --  @return Values the cache holds room for, or zero for none.
   function Cached_Elements return Model_Runner.Numerics.Element_Count;

   --  One matrix-vector product, on the device.
   --
   --  @param Weight Weight view; must be binary32.
   --  @param Vector Input vector of Weight's column count.
   --  @param Target Receives Weight's row count.
   --  @param Cancel Stop request to watch, or null for none. Asked before
   --    anything reaches the device and between slices of the wait for it
   --    to finish; answered with Generation_Cancelled once the dispatch is
   --    done there, which it must be, because a dispatch cannot be taken
   --    back and its buffers belong to the device until the fence says
   --    otherwise. Cancellation is checked between layers everywhere else
   --    in this program, and a layer on a device is these waits, so a wait
   --    that could not be interrupted was the longest a stop request went
   --    unanswered.
   --  @param Status Success, Backend_Unsupported_Format when the view is not
   --    binary32, Lifecycle_Invalid_State when no device is open, or
   --    Tensor_Shape_Mismatch.
   procedure Dispatch
     (Weight : Model_Runner.Tensors.View;
      Vector : Model_Runner.Tensors.Real_Array_Access;
      Target : Model_Runner.Tensors.Real_Array_Access;
      Status : out Model_Runner.Errors.Error_Info;
      Cancel : Model_Runner.Cancellation.Token_Reference := null);

   --  Make room on the device for a key-and-value cache and keep it.
   --
   --  A model's largest runtime allocation, put where attention can read it
   --  without any of it crossing the interface for every position that
   --  attends to it. Asking for no more than is already held does nothing,
   --  so a caller may say it every layer.
   --
   --  @param Elements How many values, keys and values together.
   --  @param Copy_Upto How far into that the half-precision copy must
   --    reach, in elements: the highest element anything here will read a
   --    half of. A block whose session keeps an exact cache has a half of
   --    every element of it; one kept packed has no copy of itself and
   --    uses the copy only as the room a layer's rows unpack into, at the
   --    block's front. Nought where nothing reads halves, and then no copy
   --    is taken at all.
   --  @param Ok True when the room is there.
   --  @param Allow_Copy_Only Where the cache proper alone would not fit one
   --    storage buffer but its half-precision copy would, keep only the
   --    copy; the caller states this where nothing reads the cache proper.
   --  @param Keys_Upto Where the keys end and the values begin in the
   --    copy, in halves, so that a copy past one buffer is split there.
   --    Zero asks for no split.
   --  @param Front Elements at the front that hold a paged cache's tables
   --    rather than rows: with the copy allowed and halves read, only the
   --    copy and this front are kept. Nought for none.
   --  @param Scratch The room is for rows only the caller reads, and only
   --    until it next gives the device up -- a picture's or a recording's,
   --    placed past Cache_Claimed -- so it does not move Cache_Claimed.
   procedure Reserve_Cache
     (Elements        : Model_Runner.Numerics.Element_Count;
      Copy_Upto       : Model_Runner.Numerics.Element_Count;
      Ok              : out Boolean;
      Allow_Copy_Only : Boolean := False;
      Keys_Upto       : Model_Runner.Numerics.Element_Count := 0;
      Front           : Model_Runner.Numerics.Element_Count := 0;
      Scratch         : Boolean := False);

   --  How far into the cache the sessions' rows may reach: the furthest a
   --  reservation not for scratch asked for and was met, since the cache
   --  was last released. The cache itself may be larger -- a reservation
   --  that grows it takes a quarter more, and scratch is past this -- and
   --  a session's pages grow into that room without the cache growing,
   --  so scratch placed past Cached_Elements once and found there again
   --  can be under a session's rows by then; placed here it is not.
   --
   --  @return Elements the sessions may hold rows up to, or zero.
   function Cache_Claimed return Model_Runner.Numerics.Element_Count;

   --  The second copy of a paged cache, for the layers whose pages one
   --  storage buffer does not hold: the cache's numbering at or past
   --  Second_Copy is its, and a page table named with Second_Table added
   --  is read against it. See Platform.Device.Products.
   Second_Copy  : constant := 2 ** 32;
   --  Page-table marker selecting the second device cache copy.
   Second_Table : constant := 2 ** 30;

   --  Make the second copy hold Copy_Upto halves from its front.
   --
   --  @param Copy_Upto Halves it must hold.
   --  @param Ok True when it does.
   procedure Reserve_Second_Cache
     (Copy_Upto : Model_Runner.Numerics.Element_Count;
      Ok        : out Boolean);

   --  How many bytes one storage buffer may hold here, which is what
   --  bounds a session's context: the cache is one buffer, binary32 with
   --  a half-precision copy after it, and a context past the bound is
   --  refused rather than bound -- the allocation goes through, the
   --  descriptor naming a range past it does not, and every read out of
   --  it is undefined. A caller that knows what its context will take can
   --  say so before the run rather than leave the reader to infer it from
   --  a run that was slower than it looked.
   --
   --  @return The bound in bytes, or zero where no device is open or the
   --    device states none.
   function Cache_Bound return Interfaces.Unsigned_64;

   --  Give the device's cache back, both buffers of it, once no session
   --  holds a block of it.
   --
   --  A reserve only ever grows, so a run that opened a long-context
   --  session and closed it left the device holding that cache -- on a
   --  part that shares the host's memory, the machine's memory held for
   --  a session that is gone, and a later model refused for want of it.
   --  The engine says when the last block has been given up; nothing
   --  here can tell on its own, a block being kept for a session that
   --  may come back.
   procedure Release_Cache;

   --  And the room a hybrid's rings of states are seated in, once no
   --  session is seated in it: the same rule and the same reason, a room
   --  that grew to hold every seated ring and never shrank.
   procedure Release_State_Room;

   --  Zero a run of that room, on the device: a seat taken again holds
   --  the ring the session before it left, and a session with nothing
   --  committed has a ring of nothing to put there.
   --
   --  @param At_Value Where the run begins, in elements.
   --  @param Count How many elements.
   --  @param Ok True when it was zeroed.
   procedure Clear_State
     (At_Value : Model_Runner.Numerics.Element_Count;
      Count    : Model_Runner.Numerics.Element_Count;
      Ok       : out Boolean);

   --  How many bytes of one storage buffer a context of this many
   --  elements would take on the device: four an element, the cache
   --  proper being one buffer and its half-precision copy another of two
   --  bytes an element. What bounds a context is the larger of the two,
   --  which is the cache proper.
   --
   --  @param Elements Values, keys and values together.
   --  @return Bytes of the buffer that decides.
   function Cache_Bytes_For
     (Elements : Model_Runner.Numerics.Element_Count)
      return Interfaces.Unsigned_64;

   --  Write a round's per-row table into that cache.
   --
   --  @param At_Value Where the table begins, in elements.
   --  @param Words Two a row: where the row has got to, and where its
   --    cache begins.
   --  @param Ok True when it was written.
   procedure Put_Table
     (At_Value : Model_Runner.Numerics.Element_Count;
      Words    : Word_List;
      Ok       : out Boolean);

   --  Whether a batch of this many positions attends through the matrix
   --  instruction, which reads the cache's half-precision copy alone.
   --
   --  @param Positions How many positions attend at once.
   --  @param Head_Size How wide a query head is.
   --  @param Value_Size How wide a value head is.
   --  @return False where no device is open or it would take another
   --    kernel.
   function Attends_By_Matrix
     (Positions  : Natural;
      Head_Size  : Natural;
      Value_Size : Natural) return Boolean;

   --  Wait for everything in flight on the device; see Products.Finish_All.
   --
   --  @param Ok False where no device is open, a submission failed or the
   --    device stalled.
   procedure Finish_All (Ok : out Boolean);

   --  Where Put_Cache would write a run; see Products.Cache_Places. Both
   --  Null_Address where no device is open.
   --
   --  @param At_Value Where in the cache the run begins.
   --  @param Count How many values.
   --  @param Proper Count binary32 values in the cache proper, or none.
   --  @param Copy Count halves in its half-precision copy, or none.
   procedure Cache_Places
     (At_Value : Model_Runner.Numerics.Element_Count;
      Count    : Model_Runner.Numerics.Element_Count;
      Proper   : out System.Address;
      Copy     : out System.Address);

   --  Write one position's keys or values into that cache.
   --
   --  @param At_Value Where in the cache the run begins.
   --  @param Values What to write.
   --  @param Ok True when it was written.
   procedure Put_Cache
     (At_Value : Model_Runner.Numerics.Element_Count;
      Values   : Model_Runner.Tensors.Real_Array;
      Ok       : out Boolean);

   --  Write bytes into that cache as they are: a packed session's rows and
   --  scales, which the packed attention kernel reads back.
   --
   --  @param At_Byte Where in the cache the bytes go, in bytes.
   --  @param Data What to write.
   --  @param Ok True when it was written.
   procedure Put_Cache_Bytes
     (At_Byte : Interfaces.Unsigned_64;
      Data    : Model_Runner.Bytes.Byte_Array;
      Ok      : out Boolean);

   --  And bytes back out of it: a packed session's rows and scales the
   --  device packed itself, read into the host's copy once a token or a
   --  batch is done.
   --
   --  @param At_Byte Where in the cache the bytes begin, in bytes.
   --  @param Data Receives what is there.
   --  @param Ok True when it was read.
   procedure Get_Cache_Bytes
     (At_Byte : Interfaces.Unsigned_64;
      Data    : out Model_Runner.Bytes.Byte_Array;
      Ok      : out Boolean);

   --  Whether the device has the kernel that attends over a packed cache.
   --
   --  @return True when Attend_Packed can run.
   function Attends_Packed return Boolean;

   --  And whether that kernel reads heads of this shape. It reads four
   --  elements of a row at a time out of one word, so a head is a whole
   --  number of fours, and it keeps room for a value head of 256 at
   --  most. A model whose heads are another shape keeps its packed cache
   --  on the processor and attends there: the answer is the same for
   --  every layer, since a model's heads are one shape, so a caller may
   --  ask once rather than find out a layer at a time.
   --
   --  @param Head_Size Elements a key head holds.
   --  @param Value_Size Elements a value head holds.
   --  @return True where the kernel is here and reads them.
   function Attends_Packed_Heads
     (Head_Size : Natural; Value_Size : Natural) return Boolean;

   --  The widest head the device's attention keeps room for, packed or
   --  exact. A model whose heads are wider attends on the processor,
   --  every layer, whatever its cache is kept in -- a kernel that wrote
   --  past what it kept would be worse than one that says no.
   --
   --  @return The width in elements, or zero where no device is open.
   --  Whether the device attends an absorbed latent of this shape, its key
   --  past Attention_Head_Room: the room does not bound a session that
   --  attends one.
   --
   --  @param Head_Size Elements the latent's key holds.
   --  @param Value_Size Elements its value holds.
   --  @param Group_Size Query heads reading it.
   --  @return True where the device is up and takes it.
   function Attends_Latent_Heads
     (Head_Size, Value_Size, Group_Size : Natural) return Boolean;

   --  The widest value head the packed cache's kernel attends over on the
   --  device, nought where no device is open.
   --
   --  @return Elements a value head may hold.
   function Attention_Head_Room return Natural;

   --  Attend over a cache kept packed on the device -- a byte an element
   --  with a scale a row, or a nibble an element with a scale a block of
   --  thirty-two -- as Attend does over the exact one. The rows' bases
   --  are in bytes and the scales' in floats of the cache buffer.
   --
   --  @param K_Bits Eight or four, for the keys.
   --  @param V_Bits The same for the values, which may differ.
   --  @param Query The queries, Positions of them, a head after the other.
   --  @param Heads How many heads.
   --  @param Head_Size How wide a query head is.
   --  @param Value_Size How wide a value head is.
   --  @param Group_Size How many heads share one group of keys and values.
   --  @param First First cached position the first of them may look at.
   --  @param Last Last cached position the first of them may look at.
   --  @param K_Bytes Where the packed keys begin, in bytes.
   --  @param V_Bytes Where the packed values begin, in bytes.
   --  @param KV_Width How wide a row of keys is, in elements.
   --  @param V_Width How wide a row of values is, in elements.
   --  @param KS_At Where the key scales begin, in floats.
   --  @param VS_At Where the value scales begin, in floats.
   --  @param K_Blocks Scales a row of keys.
   --  @param V_Blocks Scales a row of values.
   --  @param Scale What a score is multiplied by.
   --  @param Cap The bound on a score, or zero for none.
   --  @param Target Receives the blend, Positions of them.
   --  @param Ok True when the blend was computed on the device.
   --  @param Positions How many queries, one after the other.
   --  @param Window This layer's sliding window, or zero for none.
   --  @param Causal True where a position may see only what precedes it.
   --  @param Max_Bias How steeply a head's attention falls off with
   --    distance, or zero for none.
   --  @param K_Codec Meaning of the packed key codes.
   --  @param V_Codec Meaning of the packed value codes.
   --  @param Relative_At Optional cache metadata: four uint32 words (relative
   --    width, extent, cache origin, absolute table offset), followed by
   --    Positions*Heads coefficient rows then Positions*Heads sink values.
   --    Zero preserves ordinary packed attention. Sinks join with score zero
   --    while learned sinks are subtracted from position scores.
   procedure Attend_Packed
     (K_Bits     : Positive;
      V_Bits     : Positive;
      Query      : Model_Runner.Tensors.Real_Array;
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
      Target     : out Model_Runner.Tensors.Real_Array;
      Ok         : out Boolean;
      Positions  : Natural := 1;
      Window     : Natural := 0;
      Causal     : Boolean := True;
      Max_Bias   : Model_Runner.Numerics.Real := 0.0;
      K_Codec    : Model_Runner.Platform.Device.Products.Cache_Codec :=
        Model_Runner.Platform.Device.Products.Scaled_Integer_Cache;
      V_Codec    : Model_Runner.Platform.Device.Products.Cache_Codec :=
        Model_Runner.Platform.Device.Products.Scaled_Integer_Cache;
      Relative_At : Natural := 0);

   --  And back out of it, which is how the host's copy of the cache is
   --  brought up to date after a batch the device took whole.
   --
   --  A layer's keys and values used to come back through the result
   --  buffer step by step, because the host keeps a copy for a session
   --  that later runs on the processor. They are already in the cache the
   --  device holds; this reads them from there once a batch instead of
   --  once a layer, which is the same bytes and none of the waiting.
   --
   --  @param At_Value Where in the cache to read from.
   --  @param Values Receives what is there.
   --  @param Ok True when it was read.
   procedure Get_Cache
     (At_Value : Model_Runner.Numerics.Element_Count;
      Values   : out Model_Runner.Tensors.Real_Array;
      Ok       : out Boolean);

   --  The activation a layer carried out, brought home: for a caller
   --  that cannot hand the next layer over after all, whose host copy is
   --  the layer before's.
   --
   --  @param Into Receives the activation, Count positions of its width.
   --  @param Ok True when it was read.
   procedure Fetch_Carried
     (Into : out Model_Runner.Tensors.Real_Array;
      Ok   : out Boolean);

   --  One position's product left on the device as the activation the next
   --  sequence carries in (Whole_Layer's Carry_In), and not waited for: a
   --  block's input projected where the block reads it.
   --
   --  @param Weight The matrix.
   --  @param Vector The position's input, Weight's columns.
   --  @param Ok True when it was handed over.
   procedure Project_Carried
     (Weight : Model_Runner.Tensors.View;
      Vector : Model_Runner.Tensors.Real_Array;
      Ok     : out Boolean);

   --  Whether the device has the kernels a hybrid's linear layer takes
   --  whole: the convolution and the rule.
   --
   --  @return True where the engine made both pipelines.
   function Runs_Linear return Boolean;

   --  A linear layer's geometry and its place in the ring, as Whole_Layer
   --  takes it: the products' own type, named here so the engine reads
   --  no platform package.
   subtype Linear_Shape is
     Model_Runner.Platform.Device.Products.Linear_Shape;

   --  Room on the device for a hybrid's linear states and convolution
   --  memories, kept between calls as the cache is; what is there is
   --  carried over when it grows. A linear layer taken whole reads and
   --  writes its slot of it where the caller says, and the host's copy is
   --  what Get_State brings home.
   --
   --  @param Elements How many binary32 values, states and memories
   --    together.
   --  @param Ok True when the room is there.
   procedure Reserve_State
     (Elements : Model_Runner.Numerics.Element_Count;
      Ok       : out Boolean);

   --  Values into that room.
   --
   --  @param At_Value Where in the room, in elements.
   --  @param Values What to write.
   --  @param Ok False where there is no room or it is too small.
   procedure Put_State
     (At_Value : Model_Runner.Numerics.Element_Count;
      Values   : Model_Runner.Tensors.Real_Array;
      Ok       : out Boolean);

   --  And back out of it.
   --
   --  @param At_Value Where in the room, in elements.
   --  @param Values Receives what is there.
   --  @param Ok False where there is no room or it is too small.
   procedure Get_State
     (At_Value : Model_Runner.Numerics.Element_Count;
      Values   : out Model_Runner.Tensors.Real_Array;
      Ok       : out Boolean);

   --  One position attending to the cache the device holds.
   --
   --  Only the queries go over and only the blend comes back. The arguments
   --  are the ones the processor's own attention takes, so the two read side
   --  by side.
   --
   --  @param Query This position's queries, one head after another.
   --  @param Heads How many heads.
   --  @param Head_Size How wide a query head is.
   --  @param Value_Size How wide a value head is.
   --  @param Group_Size How many heads share one group of keys and values.
   --  @param First First cached position that may be looked at.
   --  @param Last Last cached position that may be looked at.
   --  @param K_Base Where this layer's keys begin.
   --  @param V_Base Where this layer's values begin.
   --  @param KV_Width How far apart one position's keys are from the next.
   --  @param V_Width How far apart one position's values are from the next.
   --  @param Scale What a score is multiplied by.
   --  @param Cap The bound on a score, or zero for none.
   --  @param Max_Bias How steeply a head's attention falls off with
   --    distance, or zero for a model told where a token is otherwise.
   --  @param Target Receives Positions blends, each one head after
   --    another.
   --  @param Ok True when the device computed it.
   --  @param Positions How many positions attend in this call. One while
   --    generating; the whole batch while a prompt is evaluated, whose
   --    queries follow one another in Query and whose blends follow one
   --    another in Target. Position p of the batch looks back to Last + p.
   --  @param Window How wide this layer's sliding window is, or zero where
   --    it does not slide one. A batch needs it because First can only
   --    speak for one position and a window moves with each of them.
   --  @param Causal True where a position may see only what precedes it,
   --    which is every model that generates. False where it sees the whole
   --    text, and every position then attends to Last rather than to Last
   --    plus its own place in the batch.
   procedure Attend
     (Query      : Model_Runner.Tensors.Real_Array;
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
      Target     : out Model_Runner.Tensors.Real_Array;
      Ok         : out Boolean;
      Positions  : Natural := 1;
      Window     : Natural := 0;
      Causal     : Boolean := True;
      Max_Bias   : Model_Runner.Numerics.Real := 0.0);

   --  A packed session's block on the device, as Products describes it:
   --  what the fused sequences below are given so that their attention
   --  step reads the packed kernel rather than the exact one.
   subtype Packed_Cache is Model_Runner.Platform.Device.Products.Packed_Cache;

   --  Explicit device cache encoding, independent of stored code width.
   subtype Cache_Codec is Model_Runner.Platform.Device.Products.Cache_Codec;
   --  Scaled integer key/value cache encoding.
   Scaled_Integer_Cache : constant Cache_Codec :=
     Model_Runner.Platform.Device.Products.Scaled_Integer_Cache;
   --  Unscaled OCP E4M3FN key/value cache encoding.
   OCP_E4M3_Cache : constant Cache_Codec :=
     Model_Runner.Platform.Device.Products.OCP_E4M3_Cache;
   --  Transformed four-bit key/value cache encoding.
   Transformed_Four_Bit_Cache : constant Cache_Codec :=
     Model_Runner.Platform.Device.Products.Transformed_Four_Bit_Cache;

   --  The Packed_Cache and Packing_Shape code for unscaled OCP E4M3FN
   --  bytes, distinct from scaled q8's eight.
   E4M3_Cache_Code : constant Positive :=
     Model_Runner.Platform.Device.Products.E4M3_Cache_Code;

   --  A cache the exact kernels read.
   Not_Packed : constant Packed_Cache :=
     Model_Runner.Platform.Device.Products.Not_Packed;

   --  How a whole layer packs the keys or the values it places, for a
   --  packed session, as Products describes it.
   subtype Packing_Shape is
     Model_Runner.Platform.Device.Products.Packing_Shape;

   --  Rows placed as they are.
   Not_Packing : constant Packing_Shape :=
     Model_Runner.Platform.Device.Products.Not_Packing;

   --  A packed layer unpacked into the half-precision copy for a batch's
   --  attention through the matrix instruction, as Products describes it.
   subtype Unpacking_Shape is
     Model_Runner.Platform.Device.Products.Unpacking_Shape;

   --  No unpacking.
   Not_Unpacked : constant Unpacking_Shape :=
     Model_Runner.Platform.Device.Products.Not_Unpacked;

   --  Attend, and project the blend, in one submission.
   --
   --  A layer's attention and the matrix that reads its result are two
   --  submissions with a round trip between them: the blend comes back to
   --  the host only to be sent again as the projection's activation. Named
   --  together they are one command buffer, one fence, and a blend that
   --  never leaves the device -- a call costs 82.7 microseconds before it
   --  computes anything, and a run generating pays that once a layer a
   --  token.
   --
   --  The arithmetic is the same either way, and a test says so rather than
   --  this comment: attention recorded into a sequence is compared against
   --  attention submitted on its own, on the same cache with the same
   --  queries.
   --
   --  @param Query The queries, one position after another.
   --  @param Heads How many heads.
   --  @param Head_Size How wide a query head is.
   --  @param Value_Size How wide a value head is.
   --  @param Group_Size How many heads share one group of keys and values.
   --  @param First First cached position the first position may look at.
   --  @param Last Last cached position the first position may look at.
   --  @param K_Base Where the keys begin.
   --  @param V_Base Where the values begin.
   --  @param KV_Width How far apart one position's keys are from the next.
   --  @param V_Width How far apart one position's values are from the next.
   --  @param Scale What a score is multiplied by.
   --  @param Cap The bound on a score, or zero for none.
   --  @param Max_Bias How steeply a head's attention falls off with
   --    distance, or zero for a model told where a token is otherwise.
   --  @param Weight The matrix the blend is projected through.
   --  @param Into Receives the projection, Positions * Weight.Rows values.
   --  @param Ok True when the device computed both.
   --  @param Positions How many positions attend, which is also how many
   --    activations the projection is given.
   --  @param Window This layer's sliding window, or zero for none.
   --  @param Causal True where a position may see only what precedes it,
   --    which is every model that generates. False where it sees the whole
   --    text, and every position then attends to Last rather than to Last
   --    plus its own place in the batch.
   --  @param Packed The session's packed block, where it has one, which
   --    the attention step then reads with the packed kernel; K_Base and
   --    V_Base go unread.
   --  @param Sinks_At Where the heads' sinks begin in the cache, in
   --    elements, for a layer that has them; zero for none.
   --  @param Pages_At A cache in pages rather than in blocks: where the
   --    batch's page table for this layer begins, in elements, a word a
   --    page; K_Base and V_Base are then offsets inside a page. A round's
   --    rows carry their own tables in the per-row table, where a block's
   --    base was. Zero with Page_Shift for a cache in blocks.
   --  @param Page_Shift The page's width in positions, as a shift, or
   --    zero for a cache in blocks.
   procedure Attend_And_Project
     (Query      : Model_Runner.Tensors.Real_Array;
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
      Weight     : Model_Runner.Tensors.View;
      Into       : Model_Runner.Tensors.Real_Array_Access;
      Ok         : out Boolean;
      Positions  : Natural := 1;
      Window     : Natural := 0;
      Causal     : Boolean := True;
      Max_Bias   : Model_Runner.Numerics.Real := 0.0;
      Packed     : Packed_Cache := Not_Packed;
      Sinks_At   : Natural := 0;
      Pages_At   : Natural := 0;
      Page_Shift : Natural := 0);

   --  A layer's second half, in one submission rather than two.
   --
   --  Attention, the projection that reads it, the residual join, the
   --  normalization, the two arms of the gated feed-forward, their
   --  combination, the projection down and the second join -- nine steps
   --  that used to be two submissions with the host joining and normalizing
   --  in between. A submission is a submit and a wait on a fence, and a
   --  generated token made sixty-seven of them; this is one of the three a
   --  layer made.
   --
   --  The activation is the queries and the residual, one after the other,
   --  because the joins need the residual and Run is given one array.
   --
   --  @param Query The rotated queries, Positions of them.
   --  @param Residual The layer's input, Positions of them, which the
   --    first join adds to; the second adds to what the first wrote.
   --  @param Heads How many heads.
   --  @param Head_Size How wide a query head is.
   --  @param Value_Size How wide a value head is.
   --  @param Group_Size How many heads share one group of keys and values.
   --  @param First First cached position the first position may look at.
   --  @param Last Last cached position the first position may look at.
   --  @param K_Base Where the keys begin.
   --  @param V_Base Where the values begin.
   --  @param KV_Width How far apart one position's keys are from the next.
   --  @param V_Width How far apart one position's values are from the next.
   --  @param Scale What a score is multiplied by.
   --  @param Cap The bound on a score, or zero for none.
   --  @param Weight The matrix the blend is projected through.
   --  @param Positions How many positions the layer is given.
   --  @param Norm_Weight The feed-forward normalization's weight.
   --  @param Epsilon The floor under its mean square.
   --  @param Gate The gating arm of the feed-forward.
   --  @param Up The other arm, which the gate multiplies.
   --  @param Down The projection back down to the layer's width.
   --  @param Unit Which unit the combination applies.
   --  @param Into Receives the layer's output, Positions of them.
   --  @param Ok False when the device did not run it, which leaves the
   --    caller to do the whole of it as it did before.
   --  @param Window This layer's sliding window, or zero for none.
   --  @param Causal True where a position may see only what precedes it.
   --  @param Max_Bias How steeply a head's attention falls off with
   --    distance, or zero for a model told where a token is otherwise.
   --  @param Packed The session's packed block, where it has one, which
   --    the attention step then reads with the packed kernel; K_Base and
   --    V_Base go unread.
   --  @param Sinks_At Where the heads' sinks begin in the cache, in
   --    elements, for a layer that has them; zero for none.
   --  @param Alpha The clamped gate's slope, where Unit is three.
   --  @param Limit The clamped gate's limit, where Unit is three.
   --  @param Pages_At A cache in pages rather than in blocks: where the
   --    batch's page table for this layer begins, in elements, a word a
   --    page; K_Base and V_Base are then offsets inside a page. A round's
   --    rows carry their own tables in the per-row table, where a block's
   --    base was. Zero with Page_Shift for a cache in blocks.
   --  @param Page_Shift The page's width in positions, as a shift, or
   --    zero for a cache in blocks.
   --  @param Cancel Stops the wait for the submission, as a cancel and not
   --    a redo on the host; null waits it out.
   procedure Attend_And_Feed
     (Query       : Model_Runner.Tensors.Real_Array;
      Residual    : Model_Runner.Tensors.Real_Array;
      Heads       : Natural;
      Head_Size   : Natural;
      Value_Size  : Natural;
      Group_Size  : Natural;
      First       : Natural;
      Last        : Natural;
      K_Base      : Model_Runner.Numerics.Element_Count;
      V_Base      : Model_Runner.Numerics.Element_Count;
      KV_Width    : Natural;
      V_Width     : Natural;
      Scale       : Model_Runner.Numerics.Real;
      Cap         : Model_Runner.Numerics.Real;
      Weight      : Model_Runner.Tensors.View;
      Norm_Weight : Model_Runner.Tensors.Real_Array;
      Epsilon     : Model_Runner.Numerics.Real;
      Gate        : Model_Runner.Tensors.View;
      Up          : Model_Runner.Tensors.View;
      Down        : Model_Runner.Tensors.View;
      Unit        : Natural;
      Into        : Model_Runner.Tensors.Real_Array_Access;
      Ok          : out Boolean;
      Positions   : Natural := 1;
      Window      : Natural := 0;
      Causal      : Boolean := True;
      Max_Bias    : Model_Runner.Numerics.Real := 0.0;
      Packed      : Packed_Cache := Not_Packed;
      Sinks_At    : Natural := 0;
      Alpha : Model_Runner.Numerics.Real := 0.0;
      Limit : Model_Runner.Numerics.Real := 0.0;
      Pages_At   : Natural := 0;
      Page_Shift : Natural := 0;
      Cancel     : Model_Runner.Cancellation.Token_Reference := null);

   --  Several products of the same activation, in one submission.
   --
   --  A layer's queries, keys and values are three matrices read against one
   --  normalized input, and the gate and up projection of a gated
   --  feed-forward are two more; nothing between any of them waits for
   --  anything. Sent one at a time they cost an upload of that input, a
   --  command buffer, a submission and a fence each; sent together they cost
   --  one of each and a dispatch apiece.
   --
   --  The matrices must agree about how wide the activation is, which they do
   --  by construction: they all read the same one. They may differ in every
   --  other way, and for the architectures that fuse their projections into
   --  one tensor they are several views of it.
   --
   --  A caller with no device, or one whose device refuses, gets the same
   --  diagnostics the single dispatch gives.
   --
   --  @param Weights The matrices, in the order their results are wanted.
   --  @param Vector The activation all of them read.
   --  @param Into Receives each matrix's result, one array apiece and in the
   --    same order.
   --  @param Status Success, or why not.
   --  @param Cancel Token a caller may set to ask for a stop.
   --  @param Apart Where each matrix's vector begins, in elements, as a
   --    stride: the first reads from the front, the second from Apart, and
   --    so on. Zero is every matrix reading the same activation whole,
   --    which is what a layer's queries, keys and values are.
   --
   --    It is here for a mixture, whose chosen experts each project a
   --    vector of their own down -- so the products differ in their input
   --    as well as their matrix. Laid end to end in one activation they are
   --    still one submission, which is the whole point of a group.
   procedure Dispatch_Group
     (Weights : Model_Runner.Tensors.View_Group;
      Vector  : Model_Runner.Tensors.Real_Array_Access;
      Into    : Model_Runner.Tensors.Target_Group;
      Status  : out Model_Runner.Errors.Error_Info;
      Cancel  : Model_Runner.Cancellation.Token_Reference := null;
      Apart   : Model_Runner.Numerics.Element_Count := 0);

   --  Several products of the same batch, in one submission: Dispatch_Group
   --  for Count vectors, each matrix's Count answers copied straight to its
   --  own array. A batch's queries, keys and values read one normalized
   --  input, which then goes over once rather than once a matrix.
   --
   --  @param Weights The matrices, in the order their results are wanted.
   --  @param Vectors Count activations of the matrices' common width, one
   --    after another.
   --  @param Count How many.
   --  @param Into Receives each matrix's Count results, one array apiece and
   --    in the same order, each with room for its rows times Count.
   --  @param Status Success, or why not, as Dispatch_Group says it.
   --  @param Cancel Token a caller may set to ask for a stop.
   procedure Dispatch_Batch_Group
     (Weights : Model_Runner.Tensors.View_Group;
      Vectors : Model_Runner.Tensors.Real_Array_Access;
      Count   : Model_Runner.Numerics.Element_Count;
      Into    : Model_Runner.Tensors.Target_Group;
      Status  : out Model_Runner.Errors.Error_Info;
      Cancel  : Model_Runner.Cancellation.Token_Reference := null);

   --  Opaque backend sequence and its kept-output addresses. Architecture
   --  adapters assemble device work without importing the platform layer.
   subtype Product_Sequence is Model_Runner.Platform.Device.Products.Sequence;
   --  Borrowed host addresses for results retained by a device sequence.
   subtype Result_Addresses is Model_Runner.Platform.Device.Products.Address_List;

   --  Start an empty device sequence for the existing product builders.
   --  @param Steps Receives an empty, bounded sequence.
   procedure Open_Steps (Steps : out Product_Sequence) with Inline_Always;

   --  Record unkept packed attention through the existing device builder.
   --  Architecture adapters need no direct platform dependency.
   --  @param Steps Existing bounded device sequence.
   --  @param Heads Query head count.
   --  @param Head_Size Query/key width per head.
   --  @param Value_Size Value width per head.
   --  @param Group_Size Query heads sharing one key/value head.
   --  @param First First visible cached position.
   --  @param Last Last cached position for the first query.
   --  @param KV_Width Key elements per cached position.
   --  @param V_Width Value elements per cached position.
   --  @param Scale Score multiplier.
   --  @param Cap Optional score cap; zero disables it.
   --  @param Added True when the builder accepted the step.
   --  @param Packed Validated packed key/value storage layout.
   --  @param Window Sliding window; zero means global attention.
   --  @param At_Vector Query offset in the shared caller activation.
   --  @param Relative_At Relative-attention metadata offset in cache elements.
   procedure Add_Packed_Attention
     (Steps : in out Product_Sequence;
      Heads, Head_Size, Value_Size, Group_Size, First, Last, KV_Width, V_Width : Natural;
      Scale, Cap : Model_Runner.Numerics.Real;
      Added : out Boolean; Packed : Packed_Cache;
      Window : Natural := 0; At_Vector : Natural := 0; Relative_At : Natural := 0) with Inline_Always;

   --  A product step reading a step before it, added to a sequence the
   --  caller builds with Products' own calls -- the matrix named by its
   --  view, kept on the device by where it lies, as every product here is.
   --
   --  @param Steps The sequence.
   --  @param Weight The matrix.
   --  @param From_Step The step whose answer it reads.
   --  @param Added False where the format is not one the device reads or the
   --    sequence refused the step.
   --  @param Kept Whether the host reads its answer.
   procedure Add_View_Product
     (Steps     : in out Model_Runner.Platform.Device.Products.Sequence;
      Weight    : Model_Runner.Tensors.View;
      From_Step : Positive;
      Added     : out Boolean;
      Kept      : Boolean := False);

   --  A 3x3's nine taps as one product step of the caller's activation, a
   --  band padded a pixel round (Products.Add_Tap_Product).
   --
   --  @param Steps The sequence.
   --  @param Stack The nine taps one after another: nine times one tap's
   --    rows, each tap's columns a pixel's values.
   --  @param Row Values a padded row of the band holds.
   --  @param Added False where the format is not one the device reads or
   --    the sequence refused the step.
   --  @param Kept Whether the host reads its answer.
   --  @param Normed Whether each pixel of the band is normed and taken
   --    through the SiLU on its way in (Products.Add_Tap_Product): the
   --    gain, a tap's columns of binary32, lies in Stack's storage just
   --    past the nine.
   --  @param Epsilon The norm's epsilon.
   procedure Add_View_Taps
     (Steps   : in out Model_Runner.Platform.Device.Products.Sequence;
      Stack   : Model_Runner.Tensors.View;
      Row     : Natural;
      Added   : out Boolean;
      Kept    : Boolean := False;
      Normed  : Boolean := False;
      Epsilon : Float := 1.0E-12);

   --  Whether a band of Count pixels runs as one tap product of Stack's
   --  taps (Add_View_Taps): on the matrix tile, the only kernel that
   --  reads one.
   --
   --  @param Stack The nine taps, as Add_View_Taps takes them.
   --  @param Count Pixels in the band, padding included.
   --  @return True where the step would run.
   function Takes_Taps
     (Stack : Model_Runner.Tensors.View; Count : Positive) return Boolean;

   --  A product step reading the caller's activation from At_Vector on,
   --  each of Count vectors Weight's columns apart from there: a 3x3's tap
   --  reading the pixels shifted, say.
   --
   --  @param Steps The sequence.
   --  @param Weight The matrix.
   --  @param At_Vector Where in the activation its first vector begins,
   --    in elements.
   --  @param Added False where the format is not one the device reads or
   --    the sequence refused the step.
   --  @param Kept Whether the host reads its answer.
   procedure Add_View_Product_At
     (Steps     : in out Model_Runner.Platform.Device.Products.Sequence;
      Weight    : Model_Runner.Tensors.View;
      At_Vector : Natural;
      Added     : out Boolean;
      Kept      : Boolean := False);

   --  Run a sequence the caller built, Count positions of it.
   --
   --  @param Steps The sequence.
   --  @param Vectors Count activations, unread where Carry_In says the
   --    activation is the one the last sequence left on the device.
   --  @param Count How many positions.
   --  @param Into Where the one step the sequence keeps is copied, or
   --    Null_Address where it keeps none.
   --  @param Status Success; or why not, as a product says it.
   --  @param Carry_In Whether the activation is the one left on the device.
   --  @param Carry_Out Whether the last step's answer stays there for the
   --    next sequence.
   --  @param In_Place Whether the activation is what the caller wrote into
   --    Activation_Room -- Vectors goes unread -- and the kept answer is left
   --    where Kept_Answer says, not copied to Into.
   --  @param Origin Bytes into the device's result room this sequence's
   --    activation and answers begin at (Products.Run): a band at one
   --    origin is read while the next runs at another.
   --  @param Hold With In_Place, return once handed over: Kept_Answer says
   --    where the answer will be, and the caller waits (Finish_All) before
   --    reading it.
   --  @param Targets Optional addresses for multiple kept steps, in sequence
   --    order. Each receives Count times that step's width; Into is unused.
   --  @param Cancel Cooperative cancellation token for the complete sequence.
   procedure Run_Steps
     (Steps     : Model_Runner.Platform.Device.Products.Sequence;
      Vectors   : Model_Runner.Tensors.Real_Array;
      Count     : Positive;
      Into      : System.Address;
      Status    : out Model_Runner.Errors.Error_Info;
      Carry_In  : Boolean := False;
      Carry_Out : Boolean := False;
      In_Place  : Boolean := False;
      Origin    : Interfaces.Unsigned_64 := 0;
      Hold      : Boolean := False;
      Targets   : Model_Runner.Platform.Device.Products.Address_List :=
                    Model_Runner.Platform.Device.Products.No_Places;
      Cancel    : Model_Runner.Cancellation.Token_Reference := null);

   --  Room for a sequence's activation in the device's own mapped memory,
   --  for the caller to write and Run_Steps In_Place to read; see
   --  Products.Activation_Room.
   --
   --  @param Values How many binary32 values.
   --  @param Where The room, or Null_Address with Ok False.
   --  @param Ok False where no device is open or the room could not be had.
   --  @param Origin Bytes into the device's result room it begins at, as
   --    Run_Steps takes it.
   --  @param Wait False to wait for nothing in flight where the room is
   --    already there: what runs is at another origin.
   procedure Activation_Room
     (Values : Model_Runner.Numerics.Element_Count;
      Where  : out System.Address;
      Ok     : out Boolean;
      Origin : Interfaces.Unsigned_64 := 0;
      Wait   : Boolean := True);

   --  Where the answer a Run_Steps In_Place kept lies, until the next run.
   --
   --  @return The address, or Null_Address where none was left.
   function Kept_Answer return System.Address;

   --  How many bytes the room sequences answer into holds now: an origin
   --  past them is room nothing run so far wrote, which a carried
   --  activation can keep while other sequences run before it.
   --
   --  @return The bytes, or nought where the device is not open.
   function Result_Room return Interfaces.Unsigned_64;

   --  The positions the rooms that grow with a sequence's call are made
   --  for where a call has to grow them, nought for the call's own
   --  (Products.Set_Room_Floor).
   --
   --  @param Positions The positions, or nought.
   procedure Set_Room_Floor (Positions : Natural);

   --  What the device holds that a call reuses rather than makes: the
   --  rooms that grow with a call (Products.Call_Rooms) and the spare
   --  buffers kept for copies.
   --
   --  @return Bytes, or nought where the device is not open.
   function Call_Held_Bytes return Interfaces.Unsigned_64;

   --  An empty table, for a caller that rotates nothing.
   No_Turns : constant Model_Runner.Numerics.Wide_Real_Array (1 .. 0) :=
     [others => 0.0];

   --  A normalization and the products that read it, in one submission.
   --
   --  The other half of what `Attend_And_Feed` does. A layer normalizes its
   --  input and then multiplies that by three matrices -- the queries, the
   --  keys and the values -- and those were four submissions: the host
   --  normalized and each product went on its own. Normalizing here makes
   --  them one, and the normalized value never leaves the device.
   --
   --  The caller keeps the rotation and the cache write, which is why this
   --  is not the whole first half of a layer: a rotation carries the
   --  architecture's scaling, its ramp and its pairing, and those are not
   --  worth restating in a shader for what they cost.
   --
   --  @param Weights The matrices, in the order their results are wanted.
   --  @param Vector The layer's input, Spread positions of it.
   --  @param Norm_Weight The normalization's weight.
   --  @param Epsilon The floor under its mean square.
   --  @param Spread How many positions the input holds.
   --  @param Into Receives each matrix's result, one array apiece and in the
   --    same order, Spread positions of each.
   --  @param Ok False when the device did not run it, which leaves the
   --    caller to normalize and multiply as it did before.
   --  @param Cancel Token a caller may set to ask for a stop.
   --  @param Turns The cosines and sines the first Turned results are
   --    rotated by, two a pair a position, positions in the order the batch
   --    holds them. Empty where nothing is rotated.
   --  @param Turned How many of the results the rotation reaches, counting
   --    from the first: two for a layer, whose queries and keys turn and
   --    whose values do not.
   --  @param Head_Size How wide a head is, which says how many heads each
   --    rotated result holds.
   --  @param Rotary How many components of a head turn.
   --  @param Split True where a head's pairs are a component and the one
   --    half a rotary further on, false where they are neighbours.
   --  @param Carry_In True where the input is what the sequence before
   --    left on the device rather than Vector, which then says only how
   --    long it is: a token's output head after its last layer.
   --  @param Cap Where positive, the one result is taken to Cap times the
   --    tanh of it over Cap on the device -- Gemma 2's bound on its logits,
   --    which the host took over 256,000 of them a token while the device
   --    waited. Nought leaves the results as the products made them.
   procedure Normalize_And_Project
     (Weights     : Model_Runner.Tensors.View_Group;
      Vector      : Model_Runner.Tensors.Real_Array_Access;
      Norm_Weight : Model_Runner.Tensors.Real_Array;
      Epsilon     : Model_Runner.Numerics.Real;
      Into        : Model_Runner.Tensors.Target_Group;
      Ok          : out Boolean;
      Spread      : Model_Runner.Numerics.Element_Count := 1;
      Turns       : Model_Runner.Numerics.Wide_Real_Array := No_Turns;
      Turned      : Natural := 0;
      Head_Size   : Natural := 0;
      Rotary      : Natural := 0;
      Split       : Boolean := False;
      Cancel      : Model_Runner.Cancellation.Token_Reference := null;
      Carry_In    : Boolean := False;
      Cap         : Model_Runner.Numerics.Real := 0.0);

   --  A mixture's shared expert for one position, sent over and not waited
   --  for: the normalization the feed-forward reads, the gated block, and
   --  its scaling by the logistic of its router's score, over Residual.
   --  The answer stays on the device for Finish_Shared, and the host runs
   --  the chosen experts meanwhile -- a token's eight of them and the
   --  shared one were nine jobs for the pool's eight hands, and the device
   --  stood idle while they ran.
   --
   --  @param Residual The residual after attention, one position.
   --  @param Feed_Norm The normalization's weight.
   --  @param Epsilon Its floor.
   --  @param Gate The shared expert's gate.
   --  @param Up Its projection up.
   --  @param Down Its projection down.
   --  @param Router Its router's row.
   --  @param Ok False where nothing was sent; the host makes it then.
   procedure Start_Shared
     (Residual  : Model_Runner.Tensors.Real_Array_Access;
      Feed_Norm : Model_Runner.Tensors.Real_Array_Access;
      Epsilon   : Model_Runner.Numerics.Real;
      Gate      : Model_Runner.Tensors.View;
      Up        : Model_Runner.Tensors.View;
      Down      : Model_Runner.Tensors.View;
      Router    : Model_Runner.Tensors.Real_Array_Access;
      Ok        : out Boolean);

   --  What Start_Shared left on the device, scaled by its gate, one
   --  position of it. Ok is False where nothing is there to fetch -- none
   --  was started, or something else went over since and wrote where it
   --  lay -- and the host makes it itself.
   --
   --  @param Into Receives the answer, one position wide.
   --  @param Ok True where the answer was fetched.
   procedure Finish_Shared
     (Into : Model_Runner.Tensors.Real_Array_Access;
      Ok   : out Boolean);

   --  Start copying a layer's expert stacks to the device in the
   --  background, for a batch whose mixture the device will run with
   --  stacks it does not hold: the copy runs while the device works on
   --  the layer before, and the layer's sequence takes the copies.
   --
   --  @param Gate The layer's gate stack.
   --  @param Up Its up stack.
   --  @param Down Its down stack.
   --  @param Fit Whether the copies may take spare buffers larger than
   --    the stacks, and give up the smaller ones (Products.Prefetch's
   --    Fit): for a model whose layers' stacks differ in size.
   --  @param Cache Whether what the host's cache does not hold of them is
   --    read through it and kept there (Products.Prefetch's Cache).
   --  @param Also Other matrices of the layer the device streams rather
   --    than keeps, copied beside the stacks: every one the sequence
   --    names, and none it does not, since a copy no sequence takes holds
   --    its slot and its buffer until the model closes.
   --  @param Class With Fit, the buffer size a stack of half of it to all
   --    of it takes (Products.Prefetch's Class).
   procedure Prefetch_Stacks
     (Gate  : Model_Runner.Tensors.View;
      Up    : Model_Runner.Tensors.View;
      Down  : Model_Runner.Tensors.View;
      Fit   : Boolean := False;
      Cache : Boolean := False;
      Also  : Model_Runner.Tensors.View_Group := [];
      Class : Interfaces.Unsigned_64 := 0);

   --  How many stacks fetched ahead no sequence has taken yet.
   --
   --  @return Read-ahead slots in use.
   function Prefetches_Held return Natural;

   --  One RWKV6 block as the device's sequence takes it: its widths, the
   --  pack of its small tables and where each lies in it, its two
   --  low-rank maps down, its eight projections, and where its two
   --  token-shift rows and its state lie in the state buffer.
   --  @field Heads Number of recurrent attention heads.
   --  @field Head Elements in one recurrent head.
   --  @field Mix_Rank Rank of the five-stream token-shift mixing projection.
   --  @field Decay_Rank Rank of the data-dependent decay projection.
   --  @field Feed Width of the channel-mixing feed-forward projection.
   --  @field First_Norm Element offset in Pack of the first normalization's gain and shift.
   --  @field Second_Norm Element offset in Pack of the second normalization's gain and shift.
   --  @field Plain_Mix Element offset in Pack of the plain token-shift mix.
   --  @field Stream_Mix Element offset in Pack of the five stream-specific mixes.
   --  @field Stream_Map Element offset in Pack of the stream-mixing up projection.
   --  @field Decay_Bias Element offset in Pack of the recurrent decay bias.
   --  @field Decay_Map Element offset in Pack of the decay up projection.
   --  @field Bonus Element offset in Pack of the recurrent attention bonus.
   --  @field Out_Norm Element offset in Pack of the per-head output normalization parameters.
   --  @field Channel_Mix Element offset in Pack of the two channel-mixing coefficients.
   --  @field Decay_Down Binary32 matrix projecting the hidden state into the decay rank.
   --  @field Key Recurrent key projection tensor view.
   --  @field Value Recurrent value projection tensor view.
   --  @field Gate Recurrent gate projection tensor view.
   --  @field Output Projection from the recurrent head outputs back to the hidden width.
   --  @field Channel_Key Channel-mixing key projection tensor view.
   --  @field Channel_Value Channel-mixing value projection tensor view.
   --  @field Channel_Receptance Channel-mixing receptance projection tensor view.
   --  @field State_At Element offset of the heads' recurrent state in the device state buffer.
   --  @field Floor Per-head output normalization floor.
   --  @field Scale Multiplier applied to the completed block output.
   type Rwkv_Block is record
      --  The model's width, its heads and their width, the two low ranks
      --  and the channel mix's width.
      Width       : Natural := 0;
      Heads       : Natural := 0;
      Head        : Natural := 0;
      Mix_Rank    : Natural := 0;
      Decay_Rank  : Natural := 0;
      Feed        : Natural := 0;

      --  The layer's pack of small tables, in binary32, and where each
      --  lies in it, in elements: the two normalizations' gains and
      --  shifts, the plain shift's mix, the five streams' mixes, their
      --  map up, the decay's bias and its map up, the bonus, the
      --  answer's normalization gain and shift, and the channel mix's two
      --  mixes.
      Pack        : Model_Runner.Tensors.Real_Array_Access := null;
      First_Norm  : Natural := 0;
      Second_Norm : Natural := 0;
      Plain_Mix   : Natural := 0;
      Stream_Mix  : Natural := 0;
      Stream_Map  : Natural := 0;
      Decay_Bias  : Natural := 0;
      Decay_Map   : Natural := 0;
      Bonus       : Natural := 0;
      Out_Norm    : Natural := 0;
      Channel_Mix : Natural := 0;

      --  The two maps down, in binary32: five streams' ranks by the width,
      --  and the decay's rank by the width.
      Mix_Down    : Model_Runner.Tensors.Real_Array_Access := null;
      Decay_Down  : Model_Runner.Tensors.Real_Array_Access := null;

      --  The projections.
      Receptance  : Model_Runner.Tensors.View;
      Key         : Model_Runner.Tensors.View;
      Value       : Model_Runner.Tensors.View;
      Gate        : Model_Runner.Tensors.View;
      Output      : Model_Runner.Tensors.View;
      Channel_Key   : Model_Runner.Tensors.View;
      Channel_Value : Model_Runner.Tensors.View;
      Channel_Receptance : Model_Runner.Tensors.View;

      --  Where the two shift rows lie in the state buffer, the time mix's
      --  then the channel mix's, and where the heads' state lies.
      Shift_At    : Natural := 0;
      State_At    : Natural := 0;

      --  The normalizations' floor, the answer's per-head floor, and what
      --  the block's output is multiplied by.
      Epsilon     : Model_Runner.Numerics.Real := 0.0;
      Floor       : Model_Runner.Numerics.Real := 0.0;
      Scale       : Model_Runner.Numerics.Real := 1.0;
   end record;

   --  One Mamba2 mixer as the device's sequence takes it: its widths, the
   --  pack of its small tables and where each lies in it, its two
   --  projections, and where its convolution's memory and its state lie
   --  in the state buffer.
   --  @field Inner Inner mixer width in elements.
   --  @field Heads Number of recurrent state-space heads.
   --  @field Head Width of one recurrent head.
   --  @field State Recurrent state dimension for each channel.
   --  @field Groups Number of grouped state-space parameters.
   --  @field Taps Number of causal convolution taps per channel.
   --  @field Conv_At Element offset in Pack of the channel convolution coefficients.
   --  @field Bias_At Element offset in Pack of convolution biases.
   --  @field Dt_At Element offset in Pack of time-step biases.
   --  @field A_At Element offset in Pack of recurrent A parameters.
   --  @field D_At Element offset in Pack of recurrent D parameters.
   --  @field Gain_At Element offset in Pack of normalization gains.
   --  @field Dt_Proj Mamba2 projection rows producing one time-step value per head.
   --  @field Out_Proj Projection from the inner mixer width back to the model width.
   --  @field State_At Element offset of recurrent state in the device state buffer.
   --  @field Norm_Floor Normalization floor applied to the block's input when Norm is present.
   --  @field Rank Low-rank time-step projection width used by Mamba1.
   --  @field X_Proj Mamba1 projection producing the time-step latent and B/C parameters.
   --  @field Dt_Up Mamba1 projection expanding the time-step latent per channel.
   --  @field Feed_Norm Optional normalization before the dense feed-forward block; null disables that block.
   --  @field Gate Dense feed-forward gate projection tensor view.
   --  @field Up Dense feed-forward up projection tensor view.
   --  @field Down Dense feed-forward down projection tensor view.
   type Mamba2_Block is record
      --  The model's width, the inner width, the heads and their width,
      --  the state a channel, the groups, and the convolution's taps.
      Width     : Natural := 0;
      Inner     : Natural := 0;
      Heads     : Natural := 0;
      Head      : Natural := 0;
      State     : Natural := 0;
      Groups    : Natural := 1;
      Taps      : Natural := 0;

      --  The layer's pack, in binary32, and where each table lies in it,
      --  in elements: the taps a channel, their biases, dt's bias, A, D
      --  and the normalization's gain.
      Pack      : Model_Runner.Tensors.Real_Array_Access := null;
      Conv_At   : Natural := 0;
      Bias_At   : Natural := 0;
      Dt_At     : Natural := 0;
      A_At      : Natural := 0;
      D_At      : Natural := 0;
      Gain_At   : Natural := 0;

      --  The projection in -- z, x, B and C -- its rows for dt, a number
      --  a head, and the projection back. The file keeps dt's rows last in
      --  the one tensor; apart, the rest is a whole number of the tile's
      --  rows and goes to the tile.
      In_Proj   : Model_Runner.Tensors.View;
      Dt_Proj   : Model_Runner.Tensors.View;
      Out_Proj  : Model_Runner.Tensors.View;

      --  Where the memory and the state lie in the state buffer.
      Memory_At : Natural := 0;
      State_At  : Natural := 0;

      --  The normalization's floor.
      Epsilon   : Model_Runner.Numerics.Real := 0.0;

      --  The layer's normalization on the way in, or null for a mixer
      --  given rows already normalized: with it the call takes the
      --  residual, normalizes it, and joins the mixer's answer to it, the
      --  whole layer.
      Norm      : Model_Runner.Tensors.Real_Array_Access := null;
      Norm_Floor : Model_Runner.Numerics.Real := 0.0;

      --  Which Mamba: 2, or 1 -- whose in-projection is x then z, whose
      --  x-projection gives dt's rank, B and C, and whose dt is projected up
      --  a channel; its pack's A is Inner by State. Dt_Proj is then unused.
      Version   : Positive := 2;
      Rank      : Natural := 0;
      X_Proj    : Model_Runner.Tensors.View;
      Dt_Up     : Model_Runner.Tensors.View;

      --  Jamba's: the x-projection's dt, B and C each normalized, their
      --  gains one after another at Gain_At in the pack; and the dense
      --  feed-forward after the mixer, its normalization and its gate, up
      --  and down, through the logistic-weighted unit -- the whole layer,
      --  residual and all, where Norm is given as well. No feed-forward
      --  where Feed_Norm is null.
      Dbc_Norm  : Boolean := False;
      Feed_Norm : Model_Runner.Tensors.Real_Array_Access := null;
      Gate      : Model_Runner.Tensors.View;
      Up        : Model_Runner.Tensors.View;
      Down      : Model_Runner.Tensors.View;
   end record;

   --  The head width and the state a channel the device's Mamba2 scan
   --  takes.
   Mamba2_Head  : constant := Model_Runner.Platform.Device.Products.Mamba2_Head;
   --  State elements per channel accepted by the platform Mamba2 scan kernel.
   Mamba2_State : constant :=
     Model_Runner.Platform.Device.Products.Mamba2_State;

   --  Whether the device runs a Mamba2 mixer whole: it is open and has
   --  the kernels.
   --
   --  @return True where Mamba2_Layer can be asked.
   function Runs_Mamba2 return Boolean;

   --  Whether the device runs a Mamba 1 mixer whole as well.
   --
   --  @return True where Mamba2_Layer can be asked for version 1.
   function Runs_Mamba return Boolean;

   --  The most states a channel the device's Mamba 1 scan takes.
   Mamba_Most_State : constant :=
     Model_Runner.Platform.Device.Products.Mamba_Most_State;

   --  Count positions through one Mamba2 mixer, one submission: the
   --  projection in, the convolution against the memory and its saving,
   --  the scan against the state, the gate and the grouped normalization,
   --  and the projection back. The memory and the state are read and
   --  written where the block says, on the device.
   --
   --  @param Block The mixer.
   --  @param Rows The mixer's input rows, the normalized residual, Width a
   --    position -- or the residual itself where the block names its
   --    normalization.
   --  @param Count Positions.
   --  @param Into Receives the projection back, Width a position -- or,
   --    with the normalization, the layer's output, the residual joined.
   --  @param Ok False where the device refused or failed.
   --  @param Cancel Stops the wait for the submission.
   --  @param Carry_In The rows are the ones the sequence before left on
   --    the device, and Rows is not sent; only with the normalization.
   --  @param Carry_Out The layer's output stays on the device for the next
   --    sequence and Into is not written; only with the normalization.
   procedure Mamba2_Layer
     (Block     : Mamba2_Block;
      Rows      : Model_Runner.Tensors.Real_Array;
      Count     : Model_Runner.Numerics.Element_Count;
      Into      : in out Model_Runner.Tensors.Real_Array;
      Ok        : out Boolean;
      Cancel    : Model_Runner.Cancellation.Token_Reference := null;
      Carry_In  : Boolean := False;
      Carry_Out : Boolean := False);

   --  The head width the device's RWKV6 linear attention takes.
   Rwkv_Head : constant := Model_Runner.Platform.Device.Products.Wkv_Head;

   --  Whether the device runs an RWKV6 block whole: it is open and has
   --  the kernels.
   --
   --  @return True where Rwkv_Layer can be asked.
   function Runs_Rwkv return Boolean;

   --  Count positions through one RWKV6 block, one submission: both
   --  normalizations, the shifts, the low-rank mixes and decay, the eight
   --  projections, the linear attention against the state the buffer
   --  holds, both residuals and the rescale. The state's shift rows and
   --  heads are read and written where the block says, on the device.
   --
   --  @param Block The block.
   --  @param Residual The block's input rows, Width a position.
   --  @param Count Positions.
   --  @param Into Receives the block's output rows.
   --  @param Ok False where the device refused or failed; Into and the
   --    state on the device are then not to be trusted.
   --  @param Cancel Stops the wait for the submission.
   procedure Rwkv_Layer
     (Block    : Rwkv_Block;
      Residual : Model_Runner.Tensors.Real_Array;
      Count    : Model_Runner.Numerics.Element_Count;
      Into     : in out Model_Runner.Tensors.Real_Array;
      Ok       : out Boolean;
      Cancel   : Model_Runner.Cancellation.Token_Reference := null);

   --  One Qwen4 (qwen4exp) layer as the device's sequence takes it
   --  (docs/qwen4exp-forward-spec.md): the residual is Streams streams of
   --  Width a position; the two hyper-connection mixers, the linear layer
   --  (the gated delta rule) or the full attention, the mixture with its
   --  shared expert, and the two combines.
   --  @field Streams Number of residual streams per position.
   --  @field Rank Low rank of each hyper-connection mixer.
   --  @field Epsilon Floor under the layer's normalizations.
   --  @field Feed_Norm Feed mixer's stream-normalization gains.
   --  @field Attention_Down Attention mixer's down projection.
   --  @field Attention_Up Attention mixer's up projection.
   --  @field Feed_Down Feed mixer's down projection.
   --  @field Feed_Up Feed mixer's up projection.
   --  @field Z Linear-attention gate projection.
   --  @field Beta Linear-attention beta projection.
   --  @field Alpha Linear-attention alpha projection.
   --  @field Linear_Out Linear-attention output projection, absent for full attention.
   --  @field Conv Linear-attention convolution taps in oldest-first order.
   --  @field Numbers Packed recurrence coefficients, time biases and normalization gains.
   --  @field Linear Linear-attention recurrence geometry.
   --  @field Rule_At Offset of recurrence state in the device state room.
   --  @field Key Full-attention key projection.
   --  @field Value Full-attention value projection.
   --  @field Attention_Out Full-attention output projection.
   --  @field Query_Norm Query-head normalization gains.
   --  @field Key_Norm Key-head normalization gains.
   --  @field Heads Number of query heads.
   --  @field KV_Heads Number of key/value heads.
   --  @field Head_Size Width of an attention head.
   --  @field Rotary Components rotated in each head.
   --  @field K_Base Layer key-cache base in elements.
   --  @field V_Base Layer value-cache base in elements.
   --  @field KV_Width Cached key/value row width per position.
   --  @field Scale Attention scaling factor.
   --  @field Index_Query Lightning indexer's query projection.
   --  @field Index_Key_Norm Lightning indexer's key-normalization gains.
   --  @field Index_Query_Norm Lightning indexer's query-normalization gains.
   --  @field Index_Heads Number of lightning-indexer heads.
   --  @field Index_Width Width of one indexer row.
   --  @field Pool Positions combined in one attention pool.
   --  @field Top Maximum pools selected for a position.
   --  @field Halve Whether indexer keys are retained in half precision.
   --  @field Index_At Offset of raw indexer keys in the state room.
   --  @field Pools_At Offset of pooled indexer keys in the state room.
   --  @field Turn_At Offset of the rotation table in the state room.
   --  @field Turn_Base First position represented by the rotation table.
   --  @field Pairs Rotated pairs represented per position.
   --  @field Selects Whether a batch position sees more pools than Top permits.
   --  @field Visible Most pools visible to a batch position.
   --  @field Hash_Value Hash embedding's value projection.
   --  @field Hash_Pack Packed key, query and convolution gains followed by convolution taps.
   --  @field Hash_Rows_At State-room offset of host-gathered hash rows.
   --  @field Hash_Gates_At State-room offset of hash gates.
   --  @field History_At State-room offset of input hash-convolution history.
   --  @field History_Into State-room offset of output hash-convolution history.
   --  @field Kept_Rows Number of retained hash-convolution history rows.
   --  @field Dilation Hash-convolution dilation.
   --  @field Hash_Taps Number of hash-convolution taps.
   --  @field Gate_Stack Stack of routed expert gate matrices.
   --  @field Up_Stack Stack of routed expert up matrices.
   --  @field Down_Stack Stack of routed expert down matrices.
   --  @field Experts Number of routed experts.
   --  @field Used Number of experts selected per position.
   --  @field Feed Width of a routed expert's feed-forward projection.
   --  @field Shared_Gate Shared expert gate matrix.
   --  @field Shared_Up Shared expert up matrix.
   --  @field Shared_Down Shared expert down matrix.
   --  @field Shared_Router Logistic gate row for the shared expert.
   type Qwen4_Block is record
      --  The model's width, the residual streams and the mixers' low rank,
      --  and the floor under every normalization.
      Width   : Natural := 0;
      Streams : Natural := 0;
      Rank    : Natural := 0;
      Epsilon : Model_Runner.Numerics.Real := 0.0;

      --  The two mixers: each one's gain, Streams times Width, and its
      --  projections down (the low rank and an injection a stream) and up.
      Attention_Norm : Model_Runner.Tensors.Real_Array_Access := null;
      Feed_Norm      : Model_Runner.Tensors.Real_Array_Access := null;
      Attention_Down : Model_Runner.Tensors.View;
      Attention_Up   : Model_Runner.Tensors.View;
      Feed_Down      : Model_Runner.Tensors.View;
      Feed_Up        : Model_Runner.Tensors.View;

      --  A linear layer's: the convolved rows (queries, keys and values)
      --  and the gate rows of the one projection as two views, beta and
      --  alpha the same, the projection out, the taps (Taps rows of the
      --  mixed width, the oldest first), the rule's numbers (A a value
      --  head, dt's bias a value head, the gain a column), and the
      --  geometry and the place in the state room (Z_Step, Alpha_Step and
      --  Beta_Step are filled in here). Linear_Out absent for an attention
      --  layer.
      Mixed      : Model_Runner.Tensors.View;
      Z          : Model_Runner.Tensors.View;
      Beta       : Model_Runner.Tensors.View;
      Alpha      : Model_Runner.Tensors.View;
      Linear_Out : Model_Runner.Tensors.View;
      Conv       : Model_Runner.Tensors.Real_Array_Access := null;
      Numbers    : Model_Runner.Tensors.Real_Array_Access := null;
      Linear     : Linear_Shape;
      Rule_At    : Natural := 0;

      --  An attention layer's: the queries with a gate a head beside each
      --  head, the keys, the values, the projection out, the heads'
      --  normalizations, the heads and their width, the components a head
      --  turns, and where the layer's keys and values begin in the cache,
      --  a row of KV_Width a position.
      Query         : Model_Runner.Tensors.View;
      Key           : Model_Runner.Tensors.View;
      Value         : Model_Runner.Tensors.View;
      Attention_Out : Model_Runner.Tensors.View;
      Query_Norm    : Model_Runner.Tensors.Real_Array_Access := null;
      Key_Norm      : Model_Runner.Tensors.Real_Array_Access := null;
      Heads         : Natural := 0;
      KV_Heads      : Natural := 0;
      Head_Size     : Natural := 0;
      Rotary        : Natural := 0;
      K_Base        : Model_Runner.Numerics.Element_Count := 0;
      V_Base        : Model_Runner.Numerics.Element_Count := 0;
      KV_Width      : Natural := 0;
      Scale         : Model_Runner.Numerics.Real := 0.0;

      --  An attention layer's lightning indexer (spec section 4.4), where
      --  it selects: its key and query projections and their gains, its
      --  heads and their width, the pool, the pools a position picks and
      --  whether the keys are kept as halves; in the state room, where its
      --  raw keys (Index_Width a position) and pooled keys (one a pool)
      --  begin and where the rotation's table lies (a cosine and a sine a
      --  pair a position from Turn_Base, binary64 as two words), with its
      --  pairs. Selects where a position of the batch sees more than Top
      --  pools, and Visible the most pools one sees. Index_Key absent for a
      --  layer that does not select.
      Index_Key        : Model_Runner.Tensors.View;
      Index_Query      : Model_Runner.Tensors.View;
      Index_Key_Norm   : Model_Runner.Tensors.Real_Array_Access := null;
      Index_Query_Norm : Model_Runner.Tensors.Real_Array_Access := null;
      Index_Heads      : Natural := 0;
      Index_Width      : Natural := 0;
      Pool             : Natural := 0;
      Top              : Natural := 0;
      Halve            : Boolean := False;
      Index_At         : Natural := 0;
      Pools_At         : Natural := 0;
      Turn_At          : Natural := 0;
      Turn_Base        : Natural := 0;
      Pairs            : Natural := 0;
      Selects          : Boolean := False;
      Visible          : Natural := 0;
      --  Where in the state room a few positions' attention over their
      --  picked pools may leave its chunks' partials (qwen4.comp mode 8):
      --  64 counters, zero between calls, then the partials. Nought for
      --  none, the attention a workgroup a key head of a position.
      Scratch_At       : Natural := 0;

      --  The hash embedding before the layer's mixer (spec section 6),
      --  where the layer has it: its key and value projections, the pack
      --  of the key's, the query's and the convolution's gains and then
      --  the taps; in the state room, where the host put the gathered rows
      --  (Width a position), where the gates go, and where the history is
      --  read and the next one written; its rows of history, dilation and
      --  taps. Hash_Key absent for every other layer.
      Hash_Key      : Model_Runner.Tensors.View;
      Hash_Value    : Model_Runner.Tensors.View;
      Hash_Pack     : Model_Runner.Tensors.Real_Array_Access := null;
      Hash_Rows_At  : Natural := 0;
      Hash_Gates_At : Natural := 0;
      History_At    : Natural := 0;
      History_Into  : Natural := 0;
      Kept_Rows     : Natural := 0;
      Dilation      : Natural := 0;
      Hash_Taps     : Natural := 0;

      --  The mixture: the router, the three stacks, how many experts,
      --  how many a position takes and their width; the shared expert and
      --  the row its gate is the logistic of.
      Router        : Model_Runner.Tensors.View;
      Gate_Stack    : Model_Runner.Tensors.View;
      Up_Stack      : Model_Runner.Tensors.View;
      Down_Stack    : Model_Runner.Tensors.View;
      Experts       : Natural := 0;
      Used          : Natural := 0;
      Feed          : Natural := 0;
      Shared_Gate   : Model_Runner.Tensors.View;
      Shared_Up     : Model_Runner.Tensors.View;
      Shared_Down   : Model_Runner.Tensors.View;
      Shared_Router : Model_Runner.Tensors.Real_Array_Access := null;
   end record;

   --  Where the device's cache and state room stand: the writes into them
   --  other than a sequence's and the sequences run. A caller that leaves
   --  its states there between calls notes the stamp after its own last
   --  call, and finds them still its own while the stamp has not moved.
   --  @field Writes Count of external writes to cache or state rooms.
   --  @field Runs Count of executed device sequences.
   type Room_Stamp is record
      Writes : Interfaces.Unsigned_64 := 0;
      Runs   : Interfaces.Unsigned_64 := 0;
   end record;

   --  Read the current cache and state-room ownership stamp.
   --  @return The stamp now.
   function Rooms_Stamp return Room_Stamp;

   --  Whether the device runs a Qwen4 layer's selection too (Index_Scores,
   --  Index_Select, Sparse_Attend).
   --
   --  @return True where Qwen4_Layer may be given a batch that selects.
   function Runs_Qwen4_Select return Boolean;

   --  Whether the device runs a Qwen4 layer whole: it is open and has the
   --  kernels -- the hyper-connections', the convolution and the rule.
   --
   --  @return True where Qwen4_Layer can be asked.
   function Runs_Qwen4 return Boolean;

   --  Count positions through one Qwen4 layer, one submission (two where
   --  the attention selects), the residual streams on the device from the
   --  first step to the last. The hash embedding, where the block has it,
   --  reads the rows the host gathered into the state room and keeps its
   --  history there. A linear layer's memory and state are read and
   --  written in the state room where the block says; an attention layer's
   --  keys and values are placed in the cache from Position, its indexer's
   --  raw and pooled keys in the state room, and every cached position up
   --  to each one's own is attended -- or, past the dense reach, the pools
   --  its indexer picks.
   --
   --  @param Block The layer.
   --  @param Residual The residual streams, Streams times Width a position;
   --    not sent where carried in, but its length is the activation's.
   --  @param Count Positions.
   --  @param Position The first position's place in its session.
   --  @param Turns The rotation's table for the batch, a cosine and a sine
   --    a pair a position, as Whole_Layer takes it; an attention layer's.
   --  @param Into Receives the residual after the layer, where it is not
   --    carried out.
   --  @param Ok False where the device refused or failed; Into and the
   --    states and the cache on the device are then not to be trusted.
   --  @param Cancel Stops the wait for the submission.
   --  @param Carry_In The residual is the one the sequence before left on
   --    the device.
   --  @param Carry_Out The residual after the layer stays on the device
   --    for the next layer's sequence, and Into is not written.
   procedure Qwen4_Layer
     (Block      : Qwen4_Block;
      Residual   : Model_Runner.Tensors.Real_Array;
      Count      : Model_Runner.Numerics.Element_Count;
      Position   : Natural;
      Turns      : Model_Runner.Numerics.Wide_Real_Array;
      Into       : in out Model_Runner.Tensors.Real_Array;
      Ok         : out Boolean;
      Cancel     : Model_Runner.Cancellation.Token_Reference := null;
      Carry_In   : Boolean := False;
      Carry_Out  : Boolean := False);

   --  Lay out the heads of what an absorbed latent's session cached of a
   --  layer already, for a batch that attends them expanded (Whole_Layer's
   --  MLA_Expand_At, its Last the positions laid out here): each cached
   --  row read back, its latent through the up projection, and each
   --  head's key -- the shared rotated slice, turned when it was placed,
   --  then the head's plain part -- and value placed in the room, a block
   --  of its own, keys then values, as Whole_Layer lays out the batch's.
   --
   --  @param Up The latent's up projection, each head's keys' plain part
   --    then its values.
   --  @param Heads Query heads.
   --  @param Head_Width A head's key: its rotated slice and plain part.
   --  @param Rotary The rotated slice's width.
   --  @param Rank The latent's width.
   --  @param KV_Width How far apart two cached positions are.
   --  @param At_Key Where a position's row begins: inside a page, or in
   --    blocks the first position's.
   --  @param Upto The positions cached, from the first.
   --  @param Positions The batch's positions, laid out after them by the
   --    batch itself: the room's keys are Upto + Positions long.
   --  @param Expand_At Where the room begins.
   --  @param Origin Bytes into the result buffer the sequences' rooms
   --    begin at: past the activation a layer carried, which the layer
   --    after this reads.
   --  @param Ok True when every position was laid out.
   --  @param Pages_At The layer's page table.
   --  @param Page_Shift The page's width in positions, as a shift.
   procedure Expand_Latent
     (Up         : Model_Runner.Tensors.View;
      Heads      : Natural;
      Head_Width : Natural;
      Rotary     : Natural;
      Rank       : Natural;
      KV_Width   : Natural;
      At_Key     : Model_Runner.Numerics.Element_Count;
      Upto       : Natural;
      Positions  : Natural;
      Expand_At  : Model_Runner.Numerics.Element_Count;
      Origin     : Interfaces.Unsigned_64;
      Ok         : out Boolean;
      Pages_At   : Natural := 0;
      Page_Shift : Natural := 0);

   --  Refuse every whole layer, or take them again: a test reads a prompt
   --  on the device and then tokens the host computes, as a layer the
   --  device refuses leaves them, from a cache only the device wrote.
   --
   --  @param Allowed False to refuse every whole layer from now on.
   procedure Set_Whole_Layers (Allowed : Boolean);

   --  Split a Qwen4 layer's sparse attention of a few positions into this
   --  many chunks of its keys, however few they are, or leave it to the
   --  keys' count (nought): a test's tiny model has too few to split.
   --
   --  @param Chunks The chunks, nought for the count's own, at most 16.
   procedure Set_Sparse_Chunks (Chunks : Natural);

   --  A whole layer, in one submission.
   --
   --  `Attend_And_Feed` takes its second half and `Normalize_And_Project`
   --  its first, and between them the host rotated and wrote the cache --
   --  which is what made a layer two submissions rather than one. With the
   --  rotation a step and the cache write a step, there is nothing left in
   --  between, and a generated token goes from forty-five submissions to
   --  twenty-three.
   --
   --  Seventeen steps: the normalization, the queries, the keys and the
   --  values, the turning of the first two, the two cache writes,
   --  attention, its projection, the residual join, the second
   --  normalization, both arms of the feed-forward, their combination, the
   --  projection down and the join after it.
   --
   --  The host still gets the keys and the values back, because a session
   --  that later runs on the processor needs its own copy of them. What it
   --  no longer does is stand between two halves of a layer.
   --
   --  @param Residual The layer's input, Positions of it, which the first
   --    join adds to; the second adds to what the first wrote.
   --  @param Attention_Norm The normalization on the way in.
   --  @param Feed_Norm The normalization before the feed-forward.
   --  @param Epsilon The floor under both mean squares.
   --  @param Query The query projection.
   --  @param Key The key projection.
   --  @param Value The value projection.
   --  @param Turns The cosines and sines the queries and keys turn by, two
   --    a pair a position.
   --  @param Head_Size How wide a head is.
   --  @param Rotary How many components of a head turn.
   --  @param Split True where a head's pairs are a component and the one
   --    half a rotary further on.
   --  @param At_Key Where this batch's keys go in the cache, in elements.
   --  @param At_Value Where its values go, in the same buffer.
   --  @param Heads How many heads.
   --  @param Value_Size How wide a value head is.
   --  @param Group_Size How many heads share one group of keys and values.
   --  @param First First cached position the first position may look at.
   --  @param Last The last it may look at.
   --  @param K_Base Where the keys begin.
   --  @param V_Base Where the values begin.
   --  @param KV_Width How far apart one position's keys are.
   --  @param V_Width How far apart its values are.
   --  @param Scale What a score is multiplied by.
   --  @param Cap The bound on a score, or zero for none.
   --  @param Weight The matrix the blend is projected through.
   --  @param Gate The gating arm of the feed-forward.
   --  @param Up The other arm.
   --  @param Down The projection back down to the layer's width.
   --  @param Unit Which unit the combination applies; five, the quick
   --    Gaussian unit, only on a feed-forward without a gate.
   --  @param Keys Receives the rotated keys, Positions of them.
   --  @param Values Receives the values, Positions of them.
   --  @param Into Receives the layer's output, Positions of them.
   --  @param Positions How many positions the layer is given.
   --  @param Window This layer's sliding window, or zero for none.
   --  @param Causal True where a position may see only what precedes it.
   --  @param Max_Bias How steeply a head's attention falls off with
   --    distance, or zero.
   --  @param Ok False when the device did not run it, which leaves the
   --    caller to do the whole of it as it did before.
   --  @param Cancel Token a caller may set to ask for a stop.
   --  @param Carry_In True where this layer's activation is the answer the
   --    layer before it left on the device. Residual is then neither read
   --    nor sent over.
   --  @param Carry_Out True where this layer's answer is to be left on the
   --    device for the next layer to read. Into is then not written.
   --
   --  A layer's answer is the next layer's activation, and between them it
   --  was a megabyte out of the mapped result buffer and the same megabyte
   --  back over. Carried, the last step writes straight into the room the
   --  next layer reads from and neither happens. The first layer of a
   --  batch reads what the host sent and the last writes what the host
   --  reads; the ones between need neither.
   --
   --  @param Mirror True where Keys and Values are to be filled. False
   --    where the caller will read them out of the device's own cache
   --    afterwards instead, which is the same bytes without a step of
   --    this layer's waiting for them.
   --  @param Query_Norm A normalization of every query head after it is
   --    projected and before it is turned, each head over its own mean
   --    square and by this weight, one head wide -- what Qwen3 states.
   --    Null for an architecture without one.
   --  @param Key_Norm The same for every key head, or null.
   --  @param Router A mixture of experts in place of the gated block: the
   --    router's matrix, Experts rows of the width. Present, the router
   --    runs, the routing step chooses, the gathered products read the
   --    chosen slices and the mixing step sums them by their shares and
   --    adds the residual -- the whole of it on the device, for a token --
   --    and Gate, Up and Down are not read. Absent, the gated block as
   --    before.
   --  @param Router_Bias A bias added to the router's scores before the
   --    choosing, or null.
   --  @param Gate_Stack Every expert's gate matrix, one after another.
   --  @param Up_Stack Every expert's up matrix, the same shape.
   --  @param Down_Stack Every expert's down matrix, one after another.
   --  @param Feed One expert's feed width: the rows of a gate or up slice.
   --  @param Used How many experts a position reads.
   --  @param Experts How many experts there are.
   --  @param Packed The session's packed block, where it has one: the
   --    attention step then reads it with the packed kernel, and K_Base
   --    and V_Base go unread.
   --  @param Pack_Keys How the keys are packed into that block as they
   --    are placed, and where; At_Key then goes unread.
   --  @param Pack_Values The same for the values, and At_Value.
   --  @param Unpacked Where a packed session's batch may attend through
   --    the matrix instruction instead: the layer's packed keys and
   --    values are unpacked into the copy first, and the attention reads
   --    them there as an exact session's does. Taken where that kernel
   --    would be the one for the batch, and otherwise not.
   --  @param Sinks_At Where the heads' sinks begin in the cache, in
   --    elements, for a layer that has them, which the caller put there;
   --    zero for none.
   --  @param Alpha The clamped gate's slope, where Unit is three.
   --  @param Limit The clamped gate's limit, where Unit is three.
   --  @param Gate_Bias A mixture's bias on each expert's gate
   --    projection, Experts slices of Feed, or null for none: added to
   --    each member's gate arm before the gate, by a step that reads the
   --    routing for the expert.
   --  @param Up_Bias The same on the up projection, or null.
   --  @param Down_Bias The same on the projection down, Experts slices
   --    of the width, added after it and before the mix, or null.
   --  @param Query_Bias The query projection's bias, added to every
   --    position's queries before they are normalized or turned, or
   --    null for none.
   --  @param Key_Bias The same for the keys, or null.
   --  @param Value_Bias The same for the values, or null; Values then
   --    receives the biased values.
   --  @param KV_Bias Key_Bias and then Value_Bias in one array, or null:
   --    where it is given, the step that readies the heads adds all three
   --    biases as it reads, and the three steps that added them go.
   --  @param Out_Bias The bias on the way out of attention, added to the
   --    projection before the residual join, or null.
   --  @param Post_Attention_Norm The normalization Gemma 2 and 3 put on
   --    what attention produced before it joins the residual, a gain of
   --    Width, or null for none.
   --  @param Post_Feed_Norm The same on what the feed-forward produced,
   --    or null; refused with a mixture, whose sum joins the residual as
   --    it sums -- except After, where it is the normalization of that
   --    sum.
   --  @param Shifted True where the layer's normalizations are the
   --    centred ones with a shift that GPT-2, Phi-2, Falcon and Bert
   --    state: every normalization weight is then twice the width, the
   --    gain and after it the shift.
   --  @param After True for an architecture that normalizes on the way
   --    out of each sublayer, Bert's: Attention_Norm and Feed_Norm are
   --    empty, the projections read the layer's input as it is,
   --    Post_Attention_Norm normalizes the sum of the input and what
   --    attention produced, the feed-forward reads that sum and joins
   --    it, and Post_Feed_Norm normalizes the second sum into the
   --    layer's answer. Both must be present.
   --
   --  @param Head_Gates True for the hybrid architecture's attention
   --    layers, whose query projection is twice as wide -- each head's
   --    queries and then a gate for the head -- and whose blend is
   --    multiplied by the logistic of that gate before the projection
   --    out. The queries and the gates are picked apart on the device,
   --    and the value heads must be as wide as the query heads, since
   --    the gate is elementwise over the blend.
   --  @param Head_Gate_Rows LFM3's gate a head: a row of the width a
   --    query head, whose dot with the normalized input, through the
   --    logistic, scales the head's blend before the projection out.
   --  @param Shared_Gate A hybrid mixture's shared expert, the gated
   --    block every position goes through beside its chosen experts:
   --    its gate matrix. Not present for a mixture without one, and
   --    refused without a mixture.
   --  @param Shared_Up The shared expert's up matrix, the same shape.
   --  @param Shared_Down The shared expert's projection down.
   --  @param Shared_Router The row of the width whose score against the
   --    input, through the logistic, scales the shared expert's answer
   --    before it joins the sum.
   --  @param Linear_Mix A hybrid's linear layer in place of attention:
   --    the projection to the mixed row, queries, keys and values one
   --    after another. Present, the layer is the linear one -- the four
   --    projections, the convolution over the memory the ring keeps, the
   --    gated delta rule over the state it keeps, and the projection out
   --    in Weight -- and Query, Key, Value, the cache and the turning go
   --    unread; the feed-forward follows as for any layer.
   --  @param Linear_Z The projection to the gate rows.
   --  @param Linear_Alpha The projection to the alphas, one a value head.
   --  @param Linear_Beta The projection to the betas, one a value head.
   --  @param Conv The convolution's taps, Taps rows of Mix.
   --  @param Numbers A_log a value head, dt's bias a value head, and the
   --    gain a column, one after another.
   --  @param Linear The layer's geometry and the ring, as Add_Conv and
   --    Add_Rule take it, with Region_At the memory's place within a
   --    slot; the three row steps are filled in here.
   --  @param Linear_State_At The state's place within a slot.
   --  @param Linear_Record_At The records' place within a slot, where a
   --    check leaves records rather than states (rule_held.comp).
   --
   --  The two normalization weights are named by reference, as every
   --  weight the device keeps is: the device remembers a weight by its
   --  address, and an array passed by value is a copy at a new one each
   --  call. Null is a normalization the layer has not got.
   --
   --  Three shapes of the feed-forward besides the gated one and the
   --  mixture: a Feed_Norm that is null with After false runs the
   --  feed-forward beside attention, from the normalization on the way in
   --  (Falcon, Phi-2); a Gate that is not present is the one projection
   --  up with Unit alone on it, and Up_Bias is then that projection's own
   --  one slice rather than a mixture's stack, added before the unit;
   --  Down_Bias is the projection down's one slice for any dense layer,
   --  gated or not, added after it. And a Rotary of zero turns nothing, which is what
   --  an architecture that learned a row a position has: Turns is empty.
   --
   --  A caller must not carry out of a layer unless the next one will be
   --  taken whole as well: a layer that falls back reads the host's copy,
   --  and the host's copy is the thing carrying does not write.
   --  @param Pages_At A cache in pages rather than in blocks: where the
   --    batch's page table for this layer begins, in elements, a word a
   --    page; K_Base and V_Base are then offsets inside a page. A round's
   --    rows carry their own tables in the per-row table, where a block's
   --    base was. Zero with Page_Shift for a cache in blocks.
   --  @param Page_Shift The page's width in positions, as a shift, or
   --    zero for a cache in blocks.
   --  @param First_Position Which position of its session the batch's
   --    first row is, for a cache in pages: where the step that places
   --    puts it, At_Key and At_Value being offsets inside a page.
   --  @param No_Feed The front half alone: the normalization, attention or
   --    the delta rule, the projection out and the join, and no feed-forward
   --    -- the residual after attention lands in Into for the host to run
   --    the feed-forward on. For a mixture too large for the device, whose
   --    experts the processor runs. Refused with Carry_Out and with After.
   --  @param MLA_Latent DeepSeek's latent attention, where the layer is
   --    one: the latent's projection, the first row range of attn_kv_a_mqa.
   --    Query is then the plain query projection, and Key and Value only
   --    say how many rows the keys and the values are.
   --  @param MLA_Rope The rotated slice's projection, the rest of
   --    attn_kv_a_mqa, one slice every key head shares.
   --  @param MLA_Norm The latent's normalization gain.
   --  @param MLA_Up The latent's up projection, each head's keys' plain
   --    part then its values.
   --  @param MLA_Absorb Each head's key rows of MLA_Up turned on their side,
   --    where the attention is absorbed: present, the layer's cache is the
   --    latent and its rotated slice, every query head folded through its
   --    own and its blend taken back out through MLA_Up's value rows.
   --  @param MLA_Expand_At With MLA_Absorb, a batch over the whole of its
   --    session: where in the cache's numbering, as a block of its own, the
   --    keys and values it attends may be laid out a head at a time. The
   --    batch then attends those, through MLA_Up as the heads were before
   --    there was absorbing -- a fifth of the work a key -- and still
   --    places the latent where every later token reads it. The room holds
   --    Last + Positions positions' keys, then their values; the first
   --    Last of each Expand_Latent laid out. Zero for none.
   --  @param Stream_Feed Whether the dense feed-forward's gate, up and down
   --    are uploaded for this batch alone rather than kept: a split dense
   --    model's layer whose feed-forward the processor holds, run whole on
   --    the device for a batch long enough that the upload is the lesser
   --    cost.
   --  @param Segments_At Where, in the cache's floats, a table of each
   --    position's first and last key begins, two a position, for a
   --    batch whose positions attend only within their own segments --
   --    Qwen2.5-VL's windows of a picture -- or zero for one attending
   --    over First .. Last. Refused but both ways, without a window, and
   --    where the short span's kernel would not take the batch.
   --  @param Value_Gain Where the values are normalized a head, Gemma4's
   --    way, the gain (ones, one head wide); null for no normalization.
   --  @param Reads_Other Whether the layer keeps no keys or values and
   --    attends another layer's, which K_Base and V_Base then name: no key
   --    or value projection, and nothing placed. Key and Value are unread.
   --  @param Input_Gate Gemma4's embedding a layer, at the layer's end:
   --    the layer's answer gated down through Input_Gate and the Gaussian
   --    unit, multiplied by Layer_Input (a row of the gate's rows a
   --    position), projected back up by Input_Proj, normalized by
   --    Input_Post_Norm and joined to the answer. Empty for none.
   --  @param Input_Proj See Input_Gate.
   --  @param Input_Post_Norm See Input_Gate.
   --  @param Layer_Input See Input_Gate; read for this run alone.
   --  @param Output_Scale Gemma4's scale on the layer's answer, as a row of
   --    the model's width every element of which is the scale, multiplied
   --    in last; null for none.
   --  @param Fused_Stack Gemma4's experts' gate and up as one stack, each
   --    expert's gate rows then its up rows, read in place of Gate_Stack
   --    and Up_Stack; empty for none.
   --  @param Expert_Norm Gemma4's mixture: the experts' own normalization
   --    of the residual, which the router and the experts read, beside the
   --    dense feed-forward (Gate, Up, Down) that reads Feed_Norm's. Its
   --    dense answer is normalized by Dense_Post_Norm, the experts' sum --
   --    each expert's answer scaled by its row of Expert_Scales (a width a
   --    row) -- by Expert_Post_Norm, the two added and normalized by
   --    Post_Feed_Norm, then joined. Null for any other mixture.
   --  @param Dense_Post_Norm See Expert_Norm.
   --  @param Expert_Post_Norm See Expert_Norm.
   --  @param Expert_Scales See Expert_Norm.
   procedure Whole_Layer
     (Residual       : Model_Runner.Tensors.Real_Array;
      Attention_Norm : Model_Runner.Tensors.Real_Array_Access;
      Feed_Norm      : Model_Runner.Tensors.Real_Array_Access;
      Epsilon        : Model_Runner.Numerics.Real;
      Query          : Model_Runner.Tensors.View;
      Key            : Model_Runner.Tensors.View;
      Value          : Model_Runner.Tensors.View;
      Turns          : Model_Runner.Numerics.Wide_Real_Array;
      Head_Size      : Natural;
      Rotary         : Natural;
      Split          : Boolean;
      At_Key         : Model_Runner.Numerics.Element_Count;
      At_Value       : Model_Runner.Numerics.Element_Count;
      Heads          : Natural;
      Value_Size     : Natural;
      Group_Size     : Natural;
      First          : Natural;
      Last           : Natural;
      K_Base         : Model_Runner.Numerics.Element_Count;
      V_Base         : Model_Runner.Numerics.Element_Count;
      KV_Width       : Natural;
      V_Width        : Natural;
      Scale          : Model_Runner.Numerics.Real;
      Cap            : Model_Runner.Numerics.Real;
      Weight         : Model_Runner.Tensors.View;
      Gate           : Model_Runner.Tensors.View;
      Up             : Model_Runner.Tensors.View;
      Down           : Model_Runner.Tensors.View;
      Unit           : Natural;
      Keys           : Model_Runner.Tensors.Real_Array_Access;
      Values         : Model_Runner.Tensors.Real_Array_Access;
      Into           : Model_Runner.Tensors.Real_Array_Access;
      Ok             : out Boolean;
      Positions      : Natural := 1;
      Window         : Natural := 0;
      Causal         : Boolean := True;
      Max_Bias       : Model_Runner.Numerics.Real := 0.0;
      Cancel         : Model_Runner.Cancellation.Token_Reference := null;
      Carry_In       : Boolean := False;
      Carry_Out      : Boolean := False;
      Mirror         : Boolean := True;
      Query_Norm     : Model_Runner.Tensors.Real_Array_Access := null;
      Key_Norm       : Model_Runner.Tensors.Real_Array_Access := null;
      Router         : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Router_Bias    : Model_Runner.Tensors.Real_Array_Access := null;
      Gate_Stack     : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Up_Stack       : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Down_Stack     : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Feed           : Natural := 0;
      Used           : Natural := 0;
      Experts        : Natural := 0;
      Packed         : Packed_Cache := Not_Packed;
      Pack_Keys      : Packing_Shape := Not_Packing;
      Pack_Values    : Packing_Shape := Not_Packing;
      Unpacked       : Unpacking_Shape := Not_Unpacked;
      Sinks_At       : Natural := 0;
      Alpha : Model_Runner.Numerics.Real := 0.0;
      Limit : Model_Runner.Numerics.Real := 0.0;
      Gate_Bias      : Model_Runner.Tensors.Real_Array_Access := null;
      Up_Bias        : Model_Runner.Tensors.Real_Array_Access := null;
      Down_Bias      : Model_Runner.Tensors.Real_Array_Access := null;
      Query_Bias     : Model_Runner.Tensors.Real_Array_Access := null;
      Key_Bias       : Model_Runner.Tensors.Real_Array_Access := null;
      Value_Bias     : Model_Runner.Tensors.Real_Array_Access := null;
      KV_Bias        : Model_Runner.Tensors.Real_Array_Access := null;
      Out_Bias       : Model_Runner.Tensors.Real_Array_Access := null;
      Post_Attention_Norm : Model_Runner.Tensors.Real_Array_Access := null;
      Post_Feed_Norm      : Model_Runner.Tensors.Real_Array_Access := null;
      Shifted        : Boolean := False;
      After          : Boolean := False;
      Head_Gates     : Boolean := False;
      Head_Gate_Rows : Model_Runner.Tensors.Real_Array_Access := null;
      Shared_Gate    : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Shared_Up      : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Shared_Down    : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Shared_Router  : Model_Runner.Tensors.Real_Array_Access := null;
      Linear_Mix     : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Linear_Z       : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Linear_Alpha   : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Linear_Beta    : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Conv           : Model_Runner.Tensors.Real_Array_Access := null;
      Numbers        : Model_Runner.Tensors.Real_Array_Access := null;
      Linear         : Model_Runner.Platform.Device.Products.Linear_Shape :=
        (others => <>);
      Linear_State_At : Natural := 0;
      Linear_Record_At : Natural := 0;
      Pages_At       : Natural := 0;
      Page_Shift     : Natural := 0;
      First_Position : Natural := 0;
      No_Feed        : Boolean := False;

      MLA_Latent     : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      MLA_Rope       : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      MLA_Norm       : Model_Runner.Tensors.Real_Array_Access := null;
      MLA_Up         : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Stream_Feed    : Boolean := False;
      MLA_Absorb     : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      MLA_Expand_At  : Model_Runner.Numerics.Element_Count := 0;
      Segments_At    : Natural := 0;
      Value_Gain     : Model_Runner.Tensors.Real_Array_Access := null;
      Reads_Other    : Boolean := False;
      Input_Gate     : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Input_Proj     : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Input_Post_Norm : Model_Runner.Tensors.Real_Array_Access := null;
      Layer_Input    : Model_Runner.Tensors.Real_Array_Access := null;
      Output_Scale   : Model_Runner.Tensors.Real_Array_Access := null;
      Fused_Stack    : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Expert_Norm    : Model_Runner.Tensors.Real_Array_Access := null;
      Dense_Post_Norm  : Model_Runner.Tensors.Real_Array_Access := null;
      Expert_Post_Norm : Model_Runner.Tensors.Real_Array_Access := null;
      Expert_Scales  : Model_Runner.Tensors.Real_Array_Access := null);

   --  Whether the last Whole_Layer refused a layer it was carried into and
   --  could not bring that layer's input home from the device. A caller
   --  that carried in fails the evaluation then: the host's copy is the
   --  layer before's, and a layer run from it answers wrong.
   --
   --  @return True where the carried activation was lost.
   function Carry_Lost return Boolean;

   --  A gated feed-forward block, whole, in one submission.
   --
   --  The gate and up projections read the same normalized input; a unit is
   --  put on the first and multiplied by the second; the down projection
   --  reads that. Sent this way, neither arm nor the combined value ever
   --  leaves the device -- only what the down projection produced comes back.
   --  Sent as separate calls it is two submissions and four arrays crossing
   --  the interface.
   --
   --  Only for the gated arrangement. An architecture with one arm and no
   --  gate has nothing to combine and uses the ordinary dispatch.
   --
   --  @param Gate Matrix for the gate arm.
   --  @param Up Matrix for the other arm.
   --  @param Down Matrix the combined value is read by.
   --  @param Vector The normalized input both arms read.
   --  @param Spread How many positions that input holds. The combining is
   --    elementwise over whatever the arms produce, so a batch needs no
   --    other handling than its length.
   --  @param Unit Which unit the gate arm takes: zero for the
   --    sigmoid-weighted one, one for the Gaussian one.
   --  @param Into Receives what the down projection produced.
   --  @param Status Success, or why not.
   --  @param Cancel Token a caller may set to ask for a stop.
   --  @param Alpha The clamped gate's slope, where Unit is three.
   --  @param Limit The clamped gate's limit, where Unit is three.
   procedure Dispatch_Gated
     (Gate   : Model_Runner.Tensors.View;
      Up     : Model_Runner.Tensors.View;
      Down   : Model_Runner.Tensors.View;
      Vector : Model_Runner.Tensors.Real_Array_Access;
      Spread : Model_Runner.Numerics.Element_Count;
      Unit   : Natural;
      Into   : Model_Runner.Tensors.Real_Array_Access;
      Status : out Model_Runner.Errors.Error_Info;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Alpha : Model_Runner.Numerics.Real := 0.0;
      Limit : Model_Runner.Numerics.Real := 0.0);

   --  A feed-forward block without a gate, whole, in one submission: the
   --  projection up and its bias, a unit on what that made, the projection
   --  down chained to it and its bias. Only what the projection down made
   --  comes back. A picture encoder's block is this, over 4,096 patches,
   --  and sent as two products with the unit on the host its hidden
   --  activation crossed the interface twice.
   --
   --  @param Up Matrix up; its rows are Down's columns.
   --  @param Up_Bias One element a row of Up, or null for none.
   --  @param Down Matrix down.
   --  @param Down_Bias One element a row of Down, or null for none.
   --  @param Vector The input, Spread positions of Up's columns.
   --  @param Spread How many positions.
   --  @param Unit Zero for the sigmoid-weighted unit, one for the Gaussian
   --    one in its tanh form.
   --  @param Into Receives what the projection down made, Spread rows.
   --  @param Status Success, or why not.
   --  @param Cancel Token a caller may set to ask for a stop.
   procedure Dispatch_Feed
     (Up        : Model_Runner.Tensors.View;
      Up_Bias   : Model_Runner.Tensors.Real_Array_Access;
      Down      : Model_Runner.Tensors.View;
      Down_Bias : Model_Runner.Tensors.Real_Array_Access;
      Vector    : Model_Runner.Tensors.Real_Array_Access;
      Spread    : Model_Runner.Numerics.Element_Count;
      Unit      : Natural;
      Into      : Model_Runner.Tensors.Real_Array_Access;
      Status    : out Model_Runner.Errors.Error_Info;
      Cancel    : Model_Runner.Cancellation.Token_Reference := null);

   --  The same product for each vector of a batch.
   --
   --  A batch of one is what the evaluator hands a backend that says it does
   --  not batch, and it still comes through this path. So this is not a
   --  refusal but a loop: one whole product per vector, which is the saving
   --  this backend declines to make and the reason it reports that it does
   --  not batch.
   --
   --  @param Weight Weight view; must be binary32.
   --  @param Vectors Count vectors of Weight's column count, one after
   --    another.
   --  @param Count How many.
   --  @param Target Receives Count results of Weight's row count.
   --  @param Cancel Stop request to watch, or null for none, as in Dispatch.
   --  @param Status Success, or what one product would have said.
   --  @param Exact True reads the vectors in binary32 whatever their count:
   --    the row kernel rather than the matrix tile, whose operand is half
   --    precision. For a caller whose vectors go through many products in
   --    a row, where the halves compound; slower, since the row kernel
   --    reads the weights once a group of vectors.
   procedure Dispatch_Batch
     (Weight  : Model_Runner.Tensors.View;
      Vectors : Model_Runner.Tensors.Real_Array_Access;
      Count   : Model_Runner.Numerics.Element_Count;
      Target  : Model_Runner.Tensors.Real_Array_Access;
      Status  : out Model_Runner.Errors.Error_Info;
      Cancel  : Model_Runner.Cancellation.Token_Reference := null;
      Exact   : Boolean := False);

   --  How many experts one gathered mixture may read at once.
   Max_Members : constant := 16;

   --  How many experts a route may choose. The gather still reads Max_Members
   --  at once, so a wider route is read in chunks; the route buffer and the
   --  route shader hold the whole chosen set. Mirrors Products.Max_Route.
   Max_Route : constant := 64;

   --  Whether the routing steps leave the chosen experts' shares as the
   --  softmax gave them; see Platform.Device.Products.Keep_Route_Shares.
   --
   --  @param Keep True for a mixture that does not renormalize them.
   procedure Keep_Route_Shares (Keep : Boolean);

   --  Selected expert indices in the order used by a gathered mixture product.
   type Member_List is array (1 .. Max_Members) of Natural;

   --  A batch's choices, position by position.
   type Choice_Array is array (Natural range <>) of Natural;

   --  One expert's product over a batch, read out of the stack it is a
   --  slice of.
   --
   --  The same answer Dispatch_Batch gives for the slice's own view, and a
   --  different thing to the device: the stack is what is uploaded and
   --  kept, once, and the slice is an offset into it. A prompt that reads
   --  its experts this way and a token that reads them gathered share one
   --  resident copy of each stack rather than holding a slice beside it.
   --
   --  @param Stack The whole stack, every expert's rows one after another.
   --  @param Each Rows one expert's slice holds.
   --  @param Member Which expert, counting from zero.
   --  @param Vectors Count vectors of the stack's column count.
   --  @param Count How many.
   --  @param Target Receives Count results of Each rows.
   --  @param Status Success, or what one product would have said.
   --  @param Cancel Stop request to watch, or null for none.
   --  @param Gates The mixture's gate stack, where Stack is it or its up
   --    stack: the two may be held as one region (Hold_Pair), which is
   --    then what is read.
   --  @param Ups The mixture's up stack, likewise.
   procedure Dispatch_Slice
     (Stack   : Model_Runner.Tensors.View;
      Each    : Model_Runner.Numerics.Element_Count;
      Member  : Natural;
      Vectors : Model_Runner.Tensors.Real_Array_Access;
      Count   : Model_Runner.Numerics.Element_Count;
      Target  : Model_Runner.Tensors.Real_Array_Access;
      Status  : out Model_Runner.Errors.Error_Info;
      Cancel  : Model_Runner.Cancellation.Token_Reference := null;
      Gates   : Model_Runner.Tensors.View := Model_Runner.Tensors.Empty_View;
      Ups     : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View);

   --  A token's mixture, as one submission: the chosen experts' gate and
   --  up projections gathered into one dispatch each, the gate's unit and
   --  the multiply on the device, and the projections down gathered into
   --  one more, each reading its own expert's gated vector.
   --
   --  What comes back is one vector of the width a projection down makes
   --  for each member, in the order the members were given, unweighted:
   --  the shares and the sum stay with the caller, in the order it has
   --  always added them. Biases the experts carry are not applied here;
   --  a caller whose architecture has them takes the slice-at-a-time road.
   --
   --  @param Gates The gate stack: Members' slices of Feed rows.
   --  @param Ups The up stack, the same shape.
   --  @param Downs The down stack: slices of Width rows of Feed columns.
   --  @param Feed Rows one gate or up slice holds.
   --  @param Width Rows one down slice holds.
   --  @param Members Which experts, counting from zero.
   --  @param Count How many of Members are meant.
   --  @param Unit Which unit the gate applies, as Add_Combination takes it.
   --  @param Vector The normalized activation every gate and up reads.
   --  @param Target Receives Count vectors of Width.
   --  @param Status Success, or the first refusal.
   --  @param Cancel Stop request to watch, or null for none.
   --  @param Alpha The clamped gate's slope, where Unit is three.
   --  @param Limit The clamped gate's limit, where Unit is three.
   --  @param Gate_Bias A bias on each expert's gate projection, Experts
   --    slices of Feed, added to each member's gate arm before the gate,
   --    or null for none.
   --  @param Up_Bias The same on the up projection, or null.
   --  @param Down_Bias The same on the projection down, Experts slices of
   --    Width, added after it, or null.
   procedure Dispatch_Mixture
     (Gates   : Model_Runner.Tensors.View;
      Ups     : Model_Runner.Tensors.View;
      Downs   : Model_Runner.Tensors.View;
      Feed    : Model_Runner.Numerics.Element_Count;
      Width   : Model_Runner.Numerics.Element_Count;
      Members : Member_List;
      Count   : Positive;
      Unit    : Natural;
      Vector  : Model_Runner.Tensors.Real_Array_Access;
      Target  : Model_Runner.Tensors.Real_Array_Access;
      Status  : out Model_Runner.Errors.Error_Info;
      Cancel  : Model_Runner.Cancellation.Token_Reference := null;
      Alpha : Model_Runner.Numerics.Real := 0.0;
      Limit : Model_Runner.Numerics.Real := 0.0;
      Gate_Bias : Model_Runner.Tensors.Real_Array_Access := null;
      Up_Bias   : Model_Runner.Tensors.Real_Array_Access := null;
      Down_Bias : Model_Runner.Tensors.Real_Array_Access := null);

   --  Packed native input reuse in the existing device engine.
   --  @return Reuses recorded since device open.
   function Reference_Packing_Reuses return Natural;

   --  Reference SiTU and native integer chaining capability for the active device.
   --  @return False when any required pipeline or arithmetic mode is unavailable.
   function Takes_Reference_Mixture return Boolean;

   --  Execute selected physical expert views, reference SiTU, down packing
   --  and ordered weighted accumulation in one existing device sequence.
   --  @param Gates Selected native gate matrices in routing order.
   --  @param Ups Matching native up matrices.
   --  @param Downs Matching native down matrices.
   --  @param Shares Already normalized/scaled route shares in the same order.
   --  @param Vector One normalized decoder input.
   --  @param Target Receives only the final weighted result on success.
   --  @param Gate_Cap Positive gate softcap.
   --  @param Up_Cap Positive up softcap.
   --  @param Status Structured capability, shape or execution result.
   --  @param Cancel Existing cooperative cancellation token.
   --  @param Count Token rows; shares are expert-major, Count per routed expert.
   procedure Dispatch_Reference_Mixture
     (Gates, Ups, Downs : Model_Runner.Tensors.View_Group;
      Shares : Model_Runner.Numerics.Real_Array;
      Vector, Target : Model_Runner.Tensors.Real_Array_Access;
      Gate_Cap, Up_Cap : Model_Runner.Numerics.Real;
      Status : out Model_Runner.Errors.Error_Info;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Count : Positive := 1);

   --  Submit up to ten same-shape resident experts together, four steps each.
   --  @param Gates Physical native gate matrices, one per expert.
   --  @param Ups Matching up matrices.
   --  @param Downs Matching down matrices.
   --  @param Vectors Gathered rows for each expert, Count rows each.
   --  @param Count Common token-row count, one through 128.
   --  @param Targets Final down rows; none are committed when validation fails.
   --  @param Gate_Cap Positive reference SiTU gate softcap.
   --  @param Up_Cap Positive reference SiTU up softcap.
   --  @param Status Structured capability, shape, memory or execution result.
   --  @param Cancel Existing cancellation token; one device owner is retained.
   procedure Dispatch_Reference_Experts
     (Gates, Ups, Downs : Model_Runner.Tensors.View_Group;
      Vectors : Model_Runner.Tensors.Target_Group;
      Count : Model_Runner.Numerics.Element_Count;
      Targets : Model_Runner.Tensors.Target_Group;
      Gate_Cap, Up_Cap : Model_Runner.Numerics.Real;
      Status : out Model_Runner.Errors.Error_Info;
      Cancel : Model_Runner.Cancellation.Token_Reference := null);

   --  Run one resident native expert over independent token rows in one sequence.
   --  @param Gate Native gate projection for one physical expert.
   --  @param Up Native up projection with the same shape.
   --  @param Down Native down projection.
   --  @param Vectors Gathered normalized rows in token order.
   --  @param Count Number of rows, one through 128.
   --  @param Target Receives only final down-projection rows on success.
   --  @param Gate_Cap Positive SiTU gate softcap.
   --  @param Up_Cap Positive SiTU up softcap.
   --  @param Status Structured shape, capability or execution result.
   --  @param Cancel Existing cooperative cancellation token.
   procedure Dispatch_Reference_Expert
     (Gate, Up, Down : Model_Runner.Tensors.View;
      Vectors : Model_Runner.Tensors.Real_Array_Access;
      Count : Model_Runner.Numerics.Element_Count;
      Target : Model_Runner.Tensors.Real_Array_Access;
      Gate_Cap, Up_Cap : Model_Runner.Numerics.Real;
      Status : out Model_Runner.Errors.Error_Info;
      Cancel : Model_Runner.Cancellation.Token_Reference := null);

   --  One expert's whole feed-forward over a batch, as one submission:
   --  its gate and up slices over every vector, the unit and the multiply
   --  on the device, and its slice down over what that made. The same
   --  four steps Dispatch_Mixture records for a token's several experts,
   --  for one expert and a batch's several positions -- so a prompt and a
   --  token put the gate through the same kernel and agree to the bit.
   --
   --  @param Gates The gate stack, as in Dispatch_Mixture.
   --  @param Ups The up stack.
   --  @param Downs The down stack.
   --  @param Feed Rows one gate or up slice holds.
   --  @param Width Rows one down slice holds.
   --  @param Member Which expert.
   --  @param Unit Which unit the gate applies.
   --  @param Vectors Count vectors of Width.
   --  @param Count How many.
   --  @param Target Receives Count vectors of Width.
   --  @param Status Success, or the first refusal.
   --  @param Cancel Stop request to watch, or null for none.
   --  @param Alpha The clamped gate's slope, where Unit is three.
   --  @param Limit The clamped gate's limit, where Unit is three.
   --  @param Gate_Bias A bias on each expert's gate projection, Experts
   --    slices of Feed, added to each member's gate arm before the gate,
   --    or null for none.
   --  @param Up_Bias The same on the up projection, or null.
   --  @param Down_Bias The same on the projection down, Experts slices of
   --    Width, added after it, or null.
   procedure Dispatch_Expert
     (Gates   : Model_Runner.Tensors.View;
      Ups     : Model_Runner.Tensors.View;
      Downs   : Model_Runner.Tensors.View;
      Feed    : Model_Runner.Numerics.Element_Count;
      Width   : Model_Runner.Numerics.Element_Count;
      Member  : Natural;
      Unit    : Natural;
      Vectors : Model_Runner.Tensors.Real_Array_Access;
      Count   : Model_Runner.Numerics.Element_Count;
      Target  : Model_Runner.Tensors.Real_Array_Access;
      Status  : out Model_Runner.Errors.Error_Info;
      Cancel  : Model_Runner.Cancellation.Token_Reference := null;
      Alpha : Model_Runner.Numerics.Real := 0.0;
      Limit : Model_Runner.Numerics.Real := 0.0;
      Gate_Bias : Model_Runner.Tensors.Real_Array_Access := null;
      Up_Bias   : Model_Runner.Tensors.Real_Array_Access := null;
      Down_Bias : Model_Runner.Tensors.Real_Array_Access := null);

   --  A batch's routing, decided on the device: the router's product over
   --  every position and the choosing after it, as one submission, with
   --  the choice read back -- Used expert numbers and Used shares a
   --  position, the shares as the bits of a binary32.
   --
   --  Here so that a prompt chooses its experts through the same kernel a
   --  token does. The host's softmax sums in binary64 and the device's in
   --  binary32, and the two can differ in the last bit of a share -- or,
   --  on a near tie, in which expert is chosen -- and a batch and a token
   --  that chose differently would answer differently.
   --
   --  @param Router The router's matrix, Experts rows of the width.
   --  @param Router_Bias A bias added before the choosing, or null.
   --  @param Experts How many experts there are.
   --  @param Used How many a position chooses.
   --  @param Vectors Count normalized positions of the width.
   --  @param Count How many.
   --  @param Choice Receives Count * Used expert numbers, position by
   --    position, best first.
   --  @param Shares Receives Count * Used shares in the same order, each
   --    position's summing to one.
   --  @param Status Success, or the first refusal.
   --  @param Cancel Stop request to watch, or null for none.
   procedure Dispatch_Route
     (Router      : Model_Runner.Tensors.View;
      Router_Bias : Model_Runner.Tensors.Real_Array_Access;
      Experts     : Natural;
      Used        : Natural;
      Vectors     : Model_Runner.Tensors.Real_Array_Access;
      Count       : Model_Runner.Numerics.Element_Count;
      Choice      : out Choice_Array;
      Shares      : out Model_Runner.Numerics.Real_Array;
      Status      : out Model_Runner.Errors.Error_Info;
      Cancel      : Model_Runner.Cancellation.Token_Reference := null);

   --  The experts a front half chose on the device, where it was handed
   --  the layer's router: the front half of a split mixture's layer, for
   --  a token or a short batch -- a drafted round's check -- routes before
   --  it comes home, so the host's experts start from the choice rather
   --  than a product of their own. Found is False where the last front
   --  half routed nothing, or routed with another router or another
   --  number of positions. Taken once.
   --
   --  @param Router The router the host would route with.
   --  @param Used Experts a position takes.
   --  @param Count Positions routed.
   --  @param Choice Receives the experts, position by position, best
   --    first.
   --  @param Shares Receives their shares, renormalized, in the same
   --    order.
   --  @param Found True where the choice was there to take.
   procedure Take_Front_Route
     (Router : Model_Runner.Tensors.View;
      Used   : Natural;
      Count  : Positive;
      Choice : out Choice_Array;
      Shares : out Model_Runner.Numerics.Real_Array;
      Found  : out Boolean);

   --  The most positions a front half routes for the host.
   Front_Route_Most : constant := 8;

   --  Put a matrix on the device and keep it, computing nothing.
   --
   --  What a product does before it dispatches, without the dispatch, so
   --  that a load can put a model's matrices where its tokens will read
   --  them before anyone is waiting: a mixture's experts are touched by
   --  the tokens that route to them, and a fresh process generated its
   --  first hundred tokens at half speed while it uploaded them a few at
   --  a time.
   --
   --  @param Weight The matrix, whole.
   --  @param Status Success, or why the device would not hold it -- which
   --    is not a fault of the model: a product will upload it as it is
   --    wanted, as it always did.
   --  @param Ahead True where a sequence may be in flight: the matrix goes
   --    up beside it, and is not held where only giving back a kept one
   --    would make room. See Products.Hold.
   procedure Hold
     (Weight : Model_Runner.Tensors.View;
      Status : out Model_Runner.Errors.Error_Info;
      Ahead  : Boolean := False);

   --  Whether all three matrices of one expert are already resident under
   --  their individual slice identities.  This is deliberately distinct
   --  from a resident stack: a split mixture keeps only selected experts.
   --
   --  @param Gate Expert gate matrix.
   --  @param Up Expert up-projection matrix.
   --  @param Down Expert down-projection matrix.
   --  @return True when every matrix is resident.
   function Expert_Held
     (Gate : Model_Runner.Tensors.View;
      Up   : Model_Runner.Tensors.View;
      Down : Model_Runner.Tensors.View) return Boolean;

   --  Opportunistically retain one expert without evicting any matrix.
   --  Admission is all or nothing: if free device budget cannot hold every
   --  missing arm, any arm admitted by this call is given back.  Existing
   --  arms are left alone.
   --
   --  @param Gate Expert gate matrix.
   --  @param Up Expert up-projection matrix.
   --  @param Down Expert down-projection matrix.
   --  @param Held True when the whole expert is resident on return.
   procedure Hold_Expert
     (Gate : Model_Runner.Tensors.View;
      Up   : Model_Runner.Tensors.View;
      Down : Model_Runner.Tensors.View;
      Held : out Boolean);

   --  Hold a mixture's gate and up stacks, as Hold holds one: where the
   --  two lie as one region the gated gather reads, the region, which is
   --  what every step reading either then names; otherwise each.
   --
   --  @param Gates The gate stack, whole.
   --  @param Ups The up stack, whole.
   --  @param Status Success, or why the device would not hold them.
   procedure Hold_Pair
     (Gates  : Model_Runner.Tensors.View;
      Ups    : Model_Runner.Tensors.View;
      Status : out Model_Runner.Errors.Error_Info);

   --  Append one unkept packed-attention step to an existing gate sequence.
   --  @param Steps Sequence already containing the raw gate projection.
   --  @param Query_At Query offset in the shared caller activation.
   --  @param Added True when one compatible step was recorded.
   type Attention_Recorder is access procedure
     (Steps : in out Product_Sequence; Query_At : Natural; Added : out Boolean);

   --  Project a gate, apply the native logistic to it and multiply Value,
   --  then project the weighted value, in one existing device sequence.
   --  @param Gate Matrix from Input to the gate width.
   --  @param Projection Matrix from the weighted value to Into.
   --  @param Count Number of complete token rows.
   --  @param Input Complete input rows.
   --  @param Value Attention row multiplied by the gate.
   --  @param Raw_Gate Receives the raw projection for mandatory validation.
   --  @param Into Receives the final projection.
   --  @param Weighted Optional actual weighted input, for observers.
   --  @param Done True after successful execution; False for unsupported shapes.
   --  @param Status Success or a structured runtime failure.
   --  @param Cancel Cooperative cancellation for the complete sequence.
   --  @param Conv_Taps Optional three/four-tap channel-major output convolution.
   --  @param Conv_History Previous raw values per output channel; committed
   --    only after successful device execution.
   --  @param Raw_Output Required pre-convolution output when Conv_Taps is given.
   --  @param Reference_Arithmetic Use exact native integer packing, sigmoid and fused convolution.
   --  @param Residual Optional final residual, added after convolution in the same sequence.
   --  @param Attention Optional native packed-attention producer; Value then holds its queries.
   procedure Gate_And_Project
     (Gate, Projection : Model_Runner.Tensors.View;
      Input, Value, Raw_Gate, Into : Model_Runner.Tensors.Real_Array_Access;
      Weighted : Model_Runner.Tensors.Real_Array_Access;
      Done : out Boolean;
      Status : out Model_Runner.Errors.Error_Info;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Count : Positive := 1;
      Conv_Taps : Model_Runner.Numerics.Real_Array := [];
      Conv_History : Model_Runner.Tensors.Real_Array_Access := null;
      Raw_Output : Model_Runner.Tensors.Real_Array_Access := null;
      Reference_Arithmetic : Boolean := False;
      Residual : Model_Runner.Tensors.Real_Array_Access := null;
      Attention : Attention_Recorder := null);

   --  Project native loop controls and blend their messages in one sequence.
   --  @param Down Low-rank projection of Joined.
   --  @param Gain Learned gain projection of the low-rank result.
   --  @param Forget Learned forget projection of the low-rank result.
   --  @param Joined Normalized value/message rows.
   --  @param Value Rows replaced by the gated blend after successful execution.
   --  @param Message Unnormalized message rows consumed by the blend.
   --  @param Down_Row Receives the raw low-rank projection for observers/checks.
   --  @param Gain_Row Receives the raw gain projection for mandatory checks.
   --  @param Forget_Row Receives the raw forget projection for mandatory checks.
   --  @param Count Number of token rows.
   --  @param Done True after the complete sequence executed.
   --  @param Status Structured execution result.
   --  @param Cancel Cooperative cancellation token.
   procedure Control_And_Blend
     (Down, Gain, Forget : Model_Runner.Tensors.View;
      Joined, Value, Message, Down_Row, Gain_Row, Forget_Row : Model_Runner.Tensors.Real_Array_Access;
      Count : Positive; Done : out Boolean; Status : out Model_Runner.Errors.Error_Info;
      Cancel : Model_Runner.Cancellation.Token_Reference := null);

   --  Normalize and project a complete row in the existing device sequence.
   --  @param Projection Output matrix, whose columns match Input.
   --  @param Gain Learned normalization gains.
   --  @param Epsilon Root-mean-square stabilizer.
   --  @param Input Row before normalization.
   --  @param Normalized Actual normalized row, returned for session state.
   --  @param Output Projected output before logit processing.
   --  @param Done True when the sequence executed.
   --  @param Status Structured execution result.
   --  @param Cancel Cooperative cancellation token.
   procedure Normalize_Output
     (Projection : Model_Runner.Tensors.View;
      Gain : Model_Runner.Numerics.Real_Array;
      Epsilon : Model_Runner.Numerics.Real;
      Input, Normalized, Output : Model_Runner.Tensors.Real_Array_Access;
      Done : out Boolean; Status : out Model_Runner.Errors.Error_Info;
      Cancel : Model_Runner.Cancellation.Token_Reference := null);

private

   --  Process-wide engine, shared with the test-only child for deterministic failure injection.
   Engine : Model_Runner.Platform.Device.Products.Engine;

   subtype Real_Array is Model_Runner.Numerics.Real_Array;

end Model_Runner.Backend.Device;
