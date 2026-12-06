separate (Tests.Vision_Cases)
procedure Projector_Framing_Follows_Architecture
  (T2 : in out AUnit.Test_Cases.Test_Case'Class)
is
   pragma Unreferenced (T2);
   package Pictures renames Model_Runner.CLI.Pictures;

   type Header_Model is new L.Model with record
      Words     : aliased Vocab.Vocabulary;
      Embedding : Natural := 0;
   end record;

   overriding function Vocabulary
     (Self : Header_Model) return access constant Vocab.Vocabulary;
   overriding function Config (Self : Header_Model) return L.Configuration;

   overriding function Vocabulary
     (Self : Header_Model) return access constant Vocab.Vocabulary
   is
   begin
      return Self.Words'Unchecked_Access;
   end Vocabulary;

   overriding function Config (Self : Header_Model) return L.Configuration is
      Value : L.Configuration;
   begin
      Value.Embedding := Self.Embedding;
      return Value;
   end Config;

   Full, Gemma_Only, Empty : Header_Model;
   Seer   : Pictures.Seer;
   Status : E.Error_Info;

   procedure Free_Qwen is new Ada.Unchecked_Deallocation
     (Qwen_Weights, Qwen_Weights_Access);
   procedure Free_Projector is new Ada.Unchecked_Deallocation
     (Projector_Weights, Projector_Weights_Access);

   Root     : constant String := Ada.Directories.Full_Name ("obj/projector-framing");
   Qwen     : constant String := Root & "/qwen.gguf";
   Mini2    : constant String := Root & "/minicpm2.gguf";
   Mini3    : constant String := Root & "/minicpm3.gguf";
   Mini46   : constant String := Root & "/minicpm46.gguf";
   Default  : constant String := Root & "/default.gguf";

   procedure Load_Vocabulary (Model : in out Header_Model; Family : Natural) is
      Builder   : Fixtures.Builder;
      Data      : B.Byte_Array_Access;
      Container : Model_Runner.GGUF.Containers.Container;
      Count     : constant Positive := (if Family = 2 then 16 elsif Family = 1 then 4 else 1);

      procedure Token (Value : String) is
      begin
         Fixtures.String_Element (Builder, Value);
      end Token;
   begin
      Fixtures.Reset (Builder);
      Fixtures.Add_String (Builder, "general.architecture", "llama");
      Fixtures.Add_String (Builder, "tokenizer.ggml.model", "llama");
      Fixtures.Begin_Array (Builder, "tokenizer.ggml.tokens", G.Value_String, Count);
      Token ("<unk>");
      if Family >= 1 then
         Token ("<start_of_image>");
         Token ("<image_soft_token>");
         Token ("<end_of_image>");
      end if;
      if Family = 2 then
         Token ("<|image_pad|>");
         Token ("<|video_pad|>");
         Token ("<|vision_start|>");
         Token ("<|vision_end|>");
         Token ("<image>");
         Token ("</image>");
         Token ("<slice>");
         Token ("</slice>");
         Token ("<image_id>");
         Token ("</image_id>");
         Token ("<s>");
         Token ("</s>");
      end if;
      Fixtures.End_Array (Builder);
      Fixtures.Begin_Array (Builder, "tokenizer.ggml.scores", G.Value_Float32, Count);
      for Index in 1 .. Count loop
         Fixtures.Float_Element (Builder, 0.0);
      end loop;
      Fixtures.End_Array (Builder);
      Fixtures.Begin_Array (Builder, "tokenizer.ggml.token_type", G.Value_Int32, Count);
      Fixtures.Int32_Element (Builder, 2);
      for Index in 2 .. Count loop
         Fixtures.Int32_Element (Builder, 3);
      end loop;
      Fixtures.End_Array (Builder);
      Fixtures.Build (Builder, Data);
      declare
         Source : Model_Runner.Byte_Sources.Memory.Buffer_Source (Data);
      begin
         Model_Runner.GGUF.Containers.Reader.Parse
           (Container, Source, Status => Status);
         Assert (E.Is_Ok (Status), "the framing vocabulary did not parse");
         Vocab.Load (Model.Words, Container, Status => Status);
         Assert (E.Is_Ok (Status), "the framing vocabulary did not load");
      end;
      Model_Runner.GGUF.Containers.Close (Container);
      B.Free (Data);
   end Load_Vocabulary;

   procedure Expect_Open
     (Path, Marker, Video : String;
      Width, Tokens       : Natural)
   is
      Current : Pictures.Seer;
   begin
      Full.Embedding := Width;
      Pictures.Open (Current, Path, Full, Status);
      Assert (E.Is_Ok (Status),
              "a projector family did not open: " & E.Error_Code'Image (Status.Code));
      Assert (Pictures.Is_Open (Current)
              and then Pictures.Picture_Marker (Current) = Marker
              and then Pictures.Video_Marker (Current) = Video
              and then Pictures.Picture_Tokens (Current)'Length = Tokens,
              Path & " exposed marker '" & Pictures.Picture_Marker (Current)
              & "', video '" & Pictures.Video_Marker (Current) & "' and"
              & Pictures.Picture_Tokens (Current)'Length'Image & " tokens");
      Pictures.Close (Current);
   end Expect_Open;

   procedure Clean is
      procedure Delete (Path : String) is
      begin
         if Ada.Directories.Exists (Path) then
            Ada.Directories.Delete_File (Path);
         end if;
      end Delete;
   begin
      Pictures.Close (Seer);
      Vocab.Close (Full.Words);
      Vocab.Close (Gemma_Only.Words);
      Vocab.Close (Empty.Words);
      Delete (Qwen);
      Delete (Mini2);
      Delete (Mini3);
      Delete (Mini46);
      Delete (Default);
      if Ada.Directories.Exists (Root) then
         Ada.Directories.Delete_Tree (Root);
      end if;
   end Clean;
begin
   Ada.Directories.Create_Path (Root);
   Load_Vocabulary (Full, 2);
   Load_Vocabulary (Gemma_Only, 1);
   Load_Vocabulary (Empty, 0);

   declare
      W : Qwen_Weights_Access := Fresh_Qwen_Weights;
   begin
      Write_Qwen_Projector (Qwen, W.all, Kind => "qwen2.5vl_merger");
      Free_Qwen (W);
   end;
   declare
      W : Minicpm_Weights_Access := Fresh_Minicpm_Weights;
   begin
      Write_Minicpm_Projector (Mini2, W.all, Version => 2);
      Write_Minicpm_Projector (Mini3, W.all, Version => 3);
      Free (W);
   end;
   declare
      W : Minicpm46_Weights_Access := Fresh_Minicpm46_Weights;
   begin
      Write_Minicpm46_Projector (Mini46, W.all);
      Free (W);
   end;
   declare
      W : Projector_Weights_Access := Fresh_Weights;
   begin
      Write_Projector (Default, W.all, False);
      Free_Projector (W);
   end;

   Expect_Open (Qwen, "", "<|video_pad|>", Text_Q, 3);
   Expect_Open (Mini2, "<image>",
                [Character'Val (2)] & "minicpmv-video" & [Character'Val (2)],
                P_M, 3);
   Expect_Open (Mini3, "<image>",
                [Character'Val (2)] & "minicpmv-video" & [Character'Val (2)],
                P_M, 5);
   Expect_Open (Mini46, "<image>",
                [Character'Val (2)] & "minicpmv-video" & [Character'Val (2)],
                Text46, 3);

   Gemma_Only.Embedding := Text_Q;
   Pictures.Open (Seer, Qwen, Gemma_Only, Status);
   Assert (Status.Code = E.Arch_Vision_Tokens_Missing
           and then not Pictures.Is_Open (Seer),
           "a Qwen projector opened without its image-pad token");

   Empty.Embedding := Text_P;
   Pictures.Open (Seer, Default, Empty, Status);
   Assert (Status.Code = E.Arch_Vision_Tokens_Missing
           and then not Pictures.Is_Open (Seer),
           "a projector opened for a model with no picture-token family");

   Full.Embedding := Text_P + 1;
   Pictures.Open (Seer, Default, Full, Status);
   Assert (Status.Code = E.Arch_Invalid_Dimensions
           and then not Pictures.Is_Open (Seer),
           "a projector whose rows differ from the model width opened");

   Clean;
exception
   when others =>
      Clean;
      raise;
end Projector_Framing_Follows_Architecture;
