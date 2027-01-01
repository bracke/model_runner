--  Binary32 tanh/expm1 arithmetic adapted from SunPro fdlibm, as
--  Reference_Tanh_Sixteen's is:
--  Copyright (C) 1993 by Sun Microsystems, Inc. All rights reserved.
--  Developed at SunPro, a Sun Microsystems, Inc. business.
--  Permission to use, copy, modify, and distribute this software is freely
--  granted, provided that this notice is preserved.
separate (Model_Runner.Kernels)
function Reference_Tanh_One (Value : Real) return Real is
   use type Interfaces.Unsigned_32;
   subtype U32 is Interfaces.Unsigned_32;
   function Bits is new Ada.Unchecked_Conversion (Real, U32);
   function From_Bits is new Ada.Unchecked_Conversion (U32, Real);
   pragma Suppress (All_Checks);

   --  Value times two to the Power, by its exponent's bits.
   function Scaled (Value : Real; Power : Integer) return Real
   is (From_Bits (Bits (Value) + Interfaces.Shift_Left (U32'Mod (Power), 23)));

   --  e to the V, less one, for the V tanh asks: -2 to 44.
   function Less_One (V : Real) return Real is
      Size : constant U32 := Bits (V) and 16#7FFF_FFFF#;
      Negative : constant Boolean := V < 0.0;
      Power : Integer := 0;
      X : Real := V;
      Correction : Real := 0.0;
      Hi, Lo, Half, Square, R1, T, Error, E2 : Real;
   begin
      if Size > 16#3EB1_7218# then
         if Size < 16#3F85_1592# then
            Power := (if Negative then -1 else 1);
            Hi := (if Negative then V + 0.69313812256 else V - 0.69313812256);
            Lo := (if Negative then -9.0580006145E-6 else 9.0580006145E-6);
         else
            Power := Integer (N.Truncation (1.4426950216 * V + (if Negative then -0.5 else 0.5)));
            Hi := V - Real (Power) * 0.69313812256;
            Lo := Real (Power) * 9.0580006145E-6;
         end if;
         X := Hi - Lo;
         Correction := (Hi - X) - Lo;
      end if;
      Half := 0.5 * X;
      Square := X * Half;
      R1 := 1.0 + Square * (-0.033333335072 + Square * (0.0015873016091
        + Square * (-0.000079365076090 + Square * (0.0000040082177293
        + Square * (-0.00000020109921195)))));
      T := 3.0 - R1 * Half;
      Error := Square * ((R1 - T) / (6.0 - X * T));
      if Power = 0 then
         return X - (X * Error - Square);
      end if;
      E2 := (X * (Error - Correction) - Correction) - Square;
      if Power = -1 then
         return 0.5 * (X - E2) - 0.5;
      elsif Power = 1 then
         return (if X < -0.25 then -2.0 * (E2 - (X + 0.5)) else 1.0 + 2.0 * (X - E2));
      elsif Power <= -2 or else Power > 56 then
         return Scaled (1.0 - (E2 - X), Power) - 1.0;
      end if;
      declare
         Rest : constant Real := Scaled (1.0, -Power);
      begin
         return (if Power < 23 then Scaled ((1.0 - Rest) - (E2 - X), Power)
                 else Scaled ((X - (E2 + Rest)) + 1.0, Power));
      end;
   end Less_One;

   Size : constant U32 := Bits (Value) and 16#7FFF_FFFF#;
   T, Near : Real;
begin
   if Size = 0 or else Size > 16#7F80_0000# then
      return Value;
   elsif Size < 16#2400_0000# then
      return Value * (1.0 + Value);
   elsif Size >= 16#41B0_0000# then
      return (if Value < 0.0 then -1.0 else 1.0);
   end if;
   if Size >= 16#3F80_0000# then
      T := Less_One (2.0 * abs Value);
      Near := 1.0 - 2.0 / (T + 2.0);
   else
      T := Less_One (-2.0 * abs Value);
      Near := -T / (T + 2.0);
   end if;
   return (if Value < 0.0 then -Near else Near);
end Reference_Tanh_One;
