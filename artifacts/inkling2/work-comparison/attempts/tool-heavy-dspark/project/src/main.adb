with Ada.Text_IO;
with Calc;
procedure Main is
begin
   Ada.Text_IO.Put_Line (Integer'Image (Calc.Times (6, 7)));
end Main;

