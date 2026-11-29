package body Calc is

   function Add (A, B : Integer) return Integer is
   begin
      if A > 0 and then B > Integer'Last - A then
         return Integer'Last;
      elsif A < 0 and then B < Integer'First - A then
         return Integer'First;
      end if;
      return A + B;
   end Add;

   function Times (A, B : Integer) return Integer is
      Result : Integer := 0;
   begin
      for I in 1 .. B loop
         Result := Add (Result, A);
      end loop;
      return Result;
   end Times;

end Calc;

