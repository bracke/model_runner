--  One Qwen4 (qwen4exp) layer as one submission (docs/qwen4exp-forward-
--  spec.md sections 2 to 5), the residual streams on the device from the
--  first step to the last:
--
--     the mixer (each stream normalized by its own gain, down to the low
--     rank and the injections, the low rank through the logistic-weighted
--     unit and up to a gate an element a stream, the normalized streams
--     gated and averaged); the linear layer -- its four projections, the
--     convolution over the memory, the gated delta rule over the state,
--     its gate the logistic of z, and the projection out -- or the full
--     attention -- the queries and their gates picked apart, the heads
--     normalized and turned, the keys placed in the cache with the values,
--     every position up to each one's own attended, the blend gated and
--     projected out; the combine, each stream taking the answer weighted
--     by twice the logistic of its injection; the second mixer; the
--     mixture -- the router, the choice of the best few renormalized, each
--     expert run over the positions that chose it, the sum by shares --
--     and the shared expert scaled by the logistic of its own row; the
--     second combine.
--
--  The hash embedding before the mixer where the layer has it (spec
--  section 6): the gathered rows loaded, their key and value projections,
--  each stream's gate and the normalized gated value, and the convolution
--  with the history added to the residual. And an attention layer's
--  lightning indexer (section 4.4): its raw key a position and the pooled
--  key of each pool the batch completes kept in the state room; and where
--  a position sees more pools than it picks, its queries normalized and
--  turned, each pool scored, the best picked, and the attention over the
--  picked pools' members and its own unfinished pool.
--
--  Thirty-four steps a linear layer, thirty-nine with the hash embedding,
--  thirty-nine an attention layer, of the forty a sequence holds; an
--  attention layer that selects is two sequences, the first half carried
--  out to the second.
separate (Model_Runner.Backend.Device)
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
   Carry_Out  : Boolean := False)
is
   Streamed : constant Natural := Block.Streams * Block.Width;
   Wide     : constant Model_Runner.Numerics.Element_Count :=
     Model_Runner.Numerics.Element_Count (Streamed);
   Linear   : constant Boolean := T.Is_Present (Block.Linear_Out);
   Shrink   : constant Model_Runner.Numerics.Real :=
     Model_Runner.Numerics."/" (1.0, Model_Runner.Numerics.Real (Natural'Max (1, Block.Streams)));
   Down_Rows : constant Natural := Natural (Block.Attention_Down.Rows);

   Steps     : Products.Sequence;
   Added     : Boolean := True;
   Cancelled : Boolean := False;
   Hashing   : constant Boolean := T.Is_Present (Block.Hash_Key);
   Indexing  : constant Boolean := not Linear and then T.Is_Present (Block.Index_Key);
   Selecting : constant Boolean := Indexing and then Block.Selects;

   function Last return Natural is (Products.Length (Steps));

   function Pack_Of (Gain : T.Real_Array_Access) return System.Address
   is (Gain.all (Gain.all'First)'Address);

   function Span_Of (Gain : T.Real_Array_Access)
     return Model_Runner.Bytes.Byte_Count
   is (Model_Runner.Bytes.Byte_Count (Gain.all'Length) * 4);

   --  A product of the step named, or of the residual where nought. Its
   --  matrix streamed as the expert stacks are, copied in for the call
   --  (Device_Layers prefetches the next layer's) rather than kept: the
   --  host's cache holds it for the processor's tokens, and a second,
   --  1.7 GiB of them, held by the device took that much more of the
   --  host's memory -- and its allocation at load had the host's
   --  reclaim give up several gigabytes of the cache besides.
   procedure Project (Weight : T.View; From : Natural) is
      Packing : Products.Weight_Packing;
      Known   : Boolean;
   begin
      if not Added then
         return;
      end if;
      Packing_Of (Weight.Format, Packing, Known);
      if not Known or else Weight.Base = System.Null_Address then
         Added := False;
         return;
      end if;
      Products.Add_Chained_Product
        (Steps, Weight.Base, Weight.Span, Weight.Offset, Packing,
         Natural (Weight.Rows), Natural (Weight.Columns), Added,
         Key => At_Offset (Weight.Base, Weight.Offset), Kept => False,
         From_Step => From, Streamed => True);
   end Project;

   --  A Qwen4 step of the shape given, its pack Gain.
   procedure Step
     (Shape : Products.Qwen4_Shape; Gain : T.Real_Array_Access;
      From : Natural; Activation : Boolean := False; Kept : Boolean := False) is
   begin
      if not Added then
         return;
      end if;
      if Gain = null then
         Added := False;
         return;
      end if;
      Products.Add_Qwen4
        (Steps, Pack_Of (Gain), Span_Of (Gain), Shape,
         Added, From_Step => From, From_Activation => Activation,
         Key => Pack_Of (Gain), Kept => Kept);
   end Step;

   procedure Hyper
     (Mode : Products.Qwen4_Mode; Gain : T.Real_Array_Access;
      From : Natural; Activation : Boolean := False;
      Other : Natural := 0; Inject : Natural := 0; Kept : Boolean := False)
   is
   begin
      Step ((Mode => Mode, Width => Block.Width, Streams => Block.Streams,
             Rank => Block.Rank, Down_Rows => Down_Rows,
             Other_Step => Other, Inject_Step => Inject,
             Scale => Shrink, Epsilon => Block.Epsilon, Gain_At => 0, others => <>),
            Gain, From, Activation, Kept);
   end Hyper;

   --  The indexer's shape: its width and heads, the pool, the table.
   function Index_Shape (Mode : Products.Qwen4_Mode) return Products.Qwen4_Shape
   is ((Mode => Mode, Width => Block.Index_Width, Streams => Block.Streams,
        Epsilon => Block.Epsilon, Position => Position,
        Index_At => Block.Index_At, Pools_At => Block.Pools_At,
        Turn_At => Block.Turn_At, Turn_Base => Block.Turn_Base, Pairs => Block.Pairs,
        Pool => Block.Pool, Halve => Block.Halve, Heads => Block.Index_Heads,
        Top => Block.Top, Visible => Block.Visible,
        Scale => Model_Runner.Numerics.Real
                   (Model_Runner.Numerics."/"
                      (1.0, Model_Runner.Numerics.Sqrt
                              (Model_Runner.Numerics.Wide_Real (Natural'Max (1, Block.Index_Width))))),
        others => <>));

   --  The hash embedding's shape.
   function Hash_Shape (Mode : Products.Qwen4_Mode) return Products.Qwen4_Shape
   is ((Mode => Mode, Width => Block.Width, Streams => Block.Streams,
        Epsilon => Block.Epsilon, Index_At => Block.Hash_Rows_At,
        Gates_At => Block.Hash_Gates_At, History_At => Block.History_At,
        History_Into => Block.History_Into, Kept_Rows => Block.Kept_Rows,
        Dilation => Block.Dilation, Taps => Block.Hash_Taps,
        others => <>));

   --  The mixer: the residual (the activation, or the step named)
   --  normalized, down, lowered, up and averaged. Normed and Down are the
   --  steps the average and the combine read.
   procedure Mix_In
     (Gain : T.Real_Array_Access; Down, Up : T.View; From : Natural;
      Activation : Boolean; Normed, Downed : out Natural) is
   begin
      Hyper (Products.Stream_Norm, Gain, From, Activation => Activation);
      Normed := Last;
      Project (Down, Normed);
      Downed := Last;
      Hyper (Products.Lower, Gain, Downed);
      Project (Up, Last);
      Hyper (Products.Average, Gain, Last, Other => Normed);
   end Mix_In;

   S_Normed, S_Down, S_Mixed, S_Answer, S_Join : Natural := 0;
   S_Feed_Normed, S_Feed_Down, S_Feed_Mixed : Natural := 0;
   S_Route, S_Downs, S_Mix, S_Shared : Natural := 0;

   --  The residual the layer starts from: the activation, or the hash
   --  embedding's answer.
   S_Residual : Natural := 0;

   --  Whether the second half reads the first's answer as its activation,
   --  carried in, having been a sequence of its own.
   Split : Boolean := False;
begin
   Ok := False;
   --  Refused whole where a test asks (Set_Whole_Layers), as Whole_Layer is.
   if not Whole_Allowed then
      return;
   end if;

   if not Runs_Qwen4
     or else Block.Width = 0 or else Block.Streams = 0 or else Count = 0
     or else Block.Attention_Norm = null or else Block.Feed_Norm = null
     or else Natural (Block.Attention_Norm.all'Length) /= Streamed
     or else Natural (Block.Feed_Norm.all'Length) /= Streamed
     or else Residual'Length < Count * Wide
     or else (not Carry_Out and then Into'Length < Count * Wide)
     or else Down_Rows /= Block.Rank + Block.Streams
     or else Natural (Block.Feed_Down.Rows) /= Down_Rows
     or else Block.Used = 0 or else Block.Used > Products.Max_Route
     or else (Linear and then (Block.Conv = null or else Block.Numbers = null))
     or else (not Linear and then (Block.Query_Norm = null or else Block.Key_Norm = null
                                   or else Turns'Length = 0))
     or else (Indexing and then (Block.Index_Key_Norm = null or else Block.Pool = 0
                                 or else Natural (Block.Index_Key.Rows) /= Block.Index_Width))
     or else (Selecting and then (Block.Index_Query_Norm = null or else not Runs_Qwen4_Select
                                  or else Block.Index_Heads > 4 or else Block.Index_Width mod 4 /= 0
                                  or else Block.Index_Heads * Block.Index_Width > 512
                                  or else Natural (Block.Index_Query.Rows) /= Block.Index_Heads * Block.Index_Width))
     or else (Hashing and then (Block.Hash_Pack = null or else Natural (Count) < Block.Kept_Rows
                                or else Natural (Block.Hash_Key.Rows) /= Streamed
                                or else Natural (Block.Hash_Value.Rows) /= Block.Width))
   then
      return;
   end if;

   Products.Open_Sequence (Steps);

   --  The hash embedding: the rows loaded, the key and the value, the
   --  gates, the convolution.
   if Hashing then
      Step (Hash_Shape (Products.Hash_Load), Block.Hash_Pack, 0, Activation => True);
      declare
         S_Rows : constant Natural := Last;
         S_Key, S_Value : Natural;
         Shape : Products.Qwen4_Shape := Hash_Shape (Products.Hash_Gate);
      begin
         Project (Block.Hash_Key, S_Rows);
         S_Key := Last;
         Project (Block.Hash_Value, S_Rows);
         S_Value := Last;
         Shape.Other_Step := S_Key;
         Shape.Extra_Step := S_Value;
         Step (Shape, Block.Hash_Pack, 0, Activation => True);
         Shape := Hash_Shape (Products.Hash_Conv);
         Shape.Other_Step := Last;
         Shape.Extra_Step := S_Value;
         Step (Shape, Block.Hash_Pack, 0, Activation => True);
         S_Residual := Last;
      end;
   end if;

   --  The first half: the mixer, the block, the combine.
   Mix_In (Block.Attention_Norm, Block.Attention_Down, Block.Attention_Up, S_Residual, S_Residual = 0,
           S_Normed, S_Down);
   S_Mixed := Last;

   if Linear then
      declare
         Shape : Products.Linear_Shape := Block.Linear;
         S_QKV, S_Conv : Natural;
      begin
         Project (Block.Mixed, S_Mixed);
         S_QKV := Last;
         Project (Block.Z, S_Mixed);
         Shape.Z_Step := Last;
         Project (Block.Alpha, S_Mixed);
         Shape.Alpha_Step := Last;
         Project (Block.Beta, S_Mixed);
         Shape.Beta_Step := Last;
         if Added then
            Products.Add_Conv
              (Steps, Pack_Of (Block.Conv), Span_Of (Block.Conv), 0, Shape, Added,
               From_Step => S_QKV, Key => Pack_Of (Block.Conv), Kept => False);
         end if;
         S_Conv := Last;
         Shape.Region_At := Block.Rule_At;
         if Added then
            Products.Add_Rule
              (Steps, Pack_Of (Block.Numbers), Span_Of (Block.Numbers), 0, Shape, Added,
               From_Step => S_Conv, Key => Pack_Of (Block.Numbers), Kept => False);
         end if;
         Project (Block.Linear_Out, Last);
         S_Answer := Last;
      end;
   else
      declare
         Q_Rows : constant Natural := Block.Heads * Block.Head_Size;
         KV     : constant Natural := Block.KV_Heads * Block.Head_Size;
         At_Turn : constant System.Address := Turns (Turns'First)'Address;
         Turn_Span : constant Model_Runner.Bytes.Byte_Count :=
           Model_Runner.Bytes.Byte_Count (Turns'Length) * 8;
         S_Q, S_K, S_V, S_Queries, S_Gates, S_Turned, S_Attend : Natural;
         S_Picks : Natural := 0;
      begin
         if Natural (Block.Query.Rows) /= 2 * Q_Rows
           or else Natural (Block.Key.Rows) /= KV or else Natural (Block.Value.Rows) /= KV
           or else Block.KV_Width < KV or else Block.KV_Heads = 0
           or else Block.Heads mod Block.KV_Heads /= 0
         then
            return;
         end if;
         Project (Block.Query, S_Mixed);
         S_Q := Last;
         Project (Block.Key, S_Mixed);
         S_K := Last;
         Project (Block.Value, S_Mixed);
         S_V := Last;

         --  The indexer's raw keys and the pools the batch completes;
         --  where a position picks, the queries and the picks.
         if Indexing then
            Project (Block.Index_Key, S_Mixed);
            Step (Index_Shape (Products.Index_Keys), Block.Index_Key_Norm, Last);
         end if;
         if Selecting then
            Project (Block.Index_Query, S_Mixed);
            Step (Index_Shape (Products.Index_Queries), Block.Index_Query_Norm, Last);
            Step (Index_Shape (Products.Index_Scores), Block.Index_Key_Norm, Last);
            Step (Index_Shape (Products.Index_Select), Block.Index_Key_Norm, Last);
            S_Picks := Last;
         end if;

         if Added then
            Products.Add_Pick (Steps, Q_Rows, Block.Head_Size, 0, 2, Added, From_Step => S_Q, Kept => False);
         end if;
         S_Queries := Last;
         if Added then
            Products.Add_Pick (Steps, Q_Rows, Block.Head_Size, 1, 2, Added, From_Step => S_Q, Kept => False);
         end if;
         S_Gates := Last;
         if Added then
            Products.Add_Heads
              (Steps, S_Queries, Block.Heads, Block.Head_Size, Block.Rotary, Products.Split, At_Turn, Turn_Span,
               Block.Epsilon, Added,
               Weight => Pack_Of (Block.Query_Norm), Weight_Span => Span_Of (Block.Query_Norm),
               Key => Pack_Of (Block.Query_Norm), Kept => False);
         end if;
         S_Turned := Last;
         if Added then
            Products.Add_Heads
              (Steps, S_K, Block.KV_Heads, Block.Head_Size, Block.Rotary, Products.Split, At_Turn, Turn_Span,
               Block.Epsilon, Added,
               Weight => Pack_Of (Block.Key_Norm), Weight_Span => Span_Of (Block.Key_Norm),
               Key => Pack_Of (Block.Key_Norm),
               Into_Cache => True,
               At_First =>
                 Block.K_Base + Model_Runner.Numerics.Element_Count (Position)
                                * Model_Runner.Numerics.Element_Count (Block.KV_Width),
               Stride => Block.KV_Width,
               V_Step => S_V,
               V_At_First =>
                 Block.V_Base + Model_Runner.Numerics.Element_Count (Position)
                                * Model_Runner.Numerics.Element_Count (Block.KV_Width),
               V_Stride => Block.KV_Width, Kept => False);
         end if;
         if Selecting then
            declare
               --  A few positions' keys in chunks of 256 or more, at most
               --  sixteen (qwen4.comp mode 8): a workgroup a key head of a
               --  position was four for a token's round, each walking the
               --  two thousand keys its pools hold -- 2.2 ms of a 3.2 ms
               --  attention layer at 8,650 positions.
               Keys : constant Natural := (Block.Top + 1) * Block.Pool;
               Chunks : constant Natural :=
                 (if Block.Scratch_At = 0 or else Count > 4 then 1
                  elsif Sparse_Chunks > 0 then Sparse_Chunks
                  else Natural'Max (1, Natural'Min (16, Keys / 256)));
            begin
               Step ((Mode => Products.Sparse_Attend, Width => Block.Head_Size, Streams => Block.Streams,
                      Position => Position, Pool => Block.Pool, Heads => Block.Heads,
                      Group => Block.Heads / Block.KV_Heads, Top => Block.Top, Extra_Step => S_Picks,
                      K_Base => Natural (Block.K_Base), V_Base => Natural (Block.V_Base),
                      KV_Width => Block.KV_Width, Scale => Block.Scale,
                      Turn_At => (if Chunks > 1 then Block.Scratch_At else 0), Turn_Base => Chunks,
                      others => <>),
                     Block.Index_Key_Norm, S_Turned);
            end;
         elsif Added then
            Products.Add_Attention
              (Steps, Block.Heads, Block.Head_Size, Block.Head_Size, Block.Heads / Block.KV_Heads,
               0, Position, Block.K_Base, Block.V_Base, Block.KV_Width, Block.KV_Width, Block.Scale, 0.0,
               Added, Chained => True, From_Step => S_Turned, Kept => False);
         end if;
         S_Attend := Last;
         if Added then
            Products.Add_Combination (Steps, 6, Added, Kept => False, From_Step => S_Gates, Other_Step => S_Attend);
         end if;
         Project (Block.Attention_Out, Last);
         S_Answer := Last;
      end;
   end if;

   Hyper (Products.Combine, Block.Attention_Norm, S_Residual, Activation => S_Residual = 0, Other => S_Answer,
          Inject => S_Down);
   S_Join := Last;

   --  A first half too long to share a sequence with the second runs
   --  alone and leaves its answer on the device.
   if Selecting then
      if not Added then
         return;
      end if;
      declare
         Nothing : Model_Runner.Tensors.Real_Array (1 .. 0);
      begin
         Products.Run
           (Engine, Steps, Residual (Residual'First .. Residual'First + Count * Wide - 1), Positive (Count),
            Nothing, Ok, Cancelled, Cancel, Carry_In, True);
      end;
      if Ok and then not Cancelled then
         Note_Timeline (Steps, Positive (Count));
      end if;
      if Cancelled or else not Ok then
         Ok := False;
         return;
      end if;
      Ok := False;
      Products.Open_Sequence (Steps);
      S_Join := 0;
      Split := True;
   end if;

   --  The second half: the mixer, the mixture and the shared expert, the
   --  combine.
   Mix_In (Block.Feed_Norm, Block.Feed_Down, Block.Feed_Up, S_Join, Split, S_Feed_Normed, S_Feed_Down);
   S_Feed_Mixed := Last;

   declare
      Pair : constant Stack_Pair := Pair_Of (Block.Gate_Stack, Block.Up_Stack);
      Gate_P, Up_P, Down_P : Products.Weight_Packing;
      Known_G, Known_U, Known_D : Boolean;
      S_Router : Natural;
   begin
      Packing_Of (Block.Gate_Stack.Format, Gate_P, Known_G);
      Packing_Of (Block.Up_Stack.Format, Up_P, Known_U);
      Packing_Of (Block.Down_Stack.Format, Down_P, Known_D);
      if not (Known_G and then Known_U and then Known_D)
        or else Natural (Block.Router.Rows) /= Block.Experts
        or else Block.Shared_Router = null
        or else Natural (Block.Shared_Router.all'Length) /= Block.Width
      then
         return;
      end if;

      Project (Block.Router, S_Feed_Mixed);
      S_Router := Last;
      if Added then
         Products.Add_Route (Steps, Block.Experts, Block.Used, Added, From_Step => S_Router, Kept => False);
      end if;
      S_Route := Last;
      if Count = 1 then
         --  A token's few experts gathered straight from the routing, as a
         --  token's mixture is everywhere else (Add_Gathered_Product): no
         --  inversion, which cost a token 60 us a layer, and the gather
         --  kernels a token's walk is tuned for.
         if Added then
            Products.Add_Gathered_Product
              (Steps, Block.Gate_Stack.Base, Block.Gate_Stack.Span,
               (if Pair.Paired then Pair.Start else Block.Gate_Stack.Offset), Gate_P,
               (if Pair.Paired then Pair.Rows else Natural (Block.Gate_Stack.Rows)),
               Block.Feed, Block.Width, [others => 0], Block.Used, Added,
               Key =>
                 (if Pair.Paired then Pair.Key
                  else At_Offset (Block.Gate_Stack.Base, Block.Gate_Stack.Offset)),
               Kept => False, Chained => True, From_Step => S_Feed_Mixed, Routed => S_Route,
               Region_At => Pair.Pad);
         end if;
         if Added then
            Products.Add_Gathered_Product
              (Steps, (if Pair.Paired then Block.Gate_Stack.Base else Block.Up_Stack.Base), Block.Up_Stack.Span,
               (if Pair.Paired then Pair.Start else Block.Up_Stack.Offset), Up_P,
               (if Pair.Paired then Pair.Rows else Natural (Block.Up_Stack.Rows)),
               Block.Feed, Block.Width, [others => 0], Block.Used, Added,
               Key =>
                 (if Pair.Paired then Pair.Key
                  else At_Offset (Block.Up_Stack.Base, Block.Up_Stack.Offset)),
               Kept => False, Chained => True, From_Step => S_Feed_Mixed, Routed => S_Route,
               Region_At => (if Pair.Paired then Pair.Pad + Natural (Pair.Pair_At) else 0));
         end if;
         if Added then
            Products.Add_Combination (Steps, 0, Added, Kept => False, From_Step => Last - 1, Other_Step => Last);
         end if;
         if Added then
            Products.Add_Gathered_Product
              (Steps, Block.Down_Stack.Base, Block.Down_Stack.Span, Block.Down_Stack.Offset, Down_P,
               Natural (Block.Down_Stack.Rows), Block.Width, Block.Feed, [others => 0], Block.Used, Added,
               Key => At_Offset (Block.Down_Stack.Base, Block.Down_Stack.Offset),
               Kept => False, Chained => True, Apart => Block.Feed, Routed => S_Route);
         end if;
      else
         if Added then
            Products.Add_Invert (Steps, Block.Experts, Block.Used, S_Route, Added, Kept => False);
         end if;
         S_Route := Last;
         if Added then
            Products.Add_Listed_Product
              (Steps, Block.Gate_Stack.Base, Block.Gate_Stack.Span,
               (if Pair.Paired then Pair.Start else Block.Gate_Stack.Offset), Gate_P,
               (if Pair.Paired then Pair.Rows else Natural (Block.Gate_Stack.Rows)),
               Block.Feed, Block.Width, Block.Experts, Block.Used, S_Route, Positive (Count), Added,
               Key =>
                 (if Pair.Paired then Pair.Key
                  else At_Offset (Block.Gate_Stack.Base, Block.Gate_Stack.Offset)),
               Kept => False, From_Step => S_Feed_Mixed, Region_At => Pair.Pad);
         end if;
         if Added then
            Products.Add_Listed_Product
              (Steps, (if Pair.Paired then Block.Gate_Stack.Base else Block.Up_Stack.Base), Block.Up_Stack.Span,
               (if Pair.Paired then Pair.Start else Block.Up_Stack.Offset), Up_P,
               (if Pair.Paired then Pair.Rows else Natural (Block.Up_Stack.Rows)),
               Block.Feed, Block.Width, Block.Experts, Block.Used, S_Route, Positive (Count), Added,
               Key =>
                 (if Pair.Paired then Pair.Key
                  else At_Offset (Block.Up_Stack.Base, Block.Up_Stack.Offset)),
               Kept => False, From_Step => S_Feed_Mixed,
               Region_At => (if Pair.Paired then Pair.Pad + Natural (Pair.Pair_At) else 0));
         end if;
         if Added then
            Products.Add_Combination (Steps, 0, Added, Kept => False, From_Step => Last - 1, Other_Step => Last);
         end if;
         if Added then
            Products.Add_Listed_Product
              (Steps, Block.Down_Stack.Base, Block.Down_Stack.Span, Block.Down_Stack.Offset, Down_P,
               Natural (Block.Down_Stack.Rows), Block.Width, Block.Feed,
               Block.Experts, Block.Used, S_Route, Positive (Count), Added,
               Key => At_Offset (Block.Down_Stack.Base, Block.Down_Stack.Offset),
               Kept => False, By_Slot => True);
         end if;
      end if;
      S_Downs := Last;
      if Added then
         Products.Add_Mix (Steps, Block.Width, Block.Used, S_Downs, S_Route, Added, Kept => False);
      end if;
      S_Mix := Last;

      --  The shared expert, scaled by the logistic of its row's product.
      Project (Block.Shared_Gate, S_Feed_Mixed);
      Project (Block.Shared_Up, S_Feed_Mixed);
      if Added then
         Products.Add_Combination (Steps, 0, Added, Kept => False, From_Step => Last - 1, Other_Step => Last);
      end if;
      Project (Block.Shared_Down, Last);
      S_Shared := Last;
      if Added then
         Products.Add_Chained_Product
           (Steps, Pack_Of (Block.Shared_Router), Span_Of (Block.Shared_Router), 0, Products.Values_F32,
            1, Block.Width, Added, Key => Pack_Of (Block.Shared_Router), Kept => False,
            From_Step => S_Feed_Mixed);
      end if;
      if Added then
         Products.Add_Combination (Steps, 7, Added, Kept => False, From_Step => S_Shared, Other_Step => Last);
      end if;
      if Added then
         Products.Add_Join (Steps, Added, From_Step => Last, Residual_Step => S_Mix, Kept => False);
      end if;
      S_Answer := Last;
   end;

   Hyper (Products.Combine, Block.Feed_Norm, S_Join, Activation => Split, Other => S_Answer,
          Inject => S_Feed_Down, Kept => not Carry_Out);

   if not Added then
      return;
   end if;

   declare
      Places : constant Products.Address_List :=
        (if not Carry_Out then [1 => Into (Into'First)'Address]
         else Products.No_Places);
      Nothing : Model_Runner.Tensors.Real_Array (1 .. 0);
      --  A long split may have only the binary32 buffer. Before
      --  selection starts, both batch and token attention must read it.
      --  Keep the change local to this submission, including on refusal.
      Direct : constant Boolean := Indexing and then not Selecting
        and then Cached_Bytes = Cache_Bytes_For (Cached_Elements);
      Exact_Before : constant Boolean := Products.Prefers_Exact_Attention (Engine);
      Halves_Before : constant Boolean := Products.Prefers_Halves (Engine);

      procedure Restore is
      begin
         if Direct then
            Products.Prefer_Exact_Attention (Engine, Exact_Before);
            Products.Prefer_Halves (Engine, Halves_Before);
         end if;
      end Restore;
   begin
      if Direct then
         Products.Prefer_Exact_Attention (Engine, True);
         Products.Prefer_Halves (Engine, False);
      end if;
      Products.Run
        (Engine, Steps, Residual (Residual'First .. Residual'First + Count * Wide - 1), Positive (Count),
         Nothing, Ok, Cancelled, Cancel, Carry_In or else Split, Carry_Out, Kept_Into => Places);
      Restore;
   exception
      when others =>
         Restore;
         raise;
   end;

   if Cancelled then
      Ok := False;
   end if;
   if Ok then
      Note_Timeline (Steps, Positive (Count));
      Note_Layer (Whole => True);
   end if;
end Qwen4_Layer;
