with Model_Runner.Cancellation;
with Model_Runner.Conversation;

separate (Tests.Vision_Cases)
procedure Conversation_Pictures_Follow_History (T2 : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T2);
   package Pictures renames Model_Runner.CLI.Pictures;
   package Conv renames Model_Runner.Conversation;

   --  This boundary reads only a model's vocabulary and embedding width.
   --  Supply those through public dispatch; the projector and its numerical
   --  reference below are real. This fixture does not simulate text inference.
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
      Value.Embedding := Text_P;
      return Value;
   end Config;

   Model : Header_Model;
   W : constant Projector_Weights_Access := Fresh_Weights;
   Seer : Pictures.Seer;
   History : Conv.History;
   Set : Gen.Picture_Set;
   Picture : Images.Raster;
   Wanted : N.Wide_Real_Array (0 .. Text_P - 1);
   Status : E.Error_Info;
   Events : Natural := 0;
   Last_Total : Natural := 0;
   Cancel : aliased Model_Runner.Cancellation.Token;
   Root : constant String := Slashed (Ada.Directories.Full_Name ("obj/conversation-picture-boundary"));
   Projector : constant String := Root & "/projector.gguf";
   Image_Path : constant String := Root & "/image.ppm";

   procedure Check (Context : String) is
   begin
      Assert (E.Is_Ok (Status), Context & ": " & E.Error_Code'Image (Status.Code));
   end Check;

   procedure Encoded (Index, Total : Positive; Rows, Milliseconds : Natural) is
      pragma Unreferenced (Milliseconds);
   begin
      Events := Events + 1;
      Last_Total := Total;
      Assert (Index <= Total and then Rows > 0, "picture progress omitted the encoded rows or order");
   end Encoded;

   procedure Add_Image (Path : String) is
   begin
      Conv.Append_Parts
        (History, Conv.User_Role,
         "[{""type"":""text"",""text"":""Describe this""},"
         & "{""type"":""image"",""path"":""" & Path & """}]", Status);
      Check ("append an image part");
   end Add_Image;

   procedure Gather is
   begin
      Pictures.Gather (Seer, History, Set, null, Reporter => Encoded'Access, Status => Status);
   end Gather;

   procedure Assert_Rows (Count : Natural) is
   begin
      Assert (Set.Count = Count and then Set.Parts = Count and then Set.Rows /= null
              and then Set.Rows.all'Length = N.Element_Count (Count * Text_P),
              "picture history did not retain one projected row per named part");
      for Part in 0 .. Count - 1 loop
         for Column in 0 .. N.Element_Count (Text_P - 1) loop
            Assert (abs (N.Wide_Real (Set.Rows (N.Element_Count (Part * Text_P) + Column)) - Wanted (Column))
                      <= 1.0e-4 * (1.0 + abs Wanted (Column)),
                    "conversation picture rows differ from the independent binary64 projector reference");
         end loop;
      end loop;
   end Assert_Rows;

   procedure Close is
   begin
      Pictures.Release (Set);
      Pictures.Close (Seer);
      Conv.Close (History);
      Images.Free (Picture);
      Vocab.Close (Model.Words);
   end Close;
begin
   Ada.Directories.Create_Path (Root);
   declare
      Builder : Fixtures.Builder;
      Data : B.Byte_Array_Access;
      Container : Model_Runner.GGUF.Containers.Container;
   begin
      Fixtures.Reset (Builder);
      Fixtures.Add_String (Builder, "general.architecture", "llama");
      Fixtures.Add_String (Builder, "tokenizer.ggml.model", "llama");
      Fixtures.Begin_Array (Builder, "tokenizer.ggml.tokens", G.Value_String, 6);
      Fixtures.String_Element (Builder, "<unk>");
      Fixtures.String_Element (Builder, "<s>");
      Fixtures.String_Element (Builder, "</s>");
      Fixtures.String_Element (Builder, "<start_of_image>");
      Fixtures.String_Element (Builder, "<image_soft_token>");
      Fixtures.String_Element (Builder, "<end_of_image>");
      Fixtures.End_Array (Builder);
      Fixtures.Begin_Array (Builder, "tokenizer.ggml.scores", G.Value_Float32, 6);
      for Index in 1 .. 6 loop
         Fixtures.Float_Element (Builder, 0.0);
      end loop;
      Fixtures.End_Array (Builder);
      Fixtures.Begin_Array (Builder, "tokenizer.ggml.token_type", G.Value_Int32, 6);
      Fixtures.Int32_Element (Builder, 2);
      for Index in 2 .. 6 loop
         Fixtures.Int32_Element (Builder, 3);
      end loop;
      Fixtures.End_Array (Builder);
      Fixtures.Build (Builder, Data);
      declare
         Source : Model_Runner.Byte_Sources.Memory.Buffer_Source (Data);
      begin
         Model_Runner.GGUF.Containers.Reader.Parse (Container, Source, Status => Status);
         Check ("parse picture vocabulary");
         Vocab.Load (Model.Words, Container, Status => Status);
         Check ("load picture vocabulary");
      end;
      B.Free (Data);
   end;
   declare
      Data : B.Byte_Array (1 .. 3 * 20 * 30);
      File : Ada.Streams.Stream_IO.File_Type;
      Full : B.Byte_Array_Access;
   begin
      for Index in Data'Range loop
         Data (Index) := B.Byte ((Index * 53) mod 251);
      end loop;
      Full := new B.Byte_Array'(Bytes_Of ("P6 20 30 255 ") & Data);
      Images.Decode (Full.all, Image_Path, Picture, Status);
      Check ("decode independent reference picture");
      Ada.Streams.Stream_IO.Create (File, Ada.Streams.Stream_IO.Out_File, Image_Path);
      declare
         Block : Ada.Streams.Stream_Element_Array (1 .. Ada.Streams.Stream_Element_Offset (Full.all'Length))
           with Import, Address => Full.all'Address;
      begin
         Ada.Streams.Stream_IO.Write (File, Block);
      end;
      Ada.Streams.Stream_IO.Close (File);
      B.Free (Full);
   end;
   Reference_Rows (W.all, Picture, Wanted);
   Write_Projector (Projector, W.all, False);
   Conv.Open (History, Status => Status);
   Check ("open picture history");
   Add_Image (Image_Path);
   Gather;
   Assert (Status.Code = E.Lifecycle_Model_Not_Ready and then Set.Rows = null and then Events = 0,
           "unopened projector mutated picture state");
   Pictures.Open (Seer, Projector, Model, Status);
   Check ("open conversation projector");
   Assert (Pictures.Is_Open (Seer) and then Pictures.Picture_Marker (Seer) = "<start_of_image>"
           and then Pictures.Picture_Tokens (Seer)'Length = 3,
           "conversation projector did not expose its picture framing");
   Gather;
   Check ("gather first conversation picture");
   Assert_Rows (1);
   Assert (Events = 1 and then Last_Total = 1, "first picture was not reported exactly once");
   Gather;
   Check ("gather unchanged conversation");
   Assert_Rows (1);
   Assert (Events = 1, "unchanged history re-encoded a picture");
   Add_Image (Image_Path);
   Gather;
   Check ("gather appended conversation picture");
   Assert_Rows (2);
   Assert (Events = 2 and then Last_Total = 2, "new picture did not retain conversation ordering");
   Conv.Clear (History);
   for Index in 1 .. Pictures.Max_Pictures + 1 loop
      Add_Image (Image_Path);
   end loop;
   Gather;
   Assert (Status.Code = E.CLI_Option_Out_Of_Range and then Events = 2,
           "picture-count boundary encoded an unbounded history");
   Assert_Rows (2);
   Conv.Clear (History);
   Pictures.Release (Set);
   Add_Image (Root & "/missing.ppm");
   Gather;
   Assert (E.Is_Error (Status) and then Set.Count = 0 and then Events = 2,
           "missing picture became encoded evidence");
   Conv.Clear (History);
   Pictures.Release (Set);
   Add_Image (Image_Path);
   Cancel.Request;
   Pictures.Gather (Seer, History, Set, null, Cancel => Cancel'Unchecked_Access, Status => Status);
   Assert (Status.Code = E.Generation_Cancelled and then Set.Count = 0,
           "cancelled picture gathering published projected rows");
   Close;
   Close;
   Assert (not Pictures.Is_Open (Seer) and then Set.Rows = null and then Set.Count = 0,
           "picture cleanup is not idempotent");
exception
   when others =>
      Close;
      raise;
end Conversation_Pictures_Follow_History;
