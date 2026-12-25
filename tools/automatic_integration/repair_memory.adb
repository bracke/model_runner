with Ada.Calendar.Conversions;
with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with Ada.Text_IO;
with GNAT.OS_Lib;
with GNAT.SHA256;
with Quality_Manager.Release_Policy;

package body Repair_Memory is
   use type Amount;
   use type Ada.Directories.File_Size;
   package OS renames GNAT.OS_Lib;
   function Read (Path : String) return String renames Quality_Manager.Release_Policy.Read_Regular_File;
   function Clock return Amount is (Amount (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock)));
   function Path (Root, Config, Profile : String) return String is
     (Ada.Environment_Variables.Value ("XDG_RUNTIME_DIR") & "/qm-memory-" &
      GNAT.SHA256.Digest (Root & ASCII.NUL & GNAT.SHA256.Digest (Read (Config)) & GNAT.SHA256.Digest (Read (Profile))));

   function Short (Stamp, Now, Required, Available : Amount) return Boolean is
     (Stamp <= Now and then Now - Stamp < 3_600 and then Available > 0 and then Available < Required);

   procedure Remember (Root, Config, Profile : String; Required, Available : Amount) is
      File : OS.File_Descriptor;
      Ok : Boolean;
      use type OS.File_Descriptor;
   begin
      if Required <= Available or else Available = 0 then return; end if;
      declare
         Name : constant String := Path (Root, Config, Profile);
         Tmp : constant String := Name & "." & OS.Pid_To_Integer (OS.Current_Process_Id)'Image;
         Data : constant String := Clock'Image & ":" & Required'Image;
      begin
         File := OS.Create_New_File (Tmp, OS.Binary);
         if File = OS.Invalid_FD then return; end if;
         Ok := OS.Write (File, Data'Address, Data'Length) = Data'Length;
         OS.Close (File);
         if Ok then OS.Rename_File (Tmp, Name, Ok); end if;
         if not Ok then OS.Delete_File (Tmp, Ok); end if;
         Ada.Text_IO.Put_Line ("Repair memory required" & Required'Image & " available" & Available'Image);
      end;
   exception
      when others => Ada.Text_IO.Put_Line ("Memory hint unavailable");
   end Remember;

   function Waiting (Root, Config, Profile : String) return Boolean is
      File : Ada.Text_IO.File_Type;
   begin
      declare
         Name : constant String := Path (Root, Config, Profile);
      begin
         if not Ada.Directories.Exists (Name) or else Ada.Directories.Size (Name) > 48 then return False; end if;
         declare
            Data : constant String := Read (Name);
            Sep : constant Natural := Ada.Strings.Fixed.Index (Data, ":");
            Stamp : constant Amount := Amount'Value (Data (Data'First .. Sep - 1));
            Required : constant Amount := Amount'Value (Data (Sep + 1 .. Data'Last));
         begin
            Ada.Text_IO.Open (File, Ada.Text_IO.In_File, "/proc/meminfo");
            while not Ada.Text_IO.End_Of_File (File) loop
               declare
                  Line : constant String := Ada.Text_IO.Get_Line (File);
               begin
                  if Ada.Strings.Fixed.Index (Line, "MemAvailable:") = 1 then
                     Ada.Text_IO.Close (File);
                     if Line (Line'Last - 2 .. Line'Last) /= " kB" then return False; end if;
                     return Short (Stamp, Clock, Required, Amount'Value (Line (14 .. Line'Last - 3)) * 1_024);
                  end if;
               end;
            end loop;
            Ada.Text_IO.Close (File);
         end;
      end;
      return False;
   exception
      when others =>
         if Ada.Text_IO.Is_Open (File) then Ada.Text_IO.Close (File); end if;
         return False;
   end Waiting;

   procedure Self_Test is
   begin
      pragma Assert (Short (10, 10, 101, 100) and then Short (10, 3_609, 101, 100));
      pragma Assert (not Short (10, 3_610, 101, 100) and then not Short (10, 9, 101, 100));
      pragma Assert (not Short (10, 10, 100, 100) and then not Short (10, 10, 101, 0));
   end Self_Test;
end Repair_Memory;
