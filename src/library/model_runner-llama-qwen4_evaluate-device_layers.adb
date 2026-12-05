--  A prompt's batch through the trunk on the device (Source.Qwen4_Device),
--  a layer a submission (Backend.Device.Qwen4_Layer), the residual streams
--  carried from one layer's submission to the next and home only around
--  the hash embedding, which stays the processor's (Hash_Embed, before
--  layer PLE_Layer): its table is the processor's memory, 11 GB of it.
--
--  The session's states go over first and come back last, so that the
--  processor goes on from them as if it had read the batch itself: the
--  linear layers' convolution memories and delta rule states (the slot
--  the session reads), the attention layers' keys and values of every
--  position before the batch, and back the batch's keys and values. The
--  lightning indexer's raw keys and pools are made here on the processor
--  from each attention layer's mixed input, which its submission hands
--  back: the same product and the same rounding as the processor's own
--  (Attend), so a selection past the dense reach reads what it would have.
--
--  Done is False, with nothing of the session's changed, where the device
--  refused the first layer; the processor then reads the batch. A refusal
--  after that leaves the call failed.
with Ada.Unchecked_Deallocation;
separate (Model_Runner.Llama.Qwen4_Evaluate)
procedure Device_Layers (Done : out Boolean) is
   package Device renames Model_Runner.Backend.Device;

   Square : constant Element_Count := State * State;
   Linear_Count : constant Element_Count := Element_Count (Q.Linear_Count);
   Memory_Room : constant Element_Count := (Taps - 1) * Mix;
   --  The state room: the runs' table, then one slot of every linear
   --  layer's memory and then every one's state.
   Table_Room : constant Element_Count := 256;
   Every_Slot : constant Element_Count := Linear_Count * (Memory_Room + Value_Heads * Square);
   States_From : constant Element_Count := Linear_Count * Memory_Room;
   --  The cache: an attention layer's keys and then its values, a row of
   --  KV a position, for every position of the dense reach.
   Device_Cells : constant Element_Count := Element_Count (Q.Dense_Reach) + 1;
   Layer_Cache : constant Element_Count := 2 * Device_Cells * KV;
   Pairs : constant Element_Count := Element_Count (Settings.Rotary) / 2;
   Index_Width : constant Element_Count := Element_Count (Q.Indexer_Width);
   Pool : constant Element_Count := Element_Count'Max (1, Element_Count (Q.Pool));
   Read_Slot : constant Element_Count := Element_Count (Item.Qwen4.Slot) * Slot_Every;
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

   --  The session's states and caches over to the device.
   procedure Send_States is
      Table : Real_Array (0 .. Table_Room - 1) := [others => 0.0];
   begin
      Device.Reserve_State (Table_Room + Every_Slot, Ok);
      if Ok then
         Device.Reserve_Cache (Element_Count (Q.Full_Count) * Layer_Cache,
                               Element_Count (Q.Full_Count) * Layer_Cache, Ok);
      end if;
      if not Ok then
         return;
      end if;

      --  One run: the ring's base, the first position, the rows, the first
      --  row, one slot; and no replay (rule_held.comp).
      Table (0) := Bits (Interfaces.Unsigned_32 (Table_Room));
      Table (1) := Bits (Interfaces.Unsigned_32 (Position));
      Table (2) := Bits (Interfaces.Unsigned_32 (Count));
      Table (3) := Bits (0);
      Table (4) := Bits (1);
      Device.Put_State (0, Table, Ok);

      for Ordinal in 0 .. Linear_Count - 1 loop
         exit when not Ok;
         Device.Put_State
           (Table_Room + Ordinal * Memory_Room,
            Room (Q4_Conv).all (Ordinal * Memory_Room .. (Ordinal + 1) * Memory_Room - 1), Ok);
         exit when not Ok;
         Device.Put_State
           (Table_Room + States_From + Ordinal * Value_Heads * Square,
            Room (Q4_Delta).all (Read_Slot + Ordinal * Value_Heads * Square
                                 .. Read_Slot + (Ordinal + 1) * Value_Heads * Square - 1), Ok);
      end loop;

      if Position > 0 then
         for Ordinal in 0 .. Element_Count (Q.Full_Count) - 1 loop
            exit when not Ok;
            declare
               From : constant Element_Count := Ordinal * Cells * KV;
               Span : constant Element_Count := Element_Count (Position) * KV;
            begin
               Device.Put_Cache (Ordinal * Layer_Cache, Room (Q4_Keys).all (From .. From + Span - 1), Ok);
               exit when not Ok;
               Device.Put_Cache (Ordinal * Layer_Cache + Device_Cells * KV,
                                 Room (Q4_Values).all (From .. From + Span - 1), Ok);
            end;
         end loop;
      end if;
   end Send_States;

   --  And back: the states the batch left, and its keys and values.
   procedure Take_States is
   begin
      for Ordinal in 0 .. Linear_Count - 1 loop
         exit when not Ok;
         Device.Get_State
           (Table_Room + Ordinal * Memory_Room,
            Room (Q4_Conv).all (Ordinal * Memory_Room .. (Ordinal + 1) * Memory_Room - 1), Ok);
         exit when not Ok;
         Device.Get_State
           (Table_Room + States_From + Ordinal * Value_Heads * Square,
            Room (Q4_Delta).all (Read_Slot + Ordinal * Value_Heads * Square
                                 .. Read_Slot + (Ordinal + 1) * Value_Heads * Square - 1), Ok);
      end loop;
      for Ordinal in 0 .. Element_Count (Q.Full_Count) - 1 loop
         exit when not Ok;
         declare
            Into : constant Element_Count := Ordinal * Cells * KV + Element_Count (Position) * KV;
            Span : constant Element_Count := Count * KV;
            From : constant Element_Count := Ordinal * Layer_Cache + Element_Count (Position) * KV;
         begin
            Device.Get_Cache (From, Room (Q4_Keys).all (Into .. Into + Span - 1), Ok);
            exit when not Ok;
            Device.Get_Cache (From + Device_Cells * KV, Room (Q4_Values).all (Into .. Into + Span - 1), Ok);
         end;
      end loop;
   end Take_States;

   --  An attention layer's indexer: each position's raw key, rounded as
   --  the cache holds it, and the pooled key of every pool the batch
   --  completes -- as Attend makes them, from the mixed input the device
   --  handed back.
   procedure Index_Keys (L : Layer; Index, Ordinal : Natural) is
      V : Qwen4_Vector_Set renames L.Qwen4_Vectors;
      Raw_Keys : Real_Array renames Room (Q4_Index_Keys).all;
      Pool_Keys : Real_Array renames Room (Q4_Index_Pools).all;
      Key_Rows : Real_Array renames Room (Q4_Index_Key).all;
      Raw_At : constant Element_Count := Element_Count (Ordinal) * Cells * Index_Width;
      Pools_At : constant Element_Count := Element_Count (Ordinal) * (Cells / Pool) * Index_Width;
      Index_Rotary : constant Element_Count := Element_Count'Min (Element_Count (Settings.Rotary), Index_Width);
      Halve : constant Boolean := Item.Held /= Exact;
      First_New : constant Element_Count := Element_Count (Position) / Pool;
      Last_New : constant Element_Count := (Element_Count (Position) + Count) / Pool - 1;

      function Kept (Value : Real) return Real is
        (if Halve then N.To_Real (N.To_Half (Value)) else Value);
   begin
      if Q.Pool = 0 or else Q.Compress (Index) = 0 then
         return;
      end if;
      Run (L.Qwen4_Weights (Qwen4_Index_Key), Q4_Mixed, Q4_Index_Key);
      for Where in 0 .. Count - 1 loop
         for D in 0 .. Index_Width - 1 loop
            Raw_Keys (Raw_At + (Element_Count (Position) + Where) * Index_Width + D) :=
              Kept (Key_Rows (Where * Index_Width + D));
         end loop;
      end loop;
      for Which in First_New .. Last_New loop
         declare
            Member : constant Element_Count := Raw_At + Which * Pool * Index_Width;
            Into : constant Element_Count := Pools_At + Which * Index_Width;
            Sum : Real_Array (0 .. Index_Width - 1) := Raw_Keys (Member .. Member + Index_Width - 1);
            Normed : Real_Array (0 .. Index_Width - 1);
         begin
            for M in 1 .. Pool - 1 loop
               for D in 0 .. Index_Width - 1 loop
                  Sum (D) := Sum (D) + Raw_Keys (Member + M * Index_Width + D);
               end loop;
            end loop;
            for D in 0 .. Index_Width - 1 loop
               Sum (D) := Sum (D) * (1.0 / Real (Pool));
            end loop;
            Norm (Sum, V (Qwen4_Index_Key_Norm).all, Normed);
            K.Apply_Rotary (Normed, 1, Index_Width, Index_Rotary, Natural (Which * Pool), Settings.Rope_Base,
                            Pairing => Settings.Pairing);
            for D in 0 .. Index_Width - 1 loop
               Pool_Keys (Into + D) := Kept (Normed (D));
            end loop;
         end;
      end loop;
   end Index_Keys;

   --  Layer Index's block as the device takes it.
   function Block_Of (L : Layer; Index : Natural) return Device.Qwen4_Block is
      V : Qwen4_Vector_Set renames L.Qwen4_Vectors;
      W : Qwen4_Weight_Views renames L.Qwen4_Weights;
      Ordinal : constant Element_Count := Element_Count (Q.Ordinal (Index));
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
      if Q.Recurrent (Index) then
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
            Region_At => Natural (Ordinal * Memory_Room), Every => Natural (Every_Slot),
            Record_At => 0, Table_At => 0, Runs => 1,
            Z_Step => 0, Alpha_Step => 0, Beta_Step => 0,
            Scale => Real (1.0 / N.Sqrt (Wide_Real (State))), Epsilon => Epsilon,
            Gated => False, Sigmoid_Gate => True);
         Result.Rule_At := Natural (States_From + Ordinal * Value_Heads * Square);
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
         Result.K_Base := Ordinal * Layer_Cache;
         Result.V_Base := Ordinal * Layer_Cache + Device_Cells * KV;
         Result.KV_Width := Natural (KV);
         Result.Scale := Real (1.0 / N.Sqrt (Wide_Real (Head)));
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

   Carried : Boolean := False;
   Residual : Real_Array renames Room (Q4_Streams).all;
begin
   Done := False;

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

   --  The first layer's expert stacks copied over while the states go;
   --  each layer's next ones while it runs.
   Device.Prefetch_Stacks
     (Source.Layers.all (Source.Layers.all'First).Gate_Stack, Source.Layers.all (Source.Layers.all'First).Up_Stack,
      Source.Layers.all (Source.Layers.all'First).Down_Stack);
   Send_States;
   if not Ok then
      Free (Turns);
      return;
   end if;

   for Index in Source.Layers.all'Range loop
      declare
         L : Layer renames Source.Layers.all (Index);
         --  Carried on to the next layer, but for the hash embedding's,
         --  which reads the residual on the processor first.
         Next_Here : constant Boolean := Index < Source.Layers.all'Last and then Index + 1 /= Q.PLE_Layer;
      begin
         if Index = Q.PLE_Layer then
            Hash_Embed (L);
         end if;
         if Index < Source.Layers.all'Last then
            Device.Prefetch_Stacks
              (Source.Layers.all (Index + 1).Gate_Stack, Source.Layers.all (Index + 1).Up_Stack,
               Source.Layers.all (Index + 1).Down_Stack);
         end if;
         Device.Qwen4_Layer
           (Block_Of (L, Index), Residual (0 .. Count * Streamed - 1), Count, Position, Turns.all,
            Residual (0 .. Count * Streamed - 1),
            (if Q.Recurrent (Index) then System.Null_Address else Room (Q4_Mixed).all (0)'Address),
            Ok, Item.Stopping, Carry_In => Carried, Carry_Out => Next_Here);
         if not Ok then
            --  The first layer refused leaves the session as it was, and
            --  the processor reads the batch.
            Free (Turns);
            if Index = Source.Layers.all'First then
               return;
            end if;
            Status := E.Make (E.Backend_Device_Refused);
            raise Failed;
         end if;
         Carried := Next_Here;
         if not Q.Recurrent (Index) then
            Index_Keys (L, Index, Q.Ordinal (Index));
         end if;
      end;
   end loop;

   Free (Turns);
   Take_States;
   if not Ok then
      Status := E.Make (E.Backend_Device_Refused);
      raise Failed;
   end if;
   Done := True;
exception
   when Failed =>
      Free (Turns);
      raise;
end Device_Layers;
