--  A tiny Qwen4 (`qwen4exp`): the trunk's three kinds of layer in four
--  blocks -- the gated delta rule on 0 to 2, gated full attention on 3,
--  the n-gram hash embedding before 1 -- four hyper-connection streams, a
--  mixture of four experts with a shared one, and a prediction block past
--  the trunk that the engine checks and does not run. Its weights are
--  binary32 but for the hash embedding's convolution, which is halves as
--  the published file's is. Sixteen single-letter tokens (and one merge),
--  so llama.cpp reads the same file a letter a token.
separate (Tiny_Model)
procedure Build_Qwen4
     (Result : out Model_Runner.Bytes.Byte_Array_Access; Top_K : Positive := 64; Host_Attention : Boolean := False) is
   Builder : Fixtures.Builder;
   Prefix : constant String := "qwen4exp.";
   Seed : Interfaces.Unsigned_64 := 4_004;
   H : constant := 32;
   Streams : constant := 4;
   Rank : constant := 8;
   Trunk : constant Positive := (if Host_Attention then 8 else 4);
   Hash_Layer : constant Natural := (if Host_Attention then 4 else 1);
   Heads : constant := 4;
   KV_Heads : constant := 2;
   Head : constant := 16;
   State : constant := 8;
   Key_Heads : constant := 2;
   Value_Heads : constant := 4;
   Inner : constant := Value_Heads * State;
   Mix : constant := 2 * Key_Heads * State + Inner;
   Experts : constant := 4;
   Feed : constant := 16;
   Index_Heads : constant := 2;
   Index_Width : constant := 8;
   Hash_Heads : constant := 4;
   Hash_Width : constant := H / Hash_Heads;
   Vocabulary : constant := 16;

   procedure Whole (Key : String; Value : Natural) is
   begin
      Fixtures.Add_U32 (Builder, Prefix & Key, Interfaces.Unsigned_32 (Value));
   end Whole;

   --  A tensor of A by B by C, the first axis A, Scale its largest
   --  magnitude, centred on Centre; halves where Halves says.
   procedure Weight
     (Name : String; A : Natural; B_Dim : Natural := 1; C_Dim : Natural := 1;
      Scale : N.Real := 0.3; Centre : N.Real := 0.0; Halves : Boolean := False)
   is
      Dims : constant Fixtures.Dimension_List :=
        (if C_Dim > 1 then [G.U64 (A), G.U64 (B_Dim), G.U64 (C_Dim)]
         elsif B_Dim > 1 then [G.U64 (A), G.U64 (B_Dim)] else [G.U64 (A)]);
      Count : constant N.Element_Count := N.Element_Count (A) * N.Element_Count (B_Dim) * N.Element_Count (C_Dim);
      Values : N.Real_Array (0 .. Count - 1);
   begin
      Seed := Seed + 7919;
      Values := Fixtures.Sequence (Count, Seed, Scale);
      for Value of Values loop
         Value := Centre + Value;
      end loop;
      if Halves then
         Fixtures.Add_Tensor (Builder, Name, Dims, G.Type_F16, Fixtures.Encode_F16 (Values));
      else
         Fixtures.Add_Tensor (Builder, Name, Dims, G.Type_F32, Fixtures.Encode_F32 (Values));
      end if;
   end Weight;

   procedure Unsigned_Array (Key : String; Values : Fixtures.Dimension_List) is
   begin
      Fixtures.Begin_Array (Builder, Prefix & Key, G.Value_UInt64, Values'Length);
      for Value of Values loop
         Fixtures.UInt64_Element (Builder, Interfaces.Unsigned_64 (Value));
      end loop;
      Fixtures.End_Array (Builder);
   end Unsigned_Array;

   procedure Integer_Array (Key : String; Values : Fixtures.Dimension_List) is
   begin
      Fixtures.Begin_Array (Builder, Prefix & Key, G.Value_Int32, Values'Length);
      for Value of Values loop
         Fixtures.Int32_Element (Builder, Interfaces.Integer_32 (Value));
      end loop;
      Fixtures.End_Array (Builder);
   end Integer_Array;
begin
   Fixtures.Reset (Builder);
   Fixtures.Add_String (Builder, "general.architecture", "qwen4exp");
   Whole ("block_count", Trunk + 1);
   Whole ("nextn_predict_layers", 1);
   Whole ("context_length", (if Host_Attention then 131_072 else 4_096));
   Whole ("embedding_length", H);
   Whole ("attention.head_count", Heads);
   Whole ("attention.head_count_kv", KV_Heads);
   Whole ("attention.key_length", Head);
   Whole ("attention.value_length", Head);
   Whole ("rope.dimension_count", 8);
   Integer_Array ("rope.dimension_sections", [2, 1, 1, 0]);
   Fixtures.Add_F32 (Builder, Prefix & "rope.freq_base", 10_000_000.0);
   Fixtures.Add_F32 (Builder, Prefix & "attention.layer_norm_rms_epsilon", 1.0E-6);
   Whole ("expert_count", Experts);
   Whole ("expert_used_count", 2);
   Whole ("expert_feed_forward_length", Feed);
   Whole ("expert_shared_feed_forward_length", Feed);
   Whole ("ssm.conv_kernel", 4);
   Whole ("ssm.state_size", State);
   Whole ("ssm.group_count", Key_Heads);
   Whole ("ssm.time_step_rank", Value_Heads);
   Whole ("ssm.inner_size", Inner);
   Fixtures.Begin_Array (Builder, Prefix & "attention.recurrent_layers", G.Value_Bool, Trunk + 1);
   for Index in 0 .. Trunk loop
      Fixtures.Bool_Element (Builder, Index < Trunk and then (Index + 1) mod 4 /= 0);
   end loop;
   Fixtures.End_Array (Builder);
   Whole ("full_attention_interval", 4);
   Whole ("hyper_connection.count", Streams);
   Whole ("hyper_connection.low_rank", Rank);
   Whole ("attention.indexer.head_count", Index_Heads);
   Whole ("attention.indexer.key_length", Index_Width);
   Whole ("attention.indexer.top_k", Top_K);
   if Host_Attention then
      Integer_Array ("attention.compress_ratios", [0, 0, 0, 4, 0, 0, 0, 4, 4]);
   else
      Integer_Array ("attention.compress_ratios", [0, 0, 0, 4, 4]);
   end if;
   Integer_Array ("ple.layers", [G.U64 (Hash_Layer)]);
   Whole ("ple.ngram_size", 3);
   Whole ("ple.heads_per_ngram", 2);
   Whole ("ple.conv_kernel", 4);
   Whole ("ple.eos_token_id", 2);
   Whole ("embedding_length_per_layer_input", Hash_Width);
   Unsigned_Array ("ple.layer_multipliers", [23_703_573_157_769, 20_109_073_645_365, 8_052_911_324_071]);
   Unsigned_Array ("ple.head_offsets", [0, 40, 80, 120]);
   Unsigned_Array ("ple.head_vocab_sizes", [37, 31, 29, 23]);

   Fixtures.Add_String (Builder, "tokenizer.ggml.model", "gpt2");
   Fixtures.Add_String (Builder, "tokenizer.ggml.pre", "qwen4");
   Fixtures.Add_U32 (Builder, "tokenizer.ggml.eos_token_id", Interfaces.Unsigned_32 (Vocabulary - 1));
   Fixtures.Add_Bool (Builder, "tokenizer.ggml.add_bos_token", False);
   Fixtures.Begin_Array (Builder, "tokenizer.ggml.tokens", G.Value_String, Vocabulary);
   for Index in 0 .. Vocabulary - 2 loop
      Fixtures.String_Element (Builder, String'(1 => Character'Val (Character'Pos ('a') + Index)));
   end loop;
   Fixtures.String_Element (Builder, "ab");
   Fixtures.End_Array (Builder);
   Fixtures.Begin_Array (Builder, "tokenizer.ggml.token_type", G.Value_Int32, Vocabulary);
   for Index in 0 .. Vocabulary - 1 loop
      Fixtures.Int32_Element (Builder, 1);
   end loop;
   Fixtures.End_Array (Builder);
   Fixtures.Begin_Array (Builder, "tokenizer.ggml.merges", G.Value_String, 1);
   Fixtures.String_Element (Builder, "a b");
   Fixtures.End_Array (Builder);

   Weight ("token_embd.weight", H, Vocabulary, Scale => 1.0);
   Weight ("output.weight", H, Vocabulary, Scale => 0.5);
   Weight ("output_hc_norm.weight", Streams * H, Scale => 0.2, Centre => 1.0);
   Weight ("output_hc_down.weight", Streams * H, Rank, Scale => 0.2);
   Weight ("output_hc_up.weight", Rank, Streams * H, Scale => 0.5);
   Weight ("per_layer_token_embd.weight", Hash_Width, 160, Scale => 1.0);
   for Index in 0 .. Trunk loop
      declare
         Num : constant String := Ada.Strings.Fixed.Trim (Index'Image, Ada.Strings.Both);
         Stem : constant String := "blk." & Num & ".";
         Linear : constant Boolean := Index < Trunk and then (Index + 1) mod 4 /= 0;

         procedure W
           (Name : String; A : Natural; B : Natural := 1; C : Natural := 1;
            Scale : N.Real := 0.3; Centre : N.Real := 0.0; Halves : Boolean := False) is
         begin
            Weight (Stem & Name, A, B, C, Scale, Centre, Halves);
         end W;
      begin
         W ("hc_attn_norm.weight", Streams * H, Scale => 0.2, Centre => 1.0);
         W ("hc_ffn_norm.weight", Streams * H, Scale => 0.2, Centre => 1.0);
         W ("hc_attn_up.weight", Rank, Streams * H, Scale => 0.5);
         W ("hc_ffn_up.weight", Rank, Streams * H, Scale => 0.5);
         W ("hc_attn_down_inject.weight", Streams * H, Rank + Streams, Scale => 0.2);
         W ("hc_ffn_down_inject.weight", Streams * H, Rank + Streams, Scale => 0.2);
         W ("ffn_gate_inp.weight", H, Experts, Scale => 0.5);
         W ("ffn_gate_exps.weight", H, Feed, Experts);
         W ("ffn_up_exps.weight", H, Feed, Experts);
         W ("ffn_down_exps.weight", Feed, H, Experts);
         W ("ffn_gate_inp_shexp.weight", H, Scale => 0.3);
         W ("ffn_gate_shexp.weight", H, Feed);
         W ("ffn_up_shexp.weight", H, Feed);
         W ("ffn_down_shexp.weight", Feed, H);
         if Linear then
            W ("attn_qkv_gate.weight", H, Mix + Inner);
            W ("ssm_beta_alpha.weight", H, 2 * Value_Heads);
            W ("ssm_conv1d.weight", 4, Mix, Scale => 0.5);
            W ("ssm_a", Value_Heads, Scale => 0.4, Centre => -0.6);
            W ("ssm_dt.bias", Value_Heads, Scale => 0.5);
            W ("ssm_norm.weight", State, Scale => 0.2, Centre => 1.0);
            W ("ssm_out.weight", Inner, H);
         else
            W ("attn_q.weight", H, 2 * Heads * Head);
            W ("attn_k.weight", H, KV_Heads * Head);
            W ("attn_v.weight", H, KV_Heads * Head);
            W ("attn_output.weight", Heads * Head, H);
            W ("attn_q_norm.weight", Head, Scale => 0.2, Centre => 1.0);
            W ("attn_k_norm.weight", Head, Scale => 0.2, Centre => 1.0);
            W ("indexer.q_proj.weight", H, Index_Heads * Index_Width);
            W ("indexer.k_proj.weight", H, Index_Width);
            W ("indexer.q_norm.weight", Index_Width, Scale => 0.2, Centre => 1.0);
            W ("indexer.k_norm.weight", Index_Width, Scale => 0.2, Centre => 1.0);
         end if;
         if Index = Hash_Layer then
            W ("ple_key.weight", H, Streams * H);
            W ("ple_value.weight", H, H);
            W ("ple_norm_key.weight", Streams * H, Scale => 0.2, Centre => 1.0);
            W ("ple_norm_query.weight", Streams * H, Scale => 0.2, Centre => 1.0);
            W ("ple_norm_conv.weight", Streams * H, Scale => 0.2, Centre => 1.0);
            W ("ple_conv1d.weight", 4, Streams * H, Scale => 0.5, Halves => True);
         end if;
         if Index = Trunk then
            W ("nextn.eh_proj.weight", 2 * H, H);
            W ("nextn.enorm.weight", H, Scale => 0.2, Centre => 1.0);
            W ("nextn.hnorm.weight", Streams * H, Scale => 0.2, Centre => 1.0);
            W ("nextn.hc_head_norm.weight", Streams * H, Scale => 0.2, Centre => 1.0);
            W ("nextn.hc_head_down.weight", Streams * H, Rank, Scale => 0.2);
            W ("nextn.hc_head_up.weight", Rank, Streams * H, Scale => 0.5);
         end if;
      end;
   end loop;
   Fixtures.Build (Builder, Result);
end Build_Qwen4;
