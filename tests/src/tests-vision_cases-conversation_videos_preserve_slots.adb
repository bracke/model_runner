with Model_Runner.Conversation;

separate (Tests.Vision_Cases)
procedure Conversation_Videos_Preserve_Slots (T2 : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T2);
   package Pictures renames Model_Runner.CLI.Pictures;
   package Conv renames Model_Runner.Conversation;
   use type Gen.Entry_Kind;
   use type Gen.Slot_Times_Access;
   use type Gen.Crop_Counts_Access;
   use type Gen.Crop_Counts;
   use type Gen.Entry_Kinds_Access;

   type Header_Model is new L.Model with record
      Words : aliased Vocab.Vocabulary;
   end record;
   overriding function Vocabulary (Self : Header_Model) return access constant Vocab.Vocabulary;
   overriding function Config (Self : Header_Model) return L.Configuration;
   overriding function Vocabulary (Self : Header_Model) return access constant Vocab.Vocabulary is
   begin
      return Self.Words'Unchecked_Access;
   end Vocabulary;
   overriding function Config (Self : Header_Model) return L.Configuration is
      pragma Unreferenced (Self);
      Value : L.Configuration;
   begin
      Value.Embedding := Text_Q;
      return Value;
   end Config;

   Model : Header_Model;
   Seer : Pictures.Seer;
   History : Conv.History;
   Set : Gen.Picture_Set;
   Status : E.Error_Info;
   W : Qwen_Weights_Access := Fresh_Qwen_Weights;
   Frames : array (1 .. 3) of Images.Raster;
   First, Last : N.Wide_Real_Array (0 .. Windows_Q * Text_Q - 1);
   Root : constant String := Slashed (Ada.Directories.Full_Name ("obj/conversation-video-slots"));
   Projector : constant String := Root & "/projector.gguf";
   Directory : constant String := Root & "/frames";
   Events : Natural := 0;
   procedure Free is new Ada.Unchecked_Deallocation (Qwen_Weights, Qwen_Weights_Access);

   procedure Check (Context : String) is
   begin
      Assert (E.Is_Ok (Status), Context & ": " & E.Error_Code'Image (Status.Code));
   end Check;

   procedure Encoded (Index, Total : Positive; Rows, Milliseconds : Natural) is
      pragma Unreferenced (Milliseconds);
   begin
      Assert (Index <= Total and then Rows > 0, "video progress omitted its row count or part order");
      Events := Events + 1;
   end Encoded;

   procedure Gather is
   begin
      Pictures.Gather (Seer, History, Set, null, Reporter => Encoded'Access, Status => Status);
   end Gather;

   procedure Add_Video (Path : String; Fps : String := "4") is
   begin
      Conv.Append_Parts
        (History, Conv.User_Role,
         "[{""type"":""video"",""path"":""" & Path & """,""fps"":" & Fps & "}]", Status);
      Check ("append a video part");
   end Add_Video;

   procedure Close is
   begin
      Pictures.Release (Set);
      Pictures.Close (Seer);
      Conv.Close (History);
      for Frame of Frames loop
         Images.Free (Frame);
      end loop;
      Vocab.Close (Model.Words);
      Free (W);
   end Close;
begin
   Ada.Directories.Create_Path (Directory);
   declare
      Builder : Fixtures.Builder;
      Data : B.Byte_Array_Access;
      Container : Model_Runner.GGUF.Containers.Container;
   begin
      Fixtures.Reset (Builder);
      Fixtures.Add_String (Builder, "general.architecture", "llama");
      Fixtures.Add_String (Builder, "tokenizer.ggml.model", "llama");
      Fixtures.Begin_Array (Builder, "tokenizer.ggml.tokens", G.Value_String, 5);
      Fixtures.String_Element (Builder, "<unk>");
      Fixtures.String_Element (Builder, "<|image_pad|>");
      Fixtures.String_Element (Builder, "<|video_pad|>");
      Fixtures.String_Element (Builder, "<|vision_start|>");
      Fixtures.String_Element (Builder, "<|vision_end|>");
      Fixtures.End_Array (Builder);
      Fixtures.Begin_Array (Builder, "tokenizer.ggml.scores", G.Value_Float32, 5);
      for Index in 1 .. 5 loop
         Fixtures.Float_Element (Builder, 0.0);
      end loop;
      Fixtures.End_Array (Builder);
      Fixtures.Begin_Array (Builder, "tokenizer.ggml.token_type", G.Value_Int32, 5);
      Fixtures.Int32_Element (Builder, 2);
      for Index in 2 .. 5 loop
         Fixtures.Int32_Element (Builder, 3);
      end loop;
      Fixtures.End_Array (Builder);
      Fixtures.Build (Builder, Data);
      declare
         Source : Model_Runner.Byte_Sources.Memory.Buffer_Source (Data);
      begin
         Model_Runner.GGUF.Containers.Reader.Parse (Container, Source, Status => Status);
         Check ("parse video vocabulary");
         Vocab.Load (Model.Words, Container, Status => Status);
         Check ("load video vocabulary");
      end;
      Model_Runner.GGUF.Containers.Close (Container);
      B.Free (Data);
   end;
   for Index in Frames'Range loop
      declare
         Pixels : B.Byte_Array (1 .. 3 * Wide_Q * Tall_Q);
         Path : constant String := Directory & "/frame" & Character'Val (Character'Pos ('0') + Index) & ".ppm";
         File : Ada.Streams.Stream_IO.File_Type;
         Data : B.Byte_Array_Access;
      begin
         for Pixel in Pixels'Range loop
            Pixels (Pixel) := B.Byte ((Pixel * 29 + B.Byte_Count (Index * 31)) mod 251);
         end loop;
         Data := new B.Byte_Array'
           (Bytes_Of ("P6" & Natural'Image (Wide_Q) & Natural'Image (Tall_Q) & " 255 ") & Pixels);
         Images.Decode (Data.all, Path, Frames (Index), Status);
         Check ("decode video reference frame");
         Ada.Streams.Stream_IO.Create (File, Ada.Streams.Stream_IO.Out_File, Path);
         declare
            Block : Ada.Streams.Stream_Element_Array (1 .. Ada.Streams.Stream_Element_Offset (Data.all'Length))
              with Import, Address => Data.all'Address;
         begin
            Ada.Streams.Stream_IO.Write (File, Block);
         end;
         Ada.Streams.Stream_IO.Close (File);
         B.Free (Data);
      end;
   end loop;
   Qwen_Reference_Rows (W.all, Frames (1), First, Second => Frames (2));
   Qwen_Reference_Rows (W.all, Frames (3), Last, Second => Frames (3));
   Write_Qwen_Projector (Projector, W.all);
   Pictures.Open (Seer, Projector, Model, Status);
   Check ("open video projector");
   Assert (Pictures.Video_Marker (Seer) = "<|video_pad|>", "video framing lost its dedicated marker");
   Conv.Open (History, Status => Status);
   Check ("open video conversation");
   Add_Video (Directory);
   Gather;
   Check ("gather odd frame count");
   Assert (Set.Parts = 1 and then Set.Count = 2 and then Set.Video_Slots /= null
           and then Set.Video_Slots.all = [1 => 2] and then Set.Times /= null,
           "three frames were not grouped into two slots in one video part");
   Assert (abs (Set.Times (1) - 0.125) < 1.0e-9 and then abs (Set.Times (2) - 0.5) < 1.0e-9,
           "video slot timestamps did not use the pair mean at four frames per second");
   Assert (Set.Kinds /= null and then Set.Kinds (1) = Gen.Slot and then Set.Kinds (2) = Gen.Slot,
           "video slots were classified as still images");
   Assert (Set.Rows /= null and then Set.Rows.all'Length = 2 * Windows_Q * Text_Q,
           "video row allocation does not include both temporal slots");
   for Column in First'Range loop
      Assert (abs (N.Wide_Real (Set.Rows (Column)) - First (Column))
                <= 1.0e-4 * (1.0 + abs First (Column)),
              "the first video pair differs from the independent binary64 projector");
      Assert (abs (N.Wide_Real (Set.Rows (N.Element_Count (Windows_Q * Text_Q) + Column)) - Last (Column))
                <= 1.0e-4 * (1.0 + abs Last (Column)),
              "the odd last frame was not paired with itself");
   end loop;
   Assert (Events = 1, "one video was reported once per slot instead of once per part");
   Gather;
   Check ("gather unchanged video history");
   Assert (Events = 1 and then Set.Count = 2, "unchanged video history was encoded again");
   Add_Video (Directory, "2");
   Gather;
   Check ("append a second video");
   Assert (Set.Parts = 2 and then Set.Count = 4 and then Set.Video_Slots.all = [2, 2]
           and then Events = 2, "appending a video lost the prior video's slot boundaries");
   Assert (abs (Set.Times (3) - 0.25) < 1.0e-9 and then abs (Set.Times (4) - 1.0) < 1.0e-9,
           "the second video inherited the first video's sampling rate");
   Conv.Clear (History);
   Pictures.Release (Set);
   Add_Video (Root & "/missing");
   Gather;
   Assert (E.Is_Error (Status) and then Set.Count = 0 and then Events = 2,
           "missing video frames produced successful projected evidence");
   Close;
   Close;
   Assert (Set.Rows = null and then Set.Count = 0 and then Set.Times = null,
           "video cleanup retained rows, slots or timestamps");
   Assert (not Pictures.Is_Open (Seer), "video cleanup left its projector open");
exception
   when others =>
      Close;
      raise;
end Conversation_Videos_Preserve_Slots;
