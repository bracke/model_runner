with Ada.Containers.Indefinite_Vectors;
with Ada.Directories;
with Ada.Strings.Unbounded;

package Driver_Support is
   package Strings is new Ada.Containers.Indefinite_Vectors (Positive, String);
   package D renames Ada.Directories;
   package US renames Ada.Strings.Unbounded;
   subtype Text is US.Unbounded_String;
   function U (S : String) return Text renames US.To_Unbounded_String;
   function Str (S : Text) return String renames US.To_String;
   type Args is array (Positive range <>) of Text;
   function Words (Value : String) return Args;
   function Arg (N : Positive; Fallback : String := "") return String;
   function Img (N : Integer) return String;
   function Decimal (Value : Long_Float; Places : Positive := 3) return String;
   function Split (Value : String; Separator : Character := ' ') return Strings.Vector;
   function Join (Items : Strings.Vector; Last : Positive; Separator : Character := ',') return String;
   function Fields (Line : String) return Strings.Vector;
   function Ends (S, Tail : String) return Boolean;
   function Names (Dir, Pattern : String) return Strings.Vector;
   procedure Lines (Name : String; Handle : access procedure (Line : String); Header : Boolean := False);
   procedure Require (Condition : Boolean; Message : String);
   function Temp return String;
   function Locate (Name : String) return String;
   function Status (Name : String; Params : Args; Output : String := ""; Merge : Boolean := False) return Integer;
   procedure Run (Name : String; Params : Args; Output : String := ""; Merge : Boolean := False);
   function Capture (Name : String; Params : Args; Merge : Boolean := False) return String;
end Driver_Support;
