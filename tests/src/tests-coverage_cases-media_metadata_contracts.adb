with Ada.Streams.Stream_IO;
with Fixtures;
with Interfaces;
with Model_Runner.Bytes;
with Model_Runner.GGUF;
with Model_Runner.Numerics;
with Model_Runner.Vision;

separate (Tests.Coverage_Cases)
procedure Media_Metadata_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package B renames Model_Runner.Bytes;
   package G renames Model_Runner.GGUF;
   package V renames Model_Runner.Vision;
   use type B.Byte_Count;
   use type E.Error_Code;
   Root : constant String := Fresh ("media-metadata-contracts");
   --  Each image is a file of its own: the encoder still open maps the one
   --  before, which Windows lets nothing replace.
   Turn : Natural := 0;
   function Path return String
   is (Root & "/projector-" & Ada.Strings.Fixed.Trim (Turn'Image, Ada.Strings.Both) & ".gguf");
   Builder : Fixtures.Builder;
   Eyes : V.Encoder;
   Status : E.Error_Info;
   Keys : constant F.Name_Lists.Vector :=
     ["image_size", "patch_size", "embedding_length", "feed_forward_length",
      "block_count", "attention.head_count", "projection_dim", "attention.layer_norm_epsilon"];
   Names : F.Name_Lists.Vector;
   Tests_Run : Natural := 0;

   procedure Write_Image is
      Data : B.Byte_Array_Access;
      File : Ada.Streams.Stream_IO.File_Type;
   begin
      Turn := Turn + 1;
      Fixtures.Build (Builder, Data);
      Ada.Streams.Stream_IO.Create (File, Ada.Streams.Stream_IO.Out_File, Path);
      declare
         Raw : Ada.Streams.Stream_Element_Array (1 .. Ada.Streams.Stream_Element_Offset (Data.all'Length))
           with Import, Address => Data.all'Address;
      begin
         Ada.Streams.Stream_IO.Write (File, Raw);
      end;
      Ada.Streams.Stream_IO.Close (File);
      B.Free (Data);
   end Write_Image;

   procedure Base (Fault : String := ""; Wrong_Type : Boolean := False; Missing : Boolean := False) is
      procedure Number (Key : String; Value : Interfaces.Unsigned_32) is
      begin
         if Key /= Fault then
            Fixtures.Add_U32 (Builder, "clip.vision." & Key, Value);
         elsif not Missing then
            if Wrong_Type then
               Fixtures.Add_String (Builder, "clip.vision." & Key, "not-a-number");
            else
               Fixtures.Add_U32 (Builder, "clip.vision." & Key, 0);
            end if;
         end if;
      end Number;
   begin
      Fixtures.Reset (Builder);
      Fixtures.Add_String (Builder, "general.architecture", "clip");
      Fixtures.Add_String (Builder, "clip.projector_type", "gemma3");
      Number ("image_size", 56);
      Number ("patch_size", 14);
      Number ("embedding_length", 8);
      Number ("feed_forward_length", 16);
      Number ("block_count", 1);
      Number ("attention.head_count", 2);
      Number ("projection_dim", 12);
      if Fault /= "attention.layer_norm_epsilon" then
         Fixtures.Add_F32 (Builder, "clip.vision.attention.layer_norm_epsilon", 1.0E-6);
      elsif not Missing then
         if Wrong_Type then
            Fixtures.Add_String (Builder, "clip.vision.attention.layer_norm_epsilon", "not-a-number");
         else
            Fixtures.Add_F32 (Builder, "clip.vision.attention.layer_norm_epsilon", 2.0);
         end if;
      end if;
   end Base;

   procedure Weights (Omit : String := "") is
      procedure Tensor (Name : String; Dims : Fixtures.Dimension_List) is
         Count : B.Byte_Count := 1;
      begin
         if not Names.Contains (Name) then
            Names.Append (Name);
         end if;
         for Width of Dims loop
            Count := Count * B.Byte_Count (Width);
         end loop;
         if Name /= Omit then
            Fixtures.Add_Tensor (Builder, Name, Dims, G.Type_F32, [1 .. Count * 4 => 0]);
         end if;
      end Tensor;
   begin
      Tensor ("v.patch_embd.weight", [14, 14, 3, 8]);
      Tensor ("v.patch_embd.bias", [1 => 8]);
      Tensor ("v.position_embd.weight", [8, 16]);
      Tensor ("v.post_ln.weight", [1 => 8]);
      Tensor ("v.post_ln.bias", [1 => 8]);
      Tensor ("mm.soft_emb_norm.weight", [1 => 8]);
      for Norm of F.Name_Lists.Vector'(["ln1", "ln2"]) loop
         Tensor ("v.blk.0." & Norm & ".weight", [1 => 8]);
         Tensor ("v.blk.0." & Norm & ".bias", [1 => 8]);
      end loop;
      for Projection of F.Name_Lists.Vector'(["attn_q", "attn_k", "attn_v", "attn_out"]) loop
         Tensor ("v.blk.0." & Projection & ".weight", [8, 8]);
         Tensor ("v.blk.0." & Projection & ".bias", [1 => 8]);
      end loop;
      Tensor ("v.blk.0.ffn_up.weight", [8, 16]);
      Tensor ("v.blk.0.ffn_up.bias", [1 => 16]);
      Tensor ("v.blk.0.ffn_down.weight", [16, 8]);
      Tensor ("v.blk.0.ffn_down.bias", [1 => 8]);
      Tensor ("mm.input_projection.weight", [12, 8]);
   end Weights;

   procedure Refuse (Code : E.Error_Code; Key : String := "") is
   begin
      Write_Image;
      V.Open (Eyes, Path, Status);
      Tests_Run := Tests_Run + 1;
      Assert (Status.Code = Code and then not V.Is_Ready (Eyes),
              "malformed projector did not fail closed: " & Status.Code'Image & " " & Key);
      if Key /= "" then
         Assert (E.Text_Of (Status, "key") = "clip.vision." & Key,
                 "projector metadata refusal lost its exact key");
      end if;
   end Refuse;
begin
   Base;
   Weights;
   Write_Image;
   V.Open (Eyes, Path, Status);
   Must (Status, "open independently framed projector skeleton");
   Assert (V.Is_Ready (Eyes) and then V.Row_Width (Eyes) = 12,
           "the valid skeleton's independent output width was not retained");

   --  Reopen an already ready encoder with malformed mandatory metadata.
   --  No width or weight from the preceding model may make it ready.
   for Key of Keys loop
      Base (Key, Wrong_Type => True);
      Refuse (E.GGUF_Metadata_Type_Mismatch, Key);
      Base (Key, Missing => True);
      Refuse (E.GGUF_Missing_Metadata_Key, Key);
      Base (Key);
      Refuse (E.GGUF_Metadata_Out_Of_Range, Key);
   end loop;

   declare
      Inventory : constant F.Name_Lists.Vector := Names;
   begin
      for Name of Inventory loop
         Base;
         Weights (Omit => Name);
         Refuse (E.Arch_Missing_Tensor);
         Assert (E.Text_Of (Status, "tensor") = Name,
                 "missing projector weight was blamed on another tensor");
      end loop;
   end;
   Base;
   Weights;
   Write_Image;
   V.Open (Eyes, Path, Status);
   Must (Status, "reuse encoder after every missing tensor and malformed metadata case");
   Assert (V.Is_Ready (Eyes), "valid projector stayed poisoned after controlled metadata refusals");
   V.Close (Eyes);
   Put (Path, "not a GGUF container");
   V.Open (Eyes, Path, Status);
   Assert (E.Is_Error (Status) and then not V.Is_Ready (Eyes), "invalid container retained ready vision state");
   V.Close (Eyes);
   V.Open (Eyes, Root & "/absent.gguf", Status);
   Assert (E.Is_Error (Status) and then not V.Is_Ready (Eyes), "missing file retained ready vision state");
   Assert (Tests_Run >= 45, "the media metadata matrix was not fully traversed");
   V.Close (Eyes);
exception
   when others =>
      V.Close (Eyes);
      raise;
end Media_Metadata_Contracts;
