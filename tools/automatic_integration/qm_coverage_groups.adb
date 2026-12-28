with Ada.Command_Line;
with Ada.Strings.Fixed;
with Ada.Text_IO;

--  Independent publication check. Read the cached and fresh line masks
--  directly from the coordinator, without relying on the collector's union.
procedure QM_Coverage_Groups is
   package CLI renames Ada.Command_Line;
   package IO renames Ada.Text_IO;
   type Nibble is mod 16;
   Hex : constant String := "0123456789abcdef";

   procedure Require (Condition : Boolean) is
   begin
      if not Condition then
         raise Constraint_Error with "inconsistent executable group evidence";
      end if;
   end Require;

   function Digit (Mask : String; Offset : Natural) return Nibble is
   begin
      if Offset >= Mask'Length then
         return 0;
      end if;
      for J in Hex'Range loop
         if Mask (Mask'Last - Offset) = Hex (J) then
            return Nibble (J - 1);
         end if;
      end loop;
      raise Constraint_Error with "invalid line mask";
   end Digit;

   function Count (Left, Right : String; Size : Natural) return Natural is
      Hits : Natural := 0;
      Width : constant Positive := Positive'Max (1, (Size + 3) / 4);
   begin
      Require (Left'Length in 1 .. Width and then Right'Length in 1 .. Width);
      for I in 0 .. Width - 1 loop
         declare
            Bits : constant Nibble := Digit (Left, I) or Digit (Right, I);
         begin
            for J in 0 .. 3 loop
               if (Bits and (2 ** J)) /= 0 then
                  Require (4 * I + J < Size);
                  Hits := Hits + 1;
               end if;
            end loop;
         end;
      end loop;
      return Hits;
   end Count;

   procedure Check_Unit (Covered, Total : in out Natural) is
      Unit_Name : constant String := IO.Get_Line;
      Fresh_Map : constant String := IO.Get_Line;
      Saved_Map : constant String := IO.Get_Line;
      Size : constant Natural := Natural'Value (IO.Get_Line);
      Saved_Size : constant Natural := Natural'Value (IO.Get_Line);
      Primary : constant String := IO.Get_Line;
      Auxiliary : constant String := IO.Get_Line;
      Expected : constant Natural := Natural'Value (IO.Get_Line);
      Expected_Size : constant Natural := Natural'Value (IO.Get_Line);
   begin
      Require (Unit_Name'Length > 0 and then Size = Saved_Size and then Size = Expected_Size
               and then Fresh_Map'Length = 64 and then Fresh_Map = Saved_Map
               and then (for all C of Fresh_Map => C in 'a' .. 'f' | '0' .. '9')
               and then Count (Primary, Auxiliary, Size) = Expected);
      Covered := Covered + Expected;
      Total := Total + Size;
   end Check_Unit;

   Covered, Total : Natural := 0;
begin
   Require (CLI.Argument_Count = 6);
   declare
      Project : constant String := CLI.Argument (1);
      Target : constant String := CLI.Argument (2);
      Binding : constant String := CLI.Argument (3);
      N : constant Positive := Positive'Value (CLI.Argument (4));
   begin
      Require (Binding'Length = 64 and then Binding = IO.Get_Line and then N <= 10_000);
      Require ((for all C of Target => C in 'a' .. 'z' | '0' .. '9' | '_' | '-' | '.' | '/')
               and then Ada.Strings.Fixed.Count (Target, "/") = 2
               and then Ada.Strings.Fixed.Count (Target, ".") = 1
               and then Target'Length > 20 and then Target (Target'Last - 3 .. Target'Last) = ".adb");
      Require ((Project = "2" and then Ada.Strings.Fixed.Index (Target, "tests/src/aqs_suite-") = 1)
               or else (Project = "3" and then Ada.Strings.Fixed.Index (Target, "tests/src/improve_") = 1
                        and then Target (Target'Last - 14 .. Target'Last) = "_test_suite.adb"));
      for I in 1 .. N loop
         Check_Unit (Covered, Total);
      end loop;
      Require (IO.End_Of_File and then Covered = Natural'Value (CLI.Argument (5))
               and then Total = Positive'Value (CLI.Argument (6)));
   end;
   IO.Put_Line ("verified executable groups");
exception
   when Constraint_Error | IO.End_Error =>
      CLI.Set_Exit_Status (CLI.Failure);
end QM_Coverage_Groups;
