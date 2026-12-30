with Ada.Command_Line;
with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with Ada.Text_IO;
with Ada.Long_Float_Text_IO;
with GNAT.OS_Lib;

package body Driver_Support is
   package OS renames GNAT.OS_Lib;
   function Arg (N : Positive; Fallback : String := "") return String is
     (if N <= Ada.Command_Line.Argument_Count then Ada.Command_Line.Argument (N) else Fallback);

   function Img (N : Integer) return String is (Ada.Strings.Fixed.Trim (N'Image, Ada.Strings.Both));

   function Decimal (Value : Long_Float; Places : Positive := 3) return String is
      Buffer : String (1 .. 64);
   begin
      Ada.Long_Float_Text_IO.Put (Buffer, Value, Aft => Places, Exp => 0);
      return Ada.Strings.Fixed.Trim (Buffer, Ada.Strings.Both);
   end Decimal;

   function Split (Value : String; Separator : Character := ' ') return Strings.Vector is
      Result : Strings.Vector;
      Start : Positive := Value'First;
   begin
      for I in Value'First .. Value'Last + 1 loop
         if I > Value'Last or else Value (I) = Separator then
            if Separator /= ' ' or else I > Start then
               Result.Append (Str (U (Value (Start .. I - 1))));
            end if;
            Start := I + 1;
         end if;
      end loop;
      return Result;
   end Split;

   function Words (Value : String) return Args is
      Items : constant Strings.Vector := Split (Value);
   begin
      return Result : Args (1 .. Items.Last_Index) do
         for I in Result'Range loop
            Result (I) := U (Items (I));
         end loop;
      end return;
   end Words;

   function Join (Items : Strings.Vector; Last : Positive; Separator : Character := ',') return String is
      Result : Text;
   begin
      for I in 1 .. Last loop
         if I > 1 then
            US.Append (Result, Separator);
         end if;
         US.Append (Result, Items (I));
      end loop;
      return Str (Result);
   end Join;

   function Fields (Line : String) return Strings.Vector is
      Clean : Text;
   begin
      for C of Line loop
         if C > ' ' then
            US.Append (Clean, C);
         end if;
      end loop;
      return Split (Str (Clean), ',');
   end Fields;

   function Ends (S, Tail : String) return Boolean is
     (S'Length >= Tail'Length and then S (S'Last - Tail'Length + 1 .. S'Last) = Tail);

   function Names (Dir, Pattern : String) return Strings.Vector is
      package Sorter is new Strings.Generic_Sorting;
      Result : Strings.Vector;
      procedure Visit (Item : D.Directory_Entry_Type) is
      begin
         Result.Append (D.Full_Name (Item));
      end Visit;
   begin
      D.Search (Dir, Pattern, [D.Ordinary_File => True, others => False], Visit'Access);
      Sorter.Sort (Result);
      return Result;
   end Names;

   procedure Lines (Name : String; Handle : access procedure (Line : String); Header : Boolean := False) is
      use Ada.Text_IO;
      File : File_Type;
   begin
      Open (File, In_File, Name);
      if Header then
         Skip_Line (File);
      end if;
      while not End_Of_File (File) loop
         Handle (Get_Line (File));
      end loop;
      Close (File);
   exception
      when others =>
         if Is_Open (File) then
            Close (File);
         end if;
         raise;
   end Lines;

   procedure Require (Condition : Boolean; Message : String) is
   begin
      if not Condition then
         raise Program_Error with Message;
      end if;
   end Require;

   function Temp return String is
      Base : constant String := Ada.Environment_Variables.Value
        ("TMPDIR", Ada.Environment_Variables.Value ("TEMP", "/tmp"));
   begin
      for I in 1 .. 1_000 loop
         declare
            Name : constant String := Base & "/phase12-" &
              Img (OS.Pid_To_Integer (OS.Current_Process_Id)) & "-" & Img (I);
         begin
            D.Create_Directory (Name);
            return D.Full_Name (Name);
         exception
            when D.Use_Error =>
               if not D.Exists (Name) then
                  raise;
               end if;
         end;
      end loop;
      raise Program_Error with "cannot allocate work directory";
   end Temp;

   function Locate (Name : String) return String is
      use type OS.String_Access;
      Found : OS.String_Access := OS.Locate_Exec_On_Path (Name);
   begin
      if Found = null then
         return "";
      end if;
      return Result : constant String := Found.all do
         OS.Free (Found);
      end return;
   end Locate;

   Bin : constant String := D.Containing_Directory
     (D.Full_Name (if Ada.Strings.Fixed.Index (Ada.Command_Line.Command_Name, "/") > 0
                   then Ada.Command_Line.Command_Name else Locate (Ada.Command_Line.Command_Name)));
   function Helper (Name : String) return String is (Bin & "/" & Name);

   function Status (Name : String; Params : Args; Output : String := ""; Merge : Boolean := False) return Integer is
      Path : constant String := Locate (Name);
      List : OS.Argument_List (Params'Range);
      Result : Integer := -1;
      OK : Boolean;
   begin
      Require (Path /= "", "executable unavailable: " & Name);
      for I in List'Range loop
         List (I) := new String'(Str (Params (I)));
      end loop;
      if Output = "" then
         Result := OS.Spawn (Path, List);
      else
         OS.Spawn (Path, List, Output, OK, Result, Merge);
         if not OK then
            Result := -1;
         end if;
      end if;
      for Item of List loop
         OS.Free (Item);
      end loop;
      return Result;
   end Status;

   procedure Run (Name : String; Params : Args; Output : String := ""; Merge : Boolean := False) is
   begin
      Require (Status (Name, Params, Output, Merge) = 0, Name & " failed");
   end Run;

   function Capture (Name : String; Params : Args; Merge : Boolean := False) return String is
      Dir : constant String := Temp;
      Result : Text;
      procedure Collect (Line : String) is
      begin
         if US.Length (Result) > 0 then
            US.Append (Result, ASCII.LF);
         end if;
         US.Append (Result, Line);
      end Collect;
   begin
      Run (Name, Params, Dir & "/out", Merge);
      Lines (Dir & "/out", Collect'Access);
      D.Delete_Tree (Dir);
      return Str (Result);
   exception
      when others =>
         if D.Exists (Dir) then
            D.Delete_Tree (Dir);
         end if;
         raise;
   end Capture;
end Driver_Support;
