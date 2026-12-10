with Model_Runner.Shares;
with AUnit.Test_Cases;
with Ada.Text_IO;
with Ada.Calendar;
with Ada.Unchecked_Deallocation;
with Ada.Unchecked_Conversion;
with Ada.Directories;
with Ada.Streams.Stream_IO;
with Ada.Strings.Fixed;
with AUnit.Assertions;

with Interfaces;
with System;

with Imatrix_Run;
with Quantize_Run;
with Quantizer;
with Recipes;
with IQ_Reference;

with Model_Runner.Backend;
with Model_Runner.String_Tables;
with Model_Runner.Backend.Device;
with Model_Runner.Bytes;
with Model_Runner.Byte_Sources.Files;
with Model_Runner.Byte_Sources.Memory;
with Model_Runner.Errors;
with Model_Runner.GGUF.Containers.Reader;
with Model_Runner.GGUF.Shards;
with Model_Runner.Limits;
with Model_Runner.Numerics;
with Model_Runner.Kernels;
with Model_Runner.Platform;
with Model_Runner.Quantization;
with Model_Runner.Quantization.Integers;
with Model_Runner.Quantization.Interleave;
with Model_Runner.Safetensors;
with Model_Runner.Tensors;
with Model_Runner.Text;
with Model_Runner.UTF8;
with Model_Runner.Tokenizer;
with Model_Runner.Llama;

with BPE_Vocabulary;
with Project_Tools.Files;
with Tiny_Model;
with Fixtures;
with External_PLE_Evidence;
with Fuzzing;

package body Tests.GGUF_Cases is

   use AUnit.Assertions;
   use type Interfaces.Unsigned_64;
   use type Model_Runner.Bytes.Byte_Count;
   use type Model_Runner.Errors.Error_Code;
   use type Model_Runner.GGUF.Tensor_Type;
   use type Model_Runner.GGUF.Value_Type;
   use type Interfaces.Integer_32;
   use type Interfaces.Unsigned_8;
   use type Interfaces.Unsigned_16;
   use type Interfaces.Unsigned_32;
   use type Model_Runner.Bytes.Byte_Array;
   use type Model_Runner.Numerics.Real;
   use type Model_Runner.Numerics.Wide_Real;
   use type External_PLE_Evidence.Backbone_State;

   package B renames Model_Runner.Bytes;
   package E renames Model_Runner.Errors;
   package N renames Model_Runner.Numerics;
   package Q renames Model_Runner.Quantization;

   use type N.Element_Count;
   use type B.Byte_Array_Access;
   package G renames Model_Runner.GGUF;
   package Containers renames Model_Runner.GGUF.Containers;

   --  Say where the processor lacks what a "chosen against plain" test
   --  compares: without it the chosen arm is the plain one, and the test
   --  would compare the baseline with itself and pass for nothing.
   procedure Note_Without (Capability : String; Test : String) is
   begin
      Ada.Text_IO.Put_Line
        (Ada.Text_IO.Standard_Error,
         "note: this processor has no " & Capability & "; " & Test
         & " has no second arm to compare here");
   end Note_Without;

   --  Build a small, entirely well-formed container: a few scalar metadata
   --  types, one string array, one float array and two tensors.
   procedure Build_Valid (Result : out B.Byte_Array_Access) is
      Builder : Fixtures.Builder;
   begin
      Fixtures.Reset (Builder);
      Fixtures.Add_String (Builder, "general.architecture", "llama");
      Fixtures.Add_String (Builder, "general.name", "fixture");
      Fixtures.Add_U32 (Builder, "llama.block_count", 2);
      Fixtures.Add_U64 (Builder, "llama.context_length", 16);
      Fixtures.Add_I32 (Builder, "fixture.signed", -7);
      Fixtures.Add_F32 (Builder, "llama.attention.layer_norm_rms_epsilon", 1.0E-5);
      Fixtures.Add_Bool (Builder, "fixture.flag", True);

      Fixtures.Begin_Array (Builder, "tokenizer.ggml.tokens", G.Value_String, 3);
      Fixtures.String_Element (Builder, "<unk>");
      Fixtures.String_Element (Builder, "a");
      Fixtures.String_Element (Builder, "b");
      Fixtures.End_Array (Builder);

      Fixtures.Begin_Array (Builder, "tokenizer.ggml.scores", G.Value_Float32, 3);
      Fixtures.Float_Element (Builder, 0.0);
      Fixtures.Float_Element (Builder, -1.5);
      Fixtures.Float_Element (Builder, 2.25);
      Fixtures.End_Array (Builder);

      Fixtures.Add_Tensor
        (Builder, "token_embd.weight", [4, 3], G.Type_F32,
         Fixtures.Encode_F32 (Fixtures.Sequence (12, 1)));
      Fixtures.Add_Tensor
        (Builder, "output_norm.weight", [4], G.Type_F32,
         Fixtures.Encode_F32 (Fixtures.Sequence (4, 2)));

      Fixtures.Build (Builder, Result);
   end Build_Valid;

   --  Parse a byte image and report the resulting status code.
   procedure Parse_Image
     (Image  : B.Byte_Array;
      Item   : in out Containers.Container;
      Status : out E.Error_Info;
      Bounds : Model_Runner.Limits.Model_Limits :=
        Model_Runner.Limits.Default_Model_Limits)
   is
      Copy   : aliased constant B.Byte_Array := Image;
      Source : Model_Runner.Byte_Sources.Memory.Buffer_Source (Copy'Access);
   begin
      Containers.Reader.Parse (Item, Source, Bounds, null, null, Status);
   end Parse_Image;

   --  Parse an edited copy of the valid image and report the status code.
   function Status_After_Edit
     (Offset : B.Byte_Count;
      Value  : B.Byte_Array) return E.Error_Code
   is
      Image  : B.Byte_Array_Access;
      Result : E.Error_Code;
   begin
      Build_Valid (Image);
      Image.all (Image.all'First + Offset
                 .. Image.all'First + Offset + Value'Length - 1) := Value;

      declare
         Item   : Containers.Container;
         Status : E.Error_Info;
      begin
         Parse_Image (Image.all, Item, Status);
         Result := Status.Code;
         Containers.Close (Item);
      end;

      B.Free (Image);
      return Result;
   end Status_After_Edit;

   --  A well-formed file parses and every fact it stated is readable.
   procedure Valid_File_Parses (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Image : B.Byte_Array_Access;
   begin
      Build_Valid (Image);

      declare
         Item   : Containers.Container;
         Status : E.Error_Info;
      begin
         Parse_Image (Image.all, Item, Status);
         Assert (E.Is_Ok (Status),
                 "valid container rejected: " & E.Error_Code'Image (Status.Code));
         Assert (Containers.Is_Valid (Item), "container not marked valid");
         Assert (Containers.Version (Item) = 3, "wrong version");
         Assert (Containers.Alignment (Item) = 32, "wrong default alignment");
         Assert (Containers.Metadata_Count (Item) = 9,
                 "wrong metadata count:"
                 & Natural'Image (Containers.Metadata_Count (Item)));
         Assert (Containers.Tensor_Count (Item) = 2, "wrong tensor count");
         --  A whole model: the first of none, its split keys absent.
         Assert (Containers.Shard_Index (Item) = 0 and then Containers.Shard_Tensor_Count (Item) = 0
                 and then E.Is_Ok (Containers.Split_Problem (Item)),
                 "a whole model was read as a shard, or its split as wrong");
         Assert (Containers.String_Value (Item, "general.architecture") = "llama",
                 "architecture not readable");
         Assert (Containers.Find_Tensor (Item, "token_embd.weight") /= 0,
                 "tensor not found by name");
         Containers.Close (Item);
      end;

      B.Free (Image);
   end Valid_File_Parses;

   --  Typed accessors separate absent, wrongly typed and out-of-range keys.
   procedure Typed_Accessors (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Image : B.Byte_Array_Access;
   begin
      Build_Valid (Image);

      declare
         Item   : Containers.Container;
         Status : E.Error_Info;
         Number : Long_Long_Integer;
         Real   : Model_Runner.Numerics.Wide_Real;
         Flag   : Boolean;
         Length : Natural;
      begin
         Parse_Image (Image.all, Item, Status);
         Assert (E.Is_Ok (Status), "fixture did not parse");

         Containers.Get_Integer (Item, "llama.block_count", 1, 64, Number, Status);
         Assert (E.Is_Ok (Status) and then Number = 2, "block_count not read");

         Containers.Get_Integer (Item, "llama.missing", 0, 1, Number, Status);
         Assert (Status.Code = E.GGUF_Missing_Metadata_Key,
                 "absent key not reported as missing");

         Containers.Get_Integer
           (Item, "general.architecture", 0, 1, Number, Status);
         Assert (Status.Code = E.GGUF_Metadata_Type_Mismatch,
                 "wrong type not reported");

         Containers.Get_Integer (Item, "llama.block_count", 8, 64, Number, Status);
         Assert (Status.Code = E.GGUF_Metadata_Out_Of_Range,
                 "out-of-range value not reported");

         Containers.Get_Integer (Item, "fixture.signed", -10, 0, Number, Status);
         Assert (E.Is_Ok (Status) and then Number = -7, "signed value not read");

         Containers.Get_Float
           (Item, "llama.attention.layer_norm_rms_epsilon",
            0.0, 1.0, Real, Status);
         Assert (E.Is_Ok (Status) and then Real > 0.0, "epsilon not read");

         Containers.Get_Boolean (Item, "fixture.flag", Flag, Status);
         Assert (E.Is_Ok (Status) and then Flag, "bool not read");

         Containers.Get_Array_Length
           (Item, "tokenizer.ggml.tokens", G.Value_String, Length, Status);
         Assert (E.Is_Ok (Status) and then Length = 3, "array length wrong");

         declare
            Token : String (1 .. 16);
            Last  : Natural;
         begin
            Containers.Get_String_Element
              (Item, "tokenizer.ggml.tokens", 2, Token, Last, Status);
            Assert (E.Is_Ok (Status) and then Token (1 .. Last) = "a",
                    "string array element wrong");
         end;

         Containers.Get_Float_Element
           (Item, "tokenizer.ggml.scores", 3, Real, Status);
         Assert (E.Is_Ok (Status) and then Real = 2.25,
                 "float array element wrong");

         Containers.Close (Item);
      end;

      B.Free (Image);
   end Typed_Accessors;

   --  Build a container holding one key of every readable shape.
   procedure Build_Shapes (Result : out B.Byte_Array_Access) is
      Builder : Fixtures.Builder;
   begin
      Fixtures.Reset (Builder);
      Fixtures.Add_String (Builder, "general.architecture", "llama");
      Fixtures.Add_U32 (Builder, "fixture.count", 2);
      Fixtures.Add_F32 (Builder, "fixture.real", 0.5);
      Fixtures.Add_Bool (Builder, "fixture.flag", True);

      Fixtures.Begin_Array (Builder, "fixture.strings", G.Value_String, 3);
      Fixtures.String_Element (Builder, "<unk>");
      Fixtures.String_Element (Builder, "a");
      Fixtures.String_Element (Builder, "b");
      Fixtures.End_Array (Builder);

      Fixtures.Begin_Array (Builder, "fixture.ints", G.Value_Int32, 3);
      Fixtures.Int32_Element (Builder, 10);
      Fixtures.Int32_Element (Builder, 20);
      Fixtures.Int32_Element (Builder, 30);
      Fixtures.End_Array (Builder);

      --  One value that fits a signed 64-bit reading and one that does not.
      Fixtures.Begin_Array (Builder, "fixture.wide", G.Value_UInt64, 2);
      Fixtures.UInt64_Element (Builder, 7);
      Fixtures.UInt64_Element (Builder, Interfaces.Unsigned_64'Last);
      Fixtures.End_Array (Builder);

      Fixtures.Begin_Array (Builder, "fixture.floats", G.Value_Float32, 3);
      Fixtures.Float_Element (Builder, 0.0);
      Fixtures.Float_Element (Builder, -1.5);
      Fixtures.Float_Element (Builder, 2.25);
      Fixtures.End_Array (Builder);

      Fixtures.Begin_Array (Builder, "fixture.flags", G.Value_Bool, 2);
      Fixtures.Bool_Element (Builder, False);
      Fixtures.Bool_Element (Builder, True);
      Fixtures.End_Array (Builder);

      Fixtures.Add_Tensor
        (Builder, "token_embd.weight", [4], G.Type_F32,
         Fixtures.Encode_F32 (Fixtures.Sequence (4, 1)));

      Fixtures.Build (Builder, Result);
   end Build_Shapes;

   --  Every accessor refuses a key it cannot read, whichever way it is wrong.
   --
   --  Metadata is untrusted input, and each accessor is the boundary a caller
   --  reads it through. Only the integer accessor had its three refusals held;
   --  the others were tested where they succeed. This holds the whole matrix:
   --  absent, wrongly typed, wrong element type, past the end, and -- for the
   --  string accessor -- too long for the caller's buffer.
   procedure Accessors_Refuse_Every_Way (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Image : B.Byte_Array_Access;

      Item   : Containers.Container;
      Status : E.Error_Info;
      Number : Long_Long_Integer;
      Real   : Model_Runner.Numerics.Wide_Real;
      Flag   : Boolean;
      Length : Natural;

      --  Name the expected code in the message, so a wrong refusal reads as
      --  clearly as no refusal at all.
      procedure Refuses
        (What     : String;
         Expected : E.Error_Code) is
      begin
         Assert (Status.Code = Expected,
                 What & ": expected " & E.Error_Code'Image (Expected)
                 & " but got " & E.Error_Code'Image (Status.Code));
      end Refuses;
   begin
      Build_Shapes (Image);
      Parse_Image (Image.all, Item, Status);
      Assert (E.Is_Ok (Status), "fixture did not parse");

      --  A real number.
      Containers.Get_Float (Item, "fixture.absent", 0.0, 1.0, Real, Status);
      Refuses ("absent float key", E.GGUF_Missing_Metadata_Key);

      Containers.Get_Float
        (Item, "general.architecture", 0.0, 1.0, Real, Status);
      Refuses ("float read of a string key", E.GGUF_Metadata_Type_Mismatch);

      Containers.Get_Float (Item, "fixture.real", 0.0, 0.25, Real, Status);
      Refuses ("float outside the caller range", E.GGUF_Metadata_Out_Of_Range);

      --  A flag.
      Containers.Get_Boolean (Item, "fixture.absent", Flag, Status);
      Refuses ("absent boolean key", E.GGUF_Missing_Metadata_Key);
      Assert (not Flag, "a refused boolean did not read False");

      Containers.Get_Boolean (Item, "general.architecture", Flag, Status);
      Refuses ("boolean read of a string key", E.GGUF_Metadata_Type_Mismatch);

      --  An array length. Asking for the wrong element type is a mismatch
      --  even though the key really is an array, which is what stops a
      --  caller sizing a loop from one array and reading another.
      Containers.Get_Array_Length
        (Item, "fixture.absent", G.Value_String, Length, Status);
      Refuses ("absent array key", E.GGUF_Missing_Metadata_Key);

      Containers.Get_Array_Length
        (Item, "fixture.count", G.Value_String, Length, Status);
      Refuses ("array length of a scalar key", E.GGUF_Metadata_Type_Mismatch);
      Assert (Length = 0, "a refused length did not read zero");

      Containers.Get_Array_Length
        (Item, "fixture.strings", G.Value_Int32, Length, Status);
      Refuses ("array length with the wrong element type",
               E.GGUF_Metadata_Type_Mismatch);

      --  A string element.
      declare
         Text : String (1 .. 16);
         Last : Natural;
      begin
         Containers.Get_String_Element
           (Item, "fixture.absent", 1, Text, Last, Status);
         Refuses ("absent string array", E.GGUF_Missing_Metadata_Key);

         Containers.Get_String_Element
           (Item, "fixture.count", 1, Text, Last, Status);
         Refuses ("string element of a scalar key",
                  E.GGUF_Metadata_Type_Mismatch);

         Containers.Get_String_Element
           (Item, "fixture.floats", 1, Text, Last, Status);
         Refuses ("string element of a float array",
                  E.GGUF_Metadata_Type_Mismatch);

         Containers.Get_String_Element
           (Item, "fixture.strings", 4, Text, Last, Status);
         Refuses ("string element past the end",
                  E.GGUF_Metadata_Out_Of_Range);
         Assert (Last = 0, "a refused element still reported a length");
      end;

      --  A string too long for the caller is refused rather than truncated,
      --  and the length accessor is how the caller avoids the refusal.
      declare
         Narrow : String (1 .. 2);
         Last   : Natural;
      begin
         Containers.Get_String_Element
           (Item, "fixture.strings", 1, Narrow, Last, Status);
         Refuses ("a string longer than the buffer",
                  E.GGUF_Metadata_Out_Of_Range);
         Assert (Last = 0, "a refused string still reported a length");
      end;

      Containers.Get_String_Element_Length
        (Item, "fixture.strings", 1, Length, Status);
      Assert (E.Is_Ok (Status) and then Length = 5,
              "the length accessor did not size the buffer");

      declare
         Sized : String (1 .. Length);
         Last  : Natural;
      begin
         Containers.Get_String_Element
           (Item, "fixture.strings", 1, Sized, Last, Status);
         Assert (E.Is_Ok (Status) and then Sized (1 .. Last) = "<unk>",
                 "a buffer sized by the length accessor still did not fit");
      end;

      --  Read where Find found the key, as a long array's reader does, an
      --  element is the one the key reads; an entry that is no such array
      --  is refused as the key's would be, and one past the entries is
      --  found by the key.
      declare
         Strings_At : constant Natural :=
           Containers.Find (Item, "fixture.strings");
         Count_At   : constant Natural :=
           Containers.Find (Item, "fixture.count");
         Text : String (1 .. 16);
         Last : Natural;
      begin
         Containers.Get_String_Element
           (Item, "fixture.strings", 1, Text, Last, Status, Strings_At);
         Assert (E.Is_Ok (Status) and then Text (1 .. Last) = "<unk>",
                 "an element read where Find found its key is another");
         Containers.Get_String_Element_Length
           (Item, "fixture.strings", 1, Length, Status, Strings_At);
         Assert (E.Is_Ok (Status) and then Length = 5,
                 "a length read where Find found its key is another");
         Containers.Get_String_Element
           (Item, "fixture.strings", 1, Text, Last, Status, Count_At);
         Refuses ("a string element of a scalar entry named by place",
                  E.GGUF_Metadata_Type_Mismatch);
         Containers.Get_String_Element
           (Item, "fixture.strings", 1, Text, Last, Status, 1_000_000);
         Assert (E.Is_Ok (Status) and then Text (1 .. Last) = "<unk>",
                 "an entry past the file's was not found by its key");
      end;

      --  An integer element.
      Containers.Get_Integer_Element (Item, "fixture.absent", 1, Number, Status);
      Refuses ("absent integer array", E.GGUF_Missing_Metadata_Key);

      Containers.Get_Integer_Element (Item, "fixture.count", 1, Number, Status);
      Refuses ("integer element of a scalar key",
               E.GGUF_Metadata_Type_Mismatch);

      Containers.Get_Integer_Element (Item, "fixture.floats", 1, Number, Status);
      Refuses ("integer element of a float array",
               E.GGUF_Metadata_Type_Mismatch);

      Containers.Get_Integer_Element (Item, "fixture.ints", 4, Number, Status);
      Refuses ("integer element past the end", E.GGUF_Metadata_Out_Of_Range);
      Assert (Number = 0, "a refused integer element did not read zero");

      Containers.Get_Integer_Element (Item, "fixture.ints", 2, Number, Status);
      Assert (E.Is_Ok (Status) and then Number = 20,
              "the integer element that is there was not read");

      --  An unsigned value too large for the signed reading the accessor
      --  hands back is refused rather than wrapped. Wrapping would turn the
      --  largest possible token id into -1, which every bound would accept.
      Containers.Get_Integer_Element (Item, "fixture.wide", 1, Number, Status);
      Assert (E.Is_Ok (Status) and then Number = 7,
              "a wide element that fits was not read");

      Containers.Get_Integer_Element (Item, "fixture.wide", 2, Number, Status);
      Refuses ("an unsigned element too wide to represent",
               E.GGUF_Metadata_Out_Of_Range);
      Assert (Number = 0, "a refused wide element did not read zero");

      --  A boolean element.
      declare
         Flag : Boolean;
      begin
         Containers.Get_Boolean_Element (Item, "fixture.flags", 2, Flag, Status);
         Assert (E.Is_Ok (Status) and then Flag,
                 "the boolean element that is there was not read");
         Containers.Get_Boolean_Element (Item, "fixture.flags", 1, Flag, Status);
         Assert (E.Is_Ok (Status) and then not Flag,
                 "a false boolean element read true");
         Containers.Get_Boolean_Element (Item, "fixture.flags", 3, Flag, Status);
         Refuses ("boolean element past the end", E.GGUF_Metadata_Out_Of_Range);
         Assert (not Flag, "a refused boolean element did not read false");
         Containers.Get_Boolean_Element (Item, "fixture.ints", 1, Flag, Status);
         Refuses ("boolean element of an integer array",
                  E.GGUF_Metadata_Type_Mismatch);
         Containers.Get_Boolean_Element (Item, "fixture.absent", 1, Flag, Status);
         Refuses ("absent boolean array", E.GGUF_Missing_Metadata_Key);
      end;

      --  A float element.
      Containers.Get_Float_Element (Item, "fixture.absent", 1, Real, Status);
      Refuses ("absent float array", E.GGUF_Missing_Metadata_Key);

      Containers.Get_Float_Element (Item, "fixture.count", 1, Real, Status);
      Refuses ("float element of a scalar key", E.GGUF_Metadata_Type_Mismatch);

      Containers.Get_Float_Element (Item, "fixture.ints", 1, Real, Status);
      Refuses ("float element of an integer array",
               E.GGUF_Metadata_Type_Mismatch);

      Containers.Get_Float_Element (Item, "fixture.floats", 4, Real, Status);
      Refuses ("float element past the end", E.GGUF_Metadata_Out_Of_Range);
      Assert (Real = 0.0, "a refused float element did not read zero");

      Containers.Get_Float_Element (Item, "fixture.floats", 2, Real, Status);
      Assert (E.Is_Ok (Status) and then Real = -1.5,
              "the float element that is there was not read");

      Containers.Close (Item);
      B.Free (Image);
   end Accessors_Refuse_Every_Way;

   --  Parse an image and require it to be refused as truncated.
   --
   --  Every length in a container is written by whoever wrote the file. The
   --  reader used to size a run's storage before reading it, so a file of a
   --  hundred-odd bytes could ask for tens of megabytes of stack and get it
   --  -- the refusal then arrived as Storage_Error, caught at the top of the
   --  parse and reported as a defect in the reader, which is what it was.
   procedure Refused_As_Truncated (Image : B.Byte_Array; What : String) is
      Item   : Containers.Container;
      Status : E.Error_Info;
   begin
      Parse_Image (Image, Item, Status);
      Assert (Status.Code = E.GGUF_Truncated,
              What & ": expected GGUF_TRUNCATED but got "
              & E.Error_Code'Image (Status.Code));
      Containers.Close (Item);
   end Refused_As_Truncated;

   --  An array the file claims but does not hold is refused, not allocated.
   --  The block formats encode by their own rule, and the rule for Q4_0 is
   --  not the rule for Q4_1.
   --
   --  This repository's fixture encoders scale a block from its minimum and
   --  maximum and serve both formats from that. It is right for Q4_1 and
   --  wrong for Q4_0, whose reference tracks the largest magnitude and keeps
   --  its sign -- so a block of nothing but positive numbers gets a NEGATIVE
   --  scale, which a minimum-and-maximum scheme cannot produce. That is the
   --  assertion below, and it is the one a fixture encoder fails.
   --
   --  Nothing noticed for as long as there have been encoders here, because
   --  the fixture check decodes what the encoder wrote: what it holds is the
   --  decoder, and an encoder only has to be self-consistent to pass it.
   --  A mixture gives particular tensors more bits, and which ones is
   --  decided by the layer in the tensor's name.
   --
   --  THE NAME AND NOT THE ORDER, which is the fault this holds. The
   --  reference decides by a running counter, which is right for it because
   --  it walks a list its loader built in layer order. A reader walking the
   --  file walks the order the converter wrote, and for a llama-shaped GGUF
   --  that is lexicographic: blk.0, blk.1, blk.10, blk.11, and blk.2 twelve
   --  places later. Counting gave a tenth of the layers their extra bits on
   --  the wrong ones -- twenty tensors of two hundred, in a file of exactly
   --  the right size that loaded and ran.
   --
   --  So the tensors below are offered in that order on purpose.
   procedure A_Mixture_Reads_The_Layer_From_The_Name
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      use type Quantizer.Target;

      Small : constant Recipes.Shape :=
        (Layers => 22, Grouped => 8, Tied => False, Values => 22);

      --  Every ffn_down of a twenty-two layer model, in the order a file
      --  holds them rather than in the order the layers run.
      Order : constant array (1 .. 22) of Natural :=
        [0, 1, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19,
         2, 20, 21, 3, 4, 5, 6, 7, 8, 9];

      --  The layers llama.cpp spends more on for a model of twenty-two:
      --  the first eighth, the last eighth, and every third of the rest.
      More : constant array (0 .. 21) of Boolean :=
        [0 | 1 | 4 | 7 | 10 | 13 | 16 | 19 | 20 | 21 => True,
         others => False];

      Walked : Recipes.Progress;
   begin
      for Which of Order loop
         declare
            Name : constant String :=
              "blk." & Model_Runner.Text.Trim (Natural'Image (Which))
              & ".ffn_down.weight";

            Got : constant Quantizer.Target :=
              Recipes.Type_For
                (Recipes.Q4_K_M, Name, Small, Walked, 5632);

            Wanted : constant Quantizer.Target :=
              (if More (Which) then Quantizer.Q6_K else Quantizer.Q4_K);
         begin
            Assert (Got = Wanted,
                    Name & " was given "
                    & Quantizer.Name_Of (Got) & " where "
                    & Quantizer.Name_Of (Wanted) & " is what the layer in "
                    & "its name asks for -- the order it arrived in is not "
                    & "the order its layers run");
         end;
      end loop;

      --  The output projection is six bits under every mixture here, and
      --  the embedding is not unless it is the same tensor.
      declare
         Fresh : Recipes.Progress;
      begin
         Assert (Recipes.Type_For
                   (Recipes.Q4_K_M, "output.weight", Small, Fresh, 2048)
                 = Quantizer.Q6_K,
                 "the output projection was not lifted to six bits");

         Assert (Recipes.Type_For
                   (Recipes.Q4_K_M, "token_embd.weight", Small, Fresh, 2048)
                 = Quantizer.Q4_K,
                 "an untied embedding was lifted, which no mixture here "
                 & "does");

         declare
            Shared : constant Recipes.Shape :=
              (Layers => 22, Grouped => 8, Tied => True, Values => 22);
         begin
            Assert (Recipes.Type_For
                      (Recipes.Q4_K_M, "token_embd.weight", Shared, Fresh,
                       2048)
                    = Quantizer.Q6_K,
                    "an embedding that is also the output projection was "
                    & "not quantized as the output projection is");
         end;
      end;

      --  A different mixture, a different rule: Q4_K_S lifts the first four
      --  attention-value matrices and no others, where Q4_K_M lifts the
      --  ones the layer rule names. The first four SEEN: the reference
      --  counts them, in its loader's order, so the caller asks in that
      --  order and the count is the rule.
      declare
         Fresh : Recipes.Progress;
      begin
         for Layer in 0 .. 4 loop
            declare
               Name : constant String :=
                 "blk." & Model_Runner.Text.Trim (Natural'Image (Layer))
                 & ".attn_v.weight";
               Got  : constant Quantizer.Target :=
                 Recipes.Type_For (Recipes.Q4_K_S, Name, Small, Fresh, 2048);
            begin
               Assert (Got = (if Layer < 4 then Quantizer.Q5_K
                              else Quantizer.Q4_K),
                       "Q4_K_S gave " & Name & " "
                       & Quantizer.Name_Of (Got)
                       & ", where only the first four attention-value "
                       & "matrices are lifted");
            end;
         end loop;
      end;

      --  A fused projection IS an attention-value matrix to the reference:
      --  its category_is_attn_v takes attn_qkv and attn_kv_b, and the
      --  branch of their own that follows is never reached. Under Q4_K_M
      --  the rule is over how many there are, not over the layers -- a
      --  model of eight layers and eight fused projections lifts the first
      --  and the last, and the ones every third of the rest names.
      declare
         Fused : constant Recipes.Shape :=
           (Layers => 8, Grouped => 1, Tied => False, Values => 8);
         Walk  : Recipes.Progress;
         More_Eight : constant array (0 .. 7) of Boolean :=
           [0 | 3 | 6 | 7 => True, others => False];
      begin
         for Layer in 0 .. 7 loop
            declare
               Name : constant String :=
                 "blk." & Model_Runner.Text.Trim (Natural'Image (Layer))
                 & ".attn_qkv.weight";
               Got  : constant Quantizer.Target :=
                 Recipes.Type_For (Recipes.Q4_K_M, Name, Fused, Walk, 2048);
            begin
               Assert (Got = (if More_Eight (Layer) then Quantizer.Q6_K
                              else Quantizer.Q4_K),
                       Name & " was given " & Quantizer.Name_Of (Got)
                       & " under Q4_K_M; a fused projection goes through "
                       & "the attention-value rule");
            end;
         end loop;
      end;

      --  What the reference does not quantize at all, and what it writes
      --  when a row will not divide into the format's blocks.
      Assert (not Recipes.Allows ("blk.0.ffn_gate_inp.weight", 2),
              "the router was quantized");
      Assert (not Recipes.Allows ("blk.0.ssm_conv1d.weight", 2),
              "a small convolution was quantized");
      Assert (not Recipes.Allows ("position_embd.weight", 2),
              "a positional embedding was quantized");
      Assert (not Recipes.Allows ("blk.0.attn_norm.weight", 2),
              "a norm was quantized");
      Assert (not Recipes.Allows ("blk.0.attn_q.bias", 2),
              "a tensor not named weight was quantized");
      Assert (Recipes.Allows ("blk.0.attn_q.weight", 2),
              "a projection was not quantized");

      declare
         use type Recipes.Fitted;
      begin
         Assert (Recipes.Fall_Back (Quantizer.Q4_K, 896)
                 = (Format => Quantizer.Q5_0, others => False),
                 "a Q4_K row of 896 did not fall back to Q5_0");
         Assert (Recipes.Fall_Back (Quantizer.Q6_K, 896)
                 = (Format => Quantizer.Q8_0, others => False),
                 "a Q6_K row of 896 did not fall back to Q8_0");
         Assert (Recipes.Fall_Back (Quantizer.IQ4_XS, 896)
                 = (Format => Quantizer.IQ4_NL, others => False),
                 "an IQ4_XS row of 896 did not fall back to IQ4_NL");
         Assert (Recipes.Fall_Back (Quantizer.Q2_K, 100).As_Half,
                 "a row of 100 was not written as F16");
         Assert (Recipes.Fall_Back (Quantizer.Q8_0, 100).Refused,
                 "a Q8_0 row of 100 was given a fallback llama.cpp lacks");
         Assert (Recipes.Fall_Back (Quantizer.Q4_K, 2048)
                 = (Format => Quantizer.Q4_K, others => False),
                 "a row that divides fell back");
      end;

      --  And a model the transcription does not cover is refused rather
      --  than written as though it were a llama.
      Assert (Recipes.Fits ("llama", 0, 1_100_000_000),
              "a plain llama was refused by the mixture policy");
      Assert (not Recipes.Fits ("falcon", 0, 1_100_000_000),
              "a falcon was accepted, and llama.cpp's policy branches on it "
              & "at nearly every rule");
      Assert (not Recipes.Fits ("llama", 8, 1_100_000_000),
              "a mixture of experts was accepted, which takes another "
              & "branch again");
   end A_Mixture_Reads_The_Layer_From_The_Name;

   procedure The_Block_Formats_Encode_By_Their_Own_Rule
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      package Q renames Model_Runner.Quantization;

      use type Quantizer.Target;

      --  Thirty-two positive numbers, largest last so that the sign of the
      --  scale is decided by a value the minimum-and-maximum rule would also
      --  have found -- the two rules see the same block and disagree about
      --  what to do with it.
      Rising : Model_Runner.Numerics.Real_Array (0 .. 255);
   begin
      for Index in Rising'Range loop
         Rising (Index) :=
           Model_Runner.Numerics.Real (Index + 1) / 256.0;
      end loop;

      declare
         As_Four : constant Model_Runner.Bytes.Byte_Array :=
           Quantizer.Encode (Rising (0 .. 31), Quantizer.Q4_0);
         As_Four_One : constant Model_Runner.Bytes.Byte_Array :=
           Quantizer.Encode (Rising (0 .. 31), Quantizer.Q4_1);
      begin
         Assert (As_Four'Length = 18,
                 "a Q4_0 block is not eighteen bytes");
         Assert (As_Four_One'Length = 20,
                 "a Q4_1 block is not twenty bytes");

         --  The scale is two bytes, least significant first, so the sign is
         --  the top bit of the second.
         Assert ((As_Four (1) and 16#80#) /= 0,
                 "a block of positive numbers got a positive Q4_0 scale, so "
                 & "the scale was not taken as the reference takes it");
         Assert ((As_Four_One (1) and 16#80#) = 0,
                 "a block of positive numbers got a negative Q4_1 scale");
      end;

      --  And every format decodes back to what it was given, within the
      --  step it quantizes by. A rule that is transcribed wrongly answers
      --  this too, so it is the weaker half of the check and is here for
      --  the formats the assertion above cannot separate.
      for Into in Quantizer.Target loop
         declare
            --  One block of whichever size this format's is.
            Span : constant Model_Runner.Numerics.Element_Count :=
              Quantizer.Block_Of (Into);

            Bytes : constant Model_Runner.Bytes.Byte_Array :=
              Quantizer.Encode (Rising (0 .. Span - 1), Into);

            Room : Q.Block_Buffer;
            Ok   : Boolean;

            Apart : Model_Runner.Numerics.Real := 0.0;

            --  What one level is worth, from the block's own span. Half of
            --  it is what a rounding can be out by; the reference truncates
            --  after adding a half rather than rounding, so a whole level
            --  is what this can be out by, and that is what it is held to.
            Levels : constant Model_Runner.Numerics.Real :=
              (case Into is
                  when Quantizer.Q8_0 => 255.0,
                  when Quantizer.Q4_0 | Quantizer.Q4_1 => 15.0,
                  when Quantizer.Q5_0 | Quantizer.Q5_1 => 31.0,
                  when Quantizer.Q2_K => 3.0,
                  when Quantizer.Q3_K => 7.0,
                  when Quantizer.Q4_K => 15.0,
                  when Quantizer.Q5_K => 31.0,
                  when Quantizer.Q6_K => 63.0,
                  when Quantizer.IQ4_NL | Quantizer.IQ4_XS => 15.0);

            Step : constant Model_Runner.Numerics.Real :=
              (Rising (Span - 1) - Rising (0)) / Levels;
         begin
            Q.Decode_Block (Quantizer.Type_Of (Into), Bytes, 0, Room, Ok);
            Assert (Ok,
                    "the decoder refused what the encoder wrote for "
                    & Quantizer.Name_Of (Into));

            for Index in 0 .. Span - 1 loop
               Apart := Model_Runner.Numerics.Real'Max
                 (Apart, abs (Room (Index) - Rising (Index)));
            end loop;

            Assert (Apart <= Step * 1.5,
                    "what " & Quantizer.Name_Of (Into) & " wrote decoded "
                    & Model_Runner.Numerics.Real'Image (Apart)
                    & " away from what it was given, where one level is "
                    & Model_Runner.Numerics.Real'Image (Step));
         end;
      end loop;

      --  A name the caller mistyped is a refusal and not a default.
      declare
         Which : Quantizer.Target;
         Known : Boolean;
      begin
         Quantizer.Named ("Q4_0", Which, Known);
         Assert (Known and then Which = Quantizer.Q4_0,
                 "a format named in capitals was not recognized");

         Quantizer.Named ("q4_k_m", Which, Known);
         Assert (not Known,
                 "a format this cannot write was accepted by name");
      end;
   end The_Block_Formats_Encode_By_Their_Own_Rule;

   --  Every format, with an importance matrix and without, writes the bytes
   --  ggml writes.
   --
   --  The digests below are what `ggml_quantize_chunk` wrote for the same
   --  two rows of 512 and the same matrix, plain and weighted, through
   --  libggml-base from llama.cpp at the revision this was transcribed
   --  from. The values and the weights are small integers over powers of
   --  two, so binary32 holds them exactly on both sides and the input is
   --  the same input. A transcription that reads a rule differently --
   --  a sigma2 taken over the block instead of the row, a scale written as
   --  one rounding and re-quantized against another -- writes different
   --  bytes, and a digest is the shortest way to say that it did.
   --
   --  Q8_0's two digests are one: the reference has no weighted path for
   --  it.
   procedure Every_Format_Writes_What_Ggml_Writes
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      Rows    : constant := 2;
      Columns : constant := 512;

      Values  : N.Real_Array (0 .. Rows * Columns - 1);
      Weights : N.Real_Array (0 .. Columns - 1);

      function Digest (Data : B.Byte_Array) return Interfaces.Unsigned_64 is
         Hash : Interfaces.Unsigned_64 := 16#CBF2_9CE4_8422_2325#;
      begin
         for Item of Data loop
            Hash := (Hash xor Interfaces.Unsigned_64 (Item))
              * 16#0000_0100_0000_01B3#;
         end loop;
         return Hash;
      end Digest;

      type Expected is record
         Plain, Weighted : Interfaces.Unsigned_64;
      end record;

      Digests : constant array (Quantizer.Target) of Expected :=
        [Quantizer.Q8_0   => (16#1D95321DFEA4A989#, 16#1D95321DFEA4A989#),
         Quantizer.Q4_0   => (16#7F43D8645D07E323#, 16#06B065F2B16A30E2#),
         Quantizer.Q4_1   => (16#A0FFC0B023C8612C#, 16#0ABD6903CAD513F9#),
         Quantizer.Q5_0   => (16#F9F2F02967739604#, 16#E56790A27B4C9217#),
         Quantizer.Q5_1   => (16#884F1D85260EB288#, 16#47E10FC4BE70C6C2#),
         Quantizer.Q2_K   => (16#91622C2DF73D9384#, 16#BE245D9D45198CAE#),
         Quantizer.Q3_K   => (16#CEDE5F695AECCA2F#, 16#09DA40EE0F86DC4B#),
         Quantizer.Q4_K   => (16#A1C3E33CFE38839F#, 16#B4C92B5D27802E6C#),
         Quantizer.Q5_K   => (16#9EC316628870A77F#, 16#9E7BC8317F33FCB2#),
         Quantizer.Q6_K   => (16#B441A2714549A93C#, 16#AD17BED5775A7504#),
         Quantizer.IQ4_NL => (16#4D01438AE8D5D20C#, 16#E2A16B4EAE8A5126#),
         Quantizer.IQ4_XS => (16#B04D3169931526C6#, 16#8B3A2BC0EA2BB1C4#)];
   begin
      for Index in Values'Range loop
         Values (Index) :=
           (N.Real (Integer ((Index * 37) mod 101) - 50) / 16.0)
           * N.Real (1 + Index mod 7) / 8.0;
      end loop;
      for Column in Weights'Range loop
         Weights (Column) := 1.0 + N.Real ((Column * 13) mod 17) / 8.0;
      end loop;

      for Into in Quantizer.Target loop
         declare
            Plain    : constant B.Byte_Array :=
              Quantizer.Encode (Values, Into);
            Weighted : constant B.Byte_Array :=
              Quantizer.Encode_Weighted (Values, Weights, Into);
         begin
            Assert (Digest (Plain) = Digests (Into).Plain,
                    Quantizer.Name_Of (Into)
                    & " did not write what ggml writes without a matrix");
            Assert (Digest (Weighted) = Digests (Into).Weighted,
                    Quantizer.Name_Of (Into)
                    & " did not write what ggml writes with a matrix");
         end;
      end loop;

      --  And a Q3_K block whose levels move with the scale they are fitted
      --  against: found by searching for one where fp16 (max / -32) and
      --  fp16 (1 / iscale) differ and a level falls the other side for it
      --  (a search of forty million ordinary blocks had found none), and
      --  held to the digest ggml_quantize_chunk gives it. Fitted against
      --  max / -32, as the levels were, it wrote other bytes than the file
      --  says, since the block holds 1 / iscale.
      declare
         type Bits is array (0 .. 255) of Interfaces.Unsigned_32;
         function As_Real is new Ada.Unchecked_Conversion
           (Interfaces.Unsigned_32, Interfaces.IEEE_Float_32);
         Found : constant Bits :=
           [
         16#BECB021C#, 16#3CB184B5#, 16#3E9B3D13#, 16#BE11C69C#,
         16#3E8E02BC#, 16#BEAAFF4E#, 16#3DF20E65#, 16#3E0FF770#,
         16#3ED4ADBD#, 16#BE696280#, 16#BE8BD435#, 16#BCFE545A#,
         16#BE74EDB2#, 16#3EE49843#, 16#3EE070F8#, 16#BD00E753#,
         16#BE68CF27#, 16#BE6AC758#, 16#3D95B18D#, 16#BE931F61#,
         16#BE8CD600#, 16#3C4BEBCC#, 16#BD01559D#, 16#BE635020#,
         16#BE86FBE3#, 16#BE7C0D66#, 16#3EB755DA#, 16#BECF0C1D#,
         16#BD3A6CEC#, 16#3E03B23D#, 16#BEB7063D#, 16#BD5A83B8#,
         16#BE0FEF48#, 16#BD24B5B4#, 16#3EDCDBB6#, 16#BEC46EAF#,
         16#BDF6B4D4#, 16#3EB1E230#, 16#3EB9C8F3#, 16#BE07688A#,
         16#3E97DB84#, 16#BE8A3FB9#, 16#3E34ED4B#, 16#3EBDE171#,
         16#BE81E910#, 16#BE7275C8#, 16#BE9461EB#, 16#3EAB30A0#,
         16#BD89ED24#, 16#3E1EFC94#, 16#3D571DEC#, 16#3C788B86#,
         16#BEDC2EE5#, 16#BE6BD231#, 16#3E8C5BE4#, 16#BE2A788C#,
         16#3E354F08#, 16#BE2DD6D7#, 16#3DC6B86E#, 16#3E0C29BF#,
         16#3D9C18BE#, 16#3ECBD911#, 16#3EE5A45F#, 16#BE522E92#,
         16#BEBF8394#, 16#3ECA9073#, 16#3ED56735#, 16#3EC37D25#,
         16#BECAFF2E#, 16#3EDF150E#, 16#BE137CE0#, 16#3C73A3E3#,
         16#3ED61A57#, 16#3E35EC48#, 16#3EB3A038#, 16#3DC2F4E1#,
         16#BD2CA5B1#, 16#BE8DEEF8#, 16#BED55B3D#, 16#BE83D7A7#,
         16#3D31A4DE#, 16#3DFD1CD6#, 16#BEC4D75A#, 16#3B6F44CA#,
         16#3EABA06B#, 16#BE032032#, 16#3E89E4CB#, 16#3E535751#,
         16#3EC8607A#, 16#BEE42713#, 16#BDEED640#, 16#BE71E292#,
         16#3D5B158D#, 16#BC7DC565#, 16#BC3B2F97#, 16#3EB04516#,
         16#3EDF872A#, 16#3E57D20B#, 16#3E03337D#, 16#3ECDFFBF#,
         16#3D7FE5CB#, 16#BE37862C#, 16#3E3BB5C6#, 16#BED9B7A8#,
         16#BEDB6B2C#, 16#3DE3A64A#, 16#3C71D603#, 16#3E95518E#,
         16#BEAD1A47#, 16#BE7BDD48#, 16#BD2FED3D#, 16#3EE01B79#,
         16#3D157493#, 16#3EAAEA22#, 16#3E2FA1EE#, 16#3CD49AE6#,
         16#3E8927C4#, 16#3E66047A#, 16#BCFCBB88#, 16#BE5D6284#,
         16#BEDF1D81#, 16#3DC5094E#, 16#3EA1B87E#, 16#BECCCEF6#,
         16#BE96893F#, 16#3EA4EB27#, 16#3EE39B20#, 16#3EC93929#,
         16#BE5B609E#, 16#3E367248#, 16#3DB297B1#, 16#BDC3917E#,
         16#3E70FEE6#, 16#3B43BFD3#, 16#BD34BEA0#, 16#3E688DC5#,
         16#BDA3D771#, 16#3DC12FC2#, 16#BE24A88A#, 16#3E8B057E#,
         16#3EB545EF#, 16#3D4FDF16#, 16#BE3AD970#, 16#3E96AE1B#,
         16#3CA650C7#, 16#3EAEBECB#, 16#3ED4183F#, 16#3EC6897A#,
         16#3EB3436F#, 16#BC5B118D#, 16#BE42217F#, 16#3EB055E8#,
         16#3EDA4C4B#, 16#3E165847#, 16#3EE598CE#, 16#BD37A240#,
         16#3EB6F7E6#, 16#BEC5ED8E#, 16#BC5A603C#, 16#3EAA80BD#,
         16#3DC4E61A#, 16#BE43DCCD#, 16#3D46E361#, 16#BE2D4F9D#,
         16#3E114D8D#, 16#3DE9A693#, 16#3E58D508#, 16#3E9B7D20#,
         16#3EB4151E#, 16#3E019538#, 16#3E806436#, 16#BEB5AD79#,
         16#BDF2EADB#, 16#3E8C09C2#, 16#3DFC24DC#, 16#BEBE567B#,
         16#3EB103C8#, 16#3DA6D56D#, 16#BD9163C5#, 16#BEBC316C#,
         16#3DA71A2C#, 16#BDD26239#, 16#BEE42D70#, 16#3E8E0472#,
         16#BE8FB4DD#, 16#BECCCBA7#, 16#BE9EB7A2#, 16#3E89CCFB#,
         16#3EAAF247#, 16#BC1A38F3#, 16#BE8AAD4D#, 16#3D6BE801#,
         16#BCBC02D0#, 16#BE26D7F6#, 16#BEB22313#, 16#3EC969D2#,
         16#BE44EE7B#, 16#BE045EA0#, 16#3DB1ACF4#, 16#BD13841D#,
         16#BEB9B05B#, 16#BEA8386B#, 16#BEDB0B5B#, 16#BEE68B63#,
         16#BBFDE7A4#, 16#3E434CC7#, 16#3EC56C33#, 16#3CEC6052#,
         16#3ED097D1#, 16#BE8D8B5D#, 16#BE1D27E9#, 16#3EB150AD#,
         16#3D81CE27#, 16#BDDA0E0E#, 16#BE9FD289#, 16#BE3DD8C3#,
         16#3EB4918D#, 16#BEA5811D#, 16#BE665190#, 16#3D1E20C0#,
         16#BD6D4AB2#, 16#BE1227BF#, 16#BE89BBDD#, 16#BEE2CF4B#,
         16#3E50870D#, 16#BE2BFEDD#, 16#3E562A44#, 16#3EDF14B9#,
         16#3E3F6742#, 16#BE61D222#, 16#3ED3A2E8#, 16#BEA75F1E#,
         16#BEE5DEB1#, 16#BE60489B#, 16#BD2D0C26#, 16#BEA66905#,
         16#BED2EE23#, 16#3D5E72AC#, 16#3D5CEA21#, 16#BE0EA71C#,
         16#3CFD654D#, 16#BD74883D#, 16#3E8B372E#, 16#3C45E472#,
         16#3ED70DB0#, 16#BEA02569#, 16#BE4EBA7F#, 16#3ECC4711#,
         16#3DAEE568#, 16#BE373C86#, 16#BCDA520A#, 16#3D88CC4C#,
         16#BE5E0071#, 16#BDC09FC2#, 16#BE0B74C1#, 16#BEC38898#];
         Block : N.Real_Array (0 .. 255);
      begin
         for Index in Block'Range loop
            Block (Index) := N.Real (As_Real (Found (Integer (Index))));
         end loop;
         Assert (Digest (Quantizer.Encode (Block, Quantizer.Q3_K))
                 = 16#257A96FAFCCA0B76#,
                 "a Q3_K block's levels were fitted against another scale "
                 & "than the one it holds");
      end;
   end Every_Format_Writes_What_Ggml_Writes;

   --  A model file quantized writes what llama-quantize writes around the
   --  tensors: the policy's exclusions and fallbacks, the source's
   --  alignment followed, every key in the type it was read as, the keys
   --  that describe the quantizing, and an expert stack weighted an expert
   --  at a time.
   procedure Quantizing_A_File_Writes_What_Llama_Writes
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      Source_Path : constant String := "obj/quantize-source.gguf";
      Matrix_Path : constant String := "obj/quantize-matrix.gguf";
      Wrong_Path  : constant String := "obj/quantize-wrong-matrix.gguf";
      Split_Path  : constant String := "obj/quantize-split.gguf";
      Out_Path    : constant String := "obj/quantize-out.gguf";

      Query   : constant N.Real_Array := Fixtures.Sequence (96 * 2, 11);
      Router  : constant N.Real_Array := Fixtures.Sequence (256 * 2, 12);
      Keys    : constant N.Real_Array := Fixtures.Sequence (256 * 2, 13);
      Experts : constant N.Real_Array := Fixtures.Sequence (256 * 2 * 2, 14);
      Norm    : constant N.Real_Array := Fixtures.Sequence (256, 15);

      Key_Sums    : N.Real_Array (0 .. 255);
      Expert_Sums : N.Real_Array (0 .. 511);

      procedure Save (Path : String; Image : B.Byte_Array) is
         Handle : Ada.Streams.Stream_IO.File_Type;
      begin
         Ada.Streams.Stream_IO.Create
           (Handle, Ada.Streams.Stream_IO.Out_File, Path);
         for Item of Image loop
            Ada.Streams.Stream_Element'Write
              (Ada.Streams.Stream_IO.Stream (Handle),
               Ada.Streams.Stream_Element (Item));
         end loop;
         Ada.Streams.Stream_IO.Close (Handle);
      end Save;

      --  The source: one of each thing the policy treats differently.
      procedure Write_Source (Path : String; Split : Boolean) is
         Maker : Fixtures.Builder;
         Image : B.Byte_Array_Access;
      begin
         Fixtures.Reset (Maker, Alignment => 64);
         Fixtures.Add_String (Maker, "general.architecture", "llama");
         Fixtures.Add_U32 (Maker, "general.file_type", 0);
         Fixtures.Add_Integer (Maker, "fixture.small", G.Value_Int8, -5);
         Fixtures.Add_Integer (Maker, "fixture.wide", G.Value_UInt16, 60_000);
         Fixtures.Add_F64 (Maker, "fixture.double", 0.1);
         Fixtures.Begin_Array (Maker, "fixture.flags", G.Value_Bool, 3);
         Fixtures.Bool_Element (Maker, True);
         Fixtures.Bool_Element (Maker, False);
         Fixtures.Bool_Element (Maker, True);
         Fixtures.End_Array (Maker);
         Fixtures.Begin_Array (Maker, "fixture.shorts", G.Value_Int16, 2);
         Fixtures.Integer_Element (Maker, G.Value_Int16, -2);
         Fixtures.Integer_Element (Maker, G.Value_Int16, 3);
         Fixtures.End_Array (Maker);
         Fixtures.Begin_Array (Maker, "fixture.doubles", G.Value_Float64, 2);
         Fixtures.F64_Element (Maker, 0.1);
         Fixtures.F64_Element (Maker, -2.5);
         Fixtures.End_Array (Maker);
         if Split then
            Fixtures.Add_Integer (Maker, "split.no", G.Value_UInt16, 0);
            Fixtures.Add_Integer (Maker, "split.count", G.Value_UInt16, 2);
            Fixtures.Add_Integer
              (Maker, "split.tensors.count", G.Value_Int32, 10);
         end if;

         Fixtures.Add_Tensor
           (Maker, "blk.0.attn_q.weight", [96, 2], G.Type_F32,
            Fixtures.Encode_F32 (Query));
         Fixtures.Add_Tensor
           (Maker, "blk.0.ffn_gate_inp.weight", [256, 2], G.Type_F32,
            Fixtures.Encode_F32 (Router));
         Fixtures.Add_Tensor
           (Maker, "blk.0.attn_k.weight", [256, 2], G.Type_F32,
            Fixtures.Encode_F32 (Keys));
         Fixtures.Add_Tensor
           (Maker, "blk.0.ffn_up_exps.weight", [256, 2, 2], G.Type_F32,
            Fixtures.Encode_F32 (Experts));
         Fixtures.Add_Tensor
           (Maker, "blk.0.attn_norm.weight", [256], G.Type_F32,
            Fixtures.Encode_F32 (Norm));
         Fixtures.Build (Maker, Image);
         Save (Path, Image.all);
         B.Free (Image);
      end Write_Source;

      --  The matrix, as llama-imatrix writes one: a sum and a count for the
      --  keys, and a sum an expert and a count an expert for the stack.
      procedure Write_Matrix (Path : String; Key_Width : N.Element_Count) is
         Maker : Fixtures.Builder;
         Image : B.Byte_Array_Access;
      begin
         Fixtures.Reset (Maker);
         Fixtures.Add_String (Maker, "general.type", "imatrix");
         Fixtures.Add_U32 (Maker, "imatrix.chunk_count", 3);
         Fixtures.Add_U32 (Maker, "imatrix.chunk_size", 512);
         Fixtures.Begin_Array (Maker, "imatrix.datasets", G.Value_String, 1);
         Fixtures.String_Element (Maker, "corpus.txt");
         Fixtures.End_Array (Maker);
         Fixtures.Add_Tensor
           (Maker, "blk.0.attn_k.weight.in_sum2", [G.U64 (Key_Width), 1],
            G.Type_F32, Fixtures.Encode_F32 (Key_Sums (0 .. Key_Width - 1)));
         Fixtures.Add_Tensor
           (Maker, "blk.0.attn_k.weight.counts", [1, 1], G.Type_F32,
            Fixtures.Encode_F32 ([0 => 4.0]));
         Fixtures.Add_Tensor
           (Maker, "blk.0.ffn_up_exps.weight.in_sum2", [256, 2], G.Type_F32,
            Fixtures.Encode_F32 (Expert_Sums));
         Fixtures.Add_Tensor
           (Maker, "blk.0.ffn_up_exps.weight.counts", [1, 2], G.Type_F32,
            Fixtures.Encode_F32 ([0 => 8.0, 1 => 2.0]));
         Fixtures.Build (Maker, Image);
         Save (Path, Image.all);
         B.Free (Image);
      end Write_Matrix;

      Result : Quantize_Run.Report;
   begin
      for Index in Key_Sums'Range loop
         Key_Sums (Index) := 1.0 + N.Real (Index mod 9);
      end loop;
      for Index in Expert_Sums'Range loop
         Expert_Sums (Index) := 2.0 + N.Real ((Index * 7) mod 13);
      end loop;

      Write_Source (Source_Path, Split => False);
      Write_Matrix (Matrix_Path, 256);

      Quantize_Run.Run
        (Source_Path, "q4_k", Out_Path, "", Matrix_Path, Result);
      Assert (Result.Ran,
              "the fixture was not quantized: "
              & Result.Detail (1 .. Result.Detail_Up));
      Assert (Result.Weighted = 2 and then Result.Unweighted = 1,
              "weighted" & Natural'Image (Result.Weighted)
              & " and unweighted" & Natural'Image (Result.Unweighted)
              & ", where the matrix weights the keys and the experts and "
              & "names nothing else");

      declare
         Source : Model_Runner.Byte_Sources.Files.File_Source;
         Item   : Containers.Container;
         Status : E.Error_Info;

         function Format_Of (Name : String) return G.Tensor_Type
         is (Containers.Tensor_Format
               (Item, Containers.Find_Tensor (Item, Name)));

         function Bytes_Of (Name : String) return B.Byte_Array is
            Which : constant Natural := Containers.Find_Tensor (Item, Name);
            Held  : B.Byte_Array
              (0 .. B.Byte_Count (Containers.Tensor_Bytes (Item, Which)) - 1);
            Said  : E.Error_Info;
         begin
            Model_Runner.Byte_Sources.Files.Read
              (Source, B.Byte_Count (Containers.Tensor_Offset (Item, Which)),
               Held, Said);
            return Held;
         end Bytes_Of;

         function Mean (Sums : N.Real_Array; Count : N.Real)
           return N.Real_Array
         is
            Result : N.Real_Array (0 .. Sums'Length - 1);
         begin
            for Index in Result'Range loop
               Result (Index) := Sums (Sums'First + Index) / Count;
            end loop;
            return Result;
         end Mean;

         Whole : Long_Long_Integer;
         Real  : N.Wide_Real;
         Flag  : Boolean;
      begin
         Model_Runner.Byte_Sources.Files.Open (Source, Out_Path, Status => Status);
         Assert (E.Is_Ok (Status), "the output did not open");
         Containers.Reader.Parse (Item, Source, Status => Status);
         Assert (E.Is_Ok (Status),
                 "the output did not parse: "
                 & E.Error_Code'Image (Status.Code));

         --  The source's alignment, followed and not merely copied, and the
         --  last tensor padded to it as every other is.
         Assert (Containers.Alignment (Item) = 64,
                 "the source's alignment was not kept");
         for Which in 1 .. Containers.Tensor_Count (Item) loop
            Assert (Containers.Tensor_Offset (Item, Which) mod 64 = 0,
                    Containers.Tensor_Name (Item, Which)
                    & " does not start on the alignment the file states");
         end loop;
         Assert (Containers.File_Size (Item) mod 64 = 0,
                 "the last tensor was not padded to the alignment");

         --  A row of 96 cannot hold a super-block: Q4_K falls back to
         --  Q5_0. The router and the norm are not quantized at all.
         Assert (Format_Of ("blk.0.attn_q.weight") = G.Type_Q5_0,
                 "a 96-wide Q4_K row did not fall back to Q5_0");
         Assert (Format_Of ("blk.0.ffn_gate_inp.weight") = G.Type_F32,
                 "the router was quantized");
         Assert (Format_Of ("blk.0.attn_norm.weight") = G.Type_F32,
                 "the norm was quantized");

         --  The keys weighted by their mean, and each expert by its own
         --  slice over its own count.
         Assert (Bytes_Of ("blk.0.attn_k.weight")
                 = Quantizer.Encode_Weighted
                     (Keys, Mean (Key_Sums, 4.0), Quantizer.Q4_K),
                 "the keys were not weighted by the matrix's mean");
         Assert (Bytes_Of ("blk.0.ffn_up_exps.weight")
                 = Quantizer.Encode_Weighted
                     (Experts (0 .. 511),
                      Mean (Expert_Sums (0 .. 255), 8.0), Quantizer.Q4_K)
                   & Quantizer.Encode_Weighted
                       (Experts (512 .. 1023),
                        Mean (Expert_Sums (256 .. 511), 2.0),
                        Quantizer.Q4_K),
                 "the experts were not weighted an expert at a time");

         --  Every key the type it was.
         Assert (Containers.Metadata_Kind
                   (Item, Containers.Find (Item, "fixture.small"))
                 = G.Value_Int8,
                 "a small signed key changed type");
         Containers.Get_Integer
           (Item, "fixture.small", -128, 127, Whole, Status);
         Assert (E.Is_Ok (Status) and then Whole = -5,
                 "a negative small key did not survive");
         Assert (Containers.Metadata_Kind
                   (Item, Containers.Find (Item, "fixture.wide"))
                 = G.Value_UInt16,
                 "a sixteen-bit key changed type");
         Assert (Containers.Metadata_Kind
                   (Item, Containers.Find (Item, "fixture.double"))
                 = G.Value_Float64,
                 "a binary64 key was narrowed");
         Containers.Get_Float
           (Item, "fixture.double", -1.0, 1.0, Real, Status);
         Assert (E.Is_Ok (Status) and then Real = 0.1,
                 "a binary64 key lost its value");
         Containers.Get_Boolean_Element (Item, "fixture.flags", 2, Flag, Status);
         Assert (E.Is_Ok (Status) and then not Flag,
                 "a flag array did not survive");
         Assert (Containers.Metadata_Element_Kind
                   (Item, Containers.Find (Item, "fixture.shorts"))
                 = G.Value_Int16,
                 "a sixteen-bit array changed type");
         Containers.Get_Integer_Element
           (Item, "fixture.shorts", 1, Whole, Status);
         Assert (E.Is_Ok (Status) and then Whole = -2,
                 "a negative array element did not survive");
         Containers.Get_Float_Element
           (Item, "fixture.doubles", 1, Real, Status);
         Assert (E.Is_Ok (Status) and then Real = 0.1,
                 "a binary64 array was narrowed");

         --  And the keys that describe the quantizing.
         Containers.Get_Integer
           (Item, "general.file_type", 0, 1000, Whole, Status);
         Assert (E.Is_Ok (Status) and then Whole = 15,
                 "general.file_type is not llama.cpp's number for Q4_K");
         Containers.Get_Integer
           (Item, "general.quantization_version", 0, 1000, Whole, Status);
         Assert (E.Is_Ok (Status) and then Whole = 2,
                 "no quantization version was written");
         Assert (Containers.String_Value (Item, "quantize.imatrix.file")
                 = Matrix_Path,
                 "the matrix was not recorded");
         Assert (Containers.String_Value (Item, "quantize.imatrix.dataset")
                 = "corpus.txt",
                 "the matrix's corpus was not recorded");
         Containers.Get_Integer
           (Item, "quantize.imatrix.entries_count", 0, 1000, Whole, Status);
         Assert (E.Is_Ok (Status) and then Whole = 2,
                 "the matrix's entries were not counted");
         Containers.Get_Integer
           (Item, "quantize.imatrix.chunks_count", 0, 1000, Whole, Status);
         Assert (E.Is_Ok (Status) and then Whole = 3,
                 "the matrix's chunks were not recorded");

         Containers.Close (Item);
         Model_Runner.Byte_Sources.Files.Close (Source);
      end;

      --  A matrix the wrong size for a tensor it names is one for another
      --  model, and llama.cpp stops rather than quantize that tensor
      --  unweighted without a word.
      Write_Matrix (Wrong_Path, 128);
      Quantize_Run.Run
        (Source_Path, "q4_k", Out_Path, "", Wrong_Path, Result);
      Assert (not Result.Ran,
              "a matrix the wrong size for the keys was used anyway");

      --  One file of a split model is not a model.
      Write_Source (Split_Path, Split => True);
      Quantize_Run.Run (Split_Path, "q4_k", Out_Path, "", "", Result);
      Assert (not Result.Ran, "one file of a split model was quantized");
   end Quantizing_A_File_Writes_What_Llama_Writes;

   --  An importance matrix is collected as llama-imatrix collects one:
   --  each chunk begun with the model's beginning marker, only the layers'
   --  matrices, and every one of them.
   procedure A_Matrix_Is_Collected_As_Llama_Collects_It
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      Model_Path : constant String := "obj/imatrix-model.gguf";

      Chunk : constant := 16;

      --  Three corpora of plain 'c's, the second with its first chunk-two
      --  character changed and the third with one inside chunk two changed.
      --  The marker and the leading space are the first two positions, so
      --  character k is position k + 3, and chunk two starts at position
      --  Chunk + 1.
      Plain_Text : constant String (1 .. 48) := [others => 'c'];

      procedure Save (Path, Text : String) is
         Handle : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (Handle, Ada.Text_IO.Out_File, Path);
         Ada.Text_IO.Put (Handle, Text);
         Ada.Text_IO.Close (Handle);
      end Save;

      --  One corpus path for all three: the file records the corpus's
      --  name, and the three are to differ only where the text does.
      procedure Collect (Text, Into : String) is
         Result : Imatrix_Run.Report;
      begin
         Save ("obj/imatrix-corpus.txt", Text);
         Imatrix_Run.Run
           (Model_Path, "obj/imatrix-corpus.txt", Chunk => Chunk, Chunks => 2,
            Threads => 1, Into => Into, Result => Result);
         Assert (Result.Ran,
                 "no matrix was collected: "
                 & Result.Detail (1 .. Result.Detail_Up));
      end Collect;

      function Image_Of (Path : String) return String
      is (Project_Tools.Files.Read_Raw_File (Path));

      Changed_Start : String := Plain_Text;
      Changed_Later : String := Plain_Text;
   begin
      Tiny_Model.Write (Model_Path, Room => 64);

      Changed_Start (Chunk - 1) := 'a';
      Changed_Later (Chunk + 2) := 'a';

      Collect (Plain_Text, "obj/imatrix-plain.gguf");
      Collect (Changed_Start, "obj/imatrix-start.gguf");
      Collect (Changed_Later, "obj/imatrix-later.gguf");

      Assert (Image_Of ("obj/imatrix-later.gguf")
              /= Image_Of ("obj/imatrix-plain.gguf"),
              "a changed token inside a chunk changed nothing, so the "
              & "comparison below proves nothing");
      Assert (Image_Of ("obj/imatrix-start.gguf")
              = Image_Of ("obj/imatrix-plain.gguf"),
              "the token a chunk starts with was read; llama-imatrix puts "
              & "the beginning marker in its place");

      declare
         Source : Model_Runner.Byte_Sources.Files.File_Source;
         Item   : Containers.Container;
         Status : E.Error_Info;
         Named  : Natural := 0;
      begin
         Model_Runner.Byte_Sources.Files.Open
           (Source, "obj/imatrix-plain.gguf", Status => Status);
         Containers.Reader.Parse (Item, Source, Status => Status);
         Assert (E.Is_Ok (Status), "the matrix did not parse");

         for Which in 1 .. Containers.Tensor_Count (Item) loop
            declare
               Name : constant String := Containers.Tensor_Name (Item, Which);
            begin
               Assert (Name'Length > 4
                       and then Name (Name'First .. Name'First + 3) = "blk.",
                       Name & " was collected, and only the layers' "
                       & "matrices are");
               Named := Named + 1;
            end;
         end loop;

         --  Seven matrices a layer, two of them for each: a sum and a
         --  count. More than a list that stopped early would hold.
         Assert (Named = 2 * 7 * Tiny_Model.Layers,
                 Natural'Image (Named / 2) & " matrices collected, where the "
                 & "model has" & Natural'Image (7 * Tiny_Model.Layers));

         Containers.Close (Item);
         Model_Runner.Byte_Sources.Files.Close (Source);
      end;

      --  Each rule on its own: on the fixture the head meets one row, so
      --  either rule alone keeps it out and neither is held by the above.
      Assert (Imatrix_Run.Counted ("blk.0.attn_q.weight", 16),
              "a layer's matrix met by sixteen rows was left out");
      Assert (not Imatrix_Run.Counted ("blk.0.attn_q.weight", 15),
              "a product of fifteen rows was counted; llama-imatrix "
              & "skips fewer than sixteen");
      Assert (not Imatrix_Run.Counted ("output.weight", 512),
              "the output projection was counted; llama-imatrix counts "
              & "only the layers' matrices");
      Assert (not Imatrix_Run.Counted ("blk", 512),
              "a name shorter than the layer prefix was counted");
      Assert (Imatrix_Run.Counted ("output.weight", 512, Output => True)
              and then not Imatrix_Run.Counted
                             ("output.weight", 15, Output => True),
              "the output projection asked for was not counted as "
              & "llama-imatrix's --process-output counts it");
   end A_Matrix_Is_Collected_As_Llama_Collects_It;

   --  A mixture's experts are collected as llama-imatrix collects them:
   --  under the stack's name, a row of sums and a count an expert, every
   --  routed product counted however few rows it had, and the down
   --  projection told its gated activation rather than the layer's input.
   procedure A_Mixture_Matrix_Keeps_An_Expert_Apart
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      Model_Path : constant String := "obj/imatrix-mixture.gguf";
      Into       : constant String := "obj/imatrix-mixture-matrix.gguf";
      Chunk      : constant := 16;
      Chunks     : constant := 2;
      Used       : constant := 2;

      function Bits is new Ada.Unchecked_Conversion
        (Interfaces.Unsigned_32, Interfaces.IEEE_Float_32);

      Model_Source, Source : Model_Runner.Byte_Sources.Files.File_Source;
      Model, Item          : Containers.Container;
      Status               : E.Error_Info;
      Result               : Imatrix_Run.Report;
      Stacks               : Natural := 0;

      function Reals (Name : String) return N.Real_Array is
         Which : constant Natural := Containers.Find_Tensor (Item, Name);
         Held  : B.Byte_Array
           (0 .. B.Byte_Count (Containers.Tensor_Bytes (Item, Which)) - 1);
         Said  : E.Error_Info;
         Out_Of : N.Real_Array (0 .. N.Element_Count (Held'Length / 4) - 1);
      begin
         Model_Runner.Byte_Sources.Files.Read
           (Source, B.Byte_Count (Containers.Tensor_Offset (Item, Which)),
            Held, Said);
         for Index in Out_Of'Range loop
            declare
               At_Byte : constant B.Byte_Count := B.Byte_Count (Index) * 4;
               Word    : Interfaces.Unsigned_32 := 0;
            begin
               for K in reverse 0 .. 3 loop
                  Word := Interfaces.Shift_Left (Word, 8)
                    or Interfaces.Unsigned_32 (Held (At_Byte + B.Byte_Count (K)));
               end loop;
               Out_Of (Index) := N.Real (Bits (Word));
            end;
         end loop;
         return Out_Of;
      end Reals;
   begin
      Tiny_Model.Write
        (Model_Path, Room => 64, Kind => Tiny_Model.Qwen3_MoE,
         Shape => Tiny_Model.Mixed);
      Project_Tools.Files.Write_Raw_File
        ("obj/imatrix-corpus.txt", String'(1 .. 48 => 'c'));
      Imatrix_Run.Run
        (Model_Path, "obj/imatrix-corpus.txt", Chunk => Chunk,
         Chunks => Chunks, Threads => 2, Into => Into, Result => Result);
      Assert (Result.Ran,
              "no matrix was collected: "
              & Result.Detail (1 .. Result.Detail_Up));

      Model_Runner.Byte_Sources.Files.Open
        (Model_Source, Model_Path, Status => Status);
      Containers.Reader.Parse (Model, Model_Source, Status => Status);
      Assert (E.Is_Ok (Status), "the model did not parse");
      Model_Runner.Byte_Sources.Files.Open (Source, Into, Status => Status);
      Containers.Reader.Parse (Item, Source, Status => Status);
      Assert (E.Is_Ok (Status), "the matrix did not parse");

      for Which in 1 .. Containers.Tensor_Count (Model) loop
         declare
            Name : constant String := Containers.Tensor_Name (Model, Which);
            Stack : constant Boolean :=
              Containers.Tensor_Rank (Model, Which) = 3;
         begin
            if Stack then
               Stacks := Stacks + 1;
               declare
                  Sums_At : constant Natural :=
                    Containers.Find_Tensor (Item, Name & ".in_sum2");
                  Counts_At : constant Natural :=
                    Containers.Find_Tensor (Item, Name & ".counts");
                  Experts : constant Natural :=
                    Natural (Containers.Tensor_Dimension (Model, Which, 3));
                  Columns : constant Natural :=
                    Natural (Containers.Tensor_Dimension (Model, Which, 1));
               begin
                  Assert (Sums_At /= 0 and then Counts_At /= 0,
                          Name & " was not collected; every routed "
                          & "product is");
                  Assert (Containers.Tensor_Rank (Item, Sums_At) = 2
                          and then Natural (Containers.Tensor_Dimension
                                              (Item, Sums_At, 1)) = Columns
                          and then Natural (Containers.Tensor_Dimension
                                              (Item, Sums_At, 2)) = Experts,
                          Name & "'s sums are not a row an expert");
                  Assert (Natural (Containers.Tensor_Dimension
                                     (Item, Counts_At, 1)) = 1
                          and then Natural (Containers.Tensor_Dimension
                                              (Item, Counts_At, 2)) = Experts,
                          Name & "'s counts are not one an expert");

                  declare
                     Counts : constant N.Real_Array :=
                       Reals (Name & ".counts");
                     Total  : N.Real := 0.0;
                     Busy   : Natural := 0;
                  begin
                     for C of Counts loop
                        Total := Total + C;
                        if C > 0.0 then
                           Busy := Busy + 1;
                        end if;
                     end loop;
                     Assert (Natural (Total) = Chunk * Chunks * Used,
                             Name & " counted" & Natural'Image (Natural (Total))
                             & " routed rows, where"
                             & Natural'Image (Chunk * Chunks * Used)
                             & " were routed");
                     Assert (Busy >= 2,
                             Name & " gave every row to one expert");

                     --  Each expert's row of sums is its own: squares
                     --  where it was given rows, and none where it was
                     --  not.
                     declare
                        Sums : constant N.Real_Array :=
                          Reals (Name & ".in_sum2");
                     begin
                        for Expert in 0 .. Experts - 1 loop
                           declare
                              Mass : N.Real := 0.0;
                              From : constant N.Element_Count :=
                                Sums'First
                                + N.Element_Count (Expert)
                                  * N.Element_Count (Columns);
                           begin
                              for Column in 0 .. N.Element_Count (Columns) - 1
                              loop
                                 Mass := Mass + Sums (From + Column);
                              end loop;
                              Assert
                                ((Mass > 0.0)
                                 = (Counts (Counts'First
                                            + N.Element_Count (Expert)) > 0.0),
                                 Name & " expert" & Natural'Image (Expert)
                                 & "'s sums do not follow its count");
                           end;
                        end loop;
                     end;
                  end;
               end;
            end if;
         end;
      end loop;

      Assert (Stacks > 0, "the fixture has no stacks of experts");

      --  The same collected on the device, the output projection with it:
      --  every matrix the processor's file has, counted alike, and the
      --  output projection over every position.
      declare
         Device_Into : constant String := "obj/imatrix-mixture-device.gguf";
         Device_Source : Model_Runner.Byte_Sources.Files.File_Source;
         Device_Item   : Containers.Container;
         Awake  : Boolean;
      begin
         Model_Runner.Backend.Device.Open (Awake);
         Model_Runner.Backend.Device.Close;
         if Awake then
            Imatrix_Run.Run
              (Model_Path, "obj/imatrix-corpus.txt", Chunk => Chunk,
               Chunks => Chunks, Threads => 2, Into => Device_Into,
               Result => Result,
               Backend => Model_Runner.Backend.Backend_Device,
               Process_Output => True);
            Model_Runner.Backend.Device.Close;
            Assert (Result.Ran,
                    "no matrix was collected on the device: "
                    & Result.Detail (1 .. Result.Detail_Up));
            Model_Runner.Byte_Sources.Files.Open
              (Device_Source, Device_Into, Status => Status);
            Containers.Reader.Parse (Device_Item, Device_Source, Status => Status);
            Assert (E.Is_Ok (Status), "the device's matrix did not parse");
            for Which in 1 .. Containers.Tensor_Count (Item) loop
               Assert (Containers.Find_Tensor
                         (Device_Item, Containers.Tensor_Name (Item, Which)) /= 0,
                       Containers.Tensor_Name (Item, Which)
                       & " was not collected on the device");
            end loop;
            declare
               Head : constant Natural :=
                 Containers.Find_Tensor (Device_Item, "output.weight.counts");
            begin
               Assert (Head /= 0
                       and then Containers.Find_Tensor (Item, "output.weight.counts") = 0,
                       "the output projection was collected unasked, or not "
                       & "when asked");
            end;
            Containers.Close (Device_Item);
            Model_Runner.Byte_Sources.Files.Close (Device_Source);
         end if;
      end;

      --  Gate and up read the same rows; down reads what the gate made of
      --  them, which is not the layer's input.
      declare
         Gate : constant N.Real_Array :=
           Reals ("blk.0.ffn_gate_exps.weight.in_sum2");
         Up   : constant N.Real_Array :=
           Reals ("blk.0.ffn_up_exps.weight.in_sum2");
         Down : constant N.Real_Array :=
           Reals ("blk.0.ffn_down_exps.weight.in_sum2");
         use type N.Real_Array;
      begin
         Assert (Gate = Up, "the gate and the up projection were told "
                 & "different rows of one input");
         Assert (Down'Length /= Gate'Length or else Down /= Gate,
                 "the down projection was told the layer's input");
      end;

      Containers.Close (Item);
      Model_Runner.Byte_Sources.Files.Close (Source);
      Containers.Close (Model);
      Model_Runner.Byte_Sources.Files.Close (Model_Source);
   end A_Mixture_Matrix_Keeps_An_Expert_Apart;

   procedure Claimed_Array_Is_Refused
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      --  Within every declared limit, and far past the end of the file.
      Elements : constant := 4_000_000;

      Builder : Fixtures.Builder;
      Image   : B.Byte_Array_Access;
   begin
      Fixtures.Reset (Builder);
      Fixtures.Add_String (Builder, "general.architecture", "llama");
      Fixtures.Begin_Array
        (Builder, "fixture.claimed", G.Value_Float32, Elements);
      Fixtures.End_Array (Builder);
      Fixtures.Build (Builder, Image);

      Assert (Image.all'Length < 1024,
              "the fixture is supposed to be small, not large");
      Refused_As_Truncated (Image.all, "an array claimed but absent");
      B.Free (Image);
   end Claimed_Array_Is_Refused;

   --  And a string, whose length the file also chooses.
   procedure Claimed_String_Is_Refused
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Builder : Fixtures.Builder;
      Image   : B.Byte_Array_Access;
   begin
      Fixtures.Reset (Builder);
      Fixtures.Add_String (Builder, "general.architecture", "llama");
      Fixtures.Add_String (Builder, "fixture.claimed", "short");
      Fixtures.Build (Builder, Image);

      --  Say the value is eight megabytes long and leave the file as it is:
      --  within the string limit, nowhere near within the file.
      Fixtures.Poke_U64
        (Image.all,
         Fixtures.Field_Position (Builder, Fixtures.String_Value_Length, 2),
         8 * 1024 * 1024);

      Assert (Image.all'Length < 1024,
              "the fixture is supposed to be small, not large");
      Refused_As_Truncated (Image.all, "a string claimed but absent");
      B.Free (Image);
   end Claimed_String_Is_Refused;

   --  A string longer than one validation window is judged whole.
   --
   --  The reader checks a long string's encoding a window at a time, so that
   --  a string as long as the limit allows never becomes one object. Two
   --  things can go wrong at a window edge and neither is visible in a short
   --  string: a sequence split across the edge can be read as truncated, and
   --  a window after the first can go unchecked.
   procedure Long_Strings_Are_Judged_Across_Windows
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      --  The reader's window is 64 KiB; these sit either side of that edge.
      Edge : constant := 64 * 1024;

      procedure Parses (Value : String; Ok : Boolean; What : String) is
         Builder : Fixtures.Builder;
         Image   : B.Byte_Array_Access;
         Item    : Containers.Container;
         Status  : E.Error_Info;
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
         Fixtures.Add_String (Builder, "fixture.long", Value);
         Fixtures.Build (Builder, Image);

         Parse_Image (Image.all, Item, Status);
         if Ok then
            Assert (E.Is_Ok (Status),
                    What & ": refused with "
                    & E.Error_Code'Image (Status.Code));
         else
            Assert (Status.Code = E.GGUF_Invalid_UTF8,
                    What & ": expected GGUF_INVALID_UTF8 but got "
                    & E.Error_Code'Image (Status.Code));
         end if;
         Containers.Close (Item);
         B.Free (Image);
      end Parses;

      --  Three bytes of one code point, laid across the window edge so that
      --  the first window ends in the middle of it.
      Straddling : String (1 .. Edge + 8) := [others => 'a'];

      --  Well-formed until well past the first window.
      Late_Fault : String (1 .. Edge + 4096) := [others => 'a'];
   begin
      Straddling (Edge - 1) := Character'Val (16#E2#);
      Straddling (Edge)     := Character'Val (16#82#);
      Straddling (Edge + 1) := Character'Val (16#AC#);
      Parses (Straddling, True, "a code point split by the window edge");

      Late_Fault (Edge + 2048) := Character'Val (16#80#);
      Parses (Late_Fault, False, "a fault past the first window");
   end Long_Strings_Are_Judged_Across_Windows;

   --  A wrong magic is rejected before anything else is read.
   procedure Invalid_Magic (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
   begin
      Assert (Status_After_Edit (0, [1 => 16#00#]) = E.GGUF_Invalid_Magic,
              "corrupt magic not rejected");
   end Invalid_Magic;

   --  Versions outside the supported window are rejected as unsupported, not
   --  as malformed.
   procedure Unsupported_Version (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
   begin
      Assert (Status_After_Edit (4, B.Put_U32 (1)) = E.GGUF_Unsupported_Version,
              "version 1 accepted");
      Assert (Status_After_Edit (4, B.Put_U32 (4)) = E.GGUF_Unsupported_Version,
              "future version accepted");
   end Unsupported_Version;

   --  An implausible tensor or metadata count is rejected against the limits
   --  before any loop is sized from it.
   procedure Excessive_Counts (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
   begin
      Assert (Status_After_Edit (8, B.Put_U64 (16#FFFF_FFFF#))
              = E.GGUF_Tensor_Count_Too_Large,
              "huge tensor count accepted");
      Assert (Status_After_Edit (16, B.Put_U64 (16#FFFF_FFFF#))
              = E.GGUF_Metadata_Count_Too_Large,
              "huge metadata count accepted");
   end Excessive_Counts;

   --  Truncation at any offset is a structured rejection, never an exception.
   --
   --  Any offset short of the last tensor's last byte. The builder pads the
   --  last tensor to the alignment as llama.cpp's writer does, and a file
   --  cut inside that padding still holds every byte a tensor names --
   --  which the reader, like the reference's, accepts.
   procedure Truncation_Is_Structured
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Image : B.Byte_Array_Access;
      Whole : B.Byte_Count := 0;
   begin
      Build_Valid (Image);

      declare
         Item   : Containers.Container;
         Status : E.Error_Info;
      begin
         Parse_Image (Image.all, Item, Status);
         Assert (E.Is_Ok (Status), "the untruncated file was refused");
         for Index in 1 .. Containers.Tensor_Count (Item) loop
            Whole := B.Byte_Count'Max
              (Whole,
               B.Byte_Count (Containers.Tensor_Offset (Item, Index)
                             + Containers.Tensor_Bytes (Item, Index)));
         end loop;
         Containers.Close (Item);
      end;

      Assert (Whole < Image.all'Length,
              "the last tensor was not padded to the alignment");

      for Length in B.Byte_Count range 0 .. Whole - 1 loop
         declare
            Item   : Containers.Container;
            Status : E.Error_Info;
            Prefix : constant B.Byte_Array :=
              Image.all (Image.all'First .. Image.all'First + Length - 1);
         begin
            Parse_Image (Prefix, Item, Status);
            Assert (E.Is_Error (Status),
                    "truncated file accepted at length"
                    & B.Byte_Count'Image (Length));
            Assert (not Containers.Is_Valid (Item),
                    "truncated file left a valid container");
            Containers.Close (Item);
         end;
      end loop;

      B.Free (Image);
   end Truncation_Is_Structured;

   --  A duplicate metadata key is rejected rather than silently shadowed.
   procedure Duplicate_Metadata_Key
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Builder : Fixtures.Builder;
      Image   : B.Byte_Array_Access;
   begin
      Fixtures.Reset (Builder);
      Fixtures.Add_String (Builder, "general.architecture", "llama");
      Fixtures.Add_String (Builder, "general.architecture", "llama");
      Fixtures.Build (Builder, Image);

      declare
         Item   : Containers.Container;
         Status : E.Error_Info;
      begin
         Parse_Image (Image.all, Item, Status);
         Assert (Status.Code = E.GGUF_Duplicate_Metadata_Key,
                 "duplicate key accepted");
         Containers.Close (Item);
      end;

      B.Free (Image);
   end Duplicate_Metadata_Key;

   --  A duplicate tensor name is rejected.
   procedure Duplicate_Tensor_Name
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Builder : Fixtures.Builder;
      Image   : B.Byte_Array_Access;
   begin
      Fixtures.Reset (Builder);
      Fixtures.Add_Tensor
        (Builder, "a.weight", [4], G.Type_F32,
         Fixtures.Encode_F32 (Fixtures.Sequence (4, 1)));
      Fixtures.Add_Tensor
        (Builder, "a.weight", [4], G.Type_F32,
         Fixtures.Encode_F32 (Fixtures.Sequence (4, 2)));
      Fixtures.Build (Builder, Image);

      declare
         Item   : Containers.Container;
         Status : E.Error_Info;
      begin
         Parse_Image (Image.all, Item, Status);
         Assert (Status.Code = E.GGUF_Duplicate_Tensor_Name,
                 "duplicate tensor name accepted");
         Containers.Close (Item);
      end;

      B.Free (Image);
   end Duplicate_Tensor_Name;

   --  Invalid UTF-8 in a metadata string is rejected.
   procedure Invalid_UTF8_Rejected
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Builder : Fixtures.Builder;
      Image   : B.Byte_Array_Access;
   begin
      Fixtures.Reset (Builder);
      --  A lone continuation byte can never begin a well-formed sequence.
      Fixtures.Add_String
        (Builder, "general.name", [1 => Character'Val (16#80#)]);
      Fixtures.Build (Builder, Image);

      declare
         Item   : Containers.Container;
         Status : E.Error_Info;
      begin
         Parse_Image (Image.all, Item, Status);
         Assert (Status.Code = E.GGUF_Invalid_UTF8, "invalid UTF-8 accepted");
         Containers.Close (Item);
      end;

      B.Free (Image);
   end Invalid_UTF8_Rejected;

   --  A quantized tensor whose contiguous dimension is not a whole number of
   --  blocks is rejected.
   procedure Block_Misalignment (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Builder : Fixtures.Builder;
      Image   : B.Byte_Array_Access;
   begin
      Fixtures.Reset (Builder);
      --  Q8_0 stores 32 elements per block; 20 is not a multiple of 32.
      Fixtures.Add_Tensor
        (Builder, "a.weight", [20], G.Type_Q8_0, B.Byte_Array'(1 .. 34 => 0));
      Fixtures.Build (Builder, Image);

      declare
         Item   : Containers.Container;
         Status : E.Error_Info;
      begin
         Parse_Image (Image.all, Item, Status);
         Assert (Status.Code = E.GGUF_Block_Misalignment,
                 "misaligned quantized dimension accepted");
         Containers.Close (Item);
      end;

      B.Free (Image);
   end Block_Misalignment;

   --  A tensor whose declared range runs past the end of the file is rejected.
   procedure Tensor_Out_Of_Bounds (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Image : B.Byte_Array_Access;
      Found : Boolean := False;
   begin
      Build_Valid (Image);

      --  Overwrite the last tensor's relative offset with a value far beyond
      --  the file. The descriptor table is the last thing before the data
      --  section, so the final eight bytes of it hold that offset.
      declare
         Item   : Containers.Container;
         Status : E.Error_Info;
      begin
         Parse_Image (Image.all, Item, Status);
         Assert (E.Is_Ok (Status), "fixture did not parse");
         Containers.Close (Item);
      end;

      for Probe in B.Byte_Count range 0 .. Image.all'Length - 8 loop
         declare
            Copy   : B.Byte_Array := Image.all;
            Item   : Containers.Container;
            Status : E.Error_Info;
         begin
            Copy (Copy'First + Probe .. Copy'First + Probe + 7) :=
              B.Put_U64 (16#0001_0000_0000#);
            Parse_Image (Copy, Item, Status);
            if Status.Code = E.GGUF_Tensor_Out_Of_Bounds then
               Found := True;
            end if;
            Containers.Close (Item);
         end;
         exit when Found;
      end loop;

      Assert (Found, "no edit produced an out-of-bounds tensor rejection");
      B.Free (Image);
   end Tensor_Out_Of_Bounds;

   --  Trailing bytes after the last tensor are rejected by default and
   --  accepted when the policy allows them.
   procedure Trailing_Data_Policy (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Image    : B.Byte_Array_Access;
      Relaxed  : Model_Runner.Limits.Model_Limits :=
        Model_Runner.Limits.Default_Model_Limits;
   begin
      Build_Valid (Image);

      declare
         Extended : constant B.Byte_Array :=
           Image.all & B.Byte_Array'(1 .. 16 => 16#AB#);
         Item     : Containers.Container;
         Status   : E.Error_Info;
      begin
         Parse_Image (Extended, Item, Status);
         Assert (Status.Code = E.GGUF_Trailing_Data,
                 "trailing data accepted by default");
         Containers.Close (Item);

         Relaxed.Allow_Trailing_Data := True;
         Parse_Image (Extended, Item, Status, Relaxed);
         Assert (E.Is_Ok (Status), "trailing data rejected under relaxed policy");
         Containers.Close (Item);
      end;

      B.Free (Image);
   end Trailing_Data_Policy;

   --  A mutation campaign over the synthetic model produces only controlled
   --  outcomes: nothing escapes as an exception and no invalid container is
   --  accepted into a usable state. The seeds are fixed, so this case is
   --  deterministic and reproducible; larger campaigns run through
   --  "tests fuzz".
   procedure Mutation_Corpus_Is_Controlled
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
   begin
      --  Strict validation used to turn this poisoned first-layer residual
      --  into an internal fault in the next layer's numerical kernel.
      declare
         use type Fuzzing.Outcome;
         Result : constant Fuzzing.Outcome := Fuzzing.Run_Case (1, 275);
      begin
         Assert (Result = Fuzzing.Accepted and then Fuzzing.Last_Case_Prepared
                 and then not Fuzzing.Last_Case_Ran,
                 "seed 1 case 275 did not refuse the non-finite forward pass: " & Result'Image);
      end;

      --  A NaN passed to one of these guarded wrappers used to raise on the
      --  Is_Finite call itself under strict validity checking. They are the
      --  boundary that turns arbitrary model bytes into controlled values.
      declare
         pragma Suppress (Validity_Check);
         NaN : constant N.Wide_Real :=
           N.Wide_From_Bits (16#7FF8_0000_0000_0001#);
      begin
         Assert (not N.Is_Finite (NaN), "the wide NaN was classified as finite");
         Assert (N.Sqrt (NaN) = 0.0, "sqrt did not contain a NaN");
         Assert (N.Exp (NaN) = 0.0, "exp did not contain a NaN");
         Assert (N.Cos (NaN) = 1.0, "cos did not contain a NaN");
         Assert (N.Sin (NaN) = 0.0, "sin did not contain a NaN");
         Assert (N.Log (NaN) = 0.0, "log did not contain a NaN");
         Assert (N.Power (NaN, 1.0) = 0.0, "power did not contain a NaN base");
         Assert (N.Power (1.0, NaN) = 0.0, "power did not contain a NaN exponent");
         Assert (N.Is_Finite (N.Tanh (NaN)), "tanh returned a non-finite value for a NaN");
      end;

      declare
         use type Fuzzing.Outcome;
         Result : constant Fuzzing.Outcome := Fuzzing.Run_Case (1_200, 793);
      begin
         Assert (Result = Fuzzing.Accepted and then Fuzzing.Last_Case_Prepared
                 and then not Fuzzing.Last_Case_Ran,
                 "seed 1200 case 793 did not refuse the non-finite normalization: " & Result'Image);
      end;

      declare
         --  These are classification inputs, not assumed finite operands.
         pragma Suppress (Validity_Check);
         Patterns : constant array (Positive range <>) of Interfaces.Unsigned_32 :=
           [16#7F80_0000#, 16#FF80_0000#, 16#7FC0_0001#, 16#7F80_0001#];
      begin
         for Width in N.Element_Count range 1 .. 17 loop
            for Pattern of Patterns loop
               for At_Elt in N.Element_Count range 0 .. Width - 1 loop
                  declare
                     Values : N.Real_Array (3 .. 3 + Width - 1) := [others => 1.0];
                  begin
                     Assert (Model_Runner.Kernels.All_Finite (Values), "finite row was refused");
                     Values (Values'First + At_Elt) := N.From_Bits (Pattern);
                     Assert (not Model_Runner.Kernels.All_Finite (Values),
                             "non-finite lane or scalar tail was accepted");
                  end;
               end loop;
            end loop;
         end loop;
      end;

      for Seed in Interfaces.Unsigned_64 range 1 .. 3 loop
         declare
            Result : Fuzzing.Report;
         begin
            Fuzzing.Run (Seed, 150, Result);

            Assert (Result.Escaped = 0,
                    "seed" & Interfaces.Unsigned_64'Image (Seed)
                    & ": an exception escaped the parser at case"
                    & Natural'Image (Result.First_Bad));
            Assert (Result.Invalid = 0,
                    "seed" & Interfaces.Unsigned_64'Image (Seed)
                    & ": an invalid container was accepted at case"
                    & Natural'Image (Result.First_Bad));

            Assert (Result.Internal = 0,
                    "seed" & Interfaces.Unsigned_64'Image (Seed)
                    & ": an internal fault occurred at case"
                    & Natural'Image (Result.First_Bad));

            --  The campaign has to actually reach the parser's rejection
            --  paths, otherwise it would pass by doing nothing.
            Assert (Result.Rejected > 0,
                    "seed" & Interfaces.Unsigned_64'Image (Seed)
                    & ": no mutation was rejected, so nothing was exercised");
         end;
      end loop;
   end Mutation_Corpus_Is_Controlled;

   ----------
   -- Name --
   ----------

   overriding function Name (T : Case_Type) return AUnit.Message_String is
      pragma Unreferenced (T);
   begin
      return AUnit.Format ("gguf container");
   end Name;

   --  Random bytes reinterpreted as floating point are frequently infinities
   --  or not-a-number, and a comparison against those says nothing. This
   --  forces every scale and every raw float in a buffer to a modest finite
   --  exponent, leaving the mantissas and the quantized payloads random.
   procedure Make_Finite
     (Data   : in out B.Byte_Array;
      Format : Model_Runner.GGUF.Tensor_Type;
      Blocks : N.Element_Count)
   is
      Width : constant B.Byte_Count :=
        B.Byte_Count (Model_Runner.GGUF.Block_Bytes (Format));

      --  Set the high byte of a half at a block-relative position.
      procedure Tame_Half (Block : N.Element_Count; At_Byte : B.Byte_Count) is
      begin
         Data (Data'First + B.Byte_Count (Block) * Width + At_Byte + 1) :=
           16#30#;
      end Tame_Half;
   begin
      for Block in 0 .. Blocks - 1 loop
         case Format is
            when Model_Runner.GGUF.Type_F32 =>
               Data (Data'First + B.Byte_Count (Block) * Width + 3) := 16#3E#;
            when Model_Runner.GGUF.Type_F16 =>
               Tame_Half (Block, 0);
            when Model_Runner.GGUF.Type_BF16 =>
               --  The top half of a binary32, so its second byte carries the
               --  sign and the exponent and this is the same taming the
               --  four-byte format gets, one byte lower.
               Data (Data'First + B.Byte_Count (Block) * Width + 1) := 16#3E#;
            when Model_Runner.GGUF.Type_Q4_0 | Model_Runner.GGUF.Type_Q8_0
               | Model_Runner.GGUF.Type_Q5_0
               | Model_Runner.GGUF.Type_IQ4_NL
               | Model_Runner.GGUF.Type_IQ4_XS =>
               --  One half-precision scale at the head. The super-block
               --  form's sub-block scales are integers and cannot be
               --  anything but finite, so its head is all there is to tame.
               Tame_Half (Block, 0);
            when Model_Runner.GGUF.Type_Q4_1 | Model_Runner.GGUF.Type_Q5_1 =>
               --  A scale and a minimum, both at the head.
               Tame_Half (Block, 0);
               Tame_Half (Block, 2);
            when Model_Runner.GGUF.Type_Q4_K | Model_Runner.GGUF.Type_Q5_K =>
               --  Scale and minimum both lead the block.
               Tame_Half (Block, 0);
               Tame_Half (Block, 2);
            when Model_Runner.GGUF.Type_Q6_K =>
               Tame_Half (Block, 208);
            when Model_Runner.GGUF.Type_Q3_K =>
               --  One factor only, at the very end of the block.
               Tame_Half (Block, 108);
            when Model_Runner.GGUF.Type_Q2_K =>
               --  Both factors sit at the end of this one, after the scales
               --  and the quants rather than before them.
               Tame_Half (Block, 80);
               Tame_Half (Block, 82);
            when Model_Runner.GGUF.Type_IQ1_S | Model_Runner.GGUF.Type_IQ2_XXS
               | Model_Runner.GGUF.Type_IQ2_XS | Model_Runner.GGUF.Type_IQ2_S
               | Model_Runner.GGUF.Type_IQ3_XXS | Model_Runner.GGUF.Type_IQ3_S =>
               --  The grid formats' one half leads the block.
               Tame_Half (Block, 0);
            when Model_Runner.GGUF.Type_IQ1_M =>
               --  Its half is spread a nibble at a time over the tops of
               --  the four scale words; the last word's top nibble is the
               --  half's sign and exponent.
               declare
                  At_Byte : constant B.Byte_Index :=
                    Data'First + B.Byte_Count (Block) * Width + 55;
               begin
                  Data (At_Byte) := (Data (At_Byte) and 16#0F#) or 16#30#;
               end;
            when others =>
               null;
         end case;
      end loop;
   end Make_Finite;

   --  The fused kernel and the reference decoder must agree, for every format.
   --
   --  Accumulate_Dot reads the block layouts a second time so that it can
   --  multiply without decoding into a buffer first. That is a real risk: a
   --  layout could be right in the decoder, whose golden vectors check it, and
   --  wrong in the kernel that every matrix product actually runs. This is
   --  what makes that impossible to miss.
   --
   --  The two are not required to be bit-identical. Folding the scale out of
   --  the block removes a rounding to single precision per element, so the
   --  fused result is the more accurate of the two; the check is that they
   --  agree to the precision the inputs carry.
   --  Decoding refuses every call it cannot fit, for every format.
   --
   --  These three entry points are the only places in the engine that read
   --  packed weights, and all three unpack with Index_Check, Range_Check and
   --  Overflow_Check suppressed. That is deliberate and it is measured: the
   --  checks cost the vectorizer the loops entirely. What makes it sound is
   --  the guard at the top of each, which establishes once that every index
   --  the loops will compute lies inside the buffers.
   --
   --  So that guard is not an ordinary refusal. It is the whole of the bounds
   --  checking for the hottest code in the program, and past it a short
   --  buffer is not a diagnostic but a read of whatever follows the array.
   --  Every condition of it is held here, for every format, because a format
   --  added later has the same guard and the same suppressions.
   --  The two compilations of the decoders answer the same bits.
   --
   --  One source is instantiated twice -- Decode_One and Decode_Span, once
   --  with the project's switches and once for a wider instruction set --
   --  and four formats are sent to the second where the host has those
   --  instructions. That is a second implementation of the same arithmetic
   --  in every sense that matters to a reader of the output, so the thing
   --  worth asserting is that it is not a second answer: same block, same
   --  span, same bits, or the wider one is wrong however fast it is.
   --
   --  Bit for bit rather than within a tolerance. The wider unit is compiled
   --  with contraction turned off exactly so that this can be an equality,
   --  and if that switch is ever dropped this is the test that says so.
   --
   --  Use_Wide_Decoders is what the backend calls once at elaboration, and
   --  what this drives directly. On a host without the instructions the
   --  wide instance is never entered: turning it on there would run
   --  instructions the processor has not got, so this asks the host the same
   --  question the backend asks and does nothing where the answer is no.
   --  A run packed in pieces is the run packed whole.
   --
   --  Quantize_Blocks exists so that the packing can be shared between
   --  tasks, and what makes that sound is that a block is independent of
   --  every other -- its own scale, its own bytes, its own total. So the
   --  assertion is equality and not a tolerance: cut anywhere, in any
   --  number of pieces, the bytes are the same bytes.
   --
   --  The pieces here are deliberately uneven and one of them is empty,
   --  because a share past the end of a short run is what a pool hands out
   --  when there are more workers than blocks.
   procedure Packing_In_Pieces_Is_Packing_Whole
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      package QI renames Model_Runner.Quantization.Integers;
      use type QI.Byte_Signed;

      Count   : constant N.Element_Count := 6;
      Columns : constant N.Element_Count := 128;
      Room    : constant N.Element_Count := Count * Columns;
      Blocks  : constant N.Element_Count :=
        QI.Packed_Blocks (Count, Columns);

      Vectors : N.Real_Array (0 .. Room - 1);

      Whole_Values, Piece_Values : QI.Signed_Array (0 .. Room - 1);
      Whole_Scales, Piece_Scales : N.Real_Array (0 .. Blocks - 1);
      Whole_Totals, Piece_Totals : QI.Sum_Array (0 .. Blocks - 1);
      Whole_Halves, Piece_Halves : QI.Sum_Array
        (0 .. Blocks * (QI.Activation_Block / QI.Activation_Half) - 1);

      Ok : Boolean;
   begin
      Assert (Blocks > 4, "the shape under test has too few blocks");

      for Index in Vectors'Range loop
         Vectors (Index) :=
           N.Real (Integer (Index) mod 29) - 14.0
           + N.Real (Integer (Index) mod 7) * 0.125;
      end loop;

      QI.Quantize_Vectors
        (Vectors, Count, Columns,
         Whole_Values, Whole_Scales, Whole_Totals, Whole_Halves,
         Ok);
      Assert (Ok, "the whole run was refused");

      --  Four pieces, uneven, the last of them empty.
      declare
         Cuts : constant array (1 .. 4) of N.Element_Count :=
           [1, 2, Blocks - 3, 0];
         From : N.Element_Count := 0;
      begin
         for Take of Cuts loop
            QI.Quantize_Blocks
              (Vectors, Count, Columns,
               From,
               (if Take = 0 then From - 1 else From + Take - 1),
               Piece_Values, Piece_Scales, Piece_Totals,
               Piece_Halves, Ok);
            Assert (Ok, "a piece of the run was refused");
            From := From + Take;
         end loop;

         Assert (From = Blocks, "the pieces do not cover the run");
      end;

      for Index in Whole_Values'Range loop
         Assert (Whole_Values (Index) = Piece_Values (Index),
                 "a byte differs at element"
                 & N.Element_Count'Image (Index));
      end loop;

      for Index in Whole_Scales'Range loop
         Assert (Whole_Scales (Index) = Piece_Scales (Index),
                 "a scale differs at block"
                 & N.Element_Count'Image (Index));
         Assert (Whole_Totals (Index) = Piece_Totals (Index),
                 "a total differs at block"
                 & N.Element_Count'Image (Index));
         Assert (Whole_Halves (Index * 2) = Piece_Halves (Index * 2)
                 and then Whole_Halves (Index * 2 + 1)
                          = Piece_Halves (Index * 2 + 1),
                 "a half differs at block"
                 & N.Element_Count'Image (Index));
         Assert (Whole_Halves (Index * 2) + Whole_Halves (Index * 2 + 1)
                 = Whole_Totals (Index),
                 "the two halves do not add up to the block's total at"
                 & N.Element_Count'Image (Index));
      end loop;

      --  And a range that leaves the run is refused rather than read.
      QI.Quantize_Blocks
        (Vectors, Count, Columns, 0, Blocks,
         Piece_Values, Piece_Scales, Piece_Totals, Piece_Halves, Ok);
      Assert (not Ok, "a range past the last block was accepted");
   end Packing_In_Pieces_Is_Packing_Whole;

   --  The two compilations of the activation packer answer the same bits.
   --
   --  Block_Pack and Block_Round are the packing written as machine code
   --  for the set that carries the byte dot product, and the loop beside
   --  them is the same packing written as Ada. What makes the pair sound is
   --  not that they are close: a quantized activation is a byte, and a byte
   --  that is one different is a different answer with no tolerance to hide
   --  in. So the assertion is equality.
   --
   --  THE ROUNDING IS THE PART THAT NEEDED A TEST. Ada rounds a tie away
   --  from zero and no rounding mode of the instruction does, so the
   --  machine code builds it out of a truncation and a fraction. A scale of
   --  exactly one is what puts a tie where the test can see it -- the
   --  largest magnitude is 127, so the inverse scale is 1.0 and the values
   --  are their own scaled selves -- and the run below holds every half
   --  from a half to nine and a half, both signs, and the two floats either
   --  side of a half besides.
   --
   --  The super-block arm is what a k-quant's activation takes: one scale
   --  over eight blocks rather than one each. Its deep compilation is two
   --  calls a super-block, Super_Extent for the largest magnitude and the
   --  finite test and Super_Round for the eight blocks' bytes and sums, so
   --  comparing that arm bit for bit, and handing it an infinity, is what
   --  tests those two.
   --
   --  On a host without the instructions the deep instance is never
   --  entered, so this asks the host the same question the backend asks and
   --  compares the baseline against itself where the answer is no.
   procedure Both_Packers_Answer_The_Same_Bits
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      package QI renames Model_Runner.Quantization.Integers;
      use type QI.Byte_Signed;

      Deep : constant Boolean := Model_Runner.Platform.Byte_Products;

      Columns : constant N.Element_Count := 256;
      Count   : constant N.Element_Count := 3;
      Room    : constant N.Element_Count := Count * Columns;
      Blocks  : constant N.Element_Count :=
        QI.Packed_Blocks (Count, Columns);

      Vectors : N.Real_Array (0 .. Room - 1);

      Plain_Values, Deep_Values : QI.Signed_Array (0 .. Room - 1);
      Plain_Scales, Deep_Scales : N.Real_Array (0 .. Blocks - 1);
      Plain_Totals, Deep_Totals : QI.Sum_Array (0 .. Blocks - 1);
      Plain_Halves, Deep_Halves : QI.Sum_Array
        (0 .. Blocks * (QI.Activation_Block / QI.Activation_Half) - 1);

      Ok : Boolean;

      --  Every arm compared the same way, so that adding one is adding a
      --  call rather than a paragraph.
      procedure Compare (Named : String; Super : Boolean);

      procedure Compare (Named : String; Super : Boolean) is
      begin
         QI.Use_Deep_Rows (False);
         QI.Quantize_Vectors
           (Vectors, Count, Columns,
            Plain_Values, Plain_Scales, Plain_Totals, Plain_Halves,
            Ok, Super => Super);
         Assert (Ok, Named & ": the baseline packer refused the run");

         QI.Use_Deep_Rows (Deep);
         QI.Quantize_Vectors
           (Vectors, Count, Columns,
            Deep_Values, Deep_Scales, Deep_Totals, Deep_Halves,
            Ok, Super => Super);
         Assert (Ok, Named & ": the chosen packer refused the run");

         for Index in Plain_Values'Range loop
            Assert (Plain_Values (Index) = Deep_Values (Index),
                    Named & ": the two compilations disagree at element"
                    & N.Element_Count'Image (Index) & ":"
                    & QI.Byte_Signed'Image (Plain_Values (Index))
                    & " against"
                    & QI.Byte_Signed'Image (Deep_Values (Index))
                    & ", from" & N.Real'Image (Vectors (Index)));
         end loop;

         for Block in Plain_Scales'Range loop
            Assert (Plain_Scales (Block) = Deep_Scales (Block),
                    Named & ": a scale differs at block"
                    & N.Element_Count'Image (Block));
            Assert (Plain_Totals (Block) = Deep_Totals (Block),
                    Named & ": a total differs at block"
                    & N.Element_Count'Image (Block));
            Assert (Plain_Halves (Block * 2) = Deep_Halves (Block * 2)
                    and then Plain_Halves (Block * 2 + 1)
                             = Deep_Halves (Block * 2 + 1),
                    Named & ": a half differs at block"
                    & N.Element_Count'Image (Block));
            Assert (Deep_Halves (Block * 2) + Deep_Halves (Block * 2 + 1)
                    = Deep_Totals (Block),
                    Named & ": the halves do not add up at block"
                    & N.Element_Count'Image (Block));
         end loop;
      end Compare;
   begin
      if not Deep then
         Note_Without ("byte dot product", "the packers' comparison");
         return;
      end if;

      --  A spread that uses the whole of a byte's range, with a tie every
      --  other element and the largest magnitude exactly 127 so that the
      --  scale is one and a tie stays a tie.
      for Index in Vectors'Range loop
         Vectors (Index) :=
           (if Index mod 2 = 0
            then N.Real (Integer (Index) mod 19) + 0.5
            else N.Real (Integer (Index) mod 23) - 11.25);

         if Index mod 32 = 5 then
            Vectors (Index) := -Vectors (Index);
         end if;
      end loop;

      --  The two floats either side of a half, which are what a rounding
      --  built out of an addition would get wrong.
      Vectors (Vectors'First + 3) := N.Real'Pred (0.5);
      Vectors (Vectors'First + 7) := N.Real'Succ (0.5);
      Vectors (Vectors'First + 11) := -N.Real'Pred (0.5);
      Vectors (Vectors'First + 13) := -N.Real'Succ (0.5);

      --  One block of zeros, which has no scale and no inverse.
      for Index in 0 .. 31 loop
         Vectors (Vectors'First + 64 + N.Element_Count (Index)) := 0.0;
      end loop;

      --  And the largest magnitude, once per block, so that every block's
      --  scale is one.
      for Block in 0 .. Blocks - 1 loop
         if Block /= 2 then
            Vectors (Vectors'First + Block * 32) := 127.0;
         end if;
      end loop;

      Compare ("a block's own scale", Super => False);
      Compare ("one scale over eight blocks", Super => True);

      --  A block holding something that is not a number is refused by both,
      --  rather than clamped by one of them.
      Fixtures.Put_Infinity (Vectors, Vectors'First + 40);

      QI.Use_Deep_Rows (False);
      QI.Quantize_Vectors
        (Vectors, Count, Columns,
         Plain_Values, Plain_Scales, Plain_Totals, Plain_Halves, Ok);
      Assert (not Ok, "the baseline packer accepted an infinity");

      QI.Use_Deep_Rows (Deep);
      QI.Quantize_Vectors
        (Vectors, Count, Columns,
         Deep_Values, Deep_Scales, Deep_Totals, Deep_Halves, Ok);
      Assert (not Ok, "the chosen packer accepted an infinity");

      --  And with one scale over eight blocks, where the infinity is
      --  found by Super_Extent's one reduction rather than a block's.
      QI.Quantize_Vectors
        (Vectors, Count, Columns,
         Deep_Values, Deep_Scales, Deep_Totals, Deep_Halves, Ok,
         Super => True);
      Assert (not Ok, "the chosen packer accepted an infinity in a super-block");

      QI.Use_Deep_Rows (Deep);
   end Both_Packers_Answer_The_Same_Bits;

   procedure Both_Decoders_Answer_The_Same_Bits
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      --  Compare selected wide/native paths with retained scalar paths,
      --  including Q4_K's explicit nibble kernel and Q8_0's span decoder.
      Formats : constant array (1 .. 8) of Model_Runner.GGUF.Tensor_Type :=
        [Model_Runner.GGUF.Type_Q5_0, Model_Runner.GGUF.Type_Q5_1,
         Model_Runner.GGUF.Type_IQ4_NL, Model_Runner.GGUF.Type_IQ4_XS,
         Model_Runner.GGUF.Type_Q8_0, Model_Runner.GGUF.Type_Q4_K,
         Model_Runner.GGUF.Type_Q2_K, Model_Runner.GGUF.Type_Q6_K];

      Wide : constant Boolean := Model_Runner.Platform.Wide_Vectors;
      Seen : Natural := 0;
   begin
      if not Wide then
         Note_Without ("wide vectors", "the decoders' comparison");
         return;
      end if;

      for Format of Formats loop
         declare
            Name : constant String := Model_Runner.GGUF.Type_Name (Format);
            Per  : constant N.Element_Count :=
              N.Element_Count (Model_Runner.GGUF.Block_Elements (Format));

            Blocks : constant N.Element_Count := 3;
            Room   : constant N.Element_Count := Per * Blocks;

            --  Values that use the whole of a block's range rather than a
            --  constant, so that a decoder reading the wrong bits answers
            --  differently rather than accidentally the same.
            Values : N.Real_Array (0 .. Room - 1);

            Plain_Span, Wide_Span : N.Real_Array (0 .. Room - 1);
            Ok : Boolean;
         begin
            for Index in Values'Range loop
               Values (Index) :=
                 N.Real (Integer (Index) mod 17) - 8.0
                 + N.Real (Integer (Index) mod 3) * 0.25;
            end loop;

            declare
               --  Named per format, because that is how the fixtures are
               --  written: one encoder a layout, so that a wrong one cannot
               --  be reached by a dispatch nobody reads.
               function Packed return B.Byte_Array
               is (case Format is
                     when Model_Runner.GGUF.Type_Q5_0 =>
                       Fixtures.Encode_Q5_0 (Values),
                     when Model_Runner.GGUF.Type_Q5_1 =>
                       Fixtures.Encode_Q5_1 (Values),
                     when Model_Runner.GGUF.Type_IQ4_NL =>
                       Fixtures.Encode_IQ4_NL (Values),
                     when Model_Runner.GGUF.Type_IQ4_XS =>
                       Fixtures.Encode_IQ4_XS (Values),
                     when Model_Runner.GGUF.Type_Q8_0 =>
                       Fixtures.Encode_Q8_0 (Values),
                     when Model_Runner.GGUF.Type_Q4_K =>
                       Fixtures.Encode_Q4_K (Values),
                     when Model_Runner.GGUF.Type_Q2_K =>
                       Fixtures.Encode_Q2_K (Values),
                     when others => Fixtures.Encode_Q6_K (Values));

               Data : constant B.Byte_Array := Packed;
            begin
               Q.Use_Wide_Decoders (False);
               Q.Decode_Blocks (Format, Data, 0, Blocks, Plain_Span, Ok);
               Assert (Ok, Name & ": the baseline decoders refused a span");

               Q.Use_Wide_Decoders (Wide);
               Q.Decode_Blocks (Format, Data, 0, Blocks, Wide_Span, Ok);
               Assert (Ok, Name & ": the chosen decoders refused a span");

               for Index in Plain_Span'Range loop
                  Assert (Plain_Span (Index) = Wide_Span (Index),
                          Name & ": the two compilations disagree at element"
                          & N.Element_Count'Image (Index) & ":"
                          & N.Real'Image (Plain_Span (Index)) & " against"
                          & N.Real'Image (Wide_Span (Index)));
               end loop;

               Seen := Seen + 1;
            end;
         end;
      end loop;

      Q.Use_Wide_Decoders (Wide);
      Assert (Seen = Formats'Length, "a format was not compared");
   end Both_Decoders_Answer_The_Same_Bits;

   --  The Q8 byte path must preserve all finite scale/product bits, not
   --  merely values close to those the fixture encoder happened to choose.
   procedure Q8_Unpacking_Preserves_All_Scales
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      --  NaNs and infinities are the point here; they are not invalid data.
      pragma Suppress (Validity_Check);
      Wide : constant Boolean := Model_Runner.Platform.Wide_Vectors;
      Blocks : constant N.Element_Count := 8;
      Offset : constant B.Byte_Count := 7;
      Data : B.Byte_Array (3 .. 3 + Offset + B.Byte_Count (Blocks) * 34 - 1) := [others => 0];
      Plain, Vectorized : N.Real_Array (5 .. 5 + Blocks * 32);
      Ok : Boolean;
   begin
      for Block in 0 .. Blocks - 1 loop
         for Index in N.Element_Count range 0 .. 31 loop
            Data (Data'First + Offset + B.Byte_Count (Block) * 34 + 2 + B.Byte_Count (Index)) :=
              B.Byte (Block * 32 + Index);
         end loop;
      end loop;
      for Pattern in Interfaces.Unsigned_32 range 0 .. 65_535 loop
         for Block in 0 .. Blocks - 1 loop
            Data (Data'First + Offset + B.Byte_Count (Block) * 34) := B.Byte (Pattern and 255);
            Data (Data'First + Offset + B.Byte_Count (Block) * 34 + 1) :=
              B.Byte (Interfaces.Shift_Right (Pattern, 8));
         end loop;
         Plain := [others => -0.75];
         Vectorized := Plain;
         Q.Use_Wide_Decoders (False);
         Q.Decode_Blocks (G.Type_Q8_0, Data, Offset, Blocks, Plain, Ok);
         Assert (Ok, "scalar Q8 unpacking refused a valid block");
         Q.Use_Wide_Decoders (Wide);
         Q.Decode_Blocks (G.Type_Q8_0, Data, Offset, Blocks, Vectorized, Ok);
         Assert (Ok, "vector Q8 unpacking refused a valid block");
         for Index in Plain'Range loop
            declare
               Left : constant Interfaces.Unsigned_32 := N.Bits (Plain (Index));
               Right : constant Interfaces.Unsigned_32 := N.Bits (Vectorized (Index));
               Left_NaN : constant Boolean := (Left and 16#7FFF_FFFF#) > 16#7F80_0000#;
               Right_NaN : constant Boolean := (Right and 16#7FFF_FFFF#) > 16#7F80_0000#;
            begin
               if not (Left = Right or else (Left_NaN and Right_NaN)) then
                  Assert (False, "Q8 unpacking changed scale" & Pattern'Image
                          & " at element" & Index'Image);
               end if;
            end;
         end loop;
      end loop;
      Q.Use_Wide_Decoders (Wide);
   exception
      when others =>
         Q.Use_Wide_Decoders (Wide);
         raise;
   end Q8_Unpacking_Preserves_All_Scales;

   procedure Q4_Unpacking_Preserves_Exact_Arithmetic
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      --  NaNs and infinities are the point here; they are not invalid data.
      pragma Suppress (Validity_Check);
      Wide : constant Boolean := Model_Runner.Platform.Wide_Vectors;
      Offset : constant B.Byte_Count := 7;
      Data : B.Byte_Array (3 .. 3 + Offset + 2 * 144 - 1) := [others => 0];
      Plain, Vectorized : N.Real_Array (5 .. 5 + 2 * 256);
      Ok : Boolean;

      procedure Prepare
        (D, Minimum : Interfaces.Unsigned_32;
         Factor, Lowest : Natural)
      is
      begin
         for Block in B.Byte_Count range 0 .. 1 loop
            declare
               Base : constant B.Byte_Count := Data'First + Offset + Block * 144;
               Scale_Bits : constant Interfaces.Unsigned_32 :=
                 (if Block = 0 then D else D xor 16#8000#);
               Minimum_Bits : constant Interfaces.Unsigned_32 :=
                 (if Block = 0 then Minimum else Minimum xor 16#8000#);
               Factors, Minima : array (Natural range 0 .. 7) of Natural;
            begin
               Data (Base .. Base + 3) :=
                 B.Byte_Array'[B.Byte (Scale_Bits and 255),
                               B.Byte (Interfaces.Shift_Right (Scale_Bits, 8)),
                               B.Byte (Minimum_Bits and 255),
                               B.Byte (Interfaces.Shift_Right (Minimum_Bits, 8))];
               for Sub in 0 .. 7 loop
                  Factors (Sub) := (Factor + Sub * 9) mod 64;
                  Minima (Sub) := (Lowest + Sub * 11) mod 64;
               end loop;
               for Sub in 0 .. 3 loop
                  Data (Base + 4 + B.Byte_Count (Sub)) := B.Byte
                    ((Factors (Sub) mod 64) + (Factors (Sub + 4) / 16) * 64);
                  Data (Base + 8 + B.Byte_Count (Sub)) := B.Byte
                    ((Minima (Sub) mod 64) + (Minima (Sub + 4) / 16) * 64);
                  Data (Base + 12 + B.Byte_Count (Sub)) := B.Byte
                    ((Factors (Sub + 4) mod 16) + (Minima (Sub + 4) mod 16) * 16);
               end loop;
               for Index in B.Byte_Count range 0 .. 127 loop
                  Data (Base + 16 + Index) := B.Byte
                    ((Index * 73 + B.Byte_Count (Factor) * 17 + Block * 19) mod 256);
               end loop;
            end;
         end loop;
      end Prepare;

      procedure Compare (Identity : String) is
      begin
         Plain := [others => -0.75];
         Vectorized := Plain;
         Q.Use_Wide_Decoders (False);
         Q.Decode_Blocks (G.Type_Q4_K, Data, Offset, 2, Plain, Ok);
         Assert (Ok, "scalar Q4_K refused valid blocks");
         Q.Use_Wide_Decoders (Wide);
         Q.Decode_Blocks (G.Type_Q4_K, Data, Offset, 2, Vectorized, Ok);
         Assert (Ok, "vector Q4_K refused valid blocks");
         for Index in Plain'Range loop
            declare
               Left : constant Interfaces.Unsigned_32 := N.Bits (Plain (Index));
               Right : constant Interfaces.Unsigned_32 := N.Bits (Vectorized (Index));
               Left_NaN : constant Boolean := (Left and 16#7FFF_FFFF#) > 16#7F80_0000#;
               Right_NaN : constant Boolean := (Right and 16#7FFF_FFFF#) > 16#7F80_0000#;
            begin
               if not (Left = Right or else (Left_NaN and Right_NaN)) then
                  Assert (False, "Q4_K SIMD changed " & Identity & " at element" & Index'Image);
               end if;
            end;
         end loop;
      end Compare;
   begin
      --  Every half encoding occurs as the scale and as the minimum;
      --  sub-block factors vary and both signs occur in each call.
      for Pattern in Interfaces.Unsigned_32 range 0 .. 65_535 loop
         Prepare (Pattern, Pattern xor 16#5A3C#,
                  Natural (Pattern mod 64), Natural (Interfaces.Shift_Right (Pattern, 6) mod 64));
         Compare ("half pattern" & Pattern'Image);
      end loop;
      --  Every six-bit factor/minimum pair in each of the eight positions.
      for Factor in 0 .. 63 loop
         for Minimum in 0 .. 63 loop
            Prepare (16#3555#, 16#B7FF#, Factor, Minimum);
            Compare ("factor" & Factor'Image & " minimum" & Minimum'Image);
            Prepare (16#7BFF#, 16#8001#, Factor, Minimum);
            Compare ("extreme factor" & Factor'Image & " minimum" & Minimum'Image);
         end loop;
      end loop;
      Q.Use_Wide_Decoders (Wide);
   exception
      when others =>
         Q.Use_Wide_Decoders (Wide);
         raise;
   end Q4_Unpacking_Preserves_Exact_Arithmetic;

   --  Both scale signs and every half encoding; shifted source/target
   --  bounds and a trailing sentinel also cover block addressing.
   procedure K_Unpacking_Preserves_Exact_Arithmetic
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      --  NaNs and infinities are the point here; they are not invalid data.
      pragma Suppress (Validity_Check);
      Wide : constant Boolean := Model_Runner.Platform.Wide_Vectors;
      Formats : constant array (1 .. 2) of G.Tensor_Type := [G.Type_Q5_K, G.Type_Q6_K];
      Offset : constant B.Byte_Count := 7;
      Plain, Vectorized : N.Real_Array (5 .. 517);
      Ok : Boolean;
   begin
      for Format of Formats loop
         declare
            Stride : constant B.Byte_Count := (if Format = G.Type_Q5_K then 176 else 210);
            Data : B.Byte_Array (3 .. 3 + Offset + 2 * Stride - 1);
         begin
            for Pattern in Interfaces.Unsigned_32 range 0 .. 65_535 loop
               for Block in B.Byte_Count range 0 .. 1 loop
                  declare
                     Base : constant B.Byte_Count := Data'First + Offset + Block * Stride;
                     D : constant B.Byte_Count := (if Format = G.Type_Q5_K then 0 else 208);
                     Bits : constant Interfaces.Unsigned_32 :=
                       (if Block = 0 then Pattern else Pattern xor 16#8000#);
                     Minimum : constant Interfaces.Unsigned_32 := Bits xor 16#5A3C#;
                  begin
                     for Index in B.Byte_Count range 0 .. Stride - 1 loop
                        Data (Base + Index) := B.Byte
                          ((Index * 73 + B.Byte_Count (Pattern) * 17 + Block * 19) mod 256);
                     end loop;
                     Data (Base + D) := B.Byte (Bits and 255);
                     Data (Base + D + 1) := B.Byte (Interfaces.Shift_Right (Bits, 8));
                     if Format = G.Type_Q5_K then
                        Data (Base + 2) := B.Byte (Minimum and 255);
                        Data (Base + 3) := B.Byte (Interfaces.Shift_Right (Minimum, 8));
                     end if;
                  end;
               end loop;
               Plain := [others => -0.75];
               Vectorized := Plain;
               Q.Use_Wide_Decoders (False);
               Q.Decode_Blocks (Format, Data, Offset, 2, Plain, Ok);
               Assert (Ok, "scalar K unpacking refused valid blocks");
               Q.Use_Wide_Decoders (Wide);
               Q.Decode_Blocks (Format, Data, Offset, 2, Vectorized, Ok);
               Assert (Ok, "vector K unpacking refused valid blocks");
               for Index in Plain'Range loop
                  declare
                     Left : constant Interfaces.Unsigned_32 := N.Bits (Plain (Index));
                     Right : constant Interfaces.Unsigned_32 := N.Bits (Vectorized (Index));
                  begin
                     Assert
                       (Left = Right or else
                        ((Left and 16#7FFF_FFFF#) > 16#7F80_0000# and then
                         (Right and 16#7FFF_FFFF#) > 16#7F80_0000#),
                        "K SIMD changed " & Format'Image & " scale" & Pattern'Image
                        & " element" & Index'Image);
                  end;
               end loop;
            end loop;
         end;
      end loop;
      Q.Use_Wide_Decoders (Wide);
   exception
      when others =>
         Q.Use_Wide_Decoders (Wide);
         raise;
   end K_Unpacking_Preserves_Exact_Arithmetic;

   procedure Unit_Norm_And_Finite_Checks (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      --  NaNs and infinities are the point here; they are not invalid data.
      pragma Suppress (Validity_Check);
      package K renames Model_Runner.Kernels;
      Bad_Bits : constant array (1 .. 5) of Interfaces.Unsigned_32 :=
        [16#7F80_0000#, 16#FF80_0000#, 16#7FC0_0001#, 16#7F80_0001#, 16#FFC0_0001#];
      Wide : constant Boolean := Model_Runner.Platform.Wide_Vectors;
   begin
      Assert (K.RMS_Scale ([0.0, -2.0, 2.0, 0.0], 2.0) = 0.5,
              "RMS scale mean or epsilon differs from the analytic value");
      Assert (K.RMS_Scale ([4.0, -4.0, 4.0, -4.0], 0.0) = 0.25,
              "RMS scale depends on input signs");
      for Length in N.Element_Count range 0 .. 129 loop
         declare
            Input : N.Real_Array (5 .. 5 + Length - 1);
            Gains : constant N.Real_Array (9 .. 9 + Length - 1) := [others => 1.0];
            Expected, Actual : N.Real_Array (11 .. 11 + Length - 1);
            Scale : N.Real;
         begin
            for Index in Input'Range loop
               Input (Index) := N.Real (Integer (Index mod 17) - 8) * 2.0 ** (Integer (Index mod 9) * 8 - 32);
            end loop;
            K.RMS_Norm (Input, Gains, 1.0E-6, Expected, K.Binary32_Stages);
            K.RMS_Norm (Input, 1.0E-6, Actual);
            Scale := K.RMS_Scale (Input, 1.0E-6);
            Assert (Length /= 0 or else Scale = 0.0, "empty RMS scale is not zero");
            for Index in Actual'Range loop
               Assert (N.Bits (Actual (Index)) = N.Bits (Expected (Index)), "unit RMS changed binary32 stages");
               Assert (N.Bits (Input (Input'First + Index - Actual'First) * Scale) = N.Bits (Actual (Index)),
                       "measured RMS scale differs from normalized unit-gain output");
            end loop;
            declare
               Learned : N.Real_Array (3 .. 3 + Length - 1);
               In_Place : N.Real_Array (19 .. 19 + Length - 1) := Input;
               Checked : N.Real_Array (19 .. 19 + Length - 1) := Input;
               Valid : aliased Boolean := False;
            begin
               for Index in Learned'Range loop
                  Learned (Index) := N.Real (Integer (Index mod 11) - 5) * 0.125;
               end loop;
               K.RMS_Norm (Input, Learned, 1.0E-6, Expected, K.Binary32_Stages);
               K.RMS_Norm_In_Place (In_Place, Learned, 1.0E-6);
               K.RMS_Norm_In_Place (Checked, Learned, 1.0E-6, Finite => Valid'Access);
               Assert (Valid, "checked learned RMS refused finite values");
               for Index in 0 .. Length - 1 loop
                  Assert (N.Bits (In_Place (19 + Index)) = N.Bits (Expected (11 + Index)),
                          "in-place learned RMS changed binary32 stages");
                  Assert (N.Bits (Checked (19 + Index)) = N.Bits (In_Place (19 + Index)),
                          "fused finite validation changed learned RMS output");
               end loop;
               if Length > 0 then
                  for Bits of Bad_Bits loop
                     Checked := Input;
                     Learned (Learned'First) := N.From_Bits (Bits);
                     K.RMS_Norm_In_Place (Checked, Learned, 1.0E-6, Finite => Valid'Access);
                     Assert (not Valid, "checked learned RMS accepted a non-finite result");
                  end loop;
               end if;
            end;
            for Allowed in Boolean loop
               K.Use_Wide_Lanes (Allowed and Wide);
               Assert (K.All_Finite (Input), "finite values or an empty vector were refused");
               for Index in Input'Range loop
                  declare
                     Held : constant N.Real := Input (Index);
                  begin
                     for Bits of Bad_Bits loop
                        Input (Index) := N.From_Bits (Bits);
                        Assert (not K.All_Finite (Input), "nonfinite value escaped a lane or scalar tail");
                     end loop;
                     Input (Index) := Held;
                  end;
               end loop;
            end loop;
         end;
      end loop;
      K.Use_Wide_Lanes (Wide);
   exception
      when others => K.Use_Wide_Lanes (Wide); raise;
   end Unit_Norm_And_Finite_Checks;

   procedure Decoding_Refuses_What_It_Cannot_Fit
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      Formats : constant array (1 .. 15) of Model_Runner.GGUF.Tensor_Type :=
        [Model_Runner.GGUF.Type_F32, Model_Runner.GGUF.Type_F16,
         Model_Runner.GGUF.Type_BF16, Model_Runner.GGUF.Type_Q2_K,
         Model_Runner.GGUF.Type_Q3_K, Model_Runner.GGUF.Type_Q4_1,
         Model_Runner.GGUF.Type_Q5_0, Model_Runner.GGUF.Type_Q5_1,
         Model_Runner.GGUF.Type_Q4_0, Model_Runner.GGUF.Type_Q8_0,
         Model_Runner.GGUF.Type_Q4_K, Model_Runner.GGUF.Type_Q5_K,
         Model_Runner.GGUF.Type_Q6_K, Model_Runner.GGUF.Type_IQ4_NL,
         Model_Runner.GGUF.Type_IQ4_XS];

      Checked : Natural := 0;
   begin
      for Format of Formats loop
         declare
            Name  : constant String := Model_Runner.GGUF.Type_Name (Format);
            Per   : constant N.Element_Count :=
              N.Element_Count (Model_Runner.GGUF.Block_Elements (Format));
            Width : constant B.Byte_Count :=
              B.Byte_Count (Model_Runner.GGUF.Block_Bytes (Format));

            Blocks : constant N.Element_Count := 4;
            Room   : constant N.Element_Count := Per * Blocks;

            --  Exactly enough packed bytes for the span, and not one more.
            Data    : constant B.Byte_Array
              (1 .. Width * B.Byte_Count (Blocks)) := [others => 0];
            Decoded : N.Real_Array (0 .. Room - 1);
            Ok      : Boolean;
         begin
            --  The call this is all about: it fits, so it works.
            Q.Decode_Blocks (Format, Data, 0, Blocks, Decoded, Ok);
            Assert (Ok, Name & ": an exactly-sized span was refused");

            --  One byte short of the packed bytes the span needs.
            Q.Decode_Blocks
              (Format, Data (Data'First .. Data'Last - 1), 0, Blocks,
               Decoded, Ok);
            Assert (not Ok, Name & ": a span past the end of the data "
                    & "was decoded");

            --  All the bytes are there, but not at that offset.
            Q.Decode_Blocks (Format, Data, 1, Blocks, Decoded, Ok);
            Assert (not Ok, Name & ": a span past the end was decoded from "
                    & "an offset");

            --  Room for every element but the last.
            Q.Decode_Blocks
              (Format, Data, 0, Blocks, Decoded (0 .. Room - 2), Ok);
            Assert (not Ok, Name & ": a span was decoded into a buffer one "
                    & "element short");

            --  A refused call zeroes the target rather than leaving whatever
            --  the caller had there, so a caller that ignores Ok reads zeros
            --  and not a stale row.
            Decoded := [others => 1.0];
            Q.Decode_Blocks (Format, Data, 1, Blocks, Decoded, Ok);
            Assert (not Ok, Name & ": refusal expected");
            Assert ((for all Value of Decoded => Value = 0.0),
                    Name & ": a refused decode left the target as it was");

            --  Nothing to do is not something to do.
            Q.Decode_Blocks (Format, Data, 0, 0, Decoded, Ok);
            Assert (not Ok, Name & ": a span of no blocks reported success");

            --  A format this package does not decode, through the same
            --  entry. Refusing is the only answer it can give, and it must
            --  leave nothing of the caller's behind.
            --
            --  Q2_K stood here until it was implemented, which is the way
            --  this check wears out: the example has to be a format that is
            --  still refused, and every one of them is a candidate for being
            --  implemented later.
            declare
               Unsupported : Q.Block_Buffer := [others => 1.0];
            begin
               Q.Decode_Block
                 (Model_Runner.GGUF.Type_Q8_K, Data, 0, Unsupported, Ok);
               Assert (not Ok, "an undecodable format was decoded");
               Assert ((for all Value of Unsupported => Value = 0.0),
                       "an undecodable format left the target as it was");
            end;

            --  One block, through the entry the golden vectors use.
            declare
               Single : Q.Block_Buffer;
            begin
               Q.Decode_Block (Format, Data, 0, Single, Ok);
               Assert (Ok, Name & ": an exactly-sized block was refused");

               Q.Decode_Block
                 (Format, Data (Data'First .. Data'First + Width - 2), 0,
                  Single, Ok);
               Assert (not Ok, Name & ": a block past the end of the data "
                       & "was decoded");

               --  A buffer holding exactly one block, read one byte late.
               Q.Decode_Block
                 (Format, Data (Data'First .. Data'First + Width - 1), 1,
                  Single, Ok);
               Assert (not Ok, Name & ": a block past the end was decoded "
                       & "from an offset");
            end;

            --  And the fused path, which reads the same bytes and writes
            --  into accumulators the caller owns.
            declare
               Vector : constant N.Real_Array (0 .. Room - 1) :=
                 [others => 1.0];
               Sums   : N.Wide_Real_Array (0 .. 1) := [others => 0.0];
               Kept   : N.Wide_Real_Array (0 .. 1);
            begin
               Q.Accumulate_Dot
                 (Format, Data, 0, Blocks, Vector, Vector'First, Room, 1,
                  Sums (0 .. 0), Ok);
               Assert (Ok, Name & ": an exactly-sized dot was refused");

               Sums := [others => 7.0];
               Kept := Sums;

               Q.Accumulate_Dot
                 (Format, Data (Data'First .. Data'Last - 1), 0, Blocks,
                  Vector, Vector'First, Room, 1, Sums (0 .. 0), Ok);
               Assert (not Ok, Name & ": a dot past the end of the data was "
                       & "accumulated");

               Q.Accumulate_Dot
                 (Format, Data, 1, Blocks, Vector, Vector'First, Room, 1,
                  Sums (0 .. 0), Ok);
               Assert (not Ok, Name & ": a dot past the end was accumulated "
                       & "from an offset");

               --  Two vectors asked for, one accumulator given.
               Q.Accumulate_Dot
                 (Format, Data, 0, Blocks, Vector, Vector'First, Room, 2,
                  Sums (0 .. 0), Ok);
               Assert (not Ok, Name & ": more vectors than accumulators were "
                       & "accumulated");

               --  Two vectors asked for, one vector's worth of input given.
               Q.Accumulate_Dot
                 (Format, Data, 0, Blocks, Vector, Vector'First, Room, 2,
                  Sums, Ok);
               Assert (not Ok, Name & ": a vector past the end of the input "
                       & "was read");

               Q.Accumulate_Dot
                 (Format, Data, 0, 0, Vector, Vector'First, Room, 1,
                  Sums (0 .. 0), Ok);
               Assert (not Ok, Name & ": a span of no blocks reported "
                       & "success");

               Q.Accumulate_Dot
                 (Format, Data, 0, Blocks, Vector, Vector'First, Room, 0,
                  Sums (0 .. 0), Ok);
               Assert (not Ok, Name & ": no vectors reported success");

               --  Sums are accumulated into, so a refusal has to leave them
               --  alone. Adding a partial span would be worse than refusing.
               Assert ((for all Index in Sums'Range =>
                          Sums (Index) = Kept (Index)),
                       Name & ": a refused dot changed the accumulators");
            end;

            Checked := Checked + 1;
         end;
      end loop;

      Assert (Checked = Formats'Length,
              "not every format was checked");
   end Decoding_Refuses_What_It_Cannot_Fit;

   procedure Fused_Dot_Matches_Decoder
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Formats : constant array (1 .. 15) of Model_Runner.GGUF.Tensor_Type :=
        [Model_Runner.GGUF.Type_F32, Model_Runner.GGUF.Type_F16,
         Model_Runner.GGUF.Type_BF16, Model_Runner.GGUF.Type_Q2_K,
         Model_Runner.GGUF.Type_Q3_K, Model_Runner.GGUF.Type_Q4_1,
         Model_Runner.GGUF.Type_Q5_0, Model_Runner.GGUF.Type_Q5_1,
         Model_Runner.GGUF.Type_Q4_0, Model_Runner.GGUF.Type_Q8_0,
         Model_Runner.GGUF.Type_Q4_K, Model_Runner.GGUF.Type_Q5_K,
         Model_Runner.GGUF.Type_Q6_K, Model_Runner.GGUF.Type_IQ4_NL,
         Model_Runner.GGUF.Type_IQ4_XS];

      Checked_Rows : Natural := 0;
   begin
      for Format of Formats loop
         declare
            Per : constant N.Element_Count :=
              N.Element_Count (Model_Runner.GGUF.Block_Elements (Format));
            Width : constant B.Byte_Count :=
              B.Byte_Count (Model_Runner.GGUF.Block_Bytes (Format));

            --  Enough blocks that a span crosses more than one, and a width
            --  that is a whole number of blocks for every format here.
            Blocks  : constant N.Element_Count := 8;
            Columns : constant N.Element_Count := Per * Blocks;

            Data   : B.Byte_Array_Access;
            Vector : N.Real_Array (0 .. Columns - 1);
            Decoded : N.Real_Array (0 .. Columns - 1);
            Sums   : N.Wide_Real_Array (0 .. 0) := [others => 0.0];
            Ok     : Boolean;
            Seed   : Interfaces.Unsigned_32 := 16#1234_5678#;

            function Next return Interfaces.Unsigned_32 is
            begin
               --  A cheap generator; the point is a spread of bit patterns,
               --  not statistical quality.
               Seed := Seed * 1_664_525 + 1_013_904_223;
               return Seed;
            end Next;
         begin
            B.Allocate (Width * B.Byte_Count (Blocks), Data);
            Assert (Data /= null, "could not allocate block data");

            --  Bytes across the whole range, so no nibble, sign bit or
            --  sub-block scale is left unexercised.
            for Index in Data.all'Range loop
               Data.all (Index) :=
                 B.Byte (Interfaces.Shift_Right (Next, 24) and 16#FF#);
            end loop;

            Make_Finite (Data.all, Format, Blocks);

            for Index in Vector'Range loop
               Vector (Index) :=
                 N.Real (Integer (Interfaces.Shift_Right (Next, 26))) - 32.0;
            end loop;

            --  Reference: decode the row, then multiply.
            Q.Decode_Blocks (Format, Data.all, 0, Blocks, Decoded, Ok);
            Assert (Ok, "reference decode failed for "
                    & Model_Runner.GGUF.Type_Name (Format));

            declare
               Reference : N.Wide_Real := 0.0;
            begin
               for Index in 0 .. Columns - 1 loop
                  Reference := Reference
                    + N.Wide_Real (Decoded (Index))
                      * N.Wide_Real (Vector (Index));
               end loop;

               --  Under test: multiply without decoding.
               Q.Accumulate_Dot
                 (Format, Data.all, 0, Blocks, Vector, Vector'First,
                  Columns, 1, Sums, Ok);
               Assert (Ok, "fused dot failed for "
                       & Model_Runner.GGUF.Type_Name (Format));

               Checked_Rows := Checked_Rows + 1;

               declare
                  Size : constant N.Wide_Real :=
                    N.Wide_Real'Max (abs Reference, 1.0);
                  Gap  : constant N.Wide_Real := abs (Reference - Sums (0));
               begin
                  Assert
                    (Gap / Size <= 1.0E-6,
                     "fused dot disagrees with the decoder for "
                     & Model_Runner.GGUF.Type_Name (Format)
                     & ": decoded" & N.Wide_Real'Image (Reference)
                     & " fused" & N.Wide_Real'Image (Sums (0)));
               end;
            end;

            B.Free (Data);
         end;
      end loop;

      Assert (Checked_Rows = 15, "not every format was checked");
   end Fused_Dot_Matches_Decoder;

   --  The grid formats' integer product against their decoded rows: each
   --  of the seven, every compilation of the product, random blocks, held
   --  to the bound the quantized path is held to everywhere else.
   --  The GSQ-RCO down formats against actual independent GGML products.
   procedure Small_Block_Products_Match_Reference
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package QI renames Model_Runner.Quantization.Integers;
      package G renames Model_Runner.GGUF;
      use type QI.Byte_Signed;
      Deep : constant Boolean := Model_Runner.Platform.Byte_Products;
      Widths : constant array (1 .. 4) of N.Element_Count := [64, 128, 1152, 2304];
      Formats : constant array (1 .. 2) of G.Tensor_Type := [G.Type_IQ4_NL, G.Type_Q2_0];
      function Read_Bytes (Name : String) return B.Byte_Array is
         Raw : constant String := Project_Tools.Files.Read_Raw_File ("fixtures/inkling2/gsq-small-blocks/" & Name);
         Result : B.Byte_Array (0 .. B.Byte_Count (Raw'Length) - 1);
      begin
         for I in Result'Range loop Result (I) := Character'Pos (Raw (Raw'First + Natural (I))); end loop;
         return Result;
      end Read_Bytes;
      function Read_Floats (Name : String) return N.Real_Array is
         Data : constant B.Byte_Array := Read_Bytes (Name);
         Result : N.Real_Array (0 .. N.Element_Count (Data'Length / 4) - 1);
      begin
         for I in Result'Range loop
            declare
               Bits : Interfaces.Unsigned_32 := 0;
            begin
               for J in 0 .. 3 loop
                  Bits := Bits or Interfaces.Shift_Left
                    (Interfaces.Unsigned_32 (Data (B.Byte_Count (I * 4) + B.Byte_Count (J))), J * 8);
               end loop;
               Result (I) := N.From_Bits (Bits);
            end;
         end loop;
         return Result;
      end Read_Floats;
      function Image (I : N.Element_Count) return String is
        (Ada.Strings.Fixed.Trim (I'Image, Ada.Strings.Both));
   begin
      if not Deep then
         return;
      end if;
      QI.Use_Deep_Rows (True);
      for Width of Widths loop
         declare
            Columns : constant N.Element_Count := Width;
            Count : constant N.Element_Count := 9;
            Rows : constant N.Element_Count := 5;
            Input : constant N.Real_Array := Read_Floats ("input-" & Image (Columns) & ".f32");
            Expected_Values : constant B.Byte_Array := Read_Bytes ("values-" & Image (Columns) & ".i8");
            Expected_Scales : constant N.Real_Array := Read_Floats ("scales-" & Image (Columns) & ".f32");
            Packed : QI.Signed_Array (0 .. Input'Length - 1);
            Scale : N.Real_Array (0 .. Input'Length / 32 - 1);
            Totals : QI.Sum_Array (Scale'Range);
            Halves : QI.Sum_Array (0 .. Input'Length / 16 - 1);
            Ok : Boolean;
         begin
            QI.Quantize_Vectors (Input, Count, Columns, Packed, Scale, Totals, Halves, Ok,
                                 Reference_Rounding => True, Half_Scales => True);
            Assert (Ok, "small-block reference packing declined");
            for I in Packed'Range loop
               declare
                  Byte : constant Integer := Integer (Expected_Values (B.Byte_Count (I)));
               begin
                  Assert (Integer (Packed (I)) = (if Byte > 127 then Byte - 256 else Byte),
                          "small-block Q8_0 quantization differs from independent bytes");
               end;
            end loop;
            for I in Scale'Range loop
               Assert (N.Bits (Scale (I)) = N.Bits (Expected_Scales (I)), "small-block half scale differs");
            end loop;
            for Format of Formats loop
               declare
                  Name : constant String := (if Format = G.Type_IQ4_NL then "nl" else "q2");
                  Per : constant N.Element_Count := N.Element_Count (G.Block_Elements (Format));
                  Blocks : constant N.Element_Count := Columns / Per;
                  Row_Bytes : constant B.Byte_Count := B.Byte_Count (Blocks) * 18 + 5;
                  Stored : constant B.Byte_Array := Read_Bytes (Name & "-" & Image (Columns) & ".bin");
                  Expected : constant N.Real_Array := Read_Floats (Name & "-" & Image (Columns) & ".f32");
                  Data : B.Byte_Array (5 .. 5 + 7 + Row_Bytes * B.Byte_Count (Rows) - 1) := [others => 99];
                  Stride : constant N.Element_Count := Columns + 32;
                  Values : QI.Signed_Array (11 .. 11 + 32 + Count * Stride - 1) := [others => 0];
                  Scales : N.Real_Array (7 .. 7 + 1 + Count * Stride / 32 - 1) := [others => 0.0];
                  Answer : N.Wide_Real_Array (11 .. 12 + Rows * Count) := [others => 0.5];
               begin
                  Assert (QI.Has_Integer_Kernel (Format, Reference_Arithmetic => True), "missing small-block kernel");
                  for R in 0 .. Rows - 1 loop
                     Data (12 + B.Byte_Count (R) * Row_Bytes .. 12 + B.Byte_Count (R) * Row_Bytes
                           + B.Byte_Count (Blocks) * 18 - 1) :=
                       Stored (B.Byte_Count (R * Blocks) * 18 .. B.Byte_Count ((R + 1) * Blocks) * 18 - 1);
                  end loop;
                  for V in 0 .. Count - 1 loop
                     Values (43 + V * Stride .. 43 + V * Stride + Columns - 1) :=
                       Packed (V * Columns .. (V + 1) * Columns - 1);
                     Scales (8 + V * Stride / 32 .. 8 + V * Stride / 32 + Columns / 32 - 1) :=
                       Scale (V * Columns / 32 .. (V + 1) * Columns / 32 - 1);
                  end loop;
                  for Taken in N.Element_Count range 1 .. Count loop
                     if Taken in 1 | 2 | 4 | 7 | 8 | 9 then
                        Answer := [others => 0.5];
                        QI.Accumulate_Rows (Format, Data, 7, Row_Bytes, Rows, Blocks, Values, Scales, [], [],
                                            32, Stride, Taken, Answer (12 .. 12 + Rows * Taken - 1), Ok,
                                            Reference_Arithmetic => True);
                        Assert (Ok, "small-block strided product declined");
                        for R in 0 .. Rows - 1 loop
                           for V in 0 .. Taken - 1 loop
                              Assert (Answer (12 + R * Taken + V) = 0.5 + N.Wide_Real (Expected (R * Count + V)),
                                      "small-block reference fold " & Name & " width" & Columns'Image
                                      & " row" & R'Image & " vector" & V'Image
                                      & " got" & Answer (12 + R * Taken + V)'Image
                                      & " expected" & N.Wide_Real'Image (0.5 + N.Wide_Real (Expected (R * Count + V))));
                           end loop;
                        end loop;
                        Assert (Answer (11) = 0.5 and then Answer (12 + Rows * Taken) = 0.5,
                                "small-block output guard overwritten");
                     end if;
                  end loop;
                  Answer := [others => 0.5];
                  QI.Accumulate_Rows (Format, Data (5 .. 12), 7, Row_Bytes, Rows, Blocks, Values, Scales, [], [],
                                      32, Stride, Count, Answer, Ok, Reference_Arithmetic => True);
                  Assert (not Ok, "short small-block weights accepted");
                  QI.Accumulate_Rows (Format, Data, 7, Row_Bytes, Rows, Blocks, Values (11 .. 42), Scales, [], [],
                                      32, Stride, Count, Answer, Ok, Reference_Arithmetic => True);
                  Assert (not Ok, "short small-block activations accepted");
                  QI.Accumulate_Rows (Format, Data, 7, Row_Bytes, Rows, Blocks, Values, Scales (7 .. 7), [], [],
                                      32, Stride, Count, Answer, Ok, Reference_Arithmetic => True);
                  Assert (not Ok, "short small-block scales accepted");
                  QI.Accumulate_Rows (Format, Data, 7, Row_Bytes, Rows, Blocks, Values, Scales, [], [],
                                      32, Stride, Count, Answer (11 .. 11), Ok, Reference_Arithmetic => True);
                  Assert (not Ok, "short small-block output accepted");
                  for Value of Answer loop Assert (Value = 0.5, "declined small-block product wrote output"); end loop;
                  --  Every nonlinear level against signed byte extrema, zero and
                  --  unit values; integer sums here are exactly representable.
                  if Format = G.Type_IQ4_NL then
                     declare
                        Levels : constant array (0 .. 15) of Integer :=
                          [-127, -104, -83, -65, -49, -35, -22, -10, 1, 13, 25, 38, 53, 69, 89, 113];
                        Inputs : constant array (1 .. 6) of Integer := [-128, -127, -1, 0, 1, 127];
                     begin
                        for Code in Levels'Range loop
                           Data := [others => 0];
                           for Row in B.Byte_Count range 0 .. 2 loop
                              for Block in 0 .. Blocks - 1 loop
                                 declare
                                    At_Byte : constant B.Byte_Count := 12 + Row * Row_Bytes + B.Byte_Count (Block) * 18;
                                    Level : constant Natural := (if Row = 1 then 15 - Code else Code);
                                 begin
                                    Data (At_Byte + 1) := (if Row = 1 then 16#38# elsif Row = 2 then 16#40#
                                                           else 16#3C#);
                                    for I in B.Byte_Count range 0 .. 15 loop
                                       Data (At_Byte + 2 + I) := B.Byte (Level * 17);
                                    end loop;
                                 end;
                              end loop;
                           end loop;
                           for Input of Inputs loop
                              Values := [others => QI.Byte_Signed (Input)]; Scales := [others => 1.0];
                              for Taken in N.Element_Count range 1 .. Count loop
                                 Answer := [others => 0.5];
                                 QI.Accumulate_Rows
                                   (Format, Data, 7, Row_Bytes, 3, Blocks, Values, Scales, [], [],
                                    32, Stride, Taken, Answer (12 .. 12 + 3 * Taken - 1), Ok,
                                    Reference_Arithmetic => True);
                                 Assert (Ok, "IQ4_NL signed extrema declined");
                                 for Row in N.Element_Count range 0 .. 2 loop
                                    for V in 0 .. Taken - 1 loop
                                       Assert (Answer (12 + Row * Taken + V) = 0.5 + N.Wide_Real (Columns)
                                         * N.Wide_Real (Input * Levels ((if Row = 1 then 15 - Code else Code)))
                                         * (if Row = 1 then 0.5 elsif Row = 2 then 2.0 else 1.0),
                                         "IQ4_NL signed extrema differ at code" & Code'Image & Input'Image
                                         & Taken'Image);
                                    end loop;
                                 end loop;
                                 Assert (Answer (11) = 0.5 and then Answer (12 + 3 * Taken) = 0.5,
                                         "IQ4_NL signed extrema output guard");
                              end loop;
                           end loop;
                        end loop;
                     end;
                  end if;
                  --  Signed minimum must not overflow when a negative weight is used.
                  Data := [others => 0];
                  for Block in 0 .. Blocks - 1 loop Data (13 + B.Byte_Count (Block) * 18) := 16#3C#; end loop;
                  Values := [others => -128]; Scales := [others => 1.0]; Answer := [others => 0.0];
                  for Taken in N.Element_Count range 2 .. Count loop
                     if Taken in 2 | 7 | 9 then
                        Answer := [others => 0.0];
                        QI.Accumulate_Rows (Format, Data, 7, Row_Bytes, 1, Blocks, Values, Scales, [], [],
                                            32, Stride, Taken, Answer, Ok, Reference_Arithmetic => True);
                        Assert (Ok, "signed minimum batch declined");
                        for V in 0 .. Taken - 1 loop
                           Assert (Answer (11 + V) = N.Wide_Real (Columns * 128
                             * (if Format = G.Type_IQ4_NL then 127 else 1)), "signed minimum batch overflow");
                        end loop;
                     end if;
                  end loop;
                  QI.Use_Deep_Rows (False);
                  Assert (not QI.Has_Integer_Kernel (Format, Reference_Arithmetic => True),
                          "disabled small-block kernel advertised");
                  QI.Use_Deep_Rows (True);
               end;
            end loop;
         end;
      end loop;
      QI.Use_Deep_Rows (Deep);
   exception
      when others => QI.Use_Deep_Rows (Deep); raise;
   end Small_Block_Products_Match_Reference;

   procedure Independent_Grid_Goldens (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package QI renames Model_Runner.Quantization.Integers;
      package G renames Model_Runner.GGUF;
      Formats : constant array (1 .. 7) of G.Tensor_Type :=
        [G.Type_IQ1_S, G.Type_IQ1_M, G.Type_IQ2_XXS, G.Type_IQ2_XS,
         G.Type_IQ2_S, G.Type_IQ3_XXS, G.Type_IQ3_S];
      function Stem (Format : G.Tensor_Type) return String is
        (case Format is when G.Type_IQ1_S => "iq1_s", when G.Type_IQ1_M => "iq1_m",
         when G.Type_IQ2_XXS => "iq2_xxs", when G.Type_IQ2_XS => "iq2_xs", when G.Type_IQ2_S => "iq2_s",
         when G.Type_IQ3_XXS => "iq3_xxs", when others => "iq3_s");
      function Bytes (Name : String) return B.Byte_Array is
         Raw : constant String := Project_Tools.Files.Read_Raw_File
           ("fixtures/inkling2/gsq-grid-direct/" & Name);
         Result : B.Byte_Array (0 .. B.Byte_Count (Raw'Length) - 1);
      begin
         for I in Result'Range loop Result (I) := Character'Pos (Raw (Raw'First + Natural (I))); end loop;
         return Result;
      end Bytes;
      function Floats (Name : String) return N.Real_Array is
         Raw : constant B.Byte_Array := Bytes (Name);
         Result : N.Real_Array (0 .. N.Element_Count (Raw'Length / 4) - 1);
         Good : Boolean;
      begin
         for I in Result'Range loop Result (I) := B.Get_F32 (Raw, B.Byte_Count (I) * 4, Good); end loop;
         return Result;
      end Floats;
      Input : constant N.Real_Array := Floats ("input.f32");
      Values : QI.Signed_Array (0 .. Input'Length - 1);
      Scales : N.Real_Array (0 .. Input'Length / 32 - 1);
      Totals : QI.Sum_Array (Scales'Range);
      Halves : QI.Sum_Array (0 .. Scales'Length * 2 - 1);
      Good : Boolean;
   begin
      if not Model_Runner.Platform.Byte_Products then
         return;
      end if;
      QI.Quantize_Vectors (Input, 9, 2304, Values, Scales, Totals, Halves, Good,
                          Super => True, Reference_Rounding => True);
      Assert (Good, "grid reference packing");
      for Format of Formats loop
         declare
            Data : constant B.Byte_Array := Bytes (Stem (Format) & ".bin");
            Golden : constant N.Real_Array := Floats (Stem (Format) & ".f32");
            RB : constant B.Byte_Count := 9 * B.Byte_Count (G.Block_Bytes (Format));
            Sums : N.Wide_Real_Array (0 .. 35) := [others => 0.0];
         begin
            QI.Accumulate_Rows (Format, Data, 0, RB, 4, 9, Values, Scales, Totals, Halves,
                                0, 2304, 9, Sums, Good, Reference_Arithmetic => True);
            Assert (Good, "old grid row kernel");
            for I in Golden'Range loop
               Assert (abs (N.Real (Sums (I)) - Golden (I)) <= 1.0E-5 + 2.0E-5 * abs Golden (I),
                       "independent GGML grid fixture mismatch");
            end loop;
         end;
      end loop;
   end Independent_Grid_Goldens;

   procedure Grid_Products_Match_Their_Rows
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      package QI renames Model_Runner.Quantization.Integers;
      package G renames Model_Runner.GGUF;

      Formats : constant array (1 .. 7) of G.Tensor_Type :=
        [G.Type_IQ1_S, G.Type_IQ1_M, G.Type_IQ2_XXS, G.Type_IQ2_XS,
         G.Type_IQ2_S, G.Type_IQ3_XXS, G.Type_IQ3_S];

      Wide : constant Boolean := Model_Runner.Platform.Wide_Vectors;
      Deep : constant Boolean := Model_Runner.Platform.Byte_Products;
      Seed : Interfaces.Unsigned_32 := 16#6A1D_0001#;

      function Next return Interfaces.Unsigned_32 is
      begin
         Seed := Seed * 1_664_525 + 1_013_904_223;
         return Seed;
      end Next;
   begin
      if not Wide then
         Note_Without ("wide vectors", "the grid rows' wide arm");
      end if;
      if not Deep then
         Note_Without ("byte dot product", "the grid rows' byte arm");
      end if;

      for Format of Formats loop
         Assert (QI.Has_Integer_Kernel (Format),
                 G.Tensor_Type'Image (Format) & " has no integer product");
         declare
            Width   : constant B.Byte_Count := B.Byte_Count (G.Block_Bytes (Format));
            Blocks  : constant N.Element_Count := 4;
            Columns : constant N.Element_Count := 256 * Blocks;
            Rows    : constant N.Element_Count := 4;
            Count   : constant N.Element_Count := 10;
            Data    : B.Byte_Array (0 .. Width * B.Byte_Count (Blocks * Rows) - 1);
            Vectors : N.Real_Array (0 .. Columns * Count - 1);
            Values  : QI.Signed_Array (0 .. Columns * Count - 1);
            Scales  : N.Real_Array (0 .. Columns * Count / QI.Activation_Block - 1);
            Totals  : QI.Sum_Array (0 .. Columns * Count / QI.Activation_Block - 1);
            Halves  : QI.Sum_Array (0 .. Columns * Count / QI.Activation_Half - 1);
            Row     : N.Real_Array (0 .. Columns - 1);
            Ok      : Boolean;

            procedure Check_Count
              (Wide_Rows, Deep_Rows : Boolean; Name : String; Count : N.Element_Count);

            procedure Check (Wide_Rows, Deep_Rows : Boolean; Name : String) is
            begin
               --  Up to eight take the kernel that decodes in its registers,
               --  four vectors a decoding and the rest singly; more, the one
               --  that decodes a block once, four vectors a pass.
               for Taken in 1 .. Count loop
                  Check_Count (Wide_Rows, Deep_Rows, Name & Taken'Image & " vectors", Taken);
               end loop;
            end Check;

            procedure Check_Count
              (Wide_Rows, Deep_Rows : Boolean; Name : String; Count : N.Element_Count) is
               Sums : N.Wide_Real_Array (0 .. Rows * Count - 1) := [others => 0.0];
            begin
               QI.Use_Wide_Rows (Wide_Rows);
               QI.Use_Deep_Rows (Deep_Rows);
               QI.Accumulate_Rows
                 (Format, Data, 0, Width * B.Byte_Count (Blocks), Rows, Blocks,
                  Values, Scales, Totals, Halves, 0, Columns, Count, Sums, Ok);
               Assert (Ok, Name & " refused " & G.Tensor_Type'Image (Format));
               for R in 0 .. Rows - 1 loop
                  Model_Runner.Quantization.Decode_Blocks
                    (Format, Data, Width * B.Byte_Count (Blocks * R), Blocks, Row, Ok);
                  Assert (Ok, "could not decode " & G.Tensor_Type'Image (Format));
                  for V in 0 .. Count - 1 loop
                     declare
                        Want  : N.Wide_Real := 0.0;
                        Size  : N.Wide_Real := 0.0;
                        Got   : constant N.Wide_Real := Sums (R * Count + V);
                     begin
                        for E in Row'Range loop
                           Want := Want + N.Wide_Real (Row (E)) * N.Wide_Real (Vectors (V * Columns + E));
                           Size := Size + abs (N.Wide_Real (Row (E)) * N.Wide_Real (Vectors (V * Columns + E)));
                        end loop;
                        Assert (abs (Got - Want) <= 5.0E-2 * N.Wide_Real'Max (Size, 1.0E-6),
                                Name & " " & G.Tensor_Type'Image (Format) & " row" & R'Image
                                & " vector" & V'Image & ":" & Got'Image & " against" & Want'Image);
                     end;
                  end loop;
               end loop;
            end Check_Count;
         begin
            for Index in Data'Range loop
               Data (Index) := B.Byte (Interfaces.Shift_Right (Next, 24) and 16#FF#);
            end loop;
            Make_Finite (Data, Format, Blocks * Rows);
            for Index in Vectors'Range loop
               Vectors (Index) := N.Real (Integer (Interfaces.Shift_Right (Next, 26))) - 32.0;
            end loop;
            QI.Quantize_Vectors
              (Vectors, Count, Columns, Values, Scales, Totals, Halves, Ok,
               Super => QI.Supers_Vectors (Format));
            Assert (Ok, "the activations could not be quantized");
            Check (False, False, "the baseline product");
            if Wide then
               Check (True, False, "the wider product");
            end if;
            if Deep then
               Check (Wide, True, "the byte product");
            end if;
         end;
      end loop;
      QI.Use_Wide_Rows (Wide);
      QI.Use_Deep_Rows (Deep);
   end Grid_Products_Match_Their_Rows;

   --  The two sixteen-bit compilations of the integer product answer the
   --  same bits, and the byte one answers within the bound.
   --
   --  Bit for bit rather than within a tolerance, and for the reason the
   --  decoders' twin gives: the wider instantiation is built with
   --  contraction turned off exactly so that this can be an equality, and if
   --  that switch is ever dropped this is the test that says so. A fused
   --  multiply-add would round once where the baseline rounds twice, and a
   --  product off by a rounding is a product nothing else here would notice.
   --
   --  Driven through Use_Wide_Rows, which is what the backend calls once at
   --  elaboration. On a host without the instructions the wider instance is
   --  never entered -- turning it on there would run instructions the
   --  processor has not got -- so this asks the host the same question the
   --  backend asks and does nothing where the answer is no.
   procedure Both_Row_Kernels_Answer_The_Same_Bits
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      package QI renames Model_Runner.Quantization.Integers;

      Format  : constant Model_Runner.GGUF.Tensor_Type :=
        Model_Runner.GGUF.Type_Q8_0;
      Per     : constant N.Element_Count :=
        N.Element_Count (Model_Runner.GGUF.Block_Elements (Format));
      Width   : constant B.Byte_Count :=
        B.Byte_Count (Model_Runner.GGUF.Block_Bytes (Format));
      Blocks  : constant N.Element_Count := 8;
      Columns : constant N.Element_Count := Per * Blocks;
      Rows    : constant N.Element_Count := QI.Row_Tile;
      Count   : constant N.Element_Count := 3;

      Wide : constant Boolean := Model_Runner.Platform.Wide_Vectors;
      Deep : constant Boolean := Model_Runner.Platform.Byte_Products;

      Data    : B.Byte_Array_Access;
      Vectors : N.Real_Array (0 .. Columns * Count - 1);
      Values  : QI.Signed_Array (0 .. Columns * Count - 1);
      Scales  : N.Real_Array (0 .. Columns * Count / Per - 1);
      Totals  : QI.Sum_Array (0 .. Columns * Count / Per - 1);
      Halves : QI.Sum_Array
        (0 .. (Columns * Count / Per - 1 + 1)
              * (QI.Activation_Block / QI.Activation_Half) - 1);

      Plain_Sums : N.Wide_Real_Array (0 .. Rows * Count - 1) :=
        [others => 0.0];
      Wide_Sums  : N.Wide_Real_Array (0 .. Rows * Count - 1) :=
        [others => 0.0];

      Ok   : Boolean;
      Seed : Interfaces.Unsigned_32 := 16#5EED_1234#;

      function Next return Interfaces.Unsigned_32 is
      begin
         Seed := Seed * 1_664_525 + 1_013_904_223;
         return Seed;
      end Next;
   begin
      if not Wide then
         Note_Without ("wide vectors", "the row kernels' wide arm");
      end if;
      if not Deep then
         Note_Without ("byte dot product", "the row kernels' byte arm");
      end if;

      B.Allocate (Width * B.Byte_Count (Blocks) * B.Byte_Count (Rows), Data);
      Assert (Data /= null, "could not allocate block data");

      for Index in Data.all'Range loop
         Data.all (Index) :=
           B.Byte (Interfaces.Shift_Right (Next, 24) and 16#FF#);
      end loop;
      Make_Finite (Data.all, Format, Blocks * Rows);

      for Index in Vectors'Range loop
         Vectors (Index) :=
           N.Real (Integer (Interfaces.Shift_Right (Next, 26))) - 32.0;
      end loop;

      QI.Quantize_Vectors
        (Vectors, Count, Columns, Values, Scales, Totals, Halves, Ok);
      Assert (Ok, "the activations could not be quantized");

      --  The deepest is asked for by name below; the two here are the
      --  sixteen-bit pair, which do have to agree exactly.
      QI.Use_Deep_Rows (False);

      QI.Use_Wide_Rows (False);
      QI.Accumulate_Rows
        (Format, Data.all, 0, Width * B.Byte_Count (Blocks), Rows, Blocks,
         Values, Scales, Totals, Halves, 0, Columns, Count, Plain_Sums, Ok);
      Assert (Ok, "the baseline product refused the call");

      QI.Use_Wide_Rows (Wide);
      QI.Accumulate_Rows
        (Format, Data.all, 0, Width * B.Byte_Count (Blocks), Rows, Blocks,
         Values, Scales, Totals, Halves, 0, Columns, Count, Wide_Sums, Ok);
      Assert (Ok, "the wider product refused the call");

      for Index in Plain_Sums'Range loop
         Assert (Plain_Sums (Index) = Wide_Sums (Index),
                 "the two compilations of the integer product disagree at"
                 & N.Element_Count'Image (Index) & ":"
                 & N.Wide_Real'Image (Plain_Sums (Index)) & " against"
                 & N.Wide_Real'Image (Wide_Sums (Index)));
      end loop;

      --  And the third compilation, which is held to the sweep's bound
      --  rather than to the bits.
      --
      --  It cannot be an equality and is not meant to be. The byte dot
      --  product multiplies four eight-bit pairs into a lane where the other
      --  two multiply two sixteen-bit ones, so a lane holds a different set
      --  of the block's products; the sums it makes are exact integers
      --  either way, and what differs is where the rounding falls when they
      --  are scaled. This is the one place in the program where the answer
      --  depends on the host's instruction set, and the README says so
      --  beside the figures it moves.
      if Deep then
         declare
            Deep_Sums : N.Wide_Real_Array (0 .. Rows * Count - 1) :=
              [others => 0.0];

            --  The rounding of exact integer sums as they are scaled: the
            --  worst this fixture gives is 1.5E-5 of the larger magnitude.
            --  It was the sweep's 5E-2 -- three thousand times that, room
            --  for a dropped block to pass.
            Room : constant N.Wide_Real := 1.0E-4;
         begin
            QI.Use_Deep_Rows (True);
            QI.Accumulate_Rows
              (Format, Data.all, 0, Width * B.Byte_Count (Blocks), Rows,
               Blocks, Values, Scales, Totals, Halves, 0, Columns, Count,
               Deep_Sums, Ok);
            QI.Use_Deep_Rows (False);
            Assert (Ok, "the byte product refused the call");

            for Index in Plain_Sums'Range loop
               declare
                  Apart : constant N.Wide_Real :=
                    abs (Deep_Sums (Index) - Plain_Sums (Index));

                  Scale : constant N.Wide_Real :=
                    N.Wide_Real'Max (abs Plain_Sums (Index), 1.0);
               begin
                  Assert (Apart / Scale <= Room,
                          "the byte product disagrees past the bound at"
                          & N.Element_Count'Image (Index) & ":"
                          & N.Wide_Real'Image (Plain_Sums (Index))
                          & " against" & N.Wide_Real'Image (Deep_Sums (Index)));
               end;
            end loop;
         end;
      end if;

      --  Left as the backend set it, so a test that ran does not decide
      --  what every later one runs.
      QI.Use_Wide_Rows (Wide);
      QI.Use_Deep_Rows (Deep);
      B.Free (Data);
   end Both_Row_Kernels_Answer_The_Same_Bits;

   --  The product that quantizes its activations agrees with the one that
   --  does not, within the bound stated for it.
   --
   --  Not an equality, and it cannot be: what this path rounds is the vector,
   --  once, before the product. Within a block it is the more accurate of the
   --  two -- thirty-two byte products summed into an integer round nothing at
   --  all, where the floating-point path rounds every one of them -- and
   --  across a row it is the less accurate, because the input arrived
   --  rounded. The bound below is what that costs on a row of two hundred and
   --  fifty-six weights whose values span the format's range, and it is
   --  quoted rather than derived because the honest form of this test is a
   --  measurement somebody can take again. Five per cent, from a worst
   --  reading of 2.5 on data chosen to be hostile: random bytes across the
   --  whole of the weight range against a vector spread evenly over sixty-
   --  four, which is the case a per-block symmetric rounding is worst at and
   --  is not what a layer's activations look like. It is the same number the
   --  suite already holds the rounded caches and the brain-float repack to.
   --
   --  A format with no integer kernel is asked for as well, and the answer
   --  wanted there is a refusal: the caller runs the other path, and a
   --  quantized product that silently answered for a format it cannot
   --  multiply would be wrong in a way no tolerance would catch.
   procedure Quantized_Product_Matches_The_Float_One
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      package QI renames Model_Runner.Quantization.Integers;

      Format  : constant Model_Runner.GGUF.Tensor_Type :=
        Model_Runner.GGUF.Type_Q8_0;
      Per     : constant N.Element_Count :=
        N.Element_Count (Model_Runner.GGUF.Block_Elements (Format));
      Width   : constant B.Byte_Count :=
        B.Byte_Count (Model_Runner.GGUF.Block_Bytes (Format));
      Blocks  : constant N.Element_Count := 8;
      Columns : constant N.Element_Count := Per * Blocks;
      Rows    : constant N.Element_Count := 4;
      Count   : constant N.Element_Count := 3;

      Data    : B.Byte_Array_Access;
      Item    : Model_Runner.Tensors.View;
      Status  : Model_Runner.Errors.Error_Info;

      Vectors : N.Real_Array (0 .. Columns * Count - 1);
      Floated : N.Real_Array (0 .. Rows * Count - 1) := [others => 0.0];
      Packed  : N.Real_Array (0 .. Rows * Count - 1) := [others => 0.0];

      Values  : QI.Signed_Array (0 .. Columns * Count - 1);
      Scales  : N.Real_Array (0 .. Columns * Count / Per - 1);
      Totals  : QI.Sum_Array (0 .. Columns * Count / Per - 1);
      Halves : QI.Sum_Array
        (0 .. (Columns * Count / Per - 1 + 1)
              * (QI.Activation_Block / QI.Activation_Half) - 1);

      Handled : Boolean;
      Ok      : Boolean;
      Seed    : Interfaces.Unsigned_32 := 16#0BAD_F00D#;

      function Next return Interfaces.Unsigned_32 is
      begin
         Seed := Seed * 1_664_525 + 1_013_904_223;
         return Seed;
      end Next;
   begin
      B.Allocate (Width * B.Byte_Count (Blocks) * B.Byte_Count (Rows), Data);
      Assert (Data /= null, "could not allocate block data");

      for Index in Data.all'Range loop
         Data.all (Index) :=
           B.Byte (Interfaces.Shift_Right (Next, 24) and 16#FF#);
      end loop;
      Make_Finite (Data.all, Format, Blocks * Rows);

      for Index in Vectors'Range loop
         Vectors (Index) :=
           N.Real (Integer (Interfaces.Shift_Right (Next, 26))) - 32.0;
      end loop;

      Model_Runner.Tensors.Make
        (Format, Rows, Columns, Data, 0, Item, Status);
      Assert (not Model_Runner.Errors.Is_Error (Status),
              "could not make the weight view");

      QI.Quantize_Vectors
        (Vectors, Count, Columns, Values, Scales, Totals, Halves, Ok);
      Assert (Ok, "the activations could not be quantized");

      declare
         Fallen_Before : constant Natural := Model_Runner.Tensors.Fallback_Rows;
      begin
         Model_Runner.Tensors.Mat_Mul_Range
           (Item, Vectors, Count, Floated, 0, Rows - 1);
         --  A matrix in rows is read where it lies: no fallback counted.
         Assert (Model_Runner.Tensors.Fallback_Rows = Fallen_Before,
                 "a product over rows was counted as the panels' fallback");
      end;
      Model_Runner.Tensors.Mat_Mul_Range_Packed
        (Item, Values, Scales, Totals, Halves, Count, Packed, 0, Rows - 1,
         Handled);
      Assert (Handled, "the quantized product refused a format it implements");

      for Index in Floated'Range loop
         declare
            Size : constant N.Real :=
              N.Real'Max (abs Floated (Index), 1.0);
            Gap  : constant N.Real := abs (Floated (Index) - Packed (Index));
         begin
            Assert
              (Gap / Size <= 5.0E-2,
               "the quantized product disagrees with the floating-point one:"
               & N.Real'Image (Floated (Index)) & " against"
               & N.Real'Image (Packed (Index)));
         end;
      end loop;

      --  A format with no integer kernel is refused rather than answered.
      declare
         Other  : Model_Runner.Tensors.View;
         Refuse : Boolean := True;
      begin
         Model_Runner.Tensors.Make
           (Model_Runner.GGUF.Type_F32, 1, Columns, Data, 0, Other, Status);
         if not Model_Runner.Errors.Is_Error (Status) then
            Model_Runner.Tensors.Mat_Mul_Range_Packed
              (Other, Values, Scales, Totals, Halves, 1, Packed, 0, 0,
               Refuse);
            Assert (not Refuse,
                    "the quantized product answered for a format it has no "
                    & "integer kernel for");
         end if;
      end;

      B.Free (Data);
   end Quantized_Product_Matches_The_Float_One;

   --  Decoded values, against expectations worked out from the layout.
   --
   --  Every other check on these decoders compares them with themselves: the
   --  fused kernel against the decoder it is meant to match, one batch width
   --  against another. For the k-quant formats the fused path *is* the
   --  decoder, so that check says nothing at all about them, and conformance
   --  runs on an F32 model. Three of these decoders were rewritten with no
   --  independent test of what they produce.
   --
   --  These blocks are built byte by byte and the expected values derived by
   --  hand from the documented layouts, choosing scales of one and offsets of
   --  zero so the arithmetic stays checkable by eye. A sign, a bias or a
   --  scale in the wrong place fails here.
   procedure Decoders_Produce_The_Documented_Values
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      --  Half precision 1.0 is 16#3C00#, little-endian.
      One_Low  : constant B.Byte := 16#00#;
      One_High : constant B.Byte := 16#3C#;

      Decoded : N.Real_Array (0 .. 255);
      Ok      : Boolean;

      procedure Check
        (Format   : Model_Runner.GGUF.Tensor_Type;
         Bytes    : B.Byte_Array;
         At_Index : N.Element_Count;
         Expected : N.Real)
      is
         Data : B.Byte_Array_Access;
      begin
         B.Allocate (Bytes'Length, Data);
         Data.all := Bytes;

         Q.Decode_Blocks (Format, Data.all, 0, 1, Decoded, Ok);
         Assert (Ok, "decode failed for "
                 & Model_Runner.GGUF.Type_Name (Format));
         Assert
           (Decoded (At_Index) = Expected,
            Model_Runner.GGUF.Type_Name (Format) & " element"
            & N.Element_Count'Image (At_Index) & " decoded as"
            & N.Real'Image (Decoded (At_Index)) & ", expected"
            & N.Real'Image (Expected));

         B.Free (Data);
      end Check;
   begin
      --  Q8_0: one scale, then thirty-two signed bytes. Value is scale times
      --  the byte, so with a scale of one the value is the byte itself.
      declare
         Block : B.Byte_Array (0 .. 33) := [others => 0];
      begin
         Block (0) := One_Low;
         Block (1) := One_High;
         Block (2) := 7;        --  element 0
         Block (3) := 16#FF#;   --  element 1, minus one
         Block (33) := 100;     --  element 31
         Check (Model_Runner.GGUF.Type_Q8_0, Block, 0, 7.0);
         Check (Model_Runner.GGUF.Type_Q8_0, Block, 1, -1.0);
         Check (Model_Runner.GGUF.Type_Q8_0, Block, 31, 100.0);
      end;

      --  BF16: the top sixteen bits of a binary32, so 16#3F80# is one and
      --  16#C000# is minus two, with nothing to round and no bias to undo.
      --  One element to a block, so each pattern is its own block.
      declare
         Block : B.Byte_Array (0 .. 1) := [others => 0];
      begin
         Block (0) := 16#80#;
         Block (1) := 16#3F#;
         Check (Model_Runner.GGUF.Type_BF16, Block, 0, 1.0);

         Block (0) := 16#00#;
         Block (1) := 16#C0#;
         Check (Model_Runner.GGUF.Type_BF16, Block, 0, -2.0);

         --  The pattern a half would call a subnormal is an ordinary small
         --  number here, because the exponent field is the wide one.
         Block (0) := 16#80#;
         Block (1) := 16#00#;
         Check (Model_Runner.GGUF.Type_BF16, Block, 0, 1.17549435E-38);
      end;

      --  Q4_0: sixteen bytes of two nibbles, both biased by eight. The low
      --  nibble of byte j is element j and the high nibble element j + 16.
      declare
         Block : B.Byte_Array (0 .. 17) := [others => 0];
      begin
         Block (0) := One_Low;
         Block (1) := One_High;
         Block (2) := 16#F1#;   --  low 1, high 15
         Check (Model_Runner.GGUF.Type_Q4_0, Block, 0, 1.0 - 8.0);
         Check (Model_Runner.GGUF.Type_Q4_0, Block, 16, 15.0 - 8.0);
      end;

      --  IQ4_NL: the same nibble layout Q4_0 uses, but a nibble indexes the
      --  format's table of sixteen levels instead of naming a number to
      --  centre on eight. Index one is -104 and index fifteen is 113, so
      --  with a scale of one those are what the two nibbles of the byte
      --  below decode to. A decoder that treated the nibble as a number
      --  would produce 1 and 15 here, and a table read the wrong way round
      --  would swap them.
      declare
         Block : B.Byte_Array (0 .. 17) := [others => 0];
      begin
         Block (0) := One_Low;
         Block (1) := One_High;
         Block (2) := 16#F1#;   --  low 1, high 15
         Check (Model_Runner.GGUF.Type_IQ4_NL, Block, 0, -104.0);
         Check (Model_Runner.GGUF.Type_IQ4_NL, Block, 16, 113.0);
      end;

      --  IQ4_XS: the same levels over a super-block. Each of the eight
      --  sub-blocks has six bits of scale, four in a nibble of the four
      --  bytes at offset four and two in the sixteen-bit word at offset
      --  two, and what they name is signed by subtracting thirty-two. So a
      --  nibble of 33 -- one above the offset -- and no high bits is a
      --  sub-block scale of one, and a nibble of 32 is a scale of zero,
      --  which is how the sign of the offset shows.
      declare
         Block : B.Byte_Array (0 .. 135) := [others => 0];
      begin
         Block (0) := One_Low;
         Block (1) := One_High;

         --  Sub-block zero: low nibble 1, high bits 2, so 1 + 32 = 33.
         Block (4) := 16#01#;
         Block (2) := 16#02#;
         Block (8) := 16#F1#;
         Check (Model_Runner.GGUF.Type_IQ4_XS, Block, 0, -104.0);
         Check (Model_Runner.GGUF.Type_IQ4_XS, Block, 16, 113.0);

         --  Sub-block one takes the high nibble of the same byte, and its
         --  two high bits are the next pair of the word. A high nibble of
         --  zero with those two bits set is 32, which the offset turns into
         --  a scale of zero -- and zero is worth checking because it is what
         --  a decoder that forgot the offset would never produce.
         Block (4) := 16#01#;
         Block (2) := 16#0A#;   --  two for sub-block zero, two for one
         Block (24) := 16#F1#;
         Check (Model_Runner.GGUF.Type_IQ4_XS, Block, 32, 0.0);

         --  And with its nibble set to two the same element is at scale two:
         --  2 + 16 * 2 = 34, less the offset.
         Block (4) := 16#21#;
         Check (Model_Runner.GGUF.Type_IQ4_XS, Block, 32, -208.0);
      end;

      --  IQ3_S: a super-block of two hundred and fifty-six through a grid of
      --  five hundred and twelve four-value entries. Each sub-block of
      --  thirty-two carries eight nine-bit grid indices -- a qs byte and a
      --  high bit out of a qh byte -- four sign bytes and a four-bit scale.
      --  Grid entry one is 3, 1, 1, 1 and entry four is 15, 1, 1, 1, read
      --  as the four little-endian bytes of the entry. The scale nibble n
      --  makes the sub-block scale 1 + 2n, and a set sign bit negates the
      --  value it stands for. A decoder that read the grid the wrong way, or
      --  forgot the odd scale, or dropped the sign would miss these.
      declare
         Block : B.Byte_Array (0 .. 109) := [others => 0];
      begin
         Block (0) := One_Low;
         Block (1) := One_High;

         --  Sub-block zero, scale nibble zero: the sub-block scale is one.
         --  qs 1 and 4 name entries whose first bytes are 3 and 15, and the
         --  low sign bit negates the first value of the first entry.
         Block (2) := 1;          --  qs[0] -> grid entry one
         Block (3) := 4;          --  qs[1] -> grid entry four
         Block (74) := 16#01#;    --  sign bit 0 of sub-block zero
         Check (Model_Runner.GGUF.Type_IQ3_S, Block, 0, -3.0);
         Check (Model_Runner.GGUF.Type_IQ3_S, Block, 1, 1.0);
         Check (Model_Runner.GGUF.Type_IQ3_S, Block, 4, 15.0);

         --  A scale nibble of one triples the sub-block scale: 1 + 2 = 3.
         Block (106) := 16#01#;   --  sub-block zero low nibble
         Check (Model_Runner.GGUF.Type_IQ3_S, Block, 1, 3.0);
         Check (Model_Runner.GGUF.Type_IQ3_S, Block, 4, 45.0);
      end;

      --  Q2_K: two bits an element, sixteen sub-blocks each with a four-bit
      --  scale and a four-bit minimum in one byte. With d one, the first
      --  scale one and the minimum zero, an element is its own two bits.
      declare
         Block : B.Byte_Array (0 .. 83) := [others => 0];
      begin
         Block (0) := 16#01#;        --  sub-block 0: scale 1, minimum 0
         Block (16) := 16#0B#;       --  quants: 3, 2, 0, 0 at two bits each
         Block (80) := One_Low;
         Block (81) := One_High;     --  d = 1
         Block (82) := 0;
         Block (83) := 0;            --  dmin = 0
         Check (Model_Runner.GGUF.Type_Q2_K, Block, 0, 3.0);
         Check (Model_Runner.GGUF.Type_Q2_K, Block, 1, 0.0);

         --  A minimum of one is subtracted from every element of its
         --  sub-block, which is what tells the two halves of the scale byte
         --  apart.
         Block (0) := 16#11#;        --  scale 1, minimum 1
         Block (82) := One_Low;
         Block (83) := One_High;     --  dmin = 1
         Check (Model_Runner.GGUF.Type_Q2_K, Block, 0, 2.0);
      end;

      --  Q3_K: three bits an element, the low two packed four to a byte and
      --  the third in a mask of its own. The mask bit set leaves the two low
      --  bits as they are; clear takes four away, which is what puts the
      --  range at minus four to three.
      --
      --  The sub-block scale is six bits in two pieces: a nibble among the
      --  first eight scale bytes and two more bits among the last four. Here
      --  they make 33, and the scale is that less 32.
      declare
         Block : B.Byte_Array (0 .. 109) := [others => 0];
      begin
         --  Four elements, chosen to reach all four ways a sub-block scale is
         --  packed and both halves of the mask. Elements 0, 64, 128 and 192
         --  take their scales from sub-blocks 0, 4, 8 and 12, which sit in
         --  the first, second, third and fourth scale groups, and their mask
         --  bits are 0, 2, 4 and 6.
         Block (0) := 16#55#;       --  those four bits set, the rest clear
         Block (32) := 16#33#;      --  quants for elements 0 and 64
         Block (64) := 16#33#;      --  quants for elements 128 and 192
         --  Four different scales, so that a nibble taken from the wrong
         --  byte or the wrong half of one is a different number rather than
         --  the same number by luck. Sub-blocks 0, 4, 8 and 12 get one, two,
         --  three and four, each with two top bits making it 32 more.
         Block (96) := 16#31#;      --  sub-block 0 gets 1, sub-block 8 gets 3
         Block (100) := 16#42#;     --  sub-block 4 gets 2, sub-block 12 gets 4
         Block (104) := 16#AA#;     --  two top bits for each of the four
         Block (108) := One_Low;
         Block (109) := One_High;   --  d = 1
         Check (Model_Runner.GGUF.Type_Q3_K, Block, 0, 3.0);
         Check (Model_Runner.GGUF.Type_Q3_K, Block, 64, 6.0);
         Check (Model_Runner.GGUF.Type_Q3_K, Block, 128, 9.0);
         Check (Model_Runner.GGUF.Type_Q3_K, Block, 192, 12.0);

         --  And one from the second sub-block of a group rather than the
         --  first. Every element above sits in an even-numbered sub-block,
         --  so a decoder that ignored which of the pair it was in would
         --  agree with all four of them.
         --  Its quants and its mask bit are sixteen bytes along from the
         --  ones above, and both are deliberately unlike what sits at the
         --  place a decoder that forgot the sixteen would read: two low bits
         --  rather than three, and presently lifted where clearing it below
         --  is what proves the mask was read from the right byte.
         Block (16) := 16#01#;
         Block (48) := 16#02#;
         Block (97) := 16#05#;      --  sub-block 1 gets 5
         Block (105) := 16#02#;     --  and its two top bits
         Check (Model_Runner.GGUF.Type_Q3_K, Block, 16, 10.0);

         Block (16) := 16#00#;
         Check (Model_Runner.GGUF.Type_Q3_K, Block, 16, -10.0);
         Check (Model_Runner.GGUF.Type_Q3_K, Block, 0, 3.0);

         --  Clear the bits of the second half only. Its two elements fall by
         --  four and the first half's do not move, which is what separates a
         --  mask bit that counts the half from one that counts the group.
         Block (0) := 16#05#;
         Check (Model_Runner.GGUF.Type_Q3_K, Block, 0, 3.0);
         Check (Model_Runner.GGUF.Type_Q3_K, Block, 64, 6.0);
         Check (Model_Runner.GGUF.Type_Q3_K, Block, 128, -3.0);
         Check (Model_Runner.GGUF.Type_Q3_K, Block, 192, -4.0);
      end;

      --  Q4_1: as Q4_0, but the block carries a minimum instead of biasing
      --  by eight, so an element is its nibble scaled and then lifted.
      declare
         Block : B.Byte_Array (0 .. 19) := [others => 0];
      begin
         Block (0) := One_Low;
         Block (1) := One_High;      --  d = 1
         Block (2) := One_Low;
         Block (3) := One_High;      --  m = 1
         Block (4) := 16#32#;        --  low nibble 2, high nibble 3
         Check (Model_Runner.GGUF.Type_Q4_1, Block, 0, 3.0);
         Check (Model_Runner.GGUF.Type_Q4_1, Block, 16, 4.0);
      end;

      --  Q5_0: a fifth bit in four bytes of its own, then the nibbles, and
      --  the result centred by subtracting sixteen. Bit j serves element j
      --  and bit j + 16 serves element j + 16, which is why the bit for the
      --  seventeenth element is in the third of those four bytes.
      declare
         Block : B.Byte_Array (0 .. 21) := [others => 0];
      begin
         Block (0) := One_Low;
         Block (1) := One_High;      --  d = 1
         Block (2) := 16#01#;        --  fifth bit of element 0
         Block (4) := 16#01#;        --  fifth bit of element 16
         Block (6) := 16#32#;        --  low nibble 2, high nibble 3
         Check (Model_Runner.GGUF.Type_Q5_0, Block, 0, 2.0);
         Check (Model_Runner.GGUF.Type_Q5_0, Block, 16, 3.0);

         --  Without the fifth bit the same nibble is sixteen lower. Element
         --  16 keeps its own bit, which is in a different byte: a decoder
         --  taking both bits from the low half would move it too.
         Block (2) := 16#00#;
         Check (Model_Runner.GGUF.Type_Q5_0, Block, 0, -14.0);
         Check (Model_Runner.GGUF.Type_Q5_0, Block, 16, 3.0);
      end;

      --  Q5_1: the fifth bit of Q5_0 with the minimum of Q4_1, so nothing is
      --  centred and the four bytes sit after both scales rather than one.
      declare
         Block : B.Byte_Array (0 .. 23) := [others => 0];
      begin
         Block (0) := One_Low;
         Block (1) := One_High;      --  d = 1
         Block (2) := One_Low;
         Block (3) := One_High;      --  m = 1
         Block (4) := 16#01#;        --  fifth bit of element 0
         Block (6) := 16#01#;        --  fifth bit of element 16
         Block (8) := 16#32#;        --  low nibble 2, high nibble 3
         Check (Model_Runner.GGUF.Type_Q5_1, Block, 0, 19.0);
         Check (Model_Runner.GGUF.Type_Q5_1, Block, 16, 20.0);

         --  As above: clearing the first element's fifth bit must leave the
         --  seventeenth element's alone.
         Block (4) := 16#00#;
         Check (Model_Runner.GGUF.Type_Q5_1, Block, 0, 3.0);
         Check (Model_Runner.GGUF.Type_Q5_1, Block, 16, 20.0);
      end;

      --  Q4_K: value is d times the sub-block scale times the nibble, less
      --  dmin times the sub-block minimum. With d one, dmin zero, and the
      --  first four sub-block scales one, the value is the nibble.
      declare
         Block : B.Byte_Array (0 .. 143) := [others => 0];
      begin
         Block (0) := One_Low;
         Block (1) := One_High;      --  d = 1
         Block (2) := 0;
         Block (3) := 0;             --  dmin = 0
         Block (4) := 1;             --  sub-block 0 scale
         Block (5) := 1;             --  sub-block 1 scale
         Block (16) := 16#32#;       --  low nibble 2, high nibble 3
         Check (Model_Runner.GGUF.Type_Q4_K, Block, 0, 2.0);
         Check (Model_Runner.GGUF.Type_Q4_K, Block, 32, 3.0);
      end;

      --  Q5_K: as Q4_K, with a fifth bit held apart. With that bit clear the
      --  value is the nibble again; with it set the nibble gains sixteen.
      declare
         Block : B.Byte_Array (0 .. 175) := [others => 0];
      begin
         Block (0) := One_Low;
         Block (1) := One_High;
         Block (4) := 1;             --  sub-block 0 scale
         Block (5) := 1;             --  sub-block 1 scale
         Block (16) := 16#01#;       --  the fifth bits: element 0 set
         Block (48) := 16#32#;       --  quants: low 2, high 3
         Check (Model_Runner.GGUF.Type_Q5_K, Block, 0, 2.0 + 16.0);
         Check (Model_Runner.GGUF.Type_Q5_K, Block, 1, 0.0);
      end;

      --  Q6_K: six bits per element, biased by thirty-two, scaled by a
      --  signed sub-block scale. With every scale one and every quant zero,
      --  each value is the bias alone.
      declare
         Block : B.Byte_Array (0 .. 209) := [others => 0];
      begin
         for Index in 192 .. 207 loop
            Block (B.Byte_Count (Index)) := 1;
         end loop;
         Block (208) := One_Low;
         Block (209) := One_High;
         Check (Model_Runner.GGUF.Type_Q6_K, Block, 0, -32.0);

         --  Two high bits of one lift the first element by sixteen.
         Block (128) := 16#01#;
         Check (Model_Runner.GGUF.Type_Q6_K, Block, 0, -16.0);
      end;
   end Decoders_Produce_The_Documented_Values;

   --  The low-bit formats decode a block byte-for-byte as llama.cpp's own
   --  dequantizer does. The reference is 256 elements of fixed blocks a format,
   --  dequantized by ggml itself and carried in IQ_Reference; a spec error the
   --  self-consistent sweep cannot see -- a grid read a lane out, a sign or a
   --  scale nibble misplaced -- shows here as a row that disagrees with the C
   --  implementation. The tolerance is a ten-thousandth of the value, the room
   --  between this engine's binary64 arithmetic and ggml's binary32.
   procedure Low_Bit_IQ_Formats_Match_The_Reference
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Decoded : N.Real_Array (0 .. 255);
      Ok      : Boolean;

      procedure One
        (Name     : String;
         Format   : Model_Runner.GGUF.Tensor_Type;
         Block    : B.Byte_Array;
         Expected : N.Real_Array)
      is
         Data : B.Byte_Array_Access;
      begin
         B.Allocate (Block'Length, Data);
         Data.all := Block;
         Q.Decode_Blocks
           (Format, Data.all, 0,
            N.Element_Count (256 / Model_Runner.GGUF.Block_Elements (Format)),
            Decoded, Ok);
         Assert (Ok, "decode failed for " & Name);
         for I in Decoded'Range loop
            declare
               Got  : constant N.Real := Decoded (I);
               Want : constant N.Real := Expected (I);
               Tol  : constant N.Real := 1.0E-4 * (1.0 + abs Want);
            begin
               Assert
                 (abs (Got - Want) <= Tol,
                  Name & " element" & N.Element_Count'Image (I)
                  & " decoded as" & N.Real'Image (Got)
                  & ", llama.cpp gives" & N.Real'Image (Want));
            end;
         end loop;
         B.Free (Data);
      end One;
   begin
      One ("IQ2_XS", Model_Runner.GGUF.Type_IQ2_XS,
           IQ_Reference.Block_IQ2_XS, IQ_Reference.Expected_IQ2_XS);
      One ("IQ2_S", Model_Runner.GGUF.Type_IQ2_S,
           IQ_Reference.Block_IQ2_S, IQ_Reference.Expected_IQ2_S);
      One ("IQ3_XXS", Model_Runner.GGUF.Type_IQ3_XXS,
           IQ_Reference.Block_IQ3_XXS, IQ_Reference.Expected_IQ3_XXS);
      One ("IQ1_S", Model_Runner.GGUF.Type_IQ1_S,
           IQ_Reference.Block_IQ1_S, IQ_Reference.Expected_IQ1_S);
      One ("IQ1_M", Model_Runner.GGUF.Type_IQ1_M,
           IQ_Reference.Block_IQ1_M, IQ_Reference.Expected_IQ1_M);
      One ("TQ1_0", Model_Runner.GGUF.Type_TQ1_0,
           IQ_Reference.Block_TQ1_0, IQ_Reference.Expected_TQ1_0);
      One ("TQ2_0", Model_Runner.GGUF.Type_TQ2_0,
           IQ_Reference.Block_TQ2_0, IQ_Reference.Expected_TQ2_0);
      One ("Q1_0", Model_Runner.GGUF.Type_Q1_0,
           IQ_Reference.Block_Q1_0, IQ_Reference.Expected_Q1_0);
      One ("Q2_0", Model_Runner.GGUF.Type_Q2_0,
           IQ_Reference.Block_Q2_0, IQ_Reference.Expected_Q2_0);
      One ("NVFP4", Model_Runner.GGUF.Type_NVFP4,
           IQ_Reference.Block_NVFP4, IQ_Reference.Expected_NVFP4);
   end Low_Bit_IQ_Formats_Match_The_Reference;

   --  The fixture encoder for each low-bit IQ format tracks what it was given:
   --  encode a graded spread, read it back through the engine's decoder (the
   --  one just shown to match llama.cpp), and the root-mean-square distance is
   --  within what the format's bits allow. A bit placed wrong in the encoder
   --  scrambles the block and blows this bound; the coarse formats simply get
   --  a coarser bound. It also confirms the encoded block decodes at all.
   procedure Low_Bit_IQ_Encoders_Track_The_Values
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Values  : N.Real_Array (0 .. 255);
      Decoded : N.Real_Array (0 .. 255);
      Ok      : Boolean;

      procedure One
        (Name    : String;
         Format  : Model_Runner.GGUF.Tensor_Type;
         Encoded : B.Byte_Array;
         Bound   : N.Real)
      is
         Data : B.Byte_Array_Access;
         Sum  : N.Real := 0.0;
         Mean_Square : N.Real;
      begin
         B.Allocate (Encoded'Length, Data);
         Data.all := Encoded;
         Q.Decode_Blocks
           (Format, Data.all, 0,
            N.Element_Count (256 / Model_Runner.GGUF.Block_Elements (Format)),
            Decoded, Ok);
         Assert (Ok, "encoded " & Name & " did not decode");
         for I in Values'Range loop
            Sum := Sum + (Decoded (I) - Values (I)) * (Decoded (I) - Values (I));
         end loop;
         Mean_Square := Sum / 256.0;
         Assert (Mean_Square <= Bound * Bound,
                 Name & " round-tripped with mean square"
                 & N.Real'Image (Mean_Square)
                 & ", beyond the format's bound" & N.Real'Image (Bound * Bound));
         B.Free (Data);
      end One;
   begin
      --  A signed ramp in minus-one to one, the range the bounds are set for.
      for I in Values'Range loop
         Values (I) :=
           N.Real (Integer (I) mod 32) / 16.0 - 1.0;
      end loop;

      --  Bits buy precision: the two-and-a-fraction-bit formats sit near a
      --  tenth of the span, the one-bit ones near a third.
      One ("IQ2_XS", Model_Runner.GGUF.Type_IQ2_XS,
           Fixtures.Encode_IQ2_XS (Values), 0.20);
      One ("IQ2_S", Model_Runner.GGUF.Type_IQ2_S,
           Fixtures.Encode_IQ2_S (Values), 0.20);
      One ("IQ3_XXS", Model_Runner.GGUF.Type_IQ3_XXS,
           Fixtures.Encode_IQ3_XXS (Values), 0.15);
      One ("IQ1_S", Model_Runner.GGUF.Type_IQ1_S,
           Fixtures.Encode_IQ1_S (Values), 0.45);
      One ("IQ1_M", Model_Runner.GGUF.Type_IQ1_M,
           Fixtures.Encode_IQ1_M (Values), 0.45);

      --  Three levels, then two: the ternary pair and Q1_0 are as coarse as
      --  the one-bit IQ formats, Q2_0's four levels and NVFP4's floats finer.
      One ("TQ1_0", Model_Runner.GGUF.Type_TQ1_0,
           Fixtures.Encode_TQ1_0 (Values), 0.45);
      One ("TQ2_0", Model_Runner.GGUF.Type_TQ2_0,
           Fixtures.Encode_TQ2_0 (Values), 0.45);
      One ("Q1_0", Model_Runner.GGUF.Type_Q1_0,
           Fixtures.Encode_Q1_0 (Values), 0.45);
      One ("Q2_0", Model_Runner.GGUF.Type_Q2_0,
           Fixtures.Encode_Q2_0 (Values), 0.35);
      One ("NVFP4", Model_Runner.GGUF.Type_NVFP4,
           Fixtures.Encode_NVFP4 (Values), 0.15);
   end Low_Bit_IQ_Encoders_Track_The_Values;

   --  Metadata is shown with its type and value, and an array is described
   --  rather than dumped.
   --
   --  The dumping matters most: a tokenizer vocabulary is a metadata array of
   --  tens of thousands of strings, and a reader asking what is in a file did
   --  not ask for all of them on the terminal.
   procedure Metadata_Values_Are_Typed_And_Bounded
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      function Contains (Item : String; Part : String) return Boolean is
      begin
         if Part'Length = 0 or else Part'Length > Item'Length then
            return Part'Length = 0;
         end if;
         for Start in Item'First .. Item'Last - Part'Length + 1 loop
            if Item (Start .. Start + Part'Length - 1) = Part then
               return True;
            end if;
         end loop;
         return False;
      end Contains;

      Image  : B.Byte_Array_Access;
      Parsed : Containers.Container;
      Status : E.Error_Info;

      Saw_String  : Boolean := False;
      Saw_Integer : Boolean := False;
      Saw_Array   : Boolean := False;
   begin
      Build_Valid (Image);
      Parse_Image (Image.all, Parsed, Status);
      Assert (E.Is_Ok (Status), "the fixture did not parse");

      for Index in 1 .. Containers.Metadata_Count (Parsed) loop
         declare
            Key   : constant String := Containers.Metadata_Key (Parsed, Index);
            Shown : constant String := Containers.Value_Image (Parsed, Index);
         begin
            --  Every entry says what it is.
            Assert (Shown'Length > 0, "no value image for " & Key);

            if Containers.Metadata_Kind (Parsed, Index)
                 = Model_Runner.GGUF.Value_String
            then
               Saw_String := True;
               Assert (Contains (Shown, "string"),
                       "a string was not named as one: " & Shown);

            elsif Containers.Metadata_Kind (Parsed, Index)
                    = Model_Runner.GGUF.Value_Array
            then
               Saw_Array := True;
               --  Described, not dumped: the count is there, the elements
               --  are not.
               Assert (Contains (Shown, "array"),
                       "an array was not named as one: " & Shown);
               Assert (Contains (Shown, "items"),
                       "an array did not report its length: " & Shown);

               --  The point of the check: no element content. The fixture's
               --  string array begins with "<unk>", so its presence would
               --  mean the elements had been written out. A length bound
               --  alone was too loose to catch that.
               Assert (not Contains (Shown, "<unk>"),
                       "an array was dumped rather than described: " & Shown);
               Assert (Shown'Length < 48,
                       "an array image grew beyond a description: " & Shown);

            elsif Containers.Metadata_Kind (Parsed, Index)
                    in Model_Runner.GGUF.Value_UInt32
                     | Model_Runner.GGUF.Value_Int32
                     | Model_Runner.GGUF.Value_UInt64
            then
               Saw_Integer := True;
               Assert (Contains (Shown, "int"),
                       "an integer was not named as one: " & Shown);
            end if;
         end;
      end loop;

      Assert (Saw_String and then Saw_Integer and then Saw_Array,
              "the fixture no longer covers a string, an integer and an array");

      Containers.Close (Parsed);
      B.Free (Image);
   end Metadata_Values_Are_Typed_And_Bounded;

   --  One vector or many must give the same bits, for every format.
   --
   --  The kernel takes a different route when several vectors share a span,
   --  and the fused formats factor a block's scale out of its sum. If those
   --  routes disagreed, --batch-size would quietly change what a model says.
   --  The tiny fixture is entirely F32, so the end-to-end batch test cannot
   --  see this; the check belongs here, where the format is a parameter.
   procedure Batch_Width_Does_Not_Change_Result
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      Formats : constant array (1 .. 15) of Model_Runner.GGUF.Tensor_Type :=
        [Model_Runner.GGUF.Type_F32, Model_Runner.GGUF.Type_F16,
         Model_Runner.GGUF.Type_BF16, Model_Runner.GGUF.Type_Q2_K,
         Model_Runner.GGUF.Type_Q3_K, Model_Runner.GGUF.Type_Q4_1,
         Model_Runner.GGUF.Type_Q5_0, Model_Runner.GGUF.Type_Q5_1,
         Model_Runner.GGUF.Type_Q4_0, Model_Runner.GGUF.Type_Q8_0,
         Model_Runner.GGUF.Type_Q4_K, Model_Runner.GGUF.Type_Q5_K,
         Model_Runner.GGUF.Type_Q6_K, Model_Runner.GGUF.Type_IQ4_NL,
         Model_Runner.GGUF.Type_IQ4_XS];

      Vectors_Used : constant N.Element_Count := 17;
      Wide : constant Boolean := Model_Runner.Platform.Wide_Vectors;
   begin
      for Format of Formats loop
         declare
            Per : constant N.Element_Count :=
              N.Element_Count (Model_Runner.GGUF.Block_Elements (Format));
            Width : constant B.Byte_Count :=
              B.Byte_Count (Model_Runner.GGUF.Block_Bytes (Format));

            --  More than one span's worth, so the span boundary is crossed.
            Blocks  : constant N.Element_Count :=
              N.Element_Count'Max (2, 2048 / Per + 1);
            Columns : constant N.Element_Count := Per * Blocks;

            Data    : B.Byte_Array_Access;
            Inputs  : N.Real_Array (0 .. Vectors_Used * Columns - 1);
            Shifted : N.Real_Array (17 .. 17 + Vectors_Used * Columns - 1);
            Portable : N.Wide_Real_Array (7 .. 7 + Vectors_Used - 1) := [others => 0.0];
            Together : N.Wide_Real_Array (0 .. Vectors_Used - 1) :=
              [others => 0.0];
            Alone   : N.Wide_Real_Array (0 .. 0);
            Ok      : Boolean;
            Seed    : Interfaces.Unsigned_32 := 16#0BAD_F00D#;

            function Next return Interfaces.Unsigned_32 is
            begin
               Seed := Seed * 1_664_525 + 1_013_904_223;
               return Seed;
            end Next;
         begin
            B.Allocate (Width * B.Byte_Count (Blocks), Data);
            Assert (Data /= null, "could not allocate block data");

            for Index in Data.all'Range loop
               Data.all (Index) :=
                 B.Byte (Interfaces.Shift_Right (Next, 24) and 16#FF#);
            end loop;

            Make_Finite (Data.all, Format, Blocks);

            for Index in Inputs'Range loop
               Inputs (Index) :=
                 (N.Real (Integer (Interfaces.Shift_Right (Next, 26))) - 32.0)
                 * 2.0 ** (Integer (Index mod 13) * 8 - 48);
            end loop;

            --  Preserve the four-lane reduction exactly, including across
            --  span boundaries, tails, unaligned vectors and shifted bounds.
            --  Mixed exponents make a changed addition order observable.
            Shifted := Inputs;
            for Many in 1 .. Vectors_Used loop
               Portable := [others => -0.25];
               Together := [others => -0.25];
               Q.Use_Wide_Decoders (False);
               Q.Accumulate_Dot
                 (Format, Data.all, 0, Blocks, Shifted, Shifted'First,
                  Columns, Many, Portable, Ok);
               Assert (Ok, "portable dot failed");
               Q.Use_Wide_Decoders (Wide);

               --  Every group count and leftover, including several groups.
               Q.Accumulate_Dot
                 (Format, Data.all, 0, Blocks, Inputs, Inputs'First,
                  Columns, Many, Together, Ok);
               Assert (Ok, "batched dot failed for "
                       & Model_Runner.GGUF.Type_Name (Format));
               for Which in 0 .. Many - 1 loop
                  Assert
                    (Interfaces."="
                       (N.Wide_Bits (Portable (Portable'First + Which)), N.Wide_Bits (Together (Which))),
                     "wide dot changed the original reduction bits for " & Model_Runner.GGUF.Type_Name (Format));
               end loop;
            end loop;

            --  The same vectors, one call each, retaining the caller's sum.
            for Which in 0 .. Vectors_Used - 1 loop
               Alone := [others => -0.25];
               Q.Accumulate_Dot
                 (Format, Data.all, 0, Blocks, Inputs,
                  Inputs'First + Which * Columns, Columns, 1, Alone, Ok);
               Assert (Ok, "single dot failed for "
                       & Model_Runner.GGUF.Type_Name (Format));

               Assert
                 (Alone (0) = Together (Which),
                  "batch width changed the result for "
                  & Model_Runner.GGUF.Type_Name (Format)
                  & ": alone" & N.Wide_Real'Image (Alone (0))
                  & " batched" & N.Wide_Real'Image (Together (Which)));
            end loop;

            B.Free (Data);
         end;
      end loop;
   exception
      when others =>
         Q.Use_Wide_Decoders (Wide);
         raise;
   end Batch_Width_Does_Not_Change_Result;

   procedure Batched_Row_Products_Are_Exact (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package Tensor renames Model_Runner.Tensors;
      Formats : constant array (1 .. 9) of G.Tensor_Type :=
        [G.Type_Q4_K, G.Type_Q5_K, G.Type_Q6_K, G.Type_Q4_0, G.Type_Q5_0, G.Type_Q8_0,
         G.Type_F32, G.Type_F16, G.Type_BF16];
      Widths : constant array (1 .. 9) of N.Element_Count :=
        [32, 64, 256, 257, 1152, 2048, 2049, 2304, 4608];
      Row_Counts : constant array (1 .. 12) of N.Element_Count :=
        [1, 2, 3, 4, 5, 6, 7, 8, 9, 15, 16, 17];
      Counts : constant array (1 .. 21) of N.Element_Count :=
        [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 31, 32, 33, 127, 128, 129];
      Inputs : Tensor.Real_Array_Access := null;
      Wide : constant Boolean := Model_Runner.Platform.Wide_Vectors;
      Data : B.Byte_Array_Access := null;
      Seed : Interfaces.Unsigned_32 := 16#2481_79AD#;
      function Next return Interfaces.Unsigned_32 is
      begin
         Seed := Seed * 1_664_525 + 1_013_904_223;
         return Seed;
      end Next;
   begin
      for Format of Formats loop
         for Columns of Widths loop
            if Columns mod N.Element_Count (G.Block_Elements (Format)) = 0 then
               for Rows of Row_Counts loop
                  declare
                     Blocks : constant N.Element_Count := Columns / N.Element_Count (G.Block_Elements (Format));
                     Block_Width : constant B.Byte_Count := B.Byte_Count (G.Block_Bytes (Format));
                     Item : Tensor.View;
                     Status : Model_Runner.Errors.Error_Info;
                     Expected, Actual : N.Real_Array (13 .. 13 + 129 * Rows - 1);
                  begin
                     Inputs := new N.Real_Array (11 .. 11 + 129 * Columns - 1);
                     B.Allocate (7 + B.Byte_Count (Rows * Blocks) * Block_Width, Data);
                     Assert (Data /= null, "row-pair fixture allocation failed");
                     for Index in Data.all'Range loop
                        Data (Index) := B.Byte (Interfaces.Shift_Right (Next, 24) and 255);
                     end loop;
                     Make_Finite (Data.all (Data.all'First + 7 .. Data.all'Last), Format, Rows * Blocks);
                     if Format in G.Type_Q4_K | G.Type_Q5_K | G.Type_Q6_K then
                        declare
                           Scales : constant array (N.Element_Count range 0 .. 11) of Interfaces.Unsigned_16 :=
                             [0, 16#8000#, 1, 3, 16#03FF#, 16#0400#, 16#3C01#, 16#BC01#,
                              16#7BFF#, 16#FBFF#, 16#3555#, 16#B555#];
                        begin
                           for Block in 0 .. Rows * Blocks - 1 loop
                              for Field in B.Byte_Count range 0 .. (if Format = G.Type_Q6_K then 0 else 1) loop
                                 declare
                                    Bits : constant Interfaces.Unsigned_16 :=
                                      Scales ((Block + N.Element_Count (Field) * 7) mod Scales'Length);
                                    At_Byte : constant B.Byte_Count := Data.all'First + 7
                                      + B.Byte_Count (Block) * B.Byte_Count (G.Block_Bytes (Format))
                                      + (if Format = G.Type_Q6_K then 208 else Field * 2);
                                 begin
                                    Data (At_Byte) := B.Byte (Bits and 255);
                                    Data (At_Byte + 1) := B.Byte (Interfaces.Shift_Right (Bits, 8));
                                 end;
                              end loop;
                           end loop;
                        end;
                     end if;
                     if Format = G.Type_Q8_0 then
                        declare
                           Scales : constant array (N.Element_Count range 0 .. 11) of Interfaces.Unsigned_16 :=
                             [0, 16#8000#, 1, 3, 16#03FF#, 16#0400#, 16#3C01#, 16#BC01#,
                              16#7BFF#, 16#FBFF#, 16#3555#, 16#B555#];
                        begin
                           for Block in 0 .. Rows * Blocks - 1 loop
                              Data (Data.all'First + 7 + B.Byte_Count (Block) * 34) :=
                                B.Byte (Scales (Block mod Scales'Length) and 255);
                              Data (Data.all'First + 8 + B.Byte_Count (Block) * 34) :=
                                B.Byte (Interfaces.Shift_Right (Scales (Block mod Scales'Length), 8));
                           end loop;
                        end;
                     end if;
                     Tensor.Make (Format, Rows, Columns, Data, 7, Item, Status);
                     Assert (not Model_Runner.Errors.Is_Error (Status), "row-pair view failed");
                     for Index in Inputs.all'Range loop
                        Inputs (Index) := (N.Real (Integer (Interfaces.Shift_Right (Next, 26))) - 32.0)
                          * 2.0 ** (Integer (Index mod 9) * 8 - 32);
                     end loop;
                     for Many of Counts loop
                        if Format not in G.Type_F32 | G.Type_F16 | G.Type_BF16 or else Many in 1 .. 4 then
                           for First in N.Element_Count range 0 .. N.Element_Count'Min (1, Rows - 1) loop
                              for Trim in N.Element_Count range 0 .. N.Element_Count'Min (1, Rows - First - 1) loop
                                 Expected := [others => -0.75];
                                 Actual := Expected;
                                 Tensor.Use_Deep_Products (False);
                                 Tensor.Use_Wide_Halves (False);
                                 Tensor.Mat_Mul_Range (Item, Inputs.all, Many, Expected, First, Rows - Trim - 1);
                                 Tensor.Use_Deep_Products (Model_Runner.Platform.Byte_Products);
                                 Tensor.Use_Wide_Halves (Wide);
                                 Tensor.Mat_Mul_Range (Item, Inputs.all, Many, Actual, First, Rows - Trim - 1);
                                 for Index in Expected'Range loop
                                    Assert
                                      (N.Bits (Expected (Index)) = N.Bits (Actual (Index)),
                                       "paired " & G.Type_Name (Format) & " rows changed an output: columns"
                                       & Columns'Image & " rows" & Rows'Image & " count" & Many'Image);
                                 end loop;
                              end loop;
                           end loop;
                        end if;
                     end loop;
                     if Columns mod 4 = 0 then
                        declare
                           Meta : Tensor.Real_Array_Access := null;
                           Cached : Tensor.View := Item;
                        begin
                           if Tensor.Scale_Count (Item) > 0 then
                              Tensor.Allocate (Tensor.Scale_Count (Item), Meta);
                              Tensor.Decode_Scales (Item, Meta.all, Status);
                              Assert (not Model_Runner.Errors.Is_Error (Status), "scale metadata decode failed");
                              Cached.Scales := Meta;
                           end if;
                           for Many in N.Element_Count range 1 .. 17 loop
                              Expected := [others => -0.75]; Actual := Expected;
                              Tensor.Use_Deep_Products (False);
                                 Tensor.Use_Wide_Halves (False);
                              Tensor.Mat_Mul_Range (Item, Inputs.all, Many, Expected, 0, Rows - 1);
                              Tensor.Use_Deep_Products (Model_Runner.Platform.Byte_Products);
                                 Tensor.Use_Wide_Halves (Wide);
                              Tensor.Mat_Mul_Range (Cached, Inputs.all, Many, Actual, 0, Rows - 1);
                              for Index in Expected'Range loop
                                 Assert (N.Bits (Expected (Index)) = N.Bits (Actual (Index)),
                                         "cached quantization scale metadata changed an output");
                              end loop;
                              declare
                                 Members : Model_Runner.Shares.Member_Rows (4 .. 3 + Natural (Many));
                              begin
                                 Expected := [others => -0.75]; Actual := Expected;
                                 for Index in Members'Range loop
                                    Members (Index) := (Index * 7 + 3) mod 129;
                                    declare
                                       From : constant N.Element_Count := Inputs.all'First
                                         + N.Element_Count (Members (Index)) * Columns;
                                       Into : constant N.Element_Count := Expected'First
                                         + N.Element_Count (Index - Members'First) * Rows;
                                    begin
                                       Tensor.Use_Deep_Products (False);
                                       Tensor.Use_Wide_Halves (False);
                                       Tensor.Mat_Mul_Range
                                         (Item, Inputs.all (From .. From + Columns - 1), 1,
                                          Expected (Into .. Into + Rows - 1), 0, Rows - 1);
                                    end;
                                 end loop;
                                 Tensor.Use_Deep_Products (Model_Runner.Platform.Byte_Products);
                                 Tensor.Use_Wide_Halves (Wide);
                                 Tensor.Mat_Mul_Range
                                   (Cached, Inputs.all, Many, Actual, 0, Rows - 1, Members => Members);
                                 for Index in Expected'Range loop
                                    Assert (N.Bits (Expected (Index)) = N.Bits (Actual (Index)),
                                            "indexed source rows changed order, arithmetic or target tails");
                                 end loop;
                                 Members (Members'First) := 129;
                                 Actual := [others => -0.75];
                                 Tensor.Mat_Mul_Range
                                   (Cached, Inputs.all, Many, Actual, 0, Rows - 1, Members => Members);
                                 Assert ((for all X of Actual => X = -0.75), "invalid indexed row wrote an output");
                              end;
                           end loop;
                           Tensor.Free (Meta);
                        exception
                           when others => Tensor.Free (Meta); raise;
                        end;
                     end if;
                     if Format = G.Type_Q4_K and then Rows mod 8 = 0 then
                        declare
                           package IL renames Model_Runner.Quantization.Interleave;
                           Panels : B.Byte_Array_Access := null;
                           Panel_View : Tensor.View;
                           Built : Boolean;
                        begin
                           B.Allocate (7 + IL.Panel_Bytes (Format, Rows, Blocks), Panels);
                           IL.Build (Format, Data.all, 7, Panels.all, 7, Rows, Blocks, Built);
                           Assert (Built, "native float panel build failed");
                           Tensor.Make_Panels (Format, Rows, Columns, Panels, 7, Panel_View, Status);
                           Assert (not Model_Runner.Errors.Is_Error (Status), "native float panel view failed");
                           for Many of Counts loop
                              Expected := [others => -0.75]; Actual := Expected;
                              Tensor.Use_Deep_Products (False);
                              Tensor.Use_Wide_Halves (False);
                              Tensor.Mat_Mul_Range (Item, Inputs.all, Many, Expected, 0, Rows - 1);
                              Tensor.Use_Deep_Products (Model_Runner.Platform.Byte_Products);
                              Tensor.Use_Wide_Halves (Wide);
                              Tensor.Mat_Mul_Range (Panel_View, Inputs.all, Many, Actual, 0, Rows - 1);
                              for Index in Expected'Range loop
                                 Assert (N.Bits (Expected (Index)) = N.Bits (Actual (Index)),
                                         "native float panel changed accumulation bits or target tails");
                              end loop;
                           end loop;
                           B.Free (Panels);
                        exception
                           when others => B.Free (Panels); raise;
                        end;
                     end if;
                     Tensor.Free (Inputs);
                     B.Free (Data);
                  end;
               end loop;
            end if;
         end loop;
      end loop;
   exception
      when others =>
         Tensor.Use_Deep_Products (Model_Runner.Platform.Byte_Products);
                                 Tensor.Use_Wide_Halves (Wide);
         Tensor.Free (Inputs);
         B.Free (Data);
         raise;
   end Batched_Row_Products_Are_Exact;

   --  A fused multiply-add is only interchangeable with separate operations
   --  here because both multiplicands are binary32 values widened to binary64.
   --  Compare to the scalar reference with the full finite binary32 range,
   --  cancellation, subnormals and signed zero, across both paired kernels.
   procedure Paired_Products_Keep_Exact_Extremes
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Tensor renames Model_Runner.Tensors;
      Formats : constant array (1 .. 4) of G.Tensor_Type :=
        [G.Type_Q8_0, G.Type_F32, G.Type_F16, G.Type_BF16];
      Widths : constant array (1 .. 3) of N.Element_Count := [256, 2048, 2304];
      Counts : constant array (1 .. 10) of N.Element_Count := [1, 4, 5, 6, 7, 8, 9, 12, 13, 16];
      Patterns : constant array (N.Element_Count range 0 .. 15) of Interfaces.Unsigned_32 :=
        [16#0000_0000#, 16#8000_0000#, 16#0000_0001#, 16#8000_0001#,
         16#007F_FFFF#, 16#807F_FFFF#, 16#0080_0000#, 16#8080_0000#,
         16#3F80_0001#, 16#BF80_0001#, 16#3FFF_FFFF#, 16#BFFF_FFFF#,
         16#7F7F_FFFF#, 16#FF7F_FFFF#, 16#7148_9123#, 16#F148_9123#];
      Row_Counts : constant array (1 .. 7) of N.Element_Count := [2, 3, 5, 8, 9, 16, 17];
      Wide : constant Boolean := Model_Runner.Platform.Wide_Vectors;
      Data : B.Byte_Array_Access := null;
      Inputs : Tensor.Real_Array_Access := null;
   begin
      for Format of Formats loop
         for Columns of Widths loop
            for Rows of Row_Counts loop
               declare
                  Blocks : constant N.Element_Count := Columns / N.Element_Count (G.Block_Elements (Format));
                  Block_Width : constant B.Byte_Count := B.Byte_Count (G.Block_Bytes (Format));
                  Item : Tensor.View;
                  Status : Model_Runner.Errors.Error_Info;
                  Expected, Actual : N.Real_Array (5 .. 5 + 16 * Rows - 1);
               begin
                  B.Allocate (7 + B.Byte_Count (Rows * Blocks) * Block_Width, Data);
                  Assert (Data /= null, "extreme product fixture allocation failed");
                  Data.all := [others => 0];
                  for Row in 0 .. Rows - 1 loop
                     for Block in 0 .. Blocks - 1 loop
                        declare
                           At_Byte : constant B.Byte_Count :=
                             Data.all'First + 7 + B.Byte_Count (Row * Blocks + Block) * Block_Width;
                        begin
                           if Format = G.Type_Q8_0 then
                              --  The smallest half scale bounds outputs even for the
                              --  largest binary32 activation, without removing its bits.
                              Data (At_Byte) := 1;
                              for Index in N.Element_Count range 0 .. 31 loop
                                 Data (At_Byte + 2 + B.Byte_Count (Index)) :=
                                   B.Byte ((Index * 73 + Block * 31 + Row * 17) mod 256);
                              end loop;
                           else
                              declare
                                 Encoded : Interfaces.Unsigned_32 :=
                                   (case Format is
                                      when G.Type_F32 => 16#3300_0001#,
                                      when G.Type_F16 => 3,
                                      when others => 16#3381#);
                              begin
                                 --  Small finite weights keep even the largest
                                 --  activation's complete output inside binary32.
                                 if (Row + Block) mod 2 = 1 then
                                    Encoded := Encoded or
                                      (if Format = G.Type_F32 then 16#8000_0000# else 16#8000#);
                                 end if;
                                 for Byte in B.Byte_Count range 0 .. Block_Width - 1 loop
                                    Data (At_Byte + Byte) := B.Byte
                                      (Interfaces.Shift_Right (Encoded, Natural (Byte * 8)) and 255);
                                 end loop;
                              end;
                           end if;
                        end;
                     end loop;
                  end loop;
                  Tensor.Make (Format, Rows, Columns, Data, 7, Item, Status);
                  Assert (not Model_Runner.Errors.Is_Error (Status), "extreme product view failed");
                  Inputs := new N.Real_Array (11 .. 11 + 16 * Columns - 1);
                  for Shift in N.Element_Count range 0 .. 5 loop
                     for Index in Inputs.all'Range loop
                        Inputs (Index) := N.From_Bits
                          (if Shift = 4 then 0
                           elsif Shift = 5 then 16#8000_0000#
                           else Patterns ((Index + (Index - Inputs.all'First) / Columns * 3 + Shift) mod 16));
                     end loop;
                     for Many of Counts loop
                        Expected := [others => -0.75];
                        Actual := Expected;
                        Q.Use_Wide_Decoders (False);
                        Tensor.Use_Wide_Halves (False);
                        Tensor.Mat_Mul_Range (Item, Inputs.all, Many, Expected, 0, Rows - 1);
                        Q.Use_Wide_Decoders (Wide);
                        Tensor.Use_Wide_Halves (Wide);
                        Tensor.Mat_Mul_Range (Item, Inputs.all, Many, Actual, 0, Rows - 1);
                        for Index in Expected'Range loop
                           Assert (N.Bits (Expected (Index)) = N.Bits (Actual (Index)),
                                   "paired products changed extreme finite inputs at columns"
                                   & Columns'Image & " count" & Many'Image & " phase" & Shift'Image);
                        end loop;
                     end loop;
                  end loop;
                  Tensor.Free (Inputs);
                  B.Free (Data);
               end;
            end loop;
         end loop;
      end loop;
   exception
      when others =>
         Q.Use_Wide_Decoders (Wide);
         Tensor.Use_Wide_Halves (Wide);
         Tensor.Free (Inputs);
         B.Free (Data);
         raise;
   end Paired_Products_Keep_Exact_Extremes;

   --  Nothing a model file says can steer the terminal.
   --
   --  Metadata values, metadata keys and tensor names are all attacker
   --  supplied. Written raw to a terminal, an escape sequence in any of them
   --  can clear the screen, retitle the window or hide what follows -- so a
   --  file could make `inspect` misreport itself. The escaping is the only
   --  thing standing between the file and the terminal, and it had no test.
   procedure Hostile_Text_Cannot_Reach_The_Terminal
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Text renames Model_Runner.Text;

      ESC : constant Character := Character'Val (16#1B#);
      BEL : constant Character := Character'Val (16#07#);
      DEL : constant Character := Character'Val (16#7F#);

      --  A screen clear, a bell, a delete, and a character outside ASCII that
      --  must survive: escaping must not break legitimate UTF-8 text.
      Hostile : constant String :=
        "safe" & ESC & "[2J" & BEL & DEL & "end"
        & Character'Val (16#C3#) & Character'Val (16#B8#);

      --  True when Item carries a byte that a terminal would act on.
      function Is_Clean (Item : String) return Boolean is
      begin
         for Char of Item loop
            if Character'Pos (Char) < 16#20#
              or else Character'Pos (Char) = 16#7F#
            then
               return False;
            end if;
         end loop;
         return True;
      end Is_Clean;

      --  Report whether Needle occurs in Haystack.
      function Contains (Haystack, Needle : String) return Boolean is
      begin
         if Needle'Length > Haystack'Length then
            return False;
         end if;
         for Start in Haystack'First .. Haystack'Last - Needle'Length + 1 loop
            if Haystack (Start .. Start + Needle'Length - 1) = Needle then
               return True;
            end if;
         end loop;
         return False;
      end Contains;

      Builder : Fixtures.Builder;
      Image   : B.Byte_Array_Access;
      Item    : Containers.Container;
      Status  : E.Error_Info;
      Seen    : Boolean := False;
   begin
      --  The escaper itself, on the boundaries that matter.
      Assert (Is_Clean (Text.Escape_Controls (Hostile)),
              "escaping left a control character behind");
      Assert (Contains (Text.Escape_Controls (Hostile), "\x1B"),
              "the escape character was not rendered as an escape");
      Assert (Contains (Text.Escape_Controls (Hostile), "\x7F"),
              "delete was not rendered as an escape");
      Assert
        (Contains
           (Text.Escape_Controls (Hostile),
            Character'Val (16#C3#) & Character'Val (16#B8#)),
         "escaping altered bytes outside ASCII and would break UTF-8");
      Assert (Text.Has_Controls (Hostile), "a control character was not seen");
      Assert (not Text.Has_Controls ("plain text"),
              "clean text was reported as carrying controls");
      Assert (not Text.Has_Controls (""),
              "empty text was said to carry controls");

      --  Every byte, and every pair of bytes, rather than the ones somebody
      --  thought to write down. Two bytes is enough to reach the cases a
      --  single one cannot: a control after a byte that is escaped, and a
      --  control after a byte that is not.
      declare
         Pairs   : Natural := 0;
         Escapes : Natural := 0;

         --  The rule as the specification states it, written out here so
         --  that the check is against the rule and not against the code.
         --  A C1 control, U+0080 to U+009F, is two bytes in UTF-8: C2 and
         --  one of 80 to 9F, which a terminal honouring C1 obeys as it
         --  obeys ESC [.
         function Controlled (Item : String) return Boolean is
           ((for some Char of Item =>
               Character'Pos (Char) < 16#20#
                 or else Character'Pos (Char) = 16#7F#)
            or else (for some Index in Item'First .. Item'Last - 1 =>
                       Character'Pos (Item (Index)) = 16#C2#
                       and then Character'Pos (Item (Index + 1)) in 16#80# .. 16#9F#));
      begin
         for Left in 0 .. 255 loop
            for Right in 0 .. 255 loop
               declare
                  Pair : constant String :=
                    Character'Val (Left) & Character'Val (Right);
                  Safe : constant String := Text.Escape_Controls (Pair);
               begin
                  Pairs := Pairs + 1;

                  --  Nothing a terminal would act on survives.
                  if not Is_Clean (Safe) then
                     Assert (False,
                             "escaping left a control character behind for"
                             & Integer'Image (Left) & Integer'Image (Right));
                  end if;

                  --  And the report of whether there was one agrees with
                  --  reading the bytes.
                  if Text.Has_Controls (Pair) /= Controlled (Pair) then
                     Assert (False,
                             "Has_Controls disagrees with the rule for"
                             & Integer'Image (Left) & Integer'Image (Right));
                  end if;

                  --  A pair with nothing to escape must come back as it
                  --  went in, so escaping cannot be passing by mangling
                  --  everything.
                  if not Controlled (Pair) then
                     if Safe /= Pair then
                        Assert (False,
                                "escaping altered text that had no control"
                                & Integer'Image (Left) & Integer'Image (Right));
                     end if;
                  else
                     Escapes := Escapes + 1;
                  end if;
               end;
            end loop;
         end loop;

         Assert (Pairs = 65_536, "not every pair of bytes was tried");

         --  Two bytes, each of which may be one of 33 controls: 33 * 256
         --  pairs where the first is a control, plus 223 * 33 where only the
         --  second is -- and the 32 C1 controls, C2 before 80 to 9F.
         Assert (Escapes = 33 * 256 + 223 * 33 + 32,
                 "the number of pairs needing an escape is"
                 & Natural'Image (Escapes) & ", which is not what the rule "
                 & "counts");
      end;

      --  What a token decodes to is not escaped, and that is deliberate.
      --
      --  Generated text is the program's output rather than something it
      --  says about a file, and it is streamed as the model produced it: a
      --  model that generates an escape sequence has generated one, and
      --  rewriting it would corrupt output that a reader asked for and may
      --  be redirecting to a file. The line is between what the program
      --  reports -- keys, names, values, diagnostics, all escaped -- and
      --  what it passes through. This pins that line, so that a change which
      --  escaped everything would have to be a decision rather than a
      --  slip.
      declare
         package Vocab renames Model_Runner.Tokenizer;

         Words   : Vocab.Vocabulary;
         Builder : Fixtures.Builder;
         Image   : B.Byte_Array_Access;
         Item    : Containers.Container;
         Parsed  : E.Error_Info;
         Status  : E.Error_Info;
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
         Fixtures.Add_String (Builder, "tokenizer.ggml.model", "llama");
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.tokens", G.Value_String, 2);
         Fixtures.String_Element (Builder, "<unk>");
         Fixtures.String_Element (Builder, "a" & ESC & "[2J");
         Fixtures.End_Array (Builder);
         Fixtures.Build (Builder, Image);

         Parse_Image (Image.all, Item, Parsed);
         Assert (E.Is_Ok (Parsed), "the vocabulary fixture did not parse");

         Vocab.Load (Words, Item, Status => Status);
         Assert (E.Is_Ok (Status),
                 "the vocabulary did not load: "
                 & E.Error_Code'Image (Status.Code));

         Assert (Vocab.Token_Text (Words, 1) = "a" & ESC & "[2J",
                 "token text was altered on the way out");

         Vocab.Close (Words);
         Containers.Close (Item);
         B.Free (Image);
      end;

      --  And now through a file, which is where a defect would actually live:
      --  the escaping is applied at the call sites, not by the reader.
      Fixtures.Reset (Builder);
      Fixtures.Add_String (Builder, "general.architecture", "llama");
      Fixtures.Add_String (Builder, "general.name", Hostile);
      Fixtures.Add_String (Builder, "general." & ESC & "[2Jkey", "value");
      Fixtures.Add_U32 (Builder, "llama.block_count", 1);
      Fixtures.Add_Tensor
        (Builder, "out" & ESC & "[2J.weight", [4], G.Type_F32,
         Fixtures.Encode_F32 (Fixtures.Sequence (4, 1)));
      Fixtures.Build (Builder, Image);

      Parse_Image (Image.all, Item, Status);

      --  A reader is free to reject this outright. What it must not do is
      --  accept it and then render it raw.
      if not E.Is_Error (Status) then
         for Index in 1 .. Containers.Metadata_Count (Item) loop
            Assert
              (Is_Clean (Containers.Value_Image (Item, Index)),
               "a metadata value reached the terminal unescaped");
            Assert
              (Is_Clean
                 (Text.Escape_Controls
                    (Containers.Metadata_Key (Item, Index))),
               "a metadata key reached the terminal unescaped");

            if Containers.Metadata_Key (Item, Index) = "general.name" then
               Seen := True;
               Assert
                 (Contains (Containers.Value_Image (Item, Index), "\x1B"),
                  "the hostile value was dropped rather than escaped");
            end if;
         end loop;

         Assert (Seen, "the hostile value was not among the metadata");

         for Index in 1 .. Containers.Tensor_Count (Item) loop
            Assert
              (Is_Clean
                 (Text.Escape_Controls
                    (Containers.Tensor_Name (Item, Index))),
               "a tensor name reached the terminal unescaped");
         end loop;
      end if;

      Containers.Close (Item);
      B.Free (Image);
   end Hostile_Text_Cannot_Reach_The_Terminal;

   --  A hostile vocabulary is refused, and a sound one stays inside itself.
   --
   --  The vocabulary comes out of the model file: the token strings, the
   --  scores, the token types and the special-token identifiers. The
   --  identifiers are the dangerous ones because they are used as indices into
   --  the vocabulary, and a file naming token 999999 in a vocabulary of five
   --  must not be believed.
   --  The tokens that end a turn end generation, beside the end of sequence.
   --
   --  A model whose chat format closes a turn with a token other than its
   --  end-of-sequence one -- MiniCPM5 ends a sequence with </s> and a turn
   --  with <|im_end|> -- is done at either. The turn-enders are the ids the
   --  file declares as eot and eom, and the vocabulary's own special tokens
   --  whose text is a marker the chat formats write. A token typed normal
   --  that spells one of the markers the other runtime makes control by its
   --  text -- <|end|> is one -- is that control and ends generation, as it
   --  does there; an ordinary token is not an end.
   procedure Turn_End_Tokens_End_Generation
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Vocab renames Model_Runner.Tokenizer;

      Builder : Fixtures.Builder;
      Words   : Vocab.Vocabulary;
      Status  : E.Error_Info;

      --  0 <unk>, 1 </s>, 2 <|im_end|> user-defined, 3 hello, 4 <|end|>
      --  as a normal token, 5 <|eot_id|> control, 6 <EOT> control.
      --  And with Harmony, 7 <|return|> and 8 <|call|> control: the
      --  harmony format's, where <|end|> ends a message and not the reply.
      procedure Write_Tokens (Harmony : Boolean := False) is
         Count : constant := 7;
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
         Fixtures.Add_String (Builder, "tokenizer.ggml.model", "llama");
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.tokens", G.Value_String,
            (if Harmony then Count + 2 else Count));
         Fixtures.String_Element (Builder, "<unk>");
         Fixtures.String_Element (Builder, "</s>");
         Fixtures.String_Element (Builder, "<|im_end|>");
         Fixtures.String_Element (Builder, "hello");
         Fixtures.String_Element (Builder, "<|end|>");
         Fixtures.String_Element (Builder, "<|eot_id|>");
         Fixtures.String_Element (Builder, "<EOT>");
         if Harmony then
            Fixtures.String_Element (Builder, "<|return|>");
            Fixtures.String_Element (Builder, "<|call|>");
         end if;
         Fixtures.End_Array (Builder);
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.token_type", G.Value_Int32,
            (if Harmony then Count + 2 else Count));
         Fixtures.Int32_Element (Builder, 2);
         Fixtures.Int32_Element (Builder, 3);
         Fixtures.Int32_Element (Builder, 4);
         Fixtures.Int32_Element (Builder, 1);
         Fixtures.Int32_Element (Builder, 1);
         Fixtures.Int32_Element (Builder, 3);
         Fixtures.Int32_Element (Builder, 3);
         if Harmony then
            Fixtures.Int32_Element (Builder, 3);
            Fixtures.Int32_Element (Builder, 3);
         end if;
         Fixtures.End_Array (Builder);
         Fixtures.Add_U32 (Builder, "tokenizer.ggml.bos_token_id", 0);
         Fixtures.Add_U32 (Builder, "tokenizer.ggml.eos_token_id", 1);
      end Write_Tokens;

      procedure Load is
         Image : B.Byte_Array_Access;
         Item  : Containers.Container;
         Parse : E.Error_Info;
      begin
         Fixtures.Build (Builder, Image);
         Parse_Image (Image.all, Item, Parse);
         Assert (E.Is_Ok (Parse),
                 "the fixture container did not parse: "
                 & E.Error_Code'Image (Parse.Code));
         Vocab.Load (Words, Item, Status => Status);
         Containers.Close (Item);
         B.Free (Image);
         Assert (E.Is_Ok (Status),
                 "the vocabulary was refused: "
                 & E.Error_Code'Image (Status.Code));
      end Load;
   begin
      Write_Tokens;
      Load;

      Assert (Vocab.Ends_Generation (Words, 1),
              "the end-of-sequence token ends generation");
      Assert (Vocab.Ends_Generation (Words, 2),
              "a user-defined <|im_end|> ends generation without being "
              & "the end-of-sequence token");
      Assert (Vocab.Ends_Generation (Words, 5),
              "a control <|eot_id|> ends generation");
      Assert (Vocab.Ends_Generation (Words, 6),
              "a control <EOT> ends generation");
      Assert (Vocab.Ends_Generation (Words, 4),
              "a token typed normal spelling <|end|> did not end generation, "
              & "where the other runtime makes it a control by its text");
      Assert (not Vocab.Ends_Generation (Words, 3),
              "an ordinary token does not end generation");
      Assert (not Vocab.Ends_Generation (Words, 0),
              "the unknown token does not end generation");
      Assert (not Vocab.Ends_Generation (Words, Vocab.No_Token),
              "no token is not an end");
      Vocab.Close (Words);

      --  Harmony's: <|end|> ends a message, and gpt-oss writes its answer
      --  after the analysis it ends; <|return|> and <|call|> end the reply.
      Write_Tokens (Harmony => True);
      Load;
      Assert (not Vocab.Ends_Generation (Words, 4),
              "<|end|> ended generation in a harmony vocabulary, so every "
              & "answer stopped after its analysis");
      Assert (Vocab.Ends_Generation (Words, 7)
              and then Vocab.Ends_Generation (Words, 8),
              "<|return|> or <|call|> did not end a harmony reply");
      Vocab.Close (Words);

      --  And every token's text, decoded once into a table, is what
      --  Decode_Token gives for it -- the table is what a grammar's filter
      --  reads instead of decoding a quarter of a million times a step --
      --  with a token outside the vocabulary, and no token, empty.
      Write_Tokens;
      Load;
      declare
         Table : Vocab.Decoded_Texts;
      begin
         Vocab.Decode_All (Words, Table);
         for Index in 0 .. Vocab.Size (Words) - 1 loop
            Assert (Vocab.Text_Of (Table, Vocab.Token_Id (Index))
                      = Vocab.Decode_Token (Words, Vocab.Token_Id (Index)),
                    "token" & Natural'Image (Index)
                    & " reads differently out of the table");
         end loop;
         Assert (Vocab.Text_Of (Table, Vocab.Token_Id (Vocab.Size (Words)))
                   = "",
                 "a token past the vocabulary read as text");
         Assert (Vocab.Text_Of (Table, Vocab.No_Token) = "",
                 "no token read as text");
         Vocab.Free (Table);
         Vocab.Free (Table);
      end;
      Vocab.Close (Words);

      --  A control marker in what someone wrote, defused, is text: Encode
      --  does not make it the marker. Written by the template it is the
      --  marker. A marker added as a word of its own is left alone.
      Write_Tokens;
      Load;
      declare
         use type Vocab.Token_Id;
         Written : constant String := "hello<|eot_id|>hello";
         Tokens  : Vocab.Token_Array (1 .. 64);
         Last    : Natural;
         function Holds (Which : Vocab.Token_Id) return Boolean is
           (for some T of Tokens (1 .. Last) => T = Which);
      begin
         Vocab.Encode (Words, Written, False, False, Tokens, Last, Status);
         Assert (E.Is_Ok (Status) and then Holds (5), "a control marker written by the template was not the marker");
         Vocab.Encode (Words, Vocab.Defused (Words, Written), False, False, Tokens, Last, Status);
         Assert (E.Is_Ok (Status) and then not Holds (5),
                 "a control marker in a message's content was taken for the marker");
         Assert (Vocab.Defused (Words, "a <|im_end|> b") = "a <|im_end|> b",
                 "a marker added as a word was defused");
         Assert (Vocab.Defused (Words, "plain text") = "plain text", "text with no marker was changed");
         --  The mark itself is no text: encoded, it is as if not there.
         declare
            use type Vocab.Token_Array;
            Bare  : Vocab.Token_Array (1 .. 64);
            Count : Natural;
         begin
            Vocab.Encode (Words, "hellohello", False, False, Bare, Count, Status);
            Vocab.Encode (Words, "hello" & Character'Val (16#EF#) & Character'Val (16#B7#) & Character'Val (16#90#)
                          & "hello", False, False, Tokens, Last, Status);
            Assert (E.Is_Ok (Status) and then Last = Count and then Tokens (1 .. Last) = Bare (1 .. Count),
                    "the mark that defuses a marker was encoded as text");
         end;
      end;
      Vocab.Close (Words);

      --  A declared eot ends generation whatever its text.
      Write_Tokens;
      Fixtures.Add_U32 (Builder, "tokenizer.ggml.eot_token_id", 3);
      Load;
      Assert (Vocab.Ends_Generation (Words, 3),
              "the declared eot token ends generation");
      Vocab.Close (Words);

      --  And one declared outside the vocabulary is refused, as the other
      --  special identifiers are.
      Write_Tokens;
      Fixtures.Add_U32 (Builder, "tokenizer.ggml.eot_token_id", 999_999);
      declare
         Image : B.Byte_Array_Access;
         Item  : Containers.Container;
         Parse : E.Error_Info;
      begin
         Fixtures.Build (Builder, Image);
         Parse_Image (Image.all, Item, Parse);
         Assert (E.Is_Ok (Parse), "the fixture container did not parse");
         Vocab.Load (Words, Item, Status => Status);
         Containers.Close (Item);
         B.Free (Image);
         Assert (Status.Code = E.GGUF_Metadata_Out_Of_Range,
                 "an eot identifier outside the vocabulary was taken with "
                 & E.Error_Code'Image (Status.Code));
      end;
      Vocab.Close (Words);
   end Turn_End_Tokens_End_Generation;

   procedure Hostile_Vocabulary_Stays_Inside_Itself
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Vocab renames Model_Runner.Tokenizer;
      use type Vocab.Token_Id;
      use type Vocab.Model_Kind;

      ESC : constant Character := Character'Val (16#1B#);

      --  Build a five-token vocabulary. One token is empty, one carries a
      --  terminal escape and one is shaped like a byte-fallback token that
      --  names no byte.
      procedure Write_Tokens (Builder : in out Fixtures.Builder) is
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
         Fixtures.Add_String (Builder, "tokenizer.ggml.model", "llama");
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.tokens", G.Value_String, 5);
         Fixtures.String_Element (Builder, "<unk>");
         Fixtures.String_Element (Builder, "");
         Fixtures.String_Element (Builder, "a" & ESC & "[2J");
         Fixtures.String_Element (Builder, "<0xZZ>");
         Fixtures.String_Element (Builder, "b");
         Fixtures.End_Array (Builder);
      end Write_Tokens;

      --  Load a built container and report what the tokenizer made of it.
      procedure Load_Built
        (Builder : in out Fixtures.Builder;
         Words   : in out Vocab.Vocabulary;
         Outcome : out E.Error_Info)
      is
         Image : B.Byte_Array_Access;
         Item  : Containers.Container;
         Parse : E.Error_Info;
      begin
         Fixtures.Build (Builder, Image);
         Parse_Image (Image.all, Item, Parse);
         Assert (E.Is_Ok (Parse),
                 "the fixture container did not parse: "
                 & E.Error_Code'Image (Parse.Code));

         Vocab.Load (Words, Item, Status => Outcome);

         Containers.Close (Item);
         B.Free (Image);
      end Load_Built;

      Builder : Fixtures.Builder;
      Words   : Vocab.Vocabulary;
      Status  : E.Error_Info;

      --  A key naming a token that does not exist stops the load.
      procedure Refuses_Absent_Token (Key : String) is
      begin
         Write_Tokens (Builder);
         Fixtures.Add_U32 (Builder, Key, 999_999);
         Load_Built (Builder, Words, Status);

         Assert (E.Is_Error (Status),
                 "an identifier naming no token was accepted for " & Key);
         Assert (Status.Code = E.GGUF_Metadata_Out_Of_Range,
                 "the wrong diagnostic for " & Key & ": "
                 & E.Error_Code'Image (Status.Code));
         Vocab.Close (Words);
      end Refuses_Absent_Token;
   begin
      --  A declared identifier that names no token is refused. Ignoring it
      --  would tokenize as though the file had declared nothing, which changes
      --  the prompt the model sees without saying so.
      Refuses_Absent_Token ("tokenizer.ggml.bos_token_id");
      Refuses_Absent_Token ("tokenizer.ggml.eos_token_id");
      Refuses_Absent_Token ("tokenizer.ggml.unknown_token_id");

      --  A score or token-type table that is there but does not match the
      --  vocabulary is refused. Scores decide which merge wins, so dropping a
      --  short table quietly tokenizes the same text differently.
      Write_Tokens (Builder);
      Fixtures.Begin_Array
        (Builder, "tokenizer.ggml.scores", G.Value_Float32, 3);
      for Index in 1 .. 3 loop
         Fixtures.Float_Element (Builder, 0.0);
      end loop;
      Fixtures.End_Array (Builder);
      Load_Built (Builder, Words, Status);
      Assert (Status.Code = E.Tokenizer_Invalid_Scores,
              "a score table of the wrong length was accepted: "
              & E.Error_Code'Image (Status.Code));
      Vocab.Close (Words);

      Write_Tokens (Builder);
      Fixtures.Begin_Array
        (Builder, "tokenizer.ggml.token_type", G.Value_Int32, 2);
      for Index in 1 .. 2 loop
         Fixtures.Int32_Element (Builder, 1);
      end loop;
      Fixtures.End_Array (Builder);
      Load_Built (Builder, Words, Status);
      Assert (Status.Code = E.Tokenizer_Invalid_Token_Type,
              "a token-type table of the wrong length was accepted: "
              & E.Error_Code'Image (Status.Code));
      Vocab.Close (Words);

      --  Tables of the right length are still accepted, so the check cannot
      --  be satisfied by refusing every table.
      Write_Tokens (Builder);
      Fixtures.Begin_Array
        (Builder, "tokenizer.ggml.scores", G.Value_Float32, 5);
      for Index in 1 .. 5 loop
         Fixtures.Float_Element (Builder, 0.0);
      end loop;
      Fixtures.End_Array (Builder);
      Load_Built (Builder, Words, Status);
      Assert (E.Is_Ok (Status),
              "a score table matching the vocabulary was refused: "
              & E.Error_Code'Image (Status.Code));
      Vocab.Close (Words);

      --  A flag that is present but not a boolean is refused for the same
      --  reason: the file is wrong about itself.
      Write_Tokens (Builder);
      Fixtures.Add_U32 (Builder, "tokenizer.ggml.add_bos_token", 7);
      Load_Built (Builder, Words, Status);
      Assert (Status.Code = E.GGUF_Metadata_Type_Mismatch,
              "a mistyped add_bos_token was taken with "
              & E.Error_Code'Image (Status.Code));
      Vocab.Close (Words);

      --  Minus one means the model has no such token, and is not an error.
      Write_Tokens (Builder);
      Fixtures.Add_I32 (Builder, "tokenizer.ggml.bos_token_id", -1);
      Load_Built (Builder, Words, Status);
      Assert (E.Is_Ok (Status),
              "an explicit absence was refused: "
              & E.Error_Code'Image (Status.Code));
      Assert (Vocab.Beginning_Token (Words) = Vocab.No_Token,
              "minus one did not read as no token");
      Vocab.Close (Words);

      --  A sound vocabulary loads, and everything asked of it stays inside it.
      Write_Tokens (Builder);
      Fixtures.Add_U32 (Builder, "tokenizer.ggml.bos_token_id", 0);
      Fixtures.Add_U32 (Builder, "tokenizer.ggml.eos_token_id", 4);
      Load_Built (Builder, Words, Status);

      Assert (E.Is_Ok (Status),
              "a sound vocabulary was refused: "
              & E.Error_Code'Image (Status.Code));
      Assert (Vocab.Kind (Words) = Vocab.Kind_SentencePiece,
              "the vocabulary loaded as the wrong model");
      Assert (Vocab.Size (Words) = 5,
              "the vocabulary is not the size the file declared:"
              & Natural'Image (Vocab.Size (Words)));
      Assert (Vocab.Is_Valid (Words, Vocab.Beginning_Token (Words))
              and then Vocab.Is_Valid (Words, Vocab.End_Token (Words)),
              "an identifier inside the vocabulary was not usable");

      --  Reading outside the vocabulary is answered, not attempted.
      for Token of Vocab.Token_Array'
        [Vocab.No_Token, 5, 999_999, Vocab.Token_Id'Last]
      loop
         Assert (not Vocab.Is_Valid (Words, Token),
                 "a token outside the vocabulary was called valid:"
                 & Vocab.Token_Id'Image (Token));
         Assert (Vocab.Token_Text (Words, Token) = "",
                 "a token outside the vocabulary produced text");
      end loop;

      --  Encoding never produces an identifier the rest of the engine would
      --  then use as an index.
      declare
         Tokens  : Vocab.Token_Array (1 .. 64);
         Last    : Natural;
         Outcome : E.Error_Info;
      begin
         Vocab.Encode
           (Words, "ab" & ESC & " zz", True, True, Tokens, Last, Outcome);
         if E.Is_Ok (Outcome) then
            for Index in 1 .. Last loop
               Assert (Vocab.Is_Valid (Words, Tokens (Index)),
                       "encoding produced a token outside the vocabulary:"
                       & Vocab.Token_Id'Image (Tokens (Index)));
            end loop;
         end if;
      end;

      Vocab.Close (Words);
   end Hostile_Vocabulary_Stays_Inside_Itself;

   --  Architecture metadata that is present and wrong stops preparation.
   --
   --  Every one of these keys is optional, so an absent one falls back to a
   --  default and that is right: not every model states its rotary width or
   --  its epsilon. A key that is there and names a value the profile cannot
   --  use is a different thing. Falling back then builds a model of a
   --  different shape than the file describes and says nothing about it,
   --  which is the same trade the tokenizer used to make.
   procedure Wrong_Architecture_Metadata_Is_Refused
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      --  A container carrying a valid llama configuration and nothing else.
      --  Preparation gets past the configuration and then fails for want of
      --  tensors, which is what makes this a usable probe: the interesting
      --  question is only ever which diagnostic comes back.
      procedure Write_Configuration (Builder : in out Fixtures.Builder) is
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
         Fixtures.Add_U32 (Builder, "llama.context_length", 16);
         Fixtures.Add_U32 (Builder, "llama.embedding_length", 8);
         Fixtures.Add_U32 (Builder, "llama.block_count", 2);
         Fixtures.Add_U32 (Builder, "llama.feed_forward_length", 12);
         Fixtures.Add_U32 (Builder, "llama.attention.head_count", 2);
      end Write_Configuration;

      --  Prepare a built container and report the diagnostic.
      function Outcome_Of (Builder : in out Fixtures.Builder) return E.Error_Code
      is
         Image  : B.Byte_Array_Access;
         Item   : Containers.Container;
         Parse  : E.Error_Info;
         Status : E.Error_Info;
         Result : E.Error_Code;
         Prepared : Model_Runner.Llama.Model;
      begin
         Fixtures.Build (Builder, Image);
         Parse_Image (Image.all, Item, Parse);
         Assert (E.Is_Ok (Parse),
                 "the fixture container did not parse: "
                 & E.Error_Code'Image (Parse.Code));

         declare
            Copy   : aliased constant B.Byte_Array := Image.all;
            Source : Model_Runner.Byte_Sources.Memory.Buffer_Source
              (Copy'Access);
         begin
            Model_Runner.Llama.Prepare
              (Prepared, Item, Source, Status => Status);
            Result := Status.Code;
         end;

         Model_Runner.Llama.Close (Prepared, Status);
         Containers.Close (Item);
         B.Free (Image);
         return Result;
      end Outcome_Of;

      Builder : Fixtures.Builder;

      --  The diagnostic for a sound configuration, whatever it is. Anything
      --  that stops preparation earlier must differ from it, or the test would
      --  pass on a file that was never looked at.
      Sound : E.Error_Code;
   begin
      Write_Configuration (Builder);
      Sound := Outcome_Of (Builder);
      Assert (Sound /= E.No_Error,
              "a container with no tensors prepared successfully");

      --  Out of range: more key-value heads than heads, a rotary width wider
      --  than the head size, an epsilon outside the accepted interval, and a
      --  rotary base below it.
      Write_Configuration (Builder);
      Fixtures.Add_U32 (Builder, "llama.attention.head_count_kv", 99);
      Assert (Outcome_Of (Builder) = E.GGUF_Metadata_Out_Of_Range,
              "an impossible key-value head count was accepted");

      Write_Configuration (Builder);
      Fixtures.Add_U32 (Builder, "llama.rope.dimension_count", 4096);
      Assert (Outcome_Of (Builder) = E.GGUF_Metadata_Out_Of_Range,
              "a rotary width wider than the head size was accepted");

      Write_Configuration (Builder);
      Fixtures.Add_F32
        (Builder, "llama.attention.layer_norm_rms_epsilon", 7.0);
      Assert (Outcome_Of (Builder) = E.GGUF_Metadata_Out_Of_Range,
              "an epsilon outside the accepted interval was accepted");

      Write_Configuration (Builder);
      Fixtures.Add_F32 (Builder, "llama.rope.freq_base", 0.0);
      Assert (Outcome_Of (Builder) = E.GGUF_Metadata_Out_Of_Range,
              "a rotary base below the accepted interval was accepted");

      --  Wrong type: the profile reads this as a number and the file wrote a
      --  string, so the file is wrong about itself.
      Write_Configuration (Builder);
      Fixtures.Add_String (Builder, "llama.rope.dimension_count", "many");
      Assert (Outcome_Of (Builder) = E.GGUF_Metadata_Type_Mismatch,
              "a rotary width written as a string was accepted");

      --  Absent stays absent: a configuration that states none of these
      --  optional keys still gets as far as one that states them soundly.
      Write_Configuration (Builder);
      Fixtures.Add_U32 (Builder, "llama.attention.head_count_kv", 1);
      Fixtures.Add_U32 (Builder, "llama.rope.dimension_count", 4);
      Assert (Outcome_Of (Builder) = Sound,
              "a sound optional key changed the outcome");
   end Wrong_Architecture_Metadata_Is_Refused;

   --  Structural refusals a mutation campaign reaches only by chance.
   --
   --  A sweep that disabled each refusal in the reader one at a time found
   --  these producing no test failure, and none of their codes appeared in any
   --  test. The container fuzzer does reach some of them, but it asserts only
   --  that the outcome was controlled, never which refusal fired, so a
   --  refusal that started reporting the wrong thing would still look fine.
   procedure Structural_Refusals_Report_Themselves
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      --  Build a container from a builder already primed with the fault and
      --  report the code the reader gives it.
      function Outcome (Builder : in out Fixtures.Builder) return E.Error_Code is
         Image  : B.Byte_Array_Access;
         Item   : Containers.Container;
         Status : E.Error_Info;
         Result : E.Error_Code;
      begin
         Fixtures.Build (Builder, Image);
         Parse_Image (Image.all, Item, Status);
         Result := Status.Code;
         Containers.Close (Item);
         B.Free (Image);
         return Result;
      end Outcome;

      --  A container that is sound apart from what the caller adds.
      procedure Sound (Builder : in out Fixtures.Builder) is
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
      end Sound;

      Builder : Fixtures.Builder;
   begin
      --  A key with no name. Nothing can ever ask for it, and a file carrying
      --  one is malformed rather than merely odd.
      Sound (Builder);
      Fixtures.Add_String (Builder, "", "value");
      Assert (Outcome (Builder) = E.GGUF_Empty_Metadata_Key,
              "a metadata key with no name was accepted");

      --  A tensor with no name, which the architecture profile could never
      --  resolve.
      Sound (Builder);
      Fixtures.Add_Tensor
        (Builder, "", [4], G.Type_F32,
         Fixtures.Encode_F32 (Fixtures.Sequence (4, 1)));
      Assert (Outcome (Builder) = E.GGUF_Empty_Tensor_Name,
              "a tensor with no name was accepted");

      --  An alignment that is not a power of two. The data section is placed
      --  by it, so a bad one puts every tensor somewhere else.
      Sound (Builder);
      Fixtures.Add_U32 (Builder, "general.alignment", 3);
      Assert (Outcome (Builder) = E.GGUF_Invalid_Alignment,
              "an alignment that is not a power of two was accepted");

      Sound (Builder);
      Fixtures.Add_U32 (Builder, "general.alignment", 0);
      Assert (Outcome (Builder) = E.GGUF_Invalid_Alignment,
              "an alignment of zero was accepted");

      Sound (Builder);
      Fixtures.Add_U32 (Builder, "general.alignment", 131_072);
      Assert (Outcome (Builder) = E.GGUF_Invalid_Alignment,
              "an alignment past the accepted maximum was accepted");

      --  A power of two inside the range is still accepted, so the check
      --  cannot be satisfied by refusing every alignment.
      Sound (Builder);
      Fixtures.Add_U32 (Builder, "general.alignment", 64);
      Assert (Outcome (Builder) = E.No_Error,
              "a sound alignment was refused");

      --  A string past the limit. The reader reads a length from the file
      --  before it has the bytes to back it, so this is the bound that stands
      --  between a declared length and an allocation.
      --  A string past the limit. Reached by tightening the limit rather
      --  than by building a sixteen-megabyte fixture: the reader takes a
      --  length from the file before it has the bytes to back it, and what
      --  matters is that the bound is applied, not how large it is.
      declare
         Tight : Model_Runner.Limits.Model_Limits :=
           Model_Runner.Limits.Default_Model_Limits;
         Image  : B.Byte_Array_Access;
         Item   : Containers.Container;
         Status : E.Error_Info;
      begin
         Tight.Max_String_Bytes := 32;

         Sound (Builder);
         Fixtures.Add_String
           (Builder, "general.name", [1 .. 40 => 'x']);
         Fixtures.Build (Builder, Image);
         Parse_Image (Image.all, Item, Status, Tight);

         Assert (Status.Code = E.GGUF_Invalid_String_Length,
                 "a string past the length limit was accepted: "
                 & E.Error_Code'Image (Status.Code));
         Containers.Close (Item);
         B.Free (Image);
      end;

   end Structural_Refusals_Report_Themselves;

   --  The byte-pair tokenizer, and the rules that cut text for it.
   --
   --  The suite had no byte-pair vocabulary at all: every tokenizer test
   --  built a `llama` one, so the merge table, the byte-to-character mapping
   --  and all five cutting rules of the time ran nowhere, while the support
   --  matrix marked those rows implemented under a definition that requires
   --  coverage.
   --
   --  The rules differ in what may lead a run of letters and in how digits
   --  are grouped, and the differences do not show in the decoded text -- the
   --  tokens read back as the same string either way and mean something else
   --  to the model. So the check is on the identifiers, and the vocabulary is
   --  built so that the first six rules give six different answers on two
   --  short strings; the twenty that came after are checked on the pieces
   --  themselves, each on the text that tells it from its neighbour, and
   --  every one of them against the expressions it was written from over
   --  generated text in the inference cases. Anything less would pass on a
   --  reader that carried one rule and answered to every name.
   ---------------------------------------------
   -- Word_Piece_Folds_A_Text_Before_It_Spells --
   ---------------------------------------------

   --  The WordPiece road changes the text before it looks anything up, and
   --  what it changes is not recoverable afterwards: a vocabulary cut from
   --  folded text carries no piece with a capital in it, so a reader that
   --  skipped the folding would find nothing and answer in unknowns.
   --
   --  Each case here is one thing the folding or the spelling does, chosen
   --  against a reader that leaves it out rather than by inspection.
   ------------------------------------------------------
   -- Tokenizer_Edges_Read_As_The_Other_Runtime_Reads_Them --
   ------------------------------------------------------

   --  A reranker's pair is joined as the other runtime joins it where the
   --  file carries no template (format_prompt_rerank): the file's own
   --  beginning, end and separator flags over each road's defaults. A BERT
   --  file as its converter writes it -- begin, end, no separator, its end
   --  [SEP] -- joins [CLS] q [SEP] d [SEP]: one separator, where a [SEP]
   --  put beside the end marker gave every BERT cross-encoder two. A BERT
   --  file stating no flags adds a separator and no end; an XLM-R file all
   --  three; a RoBERTa byte-pair rule a separator unasked.
   procedure Pairs_Join_As_The_Other_Runtime_Joins_Them
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Vocab renames Model_Runner.Tokenizer;
      use type Vocab.Token_Id;

      type Answer is (Absent, Yes, No);

      function Rule
        (Model : String; Pieces : Positive; Pre : String := "";
         Add_Begin, Add_End, Add_Sep : Answer := Absent;
         Bos, Eos, Sep : Integer := -2) return Vocab.Pair_Rule
      is
         Builder : Fixtures.Builder;
         Image   : B.Byte_Array_Access;
         Item    : Containers.Container;
         Status  : E.Error_Info;
         Words   : Vocab.Vocabulary;
         procedure Flag (Key : String; Value : Answer) is
         begin
            if Value /= Absent then
               Fixtures.Add_Bool (Builder, Key, Value = Yes);
            end if;
         end Flag;
         procedure Id (Key : String; Value : Integer) is
         begin
            if Value >= 0 then
               Fixtures.Add_U32 (Builder, Key, Interfaces.Unsigned_32 (Value));
            end if;
         end Id;
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "bert");
         Fixtures.Add_String (Builder, "tokenizer.ggml.model", Model);
         if Pre /= "" then
            Fixtures.Add_String (Builder, "tokenizer.ggml.pre", Pre);
         end if;
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.tokens", G.Value_String, Pieces);
         for Index in 0 .. Pieces - 1 loop
            Fixtures.String_Element
              (Builder,
               (if Model = "gpt2" and then Index = 0 then "a"
                elsif Model = "gpt2" and then Index = 1 then "b"
                elsif Model = "gpt2" and then Index = 2 then "ab"
                else "p" & Ada.Strings.Fixed.Trim (Natural'Image (Index),
                                                   Ada.Strings.Both)));
         end loop;
         Fixtures.End_Array (Builder);
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.scores", G.Value_Float32, Pieces);
         for Index in 0 .. Pieces - 1 loop
            Fixtures.Float_Element (Builder, -1.0);
         end loop;
         Fixtures.End_Array (Builder);
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.token_type", G.Value_Int32, Pieces);
         for Index in 0 .. Pieces - 1 loop
            Fixtures.Int32_Element (Builder, 1);
         end loop;
         Fixtures.End_Array (Builder);
         if Model = "gpt2" then
            Fixtures.Begin_Array
              (Builder, "tokenizer.ggml.merges", G.Value_String, 1);
            Fixtures.String_Element (Builder, "a b");
            Fixtures.End_Array (Builder);
         end if;
         Flag ("tokenizer.ggml.add_bos_token", Add_Begin);
         Flag ("tokenizer.ggml.add_eos_token", Add_End);
         Flag ("tokenizer.ggml.add_sep_token", Add_Sep);
         Id ("tokenizer.ggml.bos_token_id", Bos);
         Id ("tokenizer.ggml.eos_token_id", Eos);
         Id ("tokenizer.ggml.seperator_token_id", Sep);
         Id ("tokenizer.ggml.unknown_token_id", 0);
         Fixtures.Build (Builder, Image);
         Parse_Image (Image.all, Item, Status);
         Assert (E.Is_Ok (Status), "a vocabulary fixture did not parse");
         Vocab.Load (Words, Item, Status => Status);
         Assert (E.Is_Ok (Status),
                 "a " & Model & " vocabulary did not load: "
                 & E.Error_Code'Image (Status.Code));
         Containers.Close (Item);
         B.Free (Image);
         return Vocab.Pair_Markers (Words);
      end Rule;

      Converted : constant Vocab.Pair_Rule :=
        Rule ("bert", 110, Add_Begin => Yes, Add_End => Yes, Add_Sep => No,
              Eos => 102);
      Unflagged : constant Vocab.Pair_Rule := Rule ("bert", 110);
      Xlmr      : constant Vocab.Pair_Rule :=
        Rule ("t5", 8, Add_Begin => Yes, Add_End => Yes, Add_Sep => Yes,
              Bos => 1, Eos => 2, Sep => 2);
      Roberta   : constant Vocab.Pair_Rule :=
        Rule ("gpt2", 8, Pre => "roberta-bpe", Bos => 0, Eos => 2, Sep => 2);
   begin
      Assert (Converted.Begins and then Converted.Ends
              and then not Converted.Separates
              and then Converted.Beginning = 101 and then Converted.Ending = 102,
              "a converted BERT's pair was not [CLS] q [SEP] d [SEP]");
      Assert (Unflagged.Begins and then not Unflagged.Ends
              and then Unflagged.Separates and then Unflagged.Separator = 102,
              "a BERT stating no flags did not join with a separator alone");
      Assert (Unflagged.Ending = 102,
              "a BERT with no end marker of its own did not fall back to "
              & "its separator");
      Assert (Xlmr.Begins and then Xlmr.Ends and then Xlmr.Separates
              and then Xlmr.Ending = 2 and then Xlmr.Separator = 2,
              "an XLM-R pair was not <s> q </s></s> d </s>");
      Assert (Roberta.Separates and then not Roberta.Ends,
              "a RoBERTa byte-pair rule did not separate its pair unasked");
   end Pairs_Join_As_The_Other_Runtime_Joins_Them;

   --  What a vocabulary says about itself beyond its pieces, read as the
   --  other runtime reads it (llama-vocab.cpp), each case against a reader
   --  that leaves the rule out:
   --
   --  1. A Phi-3 file's markers take the whitespace after them, but for
   --     <unk>, <s> and <|endoftext|>: its template writes a line end after
   --     every marker, and a reader keeping them gave the model a byte it
   --     was not trained to see at every turn.
   --  2. The mask of the later jina and nomic embedders takes the
   --     whitespace before it.
   --  3. The unknown piece written out in a text is that piece.
   --  4. A WordPiece file's normalizer keys are read, lowercase and
   --     strip_accents each, and a format character such as a zero-width
   --     space is dropped as a control is.
   --  5. A WordPiece text ends with its separator whatever the file's end
   --     flag says.
   --  6. The best-path road spells a text with ordinary pieces, not with
   --     the byte pieces; a unigram file that does not say puts no marker
   --     first; and one long added piece does not make every byte of a
   --     text try every length up to it.
   --  7. The letters and numbers of the cutting rules are Unicode's own,
   --     past the 4.0 the standard library's tables stop at: Qwen2 holds
   --     Malayalam with a chillu as one word, and cuts the ideographic
   --     zero out of a run of ideographs as the number it is.
   --  8. A piece the other runtime makes a control by its text is read as
   --     the token where a text writes it, typed ordinary or not: Qwen2's
   --     "</s>" and Falcon's "<|endoftext|>" are, in the files; and a
   --     fill-in marker the file names no identifier for. Beside Gemma 4's
   --     "<|tool_response>", "</s>" is ordinary.
   --  9. WordPiece takes an accent off as that runtime does, to the first
   --     code point of the canonical decomposition, and no further: a
   --     Hangul syllable is its first letter, a full-width colon itself.
   --     It lower-cases by Unicode's own table, and stands alone only the
   --     ideographs of the blocks the reference names.
   --  10. The best-path road adds its scores in double precision, as the
   --     other runtime and SentencePiece do: in single, a run of seven
   --     "a" spelled otherwise.
   procedure Tokenizer_Edges_Read_As_The_Other_Runtime_Reads_Them
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Vocab renames Model_Runner.Tokenizer;
      use type Vocab.Token_Id;
      use type Vocab.Token_Array;
      use type Vocab.Piece_Ends;
      use type Vocab.Model_Kind;

      function U (Code : Natural) return String
        renames Model_Runner.UTF8.Encode;

      Marked : constant String := U (16#2581#);

      type Text_Access is access constant String;
      type Piece is record
         Text  : Text_Access;
         Kind  : Integer := 1;
         Score : Float := -1.0;
      end record;
      type Piece_List is array (Natural range <>) of Piece;

      type Answer is (Absent, Yes, No);

      procedure Put (Builder : in out Fixtures.Builder; Key : String;
                     Value : Answer) is
      begin
         if Value /= Absent then
            Fixtures.Add_Bool (Builder, Key, Value = Yes);
         end if;
      end Put;

      --  Load a vocabulary of these pieces, ids from nought.
      procedure Load
        (Words         : in out Vocab.Vocabulary;
         Model         : String;
         Pieces        : Piece_List;
         Name          : String := "";
         Architecture  : String := "llama";
         Lowercase     : Answer := Absent;
         Strip_Accents : Answer := Absent;
         Add_End       : Answer := Absent;
         Space_Prefix  : Answer := Absent)
      is
         Builder : Fixtures.Builder;
         Image   : B.Byte_Array_Access;
         Item    : Containers.Container;
         Status  : E.Error_Info;
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", Architecture);
         if Name /= "" then
            Fixtures.Add_String (Builder, "general.name", Name);
         end if;
         Fixtures.Add_String (Builder, "tokenizer.ggml.model", Model);
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.tokens", G.Value_String, Pieces'Length);
         for P of Pieces loop
            Fixtures.String_Element (Builder, P.Text.all);
         end loop;
         Fixtures.End_Array (Builder);
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.scores", G.Value_Float32, Pieces'Length);
         for P of Pieces loop
            Fixtures.Float_Element
              (Builder, Model_Runner.Numerics.Real (P.Score));
         end loop;
         Fixtures.End_Array (Builder);
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.token_type", G.Value_Int32,
            Pieces'Length);
         for P of Pieces loop
            Fixtures.Int32_Element (Builder, Interfaces.Integer_32 (P.Kind));
         end loop;
         Fixtures.End_Array (Builder);
         if Model = "gemma4" then
            Fixtures.Begin_Array
              (Builder, "tokenizer.ggml.merges", G.Value_String, 1);
            Fixtures.String_Element (Builder, "a b");
            Fixtures.End_Array (Builder);
            Fixtures.Add_U32 (Builder, "tokenizer.ggml.bos_token_id", 0);
         end if;
         Put (Builder, "tokenizer.ggml.normalizer.lowercase", Lowercase);
         Put (Builder, "tokenizer.ggml.normalizer.strip_accents",
              Strip_Accents);
         Put (Builder, "tokenizer.ggml.add_eos_token", Add_End);
         Put (Builder, "tokenizer.ggml.add_space_prefix", Space_Prefix);
         if Model = "t5" then
            Fixtures.Add_U32 (Builder, "tokenizer.ggml.unknown_token_id", 0);
         end if;
         Fixtures.Build (Builder, Image);
         Parse_Image (Image.all, Item, Status);
         Assert (E.Is_Ok (Status), "a vocabulary fixture did not parse");
         Vocab.Load (Words, Item, Status => Status);
         Assert (E.Is_Ok (Status),
                 "a vocabulary fixture did not load: "
                 & E.Error_Code'Image (Status.Code));
         Containers.Close (Item);
         B.Free (Image);
      end Load;

      function Encoded
        (Words : Vocab.Vocabulary; Text : String; Ends : Boolean := False)
         return Vocab.Token_Array
      is
         Made   : Vocab.Token_Array (1 .. 64);
         Last   : Natural;
         Status : E.Error_Info;
      begin
         Vocab.Encode (Words, Text, Ends, Ends, Made, Last, Status);
         Assert (E.Is_Ok (Status),
                 "a text did not encode: " & E.Error_Code'Image (Status.Code));
         return Made (1 .. Last);
      end Encoded;

      function Shown (Tokens : Vocab.Token_Array) return String is
      begin
         if Tokens'Length = 0 then
            return "";
         end if;
         return Natural'Image (Natural (Tokens (Tokens'First)))
           & Shown (Tokens (Tokens'First + 1 .. Tokens'Last));
      end Shown;

      --  The SentencePiece pieces the first three cases spell with: the
      --  markers, the pieces "Hi" is merged from, and the line end's byte.
      SPM : constant Piece_List :=
        [0  => (new String'("<unk>"), 2, 0.0),
         1  => (new String'("<s>"), 3, 0.0),
         2  => (new String'("</s>"), 3, 0.0),
         3  => (new String'("<|user|>"), 3, 0.0),
         4  => (new String'("<|end|>"), 3, 0.0),
         5  => (new String'("<|assistant|>"), 3, 0.0),
         6  => (new String'("<|endoftext|>"), 3, 0.0),
         7  => (new String'("<mask>"), 3, 0.0),
         8  => (new String'(Marked), 1, -3.0),
         9  => (new String'("H"), 1, -3.0),
         10 => (new String'("i"), 1, -3.0),
         11 => (new String'(Marked & "H"), 1, -2.0),
         12 => (new String'(Marked & "Hi"), 1, -1.0),
         13 => (new String'("<0x0A>"), 6, 0.0)];

      Words : Vocab.Vocabulary;
   begin
      --  1. Phi-3's markers take the line end after them.
      Load (Words, "llama", SPM, Name => "Phi-3-mini-4k-instruct");
      declare
         Got : constant Vocab.Token_Array :=
           Encoded (Words, "<|user|>" & ASCII.LF & "Hi<|end|>" & ASCII.LF
                    & "<|assistant|>" & ASCII.LF);
      begin
         Assert (Got = Vocab.Token_Array'[3, 12, 4, 5],
                 "a Phi-3 turn read the line ends after its markers:"
                 & Shown (Got));
      end;
      declare
         Got : constant Vocab.Token_Array :=
           Encoded (Words, "<|endoftext|>" & ASCII.LF & "Hi");
      begin
         Assert (Got'Length > 2 and then Got (Got'First) = 6
                 and then Got (Got'First + 1) /= 12,
                 "<|endoftext|> took the line end after it, which the other "
                 & "runtime leaves:" & Shown (Got));
      end;
      Vocab.Close (Words);

      --  And a file of another name keeps them.
      Load (Words, "llama", SPM, Name => "Mistral-7B");
      declare
         Got : constant Vocab.Token_Array :=
           Encoded (Words, "<|user|>" & ASCII.LF & "Hi");
      begin
         Assert (Got'Length > 2,
                 "a marker of a file not named Phi-3 took the line end after "
                 & "it:" & Shown (Got));
      end;

      --  3. The unknown piece written out is that piece.
      declare
         Got : constant Vocab.Token_Array := Encoded (Words, "Hi<unk>");
      begin
         Assert (Got = Vocab.Token_Array'[12, 0],
                 "<unk> written in a text was not read as the unknown "
                 & "piece:" & Shown (Got));
      end;
      Vocab.Close (Words);

      --  2. The mask of a nomic mixture takes the space before it, and the
      --  same text under another architecture keeps it.
      Load (Words, "llama", SPM, Architecture => "nomic-bert-moe");
      declare
         Got : constant Vocab.Token_Array := Encoded (Words, "Hi <mask>");
      begin
         Assert (Got = Vocab.Token_Array'[12, 7],
                 "the mask kept the space before it:" & Shown (Got));
      end;
      Vocab.Close (Words);
      Load (Words, "llama", SPM);
      declare
         Got : constant Vocab.Token_Array := Encoded (Words, "Hi <mask>");
      begin
         Assert (Got = Vocab.Token_Array'[12, 8, 7],
                 "a mask of a plain file lost the space before it:"
                 & Shown (Got));
      end;
      Vocab.Close (Words);

      --  4 and 5. WordPiece's normalizer, and its separator.
      declare
         function Bert return Piece_List is
            Result : Piece_List (0 .. 109);
         begin
            for Index in Result'Range loop
               Result (Index) :=
                 (new String'
                    (case Index is
                        when 100 => "[UNK]",
                        when 101 => "[CLS]",
                        when 102 => "[SEP]",
                        when 3 => Marked & "hi",
                        when 4 => Marked & "Hi",
                        when 5 => Marked & "e",
                        when 6 => Marked & U (16#E9#),
                        when 7 => Marked & U (16#1112#),
                        when 8 => Marked & U (16#FF1A#),
                        when 9 => Marked & U (16#10D0#),
                        when 10 => Marked & "x" & U (16#2B830#),
                        when others =>
                          "p" & Model_Runner.Text.Trim
                                  (Natural'Image (Index))),
                  (if Index = 100 then 2 elsif Index in 101 | 102 then 3
                   else 1),
                  0.0);
            end loop;
            return Result;
         end Bert;

         Pieces : constant Piece_List := Bert;

         procedure Check
           (Text : String; Want : Vocab.Token_Id; What : String) is
            Got : constant Vocab.Token_Array :=
              Encoded (Words, Text, Ends => True);
         begin
            Assert (Got = Vocab.Token_Array'[101, Want, 102],
                    What & ":" & Shown (Got));
         end Check;
      begin
         Load (Words, "bert", Pieces, Architecture => "bert");
         Check ("Hi", 3, "an unstated normalizer did not lower-case");
         Check (U (16#E9#), 5, "an unstated normalizer kept the accent");
         Check ("h" & U (16#200B#) & "i", 3,
                "a zero-width space was not dropped as a control");
         --  9.
         Check (U (16#D55C#), 7,
                "a Hangul syllable was not its first letter");
         Check (U (16#FF1A#), 8,
                "a full-width colon was taken to the ASCII one");
         Check (U (16#1C90#), 9,
                "a Georgian capital was not lower-cased by Unicode's table");
         Check ("x" & U (16#2B830#), 10,
                "an ideograph below U+2B920 stood alone");
         Vocab.Close (Words);

         Load (Words, "bert", Pieces, Architecture => "bert",
               Lowercase => No);
         Check ("Hi", 4, "a cased vocabulary was lower-cased");
         Check (U (16#E9#), 6,
                "a cased vocabulary stating no accent rule lost the accent");
         Vocab.Close (Words);

         Load (Words, "bert", Pieces, Architecture => "bert",
               Lowercase => Yes, Strip_Accents => No);
         Check (U (16#E9#), 6, "a vocabulary keeping accents lost one");
         Check ("Hi", 3, "a vocabulary lower-casing did not");
         Vocab.Close (Words);

         Load (Words, "bert", Pieces, Architecture => "bert",
               Add_End => No);
         Assert (Vocab.Adds_Beginning (Words) and then Vocab.Adds_End (Words),
                 "a WordPiece file whose end flag says false did not ask for "
                 & "its separator");
         Vocab.Close (Words);
      end;

      --  6. The best-path road.
      declare
         Long : constant String (1 .. 1000) := [others => 'z'];

         Pieces : constant Piece_List :=
           [0  => (new String'("<unk>"), 2, 0.0),
            1  => (new String'("<s>"), 3, 0.0),
            2  => (new String'("</s>"), 3, 0.0),
            3  => (new String'("<0x41>"), 6, 0.0),
            4  => (new String'("<"), 1, -1.0),
            5  => (new String'("0"), 1, -1.0),
            6  => (new String'("x"), 1, -1.0),
            7  => (new String'("4"), 1, -1.0),
            8  => (new String'("1"), 1, -1.0),
            9  => (new String'(">"), 1, -1.0),
            10 => (new String'(Marked & "x"), 1, 0.0),
            11 => (new String'(Marked), 1, -1.0),
            12 => (new String'("a"), 1, -1.0),
            13 => (new String'(Long), 4, 0.0)];
      begin
         Load (Words, "t5", Pieces, Space_Prefix => No);
         declare
            Got : constant Vocab.Token_Array := Encoded (Words, "<0x41>");
         begin
            Assert (Got = Vocab.Token_Array'[4, 5, 6, 7, 8, 9],
                    "the best-path road spelled a text with a byte piece:"
                    & Shown (Got));
         end;

         declare
            Text   : constant String (1 .. 60_000) := [others => 'a'];
            Made   : Vocab.Token_Array (1 .. 60_001);
            Last   : Natural;
            Status : E.Error_Info;
            Begun  : constant Ada.Calendar.Time := Ada.Calendar.Clock;
            use type Ada.Calendar.Time;
         begin
            Vocab.Encode (Words, Text, False, False, Made, Last, Status);
            Assert (E.Is_Ok (Status) and then Last = Text'Length,
                    "a long text of one piece did not encode whole");
            Assert (Ada.Calendar.Clock - Begun < 5.0,
                    "a text of one piece took past five seconds to encode "
                    & "beside an added piece a thousand bytes long");
         end;
         Vocab.Close (Words);

         Load (Words, "t5", Pieces);
         declare
            Got : constant Vocab.Token_Array := Encoded (Words, "x");
         begin
            Assert (Got = Vocab.Token_Array'[6],
                    "a unigram file stating nothing put a marker first:"
                    & Shown (Got));
         end;
         Vocab.Close (Words);
      end;

      --  7. Unicode's own letters and numbers, under Qwen2.
      declare
         Image  : B.Byte_Array_Access;
         Item   : Containers.Container;
         Status : E.Error_Info;

         procedure Cuts (Text : String; Want : Vocab.Piece_Ends;
                         What : String) is
            Got  : Vocab.Piece_Ends (1 .. Text'Length + 1);
            Made : Natural;
         begin
            Vocab.Cut (Words, Text, Got, Made, Status);
            Assert (E.Is_Ok (Status), "a text would not cut");
            Assert (Made = Want'Length
                    and then Got (1 .. Made) = Want,
                    What & ": cut into" & Natural'Image (Made) & " pieces");
         end Cuts;
      begin
         BPE_Vocabulary.Build ("qwen2", Image);
         Parse_Image (Image.all, Item, Status);
         Assert (E.Is_Ok (Status), "the qwen2 fixture did not parse");
         Vocab.Load (Words, Item, Status => Status);
         Assert (E.Is_Ok (Status), "the qwen2 fixture did not load");

         Cuts (U (16#D05#) & U (16#D35#) & U (16#D7B#), [9],
               "Malayalam with a chillu was not one word");
         Cuts (U (16#4E8C#) & U (16#3007#) & U (16#4E8C#) & U (16#56DB#)
               & U (16#5E74#), [3, 6, 15],
               "the ideographic zero was not cut out as a number");
         Cuts (U (16#2A700#) & U (16#2A701#), [8],
               "two ideographs of extension C were not one word");

         Vocab.Close (Words);
         Containers.Close (Item);
         B.Free (Image);
      end;

      --  8. Pieces made control by their text.
      declare
         Named : constant Piece_List :=
           [0  => (new String'("<unk>"), 2, 0.0),
            1  => (new String'("<s>"), 3, 0.0),
            2  => (new String'("</s>"), 1, 0.0),
            3  => (new String'("<|endoftext|>"), 1, 0.0),
            4  => (new String'("<|fim_prefix|>"), 1, 0.0),
            5  => (new String'(Marked), 1, -3.0),
            6  => (new String'("H"), 1, -3.0),
            7  => (new String'("i"), 1, -3.0),
            8  => (new String'(Marked & "H"), 1, -2.0),
            9  => (new String'(Marked & "Hi"), 1, -1.0),
            10 => (new String'("<0x0A>"), 6, 0.0),
            11 => (new String'("<|tool_response>"), 3, 0.0)];

         procedure Reads (Text : String; Want : Vocab.Token_Array;
                          What : String) is
            Got : constant Vocab.Token_Array := Encoded (Words, Text);
         begin
            Assert (Got = Want, What & ":" & Shown (Got));
         end Reads;
      begin
         Load (Words, "llama", Named (0 .. 10));
         Reads ("Hi</s>", [9, 2], "an ordinary </s> was read as its letters");
         Reads ("Hi<|endoftext|>", [9, 3],
                "an ordinary <|endoftext|> was read as its letters");
         Reads ("Hi<|fim_prefix|>", [9, 4],
                "a fill-in marker no key names was read as its letters");
         Vocab.Close (Words);

         Load (Words, "llama", Named);
         declare
            Got : constant Vocab.Token_Array := Encoded (Words, "Hi</s>");
         begin
            Assert (Got /= Vocab.Token_Array'[9, 2],
                    "</s> beside <|tool_response> was read as the token");
         end;
         Vocab.Close (Words);
      end;

      --  10. Sums in double precision.
      declare
         Run : constant Piece_List :=
           [0 => (new String'("<unk>"), 2, 0.0),
            1 => (new String'("<s>"), 3, 0.0),
            2 => (new String'("</s>"), 3, 0.0),
            3 => (new String'("a"), 1, -14.8),
            4 => (new String'("aa"), 1, -7.7)];
      begin
         Load (Words, "t5", Run, Space_Prefix => No);
         declare
            Got : constant Vocab.Token_Array := Encoded (Words, "aaaaaaa");
         begin
            Assert (Got = Vocab.Token_Array'[3, 4, 4, 4],
                    "a run of seven was spelled by single-precision sums:"
                    & Shown (Got));
         end;
         Vocab.Close (Words);
      end;

      --  11. RWKV vocabulary strings spell escapes, and its tokenizer takes
      --  the longest decoded byte sequence at each position.
      declare
         RWKV : constant Piece_List :=
           [0  => (new String'("<unk>"), 2, 0.0),
            1  => (new String'("A"), 1, 0.0),
            2  => (new String'("AB"), 1, 0.0),
            3  => (new String'("\t"), 1, 0.0),
            4  => (new String'("\n"), 1, 0.0),
            5  => (new String'("\r"), 1, 0.0),
            6  => (new String'("\x42"), 1, 0.0),
            7  => (new String'("\q"), 1, 0.0),
            8  => (new String'("\x4"), 1, 0.0),
            9  => (new String'("\x4a"), 1, 0.0),
            10 => (new String'("\x4A"), 1, 0.0),
            11 => (new String'("\x39"), 1, 0.0),
            12 => (new String'("\x4Z"), 1, 0.0)];
      begin
         Load (Words, "rwkv", RWKV);
         declare
            Got : constant Vocab.Token_Array := Encoded
              (Words, "AB" & ASCII.HT & ASCII.LF & ASCII.CR & "qx4J9@");
         begin
            Assert (Got = Vocab.Token_Array'[2, 3, 4, 5, 7, 8, 10, 11, 12],
                    "RWKV escapes or longest-piece selection changed:" & Shown (Got));
         end;
         Vocab.Close (Words);
      end;

      declare
         Raw : constant Piece_List :=
           [0 => (new String'("<unk>"), 2, 0.0),
            1 => (new String'("a"), 1, 0.0),
            2 => (new String'("b"), 1, 0.0),
            3 => (new String'("ab"), 1, 0.0)];
      begin
         Load (Words, "gemma4", Raw);
         Assert (Vocab.Kind (Words) = Vocab.Kind_BPE
                 and then Vocab.Adds_Beginning (Words),
                 "Gemma 4 did not select raw BPE pieces with a leading marker");
         Vocab.Close (Words);
      end;
   end Tokenizer_Edges_Read_As_The_Other_Runtime_Reads_Them;

   ------------------------------------------------
   -- Word_Piece_Wraps_A_Text_By_Construction --
   ------------------------------------------------

   --  A WordPiece text is wrapped in its two markers whether the file says
   --  so or not, because that is what the road is rather than a policy a
   --  file chooses.
   --
   --  This is the rule a published all-MiniLM states by saying nothing: it
   --  names the two identifiers and carries neither flag. Read as "the model
   --  does not say", six tokens went to a model trained on eight, and the
   --  embedding that came back was a plausible 0.994 from the right one --
   --  which nothing here could see, because the fixture used to state the
   --  flags and so answered a question real files leave alone.
   procedure Word_Piece_Wraps_A_Text_By_Construction
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Vocab renames Model_Runner.Tokenizer;
      use type Vocab.Token_Id;

      Image  : B.Byte_Array_Access;
      Item   : Containers.Container;
      Words  : Vocab.Vocabulary;
      Parse  : E.Error_Info;
      Status : E.Error_Info;

      Tokens : Vocab.Token_Array (1 .. 32);
      Last   : Natural;
   begin
      Tiny_Model.Build (Image, Kind => Tiny_Model.Bert);
      Parse_Image (Image.all, Item, Parse);
      Assert (E.Is_Ok (Parse), "the bert fixture did not parse");

      Vocab.Load (Words, Item, Status => Status);
      Assert (E.Is_Ok (Status), "the WordPiece vocabulary did not load");

      --  The fixture states neither flag, as a published file does not.
      Assert (Vocab.Adds_Beginning (Words),
              "a WordPiece vocabulary stating no flag did not ask for its "
              & "beginning marker");
      Assert (Vocab.Adds_End (Words),
              "a WordPiece vocabulary stating no flag did not ask for its "
              & "end marker");

      --  And a text encoded with them asked for carries both, around the
      --  pieces rather than instead of them.
      Vocab.Encode (Words, "abc", True, True, Tokens, Last, Status);
      Assert (E.Is_Ok (Status), "encoding failed");
      Assert (Last = 3,
              "expected the marked word between two markers, got"
              & Natural'Image (Last));
      Assert (Tokens (1) = Vocab.Beginning_Token (Words),
              "the first token is not the beginning marker");
      Assert (Tokens (Last) = Vocab.End_Token (Words),
              "the last token is not the end marker");

      Vocab.Close (Words);
      Containers.Close (Item);
      B.Free (Image);

      --  A vocabulary that names its two markers the way a published
      --  jina-bert-v2 does, which is not the way all-MiniLM does.
      --
      --  That file states `cls_token_id` and `seperator_token_id` and states
      --  neither `bos_token_id` nor `eos_token_id`. Read for the latter two
      --  alone it wraps its text in nothing at all -- six tokens where the
      --  model was trained on eight, which is the fault the flags were, in a
      --  different key and on the same road. The road carries the other
      --  runtime's own identifiers before any key is read, so a file naming
      --  nothing still wraps its text; the guard is the vocabulary's size,
      --  because an identifier outside it is worse than none.
      declare
         Builder : Fixtures.Builder;
         Wide    : B.Byte_Array_Access;
         Held    : Containers.Container;
         Spelled : Vocab.Vocabulary;
         Read    : E.Error_Info;
         Told    : E.Error_Info;
         Made    : Vocab.Token_Array (1 .. 32);
         Count   : Natural;

         Pieces  : constant := 110;

         --  U+2581, which is what a converted WordPiece vocabulary puts in
         --  front of a piece that starts a word.
         Marked  : constant String :=
           [Character'Val (16#E2#), Character'Val (16#96#),
            Character'Val (16#81#)];
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "bert");
         Fixtures.Add_String (Builder, "tokenizer.ggml.model", "bert");
         Fixtures.Add_Bool
           (Builder, "tokenizer.ggml.do_lower_case", True);
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.tokens", G.Value_String, Pieces);
         for Index in 0 .. Pieces - 1 loop
            --  100, 101 and 102 are what the road calls unknown, beginning
            --  and end; everything else is one letter of its own so that a
            --  word spells to exactly one piece.
            Fixtures.String_Element
              (Builder,
               (if Index = 100 then "[UNK]"
                elsif Index = 101 then "[CLS]"
                elsif Index = 102 then "[SEP]"
                elsif Index = 3 then Marked & "abc"
                else "p" & Model_Runner.Text.Trim (Natural'Image (Index))));
         end loop;
         Fixtures.End_Array (Builder);

         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.token_type", G.Value_Int32, Pieces);
         for Index in 0 .. Pieces - 1 loop
            Fixtures.Int32_Element
              (Builder, (if Index = 100 then 2
                         elsif Index in 101 | 102 then 3
                         else 1));
         end loop;
         Fixtures.End_Array (Builder);

         --  The two keys the published file states, and neither of the two
         --  it does not.
         Fixtures.Add_U32 (Builder, "tokenizer.ggml.cls_token_id", 101);
         Fixtures.Add_U32 (Builder, "tokenizer.ggml.seperator_token_id", 102);
         Fixtures.Build (Builder, Wide);

         Parse_Image (Wide.all, Held, Read);
         Assert (E.Is_Ok (Read), "the jina-shaped fixture did not parse");

         Vocab.Load (Spelled, Held, Status => Told);
         Assert (E.Is_Ok (Told),
                 "the jina-shaped vocabulary did not load: "
                 & E.Error_Code'Image (Told.Code));

         Assert (Vocab.Beginning_Token (Spelled) = 101,
                 "a WordPiece vocabulary naming no beginning identifier did "
                 & "not take the one the road carries");
         Assert (Vocab.End_Token (Spelled) = 102,
                 "a WordPiece vocabulary naming its end as a separator did "
                 & "not take it");
         Assert (Vocab.Unknown_Token (Spelled) = 100,
                 "a WordPiece vocabulary naming no unknown identifier did "
                 & "not take the one the road carries");

         Vocab.Encode (Spelled, "abc", True, True, Made, Count, Told);
         Assert (E.Is_Ok (Told), "encoding the jina-shaped fixture failed");
         Assert (Count = 3,
                 "expected the word between two markers, got"
                 & Natural'Image (Count));
         Assert (Made (1) = 101 and then Made (3) = 102,
                 "the text was not wrapped in the two the file names");

         Vocab.Close (Spelled);
         Containers.Close (Held);
         B.Free (Wide);
      end;
   end Word_Piece_Wraps_A_Text_By_Construction;

   procedure Word_Piece_Folds_A_Text_Before_It_Spells
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Vocab renames Model_Runner.Tokenizer;
      use type Vocab.Model_Kind;

      Image  : B.Byte_Array_Access;
      Item   : Containers.Container;
      Words  : Vocab.Vocabulary;
      Parse  : E.Error_Info;
      Status : E.Error_Info;

      --  Encode one string and report the identifiers, space separated.
      function Encoded (Text : String) return String is
         Tokens : Vocab.Token_Array (1 .. 64);
         Last   : Natural;
         Result : String (1 .. 256);
         Used   : Natural := 0;
         Local  : E.Error_Info;

         procedure Add (Value : String) is
         begin
            Result (Used + 1 .. Used + Value'Length) := Value;
            Used := Used + Value'Length;
         end Add;
      begin
         Vocab.Encode (Words, Text, False, False, Tokens, Last, Local);
         Assert (E.Is_Ok (Local),
                 "encoding """ & Text & """ failed: "
                 & E.Error_Code'Image (Local.Code));

         for Index in 1 .. Last loop
            Add ((if Index = 1 then "" else " "));
            Add (Model_Runner.Text.Trim
                   (Vocab.Token_Id'Image (Tokens (Index))));
         end loop;

         return Result (1 .. Used);
      end Encoded;

      --  A lower-case e with an acute accent, written as one code point.
      Acute : constant String :=
        [1 => Character'Val (16#C3#), 2 => Character'Val (16#A1#)];
   begin
      Tiny_Model.Build (Image, Kind => Tiny_Model.Bert);
      Parse_Image (Image.all, Item, Parse);
      Assert (E.Is_Ok (Parse), "the bert fixture did not parse");

      Vocab.Load (Words, Item, Status => Status);
      Assert (E.Is_Ok (Status),
              "the WordPiece vocabulary did not load: "
              & E.Error_Code'Image (Status.Code));
      Assert (Vocab.Kind (Words) = Vocab.Kind_WordPiece,
              "the vocabulary did not load as WordPiece");

      --  A word the vocabulary carries whole, and one it carries whole
      --  beside it. Nothing about folding or continuation yet: this is the
      --  case every wrong reader also gets right, and it is here so that a
      --  failure in the others is about what it says it is about.
      Assert (Encoded ("abc ab") = "11 7",
              "whole words were not spelled from whole pieces: "
              & Encoded ("abc ab"));

      --  Case folded, punctuation cut loose from the word before it, and a
      --  word spelled from a piece that starts it and one that continues
      --  it. Against a reader that does not fold, "xB" finds no piece and
      --  the answer would be one unknown; against one that does not cut
      --  punctuation, the comma joins "ac" and the answer would be two.
      Assert (Encoded ("xB, Ac") = "12 8 0 4 9",
              "the text was not folded and cut as the road describes: "
              & Encoded ("xB, Ac"));

      --  The accent comes off, so this is the same word as "ab" and is
      --  spelled from the same single piece. A reader that folds the case
      --  and not the accent answers with an unknown here and passes every
      --  case above.
      Assert (Encoded (Acute & "B") = "7",
              "an accented letter did not fold onto its plain one: "
              & Encoded (Acute & "B"));

      --  A word no run of pieces spells is one unknown token and not the
      --  pieces that did match. "1x" starts with a piece the vocabulary
      --  carries and continues with one it does not write as a
      --  continuation, so a reader that gives back what it managed would
      --  answer with two tokens here.
      Assert (Encoded ("1x") = "0",
              "a word the vocabulary cannot spell was not one unknown: "
              & Encoded ("1x"));

      Vocab.Close (Words);
      Containers.Close (Item);
      B.Free (Image);
   end Word_Piece_Folds_A_Text_Before_It_Spells;

   ------------------------------------------
   -- Word_Piece_Decoding_Puts_Spaces_Back --
   ------------------------------------------

   --  A piece that continues a word is written with two leading hashes and
   --  a piece that starts one with nothing, so the spaces are in neither.
   --  Decoding is where they come back, and a decoder that passed the
   --  pieces through would write the hashes into the caller's text and run
   --  every word together.
   procedure Word_Piece_Decoding_Puts_Spaces_Back
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Vocab renames Model_Runner.Tokenizer;

      Image  : B.Byte_Array_Access;
      Item   : Containers.Container;
      Words  : Vocab.Vocabulary;
      Parse  : E.Error_Info;
      Status : E.Error_Info;

      --  What a run of identifiers decodes to, the first of them told that
      --  it is first.
      function Decoded (Ids : Vocab.Token_Array) return String is
         Result : String (1 .. 128);
         Used   : Natural := 0;
      begin
         for Index in Ids'Range loop
            declare
               Piece : constant String :=
                 Vocab.Decode_Token
                   (Words, Ids (Index), First => Index = Ids'First);
            begin
               Result (Used + 1 .. Used + Piece'Length) := Piece;
               Used := Used + Piece'Length;
            end;
         end loop;

         return Result (1 .. Used);
      end Decoded;
   begin
      Tiny_Model.Build (Image, Kind => Tiny_Model.Bert);
      Parse_Image (Image.all, Item, Parse);
      Assert (E.Is_Ok (Parse), "the bert fixture did not parse");

      Vocab.Load (Words, Item, Status => Status);
      Assert (E.Is_Ok (Status), "the WordPiece vocabulary did not load");

      --  "x" then "##b" then "a" then "##c": two words, the hashes gone and
      --  a space where the second word starts.
      Assert (Decoded ([12, 8, 4, 9]) = "xb ac",
              "the pieces did not decode to the words they spell: "
              & Decoded ([12, 8, 4, 9]));

      --  And the first piece takes no space in front of it, which is what
      --  First is for: a decoder that leads every word with one would put a
      --  space at the front of the caller's text.
      Assert (Decoded ([4]) = "a",
              "the first piece was given a leading space: " & Decoded ([4]));

      Vocab.Close (Words);
      Containers.Close (Item);
      B.Free (Image);
   end Word_Piece_Decoding_Puts_Spaces_Back;

   procedure Byte_Pair_Cutting_Follows_The_Named_Rule
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Vocab renames Model_Runner.Tokenizer;
      use type Vocab.Token_Id;
      use type Vocab.Model_Kind;

      Tab : constant String := [1 => Character'Val (16#09#)];

      --  Encode one string under one rule and report the identifiers.
      function Encoded (Pre : String; Text : String) return String is
         Image  : B.Byte_Array_Access;
         Item   : Containers.Container;
         Words  : Vocab.Vocabulary;
         Parse  : E.Error_Info;
         Status : E.Error_Info;
         Tokens : Vocab.Token_Array (1 .. 32);
         Last   : Natural;
         Result : String (1 .. 128);
         Used   : Natural := 0;

         procedure Add (Value : String) is
         begin
            Result (Used + 1 .. Used + Value'Length) := Value;
            Used := Used + Value'Length;
         end Add;
      begin
         BPE_Vocabulary.Build (Pre, Image);
         Parse_Image (Image.all, Item, Parse);
         Assert (E.Is_Ok (Parse), "the byte-pair fixture did not parse");

         Vocab.Load (Words, Item, Status => Status);
         Assert (E.Is_Ok (Status),
                 "the byte-pair vocabulary did not load under " & Pre & ": "
                 & E.Error_Code'Image (Status.Code));
         Assert (Vocab.Kind (Words) = Vocab.Kind_BPE,
                 "the vocabulary did not load as byte-pair under " & Pre);

         Vocab.Encode (Words, Text, False, False, Tokens, Last, Status);
         Assert (E.Is_Ok (Status),
                 "encoding failed under " & Pre & ": "
                 & E.Error_Code'Image (Status.Code));

         for Index in 1 .. Last loop
            Add ((if Index = 1 then "" else " "));
            Add (Model_Runner.Text.Trim (Vocab.Token_Id'Image
                                         (Tokens (Index))));
         end loop;

         Vocab.Close (Words);
         Containers.Close (Item);
         B.Free (Image);
         return Result (1 .. Used);
      end Encoded;

      --  Compare one rule's answer against what the rule says it must be.
      procedure Same (Pre, Text, Expected, What : String) is
         Got : constant String := Encoded (Pre, Text);
      begin
         Assert (Got = Expected,
                 "under " & Pre & ", " & What & " gave (" & Got
                 & ") where the rule says (" & Expected & ")");
      end Same;

      --  The pieces one rule cuts a text into, joined by bars.
      function Pieces_Of (Pre : String; Text : String) return String is
         Image  : B.Byte_Array_Access;
         Item   : Containers.Container;
         Words  : Vocab.Vocabulary;
         Parse  : E.Error_Info;
         Status : E.Error_Info;
         Ends   : Vocab.Piece_Ends (1 .. Text'Length);
         Count  : Natural;
         Result : String (1 .. Text'Length * 2 + 1);
         Used   : Natural := 0;
         From   : Natural := Text'First;
      begin
         BPE_Vocabulary.Build (Pre, Image);
         Parse_Image (Image.all, Item, Parse);
         Assert (E.Is_Ok (Parse), "the byte-pair fixture did not parse");
         Vocab.Load (Words, Item, Status => Status);
         Assert (E.Is_Ok (Status),
                 "the byte-pair vocabulary did not load under " & Pre & ": "
                 & E.Error_Code'Image (Status.Code));

         Vocab.Cut (Words, Text, Ends, Count, Status);
         Assert (E.Is_Ok (Status),
                 "cutting failed under " & Pre & ": "
                 & E.Error_Code'Image (Status.Code));

         for Piece in 1 .. Count loop
            if Piece > 1 then
               Used := Used + 1;
               Result (Used) := '|';
            end if;
            Result (Used + 1 .. Used + Ends (Piece) - From + 1) :=
              Text (From .. Ends (Piece));
            Used := Used + Ends (Piece) - From + 1;
            From := Ends (Piece) + 1;
         end loop;

         Vocab.Close (Words);
         Containers.Close (Item);
         B.Free (Image);
         return Result (1 .. Used);
      end Pieces_Of;

      procedure Cuts (Pre, Text, Expected, What : String) is
         Got : constant String := Pieces_Of (Pre, Text);
      begin
         Assert (Got = Expected,
                 "under " & Pre & ", " & What & " cut as (" & Got
                 & ") where the rule says (" & Expected & ")");
      end Cuts;

      --  Whether a file under a rule that states no flags begins a text
      --  with its marker.
      function Begins (Pre : String) return Boolean is
         Image  : B.Byte_Array_Access;
         Item   : Containers.Container;
         Words  : Vocab.Vocabulary;
         Parse  : E.Error_Info;
         Status : E.Error_Info;
         Said   : Boolean;
      begin
         BPE_Vocabulary.Build (Pre, Image, Says_Flags => False);
         Parse_Image (Image.all, Item, Parse);
         Vocab.Load (Words, Item, Status => Status);
         Assert (E.Is_Ok (Status), "the flagless fixture did not load under " & Pre);
         Said := Vocab.Adds_Beginning (Words);
         Vocab.Close (Words);
         Containers.Close (Item);
         B.Free (Image);
         return Said;
      end Begins;

      LF     : constant String := [1 => Character'Val (10)];
      --  U+0301, a combining acute accent.
      Acute  : constant String :=
        [Character'Val (16#CC#), Character'Val (16#81#)];
      --  U+6F22 and U+5B57, two ideographs.
      Han    : constant String :=
        [Character'Val (16#E6#), Character'Val (16#BC#), Character'Val (16#A2#),
         Character'Val (16#E5#), Character'Val (16#AD#), Character'Val (16#97#)];
      --  U+AC00, a Hangul syllable.
      Hangul : constant String :=
        [Character'Val (16#EA#), Character'Val (16#B0#), Character'Val (16#80#)];

      --  "ab 1234": the space may lead digits under the original rule and
      --  under no other, and the digits run to the end, in threes, or one at
      --  a time. Three answers, and the rules that share one here are told
      --  apart by the cases below.
      Numbered : constant String := "ab 1234";

      --  "x<TAB>ab": a tab may lead the word after it under llama3 and qwen2
      --  and stands alone under the rest.
      Tabbed : constant String := "x" & Tab & "ab";

      --  "x 12": a run of two digits, which the step that cuts digits into
      --  threes does not reach. Falcon leaves the space on it and the
      --  default does not, and nothing else tells those two apart.
      Short : constant String := "x 12";

      --  An apostrophe, a full stop and a grave accent: what the two rules
      --  that cut punctuation out of the text first do differently from the
      --  rest, and from each other.
      Held  : constant String := "a's";
      Stop  : constant String := "x .";
      Grave : constant String := "x `";
   begin
      --  A byte-pair file that says nothing begins with no marker, as
      --  llama.cpp reads one, but under the rules whose files do.
      Assert (not Begins ("gpt-2") and then not Begins ("qwen2") and then Begins ("llama-bpe"),
              "a byte-pair file stating no flags began a text otherwise than llama.cpp would");
      --  An absent key is not the original rule. It is the default one,
      --  which cuts punctuation out of the text and takes digits in threes;
      --  naming it outright asks for the same.
      Same ("", Numbered, "11 9 15 8", "a run of digits");
      Same ("default", Numbered, "11 9 15 8", "a run of digits");
      Same ("gpt-2", Numbered, "11 22", "a run of digits");
      Same ("falcon", Numbered, "11 9 15 8", "a run of digits");
      Same ("llama3", Numbered, "11 9 15 8", "a run of digits");
      Same ("llama-bpe", Numbered, "11 9 15 8", "a run of digits");
      Same ("qwen2", Numbered, "11 9 5 6 7 8", "a run of digits");
      Same ("smollm", Numbered, "11 9 5 6 7 8", "a run of digits");

      --  Starcoder is on smollm's rule and not the original one. The
      --  vocabulary starcoder ships cannot tell the two apart, because no
      --  piece of it spans a digit and anything else; this one can.
      Same ("starcoder", Numbered, "11 9 5 6 7 8", "a run of digits");

      Same ("default", Tabbed, "4 10 11", "a tab before a word");
      Same ("gpt-2", Tabbed, "4 10 11", "a tab before a word");
      Same ("falcon", Tabbed, "4 10 11", "a tab before a word");
      Same ("smollm", Tabbed, "4 10 11", "a tab before a word");
      Same ("llama3", Tabbed, "4 18", "a tab before a word");
      Same ("qwen2", Tabbed, "4 18", "a tab before a word");

      Same ("gpt-2", Short, "4 20", "a short run of digits");
      Same ("falcon", Short, "4 20", "a short run of digits");
      Same ("default", Short, "4 9 14", "a short run of digits");
      Same ("llama3", Short, "4 9 14", "a short run of digits");
      Same ("qwen2", Short, "4 9 5 6", "a short run of digits");

      --  A contraction is one piece where nothing has cut its apostrophe out
      --  from under it, and two where something has.
      Same ("gpt-2", Held, "1 29", "a contraction");
      Same ("llama3", Held, "1 29", "a contraction");
      Same ("falcon", Held, "1 27 28", "a contraction");
      Same ("default", Held, "1 27 28", "a contraction");

      --  A space leads a full stop under the rules that do not cut
      --  punctuation out first, and stands alone under the two that do.
      Same ("gpt-2", Stop, "4 31", "a space before a full stop");
      Same ("falcon", Stop, "4 9 30", "a space before a full stop");
      Same ("default", Stop, "4 9 30", "a space before a full stop");

      --  And the grave accent is the whole difference between those two
      --  rules' classes: falcon cuts it and the default does not.
      Same ("gpt-2", Grave, "4 33", "a space before a grave accent");
      Same ("default", Grave, "4 33", "a space before a grave accent");
      Same ("falcon", Grave, "4 9 32", "a space before a grave accent");

      --  The merge table is read by rank and not by position in the file.
      --  " ab" can be cut into a space and "ab" or into the single piece the
      --  table names, and which one happens is decided by the rank of "a b"
      --  against the rank of the two that build the whole -- the fixture puts
      --  "a b" last for exactly this.
      Same ("gpt-2", "x ab", "4 13", "a merge decided by rank");
      Same ("gpt-2", "abc", "1 23", "a merge decided by rank");

      --  A vocabulary that takes a piece whole when it holds it takes "abc"
      --  as the one token the fixture names for it; one that merges takes
      --  what the table builds, which is "a" and "bc". llama3 and dbrx cut
      --  by the same rule and differ in exactly this.
      Same ("llama3", "abc", "34", "a piece the vocabulary holds whole");
      Same ("dbrx", "abc", "1 23", "a piece the vocabulary holds whole");

      --  The rules beyond the original six, each on the text that tells it
      --  from its nearest neighbour. Compared as pieces rather than tokens,
      --  because the cut is what a rule decides and the fixture's merges
      --  would hide most of these boundaries.
      Cuts ("tekken", "HelloWorld", "Hello|World", "a word cut at its case");
      Cuts ("tekken", "ABCdef abcDEF", "ABCdef| abc|DEF",
            "capitals before and after");
      Cuts ("tekken", "x 1234", "x| |1|2|3|4", "digits one at a time");
      Cuts ("gpt-4o", "It's x 1234567", "It's| x| |123|456|7",
            "a contraction after the word, digits in threes");
      Cuts ("tiny_aya", "x 1234567", "x| |1|234|567",
            "digits in threes from the right");
      Cuts ("superbpe", "ab cd 1234567 ef", "ab cd |1|234|567| ef",
            "nothing cut but the digits");
      Cuts ("bloom", "a b(c", "a| b|(|c", "the stops cut out");
      Cuts ("viking", "a1 2", "a|1| |2", "digits after the stops");
      Cuts ("deepseek-v3", "x 1234 ab", "x| |123|4| ab",
            "digits first, then words");
      Cuts ("deepseek-coder", "ab 12", "ab| |1|2", "letters, then digits");
      Cuts ("deepseek-llm", "ab 12 cd", "ab| |12| cd",
            "letters led by a space, then a run of digits");
      Cuts ("afmoe", "x 1234ab", "x| |1|234|ab",
            "digits from the right, then words");
      Cuts ("chameleon", "ab  cd", "ab|  |cd", "two spaces cut as a run");
      Cuts ("exaone-moe", "a b c1", "a b c|1",
            "a space between letters inside a word");
      Cuts ("seed-coder", "a+" & LF & "b", "a|+|" & LF & "|b",
            "no line end trailing a symbol run");
      Cuts ("qwen2", "a+" & LF & "b", "a|+" & LF & "|b",
            "a line end trailing a symbol run");
      Cuts ("laguna", "ab " & LF & "cd", "ab| |" & LF & "|cd",
            "lines cut first");
      Cuts ("qwen2", "ab " & LF & "cd", "ab| " & LF & "|cd",
            "a space and a line end as one run");
      Cuts ("jais-2", "          ab", "        | | ab",
            "whitespace in widths of powers of two");
      Cuts ("llama3", "          ab", "         | ab",
            "whitespace up to the last space");
      Cuts ("qwen35", "e" & Acute & "x", "e" & Acute & "x",
            "a combining mark kept in its word");
      Cuts ("qwen2", "e" & Acute & "x", "e|" & Acute & "x",
            "a combining mark cut from its word and leading the next");
      Cuts ("kimi-k2", Han & "ab", Han & "|ab", "ideographs cut out first");
      Cuts ("gpt-4o", Han & "ab", Han & "ab", "ideographs in a word");
      Cuts ("youtu", Hangul & "ab", Hangul & "|ab", "Hangul cut out first");

      --  A marker a chat template writes is one token and not the dozen its
      --  spelling would merge into. Nothing downstream would notice the
      --  difference: the tokens read back as the same text, and the model
      --  answers in letters, ending its turn by spelling the marker out
      --  instead of stopping.
      Same ("gpt-2", "ab<|im_start|>ab", "11 24 11", "a marker in the text");
      Same ("llama3", "<|im_end|>", "25", "a marker on its own");

      --  Text that opens a bracket without being a marker is cut by the
      --  ordinary rules. The longest match wins, so a marker's own prefix
      --  must not be mistaken for it either.
      Same ("gpt-2", "<ab", "0 11", "text that merely opens a bracket");
      Same ("gpt-2", "<|im_", "0 0 0 0 0", "a marker cut short");
      Same ("falcon", "x ab", "4 13", "a merge decided by rank");
      Same ("smollm", "x ab", "4 13", "a merge decided by rank");
      Same ("llama3", "x ab", "4 13", "a merge decided by rank");
      Same ("qwen2", "x ab", "4 13", "a merge decided by rank");

      --  A buffer too small for the answer is reported rather than filled
      --  as far as it goes.
      --
      --  This road wrote into the buffer under a test for room and did
      --  nothing when there was none, so a cramped caller got a short answer
      --  and a success. The SentencePiece road reports MR-TOK-0013 for the
      --  same thing and has done since it was written; the two were told
      --  apart by an independent reader, not by a test, because no test came
      --  down here at all.
      declare
         Image   : B.Byte_Array_Access;
         Item    : Containers.Container;
         Words   : Vocab.Vocabulary;
         Parse   : E.Error_Info;
         Status  : E.Error_Info;
         Cramped : Vocab.Token_Array (1 .. 2);
         Last    : Natural;
      begin
         BPE_Vocabulary.Build ("gpt-2", Image);
         Parse_Image (Image.all, Item, Parse);
         Vocab.Load (Words, Item, Status => Status);
         Assert (E.Is_Ok (Status), "the byte-pair vocabulary did not load");

         Vocab.Encode
           (Words, "ab 1234 ab 1234", False, False, Cramped, Last, Status);
         Assert (Status.Code = E.Tokenizer_Buffer_Too_Small,
                 "a byte-pair buffer too small for the tokens was accepted: "
                 & E.Error_Code'Image (Status.Code));

         Vocab.Close (Words);
         Containers.Close (Item);
         B.Free (Image);
      end;

      --  Text the vocabulary cannot represent at all.
      --
      --  A byte-level vocabulary carries a piece for every one of the 256
      --  stand-in characters, so a piece with no identifier cannot happen to
      --  a file that was written properly -- and a file that was not is what
      --  this program exists to survive. It used to be dropped, which
      --  deleted part of the caller's own prompt without saying so. The
      --  fixture carries no piece for a hash or for the letter z, so a word
      --  built from them is exactly that case.
      declare
         Image  : B.Byte_Array_Access;
         Item   : Containers.Container;
         Words  : Vocab.Vocabulary;
         Parse  : E.Error_Info;
         Status : E.Error_Info;
         Tokens : Vocab.Token_Array (1 .. 32);
         Last   : Natural;
      begin
         BPE_Vocabulary.Build ("gpt-2", Image);
         Parse_Image (Image.all, Item, Parse);
         Vocab.Load (Words, Item, Status => Status);
         Assert (E.Is_Ok (Status), "the byte-pair vocabulary did not load");

         Vocab.Encode (Words, "ab#z", False, False, Tokens, Last, Status);
         Assert (E.Is_Ok (Status),
                 "text with no piece of its own was refused: "
                 & E.Error_Code'Image (Status.Code));
         Assert (Last = 3,
                 "text the vocabulary cannot spell was dropped rather than"
                 & " marked unknown:" & Natural'Image (Last)
                 & " tokens where three were due");
         Assert (Tokens (2) = 0 and then Tokens (3) = 0,
                 "the unknown token did not stand in for what has no piece");

         Vocab.Close (Words);
         Containers.Close (Item);
         B.Free (Image);
      end;

      --  The beginning and end tokens, asked for rather than written into
      --  the text. Nothing came down this road with either flag set, and it
      --  is the road where asking for the beginning token used to write into
      --  the buffer with no test for room at all -- which on a buffer of no
      --  room is a constraint error and not a diagnostic.
      declare
         Image  : B.Byte_Array_Access;
         Item   : Containers.Container;
         Words  : Vocab.Vocabulary;
         Parse  : E.Error_Info;
         Status : E.Error_Info;
         Tokens : Vocab.Token_Array (1 .. 8);
         Nothing : Vocab.Token_Array (1 .. 0);
         Last   : Natural;
      begin
         BPE_Vocabulary.Build ("gpt-2", Image);
         Parse_Image (Image.all, Item, Parse);
         Vocab.Load (Words, Item, Status => Status);
         Assert (E.Is_Ok (Status), "the byte-pair vocabulary did not load");

         Vocab.Encode (Words, "ab", True, True, Tokens, Last, Status);
         Assert (E.Is_Ok (Status), "the engine refused to bracket a prompt");
         Assert (Last = 3 and then Tokens (1) = 24 and then Tokens (2) = 11
                 and then Tokens (3) = 25,
                 "the beginning and end tokens did not bracket the prompt");

         Vocab.Encode (Words, "ab", True, False, Tokens, Last, Status);
         Assert (E.Is_Ok (Status) and then Last = 2
                 and then Tokens (1) = 24 and then Tokens (2) = 11,
                 "the end token was added when it was not asked for");

         Vocab.Encode (Words, "ab", False, True, Tokens, Last, Status);
         Assert (E.Is_Ok (Status) and then Last = 2
                 and then Tokens (1) = 11 and then Tokens (2) = 25,
                 "the beginning token was added when it was not asked for");

         --  A buffer with no room at all, which is where writing without
         --  asking would raise rather than report.
         Vocab.Encode (Words, "ab", True, False, Nothing, Last, Status);
         Assert (Status.Code = E.Tokenizer_Buffer_Too_Small,
                 "a buffer of no room accepted the beginning token: "
                 & E.Error_Code'Image (Status.Code));

         Vocab.Close (Words);
         Containers.Close (Item);
         B.Free (Image);
      end;

      --  A byte-pair vocabulary with no merge table.
      --
      --  Without one it can tokenize nothing but single characters, so it is
      --  refused rather than accepted into silently wrong output. The
      --  refusal was written when the road was and no test had ever made it
      --  happen -- the fixture always carried merges, because a fixture
      --  written to exercise merging would.
      declare
         Builder : Fixtures.Builder;
         Image   : B.Byte_Array_Access;
         Item    : Containers.Container;
         Words   : Vocab.Vocabulary;
         Parse   : E.Error_Info;
         Status  : E.Error_Info;
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
         Fixtures.Add_String (Builder, "tokenizer.ggml.model", "gpt2");
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.tokens", G.Value_String, 3);
         Fixtures.String_Element (Builder, "<unk>");
         Fixtures.String_Element (Builder, "a");
         Fixtures.String_Element (Builder, "b");
         Fixtures.End_Array (Builder);
         Fixtures.Add_U32 (Builder, "tokenizer.ggml.unknown_token_id", 0);
         Fixtures.Build (Builder, Image);

         Parse_Image (Image.all, Item, Parse);
         Assert (E.Is_Ok (Parse), "the merge-less fixture did not parse");

         Vocab.Load (Words, Item, Status => Status);
         Assert (Status.Code = E.Tokenizer_Invalid_Merges,
                 "a byte-pair vocabulary with no merge table was accepted: "
                 & E.Error_Code'Image (Status.Code));

         Vocab.Close (Words);
         Containers.Close (Item);
         B.Free (Image);
      end;

      --  Text a byte-pair vocabulary cannot spell, and no unknown token to
      --  stand in for it.
      --
      --  A byte-level vocabulary carries a piece for every one of the 256
      --  stand-in characters, so this cannot happen to a file written
      --  properly -- and a file that was not is what this program exists to
      --  survive. The refusal was added when the drop it replaced was found,
      --  and no test made it happen: every fixture had an unknown token, so
      --  the branch that reports this was never taken. It was named in one
      --  place, an allowlist in the text-fuzzing campaign, which is naming
      --  and not reaching.
      declare
         Builder : Fixtures.Builder;
         Image   : B.Byte_Array_Access;
         Item    : Containers.Container;
         Words   : Vocab.Vocabulary;
         Parse   : E.Error_Info;
         Status  : E.Error_Info;
         Tokens  : Vocab.Token_Array (1 .. 16);
         Last    : Natural;
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
         Fixtures.Add_String (Builder, "tokenizer.ggml.model", "gpt2");
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.tokens", G.Value_String, 2);
         Fixtures.String_Element (Builder, "a");
         Fixtures.String_Element (Builder, "b");
         Fixtures.End_Array (Builder);
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.merges", G.Value_String, 1);
         Fixtures.String_Element (Builder, "a b");
         Fixtures.End_Array (Builder);
         Fixtures.Build (Builder, Image);

         Parse_Image (Image.all, Item, Parse);
         Assert (E.Is_Ok (Parse), "the fallback-less fixture did not parse");

         Vocab.Load (Words, Item, Status => Status);
         Assert (E.Is_Ok (Status),
                 "a vocabulary with no unknown token was refused at load: "
                 & E.Error_Code'Image (Status.Code));

         --  "z" has no piece and there is nothing to put in its place.
         Vocab.Encode (Words, "z", False, False, Tokens, Last, Status);
         Assert (Status.Code = E.Tokenizer_Missing_Byte_Fallback,
                 "text the vocabulary cannot spell, with nothing to stand in "
                 & "for it, was accepted: "
                 & E.Error_Code'Image (Status.Code));

         Vocab.Close (Words);
         Containers.Close (Item);
         B.Free (Image);
      end;

      --  A vocabulary naming a rule this does not implement is refused by
      --  name rather than cut by the wrong one. gemma4 is not a cutting
      --  rule but another road -- pieces looked up as raw bytes, spaces
      --  written as the word marker -- and is refused for that.
      declare
         Image  : B.Byte_Array_Access;
         Item   : Containers.Container;
         Words  : Vocab.Vocabulary;
         Parse  : E.Error_Info;
         Status : E.Error_Info;
      begin
         BPE_Vocabulary.Build ("gemma4", Image);
         Parse_Image (Image.all, Item, Parse);
         Vocab.Load (Words, Item, Status => Status);
         Assert (Status.Code = E.Tokenizer_Unsupported_Model,
                 "a cutting rule this does not implement was accepted: "
                 & E.Error_Code'Image (Status.Code));
         Vocab.Close (Words);
         Containers.Close (Item);
         B.Free (Image);
      end;
   end Byte_Pair_Cutting_Follows_The_Named_Rule;

   --  Byte-pair decoding undoes byte-pair encoding.
   --
   --  Token text on this road is written in stand-in characters, one for
   --  each byte, so that a merge table written as text can describe
   --  arbitrary bytes. Decoding has to undo that mapping or a model's output
   --  arrives as the stand-ins themselves and a space reads as the character
   --  that stands for one. That branch of Decode_Token had no test, because
   --  until now the suite had no byte-pair vocabulary for one to use.
   --
   --  Every string here is one the fixture can spell whole, so anything the
   --  round trip loses is the mapping and not the vocabulary.
   procedure Byte_Pair_Decoding_Undoes_Encoding
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Vocab renames Model_Runner.Tokenizer;

      Tab : constant String := [1 => Character'Val (16#09#)];

      type Case_Text is access constant String;
      Cases : constant array (1 .. 6) of Case_Text :=
        [new String'("ab"),
         new String'("abc"),
         new String'("x ab"),
         new String'("x" & Tab & "ab"),
         new String'("ab 1234"),
         new String'("x 12 abc")];

      Image  : B.Byte_Array_Access;
      Item   : Containers.Container;
      Words  : Vocab.Vocabulary;
      Parse  : E.Error_Info;
      Status : E.Error_Info;
   begin
      BPE_Vocabulary.Build ("gpt-2", Image);
      Parse_Image (Image.all, Item, Parse);
      Assert (E.Is_Ok (Parse), "the byte-pair fixture did not parse");

      Vocab.Load (Words, Item, Status => Status);
      Assert (E.Is_Ok (Status), "the byte-pair vocabulary did not load");

      for Which of Cases loop
         declare
            Tokens : Vocab.Token_Array (1 .. 32);
            Last   : Natural;
         begin
            Vocab.Encode
              (Words, Which.all, False, False, Tokens, Last, Status);
            Assert (E.Is_Ok (Status),
                    "the engine refused """ & Which.all & """");

            declare
               Back : constant String :=
                 Vocab.Decode (Words, Tokens (1 .. Last));
            begin
               Assert (Back = Which.all,
                       "decoding did not undo encoding: """ & Which.all
                       & """ came back as """ & Back & """");
            end;

            --  One token at a time through the incremental decoder, which is
            --  what streaming uses, arrives at the same text.
            declare
               Stream : Vocab.Decoder;
               Built  : String (1 .. 128);
               Used   : Natural := 0;
            begin
               Vocab.Reset (Stream);
               for Index in 1 .. Last loop
                  declare
                     Piece : constant String :=
                       Vocab.Push (Stream, Words, Tokens (Index));
                  begin
                     Built (Used + 1 .. Used + Piece'Length) := Piece;
                     Used := Used + Piece'Length;
                  end;
               end loop;

               Assert (Built (1 .. Used) = Which.all,
                       "streaming did not arrive at the same text: """
                       & Which.all & """ came back as """
                       & Built (1 .. Used) & """");
            end;
         end;
      end loop;

      --  A control token decodes to its spelling on this road, which is what
      --  makes a rendered template survive a round trip. What keeps it out
      --  of what a reader sees is the generation loop, not this.
      declare
         Tokens : Vocab.Token_Array (1 .. 8);
         Last   : Natural;
      begin
         Vocab.Encode
           (Words, "<|im_start|>ab", False, False, Tokens, Last, Status);
         Assert (E.Is_Ok (Status), "the engine refused a marker");
         Assert (Last = 2, "a marker was not one token:" & Natural'Image (Last));
         Assert (Vocab.Decode (Words, Tokens (1 .. Last)) = "<|im_start|>ab",
                 "a marker did not decode to its spelling");
      end;

      Vocab.Close (Words);
      Containers.Close (Item);
      B.Free (Image);
   end Byte_Pair_Decoding_Undoes_Encoding;

   --  Every typed reader decodes what the bytes say, at every edge.
   --
   --  These read metadata out of a file this program treats as untrusted,
   --  and six of them -- Get_I8, Get_I16, Get_I64, Get_F32, Get_F64 and
   --  Get_Bool -- were named by no test. The tensor encoders have a
   --  round-trip test and the scalar readers had none, so a byte-order slip
   --  in Get_I64 or a sign mistake in Get_I16 would have misread a model's
   --  configuration and produced a plausible number.
   --
   --  Written as bytes here rather than through an encoder, so that what is
   --  checked is the decoding and not a pair of mistakes agreeing. The
   --  values are the edges: the extremes a type can hold, zero, and minus
   --  one, which is where a sign or a width is wrong if it is wrong at all.
   procedure Typed_Readers_Decode_What_The_Bytes_Say
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Interfaces.Integer_8;
      use type Interfaces.Integer_16;
      use type Interfaces.Integer_64;

      Ok : Boolean;
   begin
      --  Signed eight, sixteen and sixty-four, little-endian.
      declare
         Data : constant B.Byte_Array (0 .. 7) :=
           [16#FF#, 16#FF#, 16#FF#, 16#FF#, 16#FF#, 16#FF#, 16#FF#, 16#FF#];
      begin
         Assert (B.Get_I8 (Data, 0, Ok) = -1 and then Ok,
                 "all ones is not minus one at eight bits");
         Assert (B.Get_I16 (Data, 0, Ok) = -1 and then Ok,
                 "all ones is not minus one at sixteen bits");
         Assert (B.Get_I64 (Data, 0, Ok) = -1 and then Ok,
                 "all ones is not minus one at sixty-four bits");
      end;

      declare
         --  The most negative each type holds, which is the value a wrong
         --  sign or a wrong width turns into something positive.
         Eight : constant B.Byte_Array (0 .. 0) := [16#80#];
         Sixteen : constant B.Byte_Array (0 .. 1) := [16#00#, 16#80#];
         Sixty_Four : constant B.Byte_Array (0 .. 7) :=
           [16#00#, 16#00#, 16#00#, 16#00#, 16#00#, 16#00#, 16#00#, 16#80#];
      begin
         Assert (B.Get_I8 (Eight, 0, Ok) = Interfaces.Integer_8'First
                 and then Ok,
                 "the smallest eight-bit value did not decode");
         Assert (B.Get_I16 (Sixteen, 0, Ok) = Interfaces.Integer_16'First
                 and then Ok,
                 "the smallest sixteen-bit value did not decode");
         Assert (B.Get_I64 (Sixty_Four, 0, Ok)
                 = Interfaces.Integer_64'First and then Ok,
                 "the smallest sixty-four-bit value did not decode");
      end;

      declare
         --  Order, not just magnitude: a value whose bytes differ tells a
         --  little-endian reader from a big-endian one, which all ones and
         --  the extremes do not.
         Ordered : constant B.Byte_Array (0 .. 7) :=
           [16#01#, 16#02#, 16#03#, 16#04#, 16#05#, 16#06#, 16#07#, 16#08#];
      begin
         Assert (B.Get_I16 (Ordered, 0, Ok) = 16#0201# and then Ok,
                 "sixteen bits were not read little-endian");
         Assert (B.Get_I64 (Ordered, 0, Ok) = 16#0807_0605_0403_0201#
                 and then Ok,
                 "sixty-four bits were not read little-endian");
      end;

      --  Binary32 and binary64, by their bit patterns rather than by
      --  arithmetic that might agree with a wrong reader.
      declare
         One_F32 : constant B.Byte_Array (0 .. 3) :=
           [16#00#, 16#00#, 16#80#, 16#3F#];
         One_F64 : constant B.Byte_Array (0 .. 7) :=
           [16#00#, 16#00#, 16#00#, 16#00#, 16#00#, 16#00#, 16#F0#, 16#3F#];
         Half_F32 : constant B.Byte_Array (0 .. 3) :=
           [16#00#, 16#00#, 16#00#, 16#BF#];
      begin
         Assert (B.Get_F32 (One_F32, 0, Ok) = 1.0 and then Ok,
                 "the binary32 pattern for one did not decode as one");
         Assert (B.Get_F64 (One_F64, 0, Ok) = 1.0 and then Ok,
                 "the binary64 pattern for one did not decode as one");
         Assert (B.Get_F32 (Half_F32, 0, Ok) = -0.5 and then Ok,
                 "the binary32 pattern for minus a half did not decode");
      end;

      --  A boolean is a byte, and the format writes one or zero.
      declare
         Values : constant B.Byte_Array (0 .. 2) := [0, 1, 2];
      begin
         Assert (not B.Get_Bool (Values, 0, Ok) and then Ok,
                 "zero did not decode as false");
         Assert (B.Get_Bool (Values, 1, Ok) and then Ok,
                 "one did not decode as true");
      end;

      --  And every one of them refuses to read past the end rather than
      --  returning whatever is there, which is the property that makes a
      --  hostile file a refusal instead of a disclosure.
      declare
         Short : constant B.Byte_Array (0 .. 0) := [16#FF#];
      begin
         Assert (B.Get_I16 (Short, 0, Ok) = 0 and then not Ok,
                 "sixteen bits were read out of a one-byte buffer");
         Assert (B.Get_I64 (Short, 0, Ok) = 0 and then not Ok,
                 "sixty-four bits were read out of a one-byte buffer");
         Assert (B.Get_F32 (Short, 0, Ok) = 0.0 and then not Ok,
                 "a binary32 was read out of a one-byte buffer");
         Assert (B.Get_F64 (Short, 0, Ok) = 0.0 and then not Ok,
                 "a binary64 was read out of a one-byte buffer");
         Assert (not B.Get_Bool (Short, 1, Ok) and then not Ok,
                 "a boolean was read past the end of a buffer");
         --  As above: read behind an `and then`, which the release
         --  profile's flow analysis does not follow.
         pragma Warnings (Off, "possibly useless assignment*");
         Assert (B.Get_I8 (Short, 1, Ok) = 0 and then not Ok,
                 "a byte was read past the end of a buffer");
         pragma Warnings (On, "possibly useless assignment*");
      end;
   end Typed_Readers_Decode_What_The_Bytes_Say;

   --  Every refusal the tokenizer can give, reported by name.
   --
   --  The vocabulary is the largest attacker-controlled structure in a model
   --  file, and eight of its refusals were named by no test. Asserting only
   --  that loading failed would pass on a loader that refused everything for
   --  the wrong reason, which is what these codes exist to distinguish.
   procedure Tokenizer_Refusals_Report_Themselves
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Vocab renames Model_Runner.Tokenizer;
      use type Vocab.Token_Id;

      --  Load a built container and report the code.
      function Loading (Builder : in out Fixtures.Builder) return E.Error_Code is
         Image  : B.Byte_Array_Access;
         Item   : Containers.Container;
         Words  : Vocab.Vocabulary;
         Parse  : E.Error_Info;
         Status : E.Error_Info;
         Result : E.Error_Code;
      begin
         Fixtures.Build (Builder, Image);
         Parse_Image (Image.all, Item, Parse);
         Assert (E.Is_Ok (Parse),
                 "the fixture container did not parse: "
                 & E.Error_Code'Image (Parse.Code));

         Vocab.Load (Words, Item, Status => Status);
         Result := Status.Code;

         Vocab.Close (Words);
         Containers.Close (Item);
         B.Free (Image);
         return Result;
      end Loading;

      --  A container with an architecture and nothing else.
      procedure Bare (Builder : in out Fixtures.Builder) is
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
      end Bare;

      --  Three usable tokens.
      procedure With_Tokens (Builder : in out Fixtures.Builder) is
      begin
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.tokens", G.Value_String, 3);
         Fixtures.String_Element (Builder, "<unk>");
         Fixtures.String_Element (Builder, "a");
         Fixtures.String_Element (Builder, "b");
         Fixtures.End_Array (Builder);
      end With_Tokens;

      procedure With_Unigram (Builder : in out Fixtures.Builder) is
      begin
         Fixtures.Add_String (Builder, "tokenizer.ggml.model", "t5");
         With_Tokens (Builder);
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.scores", G.Value_Float32, 3);
         Fixtures.Float_Element (Builder, 0.0);
         Fixtures.Float_Element (Builder, -1.0);
         Fixtures.Float_Element (Builder, -1.0);
         Fixtures.End_Array (Builder);
         Fixtures.Add_U32 (Builder, "tokenizer.ggml.unknown_token_id", 0);
      end With_Unigram;

      type Byte_List is array (Positive range <>) of Natural;

      procedure Add_Charsmap
        (Builder : in out Fixtures.Builder;
         Kind    : G.Value_Type;
         Data    : Byte_List) is
      begin
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.precompiled_charsmap", Kind, Data'Length);
         for Value of Data loop
            Fixtures.Integer_Element (Builder, Kind, Long_Long_Integer (Value));
         end loop;
         Fixtures.End_Array (Builder);
      end Add_Charsmap;

      function Replacing_A (With_Byte : Natural) return Byte_List is
         Result : Byte_List (1 .. 398) := [others => 0];
      begin
         --  A 98-node double-array trie. Node 97 is reached by byte 'a',
         --  is a leaf, and maps through node zero to pool offset zero.
         Result (1 .. 4) := [136, 1, 0, 0];
         Result (393 .. 396) := [97, 133, 1, 0];
         Result (397) := With_Byte;
         return Result;
      end Replacing_A;

      Builder : Fixtures.Builder;
   begin
      --  A vocabulary that was never loaded. Encoding through it is a
      --  mistake in the caller rather than in any file, and the answer says
      --  so instead of returning no tokens as though the text were empty.
      declare
         Empty  : Vocab.Vocabulary;
         Tokens : Vocab.Token_Array (1 .. 8);
         Last   : Natural;
         Status : E.Error_Info;
      begin
         Vocab.Encode (Empty, "ab", False, False, Tokens, Last, Status);
         Assert (Status.Code = E.Tokenizer_Invalid_Vocabulary,
                 "encoding through an unloaded vocabulary was accepted: "
                 & E.Error_Code'Image (Status.Code));
         Vocab.Close (Empty);
      end;

      --  A token longer than the reader will hold. A vocabulary entry is
      --  bounded because every one of them is copied into a pool, and a file
      --  declaring a longer one is describing something this engine cannot
      --  represent.
      Bare (Builder);
      Fixtures.Add_String (Builder, "tokenizer.ggml.model", "llama");
      Fixtures.Begin_Array
        (Builder, "tokenizer.ggml.tokens", G.Value_String, 2);
      Fixtures.String_Element (Builder, "<unk>");
      Fixtures.String_Element (Builder, [1 .. 2_048 => 'x']);
      Fixtures.End_Array (Builder);
      Assert (Loading (Builder) = E.Tokenizer_Invalid_Token_Text,
              "a token past the length limit was accepted");

      --  No tokenizer at all. A file may legitimately carry no tokenizer, but
      --  this engine cannot generate without one and says which is missing.
      Bare (Builder);
      With_Tokens (Builder);
      Assert (Loading (Builder) = E.Tokenizer_Missing_Model,
              "a file with no tokenizer model was accepted");

      --  A tokenizer this engine does not implement. Named rather than
      --  treated as absent: the difference is whether the reader looks for a
      --  missing key or a different program.
      Bare (Builder);
      Fixtures.Add_String (Builder, "tokenizer.ggml.model", "bpe");
      With_Tokens (Builder);
      Assert (Loading (Builder) = E.Tokenizer_Unsupported_Model,
              "an unsupported tokenizer model was accepted");

      --  A model that declares a tokenizer and no tokens.
      Bare (Builder);
      Fixtures.Add_String (Builder, "tokenizer.ggml.model", "llama");
      Assert (Loading (Builder) = E.Tokenizer_Missing_Tokens,
              "a tokenizer with no token list was accepted");

      Bare (Builder);
      Fixtures.Add_String (Builder, "tokenizer.ggml.model", "llama");
      With_Tokens (Builder);
      Fixtures.Begin_Array
        (Builder, "tokenizer.ggml.scores", G.Value_Int32, 3);
      for Index in 1 .. 3 loop
         Fixtures.Int32_Element (Builder, 0);
      end loop;
      Fixtures.End_Array (Builder);
      Assert (Loading (Builder) = E.Tokenizer_Invalid_Scores,
              "a score table of the wrong element type was accepted");

      Bare (Builder);
      Fixtures.Add_String (Builder, "tokenizer.ggml.model", "t5");
      With_Tokens (Builder);
      Fixtures.Add_U32 (Builder, "tokenizer.ggml.unknown_token_id", 0);
      Assert (Loading (Builder) = E.Tokenizer_Invalid_Scores,
              "a unigram vocabulary without scores was accepted");

      Bare (Builder);
      Fixtures.Add_String (Builder, "tokenizer.ggml.model", "llama");
      With_Tokens (Builder);
      Fixtures.Begin_Array
        (Builder, "tokenizer.ggml.token_type", G.Value_UInt32, 3);
      for Index in 1 .. 3 loop
         Fixtures.Integer_Element (Builder, G.Value_UInt32, 1);
      end loop;
      Fixtures.End_Array (Builder);
      Assert (Loading (Builder) = E.Tokenizer_Invalid_Token_Type,
              "a token-type table of the wrong element type was accepted");

      --  A unigram normalizer is a byte array with a bounded, aligned trie
      --  and a replacement pool. Wrong element types, short tables and an
      --  unaligned trie length are distinct hostile-file shapes.
      Bare (Builder);
      With_Unigram (Builder);
      Add_Charsmap (Builder, G.Value_UInt16, [1 => 0]);
      Assert (Loading (Builder) = E.Tokenizer_Invalid_Vocabulary,
              "a non-byte precompiled charsmap was accepted");

      Bare (Builder);
      With_Unigram (Builder);
      Add_Charsmap (Builder, G.Value_UInt8, [1 .. 7 => 0]);
      Assert (Loading (Builder) = E.Tokenizer_Invalid_Vocabulary,
              "a truncated precompiled charsmap was accepted");

      Bare (Builder);
      With_Unigram (Builder);
      Add_Charsmap (Builder, G.Value_UInt8, [2, 0, 0, 0, 0, 0, 0, 0]);
      Assert (Loading (Builder) = E.Tokenizer_Invalid_Vocabulary,
              "an unaligned precompiled charsmap trie was accepted");

      declare
         Image  : B.Byte_Array_Access;
         Item   : Containers.Container;
         Words  : Vocab.Vocabulary;
         Parse  : E.Error_Info;
         Status : E.Error_Info;
         Tokens : Vocab.Token_Array (1 .. 8);
         Last   : Natural;
      begin
         Bare (Builder);
         With_Unigram (Builder);
         Add_Charsmap
           (Builder, G.Value_UInt8, Replacing_A (Character'Pos ('Z')));
         Fixtures.Build (Builder, Image);
         Parse_Image (Image.all, Item, Parse);
         Vocab.Load (Words, Item, Status => Status);
         Assert (E.Is_Ok (Status), "a minimal valid precompiled charsmap was refused");
         Vocab.Encode (Words, "ab", False, False, Tokens, Last, Status);
         Assert (E.Is_Ok (Status) and then Last = 2
                 and then Natural (Tokens (1)) = 0 and then Natural (Tokens (2)) = 2,
                 "a charsmap did not replace its matched prefix and preserve the rest");
         Vocab.Close (Words);
         Containers.Close (Item);
         B.Free (Image);
      end;

      declare
         Image  : B.Byte_Array_Access;
         Item   : Containers.Container;
         Words  : Vocab.Vocabulary;
         Parse  : E.Error_Info;
         Status : E.Error_Info;
         Tokens : Vocab.Token_Array (1 .. 8);
         Last   : Natural;
      begin
         Bare (Builder);
         Fixtures.Add_String (Builder, "tokenizer.ggml.model", "t5");
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.tokens", G.Value_String, 3);
         Fixtures.String_Element (Builder, "<unk>");
         Fixtures.String_Element (Builder, "a");
         Fixtures.String_Element (Builder, "b");
         Fixtures.End_Array (Builder);
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.scores", G.Value_Float32, 3);
         Fixtures.Float_Element (Builder, 0.0);
         Fixtures.Float_Element (Builder, -1.0);
         Fixtures.Float_Element (Builder, -1.0);
         Fixtures.End_Array (Builder);
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.token_type", G.Value_Int32, 3);
         Fixtures.Int32_Element (Builder, 2);
         Fixtures.Int32_Element (Builder, 4);
         Fixtures.Int32_Element (Builder, 1);
         Fixtures.End_Array (Builder);
         Fixtures.Add_U32 (Builder, "tokenizer.ggml.unknown_token_id", 0);
         Add_Charsmap
           (Builder, G.Value_UInt8, Replacing_A (Character'Pos ('Z')));
         Fixtures.Build (Builder, Image);
         Parse_Image (Image.all, Item, Parse);
         Vocab.Load (Words, Item, Status => Status);
         Assert (E.Is_Ok (Status), "the hand-written marker charsmap fixture was refused");
         Vocab.Encode (Words, "ab", False, False, Tokens, Last, Status);
         Assert (E.Is_Ok (Status) and then Last = 2
                 and then Natural (Tokens (1)) = 1 and then Natural (Tokens (2)) = 2,
                 "a user-defined token was rewritten by the unigram charsmap");
         Vocab.Close (Words);
         Containers.Close (Item);
         B.Free (Image);
      end;

      --  Everything sound, so the refusals above cannot come from a loader
      --  that refuses whatever it is given.
      Bare (Builder);
      Fixtures.Add_String (Builder, "tokenizer.ggml.model", "llama");
      With_Tokens (Builder);
      Assert (Loading (Builder) = E.No_Error,
              "a sound vocabulary was refused");

      --  Encoding, against that same sound vocabulary.
      declare
         Image  : B.Byte_Array_Access;
         Item   : Containers.Container;
         Words  : Vocab.Vocabulary;
         Parse  : E.Error_Info;
         Status : E.Error_Info;
         Tokens : Vocab.Token_Array (1 .. 32);
         Last   : Natural;
      begin
         Bare (Builder);
         Fixtures.Add_String (Builder, "tokenizer.ggml.model", "llama");
         With_Tokens (Builder);
         Fixtures.Build (Builder, Image);
         Parse_Image (Image.all, Item, Parse);
         Vocab.Load (Words, Item, Status => Status);
         Assert (E.Is_Ok (Status), "the sound vocabulary did not load");

         --  Text that is not UTF-8 is refused before it is tokenized, so no
         --  byte of it reaches the merge loop.
         Vocab.Encode
           (Words, "ab" & Character'Val (16#FF#) & Character'Val (16#FE#),
            False, False, Tokens, Last, Status);
         Assert (Status.Code = E.Tokenizer_Invalid_UTF8,
                 "input that is not UTF-8 was encoded: "
                 & E.Error_Code'Image (Status.Code));

         --  A buffer too small for the result is reported rather than
         --  overrun or quietly truncated.
         declare
            Cramped : Vocab.Token_Array (1 .. 1);
         begin
            Vocab.Encode
              (Words, "abababab", False, False, Cramped, Last, Status);
            Assert (Status.Code = E.Tokenizer_Buffer_Too_Small,
                    "a buffer too small for the tokens was accepted: "
                    & E.Error_Code'Image (Status.Code));
         end;

         --  Text past what the merge loop once held. The bound was on the
         --  whole text, sixty-five thousand code points, because a merge
         --  rescanned every pair; a prompt of thirteen thousand tokens was
         --  refused for it. Now the text is held as long as the caller's
         --  buffer, and a hundred thousand of one letter is a hundred
         --  thousand tokens.
         declare
            type Token_Room is access Vocab.Token_Array;
            procedure Free is new Ada.Unchecked_Deallocation
              (Vocab.Token_Array, Token_Room);

            Long : constant String (1 .. 100_000) := [others => 'a'];
            Room : Token_Room := new Vocab.Token_Array (1 .. 100_000);
         begin
            Vocab.Encode (Words, Long, False, False, Room.all, Last, Status);
            Assert (E.Is_Ok (Status),
                    "a long text was refused: "
                    & E.Error_Code'Image (Status.Code));
            Assert (Last = 100_000,
                    "a long text gave" & Natural'Image (Last) & " tokens");
            Vocab.Encode (Words, Long, False, False, Tokens, Last, Status);
            Assert (Status.Code = E.Tokenizer_Buffer_Too_Small,
                    "a long text past the buffer was not refused for it: "
                    & E.Error_Code'Image (Status.Code));
            Free (Room);
         end;

         --  And a long text that merges throughout, in a time a merge's
         --  logarithm allows: a vocabulary holding "ab", two hundred
         --  thousand letters of it, a hundred thousand merges. The scan
         --  this replaced read every pair a merge -- twenty thousand million
         --  comparisons here, minutes; the bound below is generous for the
         --  heap and far short of that.
         declare
            Pairs   : Vocab.Vocabulary;
            Image_2 : B.Byte_Array_Access;
            Item_2  : Containers.Container;
            type Token_Room is access Vocab.Token_Array;
            procedure Free is new Ada.Unchecked_Deallocation
              (Vocab.Token_Array, Token_Room);

            Text    : String (1 .. 200_000);
            Room    : Token_Room := new Vocab.Token_Array (1 .. 200_000);
            Started : constant Ada.Calendar.Time := Ada.Calendar.Clock;
            use type Ada.Calendar.Time;
         begin
            for Index in Text'Range loop
               Text (Index) := (if Index mod 2 = 1 then 'a' else 'b');
            end loop;

            Bare (Builder);
            Fixtures.Add_String (Builder, "tokenizer.ggml.model", "llama");
            Fixtures.Begin_Array
              (Builder, "tokenizer.ggml.tokens", G.Value_String, 4);
            Fixtures.String_Element (Builder, "<unk>");
            Fixtures.String_Element (Builder, "a");
            Fixtures.String_Element (Builder, "b");
            Fixtures.String_Element (Builder, "ab");
            Fixtures.End_Array (Builder);
            Fixtures.Build (Builder, Image_2);
            Parse_Image (Image_2.all, Item_2, Parse);
            Vocab.Load (Pairs, Item_2, Status => Status);
            Assert (E.Is_Ok (Status), "the pairing vocabulary did not load");

            Vocab.Encode (Pairs, Text, False, False, Room.all, Last, Status);
            Assert (E.Is_Ok (Status),
                    "a long merging text was refused: "
                    & E.Error_Code'Image (Status.Code));
            Assert (Last = 100_000,
                    "two hundred thousand letters of ""ab"" gave"
                    & Natural'Image (Last) & " tokens");
            Assert (Ada.Calendar.Clock - Started < 10.0,
                    "a hundred thousand merges took"
                    & Duration'Image (Ada.Calendar.Clock - Started)
                    & " s: the merge is scanning the text again");

            Free (Room);
            Vocab.Close (Pairs);
            Containers.Close (Item_2);
            B.Free (Image_2);
         end;

         --  And between pairs worth the same, the leftmost merges first, as
         --  the scan took it and as llama.cpp's queue does: "aba" through
         --  "ab" and "ba" of one score is "ab" then "a", not "a" then "ba".
         declare
            Ties    : Vocab.Vocabulary;
            Image_3 : B.Byte_Array_Access;
            Item_3  : Containers.Container;
         begin
            Bare (Builder);
            Fixtures.Add_String (Builder, "tokenizer.ggml.model", "llama");
            Fixtures.Begin_Array
              (Builder, "tokenizer.ggml.tokens", G.Value_String, 5);
            Fixtures.String_Element (Builder, "<unk>");
            Fixtures.String_Element (Builder, "a");
            Fixtures.String_Element (Builder, "b");
            Fixtures.String_Element (Builder, "ab");
            Fixtures.String_Element (Builder, "ba");
            Fixtures.End_Array (Builder);
            Fixtures.Build (Builder, Image_3);
            Parse_Image (Image_3.all, Item_3, Parse);
            Vocab.Load (Ties, Item_3, Status => Status);
            Assert (E.Is_Ok (Status), "the tying vocabulary did not load");

            Vocab.Encode (Ties, "aba", False, False, Tokens, Last, Status);
            Assert (E.Is_Ok (Status) and then Last = 2
                    and then Tokens (1) = 3 and then Tokens (2) = 1,
                    "of two pairs worth the same, the leftmost did not merge "
                    & "first");

            Vocab.Close (Ties);
            Containers.Close (Item_3);
            B.Free (Image_3);
         end;

         --  And a sound encode still works.
         Vocab.Encode (Words, "ab", False, False, Tokens, Last, Status);
         Assert (E.Is_Ok (Status),
                 "a sound encode failed: " & E.Error_Code'Image (Status.Code));
         Assert (Last > 0, "a sound encode produced no tokens");

         Vocab.Close (Words);
         Containers.Close (Item);
         B.Free (Image);
      end;
   end Tokenizer_Refusals_Report_Themselves;

   --  What a file source refuses to open, and what it refuses to read.
   --
   --  This is where a model path meets the filesystem, and every mandatory
   --  test reached it only through the command line with a fixture that was
   --  present, regular and small. So the refusals were never asked for: a
   --  path that is a directory, a file past the size a caller allows, and a
   --  read from a source that was never opened.
   procedure File_Source_Refuses_What_It_Cannot_Open
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Files renames Model_Runner.Byte_Sources.Files;

      Path   : constant String := "obj/filesource-sample.bin";
      Source : Files.File_Source;
      Status : E.Error_Info;
      Buffer : B.Byte_Array (1 .. 4);
   begin
      --  A small file to point at.
      declare
         Handle : Ada.Streams.Stream_IO.File_Type;
      begin
         Ada.Streams.Stream_IO.Create
           (Handle, Ada.Streams.Stream_IO.Out_File, Path);
         for Value of Ada.Streams.Stream_Element_Array'[1, 2, 3, 4, 5, 6, 7, 8]
         loop
            Ada.Streams.Stream_Element'Write
              (Ada.Streams.Stream_IO.Stream (Handle), Value);
         end loop;
         Ada.Streams.Stream_IO.Close (Handle);
      end;

      --  Nothing named at all.
      Files.Open (Source, "", Files.Mapping_Disabled, 0, Status);
      Assert (Status.Code = E.IO_Open_Failed,
              "an empty path was opened: " & E.Error_Code'Image (Status.Code));
      Assert (not Files.Is_Open (Source), "a refused open left a file open");

      --  A name nothing answers to.
      Files.Open
        (Source, "obj/filesource-absent.bin", Files.Mapping_Disabled, 0,
         Status);
      Assert (Status.Code = E.IO_Open_Failed,
              "an absent path was opened: " & E.Error_Code'Image (Status.Code));

      --  There, and not a file. Saying which is the difference between a
      --  caller learning they named a directory and being told the file
      --  could not be opened, which of a directory is not informative.
      Files.Open (Source, "obj", Files.Mapping_Disabled, 0, Status);
      Assert (Status.Code = E.IO_Not_A_Regular_File,
              "a directory was opened as a file: "
              & E.Error_Code'Image (Status.Code));

      --  Larger than the caller allows. Refused on the size the filesystem
      --  reports, before any of it is read.
      Files.Open (Source, Path, Files.Mapping_Disabled, 4, Status);
      Assert (Status.Code = E.IO_File_Too_Large,
              "a file past the caller's limit was opened: "
              & E.Error_Code'Image (Status.Code));

      --  Reading from a source that was never opened.
      Files.Read (Source, 0, Buffer, Status);
      Assert (Status.Code = E.IO_Read_Failed,
              "an unopened source was read: "
              & E.Error_Code'Image (Status.Code));

      --  At the limit, and unlimited, it opens and reads, so none of the
      --  refusals above is this file being unreadable.
      Files.Open (Source, Path, Files.Mapping_Disabled, 8, Status);
      Assert (E.Is_Ok (Status),
              "a file at the caller's limit was refused: "
              & E.Error_Code'Image (Status.Code));

      Files.Read (Source, 0, Buffer, Status);
      Assert (E.Is_Ok (Status), "the file did not read");
      Assert (Buffer = B.Byte_Array'[1, 2, 3, 4], "the file read wrongly");

      --  And a read that runs off the end is refused rather than served
      --  short, whatever the source holds.
      declare
         Past : B.Byte_Array (1 .. 4);
      begin
         Files.Read (Source, 6, Past, Status);
         Assert (E.Is_Error (Status),
                 "a read past the end of the file succeeded");
      end;

      Files.Close (Source);
      Ada.Directories.Delete_File (Path);
   end File_Source_Refuses_What_It_Cannot_Open;

   --  How large a vocabulary the tokenizer will take from a file.
   --
   --  The bound was there and nothing held it. The other two bounds the
   --  tokenizer carries -- how long one token may be, and how much text one
   --  call may encode -- are held elsewhere and are not repeated here.
   procedure Vocabulary_Size_Is_Bounded
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Vocab renames Model_Runner.Tokenizer;
      package Limits renames Model_Runner.Limits;

      procedure Write_Three (Builder : in out Fixtures.Builder) is
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
         Fixtures.Add_String (Builder, "tokenizer.ggml.model", "llama");
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.tokens", G.Value_String, 3);
         Fixtures.String_Element (Builder, "<unk>");
         Fixtures.String_Element (Builder, "a");
         Fixtures.String_Element (Builder, "b");
         Fixtures.End_Array (Builder);
      end Write_Three;

      --  Load a built container under the given bounds and report the code.
      function Loading
        (Builder : in out Fixtures.Builder;
         Bounds  : Limits.Model_Limits) return E.Error_Code
      is
         Image  : B.Byte_Array_Access;
         Item   : Containers.Container;
         Words  : Vocab.Vocabulary;
         Parse  : E.Error_Info;
         Status : E.Error_Info;
      begin
         Fixtures.Build (Builder, Image);
         Parse_Image (Image.all, Item, Parse);
         Assert (E.Is_Ok (Parse),
                 "the fixture container did not parse: "
                 & E.Error_Code'Image (Parse.Code));

         Vocab.Load (Words, Item, Bounds, Status);
         Containers.Close (Item);
         Vocab.Close (Words);
         B.Free (Image);
         return Status.Code;
      end Loading;

      Roomy : constant Limits.Model_Limits := Limits.Default_Model_Limits;
      Tight : Limits.Model_Limits := Limits.Default_Model_Limits;

      Builder : Fixtures.Builder;
   begin
      --  A vocabulary of nothing is not a vocabulary. Every token id a model
      --  could produce would be out of range in it.
      Fixtures.Reset (Builder);
      Fixtures.Add_String (Builder, "general.architecture", "llama");
      Fixtures.Add_String (Builder, "tokenizer.ggml.model", "llama");
      Fixtures.Begin_Array
        (Builder, "tokenizer.ggml.tokens", G.Value_String, 0);
      Fixtures.End_Array (Builder);
      Assert (Loading (Builder, Roomy) = E.Tokenizer_Vocabulary_Too_Large,
              "an empty vocabulary was accepted");

      --  And one past the configured bound, which is what stops a file
      --  naming a vocabulary larger than this machine should try to hold.
      Tight.Max_Vocabulary := 2;
      Write_Three (Builder);
      Assert (Loading (Builder, Tight) = E.Tokenizer_Vocabulary_Too_Large,
              "a vocabulary past the bound was accepted");

      --  At the bound it is accepted, so the refusal above is the bound
      --  doing its work rather than a vocabulary of this shape being
      --  refused for some other reason.
      Tight.Max_Vocabulary := 3;
      Write_Three (Builder);
      Assert (Loading (Builder, Tight) = E.No_Error,
              "a vocabulary at the bound was refused");
   end Vocabulary_Size_Is_Bounded;

   --  Every architecture refusal, reported by name.
   --
   --  A model file describes a shape, and this profile runs one shape. Eleven
   --  refusals say which way a file falls outside it, and none of them was
   --  named by a test. Distinguishing them is the point: "unsupported
   --  architecture" sends the reader to find another program, "invalid
   --  dimensions" says this file is inconsistent with itself.
   procedure Architecture_Refusals_Report_Themselves
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      --  Prepare a built container and report the diagnostic. A container
      --  with no tensors gets past the configuration and stops for want of
      --  them, so anything reported before that came from the configuration.
      function Outcome (Builder : in out Fixtures.Builder) return E.Error_Code
      is
         Image    : B.Byte_Array_Access;
         Item     : Containers.Container;
         Parse    : E.Error_Info;
         Status   : E.Error_Info;
         Result   : E.Error_Code;
         Prepared : Model_Runner.Llama.Model;
      begin
         Fixtures.Build (Builder, Image);
         Parse_Image (Image.all, Item, Parse);
         Assert (E.Is_Ok (Parse),
                 "the fixture container did not parse: "
                 & E.Error_Code'Image (Parse.Code));

         declare
            Copy   : aliased constant B.Byte_Array := Image.all;
            Source : Model_Runner.Byte_Sources.Memory.Buffer_Source
              (Copy'Access);
         begin
            Model_Runner.Llama.Prepare
              (Prepared, Item, Source, Status => Status);
            Result := Status.Code;
         end;

         Model_Runner.Llama.Close (Prepared, Status);
         Containers.Close (Item);
         B.Free (Image);
         return Result;
      end Outcome;

      --  A configuration this profile accepts, apart from what is added.
      --
      --  The widths are parameters rather than keys to be written over: a key
      --  written twice makes the container itself invalid, and the reader
      --  refuses it before the profile ever sees the shape.
      procedure Sound
        (Builder   : in out Fixtures.Builder;
         Embedding : Interfaces.Unsigned_32 := 8;
         Heads     : Interfaces.Unsigned_32 := 2) is
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
         Fixtures.Add_U32 (Builder, "llama.context_length", 16);
         Fixtures.Add_U32 (Builder, "llama.embedding_length", Embedding);
         Fixtures.Add_U32 (Builder, "llama.block_count", 2);
         Fixtures.Add_U32 (Builder, "llama.feed_forward_length", 12);
         Fixtures.Add_U32 (Builder, "llama.attention.head_count", Heads);

         --  A tokenizer too, because preparation loads one before it looks
         --  for tensors: without it every case here would stop at the
         --  tokenizer and none would reach the shape being tested.
         Fixtures.Add_String (Builder, "tokenizer.ggml.model", "llama");
         Fixtures.Begin_Array
           (Builder, "tokenizer.ggml.tokens", G.Value_String, 3);
         Fixtures.String_Element (Builder, "<unk>");
         Fixtures.String_Element (Builder, "a");
         Fixtures.String_Element (Builder, "b");
         Fixtures.End_Array (Builder);
      end Sound;

      Builder : Fixtures.Builder;
   begin
      --  Nothing says what the file is.
      Fixtures.Reset (Builder);
      Fixtures.Add_U32 (Builder, "llama.block_count", 2);
      Assert (Outcome (Builder) = E.Arch_Missing_Identifier,
              "a file naming no architecture was accepted");

      --  It says what it is, and it is not this.
      Fixtures.Reset (Builder);
      Fixtures.Add_String (Builder, "general.architecture", "rwkv7");
      Assert (Outcome (Builder) = E.Arch_Unsupported,
              "an architecture this profile does not run was accepted");

      --  A width that does not divide into heads. The head size is derived
      --  from it, so a remainder means the file describes a model this
      --  arithmetic cannot express.
      Sound (Builder, Embedding => 9);
      Assert (Outcome (Builder) = E.Arch_Invalid_Dimensions,
              "an embedding width that does not divide into heads was accepted");

      --  Heads that do not divide into key-value heads.
      Sound (Builder, Embedding => 12, Heads => 3);
      Fixtures.Add_U32 (Builder, "llama.attention.head_count_kv", 2);
      Assert (Outcome (Builder) = E.Arch_Invalid_Head_Counts,
              "head counts that do not divide were accepted");

      --  A layer's own key-value head count, as Jamba states one a layer,
      --  held to the same: none to all of the heads, and dividing them.
      for Bad in Interfaces.Integer_32'(-1) .. 3 loop
         if Bad not in 0 | 1 | 2 then
            Fixtures.Reset (Builder);
            Fixtures.Add_String (Builder, "general.architecture", "jamba");
            Fixtures.Add_U32 (Builder, "jamba.context_length", 16);
            Fixtures.Add_U32 (Builder, "jamba.embedding_length", 8);
            Fixtures.Add_U32 (Builder, "jamba.block_count", 2);
            Fixtures.Add_U32 (Builder, "jamba.feed_forward_length", 12);
            Fixtures.Add_U32 (Builder, "jamba.attention.head_count", 2);
            Fixtures.Begin_Array (Builder, "jamba.attention.head_count_kv", G.Value_Int32, 2);
            Fixtures.Int32_Element (Builder, 0);
            Fixtures.Int32_Element (Builder, Bad);
            Fixtures.End_Array (Builder);
            Assert (Outcome (Builder) = E.Arch_Invalid_Head_Counts,
                    "a layer's key-value head count of" & Bad'Image & " was accepted: "
                    & E.Error_Code'Image (Outcome (Builder)));
         end if;
      end loop;

      --  A rotary width that is not even. Rotary encoding works on pairs.
      Sound (Builder);
      Fixtures.Add_U32 (Builder, "llama.rope.dimension_count", 3);
      Assert (Outcome (Builder) = E.Arch_Invalid_Rope,
              "an odd rotary width was accepted");

      --  A rotary scaling that changes the position mapping in a way this
      --  does not compute. Yarn, llama3 and LongRoPE are read now, so the
      --  refusal is asserted about "dynamic", which is not.
      Sound (Builder);
      Fixtures.Add_String (Builder, "llama.rope.scaling.type", "dynamic");
      Assert (Outcome (Builder) = E.Arch_Unsupported_Rope_Scaling,
              "an unsupported rotary scaling was accepted");

      --  LongRoPE is its two factor tables: named without them, there is no
      --  stretch to apply, so it is refused rather than run as unscaled.
      Sound (Builder);
      Fixtures.Add_String (Builder, "llama.rope.scaling.type", "longrope");
      Assert (Outcome (Builder) = E.Arch_Unsupported_Rope_Scaling,
              "longrope named without its tables was accepted");

      --  Yarn reaches the tensors, as a sound configuration does.
      Sound (Builder);
      Fixtures.Add_String (Builder, "llama.rope.scaling.type", "yarn");
      Fixtures.Add_F32 (Builder, "llama.rope.scaling.factor", 4.0);
      Assert (Outcome (Builder) = E.Arch_Missing_Tensor,
              "a yarn-scaled model was refused rather than read");

      --  And LongRoPE named with its two tables is read rather than refused:
      --  a file carrying them reaches the tensors, as a yarn-scaled one does,
      --  since the tables are applied as any per-dimension factor table is.
      Sound (Builder);
      Fixtures.Add_String (Builder, "llama.rope.scaling.type", "longrope");
      Fixtures.Add_Tensor
        (Builder, "rope_factors_long.weight", [1 => 2], G.Type_F32,
         [1 .. 8 => 0]);
      Assert (Outcome (Builder) = E.Arch_Missing_Tensor,
              "a longrope model carrying its tables was refused rather "
              & "than read");

      --  A mixture of experts is read rather than refused: the
      --  configuration is sound and preparation goes on to want the router
      --  and the expert matrices. This asserted the refusal until the
      --  mixture was implemented.
      Sound (Builder);
      Fixtures.Add_U32 (Builder, "llama.expert_count", 8);
      Fixtures.Add_U32 (Builder, "llama.expert_used_count", 2);
      Assert (Outcome (Builder) = E.Arch_Missing_Tensor,
              "a mixture-of-experts model was refused rather than read");

      --  One of the two keys without the other describes no model: a count
      --  of experts says nothing about how many of them run.
      Sound (Builder);
      Fixtures.Add_U32 (Builder, "llama.expert_count", 8);
      Assert (Outcome (Builder) = E.GGUF_Missing_Metadata_Key,
              "an expert count with no used count was accepted");

      --  And running more experts than the model has is not a model.
      Sound (Builder);
      Fixtures.Add_U32 (Builder, "llama.expert_count", 4);
      Fixtures.Add_U32 (Builder, "llama.expert_used_count", 5);
      Assert (Outcome (Builder) = E.GGUF_Metadata_Out_Of_Range,
              "a model running more experts than it has was accepted");

      --  A shared expert is computed now: it runs for every position beside
      --  the chosen ones, out of the gate-up-down its tensors carry, so a
      --  file naming a count reaches the tensors rather than a refusal. The
      --  count is folded into that one block's width and read only to let it
      --  pass.
      Sound (Builder);
      Fixtures.Add_U32 (Builder, "llama.expert_count", 8);
      Fixtures.Add_U32 (Builder, "llama.expert_used_count", 2);
      Fixtures.Add_U32 (Builder, "llama.expert_shared_count", 1);
      Assert (Outcome (Builder) = E.Arch_Missing_Tensor,
              "a model with a shared expert was refused rather than read");

      --  The sigmoid gate is read now: it weights each chosen expert by its
      --  own logistic rather than its portion of a softmax, and being
      --  monotonic it chooses the same few, so a file that names it reaches
      --  the tensors. A gate that is neither one stays refused.
      Sound (Builder);
      Fixtures.Add_U32 (Builder, "llama.expert_count", 8);
      Fixtures.Add_U32 (Builder, "llama.expert_used_count", 2);
      Fixtures.Add_U32 (Builder, "llama.expert_gating_func", 2);
      Assert (Outcome (Builder) = E.Arch_Missing_Tensor,
              "a sigmoid-gated mixture was refused rather than read");

      Sound (Builder);
      Fixtures.Add_U32 (Builder, "llama.expert_count", 8);
      Fixtures.Add_U32 (Builder, "llama.expert_used_count", 2);
      Fixtures.Add_U32 (Builder, "llama.expert_gating_func", 3);
      Assert (Outcome (Builder) = E.Arch_Unsupported_Feature,
              "an unknown expert gate was accepted");

      --  Unnormalized expert weights are read now: the chosen few are left
      --  on the scale their gate gives them rather than put back to a sum of
      --  one, so a file that says so reaches the tensors rather than a
      --  refusal.
      Sound (Builder);
      Fixtures.Add_U32 (Builder, "llama.expert_count", 8);
      Fixtures.Add_U32 (Builder, "llama.expert_used_count", 2);
      Fixtures.Add_Bool (Builder, "llama.expert_weights_norm", False);
      Assert (Outcome (Builder) = E.Arch_Missing_Tensor,
              "a model with unnormalized expert weights was refused rather "
              & "than read");

      --  A sliding window is read rather than refused: the configuration is
      --  sound and preparation goes on to want the tensors, exactly as it
      --  does without one. This asserted the refusal until the window was
      --  implemented.
      Sound (Builder);
      Fixtures.Add_U32 (Builder, "llama.attention.sliding_window", 4);
      Assert (Outcome (Builder) = E.Arch_Missing_Tensor,
              "a sliding-window model was refused rather than read");

      --  A window is a count of positions, so zero is not one. Read through
      --  the same accessor that bounds every other count, which is what
      --  turns a nonsense value into a diagnostic rather than a subtraction
      --  that wraps.
      Sound (Builder);
      Fixtures.Add_U32 (Builder, "llama.attention.sliding_window", 0);
      Assert (Outcome (Builder) = E.GGUF_Metadata_Out_Of_Range,
              "a sliding window of no positions was accepted: "
              & E.Error_Code'Image (Outcome (Builder)));

      --  A sound configuration reaches the tensors and stops for want of
      --  them, which is what makes every refusal above a configuration one.
      Sound (Builder);
      Assert (Outcome (Builder) = E.Arch_Missing_Tensor,
              "a sound configuration did not reach the tensors");

      --  A tensor that is there and the wrong shape.
      Sound (Builder);
      Fixtures.Add_Tensor
        (Builder, "token_embd.weight", [4], G.Type_F32,
         Fixtures.Encode_F32 (Fixtures.Sequence (4, 1)));
      Assert (Outcome (Builder) = E.Arch_Invalid_Tensor_Shape,
              "an embedding tensor of the wrong shape was accepted");
   end Architecture_Refusals_Report_Themselves;

   --  A container that stops short, and tensors whose shape is not a shape.
   --
   --  Truncation is checked elsewhere at every byte offset, but only for
   --  producing some diagnostic. These check which one: a file that ends
   --  inside a field is truncated, a rank of zero or past the limit is an
   --  invalid rank, and an extent of zero is an invalid dimension. A reader
   --  that answered "truncated" to all three would pass the other test.
   procedure Shape_Refusals_Report_Themselves
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      --  Parse a prefix of a sound container.
      function Cut_At (Length : B.Byte_Count) return E.Error_Code is
         Image  : B.Byte_Array_Access;
         Item   : Containers.Container;
         Status : E.Error_Info;
         Result : E.Error_Code;
      begin
         Build_Valid (Image);
         Parse_Image
           (Image.all (Image.all'First .. Image.all'First + Length - 1),
            Item, Status);
         Result := Status.Code;
         Containers.Close (Item);
         B.Free (Image);
         return Result;
      end Cut_At;

      --  Build a container carrying one tensor of the given shape.
      function Shaped (Dimensions : Fixtures.Dimension_List) return E.Error_Code
      is
         Builder : Fixtures.Builder;
         Image   : B.Byte_Array_Access;
         Item    : Containers.Container;
         Status  : E.Error_Info;
         Result  : E.Error_Code;
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
         Fixtures.Add_Tensor
           (Builder, "weight", Dimensions, G.Type_F32,
            Fixtures.Encode_F32 (Fixtures.Sequence (4, 1)));
         Fixtures.Build (Builder, Image);

         Parse_Image (Image.all, Item, Status);
         Result := Status.Code;
         Containers.Close (Item);
         B.Free (Image);
         return Result;
      end Shaped;
   begin
      --  Inside the magic, inside the header, and part way through the body.
      --  Every one of them ends in a field the reader was reading.
      Assert (Cut_At (2) = E.GGUF_Truncated,
              "a file ending inside the magic was not reported as truncated: "
              & E.Error_Code'Image (Cut_At (2)));
      Assert (Cut_At (12) = E.GGUF_Truncated,
              "a file ending inside the header was not reported as truncated: "
              & E.Error_Code'Image (Cut_At (12)));
      Assert (Cut_At (40) = E.GGUF_Truncated,
              "a file ending inside the metadata was not reported as"
              & " truncated: " & E.Error_Code'Image (Cut_At (40)));

      --  A rank past what the reader accepts. Four is the limit, so five is
      --  one too many rather than an arbitrary large number.
      Assert (Shaped ([2, 1, 1, 1, 1]) = E.GGUF_Invalid_Tensor_Rank,
              "a tensor of rank five was accepted: "
              & E.Error_Code'Image (Shaped ([2, 1, 1, 1, 1])));

      --  An extent of zero. The tensor would hold nothing and every stride
      --  computed from it would be meaningless.
      Assert (Shaped ([4, 0]) = E.GGUF_Invalid_Tensor_Dimension,
              "a tensor with an extent of zero was accepted: "
              & E.Error_Code'Image (Shaped ([4, 0])));

      --  A tensor past sixteen gigabytes is a shape the reader takes:
      --  Qwen4's n-gram table in BF16 is 41 GB, and was refused as an
      --  unusable dimension. The file here is too short to hold it, which
      --  the reader may say -- but not of the shape.
      Assert (Shaped ([128, 80_000_000]) /= E.GGUF_Invalid_Tensor_Dimension,
              "a 41 GB tensor was refused as an unusable dimension");

      --  A shape the reader accepts, so none of the above can come from a
      --  reader that refuses every tensor.
      Assert (Shaped ([4]) = E.No_Error,
              "a sound tensor shape was refused: "
              & E.Error_Code'Image (Shaped ([4])));
   end Shape_Refusals_Report_Themselves;

   --  Refusals that can only be reached by writing a sound file and then
   --  making one field wrong.
   --
   --  The builder writes correct containers by construction, so a type code
   --  the format does not define, a tensor placed off its alignment, and two
   --  tensors sharing bytes cannot be built -- only edited in afterwards. The
   --  builder records where it put each field and the test asks for the
   --  position by name, so this does not become a table of byte offsets that
   --  rots the moment the layout moves.
   procedure Edited_Fields_Report_Themselves
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      --  Build a container with two tensors and one array, then hand the
      --  caller the image and the builder that knows where things are.
      procedure Written
        (Builder : in out Fixtures.Builder;
         Image   : out B.Byte_Array_Access) is
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
         Fixtures.Begin_Array
           (Builder, "fixture.list", G.Value_Int32, 2);
         Fixtures.Int32_Element (Builder, 1);
         Fixtures.Int32_Element (Builder, 2);
         Fixtures.End_Array (Builder);
         Fixtures.Add_Tensor
           (Builder, "first.weight", [4], G.Type_F32,
            Fixtures.Encode_F32 (Fixtures.Sequence (4, 1)));
         Fixtures.Add_Tensor
           (Builder, "second.weight", [4], G.Type_F32,
            Fixtures.Encode_F32 (Fixtures.Sequence (4, 2)));
         Fixtures.Build (Builder, Image);
      end Written;

      --  Parse an edited image and report the code.
      function Reading (Image : B.Byte_Array) return E.Error_Code is
         Item   : Containers.Container;
         Status : E.Error_Info;
         Result : E.Error_Code;
      begin
         Parse_Image (Image, Item, Status);
         Result := Status.Code;
         Containers.Close (Item);
         return Result;
      end Reading;

      Builder : Fixtures.Builder;
      Image   : B.Byte_Array_Access;
      Where   : B.Byte_Count;
   begin
      --  Unedited, the container is sound. Everything below is one field
      --  away from this.
      Written (Builder, Image);
      Assert (Reading (Image.all) = E.No_Error,
              "the unedited fixture was refused: "
              & E.Error_Code'Image (Reading (Image.all)));
      B.Free (Image);

      --  A metadata value type the format does not define.
      Written (Builder, Image);
      Where := Fixtures.Field_Position
        (Builder, Fixtures.Metadata_Value_Type, Owner => 1);
      Assert (Where > 0, "the builder recorded no metadata value type");
      Fixtures.Poke_U32 (Image.all, Where, 4_000);
      Assert (Reading (Image.all) = E.GGUF_Unknown_Value_Type,
              "an undefined value type was accepted");
      B.Free (Image);

      --  An array element type that names nothing is an unknown value type,
      --  the same answer as for a value. The separate array diagnostic is for
      --  an element type the format defines and an array may not hold: an
      --  array of arrays, which has no length the reader could trust.
      Written (Builder, Image);
      Where := Fixtures.Field_Position
        (Builder, Fixtures.Array_Element_Type, Owner => 2);
      Assert (Where > 0, "the builder recorded no array element type");
      Fixtures.Poke_U32 (Image.all, Where, 4_000);
      Assert (Reading (Image.all) = E.GGUF_Unknown_Value_Type,
              "an undefined array element type was accepted");
      B.Free (Image);

      Written (Builder, Image);
      Where := Fixtures.Field_Position
        (Builder, Fixtures.Array_Element_Type, Owner => 2);
      Fixtures.Poke_U32 (Image.all, Where, G.Value_Code (G.Value_Array));
      Assert (Reading (Image.all) = E.GGUF_Invalid_Array_Element_Type,
              "an array of arrays was accepted");
      B.Free (Image);

      --  A tensor type the format does not define.
      Written (Builder, Image);
      Where := Fixtures.Field_Position
        (Builder, Fixtures.Tensor_Format, Owner => 1);
      Assert (Where > 0, "the builder recorded no tensor format");
      Fixtures.Poke_U32 (Image.all, Where, 4_000);
      Assert (Reading (Image.all) = E.GGUF_Unknown_Tensor_Type,
              "an undefined tensor type was accepted");
      B.Free (Image);

      --  A tensor that does not start on the alignment. Every offset in the
      --  data section is relative to it, so one tensor off the grid means the
      --  reader and the writer disagree about where the data begins.
      Written (Builder, Image);
      Where := Fixtures.Field_Position
        (Builder, Fixtures.Tensor_Offset, Owner => 2);
      Assert (Where > 0, "the builder recorded no tensor offset");
      Fixtures.Poke_U64 (Image.all, Where, 1);
      Assert (Reading (Image.all) = E.GGUF_Tensor_Offset_Misaligned,
              "a tensor off the alignment was accepted");
      B.Free (Image);

      --  Two tensors over the same bytes. Each is inside the file and the
      --  pair is still impossible.
      Written (Builder, Image);
      Where := Fixtures.Field_Position
        (Builder, Fixtures.Tensor_Offset, Owner => 2);
      Fixtures.Poke_U64 (Image.all, Where, 0);
      Assert (Reading (Image.all) = E.GGUF_Tensor_Overlap,
              "two tensors sharing bytes were accepted");
      B.Free (Image);
   end Edited_Fields_Report_Themselves;

   --  What a tensor view refuses about a shape it is asked to take.
   --
   --  A view is the only thing standing between a shape a file declared and
   --  an index into a buffer, so each way a shape can be impossible has its
   --  own answer: no shape at all, a quantized row that is not whole blocks,
   --  a format this build cannot decode, a buffer too small for the shape,
   --  and a multiply whose operand does not match.
   procedure View_Refusals_Report_Themselves
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Tensors renames Model_Runner.Tensors;

      Room   : B.Byte_Array_Access := new B.Byte_Array (1 .. 4_096);
      Made   : Tensors.View;
      Status : E.Error_Info;

      --  Build a view and report the code.
      function Shaped
        (Format  : G.Tensor_Type;
         Rows    : N.Element_Count;
         Columns : N.Element_Count;
         Offset  : B.Byte_Count := 0) return E.Error_Code
      is
         Outcome : E.Error_Info;
         Ignored : Tensors.View;
      begin
         Tensors.Make (Format, Rows, Columns, Room, Offset, Ignored, Outcome);
         return Outcome.Code;
      end Shaped;
   begin
      Room.all := [others => 0];

      --  A shape with nothing in it.
      Assert (Shaped (G.Type_F32, 0, 4) = E.Tensor_Invalid_Shape,
              "a view with no rows was made: "
              & E.Error_Code'Image (Shaped (G.Type_F32, 0, 4)));
      Assert (Shaped (G.Type_F32, 4, 0) = E.Tensor_Invalid_Shape,
              "a view with no columns was made");

      --  A quantized row that is not a whole number of blocks. Q8_0 works
      --  thirty-two elements at a time, so twenty is half a block short.
      Assert (Shaped (G.Type_Q8_0, 1, 20) = E.Tensor_Block_Misaligned,
              "a quantized row that is not whole blocks was made: "
              & E.Error_Code'Image (Shaped (G.Type_Q8_0, 1, 20)));

      --  A format this build does not decode. The container may carry it and
      --  the engine still cannot run it, and the two are different refusals.
      --
      --  Q8_1 rather than one of the formats that were once refused here:
      --  it is an intermediate ggml uses inside its own dot products and not
      --  a way weights are stored, so it is the one entry in the table least
      --  likely to be implemented and take this check with it.
      Assert (Shaped (G.Type_Q8_1, 1, 32) = E.Tensor_Format_Unsupported,
              "a view over an undecodable format was made: "
              & E.Error_Code'Image (Shaped (G.Type_Q8_1, 1, 32)));

      --  A shape that does not fit the buffer it is placed in.
      Assert (Shaped (G.Type_F32, 1_000, 1_000) = E.Tensor_Out_Of_Bounds,
              "a view past the end of its buffer was made: "
              & E.Error_Code'Image (Shaped (G.Type_F32, 1_000, 1_000)));

      --  A shape that fits is made, so none of the above can come from a
      --  constructor that refuses everything.
      Tensors.Make (G.Type_F32, 4, 8, Room, 0, Made, Status);
      Assert (E.Is_Ok (Status),
              "a sound shape was refused: " & E.Error_Code'Image (Status.Code));
      Assert (Tensors.Is_Present (Made), "a made view says it is not present");

      --  And a multiply whose operand does not match the shape.
      declare
         Vector : constant N.Real_Array (1 .. 3) := [others => 0.0];
         Target : N.Real_Array (1 .. 4) := [others => 0.0];
         Outcome : E.Error_Info;
      begin
         Tensors.Mat_Vec (Made, Vector, Target, Outcome);
         Assert (Outcome.Code = E.Tensor_Shape_Mismatch,
                 "a vector of the wrong length was multiplied: "
                 & E.Error_Code'Image (Outcome.Code));

         declare
            Right : constant N.Real_Array (1 .. 8) := [others => 1.0];
         begin
            Tensors.Mat_Vec (Made, Right, Target, Outcome);
            Assert (E.Is_Ok (Outcome),
                    "a matching multiply was refused: "
                    & E.Error_Code'Image (Outcome.Code));
         end;
      end;

      B.Free (Room);
   end View_Refusals_Report_Themselves;

   --  What the UTF-8 validator must refuse, and what it must not.
   --
   --  Everything the program says about text safety rests on this: a metadata
   --  string, a token, a prompt file and a chat template are each accepted
   --  only if this says they are valid. Nothing exercised it directly.
   --
   --  The refusals that matter are the ones a length check alone would let
   --  through. An overlong encoding spells a character the short way round --
   --  C0 80 is a NUL wearing two bytes -- and a validator that accepts one
   --  lets a byte past every check that looked for it in its ordinary form.
   procedure UTF8_Refuses_What_It_Must
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package UTF8 renames Model_Runner.UTF8;

      --  A string from byte values, so the test says what it means.
      function Bytes (Values : B.Byte_Array) return String is
         Result : String (1 .. Values'Length);
         At_Index : Natural := 0;
      begin
         for Value of Values loop
            At_Index := At_Index + 1;
            Result (At_Index) := Character'Val (Value);
         end loop;
         return Result;
      end Bytes;
   begin
      --  Accepted: the four lengths, at their boundaries.
      Assert (UTF8.Is_Valid (""), "the empty string was refused");
      Assert (UTF8.Is_Valid ("hello"), "ASCII was refused");
      Assert (UTF8.Is_Valid (Bytes ([16#C2#, 16#80#])),
              "the shortest two-byte sequence was refused");
      Assert (UTF8.Is_Valid (Bytes ([16#DF#, 16#BF#])),
              "the longest two-byte sequence was refused");
      Assert (UTF8.Is_Valid (Bytes ([16#E0#, 16#A0#, 16#80#])),
              "the shortest three-byte sequence was refused");
      Assert (UTF8.Is_Valid (Bytes ([16#EF#, 16#BF#, 16#BF#])),
              "the longest three-byte sequence was refused");
      Assert (UTF8.Is_Valid (Bytes ([16#F0#, 16#90#, 16#80#, 16#80#])),
              "the shortest four-byte sequence was refused");
      Assert (UTF8.Is_Valid (Bytes ([16#F4#, 16#8F#, 16#BF#, 16#BF#])),
              "U+10FFFF was refused");

      --  Overlong forms, one for each length that has them.
      Assert (not UTF8.Is_Valid (Bytes ([16#C0#, 16#80#])),
              "an overlong NUL was accepted");
      Assert (not UTF8.Is_Valid (Bytes ([16#C1#, 16#BF#])),
              "an overlong two-byte form was accepted");
      Assert (not UTF8.Is_Valid (Bytes ([16#E0#, 16#9F#, 16#BF#])),
              "an overlong three-byte form was accepted");
      Assert (not UTF8.Is_Valid (Bytes ([16#F0#, 16#8F#, 16#BF#, 16#BF#])),
              "an overlong four-byte form was accepted");

      --  Surrogates, which UTF-8 may not carry however they are spelled.
      Assert (not UTF8.Is_Valid (Bytes ([16#ED#, 16#A0#, 16#80#])),
              "a high surrogate was accepted");
      Assert (not UTF8.Is_Valid (Bytes ([16#ED#, 16#BF#, 16#BF#])),
              "a low surrogate was accepted");

      --  Past the last code point.
      Assert (not UTF8.Is_Valid (Bytes ([16#F4#, 16#90#, 16#80#, 16#80#])),
              "a code point above U+10FFFF was accepted");
      Assert (not UTF8.Is_Valid (Bytes ([16#F5#, 16#80#, 16#80#, 16#80#])),
              "a lead byte above F4 was accepted");

      --  Structure: a continuation on its own, a lead with none, and a
      --  sequence interrupted by something that is not a continuation.
      Assert (not UTF8.Is_Valid (Bytes ([16#80#])),
              "a continuation byte alone was accepted");
      Assert (not UTF8.Is_Valid (Bytes ([16#E2#, 16#82#])),
              "a truncated three-byte sequence was accepted");
      Assert (not UTF8.Is_Valid (Bytes ([16#E2#, 16#41#, 16#AC#])),
              "a sequence interrupted by ASCII was accepted");

      --  What a backspace takes back is the last character, not the last
      --  byte; and a hidden prompt shows a star a character.
      declare
         Euro : constant String := Bytes ([16#E2#, 16#82#, 16#AC#]);
         Ae   : constant String := Bytes ([16#C3#, 16#A6#]);
      begin
         Assert (UTF8.Last_Character_First ("ab") = 2,
                 "a backspace after ASCII took more than its byte");
         Assert (UTF8.Last_Character_First ("a" & Ae) = 2,
                 "a backspace after a two-byte character took a byte");
         Assert (UTF8.Last_Character_First (Ae & Euro) = 3,
                 "a backspace after a three-byte character took a byte");
         Assert (UTF8.Last_Character_First (Euro) = 1,
                 "a lone character was not taken back whole");
         Assert (UTF8.Begins_Character ('a')
                 and then UTF8.Begins_Character (Ae (Ae'First))
                 and then not UTF8.Begins_Character (Ae (Ae'Last)),
                 "a star was counted for a continuation byte, or not for a "
                 & "character's first");
      end;

      --  A prefix is safe up to a sequence that more bytes could complete,
      --  and no further. This is what keeps a partial character out of the
      --  output when a token boundary falls inside one.
      declare
         Whole : constant String := Bytes ([16#E2#, 16#82#, 16#AC#]);
      begin
         Assert (UTF8.Safe_Prefix_Length (Whole) = 3,
                 "a complete sequence was withheld");
         Assert (UTF8.Safe_Prefix_Length (Whole (1 .. 2)) = 0,
                 "a sequence cut short was released");
         Assert (UTF8.Safe_Prefix_Length ("ab" & Whole (1 .. 1)) = 2,
                 "the text before a cut sequence was withheld with it");
         Assert (UTF8.Safe_Prefix_Length ("abc") = 3,
                 "plain text was withheld");
         --  A byte that can never be well-formed is released, and a cut
         --  sequence after it is still withheld, not released with it.
         Assert (UTF8.Safe_Prefix_Length (Bytes ([16#FF#]) & "a" & Whole (1 .. 2)) = 2,
                 "a cut sequence after a malformed byte was released");
         Assert (UTF8.Safe_Prefix_Length (Bytes ([16#FF#]) & "a") = 2,
                 "a malformed byte was withheld");
         --  Repaired: each byte no sequence takes is the replacement
         --  character, and text that was UTF-8 is as it was.
         Assert (UTF8.Repaired ("a" & Whole & "b") = "a" & Whole & "b", "valid text was changed");
         Assert (UTF8.Repaired ("a" & Whole (1 .. 2)) = "a" & Bytes ([16#EF#, 16#BF#, 16#BD#, 16#EF#, 16#BF#, 16#BD#]),
                 "a cut sequence was not replaced byte for byte");
         Assert (UTF8.Repaired (Bytes ([16#80#]) & "x") = Bytes ([16#EF#, 16#BF#, 16#BD#]) & "x",
                 "a stray continuation was not replaced");
      end;

      --  Counting is by code point, not by byte.
      Assert (UTF8.Code_Point_Count ("abc") = 3, "ASCII counted wrongly");
      Assert (UTF8.Code_Point_Count (Bytes ([16#E2#, 16#82#, 16#AC#])) = 1,
              "a three-byte character counted as more than one");
   end UTF8_Refuses_What_It_Must;

   --  Every string of up to three bytes, against the rule as the standard
   --  states it.
   --
   --  The cases above are the ones a careful reader writes down: an overlong
   --  form of each length, a surrogate, a code point past the last. They are
   --  the right cases and they were chosen by somebody who knew what to look
   --  for. This decides the same question a different way -- the well-formed
   --  byte sequences are a table in the Unicode standard, and that table
   --  written out as a scanner is a second opinion that no amount of care
   --  about examples can give.
   procedure UTF8_Agrees_With_The_Table
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package UTF8 renames Model_Runner.UTF8;

      subtype Octet is Natural range 0 .. 255;

      --  Unicode 15, table 3-7, written from the table rather than from the
      --  validator -- which is the whole point of having it here. A string
      --  is well formed when it is a run of well-formed sequences with
      --  nothing left over, so this scans rather than deciding one
      --  character.
      --
      --  Written flat, without inner functions closing over the string: at
      --  sixteen million calls the up-level references cost more than the
      --  work they tidy.
      function Well_Formed (Item : String) return Boolean is
         Index : Natural := Item'First;
         Left  : Natural;
         Lead  : Octet;
         B1    : Octet;
         B2    : Octet;
         B3    : Octet;
      begin
         while Index <= Item'Last loop
            Left := Item'Last - Index + 1;
            Lead := Character'Pos (Item (Index));

            if Lead <= 16#7F# then
               Index := Index + 1;

            elsif Lead in 16#C2# .. 16#DF# then
               if Left < 2 then
                  return False;
               end if;
               B1 := Character'Pos (Item (Index + 1));
               if B1 not in 16#80# .. 16#BF# then
                  return False;
               end if;
               Index := Index + 2;

            elsif Lead in 16#E0# .. 16#EF# then
               if Left < 3 then
                  return False;
               end if;
               B1 := Character'Pos (Item (Index + 1));
               B2 := Character'Pos (Item (Index + 2));

               if B2 not in 16#80# .. 16#BF# then
                  return False;
               end if;

               --  The second byte is where the overlong forms and the
               --  surrogates are excluded, and each lead has its own range.
               if Lead = 16#E0# then
                  if B1 not in 16#A0# .. 16#BF# then
                     return False;
                  end if;
               elsif Lead = 16#ED# then
                  if B1 not in 16#80# .. 16#9F# then
                     return False;
                  end if;
               elsif B1 not in 16#80# .. 16#BF# then
                  return False;
               end if;

               Index := Index + 3;

            elsif Lead in 16#F0# .. 16#F4# then
               if Left < 4 then
                  return False;
               end if;
               B1 := Character'Pos (Item (Index + 1));
               B2 := Character'Pos (Item (Index + 2));
               B3 := Character'Pos (Item (Index + 3));

               if B2 not in 16#80# .. 16#BF#
                 or else B3 not in 16#80# .. 16#BF#
               then
                  return False;
               end if;

               if Lead = 16#F0# then
                  if B1 not in 16#90# .. 16#BF# then
                     return False;
                  end if;
               elsif Lead = 16#F4# then
                  if B1 not in 16#80# .. 16#8F# then
                     return False;
                  end if;
               elsif B1 not in 16#80# .. 16#BF# then
                  return False;
               end if;

               Index := Index + 4;

            else
               return False;
            end if;
         end loop;

         return True;
      end Well_Formed;

      --  One buffer, written into rather than built, because sixteen million
      --  strings is enough work without allocating each of them.
      Item : String (1 .. 3) := [others => ' '];

      Checked  : Natural := 0;
      Accepted : Natural := 0;

      procedure Compare (Length : Positive) is
         Says : constant Boolean := UTF8.Is_Valid (Item (1 .. Length));
         Rule : constant Boolean := Well_Formed (Item (1 .. Length));
      begin
         Checked := Checked + 1;
         if Says then
            Accepted := Accepted + 1;
         end if;

         if Says /= Rule then
            Assert (False,
                    "on" & Natural'Image (Length) & " bytes"
                    & Natural'Image (Character'Pos (Item (1)))
                    & (if Length > 1
                       then Natural'Image (Character'Pos (Item (2))) else "")
                    & (if Length > 2
                       then Natural'Image (Character'Pos (Item (3))) else "")
                    & ": the validator says " & Boolean'Image (Says)
                    & " and the table says " & Boolean'Image (Rule));
         end if;
      end Compare;
   begin
      for First in Octet loop
         Item (1) := Character'Val (First);
         Compare (1);

         for Second in Octet loop
            Item (2) := Character'Val (Second);
            Compare (2);

            for Third in Octet loop
               Item (3) := Character'Val (Third);
               Compare (3);
            end loop;
         end loop;
      end loop;

      Assert (Checked = 256 + 65_536 + 16_777_216,
              "not every string was tried:" & Natural'Image (Checked));

      --  Counted from the table rather than from the run. One byte: the 128
      --  ASCII values. Two: 30 * 64 two-byte sequences, plus ASCII twice.
      --  Three: the three-byte sequences, plus ASCII beside a two-byte
      --  sequence either way round, plus ASCII three times.
      declare
         Two_Byte   : constant Natural := 30 * 64;
         Three_Byte : constant Natural :=
           32 * 64 + 12 * 64 * 64 + 32 * 64 + 2 * 64 * 64;
      begin
         Assert (Accepted = 128
                   + (Two_Byte + 128 * 128)
                   + (Three_Byte + 128 * Two_Byte + Two_Byte * 128
                      + 128 * 128 * 128),
                 "the number accepted is" & Natural'Image (Accepted)
                 & ", which is not what the table counts");
      end;
   end UTF8_Agrees_With_The_Table;

   --  Every piece the streaming decoder hands out is itself valid UTF-8.
   --
   --  Generated text reaches the reader one token at a time and each piece is
   --  written as it arrives. A model emits a character outside ASCII one byte
   --  per token, through byte-fallback tokens, so a piece that ended half way
   --  through one would put a broken byte on the terminal before the rest of
   --  the character existed. Checking the finished text says nothing about
   --  this: the whole is valid either way.
   --
   --  The vocabulary here is built for the question. The fixture model's
   --  tokens are all ASCII, so no character can span two of them and the
   --  holding-back logic never runs -- a test over that vocabulary passes
   --  whatever the decoder does.
   procedure Streamed_Pieces_Are_Whole_Characters
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Vocab renames Model_Runner.Tokenizer;

      State : Interfaces.Unsigned_64 := 6_364_136_223_846_793_005;

      function Draw (Bound : Positive) return Natural is
      begin
         State := State xor Interfaces.Shift_Left (State, 13);
         State := State xor Interfaces.Shift_Right (State, 7);
         State := State xor Interfaces.Shift_Left (State, 17);
         return Natural (State mod Interfaces.Unsigned_64 (Bound));
      end Draw;

      Builder : Fixtures.Builder;
      Image   : B.Byte_Array_Access;
      Item    : Containers.Container;
      Words   : Vocab.Vocabulary;
      Parse   : E.Error_Info;
      Status  : E.Error_Info;

      --  The three bytes of U+20AC, one per token, and two ordinary ones.
      Byte_Tokens : constant := 3;
      Total       : constant := 5;

      Pieces   : Natural := 0;
      Nonempty : Natural := 0;
   begin
      Fixtures.Reset (Builder);
      Fixtures.Add_String (Builder, "general.architecture", "llama");
      Fixtures.Add_String (Builder, "tokenizer.ggml.model", "llama");

      Fixtures.Begin_Array
        (Builder, "tokenizer.ggml.tokens", G.Value_String, Total);
      Fixtures.String_Element (Builder, "<0xE2>");
      Fixtures.String_Element (Builder, "<0x82>");
      Fixtures.String_Element (Builder, "<0xAC>");
      Fixtures.String_Element (Builder, "a");
      Fixtures.String_Element (Builder, "b");
      Fixtures.End_Array (Builder);

      --  Six is the byte class. Without it these are ordinary tokens whose
      --  text happens to look like <0xE2>, and nothing is ever split.
      Fixtures.Begin_Array
        (Builder, "tokenizer.ggml.token_type", G.Value_Int32, Total);
      for Index in 1 .. Byte_Tokens loop
         Fixtures.Int32_Element (Builder, 6);
      end loop;
      Fixtures.Int32_Element (Builder, 1);
      Fixtures.Int32_Element (Builder, 1);
      Fixtures.End_Array (Builder);

      Fixtures.Build (Builder, Image);
      Parse_Image (Image.all, Item, Parse);
      Assert (E.Is_Ok (Parse),
              "the byte-token fixture did not parse: "
              & E.Error_Code'Image (Parse.Code));

      Vocab.Load (Words, Item, Status => Status);
      Assert (E.Is_Ok (Status),
              "the byte-token vocabulary did not load: "
              & E.Error_Code'Image (Status.Code));

      --  A whole character, decoded one byte at a time, arrives in one piece
      --  rather than three. This is the case the property is about, so it is
      --  checked directly before generating anything.
      declare
         Stream : Vocab.Decoder;
         First  : constant String := Vocab.Push (Stream, Words, 0);
         Second : constant String := Vocab.Push (Stream, Words, 1);
         Third  : constant String := Vocab.Push (Stream, Words, 2);
      begin
         Vocab.Reset (Stream);
         Assert (First = "" and then Second = "",
                 "a character was handed out before it was complete");
         Assert (Third = Character'Val (16#E2#) & Character'Val (16#82#)
                 & Character'Val (16#AC#),
                 "the completed character was not handed out whole");
      end;

      --  Sequences a working model produces: ordinary tokens and whole
      --  characters, never a stray continuation byte. That restriction is the
      --  point rather than a convenience. A byte that cannot begin a valid
      --  character is released as it stands, deliberately -- withholding it
      --  would wait for a completion that can never come -- so the property
      --  being checked here is about text that is valid once assembled, which
      --  is what a model that works produces.
      for Case_Number in 1 .. 2_000 loop
         declare
            Units  : constant Natural := 1 + Draw (6);
            Stream : Vocab.Decoder;

            --  Hand one token to the decoder and hold it to the property.
            procedure Give (Token : Natural) is
               Part : constant String :=
                 Vocab.Push (Stream, Words, Vocab.Token_Id (Token));
            begin
               Pieces := Pieces + 1;
               if Part'Length > 0 then
                  Nonempty := Nonempty + 1;
               end if;

               Assert (Model_Runner.UTF8.Is_Valid (Part),
                       "case" & Natural'Image (Case_Number)
                       & " handed out a piece that is not whole UTF-8");
            end Give;
         begin
            Vocab.Reset (Stream);

            for Ignored in 1 .. Units loop
               if Draw (2) = 0 then
                  --  An ordinary token, whole in itself.
                  Give (3 + Draw (2));
               else
                  --  One character across three tokens, which is how a model
                  --  emits anything outside ASCII.
                  Give (0);
                  Give (1);
                  Give (2);
               end if;
            end loop;

            declare
               Tail : constant String := Vocab.Flush (Stream);
            begin
               Assert (Tail'Length = 0,
                       "case" & Natural'Image (Case_Number)
                       & " left bytes buffered after a whole sequence: """
                       & Tail & """");
            end;
         end;
      end loop;

      Assert (Nonempty > 500,
              "too few pieces carried text to be checking them:"
              & Natural'Image (Nonempty) & " of" & Natural'Image (Pieces));

      Vocab.Close (Words);
      Containers.Close (Item);
      B.Free (Image);
   end Streamed_Pieces_Are_Whole_Characters;

   --  What the writer put in is what the reader takes out.
   --
   --  Two independent pieces of code meet at the container format: the
   --  fixture builder writes it and the library reads it. Everything else in
   --  this suite tests them together, so a disagreement about how a field is
   --  laid out would look like agreement -- both sides would be wrong in the
   --  same direction and every test would pass.
   --
   --  This writes values chosen by number, reads them back through the
   --  accessors the engine uses, and compares. It covers the types a real
   --  model file carries: strings, unsigned and signed integers of two
   --  widths, floats, booleans, arrays, and the tensor descriptors.
   procedure Written_Values_Read_Back_Unchanged
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      State : Interfaces.Unsigned_64 := 4_294_967_291;

      function Draw (Bound : Positive) return Natural is
      begin
         State := State xor Interfaces.Shift_Left (State, 13);
         State := State xor Interfaces.Shift_Right (State, 7);
         State := State xor Interfaces.Shift_Left (State, 17);
         return Natural (State mod Interfaces.Unsigned_64 (Bound));
      end Draw;

      Checked : Natural := 0;
   begin
      for Case_Number in 1 .. 500 loop
         declare
            Builder : Fixtures.Builder;
            Image   : B.Byte_Array_Access;
            Item    : Containers.Container;
            Parse   : E.Error_Info;
            Status  : E.Error_Info;

            Word    : constant Interfaces.Unsigned_32 :=
              Interfaces.Unsigned_32 (Draw (1_000_000));
            Signed  : constant Interfaces.Integer_32 :=
              Interfaces.Integer_32 (Draw (2_000_000)) - 1_000_000;
            Wide    : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Draw (1_000_000)) * 4_000_000_000;
            Flag    : constant Boolean := Draw (2) = 0;
            Extent  : constant Natural := 1 + Draw (4);

            Number  : Long_Long_Integer;
            Text    : String (1 .. 64);
            Last    : Natural;
            Read_Flag : Boolean;
         begin
            Fixtures.Reset (Builder);
            Fixtures.Add_String (Builder, "general.architecture", "llama");
            Fixtures.Add_U32 (Builder, "fixture.word", Word);
            Fixtures.Add_I32 (Builder, "fixture.signed", Signed);
            Fixtures.Add_U64 (Builder, "fixture.wide", Wide);
            Fixtures.Add_U64
              (Builder, "fixture.past_signed",
               Interfaces.Unsigned_64 (Long_Long_Integer'Last) + 1
               + Interfaces.Unsigned_64 (Draw (1_000_000)));
            Fixtures.Add_Bool (Builder, "fixture.flag", Flag);

            Fixtures.Begin_Array
              (Builder, "fixture.list", G.Value_Int32, Extent);
            for Index in 1 .. Extent loop
               Fixtures.Int32_Element (Builder, Interfaces.Integer_32 (Index));
            end loop;
            Fixtures.End_Array (Builder);

            Fixtures.Add_Tensor
              (Builder, "only.weight", [G.U64 (4), G.U64 (2)], G.Type_F32,
               Fixtures.Encode_F32 (Fixtures.Sequence (8, 1)));

            Fixtures.Build (Builder, Image);
            Parse_Image (Image.all, Item, Parse);
            Assert (E.Is_Ok (Parse),
                    "case" & Natural'Image (Case_Number)
                    & " did not parse: " & E.Error_Code'Image (Parse.Code));

            --  Each value, through the accessor the engine uses for it.
            Containers.Get_Integer
              (Item, "fixture.word", 0, Long_Long_Integer'Last, Number, Status);
            Assert (E.Is_Ok (Status)
                    and then Number = Long_Long_Integer (Word),
                    "case" & Natural'Image (Case_Number)
                    & " read an unsigned word back as"
                    & Long_Long_Integer'Image (Number));

            Containers.Get_Integer
              (Item, "fixture.signed", Long_Long_Integer'First,
               Long_Long_Integer'Last, Number, Status);
            Assert (E.Is_Ok (Status)
                    and then Number = Long_Long_Integer (Signed),
                    "case" & Natural'Image (Case_Number)
                    & " read a signed word back as"
                    & Long_Long_Integer'Image (Number));

            Containers.Get_Integer
              (Item, "fixture.wide", 0, Long_Long_Integer'Last, Number, Status);
            Assert (E.Is_Ok (Status)
                    and then Number = Long_Long_Integer (Wide),
                    "case" & Natural'Image (Case_Number)
                    & " read a wide value back as"
                    & Long_Long_Integer'Image (Number));

            --  A uint64 past what a signed read can hold is out of range
            --  even for a caller who allows up to the signed top.
            Containers.Get_Integer
              (Item, "fixture.past_signed", 0, Long_Long_Integer'Last,
               Number, Status);
            Assert (Status.Code = E.GGUF_Metadata_Out_Of_Range,
                    "case" & Natural'Image (Case_Number)
                    & " read a uint64 past 2**63 with "
                    & E.Error_Code'Image (Status.Code));

            Containers.Get_Boolean (Item, "fixture.flag", Read_Flag, Status);
            Assert (E.Is_Ok (Status) and then Read_Flag = Flag,
                    "case" & Natural'Image (Case_Number)
                    & " read a flag back inverted");

            Containers.Get_String
              (Item, "general.architecture", Text'Length, Text, Last, Status);
            Assert (E.Is_Ok (Status) and then Text (1 .. Last) = "llama",
                    "case" & Natural'Image (Case_Number)
                    & " read a string back as """ & Text (1 .. Last) & """");

            --  The array, by length and by element.
            declare
               Length : Natural;
            begin
               Containers.Get_Array_Length
                 (Item, "fixture.list", G.Value_Int32, Length, Status);
               Assert (E.Is_Ok (Status) and then Length = Extent,
                       "case" & Natural'Image (Case_Number)
                       & " read an array of" & Natural'Image (Length)
                       & " where" & Natural'Image (Extent) & " was written");

               for Index in 1 .. Extent loop
                  Containers.Get_Integer_Element
                    (Item, "fixture.list", Index, Number, Status);
                  Assert (E.Is_Ok (Status)
                          and then Number = Long_Long_Integer (Index),
                          "case" & Natural'Image (Case_Number)
                          & " read element" & Natural'Image (Index)
                          & " back as" & Long_Long_Integer'Image (Number));
               end loop;
            end;

            --  And the tensor descriptor.
            Assert (Containers.Tensor_Count (Item) = 1,
                    "case" & Natural'Image (Case_Number)
                    & " read a different number of tensors");
            Assert (Containers.Tensor_Name (Item, 1) = "only.weight",
                    "case" & Natural'Image (Case_Number)
                    & " read the tensor name back as "
                    & Containers.Tensor_Name (Item, 1));
            Assert (Containers.Tensor_Rank (Item, 1) = 2,
                    "case" & Natural'Image (Case_Number)
                    & " read a different rank");
            Assert (Containers.Tensor_Dimension (Item, 1, 1) = 4
                    and then Containers.Tensor_Dimension (Item, 1, 2) = 2,
                    "case" & Natural'Image (Case_Number)
                    & " read different extents");
            Assert (Containers.Tensor_Format (Item, 1) = G.Type_F32,
                    "case" & Natural'Image (Case_Number)
                    & " read a different format");

            Checked := Checked + 1;
            Containers.Close (Item);
            B.Free (Image);
         end;
      end loop;

      Assert (Checked = 500, "not every container was read back");
   end Written_Values_Read_Back_Unchanged;

   --------------------
   -- Register_Tests --
   --------------------

   ------------------------------------
   -- Every_Half_Widens_To_Its_Value --
   ------------------------------------

   --  Half precision widening, against the definition rather than against
   --  itself.
   --
   --  There are only 65536 of these, so there is no reason to sample. The
   --  reference below reads the three fields and computes the value the way
   --  the format is defined -- a power of two times one plus a fraction, or
   --  for the smallest exponent a multiple of the smallest step -- in
   --  binary64, which holds every binary16 value exactly. So does binary32,
   --  which is why the comparison is exact equality and not a tolerance:
   --  widening loses nothing, and any difference at all is a defect.

   --  The fixture's k-quant encoder is the inverse of the reader.
   --
   --  Q4_K carries four bits an element with a six-bit scale and a six-bit
   --  minimum per thirty-two, all packed twelve bytes to a superblock in a
   --  layout that splits the last four sub-blocks across two bytes. An
   --  encoder that gets that wrong produces a fixture that decodes to
   --  something plausible and wrong, which is worse than one that fails to
   --  parse -- so it is held to the reader the engine actually uses.

   procedure Fixture_Q4_K_Round_Trips
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Values  : N.Real_Array (0 .. 255);
      Decoded : N.Real_Array (0 .. 255) := [others => 0.0];
      Ok      : Boolean;
   begin
      --  A spread with sign, bounded, so that the tolerance below can be
      --  what the format allows rather than a number chosen to pass: four
      --  levels over a span of at most two is a sixth of two, and sixteen
      --  levels is a thirtieth. Every sub-block gets its own minimum and
      --  step, and some sit entirely above zero, which is the case the
      --  encoders have to anchor.
      for Index in Values'Range loop
         Values (Index) :=
           N.Real (Integer (Index) mod 17) * 0.0625
           - (if Integer (Index) / 16 mod 3 = 0 then 0.75 else 0.0);
      end loop;

      declare
         Encoded : constant B.Byte_Array := Fixtures.Encode_Q4_K (Values);
         Widest  : N.Real := 0.0;
      begin
         Assert (Encoded'Length = 144, "a Q4_K superblock is 144 bytes");

         Q.Decode_Blocks (G.Type_Q4_K, Encoded, 0, 1, Decoded, Ok);
         Assert (Ok, "the engine could not read the encoded superblock");

         for Index in Values'Range loop
            Widest :=
              N.Real'Max (Widest, abs (Values (Index) - Decoded (Index)));
         end loop;

         --  Four bits over a sub-block's range: a sixteenth of the widest
         --  span, and the spans here are at most about four and a half.
         --  Sixteen levels over a span of at most 1.75: a thirtieth of it,
         --  with room for the half-step at each end.
         Assert (Widest < 0.07,
                 "the encoded values came back"
                 & N.Real'Image (Widest) & " away, which is more than four "
                 & "bits can explain");
      end;

      --  The legacy four-bit blocks, centred and lifted. Thirty-two to a
      --  block rather than a superblock, and sixteen levels over the whole
      --  of it rather than over sixteen elements, so the bound is coarser
      --  than Q4_K's for the same number of bits.
      declare
         Narrow  : constant N.Real_Array (0 .. 31) := Values (0 .. 31);
         Back    : N.Real_Array (0 .. 31) := [others => 0.0];
         Widest  : N.Real := 0.0;
      begin
         for Centred in Boolean loop
            declare
               Encoded : constant B.Byte_Array :=
                 (if Centred then Fixtures.Encode_Q4_0 (Narrow)
                  else Fixtures.Encode_Q4_1 (Narrow));
            begin
               Assert (Encoded'Length = (if Centred then 18 else 20),
                       "a four-bit block is eighteen or twenty bytes");

               Back := [others => 0.0];
               Q.Decode_Blocks
                 ((if Centred then G.Type_Q4_0 else G.Type_Q4_1),
                  Encoded, 0, 1, Back, Ok);
               Assert (Ok, "the engine could not read the encoded block");

               Widest := 0.0;
               for Index in Narrow'Range loop
                  Widest :=
                    N.Real'Max (Widest, abs (Narrow (Index) - Back (Index)));
               end loop;

               --  Sixteen levels over the block's span, which here is at
               --  most 1.75, and the centred form spends half its levels on
               --  a sign the data may not use.
               Assert (Widest < 0.15,
                       "a four-bit block came back"
                       & N.Real'Image (Widest) & " away");
            end;
         end loop;
      end;

      --  The five-bit blocks, whose extra bit lives in a word of its own.
      declare
         Narrow : constant N.Real_Array (0 .. 31) := Values (0 .. 31);
         Back   : N.Real_Array (0 .. 31) := [others => 0.0];
         Widest : N.Real := 0.0;
      begin
         for Centred in Boolean loop
            declare
               Encoded : constant B.Byte_Array :=
                 (if Centred then Fixtures.Encode_Q5_0 (Narrow)
                  else Fixtures.Encode_Q5_1 (Narrow));
            begin
               Assert (Encoded'Length = (if Centred then 22 else 24),
                       "a five-bit block is twenty-two or twenty-four bytes");

               Back := [others => 0.0];
               Q.Decode_Blocks
                 ((if Centred then G.Type_Q5_0 else G.Type_Q5_1),
                  Encoded, 0, 1, Back, Ok);
               Assert (Ok, "the engine could not read the encoded block");

               Widest := 0.0;
               for Index in Narrow'Range loop
                  Widest :=
                    N.Real'Max (Widest, abs (Narrow (Index) - Back (Index)));
               end loop;

               Assert (Widest < 0.08,
                       "a five-bit block came back"
                       & N.Real'Image (Widest) & " away");
            end;
         end loop;
      end;

      --  The six-bit superblock, whose sixteen groups of sixteen are spread
      --  across four runs and whose scales are signed bytes.
      declare
         Encoded : constant B.Byte_Array := Fixtures.Encode_Q6_K (Values);
         Widest  : N.Real := 0.0;
      begin
         Assert (Encoded'Length = 210, "a Q6_K superblock is 210 bytes");

         Decoded := [others => 0.0];
         Q.Decode_Blocks (G.Type_Q6_K, Encoded, 0, 1, Decoded, Ok);
         Assert (Ok, "the engine could not read the encoded superblock");

         for Index in Values'Range loop
            Widest :=
              N.Real'Max (Widest, abs (Values (Index) - Decoded (Index)));
         end loop;

         --  Sixty-four levels over a group's own range.
         Assert (Widest < 0.05,
                 "the encoded values came back"
                 & N.Real'Image (Widest) & " away, which is more than six "
                 & "bits can explain");
      end;

      --  The five-bit superblock: Q4_K's scales with a bit kept aside.
      declare
         Encoded : constant B.Byte_Array := Fixtures.Encode_Q5_K (Values);
         Widest  : N.Real := 0.0;
      begin
         Assert (Encoded'Length = 176, "a Q5_K superblock is 176 bytes");

         Decoded := [others => 0.0];
         Q.Decode_Blocks (G.Type_Q5_K, Encoded, 0, 1, Decoded, Ok);
         Assert (Ok, "the engine could not read the encoded superblock");

         for Index in Values'Range loop
            Widest :=
              N.Real'Max (Widest, abs (Values (Index) - Decoded (Index)));
         end loop;

         --  Thirty-two levels over a sub-block's range.
         Assert (Widest < 0.04,
                 "the encoded values came back"
                 & N.Real'Image (Widest) & " away, which is more than five "
                 & "bits can explain");
      end;

      --  The three-bit superblock, whose third bit lowers rather than
      --  raises: a level of zero to three keeps its mask bit and minus four
      --  to minus one clears it.
      declare
         Encoded : constant B.Byte_Array := Fixtures.Encode_Q3_K (Values);
         Widest  : N.Real := 0.0;
      begin
         Assert (Encoded'Length = 110, "a Q3_K superblock is 110 bytes");

         Decoded := [others => 0.0];
         Q.Decode_Blocks (G.Type_Q3_K, Encoded, 0, 1, Decoded, Ok);
         Assert (Ok, "the engine could not read the encoded superblock");

         for Index in Values'Range loop
            Widest :=
              N.Real'Max (Widest, abs (Values (Index) - Decoded (Index)));
         end loop;

         --  Eight levels over a sub-block's range, and a scale quantized to
         --  six bits under it.
         Assert (Widest < 0.2,
                 "the encoded values came back"
                 & N.Real'Image (Widest) & " away, which is more than three "
                 & "bits can explain");
      end;

      --  And half precision and brain floats, where the only question is
      --  whether the bytes land where the reader looks.
      declare
         Narrow : constant N.Real_Array (0 .. 31) := Values (0 .. 31);
         Back   : N.Real_Array (0 .. 31) := [others => 0.0];
      begin
         Q.Decode_Blocks
           (G.Type_BF16, Fixtures.Encode_BF16 (Narrow), 0, 32, Back, Ok);
         Assert (Ok, "the engine could not read the encoded brain floats");

         for Index in Narrow'Range loop
            Assert (abs (Narrow (Index) - Back (Index)) < 0.01,
                    "a brain float came back too far from its value");
         end loop;
      end;

      --  And the two-bit format, which names four levels over sixteen
      --  elements: coarser by design, and held to what that allows rather
      --  than to what four bits allowed.
      declare
         Encoded : constant B.Byte_Array := Fixtures.Encode_Q2_K (Values);
         Widest  : N.Real := 0.0;
      begin
         Assert (Encoded'Length = 84, "a Q2_K superblock is 84 bytes");

         Decoded := [others => 0.0];
         Q.Decode_Blocks (G.Type_Q2_K, Encoded, 0, 1, Decoded, Ok);
         Assert (Ok, "the engine could not read the encoded superblock");

         for Index in Values'Range loop
            Widest :=
              N.Real'Max (Widest, abs (Values (Index) - Decoded (Index)));
         end loop;

         --  Four levels over the same span: a sixth of it.
         Assert (Widest < 0.35,
                 "the encoded values came back"
                 & N.Real'Image (Widest) & " away, which is more than two "
                 & "bits over sixteen elements can explain");
      end;
   end Fixture_Q4_K_Round_Trips;

   procedure Every_Half_Widens_To_Its_Value
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      --  Two thousand of these patterns are not-a-number and two are
      --  infinite. Reading such a value is what the sweep is for, and the
      --  compiler's validity checking would otherwise stop it at the first
      --  one.
      pragma Suppress (Validity_Check);

      function Two_Power (Exponent : Integer) return N.Wide_Real is
         Result : N.Wide_Real := 1.0;
      begin
         for Step in 1 .. abs Exponent loop
            if Exponent > 0 then
               Result := Result * 2.0;
            else
               Result := Result / 2.0;
            end if;
         end loop;
         return Result;
      end Two_Power;

      Wrong       : Natural := 0;
      First_Wrong : Interfaces.Unsigned_16 := 0;
      Infinities  : Natural := 0;
      Not_Numbers : Natural := 0;
      Finites     : Natural := 0;
   begin
      for Pattern in Interfaces.Unsigned_16 loop
         declare
            Negative : constant Boolean := (Pattern and 16#8000#) /= 0;
            Field    : constant Natural :=
              Natural (Interfaces.Shift_Right (Pattern and 16#7C00#, 10));
            Fraction : constant Natural := Natural (Pattern and 16#03FF#);
            Actual   : constant N.Real := N.To_Real (N.Half (Pattern));
            Wide     : constant N.Wide_Real := N.Wide_Real (Actual);
            Expected : N.Wide_Real;
            Agrees   : Boolean;
         begin
            if Field = 16#1F# then
               --  No finite value to compare against: what matters is that
               --  the widest exponent stays widest, with its sign, and that
               --  a payload stays a payload.
               if Fraction = 0 then
                  Infinities := Infinities + 1;
                  Agrees :=
                    (if Negative
                     then Actual < N.Real'First
                     else Actual > N.Real'Last);
               else
                  Not_Numbers := Not_Numbers + 1;
                  Agrees := not (Actual = Actual);
               end if;
            else
               Finites := Finites + 1;

               if Field = 0 then
                  --  Subnormal, including zero: a whole number of the
                  --  smallest steps, each two to the minus twenty-fourth.
                  Expected := N.Wide_Real (Fraction) * Two_Power (-24);
               else
                  Expected :=
                    (1.0 + N.Wide_Real (Fraction) / 1024.0)
                    * Two_Power (Field - 15);
               end if;

               if Negative then
                  Expected := -Expected;
               end if;

               Agrees := Wide = Expected;
            end if;

            if not Agrees then
               if Wrong = 0 then
                  First_Wrong := Pattern;
               end if;
               Wrong := Wrong + 1;
            end if;
         end;
      end loop;

      Assert (Wrong = 0,
              "half precision widening disagrees with the definition for"
              & Natural'Image (Wrong) & " of 65536 patterns, first at"
              & Interfaces.Unsigned_16'Image (First_Wrong));

      --  The sweep is only worth its runtime if it actually reached all
      --  three kinds; a reference that quietly agreed everywhere because it
      --  never left one branch would prove nothing.
      Assert (Finites = 63488 and then Infinities = 2
              and then Not_Numbers = 2046,
              "the sweep did not cover the three kinds:"
              & Natural'Image (Finites) & " finite,"
              & Natural'Image (Infinities) & " infinite,"
              & Natural'Image (Not_Numbers) & " not-a-number");

      declare
         Halves : N.Half_Array (7 .. 65542);
         Values : N.Real_Array (11 .. 65546);
      begin
         for Index in Halves'Range loop Halves (Index) := N.Half (Index - Halves'First); end loop;
         for Wide in Boolean loop
            Model_Runner.Kernels.Use_Wide_Lanes (Wide and then Model_Runner.Platform.Wide_Vectors);
            Model_Runner.Kernels.From_Halves (Halves, Values);
            for Index in Halves'Range loop
               Assert (N.Bits (Values (Values'First + Index - Halves'First)) = N.Bits (N.To_Real (Halves (Index))),
                       "binary16 batch expansion changed an encoding");
            end loop;
            for Length in N.Element_Count range 0 .. 17 loop
               Values := [others => -1.0];
               Model_Runner.Kernels.From_Halves (Halves (7 .. 6 + Length), Values (11 .. 10 + Length));
               for Index in N.Element_Count range 0 .. Length - 1 loop
                  Assert (N.Bits (Values (11 + Index)) = N.Bits (N.To_Real (Halves (7 + Index))),
                          "binary16 expansion left a short or odd tail unwritten");
               end loop;
               Assert (N.Bits (Values (11 + Length)) = N.Bits (-1.0),
                       "binary16 expansion wrote beyond its output slice");
            end loop;
         end loop;
      end;

      --  Equality does not separate the two zeros, so ask for the sign
      --  directly. A widening that dropped it would pass everything above.
      Assert (N.Wide_Bits (N.Wide_Real (N.To_Real (N.Half (16#0000#)))) = 0,
              "positive zero did not widen to positive zero");
      Assert (N.Wide_Bits (N.Wide_Real (N.To_Real (N.Half (16#8000#))))
              = 16#8000_0000_0000_0000#,
              "negative zero did not widen to negative zero");
   end Every_Half_Widens_To_Its_Value;

   ----------------------------------------
   -- Every_E4M3_Value_Round_Trips_To_It --
   ----------------------------------------

   procedure Every_E4M3_Value_Round_Trips_To_It
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      pragma Suppress (Validity_Check);
      use type N.E4M3;
   begin
      for Pattern in Interfaces.Unsigned_8 loop
         declare
            Stored : constant N.E4M3 := N.E4M3 (Pattern);
            Value  : constant N.Real := N.To_Real (Stored);
         begin
            if (Pattern and 16#7F#) = 16#7F# then
               Assert (N.Is_NaN (Value),
                       "the E4M3 NaN decoded as a number");
            else
               Assert (N.Is_Finite (Value),
                       "a finite E4M3 pattern decoded non-finite");
               Assert (N.To_E4M3 (Value) = Stored,
                       "E4M3 did not round-trip pattern"
                       & Interfaces.Unsigned_8'Image (Pattern));
            end if;
         end;
      end loop;

      Assert (N.To_Real (N.E4M3 (16#01#)) = 1.0 / 512.0,
              "the smallest E4M3 subnormal is wrong");
      Assert (N.To_Real (N.E4M3 (16#08#)) = 1.0 / 64.0,
              "the smallest normal E4M3 value is wrong");
      Assert (N.To_Real (N.E4M3 (16#38#)) = 1.0,
              "E4M3 one is wrong");
      Assert (N.To_Real (N.E4M3 (16#7E#)) = 448.0,
              "the largest E4M3 value is wrong");
      Assert (N.To_E4M3 (1.0625) = N.E4M3 (16#38#)
              and then N.To_E4M3 (1.1875) = N.E4M3 (16#3A#),
              "E4M3 ties did not round to even");
      Assert (N.To_E4M3 (1.0 / 1024.0) = N.E4M3 (0)
              and then N.To_E4M3 (3.0 / 1024.0) = N.E4M3 (2),
              "E4M3 subnormal ties did not round to even");
      Assert (N.To_E4M3 (N.From_Bits (16#7F80_0000#)) = N.E4M3 (16#7E#),
              "positive infinity did not saturate to E4M3's maximum");
   end Every_E4M3_Value_Round_Trips_To_It;

   --  Kernels.To_Halves, eight a step through the conversion instruction,
   --  writes what To_Half writes one at a time, to the bit: across the
   --  normal range, the subnormals, rounding boundaries below the smallest
   --  subnormal,
   --  the overflow past the largest half, the infinities and a NaN -- each
   --  of those last placed among seven ordinary values, so that a block
   --  holding one goes the slow way and the blocks beside it do not.
   --  The block attention's kernels, against the one-query kernels they
   --  stand in for: four and eight queries' dot products with a key, one
   --  query's with four keys, and
   --  four queries' weighted sums of a value run, the same to the bit --
   --  a prompt's attention must not read differently for being taken a
   --  block of positions at a time. At a span the wide lanes take and at
   --  one they do not.
   procedure Block_Kernels_Are_The_One_Query_Kernels
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      package KK renames Model_Runner.Kernels;

      Span   : constant N.Element_Count := 128;
      Stride : constant N.Element_Count := 160;
      Steps  : constant N.Element_Count := 37;

      Queries : N.Real_Array (0 .. 8 * Stride - 1);
      Keys    : N.Half_Array (0 .. Steps * Stride - 1);
      Weights : N.Real_Array (0 .. 4 * 64 - 1);
      Four    : N.Real_Array (0 .. 3);
      Eight   : N.Real_Array (0 .. 7);
      Sums    : N.Real_Array (0 .. 63);
      --  A run of sixty-four, which is what the one-query blend is
      --  called with and what its wide lanes take; the block's sixteen
      --  are its first sixteen.
      One     : N.Real_Array (0 .. 63);
   begin
      for Index in Queries'Range loop
         Queries (Index) := N.Real (Index mod 53 - 26) * 0.0311;
      end loop;
      for Index in Keys'Range loop
         Keys (Index) := N.To_Half (N.Real (Index mod 41 - 20) * 0.047);
      end loop;
      for Index in Weights'Range loop
         Weights (Index) := N.Real (Index mod 13) * 0.0071;
      end loop;

      for Wide in Boolean loop
         KK.Use_Wide_Lanes (Wide and then Model_Runner.Platform.Wide_Vectors);

         for Width in N.Element_Count range 24 .. 25 loop
            declare
               Run : constant N.Element_Count :=
                 (if Width = 24 then Span else 20);
            begin
               KK.Head_Dots_Halved_Four
                 (Queries, 3, Stride, Keys, 5 * Stride, Run, Four);
               KK.Head_Dots_Halved_Eight
                 (Queries, 3, Stride, Keys, 5 * Stride, Run, Eight);
               for Which in N.Element_Count range 0 .. 7 loop
                  declare
                     Alone : constant N.Real :=
                       KK.Head_Dot_Halved
                         (Queries, 3 + Which * Stride, Keys, 5 * Stride, Run);
                  begin
                     Assert (Eight (Which) = Alone,
                             "eight queries' dot product" & Which'Image
                             & " is not the one query's");
                     if Which < 4 then
                        Assert (Four (Which) = Alone,
                                "four queries' dot product" & Which'Image
                                & " is not the one query's");
                     end if;
                  end;
               end loop;

               --  One query against four keys, Stride apart: what a
               --  generated token's scores take four positions a call.
               KK.Key_Dots_Halved_Four
                 (Queries, 3, Keys, 5 * Stride, Stride, Run, Four);
               for Which in N.Element_Count range 0 .. 3 loop
                  Assert (Four (Which)
                          = KK.Head_Dot_Halved
                              (Queries, 3, Keys, (5 + Which) * Stride, Run),
                          "four keys' dot product" & Which'Image
                          & " is not the one key's");
               end loop;
            end;
         end loop;

         Sums := [others => 0.0];
         KK.Blend_Sixteen_Halved_Four
           (Sums, Weights, 2, 64, Keys, 7, Stride, Steps - 1);
         for Which in N.Element_Count range 0 .. 3 loop
            One := [others => 0.0];
            KK.Blend_Run_Halved
              (One, Weights, 2 + Which * 64, Keys, 7, Stride, Steps - 1);
            for Index in N.Element_Count range 0 .. 15 loop
               Assert (Sums (Which * 16 + Index) = One (Index),
                       "four queries' blend" & Which'Image
                       & " differs from the one query's at" & Index'Image);
            end loop;
         end loop;
      end loop;

      --  And over a binary32 cache, against Head_Dot and Blend_Run.
      declare
         Exact_Keys : N.Real_Array (Keys'Range);
      begin
         for Index in Keys'Range loop
            Exact_Keys (Index) := N.To_Real (Keys (Index));
         end loop;

         for Wide in Boolean loop
            KK.Use_Wide_Lanes (Wide and then Model_Runner.Platform.Wide_Vectors);

            for Run of N.Real_Array'(128.0, 64.0, 20.0) loop
               declare
                  Width : constant N.Element_Count := N.Element_Count (Run);
               begin
                  KK.Head_Dots_Four
                    (Queries, 3, Stride, Exact_Keys, 5 * Stride, Width, Four);
                  KK.Head_Dots_Eight
                    (Queries, 3, Stride, Exact_Keys, 5 * Stride, Width, Eight);
                  for Which in N.Element_Count range 0 .. 7 loop
                     declare
                        Alone : constant N.Real :=
                          KK.Head_Dot
                            (Queries, 3 + Which * Stride, Exact_Keys,
                             5 * Stride, Width);
                     begin
                        Assert (Eight (Which) = Alone,
                                "eight queries' binary32 dot product"
                                & Which'Image & " at" & Width'Image
                                & " is not the one query's");
                        if Which < 4 then
                           Assert (Four (Which) = Alone,
                                   "four queries' binary32 dot product"
                                   & Which'Image & " at" & Width'Image
                                   & " is not the one query's");
                        end if;
                     end;
                  end loop;
               end;
            end loop;

            Sums := [others => 0.0];
            KK.Blend_Sixteen_Four
              (Sums, Weights, 2, 64, Exact_Keys, 7, Stride, Steps - 1);
            for Which in N.Element_Count range 0 .. 3 loop
               One := [others => 0.0];
               KK.Blend_Run
                 (One, Weights, 2 + Which * 64, Exact_Keys, 7, Stride,
                  Steps - 1);
               for Index in N.Element_Count range 0 .. 15 loop
                  Assert (Sums (Which * 16 + Index) = One (Index),
                          "four queries' binary32 blend" & Which'Image
                          & " differs from the one query's at" & Index'Image);
               end loop;
            end loop;
         end loop;
      end;

      KK.Use_Wide_Lanes (Model_Runner.Platform.Wide_Vectors);
   end Block_Kernels_Are_The_One_Query_Kernels;

   --  Kernels.Soft_Cap, binary32 through the kernels' exponential, against
   --  the cap written out in binary64 -- cap times tanh (x / cap) -- over
   --  values from well inside the bound to far past it on both sides: within
   --  a few units in the last place of the cap, the bound never crossed, the
   --  sign kept, and nought left at nought.
   procedure Soft_Cap_Is_The_Bounded_Tangent
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Cap    : constant N.Real := 30.0;
      Values : N.Real_Array (0 .. 4000);
   begin
      for Index in Values'Range loop
         Values (Index) := N.Real (Index - 2000) * 0.125;
      end loop;
      Model_Runner.Kernels.Soft_Cap (Values, Cap);

      for Index in Values'Range loop
         declare
            X : constant N.Wide_Real := N.Wide_Real (Index - 2000) * 0.125;
            Want : constant N.Wide_Real :=
              N.Wide_Real (Cap) * N.Tanh (X / N.Wide_Real (Cap));
            Got  : constant N.Wide_Real := N.Wide_Real (Values (Index));
         begin
            Assert (abs (Got - Want) <= 1.0E-5 * N.Wide_Real (Cap),
                    "the cap of" & X'Image & " is" & Got'Image
                    & ", where the tangent gives" & Want'Image);
            Assert (abs Got <= N.Wide_Real (Cap),
                    "the cap of" & X'Image & " is past the bound");
            Assert ((X > 0.0) = (Got > 0.0) or else Got = 0.0,
                    "the cap of" & X'Image & " lost its sign");
         end;
      end loop;
      Assert (Values (2000) = 0.0, "nought did not stay nought");
   end Soft_Cap_Is_The_Bounded_Tangent;

   --  The nibble cache's kernels in their wide lanes, against their own
   --  nibble-at-a-time loop: a value run's weighted sum the same to the
   --  bit, and a key's dot product within a few units in the last place
   --  of the largest term, being summed in another order. The rows have
   --  room past the run, so a lane reading a byte or a scale too far, or
   --  a nibble laid in the wrong place, shows.
   procedure Nibble_Lanes_Are_The_Nibble_Loop
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      package KK renames Model_Runner.Kernels;

      Width     : constant N.Element_Count := 256;
      Blocks    : constant N.Element_Count := Width / KK.Nibble_Block;
      Row_Bytes : constant B.Byte_Count := B.Byte_Count (Width / 2);
      Steps     : constant N.Element_Count := 23;

      Query   : N.Real_Array (0 .. Width - 1);
      Rows    : B.Byte_Array (0 .. B.Byte_Count (Steps) * Row_Bytes - 1);
      Scales  : N.Real_Array (0 .. Steps * Blocks - 1);
      Weights : N.Real_Array (0 .. Steps - 1);
      Wide    : N.Real_Array (0 .. 63);
      Narrow  : N.Real_Array (0 .. 63);
   begin
      for Index in Query'Range loop
         Query (Index) := N.Real (Index mod 53 - 26) * 0.0311;
      end loop;
      for Index in Rows'Range loop
         Rows (Index) := B.Byte ((Index * 37 + Index / 7) mod 256);
      end loop;
      for Index in Scales'Range loop
         Scales (Index) := N.Real (Index mod 11 + 1) * 0.013;
      end loop;
      for Index in Weights'Range loop
         Weights (Index) := N.Real (Index mod 13) * 0.0071;
      end loop;

      for Offset in N.Element_Count range 0 .. 2 loop
         declare
            At_Offset : constant N.Element_Count := Offset * 64;
            Dot_Wide, Dot_Narrow : N.Real;
            Bound : N.Real := 0.0;
         begin
            KK.Use_Wide_Lanes (Model_Runner.Platform.Wide_Vectors);
            Dot_Wide := KK.Head_Dot_Fourth
              (Query, 7, Rows, Row_Bytes * 5, At_Offset, Scales, 5 * Blocks, 128);
            Wide := [others => 0.25];
            KK.Blend_Run_Fourth
              (Wide, Weights, 1, Scales, 2 * Blocks, Blocks, Rows,
               Row_Bytes * 2, Row_Bytes, At_Offset, Steps - 3);

            KK.Use_Wide_Lanes (False);
            Dot_Narrow := KK.Head_Dot_Fourth
              (Query, 7, Rows, Row_Bytes * 5, At_Offset, Scales, 5 * Blocks, 128);
            Narrow := [others => 0.25];
            KK.Blend_Run_Fourth
              (Narrow, Weights, 1, Scales, 2 * Blocks, Blocks, Rows,
               Row_Bytes * 2, Row_Bytes, At_Offset, Steps - 3);
            KK.Use_Wide_Lanes (Model_Runner.Platform.Wide_Vectors);

            for Index in N.Element_Count range 0 .. 127 loop
               Bound := Bound + abs Query (7 + Index) * 8.0 * 0.143;
            end loop;
            Assert (abs (Dot_Wide - Dot_Narrow) <= Bound * 1.0E-6,
                    "the nibble dot product at" & At_Offset'Image
                    & " is" & Dot_Wide'Image & " in lanes and"
                    & Dot_Narrow'Image & " a nibble at a time");
            for Index in Wide'Range loop
               Assert (Wide (Index) = Narrow (Index),
                       "the nibble blend at" & At_Offset'Image
                       & " differs at" & Index'Image);
            end loop;
         end;
      end loop;
   end Nibble_Lanes_Are_The_Nibble_Loop;

   --  Expected halves follow IEEE nearest-even parity at all 1,024
   --  subnormal intervals, independently of either conversion implementation.
   procedure Half_Subnormal_Midpoints (T2 : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T2);
      use type N.Half;
      use type N.Half_Array;
      Values : N.Real_Array (0 .. 6143);
      Expected, Actual : N.Half_Array (Values'Range);
   begin
      for Code in N.Element_Count range 0 .. 1023 loop
         declare
            Middle : constant N.Real := N.Real (2 * Code + 1) * 2.0 ** (-25);
            Raw : constant Interfaces.Unsigned_32 := N.Bits (Middle);
            Base : constant N.Element_Count := Code * 6;
            Rounded : constant N.Half := N.Half (if Code mod 2 = 0 then Code else Code + 1);
         begin
            Values (Base) := N.From_Bits (Raw - 1);
            Values (Base + 1) := Middle;
            Values (Base + 2) := N.From_Bits (Raw + 1);
            Expected (Base) := N.Half (Code);
            Expected (Base + 1) := Rounded;
            Expected (Base + 2) := N.Half (Code + 1);
            for Offset in N.Element_Count range 0 .. 2 loop
               Values (Base + 3 + Offset) := -Values (Base + Offset);
               Expected (Base + 3 + Offset) := Expected (Base + Offset) or 16#8000#;
            end loop;
         end;
      end loop;
      for Index in Values'Range loop
         Assert (N.To_Half (Values (Index)) = Expected (Index),
                 "scalar binary16 midpoint differs from IEEE nearest-even at" & Index'Image);
      end loop;
      for Wide in Boolean loop
         if not Wide or else Model_Runner.Platform.Wide_Vectors then
            Model_Runner.Kernels.Use_Wide_Lanes (Wide);
            Model_Runner.Kernels.To_Halves (Values, Actual);
            Assert (Actual = Expected, "binary16 array conversion differs from IEEE subnormal rounding");
         end if;
      end loop;
      Model_Runner.Kernels.Use_Wide_Lanes (Model_Runner.Platform.Wide_Vectors);
   exception
      when others =>
         Model_Runner.Kernels.Use_Wide_Lanes (Model_Runner.Platform.Wide_Vectors);
         raise;
   end Half_Subnormal_Midpoints;

   procedure Halves_Eight_At_A_Time_Are_To_Half
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      pragma Suppress (Validity_Check);

      use type N.Half;

      Count  : constant N.Element_Count := 4099;
      Values : N.Real_Array (0 .. Count - 1);
      Fast   : N.Half_Array (0 .. Count - 1);
      Slow   : N.Half_Array (0 .. Count - 1);
      function From_Bits is new Ada.Unchecked_Conversion
        (Interfaces.Unsigned_32, N.Real);
   begin
      for Index in Values'Range loop
         Values (Index) :=
           N.Real (Index mod 97 - 48) * 0.0137
           * N.Real (2.0 ** Natural (Index mod 23));
      end loop;
      --  Subnormal halves, and just under the smallest of them.
      Values (100) := 3.0E-6;
      Values (101) := -6.0E-8;
      Values (102) := 4.0E-8;
      Values (103) := 2.98E-8;
      Values (104) := 0.0;
      Values (105) := -0.0;
      --  Past the largest half, and the ties around it.
      Values (200) := 65504.0;
      Values (201) := 65519.0;
      Values (202) := 65520.0;
      Values (203) := -1.0E9;
      --  The infinities and a NaN.
      Values (300) := From_Bits (16#7F80_0000#);
      Values (301) := From_Bits (16#FF80_0000#);
      Values (16)  := From_Bits (16#7FC0_0001#);

      Model_Runner.Kernels.Use_Wide_Lanes (Model_Runner.Platform.Wide_Vectors);
      Model_Runner.Kernels.To_Halves (Values, Fast);
      for Index in Values'Range loop
         Slow (Index) := N.To_Half (Values (Index));
      end loop;

      for Index in Values'Range loop
         Assert (Fast (Index) = Slow (Index),
                 "the conversion eight at a time differs from To_Half at"
                 & N.Element_Count'Image (Index) & ", from"
                 & N.Real'Image (Values (Index)));
      end loop;
   end Halves_Eight_At_A_Time_Are_To_Half;

   ------------------------------------------
   -- Q6_K_Matches_An_Element_Wise_Reading --
   ------------------------------------------

   --  Six-bit decoding, against a reading that walks the other way.
   --
   --  The decoder walks the block: halves, then sub-blocks, then the four
   --  streams of nibbles and high-bit pairs, writing runs of elements as it
   --  goes. The reference below starts from an element index and asks where
   --  its bits are -- which byte holds its nibble, which byte and which pair
   --  of bits lift it, which of the sixteen scales applies. Two orders that
   --  agree on all 256 elements of a block of arbitrary bytes agree on the
   --  layout; the hand-built block above, whose scales are all one and whose
   --  quants are all zero, does not distinguish the streams from each other
   --  at all.

   procedure Q6_K_Matches_An_Element_Wise_Reading
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Width : constant B.Byte_Count := 210;
      Seed  : Interfaces.Unsigned_32 := 20_260_805;

      function Next return Interfaces.Unsigned_32 is
      begin
         Seed := Seed * 1_664_525 + 1_013_904_223;
         return Seed;
      end Next;

      Data    : B.Byte_Array_Access;
      Decoded : N.Real_Array (0 .. 255);
      Ok      : Boolean;
      Wrong   : Natural := 0;
      First   : N.Element_Count := 0;
   begin
      B.Allocate (Width, Data);
      Assert (Data /= null, "could not allocate the block");

      for Index in Data.all'Range loop
         Data.all (Index) :=
           B.Byte (Interfaces.Shift_Right (Next, 24) and 16#FF#);
      end loop;

      --  The scale of the whole block is a half precision number and the
      --  bytes above could make it infinite or not-a-number, which would
      --  compare unequal to itself and say nothing about the layout. One
      --  keeps the comparison about placement.
      Data.all (Data.all'First + 208) := 16#00#;
      Data.all (Data.all'First + 209) := 16#3C#;

      Q.Decode_Blocks (Model_Runner.GGUF.Type_Q6_K, Data.all, 0, 1,
                       Decoded, Ok);
      Assert (Ok, "the block was not decoded");

      for Index in N.Element_Count range 0 .. 255 loop
         declare
            --  Where this element's bits live.
            Half     : constant Natural := Natural (Index / 128);
            Rest     : constant Natural := Natural (Index mod 128);
            Stream   : constant Natural := Rest / 32;
            Position : constant Natural := Rest mod 32;

            Nibble_At : constant B.Byte_Count :=
              B.Byte_Count (Half * 64
                            + (if Stream mod 2 = 1 then 32 else 0)
                            + Position);
            Lift_At   : constant B.Byte_Count :=
              B.Byte_Count (128 + Half * 32 + Position);
            Scale_At  : constant B.Byte_Count :=
              B.Byte_Count (192 + Half * 8 + Stream * 2 + Position / 16);

            Nibble_Byte : constant Interfaces.Unsigned_8 :=
              Data.all (Data.all'First + Nibble_At);
            Lift_Byte   : constant Interfaces.Unsigned_8 := Data.all (Data.all'First + Lift_At);

            Nibble : constant Natural :=
              (if Stream < 2
               then Natural (Nibble_Byte and 16#0F#)
               else Natural (Interfaces.Shift_Right (Nibble_Byte, 4)));
            Lift   : constant Natural :=
              Natural (Interfaces.Shift_Right (Lift_Byte, 2 * Stream) and 3);

            --  The sub-block scale is signed; the byte is not.
            Raw_Scale : constant Natural := Natural (Data.all (Data.all'First + Scale_At));
            Sub_Scale : constant Integer :=
              (if Raw_Scale >= 128 then Raw_Scale - 256 else Raw_Scale);

            --  One, from the bytes written above, so the product is exact
            --  and formed in the same order as the decoder forms it.
            Whole : constant N.Real := 1.0;

            Expected : constant N.Real :=
              (Whole * N.Real (Sub_Scale))
              * N.Real (Nibble + 16 * Lift - 32);
         begin
            if Decoded (Index) /= Expected then
               if Wrong = 0 then
                  First := Index;
               end if;
               Wrong := Wrong + 1;
            end if;
         end;
      end loop;

      B.Free (Data);

      Assert (Wrong = 0,
              "six-bit decoding disagrees with an element-wise reading on"
              & Natural'Image (Wrong) & " of 256 elements, first at"
              & N.Element_Count'Image (First));
   end Q6_K_Matches_An_Element_Wise_Reading;

   -----------------------------------------------
   -- K_Quants_Match_An_Element_Wise_Reading --
   -----------------------------------------------

   --  The four-bit and five-bit block formats, read the other way.
   --
   --  As with the six-bit format above, the decoder walks the block and the
   --  reference starts from an element index. The hand-built blocks earlier
   --  in this file set every sub-block scale to one and check two elements,
   --  which cannot tell one sub-block from another or one group from the
   --  next. Here the bytes are arbitrary and all 256 elements are compared.
   --
   --  The six-bit packing of the eight scales and eight minimums is stated
   --  again below rather than derived, so this part is the same rule twice;
   --  what the test establishes independently is where each element's bits
   --  are and which sub-block governs it.

   procedure K_Quants_Match_An_Element_Wise_Reading
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Seed : Interfaces.Unsigned_32 := 20_260_808;

      function Next return Interfaces.Unsigned_32 is
      begin
         Seed := Seed * 1_664_525 + 1_013_904_223;
         return Seed;
      end Next;

      Decoded : N.Real_Array (0 .. 255);
      Ok      : Boolean;

      --  One and two, so that a scale used as a minimum, or the other way
      --  round, does not go unnoticed.
      Whole : constant N.Real := 1.0;
      Twice : constant N.Real := 2.0;

      procedure Compare
        (Format : Model_Runner.GGUF.Tensor_Type;
         Width  : B.Byte_Count;
         Fifths : Boolean)
      is
         Data  : B.Byte_Array_Access;
         Wrong : Natural := 0;
         First : N.Element_Count := 0;

         --  Where the quantized nibbles start; the five-bit format holds a
         --  further bit for each element in the thirty-two bytes before.
         Quants : constant B.Byte_Count := (if Fifths then 48 else 16);
      begin
         B.Allocate (Width, Data);
         Assert (Data /= null, "could not allocate the block");

         for Index in Data.all'Range loop
            Data.all (Index) :=
              B.Byte (Interfaces.Shift_Right (Next, 24) and 16#FF#);
         end loop;

         --  The two block scales are half precision and arbitrary bytes
         --  could make them infinite, which would say nothing about layout.
         Data.all (Data.all'First + 0) := 16#00#;
         Data.all (Data.all'First + 1) := 16#3C#;   --  one
         Data.all (Data.all'First + 2) := 16#00#;
         Data.all (Data.all'First + 3) := 16#40#;   --  two

         Q.Decode_Blocks (Format, Data.all, 0, 1, Decoded, Ok);
         Assert (Ok, "the block was not decoded for "
                 & Model_Runner.GGUF.Type_Name (Format));

         for Index in N.Element_Count range 0 .. 255 loop
            declare
               Group    : constant Natural := Natural (Index / 64);
               Within   : constant Natural := Natural (Index mod 64);
               Upper    : constant Boolean := Within >= 32;
               Position : constant Natural := Within mod 32;

               --  Two sub-blocks per group of sixty-four, the second
               --  governing the high nibbles.
               Which : constant Natural :=
                 Group * 2 + (if Upper then 1 else 0);

               function Packed (At_Byte : Natural) return Natural
               is (Natural (Data.all (Data.all'First + 4
                                      + B.Byte_Count (At_Byte))));

               --  The eight scales and eight minimums in twelve bytes: the
               --  first four of each in six bits of their own byte, the
               --  last four split between a low half and two bits carried
               --  in the top of an earlier byte.
               Factor : constant Natural :=
                 (if Which < 4
                  then Packed (Which) mod 64
                  else Packed (Which + 4) mod 16
                       + 16 * (Packed (Which - 4) / 64));
               Minimum : constant Natural :=
                 (if Which < 4
                  then Packed (Which + 4) mod 64
                  else Packed (Which + 4) / 16
                       + 16 * (Packed (Which) / 64));

               Nibble_Byte : constant Interfaces.Unsigned_8 :=
                 Data.all (Data.all'First + Quants
                           + B.Byte_Count (Group * 32 + Position));
               Nibble : constant Natural :=
                 (if Upper
                  then Natural (Interfaces.Shift_Right (Nibble_Byte, 4))
                  else Natural (Nibble_Byte and 16#0F#));

               --  In the five-bit format one further bit per element sits
               --  in a byte shared by the eight elements at this position,
               --  one bit per sub-block.
               Fifth : constant Natural :=
                 (if not Fifths then 0
                  elsif (Natural (Data.all (Data.all'First + 16
                                            + B.Byte_Count (Position)))
                         / (2 ** Which)) mod 2 = 1
                  then 16
                  else 0);

               Expected : constant N.Real :=
                 (Whole * N.Real (Factor)) * N.Real (Nibble + Fifth)
                 - Twice * N.Real (Minimum);
            begin
               if Decoded (Index) /= Expected then
                  if Wrong = 0 then
                     First := Index;
                  end if;
                  Wrong := Wrong + 1;
               end if;
            end;
         end loop;

         B.Free (Data);

         Assert (Wrong = 0,
                 Model_Runner.GGUF.Type_Name (Format)
                 & " disagrees with an element-wise reading on"
                 & Natural'Image (Wrong) & " of 256 elements, first at"
                 & N.Element_Count'Image (First));
      end Compare;
   begin
      Compare (Model_Runner.GGUF.Type_Q4_K, 144, Fifths => False);
      Compare (Model_Runner.GGUF.Type_Q5_K, 176, Fifths => True);
   end K_Quants_Match_An_Element_Wise_Reading;

   ------------------------------------------------
   -- Newer_Formats_Match_An_Element_Wise_Reading --
   ------------------------------------------------

   --  The formats added most recently, read the other way.
   --
   --  Each has a hand-built block earlier in this file with a handful of
   --  elements in it, and those blocks are worth less than they look: the
   --  three-bit one passed four wrong decoders before its values were chosen
   --  so that a wrong answer differed from the right one. This decodes a
   --  block of arbitrary bytes and compares every element against a reading
   --  that starts from the element and asks where its bits are, which is the
   --  check a hand-built block cannot be talked out of.

   procedure Newer_Formats_Match_An_Element_Wise_Reading
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      pragma Suppress (Validity_Check);

      Seed : Interfaces.Unsigned_32 := 20_260_811;

      function Next return Interfaces.Unsigned_32 is
      begin
         Seed := Seed * 1_664_525 + 1_013_904_223;
         return Seed;
      end Next;

      Decoded : N.Real_Array (0 .. 255);
      Ok      : Boolean;

      --  One and two, so a scale used as a minimum does not pass unnoticed.
      Whole : constant N.Real := 1.0;
      Twice : constant N.Real := 2.0;

      procedure Compare
        (Format : Model_Runner.GGUF.Tensor_Type;
         Width  : B.Byte_Count)
      is
         Per   : constant N.Element_Count :=
           N.Element_Count (Model_Runner.GGUF.Block_Elements (Format));
         Data  : B.Byte_Array_Access;
         Wrong : Natural := 0;
         First : N.Element_Count := 0;

         function Raw (At_Byte : Natural) return Natural
         is (Natural (Data.all (Data.all'First + B.Byte_Count (At_Byte))));

         --  Where each format keeps its half-precision factors, so they can
         --  be set to one and two whatever the layout.
         function Head (Which : Natural) return Natural is
         begin
            case Format is
               when Model_Runner.GGUF.Type_Q2_K =>
                  return (if Which = 0 then 80 else 82);
               when Model_Runner.GGUF.Type_Q3_K =>
                  return 108;
               when Model_Runner.GGUF.Type_Q5_1
                  | Model_Runner.GGUF.Type_Q4_1 =>
                  return (if Which = 0 then 0 else 2);
               when others =>
                  return 0;
            end case;
         end Head;

         --  The fifth bits of the legacy five-bit formats, as one number.
         function Fifths return Interfaces.Unsigned_32 is
            At_Byte : constant Natural :=
              (if Format = Model_Runner.GGUF.Type_Q5_0 then 2 else 4);
         begin
            return
              Interfaces.Unsigned_32 (Raw (At_Byte))
              + 256 * Interfaces.Unsigned_32 (Raw (At_Byte + 1))
              + 65536 * Interfaces.Unsigned_32 (Raw (At_Byte + 2))
              + 16777216 * Interfaces.Unsigned_32 (Raw (At_Byte + 3));
         end Fifths;
      begin
         B.Allocate (Width, Data);
         Assert (Data /= null, "could not allocate a block");

         for Index in Data.all'Range loop
            Data.all (Index) :=
              B.Byte (Interfaces.Shift_Right (Next, 24) and 16#FF#);
         end loop;

         --  The block scales are half precision, and arbitrary bytes there
         --  would make them infinite, which says nothing about layout.
         Data.all (Data.all'First + B.Byte_Count (Head (0))) := 16#00#;
         Data.all (Data.all'First + B.Byte_Count (Head (0)) + 1) := 16#3C#;
         if Format in Model_Runner.GGUF.Type_Q2_K
                    | Model_Runner.GGUF.Type_Q4_1
                    | Model_Runner.GGUF.Type_Q5_1
         then
            Data.all (Data.all'First + B.Byte_Count (Head (1))) := 16#00#;
            Data.all (Data.all'First + B.Byte_Count (Head (1)) + 1) := 16#40#;
         end if;

         Q.Decode_Blocks (Format, Data.all, 0, 1, Decoded (0 .. Per - 1), Ok);
         Assert (Ok, "the block was not decoded for "
                 & Model_Runner.GGUF.Type_Name (Format));

         for Index in 0 .. Per - 1 loop
            declare
               E : constant Natural := Natural (Index);
               Expected : N.Real := 0.0;
            begin
               case Format is
                  when Model_Runner.GGUF.Type_Q4_1 =>
                     declare
                        Byte : constant Natural := Raw (4 + E mod 16);
                        Nib  : constant Natural :=
                          (if E < 16 then Byte mod 16 else Byte / 16);
                     begin
                        Expected := Whole * N.Real (Nib) + Twice;
                     end;

                  when Model_Runner.GGUF.Type_Q5_0
                     | Model_Runner.GGUF.Type_Q5_1 =>
                     declare
                        Centred : constant Boolean :=
                          Format = Model_Runner.GGUF.Type_Q5_0;
                        Quants : constant Natural := (if Centred then 6 else 8);
                        Byte : constant Natural := Raw (Quants + E mod 16);
                        Nib  : constant Natural :=
                          (if E < 16 then Byte mod 16 else Byte / 16);
                        Bit  : constant Natural :=
                          Natural (Interfaces.Shift_Right (Fifths, E) and 1);
                     begin
                        Expected :=
                          Whole * N.Real (Nib + 16 * Bit
                                          - (if Centred then 16 else 0))
                          + (if Centred then 0.0 else Twice);
                     end;

                  when Model_Runner.GGUF.Type_BF16 =>
                     Expected :=
                       N.From_Bits
                         (Interfaces.Shift_Left
                            (Interfaces.Unsigned_32 (Raw (0))
                             + 256 * Interfaces.Unsigned_32 (Raw (1)), 16));

                  when Model_Runner.GGUF.Type_Q2_K =>
                     declare
                        Half  : constant Natural := E / 128;
                        Rest  : constant Natural := E mod 128;
                        Grp   : constant Natural := Rest / 32;
                        Up    : constant Natural := (Rest mod 32) / 16;
                        L     : constant Natural := E mod 16;
                        Which : constant Natural := Half * 8 + Grp * 2 + Up;
                        Sc    : constant Natural := Raw (Which);
                        Byte  : constant Natural :=
                          Raw (16 + Half * 32 + Up * 16 + L);
                        Level : constant Natural :=
                          (Byte / (2 ** (2 * Grp))) mod 4;
                     begin
                        Expected :=
                          Whole * N.Real (Sc mod 16) * N.Real (Level)
                          - Twice * N.Real (Sc / 16);
                     end;

                  when Model_Runner.GGUF.Type_Q3_K =>
                     declare
                        Half  : constant Natural := E / 128;
                        Rest  : constant Natural := E mod 128;
                        Grp   : constant Natural := Rest / 32;
                        Up    : constant Natural := (Rest mod 32) / 16;
                        L     : constant Natural := E mod 16;
                        Which : constant Natural := Half * 8 + Grp * 2 + Up;

                        --  Six bits in two pieces, as the decoder describes.
                        Band  : constant Natural := Which / 4;
                        Place : constant Natural := Which mod 4;
                        Byte4 : constant Natural :=
                          Raw (96 + (if Band mod 2 = 0 then Place
                                     else Place + 4));
                        Low4  : constant Natural :=
                          (if Band < 2 then Byte4 mod 16 else Byte4 / 16);
                        Top2  : constant Natural :=
                          (Raw (96 + Place + 8) / (2 ** (2 * Band))) mod 4;

                        Byte  : constant Natural :=
                          Raw (32 + Half * 32 + Up * 16 + L);
                        Level : constant Natural :=
                          (Byte / (2 ** (2 * Grp))) mod 4;
                        Mask  : constant Natural := Raw (Up * 16 + L);
                        Lifted : constant Boolean :=
                          (Mask / (2 ** (Half * 4 + Grp))) mod 2 = 1;
                     begin
                        Expected :=
                          Whole * N.Real (Low4 + 16 * Top2 - 32)
                          * N.Real (if Lifted then Level else Level - 4);
                     end;

                  when others =>
                     null;
               end case;

               if Decoded (Index) /= Expected then
                  if Wrong = 0 then
                     First := Index;
                  end if;
                  Wrong := Wrong + 1;
               end if;
            end;
         end loop;

         B.Free (Data);

         Assert (Wrong = 0,
                 Model_Runner.GGUF.Type_Name (Format)
                 & " disagrees with an element-wise reading on"
                 & Natural'Image (Wrong) & " of"
                 & N.Element_Count'Image (Per) & " elements, first at"
                 & N.Element_Count'Image (First));
      end Compare;
   begin
      Compare (Model_Runner.GGUF.Type_BF16, 2);
      Compare (Model_Runner.GGUF.Type_Q4_1, 20);
      Compare (Model_Runner.GGUF.Type_Q5_0, 22);
      Compare (Model_Runner.GGUF.Type_Q5_1, 24);
      Compare (Model_Runner.GGUF.Type_Q2_K, 84);
      Compare (Model_Runner.GGUF.Type_Q3_K, 110);
   end Newer_Formats_Match_An_Element_Wise_Reading;

   -------------------------------------------
   -- A_Model_In_Several_Files_Reads_As_One --
   -------------------------------------------

   --  A safetensors file: eight bytes of length, a JSON header, then the
   --  bytes the header names, each range counted from the header's end.
   function Safetensors_Image (Header : String; Data : B.Byte_Array) return B.Byte_Array is
      Image : B.Byte_Array (0 .. 7 + B.Byte_Count (Header'Length) + Data'Length);
      Left  : Interfaces.Unsigned_64 := Header'Length;
   begin
      for Index in B.Byte_Count range 0 .. 7 loop
         Image (Index) := B.Byte (Left and 16#FF#);
         Left := Interfaces.Shift_Right (Left, 8);
      end loop;
      for Index in Header'Range loop
         Image (7 + B.Byte_Count (Index - Header'First + 1)) := Character'Pos (Header (Index));
      end loop;
      Image (8 + B.Byte_Count (Header'Length) .. Image'Last) := Data;
      return Image;
   end Safetensors_Image;

   procedure Read_Safetensors
     (Image : B.Byte_Array; Into : in out Model_Runner.Safetensors.Table; Status : out E.Error_Info)
   is
      Copy   : aliased constant B.Byte_Array := Image;
      Source : Model_Runner.Byte_Sources.Memory.Buffer_Source (Copy'Access);
   begin
      Model_Runner.Safetensors.Read (Into, Source, Status);
   end Read_Safetensors;

   --  llama.cpp's tiled byte products (Accumulate_Rows asked Tiled) sum
   --  another order than the row kernels and nothing else: for every format
   --  they cover, a partial row group, a vector count that is not a
   --  multiple of eight and a row longer than one unpacked span, they agree
   --  with the row kernels to binary32 rounding, add to the sums rather than
   --  overwrite them, and write nothing outside them; below eight vectors
   --  they are the row kernels to the bit -- but for one vector of Q6_K,
   --  which has llama.cpp's word-scaled token kernel and agrees to rounding.
   procedure Tiled_Products_Agree_With_The_Row_Kernels (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package QI renames Model_Runner.Quantization.Integers;
      Deep : constant Boolean := Model_Runner.Platform.Byte_Products;
      Formats : constant array (1 .. 6) of G.Tensor_Type :=
        [G.Type_Q4_K, G.Type_Q6_K, G.Type_IQ3_XXS, G.Type_IQ3_S, G.Type_IQ4_XS, G.Type_Q8_0];
      Columns : constant N.Element_Count := 2304;
      Rows : constant N.Element_Count := 22;
      Count : constant N.Element_Count := 11;
      Seed : Interfaces.Unsigned_32 := 16#2545F491#;
      function Next return Interfaces.Unsigned_32 is
      begin
         Seed := Seed * 1664525 + 1013904223;
         return Interfaces.Shift_Right (Seed, 8);
      end Next;
      Input : N.Real_Array (0 .. Count * Columns - 1);
   begin
      if not Deep then
         return;
      end if;
      QI.Use_Deep_Rows (True);
      for I in Input'Range loop
         Input (I) := N.Real (Integer (Next mod 2001) - 1000) / 1000.0;
      end loop;
      for Format of Formats loop
         declare
            Per : constant N.Element_Count := N.Element_Count (G.Block_Elements (Format));
            Width : constant B.Byte_Count := B.Byte_Count (G.Block_Bytes (Format));
            Blocks : constant N.Element_Count := Columns / Per;
            Row_Bytes : constant B.Byte_Count := Width * B.Byte_Count (Blocks);
            --  The block's scale: a half of about a hundredth, where each
            --  format keeps it.
            Scale_At : constant B.Byte_Count := (if Format = G.Type_Q6_K then 208 else 0);
            Data : B.Byte_Array (0 .. Row_Bytes * B.Byte_Count (Rows) - 1);
            Values : QI.Signed_Array (0 .. Input'Length - 1);
            Scales : N.Real_Array (0 .. Input'Length / 32 - 1);
            Totals : QI.Sum_Array (Scales'Range);
            Halves : QI.Sum_Array (0 .. Input'Length / 16 - 1);
            Ok : Boolean;
            Plain, Tiled : N.Wide_Real_Array (0 .. Rows * Count + 1);
            Largest, Worst : N.Wide_Real := 0.0;
         begin
            for I in Data'Range loop
               Data (I) := B.Byte (Next mod 256);
            end loop;
            for Block in 0 .. B.Byte_Count (Rows) * B.Byte_Count (Blocks) - 1 loop
               Data (Block * Width + Scale_At) := 16#1F#;
               Data (Block * Width + Scale_At + 1) := 16#21#;
               if Format = G.Type_Q4_K then
                  --  And its minimum's scale, the half after.
                  Data (Block * Width + 2) := 16#1F#;
                  Data (Block * Width + 3) := 16#21#;
               end if;
            end loop;
            QI.Quantize_Vectors (Input, Count, Columns, Values, Scales, Totals, Halves, Ok,
                                 Super => QI.Supers_Vectors (Format));
            Assert (Ok, "tiled: the activations would not pack");
            for Taken in N.Element_Count range 1 .. Count loop
               if Taken = 1 or else Taken >= 7 then
                  Plain := [others => 0.25];
                  Tiled := [others => 0.25];
                  QI.Accumulate_Rows (Format, Data, 0, Row_Bytes, Rows, Blocks, Values, Scales, Totals, Halves,
                                      0, Columns, Taken, Plain (1 .. Rows * Taken), Ok);
                  Assert (Ok, "tiled: the row kernel declined " & G.Tensor_Type'Image (Format));
                  QI.Accumulate_Rows (Format, Data, 0, Row_Bytes, Rows, Blocks, Values, Scales, Totals, Halves,
                                      0, Columns, Taken, Tiled (1 .. Rows * Taken), Ok, Tiled => True);
                  Assert (Ok, "tiled: the tiled kernel declined " & G.Tensor_Type'Image (Format));
                  Assert (Tiled (0) = 0.25 and then Tiled (Rows * Taken + 1) = 0.25,
                          "tiled: a sum outside the call's was written");
                  for I in 1 .. Rows * Taken loop
                     Largest := N.Wide_Real'Max (Largest, abs (Plain (I) - 0.25));
                     Worst := N.Wide_Real'Max (Worst, abs (Tiled (I) - Plain (I)));
                     if Taken < 8 and then (Taken > 1 or else Format /= G.Type_Q6_K) then
                        Assert (Tiled (I) = Plain (I),
                                "tiled: below eight vectors the row kernel was not taken "
                                & G.Tensor_Type'Image (Format));
                     end if;
                  end loop;
               end if;
            end loop;
            Assert (Largest > 0.0 and then Worst <= 1.0e-5 * Largest,
                    "tiled: " & G.Tensor_Type'Image (Format) & " differs by" & Worst'Image
                    & " of" & Largest'Image);
         end;
      end loop;
   end Tiled_Products_Agree_With_The_Row_Kernels;

   --  A VAE published as safetensors is read by its table: each tensor's
   --  type, shape and bytes where the header says, the metadata passed over.
   procedure Safetensors_Are_Read_By_Their_Table (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package S renames Model_Runner.Safetensors;
      Header : constant String :=
        "{""__metadata__"":{""format"":""pt""},"
        & """decoder.conv_out.weight"":{""dtype"":""BF16"",""shape"":[2,1,1,2],""data_offsets"":[8,16]},"
        & """decoder.conv_out.bias"":{""dtype"":""F32"",""shape"":[2],""data_offsets"":[0,8]}}   ";
      Data   : B.Byte_Array (0 .. 15);
      Table  : S.Table;
      Status : E.Error_Info;
   begin
      for Index in Data'Range loop
         Data (Index) := B.Byte (Index + 1);
      end loop;
      Read_Safetensors (Safetensors_Image (Header, Data), Table, Status);
      Assert (E.Is_Ok (Status), "a well-made header was refused: " & E.Error_Code'Image (Status.Code));
      Assert (S.Count (Table) = 2, "the metadata was taken for a tensor, or a tensor was lost");
      Assert (S.Data_Start (Table) = 8 + B.Byte_Count (Header'Length), "the data were not found after the header");
      declare
         Weight : constant Natural := S.Find (Table, "decoder.conv_out.weight");
         Bias   : constant Natural := S.Find (Table, "decoder.conv_out.bias");
      begin
         Assert (Weight > 0 and then Bias > 0 and then S.Find (Table, "decoder.conv_in.weight") = 0,
                 "a tensor was not found by its name, or one not there was");
         Assert (S.Name (Table, Weight) = "decoder.conv_out.weight", "a tensor's name was not kept");
         declare
            W : constant S.Tensor_Info := S.Info (Table, Weight);
            V : constant S.Tensor_Info := S.Info (Table, Bias);
         begin
            Assert (W.Element = Model_Runner.GGUF.Type_BF16 and then W.Rank = 4
                    and then S."=" (W.Shape, [2, 1, 1, 2]) and then W.Elements = 4,
                    "a convolution's type and shape were not read as written");
            Assert (W.Data_Offset = S.Data_Start (Table) + 8 and then W.Data_Length = 8
                    and then V.Data_Offset = S.Data_Start (Table) and then V.Data_Length = 8
                    and then V.Element = Model_Runner.GGUF.Type_F32 and then V.Rank = 1,
                    "a tensor's bytes were not placed where its range says");
         end;
      end;
   end Safetensors_Are_Read_By_Their_Table;

   --  A header the format does not allow is refused, saying what is wrong,
   --  and leaves no table behind: not read as far as it goes.
   procedure Safetensors_Headers_Are_Held_To_The_File (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package S renames Model_Runner.Safetensors;
      Data : constant B.Byte_Array (0 .. 15) := [others => 0];

      function Entry_Of (Name, Kind, Shape, Offsets : String) return String
      is ("""" & Name & """:{""dtype"":""" & Kind & """,""shape"":" & Shape & ",""data_offsets"":" & Offsets & "}");

      procedure Expect (Header : String; Code : E.Error_Code; What : String; With_Data : B.Byte_Array := Data) is
         Table  : S.Table;
         Status : E.Error_Info;
      begin
         Read_Safetensors (Safetensors_Image (Header, With_Data), Table, Status);
         Assert (Status.Code = Code, What & ": " & E.Error_Code'Image (Status.Code));
         if Code = E.No_Error then
            Assert (S.Count (Table) = 1 and then S.Find (Table, "a") = 1, What & ": its tensor was not kept");
         else
            Assert (S.Count (Table) = 0 and then S.Find (Table, "a") = 0, What & ": a table was left behind");
         end if;
      end Expect;

      Good : constant String := Entry_Of ("a", "F32", "[2]", "[0,8]");
   begin
      Expect ("{" & Good & "}", E.No_Error, "a good header");
      declare
         Table  : S.Table;
         Status : E.Error_Info;
      begin
         Read_Safetensors ([1, 0, 0], Table, Status);
         Assert (Status.Code = E.GGUF_Truncated, "a file shorter than its length was read");
         Read_Safetensors (Safetensors_Image ("{}", Data) (0 .. 8), Table, Status);
         Assert (Status.Code = E.GGUF_Truncated, "a header past the file's end was read");
      end;
      Expect ("{" & Good & ",", E.GGUF_Safetensors_Header_Invalid, "a header that is not JSON");
      Expect ("[1]", E.GGUF_Safetensors_Header_Invalid, "a header that is not an object");
      Expect ("{" & Good & "," & Good & "}", E.GGUF_Safetensors_Header_Invalid, "a tensor named twice");
      Expect ("{""a"":{""dtype"":""F32"",""shape"":[2]}}", E.GGUF_Safetensors_Header_Invalid, "a tensor with no range");
      Expect ("{" & Entry_Of ("a", "F64", "[1]", "[0,8]") & "}", E.GGUF_Unsupported_Tensor_Type,
              "an element type not read here");
      Expect ("{" & Entry_Of ("a", "F32", "[1,1,1,1,1]", "[0,4]") & "}", E.GGUF_Invalid_Tensor_Rank,
              "five dimensions");
      Expect ("{" & Entry_Of ("a", "F32", "[-1]", "[0,4]") & "}", E.GGUF_Safetensors_Header_Invalid,
              "a negative dimension");
      Expect ("{" & Entry_Of ("a", "F32", "[1.5]", "[0,4]") & "}", E.GGUF_Safetensors_Header_Invalid,
              "a dimension that is not whole");
      Expect ("{" & Entry_Of ("a", "F32", "[3]", "[0,8]") & "}", E.GGUF_Safetensors_Header_Invalid,
              "a range shorter than the shape");
      Expect ("{" & Entry_Of ("a", "F32", "[2]", "[8,0]") & "}", E.GGUF_Safetensors_Header_Invalid,
              "a range that ends before it begins");
      Expect ("{" & Entry_Of ("a", "F32", "[6]", "[0,24]") & "}", E.GGUF_Tensor_Out_Of_Bounds,
              "a range past the file's end");
      Expect ("{" & Good & "," & Entry_Of ("b", "F16", "[4]", "[4,12]") & "}", E.GGUF_Tensor_Overlap,
              "two ranges that overlap");
      Expect ("{"""":{""dtype"":""F32"",""shape"":[2],""data_offsets"":[0,8]}}", E.GGUF_Empty_Tensor_Name,
              "a tensor with no name");
      Expect ("{""__metadata__"":[1]," & Good & "}", E.GGUF_Safetensors_Header_Invalid,
              "metadata that is not an object");
   end Safetensors_Headers_Are_Held_To_The_File;

   --  A model cut into shards is read as the model it was cut from.
   --
   --  Above a few tens of gigabytes a published model is not one file: the
   --  converter writes `<stem>-00001-of-00003.gguf` and puts `split.no`,
   --  `split.count` and `split.tensors.count` in each of them. Read as one
   --  file the first shard is a perfectly well-formed container holding a
   --  third of a model, which is why this was worth building: what came out
   --  before was a refusal naming a tensor that is simply in another file.
   --
   --  Built here rather than measured on a published model because the
   --  claim is about the merge and not about any one model: two shards, the
   --  tensors named once between them, and every byte of every tensor
   --  compared against what it was written from.
   procedure A_Model_In_Several_Files_Reads_As_One
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      package Shards renames Model_Runner.GGUF.Shards;
      package Sources renames Model_Runner.Byte_Sources;

      Stem : constant String := "obj/split-fixture";
      One  : constant String := Stem & "-00001-of-00002.gguf";
      Two  : constant String := Stem & "-00002-of-00002.gguf";

      Front : constant N.Real_Array := Fixtures.Sequence (12, 1);
      Back  : constant N.Real_Array := Fixtures.Sequence (8, 2);

      --  Write one shard: which it is, how many there are, how many tensors
      --  they hold between them, and its own share of them.
      procedure Put_Shard
        (Path : String; Index, Count, Across : Natural; Leading : Boolean)
      is
         Builder : Fixtures.Builder;
         Image   : B.Byte_Array_Access;
         Output  : Ada.Streams.Stream_IO.File_Type;
      begin
         Fixtures.Reset (Builder);

         if Leading then
            --  Only the first shard carries the model's own metadata, which
            --  is what makes the others unreadable alone and this one
            --  readable and wrong.
            Fixtures.Add_String (Builder, "general.architecture", "llama");
            Fixtures.Add_String (Builder, "general.name", "split fixture");
         end if;

         Fixtures.Add_U32
           (Builder, Model_Runner.GGUF.Split_Index_Key,
            Interfaces.Unsigned_32 (Index));
         Fixtures.Add_U32
           (Builder, Model_Runner.GGUF.Split_Count_Key,
            Interfaces.Unsigned_32 (Count));
         Fixtures.Add_U32
           (Builder, Model_Runner.GGUF.Split_Tensors_Key,
            Interfaces.Unsigned_32 (Across));

         if Leading then
            Fixtures.Add_Tensor
              (Builder, "token_embd.weight", [4, 3], G.Type_F32,
               Fixtures.Encode_F32 (Front));
         else
            Fixtures.Add_Tensor
              (Builder, "output_norm.weight", [8], G.Type_F32,
               Fixtures.Encode_F32 (Back));
         end if;

         Fixtures.Build (Builder, Image);

         Ada.Streams.Stream_IO.Create
           (Output, Ada.Streams.Stream_IO.Out_File, Path);
         B.Byte_Array'Write
           (Ada.Streams.Stream_IO.Stream (Output), Image.all);
         Ada.Streams.Stream_IO.Close (Output);
         B.Free (Image);
      end Put_Shard;

      --  Read a tensor's bytes back through the set that holds it and
      --  compare them with the values it was written from.
      procedure Same_Bytes
        (Held   : Model_Runner.GGUF.Containers.Container;
         From   : in out Shards.Shard_Set;
         Name   : String;
         Values : N.Real_Array)
      is
         Where  : constant Natural :=
           Model_Runner.GGUF.Containers.Find_Tensor (Held, Name);
         Wanted : constant B.Byte_Array := Fixtures.Encode_F32 (Values);
         Status : E.Error_Info;
      begin
         Assert (Where /= 0, "the merged model has no tensor " & Name);

         declare
            Got : B.Byte_Array (1 .. Wanted'Length);
         begin
            Shards.Read
              (From,
               B.Byte_Count
                 (Model_Runner.GGUF.Containers.Tensor_Offset (Held, Where)),
               Got, Status);
            Assert (E.Is_Ok (Status),
                    "the bytes of " & Name & " would not read back: "
                    & E.Error_Code'Image (Status.Code));
            Assert (Got = Wanted,
                    "the bytes of " & Name
                    & " are not the bytes it was written from, so its "
                    & "offset was rebased to the wrong place");
         end;
      end Same_Bytes;

      Status : E.Error_Info;
   begin
      Put_Shard (One, 0, 2, 2, True);
      Put_Shard (Two, 1, 2, 2, False);

      --  The convention, asserted rather than trusted: everything else here
      --  rests on the second shard being found from the first one's name.
      Assert (Shards.Is_Shard_Name (One),
              "the convention did not recognize its own name: " & One);
      Assert (not Shards.Is_Shard_Name ("obj/plain-model.gguf"),
              "a plain path was taken for a shard's name");
      Assert (Shards.Shard_Path (One, 2, 2) = Two,
              "the second shard's path was derived as "
              & Shards.Shard_Path (One, 2, 2) & " and not " & Two);

      --  A model in two files weighs both: what a run weighs against the
      --  device is the whole model, not its first file.
      Assert (Shards.Total_Size (One)
              = B.Byte_Count (Ada.Directories.Size (One))
                + B.Byte_Count (Ada.Directories.Size (Two)),
              "a model in two files was weighed at"
              & B.Byte_Count'Image (Shards.Total_Size (One))
              & " bytes, not the two files' sum");
      Assert (Shards.Total_Size ("obj/no-such-model.gguf") = 0,
              "a model that is not there weighs something");

      --  Both files, read as the one model they are.
      declare
         Set  : Shards.Shard_Set;
         Held : Model_Runner.GGUF.Containers.Container;
      begin
         Shards.Open_Model (Set, Held, One, Status => Status);
         Assert (E.Is_Ok (Status),
                 "a model in two files would not open: "
                 & E.Error_Code'Image (Status.Code));

         Assert (Shards.Parts (Set) = 2,
                 "the set opened" & Natural'Image (Shards.Parts (Set))
                 & " files where the first says there are two");
         Assert (Model_Runner.GGUF.Containers.Tensor_Count (Held) = 2,
                 "the merged model holds"
                 & Natural'Image
                     (Model_Runner.GGUF.Containers.Tensor_Count (Held))
                 & " tensors where the two files hold two between them");

         --  The first shard's tensor is where it always was and the
         --  second's is rebased past the whole of the first file, which is
         --  the whole of what the merge does and the one thing that can go
         --  wrong without anything saying so.
         Same_Bytes (Held, Set, "token_embd.weight", Front);
         Same_Bytes (Held, Set, "output_norm.weight", Back);

         --  Each part where it lies: the first at nought for its file's
         --  length, the second straight after it for its own, and a part
         --  the set does not hold nought long, starting nowhere and mapped
         --  nowhere.
         declare
            First_Size  : constant B.Byte_Count :=
              B.Byte_Count (Ada.Directories.Size (One));
            Second_Size : constant B.Byte_Count :=
              B.Byte_Count (Ada.Directories.Size (Two));
         begin
            Assert (Shards.Part_Start (Set, 1) = 0,
                    "the first part starts at"
                    & B.Byte_Count'Image (Shards.Part_Start (Set, 1)));
            Assert (Shards.Part_Length (Set, 1) = First_Size,
                    "the first part is"
                    & B.Byte_Count'Image (Shards.Part_Length (Set, 1))
                    & " long where its file is"
                    & B.Byte_Count'Image (First_Size));
            Assert (Shards.Part_Start (Set, 2) = First_Size,
                    "the second part starts at"
                    & B.Byte_Count'Image (Shards.Part_Start (Set, 2))
                    & " and not past the whole of the first file");
            Assert (Shards.Part_Length (Set, 2) = Second_Size,
                    "the second part is"
                    & B.Byte_Count'Image (Shards.Part_Length (Set, 2))
                    & " long where its file is"
                    & B.Byte_Count'Image (Second_Size));
            Assert (Shards.Part_Start (Set, 3) = 0
                    and then Shards.Part_Length (Set, 3) = 0
                    and then System."=" (Shards.Part_Base (Set, 3),
                                         System.Null_Address),
                    "a part the set does not hold has a place");

            --  Mapped, each part's bytes are at its own base: the joined
            --  span's byte Part_Start + K is the byte at Part_Base + K,
            --  which is what a caller taking the parts where they lie
            --  reads instead of the set. Every byte of both files is
            --  compared with what the set reads at the same offset.
            if Shards.Parts_Mapped (Set) then
               for Index in 1 .. 2 loop
                  declare
                     Length : constant B.Byte_Count :=
                       Shards.Part_Length (Set, Index);
                     Lying  : B.Byte_Array (1 .. Length)
                       with Import, Address => Shards.Part_Base (Set, Index);
                     Read   : B.Byte_Array (1 .. Length);
                  begin
                     Shards.Read
                       (Set, Shards.Part_Start (Set, Index), Read, Status);
                     Assert (E.Is_Ok (Status),
                             "part" & Index'Image & " would not read");
                     Assert (Lying = Read,
                             "part" & Index'Image & "'s mapping holds other "
                             & "bytes than the set reads at its start");
                  end;
               end loop;
            else
               --  Where the host does not map, no part has a base.
               for Index in 1 .. 2 loop
                  Assert (System."=" (Shards.Part_Base (Set, Index),
                                      System.Null_Address),
                          "a part of a set not wholly mapped has a base "
                          & "while Parts_Mapped says no");
               end loop;
            end if;
         end;

         Shards.Close (Set);
         Assert (not Shards.Parts_Mapped (Set),
                 "a closed set says its parts are mapped");
      end;

      --  Read rather than mapped, the parts are where they were and have
      --  no base: Parts_Mapped says no, and a caller reads the set.
      declare
         Set  : Shards.Shard_Set;
         Held : Model_Runner.GGUF.Containers.Container;
      begin
         Shards.Open_Model
           (Set, Held, One,
            Policy => Sources.Files.Mapping_Disabled, Status => Status);
         Assert (E.Is_Ok (Status),
                 "a model in two files would not open unmapped: "
                 & E.Error_Code'Image (Status.Code));
         Assert (not Shards.Parts_Mapped (Set),
                 "a set opened unmapped says its parts are mapped");
         Assert (Shards.Part_Start (Set, 2) = Shards.Part_Length (Set, 1),
                 "unmapped, the second part does not follow the first");
         Assert (System."=" (Shards.Part_Base (Set, 1), System.Null_Address),
                 "an unmapped part has a base");
         Same_Bytes (Held, Set, "output_norm.weight", Back);
         Shards.Close (Set);
         Model_Runner.GGUF.Containers.Close (Held);
      end;

      --  And the first shard alone, which is a container the parser is
      --  right to accept and the model layer has to refuse.
      declare
         Alone : Sources.Files.File_Source;
         Held  : Model_Runner.GGUF.Containers.Container;
         Ready : Model_Runner.Llama.Model;
      begin
         Sources.Files.Open (Alone, One, Status => Status);
         Assert (E.Is_Ok (Status), "the first shard would not open");

         Model_Runner.GGUF.Containers.Reader.Parse
           (Held, Alone, Status => Status);
         Assert (E.Is_Ok (Status),
                 "a shard is a well-formed container and the parser refused "
                 & "it: " & E.Error_Code'Image (Status.Code));

         Model_Runner.Llama.Prepare (Ready, Held, Alone, Status => Status);
         Assert (Status.Code = E.GGUF_Shards_Missing,
                 "a model given one of its two files was refused with "
                 & E.Error_Code'Image (Status.Code)
                 & " instead of saying that files were missing");

         Sources.Files.Close (Alone);
      end;

      --  A shard that says it is a different one than its name does. The
      --  order is what every offset in the merged model rests on, so a set
      --  assembled in the wrong order would read tensors out of the wrong
      --  files and say nothing about it.
      Put_Shard (Two, 5, 2, 2, False);

      declare
         Set  : Shards.Shard_Set;
         Held : Model_Runner.GGUF.Containers.Container;
      begin
         Shards.Open_Model (Set, Held, One, Status => Status);
         Assert (Status.Code = E.GGUF_Shard_Out_Of_Order,
                 "a shard numbered five in a set of two was taken with "
                 & E.Error_Code'Image (Status.Code));
         Shards.Close (Set);
      end;

      --  And one that disagrees with the first about how many there are,
      --  which is the same mistake the other way round: a file from one
      --  set beside a file from another.
      Put_Shard (Two, 1, 3, 2, False);

      declare
         Set  : Shards.Shard_Set;
         Held : Model_Runner.GGUF.Containers.Container;
      begin
         Shards.Open_Model (Set, Held, One, Status => Status);
         Assert (Status.Code = E.GGUF_Shard_Count_Disagrees,
                 "a shard from a set of three beside one from a set of two "
                 & "was taken with " & E.Error_Code'Image (Status.Code));
         Shards.Close (Set);
      end;

      --  And a first shard whose count is not a count. Read as no split at
      --  all, a shard of two with `split.count` written as text loaded as
      --  a model in one file and refused over a tensor in the other.
      declare
         Builder : Fixtures.Builder;
         Image   : B.Byte_Array_Access;
         Output  : Ada.Streams.Stream_IO.File_Type;
         Set     : Shards.Shard_Set;
         Held    : Model_Runner.GGUF.Containers.Container;
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
         Fixtures.Add_U32 (Builder, Model_Runner.GGUF.Split_Index_Key, 0);
         Fixtures.Add_String (Builder, Model_Runner.GGUF.Split_Count_Key, "two");
         Fixtures.Add_Tensor
           (Builder, "token_embd.weight", [4, 3], G.Type_F32,
            Fixtures.Encode_F32 (Front));
         Fixtures.Build (Builder, Image);
         Ada.Streams.Stream_IO.Create
           (Output, Ada.Streams.Stream_IO.Out_File, One);
         B.Byte_Array'Write
           (Ada.Streams.Stream_IO.Stream (Output), Image.all);
         Ada.Streams.Stream_IO.Close (Output);
         B.Free (Image);

         Shards.Open_Model (Set, Held, One, Status => Status);
         Assert (Status.Code = E.GGUF_Metadata_Type_Mismatch,
                 "a split count written as text was taken with "
                 & E.Error_Code'Image (Status.Code));
         Shards.Close (Set);
      end;

      --  And a set whose second file is not there says so rather than
      --  reporting whatever the first tensor it cannot find is called.
      Put_Shard (One, 0, 2, 2, True);
      Ada.Directories.Delete_File (Two);

      declare
         Set  : Shards.Shard_Set;
         Held : Model_Runner.GGUF.Containers.Container;
      begin
         Shards.Open_Model (Set, Held, One, Status => Status);
         Assert (E.Is_Error (Status),
                 "a model missing one of its two files opened anyway");
         --  Said as the second file not opening, and naming it -- not some
         --  other refusal of the set.
         Assert (E.Text_Of (Status, "shard") = Two,
                 "a missing second file was refused as "
                 & E.Error_Code'Image (Status.Code) & " naming "
                 & E.Text_Of (Status, "shard") & ", not as its own absence");
         Shards.Close (Set);
      end;

      Ada.Directories.Delete_File (One);

      --  More files than this build will hold open, and a first shard whose
      --  name does not say which one it is. Both are asked of Open_Rest
      --  directly, because both are refusals about the set of files rather
      --  than about anything inside them -- and the second cannot be
      --  reached through a name the convention accepts, which is the whole
      --  of what it is about.
      declare
         Plain : constant String := "obj/split-fixture-plain.gguf";
         Set   : Shards.Shard_Set;
      begin
         Put_Shard (Plain, 0, 2, 2, True);

         Shards.Open (Set, Plain, Status => Status);
         Assert (E.Is_Ok (Status), "the plainly named shard would not open");

         Shards.Open_Rest (Set, Shards.Max_Shards + 1, Status);
         Assert (Status.Code = E.GGUF_Shard_Count_Too_Large,
                 "a model claiming more files than this build opens was "
                 & "taken with " & E.Error_Code'Image (Status.Code));

         Shards.Open_Rest (Set, 2, Status);
         Assert (Status.Code = E.GGUF_Shard_Name_Unusable,
                 "a first shard whose name does not say which it is was "
                 & "taken with " & E.Error_Code'Image (Status.Code));

         Shards.Close (Set);
         Ada.Directories.Delete_File (Plain);
      end;
   end A_Model_In_Several_Files_Reads_As_One;

   --  Explicit GGUF files contribute tensors without pretending to be
   --  numbered pieces of the backbone. A PLE-only file has one deliberate
   --  exception to the ordinary duplicate-name rule: it replaces the
   --  backbone's per-layer embedding table.
   procedure Auxiliary_GGUF_Shards_Are_Merged_Safely
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      package Shards renames Model_Runner.GGUF.Shards;

      Main_Path : constant String := "obj/auxiliary-main.gguf";
      Bare_Path : constant String := "obj/auxiliary-bare.gguf";
      PLE_Path  : constant String := "obj/auxiliary-ple.gguf";
      More_Path : constant String := "obj/auxiliary-more.gguf";
      Bad_Path  : constant String := "obj/auxiliary-bad.gguf";

      Token : constant N.Real_Array := Fixtures.Sequence (6, 1);
      Old_PLE : constant N.Real_Array := Fixtures.Sequence (8, 2);
      New_PLE : constant N.Real_Array := Fixtures.Sequence (8, 20);
      Norm : constant N.Real_Array := Fixtures.Sequence (4, 3);

      procedure Put
        (Path       : String;
         First_Name : String;
         First      : N.Real_Array;
         Second_Name : String := "";
         Second      : N.Real_Array := [1 => 0.0];
         Split_Marks : Boolean := False)
      is
         Builder : Fixtures.Builder;
         Image   : B.Byte_Array_Access;
         Output  : Ada.Streams.Stream_IO.File_Type;
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "gemma3n");
         if Split_Marks then
            --  Explicit auxiliaries are exact files. These keys are not a
            --  request to discover or validate a numbered backbone set.
            Fixtures.Add_U32
              (Builder, Model_Runner.GGUF.Split_Index_Key, 7);
            Fixtures.Add_U32
              (Builder, Model_Runner.GGUF.Split_Count_Key, 19);
         end if;
         Fixtures.Add_Tensor
           (Builder, First_Name, [G.U64 (First'Length)], G.Type_F32,
            Fixtures.Encode_F32 (First));
         if Second_Name /= "" then
            Fixtures.Add_Tensor
              (Builder, Second_Name, [G.U64 (Second'Length)], G.Type_F32,
               Fixtures.Encode_F32 (Second));
         end if;
         Fixtures.Build (Builder, Image);
         Ada.Streams.Stream_IO.Create
           (Output, Ada.Streams.Stream_IO.Out_File, Path);
         B.Byte_Array'Write
           (Ada.Streams.Stream_IO.Stream (Output), Image.all);
         Ada.Streams.Stream_IO.Close (Output);
         B.Free (Image);
      end Put;

      procedure Same
        (Held   : Containers.Container;
         Source : in out Shards.Shard_Set;
         Name   : String;
         Wanted : N.Real_Array)
      is
         Index  : constant Natural := Containers.Find_Tensor (Held, Name);
         Bytes  : constant B.Byte_Array := Fixtures.Encode_F32 (Wanted);
         Got    : B.Byte_Array (1 .. Bytes'Length);
         Status : E.Error_Info;
      begin
         Assert (Index /= 0, "the auxiliary merge lost " & Name);
         Shards.Read
           (Source, B.Byte_Count (Containers.Tensor_Offset (Held, Index)),
            Got, Status);
         Assert (E.Is_Ok (Status), "the merged bytes of " & Name & " did not read");
         Assert (Got = Bytes, "the merged bytes of " & Name & " came from the wrong file");
      end Same;

      Status : E.Error_Info;
   begin
      Put
        (Main_Path, "token_embd.weight", Token,
         "per_layer_token_embd.weight", Old_PLE);
      Put (Bare_Path, "token_embd.weight", Token);
      Put
        (PLE_Path, "per_layer_token_embd.weight", New_PLE,
         Split_Marks => True);
      Put (More_Path, "output_norm.weight", Norm);

      --  The real-artifact evidence rule is deterministic on tiny files: a
      --  backbone carrying the tensor is refused, while the same model split
      --  into a bare backbone and an explicit PLE sidecar is admissible.
      declare
         State : External_PLE_Evidence.Backbone_State;
      begin
         External_PLE_Evidence.Check (Main_Path, State, Status);
         Assert
           (E.Is_Ok (Status)
            and then State = External_PLE_Evidence.PLE_Still_In_Backbone,
            "a backbone containing PLE was accepted as external-PLE evidence");

         External_PLE_Evidence.Check (Bare_Path, State, Status);
         Assert
           (E.Is_Ok (Status)
            and then State = External_PLE_Evidence.External_PLE_Required,
            "a bare backbone was not accepted as external-PLE evidence");
      end;

      declare
         Source : Shards.Shard_Set;
         Held   : Containers.Container;
         Extra  : constant Model_Runner.Text.Bounded_List :=
           [1 => Model_Runner.Text.To_Bounded (PLE_Path)];
      begin
         Shards.Open_Model
           (Source, Held, Bare_Path, Extra, Status => Status);
         Assert
           (E.Is_Ok (Status),
            "a bare backbone and external PLE sidecar would not open");
         Same (Held, Source, "per_layer_token_embd.weight", New_PLE);
         Shards.Close (Source);
      end;

      declare
         Source : Shards.Shard_Set;
         Held   : Containers.Container;
         Extra  : constant Model_Runner.Text.Bounded_List :=
           [Model_Runner.Text.To_Bounded (PLE_Path),
            Model_Runner.Text.To_Bounded (More_Path)];
      begin
         Shards.Open_Model
           (Source, Held, Main_Path, Extra, Status => Status);
         Assert
           (E.Is_Ok (Status),
            "explicit GGUF shards would not open: "
            & E.Error_Code'Image (Status.Code));
         Assert
           (Shards.Parts (Source) = 3,
            "the backbone and two auxiliaries did not remain open");
         Assert
           (Containers.Tensor_Count (Held) = 3,
            "the PLE replacement was appended instead of replacing");
         Same (Held, Source, "token_embd.weight", Token);
         Same (Held, Source, "per_layer_token_embd.weight", New_PLE);
         Same (Held, Source, "output_norm.weight", Norm);
         Shards.Close (Source);
      end;

      --  Precedence is not silently order-dependent: one external PLE may
      --  replace the backbone, but two competing external PLE tables are a
      --  duplicate rather than a last-one-wins policy.
      declare
         Source : Shards.Shard_Set;
         Held   : Containers.Container;
         Extra  : constant Model_Runner.Text.Bounded_List :=
           [Model_Runner.Text.To_Bounded (PLE_Path),
            Model_Runner.Text.To_Bounded (PLE_Path)];
      begin
         Shards.Open_Model
           (Source, Held, Main_Path, Extra, Status => Status);
         Assert
           (Status.Code = E.GGUF_Duplicate_Tensor_Name,
            "two external PLE tables were accepted with "
            & E.Error_Code'Image (Status.Code));
         Shards.Close (Source);
      end;

      --  No general duplicate-name escape: only the exact one-tensor PLE
      --  file above may replace a backbone tensor.
      Put (Bad_Path, "token_embd.weight", Token);
      declare
         Source : Shards.Shard_Set;
         Held   : Containers.Container;
         Extra  : constant Model_Runner.Text.Bounded_List :=
           [1 => Model_Runner.Text.To_Bounded (Bad_Path)];
      begin
         Shards.Open_Model
           (Source, Held, Main_Path, Extra, Status => Status);
         Assert
           (Status.Code = E.GGUF_Duplicate_Tensor_Name,
            "a non-PLE duplicate auxiliary tensor was accepted with "
            & E.Error_Code'Image (Status.Code));
         Shards.Close (Source);
      end;

      for Path of
        Model_Runner.Text.Bounded_List'
          ([Model_Runner.Text.To_Bounded (Main_Path),
            Model_Runner.Text.To_Bounded (Bare_Path),
            Model_Runner.Text.To_Bounded (PLE_Path),
            Model_Runner.Text.To_Bounded (More_Path),
            Model_Runner.Text.To_Bounded (Bad_Path)])
      loop
         Ada.Directories.Delete_File (Model_Runner.Text.To_String (Path));
      end loop;
   end Auxiliary_GGUF_Shards_Are_Merged_Safely;

   --  Three readings llama.cpp makes and this did not: a marker spelled
   --  again by a later ordinary piece is still the marker; a merged
   --  symbol the vocabulary lacks is spelled by its characters before it
   --  is called unknown; and a first piece that decodes to nothing still
   --  takes the one leading space the vocabulary added, not the next
   --  piece's.
   procedure Tokenizer_Reads_Markers_And_Leads_As_Llama_Does
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Vocab renames Model_Runner.Tokenizer;
      use type Vocab.Token_Array;

      Marker : constant String := [Character'Val (16#E2#), Character'Val (16#96#),
                                   Character'Val (16#81#)];

      procedure Load_Built
        (Builder : in out Fixtures.Builder;
         Words   : in out Vocab.Vocabulary)
      is
         Image : B.Byte_Array_Access;
         Item  : Containers.Container;
         Parse : E.Error_Info;
         Status : E.Error_Info;
      begin
         Fixtures.Build (Builder, Image);
         Parse_Image (Image.all, Item, Parse);
         Assert (E.Is_Ok (Parse), "the fixture container did not parse");
         Vocab.Load (Words, Item, Status => Status);
         Assert (E.Is_Ok (Status), "the fixture vocabulary did not load: "
                 & E.Error_Code'Image (Status.Code));
         Containers.Close (Item);
         B.Free (Image);
      end Load_Built;

      Builder : Fixtures.Builder;
      Status  : E.Error_Info;
   begin
      --  A byte-pair vocabulary: a marker at 3 and the same spelling as an
      --  ordinary piece at 4; "a b" merges to "ab", which it does not hold.
      declare
         Words  : Vocab.Vocabulary;
         Tokens : Vocab.Token_Array (1 .. 16);
         Last   : Natural;
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
         Fixtures.Add_String (Builder, "tokenizer.ggml.model", "gpt2");
         Fixtures.Add_String (Builder, "tokenizer.ggml.pre", "gpt-2");
         Fixtures.Begin_Array (Builder, "tokenizer.ggml.tokens", G.Value_String, 5);
         Fixtures.String_Element (Builder, "<unk>");
         Fixtures.String_Element (Builder, "a");
         Fixtures.String_Element (Builder, "b");
         Fixtures.String_Element (Builder, "<|m|>");
         Fixtures.String_Element (Builder, "<|m|>");
         Fixtures.End_Array (Builder);
         Fixtures.Begin_Array (Builder, "tokenizer.ggml.merges", G.Value_String, 1);
         Fixtures.String_Element (Builder, "a b");
         Fixtures.End_Array (Builder);
         Fixtures.Begin_Array (Builder, "tokenizer.ggml.token_type", G.Value_Int32, 5);
         Fixtures.Int32_Element (Builder, 2);
         Fixtures.Int32_Element (Builder, 1);
         Fixtures.Int32_Element (Builder, 1);
         Fixtures.Int32_Element (Builder, 3);
         Fixtures.Int32_Element (Builder, 1);
         Fixtures.End_Array (Builder);
         Fixtures.Add_U32 (Builder, "tokenizer.ggml.unknown_token_id", 0);
         Fixtures.Add_Bool (Builder, "tokenizer.ggml.add_bos_token", False);
         Fixtures.Add_Bool (Builder, "tokenizer.ggml.add_eos_token", False);
         Load_Built (Builder, Words);

         Vocab.Encode (Words, "<|m|>", False, False, Tokens, Last, Status);
         Assert (E.Is_Ok (Status) and then Tokens (1 .. Last) = [Vocab.Token_Id (3)],
                 "a marker spelled again by an ordinary piece was not the marker:"
                 & Natural'Image (Last));

         Vocab.Encode (Words, "ab", False, False, Tokens, Last, Status);
         Assert (E.Is_Ok (Status)
                 and then Tokens (1 .. Last) = [Vocab.Token_Id (1), Vocab.Token_Id (2)],
                 "a merged symbol the vocabulary lacks was called unknown before "
                 & "its characters were tried:" & Natural'Image (Last));
         Vocab.Close (Words);
      end;

      --  A SentencePiece vocabulary that adds a leading space: " def" is
      --  a lone marker and then "▁def".
      declare
         Words  : Vocab.Vocabulary;
         Stream : Vocab.Decoder;
         Built  : String (1 .. 64);
         Used   : Natural := 0;
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
         Fixtures.Add_String (Builder, "tokenizer.ggml.model", "llama");
         Fixtures.Begin_Array (Builder, "tokenizer.ggml.tokens", G.Value_String, 5);
         Fixtures.String_Element (Builder, "<unk>");
         Fixtures.String_Element (Builder, "<s>");
         Fixtures.String_Element (Builder, "</s>");
         Fixtures.String_Element (Builder, Marker);
         Fixtures.String_Element (Builder, Marker & "def");
         Fixtures.End_Array (Builder);
         Fixtures.Begin_Array (Builder, "tokenizer.ggml.token_type", G.Value_Int32, 5);
         Fixtures.Int32_Element (Builder, 2);
         Fixtures.Int32_Element (Builder, 3);
         Fixtures.Int32_Element (Builder, 3);
         Fixtures.Int32_Element (Builder, 1);
         Fixtures.Int32_Element (Builder, 1);
         Fixtures.End_Array (Builder);
         Fixtures.Add_U32 (Builder, "tokenizer.ggml.unknown_token_id", 0);
         Fixtures.Add_U32 (Builder, "tokenizer.ggml.bos_token_id", 1);
         Fixtures.Add_U32 (Builder, "tokenizer.ggml.eos_token_id", 2);
         Fixtures.Add_Bool (Builder, "tokenizer.ggml.add_space_prefix", True);
         Load_Built (Builder, Words);

         Vocab.Reset (Stream);
         for Token of Vocab.Token_Array'([1, 3, 4]) loop
            declare
               Piece : constant String := Vocab.Push (Stream, Words, Token);
            begin
               Built (Used + 1 .. Used + Piece'Length) := Piece;
               Used := Used + Piece'Length;
            end;
         end loop;
         Assert (Built (1 .. Used) = " def",
                 "a first piece that decoded to nothing passed its lead to the next: """
                 & Built (1 .. Used) & """");
         Vocab.Close (Words);
      end;

      --  A picture's token a file marks as a word of its own: text, where
      --  a message spells it and the projector names it, so a pasted
      --  "<pic>" is no picture; and left as it is where nothing names it,
      --  as llama.cpp reads a word of the file's own.
      declare
         Words  : Vocab.Vocabulary;
         Tokens : Vocab.Token_Array (1 .. 16);
         Last   : Natural;
         Plain  : constant String := "a<pic>a";
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
         Fixtures.Add_String (Builder, "tokenizer.ggml.model", "gpt2");
         Fixtures.Add_String (Builder, "tokenizer.ggml.pre", "gpt-2");
         Fixtures.Begin_Array (Builder, "tokenizer.ggml.tokens", G.Value_String, 3);
         Fixtures.String_Element (Builder, "<unk>");
         Fixtures.String_Element (Builder, "a");
         Fixtures.String_Element (Builder, "<pic>");
         Fixtures.End_Array (Builder);
         Fixtures.Begin_Array (Builder, "tokenizer.ggml.merges", G.Value_String, 1);
         Fixtures.String_Element (Builder, "a a");
         Fixtures.End_Array (Builder);
         Fixtures.Begin_Array (Builder, "tokenizer.ggml.token_type", G.Value_Int32, 3);
         Fixtures.Int32_Element (Builder, 2);
         Fixtures.Int32_Element (Builder, 1);
         Fixtures.Int32_Element (Builder, 4);
         Fixtures.End_Array (Builder);
         Fixtures.Add_U32 (Builder, "tokenizer.ggml.unknown_token_id", 0);
         Fixtures.Add_Bool (Builder, "tokenizer.ggml.add_bos_token", False);
         Fixtures.Add_Bool (Builder, "tokenizer.ggml.add_eos_token", False);
         Load_Built (Builder, Words);

         Assert (Vocab.Defused (Words, Plain) = Plain,
                 "a word of the file's own was defused where nothing named it");
         Vocab.Encode (Words, Vocab.Defused (Words, Plain, [Vocab.Token_Id (2)]),
                       False, False, Tokens, Last, Status);
         Assert (E.Is_Ok (Status)
                 and then (for all Index in 1 .. Last => Vocab."/=" (Tokens (Index), 2)),
                 "a picture's token spelled in a message was read as the token");
         Vocab.Close (Words);
      end;
   end Tokenizer_Reads_Markers_And_Leads_As_Llama_Does;

   --  Tensors placed in the reverse of the order they are described are
   --  read where they are, and two among them over the same bytes are
   --  still found; a string array's slices count against the metadata
   --  pool, so a file of empty strings cannot ask for more than the bound.
   procedure Placement_And_Slices_Are_Bounded
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Count : constant := 9;

      procedure Written (Image : out B.Byte_Array_Access) is
         Builder : Fixtures.Builder;
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
         for Index in 1 .. Count loop
            Fixtures.Add_Tensor
              (Builder, "t" & Character'Val (Character'Pos ('0') + Index) & ".weight",
               [4], G.Type_F32, Fixtures.Encode_F32 (Fixtures.Sequence (4, Interfaces.Unsigned_64 (Index))));
         end loop;
         Fixtures.Build (Builder, Image);

         --  Each descriptor given the place of the one at the other end.
         for Index in 1 .. Count loop
            Fixtures.Poke_U64
              (Image.all,
               Fixtures.Field_Position (Builder, Fixtures.Tensor_Offset, Owner => Index),
               Interfaces.Unsigned_64 ((Count - Index) * 32));
         end loop;
      end Written;

      Image  : B.Byte_Array_Access;
      Item   : Containers.Container;
      Status : E.Error_Info;
   begin
      Written (Image);
      Parse_Image (Image.all, Item, Status);
      Assert (E.Is_Ok (Status),
              "tensors described in the reverse of their order were refused: "
              & E.Error_Code'Image (Status.Code));
      Containers.Close (Item);
      B.Free (Image);

      --  The fourth and the sixth over the same bytes, far apart in the
      --  description and next to each other only once sorted.
      Written (Image);
      declare
         Builder : Fixtures.Builder;
      begin
         --  The positions are the builder's, the same for the same calls.
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
         for Index in 1 .. Count loop
            Fixtures.Add_Tensor
              (Builder, "t" & Character'Val (Character'Pos ('0') + Index) & ".weight",
               [4], G.Type_F32, Fixtures.Encode_F32 (Fixtures.Sequence (4, Interfaces.Unsigned_64 (Index))));
         end loop;
         declare
            Scratch : B.Byte_Array_Access;
         begin
            Fixtures.Build (Builder, Scratch);
            B.Free (Scratch);
         end;
         Fixtures.Poke_U64
           (Image.all, Fixtures.Field_Position (Builder, Fixtures.Tensor_Offset, Owner => 4),
            Interfaces.Unsigned_64 ((Count - 6) * 32));
      end;
      Parse_Image (Image.all, Item, Status);
      Assert (Status.Code = E.GGUF_Tensor_Overlap,
              "two tensors over the same bytes, apart in the description, were taken with "
              & E.Error_Code'Image (Status.Code));
      Containers.Close (Item);
      B.Free (Image);

      --  Two thousand empty strings: sixteen bytes held for each, against
      --  a pool of eight thousand.
      declare
         Builder : Fixtures.Builder;
         Bounds  : Model_Runner.Limits.Model_Limits := Model_Runner.Limits.Default_Model_Limits;
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "llama");
         Fixtures.Begin_Array (Builder, "fixture.empty", G.Value_String, 2_000);
         for Index in 1 .. 2_000 loop
            Fixtures.String_Element (Builder, "");
         end loop;
         Fixtures.End_Array (Builder);
         Fixtures.Build (Builder, Image);
         Bounds.Max_Metadata_Pool_Bytes := 8_192;
         Parse_Image (Image.all, Item, Status, Bounds);
         Assert (Status.Code = E.Memory_Limit_Exceeded,
                 "a file of empty strings held their slices past the pool's bound: "
                 & E.Error_Code'Image (Status.Code));
         Containers.Close (Item);
         Parse_Image (Image.all, Item, Status);
         Assert (E.Is_Ok (Status), "the same strings under the default bound were refused");
         Containers.Close (Item);
         B.Free (Image);
      end;
   end Placement_And_Slices_Are_Bounded;

   --  What the integer kernels read with their checks off is proved before
   --  they run, for every way in: one eight-bit vector, a grid format, the
   --  six-bit format's half sums, activations not counted from zero, and a
   --  panel range that starts inside a panel; a format the host's kernels
   --  refuse is not offered; and the float path refuses a stride or count
   --  no array holds rather than raising.
   procedure Integer_Kernels_Refuse_What_They_Cannot_Reach
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package QI renames Model_Runner.Quantization.Integers;
      package IL renames Model_Runner.Quantization.Interleave;
      package G2 renames Model_Runner.GGUF;

      Wide : constant Boolean := Model_Runner.Platform.Wide_Vectors;
      Deep : constant Boolean := Model_Runner.Platform.Byte_Products;
      Seed : Interfaces.Unsigned_32 := 16#0BAD_F00D#;

      function Next return Interfaces.Unsigned_32 is
      begin
         Seed := Seed * 1_664_525 + 1_013_904_223;
         return Seed;
      end Next;

      --  One product of Rows rows of Blocks blocks of Format against Count
      --  vectors, with the activations cut short as asked; whether it ran.
      function Runs
        (Format       : G2.Tensor_Type;
         Blocks       : N.Element_Count;
         Count        : N.Element_Count;
         Short_Values : Boolean := False;
         Short_Scales : Boolean := False;
         Short_Halves : Boolean := False;
         Shift_Values : Boolean := False) return Boolean
      is
         Per     : constant N.Element_Count := N.Element_Count (G2.Block_Elements (Format));
         Width   : constant B.Byte_Count := B.Byte_Count (G2.Block_Bytes (Format));
         Rows    : constant N.Element_Count := 4;
         Columns : constant N.Element_Count := Per * Blocks;
         Data    : B.Byte_Array_Access;
         Vectors : N.Real_Array (0 .. Columns * Count - 1);
         Values  : QI.Signed_Array (0 .. Columns * Count - 1);
         Scales  : N.Real_Array (0 .. Columns * Count / QI.Activation_Block - 1);
         Totals  : QI.Sum_Array (0 .. Columns * Count / QI.Activation_Block - 1);
         Halves  : QI.Sum_Array (0 .. Columns * Count / QI.Activation_Half - 1);
         Sums    : N.Wide_Real_Array (0 .. Rows * Count - 1) := [others => 0.0];
         Ok      : Boolean;
      begin
         B.Allocate (Width * B.Byte_Count (Blocks) * B.Byte_Count (Rows), Data);
         for Index in Data.all'Range loop
            Data.all (Index) := B.Byte (Interfaces.Shift_Right (Next, 24) and 16#FF#);
         end loop;
         Make_Finite (Data.all, Format, Blocks * Rows);
         for Index in Vectors'Range loop
            Vectors (Index) := N.Real (Integer (Interfaces.Shift_Right (Next, 26))) - 32.0;
         end loop;
         QI.Quantize_Vectors
           (Vectors, Count, Columns, Values, Scales, Totals, Halves, Ok,
            Super => QI.Supers_Vectors (Format));
         Assert (Ok, "the activations could not be quantized");

         declare
            V_Last : constant N.Element_Count :=
              (if Short_Values then Values'Last - QI.Activation_Block else Values'Last);
            S_Last : constant N.Element_Count :=
              (if Short_Scales then Scales'Last - 1 else Scales'Last);
            H_Last : constant N.Element_Count :=
              (if Short_Halves then Halves'Last - 1 else Halves'Last);
            Moved  : constant QI.Signed_Array (100 .. 100 + V_Last) := Values (0 .. V_Last);
         begin
            if Shift_Values then
               QI.Accumulate_Rows
                 (Format, Data.all, 0, Width * B.Byte_Count (Blocks), Rows, Blocks,
                  Moved, Scales (0 .. S_Last), Totals, Halves (0 .. H_Last),
                  0, Columns, Count, Sums, Ok);
            else
               QI.Accumulate_Rows
                 (Format, Data.all, 0, Width * B.Byte_Count (Blocks), Rows, Blocks,
                  Values (0 .. V_Last), Scales (0 .. S_Last), Totals, Halves (0 .. H_Last),
                  0, Columns, Count, Sums, Ok);
            end if;
         end;
         B.Free (Data);
         return Ok;
      end Runs;
   begin
      if not Deep then
         Note_Without ("byte dot product", "the byte kernel's bounds");
      end if;

      if Deep then
         QI.Use_Deep_Rows (True);

         --  1. One eight-bit vector: its own entry, short by a block.
         Assert (Runs (G2.Type_Q8_0, 8, 1),
                 "one eight-bit vector was refused whole");
         Assert (not Runs (G2.Type_Q8_0, 8, 1, Short_Values => True),
                 "one eight-bit vector a block short was read past its end");
         Assert (not Runs (G2.Type_Q8_0, 8, 1, Short_Scales => True),
                 "one eight-bit vector a scale short was read past its end");

         --  2. A grid format, short a scale.
         Assert (Runs (G2.Type_IQ2_XXS, 2, 1),
                 "a grid product was refused whole");
         Assert (not Runs (G2.Type_IQ2_XXS, 2, 1, Short_Scales => True),
                 "a grid product a scale short was read past its end");

         --  3. The six-bit format, short a half sum, one vector and four.
         Assert (Runs (G2.Type_Q6_K, 2, 1) and then Runs (G2.Type_Q6_K, 2, 4),
                 "a six-bit product was refused whole");
         Assert (not Runs (G2.Type_Q6_K, 2, 1, Short_Halves => True)
                 and then not Runs (G2.Type_Q6_K, 2, 4, Short_Halves => True),
                 "a six-bit product a half sum short was read past its end");

         --  4. Activations counted from a hundred, which First is counted
         --  from: a batch, taken whole.
         Assert (Runs (G2.Type_Q8_0, 8, 4, Shift_Values => True),
                 "activations not counted from zero were refused");

         --  5. A panel range that starts inside a panel.
         declare
            Format  : constant G2.Tensor_Type := G2.Type_Q8_0;
            Tall    : constant N.Element_Count := 16;
            Blocks  : constant N.Element_Count := 8;
            Columns : constant N.Element_Count := 32 * Blocks;
            Width   : constant B.Byte_Count := B.Byte_Count (G2.Block_Bytes (Format));
            Plain, Panels : B.Byte_Array_Access;
            Item    : Model_Runner.Tensors.View;
            Status  : E.Error_Info;
            Built, Handled, Ok : Boolean;
            Vectors : constant N.Real_Array (0 .. Columns - 1) := [others => 1.0];
            Values  : QI.Signed_Array (0 .. Columns - 1);
            Scales  : N.Real_Array (0 .. Columns / 32 - 1);
            Totals  : QI.Sum_Array (0 .. Columns / 32 - 1);
            Halves  : QI.Sum_Array (0 .. Columns / 16 - 1);
            Target  : N.Real_Array (0 .. Tall - 1) := [others => 0.0];
         begin
            B.Allocate (Width * B.Byte_Count (Blocks) * B.Byte_Count (Tall), Plain);
            for Index in Plain.all'Range loop
               Plain.all (Index) := B.Byte (Interfaces.Shift_Right (Next, 24) and 16#FF#);
            end loop;
            Make_Finite (Plain.all, Format, Blocks * Tall);
            B.Allocate (IL.Panel_Bytes (Format, Tall, Blocks), Panels);
            IL.Build (Format, Plain.all, 0, Panels.all, 0, Tall, Blocks, Built);
            Assert (Built, "the panels could not be written");
            Model_Runner.Tensors.Make_Panels (Format, Tall, Columns, Panels, 0, Item, Status);
            Assert (E.Is_Ok (Status), "the panel view was refused");
            QI.Quantize_Vectors (Vectors, 1, Columns, Values, Scales, Totals, Halves, Ok);
            Model_Runner.Tensors.Mat_Mul_Range_Packed
              (Item, Values, Scales, Totals, Halves, 1, Target, 0, Tall - 1, Handled);
            Assert (Handled, "a panel range from a panel's start was refused");
            Model_Runner.Tensors.Mat_Mul_Range_Packed
              (Item, Values, Scales, Totals, Halves, 1, Target, 4, 11, Handled);
            Assert (not Handled, "a panel range from inside a panel was answered");
            B.Free (Plain);
            B.Free (Panels);
         end;
      end if;

      --  6. A k-quant's row kernel is the deepest compilation's alone: not
      --  offered where it is not in use.
      QI.Use_Deep_Rows (False);
      Assert (not QI.Has_Integer_Kernel (G2.Type_Q4_K)
              and then not QI.Has_Integer_Kernel (G2.Type_Q6_K),
              "a k-quant's integer kernel was offered where it would be refused");
      QI.Use_Wide_Rows (True);
      Assert (QI.Has_Integer_Kernel (G2.Type_Q4_K, Reference_Arithmetic => True)
              and then QI.Has_Integer_Kernel (G2.Type_Q5_K, Reference_Arithmetic => True)
              and then QI.Has_Integer_Kernel (G2.Type_Q6_K, Reference_Arithmetic => True),
              "qualified256-bit reference K kernels were hidden from packed dispatch");
      QI.Use_Deep_Rows (Deep);
      QI.Use_Wide_Rows (Wide);

      --  7. The float path: a stride or count no array holds.
      declare
         Data   : B.Byte_Array_Access;
         Sums   : N.Wide_Real_Array (0 .. 2) := [others => 0.0];
         Vector : constant N.Real_Array (0 .. 63) := [others => 1.0];
         Ok     : Boolean;
      begin
         B.Allocate (34, Data);
         Data.all := [others => 0];
         Model_Runner.Quantization.Accumulate_Dot
           (G2.Type_Q8_0, Data.all, 0, 1, Vector, 0, N.Element_Count'Last / 2, 3, Sums, Ok);
         Assert (not Ok, "a stride no vector holds was taken");
         B.Free (Data);
      end;
   end Integer_Kernels_Refuse_What_They_Cannot_Reach;

   --  A linear stretch stated under the key it had before it was
   --  rope.scaling.factor -- rope.scale_linear, which SuperHOT and LongChat
   --  files carry -- is read, as llama.cpp reads it: it ran unstretched.
   --  And the newer key, where both are there, is the one taken.
   procedure The_Old_Linear_Stretch_Key_Is_Read
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Model_Runner.Kernels.Rotary_Scaling_Kind;

      function Read (Old, New_Factor : Float) return Model_Runner.Llama.Configuration
      is
         Builder  : Fixtures.Builder;
         Image    : B.Byte_Array_Access;
         Item     : Containers.Container;
         Status   : E.Error_Info;
         Settings : Model_Runner.Llama.Configuration;
      begin
         Fixtures.Add_String (Builder, "general.architecture", "llama");
         Fixtures.Add_U32 (Builder, "llama.context_length", 16);
         Fixtures.Add_U32 (Builder, "llama.embedding_length", 8);
         Fixtures.Add_U32 (Builder, "llama.block_count", 2);
         Fixtures.Add_U32 (Builder, "llama.feed_forward_length", 12);
         Fixtures.Add_U32 (Builder, "llama.attention.head_count", 2);
         if Old > 0.0 then
            Fixtures.Add_F32 (Builder, "llama.rope.scale_linear", N.Real (Old));
         end if;
         if New_Factor > 0.0 then
            Fixtures.Add_F32
              (Builder, "llama.rope.scaling.factor", N.Real (New_Factor));
         end if;
         Fixtures.Build (Builder, Image);
         Parse_Image (Image.all, Item, Status);
         Assert (E.Is_Ok (Status), "the configuration did not parse");
         Model_Runner.Llama.Read_Config
           (Item, Settings => Settings, Status => Status);
         Assert (E.Is_Ok (Status),
                 "the configuration was refused: "
                 & E.Error_Code'Image (Status.Code));
         Containers.Close (Item);
         B.Free (Image);
         return Settings;
      end Read;

      Old_Only : constant Model_Runner.Llama.Configuration := Read (4.0, 0.0);
      Both     : constant Model_Runner.Llama.Configuration := Read (4.0, 2.0);
   begin
      Assert (Old_Only.Scaling.Kind = Model_Runner.Kernels.Linear
              and then Old_Only.Scaling.Frequency = 0.25,
              "a stretch stated as rope.scale_linear was not read: "
              & Model_Runner.Kernels.Rotary_Scaling_Kind'Image
                  (Old_Only.Scaling.Kind));
      Assert (Both.Scaling.Frequency = 0.5,
              "where both keys are there, the newer was not the one taken");
   end The_Old_Linear_Stretch_Key_Is_Read;

   --  A vocabulary's flat table: a key inserted twice keeps its first
   --  value and one included twice its last, keys that share a hash's
   --  slot are told apart, and a table grown well past what it reserved
   --  finds every key it holds and none it does not.
   procedure A_String_Table_Finds_What_It_Holds
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Tables is new Model_Runner.String_Tables (Natural);

      Table    : Tables.Table;
      Inserted : Boolean;
      Found    : Boolean;
      Value    : Natural;

      function Key (Index : Natural) return String
      is ("k" & Natural'Image (Index) & [1 .. Index mod 7 => 'x']);
   begin
      Table.Insert ("a b", 1, Inserted);
      Assert (Inserted, "a fresh key was not inserted");
      Table.Insert ("a b", 2, Inserted);
      Assert (not Inserted, "a key inserted twice was inserted twice");
      Table.Find ("a b", Found, Value);
      Assert (Found and then Value = 1, "insert did not keep the first value");

      Table.Include ("piece", 3);
      Table.Include ("piece", 4);
      Table.Find ("piece", Found, Value);
      Assert (Found and then Value = 4, "include did not keep the last value");
      Table.Find ("piec", Found, Value);
      Assert (not Found, "a key's prefix was found");
      Table.Find ("", Found, Value);
      Assert (not Found, "the empty key was found");

      Table.Reserve (4, 8);
      for Index in 1 .. 50_000 loop
         Table.Insert (Key (Index), Index, Inserted);
         Assert (Inserted, "key" & Index'Image & " was not inserted");
      end loop;
      Assert (Table.Length = 50_002,
              "the table holds" & Table.Length'Image & " keys");
      for Index in 1 .. 50_000 loop
         Table.Find (Key (Index), Found, Value);
         Assert (Found and then Value = Index,
                 "key" & Index'Image & " was lost as the table grew");
      end loop;
      Table.Find (Key (50_001), Found, Value);
      Assert (not Found, "a key never inserted was found");

      Table.Clear;
      Assert (Table.Length = 0, "a cleared table holds keys");
      Table.Find ("a b", Found, Value);
      Assert (not Found, "a cleared table found a key");
      Table.Include ("again", 5);
      Table.Find ("again", Found, Value);
      Assert (Found and then Value = 5, "a cleared table took nothing new");
   end A_String_Table_Finds_What_It_Holds;

   overriding procedure Register_Tests (T : in out Case_Type) is
      use AUnit.Test_Cases.Registration;
   begin
      Register_Routine
        (T, A_String_Table_Finds_What_It_Holds'Access,
         "a flat string table keeps the first of an insert and the last of "
         & "an include, and finds every key it grew to hold");
      Register_Routine
        (T, The_Old_Linear_Stretch_Key_Is_Read'Access,
         "a linear stretch stated under the old key, rope.scale_linear, is "
         & "read");
      Register_Routine
        (T, Typed_Readers_Decode_What_The_Bytes_Say'Access,
         "every typed reader decodes what the bytes say, at every edge");
      Register_Routine
        (T, Placement_And_Slices_Are_Bounded'Access,
         "tensors placed in reverse are read where they are, an overlap among "
         & "them is found, and string slices count against the pool");
      Register_Routine
        (T, Tokenizer_Reads_Markers_And_Leads_As_Llama_Does'Access,
         "a marker spelled again, a merge the vocabulary lacks and an empty "
         & "first piece are read as llama.cpp reads them");
      Register_Routine
        (T, Integer_Kernels_Refuse_What_They_Cannot_Reach'Access,
         "the integer kernels prove what they read before they read it, and "
         & "the float path refuses what no array holds");
      Register_Routine
        (T, Byte_Pair_Decoding_Undoes_Encoding'Access,
         "byte-pair decoding undoes byte-pair encoding");
      Register_Routine
        (T, Byte_Pair_Cutting_Follows_The_Named_Rule'Access,
         "the byte-pair tokenizer cuts by the rule the vocabulary names");
      Register_Routine
        (T, Word_Piece_Folds_A_Text_Before_It_Spells'Access,
         "the WordPiece tokenizer folds a text before it spells it");
      Register_Routine
        (T, Word_Piece_Wraps_A_Text_By_Construction'Access,
         "a WordPiece text is wrapped in its markers whether the file says "
         & "so or not");
      Register_Routine
        (T, Pairs_Join_As_The_Other_Runtime_Joins_Them'Access,
         "a reranker's pair is joined by the file's own flags, as the other "
         & "runtime joins it");
      Register_Routine
        (T, Tokenizer_Edges_Read_As_The_Other_Runtime_Reads_Them'Access,
         "a vocabulary's strip marks, normalizer, separator, best-path "
         & "pieces and Unicode classes are read as the other runtime reads "
         & "them");
      Register_Routine
        (T, Word_Piece_Decoding_Puts_Spaces_Back'Access,
         "a WordPiece piece decodes to the word it helps spell");
      Register_Routine
        (T, Fixture_Q4_K_Round_Trips'Access,
         "every fixture encoder is the inverse of the engine's reader");
      Register_Routine
        (T, Valid_File_Parses'Access,
         "a well-formed container parses and reports its facts");
      Register_Routine
        (T, Typed_Accessors'Access,
         "typed accessors separate missing, mistyped and out-of-range keys");
      Register_Routine
        (T, Accessors_Refuse_Every_Way'Access,
         "every accessor refuses a key it cannot read, whichever way it is "
         & "wrong");
      Register_Routine
        (T, A_Mixture_Reads_The_Layer_From_The_Name'Access,
         "a mixture reads the layer from the tensor's name and not "
         & "from the order it arrived in");
      Register_Routine
        (T, The_Block_Formats_Encode_By_Their_Own_Rule'Access,
         "the block formats encode by their own rule, and Q4_0's "
         & "is not Q4_1's");
      Register_Routine
        (T, Every_Format_Writes_What_Ggml_Writes'Access,
         "every format writes what ggml writes, with an importance matrix "
         & "and without");
      Register_Routine
        (T, Quantizing_A_File_Writes_What_Llama_Writes'Access,
         "a quantized file is what llama-quantize writes around its "
         & "tensors: exclusions, fallbacks, alignment, key types, and "
         & "experts weighted one at a time");
      Register_Routine
        (T, A_Mixture_Matrix_Keeps_An_Expert_Apart'Access,
         "a mixture's matrix keeps an expert apart: a row of sums and a "
         & "count an expert, under the stack's name");
      Register_Routine
        (T, A_Matrix_Is_Collected_As_Llama_Collects_It'Access,
         "an importance matrix is collected as llama-imatrix collects one: "
         & "a marker each chunk, the layers' matrices, all of them");
      Register_Routine
        (T, Claimed_Array_Is_Refused'Access,
         "an array the file claims but does not hold is refused, not "
         & "allocated");
      Register_Routine
        (T, Claimed_String_Is_Refused'Access,
         "a string the file claims but does not hold is refused, not "
         & "allocated");
      Register_Routine
        (T, Long_Strings_Are_Judged_Across_Windows'Access,
         "a string longer than one validation window is judged whole");
      Register_Routine
        (T, Invalid_Magic'Access, "a corrupt magic is rejected");
      Register_Routine
        (T, Unsupported_Version'Access,
         "versions outside the supported window are rejected");
      Register_Routine
        (T, Excessive_Counts'Access,
         "counts beyond the configured limits are rejected");
      Register_Routine
        (T, Truncation_Is_Structured'Access,
         "truncation at every offset is a structured rejection");
      Register_Routine
        (T, Duplicate_Metadata_Key'Access,
         "a duplicate metadata key is rejected");
      Register_Routine
        (T, Duplicate_Tensor_Name'Access,
         "a duplicate tensor name is rejected");
      Register_Routine
        (T, Invalid_UTF8_Rejected'Access,
         "invalid UTF-8 in metadata is rejected");
      Register_Routine
        (T, Block_Misalignment'Access,
         "a quantized dimension that is not whole blocks is rejected");
      Register_Routine
        (T, Tensor_Out_Of_Bounds'Access,
         "a tensor range past the end of the file is rejected");
      Register_Routine
        (T, Trailing_Data_Policy'Access,
         "trailing data follows the configured policy");
      Register_Routine
        (T, Mutation_Corpus_Is_Controlled'Access,
         "a mutation campaign produces only controlled outcomes");
      Register_Routine
        (T, Metadata_Values_Are_Typed_And_Bounded'Access,
         "metadata is shown with its type and value, arrays described not dumped");
      Register_Routine
        (T, Decoders_Produce_The_Documented_Values'Access,
         "each decoder produces the values its layout documents");
      Register_Routine
        (T, Low_Bit_IQ_Formats_Match_The_Reference'Access,
         "the low-bit formats decode as llama.cpp's dequantizer does");
      Register_Routine
        (T, Low_Bit_IQ_Encoders_Track_The_Values'Access,
         "each low-bit fixture encoder tracks the values it was given");
      Register_Routine
        (T, Packing_In_Pieces_Is_Packing_Whole'Access,
         "a run of activations packed in pieces is the run packed whole, "
         & "byte for byte");
      Register_Routine
        (T, Q4_Unpacking_Preserves_Exact_Arithmetic'Access,
         "Q4_K vector unpacking preserves finite bits, scale fields and non-finite classification");
      Register_Routine
        (T, Unit_Norm_And_Finite_Checks'Access,
         "unweighted normalization keeps exact stages and finite checks cover every lane and tail");
      Register_Routine
        (T, K_Unpacking_Preserves_Exact_Arithmetic'Access,
         "Q5_K and Q6_K vector unpacking preserves scales, bitplanes and rounding");
      Register_Routine
        (T, Q8_Unpacking_Preserves_All_Scales'Access,
         "Q8 unpacking preserves all finite scale bits, signed bytes and non-finite classification");
      Register_Routine
        (T, Both_Decoders_Answer_The_Same_Bits'Access,
         "the two compilations of the decoders answer the same bits");

      Register_Routine
        (T, Both_Packers_Answer_The_Same_Bits'Access,
         "the two compilations of the activation packer answer the same "
         & "bits");
      Register_Routine
        (T, Decoding_Refuses_What_It_Cannot_Fit'Access,
         "decoding refuses every call it cannot fit, for every format");
      Register_Routine
        (T, Fused_Dot_Matches_Decoder'Access,
         "the fused dot product agrees with the reference decoder");
      Register_Routine
        (T, Small_Block_Products_Match_Reference'Access,
         "integer products : GSQ small-block rows match independent reference, strides and bounds");
      Register_Routine
        (T, Independent_Grid_Goldens'Access,
         "integer products : independent seven-format grid goldens remain unchanged");
      Register_Routine
        (T, Grid_Products_Match_Their_Rows'Access,
         "integer products : the grid formats' rows, every compilation, as decoded");
      Register_Routine
        (T, Both_Row_Kernels_Answer_The_Same_Bits'Access,
         "the sixteen-bit compilations of the integer product answer the "
         & "same bits and the byte one answers within the bound");
      Register_Routine
        (T, Quantized_Product_Matches_The_Float_One'Access,
         "the product that quantizes its activations agrees with the one "
         & "that does not");
      Register_Routine
        (T, UTF8_Agrees_With_The_Table'Access,
         "the UTF-8 validator agrees with the standard's table on every "
         & "sequence of up to three bytes");
      Register_Routine
        (T, UTF8_Refuses_What_It_Must'Access,
         "the UTF-8 validator refuses overlongs, surrogates and stray bytes");
      Register_Routine
        (T, View_Refusals_Report_Themselves'Access,
         "a tensor view refuses each impossible shape by name");
      Register_Routine
        (T, Edited_Fields_Report_Themselves'Access,
         "a field edited into a sound container reports the code that names it");
      Register_Routine
        (T, Shape_Refusals_Report_Themselves'Access,
         "truncation and impossible tensor shapes report the codes that name them");
      Register_Routine
        (T, Architecture_Refusals_Report_Themselves'Access,
         "every architecture refusal reports the code that names it");
      Register_Routine
        (T, Written_Values_Read_Back_Unchanged'Access,
         "what the writer put in is what the reader takes out");
      Register_Routine
        (T, Streamed_Pieces_Are_Whole_Characters'Access,
         "every piece the streaming decoder hands out is whole UTF-8");
      Register_Routine
        (T, Tokenizer_Refusals_Report_Themselves'Access,
         "every tokenizer refusal reports the code that names it");
      Register_Routine
        (T, File_Source_Refuses_What_It_Cannot_Open'Access,
         "a file source refuses what it cannot open and what it cannot read");
      Register_Routine
        (T, Vocabulary_Size_Is_Bounded'Access,
         "the tokenizer bounds how large a vocabulary it will take");
      Register_Routine
        (T, Structural_Refusals_Report_Themselves'Access,
         "structural refusals report the code that names them");
      Register_Routine
        (T, Wrong_Architecture_Metadata_Is_Refused'Access,
         "architecture metadata that is present and wrong stops preparation");
      Register_Routine
        (T, Hostile_Vocabulary_Stays_Inside_Itself'Access,
         "a hostile vocabulary cannot make the tokenizer reach outside itself");
      Register_Routine
        (T, Turn_End_Tokens_End_Generation'Access,
         "the tokens that end a turn end generation beside the end of "
         & "sequence, by declared id or by marked text; and every token's "
         & "text decoded once reads as Decode_Token gives it");
      Register_Routine
        (T, Hostile_Text_Cannot_Reach_The_Terminal'Access,
         "nothing a model file says can steer the terminal");
      Register_Routine
        (T, Batch_Width_Does_Not_Change_Result'Access,
         "the number of vectors in a call does not change any of them");
      Register_Routine
        (T, Batched_Row_Products_Are_Exact'Access,
         "batched rows preserve exact reductions, partial ranges and vector remainders");
      Register_Routine
        (T, Paired_Products_Keep_Exact_Extremes'Access,
         "paired products preserve exact finite extremes, cancellation and signed zero");

      Register_Routine
        (T, Every_Half_Widens_To_Its_Value'Access,
         "every one of the 65536 half precision patterns widens to the "
         & "value the format defines");
      Register_Routine
        (T, Every_E4M3_Value_Round_Trips_To_It'Access,
         "every finite OCP E4M3 pattern round-trips, including ties and "
         & "the format boundaries");
      Register_Routine
        (T, Block_Kernels_Are_The_One_Query_Kernels'Access,
         "the block attention's kernels, four and eight queries at a time, "
         & "are the one-query kernels to the bit");
      Register_Routine
        (T, Soft_Cap_Is_The_Bounded_Tangent'Access,
         "the logits' soft cap is the bounded tangent, within binary32");
      Register_Routine
        (T, Nibble_Lanes_Are_The_Nibble_Loop'Access,
         "the nibble cache's kernels in wide lanes are their nibble loop: "
         & "the blend to the bit, the dot product to rounding");
      Register_Routine
        (T, Half_Subnormal_Midpoints'Access, "binary16 subnormal midpoints round to nearest even");
      Register_Routine
        (T, Halves_Eight_At_A_Time_Are_To_Half'Access,
         "values converted to half precision eight at a time are what "
         & "To_Half makes of them one at a time, to the bit");
      Register_Routine
        (T, Q6_K_Matches_An_Element_Wise_Reading'Access,
         "six-bit decoding places every element where reading the layout "
         & "element by element says it goes");
      Register_Routine
        (T, K_Quants_Match_An_Element_Wise_Reading'Access,
         "four-bit and five-bit decoding place every element where reading "
         & "the layout element by element says it goes");
      Register_Routine
        (T, Newer_Formats_Match_An_Element_Wise_Reading'Access,
         "the formats added most recently place every element where reading "
         & "the layout element by element says it goes");
      Register_Routine
        (T, Tiled_Products_Agree_With_The_Row_Kernels'Access,
         "llama.cpp's tiled byte products agree with the row kernels to binary32 rounding for every "
         & "format they cover, add to the sums and write nothing past them");
      Register_Routine
        (T, Safetensors_Are_Read_By_Their_Table'Access,
         "a safetensors file is read by its table: each tensor's type, shape and bytes where its header says");
      Register_Routine
        (T, Safetensors_Headers_Are_Held_To_The_File'Access,
         "a safetensors header the format does not allow is refused, saying what is wrong, and leaves no table");
      Register_Routine
        (T, A_Model_In_Several_Files_Reads_As_One'Access,
         "a model split across files is read as the model it was split "
         & "from, and one of its files alone says that files are missing");
      Register_Routine
        (T, Auxiliary_GGUF_Shards_Are_Merged_Safely'Access,
         "explicit auxiliary GGUF shards add unique tensors and a PLE-only "
         & "shard replaces only the per-layer embedding tensor");
   end Register_Tests;

end Tests.GGUF_Cases;
