with GNAT.SHA256;
with Ada.Streams.Stream_IO;
with Ada.Unchecked_Conversion;
package body Binary_Files is
   use Ada.Streams;
   package IO renames Ada.Streams.Stream_IO;
   Block_Size : constant := 16_384;
   subtype Block is Stream_Element_Array (1 .. Block_Size);
   subtype Buffer is String (1 .. Block_Size);
   function To_String is new Ada.Unchecked_Conversion (Block, Buffer);
   function To_Block is new Ada.Unchecked_Conversion (Buffer, Block);

   function File_Hash (Name : String) return String is
      File : IO.File_Type;
      Data : Block;
      Last : Stream_Element_Offset;
      Context : GNAT.SHA256.Context;
   begin
      IO.Open (File, IO.In_File, Name);
      while not IO.End_Of_File (File) loop
         IO.Read (File, Data, Last);
         GNAT.SHA256.Update (Context, Data (1 .. Last));
      end loop;
      IO.Close (File);
      return GNAT.SHA256.Digest (Context);
   end File_Hash;

   function Load (Name : String) return Text is
      File : IO.File_Type;
      Data : Block;
      Last : Stream_Element_Offset;
   begin
      IO.Open (File, IO.In_File, Name);
      return Result : Text do
         while not IO.End_Of_File (File) loop
            IO.Read (File, Data, Last);
            US.Append (Result, To_String (Data) (1 .. Integer (Last)));
         end loop;
         IO.Close (File);
      end return;
   end Load;

   procedure Save (Name : String; Data : Text) is
      File : IO.File_Type;
      Chunk : Buffer := [others => ASCII.NUL];
      Start : Positive := 1;
   begin
      IO.Create (File, IO.Out_File, Name);
      while Start <= US.Length (Data) loop
         declare
            Count : constant Positive := Integer'Min (Block_Size, US.Length (Data) - Start + 1);
         begin
            Chunk (1 .. Count) := US.Slice (Data, Start, Start + Count - 1);
            IO.Write (File, To_Block (Chunk) (1 .. Stream_Element_Offset (Count)));
            Start := Start + Count;
         end;
      end loop;
      IO.Close (File);
   end Save;

   procedure Save (Name, Data : String) is
   begin
      Save (Name, U (Data));
   end Save;

   function Little (N : Long_Long_Integer; Width : Positive := 4) return String is
      Value : Long_Long_Integer := N;
   begin
      return Result : String (1 .. Width) do
         for C of Result loop
            C := Byte (Natural (Value mod 256));
            Value := Value / 256;
         end loop;
         Require (Value = 0, "integer exceeds field width");
      end return;
   end Little;

   function Get (Data : Text; Offset : Natural; Width : Positive := 4) return Long_Long_Integer is
      Value : Long_Long_Integer := 0;
   begin
      for I in reverse 1 .. Width loop
         Value := 256 * Value + Character'Pos (US.Element (Data, Offset + I));
      end loop;
      return Value;
   end Get;

   function Slice (Data : Text; Offset, Size : Natural) return String is
     (US.Slice (Data, Offset + 1, Offset + Size));

   function Hex (N : Natural; Width : Positive; Base : Positive := 16) return String is
      Alphabet : constant String := "0123456789abcdef";
      Value : Natural := N;
   begin
      return Result : String (1 .. Width) do
         for C of reverse Result loop
            C := Alphabet (1 + Value mod Base);
            Value := Value / Base;
         end loop;
      end return;
   end Hex;

   function Unhex (S : String) return String is
   begin
      return Result : String (1 .. S'Length / 2) do
         for I in Result'Range loop
            Result (I) := Byte (Natural'Value ("16#" & S (S'First + 2 * I - 2 .. S'First + 2 * I - 1) & "#"));
         end loop;
      end return;
   end Unhex;

   --  Match the existing drand48 fixture sequence, including its initial low word.
   type State is mod 2 ** 48;
   Current : State := 0;
   procedure Seed (N : Natural) is
   begin
      Current := State (N) * 65_536 + 16#330E#;
   end Seed;

   function Random (Limit : Positive) return Natural is
   begin
      Current := Current * 16#5DEECE66D# + 11;
      return Natural (Long_Float'Truncation (Long_Float (Current) * Long_Float (Limit) / 2.0 ** 48));
   end Random;

   function Random_Bytes (Count : Natural; Limit : Positive := 256; First : Natural := 0) return Text is
   begin
      return Result : Text do
         for I in 1 .. Count loop
            US.Append (Result, Byte (First + Random (Limit)));
         end loop;
      end return;
   end Random_Bytes;
end Binary_Files;
