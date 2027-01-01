with Ada.Calendar.Conversions;
with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with Ada.Text_IO;
with GNAT.OS_Lib;
with GNAT.SHA256;
with Quality_Manager.Config;
with Quality_Manager.Results;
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

   function Estimate (Stamp, Now, Measured, Floor : Amount) return Amount is
     (if Stamp <= Now and then Now - Stamp < 3_600 then Amount'Max (Measured, Floor) else Floor);

   procedure Remember (Config, Profile : String; Required, Available : Amount) is
      File : OS.File_Descriptor;
      Ok : Boolean;
      use type OS.File_Descriptor;
   begin
      if Required = 0 or else Available = 0 then return; end if;
      declare
         Name : constant String := Path ("", Config, Profile);
         Tmp : constant String := Name & "." & OS.Pid_To_Integer (OS.Current_Process_Id)'Image;
         Data : constant String := Clock'Image & ":" & Required'Image;
      begin
         File := OS.Create_New_File (Tmp, OS.Binary);
         if File = OS.Invalid_FD then return; end if;
         Ok := OS.Write (File, Data'Address, Data'Length) = Data'Length;
         OS.Close (File);
         if Ok then OS.Rename_File (Tmp, Name, Ok); end if;
         if not Ok then OS.Delete_File (Tmp, Ok); end if;
         Ada.Text_IO.Put_Line ("Repair memory bytes required" & Required'Image & " available" & Available'Image);
      end;
   exception
      when others => Ada.Text_IO.Put_Line ("Memory hint unavailable");
   end Remember;

   function Waiting (Root, Config, Profile : String) return Boolean is
      File : Ada.Text_IO.File_Type;
      Settings : Quality_Manager.Config.Settings;
      Result : Quality_Manager.Results.Operation_Result;
      use type Quality_Manager.Results.Result_Kind;
      Now : constant Amount := Clock;
      Required : Amount;
      --  All projects using these exact execution and model profiles run
      --  the same probe. Fall back to the old per-project refusal on upgrade.
   begin
      Quality_Manager.Config.Load_Production (Config, "local-observe", Settings, Result);
      if Result.Kind /= Quality_Manager.Results.Success then return False; end if;
      Required := (Amount (Settings.Production.Agent_Memory_MiB) +
                   Amount (Settings.Production.Minimum_Memory_MiB)) * 1_048_576;
      declare
         Shared : constant String := Path ("", Config, Profile);
         Name : constant String := (if Ada.Directories.Exists (Shared) then Shared else Path (Root, Config, Profile));
      begin
         if Ada.Directories.Exists (Name) and then Ada.Directories.Size (Name) <= 48 then
            declare
               Data : constant String := Read (Name);
               Sep : constant Natural := Ada.Strings.Fixed.Index (Data, ":");
               Stamp : constant Amount := Amount'Value (Data (Data'First .. Sep - 1));
               Measured : constant Amount := Amount'Value (Data (Sep + 1 .. Data'Last));
            begin
               Required := Estimate (Stamp, Now, Measured, Required);
            end;
         end if;
      end;
      Ada.Text_IO.Open (File, Ada.Text_IO.In_File, "/proc/meminfo");
      while not Ada.Text_IO.End_Of_File (File) loop
         declare
            Line : constant String := Ada.Text_IO.Get_Line (File);
         begin
            if Ada.Strings.Fixed.Index (Line, "MemAvailable:") = 1 then
               Ada.Text_IO.Close (File);
               if Line (Line'Last - 2 .. Line'Last) /= " kB" then return False; end if;
               declare
                  Available : constant Amount := Amount'Value (Line (14 .. Line'Last - 3)) * 1_024;
               begin
                  if Available >= Required then return False; end if;
                  Ada.Text_IO.Put_Line ("Memory preflight project=" & Root & " required_bytes=" & Required'Image
                    & " available_bytes=" & Available'Image
                    & " shortfall_bytes=" & Amount'Image (Required - Available));
                  return True;
               end;
            end if;
         end;
      end loop;
      Ada.Text_IO.Close (File);
      return False;
   exception
      when others =>
         if Ada.Text_IO.Is_Open (File) then Ada.Text_IO.Close (File); end if;
         return False;
   end Waiting;

   procedure Self_Test is
   begin
      pragma Assert (Estimate (10, 10, 101, 100) = 101 and then Estimate (10, 3_609, 101, 100) = 101);
      pragma Assert (Estimate (10, 3_610, 101, 100) = 100 and then Estimate (10, 9, 101, 100) = 100);
      pragma Assert (Estimate (10, 10, 100, 100) = 100 and then Estimate (10, 10, 0, 100) = 100);
   end Self_Test;
end Repair_Memory;
