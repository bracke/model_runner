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
--  What it leaves out, for now:
--
--  1. The selective attention (QSA) and its lightning indexer. Up to
--     Dense_Reach positions (2,051 for Qwen4-35B-A3B) every pool a
--     position could see is picked, so the selection is the plain causal
--     attention computed here, exactly; past it the selection drops pools,
--     and a session is held to that length (Read_Qwen4_Configuration) and
--     refused here past it rather than answered differently.
--  2. The prediction block past the trunk (MTP): not run.
--
--  The keys and values are kept in binary32, where llama.cpp keeps halves
--  by default; every state is binary32 as there.
separate (Model_Runner.Llama)
procedure Qwen4_Evaluate
  (Item : in out Session; Source : Model'Class; Tokens : Model_Runner.Tokenizer.Token_Array;
   Row : T.Real_Array_Access; Every : T.Real_Array_Access; Every_At : Element_Count;
   Status : out E.Error_Info)
is
   Settings : Configuration renames Source.Settings;
   Q : Qwen4_Configuration renames Settings.Qwen4;
   H : constant Element_Count := Element_Count (Settings.Embedding);
   Streams : constant Element_Count := Element_Count (Q.Streams);
   Rank : constant Element_Count := Element_Count (Q.Stream_Rank);
   Streamed : constant Element_Count := Streams * H;
   Epsilon : constant Real := Settings.Epsilon;
   Position : constant Natural := Item.Committed;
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
   procedure Run (Weight : T.View; Input, Output : Qwen4_Room; Rows : Element_Count := Count) is
   begin
      if Rows = 1 then
         Product (Item, Weight, Room (Input), Room (Output), Status);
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

   --  The n-gram hash embedding (spec section 6), before the layer's mixer.
   procedure Hash_Embed (L : Layer) is
      V : Qwen4_Vector_Set renames L.Qwen4_Vectors;
      Width : constant Element_Count := Element_Count (Q.PLE_Width);
      EOS : constant Interfaces.Unsigned_64 := Interfaces.Unsigned_64 (Q.PLE_EOS);
      Root : constant Real := Real (N.Sqrt (Wide_Real (H)));
      Kept : constant Element_Count := Element_Count ((Q.PLE_Kernel - 1) * Q.PLE_Ngram);
      History : Real_Array renames Room (Q4_Hash_Conv).all;
      Taps_Of : constant Element_Count := Element_Count (Q.PLE_Kernel);
      Dilation : constant Element_Count := Element_Count (Q.PLE_Ngram);
      Hash_Row : Real_Array renames Room (Q4_Hash_Row).all;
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
      --  A position's context: the token, then each predecessor back to
      --  the first end of text or the front, which reads as end of text,
      --  and so does everything before it. The token's own end of text
      --  cuts nothing. And a row a head: the n-gram of each length mixed
      --  by its multipliers, wrapping, and taken into the head's stretch
      --  of the table.
      for Where in 0 .. Count - 1 loop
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
                        T.Dequantize_Row (Source.Qwen4_Hash_Table, Place, Hash_Row (Into .. Into + Width - 1), Status);
                        if E.Is_Error (Status) then
                           raise Failed;
                        end if;
                     end;
                  end loop;
               end;
            end loop;
         end;
      end loop;
      if Source.Qwen4_Hash_Scale /= 1.0 then
         for Value of Hash_Row (0 .. Count * Hash_Width - 1) loop
            Value := Value * Source.Qwen4_Hash_Scale;
         end loop;
      end if;

      Run_Group ([L.Qwen4_Weights (Qwen4_Hash_Key), L.Qwen4_Weights (Qwen4_Hash_Value)], Q4_Hash_Row,
                 [Room (Q4_Hash_Key), Room (Q4_Hash_Value)]);

      Spread (Count * Streams, Count * Streamed * 4, Gate_Streams'Unrestricted_Access);
      Spread (Blocks, Count * Streamed * Exponential, Convolve'Unrestricted_Access);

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
      States_At : constant Element_Count := Element_Count (Ordinal) * Value_Heads * Square;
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
               end loop;
               for Where in 0 .. Count - 1 loop
                  declare
                     Row_At : constant Element_Count := Where * Wide_Row + C0;
                  begin
                     Fresh := Wide (Row_At .. Row_At + State - 1);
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
               Origin : constant Element_Count := Ledger'First + States_At + V_Head * Square;
               Taken : Element_Count := 0;
            begin
               while Taken < Count loop
                  declare
                     Here : constant Element_Count :=
                       Element_Count'Min (Model_Runner.Delta_Rule.Chunk_Most, Count - Taken);
                     Written : Model_Runner.Delta_Rule.Slot_Origins :=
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
                     Written (Here - 1) := Origin;
                     Model_Runner.Delta_Rule.Chunk
                       (State        => Ledger,
                        From         => Origin,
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
        or else Ledger'Length < Element_Count (Q.Linear_Count) * Value_Heads * Square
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

   --  A full attention layer (spec section 4), dense: exact up to
   --  Dense_Reach positions, which the session is held to.
   procedure Attend (L : Layer; Ordinal : Natural) is
      V : Qwen4_Vector_Set renames L.Qwen4_Vectors;
      Wide : Real_Array renames Room (Q4_Wide).all;
      Queries : Real_Array renames Room (Q4_Query).all;
      Gates : Real_Array renames Room (Q4_Head_Gate).all;
      Key_Rows : Real_Array renames Room (Q4_Key_Row).all;
      Value_Rows : Real_Array renames Room (Q4_Value_Row).all;
      Keys : Real_Array renames Room (Q4_Keys).all;
      Values : Real_Array renames Room (Q4_Values).all;
      Blend : Real_Array renames Room (Q4_Blend).all;
      Layer_At : constant Element_Count := Element_Count (Ordinal) * Element_Count (Item.Qwen4.Capacity) * KV;
      Scale : constant Real := Real (1.0 / N.Sqrt (Wide_Real (Head)));
      Wide_Row : constant Element_Count := 2 * Heads_Wide;

      --  A position's queries, normalized, and its gate kept aside: each
      --  head's queries then its gate, in one row; its keys normalized;
      --  both turned by the position alone (a text position: the
      --  interleaved sections reduce to the plain split rotation); and
      --  its keys and values into the cache.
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
            end;
         end loop;
      end Prepare_Heads;

      --  A head of a position over every position up to it: the scores,
      --  their softmax, the values they weigh, and the gate.
      procedure Look (From, To : Element_Count) is
         Ok : Boolean;
      begin
         for Which in From .. To loop
            declare
               Where : constant Element_Count := Which / Heads;
               Head_Index : constant Element_Count := Which mod Heads;
               KV_Head : constant Element_Count := Head_Index / Group;
               Seen : constant Element_Count := Element_Count (Position) + Where + 1;
               Q0 : constant Element_Count := Where * Heads_Wide + Head_Index * Head;
               Answer : Real_Array renames Blend (Q0 .. Q0 + Head - 1);
               Scores : Real_Array (0 .. Seen - 1);
            begin
               for J in 0 .. Seen - 1 loop
                  Scores (J) := K.Head_Dot (Queries, Q0, Keys, Layer_At + J * KV + KV_Head * Head, Head) * Scale;
               end loop;
               K.Softmax (Scores, Ok);
               if not Ok then
                  Trouble := True;
                  return;
               end if;
               Answer := [others => 0.0];
               --  The values a run of Blend_Run's width at a time, which
               --  holds the run's sums in registers across the positions.
               declare
                  Run : constant Element_Count := (if Head mod 64 = 0 then 64 else Head);
               begin
                  for D in 0 .. Head / Run - 1 loop
                     K.Blend_Run (Answer (Q0 + D * Run .. Q0 + D * Run + Run - 1), Scores, 0,
                                  Values, Layer_At + KV_Head * Head + D * Run, KV, Seen);
                  end loop;
               end;
               K.Sigmoid (Gates (Q0 .. Q0 + Head - 1));
               for D in 0 .. Head - 1 loop
                  Answer (Q0 + D) := Answer (Q0 + D) * Gates (Q0 + D);
               end loop;
            end;
         end loop;
      end Look;
   begin
      if L.Qwen4_Weights (Qwen4_Query).Rows /= Wide_Row or else Wide'Length < Count * Wide_Row
        or else Blend'Length < Count * Heads_Wide
        or else L.Qwen4_Weights (Qwen4_Attention_Out).Columns /= Heads_Wide
      then
         Status := E.Make (E.Arch_Invalid_Tensor_Shape);
         raise Failed;
      end if;
      Run_Group ([L.Qwen4_Weights (Qwen4_Query), L.Qwen4_Weights (Qwen4_Key), L.Qwen4_Weights (Qwen4_Value)],
                 Q4_Mixed, [Room (Q4_Wide), Room (Q4_Key_Row), Room (Q4_Value_Row)]);
      Spread (Count, Count * (Heads_Wide + KV) * 4, Prepare_Heads'Unrestricted_Access);
      Spread (Count * Heads,
              Count * Heads * Head * 2 * (Element_Count (Position) + (Count + 1) / 2 + Exponential),
              Look'Unrestricted_Access, Grain => (if Count > 1 then Heads / 2 else 0));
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
      Mixture_Batch (Item, L, Room (Q4_Output), Count, Grouped, Status);
      if E.Is_Error (Status) then
         raise Failed;
      end if;
      if not Grouped then
         Status := E.Make (E.Memory_Allocation_Failed);
         raise Failed;
      end if;
   end Feed;

begin
   Status := E.Success;

   if Item.Qwen4 = null or else Source.Layers = null or else Count = 0 or else Count > Qwen4_Batch_Most then
      Status := E.Make (E.Lifecycle_Invalid_State);
      return;
   end if;

   --  Past the reach of the dense attention the selection the model was
   --  trained with drops pools, which this does not compute: refused.
   if Position + Natural (Count) > Q.Dense_Reach
     or else Element_Count (Position) + Count > Element_Count (Item.Qwen4.Capacity)
   then
      Status := E.Make (E.Generation_Context_Exhausted);
      E.Add_Integer (Status, "capacity", Long_Long_Integer (Natural'Min (Item.Qwen4.Capacity, Q.Dense_Reach)),
                     E.Param_Tokens);
      return;
   end if;

   if Every /= null and then Every.all'Length < Count * Vocab then
      Status := E.Make (E.Tensor_Shape_Mismatch);
      return;
   end if;

   Fit_Qwen4 (Item, Settings, Count, Status);
   if E.Is_Error (Status) then
      return;
   end if;

   --  The embedding of each position, a copy a stream.
   for Where in 0 .. Count - 1 loop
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
         for S in 0 .. Streams - 1 loop
            Room (Q4_Streams).all (Where * Streamed + S * H .. Where * Streamed + S * H + H - 1) := Embedded;
         end loop;
      end;
   end loop;

   for Index in Source.Layers.all'Range loop
      declare
         L : Layer renames Source.Layers.all (Index);
         V : Qwen4_Vector_Set renames L.Qwen4_Vectors;
      begin
         if Index = Q.PLE_Layer then
            Hash_Embed (L);
         end if;

         Mix_Streams (V (Qwen4_Attention_Norm), L.Qwen4_Weights (Qwen4_Attention_Down),
                      L.Qwen4_Weights (Qwen4_Attention_Up));
         if Q.Recurrent (Index) then
            Linear (L, Q.Ordinal (Index));
         else
            Attend (L, Q.Ordinal (Index));
         end if;
         Combine;

         Mix_Streams (V (Qwen4_Feed_Norm), L.Qwen4_Weights (Qwen4_Feed_Down), L.Qwen4_Weights (Qwen4_Feed_Up));
         Feed (L);
         Combine;
      end;
   end loop;

   --  The head: its own mixer, no injection, and the output projection --
   --  every position's where every one is asked for, the last one's
   --  otherwise, its streams moved to the front.
   if Every /= null then
      Mix_Streams (Source.Qwen4_Head_Norm, Source.Qwen4_Head_Down, Source.Qwen4_Head_Up);
      declare
         Rows : Real_Array renames Every.all (Every_At .. Every_At + Count * Vocab - 1);
      begin
         Product_Batch (Item, Source.Output, Room (Q4_Mixed), Count, Rows'Unrestricted_Access, Status);
         if E.Is_Error (Status) then
            raise Failed;
         end if;
         if Row /= null then
            Row.all (Row.all'First .. Row.all'First + Vocab - 1) := Rows (Rows'Last - Vocab + 1 .. Rows'Last);
         end if;
      end;
   elsif Row /= null then
      if Count > 1 then
         Room (Q4_Streams).all (0 .. Streamed - 1) :=
           Room (Q4_Streams).all ((Count - 1) * Streamed .. Count * Streamed - 1);
      end if;
      Mix_Streams (Source.Qwen4_Head_Norm, Source.Qwen4_Head_Down, Source.Qwen4_Head_Up, Rows => 1);
      Product (Item, Source.Output, Room (Q4_Mixed), Row, Status);
   end if;
exception
   when Failed =>
      if E.Is_Ok (Status) then
         Status := E.Make (E.Internal_Invariant_Violated);
      end if;
      E.Add_Frame (Status, "llama.qwen4_evaluate");
end Qwen4_Evaluate;
