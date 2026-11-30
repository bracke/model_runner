--  Binary32 tanh/expm1 arithmetic adapted from the existing native Vulkan
--  reference_activation.comp implementation, itself adapted from SunPro fdlibm:
--  Copyright (C) 1993 by Sun Microsystems, Inc. All rights reserved.
--  Developed at SunPro, a Sun Microsystems, Inc. business.
--  Permission to use, copy, modify, and distribute this software is freely
--  granted, provided that this notice is preserved.
separate (Model_Runner.Kernels)
procedure Reference_Tanh_Sixteen (Values : in out Sixteen_Reals) is
   use type Interfaces.Unsigned_32;
   subtype U32 is Interfaces.Unsigned_32;
   function Bits is new Ada.Unchecked_Conversion (Real, U32);
   function From_Bits is new Ada.Unchecked_Conversion (U32, Real);
   pragma Inline_Always (Bits, From_Bits);
   subtype Lane is Natural range 0 .. 15;
   subtype Float_Block is Sixteen_Reals;
   type Integer_Block is array (Lane) of Integer;
   X, Correction, Hfx, Hxs, R1, Error, Answer : Float_Block;
   Power : Integer_Block;
   pragma Suppress (All_Checks);
begin
   --  Tanh only needs expm1 on [-2,44]. Saturated/tiny lanes use a
   --  harmless zero here and recover their exact scalar result below.
   for I in Lane loop
      declare
         A : constant Real := abs Values (I);
         H : constant U32 := Bits (A);
         V : constant Real := (if H < 16#2400_0000# or else H >= 16#41B0_0000# then 0.0
                              elsif A >= 1.0 then 2.0 * A else -2.0 * A);
         Negative : constant Boolean := V < 0.0;
         Hi, Lo : Real;
      begin
         if (Bits (V) and 16#7FFF_FFFF#) > 16#3EB1_7218# then
            if (Bits (V) and 16#7FFF_FFFF#) < 16#3F85_1592# then
               Power (I) := (if Negative then -1 else 1);
               Hi := (if Negative then V + 0.69313812256 else V - 0.69313812256);
               Lo := (if Negative then -9.0580006145E-6 else 9.0580006145E-6);
            else
               Power (I) := Integer (Real'Truncation
                 (1.4426950216 * V + (if Negative then -0.5 else 0.5)));
               Hi := V - Real (Power (I)) * 0.69313812256;
               Lo := Real (Power (I)) * 9.0580006145E-6;
            end if;
            X (I) := Hi - Lo; Correction (I) := (Hi - X (I)) - Lo;
         else
            Power (I) := 0; X (I) := V; Correction (I) := 0.0;
         end if;
      end;
   end loop;
   for I in Lane loop
      Hfx (I) := 0.5 * X (I); Hxs (I) := X (I) * Hfx (I);
      R1 (I) := 1.0 + Hxs (I) * (-0.033333335072 + Hxs (I) * (0.0015873016091
        + Hxs (I) * (-0.000079365076090 + Hxs (I) * (0.0000040082177293
        + Hxs (I) * (-0.00000020109921195)))));
   end loop;
   for I in Lane loop
      declare
         T : constant Real := 3.0 - R1 (I) * Hfx (I);
      begin
         Error (I) := Hxs (I) * ((R1 (I) - T) / (6.0 - X (I) * T));
      end;
   end loop;
   for I in Lane loop
      declare
         K : constant Integer := Power (I);
         E : Real := Error (I);
         Y, T : Real;
      begin
         if K = 0 then
            Y := X (I) - (X (I) * E - Hxs (I));
         else
            E := X (I) * (E - Correction (I)) - Correction (I); E := E - Hxs (I);
            if K = -1 then Y := 0.5 * (X (I) - E) - 0.5;
            elsif K = 1 then
               Y := (if X (I) < -0.25 then -2.0 * (E - (X (I) + 0.5)) else 1.0 + 2.0 * (X (I) - E));
            elsif K <= -2 or else K > 56 then
               Y := 1.0 - (E - X (I));
               Y := From_Bits (Bits (Y) + Interfaces.Shift_Left (U32'Mod (K), 23)); Y := Y - 1.0;
            else
               if K < 23 then
                  T := From_Bits (16#3F80_0000# - Interfaces.Shift_Right (16#0100_0000#, K));
                  Y := T - (E - X (I));
               else
                  T := From_Bits (Interfaces.Shift_Left (U32 (127 - K), 23));
                  Y := X (I) - (E + T); Y := Y + 1.0;
               end if;
               Y := From_Bits (Bits (Y) + Interfaces.Shift_Left (U32'Mod (K), 23));
            end if;
         end if;
         Answer (I) := Y;
      end;
   end loop;
   for I in Lane loop
      declare
         Raw : constant Real := Values (I);
         H : constant U32 := Bits (Raw) and 16#7FFF_FFFF#;
         T : constant Real := Answer (I);
         Z : Real;
      begin
         if H = 0 then Z := Raw;
         elsif H < 16#2400_0000# then Z := Raw * (1.0 + Raw);
         elsif H >= 16#41B0_0000# then Z := (if Raw < 0.0 then -1.0 else 1.0);
         else
            Z := (if H >= 16#3F80_0000# then 1.0 - 2.0 / (T + 2.0) else -T / (T + 2.0));
            if (Bits (Raw) and 16#8000_0000#) /= 0 then Z := -Z; end if;
         end if;
         Values (I) := Z;
      end;
   end loop;
end Reference_Tanh_Sixteen;
