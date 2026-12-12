separate (Model_Runner.Framework.Qualified_Integration)
procedure Program_Digest (Path : String; Hash : out Unbounded_String; Status : out E.Error_Info) is
   package IO renames Ada.Streams.Stream_IO;
   use type Ada.Directories.File_Kind;
   use type IO.Count;
   use type Hostkit.Metadata.Entry_Revision;
   use type Hostkit.Metadata.Entry_Identity;
   Input : IO.File_Type;
   Buffer : Ada.Streams.Stream_Element_Array (1 .. 32_768);
   Last : Ada.Streams.Stream_Element_Offset;
   Context : GNAT.SHA256.Context := GNAT.SHA256.Initial_Context;
   Before : constant Hostkit.Metadata.Entry_Revision := Hostkit.Metadata.Entry_Revision_Of (Path);
   Identity : constant Hostkit.Metadata.Entry_Identity := Hostkit.Metadata.Entry_Identity_Of (Path);
   Count : Natural := 0;
begin
   Hash := Null_Unbounded_String;
   if not Safe_Absolute (Path) or else not Before.Available or else not Identity.Available
     or else Ada.Directories.Kind (Path) /= Ada.Directories.Ordinary_File
   then
      Refuse ("trusted qualification verifier is not an ordinary absolute executable", Status);
      return;
   end if;
   IO.Open (Input, IO.In_File, Path);
   if IO.Size (Input) > 268_435_456 then
      IO.Close (Input);
      Refuse ("trusted qualification verifier exceeds its bounded executable size", Status);
      return;
   end if;
   while not IO.End_Of_File (Input) loop
      IO.Read (Input, Buffer, Last);
      if Natural (Last) > 268_435_456 - Count then
         IO.Close (Input);
         Refuse ("trusted qualification verifier grew past its executable size bound", Status);
         return;
      end if;
      Count := Count + Natural (Last);
      GNAT.SHA256.Update (Context, Buffer (1 .. Last));
   end loop;
   IO.Close (Input);
   if Before /= Hostkit.Metadata.Entry_Revision_Of (Path)
     or else Identity /= Hostkit.Metadata.Entry_Identity_Of (Path)
   then
      Refuse ("trusted qualification verifier changed while its bytes were checked", Status);
      return;
   end if;
   Hash := To_Unbounded_String (GNAT.SHA256.Digest (Context));
   Status := E.Success;
exception
   when others =>  --  AQ: audited exception boundary
      if IO.Is_Open (Input) then
         IO.Close (Input);
      end if;
      Hash := Null_Unbounded_String;
      Refuse ("trusted qualification verifier could not be checked", Status);
end Program_Digest;
