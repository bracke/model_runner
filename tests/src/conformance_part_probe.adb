with Ada.Strings.Fixed;
with Tiny_Model;
with Ada.Command_Line;
with Ada.Text_IO;
with Conformance;
with Conformance.Parts;

--  A subprocess fixture: --arith int8 deliberately fails after printing a complete, clean-looking report.
procedure Conformance_Part_Probe is
   Item : constant Conformance.Report :=
     (Ran => True, Sequences => 1, Compared => 1, Wanted => 1, Requested => 1,
      Formats => 1, Architectures => 1, Shapes => 1, others => <>);
   Short : constant Boolean := (for some J in 1 .. Ada.Command_Line.Argument_Count =>
                                  Ada.Command_Line.Argument (J) = "--short");
   Given : constant String := Ada.Command_Line.Argument (3);
   Slash : constant Positive := Ada.Strings.Fixed.Index (Given, "/");
   Part : constant Positive := Positive'Value (Given (1 .. Slash - 1));
   Parts : constant Positive := Positive'Value (Given (Slash + 1 .. Given'Last));
begin
   for Arch in 1 .. Conformance.Architecture_Count loop
      for Format in Tiny_Model.Weight_Format loop
         if Conformance.Crosses (Format, Short)
           and then (Arch - 1 + Tiny_Model.Weight_Format'Pos (Format)) mod Parts + 1 = Part
         then
            Ada.Text_IO.Put_Line ("host-v1 " & Conformance.Case_Name (Arch, Format));
         end if;
      end loop;
   end loop;
   Ada.Text_IO.Put_Line (Conformance.Parts.Line_Of (Item));
   if not Short then
      Ada.Text_IO.Put_Line (Conformance.Parts.Line_Of (Item));
   end if;
   for Index in 1 .. Ada.Command_Line.Argument_Count - 1 loop
      if Ada.Command_Line.Argument (Index) = "--arith"
        and then Ada.Command_Line.Argument (Index + 1) = "int8"
      then
         Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
      end if;
   end loop;
end Conformance_Part_Probe;
