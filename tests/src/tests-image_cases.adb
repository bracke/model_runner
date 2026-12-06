with Model_Runner.Platform;
with Model_Runner.Platform.Device.Products;
with Ada.Directories;
with Ada.Environment_Variables;
with System;
with Ada.Containers.Indefinite_Hashed_Maps;
with Ada.Numerics.Long_Elementary_Functions;
with Ada.Streams.Stream_IO;
with Ada.Strings.Hash;
with Ada.Text_IO;
with Ada.Unchecked_Conversion;
with Interfaces;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded;

with AUnit.Assertions;
with AUnit.Test_Cases;

with Model_Runner.Byte_Sources.Memory;
with Model_Runner.Bytes;
with Model_Runner.Errors;
with Model_Runner.Float_Panels;
with Model_Runner.GGUF;
with Model_Runner.GGUF.Containers.Reader;
with Model_Runner.Llama;
with Model_Runner.Numerics;
with Model_Runner.Philox;
with Model_Runner.PNG_Writer;
with Model_Runner.Images;
with Model_Runner.Qwen_Image;
with Model_Runner.Qwen_Image.Prompts;
with Model_Runner.Qwen_Image.Decoder;
with Model_Runner.Tensors;
with Model_Runner.Backend.CPU;
with Model_Runner.Backend.Device;
with Model_Runner.CLI.Execute;
with Model_Runner.CLI.Options;
with Model_Runner.Localization;
with Model_Runner.Presentation;
with Model_Runner.Tokenizer;
with Model_Runner.Text;
with Model_Runner.Zeroed_Storage.Testing;

with Fixtures;
with Tiny_Model;

package body Tests.Image_Cases is

   use type System.Address;

   use AUnit.Assertions;
   use AUnit.Test_Cases.Registration;

   package B renames Model_Runner.Bytes;
   package E renames Model_Runner.Errors;
   package G renames Model_Runner.GGUF;
   package N renames Model_Runner.Numerics;
   package Q renames Model_Runner.Qwen_Image;

   use type E.Error_Code;
   use type N.Element_Count;
   use type N.Real;

   --  The denoiser written small: two heads of the model's 128 -- what its
   --  rotation's three axes add up to -- a feed-forward of ninety-six, eight
   --  latent channels, a text of thirty-two.
   Width   : constant := 256;
   Head    : constant := 128;
   Feed    : constant := 96;
   Latent  : constant := 8;
   Latent_Channels : constant := Latent;
   Context : constant := 32;

   Path : constant String := "obj/qwen-image-denoiser.gguf";

   type Index_List is array (Positive range <>) of Natural;

   --  Every tensor the last denoiser written holds, by its unprefixed
   --  name, for the reference computation to read.
   package Weight_Maps is new Ada.Containers.Indefinite_Hashed_Maps
     (Key_Type => String, Element_Type => N.Real_Array, Hash => Ada.Strings.Hash, Equivalent_Keys => "=",
      "=" => N."=");
   Written : Weight_Maps.Map;

   --  Write a denoiser of the blocks numbered, every tensor under Prefix,
   --  less the one named Omit, the one named Narrow a column short, and
   --  saying it is Said where that is not empty.
   procedure Write_Denoiser
     (Prefix  : String := "model.diffusion_model.";
      Blocks  : Index_List := [0, 1];
      Omit    : String := "";
      Narrow  : String := "";
      Said    : String := "";
      Eight   : Boolean := False;
      Text_Width   : Positive := Context;
      Latent_Width : Positive := Latent)
   is
      Builder : Fixtures.Builder;
      File    : B.Byte_Array_Access;
      Seed    : Natural := 1;
      use Ada.Streams.Stream_IO;
      Handle  : File_Type;

      procedure Tensor (Name : String; Columns : Natural; Rows : Natural := 1) is
         Wide   : constant Natural := (if Name = Narrow then Columns - 1 else Columns);
         Values : N.Real_Array (0 .. N.Element_Count (Wide * Rows) - 1);
      begin
         if Name = Omit then
            return;
         end if;
         for Index in Values'Range loop
            Seed := (Seed * 1_103 + 12_345) mod 65_521;
            Values (Index) := N.Real (Seed mod 201 - 100) / 1_000.0;
         end loop;
         --  A matrix written in eight bits, where its rows divide into the
         --  format's blocks; and kept as the file holds it, decoded again.
         if Eight and then Rows > 1 and then Wide mod 32 = 0 then
            declare
               Bytes : B.Byte_Array_Access := new B.Byte_Array'(Fixtures.Encode_Q8_0 (Values));
               View  : Model_Runner.Tensors.View;
               Done  : E.Error_Info;
            begin
               Model_Runner.Tensors.Make
                 (G.Type_Q8_0, N.Element_Count (Rows), N.Element_Count (Wide), Bytes, 0, View, Done);
               for Row in 0 .. N.Element_Count (Rows) - 1 loop
                  Model_Runner.Tensors.Dequantize_Row
                    (View, Row, Values (Row * N.Element_Count (Wide) .. (Row + 1) * N.Element_Count (Wide) - 1),
                     Done);
               end loop;
               Fixtures.Add_Tensor
                 (Builder, Prefix & Name, [G.U64 (Wide), G.U64 (Rows)], G.Type_Q8_0, Bytes.all);
               B.Free (Bytes);
            end;
         else
            Fixtures.Add_Tensor
              (Builder, Prefix & Name,
               (if Rows = 1 then [G.U64 (Wide)] else [G.U64 (Wide), G.U64 (Rows)]),
               G.Type_F32, Fixtures.Encode_F32 (Values));
         end if;
         Written.Include (Name, Values);
      end Tensor;
   begin
      Written.Clear;
      Fixtures.Reset (Builder);
      if Said /= "" then
         Fixtures.Add_String (Builder, "general.architecture", Said);
      end if;
      Tensor ("img_in.weight", Latent_Width, Width);
      Tensor ("txt_in.text_norm.weight", Text_Width);
      Tensor ("txt_in.in_layer.weight", Text_Width, Width);
      Tensor ("txt_in.out_layer.weight", Width, Width);
      Tensor ("time_text_embed.timestep_embedder.linear_1.weight", Q.Time_Width, Width);
      Tensor ("time_text_embed.timestep_embedder.linear_2.weight", Width, Width);
      Tensor ("modulation.1.weight", Width, 4 * Width);
      Tensor ("norm_out.linear.weight", Width, Width);
      Tensor ("proj_out.weight", Width, Latent_Width);
      for Number of Blocks loop
         declare
            Lead : constant String :=
              "transformer_blocks." & Ada.Strings.Fixed.Trim (Number'Image, Ada.Strings.Left) & ".";
         begin
            Tensor (Lead & "attn.to_q.weight", Width, Width);
            Tensor (Lead & "attn.to_k.weight", Width, Width);
            Tensor (Lead & "attn.to_v.weight", Width, Width);
            Tensor (Lead & "attn.to_out.0.weight", Width, Width);
            Tensor (Lead & "attn.norm_q.weight", Head);
            Tensor (Lead & "attn.norm_k.weight", Head);
            Tensor (Lead & "img_mlp.gate_up.weight", Width, 2 * Feed);
            Tensor (Lead & "img_mlp.out.weight", Feed, Width);
         end;
      end loop;
      Fixtures.Build (Builder, File);
      Create (Handle, Out_File, Path);
      declare
         Block : Ada.Streams.Stream_Element_Array (1 .. Ada.Streams.Stream_Element_Offset (File.all'Length))
           with Import, Address => File.all'Address;
      begin
         Write (Handle, Block);
      end;
      Close (Handle);
      B.Free (File);
   end Write_Denoiser;

   --  The file states nothing, and what it is is read off its shapes:
   --  under ComfyUI's prefix or none.
   procedure The_Denoiser_Is_Read_Off_Its_Shapes (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Model  : Q.Denoiser;
      Status : E.Error_Info;
   begin
      for Prefixed in Boolean loop
         Write_Denoiser (Prefix => (if Prefixed then "model.diffusion_model." else ""), Blocks => [0, 1, 2]);
         Q.Open (Model, Path, Status);
         Assert (E.Is_Ok (Status), "a denoiser did not open: " & E.Error_Code'Image (Status.Code));
         declare
            Shape : constant Q.Configuration := Q.Config (Model);
         begin
            Assert (Q.Is_Ready (Model) and then Shape.Blocks = 3 and then Shape.Width = Width
                    and then Shape.Head_Size = Head and then Shape.Heads = Width / Head
                    and then Shape.Feed = Feed and then Shape.In_Channels = Latent
                    and then Shape.Out_Channels = Latent and then Shape.Context = Context,
                    "the configuration was not what the shapes say:" & Shape.Blocks'Image & Shape.Width'Image
                    & Shape.Heads'Image & Shape.Head_Size'Image & Shape.Feed'Image & Shape.In_Channels'Image
                    & Shape.Out_Channels'Image & Shape.Context'Image);
         end;
         Q.Close (Model);
         Assert (not Q.Is_Ready (Model), "a closed denoiser still said it was ready");
      end loop;
      --  As the published Turbo file is: saying ComfyUI-GGUF's family name.
      Write_Denoiser (Said => "qwen_image");
      Q.Open (Model, Path, Status);
      Assert (E.Is_Ok (Status), "a denoiser saying qwen_image was refused: " & E.Error_Code'Image (Status.Code));
      Q.Close (Model);
   end The_Denoiser_Is_Read_Off_Its_Shapes;

   --  Shapes that are not this model's are refused, naming what is wrong,
   --  and leave nothing open.
   procedure Other_Shapes_Are_Refused (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);

      procedure Expect (Code : E.Error_Code; What : String) is
         Model  : Q.Denoiser;
         Status : E.Error_Info;
      begin
         Q.Open (Model, Path, Status);
         Assert (Status.Code = Code, What & ": " & E.Error_Code'Image (Status.Code));
         Assert (not Q.Is_Ready (Model), What & ": the denoiser was left open");
      end Expect;
   begin
      Write_Denoiser (Said => "llama");
      Expect (E.Arch_Unsupported, "a file that says it is a text model");
      Write_Denoiser (Said => "qwen_image", Omit => "modulation.1.weight");
      Expect (E.Arch_Unsupported, "a file of the family's other version, without the modulation");
      Write_Denoiser (Omit => "modulation.1.weight");
      Expect (E.Arch_Unsupported, "a file with no modulation");
      Write_Denoiser (Omit => "txt_in.out_layer.weight");
      Expect (E.Arch_Missing_Tensor, "a file missing the text's second linear");
      Write_Denoiser (Omit => "transformer_blocks.1.attn.norm_k.weight");
      Expect (E.Arch_Missing_Tensor, "a block missing its key norm");
      Write_Denoiser (Narrow => "modulation.1.weight");
      Expect (E.Arch_Invalid_Tensor_Shape, "a modulation a column short");
      Write_Denoiser (Narrow => "transformer_blocks.0.img_mlp.gate_up.weight");
      Expect (E.Arch_Invalid_Tensor_Shape, "a fused gate and up a column short");
      Write_Denoiser (Blocks => [0, 2]);
      Expect (E.Arch_Layer_Numbering_Gap, "a block missing below another");
      Write_Denoiser (Blocks => []);
      Expect (E.Arch_Missing_Tensor, "no blocks at all");
      Write_Denoiser (Narrow => "transformer_blocks.0.attn.norm_q.weight");
      Expect (E.Arch_Invalid_Dimensions, "a head of another width than the rotation turns");
   end Other_Shapes_Are_Refused;

   --  The template is the reference's, character for character: a
   --  system turn the model was trained with, the prompt, the assistant's
   --  turn opened.
   procedure The_Prompt_Template_Is_The_References (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      LF : constant Character := ASCII.LF;
   begin
      Assert (Model_Runner.Qwen_Image.Prompts.Template ("a red apple")
              = "<|im_start|>system" & LF & "Comprehend and analyze the provided prompt.<|im_end|>" & LF
                & "<|im_start|>user" & LF & "a red apple<|im_end|>" & LF & "<|im_start|>assistant" & LF,
              "the template is not the reference's");
   end The_Prompt_Template_Is_The_References;

   --  A prompt's rows are each token's state as the last layer left it,
   --  the system turn's dropped: normalized, each is the same position's
   --  state through the final norm -- one gain for every row -- and they
   --  are not those states themselves.
   procedure Prompt_Rows_Are_The_States_Before_The_Norm (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package L renames Model_Runner.Llama;
      package Tk renames Model_Runner.Tensors;
      use type Tk.Real_Array_Access;
      function Sqrt (X : Long_Float) return Long_Float is (Long_Float (N.Sqrt (N.Wide_Real (X))));
      Tokens  : constant Model_Runner.Tokenizer.Token_Array := [1, 4, 5, 6, 7, 4, 5, 6];
      Dropped : constant := 3;
      Image   : B.Byte_Array_Access;
   begin
      Tiny_Model.Build (Image, Room => 512, Kind => Tiny_Model.Qwen3_VL);
      declare
         Held   : aliased constant B.Byte_Array := Image.all;
         Source : Model_Runner.Byte_Sources.Memory.Buffer_Source (Held'Access);
         Parsed : Model_Runner.GGUF.Containers.Container;
         Ready  : L.Model;
         Status : E.Error_Info;
         Rows, Normal : Tk.Real_Array_Access;
         Live   : L.Session;
         Width  : N.Element_Count;
         Logits : N.Real_Array (0 .. Tiny_Model.Vocabulary - 1);
         Gain   : N.Real_Array (0 .. 255) := [others => 0.0];
         Differs : Boolean := False;
      begin
         Model_Runner.GGUF.Containers.Reader.Parse (Parsed, Source, Status => Status);
         L.Prepare (Ready, Parsed, Source, Status => Status);
         Assert (E.Is_Ok (Status), "the encoder was not prepared: " & E.Error_Code'Image (Status.Code));
         Width := N.Element_Count (L.Config (Ready).Embedding);

         Model_Runner.Qwen_Image.Prompts.Rows_Of (Ready, Tokens, Dropped, Rows, Status);
         Assert (E.Is_Ok (Status) and then Rows /= null and then Rows'Length = (Tokens'Length - Dropped) * Width,
                 "the prompt's rows were not one a kept token: " & E.Error_Code'Image (Status.Code));

         L.Open (Live, Ready, Context => Tokens'Length, Status => Status);
         Tk.Allocate (Tokens'Length * Width, Normal);
         L.Evaluate_Batch (Live, Ready, Tokens, Logits, States => Normal, Status => Status);
         Assert (E.Is_Ok (Status), "the normalized states were not made");
         L.Close (Live);

         for Kept in 0 .. Tokens'Length - Dropped - 1 loop
            declare
               Row   : constant N.Element_Count := N.Element_Count (Kept) * Width;
               Other : constant N.Element_Count := N.Element_Count (Kept + Dropped) * Width;
               Sum   : Long_Float := 0.0;
            begin
               for I in 0 .. Width - 1 loop
                  Sum := Sum + Long_Float (Rows (Row + I)) ** 2;
               end loop;
               declare
                  Scale : constant Long_Float :=
                    1.0 / Long_Float'Max (Sqrt (Sum / Long_Float (Width) + 1.0E-6), 1.0E-30);
               begin
                  for I in 0 .. Width - 1 loop
                     declare
                        Ratio : constant Long_Float :=
                          Long_Float (Normal (Other + I)) / (Long_Float (Rows (Row + I)) * Scale);
                     begin
                        if Kept = 0 then
                           Gain (I) := N.Real (Ratio);
                        else
                           Assert (abs (Ratio - Long_Float (Gain (I))) < 1.0E-3 * (1.0 + abs Ratio),
                                   "a row normalized is not its position's state through the final norm");
                        end if;
                        Differs := Differs or else abs (Rows (Row + I) - Normal (Other + I)) > 1.0E-3;
                     end;
                  end loop;
               end;
            end;
         end loop;
         Assert (Differs, "the rows were the normalized states, not the states before the norm");
         Tk.Free (Rows);
         Tk.Free (Normal);

         --  The public prompt encoder applies the Qwen-Image turns, reads
         --  their tokens and drops the system turn before returning rows.
         declare
            Encoded : Tk.Real_Array_Access;
            Count   : Natural;
         begin
            Model_Runner.Qwen_Image.Prompts.Encode (Ready, "abc", Encoded, Count, Status);
            Assert (E.Is_Ok (Status) and then Encoded /= null and then Count > 0
                    and then Encoded'Length = N.Element_Count (Count) * Width,
                    "the public prompt encoder did not return one row per kept token: "
                    & E.Error_Code'Image (Status.Code));
            Tk.Free (Encoded);
         end;
         L.Close (Ready, Status);
         Model_Runner.GGUF.Containers.Close (Parsed);
      end;
      B.Free (Image);
   end Prompt_Rows_Are_The_States_Before_The_Norm;

   --  The denoiser computed plainly in binary64, from the weights written,
   --  as the reference implementation's description has it
   --  (stable-diffusion.cpp's qwen_image_2_1.hpp): nothing of the engine's.
   --  With references, as its QwenImage21Layout lays the prefix out: a run
   --  of slot K's prompt rows gives way to picture K's latent pixels, read
   --  through img_in, at (p, row - ceil (rows / 2), column - ceil (columns
   --  / 2)), each seeing up to its picture's last pixel; p on by the
   --  picture's longer side; the text at (p, p, p), p on by one.
   procedure Reference_Velocity
     (Latent : N.Real_Array; Rows, Columns : Positive; Time : Long_Float; Text : N.Real_Array;
      Text_Rows : Natural; Blocks : Natural; Answer : out N.Wide_Real_Array;
      Refs  : Q.Reference_List := Q.No_References;
      Slots : Q.Slot_List := Q.No_Slots)
   is
      --  A reference computed and compared in long loops: a validity check on
      --  every float read was most of its time, and the values are its own.
      pragma Validity_Checks (Off);
      use Ada.Numerics.Long_Elementary_Functions;
      type Matrix is array (Natural range <>, Natural range <>) of Long_Float;
      Image : constant Natural := Rows * Columns;
      Heads : constant Natural := Width / Head;

      --  The prefix's length, then each of its rows: the prompt row it is,
      --  or the picture and pixel; its place; the last key it sees.
      function Prefix_Rows return Natural is
         Count : Natural := 0;
      begin
         for R in 0 .. Text_Rows - 1 loop
            if Refs'Length = 0 or else Slots (Slots'First + R) = 0 then
               Count := Count + 1;
            elsif R = 0 or else Slots (Slots'First + R - 1) /= Slots (Slots'First + R) then
               Count := Count + Refs (Slots (Slots'First + R)).Rows * Refs (Slots (Slots'First + R)).Columns;
            end if;
         end loop;
         return Count;
      end Prefix_Rows;

      Prefix : constant Natural := Prefix_Rows;
      Total  : constant Natural := Prefix + Image;
      type Row_Facts is record
         From_Text : Integer := -1;
         Picture, Pixel : Natural := 0;
         Place : Matrix (0 .. 0, 0 .. 2);
         Last  : Natural := 0;
      end record;
      Facts : array (0 .. Total - 1) of Row_Facts;
      Frame : Natural := 0;

      function Weight (Name : String; Index : Natural) return Long_Float
      is (Long_Float (Written.Constant_Reference (Name) (N.Element_Count (Index))));

      --  Out := Name's matrix (Out_Width rows of In_Width) times each row of In.
      --  The matrix looked up once: by name for each product, the lookup
      --  was most of a case's minute and a half.
      function Linear (Name : String; Source : Matrix; Out_Width : Natural) return Matrix is
         In_Width : constant Natural := Source'Length (2);
         Result   : Matrix (Source'Range (1), 0 .. Out_Width - 1) := [others => [others => 0.0]];
         Held     : constant Weight_Maps.Constant_Reference_Type := Written.Constant_Reference (Name);
      begin
         for R in Source'Range (1) loop
            for O in 0 .. Out_Width - 1 loop
               for I in 0 .. In_Width - 1 loop
                  Result (R, O) := Result (R, O)
                    + Long_Float (Held (N.Element_Count (O * In_Width + I))) * Source (R, I);
               end loop;
            end loop;
         end loop;
         return Result;
      end Linear;

      function Silu (Z : Long_Float) return Long_Float is (Z / (1.0 + Exp (-Z)));

      function Layer_Norm (Source : Matrix; R : Natural) return Matrix is
         Result : Matrix (0 .. 0, Source'Range (2));
         Mean, Var : Long_Float := 0.0;
      begin
         for I in Source'Range (2) loop
            Mean := Mean + Source (R, I);
         end loop;
         Mean := Mean / Long_Float (Source'Length (2));
         for I in Source'Range (2) loop
            Var := Var + (Source (R, I) - Mean) ** 2;
         end loop;
         Var := Var / Long_Float (Source'Length (2));
         for I in Source'Range (2) loop
            Result (0, I) := (Source (R, I) - Mean) / Sqrt (Var + 1.0E-6);
         end loop;
         return Result;
      end Layer_Norm;

      --  The time embedded, for a time: [cos, sin] of t times each
      --  frequency, two linears with SiLU between, then SiLU again.
      function Embedded (T_Value : Long_Float) return Matrix is
         S : Matrix (0 .. 0, 0 .. Q.Time_Width - 1);
         Half : constant Natural := Q.Time_Width / 2;
      begin
         for J in 0 .. Half - 1 loop
            S (0, J) := Cos (T_Value * Exp (-Log (10_000.0) * Long_Float (J) / Long_Float (Half)));
            S (0, Half + J) := Sin (T_Value * Exp (-Log (10_000.0) * Long_Float (J) / Long_Float (Half)));
         end loop;
         declare
            H1 : Matrix := Linear ("time_text_embed.timestep_embedder.linear_1.weight", S, Width);
         begin
            for I in H1'Range (2) loop
               H1 (0, I) := Silu (H1 (0, I));
            end loop;
            declare
               H2 : Matrix := Linear ("time_text_embed.timestep_embedder.linear_2.weight", H1, Width);
            begin
               for I in H2'Range (2) loop
                  H2 (0, I) := Silu (H2 (0, I));
               end loop;
               return H2;
            end;
         end;
      end Embedded;

      Step_Time : constant Matrix := Embedded (Time);
      Zero_Time : constant Matrix := Embedded (0.0);
      Step_Mod  : constant Matrix := Linear ("modulation.1.weight", Step_Time, 4 * Width);
      Zero_Mod  : constant Matrix := Linear ("modulation.1.weight", Zero_Time, 4 * Width);

      --  Row R's modulation part Part (0 attention scale, 1 its gate, 2 the
      --  feed-forward's scale, 3 its gate), element I: the prompt's rows
      --  read time nought's.
      function Modulation (R, Part, I : Natural) return Long_Float
      is (if R < Prefix then Zero_Mod (0, Part * Width + I) else Step_Mod (0, Part * Width + I));

      X : Matrix (0 .. Total - 1, 0 .. Width - 1);

      --  Position of a row on the three axes.
      function Place (R, Axis : Natural) return Long_Float
      is (Facts (R).Place (0, Axis));

      --  Head normalization and rotation of one projection, in place.
      procedure Normalize_And_Rotate (P : in out Matrix; Gain : String) is
         Axis_Width : constant array (0 .. 2) of Natural := [16, 56, 56];
      begin
         for R in P'Range (1) loop
            for Hd in 0 .. Heads - 1 loop
               declare
                  Sum : Long_Float := 0.0;
               begin
                  for I in 0 .. Head - 1 loop
                     Sum := Sum + P (R, Hd * Head + I) ** 2;
                  end loop;
                  for I in 0 .. Head - 1 loop
                     P (R, Hd * Head + I) := P (R, Hd * Head + I) / Sqrt (Sum / Long_Float (Head) + 1.0E-6)
                       * Weight (Gain, I);
                  end loop;
                  declare
                     Pair : Natural := 0;
                  begin
                     for Axis in 0 .. 2 loop
                        for J in 0 .. Axis_Width (Axis) / 2 - 1 loop
                           exit when 2 * Pair + 1 >= Head;
                           declare
                              Angle : constant Long_Float := Place (R, Axis)
                                * 10_000.0 ** (-Long_Float (2 * J) / Long_Float (Axis_Width (Axis)));
                              A0 : constant Long_Float := P (R, Hd * Head + 2 * Pair);
                              A1 : constant Long_Float := P (R, Hd * Head + 2 * Pair + 1);
                           begin
                              P (R, Hd * Head + 2 * Pair) := Cos (Angle) * A0 - Sin (Angle) * A1;
                              P (R, Hd * Head + 2 * Pair + 1) := Sin (Angle) * A0 + Cos (Angle) * A1;
                              Pair := Pair + 1;
                           end;
                        end loop;
                     end loop;
                  end;
               end;
            end loop;
         end loop;
      end Normalize_And_Rotate;
   begin
      --  The layout.
      declare
         At_Row : Natural := 0;
      begin
         for R in 0 .. Text_Rows - 1 loop
            if Refs'Length = 0 or else Slots (Slots'First + R) = 0 then
               Facts (At_Row).From_Text := R;
               Facts (At_Row).Place := [0 => [others => Long_Float (Frame)]];
               Facts (At_Row).Last := At_Row;
               Frame := Frame + 1;
               At_Row := At_Row + 1;
            elsif R = 0 or else Slots (Slots'First + R - 1) /= Slots (Slots'First + R) then
               declare
                  K  : constant Positive := Slots (Slots'First + R);
                  RH : constant Positive := Refs (K).Rows;
                  RW : constant Positive := Refs (K).Columns;
               begin
                  for P in 0 .. RH * RW - 1 loop
                     Facts (At_Row + P).Picture := K;
                     Facts (At_Row + P).Pixel := P;
                     Facts (At_Row + P).Place :=
                       [0 => [Long_Float (Frame), Long_Float (P / RW) - Long_Float (RH - RH / 2),
                              Long_Float (P mod RW) - Long_Float (RW - RW / 2)]];
                     Facts (At_Row + P).Last := At_Row + RH * RW - 1;
                  end loop;
                  At_Row := At_Row + RH * RW;
                  Frame := Frame + Natural'Max (RH, RW);
               end;
            end if;
         end loop;
         for P in 0 .. Image - 1 loop
            Facts (Prefix + P).Place :=
              [0 => [Long_Float (Frame), Long_Float (P / Columns) - Long_Float (Rows - Rows / 2),
                     Long_Float (P mod Columns) - Long_Float (Columns - Columns / 2)]];
            Facts (Prefix + P).Last := Total - 1;
         end loop;
      end;

      --  The prompt: zero-centred root-mean-square norm, linear, tanh GELU,
      --  linear.
      declare
         Normed : Matrix (0 .. Text_Rows - 1, 0 .. Context - 1);
      begin
         for R in 0 .. Text_Rows - 1 loop
            declare
               Sum : Long_Float := 0.0;
            begin
               for I in 0 .. Context - 1 loop
                  Sum := Sum + Long_Float (Text (Text'First + N.Element_Count (R * Context + I))) ** 2;
               end loop;
               for I in 0 .. Context - 1 loop
                  Normed (R, I) := Long_Float (Text (Text'First + N.Element_Count (R * Context + I)))
                    / Sqrt (Sum / Long_Float (Context) + 1.0E-6) * (1.0 + Weight ("txt_in.text_norm.weight", I));
               end loop;
            end;
         end loop;
         declare
            First : Matrix := Linear ("txt_in.in_layer.weight", Normed, Width);
         begin
            for R in First'Range (1) loop
               for I in First'Range (2) loop
                  First (R, I) := 0.5 * First (R, I) * (1.0 + Tanh (Sqrt (2.0 / Ada.Numerics.Pi)
                                  * (First (R, I) + 0.044715 * First (R, I) ** 3)));
               end loop;
            end loop;
            declare
               Second : constant Matrix := Linear ("txt_in.out_layer.weight", First, Width);
            begin
               for R in 0 .. Prefix - 1 loop
                  if Facts (R).From_Text >= 0 then
                     for I in Second'Range (2) loop
                        X (R, I) := Second (Facts (R).From_Text, I);
                     end loop;
                  end if;
               end loop;
            end;
         end;
      end;
      --  The image: each latent pixel's channels through img_in.
      declare
         Pixels : Matrix (0 .. Image - 1, 0 .. Latent_Channels - 1);
      begin
         for P in 0 .. Image - 1 loop
            for C in 0 .. Latent_Channels - 1 loop
               Pixels (P, C) := Long_Float (Latent (Latent'First + N.Element_Count (C * Image + P)));
            end loop;
         end loop;
         declare
            Rows_In : constant Matrix := Linear ("img_in.weight", Pixels, Width);
         begin
            for P in 0 .. Image - 1 loop
               for I in 0 .. Width - 1 loop
                  X (Prefix + P, I) := Rows_In (P, I);
               end loop;
            end loop;
         end;
      end;
      --  Each picture's pixels through img_in too.
      for R in 0 .. Prefix - 1 loop
         if Facts (R).From_Text < 0 then
            declare
               K      : constant Positive := Facts (R).Picture;
               Count  : constant Natural := Refs (K).Rows * Refs (K).Columns;
               Pixels : Matrix (0 .. 0, 0 .. Latent_Channels - 1);
            begin
               for C in 0 .. Latent_Channels - 1 loop
                  Pixels (0, C) :=
                    Long_Float (Refs (K).Latent (Refs (K).Latent'First
                                                 + N.Element_Count (C * Count + Facts (R).Pixel)));
               end loop;
               declare
                  Row_In : constant Matrix := Linear ("img_in.weight", Pixels, Width);
               begin
                  for I in 0 .. Width - 1 loop
                     X (R, I) := Row_In (0, I);
                  end loop;
               end;
            end;
         end if;
      end loop;

      for B_Index in 0 .. Blocks - 1 loop
         declare
            Lead : constant String := "transformer_blocks." & Ada.Strings.Fixed.Trim (B_Index'Image, Ada.Strings.Left)
              & ".";
            Hm : Matrix (X'Range (1), X'Range (2));
         begin
            for R in X'Range (1) loop
               declare
                  L : constant Matrix := Layer_Norm (X, R);
               begin
                  for I in X'Range (2) loop
                     Hm (R, I) := L (0, I) * (1.0 + Modulation (R, 0, I));
                  end loop;
               end;
            end loop;
            declare
               Qm : Matrix := Linear (Lead & "attn.to_q.weight", Hm, Width);
               Km : Matrix := Linear (Lead & "attn.to_k.weight", Hm, Width);
               Vm : constant Matrix := Linear (Lead & "attn.to_v.weight", Hm, Width);
               Am : Matrix (X'Range (1), X'Range (2)) := [others => [others => 0.0]];
            begin
               Normalize_And_Rotate (Qm, Lead & "attn.norm_q.weight");
               Normalize_And_Rotate (Km, Lead & "attn.norm_k.weight");
               --  A prompt token sees the prompt up to itself; an image
               --  token sees everything.
               for R in X'Range (1) loop
                  for Hd in 0 .. Heads - 1 loop
                     declare
                        Last  : constant Natural := Facts (R).Last;
                        Score : array (0 .. Last) of Long_Float;
                        Most, Sum : Long_Float := 0.0;
                     begin
                        for Key in 0 .. Last loop
                           Score (Key) := 0.0;
                           for I in 0 .. Head - 1 loop
                              Score (Key) := Score (Key) + Qm (R, Hd * Head + I) * Km (Key, Hd * Head + I);
                           end loop;
                           Score (Key) := Score (Key) / Sqrt (Long_Float (Head));
                           Most := (if Key = 0 then Score (Key) else Long_Float'Max (Most, Score (Key)));
                        end loop;
                        for Key in 0 .. Last loop
                           Score (Key) := Exp (Score (Key) - Most);
                           Sum := Sum + Score (Key);
                        end loop;
                        for Key in 0 .. Last loop
                           for I in 0 .. Head - 1 loop
                              Am (R, Hd * Head + I) :=
                                Am (R, Hd * Head + I) + Score (Key) / Sum * Vm (Key, Hd * Head + I);
                           end loop;
                        end loop;
                     end;
                  end loop;
               end loop;
               declare
                  Out_M : constant Matrix := Linear (Lead & "attn.to_out.0.weight", Am, Width);
               begin
                  for R in X'Range (1) loop
                     for I in X'Range (2) loop
                        X (R, I) := X (R, I) + Tanh (Modulation (R, 1, I)) * Out_M (R, I);
                     end loop;
                  end loop;
               end;
            end;
            for R in X'Range (1) loop
               declare
                  L : constant Matrix := Layer_Norm (X, R);
               begin
                  for I in X'Range (2) loop
                     Hm (R, I) := L (0, I) * (1.0 + Modulation (R, 2, I));
                  end loop;
               end;
            end loop;
            declare
               Gu : constant Matrix := Linear (Lead & "img_mlp.gate_up.weight", Hm, 2 * Feed);
               Act : Matrix (X'Range (1), 0 .. Feed - 1);
            begin
               for R in X'Range (1) loop
                  for I in 0 .. Feed - 1 loop
                     Act (R, I) := Silu (Gu (R, I)) * Gu (R, Feed + I);
                  end loop;
               end loop;
               declare
                  Down : constant Matrix := Linear (Lead & "img_mlp.out.weight", Act, Width);
               begin
                  for R in X'Range (1) loop
                     for I in X'Range (2) loop
                        X (R, I) := X (R, I) + Tanh (Modulation (R, 3, I)) * Down (R, I);
                     end loop;
                  end loop;
               end;
            end;
         end;
      end loop;

      declare
         Scale : constant Matrix := Linear ("norm_out.linear.weight", Step_Time, Width);
         Final : Matrix (0 .. Image - 1, 0 .. Width - 1);
      begin
         for P in 0 .. Image - 1 loop
            declare
               L : constant Matrix := Layer_Norm (X, Prefix + P);
            begin
               for I in 0 .. Width - 1 loop
                  Final (P, I) := L (0, I) * (1.0 + Scale (0, I));
               end loop;
            end;
         end loop;
         declare
            Out_Rows : constant Matrix := Linear ("proj_out.weight", Final, Latent_Channels);
         begin
            for P in 0 .. Image - 1 loop
               for C in 0 .. Latent_Channels - 1 loop
                  Answer (Answer'First + N.Element_Count (C * Image + P)) := N.Wide_Real (Out_Rows (P, C));
               end loop;
            end loop;
         end;
      end;
   end Reference_Velocity;

   --  The processor's panels kept between opens: an open with a panel
   --  cache builds them and writes them beside it, the next maps them --
   --  or reads them in, as a file the host does not hold --
   --  and one whose file was damaged inside a panel it checks builds them
   --  afresh -- each step the same to the bit as the first.
   procedure Panels_Are_Kept_Between_Opens (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Grid_Rows    : constant := 3;
      Grid_Columns : constant := 4;
      Text_Rows    : constant := 5;
      Cache  : constant String := "obj/qwen-image-denoiser.panels";
      Model  : Q.Denoiser;
      Status : E.Error_Info;
      Latent : N.Real_Array (0 .. Latent_Channels * Grid_Rows * Grid_Columns - 1);
      Text   : N.Real_Array (0 .. Text_Rows * Context - 1);
      First, Again : N.Real_Array (Latent'Range);
      Seed   : Natural := 31;
      use type N.Real_Array;

      procedure Step (Into : out N.Real_Array; Mapped : Boolean; What : String) is
      begin
         Q.Open (Model, Path, Status, Panels => True, Panel_Cache => Cache);
         Assert (E.Is_Ok (Status), "the denoiser did not open " & What);
         Assert (Q.Panels_Mapped (Model) = Mapped,
                 "the denoiser's panels were " & (if Mapped then "not " else "") & "mapped " & What);
         Q.Velocity (Model, Latent, Grid_Rows, Grid_Columns, 500.0, Text, Text_Rows, null, Into, Status);
         Assert (E.Is_Ok (Status), "the step did not run " & What);
         Q.Close (Model);
      end Step;
   begin
      for Value of Latent loop
         Seed := (Seed * 1_103 + 12_345) mod 65_521;
         Value := N.Real (Seed mod 401 - 200) / 100.0;
      end loop;
      for Value of Text loop
         Seed := (Seed * 1_103 + 12_345) mod 65_521;
         Value := N.Real (Seed mod 401 - 200) / 50.0;
      end loop;
      if Ada.Directories.Exists (Cache) then
         Ada.Directories.Delete_File (Cache);
      end if;
      Write_Denoiser (Blocks => [0, 1], Eight => True);
      Step (First, Mapped => False, What => "with nothing kept");
      Assert (Ada.Directories.Exists (Cache), "the panels were not kept");
      Step (Again, Mapped => True, What => "with the panels kept");
      Assert (Again = First, "a step on the kept panels differs from one on panels built");
      --  And read into memory of their own, as a file the host does not
      --  hold is, a step waiting for each block's.
      Q.Set_Panels_Read (Held_Least => 101);
      Step (Again, Mapped => True, What => "with the kept panels read in");
      Q.Set_Panels_Read;
      Assert (Again = First, "a step on the kept panels read in differs from one on panels built");

      --  A byte of the first panel changed where the open checks it.
      declare
         use Ada.Streams.Stream_IO;
         use type Ada.Streams.Stream_Element;
         use type Ada.Streams.Stream_Element_Offset;
         Handle : File_Type;
         Whole  : Ada.Streams.Stream_Element_Array
           (1 .. Ada.Streams.Stream_Element_Offset (Ada.Directories.Size (Cache)));
         Last   : Ada.Streams.Stream_Element_Offset;
      begin
         Open (Handle, In_File, Cache);
         Read (Handle, Whole, Last);
         Close (Handle);
         Whole (4_097 + 7) := Whole (4_097 + 7) xor 16#5A#;
         Create (Handle, Out_File, Cache);
         Write (Handle, Whole);
         Close (Handle);
      end;
      Step (Again, Mapped => False, What => "with the kept panels damaged");
      Assert (Again = First, "a step on panels built again differs from the first");
      Ada.Directories.Delete_File (Cache);
   end Panels_Are_Kept_Between_Opens;

   --  Every heap failure while opening or evaluating a tiny denoiser is a
   --  controlled allocation diagnostic, and a later attempt still works.
   procedure Allocation_Failures_Are_Controlled
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Faults renames Model_Runner.Zeroed_Storage.Testing;
      Grid_Rows    : constant := 3;
      Grid_Columns : constant := 4;
      Text_Rows    : constant := 5;
      Model  : Q.Denoiser;
      Status : E.Error_Info;
      Latent : constant N.Real_Array (0 .. Latent_Channels * Grid_Rows * Grid_Columns - 1) := [others => 0.25];
      Text   : constant N.Real_Array (0 .. Text_Rows * Context - 1) := [others => -0.5];
      Answer : N.Real_Array (Latent'Range);
      Open_Failures, Run_Failures : Natural := 0;
      Opened, Ran : Boolean := False;
   begin
      Write_Denoiser (Blocks => [0], Eight => False);

      for Passing in 0 .. 64 loop
         Faults.Fail_Next (Passing);
         Q.Open (Model, Path, Status);
         Faults.Clear;
         if E.Is_Ok (Status) then
            Opened := True;
            Q.Close (Model);
            exit;
         end if;
         Open_Failures := Open_Failures + 1;
         Assert
           (Status.Code = E.Memory_Allocation_Failed,
            "denoiser open allocation " & Passing'Image & " returned " & Status.Code'Image);
         Q.Close (Model);
      end loop;
      Assert (Opened and then Open_Failures > 0,
              "denoiser open did not cross its allocation failures");

      for Passing in 0 .. 128 loop
         Q.Open (Model, Path, Status);
         Assert (E.Is_Ok (Status), "denoiser did not reopen before an allocation fault");
         Faults.Fail_Next (Passing);
         Q.Velocity
           (Model, Latent, Grid_Rows, Grid_Columns, 500.0,
            Text, Text_Rows, null, Answer, Status);
         Faults.Clear;
         Q.Close (Model);
         if E.Is_Ok (Status) then
            Ran := True;
            exit;
         end if;
         Run_Failures := Run_Failures + 1;
         Assert
           (Status.Code = E.Memory_Allocation_Failed,
            "denoiser evaluation allocation " & Passing'Image & " returned " & Status.Code'Image);
      end loop;
      Assert (Ran and then Run_Failures > 0,
              "denoiser evaluation did not cross its allocation failures");
   exception
      when others =>
         Faults.Clear;
         Q.Close (Model);
         raise;
   end Allocation_Failures_Are_Controlled;

   --  One evaluation of the denoiser, in binary32, is the plain binary64
   --  computation of the same network: the time twice, the prompt's rows,
   --  the latent's, every block's modulated attention -- causal among the
   --  prompt, all of it for the image -- and gated feed-forward, the last
   --  norm and the way out.
   procedure A_Step_Is_The_Plain_Computation (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Grid_Rows    : constant := 3;
      Grid_Columns : constant := 4;
      Text_Rows    : constant := 5;
      Model  : Q.Denoiser;
      Status : E.Error_Info;
      Latent : N.Real_Array (0 .. Latent_Channels * Grid_Rows * Grid_Columns - 1);
      Text   : N.Real_Array (0 .. Text_Rows * Context - 1);
      Answer : N.Real_Array (Latent'Range);
      Wanted : N.Wide_Real_Array (Latent'Range);
      Seed   : Natural := 77;
      Worst, Largest : Long_Float := 0.0;
   begin
      for Value of Latent loop
         Seed := (Seed * 1_103 + 12_345) mod 65_521;
         Value := N.Real (Seed mod 401 - 200) / 100.0;
      end loop;
      for Value of Text loop
         Seed := (Seed * 1_103 + 12_345) mod 65_521;
         Value := N.Real (Seed mod 401 - 200) / 50.0;
      end loop;
      --  In binary32 throughout; in eight bits, the products reading the
      --  matrices a panel of rows at a time, in binary32 and with their
      --  activations rounded to eight bits too.
      --  And in binary32 across a pool, the attention asking five of the
      --  twelve image rows at a time, and the prompt's rows not kept: asked
      --  beside the image's, causally through the tile loop.
      for Run in 1 .. 4 loop
         Write_Denoiser (Blocks => [0, 1], Eight => Run in 2 .. 3);
         Q.Open (Model, Path, Status);
         Assert (E.Is_Ok (Status), "the denoiser did not open");
         if Run = 3 then
            Model_Runner.Backend.CPU.Use_Integer_Activations (Model_Runner.Backend.CPU.Every_Role);
         end if;
         if Run = 4 then
            Q.Set_Chunking (Rows => 20);
            Q.Set_Prefix_Room (1);
            declare
               Team : aliased Model_Runner.Backend.CPU.Pool (3);
            begin
               Model_Runner.Backend.CPU.Open (Team);
               Q.Velocity (Model, Latent, Grid_Rows, Grid_Columns, 500.0, Text, Text_Rows, Team'Unchecked_Access,
                           Answer, Status);
               Model_Runner.Backend.CPU.Close (Team);
            end;
            Q.Set_Chunking;
            Q.Set_Prefix_Room;
         else
            Q.Velocity (Model, Latent, Grid_Rows, Grid_Columns, 500.0, Text, Text_Rows, null, Answer, Status);
         end if;
         Model_Runner.Backend.CPU.Use_Integer_Activations (Model_Runner.Backend.CPU.No_Role);
         Assert (E.Is_Ok (Status), "the step failed: " & E.Error_Code'Image (Status.Code));
         Reference_Velocity (Latent, Grid_Rows, Grid_Columns, 500.0, Text, Text_Rows, 2, Wanted);
         Worst := 0.0;
         Largest := 0.0;
         for Index in Answer'Range loop
            Worst := Long_Float'Max (Worst, abs (Long_Float (Answer (Index)) - Long_Float (Wanted (Index))));
            Largest := Long_Float'Max (Largest, abs Long_Float (Wanted (Index)));
         end loop;
         Assert (Largest > 1.0E-3 and then Worst <= (if Run = 3 then 3.0E-2 else 1.0E-4) * Largest,
                 "a step" & Run'Image & " differs from the plain computation by" & Worst'Image & " of"
                 & Largest'Image);
         Q.Close (Model);
      end loop;
   end A_Step_Is_The_Plain_Computation;

   --  A step beside pictures: two references of their own shapes in the
   --  prompt's slots, held to the plain computation laid out as the
   --  reference lays it out -- once with the prefix worked out, once more
   --  at another time reading it kept, and across a pool; slots that do
   --  not match their pictures refused. And the reference's size rule, its
   --  nearest pixels, and the template that names the pictures.
   procedure A_Step_Beside_Pictures_Is_The_Plain_Computation (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Grid_Rows    : constant := 3;
      Grid_Columns : constant := 4;
      Text_Rows    : constant := 7;
      Model  : Q.Denoiser;
      Status : E.Error_Info;
      Latent : N.Real_Array (0 .. Latent_Channels * Grid_Rows * Grid_Columns - 1);
      Text   : N.Real_Array (0 .. Text_Rows * Context - 1);
      First_Ref  : aliased N.Real_Array := [0 .. Latent_Channels * 2 * 2 - 1 => 0.0];
      Second_Ref : aliased N.Real_Array := [0 .. Latent_Channels * 2 * 4 - 1 => 0.0];
      Refs   : constant Q.Reference_List :=
        [(Latent => First_Ref'Unchecked_Access, Rows => 2, Columns => 2),
         (Latent => Second_Ref'Unchecked_Access, Rows => 2, Columns => 4)];
      Slots  : constant Q.Slot_List (0 .. Text_Rows - 1) := [0, 1, 0, 2, 2, 0, 0];
      Answer : N.Real_Array (Latent'Range);
      Wanted : N.Wide_Real_Array (Latent'Range);
      Seed   : Natural := 91;
      Prefix : Q.Prefix_Cache;

      procedure Fill (Values : out N.Real_Array; Scale : N.Real) is
      begin
         for Value of Values loop
            Seed := (Seed * 1_103 + 12_345) mod 65_521;
            Value := N.Real (Seed mod 401 - 200) / Scale;
         end loop;
      end Fill;

      procedure Hold (Time : Long_Float; What : String) is
         Worst, Largest : Long_Float := 0.0;
      begin
         Assert (E.Is_Ok (Status), What & ": the step failed: " & E.Error_Code'Image (Status.Code));
         Reference_Velocity (Latent, Grid_Rows, Grid_Columns, Time, Text, Text_Rows, 2, Wanted, Refs, Slots);
         for Index in Answer'Range loop
            Worst := Long_Float'Max (Worst, abs (Long_Float (Answer (Index)) - Long_Float (Wanted (Index))));
            Largest := Long_Float'Max (Largest, abs Long_Float (Wanted (Index)));
         end loop;
         Assert (Largest > 1.0E-3 and then Worst <= 1.0E-4 * Largest,
                 What & " differs from the plain computation by" & Worst'Image & " of" & Largest'Image);
      end Hold;
   begin
      Fill (Latent, 100.0);
      Fill (Text, 50.0);
      Fill (First_Ref, 100.0);
      Fill (Second_Ref, 100.0);
      Write_Denoiser (Blocks => [0, 1], Eight => False);
      Q.Open (Model, Path, Status);
      Assert (E.Is_Ok (Status), "the denoiser did not open");

      Q.Velocity (Model, Latent, Grid_Rows, Grid_Columns, 500.0, Text, Text_Rows, null, Answer, Status, Prefix,
                  Refs, Slots);
      Hold (500.0, "a step beside pictures");
      Q.Velocity (Model, Latent, Grid_Rows, Grid_Columns, 250.0, Text, Text_Rows, null, Answer, Status, Prefix,
                  Refs, Slots);
      Hold (250.0, "a step reading the pictures kept");
      Q.Forget (Prefix);
      declare
         Team : aliased Model_Runner.Backend.CPU.Pool (3);
      begin
         Model_Runner.Backend.CPU.Open (Team);
         Q.Velocity (Model, Latent, Grid_Rows, Grid_Columns, 500.0, Text, Text_Rows, Team'Unchecked_Access, Answer,
                     Status, Prefix, Refs, Slots);
         Model_Runner.Backend.CPU.Close (Team);
      end;
      Hold (500.0, "a step beside pictures across a pool");
      Q.Forget (Prefix);

      --  A run of slots not a quarter of its picture, and pictures met out
      --  of order, are refused.
      Q.Velocity (Model, Latent, Grid_Rows, Grid_Columns, 500.0, Text, Text_Rows, null, Answer, Status, Prefix,
                  Refs, [0, 1, 1, 2, 2, 0, 0]);
      Assert (Status.Code = E.Tensor_Shape_Mismatch, "a slot run longer than its picture was taken");
      Q.Velocity (Model, Latent, Grid_Rows, Grid_Columns, 500.0, Text, Text_Rows, null, Answer, Status, Prefix,
                  Refs, [0, 2, 2, 1, 0, 0, 0]);
      Assert (Status.Code = E.Tensor_Shape_Mismatch, "pictures met out of order were taken");
      Q.Forget (Prefix);
      Q.Close (Model);

      --  The reference's sizes: its own at the picture's area, to 32.
      declare
         Wide, Tall : Positive;
      begin
         Q.Reference_Size (256, 256, 512, 512, Wide, Tall);
         Assert (Wide = 256 and then Tall = 256, "a square reference was not sized to the picture");
         Q.Reference_Size (1024, 1024, 640, 480, Wide, Tall);
         Assert (Wide = 1184 and then Tall = 896,
                 "a reference was sized" & Wide'Image & " by" & Tall'Image & ", not 1184 by 896");
      end;

      --  The nearest pixel: two by two to four by four, each pixel its
      --  source's at the floor of its place halved.
      declare
         use type B.Byte_Count;
         use type B.Byte;
         Small, Large : Model_Runner.Images.Raster;
      begin
         Small.Width := 2;
         Small.Height := 2;
         Small.Pixels := new B.Byte_Array'(0 => 10, 1 => 11, 2 => 12, 3 => 20, 4 => 21, 5 => 22,
                                           6 => 30, 7 => 31, 8 => 32, 9 => 40, 10 => 41, 11 => 42);
         Model_Runner.Images.Nearest (Small, 4, 4, Large);
         Assert (Large.Width = 4 and then Large.Height = 4 and then Large.Pixels'First = 0
                 and then Large.Pixels (3 * 0) = 10 and then Large.Pixels (3 * 1) = 10
                 and then Large.Pixels (3 * 2) = 20 and then Large.Pixels (3 * 15) = 40,
                 "a picture was not resized to its nearest pixels");
         Model_Runner.Images.Free (Small);
         Model_Runner.Images.Free (Large);
      end;

      --  The template that names the pictures.
      Assert (Q.Prompts.Template_With ("make it green", [2, 1]) =
                Q.Prompts.System_Turn & "<|im_start|>user" & ASCII.LF
                & "<image1><|vision_start|><|image_pad|><|image_pad|><|vision_end|>"
                & " <image2><|vision_start|><|image_pad|><|vision_end|>make it green<|im_end|>" & ASCII.LF
                & "<|im_start|>assistant" & ASCII.LF,
              "the template with pictures is not the reference's");
   end A_Step_Beside_Pictures_Is_The_Plain_Computation;

   --  The noise levels are the reference scheduler's, its own code run in
   --  binary32: forty steps for a 512 picture, eight for the smallest, four
   --  for a 1024 one.
   procedure The_Schedule_Is_The_References (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);

      procedure Expect (Steps, Tokens : Positive; Wanted : N.Real_Array) is
         Have : constant N.Real_Array := Q.Sigmas (Steps, Tokens);
      begin
         for I in Wanted'Range loop
            Assert (abs (Long_Float (Have (Have'First + I - Wanted'First)) - Long_Float (Wanted (I))) <= 1.0E-6,
                    "level" & I'Image & " of" & Steps'Image & " steps over" & Tokens'Image & " tokens is"
                    & Have (Have'First + I - Wanted'First)'Image & ", not" & Wanted (I)'Image);
         end loop;
      end Expect;
   begin
      Expect (40, 1024, [1.0, 0.984919071, 0.969517231, 0.953784466, 0.937709749, 0.921281874, 0.90448916,
                         0.887319148, 0.869759142, 0.851795673, 0.833414555, 0.814601302, 0.79534018, 0.775615156,
                         0.755409241, 0.734704673, 0.713482797, 0.691723764, 0.669407368, 0.646511316, 0.623013139,
                         0.598888755, 0.574112654, 0.548658133, 0.522496819, 0.495599091, 0.467933297, 0.43946588,
                         0.410161793, 0.379983306, 0.34889102, 0.316842556, 0.283793211, 0.249695361, 0.214498103,
                         0.178147733, 0.140586376, 0.10175252, 0.0615805984, 0.0199999809, 0.0]);
      Expect (8, 256, [1.0, 0.903451324, 0.796369314, 0.676930845, 0.542865872, 0.39131254, 0.218610287,
                       0.0199999809, 0.0]);
      Expect (4, 4096, [1.0, 0.766709328, 0.455613732, 0.0199999809, 0.0]);
   end The_Schedule_Is_The_References;

   --  The noise is the reference's to the bit: stable-diffusion.cpp's
   --  PhiloxRNG, compiled and run, for seed 42 at the start, the middle and
   --  the end of a draw and into the next, and for the largest seed.
   procedure The_Noise_Is_The_References (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      function Bits is new Ada.Unchecked_Conversion (N.Real, Interfaces.Unsigned_32);
      use type Interfaces.Unsigned_32;
      Draw   : Model_Runner.Philox.Generator := Model_Runner.Philox.Seeded (42);
      First, Second : N.Real_Array (0 .. 1_999);
      Last   : N.Real_Array (0 .. 2);
      Big    : Model_Runner.Philox.Generator := Model_Runner.Philox.Seeded (Interfaces.Unsigned_64'Last);

      procedure Expect (Value : N.Real; Wanted : Interfaces.Unsigned_32; What : String) is
      begin
         Assert (Bits (Value) = Wanted, What & " is" & Value'Image & ", not the reference's");
      end Expect;
   begin
      Model_Runner.Philox.Draw (Draw, First);
      Model_Runner.Philox.Draw (Draw, Second);
      Expect (First (0), 16#3E46_ACE2#, "the first value");
      Expect (First (1), 16#400A_53F3#, "the second");
      Expect (First (2), 16#BE30_2E08#, "the third");
      Expect (First (3), 16#3F59_5C01#, "the fourth");
      Expect (First (999), 16#3E5E_F789#, "the thousandth");
      Expect (First (1_999), 16#3F12_E1AC#, "the last of a draw");
      Expect (Second (0), 16#3E0E_7A13#, "the first of the next draw");
      Expect (Second (1), 16#BDDD_A045#, "the second of the next draw");
      Expect (Second (1_999), 16#BC0F_3ACD#, "the last of the next draw");
      Model_Runner.Philox.Draw (Big, Last);
      Expect (Last (0), 16#3F21_DE90#, "the largest seed's first");
      Expect (Last (1), 16#3D09_3852#, "the largest seed's second");
      Expect (Last (2), 16#3F56_CE72#, "the largest seed's third");
   end The_Noise_Is_The_References;

   --  A picture's latent is its seed's noise moved along each level's
   --  velocity by the level's step, through the reference's levels: to the
   --  bit what the steps make one at a time.
   procedure A_Latent_Is_Its_Steps (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Grid_Rows    : constant := 2;
      Grid_Columns : constant := 3;
      Text_Rows    : constant := 4;
      Steps        : constant := 3;
      Model  : Q.Denoiser;
      Status : E.Error_Info;
      Text   : N.Real_Array (0 .. Text_Rows * Context - 1);
      Drawn, Wanted, Speed : N.Real_Array (0 .. Latent_Channels * Grid_Rows * Grid_Columns - 1);
      Noise  : Model_Runner.Philox.Generator := Model_Runner.Philox.Seeded (7);
      Levels : constant N.Real_Array := Q.Sigmas (Steps, Grid_Rows * Grid_Columns);
      Seed   : Natural := 5;
   begin
      for Value of Text loop
         Seed := (Seed * 1_103 + 12_345) mod 65_521;
         Value := N.Real (Seed mod 401 - 200) / 50.0;
      end loop;
      Write_Denoiser (Blocks => [0]);
      Q.Open (Model, Path, Status);
      Q.Sample (Model, Grid_Rows, Grid_Columns, Steps, 7, Text, Text_Rows, null, Drawn, Status);
      Assert (E.Is_Ok (Status), "the picture's latent was not drawn: " & E.Error_Code'Image (Status.Code));
      Model_Runner.Philox.Draw (Noise, Wanted);
      for Step in 0 .. Steps - 1 loop
         Q.Velocity (Model, Wanted, Grid_Rows, Grid_Columns, Levels (N.Element_Count (Step)) * 1000.0, Text,
                     Text_Rows, null, Speed, Status);
         for I in Wanted'Range loop
            Wanted (I) := Wanted (I) + (Levels (N.Element_Count (Step + 1)) - Levels (N.Element_Count (Step)))
              * Speed (I);
         end loop;
      end loop;
      Assert (N."=" (Drawn, Wanted), "the latent drawn is not its steps taken one at a time");

      --  Turbo: its own eight levels, whatever the steps asked.
      declare
         Steps_Taken : Natural := 0;
         procedure Count (Step : Positive; Steps : Positive) is
         begin
            Steps_Taken := Steps_Taken + 1;
            Assert (Steps = 8 and then Step = Steps_Taken, "a turbo step was told otherwise than one of eight");
         end Count;
      begin
         Q.Sample (Model, Grid_Rows, Grid_Columns, 40, 7, Text, Text_Rows, null, Drawn, Status, Count'Access,
                   Turbo => True);
         Assert (E.Is_Ok (Status) and then Steps_Taken = 8, "a turbo picture was not drawn in eight steps");
         Noise := Model_Runner.Philox.Seeded (7);
         Model_Runner.Philox.Draw (Noise, Wanted);
         for Step in 0 .. 7 loop
            Q.Velocity (Model, Wanted, Grid_Rows, Grid_Columns, Q.Turbo_Levels (N.Element_Count (Step)) * 1000.0,
                        Text, Text_Rows, null, Speed, Status);
            for I in Wanted'Range loop
               Wanted (I) := Wanted (I)
                 + (Q.Turbo_Levels (N.Element_Count (Step + 1)) - Q.Turbo_Levels (N.Element_Count (Step))) * Speed (I);
            end loop;
         end loop;
         Assert (N."=" (Drawn, Wanted), "a turbo latent is not its eight levels' steps");
      end;

      --  Guided: each step's velocity the negative's plus the scale times
      --  the difference, the negative here the prompt's last two rows.
      declare
         Negative : constant N.Real_Array := Text (2 * Context .. 4 * Context - 1);
         Away     : N.Real_Array (Speed'Range);
         Scale    : constant N.Real := 3.0;
      begin
         Q.Sample (Model, Grid_Rows, Grid_Columns, Steps, 7, Text, Text_Rows, null, Drawn, Status,
                   Guidance => Scale, Negative => Negative, Negative_Rows => 2);
         Assert (E.Is_Ok (Status), "a guided picture was not drawn");
         Noise := Model_Runner.Philox.Seeded (7);
         Model_Runner.Philox.Draw (Noise, Wanted);
         for Step in 0 .. Steps - 1 loop
            Q.Velocity (Model, Wanted, Grid_Rows, Grid_Columns, Levels (N.Element_Count (Step)) * 1000.0, Text,
                        Text_Rows, null, Speed, Status);
            Q.Velocity (Model, Wanted, Grid_Rows, Grid_Columns, Levels (N.Element_Count (Step)) * 1000.0, Negative,
                        2, null, Away, Status);
            for I in Wanted'Range loop
               Wanted (I) := Wanted (I) + (Levels (N.Element_Count (Step + 1)) - Levels (N.Element_Count (Step)))
                 * (Away (I) + Scale * (Speed (I) - Away (I)));
            end loop;
         end loop;
         Assert (N."=" (Drawn, Wanted), "a guided latent is not its steps leaning from the negative");
      end;

      --  Drawn from a picture's latent: the levels from where the strength
      --  starts them, the first a mix of the latent and the noise.
      Assert (Q.First_Level (20, 0.6) = 7 and then Q.First_Level (20, 1.0) = 0
              and then Q.First_Level (8, 0.75) = 1 and then Q.First_Level (4, 0.01) = 3
              and then Q.First_Level (40, 0.5) = 19,
              "a picture drawn from another does not start where the reference starts it");
      declare
         Init    : N.Real_Array (Drawn'Range);
         Five    : constant N.Real_Array := Q.Sigmas (5, Grid_Rows * Grid_Columns);
         Start   : constant N.Element_Count := N.Element_Count (Q.First_Level (5, 0.6));
         Taken   : Natural := 0;
         procedure Count (Step : Positive; Steps : Positive) is
            pragma Unreferenced (Step);
         begin
            Taken := Steps;
         end Count;
      begin
         for Value of Init loop
            Seed := (Seed * 1_103 + 12_345) mod 65_521;
            Value := N.Real (Seed mod 401 - 200) / 100.0;
         end loop;
         Q.Sample (Model, Grid_Rows, Grid_Columns, 5, 7, Text, Text_Rows, null, Drawn, Status, Count'Access,
                   Init => Init, Strength => 0.6);
         Assert (E.Is_Ok (Status) and then Taken = 4, "a picture drawn from another took" & Taken'Image & " steps");
         Noise := Model_Runner.Philox.Seeded (7);
         Model_Runner.Philox.Draw (Noise, Wanted);
         for I in Wanted'Range loop
            Wanted (I) := Init (I) * (1.0 - Five (Start)) + Wanted (I) * Five (Start);
         end loop;
         for Step in Start .. 4 loop
            Q.Velocity (Model, Wanted, Grid_Rows, Grid_Columns, Five (Step) * 1000.0, Text, Text_Rows, null, Speed,
                        Status);
            for I in Wanted'Range loop
               Wanted (I) := Wanted (I) + (Five (Step + 1) - Five (Step)) * Speed (I);
            end loop;
         end loop;
         Assert (N."=" (Drawn, Wanted), "a latent drawn from another is not its steps from the mix");
      end;
      Q.Close (Model);
   end A_Latent_Is_Its_Steps;

   --  The VAE written small, as safetensors: its widths a multiple of four
   --  where the published file's are of 144.
   VAE_Path : constant String := "obj/qwen-image-vae.safetensors";
   VAE_Base : constant := 4;
   VAE_Widths : constant array (0 .. 5) of Positive := [8 * VAE_Base, 8 * VAE_Base, 8 * VAE_Base, 4 * VAE_Base,
                                                        2 * VAE_Base, VAE_Base];

   --  The encoder's: conv_in's, then each level's out.
   Encoder_Widths : constant array (0 .. 5) of Positive := [VAE_Base, VAE_Base, 2 * VAE_Base, 4 * VAE_Base,
                                                            8 * VAE_Base, 8 * VAE_Base];

   procedure Write_VAE is
      use Ada.Streams.Stream_IO;
      Header : Ada.Strings.Unbounded.Unbounded_String;
      Data   : Ada.Strings.Unbounded.Unbounded_String;
      At_Byte : Natural := 0;
      Seed   : Natural := 11;
      Handle : File_Type;

      procedure Tensor
        (Name : String; Shape : String; Count : Positive; Scale : Long_Float := 0.15; Around : Long_Float := 0.0)
      is
         Values : N.Real_Array (0 .. N.Element_Count (Count) - 1);
      begin
         for Index in Values'Range loop
            Seed := (Seed * 1_103 + 12_345) mod 65_521;
            Values (Index) := N.Real (Around + Long_Float (Seed mod 201 - 100) / 100.0 * Scale);
         end loop;
         Written.Include (Name, Values);
         declare
            Bytes : constant B.Byte_Array := Fixtures.Encode_F32 (Values);
         begin
            if Ada.Strings.Unbounded.Length (Header) > 1 then
               Ada.Strings.Unbounded.Append (Header, ",");
            end if;
            Ada.Strings.Unbounded.Append
              (Header, """" & Name & """:{""dtype"":""F32"",""shape"":" & Shape & ",""data_offsets"":["
               & Ada.Strings.Fixed.Trim (At_Byte'Image, Ada.Strings.Left) & ","
               & Ada.Strings.Fixed.Trim (Natural (At_Byte + Bytes'Length)'Image, Ada.Strings.Left) & "]}");
            for X of Bytes loop
               Ada.Strings.Unbounded.Append (Data, Character'Val (X));
            end loop;
            At_Byte := At_Byte + Bytes'Length;
         end;
      end Tensor;

      function Img (V : Natural) return String is (Ada.Strings.Fixed.Trim (V'Image, Ada.Strings.Left));

      procedure Conv (Name : String; Ins, Outs, Size : Positive; Spread : Long_Float := 0.6) is
      begin
         Tensor (Name & ".weight", "[" & Img (Outs) & "," & Img (Ins) & "," & Img (Size) & "," & Img (Size) & "]",
                 Outs * Ins * Size * Size, Spread / Long_Float (Ins * Size));
         Tensor (Name & ".bias", "[" & Img (Outs) & "]", Outs, 0.05);
      end Conv;

      procedure Gain (Name : String; Width : Positive) is
      begin
         Tensor (Name, "[" & Img (Width) & ",1,1,1]", Width, 0.2, Around => 1.0);
      end Gain;

      procedure Residual (Name : String; Ins, Outs : Positive) is
      begin
         Gain (Name & ".norm1.gamma", Ins);
         Conv (Name & ".conv1", Ins, Outs, 3);
         Gain (Name & ".norm2.gamma", Outs);
         Conv (Name & ".conv2", Outs, Outs, 3);
         if Ins /= Outs then
            Conv (Name & ".conv_shortcut", Ins, Outs, 1);
         end if;
      end Residual;
   begin
      Written.Clear;
      Header := Ada.Strings.Unbounded.To_Unbounded_String ("{");
      Conv ("post_quant_conv", 64, 64, 1);
      Conv ("decoder.conv_in", 64, VAE_Widths (0), 3);
      Residual ("decoder.mid_block.resnets.0", VAE_Widths (0), VAE_Widths (0));
      Gain ("decoder.mid_block.attentions.0.norm.gamma", VAE_Widths (0));
      --  Wide enough that the scores tell the positions apart: a nearly
      --  even softmax reads the same whatever its keys are.
      Conv ("decoder.mid_block.attentions.0.to_qkv", VAE_Widths (0), 3 * VAE_Widths (0), 1, Spread => 12.0);
      Conv ("decoder.mid_block.attentions.0.proj", VAE_Widths (0), VAE_Widths (0), 1);
      Residual ("decoder.mid_block.resnets.1", VAE_Widths (0), VAE_Widths (0));
      for L in 1 .. 5 loop
         for R in 1 .. 3 loop
            Residual ("decoder.up_blocks." & Img (L - 1) & ".resnets." & Img (R - 1),
                      (if R = 1 then VAE_Widths (L - 1) else VAE_Widths (L)), VAE_Widths (L));
         end loop;
         if L < 5 then
            Conv ("decoder.up_blocks." & Img (L - 1) & ".upsampler.resample.1", VAE_Widths (L), VAE_Widths (L), 3);
         end if;
      end loop;
      Gain ("decoder.norm_out.gamma", VAE_Widths (5));
      Conv ("decoder.conv_out", VAE_Widths (5), 4, 3);
      --  And the encoder: conv_in from the four channels, five levels of
      --  two blocks, the first four halving, the mid block, the head.
      Conv ("encoder.conv_in", 4, Encoder_Widths (0), 3);
      for L in 0 .. 4 loop
         Residual ("encoder.down_blocks." & Img (L) & ".resnets.0", Encoder_Widths (L), Encoder_Widths (L + 1));
         Residual ("encoder.down_blocks." & Img (L) & ".resnets.1", Encoder_Widths (L + 1), Encoder_Widths (L + 1));
         if L < 4 then
            Conv ("encoder.down_blocks." & Img (L) & ".downsampler.resample.1", Encoder_Widths (L + 1),
                  Encoder_Widths (L + 1), 3);
         end if;
      end loop;
      Residual ("encoder.mid_block.resnets.0", Encoder_Widths (5), Encoder_Widths (5));
      Gain ("encoder.mid_block.attentions.0.norm.gamma", Encoder_Widths (5));
      Conv ("encoder.mid_block.attentions.0.to_qkv", Encoder_Widths (5), 3 * Encoder_Widths (5), 1, Spread => 12.0);
      Conv ("encoder.mid_block.attentions.0.proj", Encoder_Widths (5), Encoder_Widths (5), 1);
      Residual ("encoder.mid_block.resnets.1", Encoder_Widths (5), Encoder_Widths (5));
      Gain ("encoder.norm_out.gamma", Encoder_Widths (5));
      Conv ("encoder.conv_out", Encoder_Widths (5), 128, 3);
      Conv ("quant_conv", 128, 128, 1);
      Ada.Strings.Unbounded.Append (Header, "}");
      declare
         Text   : constant String := Ada.Strings.Unbounded.To_String (Header);
         use type Interfaces.Unsigned_64;
         Length : Interfaces.Unsigned_64 := Text'Length;
         Prefix : String (1 .. 8);
      begin
         for I in Prefix'Range loop
            Prefix (I) := Character'Val (Natural (Length and 16#FF#));
            Length := Interfaces.Shift_Right (Length, 8);
         end loop;
         Create (Handle, Out_File, VAE_Path);
         String'Write (Stream (Handle), Prefix & Text & Ada.Strings.Unbounded.To_String (Data));
         Close (Handle);
      end;
   end Write_VAE;

   --  The public image command joins the independently tested encoder,
   --  denoiser, decoder and PNG writer.  A one-step 16x16 fixture proves
   --  that the coordinator passes the real files and dimensions through
   --  that complete path, rather than only testing each engine in isolation.
   procedure A_Whole_Image_Command_Writes_Its_Picture
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Opt renames Model_Runner.CLI.Options;
      package Txt renames Model_Runner.Text;
      Encoder : constant String := "obj/qwen-image-text.gguf";
      Output  : constant String := "obj/qwen-image-command.png";
      Guided  : constant String := "obj/qwen-image-guided.png";
      Cached  : constant String := "obj/qwen-image-cached.png";
      Catalog : aliased Model_Runner.Localization.Catalog;
      Screen  : Model_Runner.Presentation.Console;
      Picture : Model_Runner.Images.Raster;
      Read    : E.Error_Info;
      Old_Roles : constant Model_Runner.Backend.CPU.Role_Set :=
        Model_Runner.Backend.CPU.Integer_Activation_Roles;

      procedure Run
        (Named   : String;
         Init    : String := "";
         Guided  : Boolean := False;
         Cached  : Boolean := False;
         Count   : Positive := 1;
         Threads : Positive := 1;
         Loud    : Boolean := False)
      is
         Item   : Opt.Command;
         Status : Natural;
      begin
         Item.Kind := Opt.Command_Image;
         Item.Model_Path := Txt.To_Bounded (Path);
         Item.Prompt_Kind := Opt.Prompt_Inline;
         Item.Prompts (1) := new String'("a");
         Item.Prompt_Count := 1;
         Item.Prompt_Text := Item.Prompts (1);
         Item.Image_Out := Txt.To_Bounded (Named);
         Item.Image_Width := 16;
         Item.Image_Height := 16;
         Item.Picture_Size_Set := Init = "";
         Item.Image_Steps := 1;
         Item.Image_Steps_Set := True;
         Item.Image_Count := Count;
         Item.Text_Encoder_Path := Txt.To_Bounded (Encoder);
         Item.VAE_Path := Txt.To_Bounded (VAE_Path);
         Item.Backend := Model_Runner.Backend.Backend_CPU;
         Item.Backend_Set := True;
         Item.Threads := Threads;
         Item.No_Cache := not Cached;
         Item.Level := (if Loud then Opt.Normal else Opt.Quiet);
         if Init /= "" then
            Item.Image_Init := Txt.To_Bounded (Init);
            Item.Image_Strength := 0.5;
            Item.Image_Strength_Set := True;
         end if;
         if Guided then
            Item.Image_Negative := Txt.To_Bounded ("b");
            Item.Image_Guidance := 2.0;
         end if;
         Model_Runner.CLI.Execute.Dispatch (Item, Screen, Catalog, Status);
         Opt.Release (Item);
         Assert
           (Status = E.Exit_Success
            and then Ada.Directories.Exists (Model_Runner.PNG_Writer.Numbered (Named, 1, Count)),
            "the complete image command did not write " & Named & "; exit" & Status'Image);
      exception
         when others =>
            Opt.Release (Item);
            raise;
      end Run;
   begin
      Write_Denoiser
        (Blocks => [0], Text_Width => Tiny_Model.Embedding,
         Latent_Width => Model_Runner.Qwen_Image.Decoder.Latent_Channels);
      Write_VAE;
      Tiny_Model.Write (Encoder, Room => 512, Kind => Tiny_Model.Qwen3_VL);
      if Ada.Directories.Exists (Output) then
         Ada.Directories.Delete_File (Output);
      end if;

      Model_Runner.Localization.Open
        (Catalog, Model_Runner.Platform.Catalog_Path, "en");
      Model_Runner.Presentation.Open
        (Screen, Catalog'Unchecked_Access, Opt.Color_Never,
         (Output_Is_Terminal => False, Error_Is_Terminal => False,
          Input_Is_Terminal => False, Colour_Suppressed => True),
         Opt.Quiet);
      Run (Output);
      --  This second pass draws from the first picture, takes two workers,
      --  guides away from a negative prompt, numbers two outputs and keeps
      --  both prompt rows.  The third reads those rows back.
      Run (Guided, Init => Output, Guided => True, Cached => True,
           Count => 2, Threads => 2, Loud => True);
      Run (Cached, Guided => True, Cached => True);

      Model_Runner.Images.Load (Output, Picture, Read);
      Assert (E.Is_Ok (Read) and then Picture.Width = 16 and then Picture.Height = 16,
              "the complete image command wrote no readable 16x16 picture: " & E.Error_Code'Image (Read.Code));
      Model_Runner.Images.Free (Picture);
      Model_Runner.Backend.CPU.Use_Integer_Activations (Old_Roles);
   exception
      when others =>
         Model_Runner.Images.Free (Picture);
         Model_Runner.Backend.CPU.Use_Integer_Activations (Old_Roles);
         raise;
   end A_Whole_Image_Command_Writes_Its_Picture;

   --  The VAE decoder computed plainly in binary64, from the weights
   --  written, each activation a plane a channel, as the reference
   --  implementation's description has it (stable-diffusion.cpp's
   --  wan_vae.hpp): nothing of the engine's.
   procedure Reference_Decode (Latent : N.Real_Array; Rows, Columns : Positive; Answer : out N.Wide_Real_Array) is
      use Ada.Numerics.Long_Elementary_Functions;
      type Planes is array (Natural range <>, Natural range <>, Natural range <>) of Long_Float;
      Means : constant array (0 .. 63) of Long_Float :=
        [0.5126, 0.7721, -0.0631, 1.3506, -0.7855, -2.1025, -0.3458, 1.3722,
         1.8873, -1.7177, -0.6510, 0.2732, 0.7562, -0.6163, -1.0277, 3.8363,
         2.0210, 0.0472, 0.9320, 2.0087, 2.4954, -0.1391, -1.4249, 1.8464,
         -0.5236, 1.2826, 3.7046, -1.3035, 2.7286, -1.4518, -1.9036, -1.9955,
         -0.0342, -1.0265, -0.7636, 3.0555, 0.0746, -3.0751, -0.1076, 1.7376,
         -1.0914, -1.9435, -0.2784, -1.3680, 0.4809, -0.4433, 0.3764, 0.5729,
         -2.0595, 1.0960, -1.3260, -2.0211, -5.0179, 0.5275, 4.0162, 1.8505,
         0.3026, 1.9373, 1.4937, 0.2632, 0.5547, -1.7121, -0.1562, 0.0304];
      Deviations : constant array (0 .. 63) of Long_Float :=
        [3.2001, 3.2936, 3.4321, 3.0091, 3.1061, 4.0379, 4.0705, 3.7910,
         3.0785, 3.6500, 3.9308, 3.0904, 2.8778, 3.7675, 3.7320, 5.0756,
         3.2864, 4.0397, 3.1317, 4.0443, 2.9249, 3.9454, 3.0988, 4.2489,
         3.4896, 3.8513, 3.9323, 3.4719, 3.7498, 4.2830, 3.5694, 4.2467,
         3.9037, 3.2947, 5.0770, 3.5075, 3.2700, 3.4767, 2.8063, 5.1125,
         3.5327, 4.7833, 3.1286, 4.1819, 3.8527, 3.8312, 3.5605, 4.3875,
         3.9624, 4.0168, 3.5643, 4.0550, 5.5614, 4.2963, 4.4080, 3.4959,
         3.8747, 3.7608, 3.5735, 3.1490, 3.7662, 3.6746, 3.4563, 3.8161];

      --  An element of a tensor written, read in place: Element would copy
      --  the whole tensor for every element.
      function W (Name : String; Index : Natural) return Long_Float
      is (Long_Float (Written.Constant_Reference (Name) (N.Element_Count (Index))));

      function Img (V : Natural) return String is (Ada.Strings.Fixed.Trim (V'Image, Ada.Strings.Left));

      --  A convolution of side Size, zero past the edges, and its bias.
      function Conv (Name : String; X : Planes; Outs, Size : Positive) return Planes is
         Ins  : constant Natural := X'Length (1);
         H    : constant Natural := X'Length (2);
         Wd   : constant Natural := X'Length (3);
         Half : constant Integer := Size / 2;
         Y    : Planes (0 .. Outs - 1, 0 .. H - 1, 0 .. Wd - 1);
      begin
         for O in 0 .. Outs - 1 loop
            for R in 0 .. H - 1 loop
               for C in 0 .. Wd - 1 loop
                  declare
                     Sum : Long_Float := W (Name & ".bias", O);
                  begin
                     for I in 0 .. Ins - 1 loop
                        for DY in 0 .. Size - 1 loop
                           for DX in 0 .. Size - 1 loop
                              declare
                                 SY : constant Integer := R + DY - Half;
                                 SX : constant Integer := C + DX - Half;
                              begin
                                 if SY in 0 .. H - 1 and then SX in 0 .. Wd - 1 then
                                    Sum := Sum + W (Name & ".weight", ((O * Ins + I) * Size + DY) * Size + DX)
                                      * X (I, SY, SX);
                                 end if;
                              end;
                           end loop;
                        end loop;
                     end loop;
                     Y (O, R, C) := Sum;
                  end;
               end loop;
            end loop;
         end loop;
         return Y;
      end Conv;

      --  Normalized over the channels at each pixel, times the gain;
      --  SiLU after where asked.
      function Norm (Name : String; X : Planes; Silu : Boolean := True) return Planes is
         Y : Planes (X'Range (1), X'Range (2), X'Range (3));
      begin
         for R in X'Range (2) loop
            for C in X'Range (3) loop
               declare
                  Sum : Long_Float := 0.0;
               begin
                  for I in X'Range (1) loop
                     Sum := Sum + X (I, R, C) ** 2;
                  end loop;
                  for I in X'Range (1) loop
                     declare
                        V : constant Long_Float := X (I, R, C) / Sqrt (Sum / Long_Float (X'Length (1)) + 1.0E-12)
                          * W (Name, I);
                     begin
                        Y (I, R, C) := (if Silu then V / (1.0 + Exp (-V)) else V);
                     end;
                  end loop;
               end;
            end loop;
         end loop;
         return Y;
      end Norm;

      function Residual (Name : String; X : Planes; Outs : Positive) return Planes is
         A : constant Planes := Conv (Name & ".conv1", Norm (Name & ".norm1.gamma", X), Outs, 3);
         Y : Planes := Conv (Name & ".conv2", Norm (Name & ".norm2.gamma", A), Outs, 3);
      begin
         if X'Length (1) /= Outs then
            declare
               Short : constant Planes := Conv (Name & ".conv_shortcut", X, Outs, 1);
            begin
               for I in Y'Range (1) loop
                  for R in Y'Range (2) loop
                     for C in Y'Range (3) loop
                        Y (I, R, C) := Y (I, R, C) + Short (I, R, C);
                     end loop;
                  end loop;
               end loop;
            end;
         else
            for I in Y'Range (1) loop
               for R in Y'Range (2) loop
                  for C in Y'Range (3) loop
                     Y (I, R, C) := Y (I, R, C) + X (I, R, C);
                  end loop;
               end loop;
            end loop;
         end if;
         return Y;
      end Residual;

      --  The mid block's attention: one head over every pixel.
      function Attention (X : Planes) return Planes is
         Ch : constant Natural := X'Length (1);
         P  : constant Natural := X'Length (2) * X'Length (3);
         QKV : constant Planes := Conv ("decoder.mid_block.attentions.0.to_qkv",
                                        Norm ("decoder.mid_block.attentions.0.norm.gamma", X, Silu => False), 3 * Ch,
                                        1);
         A  : Planes (X'Range (1), X'Range (2), X'Range (3));
         Wd : constant Natural := X'Length (3);
      begin
         for Query in 0 .. P - 1 loop
            declare
               Score : array (0 .. P - 1) of Long_Float;
               Most  : Long_Float := Long_Float'First;
               Sum   : Long_Float := 0.0;
            begin
               for Key in 0 .. P - 1 loop
                  Score (Key) := 0.0;
                  for I in 0 .. Ch - 1 loop
                     Score (Key) :=
                       Score (Key) + QKV (I, Query / Wd, Query mod Wd) * QKV (Ch + I, Key / Wd, Key mod Wd);
                  end loop;
                  Score (Key) := Score (Key) / Sqrt (Long_Float (Ch));
                  Most := Long_Float'Max (Most, Score (Key));
               end loop;
               for Key in 0 .. P - 1 loop
                  Score (Key) := Exp (Score (Key) - Most);
                  Sum := Sum + Score (Key);
               end loop;
               for I in 0 .. Ch - 1 loop
                  A (I, Query / Wd, Query mod Wd) := 0.0;
                  for Key in 0 .. P - 1 loop
                     A (I, Query / Wd, Query mod Wd) :=
                       A (I, Query / Wd, Query mod Wd) + Score (Key) / Sum * QKV (2 * Ch + I, Key / Wd, Key mod Wd);
                  end loop;
               end loop;
            end;
         end loop;
         declare
            Y : Planes := Conv ("decoder.mid_block.attentions.0.proj", A, Ch, 1);
         begin
            for I in Y'Range (1) loop
               for R in Y'Range (2) loop
                  for C in Y'Range (3) loop
                     Y (I, R, C) := Y (I, R, C) + X (I, R, C);
                  end loop;
               end loop;
            end loop;
            return Y;
         end;
      end Attention;

      --  The weightless shortcut, as the reference writes it: the channels
      --  repeated, viewed as (out, frames, 2, 2), the last frame kept.
      function Duplicated (X : Planes; Outs, Frames : Positive) return Planes is
         Repeats : constant Natural := Outs * Frames * 4 / X'Length (1);
         Y : Planes (0 .. Outs - 1, 0 .. 2 * X'Length (2) - 1, 0 .. 2 * X'Length (3) - 1);
      begin
         for C in 0 .. Outs - 1 loop
            for R in X'Range (2) loop
               for Col in X'Range (3) loop
                  for A in 0 .. 1 loop
                     for B_Side in 0 .. 1 loop
                        declare
                           Repeated : constant Natural := ((C * Frames + (Frames - 1)) * 2 + A) * 2 + B_Side;
                        begin
                           Y (C, 2 * R + A, 2 * Col + B_Side) := X (Repeated / Repeats, R, Col);
                        end;
                     end loop;
                  end loop;
               end loop;
            end loop;
         end loop;
         return Y;
      end Duplicated;

      function Level (L : Positive; X : Planes) return Planes is
         Lead : constant String := "decoder.up_blocks." & Img (L - 1) & ".";
         Outs : constant Positive := VAE_Widths (L);
         Y1 : constant Planes := Residual (Lead & "resnets.0", X, Outs);
         Y2 : constant Planes := Residual (Lead & "resnets.1", Y1, Outs);
         Y3 : constant Planes := Residual (Lead & "resnets.2", Y2, Outs);
      begin
         if L = 5 then
            return Y3;
         end if;
         declare
            Big : Planes (Y3'Range (1), 0 .. 2 * Y3'Length (2) - 1, 0 .. 2 * Y3'Length (3) - 1);
         begin
            for I in Big'Range (1) loop
               for R in Big'Range (2) loop
                  for C in Big'Range (3) loop
                     Big (I, R, C) := Y3 (I, R / 2, C / 2);
                  end loop;
               end loop;
            end loop;
            declare
               Up    : Planes := Conv (Lead & "upsampler.resample.1", Big, Outs, 3);
               Short : constant Planes := Duplicated (X, Outs, (if L <= 3 then 2 else 1));
            begin
               for I in Up'Range (1) loop
                  for R in Up'Range (2) loop
                     for C in Up'Range (3) loop
                        Up (I, R, C) := Up (I, R, C) + Short (I, R, C);
                     end loop;
                  end loop;
               end loop;
               return Up;
            end;
         end;
      end Level;

      Z : Planes (0 .. 63, 0 .. Rows - 1, 0 .. Columns - 1);
   begin
      for C in 0 .. 63 loop
         for R in 0 .. Rows - 1 loop
            for Col in 0 .. Columns - 1 loop
               Z (C, R, Col) := Long_Float (Latent (Latent'First + N.Element_Count ((C * Rows + R) * Columns + Col)))
                 * Deviations (C) + Means (C);
            end loop;
         end loop;
      end loop;
      declare
         X0 : constant Planes := Conv ("decoder.conv_in", Conv ("post_quant_conv", Z, 64, 1), VAE_Widths (0), 3);
         X1 : constant Planes :=
           Residual ("decoder.mid_block.resnets.1",
                     Attention (Residual ("decoder.mid_block.resnets.0", X0, VAE_Widths (0))), VAE_Widths (0));
         L5 : constant Planes := Level (5, Level (4, Level (3, Level (2, Level (1, X1)))));
         Out_P : constant Planes := Conv ("decoder.conv_out", Norm ("decoder.norm_out.gamma", L5), 4, 3);
         Pixels : constant Natural := Out_P'Length (2) * Out_P'Length (3);
      begin
         for C in 0 .. 3 loop
            for R in Out_P'Range (2) loop
               for Col in Out_P'Range (3) loop
                  Answer (Answer'First + N.Element_Count (C * Pixels + R * Out_P'Length (3) + Col)) :=
                    N.Wide_Real (Out_P (C, R, Col));
               end loop;
            end loop;
         end loop;
      end;
   end Reference_Decode;

   --  A latent decoded is the plain binary64 computation of the same
   --  decoder: unnormalized, the mid block, five levels doubling four
   --  times with the shortcut Wan's temporal factor lays out, the head.
   procedure A_Latent_Decodes_As_The_Plain_Computation (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package Dec renames Model_Runner.Qwen_Image.Decoder;
      Grid_Rows    : constant := 2;
      Grid_Columns : constant := 3;
      Latent  : N.Real_Array (0 .. 64 * Grid_Rows * Grid_Columns - 1);
      Picture : N.Real_Array (0 .. 4 * 256 * Grid_Rows * Grid_Columns - 1);
      Wanted  : N.Wide_Real_Array (Picture'Range);
      Decoder : Dec.Picture_Decoder;
      Status  : E.Error_Info;
      Seed    : Natural := 3;
      Worst, Largest : Long_Float := 0.0;
   begin
      for Value of Latent loop
         Seed := (Seed * 1_103 + 12_345) mod 65_521;
         Value := N.Real (Seed mod 401 - 200) / 150.0;
      end loop;
      Write_VAE;
      Dec.Open (Decoder, VAE_Path, Status);
      Assert (E.Is_Ok (Status), "the decoder did not open: " & E.Error_Code'Image (Status.Code));
      Dec.Decode (Decoder, Latent, Grid_Rows, Grid_Columns, null, Picture, Status);
      --  Closed before anything is asserted, so a failure leaves the file
      --  free for the tests that write it again.
      Dec.Close (Decoder);
      Assert (E.Is_Ok (Status), "the latent was not decoded: " & E.Error_Code'Image (Status.Code));
      Reference_Decode (Latent, Grid_Rows, Grid_Columns, Wanted);
      for Index in Picture'Range loop
         Worst := Long_Float'Max (Worst, abs (Long_Float (Picture (Index)) - Long_Float (Wanted (Index))));
         Largest := Long_Float'Max (Largest, abs Long_Float (Wanted (Index)));
      end loop;
      Assert (Largest > 1.0E-3 and then Worst <= 1.0E-4 * Largest,
              "a decoded picture differs from the plain computation by" & Worst'Image & " of" & Largest'Image);
   end A_Latent_Decodes_As_The_Plain_Computation;

   --  The VAE encoder computed plainly in binary64 from the weights written,
   --  as stable-diffusion.cpp's wan_vae.hpp describes it: a 3x3 of stride
   --  two over the picture padded a pixel right and below, the level's
   --  input averaged over each 2x2 into the halved pixels' channels behind
   --  a frame of zeros where the level halves time too, the mean's half of
   --  quant_conv's answer, normalized. Nothing of the engine's.
   procedure Reference_Encode (Picture : N.Real_Array; Height, Width : Positive; Answer : out N.Wide_Real_Array) is
      use Ada.Numerics.Long_Elementary_Functions;
      package Dec renames Model_Runner.Qwen_Image.Decoder;
      type Planes is array (Natural range <>, Natural range <>, Natural range <>) of Long_Float;

      function W (Name : String; Index : Natural) return Long_Float
      is (Long_Float (Written.Constant_Reference (Name) (N.Element_Count (Index))));

      function Img (V : Natural) return String is (Ada.Strings.Fixed.Trim (V'Image, Ada.Strings.Left));

      --  Side Size, stride Step: a stride of one pads a pixel all round
      --  for a 3x3, a stride of two only right and below.
      function Conv (Name : String; X : Planes; Outs, Size : Positive; Step : Positive := 1) return Planes is
         Ins  : constant Natural := X'Length (1);
         H    : constant Natural := X'Length (2);
         Wd   : constant Natural := X'Length (3);
         Lead : constant Integer := (if Step = 1 then Size / 2 else 0);
         Y    : Planes (0 .. Outs - 1, 0 .. H / Step - 1, 0 .. Wd / Step - 1);
      begin
         for O in Y'Range (1) loop
            for R in Y'Range (2) loop
               for C in Y'Range (3) loop
                  declare
                     Sum : Long_Float := W (Name & ".bias", O);
                  begin
                     for I in 0 .. Ins - 1 loop
                        for DY in 0 .. Size - 1 loop
                           for DX in 0 .. Size - 1 loop
                              declare
                                 SY : constant Integer := Step * R + DY - Lead;
                                 SX : constant Integer := Step * C + DX - Lead;
                              begin
                                 if SY in 0 .. H - 1 and then SX in 0 .. Wd - 1 then
                                    Sum := Sum + W (Name & ".weight", ((O * Ins + I) * Size + DY) * Size + DX)
                                      * X (I, SY, SX);
                                 end if;
                              end;
                           end loop;
                        end loop;
                     end loop;
                     Y (O, R, C) := Sum;
                  end;
               end loop;
            end loop;
         end loop;
         return Y;
      end Conv;

      function Norm (Name : String; X : Planes; Silu : Boolean := True) return Planes is
         Y : Planes (X'Range (1), X'Range (2), X'Range (3));
      begin
         for R in X'Range (2) loop
            for C in X'Range (3) loop
               declare
                  Sum : Long_Float := 0.0;
               begin
                  for I in X'Range (1) loop
                     Sum := Sum + X (I, R, C) ** 2;
                  end loop;
                  for I in X'Range (1) loop
                     declare
                        V : constant Long_Float := X (I, R, C) / Sqrt (Sum / Long_Float (X'Length (1)) + 1.0E-12)
                          * W (Name, I);
                     begin
                        Y (I, R, C) := (if Silu then V / (1.0 + Exp (-V)) else V);
                     end;
                  end loop;
               end;
            end loop;
         end loop;
         return Y;
      end Norm;

      function Sum_Of (A, B_Side : Planes) return Planes is
         Y : Planes := A;
      begin
         for I in Y'Range (1) loop
            for R in Y'Range (2) loop
               for C in Y'Range (3) loop
                  Y (I, R, C) := Y (I, R, C) + B_Side (I, R, C);
               end loop;
            end loop;
         end loop;
         return Y;
      end Sum_Of;

      function Residual (Name : String; X : Planes; Outs : Positive) return Planes is
         A : constant Planes := Conv (Name & ".conv1", Norm (Name & ".norm1.gamma", X), Outs, 3);
         Y : constant Planes := Conv (Name & ".conv2", Norm (Name & ".norm2.gamma", A), Outs, 3);
      begin
         return Sum_Of (Y, (if X'Length (1) /= Outs then Conv (Name & ".conv_shortcut", X, Outs, 1) else X));
      end Residual;

      function Attention (X : Planes) return Planes is
         Ch : constant Natural := X'Length (1);
         P  : constant Natural := X'Length (2) * X'Length (3);
         QKV : constant Planes := Conv ("encoder.mid_block.attentions.0.to_qkv",
                                        Norm ("encoder.mid_block.attentions.0.norm.gamma", X, Silu => False), 3 * Ch,
                                        1);
         A  : Planes (X'Range (1), X'Range (2), X'Range (3));
         Wd : constant Natural := X'Length (3);
      begin
         for Query in 0 .. P - 1 loop
            declare
               Score : array (0 .. P - 1) of Long_Float;
               Most  : Long_Float := Long_Float'First;
               Sum   : Long_Float := 0.0;
            begin
               for Key in 0 .. P - 1 loop
                  Score (Key) := 0.0;
                  for I in 0 .. Ch - 1 loop
                     Score (Key) :=
                       Score (Key) + QKV (I, Query / Wd, Query mod Wd) * QKV (Ch + I, Key / Wd, Key mod Wd);
                  end loop;
                  Score (Key) := Score (Key) / Sqrt (Long_Float (Ch));
                  Most := Long_Float'Max (Most, Score (Key));
               end loop;
               for Key in 0 .. P - 1 loop
                  Score (Key) := Exp (Score (Key) - Most);
                  Sum := Sum + Score (Key);
               end loop;
               for I in 0 .. Ch - 1 loop
                  A (I, Query / Wd, Query mod Wd) := 0.0;
                  for Key in 0 .. P - 1 loop
                     A (I, Query / Wd, Query mod Wd) :=
                       A (I, Query / Wd, Query mod Wd) + Score (Key) / Sum * QKV (2 * Ch + I, Key / Wd, Key mod Wd);
                  end loop;
               end loop;
            end;
         end loop;
         return Sum_Of (Conv ("encoder.mid_block.attentions.0.proj", A, Ch, 1), X);
      end Attention;

      --  The weightless shortcut, as the reference writes it: frames of
      --  zeros before the picture where Frames is two, each 2x2 cell's
      --  elements laid out channel, frame, row, column, each out channel
      --  the mean of its run of them.
      function Averaged (X : Planes; Outs, Frames : Positive) return Planes is
         Group : constant Natural := X'Length (1) * Frames * 4 / Outs;
         Y     : Planes (0 .. Outs - 1, 0 .. X'Length (2) / 2 - 1, 0 .. X'Length (3) / 2 - 1);
      begin
         for O in Y'Range (1) loop
            for R in Y'Range (2) loop
               for C in Y'Range (3) loop
                  declare
                     Sum : Long_Float := 0.0;
                  begin
                     for K in O * Group .. O * Group + Group - 1 loop
                        declare
                           Column  : constant Natural := K mod 2;
                           Row     : constant Natural := K / 2 mod 2;
                           Frame   : constant Natural := K / 4 mod Frames;
                           Channel : constant Natural := K / (4 * Frames);
                        begin
                           if Frame = Frames - 1 then
                              Sum := Sum + X (Channel, 2 * R + Row, 2 * C + Column);
                           end if;
                        end;
                     end loop;
                     Y (O, R, C) := Sum / Long_Float (Group);
                  end;
               end loop;
            end loop;
         end loop;
         return Y;
      end Averaged;

      function Level (L : Natural; X : Planes) return Planes is
         Lead : constant String := "encoder.down_blocks." & Img (L) & ".";
         Outs : constant Positive := Encoder_Widths (L + 1);
         Y    : constant Planes := Residual (Lead & "resnets.1", Residual (Lead & "resnets.0", X, Outs), Outs);
      begin
         if L = 4 then
            return Sum_Of (Y, X);
         end if;
         return Sum_Of (Conv (Lead & "downsampler.resample.1", Y, Outs, 3, Step => 2),
                        Averaged (X, Outs, (if L in 1 .. 3 then 2 else 1)));
      end Level;

      P : Planes (0 .. 3, 0 .. Height - 1, 0 .. Width - 1);
   begin
      for C in 0 .. 3 loop
         for R in 0 .. Height - 1 loop
            for Col in 0 .. Width - 1 loop
               P (C, R, Col) := Long_Float (Picture (Picture'First + N.Element_Count ((C * Height + R) * Width + Col)));
            end loop;
         end loop;
      end loop;
      declare
         X0 : constant Planes := Conv ("encoder.conv_in", P, Encoder_Widths (0), 3);
         L4 : constant Planes := Level (4, Level (3, Level (2, Level (1, Level (0, X0)))));
         M  : constant Planes :=
           Residual ("encoder.mid_block.resnets.1",
                     Attention (Residual ("encoder.mid_block.resnets.0", L4, Encoder_Widths (5))), Encoder_Widths (5));
         Q_Out : constant Planes :=
           Conv ("quant_conv", Conv ("encoder.conv_out", Norm ("encoder.norm_out.gamma", M), 128, 3), 128, 1);
         Cells : constant Natural := Q_Out'Length (2) * Q_Out'Length (3);
      begin
         for C in 0 .. 63 loop
            for R in Q_Out'Range (2) loop
               for Col in Q_Out'Range (3) loop
                  Answer (Answer'First + N.Element_Count (C * Cells + R * Q_Out'Length (3) + Col)) :=
                    N.Wide_Real ((Q_Out (C, R, Col) - Long_Float (Dec.Latent_Means (C)))
                                 / Long_Float (Dec.Latent_Deviations (C)));
               end loop;
            end loop;
         end loop;
      end;
   end Reference_Encode;

   --  A picture encoded is the plain binary64 computation of the same
   --  encoder, alone and across a pool.
   procedure A_Picture_Encodes_As_The_Plain_Computation (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package Dec renames Model_Runner.Qwen_Image.Decoder;
      Height  : constant := 32;
      Width   : constant := 48;
      Picture : N.Real_Array (0 .. 4 * Height * Width - 1);
      Latent  : N.Real_Array (0 .. 64 * (Height / 16) * (Width / 16) - 1);
      Wanted  : N.Wide_Real_Array (Latent'Range);
      VAE     : Dec.Picture_Decoder;
      Status  : E.Error_Info;
      Seed    : Natural := 5;
      Wrong   : Ada.Strings.Unbounded.Unbounded_String;
   begin
      for Value of Picture loop
         Seed := (Seed * 1_103 + 12_345) mod 65_521;
         Value := N.Real (Seed mod 401 - 200) / 200.0;
      end loop;
      Write_VAE;
      Reference_Encode (Picture, Height, Width, Wanted);
      Dec.Open (VAE, VAE_Path, Status, Encoder => True);
      Assert (E.Is_Ok (Status) and then Dec.Can_Encode (VAE),
              "the encoder did not open: " & E.Error_Code'Image (Status.Code));
      for Shared in Boolean loop
         declare
            Team : aliased Model_Runner.Backend.CPU.Pool (3);
            Worst, Largest : Long_Float := 0.0;
         begin
            Model_Runner.Backend.CPU.Open (Team);
            Dec.Encode (VAE, Picture, Height, Width, (if Shared then Team'Unchecked_Access else null), Latent, Status);
            Model_Runner.Backend.CPU.Close (Team);
            --  Before the normalization, which moves every value by its
            --  channel's mean and would drown what the encoder made.
            for Index in Latent'Range loop
               declare
                  Channel : constant Natural := Natural (Index / (Latent'Length / 64));
                  Spread  : constant Long_Float := Long_Float (Dec.Latent_Deviations (Channel));
               begin
                  Worst := Long_Float'Max
                    (Worst, abs (Long_Float (Latent (Index)) - Long_Float (Wanted (Index))) * Spread);
                  Largest := Long_Float'Max (Largest, abs (Long_Float (Wanted (Index)) * Spread
                                                           + Long_Float (Dec.Latent_Means (Channel))));
               end;
            end loop;
            if E.Is_Error (Status) or else Largest <= 1.0E-3 or else Worst > 1.0E-5 * Largest then
               Wrong := Ada.Strings.Unbounded.To_Unbounded_String
                 ("an encoded picture (pool " & Shared'Image & ") differs from the plain computation by"
                  & Worst'Image & " of" & Largest'Image & ", " & E.Error_Code'Image (Status.Code));
            end if;
         end;
      end loop;
      Dec.Close (VAE);
      Assert (Ada.Strings.Unbounded.Length (Wrong) = 0, Ada.Strings.Unbounded.To_String (Wrong));
   end A_Picture_Encodes_As_The_Plain_Computation;

   --  A latent decoded a stripe of rows at a time, each with its halo of
   --  rows either side, is the latent decoded whole: one-row stripes over
   --  thirty-four rows, every stripe past the first and before the last
   --  cut off from the picture's edges, on the processor.
   procedure Stripes_Decode_As_The_Whole (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package Dec renames Model_Runner.Qwen_Image.Decoder;
      Grid_Rows    : constant := 34;
      Grid_Columns : constant := 2;
      Latent  : N.Real_Array (0 .. 64 * Grid_Rows * Grid_Columns - 1);
      Whole, Striped : N.Real_Array (0 .. 4 * 256 * Grid_Rows * Grid_Columns - 1);
      Decoder : Dec.Picture_Decoder;
      Status  : E.Error_Info;
      Seed    : Natural := 5;
      Worst, Largest : Long_Float := 0.0;
   begin
      for Value of Latent loop
         Seed := (Seed * 1_103 + 12_345) mod 65_521;
         Value := N.Real (Seed mod 401 - 200) / 150.0;
      end loop;
      Write_VAE;
      Dec.Open (Decoder, VAE_Path, Status);
      if E.Is_Ok (Status) then
         Dec.Decode (Decoder, Latent, Grid_Rows, Grid_Columns, null, Whole, Status);
      end if;
      if E.Is_Ok (Status) then
         Dec.Set_Stripes (Bytes => 1);
         Dec.Decode (Decoder, Latent, Grid_Rows, Grid_Columns, null, Striped, Status);
         Dec.Set_Stripes;
      end if;
      Dec.Close (Decoder);
      Assert (E.Is_Ok (Status), "the latent was not decoded: " & E.Error_Code'Image (Status.Code));
      for Index in Whole'Range loop
         Worst := Long_Float'Max (Worst, abs (Long_Float (Striped (Index)) - Long_Float (Whole (Index))));
         Largest := Long_Float'Max (Largest, abs Long_Float (Whole (Index)));
      end loop;
      Assert (Largest > 1.0E-3 and then Worst <= 1.0E-6 * Largest,
              "a picture decoded in stripes differs from the whole by" & Worst'Image & " of" & Largest'Image);
   exception
      when others =>
         Dec.Set_Stripes;
         raise;
   end Stripes_Decode_As_The_Whole;

   --  A picture written as PNG reads back as the same pixels, with alpha
   --  or without: its rows, its checksums and its deflated stream are what
   --  a reader takes.
   procedure A_PNG_Reads_Back_As_Written (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      use type B.Byte;
      use type B.Byte_Count;
      use type B.Byte_Array_Access;
      Width  : constant := 37;
      Height : constant := 23;
   begin
      for Channels in Model_Runner.PNG_Writer.Channel_Count loop
         declare
            Pixels : B.Byte_Array (0 .. B.Byte_Count (Width * Height * Channels) - 1);
            File   : B.Byte_Array_Access;
            Back   : Model_Runner.Images.Raster;
            Status : E.Error_Info;
         begin
            for Index in Pixels'Range loop
               Pixels (Index) := B.Byte ((Natural (Index) * 7 + Natural (Index) / 13) mod 256);
            end loop;
            Model_Runner.PNG_Writer.Encode (Width, Height, Channels, Pixels, File, Status);
            Assert (E.Is_Ok (Status) and then File /= null, "the picture was not encoded");
            Model_Runner.Images.Decode (File.all, "written", Back, Status);
            Assert (E.Is_Ok (Status), "the written picture did not read back: " & E.Error_Code'Image (Status.Code));
            Assert (Back.Width = Width and then Back.Height = Height, "the picture read back another size");
            for Pixel in 0 .. Width * Height - 1 loop
               for C in 0 .. 2 loop
                  if Channels = 3 then
                     Assert (Back.Pixels (B.Byte_Count (3 * Pixel + C)) = Pixels (B.Byte_Count (3 * Pixel + C)),
                             "a pixel read back otherwise than written");
                  end if;
               end loop;
            end loop;
            B.Free (File);
            Model_Runner.Images.Free (Back);
         end;
      end loop;
   end A_PNG_Reads_Back_As_Written;

   --  A decoded picture's planes become bytes as the reference makes them:
   --  (x + 1) / 2, held to nought and one, times 255 and cut, a pixel's
   --  red, green, blue and alpha together.
   procedure Planes_Become_Bytes_As_The_References (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      use type B.Byte_Array;
      package Dec renames Model_Runner.Qwen_Image.Decoder;
      --  Two pixels, each channel's plane in turn.
      Planes : constant N.Real_Array (0 .. 7) := [-1.0, 1.0, 0.0, 3.0, -2.0, 0.999, 0.002, -0.5];
   begin
      Assert (Dec.To_Pixels (Planes, 2) = [0, 127, 0, 127, 255, 255, 254, 63],
              "the planes did not become the reference's bytes");
   end Planes_Become_Bytes_As_The_References;

   --  The same step with the device open: its products and its attention
   --  there -- the prompt's rows causal, the image's over every key -- the
   --  rest here, and the plain computation still, to the half precision the
   --  device's tiles read their operands in. Nothing to ask where no device
   --  opens.
   procedure A_Step_On_The_Device_Is_The_Plain_Computation (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package Device renames Model_Runner.Backend.Device;
      --  Past 128 rows; and a prompt of the eight to fifteen queries the
      --  tiled kernel takes, which reads the cache's binary32 rows where
      --  the image's queries read its halves, so both must be written.
      Grid_Rows    : constant := 11;
      Grid_Columns : constant := 12;
      Text_Rows    : constant := 9;
      Model  : Q.Denoiser;
      Status : E.Error_Info;
      Latent : N.Real_Array (0 .. Latent_Channels * Grid_Rows * Grid_Columns - 1);
      Text   : N.Real_Array (0 .. Text_Rows * Context - 1);
      Answer : N.Real_Array (Latent'Range);
      Wanted : N.Wide_Real_Array (Latent'Range);
      Seed   : Natural := 77;
      Worst, Largest : Long_Float := 0.0;
      Ready  : Boolean;
   begin
      Device.Open (Ready);
      if not Ready then
         return;
      end if;
      for Value of Latent loop
         Seed := (Seed * 1_103 + 12_345) mod 65_521;
         Value := N.Real (Seed mod 401 - 200) / 100.0;
      end loop;
      for Value of Text loop
         Seed := (Seed * 1_103 + 12_345) mod 65_521;
         Value := N.Real (Seed mod 401 - 200) / 50.0;
      end loop;
      Write_Denoiser (Blocks => [0, 1], Eight => True);
      Q.Open (Model, Path, Status, Panels => False);
      Assert (E.Is_Ok (Status), "the denoiser did not open");
      --  Across a pool, so the rows put into the cache are put a share at a
      --  time, each where its own rows go: shares of four or five rows, so
      --  the prompt's are cut between several.
      declare
         Team : aliased Model_Runner.Backend.CPU.Pool (31);
      begin
         Model_Runner.Backend.CPU.Open (Team);
         Q.Velocity (Model, Latent, Grid_Rows, Grid_Columns, 500.0, Text, Text_Rows, Team'Unchecked_Access, Answer,
                     Status);
         Model_Runner.Backend.CPU.Close (Team);
      end;
      Q.Close (Model);
      Device.Close;
      Assert (E.Is_Ok (Status), "the step on the device failed: " & E.Error_Code'Image (Status.Code));
      Reference_Velocity (Latent, Grid_Rows, Grid_Columns, 500.0, Text, Text_Rows, 2, Wanted);
      for Index in Answer'Range loop
         Worst := Long_Float'Max (Worst, abs (Long_Float (Answer (Index)) - Long_Float (Wanted (Index))));
         Largest := Long_Float'Max (Largest, abs Long_Float (Wanted (Index)));
      end loop;
      --  Within a fifth of a percent: the halves the matrix attention
      --  reads leave it at 0.064 of one, a prompt attending to keys never
      --  written moved it past one, and to some of its keys put in the
      --  wrong rows to 0.26.
      Assert (Largest > 1.0E-3 and then Worst <= 2.0E-3 * Largest,
              "a step on the device differs from the plain computation by" & Worst'Image & " of" & Largest'Image);
   end A_Step_On_The_Device_Is_The_Plain_Computation;

   --  The same latent decoded with the device open, its convolutions there:
   --  the plain computation still, to the half precision the device's tiles
   --  read their operands in. Nothing to ask where no device opens.
   procedure A_Latent_Decodes_On_The_Device_As_The_Plain_Computation
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Dec renames Model_Runner.Qwen_Image.Decoder;
      Grid_Rows    : constant := 2;
      Grid_Columns : constant := 3;
      Latent  : N.Real_Array (0 .. 64 * Grid_Rows * Grid_Columns - 1);
      Picture : N.Real_Array (0 .. 4 * 256 * Grid_Rows * Grid_Columns - 1);
      In_Bands : N.Real_Array (Picture'Range) := [others => 0.0];
      Wanted  : N.Wide_Real_Array (Picture'Range);
      Decoder : Dec.Picture_Decoder;
      Status  : E.Error_Info;
      Seed    : Natural := 3;
      Worst, Largest, Banded : Long_Float := 0.0;
      Ready   : Boolean;
   begin
      Model_Runner.Backend.Device.Open (Ready);
      if not Ready then
         return;
      end if;
      for Value of Latent loop
         Seed := (Seed * 1_103 + 12_345) mod 65_521;
         Value := N.Real (Seed mod 401 - 200) / 150.0;
      end loop;
      Write_VAE;
      Dec.Open (Decoder, VAE_Path, Status);
      Assert (E.Is_Ok (Status), "the decoder did not open");
      Dec.Decode (Decoder, Latent, Grid_Rows, Grid_Columns, null, Picture, Status);
      --  Its last 3x3 left its answers where the device wrote them, for the
      --  host to put from there.
      Assert (Model_Runner.Backend.Device.Kept_Answer /= System.Null_Address,
              "the head's 3x3 did not leave its answers on the device");
      --  And a band of one row: every 3x3 runs as bands two at a time, one
      --  laid out and put while the other runs, as a large picture's do.
      if E.Is_Ok (Status) then
         Dec.Set_Band_Rows (1);
         Dec.Decode (Decoder, Latent, Grid_Rows, Grid_Columns, null, In_Bands, Status);
         Dec.Set_Band_Rows;
      end if;
      Dec.Close (Decoder);
      Model_Runner.Backend.Device.Close;
      Assert (E.Is_Ok (Status), "the latent was not decoded on the device: " & E.Error_Code'Image (Status.Code));
      Reference_Decode (Latent, Grid_Rows, Grid_Columns, Wanted);
      for Index in Picture'Range loop
         Worst := Long_Float'Max (Worst, abs (Long_Float (Picture (Index)) - Long_Float (Wanted (Index))));
         Banded := Long_Float'Max (Banded, abs (Long_Float (In_Bands (Index)) - Long_Float (Wanted (Index))));
         Largest := Long_Float'Max (Largest, abs Long_Float (Wanted (Index)));
      end loop;
      Assert (Largest > 1.0E-3 and then Worst <= 2.0E-2 * Largest,
              "a picture decoded on the device differs from the plain computation by" & Worst'Image & " of"
              & Largest'Image);
      Assert (Banded <= 2.0E-2 * Largest,
              "a picture decoded on the device a row a band differs from the plain computation by" & Banded'Image
              & " of" & Largest'Image);
   end A_Latent_Decodes_On_The_Device_As_The_Plain_Computation;

   --  A 3x3's nine taps on the device, as the decoder lays them out: one
   --  band padded a pixel round, each tap a product of half precision's
   --  tile reading it from further on, the nine joined as they are made --
   --  against the plain sum of the nine; and the nine as one product of
   --  the tile, which sums them where it makes them (Add_View_Taps). Wide
   --  enough for the tile, which the decoder's small fixture is not: the
   --  taps after the first read the half-precision copy the first made,
   --  shifted, and a tap that read it from the wrong place gave sums of
   --  the wrong pixels.
   procedure Shifted_Taps_On_The_Device_Are_The_Plain_Sum (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);

      --  At rows the first tile divides, and at the taps' two heights: 288
      --  on their tall tile, 160 on their short one.
      type Heights is array (1 .. 3) of N.Element_Count;

      procedure Check (Outs : N.Element_Count) is
         package P renames Model_Runner.Platform.Device.Products;
         package Device renames Model_Runner.Backend.Device;
         use type Interfaces.Unsigned_32;
         use type B.Byte_Count;
         Ins   : constant := 64;
         Wide  : constant := 20;
         Band  : constant := 6;
         Count : constant := Band * Wide - 2;
         Tap_Bytes : constant N.Element_Count := Outs * Ins * 2;
         Padded : N.Real_Array (0 .. (Band + 2) * Wide * Ins - 1);
         --  The band as a normed tap product reads it: each pixel by the root
         --  of its mean square, times the gain, through the SiLU.
         Normed : N.Real_Array (Padded'Range);
         Gains  : N.Real_Array (0 .. Ins - 1);
         Owned  : B.Byte_Array_Access;
         Kept_W : N.Real_Array (0 .. 9 * Outs * Ins - 1);
         Taps   : array (0 .. 8) of Model_Runner.Tensors.View;
         Stack  : Model_Runner.Tensors.View;
         Status : E.Error_Info;
         Seed   : Natural := 5;
         Ready  : Boolean;
         Tiled_Before : Natural;
         Worst, Largest : Long_Float := 0.0;

         function Bits is new Ada.Unchecked_Conversion (Interfaces.Unsigned_32, Float);
         function Word is new Ada.Unchecked_Conversion (Float, Interfaces.Unsigned_32);
      begin
         Device.Open (Ready);
         if not Ready then
            return;
         end if;
         for Value of Padded loop
            Seed := (Seed * 1_103 + 12_345) mod 65_521;
            Value := N.Real (Seed mod 401 - 200) / 200.0;
         end loop;
         for Value of Gains loop
            Seed := (Seed * 1_103 + 12_345) mod 65_521;
            Value := N.Real (Seed mod 401) / 200.0 + 0.25;
         end loop;
         for Pixel in 0 .. Padded'Length / Ins - 1 loop
            declare
               Squares : Long_Float := 0.0;
               Scale   : Long_Float;
            begin
               for Channel in 0 .. Ins - 1 loop
                  Squares := Squares + Long_Float (Padded (N.Element_Count (Pixel * Ins + Channel))) ** 2;
               end loop;
               Scale := 1.0 / Ada.Numerics.Long_Elementary_Functions.Sqrt (Squares / Long_Float (Ins) + 1.0E-12);
               for Channel in 0 .. Ins - 1 loop
                  declare
                     X : constant Long_Float :=
                       Long_Float (Padded (N.Element_Count (Pixel * Ins + Channel))) * Scale
                       * Long_Float (Gains (N.Element_Count (Channel)));
                  begin
                     Normed (N.Element_Count (Pixel * Ins + Channel)) :=
                       N.Real (X / (1.0 + Ada.Numerics.Long_Elementary_Functions.Exp (-X)));
                  end;
               end loop;
            end;
         end loop;
         --  The nine, and past them the gain a normed product reads: a
         --  binary32 a column, two rows of a tap in BF16.
         Assert (P.Gain_Rows (P.Values_BF16, Ins) = 2, "a BF16 tap's gain is not two of its rows");
         B.Allocate (B.Byte_Count (9 * Tap_Bytes + Ins * 4), Owned);
         declare
            Past : N.Real_Array (Gains'Range)
              with Import, Address => Owned (Owned'First + B.Byte_Count (9 * Tap_Bytes))'Address;
         begin
            Past := Gains;
         end;
         for Index in Kept_W'Range loop
            Seed := (Seed * 1_103 + 12_345) mod 65_521;
            declare
               High : constant Interfaces.Unsigned_32 :=
                 Interfaces.Shift_Right (Word (Float (Seed mod 401 - 200) / 4_000.0), 16);
               At_Byte : constant B.Byte_Count := Owned'First + B.Byte_Count (Index) * 2;
            begin
               Kept_W (Index) := N.Real (Bits (Interfaces.Shift_Left (High, 16)));
               Owned (At_Byte) := Interfaces.Unsigned_8 (High and 16#FF#);
               Owned (At_Byte + 1) := Interfaces.Unsigned_8 (Interfaces.Shift_Right (High, 8));
            end;
         end loop;
         for Tap in Taps'Range loop
            Model_Runner.Tensors.Make
              (G.Type_BF16, Outs, Ins, Owned, B.Byte_Count (Tap) * B.Byte_Count (Tap_Bytes), Taps (Tap), Status);
            Assert (E.Is_Ok (Status), "a tap's view was not made");
         end loop;
         Model_Runner.Tensors.Make (G.Type_BF16, 9 * Outs, Ins, Owned, 0, Stack, Status);
         Assert (E.Is_Ok (Status), "the nine's view was not made");
         for Arm in 1 .. 3 loop
            declare
               As_One : constant Boolean := Arm >= 2;
               Normed_In : constant Boolean := Arm = 3;
               function Read (At_Value : N.Element_Count) return N.Real
               is (if Normed_In then Normed (At_Value) else Padded (At_Value));
               Steps : P.Sequence;
               Added : Boolean := True;
               Sum   : Natural := 0;
               Label : constant String :=
                 (case Arm is
                    when 1 => "as nine products",
                    when 2 => "as one product",
                    when others => "as one product normed on the way in")
                 & " at" & Outs'Image & " rows";
            begin
               Worst := 0.0;
               Largest := 0.0;
               P.Open_Sequence (Steps);
               if As_One then
                  Assert (Device.Takes_Taps (Stack, Count), "the tile did not take the nine as one");
                  Device.Add_View_Taps (Steps, Stack, Wide * Ins, Added, Kept => True, Normed => Normed_In);
               else
                  for Tap in Taps'Range loop
                     exit when not Added;
                     Device.Add_View_Product_At (Steps, Taps (Tap), ((Tap / 3) * Wide + Tap rem 3) * Ins, Added);
                     if Added and then Tap > 0 then
                        P.Add_Join (Steps, Added, From_Step => P.Length (Steps), Residual_Step => Sum, Kept => Tap = 8);
                     end if;
                     Sum := P.Length (Steps);
                  end loop;
               end if;
               Assert (Added, "the taps were not taken " & Label);
               Tiled_Before := P.Tiled_Products;
               declare
                  Room_At : System.Address;
                  Ok      : Boolean;
               begin
                  Device.Activation_Room (Padded'Length, Room_At, Ok);
                  Assert (Ok, "the device gave no room for the band");
                  declare
                     Room : N.Real_Array (Padded'Range) with Import, Address => Room_At;
                  begin
                     Room := Padded;
                     Device.Run_Steps (Steps, Room, Count, System.Null_Address, Status, In_Place => True);
                  end;
               end;
               Assert (E.Is_Ok (Status), "the taps did not run " & Label & ": " & E.Error_Code'Image (Status.Code));
               Assert (P.Tiled_Products > Tiled_Before, "the taps did not go to the tile " & Label);
               Assert (Device.Kept_Answer /= System.Null_Address, "the taps' sum was not kept " & Label);
               declare
                  Answers : N.Real_Array (0 .. Count * Outs - 1) with Import, Address => Device.Kept_Answer;
               begin
                  for Position in N.Element_Count range 0 .. Count - 1 loop
                     for Row in N.Element_Count range 0 .. Outs - 1 loop
                        declare
                           Wanted : Long_Float := 0.0;
                        begin
                           for Tap in N.Element_Count range 0 .. 8 loop
                              for Column in N.Element_Count range 0 .. Ins - 1 loop
                                 Wanted := Wanted
                                   + Long_Float (Kept_W (Tap * Outs * Ins + Row * Ins + Column))
                                     * Long_Float (Read ((Position + (Tap / 3) * Wide + Tap rem 3) * Ins + Column));
                              end loop;
                           end loop;
                           Worst := Long_Float'Max (Worst, abs (Long_Float (Answers (Position * Outs + Row)) - Wanted));
                           Largest := Long_Float'Max (Largest, abs Wanted);
                        end;
                     end loop;
                  end loop;
               end;
               Assert (Largest > 1.0E-2 and then Worst <= 5.0E-3 * Largest,
                       "the taps' sum on the device " & Label & " differs from the plain sum by" & Worst'Image
                       & " of" & Largest'Image);
            end;
         end loop;
         for Tap of Taps loop
            Device.Forget (Tap);
         end loop;
         Device.Forget (Stack);
         B.Free (Owned);
         Device.Close;
      end Check;
   begin
      for Outs of Heights'[64, 288, 160] loop
         Check (Outs);
      end loop;
   end Shifted_Taps_On_The_Device_Are_The_Plain_Sum;

   --  A step with the prompt's rows kept from an earlier one is the plain
   --  computation at its own time: kept at one time, read at another, and
   --  kept afresh for another prompt rather than read -- on the processor
   --  and, where one opens, on the device.
   procedure Kept_Prompt_Rows_Give_The_Plain_Computation (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package Device renames Model_Runner.Backend.Device;
      Grid_Rows    : constant := 11;
      Grid_Columns : constant := 12;
      Text_Rows    : constant := 9;
      Model  : Q.Denoiser;
      Status : E.Error_Info;
      Latent : N.Real_Array (0 .. Latent_Channels * Grid_Rows * Grid_Columns - 1);
      Text, Other : N.Real_Array (0 .. Text_Rows * Context - 1);
      Answer : N.Real_Array (Latent'Range);
      Wanted : N.Wide_Real_Array (Latent'Range);
      Seed   : Natural := 91;
      Ready  : Boolean := False;

      procedure Held (Prompt : N.Real_Array; Time : N.Real; Prefix : in out Q.Prefix_Cache; What : String;
                      Within : Long_Float) is
         Worst, Largest : Long_Float := 0.0;
      begin
         Q.Velocity (Model, Latent, Grid_Rows, Grid_Columns, Time, Prompt, Text_Rows, null, Answer, Status, Prefix);
         Assert (E.Is_Ok (Status), What & " failed: " & E.Error_Code'Image (Status.Code));
         Reference_Velocity (Latent, Grid_Rows, Grid_Columns, Long_Float (Time), Prompt, Text_Rows, 2, Wanted);
         for Index in Answer'Range loop
            Worst := Long_Float'Max (Worst, abs (Long_Float (Answer (Index)) - Long_Float (Wanted (Index))));
            Largest := Long_Float'Max (Largest, abs Long_Float (Wanted (Index)));
         end loop;
         Assert (Largest > 1.0E-3 and then Worst <= Within * Largest,
                 What & " differs from the plain computation by" & Worst'Image & " of" & Largest'Image);
      end Held;
   begin
      for Value of Latent loop
         Seed := (Seed * 1_103 + 12_345) mod 65_521;
         Value := N.Real (Seed mod 401 - 200) / 100.0;
      end loop;
      for Index in Text'Range loop
         Seed := (Seed * 1_103 + 12_345) mod 65_521;
         Text (Index) := N.Real (Seed mod 401 - 200) / 50.0;
         Other (Index) := N.Real ((Seed / 7) mod 401 - 200) / 50.0;
      end loop;
      Write_Denoiser (Blocks => [0, 1], Eight => True);
      for On_Device in Boolean loop
         if On_Device then
            Device.Open (Ready);
            exit when not Ready;
         end if;
         Q.Open (Model, Path, Status, Panels => not On_Device);
         Assert (E.Is_Ok (Status), "the denoiser did not open");
         declare
            Prefix : Q.Prefix_Cache;
            --  A step runs every block on the device as one sequence, a
            --  step keeping the prompt's rows too -- each block's prompt
            --  rows worked just before its image's: 2.2e-4 of the largest
            --  value, where turning by the angles' sines and cosines
            --  swapped made 1.2e-3.
            Within : constant Long_Float := (if On_Device then 6.0E-4 else 1.0E-4);
         begin
            Held (Text, 500.0, Prefix, "a step keeping the prompt's rows", Within);
            --  The image's rows carried past what the prompt's products
            --  answered into: the room holds both.
            Assert (not On_Device
                    or else Interfaces.">=" (Device.Result_Room,
                                             Interfaces.Unsigned_64 (Grid_Rows * Grid_Columns * Width * 4)),
                    "the result room does not hold the image's carried rows");
            Held (Text, 300.0, Prefix, "a step reading them at another time", Within);
            Held (Other, 300.0, Prefix, "a step for another prompt", Within);
            Held (Other, 700.0, Prefix, "a step reading that prompt's rows", Within);
            --  And through each block a chunk of rows at a time, the way a
            --  large picture goes: 132 rows as 50, 50 and 32.
            if On_Device then
               Q.Set_Chunking (Past => 64, Rows => 50);
               Held (Text, 400.0, Prefix, "a step in chunks keeping the prompt's rows", Within);
               Held (Text, 600.0, Prefix, "a step in chunks", Within);
               Q.Set_Chunking;
            end if;
            Q.Forget (Prefix);
         end;
         Q.Close (Model);
      end loop;
      if Ready then
         Device.Close;
      end if;
   end Kept_Prompt_Rows_Give_The_Plain_Computation;

   --  A prompt's rows kept on disk read back as they were kept, under their
   --  own key alone: another key finds nothing, and a file that stands where
   --  another key's would, as two keys hashing alike would leave it, is not
   --  read as that key's.
   procedure Kept_Prompt_Rows_Read_Back (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package Env renames Ada.Environment_Variables;
      Had   : constant Boolean := Env.Exists ("XDG_CACHE_HOME");
      Was   : constant String := (if Had then Env.Value ("XDG_CACHE_HOME") else "");
      Home  : constant String := Ada.Directories.Current_Directory & "/image-prompt-cache-test";
      Rows  : N.Real_Array (0 .. 3 * 8 - 1);
      Back  : Model_Runner.Tensors.Real_Array_Access;
      Count : Natural;
      use type Model_Runner.Tensors.Real_Array_Access;
      use type N.Real_Array;

      procedure Overwrite (Key, Text : String) is
         File : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Model_Runner.Platform.Prompt_File (Key));
         Ada.Text_IO.Put (File, Text);
         Ada.Text_IO.Close (File);
      end Overwrite;
   begin
      for I in Rows'Range loop
         Rows (I) := N.Real (I) * 0.25 - 1.5;
      end loop;
      if Ada.Directories.Exists (Home) then
         Ada.Directories.Delete_Tree (Home);
      end if;
      Env.Set ("XDG_CACHE_HOME", Home);
      Q.Prompts.Keep ("key one", Rows, 3);
      Q.Prompts.Find_Kept ("key one", Back, Count);
      Assert (Back /= null and then Count = 3 and then Back.all = Rows, "the kept rows did not read back as kept");
      Model_Runner.Tensors.Free (Back);
      Q.Prompts.Find_Kept ("key two", Back, Count);
      Assert (Back = null and then Count = 0, "another key found rows");
      Ada.Directories.Copy_File
        (Model_Runner.Platform.Prompt_File ("key one"), Model_Runner.Platform.Prompt_File ("key two"));
      Q.Prompts.Find_Kept ("key two", Back, Count);
      Assert (Back = null and then Count = 0, "a file at another key's place was read as that key's");
      Model_Runner.Tensors.Free (Back);

      --  A complete header with another magic is rejected normally; a
      --  truncated header is recovered as an unreadable cache entry.
      Overwrite ("bad magic", "NOTROWS!xxxx");
      Q.Prompts.Find_Kept ("bad magic", Back, Count);
      Assert (Back = null and then Count = 0, "a prompt cache with another magic was read");
      Overwrite ("truncated", "bad");
      Q.Prompts.Find_Kept ("truncated", Back, Count);
      Assert (Back = null and then Count = 0, "a truncated prompt cache was read");
      if Had then
         Env.Set ("XDG_CACHE_HOME", Was);
      else
         Env.Clear ("XDG_CACHE_HOME");
      end if;
      Ada.Directories.Delete_Tree (Home);
   exception
      when others =>
         if Had then
            Env.Set ("XDG_CACHE_HOME", Was);
         else
            Env.Clear ("XDG_CACHE_HOME");
         end if;
         raise;
   end Kept_Prompt_Rows_Read_Back;

   --  A picture past what a process's first stack holds encodes: 1536 on a
   --  side, 9.4 MB of pixels, which the zlib crate's deflate takes onto the
   --  stack whole and which overflowed the 8 MB a process starts with.
   procedure A_Large_PNG_Encodes (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      use type B.Byte_Count;
      use type B.Byte_Array_Access;
      Side   : constant := 1536;
      Pixels : B.Byte_Array_Access := new B.Byte_Array (1 .. Side * Side * 4);
      File   : B.Byte_Array_Access;
      Status : E.Error_Info;
   begin
      for I in Pixels'Range loop
         Pixels (I) := B.Byte ((I * 7 + I / 4096) mod 256);
      end loop;
      Model_Runner.PNG_Writer.Encode (Side, Side, 4, Pixels.all, File, Status);
      Assert (E.Is_Ok (Status) and then File /= null and then File'Length > 1000,
              "a 1536 picture did not encode: " & E.Error_Code'Image (Status.Code));
      B.Free (File);
      B.Free (Pixels);
   end A_Large_PNG_Encodes;

   --  The processor's panel products against sums in binary64, with every
   --  kernel the host has, alone and across a pool: shapes that leave a
   --  tile short of vectors, a panel short of rows, a block of the inner
   --  dimension short, an item past the first chunk and group.
   procedure Panel_Products_Sum (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package FP renames Model_Runner.Float_Panels;
      use type FP.Kernel_Kind;
      Kept : constant FP.Kernel_Kind := FP.Kernel;
      Top  : constant FP.Kernel_Kind :=
        (if Model_Runner.Platform.Byte_Products then FP.Widest
         elsif Model_Runner.Platform.Wide_Vectors then FP.Wide
         else FP.Plain);
      type Shape is record
         Rows, Columns, Count : N.Element_Count;
      end record;
      Shapes : constant array (Positive range <>) of Shape :=
        [(1, 1, 1), (31, 7, 5), (32, 300, 6), (70, 33, 7), (160, 260, 200), (64, 512, 97), (40, 3, 13)];
      Team : aliased Model_Runner.Backend.CPU.Pool (3);
      use type B.Byte_Count;
      --  The first thing wrong, said after the pool is closed: a pool left
      --  open by an assertion deadlocks when its scope ends.
      Wrong : Ada.Strings.Unbounded.Unbounded_String;
   begin
      Model_Runner.Backend.CPU.Open (Team);
      for Kind in FP.Plain .. Top loop
         FP.Use_Kernel (Kind);
         for S of Shapes loop
            for Shared in Boolean loop
               declare
                  Bytes   : B.Byte_Array_Access :=
                    new B.Byte_Array'(0 .. B.Byte_Count (S.Rows * S.Columns * 4) - 1 => 0);
                  Weights : N.Real_Array (0 .. S.Rows * S.Columns - 1)
                    with Import, Address => Bytes.all'Address;
                  Vectors : N.Real_Array (0 .. S.Count * S.Columns - 1);
                  Answers : N.Real_Array (0 .. S.Count * S.Rows - 1) := [others => -7.0];
                  Weight  : Model_Runner.Tensors.View;
                  Set     : FP.Panel_Set;
                  Status  : E.Error_Info;
                  Seed    : Natural := Natural (S.Rows * 31 + S.Columns * 7 + S.Count);
                  Worst   : Long_Float := 0.0;
               begin
                  for Value of Weights loop
                     Seed := (Seed * 1_103 + 12_345) mod 65_521;
                     Value := N.Real (Seed mod 401 - 200) / 100.0;
                  end loop;
                  for Value of Vectors loop
                     Seed := (Seed * 1_103 + 12_345) mod 65_521;
                     Value := N.Real (Seed mod 301 - 150) / 70.0;
                  end loop;
                  Model_Runner.Tensors.Make (G.Type_F32, S.Rows, S.Columns, Bytes, 0, Weight, Status);
                  if E.Is_Ok (Status) then
                     FP.Pack (Weight, Set, Status);
                  end if;
                  if E.Is_Error (Status) then
                     Worst := 1.0;
                  else
                     FP.Multiply ((if Shared then Model_Runner.Backend.CPU.Sharing (Team'Unchecked_Access) else null),
                                  Set, Vectors, S.Count, Answers);
                     for V in 0 .. S.Count - 1 loop
                        for R in 0 .. S.Rows - 1 loop
                           declare
                              Sum, Size : Long_Float := 0.0;
                           begin
                              for K in 0 .. S.Columns - 1 loop
                                 Sum := Sum + Long_Float (Weights (R * S.Columns + K))
                                   * Long_Float (Vectors (V * S.Columns + K));
                                 Size := Size + abs (Long_Float (Weights (R * S.Columns + K))
                                                     * Long_Float (Vectors (V * S.Columns + K)));
                              end loop;
                              Worst := Long_Float'Max (Worst, abs (Long_Float (Answers (V * S.Rows + R)) - Sum)
                                                                / Long_Float'Max (Size, 1.0e-6));
                           end;
                        end loop;
                     end loop;
                  end if;
                  if E.Is_Ok (Status) and then not FP.Is_Packed (Set) then
                     Worst := 1.0;
                  end if;
                  FP.Free (Set);
                  if FP.Is_Packed (Set) then
                     Worst := 1.0;
                  end if;
                  B.Free (Bytes);
                  if Worst >= 1.0e-6 and then Ada.Strings.Unbounded.Length (Wrong) = 0 then
                     Wrong := Ada.Strings.Unbounded.To_Unbounded_String
                         (FP.Kernel_Kind'Image (Kind) & " (" & Boolean'Image (Shared) & ") at"
                          & N.Element_Count'Image (S.Rows) & " x" & N.Element_Count'Image (S.Columns) & " by"
                          & N.Element_Count'Image (S.Count) & " was off by" & Long_Float'Image (Worst));
                  end if;
               end;
            end loop;
         end loop;
      end loop;
      FP.Use_Kernel (Kept);
      Model_Runner.Backend.CPU.Close (Team);
      Assert (Ada.Strings.Unbounded.Length (Wrong) = 0, Ada.Strings.Unbounded.To_String (Wrong));
   end Panel_Products_Sum;

   --  A picture as the encoder reads it: each pixel its source's nearest,
   --  the bytes to -1 .. 1, alpha its own or opaque; and a PNG's alpha
   --  read beside its colours, an opaque one's not at all.
   procedure Pictures_Read_As_The_Encoder_Reads_Them (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package Dec renames Model_Runner.Qwen_Image.Decoder;
      use type B.Byte_Array_Access;
      use type B.Byte_Count;
      use type B.Byte;
      Source : Model_Runner.Images.Raster;
      Planes : N.Real_Array (0 .. 4 * 4 * 6 - 1);
      Status : E.Error_Info;
      function Byte (V : N.Real) return Integer is (Integer ((V + 1.0) / 2.0 * 255.0));
   begin
      --  Two rows of three, made four rows of six: each source pixel a 2x2.
      Source.Width := 3;
      Source.Height := 2;
      Source.Pixels := new B.Byte_Array'(0 .. 17 => 0);
      for I in Source.Pixels'Range loop
         Source.Pixels (I) := B.Byte (I * 13 mod 256);
      end loop;
      Dec.From_Raster (Source, 4, 6, Planes);
      for Y in 0 .. 3 loop
         for X in 0 .. 5 loop
            for C in 0 .. 2 loop
               Assert (Byte (Planes (N.Element_Count (C * 24 + Y * 6 + X)))
                       = Integer (Source.Pixels (B.Byte_Count (3 * ((Y / 2) * 3 + X / 2) + C))),
                       "pixel" & X'Image & Y'Image & " is not its nearest source pixel");
            end loop;
            Assert (Planes (N.Element_Count (3 * 24 + Y * 6 + X)) = 1.0, "an opaque picture's alpha is not one");
         end loop;
      end loop;
      Source.Alpha := new B.Byte_Array'(0 .. 5 => 0);
      Source.Alpha (4) := 255;
      Dec.From_Raster (Source, 4, 6, Planes);
      Assert (Planes (N.Element_Count (3 * 24 + 2 * 6 + 2)) = 1.0 and then Planes (3 * 24) = -1.0,
              "a picture's own alpha was not read");
      Model_Runner.Images.Free (Source);

      --  Through PNG: an RGBA picture's alpha kept, an RGB one's none.
      for Channels in 3 .. 4 loop
         declare
            Bytes : constant B.Byte_Array (0 .. B.Byte_Count (5 * 4 * Channels) - 1) :=
              [for I in 0 .. B.Byte_Count (5 * 4 * Channels) - 1 => B.Byte (I * 7 mod 256)];
            File  : B.Byte_Array_Access;
            Read  : Model_Runner.Images.Raster;
         begin
            Model_Runner.PNG_Writer.Encode (5, 4, Channels, Bytes, File, Status);
            Assert (E.Is_Ok (Status), "the PNG was not written");
            Model_Runner.Images.Decode (File.all, "test.png", Read, Status);
            B.Free (File);
            Assert (E.Is_Ok (Status) and then Read.Width = 5 and then Read.Height = 4, "the PNG was not read");
            if Channels = 3 then
               Assert (Read.Alpha = null, "an opaque PNG was given an alpha");
            else
               Assert (Read.Alpha /= null, "an RGBA PNG's alpha was dropped");
               for P in 0 .. B.Byte_Count (19) loop
                  Assert (Read.Alpha (P) = Bytes (4 * P + 3)
                          and then Read.Pixels (3 * P) = Bytes (4 * P),
                          "pixel" & P'Image & " of an RGBA PNG was not read as written");
               end loop;
            end if;
            Model_Runner.Images.Free (Read);
         end;
      end loop;
   end Pictures_Read_As_The_Encoder_Reads_Them;

   --  Several pictures are numbered beside the name given, before its
   --  extension; one keeps the name.
   procedure Pictures_Are_Numbered (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      function Named (Path : String; Index, Count : Positive) return String
        renames Model_Runner.PNG_Writer.Numbered;
   begin
      Assert (Named ("apple.png", 1, 1) = "apple.png", "one picture was renamed");
      Assert (Named ("apple.png", 1, 3) = "apple-1.png", "the first of three was not apple-1.png");
      Assert (Named ("out/apple.png", 12, 12) = "out/apple-12.png", "the twelfth was not out/apple-12.png");
      Assert (Named ("my.dir/apple", 2, 2) = "my.dir/apple-2", "a dot in a directory was taken for an extension");
   end Pictures_Are_Numbered;

   overriding function Name (T : Case_Type) return AUnit.Message_String is
      pragma Unreferenced (T);
   begin
      return AUnit.Format ("image generation");
   end Name;

   overriding procedure Register_Tests (T : in out Case_Type) is
   begin
      Register_Routine
        (T, A_Step_Beside_Pictures_Is_The_Plain_Computation'Access,
         "a step beside reference pictures is the plain computation laid out as the reference lays it");
      Register_Routine
        (T, Panels_Are_Kept_Between_Opens'Access,
         "the processor's panels are kept between opens, mapped by the next and built afresh where damaged");
      Register_Routine
        (T, Allocation_Failures_Are_Controlled'Access,
         "denoiser allocation failures are controlled and leave later work usable");
      Register_Routine
        (T, The_Denoiser_Is_Read_Off_Its_Shapes'Access,
         "Qwen-Image 2.1's denoiser, a file that states nothing, is read off its tensors' shapes");
      Register_Routine
        (T, Other_Shapes_Are_Refused'Access,
         "a denoiser whose shapes are not Qwen-Image 2.1's is refused, naming what is wrong");
      Register_Routine
        (T, A_Step_Is_The_Plain_Computation'Access,
         "one evaluation of the denoiser is the plain binary64 computation of the same network");
      Register_Routine
        (T, The_Schedule_Is_The_References'Access,
         "the noise levels a picture is drawn through are the reference scheduler's");
      Register_Routine
        (T, The_Noise_Is_The_References'Access,
         "a picture's noise is the reference's to the bit, a seed and a draw at a time");
      Register_Routine
        (T, A_Latent_Is_Its_Steps'Access,
         "a picture's latent is its seed's noise moved along each level's velocity, a step at a time");
      Register_Routine
        (T, A_Latent_Decodes_As_The_Plain_Computation'Access,
         "a latent decoded is the plain binary64 computation of the same VAE decoder");
      Register_Routine
        (T, A_PNG_Reads_Back_As_Written'Access,
         "a picture written as PNG reads back as the same pixels, with alpha or without");
      Register_Routine
        (T, Planes_Become_Bytes_As_The_References'Access,
         "a decoded picture's planes become bytes as the reference makes them");
      Register_Routine
        (T, A_Step_On_The_Device_Is_The_Plain_Computation'Access,
         "one evaluation of the denoiser on the device is the plain computation of the same network");
      Register_Routine
        (T, A_Large_PNG_Encodes'Access, "a picture past what a process's first stack holds encodes");
      Register_Routine
        (T, Panel_Products_Sum'Access, "the processor's panel products sum as binary64 does, every kernel");
      Register_Routine
        (T, A_Picture_Encodes_As_The_Plain_Computation'Access,
         "a picture encoded is the plain binary64 computation of the same VAE encoder");
      Register_Routine
        (T, Pictures_Read_As_The_Encoder_Reads_Them'Access,
         "a picture is read as the encoder reads it: nearest, its alpha its own or opaque");
      Register_Routine
        (T, Stripes_Decode_As_The_Whole'Access,
         "a latent decoded a stripe of rows at a time is the latent decoded whole");
      Register_Routine
        (T, Pictures_Are_Numbered'Access, "several pictures are numbered beside the name given, one keeps it");
      Register_Routine
        (T, Kept_Prompt_Rows_Read_Back'Access,
         "a prompt's rows kept on disk read back as kept, under their own key alone");
      Register_Routine
        (T, Kept_Prompt_Rows_Give_The_Plain_Computation'Access,
         "a step with the prompt's rows kept from an earlier one is the plain computation at its own time");
      Register_Routine
        (T, A_Latent_Decodes_On_The_Device_As_The_Plain_Computation'Access,
         "a latent decoded with the device open is the plain computation of the same VAE decoder");
      Register_Routine
        (T, Shifted_Taps_On_The_Device_Are_The_Plain_Sum'Access,
         "a 3x3's nine shifted taps on the device's tile, as nine products, as one and normed on the way in, "
         & "are the plain sum");
      Register_Routine
        (T, The_Prompt_Template_Is_The_References'Access,
         "a prompt is read within the reference's template, character for character");
      Register_Routine
        (T, Prompt_Rows_Are_The_States_Before_The_Norm'Access,
         "a prompt's rows are each kept token's state before the final norm, the system turn's dropped");
      Register_Routine
        (T, A_Whole_Image_Command_Writes_Its_Picture'Access,
         "a whole image command writes a readable picture through its tiny encoder, denoiser and decoder");
   end Register_Tests;

end Tests.Image_Cases;
