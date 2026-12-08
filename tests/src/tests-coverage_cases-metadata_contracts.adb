with Fixtures;
with Interfaces;
with Model_Runner.Bytes;
with Model_Runner.Byte_Sources.Memory;
with Model_Runner.GGUF;
with Model_Runner.GGUF.Containers.Reader;
with Model_Runner.Llama;
with Model_Runner.Numerics;

separate (Tests.Coverage_Cases)
procedure Metadata_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package B renames Model_Runner.Bytes;
   package G renames Model_Runner.GGUF;
   package C renames G.Containers;
   package L renames Model_Runner.Llama;
   use type E.Error_Code;
   use type Model_Runner.Numerics.Real;
   Builder : Fixtures.Builder;
   Settings : L.Configuration;

   procedure Base (Arch : String; Fault : String := "") is
      procedure Number (Key : String; Value : Interfaces.Unsigned_32) is
      begin
         if Key /= Fault then
            Fixtures.Add_U32 (Builder, Arch & "." & Key, Value);
         end if;
      end Number;
   begin
      Fixtures.Reset (Builder);
      Fixtures.Add_String (Builder, "general.architecture", Arch);
      Number ("context_length", 32);
      Number ("embedding_length", 8);
      Number ("block_count", 4);
      Number ("feed_forward_length", 12);
      Number ("attention.head_count", 2);
      if Arch in "qwen35" | "qwen35moe" then
         Number ("ssm.state_size", 4);
         Number ("ssm.group_count", 1);
         Number ("ssm.time_step_rank", 1);
         Number ("ssm.conv_kernel", 4);
      elsif Arch = "rwkv6" then
         Number ("wkv.head_size", 4);
         Number ("time_mix_extra_dim", 4);
         Number ("time_decay_extra_dim", 4);
      elsif Arch = "deepseek2" then
         Number ("attention.kv_lora_rank", 4);
      end if;
   end Base;

   function Read_Config return E.Error_Info is
      Image : B.Byte_Array_Access;
      Parsed : C.Container;
      Status : E.Error_Info;
   begin
      Fixtures.Build (Builder, Image);
      declare
         Bytes : aliased constant B.Byte_Array := Image.all;
         Source : Model_Runner.Byte_Sources.Memory.Buffer_Source (Bytes'Access);
      begin
         C.Reader.Parse (Parsed, Source, Status => Status);
         Must (Status, "parse single-field metadata fixture");
         L.Read_Config (Parsed, Settings => Settings, Status => Status);
         C.Close (Parsed);
      end;
      B.Free (Image);
      return Status;
   end Read_Config;

   procedure Wrong (Arch, Key : String; Rope : String := ""; Mixture : Boolean := False) is
      Status : E.Error_Info;
   begin
      Base (Arch, Key);
      if Rope /= "" then
         Fixtures.Add_String (Builder, Arch & ".rope.scaling.type", Rope);
         if Key /= "rope.scaling.factor" then
            Fixtures.Add_F32 (Builder, Arch & ".rope.scaling.factor", 4.0);
         end if;
      end if;
      if Mixture then
         if Key /= "expert_count" then
            Fixtures.Add_U32 (Builder, Arch & ".expert_count", 4);
         end if;
         if Key /= "expert_used_count" then
            Fixtures.Add_U32 (Builder, Arch & ".expert_used_count", 2);
         end if;
      end if;
      if Arch in "gemma2" | "gemma3" | "gemma4" then
         Fixtures.Add_U32 (Builder, Arch & ".attention.sliding_window", 8);
      end if;
      Fixtures.Add_String (Builder, Arch & "." & Key, "not-a-typed-value");
      Status := Read_Config;
      Assert (Status.Code = E.GGUF_Metadata_Type_Mismatch,
              Arch & "." & Key & " did not reject its stated wrong type: "
              & E.Error_Code'Image (Status.Code) & " " & E.Text_Of (Status, "key"));
      Assert (E.Text_Of (Status, "key") = Arch & "." & Key,
              "metadata refusal blamed a different field");
   end Wrong;

   procedure Range_Error (Arch, Key : String; Value : Interfaces.Unsigned_32) is
      Status : E.Error_Info;
   begin
      Base (Arch, Key);
      Fixtures.Add_U32 (Builder, Arch & "." & Key, Value);
      Status := Read_Config;
      Assert (Status.Code = E.GGUF_Metadata_Out_Of_Range,
              Arch & "." & Key & " did not reject its range: " & E.Error_Code'Image (Status.Code));
      Assert (E.Text_Of (Status, "key") = Arch & "." & Key, "range refusal lost the exact key");
   end Range_Error;
begin
   --  These fixtures contain no weights: Read_Config is the supported
   --  inspection API, so no tensor loader or model execution certifies it.
   for Arch of F.Name_Lists.Vector'
     (["llama", "falcon", "gptneox", "mamba", "mamba2", "rwkv6", "granite",
       "command-r", "mpt", "qwen35", "qwen35moe", "lfm3", "gemma3", "gemma4", "deepseek2"])
   loop
      Base (Arch);
      Must (Read_Config, "read absent optional metadata for " & Arch);
      Assert (Settings.Embedding = 8 and then Settings.Context_Length = 32,
              "an absent option changed independently stated dimensions");
   end loop;

   for Key of F.Name_Lists.Vector'
     (["pooling_type", "rope.scaling.factor", "rope.scale_linear",
       "rope.scaling.original_context_length", "rope.scaling.attn_factor",
       "nextn_predict_layers", "attention.causal", "attention.key_length", "attention.value_length"])
   loop
      Wrong ("llama", Key);
   end loop;
   Wrong ("falcon", "attention.layer_norm_epsilon");
   Wrong ("gptneox", "use_parallel_residual");
   Wrong ("llama", "rope.scaling.beta_fast", "yarn");
   Wrong ("llama", "rope.scaling.beta_slow", "yarn");
   Wrong ("llama", "rope.scaling.low_freq_factor", "llama3");
   Wrong ("llama", "rope.scaling.high_freq_factor", "llama3");
   Wrong ("deepseek2", "rope.scaling.yarn_log_multiplier", "yarn");
   Wrong ("qwen35", "full_attention_interval");
   Wrong ("qwen35moe", "expert_shared_feed_forward_length", Mixture => True);
   Wrong ("granitemoe", "expert_shared_feed_forward_length", Mixture => True);
   Wrong ("lfm3", "shortconv.l_cache");
   for Arch of F.Name_Lists.Vector'(["mamba", "mamba2"]) loop
      for Key of F.Name_Lists.Vector'
        (["ssm.state_size", "ssm.conv_kernel", "ssm.inner_size", "ssm.time_step_rank"])
      loop
         Wrong (Arch, Key);
      end loop;
   end loop;
   Wrong ("mamba", "ssm.dt_b_c_rms");
   Wrong ("mamba2", "ssm.group_count");
   Wrong ("rwkv6", "rescale_every_n_layers");
   Wrong ("rwkv6", "token_shift_count");
   for Key of F.Name_Lists.Vector'
     (["expert_count", "expert_group_count", "expert_group_used_count",
       "expert_weights_norm", "expert_weights_scale", "expert_shared_count", "expert_feed_forward_length"])
   loop
      Wrong ("deepseek2", Key, Mixture => True);
   end loop;
   Wrong ("gemma3", "rope.freq_base_swa");
   Wrong ("gemma3", "rope.local_freq_base");
   Wrong ("gemma2", "attn_logit_softcapping");
   Wrong ("gemma3", "final_logit_softcapping");
   for Key of F.Name_Lists.Vector'
     (["embedding_scale", "residual_scale", "attention.scale", "logit_scale"])
   loop
      Wrong ("granite", Key);
   end loop;
   Wrong ("command-r", "logit_scale");
   Wrong ("mpt", "attention.max_alibi_bias");
   Wrong ("mpt", "attention.clamp_kqv");
   Wrong ("deepseek2", "attention.key_length_mla");
   Wrong ("deepseek2", "attention.value_length_mla");
   Wrong ("deepseek2", "attention.q_lora_rank");
   Wrong ("deepseek2", "leading_dense_block_count");
   Wrong ("gemma4", "attention.shared_kv_layers");
   for Key of F.Name_Lists.Vector'
     (["attention.key_length_swa", "attention.value_length_swa",
       "rope.dimension_count_swa", "embedding_length_per_layer_input"])
   loop
      Wrong ("gemma4", Key);
   end loop;

   Range_Error ("llama", "pooling_type", 5);
   Range_Error ("llama", "attention.key_length", 0);
   Range_Error ("llama", "attention.value_length", 0);
   Range_Error ("llama", "rope.scaling.original_context_length", 0);
   Range_Error ("mamba2", "ssm.group_count", 0);

   --  A supported third-generation stretch keeps its independently stated
   --  low/high factors instead of treating it as linear scaling.
   Base ("llama");
   Fixtures.Add_String (Builder, "llama.rope.scaling.type", "llama3");
   Fixtures.Add_F32 (Builder, "llama.rope.scaling.factor", 8.0);
   Fixtures.Add_F32 (Builder, "llama.rope.scaling.low_freq_factor", 1.0);
   Fixtures.Add_F32 (Builder, "llama.rope.scaling.high_freq_factor", 4.0);
   Must (Read_Config, "read stated llama3 stretch");
   Assert (Settings.Rope_Llama3 and then Settings.Rope_Llama3_Factor = 8.0
           and then Settings.Rope_Llama3_Low = 1.0 and then Settings.Rope_Llama3_High = 4.0,
           "third-generation rotary factors were lost");

   --  The prediction stack cannot consume all of the trunk it follows.
   Base ("llama");
   Fixtures.Add_U32 (Builder, "llama.nextn_predict_layers", 4);
   Assert (Read_Config.Code = E.Arch_Invalid_Dimensions,
           "prediction blocks consumed the entire trunk");

   Base ("qwen35moe", "feed_forward_length");
   Must (Read_Config, "hybrid mixture may omit a dense feed-forward width");
   Assert (Settings.Feed_Forward = 0, "an absent dense width was invented for a hybrid mixture");

   --  Gemma4's per-layer counts are retained independently even where its
   --  windowed and global layers use different key/value head counts.
   Base ("gemma4");
   Fixtures.Begin_Array (Builder, "gemma4.attention.head_count_kv", G.Value_Int32, 4);
   for Count in 1 .. 4 loop
      Fixtures.Int32_Element (Builder, (if Count mod 2 = 0 then 2 else 1));
   end loop;
   Fixtures.End_Array (Builder);
   Must (Read_Config, "Gemma4 per-layer key/value counts");
   Assert (L.KV_Heads_Of (Settings, 0) = 1 and then L.KV_Heads_Of (Settings, 1) = 2,
           "Gemma4 lost a layer's own key/value count");
   for Bad of F.Name_Lists.Vector'(["0", "3"]) loop
      Base ("granite");
      Fixtures.Begin_Array (Builder, "granite.attention.head_count_kv", G.Value_Int32, 4);
      for Layer in 1 .. 4 loop
         Fixtures.Int32_Element (Builder, (if Layer = 3 then Interfaces.Integer_32'Value (Bad) else 1));
      end loop;
      Fixtures.End_Array (Builder);
      Assert (Read_Config.Code = E.GGUF_Metadata_Out_Of_Range,
              "a per-layer count outside the common head shape was accepted");
   end loop;

   Base ("mamba2");
   Fixtures.Add_U32 (Builder, "mamba2.ssm.inner_size", 17);
   Fixtures.Add_U32 (Builder, "mamba2.ssm.time_step_rank", 3);
   Assert (Read_Config.Code = E.Arch_Invalid_Dimensions, "Mamba2 accepted indivisible inner states");
   Base ("rwkv6", "wkv.head_size");
   Fixtures.Add_U32 (Builder, "rwkv6.wkv.head_size", 3);
   Assert (Read_Config.Code = E.Arch_Invalid_Dimensions, "RWKV accepted a head width not dividing embedding");
   Base ("rwkv6");
   Fixtures.Add_U32 (Builder, "rwkv6.token_shift_count", 3);
   Assert (Read_Config.Code = E.Arch_Unsupported_Feature, "RWKV accepted an unsupported token shift");
   Base ("qwen35", "ssm.group_count");
   Fixtures.Add_U32 (Builder, "qwen35.ssm.group_count", 3);
   Assert (Read_Config.Code = E.Arch_Invalid_Dimensions, "hybrid accepted indivisible value/key head counts");
   Base ("qwen35");
   Fixtures.Add_U32 (Builder, "qwen35.attention.value_length", 3);
   Assert (Read_Config.Code = E.Arch_Invalid_Dimensions, "hybrid accepted unequal attention head/value widths");

   Base ("llama");
   Fixtures.Add_Bool (Builder, "llama.attention.causal", False);
   Fixtures.Add_U32 (Builder, "llama.attention.sliding_window", 8);
   Assert (Read_Config.Code = E.Arch_Unsupported_Feature, "bidirectional attention accepted a causal window");
   for Bad in 1 .. 2 loop
      Base ("gemma3");
      Fixtures.Add_U32 (Builder, "gemma3.attention.sliding_window", 8);
      if Bad = 1 then
         Fixtures.Begin_Array (Builder, "gemma3.attention.sliding_window_pattern", G.Value_Bool, 3);
         for Layer in 1 .. 3 loop
            Fixtures.Bool_Element (Builder, Layer mod 2 = 0);
         end loop;
         Fixtures.End_Array (Builder);
      else
         Fixtures.Add_String (Builder, "gemma3.attention.sliding_window_pattern", "not-a-period");
      end if;
      Assert (E.Is_Error (Read_Config), "malformed window pattern was silently accepted");
   end loop;

   Base ("gemma4");
   Fixtures.Add_U32 (Builder, "gemma4.attention.shared_kv_layers", 3);
   Assert (Read_Config.Code = E.Arch_Invalid_Dimensions, "shared KV layers have no distinct earlier owners");
   Base ("gemma4");
   Fixtures.Add_U32 (Builder, "gemma4.attention.key_length_swa", 8);
   Assert (Read_Config.Code = E.Arch_Invalid_Dimensions, "windowed heads exceeded global cache row width");
   Base ("gemma4");
   Fixtures.Add_U32 (Builder, "gemma4.attention.key_length_swa", 2);
   Fixtures.Add_U32 (Builder, "gemma4.attention.value_length_swa", 2);
   Fixtures.Add_U32 (Builder, "gemma4.rope.dimension_count_swa", 2);
   Fixtures.Add_U32 (Builder, "gemma4.embedding_length_per_layer_input", 2);
   Fixtures.Add_U32 (Builder, "gemma4.attention.shared_kv_layers", 2);
   Must (Read_Config, "bounded Gemma4 local widths and cache sharing");
   Assert (Settings.Shared_KV_From = 2 and then Settings.Layer_Input = 2,
           "Gemma4 local widths and sharing were not retained");

   Base ("deepseek2", "attention.kv_lora_rank");
   Assert (Read_Config.Code = E.GGUF_Missing_Metadata_Key, "latent attention accepted no key/value rank");
   Base ("deepseek2");
   Fixtures.Add_String (Builder, "deepseek2.rope.scaling.type", "yarn");
   Fixtures.Add_F32 (Builder, "deepseek2.rope.scaling.factor", 4.0);
   Fixtures.Add_F32 (Builder, "deepseek2.rope.scaling.yarn_log_multiplier", 0.1);
   Must (Read_Config, "DeepSeek's stated YaRN score compensation");
   Assert (Settings.Score_Gain > 1.0, "DeepSeek's stretched score gain was ignored");
   for Key of F.Name_Lists.Vector'(["attention.value_length", "attention.sliding_window"]) loop
      Base ("mamba");
      Fixtures.Add_U32 (Builder, "mamba." & Key, 4);
      Assert (Read_Config.Code = E.Arch_Unsupported_Feature, "state-space model accepted unused " & Key);
   end loop;
   Base ("mamba");
   Fixtures.Add_Tensor (Builder, "rope_freqs.weight", [1 => 1], G.Type_F32, [1 .. 4 => 0]);
   Assert (Read_Config.Code = E.Arch_Unsupported_Feature, "state-space model accepted unused rotary weights");
end Metadata_Contracts;
