with GNAT.SHA256;
with Hostkit.Metadata;

separate (Tests.Framework_Cases)
procedure Source_Inventories_Are_Complete (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Cn renames Model_Runner.Framework.Candidates;
   Root : constant String := Fresh ("source-inventory");
   Before, After, Empty : Cn.Source_Inventory;
   Entry_Value : Cn.Source_File;
   Status : E.Error_Info;
   Digest : Unbounded_String;
   Binary : constant String := ASCII.NUL & Character'Val (255) & "data";
   type Natural_Array is array (Positive range <>) of Natural;

   procedure Capture is
   begin
      Cn.Inspect_Source (Root, After, Status);
      Assert (E.Is_Ok (Status), "ordinary native source inventory refused: " & E.Text_Of (Status, "detail"));
   end Capture;

   procedure Refuses (Path : String) is
   begin
      After := Before;
      Cn.Inspect_Source (Path, After, Status);
      Assert (E.Is_Error (Status) and then Cn.Source_Digest (After) = "" and then Cn.File_Count (After) = 0,
              "unsafe inventory retained complete or partial evidence: " & Path);
      Assert (not Cn.Is_Current (Path, Before), "unsafe inventory remained current: " & Path);
   end Refuses;
begin
   Assert (Cn.Source_Digest (Empty) = "" and then Cn.File_Count (Empty) = 0
           and then not Cn.Is_Current (Root, Empty), "absent inventory was treated as captured");
   Cn.File_At (Empty, 1, Entry_Value, Status);
   Assert (E.Is_Error (Status) and then Length (Entry_Value.Path) = 0, "absent inventory returned a file");
   Cn.Inspect_Source (Root, Before, Status);
   Assert (E.Is_Ok (Status) and then Cn.File_Count (Before) = 0 and then Cn.Source_Digest (Before)'Length = 64
           and then Cn.Is_Current (Root, Before), "empty ordinary source lost its complete inventory");
   Dirs.Create_Path (Root & "/src");
   Dirs.Create_Path (Root & "/obj");
   Put_File (Root & "/.authored", "hidden");
   Put_File (Root & "/src/data.bin", Binary);
   Put_File (Root & "/src/run.adb", "source");
   Put_File (Root & "/obj/generated.adb", "excluded by the declared native selection");
   Assert (Hostkit.Metadata.Set_Permissions (Root & "/src/run.adb", 8#751#), "cannot set inventory mode");
   Capture;
   Before := After;
   Assert (Cn.File_Count (Before) = 3, "native selection omitted authored inputs or included generated objects");
   Cn.Source_Digest (Root, Digest, Status);
   Assert (E.Is_Ok (Status) and then To_String (Digest) = Cn.Source_Digest (Before),
           "typed inventory changed the existing source digest domain");
   Cn.File_At (Before, 1, Entry_Value, Status);
   Assert (E.Is_Ok (Status) and then To_String (Entry_Value.Path) = ".authored"
           and then To_String (Entry_Value.SHA256) = GNAT.SHA256.Digest ("hidden") and then Entry_Value.Bytes = 6,
           "native inventory was not sorted or lost the hidden file bytes");
   Cn.File_At (Before, 2, Entry_Value, Status);
   Assert (E.Is_Ok (Status) and then To_String (Entry_Value.Path) = "src/data.bin"
           and then To_String (Entry_Value.SHA256) = GNAT.SHA256.Digest (Binary)
           and then Entry_Value.Bytes = Binary'Length, "native inventory lost complete binary file bytes");
   Cn.File_At (Before, 3, Entry_Value, Status);
   Assert (E.Is_Ok (Status) and then To_String (Entry_Value.Path) = "src/run.adb"
           and then (Entry_Value.Executable = 8#111# or else not Hostkit.Metadata.Mode_Bits_Are_Native),
           "native inventory lost exact executable permission bits");
   for Bad of Natural_Array'[0, 4, Natural'Last] loop
      Cn.File_At (Before, Bad, Entry_Value, Status);
      Assert (E.Is_Error (Status) and then Length (Entry_Value.Path) = 0 and then Length (Entry_Value.SHA256) = 0
              and then Entry_Value.Bytes = 0 and then Entry_Value.Executable = 0,
              "out-of-range inventory entry retained prior file evidence");
   end loop;
   Put_File (Root & "/obj/generated.adb", "generated output changed");
   Assert (Cn.Is_Current (Root, Before), "generated output changed the declared native source selection");
   Put_File (Root & "/src/run.adb", "sourcf");
   Capture;
   Assert (Cn.Source_Digest (Before) /= Cn.Source_Digest (After) and then not Cn.Is_Current (Root, Before),
           "same-size byte changes retained a current native inventory");
   Put_File (Root & "/src/run.adb", "source");
   Assert (Hostkit.Metadata.Set_Permissions (Root & "/src/run.adb", 8#751#), "cannot restore inventory mode");
   Assert (Cn.Is_Current (Root, Before), "restoring exact source failed its original inventory");
   Assert (Hostkit.Metadata.Set_Permissions (Root & "/src/run.adb", 8#750#), "cannot vary inventory mode");
   Assert (not Cn.Is_Current (Root, Before) or else not Hostkit.Metadata.Mode_Bits_Are_Native,
           "executable permission drift was omitted from the native inventory");
   Assert (Hostkit.Metadata.Set_Permissions (Root & "/src/run.adb", 8#751#), "cannot restore inventory mode");
   Put_File (Root & "/added.txt", "new");
   Assert (not Cn.Is_Current (Root, Before), "an added authored file was omitted from the native inventory");
   Dirs.Delete_File (Root & "/added.txt");
   Dirs.Delete_File (Root & "/src/data.bin");
   Assert (not Cn.Is_Current (Root, Before), "a removed authored file was omitted from the native inventory");
   Put_File (Root & "/src/data.bin", Binary);
   Assert (Cn.Is_Current (Root, Before), "restoring complete original files did not restore the inventory");
   Refuses ("");
   Refuses (Root & "/absent");
   Refuses (Root & "/src/run.adb");
   Assert (Hostkit.Fs.Create_Link (Dirs.Full_Name (Root), Root & "-link"), "cannot link inventory root");
   Refuses (Root & "-link");
   Assert (Hostkit.Fs.Delete_Link (Root & "-link"), "cannot remove linked inventory root");
   Assert (Hostkit.Fs.Create_Link ("missing", Root & "/dangling"), "cannot create dangling inventory entry");
   Refuses (Root);
   Assert (Hostkit.Fs.Delete_Link (Root & "/dangling"), "cannot remove dangling inventory entry");
   Assert (Hostkit.Fs.Create_Link (Dirs.Full_Name (Root & "/src"), Root & "/linked"),
           "cannot create linked inventory directory");
   Refuses (Root);
   Assert (Hostkit.Fs.Delete_Link (Root & "/linked"), "cannot remove linked inventory directory");
   --  Windows has no such names to give a file.
   if Hostkit.Fs.Executable_Suffix = "" then
      Put_File (Root & "/unsafe" & ASCII.LF, "unsafe name");
      Refuses (Root);
      Dirs.Delete_File (Root & "/unsafe" & ASCII.LF);
   end if;
   --  Only a Linux volume keeps a name that is no text.
   if Hostkit.Host."=" (Hostkit.Host.Current, Hostkit.Host.Linux) then
      Put_File (Root & "/invalid-" & Character'Val (255), "invalid UTF-8 name");
      Refuses (Root);
      Dirs.Delete_File (Root & "/invalid-" & Character'Val (255));
   end if;
   declare
      File : Ada.Streams.Stream_IO.File_Type;
      Deep : Unbounded_String := To_Unbounded_String (Root);
   begin
      Ada.Streams.Stream_IO.Create (File, Ada.Streams.Stream_IO.Out_File, Root & "/oversize.bin");
      Ada.Streams.Stream_IO.Set_Index (File, 268_435_457);
      Ada.Streams.Stream_IO.Write (File, [1 => 0]);
      Ada.Streams.Stream_IO.Close (File);
      Refuses (Root);
      Dirs.Delete_File (Root & "/oversize.bin");
      --  Folders this far down are past the longest path Windows takes.
      if Hostkit.Host."/=" (Hostkit.Host.Current, Hostkit.Host.Windows) then
         for Index in 1 .. 65 loop
            Append (Deep, "/deep");
         end loop;
         Dirs.Create_Path (To_String (Deep));
         Refuses (Root);
         Remove_Tree (Root & "/deep");
      end if;
   end;
   Assert (Cn.Is_Current (Root, Before), "read-only inventory checks changed source bytes or modes");
end Source_Inventories_Are_Complete;
