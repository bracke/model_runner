with Ada.Exceptions;
--  Positions of a Qwen4 (`qwen4exp`) model on the processor, as
--  docs/qwen4exp-forward-spec.md writes llama.cpp's graph out
--  (src/models/qwen4exp.cpp:460-588):
--
--     the embedding copied into each of the residual streams; then a layer
--     at a time the hash embedding (at its one layer), the mixer, the
--     layer's linear (gated delta rule) or full attention, the combine,
--     the mixer, the mixture of experts with its shared expert, the
--     combine; and last the head's mixer and the output projection.
--
--  A call takes a batch of positions -- one for a generated token, up to
--  Qwen4_Batch_Most of a prompt -- through each layer together: every
--  product is one batched product, the mixture is grouped by expert
--  (Mixture_Batch, which Qwen3-Next's mixture goes through as well), the
--  convolutions and the delta rule step through the positions in order
--  inside the layer, a channel block or a head to a worker, and the
--  attention reads the batch causally, a head and a position to a worker.
--  The work between the products -- the mixers' norms and gates, the
--  combines -- is shared out over the pool too, since a token's eighty
--  mixers are half a million logistics; and the wide ones of those (the
--  mixers' gates, the convolutions' units, the attention's gates) go
--  through the kernels' binary32 exponential, as every other
--  architecture's gates do, rather than the library's binary64 one.
--
--  The full attention layers select (QSA): up to Dense_Reach positions
--  (2,051 for Qwen4-35B-A3B) a position reads every one before it, which
--  is what the selection picks there; past it, the pools of four its
--  lightning indexer scores best and its own pool's members so far
--  (Attend).
--
--  The prediction block past the trunk (MTP, spec section 7) runs here
--  too, given the trunk's states (Next_From): the embedding of each token
--  and each stream of the state beside it, normalized, projected into the
--  stream, then one full attention layer and its mixture, its streams
--  handed back for the next draft and its own head mixer before the
--  output. Its cache is a further attention layer's, its cell for a
--  position the next one's, as llama.cpp keeps it.
--
--  A check round -- two to Qwen4_Round_Most positions -- leaves the
--  delta rule's states in the other of two slots and a record of each
--  position before its last (Delta_Rule.Chunk's Noted), and the
--  convolutions' memories as they were with the round's inputs after
--  them, so a rewind into the round (Qwen4_Rewind) carries the first slot
--  through the kept positions' records -- to the bit what the rule made.
--  The indexer's pools need nothing: a pool is made when its last member
--  is written and read only by positions past it, so one a rewind cut
--  is made again when its members are.
--
--  The keys and values are kept in binary32, where llama.cpp keeps halves
--  by default; the indexer's keys are rounded to halves as llama.cpp's
--  cache holds them; every state is binary32 as there.
with Ada.Unchecked_Conversion;
with Model_Runner.Llama.Host_Memory;
separate (Model_Runner.Llama)
procedure Qwen4_Evaluate
  (Item : in out Session; Source : Model'Class; Tokens : Model_Runner.Tokenizer.Token_Array;
   Row : T.Real_Array_Access; Every : T.Real_Array_Access; Every_At : Element_Count;
   Status : out E.Error_Info;
   States : T.Real_Array_Access := null; States_At : Element_Count := 0;
   Next_From : T.Real_Array_Access := null; Next_From_At : Element_Count := 0;
   Cell : Natural := 0; Head_Rows : Element_Count := 0;
   Ahead : Model_Runner.Tokenizer.Token_Array := [];
   Front_Ready : Boolean := False;
   Front_Only : Boolean := False; Front_At : Natural := 0)
is
   Settings : Configuration renames Source.Settings;
   Q : Qwen4_Configuration renames Settings.Qwen4;
   H : constant Element_Count := Element_Count (Settings.Embedding);
   Streams : constant Element_Count := Element_Count (Q.Streams);
   Rank : constant Element_Count := Element_Count (Q.Stream_Rank);
   Streamed : constant Element_Count := Streams * H;
   Epsilon : constant Real := Settings.Epsilon;
   --  The prediction block's call, where it is given the trunk's states:
   --  its positions are its cache's cells from Cell, and the trunk's
   --  state is not touched.
   Next_Mode : constant Boolean := Next_From /= null;
   --  A batch read ahead (Front_Only) stands Front_At past the committed
   --  position: the batch the device reads meanwhile is before it.
   Position : constant Natural := (if Next_Mode then Cell else Item.Committed + Front_At);
   Cells : constant Element_Count :=
     (if Item.Qwen4 = null then 0 else Element_Count (Qwen4_Cells (Item.Qwen4.Capacity)));
   --  A check round's batch leaves what a rewind into it needs; see
   --  Qwen4_State.
   --  Not in a generation split past its ring: its rounds are four at
   --  most (Round_Most), so a call that long is a prompt's piece -- the
   --  tail a turn holds back for its checkpoint, five to sixteen tokens
   --  -- which recorded went to the processor whole, all forty layers
   --  (0.26 s of a 1.5 s turn). Split, twelve turns of ~200 tokens read
   --  at 112-113 tokens a second against 101-103 (three alternated
   --  pairs, the same output). A rewind into it is refused as behind
   --  the last round; the next turn goes back to the checkpoint before
   --  it.
   Recording : constant Boolean :=
     not Next_Mode and then Tokens'Length in 2 .. Qwen4_Round_Most
     and then not (Item.Qwen4 /= null and then Item.Qwen4.Split_From > 0
                   and then Tokens'Length >= Qwen4_Split_Ring);
   --  A check round whose every position's distribution is asked for:
   --  each is compared with what a token read alone chooses, so each
   --  position's products go the token's road, a row at a time, and the
   --  round chooses what an undrafted run chooses, to the bit.
   By_Rows : constant Boolean := not Next_Mode and then Every /= null and then Tokens'Length in 2 .. Qwen4_Round_Most;
   Slot_Every : constant Element_Count :=
     Element_Count (Q.Linear_Count * Q.Value_Heads) * Element_Count (Q.State_Size) * Element_Count (Q.State_Size);
   Count : constant Element_Count := Element_Count (Tokens'Length);
   Vocab : constant Element_Count := Element_Count (Settings.Vocabulary);

   --  The full attention's widths.
   Heads : constant Element_Count := Element_Count (Settings.Heads);
   KV_Heads : constant Element_Count := Element_Count (Settings.KV_Heads);
   Head : constant Element_Count := Element_Count (Settings.Head_Size);
   KV : constant Element_Count := KV_Heads * Head;
   Group : constant Element_Count := Heads / KV_Heads;
   Heads_Wide : constant Element_Count := Heads * Head;

   --  The delta rule's.
   Key_Heads : constant Element_Count := Element_Count (Q.Key_Heads);
   Value_Heads : constant Element_Count := Element_Count (Q.Value_Heads);
   State : constant Element_Count := Element_Count (Q.State_Size);
   Key_Width : constant Element_Count := Key_Heads * State;
   Inner : constant Element_Count := Element_Count (Q.Inner_Size);
   Mix : constant Element_Count := 2 * Key_Width + Inner;
   Taps : constant Element_Count := Element_Count (Q.Conv_Kernel);

   --  The hash embedding's.
   Hash_Width : constant Element_Count := Element_Count (Q.PLE_Heads * Q.PLE_Width);

   Failed : exception;
   --  The block's draft and feed come here without Evaluate's wrappers.
   Busy : Expecting_Work (Item.Team);
   pragma Unreferenced (Busy);

   --  Whether a worker found something it could not go on with; read
   --  once the job has settled.
   Trouble : Boolean := False with Atomic;

   function Room (Which : Qwen4_Room) return T.Real_Array_Access is (Item.Qwen4.Rooms (Which));

   --  The token at Where, a position of this batch or one committed.
   function Token_At (Where : Natural) return Integer is
     (if Where >= Position then Integer (Tokens (Tokens'First + (Where - Position)))
      else Integer (Item.History.all (Where)));

   --  Work between the products, shared out over the pool: Action over
   --  Items, a share of them to a worker; Cost is the elements touched,
   --  with what an exponential costs counted in, below which the calling
   --  task does all of it.
   type Span_Action is access procedure (From, To : Element_Count);
   type Span_Share is limited new Workers_CPU.Task_Item with record
      Action : Span_Action := null;
   end record;
   overriding procedure Run (Share : in out Span_Share; From, To : Element_Count);
   overriding procedure Run (Share : in out Span_Share; From, To : Element_Count) is
   begin
      if From <= To then
         Share.Action (From, To);
      end if;
   end Run;

   procedure Spread (Items, Cost : Element_Count; Action : Span_Action; Grain : Element_Count := 0) is
      Share : aliased Span_Share;
   begin
      Share.Action := Action;
      Workers_CPU.Dispatch_Shares (Item.Team, Items, Share'Unchecked_Access, Status, Cost => Cost, Grain => Grain);
      if E.Is_Error (Status) then
         raise Failed;
      end if;
      if Trouble then
         Status := E.Make (E.Tensor_Non_Finite_Value);
         raise Failed;
      end if;
   end Spread;

   --  What an exponential counts for in a share's cost.
   Exponential : constant Element_Count := 16;

   --  Every product of the batch, through the session's backend; a
   --  refusal ends the call.
   --  A token's goes the token's road, cut for the team a vector
   --  product wakes rather than the whole pool.
   --  Whether a weight's integer kernel sums a few vectors each as it
   --  sums one alone, where asked (View.Row_Exact); the rest are read a
   --  row at a time in a round read by rows.
   function Rows_Alike (Weight : T.View) return Boolean is
     (not Weight.Reference_Activations and then not Weight.Interleaved
      and then Model_Runner.Quantization.Integers.Has_Integer_Kernel (Weight.Format, False, False)
      and then Model_Runner.Quantization.Integers.Is_Packable (Weight.Columns));

   function Alike (Weight : T.View) return T.View is
      Result : T.View := Weight;
   begin
      Result.Row_Exact := True;
      return Result;
   end Alike;

   procedure Run (Weight : T.View; Input, Output : Qwen4_Room; Rows : Element_Count := Count) is
   begin
      if Rows = 1 then
         Product (Item, Weight, Room (Input), Room (Output), Status);
      elsif By_Rows and then Rows_Alike (Weight) then
         Product_Batch (Item, Alike (Weight), Room (Input), Rows, Room (Output), Status);
      elsif By_Rows then
         declare
            Into, Back : T.Real_Array_Access := null;
         begin
            T.Allocate (Weight.Columns, Into);
            T.Allocate (Weight.Rows, Back);
            if Into = null or else Back = null then
               T.Free (Into);
               T.Free (Back);
               Status := E.Make (E.Memory_Allocation_Failed);
               raise Failed;
            end if;
            for Where in 0 .. Rows - 1 loop
               Into.all := Room (Input).all (Where * Weight.Columns .. (Where + 1) * Weight.Columns - 1);
               Product (Item, Weight, Into, Back, Status);
               exit when E.Is_Error (Status);
               Room (Output).all (Where * Weight.Rows .. (Where + 1) * Weight.Rows - 1) := Back.all;
            end loop;
            T.Free (Into);
            T.Free (Back);
         end;
      else
         Product_Batch (Item, Weight, Room (Input), Rows, Room (Output), Status);
      end if;
      if E.Is_Error (Status) then
         raise Failed;
      end if;
   end Run;

   --  Several products of one input, as one job.
   procedure Run_Group (Weights : T.View_Group; Input : Qwen4_Room; Outputs : T.Target_Group) is
   begin
      if By_Rows and then (for all Weight of Weights => Rows_Alike (Weight)) then
         for Which in Weights'Range loop
            Product_Batch (Item, Alike (Weights (Which)), Room (Input), Count, Outputs (Which), Status);
            if E.Is_Error (Status) then
               raise Failed;
            end if;
         end loop;
         return;
      elsif By_Rows then
         declare
            Columns : constant Element_Count := Weights (Weights'First).Columns;
            Into : T.Real_Array_Access := null;
            Backs : T.Target_Group (Weights'Range) := [others => null];
            Short : Boolean := False;
         begin
            T.Allocate (Columns, Into);
            Short := Into = null;
            for Which in Weights'Range loop
               T.Allocate (Weights (Which).Rows, Backs (Which));
               Short := Short or else Backs (Which) = null;
            end loop;
            if not Short then
               for Where in 0 .. Count - 1 loop
                  Into.all := Room (Input).all (Where * Columns .. (Where + 1) * Columns - 1);
                  Product_Group (Item, Weights, Into, Backs, Status);
                  exit when E.Is_Error (Status);
                  for Which in Weights'Range loop
                     declare
                        Wide : constant Element_Count := Weights (Which).Rows;
                     begin
                        Outputs (Which).all (Where * Wide .. (Where + 1) * Wide - 1) := Backs (Which).all;
                     end;
                  end loop;
               end loop;
            end if;
            T.Free (Into);
            for Back of Backs loop
               T.Free (Back);
            end loop;
            if Short then
               Status := E.Make (E.Memory_Allocation_Failed);
            end if;
            if E.Is_Error (Status) then
               raise Failed;
            end if;
            return;
         end;
      end if;
      Product_Group (Item, Weights, Room (Input), Outputs, Status, Count => Count);
      if E.Is_Error (Status) then
         raise Failed;
      end if;
   end Run_Group;

   --  The logistic, in binary64 and rounded once; its argument held where
   --  the answer no longer moves.
   function Sigmoid (X : Real) return Real is
     (Real (1.0 / (1.0 + N.Exp (Wide_Real'Max (-80.0, Wide_Real'Min (80.0, Wide_Real (-X)))))));

   function SiLU (X : Real) return Real is (X * Sigmoid (X));

   --  Root-mean-square normalization of Source by Gain into Target, the
   --  three of one length.
   procedure Norm (Source : Real_Array; Gain : Real_Array; Target : out Real_Array) is
   begin
      K.RMS_Norm (Source, Gain, Epsilon, Target);
   end Norm;

   --  The hyper-connection mixer, a position at a time and the products
   --  over the batch: each stream normalized by its slice of Gain, down to
   --  the rank and the injections (scaled by one over the streams, both),
   --  the low rank through SiLU and up to a gate an element a stream, and
   --  the normalized streams gated and averaged into Q4_Mixed. Q4_Inject
   --  receives the stream weights' logits where the mixer has them, a row
   --  of Streams a position. Rows positions from the first.
   procedure Mix_Streams (Gain : T.Real_Array_Access; Down, Up : T.View; Rows : Element_Count := Count) is
      Streamed_In : Real_Array renames Room (Q4_Streams).all;
      Normed : Real_Array renames Room (Q4_Normed).all;
      Gate : Real_Array renames Room (Q4_Gate).all;
      Down_Out : Real_Array renames Room (Q4_Down_Out).all;
      Low : Real_Array renames Room (Q4_Low).all;
      Inject : Real_Array renames Room (Q4_Inject).all;
      Mixed : Real_Array renames Room (Q4_Mixed).all;
      Shrink : constant Real := 1.0 / Real (Streams);
      Down_Rows : constant Element_Count := Down.Rows;
      With_Inject : constant Boolean := Down_Rows = Rank + Streams;
      Gains : Real_Array renames Gain.all;
      Block : constant Element_Count := Element_Count'Min (H, 256);
      Blocks : constant Element_Count := H / Block;

      --  A stream of a position, normalized.
      procedure Normalize_Streams (From, To : Element_Count) is
      begin
         for Which in From .. To loop
            declare
               At_Row : constant Element_Count := (Which / Streams) * Streamed + (Which mod Streams) * H;
               At_Gain : constant Element_Count := Gains'First + (Which mod Streams) * H;
            begin
               Norm (Streamed_In (At_Row .. At_Row + H - 1), Gains (At_Gain .. At_Gain + H - 1),
                     Normed (At_Row .. At_Row + H - 1));
            end;
         end loop;
      end Normalize_Streams;

      --  A position's low rank through SiLU, and its injections.
      procedure Lower (From, To : Element_Count) is
      begin
         for Where in From .. To loop
            for Index in 0 .. Rank - 1 loop
               Low (Where * Rank + Index) := Down_Out (Where * Down_Rows + Index) * Shrink;
            end loop;
            K.SiLU (Low (Where * Rank .. Where * Rank + Rank - 1));
            for S in 0 .. Streams - 1 loop
               Inject (Where * Streams + S) :=
                 (if With_Inject then Down_Out (Where * Down_Rows + Rank + S) * Shrink else 0.0);
            end loop;
         end loop;
      end Lower;

      --  A block of a position's mixed row: the streams gated and averaged.
      procedure Average (From, To : Element_Count) is
      begin
         for Which in From .. To loop
            declare
               Where : constant Element_Count := Which / Blocks;
               First : constant Element_Count := (Which mod Blocks) * Block;
               Last : constant Element_Count := (if Which mod Blocks = Blocks - 1 then H - 1 else First + Block - 1);
            begin
               for S in 0 .. Streams - 1 loop
                  K.Sigmoid (Gate (Where * Streamed + S * H + First .. Where * Streamed + S * H + Last));
               end loop;
               for Index in First .. Last loop
                  declare
                     Sum : Real := 0.0;
                  begin
                     for S in 0 .. Streams - 1 loop
                        Sum := Sum + Normed (Where * Streamed + S * H + Index)
                          * Gate (Where * Streamed + S * H + Index);
                     end loop;
                     Mixed (Where * H + Index) := Sum * Shrink;
                  end;
               end loop;
            end;
         end loop;
      end Average;
   begin
      Spread (Rows * Streams, Rows * Streamed * 2, Normalize_Streams'Unrestricted_Access);
      if Down_Rows /= Rank and then not With_Inject then
         Status := E.Make (E.Arch_Invalid_Tensor_Shape);
         raise Failed;
      end if;
      Run (Down, Q4_Normed, Q4_Down_Out, Rows);
      Spread (Rows, Rows * Rank * Exponential, Lower'Unrestricted_Access);
      Run (Up, Q4_Low, Q4_Gate, Rows);
      Spread (Rows * Blocks, Rows * Streamed * Exponential, Average'Unrestricted_Access);
   end Mix_Streams;

   --  The combine: each stream takes the block's answer, weighted by twice
   --  the logistic of its injection -- centred on one.
   procedure Combine is
      Streamed_In : Real_Array renames Room (Q4_Streams).all;
      Answer : Real_Array renames Room (Q4_Output).all;
      Inject : Real_Array renames Room (Q4_Inject).all;

      procedure Add (From, To : Element_Count) is
      begin
         for Which in From .. To loop
            declare
               Where : constant Element_Count := Which / Streams;
               At_Row : constant Element_Count := Where * Streamed + (Which mod Streams) * H;
               Weight : constant Real := 2.0 * Sigmoid (Inject (Which));
            begin
               for Index in 0 .. H - 1 loop
                  Streamed_In (At_Row + Index) := Streamed_In (At_Row + Index) + Weight * Answer (Where * H + Index);
               end loop;
            end;
         end loop;
      end Add;
   begin
      Spread (Count * Streams, Count * Streamed, Add'Unrestricted_Access);
   end Combine;

   --  The hash embedding's rows of the batch into Q4_Hash_Row (spec
   --  section 6.1), scaled where the table says.
   procedure Hash_Gather is
      Width : constant Element_Count := Element_Count (Q.PLE_Width);
      EOS : constant Interfaces.Unsigned_64 := Interfaces.Unsigned_64 (Q.PLE_EOS);
      Hash_Row : Real_Array renames Room (Q4_Hash_Row).all;

      --  The rows of the positions From to To, a share of the batch to a
      --  worker: the table is eleven gigabytes read where it lies, and its
      --  rows a page apiece (Qwen4_Tensors), so a batch's few thousand
      --  reads go to the drive together where the host has let them go.
      procedure Gather (From, To : Element_Count) is
         Read : E.Error_Info;
      begin
         --  A position's context: the token, then each predecessor back to
         --  the first end of text or the front, which reads as end of text,
         --  and so does everything before it. The token's own end of text
         --  cuts nothing. And a row a head: the n-gram of each length mixed
         --  by its multipliers, wrapping, and taken into the head's stretch
         --  of the table.
         for Where in From .. To loop
            declare
               At_Position : constant Natural := Position + Natural (Where);
               Context : Qwen4_Multipliers := [others => 0];
               Cut : Boolean := False;
            begin
               Context (0) := Interfaces.Unsigned_64 (Tokens (Tokens'First + Natural (Where)));
               for Steps in 1 .. Q.PLE_Ngram - 1 loop
                  declare
                     Before : Integer := -1;
                  begin
                     if not Cut and then At_Position >= Steps then
                        Before := Token_At (At_Position - Steps);
                     end if;
                     Cut := Cut or else Before < 0 or else Interfaces.Unsigned_64 (Before) = EOS;
                     Context (Steps) := (if Cut then EOS else Interfaces.Unsigned_64 (Before));
                  end;
               end loop;

               for Length in 2 .. Q.PLE_Ngram loop
                  declare
                     Mixed : Interfaces.Unsigned_64 := Context (0) * Q.PLE_Multipliers (0);
                  begin
                     for Steps in 1 .. Length - 1 loop
                        Mixed := Mixed xor (Context (Steps) * Q.PLE_Multipliers (Steps));
                     end loop;
                     for Within in 0 .. Q.PLE_Per_Ngram - 1 loop
                        declare
                           Which : constant Natural := (Length - 2) * Q.PLE_Per_Ngram + Within;
                           Place : constant Element_Count :=
                             Element_Count (Mixed mod Q.PLE_Vocab (Which) + Q.PLE_Offsets (Which));
                           Into : constant Element_Count := Where * Hash_Width + Element_Count (Which) * Width;
                        begin
                           T.Dequantize_Row (Source.Qwen4_Hash_Table, Place, Hash_Row (Into .. Into + Width - 1),
                                             Read);
                           if E.Is_Error (Read) then
                              Trouble := True;
                           end if;
                        end;
                     end loop;
                  end;
               end loop;
            end;
         end loop;
      end Gather;
   begin
      Spread (Count, Count * Hash_Width * 64, Gather'Unrestricted_Access);
      if Source.Qwen4_Hash_Scale /= 1.0 then
         for Value of Hash_Row (0 .. Count * Hash_Width - 1) loop
            Value := Value * Source.Qwen4_Hash_Scale;
         end loop;
      end if;
   end Hash_Gather;

   --  The n-gram hash embedding (spec section 6), before the layer's mixer.
   procedure Hash_Embed (L : Layer) is
      V : Qwen4_Vector_Set renames L.Qwen4_Vectors;
      Root : constant Real := Real (N.Sqrt (Wide_Real (H)));
      Kept : constant Element_Count := Element_Count ((Q.PLE_Kernel - 1) * Q.PLE_Ngram);
      History : Real_Array renames Room (Q4_Hash_Conv).all;
      Taps_Of : constant Element_Count := Element_Count (Q.PLE_Kernel);
      Dilation : constant Element_Count := Element_Count (Q.PLE_Ngram);
      Hash_Key : Real_Array renames Room (Q4_Hash_Key).all;
      Hash_Value : Real_Array renames Room (Q4_Hash_Value).all;
      Gated : Real_Array renames Room (Q4_Hash_Gated).all;
      Normed : Real_Array renames Room (Q4_Normed).all;
      Streamed_In : Real_Array renames Room (Q4_Streams).all;
      Conv : Real_Array renames V (Qwen4_Hash_Conv).all;
      Key_Norm : Real_Array renames V (Qwen4_Hash_Key_Norm).all;
      Query_Norm : Real_Array renames V (Qwen4_Hash_Query_Norm).all;
      Conv_Norm : Real_Array renames V (Qwen4_Hash_Conv_Norm).all;
      Block : constant Element_Count := 256;
      Blocks : constant Element_Count := (Streamed + Block - 1) / Block;

      --  A gate a stream of a position from its normalized key against
      --  its normalized stream, a signed root through the logistic; the
      --  value gated a stream, and that normalized for the convolution
      --  and read as halves, as the taps are.
      procedure Gate_Streams (From, To : Element_Count) is
      begin
         for Which in From .. To loop
            declare
               Where : constant Element_Count := Which / Streams;
               S : constant Element_Count := Which mod Streams;
               Span : constant Element_Count := Where * Streamed + S * H;
               Key_Normed, Query_Normed : Real_Array (0 .. H - 1);
               Dot : Wide_Real := 0.0;
               Score, Gate : Real;
            begin
               Norm (Hash_Key (Span .. Span + H - 1),
                     Key_Norm (Key_Norm'First + S * H .. Key_Norm'First + S * H + H - 1), Key_Normed);
               Norm (Streamed_In (Span .. Span + H - 1),
                     Query_Norm (Query_Norm'First + S * H .. Query_Norm'First + S * H + H - 1), Query_Normed);
               for Index in 0 .. H - 1 loop
                  Dot := Dot + Wide_Real (Key_Normed (Index) * Query_Normed (Index));
               end loop;
               Score := Real (Dot) / Root;
               Gate := Sigmoid ((if Score > 0.0 then 1.0 elsif Score < 0.0 then -1.0 else 0.0)
                                * Real (N.Sqrt (Wide_Real (Real'Max (abs Score, 1.0E-6)))));
               for Index in 0 .. H - 1 loop
                  Gated (Span + Index) := Hash_Value (Where * H + Index) * Gate;
               end loop;
               Norm (Gated (Span .. Span + H - 1),
                     Conv_Norm (Conv_Norm'First + S * H .. Conv_Norm'First + S * H + H - 1),
                     Normed (Span .. Span + H - 1));
               for Index in Span .. Span + H - 1 loop
                  Normed (Index) := N.To_Real (N.To_Half (Normed (Index)));
               end loop;
            end;
         end loop;
      end Gate_Streams;

      --  The convolution over time a block of channels, dilated by the
      --  n-gram length: taps at a position and every Dilation-th before
      --  it, the oldest first, out of the history (the last Kept
      --  positions before the batch, oldest first) or the batch.
      procedure Convolve (From, To : Element_Count) is
         function Back (Where, Steps, Index : Element_Count) return Real is
           (if Where >= Steps then Normed ((Where - Steps) * Streamed + Index)
            else History ((Kept + Where - Steps) * Streamed + Index));
      begin
         for Which in From .. To loop
            for Index in Which * Block .. Element_Count'Min (Streamed, (Which + 1) * Block) - 1 loop
               for Where in 0 .. Count - 1 loop
                  declare
                     Sum : Real := Conv (Conv'First + Index * Taps_Of + Taps_Of - 1)
                       * Normed (Where * Streamed + Index);
                     Answer : Real;
                  begin
                     for Tap in 0 .. Taps_Of - 2 loop
                        Sum := Sum + Conv (Conv'First + Index * Taps_Of + Tap)
                          * Back (Where, Kept - Tap * Dilation, Index);
                     end loop;
                     Answer := SiLU (Sum);
                     Streamed_In (Where * Streamed + Index) :=
                       Streamed_In (Where * Streamed + Index) + (Gated (Where * Streamed + Index) + Answer);
                  end;
               end loop;
            end loop;
         end loop;
      end Convolve;

   begin
      Hash_Gather;

      Run_Group ([L.Qwen4_Weights (Qwen4_Hash_Key), L.Qwen4_Weights (Qwen4_Hash_Value)], Q4_Hash_Row,
                 [Room (Q4_Hash_Key), Room (Q4_Hash_Value)]);

      Spread (Count * Streams, Count * Streamed * 4, Gate_Streams'Unrestricted_Access);
      Spread (Blocks, Count * Streamed * Exponential, Convolve'Unrestricted_Access);

      --  A check round's: the history as it was and the batch's rows
      --  after it, which a rewind takes the history from.
      if Recording then
         declare
            Round : Real_Array renames Room (Q4_Round_Hash).all;
         begin
            Round (Round'First .. Round'First + Kept * Streamed - 1) :=
              History (History'First .. History'First + Kept * Streamed - 1);
            Round (Round'First + Kept * Streamed .. Round'First + (Kept + Count) * Streamed - 1) :=
              Normed (Normed'First .. Normed'First + Count * Streamed - 1);
         end;
      end if;

      --  The history moved on by the batch: the last Kept positions of
      --  the history and the batch together, oldest first. Each slot is
      --  read from one at or past it, so in order nothing is read after it
      --  is written.
      for Slot in 0 .. Kept - 1 loop
         declare
            From : constant Element_Count := Count + Slot;
         begin
            if From >= Kept then
               History (Slot * Streamed .. Slot * Streamed + Streamed - 1) :=
                 Normed ((From - Kept) * Streamed .. (From - Kept) * Streamed + Streamed - 1);
            else
               History (Slot * Streamed .. Slot * Streamed + Streamed - 1) :=
                 History (From * Streamed .. From * Streamed + Streamed - 1);
            end if;
         end;
      end loop;
   end Hash_Embed;

   --  A linear layer: the gated delta rule (spec section 3).
   procedure Linear (L : Layer; Ordinal : Natural) is
      V : Qwen4_Vector_Set renames L.Qwen4_Vectors;
      Wide : Real_Array renames Room (Q4_Wide).all;
      Small : Real_Array renames Room (Q4_Small).all;
      Memory : Real_Array renames Room (Q4_Conv).all;
      Ledger : Real_Array renames Room (Q4_Delta).all;
      Blend : Real_Array renames Room (Q4_Blend).all;
      Conv : Real_Array renames V (Qwen4_Conv).all;
      Decays : Real_Array renames V (Qwen4_Decay).all;
      Biases : Real_Array renames V (Qwen4_Step_Bias).all;
      Wide_Row : constant Element_Count := L.Qwen4_Weights (Qwen4_Mixed).Rows;
      Small_Row : constant Element_Count := L.Qwen4_Weights (Qwen4_Beta_Alpha).Rows;
      Memory_At : constant Element_Count := Element_Count (Ordinal) * (Taps - 1) * Mix;
      Square : constant Element_Count := State * State;
      --  The slot the session's states are read from; a check round
      --  leaves its last position's in the other.
      Read_Slot : constant Element_Count := Element_Count (Item.Qwen4.Slot) * Slot_Every;
      Write_Slot : constant Element_Count :=
        (if Recording then Element_Count (1 - Item.Qwen4.Slot) * Slot_Every else Read_Slot);
      States_At : constant Element_Count := Element_Count (Ordinal) * Value_Heads * Square;
      Records_At : constant Element_Count := 2 * Slot_Every;
      Heads_Of : constant Element_Count := Element_Count (Q.Linear_Count) * Value_Heads;
      Round_Conv : Real_Array renames Room (Q4_Round_Conv).all;
      Round_At : constant Element_Count :=
        Round_Conv'First + Element_Count (Ordinal) * (Taps - 1 + Qwen4_Round_Most) * Mix;
      Scale : constant Real := Real (1.0 / N.Sqrt (Wide_Real (State)));

      --  The causal convolution a block of a head's width of channels,
      --  over the last Taps - 1 positions' projections and each
      --  position's in turn, then SiLU, in place; and a query or key head
      --  to unit length (rms_norm by eps/n, times one over the root of n).
      procedure Front (From, To : Element_Count) is
         Remembered : Real_Array (0 .. (Taps - 1) * State - 1);
         Fresh : Real_Array (0 .. State - 1);
      begin
         for Block in From .. To loop
            declare
               C0 : constant Element_Count := Block * State;
            begin
               for Tap in 0 .. Taps - 2 loop
                  Remembered (Tap * State .. Tap * State + State - 1) :=
                    Memory (Memory_At + Tap * Mix + C0 .. Memory_At + Tap * Mix + C0 + State - 1);
                  if Recording then
                     Round_Conv (Round_At + Tap * Mix + C0 .. Round_At + Tap * Mix + C0 + State - 1) :=
                       Remembered (Tap * State .. Tap * State + State - 1);
                  end if;
               end loop;
               for Where in 0 .. Count - 1 loop
                  declare
                     Row_At : constant Element_Count := Where * Wide_Row + C0;
                  begin
                     Fresh := Wide (Row_At .. Row_At + State - 1);
                     if Recording then
                        Round_Conv (Round_At + (Taps - 1 + Where) * Mix + C0
                                    .. Round_At + (Taps - 1 + Where) * Mix + C0 + State - 1) := Fresh;
                     end if;
                     for C in 0 .. State - 1 loop
                        declare
                           Channel : constant Element_Count := Conv'First + (C0 + C) * Taps;
                           Sum : Real := Conv (Channel + Taps - 1) * Fresh (C);
                        begin
                           for Tap in 0 .. Taps - 2 loop
                              Sum := Sum + Conv (Channel + Tap) * Remembered (Tap * State + C);
                           end loop;
                           Wide (Row_At + C) := Sum;
                        end;
                     end loop;
                     K.SiLU (Wide (Row_At .. Row_At + State - 1));
                     for Tap in 0 .. Taps - 3 loop
                        Remembered (Tap * State .. Tap * State + State - 1) :=
                          Remembered ((Tap + 1) * State .. (Tap + 1) * State + State - 1);
                     end loop;
                     Remembered ((Taps - 2) * State .. (Taps - 1) * State - 1) := Fresh;

                     if Block < 2 * Key_Heads then
                        declare
                           Sum : Wide_Real := 0.0;
                        begin
                           for C in 0 .. State - 1 loop
                              Sum := Sum + Wide_Real (Wide (Row_At + C)) * Wide_Real (Wide (Row_At + C));
                           end loop;
                           declare
                              Unit : constant Real := Real (1.0 / N.Sqrt (Sum + Wide_Real (Epsilon)));
                           begin
                              for C in 0 .. State - 1 loop
                                 Wide (Row_At + C) := Wide (Row_At + C) * Unit;
                              end loop;
                           end;
                        end;
                     end if;
                  end;
               end loop;
               for Tap in 0 .. Taps - 2 loop
                  Memory (Memory_At + Tap * Mix + C0 .. Memory_At + Tap * Mix + C0 + State - 1) :=
                    Remembered (Tap * State .. Tap * State + State - 1);
               end loop;
            end;
         end loop;
      end Front;

      --  A value head's state through the batch, a chunk of positions at a
      --  time: its queries and keys the key head it pairs with (head mod
      --  the key heads: the converter's tiled order); the answers gated by
      --  the logistic of the head's z and normalized into the blend.
      procedure Rule (From, To : Element_Count) is
         Decay, Rate : Real_Array (0 .. Model_Runner.Delta_Rule.Chunk_Most - 1);
      begin
         for V_Head in From .. To loop
            declare
               Pair : constant Element_Count := V_Head mod Key_Heads;
               Origin : constant Element_Count := Ledger'First + Read_Slot + States_At + V_Head * Square;
               Into : constant Element_Count := Ledger'First + Write_Slot + States_At + V_Head * Square;
               Flat : constant Element_Count := Element_Count (Ordinal) * Value_Heads + V_Head;
               Taken : Element_Count := 0;
            begin
               while Taken < Count loop
                  declare
                     --  A position at a time where the round is read by
                     --  rows: a chunk's triangles sum otherwise than one
                     --  position's step.
                     Here : constant Element_Count :=
                       Element_Count'Min ((if By_Rows then 1 else Model_Runner.Delta_Rule.Chunk_Most),
                                          Count - Taken);
                     Written, Noted : Model_Runner.Delta_Rule.Slot_Origins :=
                       [others => Model_Runner.Delta_Rule.Nowhere];
                     Row_At : constant Element_Count := Taken * Wide_Row;
                  begin
                     for Where in 0 .. Here - 1 loop
                        declare
                           At_Small : constant Element_Count := Small'First + (Taken + Where) * Small_Row;
                        begin
                           Rate (Where) := Sigmoid (Small (At_Small + V_Head));
                           Decay (Where) :=
                             Real (N.Exp (Wide_Real (Softplus (Small (At_Small + Value_Heads + V_Head)
                                                               + Biases (Biases'First + V_Head))
                                                     * Decays (Decays'First + V_Head))));
                        end;
                     end loop;
                     --  The chunk's last state where the session's go; and
                     --  in a check round a record of every position but
                     --  the round's last, from which a rewind makes the
                     --  state again.
                     Written (Here - 1) := Into;
                     if Recording then
                        for Step in 0 .. Here - 1 loop
                           if Taken + Step < Count - 1 then
                              Noted (Step) :=
                                Ledger'First + Records_At + ((Taken + Step) * Heads_Of + Flat) * 3 * State;
                           end if;
                        end loop;
                     end if;
                     Model_Runner.Delta_Rule.Chunk
                       (State        => Ledger,
                        From         => (if Taken = 0 then Origin else Into),
                        Written      => Written,
                        Head         => State,
                        Count        => Here,
                        Mixed        => Wide,
                        Stride       => Wide_Row,
                        Key_At       => Row_At + Key_Width + Pair * State,
                        Query_At     => Row_At + Pair * State,
                        Value_At     => Row_At + 2 * Key_Width + V_Head * State,
                        Decay        => Decay (0 .. Here - 1),
                        Rate         => Rate (0 .. Here - 1),
                        Z_Gate       => Wide,
                        Z_At         => Wide'First + Row_At + Mix + V_Head * State,
                        Z_Stride     => Wide_Row,
                        Blend        => Blend,
                        Blend_At     => Blend'First + Taken * Inner + V_Head * State,
                        Blend_Stride => Inner,
                        State_Norm   => V (Qwen4_State_Norm).all,
                        Epsilon      => Epsilon,
                        Scale        => Scale,
                        Noted        => Noted,
                        Sigmoid_Gate => True);
                     Taken := Taken + Here;
                  end;
               end loop;
            end;
         end loop;
      end Rule;
   begin
      --  The kernel checks nothing: every reach it is handed is proved
      --  here, once.
      if Wide_Row /= Mix + Inner or else Small_Row /= 2 * Value_Heads
        or else Wide'Length < Count * Wide_Row or else Blend'Length < Count * Inner
        or else Small'Length < Count * Small_Row
        or else Conv'Length /= Mix * Taps or else Mix mod State /= 0
        or else Ledger'Length < 2 * Slot_Every + Qwen4_Records (Settings)
        or else V (Qwen4_State_Norm).all'Length < State
        or else Decays'Length < Value_Heads or else Biases'Length < Value_Heads
        or else Value_Heads * State /= Inner
      then
         Status := E.Make (E.Arch_Invalid_Tensor_Shape);
         raise Failed;
      end if;
      Run_Group ([L.Qwen4_Weights (Qwen4_Mixed), L.Qwen4_Weights (Qwen4_Beta_Alpha)], Q4_Mixed,
                 [Room (Q4_Wide), Room (Q4_Small)]);
      Spread (Mix / State, Count * Mix * (Taps + Exponential), Front'Unrestricted_Access);
      Spread (Value_Heads, Count * Value_Heads * Square * 3, Rule'Unrestricted_Access);
      Run (L.Qwen4_Weights (Qwen4_Linear_Out), Q4_Blend, Q4_Output);
   end Linear;

   --  A full attention layer (spec section 4). A position that sees no
   --  more complete pools than the selection keeps (Top) reads every
   --  position up to it, which is the selection exactly; past that, in a
   --  layer that selects, it reads the Top pools its lightning indexer
   --  scores best and the members of its own pool so far (section 4.4),
   --  the rest left out of the softmax rather than computed and masked.
   --
   --  The indexer's raw key of every position and the pooled key of every
   --  complete pool are kept, each rounded to a half as llama.cpp's cache
   --  holds them unless the session keeps binary32 (--kv-cache f32, where
   --  llama.cpp's -ctk f32 rounds neither). A pool's key is made once its
   --  last member arrives, in whichever call that is: the mean of the
   --  four raw keys, summed in order, normalized and turned to the pool's
   --  first position. Ties at the selection's edge go to the earlier
   --  pool: llama.cpp's top-k breaks them however its partial sort falls
   --  (spec section 10, item 1), so any fixed rule is as faithful.
   procedure Attend (L : Layer; Index, Ordinal : Natural) is
      V : Qwen4_Vector_Set renames L.Qwen4_Vectors;
      Wide : Real_Array renames Room (Q4_Wide).all;
      Queries : Real_Array renames Room (Q4_Query).all;
      Gates : Real_Array renames Room (Q4_Head_Gate).all;
      Key_Rows : Real_Array renames Room (Q4_Key_Row).all;
      Value_Rows : Real_Array renames Room (Q4_Value_Row).all;
      Keys : Real_Array renames Room (Q4_Keys).all;
      Values : Real_Array renames Room (Q4_Values).all;
      Blend : Real_Array renames Room (Q4_Blend).all;
      Raw_Keys : Real_Array renames Room (Q4_Index_Keys).all;
      Pool_Keys : Real_Array renames Room (Q4_Index_Pools).all;
      Index_Queries : Real_Array renames Room (Q4_Index_Query).all;
      Index_Key_Rows : Real_Array renames Room (Q4_Index_Key).all;
      Layer_At : constant Element_Count := Element_Count (Ordinal) * Cells * KV;
      Scale : constant Real := Real (1.0 / N.Sqrt (Wide_Real (Head)));
      Wide_Row : constant Element_Count := 2 * Heads_Wide;

      --  The selection's widths: the pool, the pools kept, the indexer's
      --  heads and their width, and where this layer's rows begin.
      Selective : constant Boolean := Q.Pool > 0 and then Q.Compress (Index) > 0;
      Pool : constant Element_Count := Element_Count'Max (1, Element_Count (Q.Pool));
      Top : constant Element_Count := Element_Count (Q.Indexer_Top_K) / Pool;
      Index_Heads : constant Element_Count := Element_Count (Q.Indexer_Heads);
      Index_Width : constant Element_Count := Element_Count (Q.Indexer_Width);
      Index_Row : constant Element_Count := Index_Heads * Index_Width;
      Index_Rotary : constant Element_Count := Element_Count'Min (Element_Count (Settings.Rotary), Index_Width);
      Raw_At : constant Element_Count := Element_Count (Ordinal) * Cells * Index_Width;
      Pools_At : constant Element_Count := Element_Count (Ordinal) * (Cells / Pool) * Index_Width;
      Index_Scale : constant Real :=
        (if Index_Width = 0 then 0.0 else 1.0 / Real (N.Sqrt (Wide_Real (Index_Width))));
      Halve : constant Boolean := Item.Held /= Exact;
      Picks : Qwen4_Picks renames Item.Qwen4.Picks.all;

      --  The complete pools a position of the batch sees, and whether it
      --  reads a selection of them.
      function Visible (Where : Element_Count) return Element_Count is
        ((Element_Count (Position) + Where + 1) / Pool);
      function Selects (Where : Element_Count) return Boolean is (Selective and then Visible (Where) > Top);

      --  The most positions a head of a position reads.
      Reach : constant Element_Count :=
        (if Selective then Element_Count'Min (Element_Count (Position) + Count, Top * Pool + Pool - 1)
         else Element_Count (Position) + Count);

      --  A value as the indexer's cache keeps it.
      function Kept (Value : Real) return Real is
        (if Halve then N.To_Real (N.To_Half (Value)) else Value);

      --  A position's queries, normalized, and its gate kept aside: each
      --  head's queries then its gate, in one row; its keys normalized;
      --  both turned by the position alone (a text position: the
      --  interleaved sections reduce to the plain split rotation); and
      --  its keys and values into the cache. Where the layer selects, its
      --  indexer key into the indexer's cache as it came, and where the
      --  position reads a selection, its indexer queries normalized a head
      --  and turned.
      procedure Prepare_Heads (From, To : Element_Count) is
      begin
         for Where in From .. To loop
            declare
               At_Position : constant Natural := Position + Natural (Where);
               Q0 : constant Element_Count := Where * Heads_Wide;
               K0 : constant Element_Count := Where * KV;
               Cached : constant Element_Count := Layer_At + Element_Count (At_Position) * KV;
            begin
               for Head_Index in 0 .. Heads - 1 loop
                  declare
                     W0 : constant Element_Count := Where * Wide_Row + 2 * Head_Index * Head;
                  begin
                     Norm (Wide (W0 .. W0 + Head - 1), V (Qwen4_Query_Norm).all,
                           Queries (Q0 + Head_Index * Head .. Q0 + Head_Index * Head + Head - 1));
                     Gates (Q0 + Head_Index * Head .. Q0 + Head_Index * Head + Head - 1) :=
                       Wide (W0 + Head .. W0 + 2 * Head - 1);
                  end;
               end loop;
               for KV_Head in 0 .. KV_Heads - 1 loop
                  declare
                     At_Key : constant Element_Count := K0 + KV_Head * Head;
                     Raw : constant Real_Array := Key_Rows (At_Key .. At_Key + Head - 1);
                  begin
                     Norm (Raw, V (Qwen4_Key_Norm).all, Key_Rows (At_Key .. At_Key + Head - 1));
                  end;
               end loop;
               K.Apply_Rotary
                 (Queries (Q0 .. Q0 + Heads_Wide - 1), Heads, Head, Element_Count (Settings.Rotary), At_Position,
                  Settings.Rope_Base, Pairing => Settings.Pairing);
               K.Apply_Rotary
                 (Key_Rows (K0 .. K0 + KV - 1), KV_Heads, Head, Element_Count (Settings.Rotary), At_Position,
                  Settings.Rope_Base, Pairing => Settings.Pairing);
               Keys (Cached .. Cached + KV - 1) := Key_Rows (K0 .. K0 + KV - 1);
               Values (Cached .. Cached + KV - 1) := Value_Rows (K0 .. K0 + KV - 1);

               if Selective then
                  declare
                     Into : constant Element_Count := Raw_At + Element_Count (At_Position) * Index_Width;
                  begin
                     for D in 0 .. Index_Width - 1 loop
                        Raw_Keys (Into + D) := Kept (Index_Key_Rows (Where * Index_Width + D));
                     end loop;
                  end;
               end if;
               if Selects (Where) then
                  for Head_Index in 0 .. Index_Heads - 1 loop
                     declare
                        At_Query : constant Element_Count := Where * Index_Row + Head_Index * Index_Width;
                        Raw : constant Real_Array := Index_Queries (At_Query .. At_Query + Index_Width - 1);
                     begin
                        Norm (Raw, V (Qwen4_Index_Query_Norm).all,
                              Index_Queries (At_Query .. At_Query + Index_Width - 1));
                     end;
                  end loop;
                  K.Apply_Rotary
                    (Index_Queries (Where * Index_Row .. Where * Index_Row + Index_Row - 1), Index_Heads,
                     Index_Width, Index_Rotary, At_Position, Settings.Rope_Base, Pairing => Settings.Pairing);
               end if;
            end;
         end loop;
      end Prepare_Heads;

      --  The pooled key of each pool this batch completes (the pools
      --  numbered from First_New on, From and To counted from it).
      First_New : constant Element_Count := Element_Count (Position) / Pool;
      procedure Make_Pools (From, To : Element_Count) is
      begin
         for Which in First_New + From .. First_New + To loop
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
      end Make_Pools;

      --  Pool Which's score for the position Where: each indexer head's
      --  product with the pooled key, rectified and scaled, summed.
      function Pool_Score (Where, Which : Element_Count) return Real is
         Score : Real := 0.0;
      begin
         for Head_Index in 0 .. Index_Heads - 1 loop
            declare
               Dot : constant Real :=
                 K.Head_Dot (Index_Queries, Where * Index_Row + Head_Index * Index_Width, Pool_Keys,
                             Pools_At + Which * Index_Width, Index_Width);
            begin
               Score := Score + (if Dot > 0.0 then Dot else 0.0) * Index_Scale;
            end;
         end loop;
         return Score;
      end Pool_Score;

      --  The Top best of Scores (a pool each, from the first) into
      --  Where's row of the picks, in ascending order; of equal scores at
      --  the edge, the earlier pools. A select by the scores' bits a byte
      --  at a time, high to low: they are none of them negative, so their
      --  bits order as they do.
      procedure Choose (Where : Element_Count; Scores : Real_Array) is
         use type Interfaces.Unsigned_32;
         function Bits is new Ada.Unchecked_Conversion (Real, Interfaces.Unsigned_32);
         type Tally is array (Interfaces.Unsigned_32 range 0 .. 255) of Element_Count;
         Counts : Tally;
         Prefix, Mask : Interfaces.Unsigned_32 := 0;
         Wanted : Element_Count := Top;
         Digit : Interfaces.Unsigned_32;
         Filled : Element_Count := 0;
      begin
         for Step in reverse 0 .. 3 loop
            Counts := [others => 0];
            for Score of Scores loop
               declare
                  Key : constant Interfaces.Unsigned_32 := Bits (Score);
               begin
                  if (Key and Mask) = Prefix then
                     Digit := Interfaces.Shift_Right (Key, 8 * Step) and 255;
                     Counts (Digit) := Counts (Digit) + 1;
                  end if;
               end;
            end loop;
            Digit := 255;
            while Counts (Digit) < Wanted and then Digit > 0 loop
               Wanted := Wanted - Counts (Digit);
               Digit := Digit - 1;
            end loop;
            Prefix := Prefix or Interfaces.Shift_Left (Digit, 8 * Step);
            Mask := Mask or Interfaces.Shift_Left (255, 8 * Step);
         end loop;
         --  Prefix is the Top-th best score's bits, and Wanted how many of
         --  the scores equal to it are taken.
         for Which in Scores'Range loop
            exit when Filled = Top;
            declare
               Key : constant Interfaces.Unsigned_32 := Bits (Scores (Which));
            begin
               if Key > Prefix or else (Key = Prefix and then Wanted > 0) then
                  if Key = Prefix then
                     Wanted := Wanted - 1;
                  end if;
                  Picks (Where * Top + Filled) := Natural (Which - Scores'First);
                  Filled := Filled + 1;
               end if;
            end;
         end loop;
         if Filled /= Top then
            Trouble := True;
         end if;
      end Choose;

      --  A position's selection whole, for a batch: its scores into a
      --  room of the share's own, then the pick.
      procedure Select_Rows (From, To : Element_Count) is
         Most : constant Element_Count := Visible (To);
         Scores : T.Real_Array_Access;
      begin
         T.Allocate (Most, Scores);
         if Scores = null then
            Trouble := True;
            return;
         end if;
         for Where in From .. To loop
            if Selects (Where) then
               for Which in 0 .. Visible (Where) - 1 loop
                  Scores.all (Which) := Pool_Score (Where, Which);
               end loop;
               Choose (Where, Scores.all (0 .. Visible (Where) - 1));
            end if;
         end loop;
         T.Free (Scores);
      end Select_Rows;

      --  A position's scores, a share of its pools to a worker: the
      --  position Scoring's.
      Scoring : Element_Count := 0;
      procedure Score_Pools (From, To : Element_Count) is
         Scores : Real_Array renames Room (Q4_Index_Scores).all;
      begin
         for Which in From .. To loop
            Scores (Which) := Pool_Score (Scoring, Which);
         end loop;
      end Score_Pools;

      --  A head of a position over what it reads -- every position up to
      --  it, or its picked pools and its own pool's members so far, in
      --  order -- with Scores as long as that: the scores, their softmax,
      --  the values they weigh, and the gate.
      procedure Look_Row (Where, Head_Index : Element_Count; Scores : in out Real_Array) is
         KV_Head : constant Element_Count := Head_Index / Group;
         Last : constant Element_Count := Element_Count (Position) + Where;
         Q0 : constant Element_Count := Where * Heads_Wide + Head_Index * Head;
         Answer : Real_Array renames Blend (Q0 .. Q0 + Head - 1);
         Run : constant Element_Count := (if Head mod 64 = 0 then 64 else Head);
         Ok : Boolean;

         function Score (At_Position : Element_Count) return Real is
           (K.Head_Dot (Queries, Q0, Keys, Layer_At + At_Position * KV + KV_Head * Head, Head) * Scale);

         --  The values of Steps positions from First, weighed by the
         --  scores from At_Weight: a run of Blend_Run's width at a time,
         --  which holds the run's sums in registers across the positions.
         procedure Weigh (At_Weight, First, Steps : Element_Count) is
         begin
            for D in 0 .. Head / Run - 1 loop
               K.Blend_Run (Answer (Q0 + D * Run .. Q0 + D * Run + Run - 1), Scores, At_Weight,
                            Values, Layer_At + First * KV + KV_Head * Head + D * Run, KV, Steps);
            end loop;
         end Weigh;
      begin
         if not Selects (Where) then
            for J in 0 .. Last loop
               Scores (J) := Score (J);
            end loop;
            K.Softmax (Scores, Ok);
            if not Ok then
               Trouble := True;
               return;
            end if;
            Answer := [others => 0.0];
            Weigh (0, 0, Last + 1);
         else
            declare
               Row : constant Element_Count := Where * Top;
               Tail : constant Element_Count := Visible (Where) * Pool;
               Filled : Element_Count := 0;
               Pick : Element_Count := 0;
            begin
               for P in Row .. Row + Top - 1 loop
                  for M in 0 .. Pool - 1 loop
                     Scores (Filled) := Score (Element_Count (Picks (P)) * Pool + M);
                     Filled := Filled + 1;
                  end loop;
               end loop;
               for J in Tail .. Last loop
                  Scores (Filled) := Score (J);
                  Filled := Filled + 1;
               end loop;
               K.Softmax (Scores, Ok);
               if not Ok then
                  Trouble := True;
                  return;
               end if;
               Answer := [others => 0.0];
               --  Runs of consecutive picked pools at a time, the last
               --  run taking the tail where it ends there.
               Filled := 0;
               while Pick < Top loop
                  declare
                     First : constant Element_Count := Element_Count (Picks (Row + Pick));
                     Length : Element_Count := 1;
                     Steps : Element_Count;
                  begin
                     while Pick + Length < Top
                       and then Element_Count (Picks (Row + Pick + Length)) = First + Length
                     loop
                        Length := Length + 1;
                     end loop;
                     Steps := Length * Pool;
                     if (First + Length) * Pool = Tail and then Pick + Length = Top then
                        Steps := Steps + (Last - Tail + 1);
                     end if;
                     Weigh (Filled, First * Pool, Steps);
                     Filled := Filled + Steps;
                     Pick := Pick + Length;
                  end;
               end loop;
               if Filled < Scores'Length then
                  Weigh (Filled, Tail, Last - Tail + 1);
               end if;
            end;
         end if;
         K.Sigmoid (Gates (Q0 .. Q0 + Head - 1));
         for D in 0 .. Head - 1 loop
            Answer (Q0 + D) := Answer (Q0 + D) * Gates (Q0 + D);
         end loop;
      end Look_Row;

      --  A head of a position to a worker, its scores on the stack where
      --  they are as short as a selection's, and in a room of its own
      --  past that (a layer that does not select, a long context).
      Stack_Most : constant Element_Count := 4_096;
      procedure Look (From, To : Element_Count) is
      begin
         for Which in From .. To loop
            exit when Trouble;
            declare
               Where : constant Element_Count := Which / Heads;
               Length : constant Element_Count :=
                 (if Selects (Where) then Top * Pool + (Element_Count (Position) + Where + 1 - Visible (Where) * Pool)
                  else Element_Count (Position) + Where + 1);
            begin
               if Length <= Stack_Most then
                  declare
                     Scores : Real_Array (0 .. Length - 1);
                  begin
                     Look_Row (Where, Which mod Heads, Scores);
                  end;
               else
                  declare
                     Scores : T.Real_Array_Access;
                  begin
                     T.Allocate (Length, Scores);
                     if Scores = null then
                        Trouble := True;
                        return;
                     end if;
                     Look_Row (Where, Which mod Heads, Scores.all);
                     T.Free (Scores);
                  end;
               end if;
            end;
         end loop;
      end Look;

      --  A token's or a check round's few positions: a group's heads, which
      --  share their keys and values, scored and blended together, a key
      --  and a value read once for all of them (Head_Dots_Eight and
      --  Blend_Sixteen_Four where the group is eight, as Qwen4's is); the
      --  positions a head reads cut in chunks so every worker has some,
      --  each chunk's weights kept beside its largest score and the chunks
      --  put together after, as llama.cpp's attention for a token does. A
      --  head read alone per position re-read its group's keys eight times
      --  and folded every score: 0.32 us a position a layer, which made a
      --  token 7% slower at 2,200 positions than at 600.
      Few : constant Boolean := Count <= 4;
      Chunk_Most : constant Element_Count := 512;
      function Read_Length (Where : Element_Count) return Element_Count is
        (if Selects (Where) then Top * Pool + (Element_Count (Position) + Where + 1 - Visible (Where) * Pool)
         else Element_Count (Position) + Where + 1);
      Longest : constant Element_Count := Read_Length (Count - 1);
      Chunks : constant Element_Count :=
        Element_Count'Max ((Longest + Chunk_Most - 1) / Chunk_Most, Element_Count'Min (8, (Longest + 63) / 64));
      --  A head's part of a chunk: its weighed values, its largest score
      --  and its weights' total.
      Part_Width : constant Element_Count := Head + 2;
      Parts : T.Real_Array_Access := null;

      --  The J-th position Where's heads read, in the order Look_Row reads
      --  them: the picked pools' members, then the tail; or every one.
      function Position_At (Where, J : Element_Count) return Element_Count is
      begin
         if not Selects (Where) then
            return J;
         elsif J < Top * Pool then
            return Element_Count (Picks (Where * Top + J / Pool)) * Pool + J mod Pool;
         else
            return Visible (Where) * Pool + (J - Top * Pool);
         end if;
      end Position_At;

      --  A chunk of a position's reading for a group of heads.
      procedure Look_Chunk (From, To : Element_Count) is
      begin
         for Item_Number in From .. To loop
            exit when Trouble;
            declare
               Where : constant Element_Count := Item_Number / (KV_Heads * Chunks);
               Kept_Head : constant Element_Count := (Item_Number / Chunks) mod KV_Heads;
               Chunk : constant Element_Count := Item_Number mod Chunks;
               Length : constant Element_Count := Read_Length (Where);
               Per : constant Element_Count := (Length + Chunks - 1) / Chunks;
               First : constant Element_Count := Element_Count'Min (Length, Chunk * Per);
               Steps : constant Element_Count := Element_Count'Min (Length, First + Per) - First;
               Q0 : constant Element_Count := Where * Heads_Wide + Kept_Head * Group * Head;
               Part0 : constant Element_Count := Item_Number * Group * Part_Width;
               Row_Of : constant Element_Count := Element_Count'Max (1, Steps);
               Weights : Real_Array (0 .. Group * Row_Of - 1);
               --  The chunk's runs of consecutive positions: where each
               --  starts in the cache and in the chunk, and how long.
               Run_At, Run_From, Run_Steps : array (0 .. Row_Of - 1) of Element_Count := [others => 0];
               Runs : Element_Count := 0;
               Run : constant Element_Count := (if Head mod 64 = 0 then 64 else Head);
            begin
               for H_I in 0 .. Group - 1 loop
                  Parts.all (Part0 + H_I * Part_Width .. Part0 + H_I * Part_Width + Head - 1) := [others => 0.0];
                  Parts.all (Part0 + H_I * Part_Width + Head) := Real'First;
                  Parts.all (Part0 + H_I * Part_Width + Head + 1) := 0.0;
               end loop;
               if Steps > 0 then
                  for J in 0 .. Steps - 1 loop
                     declare
                        At_Position : constant Element_Count := Position_At (Where, First + J);
                        Key_At : constant Element_Count := Layer_At + At_Position * KV + Kept_Head * Head;
                        H_I : Element_Count := 0;
                     begin
                        if Runs > 0 and then Run_At (Runs - 1) + Run_Steps (Runs - 1) = At_Position then
                           Run_Steps (Runs - 1) := Run_Steps (Runs - 1) + 1;
                        else
                           Run_At (Runs) := At_Position;
                           Run_From (Runs) := J;
                           Run_Steps (Runs) := 1;
                           Runs := Runs + 1;
                        end if;
                        while H_I < Group loop
                           if Group - H_I >= 8 then
                              declare
                                 Dots : Real_Array (0 .. 7);
                              begin
                                 K.Head_Dots_Eight (Queries, Q0 + H_I * Head, Head, Keys, Key_At, Head, Dots);
                                 for E_I in Element_Count range 0 .. 7 loop
                                    Weights ((H_I + E_I) * Row_Of + J) := Dots (E_I) * Scale;
                                 end loop;
                              end;
                              H_I := H_I + 8;
                           elsif Group - H_I >= 4 then
                              declare
                                 Dots : Real_Array (0 .. 3);
                              begin
                                 K.Head_Dots_Four (Queries, Q0 + H_I * Head, Head, Keys, Key_At, Head, Dots);
                                 for E_I in Element_Count range 0 .. 3 loop
                                    Weights ((H_I + E_I) * Row_Of + J) := Dots (E_I) * Scale;
                                 end loop;
                              end;
                              H_I := H_I + 4;
                           else
                              Weights (H_I * Row_Of + J) :=
                                K.Head_Dot (Queries, Q0 + H_I * Head, Keys, Key_At, Head) * Scale;
                              H_I := H_I + 1;
                           end if;
                        end loop;
                     end;
                  end loop;

                  --  Each head's weights against its largest score, and
                  --  their total.
                  for H_I in 0 .. Group - 1 loop
                     declare
                        Row : Real_Array renames Weights (H_I * Row_Of .. H_I * Row_Of + Steps - 1);
                        Largest : Real := Row (Row'First);
                        Total : Wide_Real := 0.0;
                     begin
                        for Score of Row loop
                           Largest := Real'Max (Largest, Score);
                        end loop;
                        if not N.Is_Finite (Largest) then
                           Trouble := True;
                           return;
                        end if;
                        K.Exponentiate (Row, Largest);
                        for Weight of Row loop
                           Total := Total + Wide_Real (Weight);
                        end loop;
                        Parts.all (Part0 + H_I * Part_Width + Head) := Largest;
                        Parts.all (Part0 + H_I * Part_Width + Head + 1) := Real (Total);
                     end;
                  end loop;

                  --  The values, weighed: four heads at a time where the
                  --  group goes by four, a head at a time otherwise.
                  if Group mod 4 = 0 and then Head mod 16 = 0 then
                     for Quad in 0 .. Group / 4 - 1 loop
                        for Column in 0 .. Head / 16 - 1 loop
                           declare
                              Sums : Real_Array (0 .. 63) := [others => 0.0];
                           begin
                              for R in 0 .. Runs - 1 loop
                                 K.Blend_Sixteen_Four
                                   (Sums, Weights, Quad * 4 * Row_Of + Run_From (R), Row_Of, Values,
                                    Layer_At + Run_At (R) * KV + Kept_Head * Head + Column * 16, KV, Run_Steps (R));
                              end loop;
                              for E_I in Element_Count range 0 .. 3 loop
                                 Parts.all (Part0 + (Quad * 4 + E_I) * Part_Width + Column * 16
                                            .. Part0 + (Quad * 4 + E_I) * Part_Width + Column * 16 + 15) :=
                                   Sums (E_I * 16 .. E_I * 16 + 15);
                              end loop;
                           end;
                        end loop;
                     end loop;
                  else
                     for H_I in 0 .. Group - 1 loop
                        for R in 0 .. Runs - 1 loop
                           for D in 0 .. Head / Run - 1 loop
                              K.Blend_Run
                                (Parts.all (Part0 + H_I * Part_Width + D * Run
                                            .. Part0 + H_I * Part_Width + D * Run + Run - 1),
                                 Weights, H_I * Row_Of + Run_From (R), Values,
                                 Layer_At + Run_At (R) * KV + Kept_Head * Head + D * Run, KV, Run_Steps (R));
                           end loop;
                        end loop;
                     end loop;
                  end if;
               end if;
            end;
         end loop;
      end Look_Chunk;

      --  A head's chunks put together: each chunk's weighed values and
      --  total scaled to the largest score of them all, the sum divided by
      --  the total; then the gate.
      procedure Join_Chunks (From, To : Element_Count) is
      begin
         for Which in From .. To loop
            declare
               Where : constant Element_Count := Which / Heads;
               Head_Index : constant Element_Count := Which mod Heads;
               Kept_Head : constant Element_Count := Head_Index / Group;
               H_I : constant Element_Count := Head_Index mod Group;
               Q0 : constant Element_Count := Where * Heads_Wide + Head_Index * Head;
               Answer : Real_Array renames Blend (Q0 .. Q0 + Head - 1);
               function Part (Chunk : Element_Count) return Element_Count is
                 (((Where * KV_Heads + Kept_Head) * Chunks + Chunk) * Group * Part_Width + H_I * Part_Width);
               Largest : Real := Real'First;
               Total : Wide_Real := 0.0;
            begin
               for Chunk in 0 .. Chunks - 1 loop
                  if Parts.all (Part (Chunk) + Head + 1) > 0.0 then
                     Largest := Real'Max (Largest, Parts.all (Part (Chunk) + Head));
                  end if;
               end loop;
               Answer := [others => 0.0];
               for Chunk in 0 .. Chunks - 1 loop
                  declare
                     At_Part : constant Element_Count := Part (Chunk);
                  begin
                     if Parts.all (At_Part + Head + 1) > 0.0 then
                        declare
                           Factor : constant Wide_Real := N.Exp (Wide_Real (Parts.all (At_Part + Head) - Largest));
                        begin
                           Total := Total + Wide_Real (Parts.all (At_Part + Head + 1)) * Factor;
                           for D in 0 .. Head - 1 loop
                              Answer (Q0 + D) := Answer (Q0 + D) + Real (Wide_Real (Parts.all (At_Part + D)) * Factor);
                           end loop;
                        end;
                     end if;
                  end;
               end loop;
               if Total <= 0.0 or else not N.Is_Finite (Total) then
                  Trouble := True;
                  return;
               end if;
               declare
                  Inverse : constant Real := Real (1.0 / Total);
               begin
                  for D in 0 .. Head - 1 loop
                     Answer (Q0 + D) := Answer (Q0 + D) * Inverse;
                  end loop;
               end;
               K.Sigmoid (Gates (Q0 .. Q0 + Head - 1));
               for D in 0 .. Head - 1 loop
                  Answer (Q0 + D) := Answer (Q0 + D) * Gates (Q0 + D);
               end loop;
            end;
         end loop;
      end Join_Chunks;

      Any_Selects : constant Boolean := Selects (Count - 1);
   begin
      if L.Qwen4_Weights (Qwen4_Query).Rows /= Wide_Row or else Wide'Length < Count * Wide_Row
        or else Blend'Length < Count * Heads_Wide
        or else L.Qwen4_Weights (Qwen4_Attention_Out).Columns /= Heads_Wide
        or else (Selective
                 and then (L.Qwen4_Weights (Qwen4_Index_Key).Rows /= Index_Width
                           or else L.Qwen4_Weights (Qwen4_Index_Query).Rows /= Index_Row
                           or else Index_Width = 0 or else Top = 0
                           or else Index_Key_Rows'Length < Count * Index_Width
                           or else Index_Queries'Length < Count * Index_Row
                           or else Picks'Length < Count * Top
                           or else V (Qwen4_Index_Query_Norm) = null
                           or else V (Qwen4_Index_Key_Norm) = null))
      then
         Status := E.Make (E.Arch_Invalid_Tensor_Shape);
         raise Failed;
      end if;
      if Any_Selects then
         Run_Group ([L.Qwen4_Weights (Qwen4_Query), L.Qwen4_Weights (Qwen4_Key), L.Qwen4_Weights (Qwen4_Value),
                     L.Qwen4_Weights (Qwen4_Index_Key), L.Qwen4_Weights (Qwen4_Index_Query)],
                    Q4_Mixed, [Room (Q4_Wide), Room (Q4_Key_Row), Room (Q4_Value_Row), Room (Q4_Index_Key),
                               Room (Q4_Index_Query)]);
      elsif Selective then
         Run_Group ([L.Qwen4_Weights (Qwen4_Query), L.Qwen4_Weights (Qwen4_Key), L.Qwen4_Weights (Qwen4_Value),
                     L.Qwen4_Weights (Qwen4_Index_Key)],
                    Q4_Mixed, [Room (Q4_Wide), Room (Q4_Key_Row), Room (Q4_Value_Row), Room (Q4_Index_Key)]);
      else
         Run_Group ([L.Qwen4_Weights (Qwen4_Query), L.Qwen4_Weights (Qwen4_Key), L.Qwen4_Weights (Qwen4_Value)],
                    Q4_Mixed, [Room (Q4_Wide), Room (Q4_Key_Row), Room (Q4_Value_Row)]);
      end if;
      Spread (Count, Count * (Heads_Wide + KV + (if Any_Selects then Index_Row else 0)) * 4,
              Prepare_Heads'Unrestricted_Access);

      if Selective and then (Element_Count (Position) + Count) / Pool > First_New then
         Spread ((Element_Count (Position) + Count) / Pool - First_New,
                 ((Element_Count (Position) + Count) / Pool - First_New) * Index_Width * (Pool + 8),
                 Make_Pools'Unrestricted_Access);
      end if;

      if Any_Selects then
         if Few then
            --  A token's or a check round's few positions one after the
            --  other, each one's pools spread over the workers: a share a
            --  position left a check round's selection on two of them.
            for Where in 0 .. Count - 1 loop
               if Selects (Where) then
                  Scoring := Where;
                  Spread (Visible (Where), Visible (Where) * Index_Row * 2, Score_Pools'Unrestricted_Access);
                  Choose (Where, Room (Q4_Index_Scores).all (0 .. Visible (Where) - 1));
                  if Trouble then
                     Status := E.Make (E.Internal_Invariant_Violated);
                     raise Failed;
                  end if;
               end if;
            end loop;
         else
            Spread (Count, Count * Visible (Count - 1) * Index_Row * 2, Select_Rows'Unrestricted_Access);
         end if;
      end if;

      if Few then
         T.Allocate (Count * KV_Heads * Chunks * Group * Part_Width, Parts);
         if Parts = null then
            Status := E.Make (E.Memory_Allocation_Failed);
            raise Failed;
         end if;
         begin
            Spread (Count * KV_Heads * Chunks, Count * Heads * Head * 2 * (Reach + Exponential),
                    Look_Chunk'Unrestricted_Access);
            Spread (Count * Heads, Count * Heads * Head * Chunks * 2, Join_Chunks'Unrestricted_Access);
         exception
            when others =>
               T.Free (Parts);
               raise;
         end;
         T.Free (Parts);
      else
         Spread (Count * Heads,
                 Count * Heads * Head * 2 * (Element_Count'Min (Reach, Element_Count (Position) + (Count + 1) / 2)
                                             + Exponential),
                 Look'Unrestricted_Access, Grain => (if Count > 1 then Heads / 2 else 0));
      end if;
      Run (L.Qwen4_Weights (Qwen4_Attention_Out), Q4_Blend, Q4_Output);
   end Attend;

   --  The mixture (spec section 5): a softmax over every expert, the best
   --  few renormalized, each a gated feed-forward; and the shared expert
   --  beside them, scaled by the logistic of its own gate. The engine's
   --  mixture, grouped by expert over the batch.
   procedure Feed (L : Layer) is
      Grouped : Boolean;
   begin
      Room (Q4_Output).all (0 .. Count * H - 1) := Room (Q4_Mixed).all (0 .. Count * H - 1);
      if By_Rows then
         declare
            One : T.Real_Array_Access := null;
         begin
            T.Allocate (H, One);
            if One = null then
               Status := E.Make (E.Memory_Allocation_Failed);
               raise Failed;
            end if;
            for Where in 0 .. Count - 1 loop
               One.all := Room (Q4_Output).all (Where * H .. Where * H + H - 1);
               Mixture_Batch (Item, L, One, 1, Grouped, Status);
               exit when E.Is_Error (Status) or else not Grouped;
               Room (Q4_Output).all (Where * H .. Where * H + H - 1) := One.all;
            end loop;
            T.Free (One);
         end;
      else
         Mixture_Batch (Item, L, Room (Q4_Output), Count, Grouped, Status);
      end if;
      if E.Is_Error (Status) then
         raise Failed;
      end if;
      if not Grouped then
         Status := E.Make (E.Memory_Allocation_Failed);
         raise Failed;
      end if;
   end Feed;
   --  A layer's two halves: the mixer, the linear layer or the attention,
   --  the combine; the mixer, the mixture, the combine.
   procedure Block (L : Layer; Index : Natural; Ordinal : Natural) is
      V : Qwen4_Vector_Set renames L.Qwen4_Vectors;
   begin
      Mix_Streams (V (Qwen4_Attention_Norm), L.Qwen4_Weights (Qwen4_Attention_Down),
                   L.Qwen4_Weights (Qwen4_Attention_Up));
      if not Next_Mode and then Q.Recurrent (Index) then
         Linear (L, Ordinal);
      else
         Attend (L, Index, Ordinal);
      end if;
      Combine;

      Mix_Streams (V (Qwen4_Feed_Norm), L.Qwen4_Weights (Qwen4_Feed_Down), L.Qwen4_Weights (Qwen4_Feed_Up));
      Feed (L);
      Combine;
   end Block;

   --  The prediction block's joining projection of each stream beside its
   --  embedding, Count times Streams vectors of Q4_Next_In into Q4_Streams:
   --  a batch's worth of vectors at a time (Qwen4_Batch_Most streams of
   --  positions), as the products take them, where a call the device
   --  refused hands the processor more.
   procedure Project_Next (Weight : T.View) is
      Rows : constant Element_Count := Count * Streams;
      Most : constant Element_Count := Element_Count (Qwen4_Batch_Most) * Streams;
      Into, Back : T.Real_Array_Access := null;
      Done : Element_Count := 0;
   begin
      if Rows <= Most then
         Run (Weight, Q4_Next_In, Q4_Streams, Rows => Rows);
         return;
      end if;
      T.Allocate (Most * Weight.Columns, Into);
      T.Allocate (Most * Weight.Rows, Back);
      if Into = null or else Back = null then
         T.Free (Into);
         T.Free (Back);
         Status := E.Make (E.Memory_Allocation_Failed);
         raise Failed;
      end if;
      while Done < Rows loop
         declare
            Here : constant Element_Count := Element_Count'Min (Most, Rows - Done);
         begin
            Into.all (0 .. Here * Weight.Columns - 1) :=
              Room (Q4_Next_In).all (Done * Weight.Columns .. (Done + Here) * Weight.Columns - 1);
            Product_Batch (Item, Weight, Into, Here, Back, Status);
            exit when E.Is_Error (Status);
            Room (Q4_Streams).all (Done * Weight.Rows .. (Done + Here) * Weight.Rows - 1) :=
              Back.all (0 .. Here * Weight.Rows - 1);
            Done := Done + Here;
         end;
      end loop;
      T.Free (Into);
      T.Free (Back);
      if E.Is_Error (Status) then
         raise Failed;
      end if;
   end Project_Next;

   --  A prompt's batch through the trunk on the device, where the model
   --  reads its prompts there (Qwen4_Device): a batch of Device_Least
   --  positions or more, which is not a check round's -- inside the dense
   --  reach, or anywhere where the device selects too. Done is False
   --  where the processor is to read it after all.
   --
   --  A call copies every layer's matrices over whatever its length, 16.4
   --  GB on Qwen4-35B-A3B. Out of the host's cache a call took 1.4-1.5 s
   --  up to ~200 positions (128 1.48 s, 208 1.41, 265 1.67, 582 2.51,
   --  release, its prediction block's feed with it) where the processor
   --  took n / 92 (1.39 s, 2.25, 2.79, 6.4): even at ~135 positions. From
   --  the file the copies take ~7 s, but the processor reads the same
   --  experts through the mapping's faults at a third of a gigabyte a
   --  second and is slower whatever the batch. So a batch under
   --  Device_Held_Least goes to the device only where the cache does not
   --  hold the stacks, or they are too small to matter; the prediction
   --  block's feed, one layer's matrices, at Device_Least.
   Device_Least : constant := 64;
   Device_Held_Least : constant := 144;

   --  Whether a batch under Device_Held_Least goes to the device: the
   --  trunk's stacks under a gigabyte, or less than nine tenths of them in
   --  the host's cache.
   function Short_Batch_There return Boolean is
      Held, Whole : Long_Long_Integer := 0;
      procedure Count_In (V : T.View) is
      begin
         if V.Base /= System.Null_Address and then V.Length > 0 then
            Held := Held + Long_Long_Integer
              (Model_Runner.Llama.Host_Memory.Held_Percent
                 (System.Storage_Elements."+" (V.Base, System.Storage_Elements.Storage_Offset (V.Offset)), V.Length))
              * Long_Long_Integer (V.Length / 1024);
            Whole := Whole + Long_Long_Integer (V.Length / 1024);
         end if;
      end Count_In;
   begin
      for L of Source.Layers.all loop
         Count_In (L.Gate_Stack);
         Count_In (L.Up_Stack);
         Count_In (L.Down_Stack);
      end loop;
      return Whole < 2**20 or else Held < 90 * Whole;
   end Short_Batch_There;

   --  A generation split's trunk call (Qwen4_State.Split_From): the
   --  processor's layers here, the device's there; the prompt's whole
   --  device path is not taken beside it.
   function Split_Now return Boolean
   is (not Next_Mode and then Item.Qwen4 /= null and then Item.Qwen4.Split_From > 0);
   --  The output head read on the device in a split (held there beside
   --  the layers, Plan_Split): 417 MB a round of two positions, 11 ms on
   --  the processor. Three alternated pairs, MTP: code 20.25 -> 20.67
   --  tok/s, the 8,650-token document 14.86 -> 15.4. The prediction
   --  block's draft head stays the processor's.
   function Head_There return Boolean is (Split_Now and then not Item.Qwen4.Device_Declined);
   --  A variable: the plan below can find the host short (Memory_Short).
   Device_Here : Boolean :=
     Source.Qwen4_Device
     and then (Item.Qwen4 = null or else not Item.Qwen4.Device_Declined)
     and then (Next_Mode or else Item.Qwen4 = null or else Item.Qwen4.Split_From = 0)
     and then (Item.Qwen4 = null or else not Item.Qwen4.Memory_Short)
     and then (Item.Qwen4 = null or else not Item.Qwen4.Device_Planned or else Item.Qwen4.Device_Call > 0)
     and then not Recording and then not By_Rows
     and then (not Next_Mode or else Source.Next /= null)
     and then Count >= Device_Least
     and then (Next_Mode or else Count >= Device_Held_Least or else Short_Batch_There)
     and then K."=" (Settings.Pairing, K.Split)
     and then Q.Pool > 0
     and then Model_Runner.Backend.Device.Runs_Qwen4
     and then (Element_Count (Position) + Count <= Element_Count (Q.Dense_Reach)
               or else Model_Runner.Backend.Device.Runs_Qwen4_Select);

   --  The device's rooms, which keep the session's states between its
   --  calls (Qwen4_State's Device_ fields). The state room: the delta
   --  rule's table of runs, every linear layer's convolution memory and
   --  then every one's state (one slot), the hash embedding's history (two
   --  slots, the one read and the one written), the gates and gathered
   --  rows of a batch, every attention layer's raw indexer keys and pooled
   --  keys laid out as the session's own, and the indexer's rotation table
   --  of a batch (binary64, two words each). The cache: every attention
   --  layer's keys and then its values, a row of KV a cell.
   Linear_Count : constant Element_Count := Element_Count (Q.Linear_Count);
   Full_Count : constant Element_Count := Element_Count (Q.Full_Count);
   --  The attention layers the device's rooms hold: the trunk's and the
   --  prediction block's.
   function Host_Attention return Natural is
     (Qwen4_Host_Attention (Settings, Item.Qwen4.Split_From));
   function Attending_Count return Element_Count is
     (Element_Count (Qwen4_Attending (Settings) - Host_Attention));
   Square : constant Element_Count := State * State;
   Memory_Room : constant Element_Count := (Taps - 1) * Mix;
   Index_Width : constant Element_Count := Element_Count (Q.Indexer_Width);
   Pool : constant Element_Count := Element_Count'Max (1, Element_Count (Q.Pool));
   Index_Pairs : constant Element_Count :=
     Element_Count'Min (Element_Count (Settings.Rotary), Index_Width) / 2;
   Hash_Kept : constant Element_Count := Element_Count ((Q.PLE_Kernel - 1) * Q.PLE_Ngram);
   Table_Room : constant Element_Count := 256;
   --  The ring's first slot (Qwen4_Ring_Slots: one, or a generation
   --  split's), each slot every linear layer's memory and then every
   --  one's state; Conv_From and Delta_From are the first slot's.
   Ring_Every : constant Element_Count := Linear_Count * (Memory_Room + Value_Heads * Square);
   Conv_From : constant Element_Count := Table_Room;
   Delta_From : constant Element_Count := Conv_From + Linear_Count * Memory_Room;
   function Ring_Slots return Natural is (if Item.Qwen4 = null then 1 else Qwen4_Ring_Slots (Item.Qwen4.all));
   --  How far past the first slot the slot a position reads lies.
   function Slot_Of (At_Position : Natural) return Element_Count
   is (Element_Count (At_Position mod Ring_Slots) * Ring_Every);
   function History_From return Element_Count is (Table_Room + Element_Count (Ring_Slots) * Ring_Every);
   function Gates_From return Element_Count is (History_From + 2 * Hash_Kept * Streamed);
   function Rows_From return Element_Count is (Gates_From + Element_Count (Qwen4_Device_Most) * Streams);
   function Raw_From return Element_Count is (Rows_From + Element_Count (Qwen4_Device_Most) * Hash_Width);
   --  The cells a layer has on the device (Qwen4_State.Device_Cells), which
   --  Device_Layers sets before anything there is placed by them.
   function Device_Cells return Element_Count is (Element_Count (Item.Qwen4.Device_Cells));
   function Pools_From return Element_Count is (Raw_From + Attending_Count * Device_Cells * Index_Width);
   function Turn_From return Element_Count is (Pools_From + Attending_Count * (Device_Cells / Pool) * Index_Width);
   --  The sparse attention's chunks' partials (Qwen4_Block.Scratch_At):
   --  64 counters, then four positions' sixteen chunks of every key head,
   --  eight heads' sums of a head's width and their running numbers each.
   function Scratch_From return Element_Count is
     (Turn_From + (Element_Count (Qwen4_Device_Most) + Pool) * Index_Pairs * 4);
   function State_Room return Element_Count
   is (Qwen4_Device_State_Room (Settings, Natural (Device_Cells), Ring_Slots, Host_Attention));
   function Layer_Cache return Element_Count is (2 * Device_Cells * KV);

   --  The host's copy brought up to the device's where the device read
   --  the batches since the processor last did (Host_Behind): the states,
   --  and every position's keys, values, raw indexer keys and pools from
   --  Host_From on. Before the processor reads or writes any of them.
   procedure Device_Home is separate;

   --  The prediction block's cache alone brought home (Qwen4_Home's Trunk
   --  False): in a split the host is always behind the device's layers,
   --  and bringing their states home for each feed of the block cost
   --  every round ~55 MB, 5-20 ms.
   procedure Next_Home is
      Ok : Boolean;
   begin
      Qwen4_Home (Item, Ok, Trunk => False);
      if not Ok then
         Status := E.Make (E.Backend_Device_Refused);
         raise Failed;
      end if;
   end Next_Home;

   --  Called by the caller after a refused call and after any read-ahead
   --  worker has joined. Bring every live state home before releasing the
   --  device's pinned memory: keeping it beside the host's fallback makes
   --  the same model's file pages compete with its device copy.
   procedure Leave_Device is
      package Device renames Model_Runner.Backend.Device;
      Retired : Boolean;
   begin
      if Item.Qwen4.Device_Declined and then not Device.Is_Lost then
         return;
      end if;
      if Device.Is_Lost then
         --  Lost device contents cannot repair a host state that is behind.
         --  An exclusive context remains its owner's responsibility as well.
         if Item.Qwen4.Host_Behind or else Item.Qwen4.Next_Behind then
            Status := E.Make (E.Backend_Device_Stalled);
            raise Failed;
         end if;
         Device.Retire_Lost (Retired);
         if not Retired then
            Status := E.Make (E.Backend_Device_Stalled);
            raise Failed;
         end if;
      else
         Device_Home;
      end if;
      Device.Forget_Matrices;
      Device.Release_Cache;
      Device.Release_State_Room;
      Item.Qwen4.Device_Declined := True;
      Item.Qwen4.Device_States := False;
      Item.Qwen4.Device_Upto := 0;
      Item.Qwen4.Next_Upto := 0;
      Item.Qwen4.Device_Cells := 0;
      Item.Qwen4.Device_Call := 0;
      Item.Qwen4.Device_Rooms := 0;
      Qwen4_Split_Layer := 0;
      Qwen4_Head_Held := False;
      Qwen4_Holder := null;
      --  Keep Split_From: a worker may already have read the next
      --  batch's front. Its remaining layers must still start there.
   end Leave_Device;

   --  Plan set: decides a generation split instead (Qwen4_State's
   --  Split_From), holding the layers it gives the device, and Done says
   --  whether there is one.
   procedure Device_Layers (Done : out Boolean; Plan : Boolean := False) is separate;

   --  Device_Layers with the device's rooms that grow with a call made for
   --  the plan's length (Plan_Qwen4_Device) where they have to grow, and
   --  for each call's own again after.
   procedure Device_Run (Done : out Boolean) is
      Taken : Boolean;
   begin
      if Item.Qwen4.Device_Declined then
         Done := False;
         return;
      end if;
      --  Another session's states there brought home first.
      Qwen4_Take_Device (Item, Taken);
      Model_Runner.Backend.Device.Set_Room_Floor (Item.Qwen4.Device_Rooms);
      Device_Layers (Done);
      Model_Runner.Backend.Device.Set_Room_Floor (0);
      if Done and then (Item.Qwen4.Host_Behind or else Item.Qwen4.Next_Behind) then
         Qwen4_Holder := Item'Unchecked_Access;
      end if;
   exception
      when others =>
         Model_Runner.Backend.Device.Set_Room_Floor (0);
         raise;
   end Device_Run;

   --  The head's mixer (Gain, Down, Up) and the output projection over
   --  the last position's streams into Row: Head_Rows rows of it where
   --  that is asked for, every one otherwise.
   --  A run of the session's own on the device past Device_Layers (the
   --  head): the stamp after it is still the session's.
   procedure Note_Own_Run is
      Stamp : constant Model_Runner.Backend.Device.Room_Stamp := Model_Runner.Backend.Device.Rooms_Stamp;
   begin
      Item.Qwen4.Device_Writes := Stamp.Writes;
      Item.Qwen4.Device_Runs := Stamp.Runs;
   end Note_Own_Run;

   procedure Last_Head (Gain : T.Real_Array_Access; Down, Up : T.View) is
      Head : T.View := Source.Output;
   begin
      if Head_Rows > 0 and then Head_Rows < Head.Rows then
         Head.Rows := Head_Rows;
         Head.Length := Model_Runner.Bytes.Byte_Count (Head_Rows) * T.Row_Bytes (Source.Output);
         if Source.Draft_Head.Rows = Head_Rows then
            Head := Source.Draft_Head;
         end if;
      end if;
      if Count > 1 then
         Room (Q4_Streams).all (0 .. Streamed - 1) :=
           Room (Q4_Streams).all ((Count - 1) * Streamed .. Count * Streamed - 1);
      end if;
      Mix_Streams (Gain, Down, Up, Rows => 1);
      if Head_There and then Head.Rows = Source.Output.Rows then
         Model_Runner.Backend.Device.Dispatch_Batch (Head, Room (Q4_Mixed), 1, Row, Status, Item.Stopping);
         Note_Own_Run;
         --  Refused there, the processor's.
         if E.Is_Error (Status) and then not E."=" (Status.Code, E.Generation_Cancelled) then
            Product (Item, Head, Room (Q4_Mixed), Row, Status);
         end if;
      else
         Product (Item, Head, Room (Q4_Mixed), Row, Status);
      end if;
      if E.Is_Error (Status) then
         raise Failed;
      end if;
   end Last_Head;

begin
   Status := E.Success;

   if Item.Qwen4 = null or else Source.Layers = null or else Count = 0
     or else Count > (if Source.Qwen4_Device then Qwen4_Device_Most else Qwen4_Batch_Most)
     or else (Next_Mode and then (Source.Next = null or else Every /= null))
   then
      Status := E.Make (E.Lifecycle_Invalid_State);
      return;
   end if;

   if Next_Mode then
      if Element_Count (Cell) + Count > Cells
        or else Next_From.all'Length < Next_From_At - Next_From.all'First + Count * Streamed
      then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         E.Add_Integer (Status, "input", Long_Long_Integer (Cell));
         return;
      end if;
   elsif Element_Count (Position) + Count > Element_Count (Item.Qwen4.Capacity) then
      Status := E.Make (E.Generation_Context_Exhausted);
      E.Add_Integer (Status, "capacity", Long_Long_Integer (Item.Qwen4.Capacity), E.Param_Tokens);
      return;
   end if;

   if (Every /= null and then Every.all'Length < Count * Vocab)
     or else (States /= null and then States.all'Length < States_At - States.all'First + Count * Streamed)
   then
      Status := E.Make (E.Tensor_Shape_Mismatch);
      return;
   end if;

   --  A failed upload may have lost the context before an executable layer
   --  is attempted. Reclaim it before CPU work starts beside pinned weights.
   --  The CPU read-ahead worker does not own device teardown. The caller
   --  observes the loss and retires it only after that worker has joined.
   if not Front_Only and then Source.Qwen4_Device and then Model_Runner.Backend.Device.Is_Lost then
      Leave_Device;
      Device_Here := False;
      if Count > Element_Count (Qwen4_Batch_Most) then
         Item.Qwen4.Batch_Declined := True;
         return;
      end if;
   end if;

   --  A generation split is decided at a session's first trunk call
   --  where the host holds all of it: a fresh session, or one adopted
   --  (/work's sessions mostly begin so, and read their prompts down the
   --  whole device path beside the held layers otherwise).
   if not Next_Mode and then Source.Qwen4_Device and then not Item.Qwen4.Split_Planned
     and then not Item.Qwen4.Host_Behind and then not Item.Qwen4.Next_Behind
     and then Qwen4_Split_Wanted
     and then K."=" (Settings.Pairing, K.Split) and then Q.Pool > 0
     and then Model_Runner.Backend.Device.Runs_Qwen4
   then
      declare
         Taken : Boolean;
         Planned : Boolean;
      begin
         Qwen4_Take_Device (Item, Taken);
         Device_Layers (Planned, Plan => True);
      end;
      --  Holding the split itself can encounter a native device loss.
      if Model_Runner.Backend.Device.Is_Lost then
         Leave_Device;
         Device_Here := False;
         if Count > Element_Count (Qwen4_Batch_Most) then
            Item.Qwen4.Batch_Declined := True;
            return;
         end if;
      end if;
      --  Short of the host's memory for a split: this call's prompt not
      --  down the whole-device path either.
      if Item.Qwen4.Memory_Short then
         Device_Here := False;
      end if;
   end if;

   --  The batch's streams read ahead through the front by the call
   --  before (Ahead): the room that holds them is the batch's now, and
   --  the one it took the place of the next batch's to read ahead into.
   if Front_Ready then
      declare
         Taken : constant T.Real_Array_Access := Item.Qwen4.Rooms (Q4_Streams);
      begin
         if not Item.Qwen4.Ahead_Ready or else Item.Qwen4.Ahead_Streams = null then
            Status := E.Make (E.Lifecycle_Invalid_State);
            return;
         end if;
         Item.Qwen4.Rooms (Q4_Streams) := Item.Qwen4.Ahead_Streams;
         Item.Qwen4.Ahead_Streams := Taken;
         Item.Qwen4.Ahead_Ready := False;
      end;
   end if;

   --  A device call's at the plan's length (Plan_Qwen4_Device), made once.
   --  Not for a batch read ahead: its rooms are the batch's before it,
   --  which is no shorter, and the device reads in them meanwhile.
   if not Front_Only then
      Fit_Qwen4 (Item, Settings,
                 (if Device_Here and then Every = null
                  then Element_Count'Max (Count, Element_Count (Item.Qwen4.Device_Rooms)) else Count),
                 Status, Device_Only => Device_Here and then Every = null);
      if E.Is_Error (Status) then
         return;
      end if;
   end if;

   --  The embedding of each position, a copy a stream; or, for the
   --  prediction block, each stream the projection of the embedding and
   --  the trunk's stream beside it, each normalized (spec section 7).
   --  Read ahead already, the front's streams are there.
   for Where in 0 .. (if Front_Ready then -1 else Count - 1) loop
      declare
         Embedded : Real_Array renames Room (Q4_Mixed).all (Where * H .. Where * H + H - 1);
      begin
         T.Dequantize_Row (Source.Embeddings, Element_Count (Tokens (Tokens'First + Natural (Where))), Embedded,
                           Status);
         if E.Is_Error (Status) then
            raise Failed;
         end if;
         if Embedding_Scale (Source) /= 1.0 then
            for Value of Embedded loop
               Value := Value * Embedding_Scale (Source);
            end loop;
         end if;
         if Next_Mode then
            declare
               NV : Qwen4_Vector_Set renames Source.Next.all (0).Qwen4_Vectors;
               Joined : Real_Array renames Room (Q4_Next_In).all;
               Normed : Real_Array (0 .. H - 1);
               From_At : constant Element_Count := Next_From_At + Where * Streamed;
               Gain_At : constant Element_Count := NV (Qwen4_Next_State_Norm).all'First;
            begin
               Norm (Embedded, NV (Qwen4_Next_Embedding_Norm).all, Normed);
               for S in 0 .. Streams - 1 loop
                  declare
                     Into : constant Element_Count := Joined'First + (Where * Streams + S) * 2 * H;
                  begin
                     Joined (Into .. Into + H - 1) := Normed;
                     Norm (Next_From.all (From_At + S * H .. From_At + S * H + H - 1),
                           NV (Qwen4_Next_State_Norm).all (Gain_At + S * H .. Gain_At + S * H + H - 1),
                           Joined (Into + H .. Into + 2 * H - 1));
                  end;
               end loop;
            end;
         else
            for S in 0 .. Streams - 1 loop
               Room (Q4_Streams).all (Where * Streamed + S * H .. Where * Streamed + S * H + H - 1) := Embedded;
            end loop;
         end if;
      end;
   end loop;

   if Next_Mode then
      declare
         L : Layer renames Source.Next.all (0);
         Done : Boolean := False;
      begin
         if Device_Here then
            Device_Run (Done);
         end if;
         if not Done then
            if Device_Here then
               Leave_Device;
            end if;
            --  The processor reads the block: its cache the device's
            --  where that is ahead, and its own the session's after; in
            --  rooms made for the batch.
            Fit_Qwen4 (Item, Settings, Count, Status);
            if E.Is_Error (Status) then
               raise Failed;
            end if;
            Next_Home;
            Item.Qwen4.Next_Upto := Natural'Min (Item.Qwen4.Next_Upto, Position);
            Project_Next (L.Qwen4_Weights (Qwen4_Next_Projection));
            Block (L, Settings.Layers, Q.Full_Count);
         end if;
         if States /= null then
            States.all (States_At .. States_At + Count * Streamed - 1) :=
              Room (Q4_Streams).all (0 .. Count * Streamed - 1);
         end if;
         if Row /= null then
            Last_Head (L.Qwen4_Vectors (Qwen4_Next_Head_Norm), L.Qwen4_Weights (Qwen4_Next_Head_Down),
                       L.Qwen4_Weights (Qwen4_Next_Head_Up));
         end if;
      end;
      return;
   end if;

   --  A batch read ahead: the front's layers alone, the streams left in
   --  the room for the call that reads the batch on (Front_Ready).
   if Front_Only then
      for Index in Source.Layers.all'First .. Item.Qwen4.Split_From - 1 loop
         if Index = Q.PLE_Layer then
            Hash_Embed (Source.Layers.all (Index));
         end if;
         Block (Source.Layers.all (Index), Index, Q.Ordinal (Index));
      end loop;
      return;
   end if;

   declare
      Done : Boolean := False;
      Tried : Boolean := False;
      --  The processor's layers this call reads, from the first: in a
      --  split, before the device's; and where the device refused, the
      --  rest of them too.
      From : Natural := Source.Layers.all'First;

      --  The next batch of the prompt read through the front while the
      --  device reads this one's layers (Ahead): where it is long enough
      --  to be no check round and will go the split's way as this one
      --  does, the rooms this batch was fitted to holding it.
      Overlapped : constant Boolean :=
        Ahead'Length > Qwen4_Round_Most and then Element_Count (Ahead'Length) <= Count
        and then Split_Now and then not Item.Qwen4.Device_Declined
        and then not Recording and then Row = null and then Every = null
        and then (Element_Count (Position) + Count + Element_Count (Ahead'Length) <= Element_Count (Q.Dense_Reach)
                  or else Model_Runner.Backend.Device.Runs_Qwen4_Select);

      --  The device's layers on a task of their own, the front's of the
      --  next batch here meanwhile: two different rooms of streams, the
      --  device's (Device_Streams) and the next batch's.
      procedure Device_Beside_Ahead is
         Ahead_Status : E.Error_Info := E.Success;
         Lost : Ada.Exceptions.Exception_Occurrence;
         Driver_Failed : Boolean := False;
      begin
         if Item.Qwen4.Ahead_Streams = null
           or else Item.Qwen4.Ahead_Streams.all'Length < Room (Q4_Streams).all'Length
         then
            T.Free (Item.Qwen4.Ahead_Streams);
            T.Allocate (Room (Q4_Streams).all'Length, Item.Qwen4.Ahead_Streams);
            if Item.Qwen4.Ahead_Streams = null then
               Status := E.Make (E.Memory_Allocation_Failed);
               raise Failed;
            end if;
         end if;
         Item.Qwen4.Device_Streams := Room (Q4_Streams);
         --  This batch's tokens where the next one's hash embedding looks
         --  back for its n-grams (Token_At), written before the caller
         --  would: read ahead without them, the next batch's first
         --  positions took what stood there before, and the prompt read
         --  otherwise than one batch after the other.
         for Where in 0 .. Count - 1 loop
            Item.History.all (Position + Natural (Where)) := Tokens (Tokens'First + Natural (Where));
         end loop;
         declare
            task Driver with Storage_Size => 16 * 1024 * 1024;
            task body Driver is
            begin
               Device_Run (Done);
            exception
               when Caught : others =>
                  Ada.Exceptions.Save_Occurrence (Lost, Caught);
                  Driver_Failed := True;
            end Driver;
            Taken : constant T.Real_Array_Access := Item.Qwen4.Rooms (Q4_Streams);
         begin
            Item.Qwen4.Rooms (Q4_Streams) := Item.Qwen4.Ahead_Streams;
            Item.Qwen4.Ahead_Streams := Taken;
            Qwen4_Evaluate (Item, Source, Ahead, null, null, 0, Ahead_Status,
                            Front_Only => True, Front_At => Natural (Count));
         end;
         --  This batch's streams the room's again, the next one's kept.
         declare
            Read_Ahead : constant T.Real_Array_Access := Item.Qwen4.Rooms (Q4_Streams);
         begin
            Item.Qwen4.Rooms (Q4_Streams) := Item.Qwen4.Ahead_Streams;
            Item.Qwen4.Ahead_Streams := Read_Ahead;
         end;
         Item.Qwen4.Device_Streams := null;
         if Driver_Failed then
            Ada.Exceptions.Reraise_Occurrence (Lost);
         end if;
         if E.Is_Error (Ahead_Status) then
            Status := Ahead_Status;
            raise Failed;
         end if;
         --  Refused, the device read nothing of this batch and the
         --  processor reads it below: the next batch's front is still
         --  right, its positions after this one's.
         Item.Qwen4.Ahead_Ready := True;
      exception
         when others =>
            Item.Qwen4.Device_Streams := null;
            raise;
      end Device_Beside_Ahead;
   begin
      if Split_Now and then Count > Element_Count (Qwen4_Batch_Most) then
         --  Read in the processor's batches, as its layers take them.
         Item.Qwen4.Batch_Declined := True;
         return;
      end if;
      if Split_Now and then (not Recording or else Count < Qwen4_Split_Ring)
        and then (Item.Qwen4.Device_Declined
                  or else Element_Count (Position) + Count <= Element_Count (Q.Dense_Reach)
                  or else Model_Runner.Backend.Device.Runs_Qwen4_Select)
      then
         Tried := not Item.Qwen4.Device_Declined;
         --  The device's clock held up: idle while the processor reads its
         --  layers and the head, it sat at its lowest, and the device's
         --  part of a round took 61 ms against 53 held (MTP 18.2 tokens a
         --  second against 19.0).
         if not Item.Qwen4.Device_Declined then
            Model_Runner.Backend.Device.Hold_Clock;
         end if;
         Fit_Qwen4 (Item, Settings, Count, Status);
         if E.Is_Error (Status) then
            raise Failed;
         end if;
         if not Front_Ready then
            for Index in Source.Layers.all'First .. Item.Qwen4.Split_From - 1 loop
               if Index = Q.PLE_Layer then
                  Hash_Embed (Source.Layers.all (Index));
               end if;
               Block (Source.Layers.all (Index), Index, Q.Ordinal (Index));
            end loop;
         end if;
         From := Item.Qwen4.Split_From;
         if Overlapped then
            --  The workers read the next batch's front: not parked.
            Device_Beside_Ahead;
         else
            declare
               Held : Natural := 0;
            begin
               if Workers_CPU."/=" (Item.Team, null) then
                  Workers_CPU.Pause_Expecting (Item.Team.all, Held);
               end if;
               Device_Run (Done);
               if Workers_CPU."/=" (Item.Team, null) then
                  Workers_CPU.Resume_Expecting (Item.Team.all, Held);
               end if;
            exception
               when others =>
                  if Workers_CPU."/=" (Item.Team, null) then
                     Workers_CPU.Resume_Expecting (Item.Team.all, Held);
                  end if;
                  raise;
            end;
         end if;
      elsif Front_Ready then
         --  The front read ahead and the split not taken: its layers
         --  would be read twice.
         Status := E.Make (E.Lifecycle_Invalid_State);
         raise Failed;
      elsif Device_Here then
         Tried := True;
         Device_Run (Done);
      end if;
      if Tried and then not Done then
         Leave_Device;
      end if;
      if Device_Here and then not Done and then Count > Element_Count (Qwen4_Batch_Most) then
         --  The device refused, the session untouched: a batch longer than
         --  the processor's own goes back to the caller, which reads it in
         --  those (Evaluate_Batch_Body). Read here whole, 2,048 positions
         --  went at 56 a second, against 100 in the processor's batches.
         Item.Qwen4.Batch_Declined := True;
         return;
      end if;
      if not Done then
         --  The processor reads the batch: from the device's states where
         --  they are ahead of its own, and its own the session's after; in
         --  rooms made for the batch.
         if From = Source.Layers.all'First then
            Fit_Qwen4 (Item, Settings, Count, Status);
            if E.Is_Error (Status) then
               raise Failed;
            end if;
         end if;
         Device_Home;
         Item.Qwen4.Device_States := False;
         Item.Qwen4.Device_Upto := Natural'Min (Item.Qwen4.Device_Upto, Position);
         for Index in From .. Source.Layers.all'Last loop
            if Index = Q.PLE_Layer then
               Hash_Embed (Source.Layers.all (Index));
            end if;
            Block (Source.Layers.all (Index), Index, Q.Ordinal (Index));
         end loop;
      end if;
   end;

   --  The trunk's last states, what the prediction block takes in: every
   --  position's where asked for, and the last one's kept.
   if States /= null then
      States.all (States_At .. States_At + Count * Streamed - 1) := Room (Q4_Streams).all (0 .. Count * Streamed - 1);
   end if;
   Room (Q4_Last).all := Room (Q4_Streams).all ((Count - 1) * Streamed .. Count * Streamed - 1);

   --  A check round's states are in the other slot now, and a rewind can
   --  reach into it; any other call leaves nothing to reach into.
   if Recording then
      Item.Qwen4.Slot := 1 - Item.Qwen4.Slot;
      Item.Qwen4.Round_Start := Position;
      Item.Qwen4.Round_Count := Natural (Count);
   else
      Item.Qwen4.Round_Count := 0;
   end if;

   --  The head: its own mixer, no injection, and the output projection --
   --  every position's where every one is asked for, the last one's
   --  otherwise, its streams moved to the front.
   if Every /= null then
      Mix_Streams (Source.Qwen4_Head_Norm, Source.Qwen4_Head_Down, Source.Qwen4_Head_Up);
      declare
         Rows : Real_Array renames Every.all (Every_At .. Every_At + Count * Vocab - 1);
      begin
         if By_Rows and then Head_There then
            declare
               Back : T.Real_Array_Access := null;
            begin
               T.Allocate (Count * Vocab, Back);
               if Back = null then
                  Status := E.Make (E.Memory_Allocation_Failed);
                  raise Failed;
               end if;
               Model_Runner.Backend.Device.Dispatch_Batch
                 (Source.Output, Room (Q4_Mixed), Count, Back, Status, Item.Stopping);
               Note_Own_Run;
               if E.Is_Ok (Status) then
                  Rows := Back.all (Back.all'First .. Back.all'First + Count * Vocab - 1);
               elsif not E."=" (Status.Code, E.Generation_Cancelled) then
                  --  Refused there, the processor's, a row as alike as a
                  --  batch can be.
                  Product_Batch (Item, (if Rows_Alike (Source.Output) then Alike (Source.Output) else Source.Output),
                                 Room (Q4_Mixed), Count, Rows'Unrestricted_Access, Status);
               end if;
               T.Free (Back);
            end;
         elsif By_Rows and then Rows_Alike (Source.Output) then
            Product_Batch (Item, Alike (Source.Output), Room (Q4_Mixed), Count, Rows'Unrestricted_Access, Status);
         elsif By_Rows then
            Run_Rows : declare
               Into, Back : T.Real_Array_Access := null;
            begin
               T.Allocate (H, Into);
               T.Allocate (Vocab, Back);
               if Into = null or else Back = null then
                  T.Free (Into);
                  T.Free (Back);
                  Status := E.Make (E.Memory_Allocation_Failed);
                  raise Failed;
               end if;
               for Where in 0 .. Count - 1 loop
                  Into.all := Room (Q4_Mixed).all (Where * H .. Where * H + H - 1);
                  Product (Item, Source.Output, Into, Back, Status);
                  exit when E.Is_Error (Status);
                  Rows (Rows'First + Where * Vocab .. Rows'First + Where * Vocab + Vocab - 1) := Back.all;
               end loop;
               T.Free (Into);
               T.Free (Back);
            end Run_Rows;
         else
            Product_Batch (Item, Source.Output, Room (Q4_Mixed), Count, Rows'Unrestricted_Access, Status);
         end if;
         if E.Is_Error (Status) then
            raise Failed;
         end if;
         if Row /= null then
            Row.all (Row.all'First .. Row.all'First + Vocab - 1) := Rows (Rows'Last - Vocab + 1 .. Rows'Last);
         end if;
      end;
   elsif Row /= null then
      Last_Head (Source.Qwen4_Head_Norm, Source.Qwen4_Head_Down, Source.Qwen4_Head_Up);
   end if;
exception
   when Failed =>
      if E.Is_Ok (Status) then
         Status := E.Make (E.Internal_Invariant_Violated);
      end if;
      E.Add_Frame (Status, "llama.qwen4_evaluate");
end Qwen4_Evaluate;
