package body Test_Math is
   --  The C99 oracle deliberately receives IEEE NaNs/infinities in negative arithmetic tests.
   pragma Suppress (Validity_Check);
   --  Windows uses GNAT's MinGW C runtime and its C99 float entry points with these names.
   function Host_Exp (Value : Real) return Real
     with Import, Convention => C, External_Name => "expf";
   function Host_Tanh (Value : Real) return Real
     with Import, Convention => C, External_Name => "tanhf";
   function Host_FMA (X, Y, Z : Real) return Real
     with Import, Convention => C, External_Name => "fmaf";
   function Exp (Value : Real) return Real is (Host_Exp (Value));
   function Tanh (Value : Real) return Real is (Host_Tanh (Value));
   function FMA (X, Y, Z : Real) return Real is (Host_FMA (X, Y, Z));
end Test_Math;
