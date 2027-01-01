with Ada.Containers.Indefinite_Ordered_Sets;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded;
with GNAT.Directory_Operations;
with GNAT.OS_Lib;
with Each_Entry;
with System;

package body Activity is
   package Names is new Ada.Containers.Indefinite_Ordered_Sets (String);
   Active : Names.Set;
   package U renames Ada.Strings.Unbounded;
   Prefix : U.Unbounded_String;
   package OS renames GNAT.OS_Lib;
   Self : constant Integer := OS.Pid_To_Integer (OS.Current_Process_Id);
   Ignore_Walk : Boolean := False;
   function Readlink (Path : String; Buffer : System.Address; Size : Long_Integer)
     return Long_Integer with Import, Convention => C, External_Name => "readlink";

   --  Retain only top-level names, never log process data.
   procedure Note (Data : String) is
      Start : Positive := Data'First;
      First, Stop : Natural;
   begin
      while Start <= Data'Last loop
         First := Ada.Strings.Fixed.Index (Data (Start .. Data'Last), U.To_String (Prefix));
         exit when First = 0;
         First := First + U.Length (Prefix);
         Stop := First;
         while Stop <= Data'Last and then Data (Stop) in
           'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '-' | '_' | '.'
         loop
            Stop := Stop + 1;
         end loop;
         if Stop > First then
            Active.Include (Data (First .. Stop - 1));
         end if;
         Start := Stop;
      end loop;
   end Note;

   procedure Link (Path : String) is
      Buffer : String (1 .. 4096);
      N : constant Long_Integer := Readlink (Path & ASCII.NUL, Buffer'Address, Buffer'Length);
   begin
      if N > 0 then
         Note (Buffer (1 .. Natural (N)));
      end if;
   end Link;

   procedure Inspect (Path : String) is
      FD : constant OS.File_Descriptor := OS.Open_Read (Path, OS.Binary);
      Buffer : String (1 .. 16_384);
      Last, Carry : Natural := 0;
      N : Integer;
      use type OS.File_Descriptor;
   begin
      if FD = OS.Invalid_FD then
         return;
      end if;
      loop
         N := OS.Read (FD, Buffer (Carry + 1)'Address, Buffer'Length - Carry);
         exit when N <= 0;
         Last := Carry + N;
         Note (Buffer (1 .. Last));
         Carry := Natural'Min (Last, 256 + U.Length (Prefix));
         Buffer (1 .. Carry) := Buffer (Last - Carry + 1 .. Last);
      end loop;
      OS.Close (FD);
   end Inspect;

   procedure Process (PID : String) is
      Base : constant String := "/proc/" & PID & "/";
      procedure File (Name : String) is
      begin
         Link (Base & "fd/" & Name);
      end File;
   begin
      if (for all C of PID => C in '0' .. '9') then
         Link (Base & "cwd");
         Link (Base & "exe");
         Inspect (Base & "cmdline");
         Inspect (Base & "maps");
         --  During revalidation our own openat descriptors pin the
         --  directories being examined. Other processes still count.
         if not Ignore_Walk or else Integer'Value (PID) /= Self then
            Each_Entry (Base & "fd", File'Access);
         end if;
      end if;
   exception
      when GNAT.Directory_Operations.Directory_Error =>
         null; --  Unreadable foreign process or a process that has exited.
   end Process;

   procedure Refresh (Root : String; Walking : Boolean := False) is
   begin
      Ignore_Walk := Walking;
      Prefix := U.To_Unbounded_String (Root & "/");
      --  An activity observation protects the workspace for this entire pass.
      if not Walking then
         Active.Clear;
      end if;
      Each_Entry ("/proc", Process'Access);
   end Refresh;

   function Busy (Name : String) return Boolean is (Active.Contains (Name));
end Activity;
