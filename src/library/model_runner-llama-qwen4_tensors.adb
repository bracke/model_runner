--  Qwen4's tensors (docs/qwen4exp-forward-spec.md section 0; llama.cpp
--  src/models/qwen4exp.cpp:175-335), every one checked for its shape and
--  every one the file carries accounted for. With Load, the ones the
--  evaluator reads are resolved into the model: the matrices as views, the
--  norms and the small tables decoded once. The prediction blocks past the
--  trunk are checked and not read: the evaluator does not run them yet.
separate (Model_Runner.Llama)
procedure Qwen4_Tensors
  (Item : in out Model; Source : Containers.Container;
   Settings : Configuration; Load : Boolean; Status : out E.Error_Info)
is
   Q : Qwen4_Configuration renames Settings.Qwen4;
   H : constant Natural := Settings.Embedding;
   Streamed : constant Natural := Q.Streams * H;
   Mix : constant Natural := 2 * Q.Key_Heads * Q.State_Size + Q.Inner_Size;
   Seen : array (1 .. Containers.Tensor_Count (Source)) of Boolean := [others => False];

   --  Whether what is checked is also resolved: with Load, for every
   --  tensor but the prediction blocks'.
   Reading : Boolean := Load;

   function Found (Name : String) return Boolean is (Containers.Find_Tensor (Source, Name) /= 0);

   --  Whether the tensor Name holds exactly A by B by C elements, its
   --  first axis A; refused by name where it does not.
   procedure Check (Name : String; A : Natural; B_Dim : Natural := 1; C_Dim : Natural := 1) is
      Index : constant Natural := Containers.Find_Tensor (Source, Name);
      Dims : constant array (1 .. 4) of Natural := [A, B_Dim, C_Dim, 1];
      Rank : Positive;
   begin
      if E.Is_Error (Status) then
         return;
      end if;
      if Index = 0 then
         Status := E.Make (E.Arch_Missing_Tensor);
         E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
         return;
      end if;
      if Seen (Index) or else not Containers.Tensor_Is_Supported (Source, Index) then
         Status := E.Make (E.Arch_Invalid_Tensor_Format);
         E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
         E.Add_Text (Status, "format", Model_Runner.GGUF.Type_Name (Containers.Tensor_Format (Source, Index)));
         return;
      end if;
      --  Trailing axes of one are the same tensor: a vector of 8,192 is
      --  written {8192} by one converter and {2048, 4} read flat by the
      --  other, which Flat below accepts; this compares axis by axis,
      --  with a rank-three {4, 1, 8192} the same as {4, 8192}.
      declare
         type Axes is array (1 .. 4) of Natural;
         Wanted : Axes := [others => 1];
         Had    : Axes := [others => 1];
         W, G   : Natural := 0;
      begin
         Rank := Containers.Tensor_Rank (Source, Index);
         for Axis in 1 .. 4 loop
            if Dims (Axis) /= 1 or else Axis = 1 then
               W := W + 1;
               Wanted (W) := Dims (Axis);
            end if;
         end loop;
         for Axis in 1 .. Natural'Min (Rank, 4) loop
            if Containers.Tensor_Dimension (Source, Index, Axis) /= 1 or else Axis = 1 then
               G := G + 1;
               Had (G) := Natural (Containers.Tensor_Dimension (Source, Index, Axis));
            end if;
         end loop;
         if Wanted /= Had then
            Status := E.Make (E.Arch_Invalid_Tensor_Shape);
            E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
            E.Add_Integer (Status, "columns", Long_Long_Integer (Containers.Tensor_Dimension (Source, Index, 1)));
            E.Add_Integer (Status, "rows", Long_Long_Integer (Containers.Tensor_Elements (Source, Index)));
            E.Add_Integer (Status, "expected_columns", Long_Long_Integer (A));
            E.Add_Integer (Status, "expected_rows", Long_Long_Integer (B_Dim) * Long_Long_Integer (C_Dim));
            return;
         end if;
      end;
      Seen (Index) := True;
   end Check;

   --  A matrix of Rows outputs by Columns inputs, checked, and with Load
   --  resolved into Into.
   procedure Matrix (Name : String; Rows, Columns : Natural; Into : in out T.View) is
   begin
      Check (Name, Columns, Rows);
      if Reading and then E.Is_Ok (Status) then
         Resolve (Item, Source, Name, Element_Count (Rows), Element_Count (Columns), Into, Status);
      end if;
   end Matrix;

   --  A vector of Count elements, however its axes cut it, checked, and
   --  with Load decoded whole into Into.
   procedure Flat (Name : String; Count : Natural; Into : in out T.Real_Array_Access) is
      Index : constant Natural := Containers.Find_Tensor (Source, Name);
      Columns : Natural;
   begin
      if E.Is_Error (Status) then
         return;
      end if;
      if Index = 0 then
         Check (Name, Count);
         return;
      end if;
      Columns := Natural (Containers.Tensor_Dimension (Source, Index, 1));
      if Columns = 0 or else Count mod Columns /= 0 then
         Check (Name, Count);
         return;
      end if;
      Check (Name, Columns, Count / Columns);
      if Reading and then E.Is_Ok (Status) then
         Resolve_Table (Item, Source, Name, Element_Count (Count / Columns), Element_Count (Columns), Into, Status);
      end if;
   end Flat;

   --  A table of Rows rows of Columns, one row a channel, checked, and
   --  with Load decoded whole into Into, row after row.
   procedure Table (Name : String; Rows, Columns : Natural; Into : in out T.Real_Array_Access) is
   begin
      Check (Name, Columns, Rows);
      if Reading and then E.Is_Ok (Status) then
         Resolve_Table (Item, Source, Name, Element_Count (Rows), Element_Count (Columns), Into, Status);
      end if;
   end Table;

   Hash_Rows : Natural := 0;
begin
   Status := E.Success;

   --  The embedding, the head (the embedding again where the file carries
   --  none), the head's mixer, and the hash embedding's table.
   Matrix ("token_embd.weight", Settings.Vocabulary, H, Item.Embeddings);
   if Found ("output.weight") then
      Matrix ("output.weight", Settings.Vocabulary, H, Item.Output);
   elsif Load and then E.Is_Ok (Status) then
      Item.Output := Item.Embeddings;
   end if;
   if Load and then E.Is_Ok (Status) then
      Item.Output.Tiled := True;
   end if;
   Flat ("output_hc_norm.weight", Streamed, Item.Qwen4_Head_Norm);
   Matrix ("output_hc_down.weight", Q.Stream_Rank, Streamed, Item.Qwen4_Head_Down);
   Matrix ("output_hc_up.weight", Streamed, Q.Stream_Rank, Item.Qwen4_Head_Up);
   if E.Is_Error (Status) then
      return;
   end if;

   --  The table is as long as the furthest row the hash reaches, at least.
   declare
      Index : constant Natural := Containers.Find_Tensor (Source, "per_layer_token_embd.weight");
      Reach : Interfaces.Unsigned_64 := 0;
   begin
      if Index /= 0 then
         Hash_Rows := Natural (Interfaces.Unsigned_64'Min
                                 (Containers.Tensor_Elements (Source, Index)
                                  / Interfaces.Unsigned_64'Max (1, Containers.Tensor_Dimension (Source, Index, 1)),
                                  Interfaces.Unsigned_64 (Integer'Last)));
      end if;
      for Head in 0 .. Q.PLE_Heads - 1 loop
         Reach := Interfaces.Unsigned_64'Max (Reach, Q.PLE_Offsets (Head) + Q.PLE_Vocab (Head));
      end loop;
      if Index /= 0 and then Interfaces.Unsigned_64 (Hash_Rows) < Reach then
         Status := E.Make (E.Arch_Invalid_Tensor_Shape);
         E.Add_Text (Status, "tensor", "per_layer_token_embd.weight", E.Param_Identifier);
         E.Add_Integer (Status, "rows", Long_Long_Integer (Hash_Rows));
         E.Add_Integer (Status, "expected_rows", Long_Long_Integer (Reach));
         return;
      end if;
   end;
   Matrix ("per_layer_token_embd.weight", Hash_Rows, Q.PLE_Width, Item.Qwen4_Hash_Table);
   --  Read a row at a time, a few thousand a batch anywhere in eleven
   --  gigabytes: a page apiece rather than the pages around it, which a
   --  mapping reads ahead (a batch's rows read 0.5 GB and took 2.5 s
   --  where the device's copies had pushed the table out of the cache).
   if Load and then E.Is_Ok (Status) and then T.Is_Present (Item.Qwen4_Hash_Table)
     and then Item.Qwen4_Hash_Table.Base /= System.Null_Address
   then
      Model_Runner.Zeroed_Storage.Expect_Scattered
        (System.Storage_Elements."+" (Item.Qwen4_Hash_Table.Base,
                                      System.Storage_Elements.Storage_Offset (Item.Qwen4_Hash_Table.Offset)),
         System.Storage_Elements.Storage_Count (Item.Qwen4_Hash_Table.Length),
         Scattered => True);
   end if;
   if Found ("per_layer_token_embd.scale") then
      declare
         Scale : T.Real_Array_Access;
      begin
         Flat ("per_layer_token_embd.scale", 1, Scale);
         if Scale /= null then
            Item.Qwen4_Hash_Scale := Scale.all (Scale.all'First);
            T.Free (Scale);
         end if;
      end;
   end if;
   if E.Is_Error (Status) then
      return;
   end if;

   if Load then
      Item.Layers := new Layer_Array (0 .. Settings.Layers - 1);
   end if;

   --  The trunk, then the prediction blocks past it, checked alone: the
   --  same block with its own mixers, and the projection that joins the
   --  next token's embedding to the trunk's streams.
   declare
      procedure Block (Index : Natural; Current : in out Layer) is
         Trunk  : constant Boolean := Index < Settings.Layers;
         Linear : constant Boolean := Trunk and then Q.Recurrent (Index);
         W : Qwen4_Weight_Views renames Current.Qwen4_Weights;
         V : Qwen4_Vector_Set renames Current.Qwen4_Vectors;
         Hash : constant Boolean := Trunk and then Index = Q.PLE_Layer;
         Key_Width : constant Natural := Settings.KV_Heads * Settings.Head_Size;
         Wide : constant Natural := Settings.Heads * Settings.Head_Size;

         function Key (Suffix : String) return String is (Layer_Key (Index, Suffix));

         --  A linear layer's tables as the device's steps take them (the
         --  vector roles Qwen4_Device_Taps and Qwen4_Device_Numbers).
         procedure Device_Tables is
            Taps : constant Natural := Q.Conv_Kernel;
            Heads : constant Natural := Q.Value_Heads;
         begin
            T.Allocate (Element_Count (Taps * Mix), V (Qwen4_Device_Taps));
            T.Allocate (Element_Count (2 * Heads + Q.State_Size), V (Qwen4_Device_Numbers));
            if V (Qwen4_Device_Taps) = null or else V (Qwen4_Device_Numbers) = null
              or else V (Qwen4_Conv) = null or else V (Qwen4_Decay) = null
              or else V (Qwen4_Step_Bias) = null or else V (Qwen4_State_Norm) = null
            then
               Status := E.Make (E.Memory_Allocation_Failed);
               return;
            end if;
            declare
               Conv : Real_Array renames V (Qwen4_Conv).all;
               Taps_Of : Real_Array renames V (Qwen4_Device_Taps).all;
               Numbers : Real_Array renames V (Qwen4_Device_Numbers).all;
               Decay : Real_Array renames V (Qwen4_Decay).all;
               Bias : Real_Array renames V (Qwen4_Step_Bias).all;
               Gain : Real_Array renames V (Qwen4_State_Norm).all;
            begin
               for C in 0 .. Mix - 1 loop
                  for Tap in 0 .. Taps - 1 loop
                     Taps_Of (Taps_Of'First + Element_Count (Tap * Mix + C)) :=
                       Conv (Conv'First + Element_Count (C * Taps + Tap));
                  end loop;
               end loop;
               for H_Index in 0 .. Heads - 1 loop
                  Numbers (Numbers'First + Element_Count (H_Index)) := Decay (Decay'First + Element_Count (H_Index));
                  Numbers (Numbers'First + Element_Count (Heads + H_Index)) :=
                    Bias (Bias'First + Element_Count (H_Index));
               end loop;
               for C in 0 .. Q.State_Size - 1 loop
                  Numbers (Numbers'First + Element_Count (2 * Heads + C)) := Gain (Gain'First + Element_Count (C));
               end loop;
            end;
         end Device_Tables;

         --  The hash embedding's pack (the vector role Qwen4_Device_Hash).
         procedure Device_Hash is
            Parts : constant array (0 .. 3) of T.Real_Array_Access :=
              [V (Qwen4_Hash_Key_Norm), V (Qwen4_Hash_Query_Norm), V (Qwen4_Hash_Conv_Norm), V (Qwen4_Hash_Conv)];
            Length : Element_Count := 0;
         begin
            for Part of Parts loop
               if Part = null then
                  Status := E.Make (E.Memory_Allocation_Failed);
                  return;
               end if;
               Length := Length + Part.all'Length;
            end loop;
            T.Allocate (Length, V (Qwen4_Device_Hash));
            if V (Qwen4_Device_Hash) = null then
               Status := E.Make (E.Memory_Allocation_Failed);
               return;
            end if;
            declare
               Pack : Real_Array renames V (Qwen4_Device_Hash).all;
               At_Value : Element_Count := Pack'First;
            begin
               for Part of Parts loop
                  Pack (At_Value .. At_Value + Part.all'Length - 1) := Part.all;
                  At_Value := At_Value + Part.all'Length;
               end loop;
            end;
         end Device_Hash;
      begin
         Reading := Load and then (Trunk or else Index = Settings.Layers);
         Current.Number := Index;

         --  The two mixers' norms and products, the down and the inject
         --  rows as one tensor or as two.
         Flat (Key ("hc_attn_norm.weight"), Streamed, V (Qwen4_Attention_Norm));
         Flat (Key ("hc_ffn_norm.weight"), Streamed, V (Qwen4_Feed_Norm));
         Matrix (Key ("hc_attn_down_inject.weight"), Q.Stream_Rank + Q.Streams, Streamed,
                 W (Qwen4_Attention_Down));
         Matrix (Key ("hc_ffn_down_inject.weight"), Q.Stream_Rank + Q.Streams, Streamed, W (Qwen4_Feed_Down));
         Matrix (Key ("hc_attn_up.weight"), Streamed, Q.Stream_Rank, W (Qwen4_Attention_Up));
         Matrix (Key ("hc_ffn_up.weight"), Streamed, Q.Stream_Rank, W (Qwen4_Feed_Up));

         --  The mixture: router, routed experts (Resolve_Experts reads
         --  them), the shared expert and its gate.
         Check (Key ("ffn_gate_inp.weight"), H, Settings.Experts);
         if Found (Key ("ffn_gate_up_exps.weight")) then
            Check (Key ("ffn_gate_up_exps.weight"), H, 2 * Settings.Expert_Feed, Settings.Experts);
         else
            Check (Key ("ffn_gate_exps.weight"), H, Settings.Expert_Feed, Settings.Experts);
            Check (Key ("ffn_up_exps.weight"), H, Settings.Expert_Feed, Settings.Experts);
         end if;
         Check (Key ("ffn_down_exps.weight"), Settings.Expert_Feed, H, Settings.Experts);
         --  The shared expert where every other mixture keeps it, so that
         --  the engine's mixture (Mixture_Batch) reads it as Qwen3-Next's.
         Flat (Key ("ffn_gate_inp_shexp.weight"), H, Current.Shared_Router);
         Matrix (Key ("ffn_gate_shexp.weight"), Q.Shared_Feed, H, Current.Shared_Gate);
         Matrix (Key ("ffn_up_shexp.weight"), Q.Shared_Feed, H, Current.Shared_Up);
         Matrix (Key ("ffn_down_shexp.weight"), H, Q.Shared_Feed, Current.Shared_Down);

         if Linear then
            Matrix (Key ("attn_qkv_gate.weight"), Mix + Q.Inner_Size, H, W (Qwen4_Mixed));
            Matrix (Key ("ssm_beta_alpha.weight"), 2 * Q.Value_Heads, H, W (Qwen4_Beta_Alpha));
            Table (Key ("ssm_conv1d.weight"), Mix, Q.Conv_Kernel, V (Qwen4_Conv));
            Flat (Key ("ssm_a"), Q.Value_Heads, V (Qwen4_Decay));
            Flat (Key ("ssm_dt.bias"), Q.Value_Heads, V (Qwen4_Step_Bias));
            Flat (Key ("ssm_norm.weight"), Q.State_Size, V (Qwen4_State_Norm));
            Matrix (Key ("ssm_out.weight"), H, Q.Inner_Size, W (Qwen4_Linear_Out));
            if Reading and then E.Is_Ok (Status) then
               Device_Tables;
            end if;
         else
            Matrix (Key ("attn_q.weight"), 2 * Wide, H, W (Qwen4_Query));
            Matrix (Key ("attn_k.weight"), Key_Width, H, W (Qwen4_Key));
            Matrix (Key ("attn_v.weight"), Settings.KV_Heads * Settings.Value_Size, H, W (Qwen4_Value));
            Matrix (Key ("attn_output.weight"), H, Settings.Heads * Settings.Value_Size, W (Qwen4_Attention_Out));
            Flat (Key ("attn_q_norm.weight"), Settings.Head_Size, V (Qwen4_Query_Norm));
            Flat (Key ("attn_k_norm.weight"), Settings.Head_Size, V (Qwen4_Key_Norm));

            --  The lightning indexer, which picks the pools a position
            --  attends to past Dense_Reach: a layer that selects must have
            --  it, and one that does not leaves it checked and unread.
            if (Trunk and then Q.Compress (Index) > 0) or else Found (Key ("indexer.q_proj.weight")) then
               Reading := Reading and then Q.Compress (Index) > 0;
               Matrix (Key ("indexer.q_proj.weight"), Q.Indexer_Heads * Q.Indexer_Width, H, W (Qwen4_Index_Query));
               Matrix (Key ("indexer.k_proj.weight"), Q.Indexer_Width, H, W (Qwen4_Index_Key));
               Flat (Key ("indexer.q_norm.weight"), Q.Indexer_Width, V (Qwen4_Index_Query_Norm));
               Flat (Key ("indexer.k_norm.weight"), Q.Indexer_Width, V (Qwen4_Index_Key_Norm));
               Reading := Load and then (Trunk or else Index = Settings.Layers);
            end if;
         end if;

         if Hash then
            Matrix (Key ("ple_key.weight"), Streamed, Q.PLE_Heads * Q.PLE_Width, W (Qwen4_Hash_Key));
            Matrix (Key ("ple_value.weight"), H, Q.PLE_Heads * Q.PLE_Width, W (Qwen4_Hash_Value));
            Flat (Key ("ple_norm_key.weight"), Streamed, V (Qwen4_Hash_Key_Norm));
            Flat (Key ("ple_norm_query.weight"), Streamed, V (Qwen4_Hash_Query_Norm));
            Flat (Key ("ple_norm_conv.weight"), Streamed, V (Qwen4_Hash_Conv_Norm));
            Table (Key ("ple_conv1d.weight"), Streamed, Q.PLE_Kernel, V (Qwen4_Hash_Conv));
            if Reading and then E.Is_Ok (Status) then
               Device_Hash;
            end if;
         end if;

         --  The prediction block's own: the joining projection, its norms
         --  and its head mixer.
         if not Trunk then
            Matrix (Key ("nextn.eh_proj.weight"), H, 2 * H, W (Qwen4_Next_Projection));
            Flat (Key ("nextn.enorm.weight"), H, V (Qwen4_Next_Embedding_Norm));
            Flat (Key ("nextn.hnorm.weight"), Streamed, V (Qwen4_Next_State_Norm));
            Flat (Key ("nextn.hc_head_norm.weight"), Streamed, V (Qwen4_Next_Head_Norm));
            Matrix (Key ("nextn.hc_head_down.weight"), Q.Stream_Rank, Streamed, W (Qwen4_Next_Head_Down));
            Matrix (Key ("nextn.hc_head_up.weight"), Streamed, Q.Stream_Rank, W (Qwen4_Next_Head_Up));
            if Found (Key ("nextn.shared_head_head.weight")) then
               Check (Key ("nextn.shared_head_head.weight"), H, Settings.Vocabulary);
            end if;
            if Found (Key ("nextn.embed_tokens.weight")) then
               Check (Key ("nextn.embed_tokens.weight"), H, Settings.Vocabulary);
            end if;
         end if;

         if E.Is_Error (Status) then
            return;
         end if;

         if Reading then
            Resolve_Experts (Item, Source, Index, Current, Status);
         end if;

         --  Every product of the model takes llama.cpp's tiled byte
         --  products for a batch where its format has them, as llama.cpp
         --  reads this model: another order of summing, so asked for here
         --  and by no other model.
         if Reading and then E.Is_Ok (Status) then
            for Role in W'Range loop
               W (Role).Tiled := True;
            end loop;
            --  The indexer's BF16 products round their input to BF16 as
            --  well, as llama.cpp's do.
            for Role in Qwen4_Index_Query .. Qwen4_Index_Key loop
               W (Role).Reference_Activations := Model_Runner.GGUF."=" (W (Role).Format, Model_Runner.GGUF.Type_BF16);
            end loop;
            Current.Shared_Gate.Tiled := True;
            Current.Shared_Up.Tiled := True;
            Current.Shared_Down.Tiled := True;
            if Current.Experts /= null then
               for Which of Current.Experts.all loop
                  Which.Gate.Tiled := True;
                  Which.Up.Tiled := True;
                  Which.Down.Tiled := True;
               end loop;
            end if;
         end if;
      end Block;

      Spare : Layer;
   begin
      --  The first prediction block is read, into Next, for drafting
      --  (Draft_Next); any past it only checked.
      if Load and then Q.Next_Blocks > 0 then
         Item.Next := new Layer_Array (0 .. 0);
      end if;
      for Index in 0 .. Settings.Layers + Q.Next_Blocks - 1 loop
         if Load and then Index < Settings.Layers then
            Block (Index, Item.Layers.all (Index));
         elsif Load and then Index = Settings.Layers then
            Block (Index, Item.Next.all (0));
         else
            Block (Index, Spare);
         end if;
         if E.Is_Error (Status) then
            return;
         end if;
      end loop;
   end;

   for Index in Seen'Range loop
      if not Seen (Index) then
         Status := E.Make (E.Arch_Unsupported_Feature);
         E.Add_Text (Status, "feature", "qwen4exp.tensor." & Containers.Tensor_Name (Source, Index));
         return;
      end if;
   end loop;
end Qwen4_Tensors;
