with Ada.Text_IO;
with Ada_Quality_Summary.Rules; use Ada_Quality_Summary.Rules;
with Ada_Quality_Summary.Rules.Counting; use Ada_Quality_Summary.Rules.Counting;
with AUnit.Assertions;

procedure Check is
   Totals : Indicator_Totals;
begin
   for State in Result_State loop
      Tally (Totals, State);
      AUnit.Assertions.Assert (Sum (Totals) = Result_State'Pos (State) + 1, "incorrect tally");
   end loop;
   AUnit.Assertions.Assert (Applicable (Totals) = 3, "applicable count");
   AUnit.Assertions.Assert (Classify (Totals) = Incomplete, "unknown must take precedence");
   Ada.Text_IO.Put_Line (Classify (Totals)'Image & Sum (Totals)'Image);
end Check;
