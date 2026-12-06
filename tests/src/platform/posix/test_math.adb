package body Test_Math is
   --  The C99 oracle deliberately receives IEEE NaNs/infinities in negative arithmetic tests.
   --  Preserve those values instead of replacing the comparison with an Ada validity exception.
   pragma Suppress (Validity_Check);
   --  Linux libm supplies the tested C99 reference. macOS selects these same POSIX declarations;
   --  execution against the macOS C runtime remains part of its native CI, not a local Linux claim.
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
