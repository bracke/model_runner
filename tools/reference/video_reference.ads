with Ada.Finalization;
with Ada.Strings.Unbounded;
with Ada.Containers.Vectors;

package Video_Reference is
   type Input is limited private;
   function Empty return Input;
   function Open (Path : String; From_File : Boolean) return Input;
   function Count (Source : Input) return Positive;
   function Frame (Source : Input; Index : Natural) return String;
   function Fit (Width, Height, Side, Frames : Positive) return Positive;
   package Tokens is new Ada.Containers.Vectors (Natural, Natural);
   function Prompt (Source : Input; Rows : Positive) return Tokens.Vector;
private
   use Ada.Strings.Unbounded;
   package Names is new Ada.Containers.Vectors (Natural, Unbounded_String);
   type Input is new Ada.Finalization.Limited_Controlled with record
      Scratch : Unbounded_String;
      Paths : Names.Vector;
      Indices : Tokens.Vector;
      Rate : Long_Float := 2.0;
   end record;
   overriding procedure Finalize (Source : in out Input);
end Video_Reference;
