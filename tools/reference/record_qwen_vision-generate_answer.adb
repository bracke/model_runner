with Ada.Strings.UTF_Encoding.Wide_Wide_Strings;
with Ada.Strings.Unbounded;
separate (Record_Qwen_Vision)
procedure Generate_Answer is
   --  Independent single-token Qwen3.5-0.8B reference. All matrices come from
   --  the original checkpoint, including the tied input and output embedding.
   Prompt : constant Video_Reference.Tokens.Vector := Video_Reference.Prompt (Source, Rows);
   Capacity : constant Positive := Positive (Prompt.Length) + 60;
   Vocab : constant := 248_320;
   function Weight (Name : String; N : Positive; K : Positive := 1) return Buffer is
      Result : constant Buffer := Allocate (N * K);
   begin
      Load (Name, Result, N, K, Language => True);
      return Result;
   end Weight;
   Embedding : constant Buffer := Weight ("embed_tokens.weight", Vocab, Width);
   Final_Norm : constant Buffer := Weight ("norm.weight", Width);
   Scores : constant Buffer := Allocate (Vocab);
   type Layer is record
      Before, After, Gate, Up, Down, Out_Matrix : Buffer;
      Query, Key, Value, Q_Norm, K_Norm, Keys, Values : Buffer;
      Mixed, Z, A, B, Bias_DT, Decay, Conv, Scale, History, State : Buffer;
   end record;
   Layers : array (0 .. 23) of Layer;
   Step, Position, Visual_Row : Natural := 0;
   Axes : array (0 .. 2) of Natural;
   State, Input : Vector (0 .. Width - 1);
   Attended : Vector (0 .. 2047);
   Next_Token : Natural := 0;
   Answer : Video_Reference.Tokens.Vector;

   procedure Initialize (L : in out Layer; Index : Natural) is
      Prefix : constant String := "layers." & Num (Index) & ".";
      Full : constant String := Prefix & "self_attn.";
      Lin : constant String := Prefix & "linear_attn.";
   begin
      L.Before := Weight (Prefix & "input_layernorm.weight", Width);
      L.After := Weight (Prefix & "post_attention_layernorm.weight", Width);
      L.Gate := Weight (Prefix & "mlp.gate_proj.weight", 3584, Width);
      L.Up := Weight (Prefix & "mlp.up_proj.weight", 3584, Width);
      L.Down := Weight (Prefix & "mlp.down_proj.weight", Width, 3584);
      if Index mod 4 = 3 then
         L.Query := Weight (Full & "q_proj.weight", 4096, Width);
         L.Key := Weight (Full & "k_proj.weight", 512, Width);
         L.Value := Weight (Full & "v_proj.weight", 512, Width);
         L.Q_Norm := Weight (Full & "q_norm.weight", 256);
         L.K_Norm := Weight (Full & "k_norm.weight", 256);
         L.Out_Matrix := Weight (Full & "o_proj.weight", Width, 2048);
         L.Keys := Allocate (512 * Capacity);
         L.Values := Allocate (512 * Capacity);
      else
         L.Mixed := Weight (Lin & "in_proj_qkv.weight", 6144, Width);
         L.Z := Weight (Lin & "in_proj_z.weight", 2048, Width);
         L.A := Weight (Lin & "in_proj_a.weight", 16, Width);
         L.B := Weight (Lin & "in_proj_b.weight", 16, Width);
         L.Bias_DT := Weight (Lin & "dt_bias", 16);
         L.Decay := Weight (Lin & "A_log", 16);
         L.Conv := Weight (Lin & "conv1d.weight", 6144, 4);
         L.Scale := Weight (Lin & "norm.weight", 128);
         L.Out_Matrix := Weight (Lin & "out_proj.weight", Width, 2048);
         L.History := new Vector'(0 .. 3 * 6144 - 1 => 0.0);
         L.State := new Vector'(0 .. 16 * 128 * 128 - 1 => 0.0);
      end if;
   end Initialize;

   procedure Gemv (Layout, Trans, M, N : Integer; Alpha : Float; Matrix : System.Address;
                   Lda : Integer; Src : System.Address; Inc_X : Integer; Beta : Float;
                   Dest : System.Address; Inc_Y : Integer)
     with Import, Convention => C, External_Name => "cblas_sgemv";
   procedure Project (Matrix : Buffer; Src : Vector; Dest : in out Vector; Add : Boolean := False) is
   begin
      pragma Assert (Matrix'Length = Src'Length * Dest'Length);
      Gemv (Row_Major, Normal, Dest'Length, Src'Length, 1.0, Matrix (0)'Address, Src'Length,
            Src (Src'First)'Address, 1, (if Add then 1.0 else 0.0), Dest (Dest'First)'Address, 1);
   end Project;

   function Sigmoid (V : Float) return Float is
     (if V < -80.0 then 0.0 else 1.0 / (1.0 + Exp (-V)));

   procedure RMS (Data : in out Vector; Weights : Buffer; Offset : Float := 1.0) is
      Sum : Float := 0.0;
   begin
      for V of Data loop
         Sum := Sum + V * V;
      end loop;
      Sum := 1.0 / Sqrt (Sum / Float (Data'Length) + 1.0E-6);
      for I in Data'Range loop
         Data (I) := Data (I) * Sum * (Offset + Weights (I - Data'First));
      end loop;
   end RMS;

   procedure Rotate (Data : in out Vector; Weights : Buffer) is
   begin
      RMS (Data, Weights);
      for I in 0 .. 31 loop
         declare
            Angle : constant Float := Float (Axes (I mod 3)) / (10_000_000.0 ** (Float (I) / 32.0));
            First : constant Natural := Data'First + I;
            A : constant Float := Data (First);
            B : constant Float := Data (First + 32);
         begin
            Data (First) := A * Cos (Angle) - B * Sin (Angle);
            Data (First + 32) := A * Sin (Angle) + B * Cos (Angle);
         end;
      end loop;
   end Rotate;

   procedure Full_Attention (L : Layer) is
      Q : Vector (0 .. 4095);
      Weights : Vector (0 .. Step);
      Base_KV : constant Natural := Step * 512;
   begin
      Project (L.Query, Input, Q);
      Project (L.Key, Input, L.Keys (Base_KV .. Base_KV + 511));
      Project (L.Value, Input, L.Values (Base_KV .. Base_KV + 511));
      for Head in 0 .. 1 loop
         Rotate (L.Keys (Base_KV + Head * 256 .. Base_KV + Head * 256 + 255), L.K_Norm);
      end loop;
      for Head in 0 .. 7 loop
         declare
            Q_Start : constant Natural := Head * 512;
            KV : constant Natural := Head / 4 * 256;
            Peak : Float := Float'First;
            Sum : Float := 0.0;
         begin
            Rotate (Q (Q_Start .. Q_Start + 255), L.Q_Norm);
            for T in Weights'Range loop
               Weights (T) := 0.0;
               for I in 0 .. 255 loop
                  Weights (T) := Weights (T) + Q (Q_Start + I) * L.Keys (512 * T + KV + I);
               end loop;
               Weights (T) := Weights (T) / 16.0;
               Peak := Float'Max (Peak, Weights (T));
            end loop;
            for V of Weights loop
               V := Exp (V - Peak);
               Sum := Sum + V;
            end loop;
            for I in 0 .. 255 loop
               declare
                  V : Float := 0.0;
               begin
                  for T in Weights'Range loop
                     V := V + Weights (T) * L.Values (512 * T + KV + I);
                  end loop;
                  Attended (Head * 256 + I) := V / Sum * Sigmoid (Q (Q_Start + 256 + I));
               end;
            end loop;
         end;
      end loop;
   end Full_Attention;

   procedure Linear_Attention (L : Layer) is
      Mix : Vector (0 .. 6143);
      Z : Vector (0 .. 2047);
      A, B : Vector (0 .. 15);
   begin
      Project (L.Mixed, Input, Mix);
      Project (L.Z, Input, Z);
      Project (L.A, Input, A);
      Project (L.B, Input, B);
      for I in Mix'Range loop
         declare
            V : Float := Mix (I) * L.Conv (I * 4 + 3);
         begin
            for T in 0 .. 2 loop
               V := V + L.History (6144 * T + I) * L.Conv (I * 4 + T);
            end loop;
            L.History (I) := L.History (6144 + I);
            L.History (6144 + I) := L.History (12288 + I);
            L.History (12288 + I) := Mix (I);
            Mix (I) := V * Sigmoid (V);
         end;
      end loop;
      for Head in 0 .. 15 loop
         declare
            Start : constant Natural := Head * 128;
            Q, K, Update : Vector (0 .. 127);
            Q2, K2 : Float := 1.0E-6;
            DT : constant Float := A (Head) + L.Bias_DT (Head);
            Softplus : constant Float := Float'Max (0.0, DT) + Log (1.0 + Exp (-abs DT));
            Decay : constant Float := Exp (-Exp (L.Decay (Head)) * Softplus);
            Beta : constant Float := Sigmoid (B (Head));
         begin
            for I in Q'Range loop
               Q (I) := Mix (Start + I);
               K (I) := Mix (2048 + Start + I);
               Q2 := Q2 + Q (I) ** 2;
               K2 := K2 + K (I) ** 2;
               Update (I) := Mix (4096 + Start + I);
               Attended (Start + I) := 0.0;
            end loop;
            Q2 := 1.0 / Sqrt (128.0 * Q2);
            K2 := 1.0 / Sqrt (K2);
            --  Decay memory, subtract the value predicted by the key, then
            --  add the gated residual outer product before reading the query.
            for I in K'Range loop
               K (I) := K (I) * K2;
               Q (I) := Q (I) * Q2;
               for J in Update'Range loop
                  declare
                     Cell : Float renames L.State ((Start + I) * 128 + J);
                  begin
                     Cell := Cell * Decay;
                     Update (J) := Update (J) - K (I) * Cell;
                  end;
               end loop;
            end loop;
            for I in K'Range loop
               for J in Update'Range loop
                  declare
                     Cell : Float renames L.State ((Start + I) * 128 + J);
                  begin
                     Cell := Cell + K (I) * Beta * Update (J);
                     Attended (Start + J) := Attended (Start + J) + Q (I) * Cell;
                  end;
               end loop;
            end loop;
            RMS (Attended (Start .. Start + 127), L.Scale, Offset => 0.0);
            for I in Start .. Start + 127 loop
               Attended (I) := Attended (I) * Z (I) * Sigmoid (Z (I));
            end loop;
         end;
      end loop;
   end Linear_Attention;

   procedure Forward (Token : Natural; Predict : Boolean) is
      Gate, Up : Vector (0 .. 3583);
   begin
      Axes := [others => Position];
      if Token = 248057 then
         State := Outputs (0) (Visual_Row * Width .. (Visual_Row + 1) * Width - 1);
         Axes (1) := Position + Visual_Row mod Rows / Grid_W;
         Axes (2) := Position + Visual_Row mod Grid_W;
         Visual_Row := Visual_Row + 1;
         if Visual_Row mod Rows = 0 then
            Position := Position + Natural'Max (Grid_H, Grid_W);
         end if;
      else
         State := Embedding (Token * Width .. (Token + 1) * Width - 1);
         Position := Position + 1;
      end if;
      for L of Layers loop
         Input := State;
         RMS (Input, L.Before);
         if L.Query /= null then
            Full_Attention (L);
         else
            Linear_Attention (L);
         end if;
         Project (L.Out_Matrix, Attended, State, Add => True);
         Input := State;
         RMS (Input, L.After);
         Project (L.Up, Input, Up);
         Project (L.Gate, Input, Gate);
         for I in Gate'Range loop
            Gate (I) := Gate (I) * Sigmoid (Gate (I)) * Up (I);
         end loop;
         Project (L.Down, Gate, State, Add => True);
      end loop;
      Step := Step + 1;
      if Predict then
         RMS (State, Final_Norm);
         Project (Embedding, State, Scores.all);
         Next_Token := 0;
         for I in Scores'Range loop
            if not Scores (I)'Valid then
               raise Data_Error with "nonfinite language score";
            end if;
            if Scores (I) > Scores (Next_Token) then
               Next_Token := I;
            end if;
         end loop;
      end if;
   end Forward;

   procedure Print_Answer is
      use Ada.Strings.Unbounded;
      File : IO.File_Type;
      type Text_Access is access String;
      Bytes : Text_Access;
      procedure Free is new Ada.Unchecked_Deallocation (String, Text_Access);
      Doc : J.Document;
      Error : Jsonlib.Errors.Error_Info;
      --  Inverse byte-level BPE alphabet. UTF-8 bytes may span several tokens.
      Alphabet : array (0 .. 323) of Character := [others => ASCII.NUL];
      Extra : Natural := 256;
      Text : Unbounded_String;
   begin
      for I in 0 .. 255 loop
         if I in 33 .. 126 | 161 .. 172 | 174 .. 255 then
            Alphabet (I) := Character'Val (I);
         else
            Alphabet (Extra) := Character'Val (I);
            Extra := Extra + 1;
         end if;
      end loop;
      IO.Open (File, IO.In_File, Argument (1) & "/tokenizer.json");
      if IO.Size (File) > 64 * 1024 * 1024 then
         raise Data_Error with "oversized tokenizer";
      end if;
      Bytes := new String (1 .. Natural (IO.Size (File)));
      String'Read (IO.Stream (File), Bytes.all);
      IO.Close (File);
      Jsonlib.Parsers.Parse (Bytes.all, Doc, Error, (Duplicates => Jsonlib.Parsers.Keep_Duplicates, others => <>));
      Free (Bytes);
      if Jsonlib.Errors.Failed (Error) then
         raise Data_Error with "invalid tokenizer";
      end if;
      declare
         Dict : constant J.Node := J.Member (Doc, J.Member (Doc, J.Root (Doc), "model"), "vocab");
      begin
         for Id of Answer loop
            if Id < 248044 then
               if J.As_Integer (Doc, J.Element (Doc, Dict, Id + 1)) /= Long_Long_Integer (Id) then
                  raise Data_Error with "unexpected Qwen vocabulary order";
               end if;
               for Ch of Ada.Strings.UTF_Encoding.Wide_Wide_Strings.Decode (J.Name (Doc, Dict, Id + 1)) loop
                  Append (Text, Alphabet (Wide_Wide_Character'Pos (Ch)));
               end loop;
            end if;
         end loop;
      end;
      Put_Line ("reference answer " & To_String (Text));
   end Print_Answer;
begin
   for I in Layers'Range loop
      Initialize (Layers (I), I);
   end loop;
   for I in Prompt.First_Index .. Prompt.Last_Index loop
      Forward (Prompt (I), I = Prompt.Last_Index);
   end loop;
   for I in 1 .. 60 loop
      exit when Next_Token in 248044 | 248046;
      Answer.Append (Next_Token);
      exit when I = 60;
      Forward (Next_Token, True);
   end loop;
   Print_Answer;
end Generate_Answer;
