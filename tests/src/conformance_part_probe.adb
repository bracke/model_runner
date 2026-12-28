with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with Tiny_Model;
with Ada.Command_Line;
with Ada.Text_IO;
with Conformance;
with Conformance.Parts;

--  A subprocess fixture: --arith int8 deliberately fails after printing a complete, clean-looking report.
procedure Conformance_Part_Probe is
   Item : Conformance.Report :=
     (Ran => True, Sequences => 1, Compared => 1, Wanted => 1, Requested => 1,
      Formats => 1, Architectures => 1, Shapes => 1,
      Built => 0.003372500, Decoded => 0.003178200, Computed => 0.025065000,
      Learned => 0.000000001, Evaluated => 0.012345678, others => <>);
   Short : constant Boolean := (for some J in 1 .. Ada.Command_Line.Argument_Count =>
                                  Ada.Command_Line.Argument (J) = "--short");
   Given : constant String := Ada.Command_Line.Argument (3);
   Slash : constant Positive := Ada.Strings.Fixed.Index (Given, "/");
   Part : constant Positive := Positive'Value (Given (1 .. Slash - 1));
   Parts : constant Positive := Positive'Value (Given (Slash + 1 .. Given'Last));
   Mode : constant String := Ada.Environment_Variables.Value ("MR_TEST_DEVICE_REPORT", "");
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
   if Mode /= "" and then Short and then (Mode /= "partial" or else Part /= 1) then
      for Arch in 1 .. Conformance.Architecture_Count loop
         if Arch mod Parts + 1 = Part then
            declare
               Line : constant String := "device-v1 " & Conformance.Case_Name (Arch, Tiny_Model.F32) & "/TILED";
            begin
               if Mode /= "missing" then
                  Ada.Text_IO.Put_Line (Line);
               end if;
               if Mode = "duplicate" then
                  Ada.Text_IO.Put_Line (Line);
               end if;
            end;
            Item.On_Device := Item.On_Device + 23;
         end if;
         if Conformance.Holds_Mixture (Arch)
           and then (Arch + Tiny_Model.Weight_Format'Pos (Tiny_Model.Weight_Format'Last) + 1) mod Parts + 1 = Part
         then
            Ada.Text_IO.Put_Line ("device-v1 " & Conformance.Case_Name (Arch, Tiny_Model.F32) & "/MIXED");
            Item.On_Device := Item.On_Device + 7;
         end if;
      end loop;
      if Mode = "wrong-count" then
         Item.On_Device := Item.On_Device + 1;
      end if;
      Item.Sequences := 1 + Item.On_Device;
      Item.Wanted := Item.Sequences;
      Item.Requested := Item.Sequences;
   end if;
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
