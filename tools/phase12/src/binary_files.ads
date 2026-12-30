with Driver_Support; use Driver_Support;
package Binary_Files is
   function File_Hash (Name : String) return String;
   function Load (Name : String) return Text;
   procedure Save (Name : String; Data : Text);
   procedure Save (Name, Data : String);
   function Little (N : Long_Long_Integer; Width : Positive := 4) return String;
   function Get (Data : Text; Offset : Natural; Width : Positive := 4) return Long_Long_Integer;
   function Slice (Data : Text; Offset, Size : Natural) return String;
   function Byte (N : Natural) return Character is (Character'Val (N));
   function Hex (N : Natural; Width : Positive; Base : Positive := 16) return String;
   function Unhex (S : String) return String;
   procedure Seed (N : Natural);
   function Random (Limit : Positive) return Natural;
   function Random_Bytes (Count : Natural; Limit : Positive := 256; First : Natural := 0) return Text;
end Binary_Files;
