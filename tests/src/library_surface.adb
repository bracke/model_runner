package body Library_Surface is

   type Text_Access is access constant String;

   --  Held without a bound on purpose. It was `array (1 .. 39)` and every
   --  name added had to have the bound raised beside it; one that did not
   --  raised Constraint_Error where the package is elaborated, which is
   --  before the check this list is for can say anything -- so the gate
   --  died rather than reported, and a reader looking for the word "fail"
   --  in its output saw a clean run.
   type Text_List is array (Positive range <>) of Text_Access;

   --  The codec's other half.
   Held : constant Text_List :=
     [
      --  An embedding caller binds coordinated snapshots through the owner API.
      new String'("Snapshot_Identity"),

      --  Opt-in prefix retention and its diagnostic for embedded callers.
      new String'("Reuse_Prompt_Prefix"),
      new String'("Reused_Prompt_Tokens"),
      --  Stopping a commit short at a crash point: for the tests that
      --  crash a commit at each and reopen the store, and nothing else.
      new String'("Crash_At"),

      --  Candidate-local fault boundaries for deterministic export and
      --  publication recovery tests, separate from inference hot paths.
      new String'("Arm_Checkpoint"),
      new String'("Disarm_Checkpoint"),

      --  Having a later sync fail: for the tests of what a write does when
      --  the device will not take it, and nothing else.
      new String'("Fail_Next"),

      --  Taking syncs as done: for the test suite, whose files are thrown
      --  away, and nothing else.
      new String'("Skip_Syncs"),

      --  How many stacks fetched ahead wait untaken: for the test that a
      --  paired mixture's read-ahead is taken, which nothing else asks.
      new String'("Prefetches_Held"),

      --  An invocation's replies as kept: for the tests that they are kept
      --  whole, each on its own; a person reads them in the record.
      new String'("Replies_Of"),

      --  And what it was told, for the same tests.
      new String'("Told_Of"),

      --  The backend run takes unasked, for tests speed: the tool measures
      --  the run run makes, so it asks run's own decision.
      new String'("Unasked_Backend"),

      --  The admission stamp a registered graph was recorded under before content hashes: for the
      --  automatic integration tool's audit and the snapshot test, which ask it; the program does not.
      new String'("Prior_Revision"),

      --  One symbol by its full name, the first declared. The sym command
      --  and a work agent's find_symbol list every declaration of a name;
      --  a caller that wants the one asks.
      new String'("Symbol_Of"),

      --  The project state's operation its commands do not reach yet:
      --  blocking a parent on children made some other way than by a
      --  split, which blocks it as it makes them. Until something does,
      --  the suite asks.
      new String'("Block_On_Children"),

      --  A session's project command with no model and no session: what
      --  the suite drives the project commands through, the command line
      --  having none of them.
      new String'("Run_Without_Model"),

      --  The same with an agent the suite supplies: how /work is driven
      --  now that an outside program is no agent.
      new String'("Run_With_Agent"),

      --  Writing for a program: --format json went with the project's
      --  shell commands, and the suite still reads their messages so.
      new String'("Use_Structured"),

      --  How a schema's records are carried to its next version. Every
      --  schema is still at its first, so nothing registers a step yet;
      --  the first that changes does, and the suite registers one to show
      --  the way works.
      new String'("Register_Migration"),

      new String'("Get_F16"),
      new String'("Tensor_Code"),
      new String'("Value_Code"),
      new String'("Wipe"),

      --  The transformed-cache codec operations that remain library-only.
      --  Session storage now uses Encode_Key and Decode_Key directly; score
      --  and the value-side primitives remain part of the embedding contract.
      new String'("Encode_Value"),
      new String'("Accumulate_Value"),
      new String'("Finish_Value"),

      --  The explicit tuning campaign and device tests inspect the policy
      --  they just applied; an ordinary run only needs to apply one.
      new String'("Tuning_Of"),

      --  The device keeper's count of rounds, which is how its test tells
      --  a keeper that stopped from one that went on.
      new String'("Keeper_Rounds"),
      --  Second opinions.
      new String'("Row_Dot"),

      --  State a library caller needs.
      --
      --  Hidden_State is here because the embedding command stopped needing
      --  it: it evaluates in batches now and asks for every position's
      --  state at once, which only that path can give. A caller evaluating
      --  a token at a time has no other way to read what the model made of
      --  what it read, so the operation stays.
      new String'("Hidden_State"),
      new String'("Has_Template"),
      new String'("Is_Normal"),
      new String'("Seed_Used"),

      --  Building a diagnostic.
      new String'("Add_Boolean"),
      new String'("Set_Cause"),

      --  Planning a session.
      new String'("Finalize_Plan"),

      --  run's unasked decisions, which the speed tool asks too.
      new String'("Unasked_Arithmetic"),
      new String'("Unasked_Layout"),
      new String'("Unasked_Panel_Cache"),
      new String'("Unasked_Session_Bounds"),

      --  Helpers.
      new String'("Equal_Ignore_Case"),
      new String'("Failure_Name"),
      new String'("In_Range"),
      new String'("Is_NaN"),
      new String'("To_Natural"),

      --  And where the device's time went, step by step, from its own
      --  clock. `tests speed --device-timeline` is what asks; the command
      --  has --budget for the host's phases and no reason to hold a run
      --  up for the device's stamps, which is what keeping a timeline
      --  costs. Timed is the engine's answer to whether it is stamping,
      --  which the backend keeps for itself and a caller with its own
      --  engine asks.
      new String'("Keep_Timeline"),
      new String'("Timeline_Report"),
      --  The side of the square a vision projector reads. The command asks
      --  the projector for the rows a picture becomes and their width and
      --  resamples nothing itself; `tests see` prints the side, and a
      --  program showing a reader what a projector will make of a picture
      --  asks the same.
      new String'("Image_Size"),

      --  Speech's library side, asked by `tests hear` and the suite rather
      --  than the command: the transform from its definition, which the
      --  plan is held to; a Whisper model's languages, whether it hears
      --  more than English and how many sessions it has open; and its
      --  encoder's output, held to the reference's.
      new String'("Forward_Real_Directly"),
      new String'("Is_Multilingual"),
      new String'("Language_Count"),
      new String'("Sessions_Open"),
      new String'("Copy_Encoded"),

      --  Whether a projector makes every picture the same number of rows.
      --  The command gathers a picture's rows and takes what it gets;
      --  a program laying out room for a conversation's pictures before
      --  encoding any asks first.
      new String'("Fixed_Rows"),

      --  What a session's position turns by, in its three parts. The
      --  engine marks and reads them itself; the suite reads them back
      --  to see a picture's rows placed by row and column, and a program
      --  showing where a picture's rows stand asks the same.
      new String'("Turned_By"),

      --  The format a model's head is read in. The command lightens a
      --  draft's head and has no reason to ask back; the suite asks to see
      --  the four bits taken, and a caller that lightened a head of its
      --  own asks the same.
      new String'("Head_Format"),

      --  Which of the packed kernels' two compilations is bound: the one
      --  through shared memory alone, which a device without subgroup
      --  operations gets and the suite asks for on one that has them.
      new String'("Prefer_Plain_Packing"),

      --  Whether this device keeps the cache's half-precision copy. The
      --  engine knows because it decides; nothing else in the program
      --  needs to, and a test holding a reserved cache to what it should
      --  take -- six bytes an element with the copy and four without --
      --  is the one caller there is.
      new String'("Keeps_Copy"),

      --  What a server asks of the device's sixteen blocks and sixteen
      --  seats: how many are held, and whether this session is in one.
      --  The command runs a session or two and never wonders; a caller
      --  deciding whom to admit, or whom to close, has nothing else to
      --  ask -- the statistics count what was turned over once the run is
      --  over, which says what happened rather than what is.
      new String'("Holds_Block"),
      new String'("Holds_Seat"),
      new String'("Seats_Held"),

      --  Where a run's time went, phase by phase, from the engine's own
      --  clock. `tests speed` asks so it can report it; a program timing a
      --  run of its own asks the same, and the engine keeps the figures
      --  either way.
      new String'("Time_Spent"),

      --  The batch length past which a split mixture's stacks stream to the
      --  device. The engine's own default is the one a run wants; a test
      --  lowers it so a fixture's short batch takes the streamed road.
      new String'("Set_Stream_Least"),

      --  How deep into its context a split mixture's token runs on the
      --  processor. The engine's own default is the one a run wants; a test
      --  lowers it so a fixture's reply crosses it.
      new String'("Set_Host_Depth_Most"),

      --  Whether the device takes whole layers. The engine's own default
      --  takes them; a test refuses them for a token after a prompt the
      --  device read whole, which is the road a refused layer leaves.
      new String'("Set_Whole_Layers"),

      --  How many chunks a Qwen4 layer's sparse attention of a few
      --  positions splits its keys into. The engine's own count is the one
      --  a run wants; a test's tiny model has too few keys to split, and a
      --  test sets it so the chunks' join is read.
      new String'("Set_Sparse_Chunks"),

      --  What the index of the files' words has read, and holds: the
      --  engine never asks; a test asks so that an index brought up to
      --  date is told from one read again, and a deleted file let go.
      new String'("Indexed_Reads"),
      new String'("Indexed_Held"),

      --  Where a hybrid's checkpoint went. The engine does not ask: it
      --  rewinds to it wherever it is; a test asks so that a device that
      --  ran no linear layer is told apart from a copy that worked.
      new String'("Checkpoint_On_Device"),
      new String'("Loop_Device_Attention_Runs"),

      --  Native packed-input reuse is exposed to embedding diagnostics and
      --  the speed tool. AUnit proves it advances across compatible GPU
      --  products; the ordinary command does not query this counter.
      new String'("Reference_Packing_Reuses"),
      new String'("Reference_Packing_Barriers_Saved"),

      --  How far back a windowed session may be rewound before a slid layer
      --  can no longer attend. The engine does not decide for the caller --
      --  rewind no further, or clear and re-read -- so it answers rather
      --  than acts, and a caller handed such a session asks before it meets
      --  the wall by getting a wrong answer.
      new String'("Reusable_From"),

      --  A paged session's introspection: whether it keeps its cache in the
      --  device's shared pool, how many pages that pool holds, and the size
      --  a page is cut to. The engine pages or does not and needs no answer;
      --  a program watching the pool, or setting the grain before it opens a
      --  session, asks.
      new String'("Holds_Pages"),
      new String'("Pages_Held"),
      new String'("Set_Page_Size"),

      --  Where a picture counts as large: the latent rows past which each
      --  denoiser block goes to the device a chunk at a time, the bytes
      --  past which the decoder works in stripes, the rows a 3x3 takes a
      --  band at a time, and the bytes past which
      --  a prompt's keys and values are not kept between steps. The engine's own defaults
      --  are the ones a run wants; a test lowers them so a small fixture
      --  takes the large-picture road and can be set against the whole.
      new String'("Set_Chunking"),
      new String'("Set_Stripes"),
      new String'("Set_Band_Rows"),
      new String'("Set_Prefix_Room"),

      --  Where a kept panel file is read in rather than mapped: the engine's
      --  own share is the one a run wants; a test sets it past a hundred so
      --  a file just written, which the host holds, is read in too.
      new String'("Set_Panels_Read"),

      --  Whether a picture decoder was opened with its encoder. The command
      --  opens it so where it encodes and knows; a caller handed a decoder
      --  asks before encoding with it.
      new String'("Can_Encode"),

      --  Code Health is a library subsystem wider than the current Ada
      --  command-line integration. These operations expose deterministic
      --  profiles, evidence, rendering and comparison to other providers
      --  and harnesses; the suite exercises them directly.
      new String'("Has_Regression"),
      new String'("Progress_Of"),
      new String'("Stop_Of"),
      new String'("Render_JSON"),
      new String'("Disable_Code_Health"),
      new String'("Skipped_At"),
      new String'("Cache_Key_Of"),
      new String'("Add_Provider"),
      new String'("Select_Providers"),
      new String'("Last_Summary"),
      new String'("Profile_Count"),

      --  Routing-policy and session telemetry. The command reports these
      --  while it owns a run; an embedding caller and the deterministic
      --  policy tests need the same state without reaching into either
      --  implementation.
      new String'("Expert_Count"),
      new String'("Capacity_Per_Layer"),

      --  These answer paths or layout state to callers outside the command
      --  that owns their implementation. Conversations uses the platform
      --  path internally and presentation uses Row_Full internally, which
      --  the surface scanner deliberately does not count as external calls.
      new String'("Conversations_Directory"),
      new String'("Row_Full"),

      --  Whether a denoiser's panels came from the panel cache. The command
      --  runs the same either way; a caller timing an open, or a test,
      --  asks which it was.
      new String'("Panels_Mapped"),

      --  A kept graph's record bound, so the suite can keep a small graph
      --  in parts: a graph in parts is otherwise tens of megabytes.
      new String'("Keep_Parts_At_Most"),

      --  SDK callers project a validated native candidate into its complete typed inventory.
      --  The command consumes the descriptor directly; the owner regression rehashes every projected entry.
      new String'("Inventory_Of"),

      --  The search index's dictionary and its kept changes, counted for
      --  the tests that a file gone lets its terms and changes go.
      new String'("Indexed_Terms"),
      new String'("Indexed_Changes"),

      --  The index's waits and its reading order, set short or on for the
      --  tests of a failed file's retry, a claim given up and a tree read
      --  by path; every tree's files wait alike otherwise.
      new String'("Retry_Indexing_After"),
      new String'("Wait_For_Claims_At_Most"),
      new String'("Read_By_Path"),

      --  The files read since a pass began, which the retrieval benchmark
      --  and the tests of a search's cost take the difference of.
      new String'("Files_Read"),

      --  Whether the drafting block's rows are on the device, for the test
      --  that a rewind puts them out of step.
      new String'("Drafts_On_Device")];

   ---------------
   -- Is_Listed --
   ---------------

   function Is_Listed (Name : String) return Boolean is
   begin
      for Item_Value of Held loop
         if Item_Value.all = Name then
            return True;
         end if;
      end loop;
      return False;
   end Is_Listed;

   -----------
   -- Count --
   -----------

   function Count return Natural is (Held'Length);

   ----------
   -- Item --
   ----------

   function Item (Index : Positive) return String is (Held (Index).all);

end Library_Surface;
