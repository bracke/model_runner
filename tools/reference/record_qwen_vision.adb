with Video_Reference;
with Ada.Unchecked_Deallocation;
with Ada.Containers.Generic_Array_Sort;
with Ada.Numerics.Long_Elementary_Functions;
with Check_Qwen_Image;
with Ada.Command_Line;
with Ada.Directories;
with Ada.Numerics.Elementary_Functions;
with Ada.Streams.Stream_IO;
with Ada.Strings.Fixed;
with Ada.Text_IO;
with Ada.Unchecked_Conversion;
with Interfaces.C;
with Jsonlib.Documents;
with Jsonlib.Errors;
with Jsonlib.Parsers;
with System;

procedure Record_Qwen_Vision is
   use Ada.Command_Line, Ada.Text_IO, Ada.Numerics.Elementary_Functions;
   package IO renames Ada.Streams.Stream_IO;
   package J renames Jsonlib.Documents;
   package C renames Interfaces.C;
   use type System.Address, Interfaces.Unsigned_32, IO.Count;
   Root : constant String := "tests/fixtures/vision-crossing/";
   Mode : constant String := (if Argument_Count >= 3 then Argument (3) else "qwen3vl");
   VL : constant Boolean := Mode = "qwen3vl";
   Check_Video : constant Boolean := Mode in "--check-frames" | "--check-video" and then Argument_Count = 4;
   Video : constant Boolean := Mode = "frames" or Check_Video;
   Source : constant Video_Reference.Input :=
     (if Check_Video then Video_Reference.Open (Argument (4), Mode = "--check-video")
      else Video_Reference.Empty);
   Frames : constant Positive := (if Check_Video then Video_Reference.Count (Source) elsif Video then 5 else 1);
   D : constant Positive := (if VL then 1152 else 768);
   H : constant Positive := (if VL then 72 else 64);
   FF : constant Positive := (if VL then 4304 else 3072);
   Checking : constant Boolean := Mode = "--check-image" and Argument_Count = 4;
   function Read_Image (Path : C.char_array; Error : System.Address) return System.Address
     with Import, Convention => C, External_Name => "gdk_pixbuf_new_from_file";
   function Pixel_Width (Img : System.Address) return Integer
     with Import, Convention => C, External_Name => "gdk_pixbuf_get_width";
   function Pixel_Height (Img : System.Address) return Integer
     with Import, Convention => C, External_Name => "gdk_pixbuf_get_height";
   function Channels (Img : System.Address) return Integer
     with Import, Convention => C, External_Name => "gdk_pixbuf_get_n_channels";
   function Stride (Img : System.Address) return Integer
     with Import, Convention => C, External_Name => "gdk_pixbuf_get_rowstride";
   function Pixels (Img : System.Address) return System.Address
     with Import, Convention => C, External_Name => "gdk_pixbuf_get_pixels";
   procedure Release (Img : System.Address) with Import, Convention => C, External_Name => "g_object_unref";
   function Load_Image (File : String) return System.Address is
      Img : constant System.Address := Read_Image (C.To_C (File), System.Null_Address);
   begin
      if Img = System.Null_Address then
         raise Data_Error with "cannot read " & File;
      end if;
      return Img;
   end Load_Image;
   Picture : constant System.Address :=
     (if Check_Video then Load_Image (Video_Reference.Frame (Source, 0))
      elsif Checking then Load_Image (Argument (4)) else System.Null_Address);
   Src_W : constant Positive := (if Checking or Check_Video then Pixel_Width (Picture) elsif Video then 208 else 256);
   Src_H : constant Positive := (if Checking or Check_Video then Pixel_Height (Picture) elsif Video then 128 else 160);

   function Fit (Side : Positive) return Positive is
      use Ada.Numerics.Long_Elementary_Functions;
      function Rounded (N : Positive) return Natural is
        (Natural (Long_Float'Unbiased_Rounding (Long_Float (N) / 32.0)));
      N : constant Long_Long_Integer := Long_Long_Integer (Rounded (Src_W)) * Long_Long_Integer (Rounded (Src_H));
      Area : constant Long_Float := Long_Float (Src_W) * Long_Float (Src_H);
   begin
      if Video then
         return Video_Reference.Fit (Src_W, Src_H, Side, Frames);
      elsif Float (Src_W) / Float (Src_H) not in 0.005 .. 200.0 then
         raise Data_Error with "invalid aspect ratio";
      elsif N < 64 then
         return Positive (Long_Float'Ceiling (Long_Float (Side) * Sqrt (64.0 / Area)));
      elsif N > 16_384 then
         return Positive (Long_Float'Floor (Long_Float (Side) * Sqrt (16_384.0 / Area)));
      end if;
      return Integer'Max (1, Rounded (Side));
   end Fit;
   Grid_W : constant Positive := Fit (Src_W);
   Grid_H : constant Positive := Fit (Src_H);
   Patches : constant Positive := 4 * Grid_H * Grid_W;
   Rows : constant Positive := Patches / 4;
   Slots : constant Positive := (Frames + 1) / 2;
   Width : constant Positive := (if VL then 4096 else 1024);
   Shard_Name : constant String :=
     (if VL then "model-00004-of-00004.safetensors" else "model.safetensors-00001-of-00001.safetensors");
   type Vector is array (Natural range <>) of aliased Float;
   type Buffer is access Vector;
   function Allocate (Size : Positive) return Buffer is (new Vector (0 .. Size - 1));
   --  Reuse the same CPU buffers across all 27 blocks.
   X, Norm, Context : constant Buffer := Allocate (Patches * D);
   Hidden : constant Buffer := Allocate (Patches * FF);
   QKV : constant Buffer := Allocate (Patches * 3 * D);
   W : constant Buffer := Allocate (4608 * 4608);
   Bias : constant Buffer := Allocate (4608);
   Outputs : constant array (0 .. (if VL then 3 else 0)) of Buffer :=
     [others => Allocate (Slots * Rows * Width)];
   Shard : IO.File_Type;
   Header : J.Document;
   Base : IO.Count;
   function Num (I : Natural) return String is (Ada.Strings.Fixed.Trim (I'Image, Ada.Strings.Left));

   procedure Read_Header is
      use Ada.Streams;
      Length : Interfaces.Unsigned_64;
      Error : Jsonlib.Errors.Error_Info;
   begin
      IO.Open (Shard, IO.In_File, Argument (1) & "/" & Shard_Name);
      Interfaces.Unsigned_64'Read (IO.Stream (Shard), Length);
      if Length not in 1 .. 1_000_000 then
         raise Data_Error with "invalid safetensors header length";
      end if;
      declare
         Bytes : Stream_Element_Array (1 .. Stream_Element_Offset (Length));
         Last : Stream_Element_Offset;
         Text : String (1 .. Positive (Length)) with Import, Address => Bytes'Address;
      begin
         IO.Read (Shard, Bytes, Last);
         if Last /= Bytes'Last then
            raise End_Error;
         end if;
         Jsonlib.Parsers.Parse (Text, Header, Error);
         if Jsonlib.Errors.Failed (Error) then
            raise Data_Error with "invalid safetensors header";
         end if;
         Base := IO.Index (Shard);
      end;
   end Read_Header;

   procedure Load (Key : String; Dest : Buffer; N, K : Positive; Language : Boolean := False) is
      use Ada.Streams;
      function As_Float is new Ada.Unchecked_Conversion (Interfaces.Unsigned_32, Float);
      Item : constant J.Node := J.Member
        (Header, J.Root (Header), (if Language then "model.language_model." else "model.visual.") & Key);
      Kind : constant String := J.As_String (Header, J.Member (Header, Item, "dtype"));
      Offsets : constant J.Node := J.Member (Header, Item, "data_offsets");
      Shape : constant J.Node := J.Member (Header, Item, "shape");
      First : constant IO.Count := IO.Count (J.As_Integer (Header, J.Element (Header, Offsets, 1)));
      Finish : constant IO.Count := IO.Count (J.As_Integer (Header, J.Element (Header, Offsets, 2)));
      Bytes : Stream_Element_Array (1 .. 131_072);
      Last : Stream_Element_Offset;
      Pos : Natural := 0;
      Product : Positive := 1;
   begin
      for I in 1 .. J.Length (Header, Shape) loop
         Product := Product * Positive (J.As_Integer (Header, J.Element (Header, Shape, I)));
      end loop;
      if Language and then Kind = "F32" and then Product = N * K
        and then Finish - First = IO.Count (4 * Product)
      then
         IO.Set_Index (Shard, Base + First);
         Vector'Read (IO.Stream (Shard), Dest.all);
         return;
      end if;
      if Kind /= "BF16"
        or else Product /= N * K or else Finish - First /= IO.Count (2 * Product)
        or else Positive (J.As_Integer (Header, J.Element (Header, Shape, 1))) /= N
      then
         raise Data_Error with "unexpected tensor " & Key;
      end if;
      IO.Set_Index (Shard, Base + First);
      while Pos < Product loop
         declare
            Count : constant Positive := Integer'Min (Product - Pos, Bytes'Length / 2);
         begin
            IO.Read (Shard, Bytes (1 .. Stream_Element_Offset (2 * Count)), Last);
            if Last /= Stream_Element_Offset (2 * Count) then
               raise End_Error with Key;
            end if;
            for I in 0 .. Count - 1 loop
               declare
                  B : constant Stream_Element_Offset := Stream_Element_Offset (2 * I);
               begin
                  Dest (Pos + I) := As_Float
                    (Interfaces.Shift_Left (Interfaces.Unsigned_32 (Bytes (B + 1)), 16)
                     or Interfaces.Shift_Left (Interfaces.Unsigned_32 (Bytes (B + 2)), 24));
               end;
            end loop;
            Pos := Pos + Count;
         end;
      end loop;
   end Load;

   procedure Gemm (Layout, Trans_A, Trans_B, M, N, K : Integer; Alpha : Float;
                   A : System.Address; Lda : Integer; B : System.Address; Ldb : Integer;
                   Beta : Float; Dest : System.Address; Ldc : Integer)
     with Import, Convention => C, External_Name => "cblas_sgemm";
   Row_Major : constant := 101;
   Normal : constant := 111;
   Transpose : constant := 112;

   procedure Linear (Key : String; Src, Dest : Buffer; M, K, N : Positive; Residual : Boolean := False) is
   begin
      Load (Key & ".weight", W, N, K);
      Load (Key & ".bias", Bias, N, 1);
      Gemm (Row_Major, Normal, Transpose, M, N, K, 1.0, Src (0)'Address, K, W (0)'Address, K,
            (if Residual then 1.0 else 0.0), Dest (0)'Address, N);
      for I in 0 .. M - 1 loop
         for J in 0 .. N - 1 loop
            Dest (I * N + J) := Dest (I * N + J) + Bias (J);
         end loop;
      end loop;
   end Linear;

   procedure Normalize (Key : String; N : Positive) is
   begin
      Load (Key & ".weight", W, N, 1);
      Load (Key & ".bias", Bias, N, 1);
      for I in 0 .. Patches * D / N - 1 loop
         declare
            Mean, Var : Long_Float := 0.0;
            Scale : Float;
         begin
            for K in I * N .. I * N + N - 1 loop
               Mean := Mean + Long_Float (X (K));
            end loop;
            Mean := Mean / Long_Float (N);
            for K in I * N .. I * N + N - 1 loop
               Var := Var + (Long_Float (X (K)) - Mean) ** 2;
            end loop;
            Scale := 1.0 / Sqrt (Float (Var / Long_Float (N)) + 1.0E-6);
            for K in 0 .. N - 1 loop
               Norm (I * N + K) := (X (I * N + K) - Float (Mean)) * Scale * W (K) + Bias (K);
            end loop;
         end;
      end loop;
   end Normalize;

   function Y_Pos (I : Natural) return Natural is (I / (4 * Grid_W) * 2 + I / 2 mod 2);
   function X_Pos (I : Natural) return Natural is (I / 4 mod Grid_W * 2 + I mod 2);

   procedure Embed (Slot : Natural) is
      subtype Byte is Interfaces.Unsigned_8;
      type RGB is array (Natural range <>, Natural range <>, Natural range <>) of Byte;
      type RGB_Access is access RGB;
      procedure Free is new Ada.Unchecked_Deallocation (RGB, RGB_Access);
      Raw : RGB_Access := new RGB (0 .. Src_H - 1, 0 .. Src_W - 1, 0 .. 2);
      Temp : RGB_Access := new RGB (0 .. Src_H - 1, 0 .. Grid_W * 32 - 1, 0 .. 2);
      Output : RGB_Access := new RGB (0 .. Grid_H * 32 - 1, 0 .. Grid_W * 32 - 1, 0 .. 2);

      procedure Decode (Img : System.Address) is
         Step : constant Positive := Channels (Img);
         Pitch : constant Positive := Stride (Img);
      begin
         if Pixel_Width (Img) /= Src_W or Pixel_Height (Img) /= Src_H or Step not in 3 .. 4 then
            raise Data_Error with "unexpected image dimensions or format";
         end if;
         declare
            Data : array (0 .. Pitch * (Src_H - 1) + Step * Src_W - 1) of Byte
              with Import, Address => Pixels (Img);
         begin
            for Y in Raw'Range (1) loop
               for X in Raw'Range (2) loop
                  for K in 0 .. 2 loop
                     Raw (Y, X, K) := Data (Y * Pitch + X * Step + K);
                  end loop;
               end loop;
            end loop;
         end;
         Release (Img);
      end Decode;

      --  Separable bicubic interpolation, rounded to bytes after each pass.
      procedure Resize (From : RGB; Into : out RGB; Horizontal : Boolean) is
         Axis : constant Positive := (if Horizontal then 2 else 1);
         Src : constant Positive := (if Axis = 2 then From'Length (2) else From'Length (1));
         Dest : constant Positive := (if Axis = 2 then Into'Length (2) else Into'Length (1));
         Other : constant Positive := (if Axis = 2 then From'Length (1) else From'Length (2));
         Scale : constant Long_Float := Long_Float'Max (1.0, Long_Float (Src) / Long_Float (Dest));
         Unit : constant := 2 ** 22;
      begin
         for I in 0 .. Dest - 1 loop
            declare
               Center : constant Long_Float := (Long_Float (I) + 0.5) * Long_Float (Src) / Long_Float (Dest) - 0.5;
               Left : constant Integer := Integer (Long_Float'Ceiling (Center - 2.0 * Scale));
               Right : constant Integer := Integer (Long_Float'Floor (Center + 2.0 * Scale));
               Coeff : array (Integer'Max (0, Left) .. Integer'Min (Src - 1, Right)) of Long_Float;
               Weight : array (Coeff'Range) of Integer;
               Total : Long_Float := 0.0;
            begin
               for J in Coeff'Range loop
                  declare
                     T : constant Long_Float := abs (Center - Long_Float (J)) / Scale;
                  begin
                     Coeff (J) := (if T <= 1.0 then 1.0 + T * T * (1.5 * T - 2.5)
                                   else -0.5 * (T - 1.0) * (T - 2.0) ** 2);
                     Total := Total + Coeff (J);
                  end;
               end loop;
               for J in Weight'Range loop
                  Weight (J) := Integer (Coeff (J) / Total * Long_Float (Unit));
               end loop;
               for K in 0 .. Other - 1 loop
                  for Channel in 0 .. 2 loop
                     declare
                        Sum : Integer := Unit / 2;
                        V : Byte;
                     begin
                        for J in Weight'Range loop
                           Sum := Sum + Weight (J) * Integer
                             (if Horizontal then From (K, J, Channel) else From (J, K, Channel));
                        end loop;
                        V := Byte (Integer'Max (0, Integer'Min (255, Sum / Unit)));
                        if Horizontal then
                           Into (K, I, Channel) := V;
                        else
                           Into (I, K, Channel) := V;
                        end if;
                     end;
                  end loop;
               end loop;
            end;
         end loop;
      end Resize;
   begin
      for Frame in 0 .. 1 loop
         declare
            Name : constant String :=
              (if Video then "plaza-frames/frame-0" & Num (Integer'Min (4, 2 * Slot + Frame)) & ".png"
               else "plaza.png");
         begin
            if Frame = 0 or else 2 * Slot + Frame < Frames then
               Decode (if Checking or (Check_Video and Slot = 0 and Frame = 0) then Picture
                       elsif Check_Video then Load_Image (Video_Reference.Frame (Source, 2 * Slot + Frame))
                       else Load_Image (Root & Name));
               Resize (Raw.all, Temp.all, True);
               Resize (Temp.all, Output.all, False);
            end if;
            for I in 0 .. Patches - 1 loop
               for Channel in 0 .. 2 loop
                  for J in 0 .. 255 loop
                     Hidden (I * 1536 + Channel * 512 + Frame * 256 + J) :=
                       Float (Output (16 * Y_Pos (I) + J / 16, 16 * X_Pos (I) + J mod 16, Channel)) / 127.5 - 1.0;
                  end loop;
               end loop;
            end loop;
         end;
      end loop;
      Free (Raw);
      Free (Temp);
      Free (Output);
      Linear ("patch_embed.proj", Hidden, X, Patches, 1536, D);
      Load ("pos_embed.weight", W, 2304, D);
      for I in 0 .. Patches - 1 loop
         declare
            Y : constant Float := Float (Y_Pos (I)) * 47.0 / Float (2 * Grid_H - 1);
            Z : constant Float := Float (X_Pos (I)) * 47.0 / Float (2 * Grid_W - 1);
            A : constant Natural := Natural (Float'Floor (Y));
            B : constant Natural := Natural (Float'Floor (Z));
            V : constant Float := Y - Float (A);
            U : constant Float := Z - Float (B);
            function Interpolate (Row, Col : Natural) return Float is
              (W ((Row * 48 + B) * D + Col) * (1.0 - U)
               + W ((Row * 48 + Integer'Min (47, B + 1)) * D + Col) * U);
         begin
            for J in 0 .. D - 1 loop
               X (I * D + J) := X (I * D + J) + (1.0 - V) * Interpolate (A, J)
                 + V * Interpolate (Integer'Min (47, A + 1), J);
            end loop;
         end;
      end loop;
   end Embed;

   Batch : constant Positive := Integer'Min (Patches, 256);
   Score : constant Buffer := Allocate (Batch * Patches);
   procedure Attend is
   begin
      for I in 0 .. Patches - 1 loop
         for J in 0 .. H / 2 - 1 loop
            declare
               Pos : constant Natural := (if J < H / 4 then Y_Pos (I) else X_Pos (I));
               Angle : constant Float := Float (Pos) / (10_000.0 ** (Float (J mod (H / 4)) / Float (H / 4)));
               S : constant Float := Sin (Angle);
               T : constant Float := Cos (Angle);
            begin
               for Head in 0 .. 2 * D / H - 1 loop
                  declare
                     K : constant Natural := I * 3 * D + Head * H + J;
                     A : constant Float := QKV (K);
                     B : constant Float := QKV (K + H / 2);
                  begin
                     QKV (K) := A * T - B * S;
                     QKV (K + H / 2) := B * T + A * S;
                  end;
               end loop;
            end;
         end loop;
      end loop;
      for Head in 0 .. D / H - 1 loop
         for Part in 0 .. (Patches - 1) / Batch loop
            declare
               Start : constant Natural := Part * Batch;
               Size : constant Positive := Integer'Min (Patches - Start, Batch);
            begin
               Gemm (Row_Major, Normal, Transpose, Size, Patches, H, 1.0 / Sqrt (Float (H)),
                     QKV (Start * 3 * D + Head * H)'Address, 3 * D, QKV (D + Head * H)'Address, 3 * D,
                     0.0, Score (0)'Address, Patches);
               for I in 0 .. Size - 1 loop
                  declare
                     Values : Vector renames Score (I * Patches .. (I + 1) * Patches - 1);
                     Peak : Float := Float'First;
                     Total : Float := 0.0;
                  begin
                     for V of Values loop
                        Peak := Float'Max (V, Peak);
                     end loop;
                     for V of Values loop
                        V := Exp (V - Peak);
                        Total := Total + V;
                     end loop;
                     for V of Values loop
                        V := V / Total;
                     end loop;
                  end;
               end loop;
               Gemm (Row_Major, Normal, Normal, Size, H, Patches, 1.0, Score (0)'Address, Patches,
                     QKV (2 * D + Head * H)'Address, 3 * D, 0.0, Context (Start * D + Head * H)'Address, D);
            end;
         end loop;
      end loop;
   end Attend;

   procedure Block (Key : String) is
   begin
      Normalize (Key & ".norm1", D);
      Linear (Key & ".attn.qkv", Norm, QKV, Patches, D, 3 * D);
      Attend;
      Linear (Key & ".attn.proj", Context, X, Patches, D, D, True);
      Normalize (Key & ".norm2", D);
      Linear (Key & ".mlp.linear_fc1", Norm, Hidden, Patches, D, FF);
      for V of Hidden.all loop
         V := 0.5 * V * (1.0 + Tanh (0.79788456 * (V + 0.044715 * V ** 3)));
      end loop;
      Linear (Key & ".mlp.linear_fc2", Hidden, X, Patches, FF, D, True);
   end Block;

   procedure Merge (Slot, Pair : Natural) is
      function Erf (V : Float) return Float with Import, Convention => C, External_Name => "erff";
      Key : constant String := (if Slot = 0 then "merger" else "deepstack_merger_list." & Num (Slot - 1));
   begin
      Normalize (Key & ".norm", (if Slot = 0 then D else 4 * D));
      Linear (Key & ".linear_fc1", Norm, Hidden, Rows, 4 * D, 4 * D);
      for I in 0 .. Rows * 4 * D - 1 loop
         Hidden (I) := 0.5 * Hidden (I) * (1.0 + Erf (Hidden (I) / Sqrt (2.0)));
      end loop;
      Linear (Key & ".linear_fc2", Hidden, QKV, Rows, 4 * D, Width);
      Outputs (Slot) (Pair * Rows * Width .. (Pair + 1) * Rows * Width - 1) := QKV (0 .. Rows * Width - 1);
   end Merge;

   procedure Compare_Dump is
      type Norms is array (Positive range <>) of Long_Float;
      procedure Sort is new Ada.Containers.Generic_Array_Sort (Positive, Long_Float, Norms);
      use Ada.Numerics.Long_Elementary_Functions;
      File : File_Type;
      Lengths : Norms (1 .. Slots * Rows);
      Worst, Median : Long_Float := 0.0;
      Min_Cosine : Long_Float := 1.0;
   begin
      Open (File, In_File, Argument (2));
      for I in Lengths'Range loop
         declare
            A, B, Dot, Diff : Long_Float := 0.0;
         begin
            for K in (I - 1) * Width .. I * Width - 1 loop
               declare
                  Ref : constant Long_Float := Long_Float (Outputs (0) (K));
                  Val : constant Long_Float := Long_Float'Value (Get_Line (File));
               begin
                  A := A + Ref ** 2;
                  B := B + Val ** 2;
                  Dot := Dot + Ref * Val;
                  Diff := Diff + (Ref - Val) ** 2;
               end;
            end loop;
            if not A'Valid or not B'Valid or A = 0.0 or B = 0.0 then
               raise Data_Error with "invalid row norm";
            end if;
            Lengths (I) := Sqrt (A);
            Worst := Long_Float'Max (Worst, Sqrt (Diff));
            Min_Cosine := Long_Float'Min (Min_Cosine, Dot / Sqrt (A * B));
         end;
      end loop;
      if not End_Of_File (File) then
         raise Data_Error with "extra dumped values";
      end if;
      Close (File);
      Sort (Lengths);
      Median := (Lengths ((Lengths'Length + 1) / 2) + Lengths (Lengths'Length / 2 + 1)) / 2.0;
      Put_Line ("rows" & Lengths'Length'Image & " min cosine" & Min_Cosine'Image
                & " worst distance / median norm" & Long_Float'Image (Worst / Median));
   end Compare_Dump;

   procedure Save is
      package FIO is new Float_IO (Float);
      Out_File_Handle : File_Type;
      Indices : constant array (1 .. 3) of Natural := [0, Slots * Rows / 2, Slots * Rows - 1];
   begin
      Create (Out_File_Handle, Out_File, Argument (2));
      Put_Line (Out_File_Handle, "# BF16 vision weights, binary32 CPU inference from " & Shard_Name);
      Put_Line (Out_File_Handle, "runtime Ada record_qwen_vision");
      Put_Line (Out_File_Handle, "projector " &
                  (if VL then "mmproj-Qwen3VL-8B-Instruct-F16.gguf" else "qwen3.5-0.8b-mmproj-f16.gguf"));
      if Video then
         Put_Line (Out_File_Handle, "frames plaza-frames");
         Put_Line (Out_File_Handle, "fps 2");
      else
         Put_Line (Out_File_Handle, "picture plaza.png");
      end if;
      Put_Line (Out_File_Handle, "resized " & Num (Grid_W * 32) & " " & Num (Grid_H * 32));
      Put_Line (Out_File_Handle, "grid" & Grid_H'Image & Grid_W'Image);
      if Video then
         Put_Line (Out_File_Handle, "slots" & Slots'Image);
      end if;
      Put_Line (Out_File_Handle, "rows " & Num (Rows * Slots));
      Put_Line (Out_File_Handle, "width " & Num (Width * Outputs'Length));
      Put_Line (Out_File_Handle, "tolerance 0.01");
      for I of Indices loop
         Put (Out_File_Handle, "row" & I'Image);
         for Output of Outputs loop
            for K in I * Width .. (I + 1) * Width - 1 loop
               if not Output (K)'Valid then
                  raise Data_Error with "nonfinite encoder output";
               end if;
               Put (Out_File_Handle, ' ');
               FIO.Put (Out_File_Handle, Output (K), Fore => 1, Aft => 8, Exp => 3);
            end loop;
         end loop;
         New_Line (Out_File_Handle);
      end loop;
      Close (Out_File_Handle);
   end Save;
   procedure Generate_Answer is separate;
begin
   if Check_Video then
      Put_Line ("frames" & Frames'Image & " grid" & Slots'Image & " " & Num (2 * Grid_H) & " " & Num (2 * Grid_W)
                & " fit " & Num (Grid_W * 32) & "x" & Num (Grid_H * 32));
   elsif Checking then
      Check_Qwen_Image (Grid_H, Grid_W);
   elsif Argument_Count not in 2 .. 3 or else Mode not in "qwen3vl" | "qwen35" | "frames"
     or else Ada.Directories.Exists (Argument (2))
   then
      Put_Line (Standard_Error, "usage: record_qwen_vision DIRECTORY NEW.expect [qwen3vl|qwen35|frames]");
      Put_Line (Standard_Error, "       record_qwen_vision DIRECTORY DUMP --check-image PICTURE");
      Put_Line (Standard_Error, "       record_qwen_vision DIRECTORY DUMP --check-frames DIRECTORY_OF_FRAMES");
      Put_Line (Standard_Error, "       record_qwen_vision DIRECTORY DUMP --check-video VIDEO");
      Set_Exit_Status (Failure);
      return;
   end if;
   Read_Header;
   for Pair in 0 .. Slots - 1 loop
      Embed (Pair);
      for I in 0 .. (if VL then 26 else 11) loop
         Block ("blocks." & Num (I));
         if VL and I in 8 | 16 | 24 then
            Merge (I / 8, Pair);
            Put_Line ("Finished block" & I'Image);
         end if;
      end loop;
      Merge (0, Pair);
   end loop;
   if Checking or Check_Video then
      Compare_Dump;
      if Check_Video then
         Generate_Answer;
      end if;
   else
      Save;
   end if;
   IO.Close (Shard);
end Record_Qwen_Vision;
