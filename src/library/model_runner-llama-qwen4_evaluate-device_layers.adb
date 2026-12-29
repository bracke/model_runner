--  A prompt's batch through the trunk on the device (Source.Qwen4_Device),
--  a layer a submission (Backend.Device.Qwen4_Layer), the residual streams
--  carried from one layer's submission to the next and home only after
--  the last. The hash embedding's rows are gathered here on the processor
--  -- its table is the processor's memory, 11 GB of it -- and put in the
--  device's state room for the layer that reads them.
--
--  The session's states stay on the device between calls (Qwen4_State's
--  Device_ fields): the linear layers' convolution memories and delta
--  rule states, the hash embedding's history, and every attention layer's
--  keys and values, raw indexer keys and pooled keys. What the processor
--  wrote since the device last read -- its states after a generated token
--  or a check round, the positions it read itself -- goes over first; the
--  rest is there already where the device's stamp has not moved. Nothing
--  comes back: the host's copy is marked behind, and Device_Home brings it
--  up to date once, before the processor next reads or writes it.
--
--  Done is False, with nothing of the session's changed, where the device
--  refused the first layer; the processor then reads the batch. A refusal
--  after that leaves the call failed.
--
--  In a generation split (Qwen4_State.Split_From) every trunk call comes
--  here for the device's layers only, the processor having read the
--  front: the device's states are a ring a check round deep, the front's
--  never sent nor fetched. Plan decides the split (Plan_Split).
with Ada.Unchecked_Deallocation;
with Model_Runner.Llama.Host_Memory;
separate (Model_Runner.Llama.Qwen4_Evaluate)
procedure Device_Layers (Done : out Boolean; Plan : Boolean := False) is
   package Device renames Model_Runner.Backend.Device;

   S : Qwen4_State renames Item.Qwen4.all;
   --  A generation split's trunk call: the device's layers only, from
   --  the first of them, the streams the processor's layers (the front)
   --  left. The front's states and caches are the host's alone.
   Split : constant Boolean := S.Split_From > 0 and then not Next_Mode;
   From_Layer : constant Natural := (if Split then S.Split_From else Source.Layers.all'First);
   --  At 128K the half copy takes another 1.5 GiB on the 780M.
   --  Sparse attention reads binary32 directly. Use that cache for
   --  the dense prefix too, leaving the savings for mapped CPU weights.
   --  Keep a pre-existing paired cache paired, including on growth.
   Single_Cache : constant Boolean :=
     S.Split_From > 0 and then S.Capacity >= 131_072
     and then Head <= 256 and then Device.Runs_Qwen4_Select
     and then Device.Cached_Bytes = Device.Cache_Bytes_For (Device.Cached_Elements)
     and then (for all I in S.Split_From .. Settings.Layers - 1 =>
                 Q.Recurrent (I) or else Q.Compress (I) > 0)
     and then (Source.Next = null or else Q.Compress (Settings.Layers) > 0);
   --  The front's linear and attention layers' counts.
   Front_Linear, Front_Full : Element_Count := 0;
   Pairs : constant Element_Count := Element_Count (Settings.Rotary) / 2;
   Read_Slot : constant Element_Count := Element_Count (S.Slot) * Slot_Every;
   Top : constant Element_Count := Element_Count (Q.Indexer_Top_K) / Pool;
   --  The pools the last position of the batch sees; a batch whose last
   --  position sees more than Top selects.
   Visible : constant Element_Count := (Element_Count (Position) + Count) / Pool;
   --  The indexer's table: from the first position of the pool the
   --  batch's first position is in, to the batch's last.
   Turn_Base : constant Natural := Position - Natural (Element_Count (Position) mod Pool);
   Turn_Rows : constant Element_Count := Element_Count (Position) + Count - Element_Count (Turn_Base);
   Ok : Boolean := True;

   --  The batch's rotation, a cosine and a sine a pair a position: a
   --  megabyte at 2,048 positions, so not on the stack.
   type Turn_Access is access N.Wide_Real_Array;
   procedure Free is new Ada.Unchecked_Deallocation (N.Wide_Real_Array, Turn_Access);
   Turns : Turn_Access := new N.Wide_Real_Array (0 .. Count * Pairs * 2 - 1);

   function Bits is new Ada.Unchecked_Conversion (Interfaces.Unsigned_32, Real);

   --  A view of Rows rows of Whole from row From.
   function Rows_Of (Whole : T.View; From, Rows : Element_Count) return T.View is
      Result : T.View := Whole;
   begin
      Result.Rows := Rows;
      Result.Offset := Whole.Offset + Model_Runner.Bytes.Byte_Count (From) * T.Row_Bytes (Whole);
      Result.Length := Model_Runner.Bytes.Byte_Count (Rows) * T.Row_Bytes (Whole);
      return Result;
   end Rows_Of;

   --  The stamp the device's rooms carry now, as this session's.
   procedure Note_Stamp is
      Stamp : constant Device.Room_Stamp := Device.Rooms_Stamp;
   begin
      S.Device_Writes := Stamp.Writes;
      S.Device_Runs := Stamp.Runs;
   end Note_Stamp;

   --  The host's states over, where the device's are not the session's
   --  at this position: the memories and the delta rule's slot of the
   --  linear layers First to Last, and the history where asked.
   procedure Send_States (First, Last : Element_Count; History : Boolean) is
      Ring_At : constant Element_Count := Slot_Of (Position);
   begin
      for Ordinal in First .. Last loop
         exit when not Ok;
         Device.Put_State
           (Conv_From + Ring_At + Ordinal * Memory_Room,
            Room (Q4_Conv).all (Ordinal * Memory_Room .. (Ordinal + 1) * Memory_Room - 1), Ok);
         exit when not Ok;
         Device.Put_State
           (Delta_From + Ring_At + Ordinal * Value_Heads * Square,
            Room (Q4_Delta).all (Read_Slot + Ordinal * Value_Heads * Square
                                 .. Read_Slot + (Ordinal + 1) * Value_Heads * Square - 1), Ok);
      end loop;
      if Ok and then Hash_Kept > 0 and then History then
         S.Device_History := 0;
         Device.Put_State (History_From, Room (Q4_Hash_Conv).all (0 .. Hash_Kept * Streamed - 1), Ok);
      end if;
   end Send_States;

   --  The positions From to Position the host holds and the device does
   --  not, of the attention layers First to Last: their keys and values,
   --  raw indexer keys, and the pools they complete.
   procedure Send_Positions (From, First, Last : Element_Count) is
      Upto : constant Element_Count := Element_Count (Position);
   begin
      if Upto <= From then
         return;
      end if;
      for Ordinal in First .. Last loop
         exit when not Ok;
         declare
            Into : constant Element_Count := Ordinal * Cells * KV + From * KV;
            Span : constant Element_Count := (Upto - From) * KV;
            Raw_At : constant Element_Count := Ordinal * Cells * Index_Width;
            Pools_At : constant Element_Count := Ordinal * (Cells / Pool) * Index_Width;
            --  The same on the device, whose layers have Device_Cells each.
            Raw_There : constant Element_Count := (Ordinal - Front_Full) * Device_Cells * Index_Width;
            Pools_There : constant Element_Count := (Ordinal - Front_Full) * (Device_Cells / Pool) * Index_Width;
            First_Pool : constant Element_Count := From / Pool;
            Last_Pool : constant Element_Count := Upto / Pool;
         begin
            Device.Put_Cache ((Ordinal - Front_Full) * Layer_Cache + From * KV,
                              Room (Q4_Keys).all (Into .. Into + Span - 1), Ok);
            exit when not Ok;
            Device.Put_Cache ((Ordinal - Front_Full) * Layer_Cache + Device_Cells * KV + From * KV,
                              Room (Q4_Values).all (Into .. Into + Span - 1), Ok);
            exit when not Ok or else Q.Pool = 0;
            Device.Put_State
              (Raw_From + Raw_There + From * Index_Width,
               Room (Q4_Index_Keys).all (Raw_At + From * Index_Width .. Raw_At + Upto * Index_Width - 1), Ok);
            if Ok then
               S.Index_Usage.Uploaded := S.Index_Usage.Uploaded
                 + 4 * Interfaces.Unsigned_64 ((Upto - From) * Index_Width);
            end if;
            exit when not Ok;
            if Last_Pool > First_Pool then
               Device.Put_State
                 (Pools_From + Pools_There + First_Pool * Index_Width,
                  Room (Q4_Index_Pools).all
                    (Pools_At + First_Pool * Index_Width .. Pools_At + Last_Pool * Index_Width - 1), Ok);
               if Ok then
                  S.Index_Usage.Uploaded := S.Index_Usage.Uploaded
                    + 4 * Interfaces.Unsigned_64 ((Last_Pool - First_Pool) * Index_Width);
               end if;
            end if;
         end;
      end loop;
   end Send_Positions;

   --  The delta rule's table of runs, and the indexer's rotation table.
   procedure Send_Tables is
      Table : Real_Array (0 .. Table_Room - 1) := [others => 0.0];
      type Halves is array (0 .. 1) of Real;
      function Split is new Ada.Unchecked_Conversion (Wide_Real, Halves);
      Index_Turns : T.Real_Array_Access := null;
   begin
      --  One run: the ring's base, the first position, the rows, the first
      --  row, the ring's slots; and no replay (rule_held.comp).
      Table (0) := Bits (Interfaces.Unsigned_32 (Table_Room));
      Table (1) := Bits (Interfaces.Unsigned_32 (Position));
      Table (2) := Bits (Interfaces.Unsigned_32 (Count));
      Table (3) := Bits (0);
      Table (4) := Bits (Interfaces.Unsigned_32 (Ring_Slots));
      Device.Put_State (0, Table, Ok);
      if not Ok or else Q.Pool = 0 or else Index_Pairs = 0 then
         return;
      end if;

      T.Allocate (Turn_Rows * Index_Pairs * 4, Index_Turns);
      if Index_Turns = null then
         Ok := False;
         return;
      end if;
      for Row in 0 .. Turn_Rows - 1 loop
         declare
            Cosines, Sines : N.Wide_Real_Array (0 .. Index_Pairs - 1);
         begin
            K.Rotary_Table (2 * Index_Pairs, Turn_Base + Natural (Row), Settings.Rope_Base,
                            Cosines => Cosines, Sines => Sines);
            for Pair in 0 .. Index_Pairs - 1 loop
               declare
                  At_Value : constant Element_Count := (Row * Index_Pairs + Pair) * 4;
                  C : constant Halves := Split (Cosines (Pair));
                  Sn : constant Halves := Split (Sines (Pair));
               begin
                  Index_Turns.all (At_Value .. At_Value + 3) := [C (0), C (1), Sn (0), Sn (1)];
               end;
            end loop;
         end;
      end loop;
      Device.Put_State (Turn_From, Index_Turns.all, Ok);
      T.Free (Index_Turns);
   end Send_Tables;

   --  Layer Index's block as the device takes it.
   function Block_Of (L : Layer; Index : Natural) return Device.Qwen4_Block is
      V : Qwen4_Vector_Set renames L.Qwen4_Vectors;
      W : Qwen4_Weight_Views renames L.Qwen4_Weights;
      --  The prediction block's cache is the one past the trunk's.
      Ordinal : constant Element_Count :=
        (if Next_Mode then Full_Count else Element_Count (Q.Ordinal (Index)));
      Result : Device.Qwen4_Block;
   begin
      Result.Width := Natural (H);
      Result.Streams := Natural (Streams);
      Result.Rank := Natural (Rank);
      Result.Epsilon := Epsilon;
      Result.Attention_Norm := V (Qwen4_Attention_Norm);
      Result.Feed_Norm := V (Qwen4_Feed_Norm);
      Result.Attention_Down := W (Qwen4_Attention_Down);
      Result.Attention_Up := W (Qwen4_Attention_Up);
      Result.Feed_Down := W (Qwen4_Feed_Down);
      Result.Feed_Up := W (Qwen4_Feed_Up);
      if not Next_Mode and then Index = Q.PLE_Layer then
         Result.Hash_Key := W (Qwen4_Hash_Key);
         Result.Hash_Value := W (Qwen4_Hash_Value);
         Result.Hash_Pack := V (Qwen4_Device_Hash);
         Result.Hash_Rows_At := Natural (Rows_From);
         Result.Hash_Gates_At := Natural (Gates_From);
         Result.History_At := Natural (History_From + Element_Count (S.Device_History) * Hash_Kept * Streamed);
         Result.History_Into :=
           Natural (History_From + Element_Count (1 - S.Device_History) * Hash_Kept * Streamed);
         Result.Kept_Rows := Natural (Hash_Kept);
         Result.Dilation := Q.PLE_Ngram;
         Result.Hash_Taps := Q.PLE_Kernel;
      end if;
      if not Next_Mode and then Q.Recurrent (Index) then
         Result.Mixed := Rows_Of (W (Qwen4_Mixed), 0, Mix);
         Result.Z := Rows_Of (W (Qwen4_Mixed), Mix, Inner);
         Result.Beta := Rows_Of (W (Qwen4_Beta_Alpha), 0, Value_Heads);
         Result.Alpha := Rows_Of (W (Qwen4_Beta_Alpha), Value_Heads, Value_Heads);
         Result.Linear_Out := W (Qwen4_Linear_Out);
         Result.Conv := V (Qwen4_Device_Taps);
         Result.Numbers := V (Qwen4_Device_Numbers);
         Result.Linear :=
           (Mix => Natural (Mix), Head => Natural (State), Taps => Natural (Taps),
            Unit_Blocks => 2 * Natural (Key_Heads), Key_Heads => Natural (Key_Heads),
            Value_Heads => Natural (Value_Heads), Key_Width => Natural (Key_Width),
            Region_At => Natural (Conv_From - Table_Room + Ordinal * Memory_Room),
            Every => Natural (Ring_Every),
            Record_At => 0, Table_At => 0, Runs => 1,
            Z_Step => 0, Alpha_Step => 0, Beta_Step => 0,
            Scale => Real (1.0 / N.Sqrt (Wide_Real (State))), Epsilon => Epsilon,
            Gated => False, Sigmoid_Gate => True);
         Result.Rule_At := Natural (Delta_From - Table_Room + Ordinal * Value_Heads * Square);
      else
         Result.Query := W (Qwen4_Query);
         Result.Key := W (Qwen4_Key);
         Result.Value := W (Qwen4_Value);
         Result.Attention_Out := W (Qwen4_Attention_Out);
         Result.Query_Norm := V (Qwen4_Query_Norm);
         Result.Key_Norm := V (Qwen4_Key_Norm);
         Result.Heads := Natural (Heads);
         Result.KV_Heads := Natural (KV_Heads);
         Result.Head_Size := Natural (Head);
         Result.Rotary := Settings.Rotary;
         Result.K_Base := (Ordinal - Front_Full) * Layer_Cache;
         Result.V_Base := (Ordinal - Front_Full) * Layer_Cache + Device_Cells * KV;
         Result.KV_Width := Natural (KV);
         Result.Scale := Real (1.0 / N.Sqrt (Wide_Real (Head)));
         if Q.Pool > 0 and then Q.Compress (Index) > 0 then
            Result.Index_Key := W (Qwen4_Index_Key);
            Result.Index_Query := W (Qwen4_Index_Query);
            Result.Index_Key_Norm := V (Qwen4_Index_Key_Norm);
            Result.Index_Query_Norm := V (Qwen4_Index_Query_Norm);
            Result.Index_Heads := Q.Indexer_Heads;
            Result.Index_Width := Natural (Index_Width);
            Result.Pool := Natural (Pool);
            Result.Top := Natural (Top);
            Result.Halve := Item.Held /= Exact;
            Result.Index_At := Natural (Raw_From + (Ordinal - Front_Full) * Device_Cells * Index_Width);
            Result.Pools_At := Natural (Pools_From + (Ordinal - Front_Full) * (Device_Cells / Pool) * Index_Width);
            Result.Turn_At := Natural (Turn_From);
            Result.Turn_Base := Turn_Base;
            Result.Pairs := Natural (Index_Pairs);
            Result.Selects := Visible > Top;
            Result.Visible := Natural (Visible);
            Result.Scratch_At := Natural (Scratch_From);
         end if;
      end if;
      Result.Router := L.Router;
      Result.Gate_Stack := L.Gate_Stack;
      Result.Up_Stack := L.Up_Stack;
      Result.Down_Stack := L.Down_Stack;
      Result.Experts := Settings.Experts;
      Result.Used := Settings.Experts_Used;
      Result.Feed := Settings.Expert_Feed;
      Result.Shared_Gate := L.Shared_Gate;
      Result.Shared_Up := L.Shared_Up;
      Result.Shared_Down := L.Shared_Down;
      Result.Shared_Router := L.Shared_Router;
      return Result;
   end Block_Of;

   --  Whether the copies read what the host's cache does not hold of the
   --  layers' matrices through it and leave it there: where the host has
   --  room for every stack and Cache_Margin beside (the other matrices,
   --  1.8 GB on Qwen4-35B-A3B, and two more), so that the processor's
   --  tokens after the prompt, and the next prompt's copies, find them
   --  there.
   --  Where it has not, a pass over the stacks through the cache would
   --  only push out the ones it holds for the ones it reads, and the
   --  copies go past it.
   Cache_Margin : constant := 4 * 2**30;

   function Cache_Stacks return Boolean is
      Whole : Interfaces.Unsigned_64 := 0;
      Available : constant Interfaces.Unsigned_64 := Model_Runner.Llama.Host_Memory.Available;
   begin
      for L of Source.Layers.all loop
         Whole := Whole + Interfaces.Unsigned_64 (L.Gate_Stack.Length) + Interfaces.Unsigned_64 (L.Up_Stack.Length)
           + Interfaces.Unsigned_64 (L.Down_Stack.Length);
      end loop;
      return Available >= Whole + Cache_Margin;
   end Cache_Stacks;

   Cached : constant Boolean := (if S.Device_Planned then S.Device_Cache else Cache_Stacks);

   --  The largest of the expert stacks, the buffer every stack is copied
   --  into (Products.Prefetch's Class): one buffer size for the trunk's
   --  stacks of 98 to 144 MB, two layers' six buffers kept, where a size
   --  each kept some fourteen, 1.66 GB.
   function Stack_Class return Interfaces.Unsigned_64 is
      Most : Interfaces.Unsigned_64 := 0;
   begin
      for L of Source.Layers.all loop
         Most := Interfaces.Unsigned_64'Max
           (Most, Interfaces.Unsigned_64'Max
                    (Interfaces.Unsigned_64 (L.Gate_Stack.Length),
                     Interfaces.Unsigned_64'Max (Interfaces.Unsigned_64 (L.Up_Stack.Length),
                                                 Interfaces.Unsigned_64 (L.Down_Stack.Length))));
      end loop;
      return Most;
   end Stack_Class;

   Class : constant Interfaces.Unsigned_64 := Stack_Class;

   --  The matrices of a layer's sequence (Backend.Device.Qwen4_Layer's
   --  products) the device streams beside the expert stacks: exactly the
   --  ones it names, which a copy fetched ahead must be.
   function Also_Of (B : Device.Qwen4_Block) return T.View_Group is
      Linear : constant Boolean := T.Is_Present (B.Linear_Out);
      Indexing : constant Boolean := not Linear and then T.Is_Present (B.Index_Key);
      Absent : constant T.View := (others => <>);
   begin
      return
        [B.Hash_Key, B.Hash_Value, B.Attention_Down, B.Attention_Up, B.Feed_Down, B.Feed_Up,
         B.Mixed, B.Z, B.Alpha, B.Beta, B.Linear_Out,
         B.Query, B.Key, B.Value, B.Attention_Out,
         (if Indexing then B.Index_Key else Absent),
         (if Indexing and then B.Selects then B.Index_Query else Absent),
         B.Router, B.Shared_Gate, B.Shared_Up, B.Shared_Down];
   end Also_Of;

   --  Layer Index's stacks and matrices fetched ahead (Index past the
   --  trunk's last: the prediction block).
   procedure Prefetch_Layer (L : Layer; Index : Natural) is
   begin
      Device.Prefetch_Stacks
        (L.Gate_Stack, L.Up_Stack, L.Down_Stack, Fit => True, Cache => Cached,
         Also => Also_Of (Block_Of (L, Index)), Class => Class);
   end Prefetch_Layer;

   Carried : Boolean := False;
   --  The batch's streams: those the call read ahead beside it does not
   --  write (Qwen4_State's Device_Streams), where there is one.
   function Streams_Room return T.Real_Array_Access
   is (if S.Device_Streams /= null then S.Device_Streams else Room (Q4_Streams));
   Residual : Real_Array renames Streams_Room.all;
   Own : Boolean;

   --  The split planned (Plan), at every session's first trunk call:
   --  the trunk's layers held on the device from the last back, each
   --  layer's experts and other matrices, while the host keeps Reserve
   --  available -- the device's memory is the host's, beyond any limit on
   --  the process -- and its budget Margin past them; the hash
   --  embedding's layer and those before it stay the processor's. The
   --  layers held are the engine's, and a later session's plan starts from
   --  them: holding more where the host has the memory now, giving back
   --  from the front where it no longer has Reserve -- a split decided
   --  once held what the host had at the first prompt, and a host short
   --  of it since read the processor's front from the drive. Fewer than
   --  Qwen4_Split_Least layers there, none, and none held.
   procedure Plan_Split is
      subtype U64 is Interfaces.Unsigned_64;
      Reserve : constant U64 := 7 * 2**30;
      --  Reserve the session's full cache, state ring and streamed-copy
      --  working set. A fixed allowance for all three admitted weights
      --  that left no room when a later prompt grew the cache.
      function Margin (From : Natural) return U64 is
        (Qwen4_Split_Reserve (Settings, S.Capacity, Class, Qwen4_Host_Attention (Settings, From)));
      Budget : constant U64 := Device.Budget_Bytes;
      Lowest : constant Natural := Natural'Max (Q.PLE_Layer + 1, Source.Layers.all'First + 1);
      Last : constant Natural := Source.Layers.all'Last;
      Held_From : Natural :=
        (if Qwen4_Split_Decided and then Qwen4_Split_Layer > 0 then Qwen4_Split_Layer else Last + 1);
      Held : E.Error_Info;
      --  The host's available memory as the plan starts (or a test's
      --  stand-in), and what the plan held and gave back since: counted,
      --  not asked again -- memory the device gives back reaches the
      --  host's count later, and a plan that asked again after each layer
      --  it gave back gave back every one.
      Start : constant U64 :=
        (if Qwen4_Split_Available = 0 then Model_Runner.Llama.Host_Memory.Available else Qwen4_Split_Available);
      Taken, Given : U64 := 0;
      --  Whether the host's memory, rather than the device's budget or a
      --  refusal, is what left no split.
      Short : Boolean := False;

      function Available return U64 is
        (if Start + Given > Taken then Start + Given - Taken else 0);

      function Stack_Bytes (L : Layer) return U64 is
        (U64 (L.Gate_Stack.Length) + U64 (L.Up_Stack.Length) + U64 (L.Down_Stack.Length));

      --  What the processor reads through the host's cache in a split from
      --  layer From: the front's stacks and the prediction block's.
      function Front_Bytes (From : Natural) return U64 is
         Sum : U64 := 0;
      begin
         for Index in Source.Layers.all'First .. From - 1 loop
            Sum := Sum + Stack_Bytes (Source.Layers.all (Index));
         end loop;
         if Source.Next /= null then
            Sum := Sum + Stack_Bytes (Source.Next.all (0));
         end if;
         return Sum;
      end Front_Bytes;

      --  Whether the host, holding Bytes more, keeps Reserve and room for
      --  a split from layer From's front beside Slack: the held layers
      --  are pinned, and where the front's pages are what gives way the
      --  front is read from the drive every round. With 15.6 GB available
      --  a split read 3.7 tokens a second, the processor alone 17.1.
      Slack : constant U64 := 2 * 2**30;
      --  How far short a held split may fall before it gives way.
      Give_Way : constant U64 := 2**30;
      --  And what a session makes past the plan: its rooms and cache
      --  there and here -- 1.07 GB less available at the next session's
      --  plan than at the end of the first's.
      Rooms : constant U64 := 3 * 2**29;
      function Room_For (Bytes : U64; From : Natural) return Boolean is
        (Available >= Reserve + Rooms + Bytes and then Available >= Slack + Rooms + Bytes + Front_Bytes (From));

      procedure Give_Back_Layer (Index : Natural) is
         L : Layer renames Source.Layers.all (Index);
      begin
         Device.Give_Back_Pair (L.Gate_Stack, L.Up_Stack);
         Device.Give_Back (L.Down_Stack);
         for V of Also_Of (Block_Of (L, Index)) loop
            if T.Is_Present (V) then
               Device.Give_Back (V);
            end if;
         end loop;
         Given := Given + Stack_Bytes (L);
      end Give_Back_Layer;
   begin
      S.Split_Planned := True;
      S.Split_From := 0;
      --  The held layers are the device's alone: read past the host's
      --  cache, in large reads, their pages given back after (Products'
      --  Write_Bytes Direct), not through the mapping's faults: 13 GB from
      --  a cold cache in 8.3 s against 13.8, before a run's first prompt.
      --  The prompt path keeps its pages for the processor.
      Device.Keep_File_Pages (False);
      --  The output head first, which a split reads there (Head_There):
      --  held after the layers, its 0.42 GB came out of the host's
      --  Reserve unchecked, and a host holding layers to the edge of it
      --  had the processor's own front read from the drive every round
      --  (a 6 GB reserve: 2.7-5.2 tokens a second; 7 GB, now and then).
      --  Nothing held yet and no room for the head and the last layer:
      --  none, without holding and giving back the head at every session.
      if Held_From > Last and then not Qwen4_Head_Held
        and then not Room_For (U64 (Source.Output.Length) + Stack_Bytes (Source.Layers.all (Last)), Last)
      then
         Device.Keep_File_Pages (True);
         S.Memory_Short := True;
         Qwen4_Split_Decided := True;
         Qwen4_Split_Layer := 0;
         S.Device_States := False;
         S.Device_Upto := 0;
         Note_Stamp;
         return;
      end if;
      if not Qwen4_Head_Held then
         Device.Hold (Source.Output, Held);
         Taken := Taken + U64 (Source.Output.Length);
         Qwen4_Head_Held := True;
      end if;

      --  Well short of Reserve: the front's layers given back; and with
      --  well short of room for the front beside the held ones, every one.
      --  Short by less, held as they are: a plan holds to the edge of
      --  Reserve, the next session's found a few hundred megabytes less
      --  there, gave every layer back, and the processor read them from
      --  the drive again (6.7 tokens a second).
      while Held_From <= Last and then Available + Give_Way < Reserve loop
         Give_Back_Layer (Held_From);
         Held_From := Held_From + 1;
      end loop;
      if Held_From <= Last and then Available + Give_Way < Slack + Front_Bytes (Held_From) then
         Short := True;
         while Held_From <= Last loop
            Give_Back_Layer (Held_From);
            Held_From := Held_From + 1;
         end loop;
      end if;

      --  A later session can need a larger cache beside the same held
      --  weights. Give layers back against its device reserve too.
      while Held_From <= Last and then Budget > 0
        and then Device.Resident_Bytes + Margin (Held_From) > Budget
      loop
         Give_Back_Layer (Held_From);
         Held_From := Held_From + 1;
      end loop;

      --  Room for more: held from the front back.
      while Held_From > Lowest loop
         declare
            Index : constant Natural := Held_From - 1;
            L : Layer renames Source.Layers.all (Index);
            Bytes : U64 := Stack_Bytes (L);
         begin
            --  These matrices are pinned with the stacks too; omitting
            --  them admits the last layer past the reserve.
            for V of Also_Of (Block_Of (L, Index)) loop
               if T.Is_Present (V) then
                  Bytes := Bytes + U64 (V.Length);
               end if;
            end loop;
            if not Room_For (Bytes, Index) then
               Short := True;
               exit;
            end if;
            exit when Budget > 0 and then Device.Resident_Bytes + Bytes + Margin (Index) > Budget;
            Device.Hold_Pair (L.Gate_Stack, L.Up_Stack, Held);
            exit when E.Is_Error (Held);
            Device.Hold (L.Down_Stack, Held);
            exit when E.Is_Error (Held);
            for V of Also_Of (Block_Of (L, Index)) loop
               if T.Is_Present (V) then
                  Device.Hold (V, Held);
                  exit when E.Is_Error (Held);
               end if;
            end loop;
            exit when E.Is_Error (Held);
            Taken := Taken + Bytes;
            Held_From := Index;
         end;
      end loop;
      Device.Keep_File_Pages (True);

      if Last + 1 - Held_From >= Qwen4_Split_Least then
         S.Split_From := Held_From;
      else
         --  Too few to pay: none, and none held, the head neither.
         while Held_From <= Last loop
            Give_Back_Layer (Held_From);
            Held_From := Held_From + 1;
         end loop;
         Device.Give_Back (Source.Output);
         Given := Given + U64 (Source.Output.Length);
         Qwen4_Head_Held := False;
      end if;
      Qwen4_Split_Decided := True;
      Qwen4_Split_Layer := S.Split_From;
      S.Memory_Short := S.Split_From = 0 and then Short;
      --  Nothing of the session's is there yet: the holding's writes are
      --  not a loss of it.
      S.Device_States := False;
      S.Device_Upto := 0;
      Note_Stamp;
   end Plan_Split;
begin
   Done := False;
   if Plan then
      Plan_Split;
      Done := S.Split_From > 0;
      Free (Turns);
      return;
   end if;
   if S.Split_From > 0 then
      Qwen4_Split_Ordinals (Settings, S.Split_From, Front_Linear, Front_Full);
   end if;

   --  The device's copy is this session's where its stamp has not moved
   --  since the session's last call there. One that has, while the host
   --  is behind it, is the session's states lost.
   declare
      Stamp : constant Device.Room_Stamp := Device.Rooms_Stamp;
   begin
      Own := Stamp.Writes = S.Device_Writes and then Stamp.Runs = S.Device_Runs;
   end;
   if not Own then
      if S.Host_Behind or else S.Next_Behind then
         Free (Turns);
         Status := E.Make (E.Backend_Device_Refused);
         raise Failed;
      end if;
      S.Device_States := False;
      S.Device_Upto := 0;
      S.Next_Upto := 0;
   end if;

   --  Cells enough for what the device will hold after this batch, from
   --  64 and doubling, up to the session's own. A layout that grows moves
   --  every layer's rows, so the session's copy comes home first where the
   --  host is behind, and all of it goes over again: at a doubling, the
   --  rows of half the cells, once. As far as the prompt goes
   --  (Expect_Prompt) where it goes on past this batch, so that a prompt
   --  of several calls makes them once.
   declare
      Prompt_Reach : constant Natural :=
        (if S.Prompt_End <= Position + Natural (Count) then 0
         elsif Device.Runs_Qwen4_Select then S.Prompt_End
         else Natural'Min (S.Prompt_End, Q.Dense_Reach));
      Reach : constant Natural :=
        Natural'Max (Natural'Max (Position + Natural (Count), Prompt_Reach),
                     Natural'Max (S.Device_Upto, S.Next_Upto));
      Least : constant Natural := 64;
      --  A split reserves its full session at admission. Allocate that
      --  extent once: growing beside an old cache temporarily needs both.
      Grown : Natural :=
        (if S.Split_From > 0 then Natural (Cells) else Natural'Max (Least, 2 * S.Device_Cells));
   begin
      if S.Device_Cells < Reach then
         while Grown < Reach loop
            Grown := 2 * Grown;
         end loop;
         Grown := Natural'Min (Grown, Natural (Cells));
         if S.Device_Cells > 0 and then (S.Host_Behind or else S.Next_Behind) then
            Device_Home;
         end if;
         S.Device_Cells := Grown;
         S.Device_States := False;
         S.Device_Upto := 0;
         S.Next_Upto := 0;
      end if;
   end;

   --  The rooms, which keep what they hold where they grow.
   Device.Reserve_State (State_Room, Ok);
   if Ok and then Q.Pool > 0 then
      S.Index_Usage.Peak_Device_Bytes := Interfaces.Unsigned_64'Max
        (S.Index_Usage.Peak_Device_Bytes, 4 * Interfaces.Unsigned_64 (Turn_From - Raw_From));
   end if;
   if Ok then
      Device.Reserve_Cache
        (Attending_Count * Layer_Cache, (if Single_Cache then 0 else Attending_Count * Layer_Cache), Ok);
   end if;
   --  The sparse attention's chunk counters, which its last chunk leaves
   --  at nought again: nought in a room just made too.
   if Ok then
      Device.Clear_State (Scratch_From, 64, Ok);
   end if;
   if Own then
      Note_Stamp;
   end if;
   if not Ok then
      Free (Turns);
      return;
   end if;

   for Which in 0 .. Count - 1 loop
      declare
         Cosines, Sines : N.Wide_Real_Array (0 .. Pairs - 1);
      begin
         K.Rotary_Table (Element_Count (Settings.Rotary), Position + Natural (Which), Settings.Rope_Base,
                         Cosines => Cosines, Sines => Sines);
         for Pair in 0 .. Pairs - 1 loop
            Turns.all (Which * Pairs * 2 + Pair * 2) := Cosines (Pair);
            Turns.all (Which * Pairs * 2 + Pair * 2 + 1) := Sines (Pair);
         end loop;
      end;
   end loop;

   --  The prediction block's feed: its cache's cells the host wrote since,
   --  the tables, the joining projection of each stream beside its
   --  token's embedding, and the block, home whole.
   if Next_Mode then
      declare
         L : Layer renames Source.Next.all (0);
         Projected : E.Error_Info;
      begin
         Prefetch_Layer (L, Settings.Layers);
         Send_Positions (Element_Count (Natural'Min (S.Next_Upto, Position)), Full_Count, Full_Count);
         if Ok then
            Send_Tables;
         end if;
         if Ok then
            S.Next_Upto := Natural'Min (S.Next_Upto, Position);
            Device.Dispatch_Batch
              (L.Qwen4_Weights (Qwen4_Next_Projection), Room (Q4_Next_In), Count * Streams, Room (Q4_Streams),
               Projected, Item.Stopping);
            Ok := E.Is_Ok (Projected);
         end if;
         if Ok then
            Device.Qwen4_Layer
              (Block_Of (L, Settings.Layers), Residual (0 .. Count * Streamed - 1), Count, Position, Turns.all,
               Residual (0 .. Count * Streamed - 1), Ok, Item.Stopping);
         end if;
         Free (Turns);
         Note_Stamp;
         if not Ok then
            --  The block refused leaves its cells the host's to write.
            S.Next_Upto := Natural'Min (S.Next_Upto, Position);
            return;
         end if;
         S.Next_Upto := Position + Natural (Count);
         if not S.Next_Behind then
            S.Next_Behind := True;
            S.Next_From := Position;
         end if;
         Done := True;
         return;
      end;
   end if;

   --  The first layer's expert stacks and matrices copied over while the
   --  states go; each layer's next ones while it runs.
   Prefetch_Layer (Source.Layers.all (From_Layer), From_Layer);
   --  In a split, the device's own layers' only.
   if not S.Device_States or else S.Device_States_At /= Position then
      Send_States (Front_Linear, Linear_Count - 1, History => not Split);
   end if;
   if Ok then
      Send_Positions (Element_Count (Natural'Min (S.Device_Upto, Position)), Front_Full, Full_Count - 1);
   end if;
   if Ok then
      Send_Tables;
   end if;
   if not Ok then
      --  The host's states are the session's still, and what went over
      --  is not to be read; or the host is behind, and the device's are
      --  as they were, nothing of them sent.
      if not S.Host_Behind then
         S.Device_States := False;
         S.Device_Upto := 0;
      end if;
      Note_Stamp;
      Free (Turns);
      return;
   end if;
   S.Device_States := True;
   S.Device_States_At := Position;
   S.Device_Upto := Position;

   for Index in From_Layer .. Source.Layers.all'Last loop
      declare
         L : Layer renames Source.Layers.all (Index);
         Next_Here : constant Boolean := Index < Source.Layers.all'Last;
      begin
         if Index = Q.PLE_Layer then
            Hash_Gather;
            Device.Put_State (Rows_From, Room (Q4_Hash_Row).all (0 .. Count * Hash_Width - 1), Ok);
         end if;
         if Index < Source.Layers.all'Last then
            Prefetch_Layer (Source.Layers.all (Index + 1), Index + 1);
         end if;
         if Ok then
            Device.Qwen4_Layer
              (Block_Of (L, Index), Residual (0 .. Count * Streamed - 1), Count, Position, Turns.all,
               Residual (0 .. Count * Streamed - 1),
               Ok, Item.Stopping, Carry_In => Carried, Carry_Out => Next_Here);
         end if;
         if not Ok then
            --  The first layer refused leaves the session as it was, the
            --  device's states those before the batch, and the processor
            --  reads the batch.
            Free (Turns);
            Note_Stamp;
            if Index = From_Layer then
               return;
            end if;
            S.Device_States := False;
            S.Device_Upto := Position;
            Status := E.Make (E.Backend_Device_Refused);
            raise Failed;
         end if;
         Carried := Next_Here;
         if Index = Q.PLE_Layer then
            S.Device_History := 1 - S.Device_History;
         end if;
      end;
   end loop;

   Free (Turns);
   S.Device_States_At := Position + Natural (Count);
   S.Device_Upto := Position + Natural (Count);
   if not S.Host_Behind then
      S.Host_Behind := True;
      S.Host_From := Position;
   end if;
   Note_Stamp;
   Done := True;
exception
   when Failed =>
      Free (Turns);
      raise;
end Device_Layers;
