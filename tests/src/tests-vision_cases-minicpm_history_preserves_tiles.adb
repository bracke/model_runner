with Model_Runner.Conversation;
with Model_Runner.Framework;

separate (Tests.Vision_Cases)
procedure Minicpm_History_Preserves_Tiles (T2 : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T2);
   package Pictures renames Model_Runner.CLI.Pictures;
   package Conv renames Model_Runner.Conversation;
   use type Gen.Entry_Kind;
   use type Gen.Crop_Counts_Access;
   use type Gen.Slot_Times_Access;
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
      Value.Embedding := P_M;
      return Value;
   end Config;

   Model : Header_Model;
   Seer : Pictures.Seer;
   History : Conv.History;
   Set : Gen.Picture_Set;
   Status : E.Error_Info;
   W : Minicpm_Weights_Access := Fresh_Minicpm_Weights;
   Wanted : N.Wide_Real_Array (0 .. Nq_M * P_M - 1);
   Image, Wide, Overview : Images.Raster;
   Root : constant String := Slashed (Ada.Directories.Full_Name ("obj/minicpm-history-tiles"));
   Directory : constant String := Root & "/frames";
   Projector : constant String := Root & "/projector.gguf";
   Image_Path : constant String := Directory & "/frame.ppm";
   Wide_Path : constant String := Root & "/wide.ppm";
   Eyes : Vision.Encoder;
   OW, OH : Positive;
   RW, RH, GC, GR, Count : Natural;
   Slices : Vision.Slice_List;

   procedure Check (Context : String) is
   begin
      Assert (E.Is_Ok (Status), Context & ": " & E.Error_Code'Image (Status.Code));
   end Check;

   procedure Write_Image (Path : String; Width, Height : Positive; Into : out Images.Raster) is
      Pixels : B.Byte_Array (1 .. B.Byte_Count (3 * Width * Height));
      Data : B.Byte_Array_Access;
      File : Ada.Streams.Stream_IO.File_Type;
   begin
      for Pixel in Pixels'Range loop
         Pixels (Pixel) := B.Byte ((Pixel * 43) mod 251);
      end loop;
      Data := new B.Byte_Array'
        (Bytes_Of ("P6" & Width'Image & Height'Image & " 255 ") & Pixels);
      Images.Decode (Data.all, Path, Into, Status);
      Check ("decode MiniCPM reference picture");
      Ada.Streams.Stream_IO.Create (File, Ada.Streams.Stream_IO.Out_File, Path);
      declare
         Block : Ada.Streams.Stream_Element_Array (1 .. Ada.Streams.Stream_Element_Offset (Data.all'Length))
           with Import, Address => Data.all'Address;
      begin
         Ada.Streams.Stream_IO.Write (File, Block);
      end;
      Ada.Streams.Stream_IO.Close (File);
      B.Free (Data);
   end Write_Image;

   procedure Add (Kind, Path : String) is
   begin
      Conv.Append_Parts
        (History, Conv.User_Role,
         "[{""type"":""" & Kind & """,""path"":""" & Path & """}]", Status);
      Check ("append MiniCPM visual part");
   end Add;

   procedure Gather is
   begin
      Pictures.Gather (Seer, History, Set, null, Status => Status);
      Check ("gather MiniCPM visual history");
   end Gather;

   procedure Close is
   begin
      Pictures.Release (Set);
      Pictures.Close (Seer);
      Conv.Close (History);
      Images.Free (Image);
      Images.Free (Wide);
      Images.Free (Overview);
      Vision.Close (Eyes);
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
      Fixtures.Begin_Array (Builder, "tokenizer.ggml.tokens", G.Value_String, 7);
      for Word of Model_Runner.Framework.Name_Lists.Vector'
        (["<unk>", "<image>", "</image>", "<slice>", "</slice>", "<image_id>", "</image_id>"])
      loop
         Fixtures.String_Element (Builder, Word);
      end loop;
      Fixtures.End_Array (Builder);
      Fixtures.Begin_Array (Builder, "tokenizer.ggml.scores", G.Value_Float32, 7);
      for Index in 1 .. 7 loop
         Fixtures.Float_Element (Builder, 0.0);
      end loop;
      Fixtures.End_Array (Builder);
      Fixtures.Begin_Array (Builder, "tokenizer.ggml.token_type", G.Value_Int32, 7);
      Fixtures.Int32_Element (Builder, 2);
      for Index in 2 .. 7 loop
         Fixtures.Int32_Element (Builder, 3);
      end loop;
      Fixtures.End_Array (Builder);
      Fixtures.Build (Builder, Data);
      declare
         Source : Model_Runner.Byte_Sources.Memory.Buffer_Source (Data);
      begin
         Model_Runner.GGUF.Containers.Reader.Parse (Container, Source, Status => Status);
         Check ("parse MiniCPM vocabulary");
         Vocab.Load (Model.Words, Container, Status => Status);
         Check ("load MiniCPM vocabulary");
      end;
      Model_Runner.GGUF.Containers.Close (Container);
      B.Free (Data);
   end;
   Write_Image (Image_Path, Size_M, Size_M, Image);
   Write_Image (Wide_Path, 80, 16, Wide);
   Minicpm_Reference_Rows (W.all, Image, Wanted);
   Write_Minicpm_Projector (Projector, W.all, Version => 3);
   Pictures.Open (Seer, Projector, Model, Status);
   Check ("open MiniCPM history projector");
   Conv.Open (History, Status => Status);
   Check ("open MiniCPM history");
   Add ("video", Directory);
   Gather;
   Assert (Set.Parts = 1 and then Set.Count = 1 and then Set.Video_Slots /= null
           and then Set.Video_Slots (1) = 1 and then Set.Times = null,
           "MiniCPM video did not retain one independently encoded frame");
   Assert (Set.Kinds /= null and then Set.Kinds (1) = Gen.Still,
           "MiniCPM video used temporal-pair slot framing");
   Assert (Set.Tile_Rows /= null and then Set.Tile_Rows (1) = Nq_M,
           "MiniCPM video omitted its per-frame query row count");
   for Column in Wanted'Range loop
      Assert (abs (N.Wide_Real (Set.Rows (Column)) - Wanted (Column))
                <= 1.0e-4 * (1.0 + abs Wanted (Column)),
              "MiniCPM video frame disagrees with the independent binary64 projector");
   end loop;
   Add ("image", Image_Path);
   Gather;
   Assert (Set.Parts = 2 and then Set.Count = 2 and then Set.Tile_Rows.all'Length = 2,
           "appending a still lost the MiniCPM video's tile metadata");
   for Column in Wanted'Range loop
      Assert (abs (N.Wide_Real (Set.Rows (N.Element_Count (Nq_M * P_M) + Column)) - Wanted (Column))
                <= 1.0e-4 * (1.0 + abs Wanted (Column)),
              "appended MiniCPM still changed the independent projection");
   end loop;
   Conv.Clear (History);
   Pictures.Release (Set);
   Vision.Open (Eyes, Projector, Status);
   Check ("open independent slice planner");
   Vision.Plan_Slices (Eyes, Wide.Width, Wide.Height, OW, OH, RW, RH, GC, GR, Slices, Count);
   Assert (Count > 0 and then GC > 0 and then GR > 0, "wide MiniCPM picture did not require slices");
   Images.Resample (Wide, OW, OH, Overview, Images.Cubic);
   Minicpm_Reference_Rows (W.all, Overview, Wanted);
   Add ("image", Wide_Path);
   Gather;
   Assert (Set.Count = 1 and then Set.Crops (1) = Count and then Set.Slice_Cols (1) = GC,
           "wide MiniCPM history lost its slice layout");
   Assert (Set.Tile_Rows.all'Length = Count + 1
           and then Set.Rows.all'Length = N.Element_Count ((Count + 1) * Nq_M * P_M),
           "MiniCPM slices did not allocate overview plus one row group per crop");
   for Column in Wanted'Range loop
      Assert (abs (N.Wide_Real (Set.Rows (Column)) - Wanted (Column))
                <= 1.0e-4 * (1.0 + abs Wanted (Column)),
              "MiniCPM overview did not use the required bicubic reference resize");
   end loop;
   Gather;
   Assert (Set.Count = 1 and then Set.Tile_Rows.all'Length = Count + 1,
           "replaying wide MiniCPM history appended duplicate slices");
   Close;
   Close;
exception
   when others =>
      Close;
      raise;
end Minicpm_History_Preserves_Tiles;
