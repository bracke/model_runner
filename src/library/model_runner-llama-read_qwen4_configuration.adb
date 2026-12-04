--  Qwen4 (`qwen4exp`): every metadata key the forward pass reads, as
--  docs/qwen4exp-forward-spec.md section 0 lists them and llama.cpp's
--  loader (src/models/qwen4exp.cpp:26-173) reads them. The arrays are read
--  as arrays: the recurrent layers as booleans, the compression ratios a
--  layer, and the n-gram hash's multipliers, offsets and sizes as the
--  unsigned 64-bit numbers the file writes.
separate (Model_Runner.Llama)
procedure Read_Qwen4_Configuration
  (Source   : Containers.Container;
   Bounds   : Model_Runner.Limits.Model_Limits;
   Settings : out Configuration;
   Status   : out E.Error_Info)
is
   use type Model_Runner.GGUF.Value_Type;
   Prefix : constant String := "qwen4exp.";
   Number : Long_Long_Integer;
   Float  : Wide_Real;
   Blocks : Natural := 0;
   Count  : Natural := 0;
   File_Context : Natural := 0;
   Rope_Dims : Natural := 0;

   procedure Invalid (Key : String) is
   begin
      Status := E.Make (E.Arch_Invalid_Metadata);
      E.Add_Text (Status, "key", Prefix & Key, E.Param_Identifier);
   end Invalid;

   procedure Whole
     (Key : String; Maximum : Natural; Into : out Natural; Minimum : Natural := 1)
   is
   begin
      Into := 0;
      if E.Is_Error (Status) then
         return;
      end if;
      Containers.Get_Integer
        (Source, Prefix & Key, Long_Long_Integer (Minimum), Long_Long_Integer (Maximum), Number, Status);
      if E.Is_Ok (Status) then
         Into := Natural (Number);
      end if;
   end Whole;

   --  An integer array of Length elements, each in Minimum .. Maximum,
   --  handed one at a time (index from nought) to Take.
   procedure Integers
     (Key : String; Length : Natural; Minimum, Maximum : Long_Long_Integer;
      Take : not null access procedure (Index : Natural; Value : Long_Long_Integer))
   is
      At_Key : constant Natural := Containers.Find (Source, Prefix & Key);
   begin
      if E.Is_Error (Status) then
         return;
      end if;
      if At_Key = 0 or else Containers.Metadata_Kind (Source, At_Key) /= Model_Runner.GGUF.Value_Array
        or else not Model_Runner.GGUF.Is_Integer (Containers.Metadata_Element_Kind (Source, At_Key))
        or else Containers.Metadata_Length (Source, At_Key) /= Length
      then
         Invalid (Key);
         return;
      end if;
      for Index in 1 .. Length loop
         Containers.Get_Integer_Element (Source, Prefix & Key, Index, Number, Status, At_Entry => At_Key);
         if E.Is_Error (Status) then
            return;
         end if;
         if Number < Minimum or else Number > Maximum then
            Invalid (Key);
            return;
         end if;
         Take (Index - 1, Number);
      end loop;
   end Integers;

   procedure Take_Section (Index : Natural; Value : Long_Long_Integer) is
   begin
      case Index is
         when 0 => Settings.Qwen4.Sections.T := Natural (Value);
         when 1 => Settings.Qwen4.Sections.H := Natural (Value);
         when 2 => Settings.Qwen4.Sections.W := Natural (Value);
         when others => Settings.Qwen4.Sections.E := Natural (Value);
      end case;
   end Take_Section;

   procedure Take_Ratio (Index : Natural; Value : Long_Long_Integer) is
   begin
      Settings.Qwen4.Compress (Index) := Natural (Value);
   end Take_Ratio;

   procedure Take_Hash_Layer (Index : Natural; Value : Long_Long_Integer) is
      pragma Unreferenced (Index);
   begin
      Settings.Qwen4.PLE_Layer := Natural (Value);
   end Take_Hash_Layer;

   procedure Take_Multiplier (Index : Natural; Value : Long_Long_Integer) is
   begin
      Settings.Qwen4.PLE_Multipliers (Index) := Interfaces.Unsigned_64 (Value);
   end Take_Multiplier;

   procedure Take_Offset (Index : Natural; Value : Long_Long_Integer) is
   begin
      Settings.Qwen4.PLE_Offsets (Index) := Interfaces.Unsigned_64 (Value);
   end Take_Offset;

   procedure Take_Vocab (Index : Natural; Value : Long_Long_Integer) is
   begin
      Settings.Qwen4.PLE_Vocab (Index) := Interfaces.Unsigned_64 (Value);
   end Take_Vocab;

   Wide_Most : constant Natural := Natural'Min (Bounds.Max_Embedding, Natural'Last / 16) * 16;
begin
   Settings := (Kind => Qwen4_Exp, others => <>);
   Status := E.Success;
   Whole ("block_count", Natural'Min (Bounds.Max_Layers, Max_Block_Count), Blocks);
   Whole ("nextn_predict_layers", 4, Settings.Qwen4.Next_Blocks, 0);
   Whole ("context_length", Natural'Last, File_Context);
   Whole ("embedding_length", Bounds.Max_Embedding, Settings.Embedding);
   Whole ("attention.head_count", Bounds.Max_Heads, Settings.Heads);
   Whole ("attention.head_count_kv", Bounds.Max_Heads, Settings.KV_Heads);
   Whole ("attention.key_length", Bounds.Max_Embedding, Settings.Head_Size);
   Whole ("attention.value_length", Bounds.Max_Embedding, Settings.Value_Size);
   Whole ("rope.dimension_count", Bounds.Max_Embedding, Rope_Dims);
   Whole ("expert_count", Bounds.Max_Experts, Settings.Experts);
   Whole ("expert_used_count", Bounds.Max_Experts, Settings.Experts_Used);
   Whole ("expert_feed_forward_length", Wide_Most, Settings.Expert_Feed);
   Whole ("expert_shared_feed_forward_length", Wide_Most, Settings.Qwen4.Shared_Feed);
   Whole ("ssm.conv_kernel", 64, Settings.Qwen4.Conv_Kernel, 2);
   Whole ("ssm.state_size", Bounds.Max_Embedding, Settings.Qwen4.State_Size);
   Whole ("ssm.group_count", Bounds.Max_Heads, Settings.Qwen4.Key_Heads);
   Whole ("ssm.time_step_rank", Bounds.Max_Heads, Settings.Qwen4.Value_Heads);
   Whole ("ssm.inner_size", Wide_Most, Settings.Qwen4.Inner_Size);
   Whole ("full_attention_interval", Max_Block_Count, Count);
   Whole ("hyper_connection.count", 16, Settings.Qwen4.Streams);
   Whole ("hyper_connection.low_rank", Bounds.Max_Embedding, Settings.Qwen4.Stream_Rank);
   Whole ("attention.indexer.head_count", Bounds.Max_Heads, Settings.Qwen4.Indexer_Heads);
   Whole ("attention.indexer.key_length", Bounds.Max_Embedding, Settings.Qwen4.Indexer_Width);
   Whole ("attention.indexer.top_k", Natural'Last, Settings.Qwen4.Indexer_Top_K);
   Whole ("ple.ngram_size", Qwen4_Multipliers'Length, Settings.Qwen4.PLE_Ngram, 2);
   Whole ("ple.heads_per_ngram", Qwen4_Hash_Most, Settings.Qwen4.PLE_Per_Ngram);
   Whole ("ple.conv_kernel", 64, Settings.Qwen4.PLE_Kernel, 2);
   Whole ("ple.eos_token_id", Bounds.Max_Vocabulary, Settings.Qwen4.PLE_EOS, 0);
   Whole ("embedding_length_per_layer_input", Bounds.Max_Embedding, Settings.Qwen4.PLE_Width);
   if E.Is_Ok (Status) and then Containers.Has (Source, Prefix & "ple.image_token_id") then
      Whole ("ple.image_token_id", Bounds.Max_Vocabulary, Settings.Qwen4.PLE_Image, 0);
   end if;
   if E.Is_Error (Status) then
      return;
   end if;
   Containers.Get_Float (Source, Prefix & "rope.freq_base", 1.0, 1.0E12, Float, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   Settings.Rope_Base := Float;
   Containers.Get_Float (Source, Prefix & "attention.layer_norm_rms_epsilon", 1.0E-20, 1.0, Float, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   Settings.Epsilon := Real (Float);
   --  No attention.scale key is read: llama.cpp's loader leaves it at
   --  nought and scales the scores by one over the root of the head width.
   --  A file that carries one would mean something this does not compute.
   if Containers.Has (Source, Prefix & "attention.scale") then
      Status := E.Make (E.Arch_Unsupported_Feature);
      E.Add_Text (Status, "feature", Prefix & "attention.scale", E.Param_Identifier);
      return;
   end if;

   --  The trunk is the blocks before the prediction ones.
   if Settings.Qwen4.Next_Blocks >= Blocks then
      Invalid ("nextn_predict_layers");
      return;
   end if;
   Settings.Layers := Blocks - Settings.Qwen4.Next_Blocks;

   --  Which blocks are linear: the file's array, a flag a block, and it
   --  must agree with the interval -- a full attention layer every
   --  Count-th, counting from one.
   declare
      At_Key : constant Natural := Containers.Find (Source, Prefix & "attention.recurrent_layers");
      Flag : Boolean;
   begin
      if At_Key = 0 or else Containers.Metadata_Kind (Source, At_Key) /= Model_Runner.GGUF.Value_Array
        or else Containers.Metadata_Element_Kind (Source, At_Key) /= Model_Runner.GGUF.Value_Bool
        or else Containers.Metadata_Length (Source, At_Key) < Settings.Layers
      then
         Invalid ("attention.recurrent_layers");
         return;
      end if;
      for Index in 0 .. Settings.Layers - 1 loop
         Containers.Get_Boolean_Element (Source, Prefix & "attention.recurrent_layers", Index + 1, Flag, Status);
         if E.Is_Error (Status) then
            return;
         end if;
         if Flag /= ((Index + 1) mod Count /= 0) then
            Invalid ("attention.recurrent_layers");
            return;
         end if;
         Settings.Qwen4.Recurrent (Index) := Flag;
         if Flag then
            Settings.Qwen4.Ordinal (Index) := Settings.Qwen4.Linear_Count;
            Settings.Qwen4.Linear_Count := Settings.Qwen4.Linear_Count + 1;
         else
            Settings.Qwen4.Ordinal (Index) := Settings.Qwen4.Full_Count;
            Settings.Qwen4.Full_Count := Settings.Qwen4.Full_Count + 1;
         end if;
      end loop;
   end;

   Integers ("rope.dimension_sections", 4, 0, 1_024, Take_Section'Access);
   Integers ("attention.compress_ratios", Blocks, 0, 1_024, Take_Ratio'Access);
   Integers ("ple.layers", 1, 0, Long_Long_Integer (Blocks - 1), Take_Hash_Layer'Access);
   Integers ("ple.layer_multipliers", Settings.Qwen4.PLE_Ngram, 0, Long_Long_Integer'Last, Take_Multiplier'Access);
   Settings.Qwen4.PLE_Heads := (Settings.Qwen4.PLE_Ngram - 1) * Settings.Qwen4.PLE_Per_Ngram;
   if E.Is_Ok (Status) and then Settings.Qwen4.PLE_Heads > Qwen4_Hash_Most then
      Invalid ("ple.heads_per_ngram");
      return;
   end if;
   Integers ("ple.head_offsets", Settings.Qwen4.PLE_Heads, 0, Long_Long_Integer (Integer'Last),
             Take_Offset'Access);
   Integers ("ple.head_vocab_sizes", Settings.Qwen4.PLE_Heads, 1, Long_Long_Integer (Integer'Last),
             Take_Vocab'Access);
   if E.Is_Error (Status) then
      return;
   end if;

   --  A row the hash picks is an offset and a remainder: inside a 32-bit
   --  row number, as llama.cpp narrows it.
   for Head in 0 .. Settings.Qwen4.PLE_Heads - 1 loop
      if Settings.Qwen4.PLE_Offsets (Head) + Settings.Qwen4.PLE_Vocab (Head)
        > Interfaces.Unsigned_64 (Integer'Last)
      then
         Invalid ("ple.head_offsets");
         return;
      end if;
   end loop;

   --  Only the shapes this evaluator computes: the hash embedding before
   --  one trunk layer, its heads as wide as the embedding between them;
   --  the delta rule's value heads a whole number of its key heads, as
   --  wide; the full attention's queries a whole number of its key-value
   --  heads, as wide as its values, and rotated along a slice of a head.
   Settings.Qwen4.Sections.Interleaved := True;
   if Settings.Qwen4.PLE_Layer >= Settings.Layers
     or else Settings.Qwen4.PLE_Heads * Settings.Qwen4.PLE_Width /= Settings.Embedding
     or else Settings.Qwen4.Value_Heads mod Settings.Qwen4.Key_Heads /= 0
     or else Settings.Qwen4.Value_Heads * Settings.Qwen4.State_Size /= Settings.Qwen4.Inner_Size
     or else Settings.KV_Heads = 0 or else Settings.Heads mod Settings.KV_Heads /= 0
     or else Settings.Head_Size /= Settings.Value_Size
     or else Rope_Dims = 0 or else Rope_Dims > Settings.Head_Size or else Rope_Dims mod 2 /= 0
     or else Settings.Experts_Used = 0 or else Settings.Experts_Used > Settings.Experts
     or else Settings.Qwen4.Streams = 0 or else Settings.Qwen4.Linear_Count + Settings.Qwen4.Full_Count = 0
   then
      Invalid ("dimensions");
      return;
   end if;

   Containers.Get_Array_Length
     (Source, "tokenizer.ggml.tokens", Model_Runner.GGUF.Value_String, Settings.Vocabulary, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   if Settings.Vocabulary = 0 or else Settings.Vocabulary > Bounds.Max_Vocabulary then
      Invalid ("vocabulary");
      return;
   end if;

   --  The block the selective attention pools by: one for every layer
   --  that selects (llama.cpp refuses two), more than one, and a whole
   --  number of them in the selection's budget. That attention is the
   --  dense one this evaluator computes for the first Dense_Reach
   --  positions, so the context is held there.
   for Index in 0 .. Settings.Layers - 1 loop
      if Settings.Qwen4.Compress (Index) > 0 then
         if Settings.Qwen4.Recurrent (Index)
           or else (Settings.Qwen4.Pool > 0 and then Settings.Qwen4.Compress (Index) /= Settings.Qwen4.Pool)
         then
            Invalid ("attention.compress_ratios");
            return;
         end if;
         Settings.Qwen4.Pool := Settings.Qwen4.Compress (Index);
      end if;
   end loop;
   if Settings.Qwen4.Pool = 0 then
      Settings.Qwen4.Dense_Reach := File_Context;
   elsif Settings.Qwen4.Pool = 1 or else Settings.Qwen4.Indexer_Top_K mod Settings.Qwen4.Pool /= 0
     or else Settings.Qwen4.Indexer_Top_K > Natural'Last - Settings.Qwen4.Pool
   then
      Invalid ("attention.indexer.top_k");
      return;
   else
      Settings.Qwen4.Dense_Reach := Settings.Qwen4.Indexer_Top_K + Settings.Qwen4.Pool - 1;
   end if;

   --  What the rest of the engine reads of a model.
   Settings.Context_Length :=
     Natural'Min (Natural'Min (File_Context, Bounds.Max_Context_Length), Settings.Qwen4.Dense_Reach);
   Settings.Pairing := K.Split;
   Settings.Causal := True;
   Settings.Has_Head := True;
   Settings.Rotary := Rope_Dims;
   Settings.Group_Size := Settings.Heads / Settings.KV_Heads;
   Settings.Feed_Forward := Settings.Expert_Feed;
   Settings.Renormalize_Experts := True;
   Settings.Shared_Feed := Settings.Qwen4.Shared_Feed;
   Settings.Expert_Scale := 1.0;

   declare
      Descriptor_Only : Model;
   begin
      Qwen4_Tensors (Descriptor_Only, Source, Settings, Load => False, Status => Status);
   end;
end Read_Qwen4_Configuration;
