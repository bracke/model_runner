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
   --  Integer to its 32 bits, as U32'Mod gives them for these small values,
   --  without the branch 'Mod is to the compiler.
   function Wrapped is new Ada.Unchecked_Conversion (Integer, U32);
   pragma Inline_Always (Bits, From_Bits, Wrapped);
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
               Power (I) := Integer (N.Truncation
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
   --  The two loops below compute every candidate and select one per lane
   --  rather than branch, so that they run sixteen lanes at a time: the
   --  selected candidate is the same operations on the same values as the
   --  branch that chose it, and the others are thrown away.
   for I in Lane loop
      declare
         K : constant Integer := Power (I);
         X_I : constant Real := X (I);
         E : constant Real := Error (I);
         C : constant Real := Correction (I);
         Hx : constant Real := Hxs (I);
         Up : constant U32 := Interfaces.Shift_Left (Wrapped (K), 23);
         E2 : constant Real := (X_I * (E - C) - C) - Hx;
         Y_Zero : constant Real := X_I - (X_I * E - Hx);
         Y_Down : constant Real := 0.5 * (X_I - E2) - 0.5;
         Y_One_Below : constant Real := -2.0 * (E2 - (X_I + 0.5));
         Y_One_Above : constant Real := 1.0 + 2.0 * (X_I - E2);
         Y_Far : constant Real := From_Bits (Bits (1.0 - (E2 - X_I)) + Up) - 1.0;
         --  16#3F80_0000# - 16#0100_0000# / 2**K, the bits of 1 - 2**-K for
         --  K in 2 .. 22: formed exactly from that power's own bits, since a
         --  shift by a varying amount is a branch to the compiler.
         T_High : constant Real := From_Bits (Interfaces.Shift_Left (Wrapped (127 - K), 23));
         T_Low : constant Real := 1.0 - T_High;
         Y_Low : constant Real := From_Bits (Bits (T_Low - (E2 - X_I)) + Up);
         Y_High : constant Real := From_Bits (Bits ((X_I - (E2 + T_High)) + 1.0) + Up);
         --  Exactly one case holds; its candidate's bits are kept by an
         --  all-ones mask and every other candidate's dropped by a zero one.
         Below : constant Boolean := Bits (X_I) > 16#BE80_0000#;
         Is_Zero : constant Boolean := K = 0;
         Is_Down : constant Boolean := K = -1;
         Is_One : constant Boolean := K = 1;
         Is_Far : constant Boolean := K <= -2 or else K > 56;
         Is_Low : constant Boolean := not (Is_Zero or Is_Down or Is_One or Is_Far) and then K < 23;
         Is_High : constant Boolean := not (Is_Zero or Is_Down or Is_One or Is_Far) and then K >= 23;
         function Mask (Case_Holds : Boolean) return U32 is (0 - U32 (Boolean'Pos (Case_Holds)));
      begin
         Answer (I) := From_Bits
           ((Bits (Y_Zero) and Mask (Is_Zero))
            or (Bits (Y_Down) and Mask (Is_Down))
            or (Bits (Y_One_Below) and Mask (Is_One and Below))
            or (Bits (Y_One_Above) and Mask (Is_One and not Below))
            or (Bits (Y_Far) and Mask (Is_Far))
            or (Bits (Y_Low) and Mask (Is_Low))
            or (Bits (Y_High) and Mask (Is_High)));
      end;
   end loop;
   for I in Lane loop
      declare
         Raw : constant Real := Values (I);
         H : constant U32 := Bits (Raw) and 16#7FFF_FFFF#;
         T : constant Real := Answer (I);
         Near : constant Real := (if H >= 16#3F80_0000# then 1.0 - 2.0 / (T + 2.0) else -T / (T + 2.0));
         Signed : constant Real := (if (Bits (Raw) and 16#8000_0000#) /= 0 then -Near else Near);
         Tiny : constant Real := Raw * (1.0 + Raw);
         Saturated : constant Real := (if Raw < 0.0 then -1.0 else 1.0);
      begin
         Values (I) :=
           (if H = 0 then Raw
            elsif H < 16#2400_0000# then Tiny
            elsif H >= 16#41B0_0000# then Saturated
            else Signed);
      end;
   end loop;
end Reference_Tanh_Sixteen;
