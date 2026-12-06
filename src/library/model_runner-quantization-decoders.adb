with System;
with System.Machine_Code;
with Interfaces;
with Model_Runner.Quantization.Grid_Tables;

package body Model_Runner.Quantization.Decoders is

   use type Interfaces.Unsigned_8;
   use type Interfaces.Unsigned_16;
   use type Interfaces.Unsigned_32;
   use type Interfaces.Unsigned_64;
   use type Model_Runner.Bytes.Byte_Count;
   use type Model_Runner.GGUF.Tensor_Type;
   use type Model_Runner.Numerics.Real;

   package B renames Model_Runner.Bytes;
   package G renames Model_Runner.GGUF;
   package N renames Model_Runner.Numerics;

   --  Elements per k-quant super-block.
   Super : constant := 256;

   --  The sixteen levels a non-linear four-bit quant may take.
   --
   --  Unlike every other format here, a nibble is not a number: it is an
   --  index into this table, and the table is part of the format rather than
   --  of any file. The spacing is fine near zero and coarse away from it,
   --  which is what "non-linear" means and why four bits go further here
   --  than they do in Q4_0. Indexing it is the gather that decides which of
   --  the two compilations of this unit is faster for these two formats.
   Levels : constant array (0 .. 15) of Integer :=
     [-127, -104, -83, -65, -49, -35, -22, -10,
         1,   13,  25,  38,  53,  69,  89, 113];

   --  The same levels as bytes, for a byte shuffle to look up.
   use type Interfaces.Integer_8;
   type Level_Bytes is array (0 .. 15) of Interfaces.Integer_8 with Alignment => 16;
   IQ4_Bytes : aliased constant Level_Bytes :=
     [-127, -104, -83, -65, -49, -35, -22, -10, 1, 13, 25, 38, 53, 69, 89, 113];

   use Model_Runner.Quantization.Grid_Tables;

   --  MXFP4's own sixteen, which are the E2M1 floating-point values at twice
   --  their size: 0, 0.5, 1, 1.5, 2, 3, 4, 6 and the same again negated.
   --  Doubling them keeps the table whole, and the scale below carries the
   --  halving -- which is why the exponent is read as two to the e less a
   --  hundred and twenty-eight rather than a hundred and twenty-seven.
   Fours : constant array (0 .. 15) of Integer :=
     [0, 1, 2, 3, 4, 6, 8, 12, 0, -1, -2, -3, -4, -6, -8, -12];

   --  Read one byte of a block. The caller has already checked that the whole
   --  block lies inside Data.
   function Raw
     (Data   : B.Byte_Array;
      Offset : B.Byte_Count) return Interfaces.Unsigned_8
   is (Interfaces.Unsigned_8 (Data (Data'First + Offset)));

   --  Read a signed byte of a block.
   --  One read, not three: deciding the sign used to re-read the byte.
   function Signed
     (Data   : B.Byte_Array;
      Offset : B.Byte_Count) return Integer
   is
      Value : constant Interfaces.Unsigned_8 := Raw (Data, Offset);
   begin
      return (if Value < 128 then Integer (Value) else Integer (Value) - 256);
   end Signed;

   --  Read a half-precision scale.
   function Scale
     (Data   : B.Byte_Array;
      Offset : B.Byte_Count) return Real
   is
      --  Raw decoding preserves non-finite scale encodings for the caller's classification.
      pragma Suppress (Validity_Check);
   begin
      return N.To_Real
        (N.Half
           (Interfaces.Unsigned_16 (Raw (Data, Offset))
            or Interfaces.Shift_Left
                 (Interfaces.Unsigned_16 (Raw (Data, Offset + 1)), 8)));
   end Scale;

   --  Read a little-endian sixteen- or thirty-two-bit word, as the IQ blocks
   --  carry their grid-index and sign words.
   function Read_16
     (Data   : B.Byte_Array;
      Offset : B.Byte_Count) return Interfaces.Unsigned_16
   is (Interfaces.Unsigned_16 (Raw (Data, Offset))
       or Interfaces.Shift_Left
            (Interfaces.Unsigned_16 (Raw (Data, Offset + 1)), 8));

   function Read_32
     (Data   : B.Byte_Array;
      Offset : B.Byte_Count) return Interfaces.Unsigned_32
   is (Interfaces.Unsigned_32 (Raw (Data, Offset))
       or Interfaces.Shift_Left
            (Interfaces.Unsigned_32 (Raw (Data, Offset + 1)), 8)
       or Interfaces.Shift_Left
            (Interfaces.Unsigned_32 (Raw (Data, Offset + 2)), 16)
       or Interfaces.Shift_Left
            (Interfaces.Unsigned_32 (Raw (Data, Offset + 3)), 24));

   --  Unpack the six-bit scale and minimum of one k-quant sub-block.
   --
   --  The twelve scale bytes hold eight scale/minimum pairs: the first four
   --  pairs use six bits of one byte each, and the last four are split across
   --  the high bits of the earlier bytes. This is the layout every k-quant
   --  format shares.
   procedure Sub_Block_Scale
     (Data    : B.Byte_Array;
      Base    : B.Byte_Count;
      Index   : Natural;
      Factor  : out Interfaces.Unsigned_8;
      Minimum : out Interfaces.Unsigned_8)
   is
      function Byte_At (Position : Natural) return Interfaces.Unsigned_8
      is (Raw (Data, Base + B.Byte_Count (Position)));
   begin
      if Index < 4 then
         Factor := Byte_At (Index) and 63;
         Minimum := Byte_At (Index + 4) and 63;
      else
         Factor :=
           (Byte_At (Index + 4) and 16#0F#)
           or Interfaces.Shift_Left
                (Interfaces.Shift_Right (Byte_At (Index - 4), 6), 4);
         Minimum :=
           Interfaces.Shift_Right (Byte_At (Index + 4), 4)
           or Interfaces.Shift_Left
                (Interfaces.Shift_Right (Byte_At (Index), 6), 4);
      end if;
   end Sub_Block_Scale;
   --  span decoder below uses it directly for the formats whose blocks are
   --  wide enough that a per-block call costs nothing measurable, and repeats
   --  its inner loop for the narrow ones.
   procedure Decode_One
     (Format : G.Tensor_Type;
      Data   : B.Byte_Array;
      Offset : B.Byte_Count;
      Target : out Real_Array;
      Ok     : out Boolean)
   is
      --  This decoder preserves IEEE special values; model admission validates their applicability.
      pragma Suppress (Validity_Check);
      Width : constant B.Byte_Count := B.Byte_Count (G.Block_Bytes (Format));
   begin
      Ok := False;

      if not Is_Decodable (Format)
        or else not B.Has_Room (Data, Offset, Width)
      then
         --  Only the failure path leaves the buffer undefined, so only it has
         --  to define one. Every format branch below writes each of the
         --  elements its layout declares, and callers read no further: the
         --  buffer is sized for the widest format, not for this one.
         --
         --  Zeroing it unconditionally cost far more than the decode. A Q8_0
         --  block is 32 elements in a 256-element buffer, so eight of every
         --  nine bytes written were discarded, and at roughly a billion
         --  multiply-accumulates per token that came to tens of gigabytes of
         --  wasted stores for each token produced.
         Target := [others => 0.0];
         return;
      end if;

      --  Only the k-quant formats reach here: Decode_Blocks unpacks the
      --  others inline and delegates the rest to this. A second copy of the
      --  simple layouts lived here and nothing called it, so nothing tested
      --  it either.
      case Format is
         when G.Type_Q4_1 =>
            --  As Q4_0, with a minimum of its own instead of a fixed bias of
            --  eight: the block carries two half-precision numbers, and a
            --  nibble is scaled and then lifted rather than centred.
            declare
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               D      : constant Real := Scale (Data, Offset);
               Lowest : constant Real := Scale (Data, Offset + 2);
               Base   : constant B.Byte_Index := Data'First + Offset + 4;
            begin
               for J in 0 .. 15 loop
                  declare
                     Packed : constant Interfaces.Unsigned_8 :=
                       Data (Base + B.Byte_Count (J));
                  begin
                     Target (Target'First + Element_Count (J)) :=
                       D * Real (Integer (Packed and 16#0F#)) + Lowest;
                     Target (Target'First + Element_Count (J) + 16) :=
                       D * Real (Integer (Interfaces.Shift_Right (Packed, 4)))
                       + Lowest;
                  end;
               end loop;
               Ok := True;
            end;

         when G.Type_IQ4_NL =>
            --  Thirty-two elements, a half-precision scale, then sixteen
            --  bytes of nibbles laid out as Q4_0 lays them: the low nibble
            --  of byte j is element j and the high nibble is element j + 16.
            --  What differs is what a nibble means -- an index into the
            --  level table rather than a number to centre on eight.
            declare
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               D    : constant Real := Scale (Data, Offset);
               Base : constant B.Byte_Index := Data'First + Offset + 2;
            begin
               for J in 0 .. 15 loop
                  declare
                     Packed : constant Interfaces.Unsigned_8 :=
                       Data (Base + B.Byte_Count (J));
                  begin
                     Target (Target'First + Element_Count (J)) :=
                       D * Real (Levels (Integer (Packed and 16#0F#)));
                     Target (Target'First + Element_Count (J) + 16) :=
                       D * Real
                             (Levels
                                (Integer
                                   (Interfaces.Shift_Right (Packed, 4))));
                  end;
               end loop;
               Ok := True;
            end;

         when G.Type_MXFP4 =>
            --  Thirty-two elements in seventeen bytes: one exponent byte,
            --  then sixteen of nibbles laid out as Q4_0 lays them -- the low
            --  nibble of byte j is element j and the high nibble is element
            --  j plus sixteen.
            --
            --  The scale is a power of two rather than a half. The byte is
            --  an E8M0 exponent, so the multiplier is two to the byte less a
            --  hundred and twenty-eight: less a hundred and twenty-seven for
            --  the exponent's own bias, and one more because the table above
            --  holds twice each value. That is one expression for every byte
            --  including zero and one, where a bit pattern would need two.
            declare
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               --  The scale is a bit pattern, not a power to compute.
               --  Two to the byte less a hundred and twenty-eight has a
               --  biased exponent of the byte less one and no mantissa, so
               --  the whole of it is a shift -- and the two bytes below that
               --  are subnormal, where the shift is of the leading bit
               --  instead. This is what llama.cpp's E8M0 conversion does and
               --  it is exact where a power taken at run time need not be.
               --
               --  It bought nothing measurable and is kept for being the
               --  right way to say it: written as `2.0 ** (Integer - 128)`
               --  this format read 0.98 nanoseconds an element, and written
               --  this way it read 0.98 as well. What the format was
               --  actually short of was the wide compilation -- its nibble
               --  is an index into a table, which is the shape that
               --  compilation exists for, and it was not on the list. On it,
               --  0.59.
               Bits : constant Interfaces.Unsigned_32 :=
                 (if Raw (Data, Offset) < 2
                  then Interfaces.Shift_Left
                         (16#0020_0000#, Natural (Raw (Data, Offset)))
                  else Interfaces.Shift_Left
                         (Interfaces.Unsigned_32 (Raw (Data, Offset)) - 1,
                          23));

               D : constant Real := N.From_Bits (Bits);

               Base : constant B.Byte_Index := Data'First + Offset + 1;
            begin
               for J in 0 .. 15 loop
                  declare
                     Packed : constant Interfaces.Unsigned_8 :=
                       Data (Base + B.Byte_Count (J));
                  begin
                     Target (Target'First + Element_Count (J)) :=
                       D * Real (Fours (Integer (Packed and 16#0F#)));
                     Target (Target'First + Element_Count (J) + 16) :=
                       D * Real
                             (Fours
                                (Integer
                                   (Interfaces.Shift_Right (Packed, 4))));
                  end;
               end loop;
               Ok := True;
            end;

         when G.Type_IQ4_XS =>
            --  The same levels over a super-block: two hundred and fifty-six
            --  elements in eight sub-blocks of thirty-two, one
            --  half-precision scale for the whole block and a six-bit scale
            --  for each sub-block. Those six bits are split -- four in a
            --  nibble of scales_l and two in a field of scales_h -- and the
            --  value they carry is signed by subtracting thirty-two.
            declare
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               D : constant Real := Scale (Data, Offset);

               High : constant Interfaces.Unsigned_16 :=
                 Interfaces.Unsigned_16 (Data (Data'First + Offset + 2))
                 or Interfaces.Shift_Left
                      (Interfaces.Unsigned_16
                         (Data (Data'First + Offset + 3)), 8);

               Low  : constant B.Byte_Index := Data'First + Offset + 4;
               Base : constant B.Byte_Index := Data'First + Offset + 8;
            begin
               for Sub in 0 .. 7 loop
                  declare
                     Nibble : constant Interfaces.Unsigned_8 :=
                       (if Sub mod 2 = 0
                        then Data (Low + B.Byte_Count (Sub / 2)) and 16#0F#
                        else Interfaces.Shift_Right
                               (Data (Low + B.Byte_Count (Sub / 2)), 4));

                     Upper : constant Interfaces.Unsigned_16 :=
                       Interfaces.Shift_Right (High, 2 * Sub) and 3;

                     Level : constant Integer :=
                       Integer (Nibble) + 16 * Integer (Upper);

                     Step : constant Real := D * Real (Level - 32);

                     At_Byte : constant B.Byte_Index :=
                       Base + B.Byte_Count (Sub) * 16;
                     Slot    : constant Element_Count :=
                       Target'First + Element_Count (Sub) * 32;
                  begin
                     --  The same products, eight lanes at once: a nibble's
                     --  level by one byte shuffle, widened and converted
                     --  exactly, times Step -- the one rounding the loop
                     --  below makes for each element.
                     if Vector_IQ4_XS then
                        System.Machine_Code.Asm
                          ("vmovdqu (%0), %%xmm0" & ASCII.LF
                           & "vmovdqu (%1), %%xmm1" & ASCII.LF
                           & "movl $0x0f0f0f0f, %%eax" & ASCII.LF
                           & "vmovd %%eax, %%xmm2" & ASCII.LF
                           & "vpbroadcastd %%xmm2, %%xmm2" & ASCII.LF
                           & "vpsrlw $4, %%xmm0, %%xmm3" & ASCII.LF
                           & "vpand %%xmm2, %%xmm0, %%xmm0" & ASCII.LF
                           & "vpand %%xmm2, %%xmm3, %%xmm3" & ASCII.LF
                           & "vpshufb %%xmm0, %%xmm1, %%xmm0" & ASCII.LF
                           & "vpshufb %%xmm3, %%xmm1, %%xmm3" & ASCII.LF
                           & "vbroadcastss %3, %%ymm4" & ASCII.LF
                           & "vpmovsxbd %%xmm0, %%ymm5" & ASCII.LF
                           & "vcvtdq2ps %%ymm5, %%ymm5" & ASCII.LF
                           & "vmulps %%ymm4, %%ymm5, %%ymm5" & ASCII.LF
                           & "vmovups %%ymm5, (%2)" & ASCII.LF
                           & "vpsrldq $8, %%xmm0, %%xmm0" & ASCII.LF
                           & "vpmovsxbd %%xmm0, %%ymm5" & ASCII.LF
                           & "vcvtdq2ps %%ymm5, %%ymm5" & ASCII.LF
                           & "vmulps %%ymm4, %%ymm5, %%ymm5" & ASCII.LF
                           & "vmovups %%ymm5, 32(%2)" & ASCII.LF
                           & "vpmovsxbd %%xmm3, %%ymm5" & ASCII.LF
                           & "vcvtdq2ps %%ymm5, %%ymm5" & ASCII.LF
                           & "vmulps %%ymm4, %%ymm5, %%ymm5" & ASCII.LF
                           & "vmovups %%ymm5, 64(%2)" & ASCII.LF
                           & "vpsrldq $8, %%xmm3, %%xmm3" & ASCII.LF
                           & "vpmovsxbd %%xmm3, %%ymm5" & ASCII.LF
                           & "vcvtdq2ps %%ymm5, %%ymm5" & ASCII.LF
                           & "vmulps %%ymm4, %%ymm5, %%ymm5" & ASCII.LF
                           & "vmovups %%ymm5, 96(%2)" & ASCII.LF
                           & "vzeroupper",
                           Inputs =>
                             [System.Address'Asm_Input ("r", Data (At_Byte)'Address),
                              System.Address'Asm_Input ("r", IQ4_Bytes'Address),
                              System.Address'Asm_Input ("r", Target (Slot)'Address),
                              Real'Asm_Input ("m", Step)],
                           Clobber => "eax,xmm0,xmm1,xmm2,xmm3,ymm4,ymm5,cc,memory",
                           Volatile => True);
                        goto Next_Sub;
                     end if;
                     for J in 0 .. 15 loop
                        declare
                           Packed : constant Interfaces.Unsigned_8 :=
                             Data (At_Byte + B.Byte_Count (J));
                        begin
                           Target (Slot + Element_Count (J)) :=
                             Step * Real (Levels (Integer (Packed and 16#0F#)));
                           Target (Slot + Element_Count (J) + 16) :=
                             Step * Real
                                      (Levels
                                         (Integer
                                            (Interfaces.Shift_Right
                                               (Packed, 4))));
                        end;
                     end loop;
                     <<Next_Sub>>
                  end;
               end loop;
               Ok := True;
            end;

         when G.Type_IQ3_S =>
            --  A super-block of two hundred and fifty-six through a grid of
            --  five hundred and twelve four-value entries. Each of the eight
            --  sub-blocks of thirty-two carries eight nine-bit indices -- a
            --  qs byte and a high bit out of a qh byte -- four sign bytes,
            --  and a four-bit scale, its low or high nibble by turn. Each
            --  grid entry's four bytes are four values, signed and scaled.
            declare
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               D      : constant Real := Scale (Data, Offset);
               QS     : constant B.Byte_Index := Data'First + Offset + 2;
               QH     : constant B.Byte_Index := Data'First + Offset + 66;
               Sgn    : constant B.Byte_Index := Data'First + Offset + 74;
               Scales : constant B.Byte_Index := Data'First + Offset + 106;
            begin
               for Sub in 0 .. 7 loop
                  declare
                     Scale_Byte : constant Interfaces.Unsigned_8 :=
                       Data (Scales + B.Byte_Count (Sub / 2));
                     Nibble : constant Interfaces.Unsigned_8 :=
                       (if Sub mod 2 = 0 then Scale_Byte and 16#0F#
                        else Interfaces.Shift_Right (Scale_Byte, 4));
                     DB : constant Real := D * Real (1 + 2 * Integer (Nibble));
                     QH_Byte : constant Interfaces.Unsigned_8 :=
                       Data (QH + B.Byte_Count (Sub));
                     QS_Sub  : constant B.Byte_Index :=
                       QS + B.Byte_Count (Sub) * 8;
                     Sign_Sub : constant B.Byte_Index :=
                       Sgn + B.Byte_Count (Sub) * 4;
                  begin
                     for L in 0 .. 3 loop
                        declare
                           High_1 : constant Interfaces.Unsigned_32 :=
                             (if (QH_Byte
                                    and Interfaces.Unsigned_8 (2 ** (2 * L)))
                                  /= 0
                              then 256 else 0);
                           High_2 : constant Interfaces.Unsigned_32 :=
                             (if (QH_Byte
                                    and Interfaces.Unsigned_8
                                          (2 ** (2 * L + 1)))
                                  /= 0
                              then 256 else 0);
                           G1 : constant Interfaces.Unsigned_32 :=
                             IQ3S_Grid
                               (Natural
                                  (Interfaces.Unsigned_32
                                     (Data (QS_Sub + B.Byte_Count (2 * L)))
                                   or High_1));
                           G2 : constant Interfaces.Unsigned_32 :=
                             IQ3S_Grid
                               (Natural
                                  (Interfaces.Unsigned_32
                                     (Data (QS_Sub + B.Byte_Count (2 * L + 1)))
                                   or High_2));
                           Sign_Byte : constant Interfaces.Unsigned_8 :=
                             Data (Sign_Sub + B.Byte_Count (L));
                           Slot : constant Element_Count :=
                             Target'First + Element_Count (Sub) * 32
                             + Element_Count (L) * 8;
                        begin
                           for J in 0 .. 3 loop
                              declare
                                 V1 : constant Real := Real
                                   (Integer
                                      (Interfaces.Shift_Right (G1, 8 * J)
                                       and 16#FF#));
                                 V2 : constant Real := Real
                                   (Integer
                                      (Interfaces.Shift_Right (G2, 8 * J)
                                       and 16#FF#));
                                 S1 : constant Real :=
                                   (if (Sign_Byte
                                          and Interfaces.Unsigned_8 (2 ** J))
                                        /= 0
                                    then -1.0 else 1.0);
                                 S2 : constant Real :=
                                   (if (Sign_Byte
                                          and Interfaces.Unsigned_8
                                                (2 ** (J + 4)))
                                        /= 0
                                    then -1.0 else 1.0);
                              begin
                                 Target (Slot + Element_Count (J)) :=
                                   DB * V1 * S1;
                                 Target (Slot + Element_Count (J) + 4) :=
                                   DB * V2 * S2;
                              end;
                           end loop;
                        end;
                     end loop;
                  end;
               end loop;
               Ok := True;
            end;

         when G.Type_IQ2_XXS =>
            --  A super-block of two hundred and fifty-six through a grid of
            --  two hundred and fifty-six eight-value entries. Each of the
            --  eight sub-blocks of thirty-two is two thirty-two-bit words:
            --  the first four bytes are four grid indices, the second word
            --  four seven-bit sign indices and, in its top four bits, a
            --  scale. A grid entry's eight bytes are eight magnitudes,
            --  signed by the pattern the index names and scaled.
            declare
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               D  : constant Real := Scale (Data, Offset);
               QS : constant B.Byte_Index := Data'First + Offset + 2;
            begin
               for Sub in 0 .. 7 loop
                  declare
                     Base : constant B.Byte_Index :=
                       QS + B.Byte_Count (Sub) * 8;
                     Aux1 : constant Interfaces.Unsigned_32 :=
                       Interfaces.Unsigned_32 (Data (Base + 4))
                       or Interfaces.Shift_Left
                            (Interfaces.Unsigned_32 (Data (Base + 5)), 8)
                       or Interfaces.Shift_Left
                            (Interfaces.Unsigned_32 (Data (Base + 6)), 16)
                       or Interfaces.Shift_Left
                            (Interfaces.Unsigned_32 (Data (Base + 7)), 24);
                     DB : constant Real :=
                       D * (0.5 + Real (Integer
                              (Interfaces.Shift_Right (Aux1, 28)))) * 0.25;
                  begin
                     for L in 0 .. 3 loop
                        declare
                           Grid : constant Interfaces.Unsigned_64 :=
                             IQ2XXS_Grid
                               (Natural (Data (Base + B.Byte_Count (L))));
                           Signs : constant Interfaces.Unsigned_8 :=
                             KSigns_IQ2XS
                               (Natural
                                  (Interfaces.Shift_Right
                                     (Aux1, 7 * L) and 127));
                           Slot : constant Element_Count :=
                             Target'First + Element_Count (Sub) * 32
                             + Element_Count (L) * 8;
                        begin
                           for J in 0 .. 7 loop
                              declare
                                 GByte : constant Interfaces.Unsigned_64 :=
                                   Interfaces.Shift_Right
                                     (Grid, 8 * J) and 16#FF#;
                                 Sgn : constant Real :=
                                   (if (Signs
                                          and Interfaces.Unsigned_8 (2 ** J))
                                        /= 0
                                    then -1.0 else 1.0);
                              begin
                                 Target (Slot + Element_Count (J)) :=
                                   DB * Real (Integer (GByte)) * Sgn;
                              end;
                           end loop;
                        end;
                     end loop;
                  end;
               end loop;
               Ok := True;
            end;

         when G.Type_Q5_0 | G.Type_Q5_1 =>
            --  A fifth bit for each element, held apart from the nibbles in
            --  four bytes read as one number: bit j belongs to element j and
            --  bit j + 16 to element j + 16, which is the same rule the
            --  five-bit super-block uses kept in a different place.
            --
            --  These two cost about two and a half times what the four-bit
            --  formats do -- 1.05 nanoseconds an element against 0.43 -- and
            --  the fifth bit is the whole of it. Every other format finds its
            --  extra bits at a fixed place in a byte it is already reading;
            --  here the bit for element j is bit j of a thirty-two bit word,
            --  so the shift amount varies with the element and the loop
            --  cannot be vectorized by an instruction set without a per-lane
            --  shift. Baseline x86-64 has none, and compiling for a host that
            --  does measured slower everywhere else, which is in the README.
            --  Turning the two conditionals into shifts was tried and changed
            --  nothing, which is what said the branch was not the cost.
            --
            --  The two differ only in what happens once the fifth bit is
            --  restored. Q5_0 centres the result by subtracting sixteen, as
            --  Q4_0 subtracts eight; Q5_1 carries a minimum instead, as Q4_1
            --  does. Everything else is the same, which is why they share a
            --  branch rather than repeating one.
            declare
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               Centred : constant Boolean := Format = G.Type_Q5_0;

               --  Q5_0 keeps the fifth bits straight after its one scale;
               --  Q5_1 keeps them after its two.
               Fifths_At : constant B.Byte_Count := (if Centred then 2 else 4);
               Quants_At : constant B.Byte_Count := (if Centred then 6 else 8);

               D      : constant Real := Scale (Data, Offset);
               Lowest : constant Real :=
                 (if Centred then 0.0 else Scale (Data, Offset + 2));
               Bias   : constant Integer := (if Centred then 16 else 0);

               Head   : constant B.Byte_Index := Data'First + Offset;
               Base   : constant B.Byte_Index := Head + Quants_At;

               Fifths : constant Interfaces.Unsigned_32 :=
                 Interfaces.Unsigned_32 (Data (Head + Fifths_At))
                 or Interfaces.Shift_Left
                      (Interfaces.Unsigned_32
                         (Data (Head + Fifths_At + 1)), 8)
                 or Interfaces.Shift_Left
                      (Interfaces.Unsigned_32
                         (Data (Head + Fifths_At + 2)), 16)
                 or Interfaces.Shift_Left
                      (Interfaces.Unsigned_32
                         (Data (Head + Fifths_At + 3)), 24);
            begin
               for J in 0 .. 15 loop
                  declare
                     Packed : constant Interfaces.Unsigned_8 :=
                       Data (Base + B.Byte_Count (J));
                     Low_Fifth : constant Integer :=
                       (if (Interfaces.Shift_Right (Fifths, J) and 1) = 1
                        then 16 else 0);
                     High_Fifth : constant Integer :=
                       (if (Interfaces.Shift_Right (Fifths, J + 16) and 1) = 1
                        then 16 else 0);
                  begin
                     Target (Target'First + Element_Count (J)) :=
                       D * Real (Integer (Packed and 16#0F#)
                                 + Low_Fifth - Bias)
                       + Lowest;
                     Target (Target'First + Element_Count (J) + 16) :=
                       D * Real (Integer (Interfaces.Shift_Right (Packed, 4))
                                 + High_Fifth - Bias)
                       + Lowest;
                  end;
               end loop;
               Ok := True;
            end;

         when G.Type_Q2_K =>
            declare
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               --  Sixteen bytes of packed scales, then sixty-four bytes of
               --  quants at two bits each, then the two half-precision
               --  factors. Every element is one of four levels, so the format
               --  leans harder on its scales than any other here: sixteen
               --  sub-blocks of sixteen elements, each with a four-bit scale
               --  and a four-bit minimum sharing one byte.
               Scales  : constant B.Byte_Count := Offset;
               Quants  : constant B.Byte_Count := Offset + 16;
               D       : constant Real := Scale (Data, Offset + 80);
               Minimum : constant Real := Scale (Data, Offset + 82);
            begin
               for Half in 0 .. 1 loop
                  for Group in 0 .. 3 loop
                     for Upper in 0 .. 1 loop
                        declare
                           --  The scales are consumed in the order the
                           --  sub-blocks are written, which is why this is a
                           --  running index rather than an offset computed
                           --  from the element number.
                           Which : constant B.Byte_Count :=
                             B.Byte_Count (Half * 8 + Group * 2 + Upper);
                           Packed : constant Interfaces.Unsigned_8 :=
                             Data (Data'First + Scales + Which);

                           Factor : constant Real :=
                             D * Real (Integer (Packed and 16#0F#));
                           Lowest : constant Real :=
                             Minimum
                             * Real (Integer
                                       (Interfaces.Shift_Right (Packed, 4)));

                           --  Sixteen adjacent bytes to sixteen adjacent
                           --  elements, as everywhere else here.
                           From : constant B.Byte_Count :=
                             Quants + B.Byte_Count (Half * 32 + Upper * 16);
                           Into : constant Element_Count :=
                             Element_Count (Half * 128 + Group * 32
                                            + Upper * 16);
                           Shift : constant Natural := 2 * Group;
                        begin
                           for L in 0 .. 15 loop
                              Target
                                (Target'First + Into + Element_Count (L)) :=
                                Factor
                                * Real (Integer
                                          (Interfaces.Shift_Right
                                             (Data (Data'First + From
                                                    + B.Byte_Count (L)),
                                              Shift)
                                           and 3))
                                - Lowest;
                           end loop;
                        end;
                     end loop;
                  end loop;
               end loop;
               Ok := True;
            end;

         when G.Type_Q3_K =>
            declare
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               --  Three bits an element, in two pieces. The low two are
               --  packed four to a byte as in the two-bit format; the third
               --  lives in a mask of thirty-two bytes shared by the whole
               --  block, one bit per element position per sub-block group,
               --  and it is the bit's absence that lowers the value: set
               --  leaves the two low bits alone, clear takes four away, which
               --  is what makes the range minus four to three rather than
               --  zero to seven.
               High    : constant B.Byte_Count := Offset;
               Quants  : constant B.Byte_Count := Offset + 32;
               Scales  : constant B.Byte_Count := Offset + 96;
               D       : constant Real := Scale (Data, Offset + 108);

               --  The sixteen sub-block scales are six bits each, packed
               --  across twelve bytes: four low bits in one of the first
               --  eight bytes, two high bits in one of the last four. Which
               --  of the four groups a sub-block falls in decides both where
               --  its nibble comes from and how far its two bits are shifted.
               function Sub_Scale (Which : Natural) return Integer is
                  Group : constant Natural := Which / 4;
                  Place : constant B.Byte_Count := B.Byte_Count (Which mod 4);

                  Low_Byte : constant Interfaces.Unsigned_8 :=
                    Data (Data'First + Scales
                          + (if Group mod 2 = 0 then Place else Place + 4));
                  Low : constant Interfaces.Unsigned_8 :=
                    (if Group < 2
                     then Low_Byte and 16#0F#
                     else Interfaces.Shift_Right (Low_Byte, 4));

                  Top : constant Interfaces.Unsigned_8 :=
                    Interfaces.Shift_Right
                      (Data (Data'First + Scales + Place + 8),
                       2 * Group)
                    and 3;
               begin
                  return Integer (Low) + 16 * Integer (Top) - 32;
               end Sub_Scale;
            begin
               for Half in 0 .. 1 loop
                  for Group in 0 .. 3 loop
                     for Upper in 0 .. 1 loop
                        declare
                           Which : constant Natural :=
                             Half * 8 + Group * 2 + Upper;
                           Factor : constant Real :=
                             D * Real (Sub_Scale (Which));

                           From : constant B.Byte_Count :=
                             Quants + B.Byte_Count (Half * 32 + Upper * 16);
                           Mask_At : constant B.Byte_Count :=
                             High + B.Byte_Count (Upper * 16);
                           Into : constant Element_Count :=
                             Element_Count (Half * 128 + Group * 32
                                            + Upper * 16);
                           Shift : constant Natural := 2 * Group;

                           --  One bit of the mask serves one sub-block
                           --  group, and the bit advances across the whole
                           --  block rather than restarting at its middle.
                           Bit : constant Interfaces.Unsigned_8 :=
                             Interfaces.Shift_Left (1, Half * 4 + Group);
                        begin
                           for L in 0 .. 15 loop
                              declare
                                 Low : constant Integer :=
                                   Integer
                                     (Interfaces.Shift_Right
                                        (Data (Data'First + From
                                               + B.Byte_Count (L)),
                                         Shift)
                                      and 3);
                                 Lifted : constant Boolean :=
                                   (Data (Data'First + Mask_At
                                          + B.Byte_Count (L)) and Bit) /= 0;
                              begin
                                 Target
                                   (Target'First + Into + Element_Count (L)) :=
                                   Factor
                                   * Real (if Lifted then Low else Low - 4);
                              end;
                           end loop;
                        end;
                     end loop;
                  end loop;
               end loop;
               Ok := True;
            end;

         when G.Type_Q4_K =>
            declare
               --  The block was bounds-checked at entry, so every index below
               --  is inside it. The checks cost the vectorizer this loop, and
               --  unpacking is the larger half of a k-quant row's cost.
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               D       : constant Real := Scale (Data, Offset);
               Minimum : constant Real := Scale (Data, Offset + 2);
               Scales  : constant B.Byte_Count := Offset + 4;
               Quants  : constant B.Byte_Count := Offset + 16;
               Target_Index : Element_Count := 0;
               Sub     : Natural := 0;
            begin
               --  Eight sub-blocks of 32 elements, processed in pairs that
               --  share the same 32 packed bytes: the low nibbles form the
               --  first sub-block and the high nibbles the second.
               for Group in 0 .. 3 loop
                  declare
                     Base    : constant B.Byte_Count :=
                       Quants + B.Byte_Count (Group) * 32;
                     Factor1, Min1, Factor2, Min2 : Interfaces.Unsigned_8;
                  begin
                     Sub_Block_Scale (Data, Scales, Sub, Factor1, Min1);
                     Sub_Block_Scale (Data, Scales, Sub + 1, Factor2, Min2);

                     --  A sub-block's scale and offset are the same for all
                     --  thirty-two of its elements, so they are formed once
                     --  here rather than in the loop. They were four
                     --  multiplies and four conversions per element.
                     declare
                        Scale_1  : constant Real := D * Real (Factor1);
                        Scale_2  : constant Real := D * Real (Factor2);
                        Offset_1 : constant Real := Minimum * Real (Min1);
                        Offset_2 : constant Real := Minimum * Real (Min2);
                     begin
                        if Vector_Q4_K then
                           declare
                              Parameters : aliased constant Real_Array (0 .. 3) :=
                                [Scale_1, Scale_2, Offset_1, Offset_2];
                           begin
                              --  A finite half scale has at most eleven
                              --  significant bits. Times a six-bit factor
                              --  and a four-bit nibble, its product fits in
                              --  binary32 exactly (at most 21 bits), so the
                              --  fused subtraction rounds exactly as before.
                              System.Machine_Code.Asm
                                ("vbroadcastss 0(%2), %%ymm2" & ASCII.LF
                                 & "vbroadcastss 4(%2), %%ymm3" & ASCII.LF
                                 & "vbroadcastss 8(%2), %%ymm4" & ASCII.LF
                                 & "vbroadcastss 12(%2), %%ymm5" & ASCII.LF
                                 & "movl $15, %%eax" & ASCII.LF
                                 & "vmovd %%eax, %%xmm6" & ASCII.LF
                                 & "vpbroadcastd %%xmm6, %%ymm6" & ASCII.LF
                                 & "vpmovzxbd 0(%0), %%ymm0" & ASCII.LF
                                 & "vpsrld $4, %%ymm0, %%ymm1" & ASCII.LF
                                 & "vpand %%ymm6, %%ymm0, %%ymm0" & ASCII.LF
                                 & "vcvtdq2ps %%ymm0, %%ymm0" & ASCII.LF
                                 & "vcvtdq2ps %%ymm1, %%ymm1" & ASCII.LF
                                 & "vfmsub132ps %%ymm2, %%ymm4, %%ymm0" & ASCII.LF
                                 & "vfmsub132ps %%ymm3, %%ymm5, %%ymm1" & ASCII.LF
                                 & "vmovups %%ymm0, 0(%1)" & ASCII.LF
                                 & "vmovups %%ymm1, 128(%1)" & ASCII.LF
                                 & "vpmovzxbd 8(%0), %%ymm0" & ASCII.LF
                                 & "vpsrld $4, %%ymm0, %%ymm1" & ASCII.LF
                                 & "vpand %%ymm6, %%ymm0, %%ymm0" & ASCII.LF
                                 & "vcvtdq2ps %%ymm0, %%ymm0" & ASCII.LF
                                 & "vcvtdq2ps %%ymm1, %%ymm1" & ASCII.LF
                                 & "vfmsub132ps %%ymm2, %%ymm4, %%ymm0" & ASCII.LF
                                 & "vfmsub132ps %%ymm3, %%ymm5, %%ymm1" & ASCII.LF
                                 & "vmovups %%ymm0, 32(%1)" & ASCII.LF
                                 & "vmovups %%ymm1, 160(%1)" & ASCII.LF
                                 & "vpmovzxbd 16(%0), %%ymm0" & ASCII.LF
                                 & "vpsrld $4, %%ymm0, %%ymm1" & ASCII.LF
                                 & "vpand %%ymm6, %%ymm0, %%ymm0" & ASCII.LF
                                 & "vcvtdq2ps %%ymm0, %%ymm0" & ASCII.LF
                                 & "vcvtdq2ps %%ymm1, %%ymm1" & ASCII.LF
                                 & "vfmsub132ps %%ymm2, %%ymm4, %%ymm0" & ASCII.LF
                                 & "vfmsub132ps %%ymm3, %%ymm5, %%ymm1" & ASCII.LF
                                 & "vmovups %%ymm0, 64(%1)" & ASCII.LF
                                 & "vmovups %%ymm1, 192(%1)" & ASCII.LF
                                 & "vpmovzxbd 24(%0), %%ymm0" & ASCII.LF
                                 & "vpsrld $4, %%ymm0, %%ymm1" & ASCII.LF
                                 & "vpand %%ymm6, %%ymm0, %%ymm0" & ASCII.LF
                                 & "vcvtdq2ps %%ymm0, %%ymm0" & ASCII.LF
                                 & "vcvtdq2ps %%ymm1, %%ymm1" & ASCII.LF
                                 & "vfmsub132ps %%ymm2, %%ymm4, %%ymm0" & ASCII.LF
                                 & "vfmsub132ps %%ymm3, %%ymm5, %%ymm1" & ASCII.LF
                                 & "vmovups %%ymm0, 96(%1)" & ASCII.LF
                                 & "vmovups %%ymm1, 224(%1)" & ASCII.LF
                                 & "vzeroupper",
                                 Inputs =>
                                   [System.Address'Asm_Input ("r", Data (Data'First + Base)'Address),
                                    System.Address'Asm_Input
                                      ("r", Target (Target'First + Target_Index)'Address),
                                    System.Address'Asm_Input ("r", Parameters (0)'Address)],
                                 Clobber => "ymm0, ymm1, ymm2, ymm3, ymm4, ymm5, ymm6, eax, memory",
                                 Volatile => True);
                           end;
                        else
                           for L in 0 .. 31 loop
                              declare
                                 --  Indexed directly rather than through Raw:
                                 --  one read instead of a call per element.
                                 Packed : constant Interfaces.Unsigned_8 :=
                                   Data (Data'First + Base + B.Byte_Count (L));
                              begin
                                 Target
                                   (Target'First + Target_Index
                                    + Element_Count (L)) :=
                                   Scale_1 * Real (Integer (Packed and 16#0F#))
                                   - Offset_1;
                                 Target
                                   (Target'First + Target_Index + 32
                                    + Element_Count (L)) :=
                                   Scale_2
                                     * Real (Integer
                                               (Interfaces.Shift_Right
                                                  (Packed, 4)))
                                   - Offset_2;
                              end;
                           end loop;
                        end if;
                     end;

                     Target_Index := Target_Index + 64;
                     Sub := Sub + 2;
                  end;
               end loop;
               Ok := True;
            end;

         when G.Type_Q5_K =>
            declare
               --  As in Q4_K: the block was bounds-checked at entry, and
               --  the per-element checks cost the vectorizer this loop.
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               D       : constant Real := Scale (Data, Offset);
               Minimum : constant Real := Scale (Data, Offset + 2);
               Scales  : constant B.Byte_Count := Offset + 4;
               High    : constant B.Byte_Count := Offset + 16;
               Quants  : constant B.Byte_Count := Offset + 48;
               Target_Index : Element_Count := 0;
               Sub     : Natural := 0;
               Mask_Low  : Interfaces.Unsigned_8 := 1;
               Mask_High : Interfaces.Unsigned_8 := 2;
            begin
               for Group in 0 .. 3 loop
                  declare
                     Base    : constant B.Byte_Count :=
                       Quants + B.Byte_Count (Group) * 32;
                     Factor1, Min1, Factor2, Min2 : Interfaces.Unsigned_8;
                  begin
                     Sub_Block_Scale (Data, Scales, Sub, Factor1, Min1);
                     Sub_Block_Scale (Data, Scales, Sub + 1, Factor2, Min2);

                     --  Formed once per sub-block rather than once per
                     --  element, as in Q4_K.
                     declare
                        Scale_1  : constant Real := D * Real (Factor1);
                        Scale_2  : constant Real := D * Real (Factor2);
                        Offset_1 : constant Real := Minimum * Real (Min1);
                        Offset_2 : constant Real := Minimum * Real (Min2);
                     begin

                        if Vector_Q5_K then
                           declare
                              Parameters : aliased constant Real_Array (0 .. 3) :=
                                [Scale_1, Scale_2, Offset_1, Offset_2];
                              Masks : aliased constant array (0 .. 1) of Interfaces.Unsigned_32 :=
                                [Interfaces.Unsigned_32 (Mask_Low), Interfaces.Unsigned_32 (Mask_High)];
                           begin
                              --  At most 22 significant product bits for a
                              --  half scale, six-bit factor and five-bit value.
                              System.Machine_Code.Asm
                                ("vbroadcastss 0(%3), %%ymm2" & ASCII.LF
                                 & "vbroadcastss 4(%3), %%ymm3" & ASCII.LF
                                 & "vbroadcastss 8(%3), %%ymm4" & ASCII.LF
                                 & "vbroadcastss 12(%3), %%ymm5" & ASCII.LF
                                 & "movl $15, %%eax" & ASCII.LF
                                 & "vmovd %%eax, %%xmm6" & ASCII.LF
                                 & "vpbroadcastd %%xmm6, %%ymm6" & ASCII.LF
                                 & "movl $16, %%eax" & ASCII.LF
                                 & "vmovd %%eax, %%xmm11" & ASCII.LF
                                 & "vpbroadcastd %%xmm11, %%ymm11" & ASCII.LF
                                 & "vpxor %%ymm10, %%ymm10, %%ymm10" & ASCII.LF
                                 & "vpbroadcastd 0(%4), %%ymm12" & ASCII.LF
                                 & "vpbroadcastd 4(%4), %%ymm13" & ASCII.LF
                                 & "vpmovzxbd 0(%1), %%ymm7" & ASCII.LF
                                 & "vpand %%ymm12, %%ymm7, %%ymm8" & ASCII.LF
                                 & "vpcmpeqd %%ymm10, %%ymm8, %%ymm8" & ASCII.LF
                                 & "vpandn %%ymm11, %%ymm8, %%ymm8" & ASCII.LF
                                 & "vpand %%ymm13, %%ymm7, %%ymm9" & ASCII.LF
                                 & "vpcmpeqd %%ymm10, %%ymm9, %%ymm9" & ASCII.LF
                                 & "vpandn %%ymm11, %%ymm9, %%ymm9" & ASCII.LF
                                 & "vpmovzxbd 0(%0), %%ymm0" & ASCII.LF
                                 & "vpsrld $4, %%ymm0, %%ymm1" & ASCII.LF
                                 & "vpand %%ymm6, %%ymm0, %%ymm0" & ASCII.LF
                                 & "vpaddd %%ymm8, %%ymm0, %%ymm0" & ASCII.LF
                                 & "vpaddd %%ymm9, %%ymm1, %%ymm1" & ASCII.LF
                                 & "vcvtdq2ps %%ymm0, %%ymm0" & ASCII.LF
                                 & "vcvtdq2ps %%ymm1, %%ymm1" & ASCII.LF
                                 & "vfmsub132ps %%ymm2, %%ymm4, %%ymm0" & ASCII.LF
                                 & "vfmsub132ps %%ymm3, %%ymm5, %%ymm1" & ASCII.LF
                                 & "vmovups %%ymm0, 0(%2)" & ASCII.LF
                                 & "vmovups %%ymm1, 128(%2)" & ASCII.LF
                                 & "vpmovzxbd 8(%1), %%ymm7" & ASCII.LF
                                 & "vpand %%ymm12, %%ymm7, %%ymm8" & ASCII.LF
                                 & "vpcmpeqd %%ymm10, %%ymm8, %%ymm8" & ASCII.LF
                                 & "vpandn %%ymm11, %%ymm8, %%ymm8" & ASCII.LF
                                 & "vpand %%ymm13, %%ymm7, %%ymm9" & ASCII.LF
                                 & "vpcmpeqd %%ymm10, %%ymm9, %%ymm9" & ASCII.LF
                                 & "vpandn %%ymm11, %%ymm9, %%ymm9" & ASCII.LF
                                 & "vpmovzxbd 8(%0), %%ymm0" & ASCII.LF
                                 & "vpsrld $4, %%ymm0, %%ymm1" & ASCII.LF
                                 & "vpand %%ymm6, %%ymm0, %%ymm0" & ASCII.LF
                                 & "vpaddd %%ymm8, %%ymm0, %%ymm0" & ASCII.LF
                                 & "vpaddd %%ymm9, %%ymm1, %%ymm1" & ASCII.LF
                                 & "vcvtdq2ps %%ymm0, %%ymm0" & ASCII.LF
                                 & "vcvtdq2ps %%ymm1, %%ymm1" & ASCII.LF
                                 & "vfmsub132ps %%ymm2, %%ymm4, %%ymm0" & ASCII.LF
                                 & "vfmsub132ps %%ymm3, %%ymm5, %%ymm1" & ASCII.LF
                                 & "vmovups %%ymm0, 32(%2)" & ASCII.LF
                                 & "vmovups %%ymm1, 160(%2)" & ASCII.LF
                                 & "vpmovzxbd 16(%1), %%ymm7" & ASCII.LF
                                 & "vpand %%ymm12, %%ymm7, %%ymm8" & ASCII.LF
                                 & "vpcmpeqd %%ymm10, %%ymm8, %%ymm8" & ASCII.LF
                                 & "vpandn %%ymm11, %%ymm8, %%ymm8" & ASCII.LF
                                 & "vpand %%ymm13, %%ymm7, %%ymm9" & ASCII.LF
                                 & "vpcmpeqd %%ymm10, %%ymm9, %%ymm9" & ASCII.LF
                                 & "vpandn %%ymm11, %%ymm9, %%ymm9" & ASCII.LF
                                 & "vpmovzxbd 16(%0), %%ymm0" & ASCII.LF
                                 & "vpsrld $4, %%ymm0, %%ymm1" & ASCII.LF
                                 & "vpand %%ymm6, %%ymm0, %%ymm0" & ASCII.LF
                                 & "vpaddd %%ymm8, %%ymm0, %%ymm0" & ASCII.LF
                                 & "vpaddd %%ymm9, %%ymm1, %%ymm1" & ASCII.LF
                                 & "vcvtdq2ps %%ymm0, %%ymm0" & ASCII.LF
                                 & "vcvtdq2ps %%ymm1, %%ymm1" & ASCII.LF
                                 & "vfmsub132ps %%ymm2, %%ymm4, %%ymm0" & ASCII.LF
                                 & "vfmsub132ps %%ymm3, %%ymm5, %%ymm1" & ASCII.LF
                                 & "vmovups %%ymm0, 64(%2)" & ASCII.LF
                                 & "vmovups %%ymm1, 192(%2)" & ASCII.LF
                                 & "vpmovzxbd 24(%1), %%ymm7" & ASCII.LF
                                 & "vpand %%ymm12, %%ymm7, %%ymm8" & ASCII.LF
                                 & "vpcmpeqd %%ymm10, %%ymm8, %%ymm8" & ASCII.LF
                                 & "vpandn %%ymm11, %%ymm8, %%ymm8" & ASCII.LF
                                 & "vpand %%ymm13, %%ymm7, %%ymm9" & ASCII.LF
                                 & "vpcmpeqd %%ymm10, %%ymm9, %%ymm9" & ASCII.LF
                                 & "vpandn %%ymm11, %%ymm9, %%ymm9" & ASCII.LF
                                 & "vpmovzxbd 24(%0), %%ymm0" & ASCII.LF
                                 & "vpsrld $4, %%ymm0, %%ymm1" & ASCII.LF
                                 & "vpand %%ymm6, %%ymm0, %%ymm0" & ASCII.LF
                                 & "vpaddd %%ymm8, %%ymm0, %%ymm0" & ASCII.LF
                                 & "vpaddd %%ymm9, %%ymm1, %%ymm1" & ASCII.LF
                                 & "vcvtdq2ps %%ymm0, %%ymm0" & ASCII.LF
                                 & "vcvtdq2ps %%ymm1, %%ymm1" & ASCII.LF
                                 & "vfmsub132ps %%ymm2, %%ymm4, %%ymm0" & ASCII.LF
                                 & "vfmsub132ps %%ymm3, %%ymm5, %%ymm1" & ASCII.LF
                                 & "vmovups %%ymm0, 96(%2)" & ASCII.LF
                                 & "vmovups %%ymm1, 224(%2)" & ASCII.LF
                                 & "vzeroupper",
                                 Inputs =>
                                   [System.Address'Asm_Input ("r", Data (Data'First + Base)'Address),
                                    System.Address'Asm_Input ("r", Data (Data'First + High)'Address),
                                    System.Address'Asm_Input ("r", Target (Target'First + Target_Index)'Address),
                                    System.Address'Asm_Input ("r", Parameters (0)'Address),
                                    System.Address'Asm_Input ("r", Masks (0)'Address)],
                                 Clobber => "ymm0, ymm1, ymm2, ymm3, ymm4, ymm5, ymm6, ymm7, "
                                   & "ymm8, ymm9, ymm10, ymm11, ymm12, ymm13, eax, memory",
                                 Volatile => True);
                           end;
                        else
                           for L in 0 .. 31 loop
                              declare
                                 Packed : constant Interfaces.Unsigned_8 :=
                                   Data (Data'First + Base + B.Byte_Count (L));
                                 Fifth  : constant Interfaces.Unsigned_8 :=
                                   Data (Data'First + High + B.Byte_Count (L));
                                 Low    : constant Integer :=
                                   Integer (Packed and 16#0F#)
                                   + (if (Fifth and Mask_Low) /= 0 then 16 else 0);
                                 Upper  : constant Integer :=
                                   Integer (Interfaces.Shift_Right (Packed, 4))
                                   + (if (Fifth and Mask_High) /= 0 then 16 else 0);
                              begin
                                 Target
                                   (Target'First + Target_Index
                                    + Element_Count (L)) :=
                                   Scale_1 * Real (Low) - Offset_1;
                                 Target
                                   (Target'First + Target_Index + 32
                                    + Element_Count (L)) :=
                                   Scale_2 * Real (Upper) - Offset_2;
                              end;
                           end loop;
                        end if;
                     end;

                     Target_Index := Target_Index + 64;
                     Sub := Sub + 2;
                     Mask_Low := Interfaces.Shift_Left (Mask_Low, 2);
                     Mask_High := Interfaces.Shift_Left (Mask_High, 2);
                  end;
               end loop;
               Ok := True;
            end;

         when G.Type_Q6_K =>
            declare
               --  As in Q4_K: the block was bounds-checked at entry, and
               --  the per-element checks cost the vectorizer this loop.
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               Low_Base  : constant B.Byte_Count := Offset;
               High_Base : constant B.Byte_Count := Offset + 128;
               Scale_Base : constant B.Byte_Count := Offset + 192;
               D : constant Real := Scale (Data, Offset + 208);
            begin
               --  Two halves of 128 elements. Within a half, each of the 32
               --  positions contributes four elements whose two high bits come
               --  from one byte of the high-bit array.
               for Half in 0 .. 1 loop
                  declare
                     Low_Half   : constant B.Byte_Count :=
                       Low_Base + B.Byte_Count (Half) * 64;
                     High_Half  : constant B.Byte_Count :=
                       High_Base + B.Byte_Count (Half) * 32;
                     Scale_Half : constant B.Byte_Count :=
                       Scale_Base + B.Byte_Count (Half) * 8;
                     Out_Half   : constant Element_Count :=
                       Element_Count (Half) * 128;
                  begin
                     --  The four scales depend only on which half of the
                     --  thirty-two positions L is in, so the loop is split
                     --  and they are formed twice rather than 128 times.
                     --
                     --  Each of the four runs below reads sixteen adjacent
                     --  bytes and writes sixteen adjacent elements. Doing
                     --  all four inside one loop, as this once did, wrote
                     --  four streams thirty-two elements apart on every
                     --  iteration, and that scattering is what left this
                     --  format decoding several times slower than the
                     --  others rather than at their speed.
                     for Sub in 0 .. 1 loop
                        declare
                           Low_Run  : constant B.Byte_Count :=
                              Low_Half + B.Byte_Count (Sub) * 16;
                           High_Run : constant B.Byte_Count :=
                              High_Half + B.Byte_Count (Sub) * 16;
                           Out_Run  : constant Element_Count :=
                              Out_Half + Element_Count (Sub) * 16;

                           Scale_1 : constant Real :=
                              D * Real (Signed (Data, Scale_Half
                                                + B.Byte_Count (Sub)));
                           Scale_2 : constant Real :=
                              D * Real (Signed (Data, Scale_Half
                                                + B.Byte_Count (Sub + 2)));
                           Scale_3 : constant Real :=
                              D * Real (Signed (Data, Scale_Half
                                                + B.Byte_Count (Sub + 4)));
                           Scale_4 : constant Real :=
                              D * Real (Signed (Data, Scale_Half
                                                + B.Byte_Count (Sub + 6)));
                        begin
                           if Vector_Q6_K then
                              declare
                                 Parameters : aliased constant Real_Array (0 .. 3) :=
                                   [Scale_1, Scale_2, Scale_3, Scale_4];
                              begin
                                 --  Preserve the two rounded binary32
                                 --  multiplications; no FMA applies here.
                                 System.Machine_Code.Asm
                                   ("vbroadcastss 0(%3), %%ymm8" & ASCII.LF
                                    & "vbroadcastss 4(%3), %%ymm9" & ASCII.LF
                                    & "vbroadcastss 8(%3), %%ymm10" & ASCII.LF
                                    & "vbroadcastss 12(%3), %%ymm11" & ASCII.LF
                                    & "movl $15, %%eax" & ASCII.LF
                                    & "vmovd %%eax, %%xmm6" & ASCII.LF
                                    & "vpbroadcastd %%xmm6, %%ymm6" & ASCII.LF
                                    & "movl $3, %%eax" & ASCII.LF
                                    & "vmovd %%eax, %%xmm7" & ASCII.LF
                                    & "vpbroadcastd %%xmm7, %%ymm7" & ASCII.LF
                                    & "movl $32, %%eax" & ASCII.LF
                                    & "vmovd %%eax, %%xmm5" & ASCII.LF
                                    & "vpbroadcastd %%xmm5, %%ymm5" & ASCII.LF
                                    & "vpmovzxbd 0(%0), %%ymm0" & ASCII.LF
                                    & "vpmovzxbd 32(%0), %%ymm1" & ASCII.LF
                                    & "vpmovzxbd 0(%1), %%ymm2" & ASCII.LF
                                    & "vpand %%ymm6, %%ymm0, %%ymm3" & ASCII.LF
                                    & "vpsrld $0, %%ymm2, %%ymm4" & ASCII.LF
                                    & "vpand %%ymm7, %%ymm4, %%ymm4" & ASCII.LF
                                    & "vpslld $4, %%ymm4, %%ymm4" & ASCII.LF
                                    & "vpaddd %%ymm4, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vpsubd %%ymm5, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vcvtdq2ps %%ymm3, %%ymm3" & ASCII.LF
                                    & "vmulps %%ymm8, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vmovups %%ymm3, 0(%2)" & ASCII.LF
                                    & "vpand %%ymm6, %%ymm1, %%ymm3" & ASCII.LF
                                    & "vpsrld $2, %%ymm2, %%ymm4" & ASCII.LF
                                    & "vpand %%ymm7, %%ymm4, %%ymm4" & ASCII.LF
                                    & "vpslld $4, %%ymm4, %%ymm4" & ASCII.LF
                                    & "vpaddd %%ymm4, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vpsubd %%ymm5, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vcvtdq2ps %%ymm3, %%ymm3" & ASCII.LF
                                    & "vmulps %%ymm9, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vmovups %%ymm3, 128(%2)" & ASCII.LF
                                    & "vpsrld $4, %%ymm0, %%ymm3" & ASCII.LF
                                    & "vpsrld $4, %%ymm2, %%ymm4" & ASCII.LF
                                    & "vpand %%ymm7, %%ymm4, %%ymm4" & ASCII.LF
                                    & "vpslld $4, %%ymm4, %%ymm4" & ASCII.LF
                                    & "vpaddd %%ymm4, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vpsubd %%ymm5, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vcvtdq2ps %%ymm3, %%ymm3" & ASCII.LF
                                    & "vmulps %%ymm10, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vmovups %%ymm3, 256(%2)" & ASCII.LF
                                    & "vpsrld $4, %%ymm1, %%ymm3" & ASCII.LF
                                    & "vpsrld $6, %%ymm2, %%ymm4" & ASCII.LF
                                    & "vpand %%ymm7, %%ymm4, %%ymm4" & ASCII.LF
                                    & "vpslld $4, %%ymm4, %%ymm4" & ASCII.LF
                                    & "vpaddd %%ymm4, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vpsubd %%ymm5, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vcvtdq2ps %%ymm3, %%ymm3" & ASCII.LF
                                    & "vmulps %%ymm11, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vmovups %%ymm3, 384(%2)" & ASCII.LF
                                    & "vpmovzxbd 8(%0), %%ymm0" & ASCII.LF
                                    & "vpmovzxbd 40(%0), %%ymm1" & ASCII.LF
                                    & "vpmovzxbd 8(%1), %%ymm2" & ASCII.LF
                                    & "vpand %%ymm6, %%ymm0, %%ymm3" & ASCII.LF
                                    & "vpsrld $0, %%ymm2, %%ymm4" & ASCII.LF
                                    & "vpand %%ymm7, %%ymm4, %%ymm4" & ASCII.LF
                                    & "vpslld $4, %%ymm4, %%ymm4" & ASCII.LF
                                    & "vpaddd %%ymm4, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vpsubd %%ymm5, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vcvtdq2ps %%ymm3, %%ymm3" & ASCII.LF
                                    & "vmulps %%ymm8, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vmovups %%ymm3, 32(%2)" & ASCII.LF
                                    & "vpand %%ymm6, %%ymm1, %%ymm3" & ASCII.LF
                                    & "vpsrld $2, %%ymm2, %%ymm4" & ASCII.LF
                                    & "vpand %%ymm7, %%ymm4, %%ymm4" & ASCII.LF
                                    & "vpslld $4, %%ymm4, %%ymm4" & ASCII.LF
                                    & "vpaddd %%ymm4, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vpsubd %%ymm5, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vcvtdq2ps %%ymm3, %%ymm3" & ASCII.LF
                                    & "vmulps %%ymm9, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vmovups %%ymm3, 160(%2)" & ASCII.LF
                                    & "vpsrld $4, %%ymm0, %%ymm3" & ASCII.LF
                                    & "vpsrld $4, %%ymm2, %%ymm4" & ASCII.LF
                                    & "vpand %%ymm7, %%ymm4, %%ymm4" & ASCII.LF
                                    & "vpslld $4, %%ymm4, %%ymm4" & ASCII.LF
                                    & "vpaddd %%ymm4, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vpsubd %%ymm5, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vcvtdq2ps %%ymm3, %%ymm3" & ASCII.LF
                                    & "vmulps %%ymm10, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vmovups %%ymm3, 288(%2)" & ASCII.LF
                                    & "vpsrld $4, %%ymm1, %%ymm3" & ASCII.LF
                                    & "vpsrld $6, %%ymm2, %%ymm4" & ASCII.LF
                                    & "vpand %%ymm7, %%ymm4, %%ymm4" & ASCII.LF
                                    & "vpslld $4, %%ymm4, %%ymm4" & ASCII.LF
                                    & "vpaddd %%ymm4, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vpsubd %%ymm5, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vcvtdq2ps %%ymm3, %%ymm3" & ASCII.LF
                                    & "vmulps %%ymm11, %%ymm3, %%ymm3" & ASCII.LF
                                    & "vmovups %%ymm3, 416(%2)" & ASCII.LF
                                    & "vzeroupper",
                                    Inputs =>
                                      [System.Address'Asm_Input ("r", Data (Data'First + Low_Run)'Address),
                                       System.Address'Asm_Input ("r", Data (Data'First + High_Run)'Address),
                                       System.Address'Asm_Input ("r", Target (Target'First + Out_Run)'Address),
                                       System.Address'Asm_Input ("r", Parameters (0)'Address)],
                                    Clobber => "ymm0, ymm1, ymm2, ymm3, ymm4, ymm5, ymm6, ymm7, "
                                      & "ymm8, ymm9, ymm10, ymm11, eax, memory",
                                    Volatile => True);
                              end;
                           else
                              --  Low nibble of the first thirty-two bytes, with the
                              --  lowest two bits of the shared byte.
                              for L in 0 .. 15 loop
                                 Target (Target'First + Out_Run + Element_Count (L)) :=
                                   Scale_1
                                   * Real (Integer
                                             (Data (Data'First + Low_Run
                                                    + B.Byte_Count (L)) and 16#0F#)
                                         + 16 * Integer
                                                    (Data (Data'First + High_Run
                                                         + B.Byte_Count (L)) and 3)
                                         - 32);
                              end loop;

                              --  Low nibble of the second thirty-two bytes.
                              for L in 0 .. 15 loop
                                 Target (Target'First + Out_Run + 32
                                       + Element_Count (L)) :=
                                   Scale_2
                                   * Real (Integer
                                             (Data (Data'First + Low_Run + 32
                                                    + B.Byte_Count (L)) and 16#0F#)
                                         + 16 * Integer
                                                    (Interfaces.Shift_Right
                                                     (Data (Data'First + High_Run
                                                            + B.Byte_Count (L)), 2)
                                                   and 3)
                                         - 32);
                              end loop;

                              --  High nibble of the first thirty-two bytes.
                              for L in 0 .. 15 loop
                                 Target (Target'First + Out_Run + 64
                                       + Element_Count (L)) :=
                                   Scale_3
                                   * Real (Integer
                                             (Interfaces.Shift_Right
                                              (Data (Data'First + Low_Run
                                                     + B.Byte_Count (L)), 4))
                                         + 16 * Integer
                                                    (Interfaces.Shift_Right
                                                     (Data (Data'First + High_Run
                                                            + B.Byte_Count (L)), 4)
                                                   and 3)
                                         - 32);
                              end loop;

                              --  High nibble of the second thirty-two bytes.
                              for L in 0 .. 15 loop
                                 Target (Target'First + Out_Run + 96
                                       + Element_Count (L)) :=
                                   Scale_4
                                   * Real (Integer
                                             (Interfaces.Shift_Right
                                              (Data (Data'First + Low_Run + 32
                                                     + B.Byte_Count (L)), 4))
                                         + 16 * Integer
                                                    (Interfaces.Shift_Right
                                                     (Data (Data'First + High_Run
                                                            + B.Byte_Count (L)), 6)
                                                   and 3)
                                         - 32);
                              end loop;
                           end if;
                        end;
                     end loop;
                  end;
               end loop;
               Ok := True;
            end;

         when G.Type_IQ2_XS =>
            --  Two hundred and fifty-six through a grid of five hundred and
            --  twelve eight-value entries. Eight sub-blocks of thirty-two,
            --  each two four-bit scales in one byte; each of four lanes reads
            --  a sixteen-bit word whose low nine bits index the grid and
            --  whose top seven name a sign pattern in the shared table. A
            --  grid entry's eight bytes are eight magnitudes.
            declare
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               D  : constant Real := Scale (Data, Offset);
               QS : constant B.Byte_Count := Offset + 2;
               SC : constant B.Byte_Count := Offset + 66;
            begin
               for IB in 0 .. 7 loop
                  declare
                     SB  : constant Interfaces.Unsigned_8 :=
                       Raw (Data, SC + B.Byte_Count (IB));
                     DB0 : constant Real :=
                       D * (0.5 + Real (Integer (SB and 16#0F#))) * 0.25;
                     DB1 : constant Real :=
                       D * (0.5 + Real (Integer
                              (Interfaces.Shift_Right (SB, 4)))) * 0.25;
                  begin
                     for L in 0 .. 3 loop
                        declare
                           Word : constant Interfaces.Unsigned_16 :=
                             Read_16 (Data,
                                      QS + B.Byte_Count (2 * (4 * IB + L)));
                           Grid : constant Interfaces.Unsigned_64 :=
                             IQ2XS_Grid (Natural (Word and 511));
                           Signs : constant Interfaces.Unsigned_8 :=
                             KSigns_IQ2XS
                               (Natural (Interfaces.Shift_Right (Word, 9)));
                           DB : constant Real := (if L / 2 = 0 then DB0
                                                  else DB1);
                           Slot : constant Element_Count :=
                             Target'First + Element_Count (IB) * 32
                             + Element_Count (L) * 8;
                        begin
                           for J in 0 .. 7 loop
                              declare
                                 GByte : constant Interfaces.Unsigned_64 :=
                                   Interfaces.Shift_Right (Grid, 8 * J)
                                   and 16#FF#;
                                 Sgn : constant Real :=
                                   (if (Signs
                                          and Interfaces.Unsigned_8 (2 ** J))
                                        /= 0
                                    then -1.0 else 1.0);
                              begin
                                 Target (Slot + Element_Count (J)) :=
                                   DB * Real (Integer (GByte)) * Sgn;
                              end;
                           end loop;
                        end;
                     end loop;
                  end;
               end loop;
               Ok := True;
            end;

         when G.Type_IQ2_S =>
            --  As IQ2_XS, but the grid is a thousand and twenty-four entries
            --  and the ninth and tenth index bits come from a high-bit byte;
            --  the signs are stored whole, a byte a lane, rather than named
            --  through the shared table.
            declare
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               D  : constant Real := Scale (Data, Offset);
               QS : constant B.Byte_Count := Offset + 2;
               QH : constant B.Byte_Count := Offset + 66;
               SC : constant B.Byte_Count := Offset + 74;
            begin
               for IB in 0 .. 7 loop
                  declare
                     SB  : constant Interfaces.Unsigned_8 :=
                       Raw (Data, SC + B.Byte_Count (IB));
                     DB0 : constant Real :=
                       D * (0.5 + Real (Integer (SB and 16#0F#))) * 0.25;
                     DB1 : constant Real :=
                       D * (0.5 + Real (Integer
                              (Interfaces.Shift_Right (SB, 4)))) * 0.25;
                     QHb : constant Interfaces.Unsigned_16 :=
                       Interfaces.Unsigned_16 (Raw (Data, QH + B.Byte_Count (IB)));
                  begin
                     for L in 0 .. 3 loop
                        declare
                           Low : constant Interfaces.Unsigned_16 :=
                             Interfaces.Unsigned_16
                               (Raw (Data, QS + B.Byte_Count (4 * IB + L)));
                           High : constant Interfaces.Unsigned_16 :=
                             Interfaces.Shift_Left (QHb, 8 - 2 * L) and 16#300#;
                           Grid : constant Interfaces.Unsigned_64 :=
                             IQ2S_Grid (Natural (Low or High));
                           Signs : constant Interfaces.Unsigned_8 :=
                             Raw (Data,
                                  QS + B.Byte_Count (32 + 4 * IB + L));
                           DB : constant Real := (if L / 2 = 0 then DB0
                                                  else DB1);
                           Slot : constant Element_Count :=
                             Target'First + Element_Count (IB) * 32
                             + Element_Count (L) * 8;
                        begin
                           for J in 0 .. 7 loop
                              declare
                                 GByte : constant Interfaces.Unsigned_64 :=
                                   Interfaces.Shift_Right (Grid, 8 * J)
                                   and 16#FF#;
                                 Sgn : constant Real :=
                                   (if (Signs
                                          and Interfaces.Unsigned_8 (2 ** J))
                                        /= 0
                                    then -1.0 else 1.0);
                              begin
                                 Target (Slot + Element_Count (J)) :=
                                   DB * Real (Integer (GByte)) * Sgn;
                              end;
                           end loop;
                        end;
                     end loop;
                  end;
               end loop;
               Ok := True;
            end;

         when G.Type_IQ3_XXS =>
            --  Eight sub-blocks of thirty-two. The first sixty-four bytes are
            --  grid indices, two a lane into a two-hundred-and-fifty-six-entry
            --  four-value grid; the last thirty-two hold, four bytes a
            --  sub-block, a scale in the top four bits and four seven-bit sign
            --  indices below it.
            declare
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               D  : constant Real := Scale (Data, Offset);
               QS : constant B.Byte_Count := Offset + 2;
               SS : constant B.Byte_Count := Offset + 66;
            begin
               for IB in 0 .. 7 loop
                  declare
                     Aux : constant Interfaces.Unsigned_32 :=
                       Read_32 (Data, SS + B.Byte_Count (4 * IB));
                     DB : constant Real :=
                       D * (0.5 + Real (Integer
                              (Interfaces.Shift_Right (Aux, 28)))) * 0.5;
                  begin
                     for L in 0 .. 3 loop
                        declare
                           Signs : constant Interfaces.Unsigned_8 :=
                             KSigns_IQ2XS
                               (Natural (Interfaces.Shift_Right (Aux, 7 * L)
                                         and 127));
                           G1 : constant Interfaces.Unsigned_32 :=
                             IQ3XXS_Grid
                               (Natural (Raw (Data,
                                  QS + B.Byte_Count (8 * IB + 2 * L))));
                           G2 : constant Interfaces.Unsigned_32 :=
                             IQ3XXS_Grid
                               (Natural (Raw (Data,
                                  QS + B.Byte_Count (8 * IB + 2 * L + 1))));
                           Slot : constant Element_Count :=
                             Target'First + Element_Count (IB) * 32
                             + Element_Count (L) * 8;
                        begin
                           for J in 0 .. 3 loop
                              declare
                                 B1 : constant Interfaces.Unsigned_32 :=
                                   Interfaces.Shift_Right (G1, 8 * J)
                                   and 16#FF#;
                                 B2 : constant Interfaces.Unsigned_32 :=
                                   Interfaces.Shift_Right (G2, 8 * J)
                                   and 16#FF#;
                                 S1 : constant Real :=
                                   (if (Signs
                                          and Interfaces.Unsigned_8 (2 ** J))
                                        /= 0
                                    then -1.0 else 1.0);
                                 S2 : constant Real :=
                                   (if (Signs and
                                          Interfaces.Unsigned_8 (2 ** (J + 4)))
                                        /= 0
                                    then -1.0 else 1.0);
                              begin
                                 Target (Slot + Element_Count (J)) :=
                                   DB * Real (Integer (B1)) * S1;
                                 Target (Slot + Element_Count (J) + 4) :=
                                   DB * Real (Integer (B2)) * S2;
                              end;
                           end loop;
                        end;
                     end loop;
                  end;
               end loop;
               Ok := True;
            end;

         when G.Type_IQ1_S =>
            --  A grid of signed values, no sign bytes: eight sub-blocks of
            --  thirty-two, each with a three-bit scale and a sign of the
            --  small offset that stands in for a third grid value, both in a
            --  sixteen-bit high-bit word; the low eight index bits are a byte
            --  a lane, the high three come from that same word.
            declare
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               D  : constant Real := Scale (Data, Offset);
               QS : constant B.Byte_Count := Offset + 2;
               QH : constant B.Byte_Count := Offset + 34;
            begin
               for IB in 0 .. 7 loop
                  declare
                     QHw : constant Interfaces.Unsigned_16 :=
                       Read_16 (Data, QH + B.Byte_Count (2 * IB));
                     DL : constant Real :=
                       D * Real (2 * Integer
                              (Interfaces.Shift_Right (QHw, 12) and 7) + 1);
                     Delta_V : constant Real :=
                       (if (QHw and 16#8000#) /= 0 then -0.125 else 0.125);
                  begin
                     for L in 0 .. 3 loop
                        declare
                           Idx : constant Natural :=
                             Natural (Raw (Data,
                               QS + B.Byte_Count (4 * IB + L)))
                             + Natural (Interfaces.Shift_Left
                                 (Interfaces.Shift_Right (QHw, 3 * L) and 7, 8));
                           Grid : constant Interfaces.Unsigned_64 :=
                             IQ1S_Grid (Idx);
                           Slot : constant Element_Count :=
                             Target'First + Element_Count (IB) * 32
                             + Element_Count (L) * 8;
                        begin
                           for J in 0 .. 7 loop
                              declare
                                 SB : constant Interfaces.Unsigned_64 :=
                                   Interfaces.Shift_Right (Grid, 8 * J)
                                   and 16#FF#;
                                 GV : constant Integer :=
                                   (if SB < 128 then Integer (SB)
                                    else Integer (SB) - 256);
                              begin
                                 Target (Slot + Element_Count (J)) :=
                                   DL * (Real (GV) + Delta_V);
                              end;
                           end loop;
                        end;
                     end loop;
                  end;
               end loop;
               Ok := True;
            end;

         when G.Type_IQ1_M =>
            --  Like IQ1_S, but the super-block scale is not a field of its
            --  own: it is a half spread four bits at a time across the four
            --  scale words, and each sub-block carries two three-bit scales
            --  and, in a byte of high bits, two more index bits and the sign
            --  of the offset for each of its two halves.
            declare
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               SC0 : constant Interfaces.Unsigned_16 :=
                 Read_16 (Data, Offset + 48);
               SC1 : constant Interfaces.Unsigned_16 :=
                 Read_16 (Data, Offset + 50);
               SC2 : constant Interfaces.Unsigned_16 :=
                 Read_16 (Data, Offset + 52);
               SC3 : constant Interfaces.Unsigned_16 :=
                 Read_16 (Data, Offset + 54);
               Bits : constant Interfaces.Unsigned_16 :=
                 Interfaces.Shift_Right (SC0, 12)
                 or (Interfaces.Shift_Right (SC1, 8) and 16#00F0#)
                 or (Interfaces.Shift_Right (SC2, 4) and 16#0F00#)
                 or (SC3 and 16#F000#);
               D  : constant Real := N.To_Real (N.Half (Bits));
               QS : constant B.Byte_Count := Offset;
               QH : constant B.Byte_Count := Offset + 32;

               function Scale_Word (Half : Natural) return Interfaces.Unsigned_16
               is (case Half is
                     when 0 => SC0, when 1 => SC1,
                     when 2 => SC2, when others => SC3);
            begin
               for IB in 0 .. 7 loop
                  declare
                     SW  : constant Interfaces.Unsigned_16 :=
                       Scale_Word (IB / 2);
                     Sh  : constant Natural := 6 * (IB mod 2);
                     DL1 : constant Real :=
                       D * Real (2 * Integer
                              (Interfaces.Shift_Right (SW, Sh) and 7) + 1);
                     DL2 : constant Real :=
                       D * Real (2 * Integer
                              (Interfaces.Shift_Right (SW, Sh + 3) and 7) + 1);
                     QH0 : constant Interfaces.Unsigned_16 :=
                       Interfaces.Unsigned_16
                         (Raw (Data, QH + B.Byte_Count (2 * IB)));
                     QH1 : constant Interfaces.Unsigned_16 :=
                       Interfaces.Unsigned_16
                         (Raw (Data, QH + B.Byte_Count (2 * IB + 1)));

                     function Lane_Index (L : Natural) return Natural is
                        Low  : constant Interfaces.Unsigned_16 :=
                          Interfaces.Unsigned_16
                            (Raw (Data, QS + B.Byte_Count (4 * IB + L)));
                        High : constant Interfaces.Unsigned_16 :=
                          (case L is
                             when 0 =>
                               Interfaces.Shift_Left (QH0, 8) and 16#700#,
                             when 1 =>
                               Interfaces.Shift_Left (QH0, 4) and 16#700#,
                             when 2 =>
                               Interfaces.Shift_Left (QH1, 8) and 16#700#,
                             when others =>
                               Interfaces.Shift_Left (QH1, 4) and 16#700#);
                     begin
                        return Natural (Low or High);
                     end Lane_Index;

                     function Lane_Delta (L : Natural) return Real
                     is (case L is
                           when 0 =>
                             (if (QH0 and 16#08#) /= 0 then -0.125 else 0.125),
                           when 1 =>
                             (if (QH0 and 16#80#) /= 0 then -0.125 else 0.125),
                           when 2 =>
                             (if (QH1 and 16#08#) /= 0 then -0.125 else 0.125),
                           when others =>
                             (if (QH1 and 16#80#) /= 0 then -0.125 else 0.125));
                  begin
                     for L in 0 .. 3 loop
                        declare
                           Grid : constant Interfaces.Unsigned_64 :=
                             IQ1S_Grid (Lane_Index (L));
                           DL : constant Real := (if L < 2 then DL1 else DL2);
                           Delta_V : constant Real := Lane_Delta (L);
                           Slot : constant Element_Count :=
                             Target'First + Element_Count (IB) * 32
                             + Element_Count (L) * 8;
                        begin
                           for J in 0 .. 7 loop
                              declare
                                 SB : constant Interfaces.Unsigned_64 :=
                                   Interfaces.Shift_Right (Grid, 8 * J)
                                   and 16#FF#;
                                 GV : constant Integer :=
                                   (if SB < 128 then Integer (SB)
                                    else Integer (SB) - 256);
                              begin
                                 Target (Slot + Element_Count (J)) :=
                                   DL * (Real (GV) + Delta_V);
                              end;
                           end loop;
                        end;
                     end loop;
                  end;
               end loop;
               Ok := True;
            end;

         when G.Type_TQ1_0 =>
            --  Two hundred and fifty-six ternary weights in fifty-four
            --  bytes: forty-eight holding five apiece, four holding four,
            --  then the half-precision scale. A byte is a base-three number
            --  scaled up to fill the byte, so its n-th digit is read by
            --  multiplying by three to the n -- wrapping at the byte, which
            --  drops the digits above -- and taking the top of the product
            --  by three. The elements run a digit at a time across a run of
            --  bytes: thirty-two bytes, then sixteen, then the four.
            declare
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               D : constant Real := Scale (Data, Offset + 52);

               Powers : constant array (0 .. 4) of Interfaces.Unsigned_8 :=
                 [1, 3, 9, 27, 81];

               Slot : Element_Count := Target'First;

               procedure Digits_Of
                 (First : B.Byte_Count; Bytes : Natural; Places : Natural)
               is
               begin
                  for Place in 0 .. Places - 1 loop
                     for M in 0 .. Bytes - 1 loop
                        declare
                           Q : constant Interfaces.Unsigned_8 :=
                             Raw (Data, Offset + First + B.Byte_Count (M))
                             * Powers (Place);
                           Trit : constant Integer :=
                             Integer
                               (Interfaces.Shift_Right
                                  (Interfaces.Unsigned_16 (Q) * 3, 8));
                        begin
                           Target (Slot) := Real (Trit - 1) * D;
                           Slot := Slot + 1;
                        end;
                     end loop;
                  end loop;
               end Digits_Of;
            begin
               Digits_Of (0, 32, 5);
               Digits_Of (32, 16, 5);
               Digits_Of (48, 4, 4);
               Ok := True;
            end;

         when G.Type_TQ2_0 =>
            --  Two hundred and fifty-six ternary weights in sixty-six bytes:
            --  sixty-four of two-bit fields, then the scale. Each run of
            --  thirty-two bytes gives a hundred and twenty-eight elements,
            --  the lowest field of every byte first, then the next.
            declare
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               D : constant Real := Scale (Data, Offset + 64);
            begin
               for Run in 0 .. 1 loop
                  for Field in 0 .. 3 loop
                     for M in 0 .. 31 loop
                        declare
                           Q : constant Integer :=
                             Integer
                               (Interfaces.Shift_Right
                                  (Raw (Data,
                                        Offset + B.Byte_Count (Run * 32 + M)),
                                   2 * Field)
                                and 3);
                        begin
                           Target (Target'First
                                   + Element_Count (Run * 128 + Field * 32
                                                    + M)) :=
                             Real (Q - 1) * D;
                        end;
                     end loop;
                  end loop;
               end loop;
               Ok := True;
            end;

         when G.Type_Q1_0 =>
            --  A hundred and twenty-eight elements, one bit each after the
            --  scale, the lowest bit of a byte first: a set bit is the
            --  scale and a clear one its negation.
            declare
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               D : constant Real := Scale (Data, Offset);
            begin
               for J in 0 .. 127 loop
                  Target (Target'First + Element_Count (J)) :=
                    (if (Interfaces.Shift_Right
                           (Raw (Data, Offset + 2 + B.Byte_Count (J / 8)),
                            J mod 8) and 1) = 1
                     then D else -D);
               end loop;
               Ok := True;
            end;

         when G.Type_Q2_0 =>
            --  Sixty-four elements, two bits each after the scale, the
            --  lowest field of a byte first, standing for minus one, nought,
            --  one and two.
            declare
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               D : constant Real := Scale (Data, Offset);
            begin
               for J in 0 .. 63 loop
                  Target (Target'First + Element_Count (J)) :=
                    Real (Integer
                            (Interfaces.Shift_Right
                               (Raw (Data, Offset + 2 + B.Byte_Count (J / 4)),
                                2 * (J mod 4))
                             and 3) - 1) * D;
               end loop;
               Ok := True;
            end;

         when G.Type_NVFP4 =>
            --  Sixty-four elements as four runs of sixteen: four scale
            --  bytes, then thirty-two of nibbles, eight to a run, the low
            --  nibble of byte j element j of its run and the high nibble
            --  element j plus eight. The values are MXFP4's, doubled as the
            --  table holds them; a scale is an unsigned E4M3 float -- four
            --  bits of exponent biased by seven, three of mantissa, the top
            --  bit unread, nought and 16#7F# meaning zero -- and halved,
            --  which takes the doubling back out.
            declare
               pragma Suppress (Index_Check);
               pragma Suppress (Range_Check);
               pragma Suppress (Overflow_Check);

               function Run_Scale (Byte : Interfaces.Unsigned_8) return Real
               is
                  Exponent : constant Integer :=
                    Integer (Interfaces.Shift_Right (Byte, 3) and 16#0F#);
                  Mantissa : constant Integer := Integer (Byte and 7);
               begin
                  if Byte = 0 or else Byte = 16#7F# then
                     return 0.0;
                  elsif Exponent = 0 then
                     return Real (Mantissa) * 2.0 ** (-9) * 0.5;
                  else
                     return (1.0 + Real (Mantissa) / 8.0)
                            * 2.0 ** (Exponent - 7) * 0.5;
                  end if;
               end Run_Scale;
            begin
               for Run in 0 .. 3 loop
                  declare
                     D : constant Real :=
                       Run_Scale (Raw (Data, Offset + B.Byte_Count (Run)));
                  begin
                     for J in 0 .. 7 loop
                        declare
                           Packed : constant Interfaces.Unsigned_8 :=
                             Raw (Data,
                                  Offset + 4 + B.Byte_Count (Run * 8 + J));
                           Slot : constant Element_Count :=
                             Target'First + Element_Count (Run * 16 + J);
                        begin
                           Target (Slot) :=
                             Real (Fours (Integer (Packed and 16#0F#))) * D;
                           Target (Slot + 8) :=
                             Real (Fours (Integer
                                            (Interfaces.Shift_Right
                                               (Packed, 4)))) * D;
                        end;
                     end loop;
                  end;
               end loop;
               Ok := True;
            end;

         when others =>
            Ok := False;
      end case;

      pragma Assert (Super = 256);
   end Decode_One;
   ------------------
   -- Decode_Span --
   ------------------

   procedure Decode_Span
     (Format : G.Tensor_Type;
      Data   : B.Byte_Array;
      Offset : B.Byte_Count;
      Count  : Element_Count;
      Width  : B.Byte_Count;
      Per    : Element_Count;
      Target : out Real_Array;
      Ok     : out Boolean)
   is
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Overflow_Check);

      Slot : Element_Count := Target'First;
      Step : B.Byte_Count := Offset;
   begin
      Ok := False;

      for Block in 1 .. Count loop
         --  Straight into the destination. This used to decode into a
         --  scratch block and copy 256 elements out of it, which was the
         --  whole of the difference between this path and the formats
         --  unpacked inline.
         Decode_One (Format, Data, Step, Target (Slot .. Slot + Per - 1), Ok);
         exit when not Ok;
         Slot := Slot + Per;
         Step := Step + Width;
      end loop;
   end Decode_Span;

end Model_Runner.Quantization.Decoders;
