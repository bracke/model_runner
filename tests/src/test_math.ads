with Interfaces;

--  Host C99 single-precision reference, selected in the test project's per-host directory.
generic
   type Real is new Interfaces.IEEE_Float_32;
package Test_Math is
   --  @param Value Single-precision argument.
   --  @return Host single-precision exponential.
   function Exp (Value : Real) return Real;
   --  @param Value Single-precision argument.
   --  @return Host single-precision hyperbolic tangent, including IEEE special values.
   function Tanh (Value : Real) return Real;
   --  @param X First multiplicand.
   --  @param Y Second multiplicand.
   --  @param Z Addend.
   --  @return Single-rounded host reference product plus addend.
   function FMA (X, Y, Z : Real) return Real;
end Test_Math;
