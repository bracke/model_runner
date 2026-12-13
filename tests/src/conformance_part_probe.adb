with Ada.Command_Line;
with Ada.Text_IO;
with Conformance;
with Conformance.Parts;

--  A subprocess fixture: --arith int8 deliberately fails after printing a complete, clean-looking report.
procedure Conformance_Part_Probe is
   Item : constant Conformance.Report :=
     (Ran => True, Sequences => 1, Compared => 1, Wanted => 1, Requested => 1,
      Formats => 1, Architectures => 1, Shapes => 1, others => <>);
begin
   Ada.Text_IO.Put_Line (Conformance.Parts.Line_Of (Item));
   for Index in 1 .. Ada.Command_Line.Argument_Count - 1 loop
      if Ada.Command_Line.Argument (Index) = "--arith"
        and then Ada.Command_Line.Argument (Index + 1) = "int8"
      then
         Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
      end if;
   end loop;
end Conformance_Part_Probe;
