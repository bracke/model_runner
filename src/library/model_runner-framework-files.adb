with Ada.Characters.Handling;
with Ada.Exceptions;
with Ada.IO_Exceptions;
with Ada.Directories;
with Ada.Strings.Fixed;
with Ada.Streams;
with Ada.Streams.Stream_IO;
with Ada.Unchecked_Deallocation;
with Interfaces;

with Hostkit.Fs;
with Hostkit.Durability;
with Hostkit.Host;
with Hostkit.Path_Text;

with Model_Runner.Durable_Syncs;
with Model_Runner.Framework.Records;
with Model_Runner.Text;
with Model_Runner.Heap_Buffers;

package body Model_Runner.Framework.Files is

   package E renames Model_Runner.Errors;
   package Dirs renames Ada.Directories;
   package Stream_IO renames Ada.Streams.Stream_IO;

   use Ada.Strings.Unbounded;
   use type Dirs.File_Kind;

   package Sorting is new Name_Lists.Generic_Sorting;

   type String_Access is access String;
   procedure Free is new Ada.Unchecked_Deallocation (String, String_Access);

   protected Partial_Numbers is
      procedure Take (Value : out Natural);
   private
      Last : Natural := 0;
   end Partial_Numbers;

   protected body Partial_Numbers is
      procedure Take (Value : out Natural) is
      begin
         Last := Last + 1;
         Value := Last;
      end Take;
   end Partial_Numbers;

   ------------------
   -- Write_Failed --
   ------------------

   procedure Write_Failed
     (Path   : String;
      Status : out E.Error_Info) is
   begin
      Status := E.Make (E.Framework_Transaction_Failed);
      E.Add_Text (Status, "path", Path, E.Param_Path);
   end Write_Failed;

   ---------------
   -- Read_Text --
   ---------------

   procedure Print_Of
     (Path   : String;
      Print  : out Unbounded_String;
      Status : out E.Error_Info)
   is
      use type Interfaces.Unsigned_64;
      use type Ada.Streams.Stream_Element_Offset;
      Digits_Of : constant String := "0123456789abcdef";
      Value     : Interfaces.Unsigned_64 := 16#CBF2_9CE4_8422_2325#;
      Result    : String (1 .. 16);
      File      : Stream_IO.File_Type;
      Room      : Model_Runner.Heap_Buffers.Bytes (1_048_576);
      Piece     : Ada.Streams.Stream_Element_Array renames Room.Data.all;
      Last      : Ada.Streams.Stream_Element_Offset;
   begin
      Print := Null_Unbounded_String;
      Status := E.Success;
      Stream_IO.Open (File, Stream_IO.In_File, Path, Form => "shared=no");
      loop
         Stream_IO.Read (File, Piece, Last);
         exit when Last < Piece'First;
         for Byte of Piece (Piece'First .. Last) loop
            Value := (Value xor Interfaces.Unsigned_64 (Byte)) * 16#0000_0100_0000_01B3#;
         end loop;
         exit when Last < Piece'Last;
      end loop;
      Stream_IO.Close (File);
      for Index in reverse Result'Range loop
         Result (Index) := Digits_Of (Natural (Value and 16#F#) + 1);
         Value := Interfaces.Shift_Right (Value, 4);
      end loop;
      Print := To_Unbounded_String (Result);
   exception
      when Failure : others =>
         if Stream_IO.Is_Open (File) then
            Stream_IO.Close (File);
         end if;
         Status := E.Make (E.IO_Read_Failed);
         E.Add_Text (Status, "path", Path, E.Param_Path);
         E.Add_Text (Status, "detail", Ada.Exceptions.Exception_Name (Failure));
   end Print_Of;

   procedure Read_Text
     (Path   : String;
      Text   : out Unbounded_String;
      Status : out E.Error_Info;
      Most   : Natural := Natural'Last)
   is
      Limit  : constant Long_Long_Integer := Long_Long_Integer'Min (Long_Long_Integer (Most), Records.Max_Bytes);
      File   : Stream_IO.File_Type;
      Buffer : String_Access;
   begin
      Text := Null_Unbounded_String;
      Status := E.Success;

      declare
         Size : constant Dirs.File_Size := Dirs.Size (Path);
      begin
         if Long_Long_Integer (Size) > Limit then
            Status := E.Make (E.IO_File_Too_Large);
            E.Add_Text (Status, "path", Path, E.Param_Path);
            E.Add_Integer
              (Status, "size", Long_Long_Integer (Size), E.Param_Bytes);
            E.Add_Integer (Status, "limit", Limit, E.Param_Bytes);
            return;
         end if;

         Buffer := new String (1 .. Natural (Size));
      end;

      Stream_IO.Open (File, Stream_IO.In_File, Path, Form => "shared=no");

      --  Read whole, as bytes: String'Read goes a small block at a time,
      --  and the state's indexes are megabytes.
      if Buffer'Length > 0 then
         declare
            use type Ada.Streams.Stream_Element_Offset;
            Bytes : Ada.Streams.Stream_Element_Array
              (1 .. Ada.Streams.Stream_Element_Offset (Buffer'Length))
            with Import, Address => Buffer.all'Address;
            Last  : Ada.Streams.Stream_Element_Offset := 0;
            Got   : Ada.Streams.Stream_Element_Offset;
         begin
            while Last < Bytes'Last loop
               Stream_IO.Read (File, Bytes (Last + 1 .. Bytes'Last), Got);
               exit when Got <= Last;
               Last := Got;
            end loop;
            if Last < Bytes'Last then
               raise Stream_IO.End_Error;
            end if;
         end;
      end if;
      Stream_IO.Close (File);
      Text := To_Unbounded_String (Buffer.all);
      Free (Buffer);
   exception
      when Failure : others =>
         if Stream_IO.Is_Open (File) then
            Stream_IO.Close (File);
         end if;
         Free (Buffer);
         Status := E.Make (E.IO_Read_Failed);
         E.Add_Text (Status, "path", Path, E.Param_Path);
         E.Add_Text
           (Status, "detail",
            Ada.Exceptions.Exception_Name (Failure) & ": " & Ada.Exceptions.Exception_Message (Failure));
   end Read_Text;

   ----------------
   -- Write_Text --
   ----------------

   procedure Write_Text
     (Path   : String;
      Text   : String;
      Status : out E.Error_Info)
   is
      File : Stream_IO.File_Type;
   begin
      Status := E.Success;
      Stream_IO.Create (File, Stream_IO.Out_File, Path, Form => "shared=no");
      String'Write (Stream_IO.Stream (File), Text);
      Stream_IO.Close (File);
   exception
      when others =>
         if Stream_IO.Is_Open (File) then
            Stream_IO.Close (File);
         end if;
         Write_Failed (Path, Status);
   end Write_Text;

   -----------------
   -- Write_Whole --
   -----------------

   procedure Write_Whole
     (Path   : String;
      Text   : String;
      Status : out E.Error_Info)
   is
      use Ada.Streams;
      use type Hostkit.Durability.Outcome;
      Folder : constant String := Ada.Directories.Containing_Directory (Path);
      Number : Natural;
      File   : Stream_IO.File_Type;
   begin
      Partial_Numbers.Take (Number);
      declare
         Partial : constant String :=
           Folder & "/." & Ada.Directories.Simple_Name (Path) & ".framework-partial." &
             Ada.Strings.Fixed.Trim (Integer'Image (Hostkit.Host.Own_Process_Id), Ada.Strings.Both) & "." &
             Ada.Strings.Fixed.Trim (Natural'Image (Number), Ada.Strings.Both);
         Block : constant Stream_Element_Array (1 .. Stream_Element_Offset (Text'Length))
           with Import, Address => Text'Address;
      begin
         Stream_IO.Create (File, Stream_IO.Out_File, Partial, Form => "shared=no");
         Stream_IO.Write (File, Block);
         Stream_IO.Close (File);
         if Model_Runner.Durable_Syncs.Sync_File (Partial) = Hostkit.Durability.Failed or else
           not Hostkit.Fs.Replace_File (Partial, Path)
         then
            if Ada.Directories.Exists (Partial) then
               Ada.Directories.Delete_File (Partial);
            end if;
            Write_Failed (Path, Status);
            return;
         end if;
         --  Unsupported directory syncing is the strongest guarantee the
         --  host offers. A reported failure is retained as a failed write.
         if Model_Runner.Durable_Syncs.Sync_Directory (Folder) = Hostkit.Durability.Failed then
            Write_Failed (Path, Status);
            return;
         end if;
         Status := E.Success;
      exception
         when others =>
            if Stream_IO.Is_Open (File) then
               Stream_IO.Close (File);
            end if;
            if Ada.Directories.Exists (Partial) then
               Ada.Directories.Delete_File (Partial);
            end if;
            Write_Failed (Path, Status);
      end;
   end Write_Whole;

   -----------------------
   -- Delete_If_Present --
   -----------------------

   function Delete_If_Present (Path : String) return Boolean is
   begin
      --  A link is taken away itself, never what it names: one to a
      --  folder was refused as a folder, and one to nothing not seen.
      if Hostkit.Fs.Is_Link (Path) then
         return Hostkit.Fs.Delete_Link (Path);
      elsif Dirs.Exists (Path) then
         Dirs.Delete_File (Path);
      end if;
      return True;
   exception
      when others =>
         return False;
   end Delete_If_Present;

   -------------
   -- Discard --
   -------------

   procedure Discard (Path : String) is
      Gone : constant Boolean := Delete_If_Present (Path);
   begin
      pragma Unreferenced (Gone);
   end Discard;

   function On_Windows return Boolean is (Hostkit.Host."=" (Hostkit.Host.Current, Hostkit.Host.Windows));

   -----------------
   -- Is_Absolute --
   -----------------

   function Is_Absolute (Path : String) return Boolean
   is (if On_Windows then Hostkit.Fs.Has_Windows_Root (Path)
       else Path'Length > 0 and then Path (Path'First) = '/');

   -------------------
   -- Same_Spelling --
   -------------------

   function Same_Spelling (Left, Right : String) return Boolean is
      function Plain (C : Character) return Character
      is (if On_Windows and then C = '\' then '/' else C);
   begin
      return Left'Length = Right'Length
        and then (for all Offset in 0 .. Left'Length - 1 =>
                    Plain (Left (Left'First + Offset)) = Plain (Right (Right'First + Offset)));
   end Same_Spelling;

   ---------------
   -- Is_Inside --
   ---------------

   function Is_Inside (Path, Root : String) return Boolean is
      function Plain (Text : String) return String
      is (if On_Windows
          then [for C of Text => (if C = '\' then '/' else Ada.Characters.Handling.To_Lower (C))]
          else Text);
   begin
      return Hostkit.Fs.Is_Same_Or_Inside (Plain (Path), Plain (Root));
   end Is_Inside;

   ----------------------
   -- Is_Without_Links --
   ----------------------

   function Is_Without_Links (Path : String) return Boolean is
      --  A share's \\server\ and a drive's C: are no entries to ask about.
      Root : constant Natural := Natural'Max (1, Hostkit.Path_Text.Root_Length (Path));
   begin
      if Path'Length < 2 or else not Is_Absolute (Path) then
         return False;
      end if;
      for Index in Path'First + Root .. Path'Last loop
         if (Index = Path'Last or else Hostkit.Fs.Is_Separator (Path (Index + 1)))
           and then not Hostkit.Fs.Is_Separator (Path (Index))
           and then Hostkit.Fs.Is_Link (Path (Path'First .. Index))
         then
            return False;
         end if;
      end loop;
      return True;
   end Is_Without_Links;

   --------------------
   -- Make_Directory --
   --------------------

   function Make_Directory (Path : String) return Boolean is
   begin
      if not Dirs.Exists (Path) then
         Dirs.Create_Path (Path);
      end if;
      return Dirs.Kind (Path) = Dirs.Directory;
   exception
      when others =>
         return False;
   end Make_Directory;

   --------------
   -- Files_In --
   --------------

   procedure Files_In
     (Directory : String;
      Result    : out Name_Lists.Vector;
      Status    : out Model_Runner.Errors.Error_Info)
   is
      Search : Dirs.Search_Type;
      Found  : Dirs.Directory_Entry_Type;
   begin
      Result.Clear;
      Status := E.Success;
      if not Dirs.Exists (Directory)
        or else Dirs.Kind (Directory) /= Dirs.Directory
      then
         return;
      end if;

      Dirs.Start_Search
        (Search, Directory, "",
         [Dirs.Ordinary_File => True, others => False]);
      while Dirs.More_Entries (Search) loop
         Dirs.Get_Next_Entry (Search, Found);
         Result.Append (Dirs.Simple_Name (Found));
      end loop;
      Dirs.End_Search (Search);

      Sorting.Sort (Result);
   exception
      when Failure : others =>
         Result.Clear;
         Status := E.Make (E.IO_Read_Failed);
         E.Add_Text (Status, "path", Directory, E.Param_Path);
         E.Add_Text (Status, "detail", Ada.Exceptions.Exception_Name (Failure)
                     & " " & Ada.Exceptions.Exception_Message (Failure));
   end Files_In;

   function Files_In (Directory : String) return Name_Lists.Vector is
      Result : Name_Lists.Vector;
      Status : E.Error_Info;
      Found  : Boolean;
      Why    : E.Parameter;
   begin
      Files_In (Directory, Result, Status);
      if E.Is_Error (Status) then
         E.Find_Parameter (Status, "detail", Found, Why);
         raise Ada.IO_Exceptions.Use_Error with
           Directory & " could not be listed whole"
           & (if Found then ": " & Model_Runner.Text.To_String (Why.Text_Value) else "");
      end if;
      return Result;
   end Files_In;

   ------------------
   -- Discard_Tree --
   ------------------

   procedure Discard_Tree (Path : String) is
      use Ada.Directories;
      Search : Search_Type;
      Found  : Directory_Entry_Type;
      Names  : Name_Lists.Vector;
   begin
      if Hostkit.Fs.Is_Link (Path) then
         declare
            Gone : constant Boolean := Hostkit.Fs.Delete_Link (Path);
            pragma Unreferenced (Gone);
         begin
            return;
         end;
      elsif not Exists (Path) then
         return;
      elsif Kind (Path) /= Directory then
         Delete_File (Path);
         return;
      end if;
      Start_Search (Search, Path, "");
      while More_Entries (Search) loop
         Get_Next_Entry (Search, Found);
         if Simple_Name (Found) not in "." | ".." then
            Names.Append (Simple_Name (Found));
         end if;
      end loop;
      End_Search (Search);
      for Name of Names loop
         Discard_Tree (Hostkit.Fs.Join (Path, Name));
      end loop;
      Delete_Directory (Path);
   exception
      when others =>
         --  As far as it goes: Remove_Tree is the form that says what is left.
         null;
   end Discard_Tree;

   procedure Remove_Tree (Path : String; Status : out Model_Runner.Errors.Error_Info) is
   begin
      Status := E.Success;
      Discard_Tree (Path);
      if Hostkit.Fs.Is_Link (Path) or else Ada.Directories.Exists (Path) then
         Write_Failed (Path, Status);
         E.Add_Text (Status, "detail", "it could not all be removed");
      end if;
   exception
      when Failure : others =>
         Write_Failed (Path, Status);
         E.Add_Text (Status, "detail", Ada.Exceptions.Exception_Name (Failure));
   end Remove_Tree;

end Model_Runner.Framework.Files;
