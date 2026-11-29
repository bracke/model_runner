with Calc;
procedure Test_Add is
begin
   if Calc.Add (Integer'Last, 1) /= Integer'Last
     or else Calc.Add (Integer'First, -1) /= Integer'First
     or else Calc.Add (Integer'Last - 1, 5) /= Integer'Last
     or else Calc.Add (5, Integer'Last - 1) /= Integer'Last
     or else Calc.Add (Integer'First + 1, -5) /= Integer'First
     or else Calc.Add (Integer'Last, Integer'First) /= -1
     or else Calc.Add (2, 3) /= 5
   then
      raise Program_Error with "Add does not hold to Integer's limits";
   end if;
end Test_Add;

