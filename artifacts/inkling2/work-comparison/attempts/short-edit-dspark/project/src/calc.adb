package body Calc is

   function Add (A, B : Integer) return Integer is
   begin
      if B > 0 and then A > Integer'Last - B then
         return Integer'Last;
      elsif B < 0 and then A < Integer'First - B then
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

