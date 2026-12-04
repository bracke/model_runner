--  One position of a Qwen4 (`qwen4exp`) model on the processor, as
--  docs/qwen4exp-forward-spec.md writes llama.cpp's graph out
--  (src/models/qwen4exp.cpp:460-588):
--
--     the embedding copied into each of the residual streams; then a layer
--     at a time the hash embedding (at its one layer), the mixer, the
--     layer's linear (gated delta rule) or full attention, the combine,
--     the mixer, the mixture of experts with its shared expert, the
--     combine; and last the head's mixer and the output projection.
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
--  3. Batches: a prompt is read through here a position at a time.
--
--  The keys and values are kept in binary32, where llama.cpp keeps halves
--  by default; every state is binary32 as there.
separate (Model_Runner.Llama)
procedure Qwen4_Evaluate
  (Item : in out Session; Source : Model'Class; Token : Token_Id;
   Row : T.Real_Array_Access; Cancel : Model_Runner.Cancellation.Token_Reference;
   Status : out E.Error_Info)
is
   pragma Unreferenced (Cancel);

   Settings : Configuration renames Source.Settings;
   Q : Qwen4_Configuration renames Settings.Qwen4;
   R : Qwen4_Rooms renames Item.Qwen4.Rooms;
   H : constant Element_Count := Element_Count (Settings.Embedding);
   Streams : constant Element_Count := Element_Count (Q.Streams);
   Rank : constant Element_Count := Element_Count (Q.Stream_Rank);
   Epsilon : constant Real := Settings.Epsilon;
   Position : constant Natural := Item.Committed;
   Capacity : constant Element_Count := Element_Count (Item.Qwen4.Capacity);

   --  The full attention's widths.
   Heads : constant Element_Count := Element_Count (Settings.Heads);
   KV_Heads : constant Element_Count := Element_Count (Settings.KV_Heads);
   Head : constant Element_Count := Element_Count (Settings.Head_Size);
   KV : constant Element_Count := KV_Heads * Head;
   Group : constant Element_Count := Heads / KV_Heads;

   --  The delta rule's.
   Key_Heads : constant Element_Count := Element_Count (Q.Key_Heads);
   Value_Heads : constant Element_Count := Element_Count (Q.Value_Heads);
   State : constant Element_Count := Element_Count (Q.State_Size);
   Key_Width : constant Element_Count := Key_Heads * State;
   Mix : constant Element_Count := 2 * Key_Width + Element_Count (Q.Inner_Size);
   Taps : constant Element_Count := Element_Count (Q.Conv_Kernel);

   Failed : exception;

   --  Every product of the position, through the session's backend; a
   --  refusal ends the position.
   procedure Run (Weight : T.View; Input, Output : Qwen4_Room) is
   begin
      Product (Item, Weight, R (Input), R (Output), Status);
      if E.Is_Error (Status) then
         raise Failed;
      end if;
   end Run;

   --  The logistic, in binary64 and rounded once; its argument held where
   --  the answer no longer moves.
   function Sigmoid (X : Real) return Real is
     (Real (1.0 / (1.0 + N.Exp (Wide_Real'Max (-80.0, Wide_Real'Min (80.0, Wide_Real (-X)))))));

   function SiLU (X : Real) return Real is (X * Sigmoid (X));

   --  llama.cpp's softplus: the identity past twenty.
   function Softplus (X : Real) return Real is
     (if X > 20.0 then X else Real (N.Log (1.0 + N.Exp (Wide_Real (X)))));

   --  Root-mean-square normalization of Source by Gain into Target, the
   --  three of one length.
   procedure Norm (Source : Real_Array; Gain : Real_Array; Target : out Real_Array) is
   begin
      K.RMS_Norm (Source, Gain, Epsilon, Target);
   end Norm;

   --  Values over their Euclidean length, as the delta rule's queries
   --  and keys are (rms_norm by eps/n, times one over the root of n).
   procedure Unit (Values : in out Real_Array) is
      Sum : Wide_Real := 0.0;
   begin
      for Value of Values loop
         Sum := Sum + Wide_Real (Value) * Wide_Real (Value);
      end loop;
      declare
         Scale : constant Real := Real (1.0 / N.Sqrt (Sum + Wide_Real (Epsilon)));
      begin
         for Value of Values loop
            Value := Value * Scale;
         end loop;
      end;
   end Unit;

   --  The hyper-connection mixer: each stream normalized by its slice of
   --  Gain, down to the rank and the injections (scaled by one over the
   --  streams, both), the low rank through SiLU and up to a gate an
   --  element a stream, and the normalized streams gated and averaged
   --  into Q4_Mixed. Inject receives the stream weights' logits where
   --  the mixer has them.
   type Stream_Values is array (Element_Count range 0 .. 15) of Real;

   procedure Mix_Streams
     (Gain : T.Real_Array_Access; Down, Up : T.View; Inject : out Stream_Values)
   is
      Streamed : Real_Array renames R (Q4_Streams).all;
      Normed : Real_Array renames R (Q4_Normed).all;
      Gate : Real_Array renames R (Q4_Gate).all;
      Shrink : constant Real := 1.0 / Real (Streams);
   begin
      Inject := [others => 0.0];
      for S in 0 .. Streams - 1 loop
         Norm (Streamed (S * H .. S * H + H - 1), Gain.all (Gain.all'First + S * H .. Gain.all'First + S * H + H - 1),
               Normed (S * H .. S * H + H - 1));
      end loop;
      if Down.Rows = Rank + Streams then
         Run (Down, Q4_Normed, Q4_Down_Out);
      else
         Run (Down, Q4_Normed, Q4_Low);
         R (Q4_Down_Out).all (0 .. Rank - 1) := R (Q4_Low).all;
      end if;
      for Index in 0 .. Rank - 1 loop
         R (Q4_Low).all (Index) := SiLU (R (Q4_Down_Out).all (Index) * Shrink);
      end loop;
      if Down.Rows = Rank + Streams then
         for S in 0 .. Streams - 1 loop
            Inject (S) := R (Q4_Down_Out).all (Rank + S) * Shrink;
         end loop;
      end if;
      Run (Up, Q4_Low, Q4_Gate);
      for Index in 0 .. H - 1 loop
         declare
            Sum : Real := 0.0;
         begin
            for S in 0 .. Streams - 1 loop
               Sum := Sum + Normed (S * H + Index) * Sigmoid (Gate (S * H + Index));
            end loop;
            R (Q4_Mixed).all (Index) := Sum * Shrink;
         end;
      end loop;
   end Mix_Streams;

   --  The combine: each stream takes the block's answer, weighted by twice
   --  the logistic of its injection -- centred on one.
   procedure Combine (Inject : Stream_Values) is
      Streamed : Real_Array renames R (Q4_Streams).all;
      Answer : Real_Array renames R (Q4_Output).all;
   begin
      for S in 0 .. Streams - 1 loop
         declare
            Weight : constant Real := 2.0 * Sigmoid (Inject (S));
         begin
            for Index in 0 .. H - 1 loop
               Streamed (S * H + Index) := Streamed (S * H + Index) + Weight * Answer (Index);
            end loop;
         end;
      end loop;
   end Combine;

   --  The n-gram hash embedding (spec section 6), before the layer's mixer.
   procedure Hash_Embed (L : Layer) is
      V : Qwen4_Vector_Set renames L.Qwen4_Vectors;
      Width : constant Element_Count := Element_Count (Q.PLE_Width);
      EOS : constant Interfaces.Unsigned_64 := Interfaces.Unsigned_64 (Q.PLE_EOS);
      Context : Qwen4_Multipliers := [others => 0];
      Cut : Boolean := False;
      Root : constant Real := Real (N.Sqrt (Wide_Real (H)));
      Kept : constant Element_Count := Element_Count ((Q.PLE_Kernel - 1) * Q.PLE_Ngram);
      Streamed_Width : constant Element_Count := Streams * H;
      History : Real_Array renames R (Q4_Hash_Conv).all;
      Taps_Of : constant Element_Count := Element_Count (Q.PLE_Kernel);
      Dilation : constant Element_Count := Element_Count (Q.PLE_Ngram);
   begin
      --  The context: the token, then each predecessor back to the first
      --  end of text or the front, which reads as end of text, and so
      --  does everything before it. The token's own end of text cuts
      --  nothing.
      Context (0) := Interfaces.Unsigned_64 (Token);
      for Back in 1 .. Q.PLE_Ngram - 1 loop
         declare
            Before : Integer := -1;
         begin
            if not Cut and then Position >= Back then
               Before := Integer (Item.History.all (Position - Back));
            end if;
            Cut := Cut or else Before < 0 or else Interfaces.Unsigned_64 (Before) = EOS;
            Context (Back) := (if Cut then EOS else Interfaces.Unsigned_64 (Before));
         end;
      end loop;

      --  A row a head: the n-gram of each length mixed by its multipliers,
      --  wrapping, and taken into the head's stretch of the table.
      for Length in 2 .. Q.PLE_Ngram loop
         declare
            Mixed : Interfaces.Unsigned_64 := Context (0) * Q.PLE_Multipliers (0);
         begin
            for Back in 1 .. Length - 1 loop
               Mixed := Mixed xor (Context (Back) * Q.PLE_Multipliers (Back));
            end loop;
            for Within in 0 .. Q.PLE_Per_Ngram - 1 loop
               declare
                  Which : constant Natural := (Length - 2) * Q.PLE_Per_Ngram + Within;
                  Place : constant Element_Count :=
                    Element_Count (Mixed mod Q.PLE_Vocab (Which) + Q.PLE_Offsets (Which));
                  Into : constant Element_Count := Element_Count (Which) * Width;
               begin
                  T.Dequantize_Row
                    (Source.Qwen4_Hash_Table, Place, R (Q4_Hash_Row).all (Into .. Into + Width - 1), Status);
                  if E.Is_Error (Status) then
                     raise Failed;
                  end if;
               end;
            end loop;
         end;
      end loop;
      if Source.Qwen4_Hash_Scale /= 1.0 then
         for Value of R (Q4_Hash_Row).all loop
            Value := Value * Source.Qwen4_Hash_Scale;
         end loop;
      end if;

      Run (L.Qwen4_Weights (Qwen4_Hash_Key), Q4_Hash_Row, Q4_Hash_Key);
      Run (L.Qwen4_Weights (Qwen4_Hash_Value), Q4_Hash_Row, Q4_Hash_Value);

      --  A gate a stream from its normalized key against its normalized
      --  stream, a signed root through the logistic; the value gated a
      --  stream, and that normalized for the convolution.
      for S in 0 .. Streams - 1 loop
         declare
            Span : constant Element_Count := S * H;
            Key_Normed, Query_Normed : Real_Array (0 .. H - 1);
            Dot : Wide_Real := 0.0;
            Score, Gate : Real;
         begin
            Norm (R (Q4_Hash_Key).all (Span .. Span + H - 1),
                  V (Qwen4_Hash_Key_Norm).all (Span .. Span + H - 1), Key_Normed);
            Norm (R (Q4_Streams).all (Span .. Span + H - 1),
                  V (Qwen4_Hash_Query_Norm).all (Span .. Span + H - 1), Query_Normed);
            for Index in 0 .. H - 1 loop
               Dot := Dot + Wide_Real (Key_Normed (Index) * Query_Normed (Index));
            end loop;
            Score := Real (Dot) / Root;
            Gate := Sigmoid ((if Score > 0.0 then 1.0 elsif Score < 0.0 then -1.0 else 0.0)
                             * Real (N.Sqrt (Wide_Real (Real'Max (abs Score, 1.0E-6)))));
            for Index in 0 .. H - 1 loop
               R (Q4_Hash_Gated).all (Span + Index) := R (Q4_Hash_Value).all (Index) * Gate;
            end loop;
            Norm (R (Q4_Hash_Gated).all (Span .. Span + H - 1),
                  V (Qwen4_Hash_Conv_Norm).all (Span .. Span + H - 1),
                  R (Q4_Normed).all (Span .. Span + H - 1));
         end;
      end loop;

      --  The convolution over time, dilated by the n-gram length: taps at
      --  this position and every Dilation-th before it, the oldest first.
      --  The history holds the last Kept positions' normalized values,
      --  oldest first. The taps are halves, so llama.cpp's product reads
      --  its inputs as halves: so are they here.
      declare
         Current : Real_Array renames R (Q4_Normed).all;
         Conv : Real_Array renames V (Qwen4_Hash_Conv).all;
      begin
         for Index in 0 .. Streamed_Width - 1 loop
            Current (Index) := N.To_Real (N.To_Half (Current (Index)));
         end loop;
         for Index in 0 .. Streamed_Width - 1 loop
            declare
               Sum : Real := Conv (Index * Taps_Of + Taps_Of - 1) * Current (Index);
               Answer : Real;
            begin
               for Tap in 0 .. Taps_Of - 2 loop
                  Sum := Sum + Conv (Index * Taps_Of + Tap)
                    * History ((Tap * Dilation) * Streamed_Width + Index);
               end loop;
               Answer := SiLU (Sum);
               R (Q4_Streams).all (Index) := R (Q4_Streams).all (Index) + (R (Q4_Hash_Gated).all (Index) + Answer);
            end;
         end loop;
         History (0 .. (Kept - 1) * Streamed_Width - 1) := History (Streamed_Width .. Kept * Streamed_Width - 1);
         History ((Kept - 1) * Streamed_Width .. Kept * Streamed_Width - 1) := Current (0 .. Streamed_Width - 1);
      end;
   end Hash_Embed;

   --  A linear layer: the gated delta rule (spec section 3).
   procedure Linear (L : Layer; Ordinal : Natural) is
      --  Every index below is a head's or a channel's offset inside rooms
      --  sized for exactly these widths at open, and the state's three
      --  passes are most of what this layer costs on the calling task:
      --  checked, a position spent a fifth of its time in them.
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Overflow_Check);
      V : Qwen4_Vector_Set renames L.Qwen4_Vectors;
      Wide : Real_Array renames R (Q4_Wide).all;
      Small : Real_Array renames R (Q4_Small).all;
      Channel : Real_Array renames R (Q4_Channels).all;
      Memory : Real_Array renames R (Q4_Conv).all;
      Memory_At : constant Element_Count := Element_Count (Ordinal) * (Taps - 1) * Mix;
      Square : constant Element_Count := State * State;
      States_At : constant Element_Count := Element_Count (Ordinal) * Value_Heads * Square;
      Ledger : Real_Array renames R (Q4_Delta).all;
      Scale : constant Real := Real (1.0 / N.Sqrt (Wide_Real (State)));
      Conv : Real_Array renames V (Qwen4_Conv).all;
   begin
      Run (L.Qwen4_Weights (Qwen4_Mixed), Q4_Mixed, Q4_Wide);
      Run (L.Qwen4_Weights (Qwen4_Beta_Alpha), Q4_Mixed, Q4_Small);

      --  The causal convolution a channel, over the last Taps - 1
      --  positions' projections and this one's, then SiLU.
      for C in 0 .. Mix - 1 loop
         declare
            Sum : Real := Conv (C * Taps + Taps - 1) * Wide (C);
         begin
            for Tap in 0 .. Taps - 2 loop
               Sum := Sum + Conv (C * Taps + Tap) * Memory (Memory_At + Tap * Mix + C);
            end loop;
            Channel (C) := SiLU (Sum);
         end;
      end loop;
      Memory (Memory_At .. Memory_At + (Taps - 2) * Mix - 1) :=
        Memory (Memory_At + Mix .. Memory_At + (Taps - 1) * Mix - 1);
      Memory (Memory_At + (Taps - 2) * Mix .. Memory_At + (Taps - 1) * Mix - 1) := Wide (0 .. Mix - 1);

      for Head_Index in 0 .. Key_Heads - 1 loop
         Unit (Channel (Head_Index * State .. Head_Index * State + State - 1));
         Unit (Channel (Key_Width + Head_Index * State .. Key_Width + Head_Index * State + State - 1));
      end loop;

      --  A state a value head, its queries and keys the key head it
      --  pairs with (head mod the key heads: the converter's tiled order).
      for V_Head in 0 .. Value_Heads - 1 loop
         declare
            Pair : constant Element_Count := V_Head mod Key_Heads;
            Queries : Real_Array renames Channel (Pair * State .. Pair * State + State - 1);
            Keys : Real_Array renames Channel (Key_Width + Pair * State .. Key_Width + Pair * State + State - 1);
            Values_At : constant Element_Count := 2 * Key_Width + V_Head * State;
            S : Real_Array renames Ledger (States_At + V_Head * Square .. States_At + (V_Head + 1) * Square - 1);
            First : constant Element_Count := S'First;
            Beta : constant Real := Sigmoid (Small (V_Head));
            Decay : constant Real :=
              Real (N.Exp (Wide_Real (Softplus (Small (Value_Heads + V_Head) + V (Qwen4_Step_Bias).all (V_Head))
                                      * V (Qwen4_Decay).all (V_Head))));
            Read, Change, Answer : Real_Array (0 .. State - 1) := [others => 0.0];
         begin
            --  Decay, then the delta rule's correction, then the read by
            --  the query: S (I, J) at I * State + J.
            for Index in S'Range loop
               S (Index) := S (Index) * Decay;
            end loop;
            for I in 0 .. State - 1 loop
               for J in 0 .. State - 1 loop
                  Read (J) := Read (J) + S (First + I * State + J) * Keys (Keys'First + I);
               end loop;
            end loop;
            for J in 0 .. State - 1 loop
               Change (J) := (Channel (Values_At + J) - Read (J)) * Beta;
            end loop;
            for I in 0 .. State - 1 loop
               for J in 0 .. State - 1 loop
                  S (First + I * State + J) := S (First + I * State + J) + Keys (Keys'First + I) * Change (J);
                  Answer (J) := Answer (J) + S (First + I * State + J) * Queries (Queries'First + I);
               end loop;
            end loop;
            for J in 0 .. State - 1 loop
               Answer (J) := Answer (J) * Scale;
            end loop;

            --  The gated normalization: the root-mean-square with the
            --  state norm's gain, times the logistic of the head's z.
            Norm (Answer, V (Qwen4_State_Norm).all, R (Q4_Blend).all (V_Head * State .. V_Head * State + State - 1));
            for J in 0 .. State - 1 loop
               R (Q4_Blend).all (V_Head * State + J) :=
                 R (Q4_Blend).all (V_Head * State + J) * Sigmoid (Wide (Mix + V_Head * State + J));
            end loop;
         end;
      end loop;

      Run (L.Qwen4_Weights (Qwen4_Linear_Out), Q4_Blend, Q4_Output);
   end Linear;

   --  A full attention layer (spec section 4), dense: exact up to
   --  Dense_Reach positions, which the session is held to.
   procedure Attend (L : Layer; Ordinal : Natural) is
      V : Qwen4_Vector_Set renames L.Qwen4_Vectors;
      Wide : Real_Array renames R (Q4_Wide).all;
      Queries : Real_Array renames R (Q4_Query).all;
      Gates : Real_Array renames R (Q4_Head_Gate).all;
      Keys : Real_Array renames R (Q4_Keys).all;
      Values : Real_Array renames R (Q4_Values).all;
      Layer_At : constant Element_Count := Element_Count (Ordinal) * Capacity * KV;
      Scores : Real_Array renames R (Q4_Scores).all;
      Seen : constant Element_Count := Element_Count (Position) + 1;
      Scale : constant Real := Real (1.0 / N.Sqrt (Wide_Real (Head)));
      Ok : Boolean;
   begin
      Run (L.Qwen4_Weights (Qwen4_Query), Q4_Mixed, Q4_Wide);
      Run (L.Qwen4_Weights (Qwen4_Key), Q4_Mixed, Q4_Key_Row);
      Run (L.Qwen4_Weights (Qwen4_Value), Q4_Mixed, Q4_Value_Row);

      --  Each head's queries then its gate, in one row: the queries
      --  normalized, the gate kept aside.
      for Head_Index in 0 .. Heads - 1 loop
         Norm (Wide (2 * Head_Index * Head .. 2 * Head_Index * Head + Head - 1), V (Qwen4_Query_Norm).all,
               Queries (Head_Index * Head .. Head_Index * Head + Head - 1));
         Gates (Head_Index * Head .. Head_Index * Head + Head - 1) :=
           Wide (2 * Head_Index * Head + Head .. 2 * Head_Index * Head + 2 * Head - 1);
      end loop;
      for KV_Head in 0 .. KV_Heads - 1 loop
         declare
            Raw : constant Real_Array := R (Q4_Key_Row).all (KV_Head * Head .. KV_Head * Head + Head - 1);
         begin
            Norm (Raw, V (Qwen4_Key_Norm).all, R (Q4_Key_Row).all (KV_Head * Head .. KV_Head * Head + Head - 1));
         end;
      end loop;

      --  A text position turns every pair by the position alone: the
      --  interleaved sections reduce to the plain split rotation.
      K.Apply_Rotary
        (Queries, Heads, Head, Element_Count (Settings.Rotary), Position, Settings.Rope_Base,
         Pairing => Settings.Pairing);
      K.Apply_Rotary
        (R (Q4_Key_Row).all, KV_Heads, Head, Element_Count (Settings.Rotary), Position, Settings.Rope_Base,
         Pairing => Settings.Pairing);

      Keys (Layer_At + Element_Count (Position) * KV .. Layer_At + Element_Count (Position) * KV + KV - 1) :=
        R (Q4_Key_Row).all;
      Values (Layer_At + Element_Count (Position) * KV .. Layer_At + Element_Count (Position) * KV + KV - 1) :=
        R (Q4_Value_Row).all;

      for Head_Index in 0 .. Heads - 1 loop
         declare
            KV_Head : constant Element_Count := Head_Index / Group;
            Query : Real_Array renames Queries (Head_Index * Head .. Head_Index * Head + Head - 1);
            Blend : Real_Array renames R (Q4_Blend).all (Head_Index * Head .. Head_Index * Head + Head - 1);
         begin
            for J in 0 .. Seen - 1 loop
               Scores (J) := K.Dot
                 (Query, Keys (Layer_At + J * KV + KV_Head * Head .. Layer_At + J * KV + KV_Head * Head + Head - 1))
                 * Scale;
            end loop;
            K.Softmax (Scores (0 .. Seen - 1), Ok);
            if not Ok then
               Status := E.Make (E.Tensor_Non_Finite_Value);
               raise Failed;
            end if;
            Blend := [others => 0.0];
            for J in 0 .. Seen - 1 loop
               declare
                  Weight : constant Real := Scores (J);
                  At_Value : constant Element_Count := Layer_At + J * KV + KV_Head * Head;
               begin
                  for D in 0 .. Head - 1 loop
                     Blend (Blend'First + D) := Blend (Blend'First + D) + Weight * Values (At_Value + D);
                  end loop;
               end;
            end loop;
            for D in 0 .. Head - 1 loop
               Blend (Blend'First + D) := Blend (Blend'First + D) * Sigmoid (Gates (Head_Index * Head + D));
            end loop;
         end;
      end loop;

      Run (L.Qwen4_Weights (Qwen4_Attention_Out), Q4_Blend, Q4_Output);
   end Attend;

   --  The mixture (spec section 5): a softmax over every expert, the best
   --  few renormalized, each a gated feed-forward; and the shared expert
   --  beside them, scaled by the logistic of its own gate.
   procedure Feed (L : Layer) is
      Routing : Real_Array renames R (Q4_Routing).all;
      Sum : Real_Array renames R (Q4_Expert_Sum).all;
      Used : constant Natural := Settings.Experts_Used;
      Chosen : array (1 .. Used) of Natural := [others => 0];
      Taken : array (Routing'Range) of Boolean := [others => False];
      Total : Real := 0.0;
      Ok : Boolean;

      procedure Expert (Gate, Up, Down : T.View; Weight : Real) is
      begin
         Run (Gate, Q4_Mixed, Q4_Feed_Gate);
         Run (Up, Q4_Mixed, Q4_Feed_Up);
         for Index in 0 .. Gate.Rows - 1 loop
            R (Q4_Feed_Gate).all (Index) := SiLU (R (Q4_Feed_Gate).all (Index)) * R (Q4_Feed_Up).all (Index);
         end loop;
         Run (Down, Q4_Feed_Gate, Q4_Feed_Out);
         for Index in 0 .. H - 1 loop
            Sum (Index) := Sum (Index) + Weight * R (Q4_Feed_Out).all (Index);
         end loop;
      end Expert;
   begin
      Run (L.Router, Q4_Mixed, Q4_Routing);
      K.Softmax (Routing, Ok);
      if not Ok then
         Status := E.Make (E.Tensor_Non_Finite_Value);
         raise Failed;
      end if;

      --  The best Used, the lowest index first among equals.
      for Slot in Chosen'Range loop
         declare
            Best : Integer := -1;
         begin
            for Index in Routing'Range loop
               if not Taken (Index) and then (Best < 0 or else Routing (Index) > Routing (Element_Count (Best))) then
                  Best := Integer (Index);
               end if;
            end loop;
            Taken (Element_Count (Best)) := True;
            Chosen (Slot) := Natural (Best);
            Total := Total + Routing (Element_Count (Best));
         end;
      end loop;
      Total := Real'Max (Total, 6.103515625E-5);

      Sum := [others => 0.0];
      for Which of Chosen loop
         Expert (L.Experts.all (Which).Gate, L.Experts.all (Which).Up, L.Experts.all (Which).Down,
                 Routing (Element_Count (Which)) / Total);
      end loop;

      declare
         Shared_Gate : constant Real :=
           Sigmoid (K.Dot (L.Qwen4_Vectors (Qwen4_Shared_Router).all, R (Q4_Mixed).all));
      begin
         Expert (L.Qwen4_Weights (Qwen4_Shared_Gate), L.Qwen4_Weights (Qwen4_Shared_Up),
                 L.Qwen4_Weights (Qwen4_Shared_Down), Shared_Gate);
      end;
      R (Q4_Output).all := Sum;
   end Feed;

   Inject : Stream_Values;
begin
   Status := E.Success;

   if Item.Qwen4 = null or else Source.Layers = null then
      Status := E.Make (E.Lifecycle_Invalid_State);
      return;
   end if;

   --  Past the reach of the dense attention the selection the model was
   --  trained with drops pools, which this does not compute: refused.
   if Position >= Q.Dense_Reach or else Element_Count (Position) >= Capacity then
      Status := E.Make (E.Generation_Context_Exhausted);
      E.Add_Integer (Status, "capacity", Long_Long_Integer (Natural'Min (Item.Qwen4.Capacity, Q.Dense_Reach)),
                     E.Param_Tokens);
      return;
   end if;

   --  The embedding, a copy a stream.
   for S in 0 .. Streams - 1 loop
      R (Q4_Streams).all (S * H .. S * H + H - 1) := Item.Activation.all (Item.Activation.all'First
                                                                          .. Item.Activation.all'First + H - 1);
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
                      L.Qwen4_Weights (Qwen4_Attention_Up), Inject);
         if Q.Recurrent (Index) then
            Linear (L, Q.Ordinal (Index));
         else
            Attend (L, Q.Ordinal (Index));
         end if;
         Combine (Inject);

         Mix_Streams (V (Qwen4_Feed_Norm), L.Qwen4_Weights (Qwen4_Feed_Down),
                      L.Qwen4_Weights (Qwen4_Feed_Up), Inject);
         Feed (L);
         Combine (Inject);
      end;
   end loop;

   --  The head: its own mixer, no injection, and the output projection.
   Mix_Streams (Source.Qwen4_Head_Norm, Source.Qwen4_Head_Down, Source.Qwen4_Head_Up, Inject);
   Product (Item, Source.Output, R (Q4_Mixed), Row, Status);
exception
   when Failed =>
      if E.Is_Ok (Status) then
         Status := E.Make (E.Internal_Invariant_Violated);
      end if;
      E.Add_Frame (Status, "llama.qwen4_evaluate");
end Qwen4_Evaluate;
