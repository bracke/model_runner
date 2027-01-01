with Ada.Command_Line;
with Ada.Exceptions;
with Ada.Real_Time; use Ada.Real_Time;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada.Text_IO;
with Ada_Quality.Dependency_Inventory;

procedure Inspect_Dependencies is
   package CLI renames Ada.Command_Line;
   package AQ renames Ada_Quality.Dependency_Inventory;
   use type AQ.Batch;
   Items, First : AQ.Batch (1 .. CLI.Argument_Count);
   Start : Time;
begin
   if CLI.Argument_Count = 0 then raise Program_Error with "missing project roots"; end if;
   for Index in 1 .. CLI.Argument_Count loop
      Items (Index).Root := To_Unbounded_String (CLI.Argument (Index));
      Items (Index).Context := AQ.Production;
   end loop;
   Start := Clock;
   AQ.Inspect_All (Items);
   First := Items;
   AQ.Inspect_All (Items);
   if Items /= First then raise Program_Error with "portfolio changed"; end if;
   Ada.Text_IO.Put_Line ("Inventory capture seconds" & To_Duration (Clock - Start)'Image);
   for Item of Items loop
      Ada.Text_IO.Put_Line (To_String (Item.Root) & " dependencies" & Item.Dependencies.Length'Image);
   end loop;
exception
   when E : AQ.Unavailable =>
      CLI.Set_Exit_Status (CLI.Failure);
      Ada.Text_IO.Put_Line ("Inventory rejected " & Ada.Exceptions.Exception_Message (E));
end Inspect_Dependencies;
