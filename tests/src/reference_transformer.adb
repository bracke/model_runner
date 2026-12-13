with Ada.Numerics.Generic_Elementary_Functions;
with Ada.Unchecked_Deallocation;

with Model_Runner.Errors;
with Model_Runner.Numerics;

package body Reference_Transformer is

   use type Interfaces.Unsigned_32;
   use type Interfaces.Unsigned_64;
   use type Model_Runner.Bytes.Byte_Count;

   package B renames Model_Runner.Bytes;
   package Containers renames Model_Runner.GGUF.Containers;
   package Functions is
     new Ada.Numerics.Generic_Elementary_Functions (Long_Float);

   --  A row rounded to four bits an element in blocks of thirty-two, as
   --  the spec describes: what a value becomes when the engine's nibble
   --  cache keeps it and hands it back.
   procedure Round_To_Nibbles (Row : in out Real_Vector) is
      Block : constant := 32;
      Offset : Natural := Row'First;
   begin
      while Offset <= Row'Last loop
         declare
            Last    : constant Natural := Natural'Min (Row'Last, Offset + Block - 1);
            Largest : Long_Float := 0.0;
            Signed  : Long_Float := 0.0;
            Scale   : Long_Float;
         begin
            for Index in Offset .. Last loop
               if abs Row (Index) > Largest then
                  Largest := abs Row (Index);
                  Signed := Row (Index);
               end if;
            end loop;
            Scale := Signed / (-8.0);
            for Index in Offset .. Last loop
               declare
                  Level : constant Long_Float :=
                    (if Scale /= 0.0
                     then Long_Float'Floor (Row (Index) / Scale + 8.5)
                     else 8.0);
                  Held : constant Long_Float :=
                    Long_Float'Max (0.0, Long_Float'Min (15.0, Level));
               begin
                  Row (Index) := (Held - 8.0) * Scale;
               end;
            end loop;
            Offset := Last + 1;
         end;
      end loop;
   end Round_To_Nibbles;

   --  A row rounded to a signed byte an element with the row's one scale,
   --  as the spec describes: what a value becomes when the engine's byte
   --  cache keeps it and hands it back.
   procedure Round_To_Bytes (Row : in out Real_Vector) is
      Largest : Long_Float := 0.0;
      Scale   : Long_Float;
   begin
      for Value of Row loop
         Largest := Long_Float'Max (Largest, abs Value);
      end loop;
      Scale := (if Largest > 0.0 then Largest / 127.0 else 1.0);
      for Index in Row'Range loop
         declare
            Step : constant Long_Float := Long_Float'Rounding (Row (Index) / Scale);
            Held : constant Long_Float :=
              Long_Float'Max (-127.0, Long_Float'Min (127.0, Step));
         begin
            Row (Index) := Held * Scale;
         end;
      end loop;
   end Round_To_Bytes;

   --  A row rounded arithmetically to OCP E4M3FN. This intentionally does
   --  not call the engine's codec: it is the independent reference used to
   --  check mixed key and value cache formats.
   procedure Round_To_E4M3 (Row : in out Real_Vector) is
      function Nearest_Even (Value : Long_Float) return Natural is
         Below : constant Long_Float := Long_Float'Floor (Value);
         Whole : constant Natural := Natural (Below);
         Part  : constant Long_Float := Value - Below;
      begin
         return Whole
           + (if Part > 0.5
                or else (Part = 0.5 and then Whole mod 2 = 1)
              then 1 else 0);
      end Nearest_Even;
   begin
      for Index in Row'Range loop
         declare
            Negative  : constant Boolean := Row (Index) < 0.0;
            Magnitude : constant Long_Float := abs Row (Index);
            Rounded   : Long_Float;
         begin
            if Magnitude = 0.0 then
               Rounded := 0.0;
            elsif Magnitude >= 448.0 then
               Rounded := 448.0;
            else
               declare
                  Power  : Integer := 0;
                  Scaled : Long_Float := Magnitude;
               begin
                  while Scaled >= 2.0 loop
                     Scaled := Scaled / 2.0;
                     Power := Power + 1;
                  end loop;
                  while Scaled < 1.0 loop
                     Scaled := Scaled * 2.0;
                     Power := Power - 1;
                  end loop;

                  if Power < -6 then
                     Rounded := Long_Float (Nearest_Even (Magnitude * 512.0))
                       / 512.0;
                  else
                     declare
                        Step : constant Long_Float := 2.0 ** (Power - 3);
                        Q    : constant Natural :=
                          Nearest_Even (Magnitude / Step);
                     begin
                        Rounded := Long_Float'Min
                          (448.0, Long_Float (Q) * Step);
                     end;
                  end if;
               end;
            end if;
            Row (Index) := (if Negative then -Rounded else Rounded);
         end;
      end loop;
   end Round_To_E4M3;

   --  A row rounded as one side's rounding says.
   procedure Round_As (Row : in out Real_Vector; How : Cache_Rounding) is
   begin
      case How is
         when Unrounded  => null;
         when To_Bytes   => Round_To_Bytes (Row);
         when To_E4M3    => Round_To_E4M3 (Row);
         when To_Nibbles => Round_To_Nibbles (Row);
      end case;
   end Round_As;

   procedure Free_Matrix is
     new Ada.Unchecked_Deallocation (Matrix, Matrix_Access);
   procedure Free_Vector is
     new Ada.Unchecked_Deallocation (Real_Vector, Vector_Access);
   procedure Free_Layers is
     new Ada.Unchecked_Deallocation (Layer_Array, Layer_Array_Access);

   -------------------
   -- Decode_Float --
   -------------------

   function Decode_Float
     (Image  : B.Byte_Array;
      Offset : Interfaces.Unsigned_64) return Long_Float
   is
      Base : constant B.Byte_Count := Image'First + B.Byte_Count (Offset);
      Raw  : Interfaces.Unsigned_32 := 0;
   begin
      --  Assemble the little-endian word by hand rather than reusing the
      --  engine's primitive decoding, so that a decoding mistake cannot be
      --  common to both implementations.
      for Index in reverse 0 .. 3 loop
         Raw := Interfaces.Shift_Left (Raw, 8)
           + Interfaces.Unsigned_32 (Image (Base + B.Byte_Count (Index)));
      end loop;

      declare
         Sign     : constant Long_Float :=
           (if (Raw and 16#8000_0000#) /= 0 then -1.0 else 1.0);
         Exponent : constant Integer :=
           Integer (Interfaces.Shift_Right (Raw, 23) and 16#FF#);
         Mantissa : constant Interfaces.Unsigned_32 := Raw and 16#7F_FFFF#;
      begin
         --  Reconstruct the value arithmetically from its fields. This is the
         --  definition of binary32 rather than a reinterpretation of the host
         --  representation, which is what makes it an independent decode.
         if Exponent = 0 then
            if Mantissa = 0 then
               return Sign * 0.0;
            end if;
            return Sign * Long_Float (Mantissa) * 2.0 ** (-149);
         elsif Exponent = 16#FF# then
            --  The synthetic models carry no non-finite weights; report a zero
            --  rather than inventing an infinity the comparison cannot use.
            return 0.0;
         else
            return Sign
              * (1.0 + Long_Float (Mantissa) / 8_388_608.0)
              * 2.0 ** (Exponent - 127);
         end if;
      end;
   end Decode_Float;

   --  Decode one Q8_0 element, independently of the engine.
   --
   --  The layout says: thirty-two elements to a block of thirty-four bytes,
   --  a half-precision scale first, then one signed byte each. This works the
   --  half out arithmetically from its sign, exponent and mantissa rather than
   --  reusing the engine's conversion, so a fault in that conversion cannot
   --  hide by being made twice.
   function Decode_Q8_0
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is

      Block  : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64 (Index / 32);
      Within : constant Natural := Index mod 32;
      At_Block : constant Interfaces.Unsigned_64 := Base + Block * 34;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      Raw_Half : constant Natural :=
        Byte_At (At_Block) + 256 * Byte_At (At_Block + 1);

      Sign     : constant Long_Float :=
        (if Raw_Half >= 16#8000# then -1.0 else 1.0);
      Exponent : constant Integer := (Raw_Half / 1024) mod 32;
      Mantissa : constant Integer := Raw_Half mod 1024;

      Scale : Long_Float;

      Quant : constant Integer :=
        (if Byte_At (At_Block + 2 + Interfaces.Unsigned_64 (Within)) < 128
         then Byte_At (At_Block + 2 + Interfaces.Unsigned_64 (Within))
         else Byte_At (At_Block + 2 + Interfaces.Unsigned_64 (Within)) - 256);
   begin
      if Exponent = 0 then
         --  Subnormal, or zero when the mantissa is zero too.
         Scale := Sign * Long_Float (Mantissa) * (2.0 ** (-24));
      elsif Exponent = 31 then
         --  Infinity or not-a-number; a fixture never contains one, and
         --  answering zero keeps this from inventing a value.
         Scale := 0.0;
      else
         Scale :=
           Sign * (1.0 + Long_Float (Mantissa) / 1024.0)
           * (2.0 ** (Exponent - 15));
      end if;

      return Scale * Long_Float (Quant);
   end Decode_Q8_0;

   --  Decode one half-precision element, independently of the engine.
   --
   --  Five exponent bits biased by fifteen and ten of mantissa, worked out
   --  from the fields the way the Q8_0 decoder does its scale.
   function Decode_Half
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64) return Long_Float
   is
      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      Raw      : constant Natural := Byte_At (Base) + 256 * Byte_At (Base + 1);
      Sign     : constant Long_Float :=
        (if Raw >= 16#8000# then -1.0 else 1.0);
      Exponent : constant Integer := (Raw / 1024) mod 32;
      Mantissa : constant Integer := Raw mod 1024;
   begin
      if Exponent = 0 then
         return Sign * Long_Float (Mantissa) * (2.0 ** (-24));
      elsif Exponent = 31 then
         return 0.0;
      else
         return Sign * (1.0 + Long_Float (Mantissa) / 1024.0)
           * (2.0 ** (Exponent - 15));
      end if;
   end Decode_Half;

   --  Decode one BF16 element, independently of the engine.
   --
   --  A brain float is the top half of a binary32: the same sign and
   --  exponent, and seven mantissa bits where binary32 has twenty-three.
   --  Worked out from those fields rather than by shifting into a float,
   --  which is what the engine does.
   function Decode_BF16
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64) return Long_Float
   is
      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      Raw      : constant Natural := Byte_At (Base) + 256 * Byte_At (Base + 1);
      Sign     : constant Long_Float :=
        (if Raw >= 16#8000# then -1.0 else 1.0);
      Exponent : constant Integer := (Raw / 128) mod 256;
      Mantissa : constant Integer := Raw mod 128;
   begin
      if Exponent = 0 then
         return Sign * Long_Float (Mantissa) * (2.0 ** (-133));
      elsif Exponent = 255 then
         return 0.0;
      else
         return Sign * (1.0 + Long_Float (Mantissa) / 128.0)
           * (2.0 ** (Exponent - 127));
      end if;
   end Decode_BF16;

   --  Decode one four-bit element, independently of the engine.
   --
   --  Thirty-two to a block: a half-precision scale, then for Q4_1 a
   --  half-precision minimum, then sixteen bytes in which element j is the
   --  low nibble and element j + 16 the high one. Q4_0 centres the level on
   --  eight; Q4_1 lifts it from the minimum.
   function Decode_Four_Bit
     (Image   : Model_Runner.Bytes.Byte_Array;
      Base    : Interfaces.Unsigned_64;
      Index   : Natural;
      Centred : Boolean) return Long_Float
   is
      Width  : constant Interfaces.Unsigned_64 := (if Centred then 18 else 20);
      Block  : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64 (Index / 32);
      Within : constant Natural := Index mod 32;

      At_Block : constant Interfaces.Unsigned_64 := Base + Block * Width;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      function Half_At (Offset : Interfaces.Unsigned_64) return Long_Float is
         Raw      : constant Natural :=
           Byte_At (Offset) + 256 * Byte_At (Offset + 1);
         Sign     : constant Long_Float :=
           (if Raw >= 16#8000# then -1.0 else 1.0);
         Exponent : constant Integer := (Raw / 1024) mod 32;
         Mantissa : constant Integer := Raw mod 1024;
      begin
         if Exponent = 0 then
            return Sign * Long_Float (Mantissa) * (2.0 ** (-24));
         elsif Exponent = 31 then
            return 0.0;
         else
            return Sign * (1.0 + Long_Float (Mantissa) / 1024.0)
              * (2.0 ** (Exponent - 15));
         end if;
      end Half_At;

      Scale   : constant Long_Float := Half_At (At_Block);
      Lowest  : constant Long_Float :=
        (if Centred then 0.0 else Half_At (At_Block + 2));
      Quants  : constant Interfaces.Unsigned_64 :=
        At_Block + (if Centred then 2 else 4);

      Packed  : constant Natural :=
        Byte_At (Quants + Interfaces.Unsigned_64 (Within mod 16));
      Level   : constant Natural :=
        (if Within < 16 then Packed mod 16 else Packed / 16);
   begin
      if Centred then
         return Scale * Long_Float (Level - 8);
      else
         return Scale * Long_Float (Level) + Lowest;
      end if;
   end Decode_Four_Bit;

   --  Decode one five-bit element, independently of the engine.
   --
   --  Thirty-two to a block: a half-precision scale, for Q5_1 a
   --  half-precision minimum, then four bytes read as one thirty-two bit
   --  word in which bit j is the fifth bit of element j, then sixteen bytes
   --  of nibbles. Q5_0 centres the level on sixteen; Q5_1 lifts it.
   function Decode_Five_Bit
     (Image   : Model_Runner.Bytes.Byte_Array;
      Base    : Interfaces.Unsigned_64;
      Index   : Natural;
      Centred : Boolean) return Long_Float
   is
      Width  : constant Interfaces.Unsigned_64 := (if Centred then 22 else 24);
      Block  : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64 (Index / 32);
      Within : constant Natural := Index mod 32;

      At_Block : constant Interfaces.Unsigned_64 := Base + Block * Width;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      function Half_At (Offset : Interfaces.Unsigned_64) return Long_Float is
         Raw      : constant Natural :=
           Byte_At (Offset) + 256 * Byte_At (Offset + 1);
         Sign     : constant Long_Float :=
           (if Raw >= 16#8000# then -1.0 else 1.0);
         Exponent : constant Integer := (Raw / 1024) mod 32;
         Mantissa : constant Integer := Raw mod 1024;
      begin
         if Exponent = 0 then
            return Sign * Long_Float (Mantissa) * (2.0 ** (-24));
         elsif Exponent = 31 then
            return 0.0;
         else
            return Sign * (1.0 + Long_Float (Mantissa) / 1024.0)
              * (2.0 ** (Exponent - 15));
         end if;
      end Half_At;

      Scale  : constant Long_Float := Half_At (At_Block);
      Lowest : constant Long_Float :=
        (if Centred then 0.0 else Half_At (At_Block + 2));

      Fifths_At : constant Interfaces.Unsigned_64 :=
        At_Block + (if Centred then 2 else 4);
      Quants_At : constant Interfaces.Unsigned_64 :=
        At_Block + (if Centred then 6 else 8);

      Word : constant Natural :=
        Byte_At (Fifths_At)
        + 256 * Byte_At (Fifths_At + 1)
        + 65_536 * Byte_At (Fifths_At + 2);
      Top  : constant Natural := Byte_At (Fifths_At + 3);

      --  Bit j of the word, taking the fourth byte separately so that this
      --  needs no thirty-two bit arithmetic.
      function Fifth (Position : Natural) return Natural
      is (if Position < 24
          then (Word / (2 ** Position)) mod 2
          else (Top / (2 ** (Position - 24))) mod 2);

      Packed : constant Natural :=
        Byte_At (Quants_At + Interfaces.Unsigned_64 (Within mod 16));
      Level  : constant Natural :=
        (if Within < 16 then Packed mod 16 else Packed / 16)
        + 16 * Fifth (Within);
   begin
      if Centred then
         return Scale * Long_Float (Level - 16);
      else
         return Scale * Long_Float (Level) + Lowest;
      end if;
   end Decode_Five_Bit;

   --  Decode one Q3_K element, independently of the engine.
   --
   --  Three bits in two pieces: the low two packed four to a byte as in the
   --  two-bit format, the third in a mask of thirty-two bytes whose bit for
   --  a sub-block is set when the level is zero or above -- its absence is
   --  what takes four away. Sixteen six-bit signed scales, stored biased by
   --  thirty-two across twelve bytes.
   function Decode_Q3_K
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      Block  : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64 (Index / 256);
      Within : constant Natural := Index mod 256;

      Half   : constant Natural := Within / 128;
      Rest   : constant Natural := Within mod 128;
      Group  : constant Natural := Rest / 32;
      Upper  : constant Natural := (Rest mod 32) / 16;
      In_Sub : constant Natural := Within mod 16;
      Sub    : constant Natural := Half * 8 + Group * 2 + Upper;

      At_Block : constant Interfaces.Unsigned_64 := Base + Block * 110;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      Scales : constant Interfaces.Unsigned_64 := At_Block + 96;
      Place  : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64 (Sub mod 4);
      Nibble : constant Interfaces.Unsigned_64 :=
        (if (Sub / 4) mod 2 = 0 then Place else Place + 4);

      Low_Bits : constant Natural :=
        (if Sub / 4 < 2
         then Byte_At (Scales + Nibble) mod 16
         else Byte_At (Scales + Nibble) / 16);
      Top_Bits : constant Natural :=
        (Byte_At (Scales + Place + 8) / (2 ** (2 * (Sub / 4)))) mod 4;
      Factor   : constant Integer := Low_Bits + 16 * Top_Bits - 32;

      From : constant Interfaces.Unsigned_64 :=
        At_Block + 32 + Interfaces.Unsigned_64 (Half * 32 + Upper * 16)
        + Interfaces.Unsigned_64 (In_Sub);
      Mask_At : constant Interfaces.Unsigned_64 :=
        At_Block + Interfaces.Unsigned_64 (Upper * 16)
        + Interfaces.Unsigned_64 (In_Sub);

      Low    : constant Natural := (Byte_At (From) / (2 ** (2 * Group))) mod 4;
      Lifted : constant Boolean :=
        (Byte_At (Mask_At) / (2 ** (Half * 4 + Group))) mod 2 = 1;
      Level  : constant Integer := (if Lifted then Low else Low - 4);

      Raw      : constant Natural := Byte_At (At_Block + 108)
        + 256 * Byte_At (At_Block + 109);
      Sign     : constant Long_Float :=
        (if Raw >= 16#8000# then -1.0 else 1.0);
      Exponent : constant Integer := (Raw / 1024) mod 32;
      Mantissa : constant Integer := Raw mod 1024;
      D        : Long_Float;
   begin
      if Exponent = 0 then
         D := Sign * Long_Float (Mantissa) * (2.0 ** (-24));
      elsif Exponent = 31 then
         D := 0.0;
      else
         D := Sign * (1.0 + Long_Float (Mantissa) / 1024.0)
           * (2.0 ** (Exponent - 15));
      end if;

      return D * Long_Float (Factor) * Long_Float (Level);
   end Decode_Q3_K;

   --  Decode one Q5_K element, independently of the engine.
   --
   --  Q4_K's shape with a bit kept aside: two half-precision factors, twelve
   --  bytes of six-bit scales and minimums, thirty-two bytes in which bit
   --  2g of byte L is the fifth bit of element 64g + L and bit 2g + 1 the
   --  fifth of element 64g + 32 + L, then a hundred and twenty-eight bytes
   --  of nibbles paired the way Q4_K pairs them.
   function Decode_Q5_K
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      Block  : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64 (Index / 256);
      Within : constant Natural := Index mod 256;
      Sub    : constant Natural := Within / 32;
      In_Sub : constant Natural := Within mod 32;
      Group  : constant Natural := Sub / 2;
      Upper  : constant Natural := Sub mod 2;

      At_Block : constant Interfaces.Unsigned_64 := Base + Block * 176;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      function Half_At (Offset : Interfaces.Unsigned_64) return Long_Float is
         Raw      : constant Natural :=
           Byte_At (Offset) + 256 * Byte_At (Offset + 1);
         Sign     : constant Long_Float :=
           (if Raw >= 16#8000# then -1.0 else 1.0);
         Exponent : constant Integer := (Raw / 1024) mod 32;
         Mantissa : constant Integer := Raw mod 1024;
      begin
         if Exponent = 0 then
            return Sign * Long_Float (Mantissa) * (2.0 ** (-24));
         elsif Exponent = 31 then
            return 0.0;
         else
            return Sign * (1.0 + Long_Float (Mantissa) / 1024.0)
              * (2.0 ** (Exponent - 15));
         end if;
      end Half_At;

      Scale   : constant Long_Float := Half_At (At_Block);
      Minimum : constant Long_Float := Half_At (At_Block + 2);
      Scales  : constant Interfaces.Unsigned_64 := At_Block + 4;

      Factor, Offset_Level : Natural;

      Packed : constant Natural :=
        Byte_At (At_Block + 48 + Interfaces.Unsigned_64 (Group) * 32
                 + Interfaces.Unsigned_64 (In_Sub));
      Fifth  : constant Natural :=
        (Byte_At (At_Block + 16 + Interfaces.Unsigned_64 (In_Sub))
         / (2 ** (2 * Group + Upper))) mod 2;
      Level  : constant Natural :=
        (if Upper = 0 then Packed mod 16 else Packed / 16) + 16 * Fifth;
   begin
      if Sub < 4 then
         Factor := Byte_At (Scales + Interfaces.Unsigned_64 (Sub)) mod 64;
         Offset_Level :=
           Byte_At (Scales + Interfaces.Unsigned_64 (Sub) + 4) mod 64;
      else
         Factor :=
           (Byte_At (Scales + Interfaces.Unsigned_64 (Sub) + 4) mod 16)
           + 16 * (Byte_At (Scales + Interfaces.Unsigned_64 (Sub) - 4) / 64);
         Offset_Level :=
           (Byte_At (Scales + Interfaces.Unsigned_64 (Sub) + 4) / 16)
           + 16 * (Byte_At (Scales + Interfaces.Unsigned_64 (Sub)) / 64);
      end if;

      return Scale * Long_Float (Factor) * Long_Float (Level)
        - Minimum * Long_Float (Offset_Level);
   end Decode_Q5_K;

   --  Decode one Q6_K element, independently of the engine.
   --
   --  Two hundred and fifty-six elements to two hundred and ten bytes: a
   --  hundred and twenty-eight of low nibbles, sixty-four of high pairs,
   --  sixteen signed scales and one half-precision factor. A half of the
   --  elements is walked as two sub-runs of four runs of sixteen, and the
   --  scale of a run is its own byte.
   function Decode_Q6_K
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      Block  : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64 (Index / 256);
      Within : constant Natural := Index mod 256;

      At_Block : constant Interfaces.Unsigned_64 := Base + Block * 210;

      --  Undo the walk: which half, which sub-run, which of the four runs,
      --  and which of the sixteen elements.
      Half   : constant Natural := Within / 128;
      Rest   : constant Natural := Within mod 128;
      Run    : constant Natural := Rest / 32;
      Sub    : constant Natural := (Rest mod 32) / 16;
      In_Run : constant Natural := Within mod 16;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      Factor : constant Integer :=
        (if Byte_At (At_Block + 192
                     + Interfaces.Unsigned_64 (Half * 8 + Sub + Run * 2))
              < 128
         then Byte_At (At_Block + 192
                       + Interfaces.Unsigned_64 (Half * 8 + Sub + Run * 2))
         else Byte_At (At_Block + 192
                       + Interfaces.Unsigned_64 (Half * 8 + Sub + Run * 2))
              - 256);

      Low_At  : constant Interfaces.Unsigned_64 :=
        At_Block + Interfaces.Unsigned_64 (Half) * 64
        + Interfaces.Unsigned_64 (Sub) * 16
        + Interfaces.Unsigned_64 (Run mod 2) * 32
        + Interfaces.Unsigned_64 (In_Run);
      High_At : constant Interfaces.Unsigned_64 :=
        At_Block + 128 + Interfaces.Unsigned_64 (Half) * 32
        + Interfaces.Unsigned_64 (Sub) * 16
        + Interfaces.Unsigned_64 (In_Run);

      Low  : constant Natural :=
        (if Run < 2 then Byte_At (Low_At) mod 16 else Byte_At (Low_At) / 16);
      High : constant Natural := (Byte_At (High_At) / (2 ** (2 * Run))) mod 4;

      Raw      : constant Natural := Byte_At (At_Block + 208)
        + 256 * Byte_At (At_Block + 209);
      Sign     : constant Long_Float :=
        (if Raw >= 16#8000# then -1.0 else 1.0);
      Exponent : constant Integer := (Raw / 1024) mod 32;
      Mantissa : constant Integer := Raw mod 1024;
      D        : Long_Float;
   begin
      if Exponent = 0 then
         D := Sign * Long_Float (Mantissa) * (2.0 ** (-24));
      elsif Exponent = 31 then
         D := 0.0;
      else
         D := Sign * (1.0 + Long_Float (Mantissa) / 1024.0)
           * (2.0 ** (Exponent - 15));
      end if;

      return D * Long_Float (Factor) * Long_Float (Low + 16 * High - 32);
   end Decode_Q6_K;

   --  Decode one Q2_K element, independently of the engine.
   --
   --  The layout says: two hundred and fifty-six elements to a superblock of
   --  eighty-four bytes. Sixteen bytes of packed scales -- a four-bit factor
   --  and a four-bit offset sharing each byte, one pair per sixteen elements
   --  -- then sixty-four bytes of quants at two bits each, then the two
   --  half-precision factors. The sub-blocks are consumed in halves, then
   --  groups, then the upper half of each group, and one byte carries the
   --  same element of four groups.
   function Decode_Q2_K
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      Block  : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64 (Index / 256);
      Within : constant Natural := Index mod 256;

      At_Block : constant Interfaces.Unsigned_64 := Base + Block * 84;

      --  Which sub-block holds this element, undoing the reader's walk.
      Half   : constant Natural := Within / 128;
      Rest   : constant Natural := Within mod 128;
      Group  : constant Natural := Rest / 32;
      Upper  : constant Natural := (Rest mod 32) / 16;
      In_Sub : constant Natural := Within mod 16;
      Sub    : constant Natural := Half * 8 + Group * 2 + Upper;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      function Half_At (Offset : Interfaces.Unsigned_64) return Long_Float is
         Raw      : constant Natural :=
           Byte_At (Offset) + 256 * Byte_At (Offset + 1);
         Sign     : constant Long_Float :=
           (if Raw >= 16#8000# then -1.0 else 1.0);
         Exponent : constant Integer := (Raw / 1024) mod 32;
         Mantissa : constant Integer := Raw mod 1024;
      begin
         if Exponent = 0 then
            return Sign * Long_Float (Mantissa) * (2.0 ** (-24));
         elsif Exponent = 31 then
            return 0.0;
         else
            return Sign * (1.0 + Long_Float (Mantissa) / 1024.0)
              * (2.0 ** (Exponent - 15));
         end if;
      end Half_At;

      Packed  : constant Natural :=
        Byte_At (At_Block + Interfaces.Unsigned_64 (Sub));
      Factor  : constant Natural := Packed mod 16;
      Lowest  : constant Natural := Packed / 16;

      Quants  : constant Interfaces.Unsigned_64 := At_Block + 16;
      From    : constant Interfaces.Unsigned_64 :=
        Quants + Interfaces.Unsigned_64 (Half * 32 + Upper * 16)
        + Interfaces.Unsigned_64 (In_Sub);
      Level   : constant Natural :=
        (Byte_At (From) / (2 ** (2 * Group))) mod 4;

      D       : constant Long_Float := Half_At (At_Block + 80);
      Minimum : constant Long_Float := Half_At (At_Block + 82);
   begin
      return D * Long_Float (Factor) * Long_Float (Level)
        - Minimum * Long_Float (Lowest);
   end Decode_Q2_K;

   --  Decode one Q4_K element, independently of the engine.
   --
   --  The layout says: two hundred and fifty-six elements to a superblock of
   --  one hundred and forty-four bytes. A half-precision scale, a
   --  half-precision minimum, twelve bytes carrying a six-bit factor and a
   --  six-bit offset for each of eight sub-blocks, then one hundred and
   --  twenty-eight bytes of four-bit quants, two to a byte, in which
   --  sub-blocks 2g and 2g+1 share thirty-two bytes -- low nibbles first.
   --  A value is factor * scale * quant - offset * minimum.
   --
   --  Worked out from the layout rather than by calling the engine, like the
   --  Q8_0 decoder above and for the same reason: a fault made twice is a
   --  fault that agrees with itself.
   function Decode_Q4_K
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      Block  : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64 (Index / 256);
      Within : constant Natural := Index mod 256;
      Sub    : constant Natural := Within / 32;
      In_Sub : constant Natural := Within mod 32;

      At_Block : constant Interfaces.Unsigned_64 := Base + Block * 144;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      --  A half-precision value, from its fields.
      function Half_At (Offset : Interfaces.Unsigned_64) return Long_Float is
         Raw      : constant Natural :=
           Byte_At (Offset) + 256 * Byte_At (Offset + 1);
         Sign     : constant Long_Float :=
           (if Raw >= 16#8000# then -1.0 else 1.0);
         Exponent : constant Integer := (Raw / 1024) mod 32;
         Mantissa : constant Integer := Raw mod 1024;
      begin
         if Exponent = 0 then
            return Sign * Long_Float (Mantissa) * (2.0 ** (-24));
         elsif Exponent = 31 then
            return 0.0;
         else
            return Sign * (1.0 + Long_Float (Mantissa) / 1024.0)
              * (2.0 ** (Exponent - 15));
         end if;
      end Half_At;

      Scale   : constant Long_Float := Half_At (At_Block);
      Minimum : constant Long_Float := Half_At (At_Block + 2);
      Scales  : constant Interfaces.Unsigned_64 := At_Block + 4;

      Factor, Offset_Level : Natural;

      Quants : constant Interfaces.Unsigned_64 := At_Block + 16;
      Pair   : constant Interfaces.Unsigned_64 :=
        Quants + Interfaces.Unsigned_64 (Sub / 2) * 32
        + Interfaces.Unsigned_64 (In_Sub);
      Packed : constant Natural := Byte_At (Pair);
      Quant  : constant Natural :=
        (if Sub mod 2 = 0 then Packed mod 16 else Packed / 16);
   begin
      --  The first four sub-blocks keep six bits in a byte of their own; the
      --  last four take four bits from one byte and two from another.
      if Sub < 4 then
         Factor := Byte_At (Scales + Interfaces.Unsigned_64 (Sub)) mod 64;
         Offset_Level :=
           Byte_At (Scales + Interfaces.Unsigned_64 (Sub) + 4) mod 64;
      else
         Factor :=
           (Byte_At (Scales + Interfaces.Unsigned_64 (Sub) + 4) mod 16)
           + 16 * (Byte_At (Scales + Interfaces.Unsigned_64 (Sub) - 4) / 64);
         Offset_Level :=
           (Byte_At (Scales + Interfaces.Unsigned_64 (Sub) + 4) / 16)
           + 16 * (Byte_At (Scales + Interfaces.Unsigned_64 (Sub)) / 64);
      end if;

      return Scale * Long_Float (Factor) * Long_Float (Quant)
        - Minimum * Long_Float (Offset_Level);
   end Decode_Q4_K;

   --  The sixteen levels a non-linear four-bit quant takes. Written out
   --  again here: this implementation exists to be arrived at separately,
   --  and a table it borrowed would agree with its source by construction.
   IQ4_Levels : constant array (0 .. 15) of Integer :=
     [-127, -104, -83, -65, -49, -35, -22, -10,
         1,   13,  25,  38,  53,  69,  89, 113];

   --  One element of an IQ4_NL block: thirty-two elements, a half-precision
   --  scale, then sixteen bytes whose low nibbles are the first sixteen
   --  elements and whose high nibbles are the last sixteen. A nibble is an
   --  index into the levels, not a number.
   function Decode_IQ4_NL
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      Block  : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64 (Index / 32);
      Within : constant Natural := Index mod 32;

      At_Block : constant Interfaces.Unsigned_64 := Base + Block * 18;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      function Half_At (Offset : Interfaces.Unsigned_64) return Long_Float is
         Raw      : constant Natural :=
           Byte_At (Offset) + 256 * Byte_At (Offset + 1);
         Sign     : constant Long_Float :=
           (if Raw >= 16#8000# then -1.0 else 1.0);
         Exponent : constant Integer := (Raw / 1024) mod 32;
         Mantissa : constant Integer := Raw mod 1024;
      begin
         if Exponent = 0 then
            return Sign * Long_Float (Mantissa) * (2.0 ** (-24));
         elsif Exponent = 31 then
            return 0.0;
         else
            return Sign * (1.0 + Long_Float (Mantissa) / 1024.0)
              * (2.0 ** (Exponent - 15));
         end if;
      end Half_At;

      Scale  : constant Long_Float := Half_At (At_Block);
      Packed : constant Natural :=
        Byte_At (At_Block + 2 + Interfaces.Unsigned_64 (Within mod 16));
      Level  : constant Natural :=
        (if Within < 16 then Packed mod 16 else Packed / 16);
   begin
      return Scale * Long_Float (IQ4_Levels (Level));
   end Decode_IQ4_NL;

   --  MXFP4's own sixteen: the E2M1 values at twice their size, so that a
   --  level is a whole number and the scale carries the halving.
   MX_Levels : constant array (0 .. 15) of Integer :=
     [0, 1, 2, 3, 4, 6, 8, 12, 0, -1, -2, -3, -4, -6, -8, -12];

   --  One element of an MXFP4 block: thirty-two elements in seventeen bytes,
   --  one exponent byte and sixteen laid out as IQ4_NL lays its nibbles out.
   --
   --  The scale is a power of two and the byte is its exponent, biased by a
   --  hundred and twenty-seven -- and by one more here, because the levels
   --  above are twice the values the format names. That is the whole of what
   --  makes this format different from the one above it: no half to widen,
   --  no table of irregular levels, and a scale that cannot be anything but
   --  a power of two.
   function Decode_MXFP4
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      Block  : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64 (Index / 32);
      Within : constant Natural := Index mod 32;

      At_Block : constant Interfaces.Unsigned_64 := Base + Block * 17;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      Scale  : constant Long_Float :=
        2.0 ** (Byte_At (At_Block) - 128);
      Packed : constant Natural :=
        Byte_At (At_Block + 1 + Interfaces.Unsigned_64 (Within mod 16));
      Level  : constant Natural :=
        (if Within < 16 then Packed mod 16 else Packed / 16);
   begin
      return Scale * Long_Float (MX_Levels (Level));
   end Decode_MXFP4;

   --  One element of a TQ1_0 super-block: two hundred and fifty-six ternary
   --  weights in fifty-four bytes. Element e lives in byte e mod 32 as digit
   --  e / 32 for the first hundred and sixty, in byte thirty-two plus
   --  (e - 160) mod 16 as digit (e - 160) / 16 for the next eighty, and in
   --  byte forty-eight plus (e - 240) mod 4 as digit (e - 240) / 4 for the
   --  last sixteen. A byte is its base-three number times 256 / 243 rounded
   --  up, so digit n is the leading digit of what is left once the top n are
   --  multiplied off the end of the byte.
   function Decode_TQ1_0
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      Block  : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64 (Index / 256);
      Within : constant Natural := Index mod 256;

      At_Block : constant Interfaces.Unsigned_64 := Base + Block * 54;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      Byte  : Natural;
      Digit : Natural;
   begin
      if Within < 160 then
         Byte := Within mod 32;
         Digit := Within / 32;
      elsif Within < 240 then
         Byte := 32 + (Within - 160) mod 16;
         Digit := (Within - 160) / 16;
      else
         Byte := 48 + (Within - 240) mod 4;
         Digit := (Within - 240) / 4;
      end if;

      declare
         Shifted : constant Natural :=
           (Byte_At (At_Block + Interfaces.Unsigned_64 (Byte)) * 3 ** Digit)
           mod 256;
         Trit    : constant Integer := Shifted * 3 / 256;
      begin
         return Long_Float (Trit - 1) * Decode_Half (Image, At_Block + 52);
      end;
   end Decode_TQ1_0;

   --  One element of a TQ2_0 super-block: sixty-four bytes of two-bit fields
   --  and a half-precision scale after them. Element e is in byte
   --  32 * (e / 128) + e mod 32, field (e mod 128) / 32 counted from the low
   --  end, and the field less one is the weight in steps.
   function Decode_TQ2_0
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      Block  : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64 (Index / 256);
      Within : constant Natural := Index mod 256;

      At_Block : constant Interfaces.Unsigned_64 := Base + Block * 66;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      Packed : constant Natural :=
        Byte_At (At_Block
                 + Interfaces.Unsigned_64 (32 * (Within / 128) + Within mod 32));
      Field  : constant Natural := (Packed / 4 ** ((Within mod 128) / 32)) mod 4;
   begin
      return Long_Float (Field - 1) * Decode_Half (Image, At_Block + 64);
   end Decode_TQ2_0;

   --  One element of a Q1_0 block: a hundred and twenty-eight elements in
   --  eighteen bytes, the scale and then a bit each, lowest first. A set bit
   --  is the scale, a clear one the scale negated.
   function Decode_Q1_0
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      At_Block : constant Interfaces.Unsigned_64 :=
        Base + Interfaces.Unsigned_64 (Index / 128) * 18;
      Within   : constant Natural := Index mod 128;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      Scale : constant Long_Float := Decode_Half (Image, At_Block);
      Bit   : constant Natural :=
        (Byte_At (At_Block + 2 + Interfaces.Unsigned_64 (Within / 8))
         / 2 ** (Within mod 8)) mod 2;
   begin
      return (if Bit = 1 then Scale else -Scale);
   end Decode_Q1_0;

   --  One element of a Q2_0 block: sixty-four elements in eighteen bytes,
   --  the scale and then two bits each, lowest first, meaning minus one,
   --  nought, one and two steps.
   function Decode_Q2_0
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      At_Block : constant Interfaces.Unsigned_64 :=
        Base + Interfaces.Unsigned_64 (Index / 64) * 18;
      Within   : constant Natural := Index mod 64;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      Field : constant Natural :=
        (Byte_At (At_Block + 2 + Interfaces.Unsigned_64 (Within / 4))
         / 4 ** (Within mod 4)) mod 4;
   begin
      return Long_Float (Integer (Field) - 1) * Decode_Half (Image, At_Block);
   end Decode_Q2_0;

   --  One element of an NVFP4 block: sixty-four elements in thirty-six
   --  bytes, four scale bytes for the four runs of sixteen and then the
   --  nibbles, eight bytes a run, the low nibble of a run's byte j its
   --  element j and the high nibble its element j + 8. The levels are
   --  MXFP4's, twice their size as above. A scale byte is an unsigned E4M3
   --  float -- its top bit unread, then four bits of exponent biased by
   --  seven and three of mantissa, 16#7F# and nought standing for zero --
   --  and is halved, which undoes the doubling.
   function Decode_NVFP4
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      At_Block : constant Interfaces.Unsigned_64 :=
        Base + Interfaces.Unsigned_64 (Index / 64) * 36;
      Within   : constant Natural := Index mod 64;
      Run      : constant Natural := Within / 16;
      In_Run   : constant Natural := Within mod 16;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      Code     : constant Natural :=
        Byte_At (At_Block + Interfaces.Unsigned_64 (Run));
      Exponent : constant Natural := (Code / 8) mod 16;
      Mantissa : constant Natural := Code mod 8;
      Scale    : constant Long_Float :=
        (if Code = 0 or else Code = 16#7F# then 0.0
         elsif Exponent = 0 then Long_Float (Mantissa) / 512.0 / 2.0
         else (8.0 + Long_Float (Mantissa)) / 8.0
              * 2.0 ** (Exponent - 7) / 2.0);
      Packed   : constant Natural :=
        Byte_At (At_Block + 4
                 + Interfaces.Unsigned_64 (Run * 8 + In_Run mod 8));
      Level    : constant Natural :=
        (if In_Run < 8 then Packed mod 16 else Packed / 16);
   begin
      return Scale * Long_Float (MX_Levels (Level));
   end Decode_NVFP4;

   --  One element of an IQ4_XS super-block: two hundred and fifty-six
   --  elements in eight sub-blocks of thirty-two, one half-precision scale
   --  for the block and six bits of scale for each sub-block, four of them
   --  in a nibble and two in a field of a sixteen-bit word, signed by an
   --  offset of thirty-two.
   function Decode_IQ4_XS
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      Block  : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64 (Index / 256);
      Within : constant Natural := Index mod 256;
      Sub    : constant Natural := Within / 32;
      In_Sub : constant Natural := Within mod 32;

      At_Block : constant Interfaces.Unsigned_64 := Base + Block * 136;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      function Half_At (Offset : Interfaces.Unsigned_64) return Long_Float is
         Raw      : constant Natural :=
           Byte_At (Offset) + 256 * Byte_At (Offset + 1);
         Sign     : constant Long_Float :=
           (if Raw >= 16#8000# then -1.0 else 1.0);
         Exponent : constant Integer := (Raw / 1024) mod 32;
         Mantissa : constant Integer := Raw mod 1024;
      begin
         if Exponent = 0 then
            return Sign * Long_Float (Mantissa) * (2.0 ** (-24));
         elsif Exponent = 31 then
            return 0.0;
         else
            return Sign * (1.0 + Long_Float (Mantissa) / 1024.0)
              * (2.0 ** (Exponent - 15));
         end if;
      end Half_At;

      Scale : constant Long_Float := Half_At (At_Block);

      Upper : constant Natural :=
        Byte_At (At_Block + 2) + 256 * Byte_At (At_Block + 3);

      Nibble : constant Natural :=
        (if Sub mod 2 = 0
         then Byte_At (At_Block + 4 + Interfaces.Unsigned_64 (Sub / 2)) mod 16
         else Byte_At (At_Block + 4 + Interfaces.Unsigned_64 (Sub / 2)) / 16);

      Level : constant Integer :=
        Nibble + 16 * ((Upper / (2 ** (2 * Sub))) mod 4);

      Packed : constant Natural :=
        Byte_At (At_Block + 8 + Interfaces.Unsigned_64 (Sub) * 16
                 + Interfaces.Unsigned_64 (In_Sub mod 16));
      Quant  : constant Natural :=
        (if In_Sub < 16 then Packed mod 16 else Packed / 16);
   begin
      return Scale * Long_Float (Level - 32)
        * Long_Float (IQ4_Levels (Quant));
   end Decode_IQ4_XS;

   --  The IQ3_S grid, carried here independently of the engine's copy: 512
   --  entries, each four small odd magnitudes as the bytes of a word, low
   --  byte first. A nine-bit index -- a qs byte and a high bit -- selects one.
   IQ3S_Grid_Ref : constant array (0 .. 511) of Interfaces.Unsigned_32 :=
     [
      16#01010101#, 16#01010103#, 16#01010105#, 16#0101010B#, 16#0101010F#, 16#01010301#,
      16#01010303#, 16#01010305#, 16#01010309#, 16#0101030D#, 16#01010501#, 16#01010503#,
      16#0101050B#, 16#01010707#, 16#01010901#, 16#01010905#, 16#0101090B#, 16#0101090F#,
      16#01010B03#, 16#01010B07#, 16#01010D01#, 16#01010D05#, 16#01010F03#, 16#01010F09#,
      16#01010F0F#, 16#01030101#, 16#01030103#, 16#01030105#, 16#01030109#, 16#01030301#,
      16#01030303#, 16#0103030B#, 16#01030501#, 16#01030507#, 16#0103050F#, 16#01030703#,
      16#0103070B#, 16#01030909#, 16#01030D03#, 16#01030D0B#, 16#01030F05#, 16#01050101#,
      16#01050103#, 16#0105010B#, 16#0105010F#, 16#01050301#, 16#01050307#, 16#0105030D#,
      16#01050503#, 16#0105050B#, 16#01050701#, 16#01050709#, 16#01050905#, 16#0105090B#,
      16#0105090F#, 16#01050B03#, 16#01050B07#, 16#01050F01#, 16#01050F07#, 16#01070107#,
      16#01070303#, 16#0107030B#, 16#01070501#, 16#01070505#, 16#01070703#, 16#01070707#,
      16#0107070D#, 16#01070909#, 16#01070B01#, 16#01070B05#, 16#01070D0F#, 16#01070F03#,
      16#01070F0B#, 16#01090101#, 16#01090307#, 16#0109030F#, 16#01090503#, 16#01090509#,
      16#01090705#, 16#01090901#, 16#01090907#, 16#01090B03#, 16#01090F01#, 16#010B0105#,
      16#010B0109#, 16#010B0501#, 16#010B0505#, 16#010B050D#, 16#010B0707#, 16#010B0903#,
      16#010B090B#, 16#010B090F#, 16#010B0D0D#, 16#010B0F07#, 16#010D010D#, 16#010D0303#,
      16#010D0307#, 16#010D0703#, 16#010D0B05#, 16#010D0F03#, 16#010F0101#, 16#010F0105#,
      16#010F0109#, 16#010F0501#, 16#010F0505#, 16#010F050D#, 16#010F0707#, 16#010F0B01#,
      16#010F0B09#, 16#03010101#, 16#03010103#, 16#03010105#, 16#03010109#, 16#03010301#,
      16#03010303#, 16#03010307#, 16#0301030B#, 16#0301030F#, 16#03010501#, 16#03010505#,
      16#03010703#, 16#03010709#, 16#0301070D#, 16#03010B09#, 16#03010B0D#, 16#03010D03#,
      16#03010F05#, 16#03030101#, 16#03030103#, 16#03030107#, 16#0303010D#, 16#03030301#,
      16#03030309#, 16#03030503#, 16#03030701#, 16#03030707#, 16#03030903#, 16#03030B01#,
      16#03030B05#, 16#03030F01#, 16#03030F0D#, 16#03050101#, 16#03050305#, 16#0305030B#,
      16#0305030F#, 16#03050501#, 16#03050509#, 16#03050705#, 16#03050901#, 16#03050907#,
      16#03050B0B#, 16#03050D01#, 16#03050F05#, 16#03070103#, 16#03070109#, 16#0307010F#,
      16#03070301#, 16#03070307#, 16#03070503#, 16#0307050F#, 16#03070701#, 16#03070709#,
      16#03070903#, 16#03070D05#, 16#03070F01#, 16#03090107#, 16#0309010B#, 16#03090305#,
      16#03090309#, 16#03090703#, 16#03090707#, 16#03090905#, 16#0309090D#, 16#03090B01#,
      16#03090B09#, 16#030B0103#, 16#030B0301#, 16#030B0307#, 16#030B0503#, 16#030B0701#,
      16#030B0705#, 16#030B0B03#, 16#030D0501#, 16#030D0509#, 16#030D050F#, 16#030D0909#,
      16#030D090D#, 16#030F0103#, 16#030F0107#, 16#030F0301#, 16#030F0305#, 16#030F0503#,
      16#030F070B#, 16#030F0903#, 16#030F0D05#, 16#030F0F01#, 16#05010101#, 16#05010103#,
      16#05010107#, 16#0501010B#, 16#0501010F#, 16#05010301#, 16#05010305#, 16#05010309#,
      16#0501030D#, 16#05010503#, 16#05010507#, 16#0501050F#, 16#05010701#, 16#05010705#,
      16#05010903#, 16#05010907#, 16#0501090B#, 16#05010B01#, 16#05010B05#, 16#05010D0F#,
      16#05010F01#, 16#05010F07#, 16#05010F0B#, 16#05030101#, 16#05030105#, 16#05030301#,
      16#05030307#, 16#0503030F#, 16#05030505#, 16#0503050B#, 16#05030703#, 16#05030709#,
      16#05030905#, 16#05030B03#, 16#05050103#, 16#05050109#, 16#0505010F#, 16#05050503#,
      16#05050507#, 16#05050701#, 16#0505070F#, 16#05050903#, 16#05050B07#, 16#05050B0F#,
      16#05050F03#, 16#05050F09#, 16#05070101#, 16#05070105#, 16#0507010B#, 16#05070303#,
      16#05070505#, 16#05070509#, 16#05070703#, 16#05070707#, 16#05070905#, 16#05070B01#,
      16#05070D0D#, 16#05090103#, 16#0509010F#, 16#05090501#, 16#05090507#, 16#05090705#,
      16#0509070B#, 16#05090903#, 16#05090F05#, 16#05090F0B#, 16#050B0109#, 16#050B0303#,
      16#050B0505#, 16#050B070F#, 16#050B0901#, 16#050B0B07#, 16#050B0F01#, 16#050D0101#,
      16#050D0105#, 16#050D010F#, 16#050D0503#, 16#050D0B0B#, 16#050D0D03#, 16#050F010B#,
      16#050F0303#, 16#050F050D#, 16#050F0701#, 16#050F0907#, 16#050F0B01#, 16#07010105#,
      16#07010303#, 16#07010307#, 16#0701030B#, 16#0701030F#, 16#07010505#, 16#07010703#,
      16#07010707#, 16#0701070B#, 16#07010905#, 16#07010909#, 16#0701090F#, 16#07010B03#,
      16#07010D07#, 16#07010F03#, 16#07030103#, 16#07030107#, 16#0703010B#, 16#07030309#,
      16#07030503#, 16#07030507#, 16#07030901#, 16#07030D01#, 16#07030F05#, 16#07030F0D#,
      16#07050101#, 16#07050305#, 16#07050501#, 16#07050705#, 16#07050709#, 16#07050B01#,
      16#07070103#, 16#07070301#, 16#07070309#, 16#07070503#, 16#07070507#, 16#0707050F#,
      16#07070701#, 16#07070903#, 16#07070907#, 16#0707090F#, 16#07070B0B#, 16#07070F07#,
      16#07090107#, 16#07090303#, 16#0709030D#, 16#07090505#, 16#07090703#, 16#07090B05#,
      16#07090D01#, 16#07090D09#, 16#070B0103#, 16#070B0301#, 16#070B0305#, 16#070B050B#,
      16#070B0705#, 16#070B0909#, 16#070B0B0D#, 16#070B0F07#, 16#070D030D#, 16#070D0903#,
      16#070F0103#, 16#070F0107#, 16#070F0501#, 16#070F0505#, 16#070F070B#, 16#09010101#,
      16#09010109#, 16#09010305#, 16#09010501#, 16#09010509#, 16#0901050F#, 16#09010705#,
      16#09010903#, 16#09010B01#, 16#09010F01#, 16#09030105#, 16#0903010F#, 16#09030303#,
      16#09030307#, 16#09030505#, 16#09030701#, 16#0903070B#, 16#09030907#, 16#09030B03#,
      16#09030B0B#, 16#09050103#, 16#09050107#, 16#09050301#, 16#0905030B#, 16#09050503#,
      16#09050707#, 16#09050901#, 16#09050B0F#, 16#09050D05#, 16#09050F01#, 16#09070109#,
      16#09070303#, 16#09070307#, 16#09070501#, 16#09070505#, 16#09070703#, 16#0907070B#,
      16#09090101#, 16#09090105#, 16#09090509#, 16#0909070F#, 16#09090901#, 16#09090F03#,
      16#090B010B#, 16#090B010F#, 16#090B0503#, 16#090B0D05#, 16#090D0307#, 16#090D0709#,
      16#090D0D01#, 16#090F0301#, 16#090F030B#, 16#090F0701#, 16#090F0907#, 16#090F0B03#,
      16#0B010105#, 16#0B010301#, 16#0B010309#, 16#0B010505#, 16#0B010901#, 16#0B010909#,
      16#0B01090F#, 16#0B010B05#, 16#0B010D0D#, 16#0B010F09#, 16#0B030103#, 16#0B030107#,
      16#0B03010B#, 16#0B030305#, 16#0B030503#, 16#0B030705#, 16#0B030F05#, 16#0B050101#,
      16#0B050303#, 16#0B050507#, 16#0B050701#, 16#0B05070D#, 16#0B050B07#, 16#0B070105#,
      16#0B07010F#, 16#0B070301#, 16#0B07050F#, 16#0B070909#, 16#0B070B03#, 16#0B070D0B#,
      16#0B070F07#, 16#0B090103#, 16#0B090109#, 16#0B090501#, 16#0B090705#, 16#0B09090D#,
      16#0B0B0305#, 16#0B0B050D#, 16#0B0B0B03#, 16#0B0B0B07#, 16#0B0D0905#, 16#0B0F0105#,
      16#0B0F0109#, 16#0B0F0505#, 16#0D010303#, 16#0D010307#, 16#0D01030B#, 16#0D010703#,
      16#0D010707#, 16#0D010D01#, 16#0D030101#, 16#0D030501#, 16#0D03050F#, 16#0D030D09#,
      16#0D050305#, 16#0D050709#, 16#0D050905#, 16#0D050B0B#, 16#0D050D05#, 16#0D050F01#,
      16#0D070101#, 16#0D070309#, 16#0D070503#, 16#0D070901#, 16#0D09050B#, 16#0D090907#,
      16#0D090D05#, 16#0D0B0101#, 16#0D0B0107#, 16#0D0B0709#, 16#0D0B0D01#, 16#0D0D010B#,
      16#0D0D0901#, 16#0D0F0303#, 16#0D0F0307#, 16#0F010101#, 16#0F010109#, 16#0F01010F#,
      16#0F010501#, 16#0F010505#, 16#0F01070D#, 16#0F010901#, 16#0F010B09#, 16#0F010D05#,
      16#0F030105#, 16#0F030303#, 16#0F030509#, 16#0F030907#, 16#0F03090B#, 16#0F050103#,
      16#0F050109#, 16#0F050301#, 16#0F05030D#, 16#0F050503#, 16#0F050701#, 16#0F050B03#,
      16#0F070105#, 16#0F070705#, 16#0F07070B#, 16#0F070B07#, 16#0F090103#, 16#0F09010B#,
      16#0F090307#, 16#0F090501#, 16#0F090B01#, 16#0F0B0505#, 16#0F0B0905#, 16#0F0D0105#,
      16#0F0D0703#, 16#0F0F0101#
];

   --  IQ2_XXS's grid and sign table, carried here independently of the
   --  engine's copy: 256 eight-value entries and the 128 sign patterns the
   --  IQ2 formats share. The values are ggml's; the decode is arrived at
   --  from the layout separately.
   IQ2XXS_Grid_Ref : constant array (0 .. 255) of Interfaces.Unsigned_64 :=
     [
      16#0808080808080808#, 16#080808080808082B#, 16#0808080808081919#, 16#0808080808082B08#,
      16#0808080808082B2B#, 16#0808080808190819#, 16#0808080808191908#, 16#08080808082B0808#,
      16#08080808082B082B#, 16#08080808082B2B08#, 16#08080808082B2B2B#, 16#0808080819080819#,
      16#0808080819081908#, 16#0808080819190808#, 16#0808080819192B08#, 16#08080808192B0819#,
      16#08080808192B1908#, 16#080808082B080808#, 16#080808082B08082B#, 16#080808082B082B2B#,
      16#080808082B2B082B#, 16#0808081908080819#, 16#0808081908081908#, 16#0808081908190808#,
      16#0808081908191919#, 16#0808081919080808#, 16#080808192B081908#, 16#080808192B192B08#,
      16#0808082B08080808#, 16#0808082B0808082B#, 16#0808082B082B082B#, 16#0808082B2B08082B#,
      16#0808190808080819#, 16#0808190808081908#, 16#0808190808190808#, 16#08081908082B0819#,
      16#08081908082B1908#, 16#0808190819080808#, 16#080819081908082B#, 16#0808190819082B08#,
      16#08081908192B0808#, 16#080819082B080819#, 16#080819082B081908#, 16#080819082B190808#,
      16#080819082B2B1908#, 16#0808191908080808#, 16#080819190808082B#, 16#0808191908082B08#,
      16#08081919082B0808#, 16#080819191908192B#, 16#08081919192B2B19#, 16#080819192B080808#,
      16#080819192B190819#, 16#0808192B08082B19#, 16#0808192B08190808#, 16#0808192B19080808#,
      16#0808192B2B081908#, 16#0808192B2B2B1908#, 16#08082B0808080808#, 16#08082B0808081919#,
      16#08082B0808082B08#, 16#08082B0808191908#, 16#08082B08082B2B08#, 16#08082B0819080819#,
      16#08082B0819081908#, 16#08082B0819190808#, 16#08082B081919082B#, 16#08082B082B082B08#,
      16#08082B1908081908#, 16#08082B1919080808#, 16#08082B2B0808082B#, 16#08082B2B08191908#,
      16#0819080808080819#, 16#0819080808081908#, 16#0819080808190808#, 16#08190808082B0819#,
      16#0819080819080808#, 16#08190808192B0808#, 16#081908082B081908#, 16#081908082B190808#,
      16#081908082B191919#, 16#0819081908080808#, 16#0819081908082B08#, 16#08190819082B0808#,
      16#0819081919190808#, 16#0819081919192B2B#, 16#081908192B080808#, 16#0819082B082B1908#,
      16#0819082B19081919#, 16#0819190808080808#, 16#0819190808082B08#, 16#08191908082B0808#,
      16#08191908082B1919#, 16#0819190819082B19#, 16#081919082B080808#, 16#0819191908192B08#,
      16#08191919192B082B#, 16#0819192B08080808#, 16#0819192B0819192B#, 16#08192B0808080819#,
      16#08192B0808081908#, 16#08192B0808190808#, 16#08192B0819080808#, 16#08192B082B080819#,
      16#08192B1908080808#, 16#08192B1908081919#, 16#08192B192B2B0808#, 16#08192B2B19190819#,
      16#082B080808080808#, 16#082B08080808082B#, 16#082B080808082B2B#, 16#082B080819081908#,
      16#082B0808192B0819#, 16#082B08082B080808#, 16#082B08082B08082B#, 16#082B0819082B2B19#,
      16#082B081919082B08#, 16#082B082B08080808#, 16#082B082B0808082B#, 16#082B190808080819#,
      16#082B190808081908#, 16#082B190808190808#, 16#082B190819080808#, 16#082B19081919192B#,
      16#082B191908080808#, 16#082B191919080819#, 16#082B1919192B1908#, 16#082B192B2B190808#,
      16#082B2B0808082B08#, 16#082B2B08082B0808#, 16#082B2B082B191908#, 16#082B2B2B19081908#,
      16#1908080808080819#, 16#1908080808081908#, 16#1908080808190808#, 16#1908080808192B08#,
      16#19080808082B0819#, 16#19080808082B1908#, 16#1908080819080808#, 16#1908080819082B08#,
      16#190808081919192B#, 16#19080808192B0808#, 16#190808082B080819#, 16#190808082B081908#,
      16#190808082B190808#, 16#1908081908080808#, 16#19080819082B0808#, 16#19080819192B0819#,
      16#190808192B080808#, 16#190808192B081919#, 16#1908082B08080819#, 16#1908082B08190808#,
      16#1908082B19082B08#, 16#1908082B1919192B#, 16#1908082B192B2B08#, 16#1908190808080808#,
      16#1908190808082B08#, 16#19081908082B0808#, 16#190819082B080808#, 16#190819082B192B19#,
      16#190819190819082B#, 16#19081919082B1908#, 16#1908192B08080808#, 16#19082B0808080819#,
      16#19082B0808081908#, 16#19082B0808190808#, 16#19082B0819080808#, 16#19082B0819081919#,
      16#19082B1908080808#, 16#19082B1919192B08#, 16#19082B19192B0819#, 16#19082B192B08082B#,
      16#19082B2B19081919#, 16#19082B2B2B190808#, 16#1919080808080808#, 16#1919080808082B08#,
      16#1919080808190819#, 16#1919080808192B19#, 16#19190808082B0808#, 16#191908082B080808#,
      16#191908082B082B08#, 16#1919081908081908#, 16#191908191908082B#, 16#191908192B2B1908#,
      16#1919082B2B190819#, 16#191919082B190808#, 16#191919082B19082B#, 16#1919191908082B2B#,
      16#1919192B08080819#, 16#1919192B19191908#, 16#19192B0808080808#, 16#19192B0808190819#,
      16#19192B0808192B19#, 16#19192B08192B1908#, 16#19192B1919080808#, 16#19192B2B08082B08#,
      16#192B080808081908#, 16#192B080808190808#, 16#192B080819080808#, 16#192B0808192B2B08#,
      16#192B081908080808#, 16#192B081919191919#, 16#192B082B08192B08#, 16#192B082B192B0808#,
      16#192B190808080808#, 16#192B190808081919#, 16#192B191908190808#, 16#192B19190819082B#,
      16#192B19192B081908#, 16#192B2B081908082B#, 16#2B08080808080808#, 16#2B0808080808082B#,
      16#2B08080808082B2B#, 16#2B08080819080819#, 16#2B0808082B08082B#, 16#2B08081908081908#,
      16#2B08081908192B08#, 16#2B08081919080808#, 16#2B08082B08190819#, 16#2B08190808080819#,
      16#2B08190808081908#, 16#2B08190808190808#, 16#2B08190808191919#, 16#2B08190819080808#,
      16#2B081908192B0808#, 16#2B08191908080808#, 16#2B0819191908192B#, 16#2B0819192B191908#,
      16#2B08192B08082B19#, 16#2B08192B19080808#, 16#2B08192B192B0808#, 16#2B082B080808082B#,
      16#2B082B1908081908#, 16#2B082B2B08190819#, 16#2B19080808081908#, 16#2B19080808190808#,
      16#2B190808082B1908#, 16#2B19080819080808#, 16#2B1908082B2B0819#, 16#2B1908190819192B#,
      16#2B1908192B080808#, 16#2B19082B19081919#, 16#2B19190808080808#, 16#2B191908082B082B#,
      16#2B19190819081908#, 16#2B19191919190819#, 16#2B192B082B080819#, 16#2B192B19082B0808#,
      16#2B2B08080808082B#, 16#2B2B080819190808#, 16#2B2B08082B081919#, 16#2B2B081908082B19#,
      16#2B2B082B08080808#, 16#2B2B190808192B08#, 16#2B2B2B0819190808#, 16#2B2B2B1908081908#];

   KSigns_IQ2XS_Ref : constant array (0 .. 127) of Interfaces.Unsigned_8 :=
     [
      0, 129, 130, 3, 132, 5, 6, 135, 136, 9, 10, 139, 12, 141, 142, 15,
      144, 17, 18, 147, 20, 149, 150, 23, 24, 153, 154, 27, 156, 29, 30, 159,
      160, 33, 34, 163, 36, 165, 166, 39, 40, 169, 170, 43, 172, 45, 46, 175,
      48, 177, 178, 51, 180, 53, 54, 183, 184, 57, 58, 187, 60, 189, 190, 63,
      192, 65, 66, 195, 68, 197, 198, 71, 72, 201, 202, 75, 204, 77, 78, 207,
      80, 209, 210, 83, 212, 85, 86, 215, 216, 89, 90, 219, 92, 221, 222, 95,
      96, 225, 226, 99, 228, 101, 102, 231, 232, 105, 106, 235, 108, 237, 238, 111,
      240, 113, 114, 243, 116, 245, 246, 119, 120, 249, 250, 123, 252, 125, 126, 255];

   --  One element of an IQ2_XXS super-block: two hundred and fifty-six in
   --  eight sub-blocks of thirty-two, a half-precision block scale, and a
   --  sub-block of two thirty-two-bit words -- the first four grid indices,
   --  the second four seven-bit sign indices and a four-bit scale in its top.
   --  A group of eight reads a grid entry's eight magnitudes, each signed by
   --  a bit of the pattern the index names, scaled by half the odd scale a
   --  quarter over.
   function Decode_IQ2_XXS
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      Block  : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64 (Index / 256);
      Within : constant Natural := Index mod 256;
      Sub    : constant Natural := Within / 32;
      In_Sub : constant Natural := Within mod 32;
      L      : constant Natural := In_Sub / 8;
      J      : constant Natural := In_Sub mod 8;

      At_Block : constant Interfaces.Unsigned_64 := Base + Block * 66;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      function Half_At (Offset : Interfaces.Unsigned_64) return Long_Float is
         Raw      : constant Natural :=
           Byte_At (Offset) + 256 * Byte_At (Offset + 1);
         Sign     : constant Long_Float :=
           (if Raw >= 16#8000# then -1.0 else 1.0);
         Exponent : constant Integer := (Raw / 1024) mod 32;
         Mantissa : constant Integer := Raw mod 1024;
      begin
         if Exponent = 0 then
            return Sign * Long_Float (Mantissa) * (2.0 ** (-24));
         elsif Exponent = 31 then
            return 0.0;
         else
            return Sign * (1.0 + Long_Float (Mantissa) / 1024.0)
              * (2.0 ** (Exponent - 15));
         end if;
      end Half_At;

      D : constant Long_Float := Half_At (At_Block);

      Base_Sub : constant Interfaces.Unsigned_64 :=
        At_Block + 2 + Interfaces.Unsigned_64 (Sub) * 8;

      Aux1 : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64 (Byte_At (Base_Sub + 4))
        + 256 * Interfaces.Unsigned_64 (Byte_At (Base_Sub + 5))
        + 65536 * Interfaces.Unsigned_64 (Byte_At (Base_Sub + 6))
        + 16777216 * Interfaces.Unsigned_64 (Byte_At (Base_Sub + 7));

      Scale4 : constant Natural := Natural (Aux1 / (2 ** 28));
      DB     : constant Long_Float :=
        D * (0.5 + Long_Float (Scale4)) * 0.25;

      Grid_Index : constant Natural :=
        Byte_At (Base_Sub + Interfaces.Unsigned_64 (L));
      Grid       : constant Interfaces.Unsigned_64 :=
        IQ2XXS_Grid_Ref (Grid_Index);
      Magnitude  : constant Natural :=
        Natural ((Grid / (2 ** (8 * J))) mod 256);

      Sign_Index : constant Natural :=
        Natural ((Aux1 / (2 ** (7 * L))) mod 128);
      Signs      : constant Natural :=
        Natural (KSigns_IQ2XS_Ref (Sign_Index));
      Sign       : constant Long_Float :=
        (if (Signs / (2 ** J)) mod 2 = 1 then -1.0 else 1.0);
   begin
      return DB * Long_Float (Magnitude) * Sign;
   end Decode_IQ2_XXS;

   --  The grids the four remaining IQ formats index, carried here apart from
   --  the engine's own copies and taken from ggml-common.h as it stands, so a
   --  grid transcribed wrong on one side is not wrong on both. Each entry is
   --  eight magnitudes a byte (IQ3_XXS's four), the lowest byte first;
   --  IQ1_S's are signed bytes, minus one to one.
   IQ2XS_Grid_Ref : constant array (0 .. 511) of Interfaces.Unsigned_64 :=
     [
      16#0808080808080808#, 16#080808080808082B#, 16#0808080808081919#, 16#0808080808082B08#,
      16#0808080808082B2B#, 16#0808080808190819#, 16#0808080808191908#, 16#080808080819192B#,
      16#0808080808192B19#, 16#08080808082B0808#, 16#08080808082B082B#, 16#08080808082B1919#,
      16#08080808082B2B08#, 16#0808080819080819#, 16#0808080819081908#, 16#080808081908192B#,
      16#0808080819082B19#, 16#0808080819190808#, 16#080808081919082B#, 16#0808080819191919#,
      16#0808080819192B08#, 16#08080808192B0819#, 16#08080808192B1908#, 16#080808082B080808#,
      16#080808082B08082B#, 16#080808082B081919#, 16#080808082B082B08#, 16#080808082B190819#,
      16#080808082B191908#, 16#080808082B192B19#, 16#080808082B2B0808#, 16#0808081908080819#,
      16#0808081908081908#, 16#080808190808192B#, 16#0808081908082B19#, 16#0808081908190808#,
      16#080808190819082B#, 16#0808081908191919#, 16#0808081908192B08#, 16#0808081908192B2B#,
      16#08080819082B0819#, 16#08080819082B1908#, 16#0808081919080808#, 16#080808191908082B#,
      16#0808081919081919#, 16#0808081919082B08#, 16#0808081919190819#, 16#0808081919191908#,
      16#08080819192B0808#, 16#08080819192B2B08#, 16#080808192B080819#, 16#080808192B081908#,
      16#080808192B190808#, 16#0808082B08080808#, 16#0808082B0808082B#, 16#0808082B08081919#,
      16#0808082B08082B08#, 16#0808082B08190819#, 16#0808082B08191908#, 16#0808082B082B0808#,
      16#0808082B19080819#, 16#0808082B19081908#, 16#0808082B19190808#, 16#0808082B19191919#,
      16#0808082B2B080808#, 16#0808082B2B082B2B#, 16#0808190808080819#, 16#0808190808081908#,
      16#080819080808192B#, 16#0808190808082B19#, 16#0808190808190808#, 16#080819080819082B#,
      16#0808190808191919#, 16#0808190808192B08#, 16#08081908082B0819#, 16#08081908082B1908#,
      16#0808190819080808#, 16#080819081908082B#, 16#0808190819081919#, 16#0808190819082B08#,
      16#0808190819190819#, 16#0808190819191908#, 16#080819081919192B#, 16#08081908192B0808#,
      16#080819082B080819#, 16#080819082B081908#, 16#080819082B190808#, 16#0808191908080808#,
      16#080819190808082B#, 16#0808191908081919#, 16#0808191908082B08#, 16#0808191908190819#,
      16#0808191908191908#, 16#08081919082B0808#, 16#0808191919080819#, 16#0808191919081908#,
      16#0808191919190808#, 16#08081919192B0819#, 16#080819192B080808#, 16#0808192B08080819#,
      16#0808192B08081908#, 16#0808192B08190808#, 16#0808192B082B192B#, 16#0808192B19080808#,
      16#0808192B1908082B#, 16#0808192B2B081908#, 16#08082B0808080808#, 16#08082B080808082B#,
      16#08082B0808081919#, 16#08082B0808082B08#, 16#08082B0808082B2B#, 16#08082B0808190819#,
      16#08082B0808191908#, 16#08082B08082B0808#, 16#08082B08082B1919#, 16#08082B0819080819#,
      16#08082B0819081908#, 16#08082B0819190808#, 16#08082B0819192B08#, 16#08082B082B080808#,
      16#08082B082B2B0808#, 16#08082B082B2B2B2B#, 16#08082B1908080819#, 16#08082B1908081908#,
      16#08082B1908190808#, 16#08082B1919080808#, 16#08082B192B080819#, 16#08082B192B082B19#,
      16#08082B2B08080808#, 16#08082B2B082B0808#, 16#08082B2B082B2B08#, 16#08082B2B2B19192B#,
      16#08082B2B2B2B0808#, 16#0819080808080819#, 16#0819080808081908#, 16#081908080808192B#,
      16#0819080808082B19#, 16#0819080808190808#, 16#081908080819082B#, 16#0819080808191919#,
      16#0819080808192B08#, 16#08190808082B0819#, 16#08190808082B1908#, 16#0819080819080808#,
      16#081908081908082B#, 16#0819080819081919#, 16#0819080819082B08#, 16#0819080819190819#,
      16#0819080819191908#, 16#08190808192B0808#, 16#08190808192B2B2B#, 16#081908082B080819#,
      16#081908082B081908#, 16#081908082B190808#, 16#0819081908080808#, 16#081908190808082B#,
      16#0819081908081919#, 16#0819081908082B08#, 16#0819081908190819#, 16#0819081908191908#,
      16#08190819082B0808#, 16#0819081919080819#, 16#0819081919081908#, 16#0819081919190808#,
      16#081908192B080808#, 16#081908192B191908#, 16#081908192B19192B#, 16#0819082B08080819#,
      16#0819082B08081908#, 16#0819082B0808192B#, 16#0819082B08190808#, 16#0819082B19080808#,
      16#0819082B192B0808#, 16#0819190808080808#, 16#081919080808082B#, 16#0819190808081919#,
      16#0819190808082B08#, 16#0819190808190819#, 16#0819190808191908#, 16#08191908082B0808#,
      16#0819190819080819#, 16#0819190819081908#, 16#0819190819082B19#, 16#0819190819190808#,
      16#08191908192B1908#, 16#081919082B080808#, 16#0819191908080819#, 16#0819191908081908#,
      16#0819191908190808#, 16#0819191919080808#, 16#0819192B08080808#, 16#0819192B08191908#,
      16#0819192B19082B19#, 16#08192B0808080819#, 16#08192B0808081908#, 16#08192B0808190808#,
      16#08192B080819082B#, 16#08192B0819080808#, 16#08192B0819191908#, 16#08192B082B08192B#,
      16#08192B1908080808#, 16#08192B1908081919#, 16#08192B19192B192B#, 16#08192B2B19190819#,
      16#08192B2B2B2B2B19#, 16#082B080808080808#, 16#082B08080808082B#, 16#082B080808081919#,
      16#082B080808082B08#, 16#082B080808082B2B#, 16#082B080808190819#, 16#082B080808191908#,
      16#082B0808082B0808#, 16#082B080819080819#, 16#082B080819081908#, 16#082B080819190808#,
      16#082B08082B080808#, 16#082B08082B2B0808#, 16#082B081908080819#, 16#082B081908081908#,
      16#082B081908190808#, 16#082B081919080808#, 16#082B081919082B08#, 16#082B0819192B1919#,
      16#082B082B08080808#, 16#082B082B082B082B#, 16#082B082B2B080808#, 16#082B082B2B2B2B08#,
      16#082B190808080819#, 16#082B190808081908#, 16#082B190808190808#, 16#082B1908082B2B19#,
      16#082B190819080808#, 16#082B191908080808#, 16#082B191919080819#, 16#082B19191919082B#,
      16#082B19192B192B19#, 16#082B192B08080819#, 16#082B192B08192B2B#, 16#082B192B2B2B192B#,
      16#082B2B0808080808#, 16#082B2B0808082B08#, 16#082B2B0808082B2B#, 16#082B2B08082B0808#,
      16#082B2B0819191919#, 16#082B2B082B082B08#, 16#082B2B082B2B082B#, 16#082B2B19192B2B08#,
      16#082B2B192B190808#, 16#082B2B2B08082B08#, 16#082B2B2B082B0808#, 16#082B2B2B2B08082B#,
      16#082B2B2B2B082B08#, 16#082B2B2B2B082B2B#, 16#1908080808080819#, 16#1908080808081908#,
      16#190808080808192B#, 16#1908080808082B19#, 16#1908080808190808#, 16#190808080819082B#,
      16#1908080808191919#, 16#1908080808192B08#, 16#19080808082B0819#, 16#19080808082B1908#,
      16#1908080819080808#, 16#190808081908082B#, 16#1908080819081919#, 16#1908080819082B08#,
      16#1908080819082B2B#, 16#1908080819190819#, 16#1908080819191908#, 16#19080808192B0808#,
      16#19080808192B1919#, 16#190808082B080819#, 16#190808082B081908#, 16#190808082B190808#,
      16#1908081908080808#, 16#190808190808082B#, 16#1908081908081919#, 16#1908081908082B08#,
      16#1908081908190819#, 16#1908081908191908#, 16#19080819082B0808#, 16#1908081919080819#,
      16#1908081919081908#, 16#1908081919190808#, 16#190808192B080808#, 16#190808192B081919#,
      16#190808192B2B082B#, 16#1908082B08080819#, 16#1908082B08081908#, 16#1908082B08190808#,
      16#1908082B0819082B#, 16#1908082B082B2B19#, 16#1908082B19080808#, 16#1908190808080808#,
      16#190819080808082B#, 16#1908190808081919#, 16#1908190808082B08#, 16#1908190808190819#,
      16#1908190808191908#, 16#1908190808192B19#, 16#19081908082B0808#, 16#1908190819080819#,
      16#1908190819081908#, 16#1908190819190808#, 16#190819082B080808#, 16#190819082B191908#,
      16#1908191908080819#, 16#1908191908081908#, 16#1908191908190808#, 16#19081919082B1908#,
      16#1908191919080808#, 16#190819192B192B2B#, 16#1908192B08080808#, 16#1908192B08082B2B#,
      16#1908192B19081908#, 16#1908192B19190808#, 16#19082B0808080819#, 16#19082B0808081908#,
      16#19082B0808190808#, 16#19082B0819080808#, 16#19082B0819081919#, 16#19082B0819191908#,
      16#19082B08192B082B#, 16#19082B1908080808#, 16#19082B1908190819#, 16#19082B1919081908#,
      16#19082B1919190808#, 16#19082B19192B2B19#, 16#19082B2B08081908#, 16#1919080808080808#,
      16#191908080808082B#, 16#1919080808081919#, 16#1919080808082B08#, 16#1919080808190819#,
      16#1919080808191908#, 16#19190808082B0808#, 16#19190808082B2B08#, 16#1919080819080819#,
      16#1919080819081908#, 16#1919080819190808#, 16#191908082B080808#, 16#1919081908080819#,
      16#1919081908081908#, 16#1919081908190808#, 16#1919081908191919#, 16#1919081919080808#,
      16#191908191908082B#, 16#1919082B08080808#, 16#1919082B19081908#, 16#1919082B2B2B2B2B#,
      16#1919190808080819#, 16#1919190808081908#, 16#1919190808190808#, 16#19191908082B0819#,
      16#1919190819080808#, 16#19191908192B0808#, 16#191919082B080819#, 16#191919082B2B0819#,
      16#1919191908080808#, 16#1919191908082B08#, 16#191919192B080808#, 16#191919192B082B08#,
      16#1919192B082B0819#, 16#1919192B192B2B08#, 16#1919192B2B2B0819#, 16#19192B0808080808#,
      16#19192B0808191908#, 16#19192B0819080819#, 16#19192B0819190808#, 16#19192B082B192B19#,
      16#19192B1908192B2B#, 16#19192B1919080808#, 16#19192B191908082B#, 16#19192B2B2B081919#,
      16#192B080808080819#, 16#192B080808081908#, 16#192B080808190808#, 16#192B080819080808#,
      16#192B080819191908#, 16#192B0808192B082B#, 16#192B08082B08192B#, 16#192B08082B2B2B19#,
      16#192B081908080808#, 16#192B082B082B1908#, 16#192B082B19082B2B#, 16#192B082B2B19082B#,
      16#192B190808080808#, 16#192B19080819192B#, 16#192B191908190808#, 16#192B191919080808#,
      16#192B191919081919#, 16#192B19192B2B1908#, 16#192B2B0808080819#, 16#192B2B08192B2B2B#,
      16#192B2B19082B1919#, 16#192B2B2B0808192B#, 16#192B2B2B19191908#, 16#192B2B2B192B082B#,
      16#2B08080808080808#, 16#2B0808080808082B#, 16#2B08080808081919#, 16#2B08080808082B08#,
      16#2B08080808190819#, 16#2B08080808191908#, 16#2B080808082B0808#, 16#2B080808082B2B2B#,
      16#2B08080819080819#, 16#2B08080819081908#, 16#2B08080819190808#, 16#2B0808082B080808#,
      16#2B0808082B08082B#, 16#2B0808082B2B2B08#, 16#2B0808082B2B2B2B#, 16#2B08081908080819#,
      16#2B08081908081908#, 16#2B0808190808192B#, 16#2B08081908190808#, 16#2B08081919080808#,
      16#2B08081919190819#, 16#2B08081919192B19#, 16#2B08082B08080808#, 16#2B08082B082B0808#,
      16#2B08082B2B080808#, 16#2B08082B2B08082B#, 16#2B08082B2B2B0808#, 16#2B08082B2B2B2B08#,
      16#2B08190808080819#, 16#2B08190808081908#, 16#2B08190808190808#, 16#2B0819080819082B#,
      16#2B08190808191919#, 16#2B08190819080808#, 16#2B081908192B0808#, 16#2B0819082B082B19#,
      16#2B08191908080808#, 16#2B08191919081908#, 16#2B0819192B2B1919#, 16#2B08192B08192B08#,
      16#2B08192B192B2B2B#, 16#2B082B0808080808#, 16#2B082B0808082B08#, 16#2B082B08082B1919#,
      16#2B082B0819192B2B#, 16#2B082B082B080808#, 16#2B082B082B08082B#, 16#2B082B082B2B2B08#,
      16#2B082B190808192B#, 16#2B082B2B082B082B#, 16#2B082B2B2B080808#, 16#2B082B2B2B082B08#,
      16#2B082B2B2B19192B#, 16#2B082B2B2B2B2B08#, 16#2B19080808080819#, 16#2B19080808081908#,
      16#2B19080808190808#, 16#2B19080819080808#, 16#2B1908081919192B#, 16#2B1908082B081908#,
      16#2B19081908080808#, 16#2B190819082B082B#, 16#2B190819192B1908#, 16#2B19082B1919192B#,
      16#2B19082B2B082B19#, 16#2B19190808080808#, 16#2B19190808081919#, 16#2B19190819081908#,
      16#2B19190819190808#, 16#2B19190819192B08#, 16#2B191919082B2B19#, 16#2B1919192B190808#,
      16#2B1919192B19082B#, 16#2B19192B19080819#, 16#2B192B0819190819#, 16#2B192B082B2B192B#,
      16#2B192B1919082B19#, 16#2B192B2B08191919#, 16#2B192B2B192B0808#, 16#2B2B080808080808#,
      16#2B2B08080808082B#, 16#2B2B080808082B08#, 16#2B2B080808082B2B#, 16#2B2B0808082B0808#,
      16#2B2B0808082B2B2B#, 16#2B2B08082B2B0808#, 16#2B2B081919190819#, 16#2B2B081919192B19#,
      16#2B2B08192B2B192B#, 16#2B2B082B08080808#, 16#2B2B082B0808082B#, 16#2B2B082B08082B08#,
      16#2B2B082B082B2B2B#, 16#2B2B082B2B080808#, 16#2B2B082B2B2B0808#, 16#2B2B190819080808#,
      16#2B2B19082B191919#, 16#2B2B192B192B1919#, 16#2B2B192B2B192B08#, 16#2B2B2B0808082B2B#,
      16#2B2B2B08082B0808#, 16#2B2B2B08082B082B#, 16#2B2B2B08082B2B08#, 16#2B2B2B082B2B0808#,
      16#2B2B2B082B2B2B08#, 16#2B2B2B1908081908#, 16#2B2B2B192B081908#, 16#2B2B2B192B08192B#,
      16#2B2B2B2B082B2B08#, 16#2B2B2B2B082B2B2B#, 16#2B2B2B2B2B190819#, 16#2B2B2B2B2B2B2B2B#
     ];

   IQ2S_Grid_Ref : constant array (0 .. 1023) of Interfaces.Unsigned_64 :=
     [
      16#0808080808080808#, 16#080808080808082B#, 16#0808080808081919#, 16#0808080808082B08#,
      16#0808080808082B2B#, 16#0808080808190819#, 16#0808080808191908#, 16#080808080819192B#,
      16#0808080808192B19#, 16#08080808082B0808#, 16#08080808082B082B#, 16#08080808082B1919#,
      16#08080808082B2B08#, 16#0808080819080819#, 16#0808080819081908#, 16#080808081908192B#,
      16#0808080819082B19#, 16#0808080819190808#, 16#080808081919082B#, 16#0808080819191919#,
      16#0808080819192B08#, 16#08080808192B0819#, 16#08080808192B1908#, 16#08080808192B192B#,
      16#08080808192B2B19#, 16#080808082B080808#, 16#080808082B08082B#, 16#080808082B081919#,
      16#080808082B082B08#, 16#080808082B190819#, 16#080808082B191908#, 16#080808082B2B0808#,
      16#080808082B2B1919#, 16#080808082B2B2B2B#, 16#0808081908080819#, 16#0808081908081908#,
      16#080808190808192B#, 16#0808081908082B19#, 16#0808081908190808#, 16#080808190819082B#,
      16#0808081908191919#, 16#0808081908192B08#, 16#08080819082B0819#, 16#08080819082B1908#,
      16#0808081919080808#, 16#080808191908082B#, 16#0808081919081919#, 16#0808081919082B08#,
      16#0808081919190819#, 16#0808081919191908#, 16#080808191919192B#, 16#0808081919192B19#,
      16#08080819192B0808#, 16#08080819192B1919#, 16#08080819192B2B08#, 16#080808192B080819#,
      16#080808192B081908#, 16#080808192B190808#, 16#080808192B19082B#, 16#080808192B191919#,
      16#080808192B2B0819#, 16#080808192B2B1908#, 16#0808082B08080808#, 16#0808082B0808082B#,
      16#0808082B08081919#, 16#0808082B08082B08#, 16#0808082B08190819#, 16#0808082B08191908#,
      16#0808082B082B0808#, 16#0808082B082B2B2B#, 16#0808082B19080819#, 16#0808082B19081908#,
      16#0808082B1908192B#, 16#0808082B19082B19#, 16#0808082B19190808#, 16#0808082B19191919#,
      16#0808082B2B080808#, 16#0808082B2B081919#, 16#0808082B2B082B2B#, 16#0808082B2B191908#,
      16#0808082B2B2B082B#, 16#0808190808080819#, 16#0808190808081908#, 16#080819080808192B#,
      16#0808190808082B19#, 16#0808190808190808#, 16#080819080819082B#, 16#0808190808191919#,
      16#0808190808192B08#, 16#08081908082B0819#, 16#08081908082B1908#, 16#08081908082B192B#,
      16#08081908082B2B19#, 16#0808190819080808#, 16#080819081908082B#, 16#0808190819081919#,
      16#0808190819082B08#, 16#0808190819082B2B#, 16#0808190819190819#, 16#0808190819191908#,
      16#080819081919192B#, 16#0808190819192B19#, 16#08081908192B0808#, 16#08081908192B082B#,
      16#08081908192B1919#, 16#080819082B080819#, 16#080819082B081908#, 16#080819082B08192B#,
      16#080819082B082B19#, 16#080819082B190808#, 16#080819082B191919#, 16#080819082B192B08#,
      16#080819082B2B0819#, 16#080819082B2B1908#, 16#0808191908080808#, 16#080819190808082B#,
      16#0808191908081919#, 16#0808191908082B08#, 16#0808191908082B2B#, 16#0808191908190819#,
      16#0808191908191908#, 16#080819190819192B#, 16#0808191908192B19#, 16#08081919082B0808#,
      16#08081919082B1919#, 16#08081919082B2B08#, 16#0808191919080819#, 16#0808191919081908#,
      16#080819191908192B#, 16#0808191919082B19#, 16#0808191919190808#, 16#080819191919082B#,
      16#0808191919191919#, 16#0808191919192B08#, 16#08081919192B0819#, 16#08081919192B1908#,
      16#080819192B080808#, 16#080819192B08082B#, 16#080819192B081919#, 16#080819192B082B08#,
      16#080819192B190819#, 16#080819192B191908#, 16#080819192B2B0808#, 16#0808192B08080819#,
      16#0808192B08081908#, 16#0808192B0808192B#, 16#0808192B08082B19#, 16#0808192B08190808#,
      16#0808192B08191919#, 16#0808192B19080808#, 16#0808192B19081919#, 16#0808192B19082B08#,
      16#0808192B19190819#, 16#0808192B19191908#, 16#0808192B192B0808#, 16#0808192B2B080819#,
      16#0808192B2B081908#, 16#0808192B2B190808#, 16#08082B0808080808#, 16#08082B080808082B#,
      16#08082B0808081919#, 16#08082B0808082B08#, 16#08082B0808190819#, 16#08082B0808191908#,
      16#08082B080819192B#, 16#08082B0808192B19#, 16#08082B08082B0808#, 16#08082B08082B1919#,
      16#08082B08082B2B2B#, 16#08082B0819080819#, 16#08082B0819081908#, 16#08082B081908192B#,
      16#08082B0819082B19#, 16#08082B0819190808#, 16#08082B081919082B#, 16#08082B0819191919#,
      16#08082B0819192B08#, 16#08082B08192B0819#, 16#08082B08192B1908#, 16#08082B082B080808#,
      16#08082B082B081919#, 16#08082B082B191908#, 16#08082B082B2B2B2B#, 16#08082B1908080819#,
      16#08082B1908081908#, 16#08082B1908190808#, 16#08082B190819082B#, 16#08082B1908191919#,
      16#08082B1908192B08#, 16#08082B19082B0819#, 16#08082B1919080808#, 16#08082B1919081919#,
      16#08082B1919082B08#, 16#08082B1919190819#, 16#08082B1919191908#, 16#08082B19192B0808#,
      16#08082B192B080819#, 16#08082B192B190808#, 16#08082B2B08080808#, 16#08082B2B08190819#,
      16#08082B2B08191908#, 16#08082B2B082B082B#, 16#08082B2B082B2B08#, 16#08082B2B082B2B2B#,
      16#08082B2B19190808#, 16#08082B2B2B192B19#, 16#0819080808080819#, 16#0819080808081908#,
      16#081908080808192B#, 16#0819080808082B19#, 16#0819080808190808#, 16#081908080819082B#,
      16#0819080808191919#, 16#0819080808192B08#, 16#08190808082B0819#, 16#08190808082B1908#,
      16#08190808082B192B#, 16#0819080819080808#, 16#081908081908082B#, 16#0819080819081919#,
      16#0819080819082B08#, 16#0819080819190819#, 16#0819080819191908#, 16#081908081919192B#,
      16#0819080819192B19#, 16#08190808192B0808#, 16#08190808192B082B#, 16#08190808192B1919#,
      16#08190808192B2B08#, 16#081908082B080819#, 16#081908082B081908#, 16#081908082B08192B#,
      16#081908082B190808#, 16#081908082B191919#, 16#081908082B192B08#, 16#081908082B2B0819#,
      16#081908082B2B1908#, 16#0819081908080808#, 16#081908190808082B#, 16#0819081908081919#,
      16#0819081908082B08#, 16#0819081908082B2B#, 16#0819081908190819#, 16#0819081908191908#,
      16#081908190819192B#, 16#0819081908192B19#, 16#08190819082B0808#, 16#08190819082B082B#,
      16#08190819082B1919#, 16#08190819082B2B08#, 16#0819081919080819#, 16#0819081919081908#,
      16#081908191908192B#, 16#0819081919082B19#, 16#0819081919190808#, 16#081908191919082B#,
      16#0819081919191919#, 16#0819081919192B08#, 16#08190819192B0819#, 16#08190819192B1908#,
      16#081908192B080808#, 16#081908192B08082B#, 16#081908192B081919#, 16#081908192B082B08#,
      16#081908192B190819#, 16#081908192B191908#, 16#0819082B08080819#, 16#0819082B08081908#,
      16#0819082B08082B19#, 16#0819082B08190808#, 16#0819082B08191919#, 16#0819082B082B0819#,
      16#0819082B082B1908#, 16#0819082B19080808#, 16#0819082B19081919#, 16#0819082B19190819#,
      16#0819082B19191908#, 16#0819082B2B080819#, 16#0819082B2B081908#, 16#0819082B2B190808#,
      16#0819190808080808#, 16#081919080808082B#, 16#0819190808081919#, 16#0819190808082B08#,
      16#0819190808190819#, 16#0819190808191908#, 16#081919080819192B#, 16#0819190808192B19#,
      16#08191908082B0808#, 16#08191908082B1919#, 16#08191908082B2B08#, 16#0819190819080819#,
      16#0819190819081908#, 16#081919081908192B#, 16#0819190819082B19#, 16#0819190819190808#,
      16#081919081919082B#, 16#0819190819191919#, 16#0819190819192B08#, 16#08191908192B0819#,
      16#08191908192B1908#, 16#081919082B080808#, 16#081919082B08082B#, 16#081919082B081919#,
      16#081919082B082B08#, 16#081919082B190819#, 16#081919082B191908#, 16#081919082B2B0808#,
      16#0819191908080819#, 16#0819191908081908#, 16#081919190808192B#, 16#0819191908082B19#,
      16#0819191908190808#, 16#081919190819082B#, 16#0819191908191919#, 16#0819191908192B08#,
      16#08191919082B0819#, 16#08191919082B1908#, 16#0819191919080808#, 16#081919191908082B#,
      16#0819191919081919#, 16#0819191919082B08#, 16#0819191919190819#, 16#0819191919191908#,
      16#08191919192B0808#, 16#081919192B080819#, 16#081919192B081908#, 16#081919192B190808#,
      16#0819192B08080808#, 16#0819192B08081919#, 16#0819192B08082B08#, 16#0819192B08190819#,
      16#0819192B08191908#, 16#0819192B082B0808#, 16#0819192B19080819#, 16#0819192B19081908#,
      16#0819192B19190808#, 16#0819192B2B080808#, 16#0819192B2B2B2B2B#, 16#08192B0808080819#,
      16#08192B0808081908#, 16#08192B080808192B#, 16#08192B0808082B19#, 16#08192B0808190808#,
      16#08192B0808191919#, 16#08192B0808192B08#, 16#08192B08082B0819#, 16#08192B0819080808#,
      16#08192B081908082B#, 16#08192B0819081919#, 16#08192B0819082B08#, 16#08192B0819190819#,
      16#08192B0819191908#, 16#08192B08192B0808#, 16#08192B082B080819#, 16#08192B082B081908#,
      16#08192B1908080808#, 16#08192B190808082B#, 16#08192B1908081919#, 16#08192B1908082B08#,
      16#08192B1908190819#, 16#08192B1908191908#, 16#08192B19082B0808#, 16#08192B1919080819#,
      16#08192B1919081908#, 16#08192B1919190808#, 16#08192B19192B2B19#, 16#08192B192B2B082B#,
      16#08192B2B08081908#, 16#08192B2B08190808#, 16#08192B2B19080808#, 16#08192B2B1919192B#,
      16#082B080808080808#, 16#082B08080808082B#, 16#082B080808081919#, 16#082B080808082B08#,
      16#082B080808190819#, 16#082B080808191908#, 16#082B08080819192B#, 16#082B080808192B19#,
      16#082B0808082B0808#, 16#082B0808082B1919#, 16#082B0808082B2B2B#, 16#082B080819080819#,
      16#082B080819081908#, 16#082B080819190808#, 16#082B08081919082B#, 16#082B080819191919#,
      16#082B0808192B1908#, 16#082B08082B080808#, 16#082B08082B082B2B#, 16#082B08082B191908#,
      16#082B08082B2B2B2B#, 16#082B081908080819#, 16#082B081908081908#, 16#082B081908190808#,
      16#082B08190819082B#, 16#082B081908191919#, 16#082B0819082B0819#, 16#082B081919080808#,
      16#082B08191908082B#, 16#082B081919081919#, 16#082B081919190819#, 16#082B081919191908#,
      16#082B0819192B0808#, 16#082B08192B080819#, 16#082B08192B081908#, 16#082B08192B190808#,
      16#082B082B08080808#, 16#082B082B08082B2B#, 16#082B082B082B082B#, 16#082B082B082B2B08#,
      16#082B082B082B2B2B#, 16#082B082B19081908#, 16#082B082B19190808#, 16#082B082B2B082B08#,
      16#082B082B2B082B2B#, 16#082B082B2B2B2B08#, 16#082B190808080819#, 16#082B190808081908#,
      16#082B19080808192B#, 16#082B190808082B19#, 16#082B190808190808#, 16#082B190808191919#,
      16#082B190808192B08#, 16#082B1908082B0819#, 16#082B1908082B1908#, 16#082B190819080808#,
      16#082B19081908082B#, 16#082B190819081919#, 16#082B190819082B08#, 16#082B190819190819#,
      16#082B190819191908#, 16#082B1908192B0808#, 16#082B19082B080819#, 16#082B19082B081908#,
      16#082B19082B190808#, 16#082B191908080808#, 16#082B191908081919#, 16#082B191908082B08#,
      16#082B191908190819#, 16#082B191908191908#, 16#082B1919082B0808#, 16#082B191919080819#,
      16#082B191919081908#, 16#082B191919190808#, 16#082B1919192B192B#, 16#082B19192B080808#,
      16#082B192B08080819#, 16#082B192B08081908#, 16#082B192B08190808#, 16#082B192B19080808#,
      16#082B192B19192B19#, 16#082B2B0808080808#, 16#082B2B0808081919#, 16#082B2B0808190819#,
      16#082B2B0808191908#, 16#082B2B0819080819#, 16#082B2B0819081908#, 16#082B2B0819190808#,
      16#082B2B082B082B2B#, 16#082B2B082B2B2B2B#, 16#082B2B1908080819#, 16#082B2B1908081908#,
      16#082B2B1908190808#, 16#082B2B192B191919#, 16#082B2B2B08082B2B#, 16#082B2B2B082B082B#,
      16#082B2B2B192B1908#, 16#082B2B2B2B082B08#, 16#082B2B2B2B082B2B#, 16#1908080808080819#,
      16#1908080808081908#, 16#190808080808192B#, 16#1908080808082B19#, 16#1908080808190808#,
      16#190808080819082B#, 16#1908080808191919#, 16#1908080808192B08#, 16#1908080808192B2B#,
      16#19080808082B0819#, 16#19080808082B1908#, 16#19080808082B192B#, 16#1908080819080808#,
      16#190808081908082B#, 16#1908080819081919#, 16#1908080819082B08#, 16#1908080819082B2B#,
      16#1908080819190819#, 16#1908080819191908#, 16#190808081919192B#, 16#1908080819192B19#,
      16#19080808192B0808#, 16#19080808192B082B#, 16#19080808192B1919#, 16#190808082B080819#,
      16#190808082B081908#, 16#190808082B190808#, 16#190808082B191919#, 16#190808082B192B08#,
      16#190808082B2B0819#, 16#190808082B2B1908#, 16#1908081908080808#, 16#190808190808082B#,
      16#1908081908081919#, 16#1908081908082B08#, 16#1908081908190819#, 16#1908081908191908#,
      16#190808190819192B#, 16#1908081908192B19#, 16#19080819082B0808#, 16#19080819082B082B#,
      16#19080819082B1919#, 16#1908081919080819#, 16#1908081919081908#, 16#190808191908192B#,
      16#1908081919082B19#, 16#1908081919190808#, 16#190808191919082B#, 16#1908081919191919#,
      16#1908081919192B08#, 16#19080819192B0819#, 16#19080819192B1908#, 16#190808192B080808#,
      16#190808192B08082B#, 16#190808192B081919#, 16#190808192B082B08#, 16#190808192B190819#,
      16#190808192B191908#, 16#190808192B2B0808#, 16#1908082B08080819#, 16#1908082B08081908#,
      16#1908082B08190808#, 16#1908082B0819082B#, 16#1908082B08191919#, 16#1908082B08192B08#,
      16#1908082B082B1908#, 16#1908082B19080808#, 16#1908082B19081919#, 16#1908082B19082B08#,
      16#1908082B19190819#, 16#1908082B19191908#, 16#1908082B192B0808#, 16#1908082B2B080819#,
      16#1908082B2B081908#, 16#1908190808080808#, 16#190819080808082B#, 16#1908190808081919#,
      16#1908190808082B08#, 16#1908190808082B2B#, 16#1908190808190819#, 16#1908190808191908#,
      16#190819080819192B#, 16#1908190808192B19#, 16#19081908082B0808#, 16#19081908082B082B#,
      16#19081908082B1919#, 16#19081908082B2B08#, 16#1908190819080819#, 16#1908190819081908#,
      16#190819081908192B#, 16#1908190819082B19#, 16#1908190819190808#, 16#190819081919082B#,
      16#1908190819191919#, 16#1908190819192B08#, 16#19081908192B0819#, 16#19081908192B1908#,
      16#190819082B080808#, 16#190819082B08082B#, 16#190819082B081919#, 16#190819082B082B08#,
      16#190819082B190819#, 16#190819082B191908#, 16#190819082B2B0808#, 16#1908191908080819#,
      16#1908191908081908#, 16#190819190808192B#, 16#1908191908082B19#, 16#1908191908190808#,
      16#190819190819082B#, 16#1908191908191919#, 16#1908191908192B08#, 16#19081919082B0819#,
      16#19081919082B1908#, 16#1908191919080808#, 16#190819191908082B#, 16#1908191919081919#,
      16#1908191919082B08#, 16#1908191919190819#, 16#1908191919191908#, 16#19081919192B0808#,
      16#19081919192B2B2B#, 16#190819192B080819#, 16#190819192B081908#, 16#190819192B190808#,
      16#1908192B08080808#, 16#1908192B0808082B#, 16#1908192B08081919#, 16#1908192B08082B08#,
      16#1908192B08190819#, 16#1908192B08191908#, 16#1908192B082B0808#, 16#1908192B19080819#,
      16#1908192B19081908#, 16#1908192B19190808#, 16#1908192B2B080808#, 16#1908192B2B2B1919#,
      16#19082B0808080819#, 16#19082B0808081908#, 16#19082B0808082B19#, 16#19082B0808190808#,
      16#19082B080819082B#, 16#19082B0808191919#, 16#19082B0808192B08#, 16#19082B08082B0819#,
      16#19082B08082B1908#, 16#19082B0819080808#, 16#19082B081908082B#, 16#19082B0819081919#,
      16#19082B0819082B08#, 16#19082B0819190819#, 16#19082B0819191908#, 16#19082B08192B0808#,
      16#19082B082B081908#, 16#19082B082B190808#, 16#19082B1908080808#, 16#19082B190808082B#,
      16#19082B1908081919#, 16#19082B1908082B08#, 16#19082B1908190819#, 16#19082B1908191908#,
      16#19082B19082B0808#, 16#19082B1919080819#, 16#19082B1919081908#, 16#19082B1919190808#,
      16#19082B192B080808#, 16#19082B192B19192B#, 16#19082B2B08080819#, 16#19082B2B08081908#,
      16#19082B2B08190808#, 16#19082B2B19080808#, 16#1919080808080808#, 16#191908080808082B#,
      16#1919080808081919#, 16#1919080808082B08#, 16#1919080808190819#, 16#1919080808191908#,
      16#191908080819192B#, 16#1919080808192B19#, 16#19190808082B0808#, 16#19190808082B082B#,
      16#19190808082B1919#, 16#19190808082B2B08#, 16#1919080819080819#, 16#1919080819081908#,
      16#191908081908192B#, 16#1919080819082B19#, 16#1919080819190808#, 16#191908081919082B#,
      16#1919080819191919#, 16#1919080819192B08#, 16#19190808192B0819#, 16#19190808192B1908#,
      16#191908082B080808#, 16#191908082B08082B#, 16#191908082B081919#, 16#191908082B082B08#,
      16#191908082B190819#, 16#191908082B191908#, 16#1919081908080819#, 16#1919081908081908#,
      16#191908190808192B#, 16#1919081908082B19#, 16#1919081908190808#, 16#191908190819082B#,
      16#1919081908191919#, 16#1919081908192B08#, 16#19190819082B0819#, 16#19190819082B1908#,
      16#1919081919080808#, 16#191908191908082B#, 16#1919081919081919#, 16#1919081919082B08#,
      16#1919081919190819#, 16#1919081919191908#, 16#19190819192B0808#, 16#191908192B080819#,
      16#191908192B081908#, 16#191908192B190808#, 16#1919082B08080808#, 16#1919082B08081919#,
      16#1919082B08082B08#, 16#1919082B08190819#, 16#1919082B08191908#, 16#1919082B082B0808#,
      16#1919082B19080819#, 16#1919082B19081908#, 16#1919082B19190808#, 16#1919082B192B2B19#,
      16#1919082B2B080808#, 16#1919190808080819#, 16#1919190808081908#, 16#191919080808192B#,
      16#1919190808082B19#, 16#1919190808190808#, 16#191919080819082B#, 16#1919190808191919#,
      16#1919190808192B08#, 16#19191908082B0819#, 16#19191908082B1908#, 16#1919190819080808#,
      16#191919081908082B#, 16#1919190819081919#, 16#1919190819082B08#, 16#1919190819190819#,
      16#1919190819191908#, 16#19191908192B0808#, 16#191919082B080819#, 16#191919082B081908#,
      16#191919082B190808#, 16#1919191908080808#, 16#191919190808082B#, 16#1919191908081919#,
      16#1919191908082B08#, 16#1919191908190819#, 16#1919191908191908#, 16#19191919082B0808#,
      16#1919191919080819#, 16#1919191919081908#, 16#1919191919190808#, 16#191919192B080808#,
      16#1919192B08080819#, 16#1919192B08081908#, 16#1919192B08190808#, 16#1919192B082B192B#,
      16#1919192B19080808#, 16#19192B0808080808#, 16#19192B080808082B#, 16#19192B0808081919#,
      16#19192B0808082B08#, 16#19192B0808190819#, 16#19192B0808191908#, 16#19192B08082B0808#,
      16#19192B0819080819#, 16#19192B0819081908#, 16#19192B0819190808#, 16#19192B0819192B2B#,
      16#19192B082B080808#, 16#19192B1908080819#, 16#19192B1908081908#, 16#19192B1908190808#,
      16#19192B1919080808#, 16#19192B2B08080808#, 16#19192B2B08192B19#, 16#19192B2B2B081919#,
      16#19192B2B2B2B2B08#, 16#192B080808080819#, 16#192B080808081908#, 16#192B08080808192B#,
      16#192B080808190808#, 16#192B08080819082B#, 16#192B080808191919#, 16#192B080808192B08#,
      16#192B0808082B0819#, 16#192B0808082B1908#, 16#192B080819080808#, 16#192B080819081919#,
      16#192B080819082B08#, 16#192B080819190819#, 16#192B080819191908#, 16#192B0808192B0808#,
      16#192B08082B081908#, 16#192B08082B190808#, 16#192B081908080808#, 16#192B08190808082B#,
      16#192B081908081919#, 16#192B081908082B08#, 16#192B081908190819#, 16#192B081908191908#,
      16#192B0819082B0808#, 16#192B081919080819#, 16#192B081919081908#, 16#192B081919190808#,
      16#192B08192B080808#, 16#192B08192B192B19#, 16#192B082B08081908#, 16#192B082B08190808#,
      16#192B082B19080808#, 16#192B082B1919192B#, 16#192B082B2B2B0819#, 16#192B190808080808#,
      16#192B190808081919#, 16#192B190808082B08#, 16#192B190808190819#, 16#192B190808191908#,
      16#192B1908082B0808#, 16#192B190819080819#, 16#192B190819081908#, 16#192B190819190808#,
      16#192B19082B080808#, 16#192B191908080819#, 16#192B191908081908#, 16#192B191908190808#,
      16#192B191919080808#, 16#192B191919082B2B#, 16#192B1919192B2B08#, 16#192B19192B19082B#,
      16#192B192B08080808#, 16#192B192B2B191908#, 16#192B2B0808080819#, 16#192B2B0808081908#,
      16#192B2B0808190808#, 16#192B2B08192B1919#, 16#192B2B082B192B08#, 16#192B2B1908080808#,
      16#192B2B19082B2B2B#, 16#192B2B2B1908082B#, 16#192B2B2B2B2B0819#, 16#2B08080808080808#,
      16#2B0808080808082B#, 16#2B08080808081919#, 16#2B08080808082B08#, 16#2B08080808190819#,
      16#2B08080808191908#, 16#2B08080808192B19#, 16#2B080808082B0808#, 16#2B080808082B1919#,
      16#2B08080819080819#, 16#2B08080819081908#, 16#2B08080819190808#, 16#2B0808081919082B#,
      16#2B08080819191919#, 16#2B08080819192B08#, 16#2B080808192B0819#, 16#2B0808082B080808#,
      16#2B0808082B081919#, 16#2B0808082B190819#, 16#2B0808082B191908#, 16#2B08081908080819#,
      16#2B08081908081908#, 16#2B08081908082B19#, 16#2B08081908190808#, 16#2B0808190819082B#,
      16#2B08081908191919#, 16#2B08081908192B08#, 16#2B080819082B0819#, 16#2B080819082B1908#,
      16#2B08081919080808#, 16#2B0808191908082B#, 16#2B08081919081919#, 16#2B08081919082B08#,
      16#2B08081919190819#, 16#2B08081919191908#, 16#2B0808192B080819#, 16#2B0808192B081908#,
      16#2B0808192B190808#, 16#2B0808192B2B2B19#, 16#2B08082B08080808#, 16#2B08082B08081919#,
      16#2B08082B08082B2B#, 16#2B08082B08190819#, 16#2B08082B08191908#, 16#2B08082B19080819#,
      16#2B08082B19081908#, 16#2B08082B19190808#, 16#2B08190808080819#, 16#2B08190808081908#,
      16#2B0819080808192B#, 16#2B08190808082B19#, 16#2B08190808190808#, 16#2B0819080819082B#,
      16#2B08190808191919#, 16#2B08190808192B08#, 16#2B081908082B0819#, 16#2B08190819080808#,
      16#2B0819081908082B#, 16#2B08190819081919#, 16#2B08190819082B08#, 16#2B08190819190819#,
      16#2B08190819191908#, 16#2B081908192B0808#, 16#2B0819082B080819#, 16#2B0819082B081908#,
      16#2B0819082B190808#, 16#2B08191908080808#, 16#2B0819190808082B#, 16#2B08191908081919#,
      16#2B08191908082B08#, 16#2B08191908190819#, 16#2B08191908191908#, 16#2B081919082B0808#,
      16#2B08191919080819#, 16#2B08191919081908#, 16#2B08191919190808#, 16#2B0819192B080808#,
      16#2B0819192B082B2B#, 16#2B08192B08080819#, 16#2B08192B08081908#, 16#2B08192B08190808#,
      16#2B08192B082B2B19#, 16#2B08192B19080808#, 16#2B082B0808080808#, 16#2B082B0808081919#,
      16#2B082B0808190819#, 16#2B082B0808191908#, 16#2B082B0819080819#, 16#2B082B0819081908#,
      16#2B082B0819190808#, 16#2B082B082B2B082B#, 16#2B082B1908080819#, 16#2B082B1908081908#,
      16#2B082B1919080808#, 16#2B082B19192B1919#, 16#2B082B2B082B082B#, 16#2B082B2B19192B08#,
      16#2B082B2B19192B2B#, 16#2B082B2B2B08082B#, 16#2B082B2B2B2B082B#, 16#2B19080808080819#,
      16#2B19080808081908#, 16#2B19080808082B19#, 16#2B19080808190808#, 16#2B1908080819082B#,
      16#2B19080808191919#, 16#2B19080808192B08#, 16#2B190808082B1908#, 16#2B19080819080808#,
      16#2B1908081908082B#, 16#2B19080819081919#, 16#2B19080819082B08#, 16#2B19080819190819#,
      16#2B19080819191908#, 16#2B190808192B0808#, 16#2B1908082B080819#, 16#2B1908082B081908#,
      16#2B1908082B190808#, 16#2B19081908080808#, 16#2B19081908081919#, 16#2B19081908190819#,
      16#2B19081908191908#, 16#2B19081919080819#, 16#2B19081919081908#, 16#2B19081919190808#,
      16#2B19081919192B2B#, 16#2B19082B08080819#, 16#2B19082B08081908#, 16#2B19082B08190808#,
      16#2B19082B19080808#, 16#2B19082B2B2B192B#, 16#2B19190808080808#, 16#2B1919080808082B#,
      16#2B19190808081919#, 16#2B19190808082B08#, 16#2B19190808190819#, 16#2B19190808191908#,
      16#2B191908082B0808#, 16#2B19190819080819#, 16#2B19190819081908#, 16#2B19190819190808#,
      16#2B1919082B080808#, 16#2B1919082B19192B#, 16#2B19191908080819#, 16#2B19191908081908#,
      16#2B19191908190808#, 16#2B19191919080808#, 16#2B1919192B192B08#, 16#2B1919192B2B0819#,
      16#2B19192B08080808#, 16#2B19192B1908192B#, 16#2B19192B192B1908#, 16#2B192B0808080819#,
      16#2B192B0808081908#, 16#2B192B0808190808#, 16#2B192B08082B192B#, 16#2B192B0819080808#,
      16#2B192B082B2B2B19#, 16#2B192B1908080808#, 16#2B192B1919082B19#, 16#2B192B191919082B#,
      16#2B192B2B2B190808#, 16#2B2B080808080808#, 16#2B2B080808081919#, 16#2B2B080808082B2B#,
      16#2B2B080808191908#, 16#2B2B0808082B082B#, 16#2B2B0808082B2B2B#, 16#2B2B080819080819#,
      16#2B2B080819081908#, 16#2B2B080819190808#, 16#2B2B08082B2B082B#, 16#2B2B08082B2B2B2B#,
      16#2B2B081919080808#, 16#2B2B0819192B1919#, 16#2B2B082B0808082B#, 16#2B2B082B08082B2B#,
      16#2B2B082B082B082B#, 16#2B2B082B082B2B08#, 16#2B2B082B082B2B2B#, 16#2B2B082B2B08082B#,
      16#2B2B082B2B082B08#, 16#2B2B082B2B082B2B#, 16#2B2B082B2B2B2B08#, 16#2B2B190808080819#,
      16#2B2B190808081908#, 16#2B2B190808190808#, 16#2B2B190819080808#, 16#2B2B19082B082B19#,
      16#2B2B19082B2B1908#, 16#2B2B191908080808#, 16#2B2B191908192B19#, 16#2B2B192B19190819#,
      16#2B2B2B0808082B2B#, 16#2B2B2B08082B2B08#, 16#2B2B2B082B2B082B#, 16#2B2B2B1919191908#,
      16#2B2B2B192B08192B#, 16#2B2B2B2B08082B08#, 16#2B2B2B2B08082B2B#, 16#2B2B2B2B082B0808#,
      16#2B2B2B2B082B082B#, 16#2B2B2B2B082B2B08#, 16#2B2B2B2B2B082B08#, 16#2B2B2B2B2B2B2B2B#
     ];

   IQ3XXS_Grid_Ref : constant array (0 .. 255) of Interfaces.Unsigned_32 :=
     [
      16#04040404#, 16#04040414#, 16#04040424#, 16#04040C0C#, 16#04040C1C#, 16#04040C3E#,
      16#04041404#, 16#04041414#, 16#04041C0C#, 16#04042414#, 16#04043E1C#, 16#04043E2C#,
      16#040C040C#, 16#040C041C#, 16#040C0C04#, 16#040C0C14#, 16#040C140C#, 16#040C142C#,
      16#040C1C04#, 16#040C1C14#, 16#040C240C#, 16#040C2C24#, 16#040C3E04#, 16#04140404#,
      16#04140414#, 16#04140424#, 16#04140C0C#, 16#04141404#, 16#04141414#, 16#04141C0C#,
      16#04141C1C#, 16#04141C3E#, 16#04142C0C#, 16#04142C3E#, 16#04143E2C#, 16#041C040C#,
      16#041C043E#, 16#041C0C04#, 16#041C0C14#, 16#041C142C#, 16#041C3E04#, 16#04240C1C#,
      16#04241C3E#, 16#04242424#, 16#04242C3E#, 16#04243E1C#, 16#04243E2C#, 16#042C040C#,
      16#042C043E#, 16#042C1C14#, 16#042C2C14#, 16#04341C2C#, 16#04343424#, 16#043E0C04#,
      16#043E0C24#, 16#043E0C34#, 16#043E241C#, 16#043E340C#, 16#0C04040C#, 16#0C04041C#,
      16#0C040C04#, 16#0C040C14#, 16#0C04140C#, 16#0C04141C#, 16#0C041C04#, 16#0C041C14#,
      16#0C041C24#, 16#0C04243E#, 16#0C042C04#, 16#0C0C0404#, 16#0C0C0414#, 16#0C0C0C0C#,
      16#0C0C1404#, 16#0C0C1414#, 16#0C14040C#, 16#0C14041C#, 16#0C140C04#, 16#0C140C14#,
      16#0C14140C#, 16#0C141C04#, 16#0C143E14#, 16#0C1C0404#, 16#0C1C0414#, 16#0C1C1404#,
      16#0C1C1C0C#, 16#0C1C2434#, 16#0C1C3434#, 16#0C24040C#, 16#0C24042C#, 16#0C242C04#,
      16#0C2C1404#, 16#0C2C1424#, 16#0C2C2434#, 16#0C2C3E0C#, 16#0C34042C#, 16#0C3E1414#,
      16#0C3E2404#, 16#14040404#, 16#14040414#, 16#14040C0C#, 16#14040C1C#, 16#14041404#,
      16#14041414#, 16#14041434#, 16#14041C0C#, 16#14042414#, 16#140C040C#, 16#140C041C#,
      16#140C042C#, 16#140C0C04#, 16#140C0C14#, 16#140C140C#, 16#140C1C04#, 16#140C341C#,
      16#140C343E#, 16#140C3E04#, 16#14140404#, 16#14140414#, 16#14140C0C#, 16#14140C3E#,
      16#14141404#, 16#14141414#, 16#14141C3E#, 16#14142404#, 16#14142C2C#, 16#141C040C#,
      16#141C0C04#, 16#141C0C24#, 16#141C3E04#, 16#141C3E24#, 16#14241C2C#, 16#14242C1C#,
      16#142C041C#, 16#142C143E#, 16#142C240C#, 16#142C3E24#, 16#143E040C#, 16#143E041C#,
      16#143E0C34#, 16#143E242C#, 16#1C04040C#, 16#1C040C04#, 16#1C040C14#, 16#1C04140C#,
      16#1C04141C#, 16#1C042C04#, 16#1C04342C#, 16#1C043E14#, 16#1C0C0404#, 16#1C0C0414#,
      16#1C0C1404#, 16#1C0C1C0C#, 16#1C0C2424#, 16#1C0C2434#, 16#1C14040C#, 16#1C14041C#,
      16#1C140C04#, 16#1C14142C#, 16#1C142C14#, 16#1C143E14#, 16#1C1C0C0C#, 16#1C1C1C1C#,
      16#1C241C04#, 16#1C24243E#, 16#1C243E14#, 16#1C2C0404#, 16#1C2C0434#, 16#1C2C1414#,
      16#1C2C2C2C#, 16#1C340C24#, 16#1C341C34#, 16#1C34341C#, 16#1C3E1C1C#, 16#1C3E3404#,
      16#24040424#, 16#24040C3E#, 16#24041C2C#, 16#24041C3E#, 16#24042C1C#, 16#24042C3E#,
      16#240C3E24#, 16#24141404#, 16#24141C3E#, 16#24142404#, 16#24143404#, 16#24143434#,
      16#241C043E#, 16#241C242C#, 16#24240424#, 16#24242C0C#, 16#24243424#, 16#242C142C#,
      16#242C241C#, 16#242C3E04#, 16#243E042C#, 16#243E0C04#, 16#243E0C14#, 16#243E1C04#,
      16#2C040C14#, 16#2C04240C#, 16#2C043E04#, 16#2C0C0404#, 16#2C0C0434#, 16#2C0C1434#,
      16#2C0C2C2C#, 16#2C140C24#, 16#2C141C14#, 16#2C143E14#, 16#2C1C0414#, 16#2C1C2C1C#,
      16#2C240C04#, 16#2C24141C#, 16#2C24143E#, 16#2C243E14#, 16#2C2C0414#, 16#2C2C1C0C#,
      16#2C342C04#, 16#2C3E1424#, 16#2C3E2414#, 16#34041424#, 16#34042424#, 16#34042434#,
      16#34043424#, 16#340C140C#, 16#340C340C#, 16#34140C3E#, 16#34143424#, 16#341C1C04#,
      16#341C1C34#, 16#34242424#, 16#342C042C#, 16#342C2C14#, 16#34341C1C#, 16#343E041C#,
      16#343E140C#, 16#3E04041C#, 16#3E04042C#, 16#3E04043E#, 16#3E040C04#, 16#3E041C14#,
      16#3E042C14#, 16#3E0C1434#, 16#3E0C2404#, 16#3E140C14#, 16#3E14242C#, 16#3E142C14#,
      16#3E1C0404#, 16#3E1C0C2C#, 16#3E1C1C1C#, 16#3E1C3404#, 16#3E24140C#, 16#3E24240C#,
      16#3E2C0404#, 16#3E2C0414#, 16#3E2C1424#, 16#3E341C04#
     ];

   IQ1S_Grid_Ref : constant array (0 .. 2047) of Interfaces.Unsigned_64 :=
     [
      16#FFFFFFFFFFFFFFFF#, 16#FFFFFFFFFFFFFF01#, 16#FFFFFFFFFFFF0000#, 16#FFFFFFFFFFFF01FF#,
      16#FFFFFFFFFFFF0101#, 16#FFFFFFFFFF00FF00#, 16#FFFFFFFFFF000000#, 16#FFFFFFFFFF01FFFF#,
      16#FFFFFFFFFF01FF01#, 16#FFFFFFFFFF0101FF#, 16#FFFFFFFFFF010101#, 16#FFFFFFFF00FF0000#,
      16#FFFFFFFF0000FF00#, 16#FFFFFFFF000000FF#, 16#FFFFFFFF00000001#, 16#FFFFFFFF00010000#,
      16#FFFFFFFF01FFFFFF#, 16#FFFFFFFF01FFFF01#, 16#FFFFFFFF01FF01FF#, 16#FFFFFFFF01FF0101#,
      16#FFFFFFFF01000000#, 16#FFFFFFFF0101FFFF#, 16#FFFFFFFF0101FF01#, 16#FFFFFFFF010101FF#,
      16#FFFFFFFF01010101#, 16#FFFFFF00FFFF00FF#, 16#FFFFFF00FFFF0000#, 16#FFFFFF00FF00FF00#,
      16#FFFFFF00FF0000FF#, 16#FFFFFF00FF000001#, 16#FFFFFF00FF000100#, 16#FFFFFF00FF000101#,
      16#FFFFFF00FF010000#, 16#FFFFFF0000FFFF00#, 16#FFFFFF0000FF0001#, 16#FFFFFF0000FF0100#,
      16#FFFFFF000000FF01#, 16#FFFFFF0000000000#, 16#FFFFFF0000000101#, 16#FFFFFF000001FF00#,
      16#FFFFFF00000100FF#, 16#FFFFFF0000010001#, 16#FFFFFF00000101FF#, 16#FFFFFF0001FF0000#,
      16#FFFFFF000100FF00#, 16#FFFFFF00010000FF#, 16#FFFFFF0001000001#, 16#FFFFFF0001010000#,
      16#FFFFFF01FFFFFFFF#, 16#FFFFFF01FFFFFF01#, 16#FFFFFF01FFFF01FF#, 16#FFFFFF01FFFF0101#,
      16#FFFFFF01FF000000#, 16#FFFFFF01FF01FFFF#, 16#FFFFFF01FF01FF01#, 16#FFFFFF01FF0101FF#,
      16#FFFFFF01FF010101#, 16#FFFFFF0100FF0000#, 16#FFFFFF010000FF00#, 16#FFFFFF0100000100#,
      16#FFFFFF01000100FF#, 16#FFFFFF0100010100#, 16#FFFFFF0101FFFFFF#, 16#FFFFFF0101FFFF01#,
      16#FFFFFF0101FF01FF#, 16#FFFFFF0101FF0101#, 16#FFFFFF010100FF00#, 16#FFFFFF0101000000#,
      16#FFFFFF0101000100#, 16#FFFFFF010101FFFF#, 16#FFFFFF010101FF01#, 16#FFFFFF01010101FF#,
      16#FFFFFF0101010101#, 16#FFFF00FFFF00FF00#, 16#FFFF00FFFF0000FF#, 16#FFFF00FFFF000001#,
      16#FFFF00FFFF010000#, 16#FFFF00FF00FFFF00#, 16#FFFF00FF00FF0100#, 16#FFFF00FF00000000#,
      16#FFFF00FF00000101#, 16#FFFF00FF000100FF#, 16#FFFF00FF00010000#, 16#FFFF00FF0100FF00#,
      16#FFFF00FF01000100#, 16#FFFF00FF01010000#, 16#FFFF0000FFFFFF00#, 16#FFFF0000FFFF00FF#,
      16#FFFF0000FFFF0000#, 16#FFFF0000FFFF0001#, 16#FFFF0000FF000000#, 16#FFFF0000FF0001FF#,
      16#FFFF0000FF000101#, 16#FFFF0000FF010100#, 16#FFFF000000FFFFFF#, 16#FFFF000000FF0000#,
      16#FFFF000000FF0101#, 16#FFFF00000000FFFF#, 16#FFFF00000000FF00#, 16#FFFF0000000000FF#,
      16#FFFF000000000000#, 16#FFFF000000000001#, 16#FFFF000000000100#, 16#FFFF00000001FFFF#,
      16#FFFF00000001FF01#, 16#FFFF000000010000#, 16#FFFF0000000101FF#, 16#FFFF000000010101#,
      16#FFFF000001FFFF00#, 16#FFFF00000100FF00#, 16#FFFF000001000000#, 16#FFFF0000010001FF#,
      16#FFFF000001000101#, 16#FFFF00000101FF00#, 16#FFFF0000010100FF#, 16#FFFF000001010000#,
      16#FFFF000001010001#, 16#FFFF000001010100#, 16#FFFF0001FF0000FF#, 16#FFFF0001FF000100#,
      16#FFFF000100FFFF00#, 16#FFFF000100FF00FF#, 16#FFFF00010000FFFF#, 16#FFFF00010000FF01#,
      16#FFFF000100000000#, 16#FFFF0001000001FF#, 16#FFFF00010001FFFF#, 16#FFFF00010001FF00#,
      16#FFFF000100010001#, 16#FFFF000100010100#, 16#FFFF000101FF0000#, 16#FFFF00010100FF00#,
      16#FFFF0001010000FF#, 16#FFFF000101000100#, 16#FFFF01FFFFFFFFFF#, 16#FFFF01FFFFFFFF01#,
      16#FFFF01FFFFFF01FF#, 16#FFFF01FFFFFF0101#, 16#FFFF01FFFF000000#, 16#FFFF01FFFF01FFFF#,
      16#FFFF01FFFF01FF01#, 16#FFFF01FFFF0101FF#, 16#FFFF01FFFF010101#, 16#FFFF01FF00FF0000#,
      16#FFFF01FF0000FF00#, 16#FFFF01FF00000001#, 16#FFFF01FF00010000#, 16#FFFF01FF01FFFFFF#,
      16#FFFF01FF01FFFF01#, 16#FFFF01FF01FF01FF#, 16#FFFF01FF01FF0101#, 16#FFFF01FF01000000#,
      16#FFFF01FF0101FFFF#, 16#FFFF01FF0101FF01#, 16#FFFF01FF010101FF#, 16#FFFF01FF01010101#,
      16#FFFF0100FFFF0000#, 16#FFFF0100FF00FF00#, 16#FFFF0100FF0000FF#, 16#FFFF0100FF000100#,
      16#FFFF0100FF0100FF#, 16#FFFF0100FF010000#, 16#FFFF010000FFFF00#, 16#FFFF01000000FFFF#,
      16#FFFF01000000FF00#, 16#FFFF010000000000#, 16#FFFF01000001FF00#, 16#FFFF0100000100FF#,
      16#FFFF010000010100#, 16#FFFF01000100FF00#, 16#FFFF0100010000FF#, 16#FFFF010001000001#,
      16#FFFF010001000100#, 16#FFFF010001010000#, 16#FFFF0101FFFFFFFF#, 16#FFFF0101FFFFFF01#,
      16#FFFF0101FFFF01FF#, 16#FFFF0101FFFF0101#, 16#FFFF0101FF000000#, 16#FFFF0101FF01FFFF#,
      16#FFFF0101FF01FF01#, 16#FFFF0101FF0101FF#, 16#FFFF0101FF010101#, 16#FFFF010100FF0000#,
      16#FFFF01010000FF00#, 16#FFFF010100000100#, 16#FFFF01010001FF00#, 16#FFFF010100010000#,
      16#FFFF010101FFFFFF#, 16#FFFF010101FFFF01#, 16#FFFF010101FF0000#, 16#FFFF010101FF01FF#,
      16#FFFF010101FF0101#, 16#FFFF010101000000#, 16#FFFF01010101FFFF#, 16#FFFF01010101FF01#,
      16#FFFF0101010101FF#, 16#FFFF010101010101#, 16#FF00FFFFFF00FFFF#, 16#FF00FFFFFF00FF00#,
      16#FF00FFFFFF0000FF#, 16#FF00FFFFFF000100#, 16#FF00FFFFFF0100FF#, 16#FF00FFFFFF010000#,
      16#FF00FFFF00FFFF00#, 16#FF00FFFF00FF00FF#, 16#FF00FFFF0000FFFF#, 16#FF00FFFF00000000#,
      16#FF00FFFF000001FF#, 16#FF00FFFF0001FF00#, 16#FF00FFFF000100FF#, 16#FF00FFFF00010000#,
      16#FF00FFFF00010100#, 16#FF00FFFF0100FF00#, 16#FF00FFFF010000FF#, 16#FF00FFFF01000001#,
      16#FF00FFFF0101FF00#, 16#FF00FFFF01010000#, 16#FF00FF00FFFFFF00#, 16#FF00FF00FFFF00FF#,
      16#FF00FF00FFFF0001#, 16#FF00FF00FFFF0100#, 16#FF00FF00FF00FFFF#, 16#FF00FF00FF00FF01#,
      16#FF00FF00FF000000#, 16#FF00FF00FF0001FF#, 16#FF00FF00FF01FF00#, 16#FF00FF00FF0100FF#,
      16#FF00FF00FF010100#, 16#FF00FF0000FF0000#, 16#FF00FF0000FF0101#, 16#FF00FF000000FFFF#,
      16#FF00FF000000FF00#, 16#FF00FF000000FF01#, 16#FF00FF00000000FF#, 16#FF00FF0000000000#,
      16#FF00FF0000000001#, 16#FF00FF0000000100#, 16#FF00FF000001FFFF#, 16#FF00FF0000010000#,
      16#FF00FF0001FF00FF#, 16#FF00FF000100FF01#, 16#FF00FF0001000000#, 16#FF00FF000101FF00#,
      16#FF00FF00010100FF#, 16#FF00FF01FF00FF00#, 16#FF00FF01FF0000FF#, 16#FF00FF01FF000001#,
      16#FF00FF01FF010000#, 16#FF00FF0100FFFFFF#, 16#FF00FF0100FF0001#, 16#FF00FF0100FF0100#,
      16#FF00FF010000FF01#, 16#FF00FF0100000000#, 16#FF00FF01000001FF#, 16#FF00FF0100000101#,
      16#FF00FF01000100FF#, 16#FF00FF0100010001#, 16#FF00FF0101FF0000#, 16#FF00FF010100FF00#,
      16#FF00FF01010000FF#, 16#FF00FF0101000001#, 16#FF00FF0101010000#, 16#FF0000FFFFFFFF00#,
      16#FF0000FFFFFF0001#, 16#FF0000FFFFFF0100#, 16#FF0000FFFF0000FF#, 16#FF0000FFFF000000#,
      16#FF0000FFFF0001FF#, 16#FF0000FFFF000100#, 16#FF0000FFFF01FF00#, 16#FF0000FFFF010001#,
      16#FF0000FF00FFFF00#, 16#FF0000FF00FF0000#, 16#FF0000FF00FF0001#, 16#FF0000FF00FF01FF#,
      16#FF0000FF00FF0101#, 16#FF0000FF0000FF00#, 16#FF0000FF000000FF#, 16#FF0000FF00000000#,
      16#FF0000FF00000001#, 16#FF0000FF00000100#, 16#FF0000FF0001FF01#, 16#FF0000FF00010000#,
      16#FF0000FF000101FF#, 16#FF0000FF01FF00FF#, 16#FF0000FF01FF0100#, 16#FF0000FF0100FFFF#,
      16#FF0000FF010000FF#, 16#FF0000FF01000000#, 16#FF0000FF010001FF#, 16#FF0000FF01000100#,
      16#FF0000FF01000101#, 16#FF0000FF0101FF00#, 16#FF0000FF010100FF#, 16#FF0000FF01010000#,
      16#FF0000FF01010100#, 16#FF000000FFFFFF01#, 16#FF000000FFFF0000#, 16#FF000000FFFF0101#,
      16#FF000000FF00FF00#, 16#FF000000FF0000FF#, 16#FF000000FF000000#, 16#FF000000FF000001#,
      16#FF000000FF000100#, 16#FF000000FF01FFFF#, 16#FF000000FF01FF01#, 16#FF000000FF010000#,
      16#FF000000FF0101FF#, 16#FF000000FF010101#, 16#FF00000000FFFF00#, 16#FF00000000FF00FF#,
      16#FF00000000FF0000#, 16#FF00000000FF0001#, 16#FF0000000000FF00#, 16#FF0000000000FF01#,
      16#FF000000000000FF#, 16#FF00000000000000#, 16#FF00000000000001#, 16#FF00000000000100#,
      16#FF00000000000101#, 16#FF0000000001FF00#, 16#FF000000000100FF#, 16#FF00000000010000#,
      16#FF00000000010001#, 16#FF00000000010100#, 16#FF00000001FFFFFF#, 16#FF00000001FFFF01#,
      16#FF00000001FF00FF#, 16#FF00000001FF0000#, 16#FF00000001FF01FF#, 16#FF00000001FF0101#,
      16#FF0000000100FFFF#, 16#FF0000000100FF00#, 16#FF000000010000FF#, 16#FF00000001000000#,
      16#FF00000001000001#, 16#FF00000001000100#, 16#FF00000001000101#, 16#FF0000000101FFFF#,
      16#FF0000000101FF01#, 16#FF00000001010000#, 16#FF000001FFFFFF00#, 16#FF000001FFFF00FF#,
      16#FF000001FFFF0000#, 16#FF000001FFFF0001#, 16#FF000001FF000000#, 16#FF000001FF000001#,
      16#FF000001FF0001FF#, 16#FF000001FF000101#, 16#FF000001FF01FF00#, 16#FF000001FF010001#,
      16#FF00000100FFFFFF#, 16#FF00000100FFFF01#, 16#FF00000100FF00FF#, 16#FF00000100FF0000#,
      16#FF00000100FF01FF#, 16#FF00000100FF0101#, 16#FF0000010000FF00#, 16#FF00000100000000#,
      16#FF00000100000001#, 16#FF000001000001FF#, 16#FF00000100000100#, 16#FF0000010001FF00#,
      16#FF000001000100FF#, 16#FF00000100010000#, 16#FF000001000101FF#, 16#FF00000100010100#,
      16#FF00000100010101#, 16#FF00000101FF0001#, 16#FF00000101FF0101#, 16#FF0000010100FF01#,
      16#FF00000101000000#, 16#FF000001010100FF#, 16#FF00000101010100#, 16#FF0001FFFF00FF00#,
      16#FF0001FFFF000001#, 16#FF0001FFFF010000#, 16#FF0001FF00FFFF00#, 16#FF0001FF00FF00FF#,
      16#FF0001FF00FF0001#, 16#FF0001FF00FF0100#, 16#FF0001FF0000FFFF#, 16#FF0001FF00000000#,
      16#FF0001FF000001FF#, 16#FF0001FF00000101#, 16#FF0001FF0001FFFF#, 16#FF0001FF0001FF00#,
      16#FF0001FF000100FF#, 16#FF0001FF00010001#, 16#FF0001FF00010100#, 16#FF0001FF01FF0000#,
      16#FF0001FF0100FF00#, 16#FF0001FF010000FF#, 16#FF0001FF01010000#, 16#FF000100FF00FFFF#,
      16#FF000100FF00FF01#, 16#FF000100FF000000#, 16#FF000100FF000101#, 16#FF000100FF01FF00#,
      16#FF000100FF010000#, 16#FF00010000FFFF01#, 16#FF00010000FF00FF#, 16#FF00010000FF0000#,
      16#FF00010000FF01FF#, 16#FF0001000000FF00#, 16#FF000100000000FF#, 16#FF00010000000000#,
      16#FF00010000000001#, 16#FF00010000000100#, 16#FF00010000000101#, 16#FF0001000001FFFF#,
      16#FF00010000010000#, 16#FF00010000010101#, 16#FF00010001FF0100#, 16#FF0001000100FF00#,
      16#FF0001000100FF01#, 16#FF00010001000000#, 16#FF000100010001FF#, 16#FF0001000101FF00#,
      16#FF00010001010001#, 16#FF00010001010100#, 16#FF000101FFFF0100#, 16#FF000101FF000001#,
      16#FF000101FF0100FF#, 16#FF000101FF010001#, 16#FF00010100FF00FF#, 16#FF00010100FF0001#,
      16#FF00010100FF0100#, 16#FF0001010000FFFF#, 16#FF0001010000FF01#, 16#FF00010100000000#,
      16#FF000101000001FF#, 16#FF0001010001FF00#, 16#FF00010100010001#, 16#FF00010100010100#,
      16#FF00010101FF0000#, 16#FF0001010100FF00#, 16#FF00010101000001#, 16#FF00010101000101#,
      16#FF01FFFFFFFFFFFF#, 16#FF01FFFFFFFFFF01#, 16#FF01FFFFFFFF01FF#, 16#FF01FFFFFFFF0101#,
      16#FF01FFFFFF000000#, 16#FF01FFFFFF01FFFF#, 16#FF01FFFFFF01FF01#, 16#FF01FFFFFF010000#,
      16#FF01FFFFFF0101FF#, 16#FF01FFFFFF010101#, 16#FF01FFFF00FF0000#, 16#FF01FFFF0000FF00#,
      16#FF01FFFF00000100#, 16#FF01FFFF0001FF00#, 16#FF01FFFF00010000#, 16#FF01FFFF01FFFFFF#,
      16#FF01FFFF01FFFF01#, 16#FF01FFFF01FF01FF#, 16#FF01FFFF01FF0101#, 16#FF01FFFF01000000#,
      16#FF01FFFF0101FFFF#, 16#FF01FFFF0101FF01#, 16#FF01FFFF01010000#, 16#FF01FFFF010101FF#,
      16#FF01FFFF01010101#, 16#FF01FF00FFFF0000#, 16#FF01FF00FF00FF00#, 16#FF01FF00FF0000FF#,
      16#FF01FF00FF000100#, 16#FF01FF00FF010000#, 16#FF01FF0000FFFF01#, 16#FF01FF0000FF00FF#,
      16#FF01FF0000FF0100#, 16#FF01FF0000000000#, 16#FF01FF00000001FF#, 16#FF01FF0000000101#,
      16#FF01FF000001FF00#, 16#FF01FF00000100FF#, 16#FF01FF0000010000#, 16#FF01FF0000010001#,
      16#FF01FF0001FF0000#, 16#FF01FF000100FFFF#, 16#FF01FF0001000001#, 16#FF01FF0001000100#,
      16#FF01FF0001010000#, 16#FF01FF01FFFFFF00#, 16#FF01FF01FFFF01FF#, 16#FF01FF01FFFF0101#,
      16#FF01FF01FF00FF00#, 16#FF01FF01FF000000#, 16#FF01FF01FF01FFFF#, 16#FF01FF01FF01FF01#,
      16#FF01FF01FF0101FF#, 16#FF01FF01FF010101#, 16#FF01FF0100FF0000#, 16#FF01FF010000FF00#,
      16#FF01FF0100000001#, 16#FF01FF0100000100#, 16#FF01FF0100010000#, 16#FF01FF0101FFFF00#,
      16#FF01FF0101FF01FF#, 16#FF01FF0101FF0101#, 16#FF01FF010100FF00#, 16#FF01FF0101000000#,
      16#FF01FF010101FFFF#, 16#FF01FF010101FF01#, 16#FF01FF01010101FF#, 16#FF01FF0101010101#,
      16#FF0100FFFFFF0000#, 16#FF0100FFFF0000FF#, 16#FF0100FFFF000001#, 16#FF0100FFFF000100#,
      16#FF0100FFFF010000#, 16#FF0100FF00FF00FF#, 16#FF0100FF00FF0000#, 16#FF0100FF00FF0001#,
      16#FF0100FF00FF0100#, 16#FF0100FF0000FF01#, 16#FF0100FF00000000#, 16#FF0100FF000001FF#,
      16#FF0100FF00000101#, 16#FF0100FF00010001#, 16#FF0100FF01FF0000#, 16#FF0100FF0100FF00#,
      16#FF0100FF010000FF#, 16#FF0100FF01000100#, 16#FF0100FF0101FF00#, 16#FF0100FF01010000#,
      16#FF010000FFFF0100#, 16#FF010000FF000000#, 16#FF010000FF01FF00#, 16#FF010000FF010100#,
      16#FF01000000FFFFFF#, 16#FF01000000FF0000#, 16#FF01000000FF01FF#, 16#FF0100000000FF00#,
      16#FF010000000000FF#, 16#FF01000000000000#, 16#FF01000000000100#, 16#FF0100000001FF01#,
      16#FF01000000010000#, 16#FF010000000101FF#, 16#FF01000001FF0100#, 16#FF0100000100FFFF#,
      16#FF010000010000FF#, 16#FF01000001000000#, 16#FF010000010001FF#, 16#FF01000001000101#,
      16#FF0100000101FF00#, 16#FF010000010100FF#, 16#FF01000001010001#, 16#FF01000001010100#,
      16#FF010001FFFF0000#, 16#FF010001FF00FFFF#, 16#FF010001FF00FF01#, 16#FF010001FF000100#,
      16#FF010001FF010000#, 16#FF01000100FFFF00#, 16#FF01000100FF0100#, 16#FF01000100000000#,
      16#FF0100010001FFFF#, 16#FF0100010001FF00#, 16#FF01000100010100#, 16#FF01000101FF00FF#,
      16#FF01000101FF0001#, 16#FF0100010100FFFF#, 16#FF01000101000101#, 16#FF0101FFFFFFFFFF#,
      16#FF0101FFFFFFFF01#, 16#FF0101FFFFFF01FF#, 16#FF0101FFFFFF0101#, 16#FF0101FFFF000000#,
      16#FF0101FFFF01FFFF#, 16#FF0101FFFF01FF01#, 16#FF0101FFFF0101FF#, 16#FF0101FFFF010101#,
      16#FF0101FF00FF0000#, 16#FF0101FF0000FF00#, 16#FF0101FF000000FF#, 16#FF0101FF00010000#,
      16#FF0101FF01FFFFFF#, 16#FF0101FF01FFFF01#, 16#FF0101FF01FF01FF#, 16#FF0101FF01FF0101#,
      16#FF0101FF0101FFFF#, 16#FF0101FF0101FF01#, 16#FF0101FF010101FF#, 16#FF0101FF01010101#,
      16#FF010100FFFF0100#, 16#FF010100FF00FF00#, 16#FF010100FF0000FF#, 16#FF010100FF000100#,
      16#FF010100FF010000#, 16#FF01010000FF0001#, 16#FF01010000FF0100#, 16#FF0101000000FF01#,
      16#FF01010000000000#, 16#FF0101000001FF00#, 16#FF010100000100FF#, 16#FF01010000010001#,
      16#FF01010000010100#, 16#FF01010001FF0000#, 16#FF0101000100FFFF#, 16#FF01010001000001#,
      16#FF01010001000100#, 16#FF010100010100FF#, 16#FF01010001010000#, 16#FF010101FFFFFFFF#,
      16#FF010101FFFFFF01#, 16#FF010101FFFF01FF#, 16#FF010101FFFF0101#, 16#FF010101FF01FFFF#,
      16#FF010101FF01FF01#, 16#FF010101FF0101FF#, 16#FF010101FF010101#, 16#FF01010100FF0000#,
      16#FF0101010000FF00#, 16#FF01010100000001#, 16#FF01010100000100#, 16#FF01010100010000#,
      16#FF01010101FFFFFF#, 16#FF01010101FFFF01#, 16#FF01010101FF01FF#, 16#FF01010101FF0101#,
      16#FF01010101000000#, 16#FF0101010101FFFF#, 16#FF0101010101FF01#, 16#FF010101010101FF#,
      16#FF01010101010101#, 16#00FFFFFFFFFF0000#, 16#00FFFFFFFF00FF00#, 16#00FFFFFFFF000001#,
      16#00FFFFFFFF010000#, 16#00FFFFFF00FF0100#, 16#00FFFFFF0000FF01#, 16#00FFFFFF00000000#,
      16#00FFFFFF000001FF#, 16#00FFFFFF00000101#, 16#00FFFFFF0001FF00#, 16#00FFFFFF000100FF#,
      16#00FFFFFF00010001#, 16#00FFFFFF010000FF#, 16#00FFFFFF01000100#, 16#00FFFFFF0101FF00#,
      16#00FFFFFF01010001#, 16#00FFFF00FFFFFFFF#, 16#00FFFF00FFFFFF00#, 16#00FFFF00FFFF00FF#,
      16#00FFFF00FFFF0001#, 16#00FFFF00FFFF0100#, 16#00FFFF00FF00FF01#, 16#00FFFF00FF000000#,
      16#00FFFF00FF000001#, 16#00FFFF00FF0001FF#, 16#00FFFF00FF000101#, 16#00FFFF00FF01FF00#,
      16#00FFFF00FF010001#, 16#00FFFF00FF010100#, 16#00FFFF0000FF0000#, 16#00FFFF0000FF01FF#,
      16#00FFFF0000FF0101#, 16#00FFFF000000FF00#, 16#00FFFF00000000FF#, 16#00FFFF0000000000#,
      16#00FFFF0000000001#, 16#00FFFF0000000100#, 16#00FFFF0000000101#, 16#00FFFF0000010000#,
      16#00FFFF00000101FF#, 16#00FFFF0000010101#, 16#00FFFF0001FFFF00#, 16#00FFFF0001FF00FF#,
      16#00FFFF0001FF0001#, 16#00FFFF000100FFFF#, 16#00FFFF000100FF01#, 16#00FFFF0001000000#,
      16#00FFFF000101FFFF#, 16#00FFFF000101FF00#, 16#00FFFF000101FF01#, 16#00FFFF01FFFF0000#,
      16#00FFFF01FF00FF00#, 16#00FFFF01FF0000FF#, 16#00FFFF01FF000001#, 16#00FFFF01FF010000#,
      16#00FFFF0100FFFF00#, 16#00FFFF010000FF01#, 16#00FFFF0100000000#, 16#00FFFF0100000101#,
      16#00FFFF01000100FF#, 16#00FFFF0100010100#, 16#00FFFF0101FF0100#, 16#00FFFF01010000FF#,
      16#00FFFF0101010000#, 16#00FF00FFFFFFFF00#, 16#00FF00FFFF000000#, 16#00FF00FFFF000100#,
      16#00FF00FFFF010100#, 16#00FF00FF00FF0000#, 16#00FF00FF00FF01FF#, 16#00FF00FF00FF0101#,
      16#00FF00FF0000FF00#, 16#00FF00FF000000FF#, 16#00FF00FF00000000#, 16#00FF00FF00000001#,
      16#00FF00FF0001FF00#, 16#00FF00FF0001FF01#, 16#00FF00FF00010000#, 16#00FF00FF000101FF#,
      16#00FF00FF00010101#, 16#00FF00FF01FFFF00#, 16#00FF00FF01FF0001#, 16#00FF00FF01FF0100#,
      16#00FF00FF0100FFFF#, 16#00FF00FF0100FF01#, 16#00FF00FF01000000#, 16#00FF00FF0101FFFF#,
      16#00FF00FF0101FF00#, 16#00FF00FF01010100#, 16#00FF0000FFFFFF00#, 16#00FF0000FFFFFF01#,
      16#00FF0000FFFF0000#, 16#00FF0000FFFF0101#, 16#00FF0000FF00FF00#, 16#00FF0000FF0000FF#,
      16#00FF0000FF000000#, 16#00FF0000FF000001#, 16#00FF0000FF000100#, 16#00FF0000FF01FFFF#,
      16#00FF0000FF010000#, 16#00FF0000FF010101#, 16#00FF000000FFFF00#, 16#00FF000000FF00FF#,
      16#00FF000000FF0000#, 16#00FF000000FF0001#, 16#00FF000000FF0100#, 16#00FF00000000FFFF#,
      16#00FF00000000FF00#, 16#00FF0000000000FF#, 16#00FF000000000000#, 16#00FF000000000001#,
      16#00FF0000000001FF#, 16#00FF000000000100#, 16#00FF00000001FF00#, 16#00FF0000000100FF#,
      16#00FF000000010000#, 16#00FF000000010001#, 16#00FF000000010100#, 16#00FF000001FFFF01#,
      16#00FF000001FF00FF#, 16#00FF000001FF0000#, 16#00FF000001FF01FF#, 16#00FF00000100FF00#,
      16#00FF0000010000FF#, 16#00FF000001000000#, 16#00FF000001000001#, 16#00FF000001000100#,
      16#00FF000001000101#, 16#00FF000001010000#, 16#00FF0000010101FF#, 16#00FF000001010101#,
      16#00FF0001FFFFFF00#, 16#00FF0001FFFF0000#, 16#00FF0001FFFF0100#, 16#00FF0001FF0000FF#,
      16#00FF0001FF000000#, 16#00FF0001FF0001FF#, 16#00FF0001FF000101#, 16#00FF0001FF01FF00#,
      16#00FF0001FF0100FF#, 16#00FF0001FF010100#, 16#00FF000100FFFFFF#, 16#00FF000100FFFF01#,
      16#00FF000100FF0000#, 16#00FF000100FF01FF#, 16#00FF00010000FFFF#, 16#00FF00010000FF00#,
      16#00FF00010000FF01#, 16#00FF000100000000#, 16#00FF000100000001#, 16#00FF000100000100#,
      16#00FF00010001FF01#, 16#00FF000100010000#, 16#00FF0001000101FF#, 16#00FF000101FFFF00#,
      16#00FF000101FF0000#, 16#00FF000101FF0101#, 16#00FF0001010000FF#, 16#00FF000101000000#,
      16#00FF00010101FF00#, 16#00FF0001010100FF#, 16#00FF000101010001#, 16#00FF01FFFFFF0000#,
      16#00FF01FFFF00FF00#, 16#00FF01FFFF000000#, 16#00FF01FFFF000101#, 16#00FF01FFFF010000#,
      16#00FF01FF00FFFF01#, 16#00FF01FF00FF0100#, 16#00FF01FF0000FFFF#, 16#00FF01FF00000000#,
      16#00FF01FF000001FF#, 16#00FF01FF0001FF00#, 16#00FF01FF000100FF#, 16#00FF01FF00010001#,
      16#00FF01FF00010100#, 16#00FF01FF01FF0000#, 16#00FF01FF0100FF00#, 16#00FF01FF010000FF#,
      16#00FF01FF01000001#, 16#00FF01FF01000100#, 16#00FF01FF01010000#, 16#00FF0100FFFFFF00#,
      16#00FF0100FFFF0000#, 16#00FF0100FFFF0001#, 16#00FF0100FFFF0101#, 16#00FF0100FF00FFFF#,
      16#00FF0100FF0000FF#, 16#00FF0100FF000000#, 16#00FF0100FF0001FF#, 16#00FF0100FF01FF00#,
      16#00FF0100FF0100FF#, 16#00FF0100FF010001#, 16#00FF010000FFFFFF#, 16#00FF010000FF0000#,
      16#00FF010000FF0101#, 16#00FF01000000FF00#, 16#00FF01000000FF01#, 16#00FF0100000000FF#,
      16#00FF010000000000#, 16#00FF010000000001#, 16#00FF010000000100#, 16#00FF01000001FFFF#,
      16#00FF01000001FF01#, 16#00FF010000010000#, 16#00FF010000010001#, 16#00FF010000010101#,
      16#00FF010001FF0001#, 16#00FF010001FF0100#, 16#00FF01000100FF01#, 16#00FF010001000000#,
      16#00FF010001000001#, 16#00FF0100010001FF#, 16#00FF01000101FF00#, 16#00FF0100010100FF#,
      16#00FF010001010001#, 16#00FF010001010100#, 16#00FF0101FF000001#, 16#00FF010100FF00FF#,
      16#00FF010100FF0001#, 16#00FF010100FF0100#, 16#00FF010100000000#, 16#00FF0101000001FF#,
      16#00FF010100000101#, 16#00FF0101000100FF#, 16#00FF010100010100#, 16#00FF0101010000FF#,
      16#00FF010101010000#, 16#0000FFFFFFFFFF00#, 16#0000FFFFFFFF00FF#, 16#0000FFFFFFFF0000#,
      16#0000FFFFFFFF0001#, 16#0000FFFFFFFF0100#, 16#0000FFFFFF00FF01#, 16#0000FFFFFF000000#,
      16#0000FFFFFF000101#, 16#0000FFFFFF01FF00#, 16#0000FFFFFF0100FF#, 16#0000FFFFFF010100#,
      16#0000FFFF00FFFFFF#, 16#0000FFFF00FF0000#, 16#0000FFFF00FF01FF#, 16#0000FFFF0000FF00#,
      16#0000FFFF000000FF#, 16#0000FFFF00000000#, 16#0000FFFF00000001#, 16#0000FFFF00000100#,
      16#0000FFFF00010000#, 16#0000FFFF000101FF#, 16#0000FFFF01FF0001#, 16#0000FFFF01FF0100#,
      16#0000FFFF01000000#, 16#0000FFFF010001FF#, 16#0000FFFF0101FFFF#, 16#0000FFFF0101FF00#,
      16#0000FFFF01010001#, 16#0000FFFF01010100#, 16#0000FF00FFFF0000#, 16#0000FF00FFFF01FF#,
      16#0000FF00FFFF0100#, 16#0000FF00FFFF0101#, 16#0000FF00FF00FF00#, 16#0000FF00FF0000FF#,
      16#0000FF00FF000000#, 16#0000FF00FF000001#, 16#0000FF00FF0001FF#, 16#0000FF00FF000100#,
      16#0000FF00FF01FFFF#, 16#0000FF00FF010000#, 16#0000FF00FF010001#, 16#0000FF00FF0101FF#,
      16#0000FF00FF010101#, 16#0000FF0000FFFF00#, 16#0000FF0000FF00FF#, 16#0000FF0000FF0000#,
      16#0000FF0000FF0001#, 16#0000FF0000FF0100#, 16#0000FF000000FFFF#, 16#0000FF000000FF00#,
      16#0000FF000000FF01#, 16#0000FF00000000FF#, 16#0000FF0000000000#, 16#0000FF0000000001#,
      16#0000FF00000001FF#, 16#0000FF0000000100#, 16#0000FF0000000101#, 16#0000FF000001FF00#,
      16#0000FF00000100FF#, 16#0000FF0000010000#, 16#0000FF0000010001#, 16#0000FF0000010100#,
      16#0000FF0001FFFF01#, 16#0000FF0001FF0000#, 16#0000FF000100FF00#, 16#0000FF00010000FF#,
      16#0000FF0001000000#, 16#0000FF0001000001#, 16#0000FF0001000100#, 16#0000FF000101FFFF#,
      16#0000FF0001010000#, 16#0000FF0001010101#, 16#0000FF01FFFFFF00#, 16#0000FF01FFFF0001#,
      16#0000FF01FF00FF01#, 16#0000FF01FF000000#, 16#0000FF01FF000101#, 16#0000FF01FF01FF00#,
      16#0000FF01FF0100FF#, 16#0000FF0100FFFF01#, 16#0000FF0100FF0000#, 16#0000FF0100FF0101#,
      16#0000FF010000FF00#, 16#0000FF01000000FF#, 16#0000FF0100000000#, 16#0000FF0100000001#,
      16#0000FF0100000100#, 16#0000FF010001FF01#, 16#0000FF0100010000#, 16#0000FF0101FF0000#,
      16#0000FF010100FFFF#, 16#0000FF010100FF01#, 16#0000FF0101000000#, 16#0000FF0101000100#,
      16#0000FF0101000101#, 16#0000FF01010100FF#, 16#000000FFFFFF00FF#, 16#000000FFFFFF0000#,
      16#000000FFFF00FF00#, 16#000000FFFF0000FF#, 16#000000FFFF000000#, 16#000000FFFF000001#,
      16#000000FFFF0001FF#, 16#000000FFFF000100#, 16#000000FFFF01FF00#, 16#000000FFFF010000#,
      16#000000FFFF0101FF#, 16#000000FFFF010101#, 16#000000FF00FFFF00#, 16#000000FF00FF00FF#,
      16#000000FF00FF0000#, 16#000000FF00FF0001#, 16#000000FF00FF0100#, 16#000000FF00FF0101#,
      16#000000FF0000FFFF#, 16#000000FF0000FF00#, 16#000000FF000000FF#, 16#000000FF00000000#,
      16#000000FF00000001#, 16#000000FF000001FF#, 16#000000FF00000100#, 16#000000FF00000101#,
      16#000000FF0001FF00#, 16#000000FF0001FF01#, 16#000000FF000100FF#, 16#000000FF00010000#,
      16#000000FF00010001#, 16#000000FF00010100#, 16#000000FF01FFFFFF#, 16#000000FF01FF01FF#,
      16#000000FF01FF0101#, 16#000000FF0100FF00#, 16#000000FF010000FF#, 16#000000FF01000000#,
      16#000000FF01000001#, 16#000000FF01000100#, 16#000000FF0101FF00#, 16#000000FF010100FF#,
      16#000000FF01010000#, 16#000000FF01010101#, 16#00000000FFFFFF00#, 16#00000000FFFFFF01#,
      16#00000000FFFF00FF#, 16#00000000FFFF0000#, 16#00000000FFFF0001#, 16#00000000FFFF0100#,
      16#00000000FF00FFFF#, 16#00000000FF00FF00#, 16#00000000FF00FF01#, 16#00000000FF0000FF#,
      16#00000000FF000000#, 16#00000000FF000001#, 16#00000000FF000100#, 16#00000000FF000101#,
      16#00000000FF01FF00#, 16#00000000FF0100FF#, 16#00000000FF010000#, 16#00000000FF010001#,
      16#00000000FF010100#, 16#0000000000FFFFFF#, 16#0000000000FFFF00#, 16#0000000000FFFF01#,
      16#0000000000FF00FF#, 16#0000000000FF0000#, 16#0000000000FF0001#, 16#0000000000FF01FF#,
      16#0000000000FF0100#, 16#000000000000FFFF#, 16#000000000000FF00#, 16#000000000000FF01#,
      16#00000000000000FF#, 16#0000000000000000#, 16#0000000000000001#, 16#00000000000001FF#,
      16#0000000000000100#, 16#0000000000000101#, 16#000000000001FFFF#, 16#000000000001FF00#,
      16#00000000000100FF#, 16#0000000000010000#, 16#0000000000010001#, 16#00000000000101FF#,
      16#0000000000010100#, 16#0000000000010101#, 16#0000000001FFFF00#, 16#0000000001FF00FF#,
      16#0000000001FF0000#, 16#0000000001FF0100#, 16#0000000001FF0101#, 16#000000000100FFFF#,
      16#000000000100FF00#, 16#00000000010000FF#, 16#0000000001000000#, 16#0000000001000001#,
      16#00000000010001FF#, 16#0000000001000100#, 16#000000000101FF00#, 16#00000000010100FF#,
      16#0000000001010000#, 16#0000000001010001#, 16#0000000001010100#, 16#00000001FFFFFFFF#,
      16#00000001FFFFFF00#, 16#00000001FFFFFF01#, 16#00000001FFFF00FF#, 16#00000001FFFF0001#,
      16#00000001FFFF01FF#, 16#00000001FFFF0100#, 16#00000001FF00FF00#, 16#00000001FF0000FF#,
      16#00000001FF000000#, 16#00000001FF0001FF#, 16#00000001FF000100#, 16#00000001FF01FFFF#,
      16#00000001FF01FF00#, 16#00000001FF01FF01#, 16#00000001FF0100FF#, 16#00000001FF010000#,
      16#00000001FF010001#, 16#00000001FF0101FF#, 16#00000001FF010100#, 16#0000000100FFFF00#,
      16#0000000100FF0000#, 16#0000000100FF0001#, 16#0000000100FF01FF#, 16#0000000100FF0100#,
      16#0000000100FF0101#, 16#000000010000FFFF#, 16#000000010000FF00#, 16#000000010000FF01#,
      16#00000001000000FF#, 16#0000000100000000#, 16#0000000100000001#, 16#00000001000001FF#,
      16#0000000100000100#, 16#0000000100000101#, 16#000000010001FF00#, 16#00000001000100FF#,
      16#0000000100010000#, 16#0000000100010100#, 16#0000000101FFFF01#, 16#0000000101FF0000#,
      16#0000000101FF0001#, 16#0000000101FF01FF#, 16#0000000101FF0100#, 16#0000000101FF0101#,
      16#000000010100FF00#, 16#0000000101000000#, 16#0000000101000101#, 16#000000010101FF01#,
      16#0000000101010000#, 16#0000000101010001#, 16#00000001010101FF#, 16#0000000101010100#,
      16#000001FFFFFF00FF#, 16#000001FFFFFF0000#, 16#000001FFFFFF0001#, 16#000001FFFFFF0100#,
      16#000001FFFF00FFFF#, 16#000001FFFF000000#, 16#000001FFFF0001FF#, 16#000001FFFF01FF00#,
      16#000001FFFF010101#, 16#000001FF00FF0000#, 16#000001FF00FF01FF#, 16#000001FF00FF0101#,
      16#000001FF0000FF00#, 16#000001FF000000FF#, 16#000001FF00000000#, 16#000001FF00000001#,
      16#000001FF000001FF#, 16#000001FF00000100#, 16#000001FF0001FFFF#, 16#000001FF0001FF01#,
      16#000001FF000100FF#, 16#000001FF00010000#, 16#000001FF01FFFF01#, 16#000001FF01FF0100#,
      16#000001FF0100FFFF#, 16#000001FF0100FF01#, 16#000001FF01000000#, 16#000001FF010001FF#,
      16#000001FF0101FF00#, 16#000001FF01010100#, 16#00000100FFFFFF00#, 16#00000100FFFFFF01#,
      16#00000100FFFF0000#, 16#00000100FFFF0101#, 16#00000100FF00FF00#, 16#00000100FF0000FF#,
      16#00000100FF000000#, 16#00000100FF000001#, 16#00000100FF000100#, 16#00000100FF010000#,
      16#0000010000FFFF00#, 16#0000010000FF00FF#, 16#0000010000FF0000#, 16#0000010000FF0001#,
      16#0000010000FF0100#, 16#000001000000FFFF#, 16#000001000000FF00#, 16#000001000000FF01#,
      16#00000100000000FF#, 16#0000010000000000#, 16#0000010000000001#, 16#00000100000001FF#,
      16#0000010000000100#, 16#0000010000000101#, 16#000001000001FF00#, 16#00000100000100FF#,
      16#0000010000010000#, 16#0000010000010001#, 16#0000010000010100#, 16#0000010001FFFF00#,
      16#0000010001FF0000#, 16#0000010001FF0100#, 16#000001000100FF00#, 16#00000100010000FF#,
      16#0000010001000000#, 16#0000010001000001#, 16#00000100010001FF#, 16#0000010001000100#,
      16#0000010001010000#, 16#00000101FFFF00FF#, 16#00000101FFFF01FF#, 16#00000101FF000000#,
      16#00000101FF000101#, 16#00000101FF01FFFF#, 16#00000101FF010000#, 16#00000101FF010001#,
      16#00000101FF010100#, 16#0000010100FF0000#, 16#0000010100FF01FF#, 16#0000010100FF0100#,
      16#000001010000FF00#, 16#0000010100000000#, 16#0000010100000001#, 16#00000101000001FF#,
      16#0000010100000100#, 16#000001010001FF01#, 16#0000010100010000#, 16#00000101000101FF#,
      16#0000010100010101#, 16#0000010101FFFF00#, 16#0000010101FF0101#, 16#000001010100FF01#,
      16#0000010101000000#, 16#0000010101000001#, 16#00000101010001FF#, 16#0000010101000101#,
      16#000001010101FF00#, 16#0001FFFFFFFF0000#, 16#0001FFFFFF0000FF#, 16#0001FFFFFF000001#,
      16#0001FFFFFF000100#, 16#0001FFFFFF010000#, 16#0001FFFF00FF00FF#, 16#0001FFFF0000FFFF#,
      16#0001FFFF00000000#, 16#0001FFFF00000001#, 16#0001FFFF000001FF#, 16#0001FFFF00000101#,
      16#0001FFFF0001FF00#, 16#0001FFFF000100FF#, 16#0001FFFF00010001#, 16#0001FFFF00010100#,
      16#0001FFFF01FFFF00#, 16#0001FFFF01000001#, 16#0001FFFF01010000#, 16#0001FF00FFFFFF00#,
      16#0001FF00FFFF00FF#, 16#0001FF00FFFF0001#, 16#0001FF00FFFF0100#, 16#0001FF00FF00FF01#,
      16#0001FF00FF000000#, 16#0001FF00FF01FF00#, 16#0001FF00FF01FF01#, 16#0001FF00FF010001#,
      16#0001FF00FF010100#, 16#0001FF0000FF0000#, 16#0001FF0000FF0100#, 16#0001FF000000FF00#,
      16#0001FF0000000000#, 16#0001FF0000000001#, 16#0001FF0000000100#, 16#0001FF0000010000#,
      16#0001FF0000010001#, 16#0001FF0000010101#, 16#0001FF0001FF00FF#, 16#0001FF0001FF0101#,
      16#0001FF000100FF01#, 16#0001FF0001000000#, 16#0001FF000101FF00#, 16#0001FF0001010001#,
      16#0001FF0001010100#, 16#0001FF01FF00FF00#, 16#0001FF01FF000001#, 16#0001FF01FF000100#,
      16#0001FF0100FFFFFF#, 16#0001FF0100FFFF00#, 16#0001FF0100FF0001#, 16#0001FF0100000000#,
      16#0001FF0100000001#, 16#0001FF01000001FF#, 16#0001FF010001FFFF#, 16#0001FF0101FF0000#,
      16#0001FF010100FF00#, 16#0001FF0101000001#, 16#0001FF0101010000#, 16#000100FFFF00FF00#,
      16#000100FFFF00FF01#, 16#000100FFFF000000#, 16#000100FFFF000001#, 16#000100FFFF000101#,
      16#000100FFFF01FF00#, 16#000100FFFF010001#, 16#000100FFFF010100#, 16#000100FF00FFFFFF#,
      16#000100FF00FFFF01#, 16#000100FF00FF0000#, 16#000100FF00FF01FF#, 16#000100FF00FF0101#,
      16#000100FF0000FF00#, 16#000100FF000000FF#, 16#000100FF00000000#, 16#000100FF00000001#,
      16#000100FF00000100#, 16#000100FF00000101#, 16#000100FF0001FFFF#, 16#000100FF0001FF01#,
      16#000100FF00010000#, 16#000100FF01FF00FF#, 16#000100FF01FF0000#, 16#000100FF01FF0100#,
      16#000100FF0100FFFF#, 16#000100FF0100FF01#, 16#000100FF010000FF#, 16#000100FF01000000#,
      16#000100FF01000001#, 16#000100FF010001FF#, 16#000100FF01000101#, 16#000100FF0101FF00#,
      16#000100FF010100FF#, 16#000100FF01010100#, 16#00010000FFFF0000#, 16#00010000FFFF01FF#,
      16#00010000FFFF0101#, 16#00010000FF00FF00#, 16#00010000FF000000#, 16#00010000FF000001#,
      16#00010000FF000100#, 16#0001000000FF00FF#, 16#0001000000FF0000#, 16#0001000000FF0001#,
      16#0001000000FF0100#, 16#000100000000FFFF#, 16#000100000000FF00#, 16#00010000000000FF#,
      16#0001000000000000#, 16#0001000000000001#, 16#0001000000000100#, 16#000100000001FF00#,
      16#00010000000100FF#, 16#0001000000010000#, 16#0001000000010001#, 16#0001000000010100#,
      16#0001000001FF0001#, 16#0001000001FF0100#, 16#0001000001FF0101#, 16#000100000100FF00#,
      16#0001000001000000#, 16#0001000001000001#, 16#0001000001000100#, 16#0001000001000101#,
      16#000100000101FF01#, 16#0001000001010000#, 16#0001000001010001#, 16#00010000010101FF#,
      16#00010001FFFFFF01#, 16#00010001FFFF0100#, 16#00010001FF000000#, 16#00010001FF01FFFF#,
      16#00010001FF010001#, 16#00010001FF0101FF#, 16#00010001FF010100#, 16#0001000100FFFFFF#,
      16#0001000100FF0000#, 16#0001000100FF01FF#, 16#0001000100FF0101#, 16#000100010000FF00#,
      16#00010001000000FF#, 16#0001000100000000#, 16#0001000100000001#, 16#00010001000001FF#,
      16#0001000100000101#, 16#000100010001FFFF#, 16#0001000100010000#, 16#00010001000101FF#,
      16#0001000101FFFFFF#, 16#0001000101FFFF01#, 16#0001000101FF0000#, 16#0001000101FF0101#,
      16#00010001010000FF#, 16#0001000101000001#, 16#00010001010001FF#, 16#0001000101000100#,
      16#000100010101FFFF#, 16#00010001010100FF#, 16#0001000101010001#, 16#0001000101010101#,
      16#000101FFFF000001#, 16#000101FFFF000100#, 16#000101FFFF010000#, 16#000101FF00FFFF00#,
      16#000101FF0000FF01#, 16#000101FF00000000#, 16#000101FF00000101#, 16#000101FF0001FF00#,
      16#000101FF00010100#, 16#000101FF01FF0000#, 16#000101FF0100FF00#, 16#000101FF010001FF#,
      16#000101FF01010001#, 16#00010100FFFFFF00#, 16#00010100FFFF00FF#, 16#00010100FF00FFFF#,
      16#00010100FF000000#, 16#00010100FF01FF00#, 16#00010100FF0100FF#, 16#00010100FF010001#,
      16#00010100FF010100#, 16#0001010000FFFFFF#, 16#0001010000FFFF00#, 16#0001010000FF0000#,
      16#0001010000FF0001#, 16#0001010000FF01FF#, 16#000101000000FF00#, 16#00010100000000FF#,
      16#0001010000000000#, 16#0001010000000001#, 16#0001010000000100#, 16#000101000001FFFF#,
      16#0001010000010000#, 16#0001010000010101#, 16#0001010001FFFF01#, 16#0001010001FF00FF#,
      16#0001010001FF0101#, 16#0001010001000000#, 16#000101000101FF00#, 16#00010100010100FF#,
      16#0001010001010000#, 16#0001010001010100#, 16#00010101FF00FF00#, 16#00010101FF000001#,
      16#00010101FF0001FF#, 16#0001010100FFFF00#, 16#0001010100FF00FF#, 16#0001010100FF0100#,
      16#000101010000FFFF#, 16#0001010100000000#, 16#00010101000001FF#, 16#0001010100000101#,
      16#00010101000100FF#, 16#0001010100010000#, 16#0001010100010100#, 16#0001010101FF0001#,
      16#00010101010000FF#, 16#00010101010001FF#, 16#0001010101000101#, 16#0001010101010001#,
      16#01FFFFFFFFFFFFFF#, 16#01FFFFFFFFFFFF01#, 16#01FFFFFFFFFF01FF#, 16#01FFFFFFFFFF0101#,
      16#01FFFFFFFF01FFFF#, 16#01FFFFFFFF01FF01#, 16#01FFFFFFFF0101FF#, 16#01FFFFFFFF010101#,
      16#01FFFFFF00FF0000#, 16#01FFFFFF0000FFFF#, 16#01FFFFFF0000FF00#, 16#01FFFFFF000000FF#,
      16#01FFFFFF00000001#, 16#01FFFFFF00000100#, 16#01FFFFFF00010000#, 16#01FFFFFF01FFFFFF#,
      16#01FFFFFF01FFFF01#, 16#01FFFFFF01FF01FF#, 16#01FFFFFF01FF0101#, 16#01FFFFFF01000000#,
      16#01FFFFFF0101FFFF#, 16#01FFFFFF0101FF01#, 16#01FFFFFF010101FF#, 16#01FFFFFF01010101#,
      16#01FFFF00FFFF0000#, 16#01FFFF00FF00FF00#, 16#01FFFF00FF0000FF#, 16#01FFFF00FF000001#,
      16#01FFFF00FF000100#, 16#01FFFF00FF010000#, 16#01FFFF0000FFFF00#, 16#01FFFF0000FF00FF#,
      16#01FFFF0000FF0100#, 16#01FFFF000000FFFF#, 16#01FFFF000000FF01#, 16#01FFFF0000000000#,
      16#01FFFF0000000001#, 16#01FFFF00000001FF#, 16#01FFFF0000000100#, 16#01FFFF00000100FF#,
      16#01FFFF0000010001#, 16#01FFFF0000010100#, 16#01FFFF0001FF0000#, 16#01FFFF0001FF0100#,
      16#01FFFF00010000FF#, 16#01FFFF0001000001#, 16#01FFFF0001000100#, 16#01FFFF0001010000#,
      16#01FFFF01FFFFFFFF#, 16#01FFFF01FFFFFF01#, 16#01FFFF01FFFF01FF#, 16#01FFFF01FFFF0101#,
      16#01FFFF01FF000000#, 16#01FFFF01FF01FFFF#, 16#01FFFF01FF01FF01#, 16#01FFFF01FF0101FF#,
      16#01FFFF01FF010101#, 16#01FFFF010000FF00#, 16#01FFFF01000000FF#, 16#01FFFF0100000100#,
      16#01FFFF0100010000#, 16#01FFFF0101FFFFFF#, 16#01FFFF0101FFFF01#, 16#01FFFF0101FF01FF#,
      16#01FFFF0101FF0101#, 16#01FFFF0101000000#, 16#01FFFF010101FFFF#, 16#01FFFF010101FF01#,
      16#01FFFF01010101FF#, 16#01FFFF0101010101#, 16#01FF00FFFF0000FF#, 16#01FF00FFFF000100#,
      16#01FF00FF00FFFF00#, 16#01FF00FF00FF00FF#, 16#01FF00FF0000FF00#, 16#01FF00FF00000000#,
      16#01FF00FF00000101#, 16#01FF00FF0001FF00#, 16#01FF00FF000100FF#, 16#01FF00FF00010100#,
      16#01FF00FF010000FF#, 16#01FF00FF01000100#, 16#01FF0000FFFFFF00#, 16#01FF0000FFFF0100#,
      16#01FF0000FF00FF01#, 16#01FF0000FF000000#, 16#01FF0000FF000101#, 16#01FF0000FF010001#,
      16#01FF0000FF010100#, 16#01FF000000FFFFFF#, 16#01FF000000FFFF00#, 16#01FF000000FF0000#,
      16#01FF000000FF01FF#, 16#01FF00000000FF00#, 16#01FF0000000000FF#, 16#01FF000000000000#,
      16#01FF000000000001#, 16#01FF000000000100#, 16#01FF000000000101#, 16#01FF000000010000#,
      16#01FF000000010001#, 16#01FF0000000101FF#, 16#01FF000000010101#, 16#01FF000001FFFF00#,
      16#01FF000001FF00FF#, 16#01FF000001FF0001#, 16#01FF000001FF0100#, 16#01FF00000100FFFF#,
      16#01FF00000100FF01#, 16#01FF000001000000#, 16#01FF0000010001FF#, 16#01FF000001010001#,
      16#01FF0001FF00FF00#, 16#01FF0001FF000001#, 16#01FF0001FF000100#, 16#01FF0001FF010000#,
      16#01FF000100FFFF00#, 16#01FF000100FF00FF#, 16#01FF000100FF0100#, 16#01FF000100FF0101#,
      16#01FF00010000FFFF#, 16#01FF000100000000#, 16#01FF000100000100#, 16#01FF000100000101#,
      16#01FF00010001FF00#, 16#01FF000100010001#, 16#01FF000100010101#, 16#01FF000101FF0000#,
      16#01FF00010100FF00#, 16#01FF000101000101#, 16#01FF0001010100FF#, 16#01FF01FFFFFFFFFF#,
      16#01FF01FFFFFFFF01#, 16#01FF01FFFFFF01FF#, 16#01FF01FFFFFF0101#, 16#01FF01FFFF000000#,
      16#01FF01FFFF01FFFF#, 16#01FF01FFFF01FF01#, 16#01FF01FFFF0101FF#, 16#01FF01FFFF010101#,
      16#01FF01FF00FFFF00#, 16#01FF01FF00FF0000#, 16#01FF01FF0000FF00#, 16#01FF01FF000000FF#,
      16#01FF01FF00000100#, 16#01FF01FF00010000#, 16#01FF01FF00010100#, 16#01FF01FF01FFFFFF#,
      16#01FF01FF01FFFF01#, 16#01FF01FF01FF01FF#, 16#01FF01FF01FF0101#, 16#01FF01FF01000000#,
      16#01FF01FF0101FFFF#, 16#01FF01FF0101FF01#, 16#01FF01FF010101FF#, 16#01FF01FF01010101#,
      16#01FF0100FFFF0000#, 16#01FF0100FFFF0001#, 16#01FF0100FF00FF00#, 16#01FF0100FF0000FF#,
      16#01FF0100FF000001#, 16#01FF0100FF010000#, 16#01FF010000FFFF00#, 16#01FF010000FF00FF#,
      16#01FF010000FF0001#, 16#01FF010000FF0100#, 16#01FF01000000FFFF#, 16#01FF01000000FF01#,
      16#01FF010000000000#, 16#01FF010000000101#, 16#01FF01000001FF00#, 16#01FF0100000100FF#,
      16#01FF010001FF0000#, 16#01FF010001000001#, 16#01FF010001000100#, 16#01FF010001010000#,
      16#01FF0101FFFFFFFF#, 16#01FF0101FFFFFF01#, 16#01FF0101FFFF01FF#, 16#01FF0101FFFF0101#,
      16#01FF0101FF000000#, 16#01FF0101FF01FFFF#, 16#01FF0101FF01FF01#, 16#01FF0101FF0101FF#,
      16#01FF0101FF010101#, 16#01FF010100FF0000#, 16#01FF01010000FF00#, 16#01FF0101000000FF#,
      16#01FF010100000001#, 16#01FF010101FFFFFF#, 16#01FF010101FFFF01#, 16#01FF010101FF01FF#,
      16#01FF010101FF0101#, 16#01FF010101000000#, 16#01FF01010101FFFF#, 16#01FF01010101FF01#,
      16#01FF0101010101FF#, 16#01FF010101010101#, 16#0100FFFFFFFF0000#, 16#0100FFFFFF00FF00#,
      16#0100FFFFFF000001#, 16#0100FFFFFF0001FF#, 16#0100FFFFFF000100#, 16#0100FFFFFF010000#,
      16#0100FFFF00FFFF00#, 16#0100FFFF00FF0001#, 16#0100FFFF00FF0100#, 16#0100FFFF00000000#,
      16#0100FFFF000001FF#, 16#0100FFFF00000101#, 16#0100FFFF00010100#, 16#0100FFFF00010101#,
      16#0100FFFF01FF0000#, 16#0100FFFF0100FF00#, 16#0100FFFF010000FF#, 16#0100FFFF01000001#,
      16#0100FFFF01000100#, 16#0100FFFF01010000#, 16#0100FF00FFFFFF00#, 16#0100FF00FFFF00FF#,
      16#0100FF00FFFF0001#, 16#0100FF00FFFF0100#, 16#0100FF00FF00FFFF#, 16#0100FF00FF000000#,
      16#0100FF00FF0001FF#, 16#0100FF00FF000101#, 16#0100FF00FF01FF00#, 16#0100FF00FF0100FF#,
      16#0100FF00FF010001#, 16#0100FF00FF010100#, 16#0100FF0000FFFFFF#, 16#0100FF0000FF0000#,
      16#0100FF000000FFFF#, 16#0100FF000000FF00#, 16#0100FF00000000FF#, 16#0100FF0000000000#,
      16#0100FF0000000001#, 16#0100FF0000000100#, 16#0100FF000001FF01#, 16#0100FF0000010000#,
      16#0100FF0001FF00FF#, 16#0100FF0001FF0001#, 16#0100FF000100FF01#, 16#0100FF0001000000#,
      16#0100FF00010001FF#, 16#0100FF000101FF00#, 16#0100FF00010100FF#, 16#0100FF0001010001#,
      16#0100FF0001010100#, 16#0100FF01FFFF0000#, 16#0100FF01FF00FF00#, 16#0100FF01FF0000FF#,
      16#0100FF01FF000100#, 16#0100FF01FF010000#, 16#0100FF0100FF00FF#, 16#0100FF0100FF0001#,
      16#0100FF0100FF0100#, 16#0100FF010000FFFF#, 16#0100FF010000FF01#, 16#0100FF0100000000#,
      16#0100FF01000001FF#, 16#0100FF0100010001#, 16#0100FF0100010100#, 16#0100FF0101FF0000#,
      16#0100FF01010000FF#, 16#0100FF0101000001#, 16#0100FF0101010100#, 16#010000FFFFFFFF00#,
      16#010000FFFFFF00FF#, 16#010000FFFFFF0001#, 16#010000FFFF00FFFF#, 16#010000FFFF000000#,
      16#010000FFFF0001FF#, 16#010000FFFF010001#, 16#010000FF00FFFFFF#, 16#010000FF00FF0101#,
      16#010000FF0000FF00#, 16#010000FF000000FF#, 16#010000FF00000000#, 16#010000FF00000001#,
      16#010000FF000001FF#, 16#010000FF00000100#, 16#010000FF0001FFFF#, 16#010000FF0001FF00#,
      16#010000FF0001FF01#, 16#010000FF00010000#, 16#010000FF01FF00FF#, 16#010000FF01FF0001#,
      16#010000FF0100FF01#, 16#010000FF010000FF#, 16#010000FF01000000#, 16#010000FF010001FF#,
      16#010000FF0101FF00#, 16#010000FF01010100#, 16#01000000FFFFFFFF#, 16#01000000FFFF0000#,
      16#01000000FFFF01FF#, 16#01000000FFFF0101#, 16#01000000FF00FFFF#, 16#01000000FF00FF00#,
      16#01000000FF0000FF#, 16#01000000FF000000#, 16#01000000FF000001#, 16#01000000FF000100#,
      16#01000000FF01FF00#, 16#01000000FF010000#, 16#01000000FF010100#, 16#01000000FF010101#,
      16#0100000000FFFF00#, 16#0100000000FF00FF#, 16#0100000000FF0000#, 16#0100000000FF0001#,
      16#0100000000FF0100#, 16#010000000000FFFF#, 16#010000000000FF00#, 16#010000000000FF01#,
      16#01000000000000FF#, 16#0100000000000000#, 16#0100000000000001#, 16#01000000000001FF#,
      16#0100000000000100#, 16#0100000000000101#, 16#010000000001FF00#, 16#01000000000100FF#,
      16#0100000000010000#, 16#0100000000010001#, 16#0100000000010100#, 16#0100000001FFFF00#,
      16#0100000001FF0000#, 16#0100000001FF01FF#, 16#010000000100FF00#, 16#010000000100FF01#,
      16#01000000010000FF#, 16#0100000001000000#, 16#0100000001000001#, 16#0100000001000100#,
      16#0100000001000101#, 16#010000000101FFFF#, 16#010000000101FF01#, 16#0100000001010000#,
      16#01000000010101FF#, 16#0100000001010101#, 16#01000001FFFFFF00#, 16#01000001FFFF00FF#,
      16#01000001FF00FFFF#, 16#01000001FF000000#, 16#01000001FF000100#, 16#01000001FF01FFFF#,
      16#01000001FF010001#, 16#01000001FF010100#, 16#0100000100FF0000#, 16#0100000100FF01FF#,
      16#0100000100FF0100#, 16#010000010000FF00#, 16#010000010000FF01#, 16#0100000100000000#,
      16#0100000100000001#, 16#0100000100000100#, 16#0100000100010000#, 16#01000001000101FF#,
      16#0100000101FFFF01#, 16#0100000101FF00FF#, 16#0100000101FF0100#, 16#0100000101FF0101#,
      16#010000010100FF01#, 16#01000001010000FF#, 16#0100000101000000#, 16#01000001010100FF#,
      16#0100000101010001#, 16#0100000101010100#, 16#010001FFFFFF0000#, 16#010001FFFF000001#,
      16#010001FFFF000100#, 16#010001FFFF010000#, 16#010001FF00FFFF00#, 16#010001FF00FF0001#,
      16#010001FF0000FFFF#, 16#010001FF0000FF01#, 16#010001FF00000000#, 16#010001FF00000001#,
      16#010001FF00000101#, 16#010001FF000100FF#, 16#010001FF00010000#, 16#010001FF01FF0000#,
      16#010001FF0100FF00#, 16#010001FF01000001#, 16#010001FF01000100#, 16#010001FF01010000#,
      16#01000100FFFF00FF#, 16#01000100FFFF0001#, 16#01000100FFFF0100#, 16#01000100FF00FFFF#,
      16#01000100FF00FF01#, 16#01000100FF000000#, 16#01000100FF0001FF#, 16#01000100FF000101#,
      16#01000100FF01FFFF#, 16#01000100FF01FF00#, 16#01000100FF0100FF#, 16#01000100FF010001#,
      16#0100010000FFFFFF#, 16#0100010000FFFF01#, 16#0100010000FF0000#, 16#0100010000FF01FF#,
      16#0100010000FF0101#, 16#010001000000FF00#, 16#01000100000000FF#, 16#0100010000000000#,
      16#0100010000000001#, 16#0100010000000100#, 16#010001000001FF01#, 16#0100010000010000#,
      16#0100010000010001#, 16#0100010000010101#, 16#0100010001FFFF00#, 16#0100010001FF00FF#,
      16#010001000100FFFF#, 16#010001000100FF01#, 16#0100010001000000#, 16#0100010001000101#,
      16#010001000101FF00#, 16#0100010001010001#, 16#01000101FFFF0000#, 16#01000101FF000000#,
      16#01000101FF010000#, 16#0100010100FF00FF#, 16#0100010100FF0001#, 16#0100010100FF0100#,
      16#010001010000FFFF#, 16#0100010100000000#, 16#01000101000001FF#, 16#010001010001FF00#,
      16#0100010101FF0000#, 16#010001010100FF00#, 16#01000101010000FF#, 16#0100010101000000#,
      16#0100010101000001#, 16#0101FFFFFFFFFFFF#, 16#0101FFFFFFFFFF01#, 16#0101FFFFFFFF01FF#,
      16#0101FFFFFFFF0101#, 16#0101FFFFFF000000#, 16#0101FFFFFF01FFFF#, 16#0101FFFFFF01FF01#,
      16#0101FFFFFF0101FF#, 16#0101FFFFFF010101#, 16#0101FFFF00FF0000#, 16#0101FFFF0000FF00#,
      16#0101FFFF000000FF#, 16#0101FFFF00000001#, 16#0101FFFF00000100#, 16#0101FFFF01FFFFFF#,
      16#0101FFFF01FFFF01#, 16#0101FFFF01FF01FF#, 16#0101FFFF01FF0101#, 16#0101FFFF01000000#,
      16#0101FFFF0101FFFF#, 16#0101FFFF0101FF01#, 16#0101FFFF010101FF#, 16#0101FFFF01010101#,
      16#0101FF00FFFF0000#, 16#0101FF00FFFF0100#, 16#0101FF00FF00FF00#, 16#0101FF00FF0000FF#,
      16#0101FF00FF000001#, 16#0101FF00FF000100#, 16#0101FF00FF000101#, 16#0101FF0000FF0001#,
      16#0101FF0000FF0100#, 16#0101FF000000FF00#, 16#0101FF0000000000#, 16#0101FF00000001FF#,
      16#0101FF0000000101#, 16#0101FF000001FF00#, 16#0101FF00000100FF#, 16#0101FF0001FF0000#,
      16#0101FF000100FFFF#, 16#0101FF000100FF01#, 16#0101FF0001000001#, 16#0101FF0001000100#,
      16#0101FF01FFFFFF01#, 16#0101FF01FFFF01FF#, 16#0101FF01FFFF0101#, 16#0101FF01FF00FFFF#,
      16#0101FF01FF000100#, 16#0101FF01FF01FF01#, 16#0101FF01FF0101FF#, 16#0101FF01FF010101#,
      16#0101FF0100FF0000#, 16#0101FF010000FF00#, 16#0101FF0100000001#, 16#0101FF0100000100#,
      16#0101FF0100010000#, 16#0101FF0101FFFFFF#, 16#0101FF0101FFFF01#, 16#0101FF0101FF01FF#,
      16#0101FF0101FF0101#, 16#0101FF0101000000#, 16#0101FF010101FFFF#, 16#0101FF010101FF01#,
      16#0101FF01010101FF#, 16#0101FF0101010101#, 16#010100FFFF000100#, 16#010100FFFF010000#,
      16#010100FF00FFFF00#, 16#010100FF00FF00FF#, 16#010100FF0000FFFF#, 16#010100FF000000FF#,
      16#010100FF00000000#, 16#010100FF000001FF#, 16#010100FF00000101#, 16#010100FF0001FF00#,
      16#010100FF00010000#, 16#010100FF00010001#, 16#010100FF000101FF#, 16#010100FF00010100#,
      16#010100FF01FF0000#, 16#01010000FFFF0001#, 16#01010000FFFF0100#, 16#01010000FF00FFFF#,
      16#01010000FF00FF01#, 16#01010000FF000000#, 16#01010000FF0001FF#, 16#01010000FF010001#,
      16#01010000FF010100#, 16#0101000000FFFF01#, 16#0101000000FF0000#, 16#010100000000FF00#,
      16#01010000000000FF#, 16#0101000000000000#, 16#0101000000000001#, 16#0101000000000100#,
      16#0101000000010000#, 16#0101000000010101#, 16#0101000001FFFF00#, 16#0101000001FF00FF#,
      16#0101000001FF0000#, 16#0101000001FF0001#, 16#0101000001FF0100#, 16#010100000100FF01#,
      16#0101000001000000#, 16#01010000010001FF#, 16#01010001FFFF0000#, 16#01010001FF00FF00#,
      16#01010001FF000001#, 16#01010001FF000101#, 16#01010001FF01FF00#, 16#01010001FF010000#,
      16#0101000100FF00FF#, 16#0101000100FF0001#, 16#0101000100FF0101#, 16#010100010000FF01#,
      16#0101000100000000#, 16#0101000100000001#, 16#01010001000001FF#, 16#010100010001FFFF#,
      16#010100010001FF01#, 16#0101000101FF0001#, 16#010100010100FFFF#, 16#0101000101000000#,
      16#0101000101000001#, 16#0101000101000100#, 16#010100010101FF00#, 16#01010001010100FF#,
      16#0101000101010001#, 16#010101FFFFFFFFFF#, 16#010101FFFFFFFF01#, 16#010101FFFFFF01FF#,
      16#010101FFFFFF0101#, 16#010101FFFF01FFFF#, 16#010101FFFF01FF01#, 16#010101FFFF0101FF#,
      16#010101FFFF010101#, 16#010101FF0000FF00#, 16#010101FF000000FF#, 16#010101FF00000001#,
      16#010101FF00000100#, 16#010101FF01FFFFFF#, 16#010101FF01FFFF01#, 16#010101FF01FF01FF#,
      16#010101FF01FF0101#, 16#010101FF01000000#, 16#010101FF0101FFFF#, 16#010101FF0101FF01#,
      16#010101FF010101FF#, 16#010101FF01010101#, 16#01010100FFFF0000#, 16#01010100FF0000FF#,
      16#01010100FF000100#, 16#01010100FF01FF00#, 16#01010100FF010000#, 16#0101010000FFFF00#,
      16#010101000000FFFF#, 16#0101010000000000#, 16#0101010000000101#, 16#010101000001FF00#,
      16#0101010000010001#, 16#0101010000010100#, 16#010101000100FFFF#, 16#0101010001000001#,
      16#01010101FFFFFFFF#, 16#01010101FFFFFF01#, 16#01010101FFFF01FF#, 16#01010101FFFF0101#,
      16#01010101FF01FFFF#, 16#01010101FF01FF01#, 16#01010101FF0101FF#, 16#01010101FF010101#,
      16#010101010000FF00#, 16#01010101000000FF#, 16#0101010100000001#, 16#0101010101FFFFFF#,
      16#0101010101FFFF01#, 16#0101010101FF01FF#, 16#0101010101FF0101#, 16#0101010101000000#,
      16#010101010101FFFF#, 16#010101010101FF01#, 16#01010101010101FF#, 16#0101010101010101#
     ];

   --  A half-precision number from its sixteen bits, as Decode_Half reads one
   --  out of the image: IQ1_M assembles its scale's bits from four words
   --  rather than keeping them together.
   function Half_Of (Raw : Natural) return Long_Float is
      Sign     : constant Long_Float := (if Raw >= 16#8000# then -1.0 else 1.0);
      Exponent : constant Integer := (Raw / 1024) mod 32;
      Mantissa : constant Integer := Raw mod 1024;
   begin
      if Exponent = 0 then
         return Sign * Long_Float (Mantissa) * (2.0 ** (-24));
      elsif Exponent = 31 then
         return 0.0;
      else
         return Sign * (1.0 + Long_Float (Mantissa) / 1024.0)
           * (2.0 ** (Exponent - 15));
      end if;
   end Half_Of;

   --  Byte J of a grid entry, lowest first.
   function Grid_Byte (Entry_Value : Interfaces.Unsigned_64; J : Natural)
     return Natural
   is (Natural ((Entry_Value / (2 ** (8 * J))) mod 256));

   --  One element of an IQ2_XS super-block: seventy-four bytes, the scale,
   --  thirty-two sixteen-bit words -- four a sub-block of thirty-two, one a
   --  lane of eight, its low nine bits a grid index and its top seven a sign
   --  index -- and eight bytes of two four-bit scales, the low one for the
   --  sub-block's first two lanes. A scale s gives a step of d (s + 1/2) / 4.
   function Decode_IQ2_XS
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      At_Block : constant Interfaces.Unsigned_64 :=
        Base + Interfaces.Unsigned_64 (Index / 256) * 74;
      Within   : constant Natural := Index mod 256;
      Sub      : constant Natural := Within / 32;
      L        : constant Natural := (Within mod 32) / 8;
      J        : constant Natural := Within mod 8;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      Word  : constant Natural :=
        Byte_At (At_Block + 2 + Interfaces.Unsigned_64 (2 * (4 * Sub + L)))
        + 256
          * Byte_At (At_Block + 3 + Interfaces.Unsigned_64 (2 * (4 * Sub + L)));
      Scales : constant Natural :=
        Byte_At (At_Block + 66 + Interfaces.Unsigned_64 (Sub));
      Scale  : constant Natural :=
        (if L < 2 then Scales mod 16 else Scales / 16);
      Step   : constant Long_Float :=
        Decode_Half (Image, At_Block) * (0.5 + Long_Float (Scale)) * 0.25;
      Signs  : constant Natural :=
        Natural (KSigns_IQ2XS_Ref (Word / 512));
   begin
      return Step * Long_Float (Grid_Byte (IQ2XS_Grid_Ref (Word mod 512), J))
        * (if (Signs / 2 ** J) mod 2 = 1 then -1.0 else 1.0);
   end Decode_IQ2_XS;

   --  One element of an IQ2_S super-block: eighty-two bytes, the scale, then
   --  thirty-two bytes of grid index -- one a lane -- and thirty-two of whole
   --  sign bytes, one a lane, then eight bytes each holding a sub-block's four
   --  two-bit index tops, the first lane lowest, then the eight scale bytes
   --  as IQ2_XS keeps them. The grid has 1024 entries.
   function Decode_IQ2_S
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      At_Block : constant Interfaces.Unsigned_64 :=
        Base + Interfaces.Unsigned_64 (Index / 256) * 82;
      Within   : constant Natural := Index mod 256;
      Sub      : constant Natural := Within / 32;
      L        : constant Natural := (Within mod 32) / 8;
      J        : constant Natural := Within mod 8;
      Lane     : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64 (4 * Sub + L);

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      Tops   : constant Natural :=
        Byte_At (At_Block + 66 + Interfaces.Unsigned_64 (Sub));
      Grid_Index : constant Natural :=
        Byte_At (At_Block + 2 + Lane) + 256 * ((Tops / 4 ** L) mod 4);
      Signs  : constant Natural := Byte_At (At_Block + 34 + Lane);
      Scales : constant Natural :=
        Byte_At (At_Block + 74 + Interfaces.Unsigned_64 (Sub));
      Scale  : constant Natural :=
        (if L < 2 then Scales mod 16 else Scales / 16);
      Step   : constant Long_Float :=
        Decode_Half (Image, At_Block) * (0.5 + Long_Float (Scale)) * 0.25;
   begin
      return Step * Long_Float (Grid_Byte (IQ2S_Grid_Ref (Grid_Index), J))
        * (if (Signs / 2 ** J) mod 2 = 1 then -1.0 else 1.0);
   end Decode_IQ2_S;

   --  One element of an IQ3_XXS super-block: ninety-eight bytes, the scale,
   --  sixty-four bytes of grid index -- two a lane, each naming four
   --  magnitudes -- then eight thirty-two-bit words, one a sub-block, whose
   --  four seven-bit fields are a lane's sign index and whose top four bits
   --  are its scale, giving a step of d (s + 1/2) / 2.
   function Decode_IQ3_XXS
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      At_Block : constant Interfaces.Unsigned_64 :=
        Base + Interfaces.Unsigned_64 (Index / 256) * 98;
      Within   : constant Natural := Index mod 256;
      Sub      : constant Natural := Within / 32;
      L        : constant Natural := (Within mod 32) / 8;
      J        : constant Natural := Within mod 8;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      Word_At : constant Interfaces.Unsigned_64 :=
        At_Block + 66 + Interfaces.Unsigned_64 (4 * Sub);
      Word    : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64 (Byte_At (Word_At))
        + 256 * Interfaces.Unsigned_64 (Byte_At (Word_At + 1))
        + 65536 * Interfaces.Unsigned_64 (Byte_At (Word_At + 2))
        + 16777216 * Interfaces.Unsigned_64 (Byte_At (Word_At + 3));
      Step    : constant Long_Float :=
        Decode_Half (Image, At_Block)
        * (0.5 + Long_Float (Word / 2 ** 28)) * 0.5;
      Signs   : constant Natural :=
        Natural (KSigns_IQ2XS_Ref (Natural ((Word / 2 ** (7 * L)) mod 128)));
      Which   : constant Natural :=
        Byte_At (At_Block + 2
                 + Interfaces.Unsigned_64 (8 * Sub + 2 * L + J / 4));
      Magnitude : constant Natural :=
        Natural ((Interfaces.Unsigned_64 (IQ3XXS_Grid_Ref (Which))
                  / 2 ** (8 * (J mod 4))) mod 256);
   begin
      return Step * Long_Float (Magnitude)
        * (if (Signs / 2 ** J) mod 2 = 1 then -1.0 else 1.0);
   end Decode_IQ3_XXS;

   --  An IQ1 grid byte, which is signed: minus one, nought or one.
   function Signed_Grid_Byte (Entry_Value : Interfaces.Unsigned_64; J : Natural)
     return Long_Float
   is (Long_Float (if Grid_Byte (Entry_Value, J) >= 128
                   then Grid_Byte (Entry_Value, J) - 256
                   else Grid_Byte (Entry_Value, J)));

   --  One element of an IQ1_S super-block: fifty bytes, the scale, thirty-two
   --  bytes of grid index low bits -- one a lane -- and eight sixteen-bit
   --  words, one a sub-block: three index bits a lane from the bottom, a
   --  three-bit scale s at twelve giving a step of d (2 s + 1), and in the top
   --  bit the sign of an eighth added to every grid value.
   function Decode_IQ1_S
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      At_Block : constant Interfaces.Unsigned_64 :=
        Base + Interfaces.Unsigned_64 (Index / 256) * 50;
      Within   : constant Natural := Index mod 256;
      Sub      : constant Natural := Within / 32;
      L        : constant Natural := (Within mod 32) / 8;
      J        : constant Natural := Within mod 8;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      High  : constant Natural :=
        Byte_At (At_Block + 34 + Interfaces.Unsigned_64 (2 * Sub))
        + 256 * Byte_At (At_Block + 35 + Interfaces.Unsigned_64 (2 * Sub));
      Grid_Index : constant Natural :=
        Byte_At (At_Block + 2 + Interfaces.Unsigned_64 (4 * Sub + L))
        + 256 * ((High / 2 ** (3 * L)) mod 8);
      Step  : constant Long_Float :=
        Decode_Half (Image, At_Block)
        * Long_Float (2 * ((High / 2 ** 12) mod 8) + 1);
      Shift : constant Long_Float := (if High >= 16#8000# then -0.125 else 0.125);
   begin
      return Step
        * (Signed_Grid_Byte (IQ1S_Grid_Ref (Grid_Index), J) + Shift);
   end Decode_IQ1_S;

   --  One element of an IQ1_M super-block: fifty-six bytes and no scale field
   --  -- thirty-two bytes of grid index low bits, sixteen bytes that give each
   --  lane three index bits and a shift sign in a nibble, the first lane of a
   --  pair lowest, and four sixteen-bit scale words holding two sub-blocks'
   --  two three-bit scales apiece in their low twelve bits and, four bits a
   --  word from the top, the block's half-precision scale.
   function Decode_IQ1_M
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      At_Block : constant Interfaces.Unsigned_64 :=
        Base + Interfaces.Unsigned_64 (Index / 256) * 56;
      Within   : constant Natural := Index mod 256;
      Sub      : constant Natural := Within / 32;
      L        : constant Natural := (Within mod 32) / 8;
      J        : constant Natural := Within mod 8;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      function Scale_Word (W : Natural) return Natural
      is (Byte_At (At_Block + 48 + Interfaces.Unsigned_64 (2 * W))
          + 256 * Byte_At (At_Block + 49 + Interfaces.Unsigned_64 (2 * W)));

      D : constant Long_Float :=
        Half_Of (Scale_Word (0) / 2 ** 12
                 + (Scale_Word (1) / 2 ** 12) * 2 ** 4
                 + (Scale_Word (2) / 2 ** 12) * 2 ** 8
                 + (Scale_Word (3) / 2 ** 12) * 2 ** 12);

      Scale : constant Natural :=
        (Scale_Word (Sub / 2) / 2 ** (6 * (Sub mod 2) + 3 * (L / 2))) mod 8;
      Nibble : constant Natural :=
        (Byte_At (At_Block + 32 + Interfaces.Unsigned_64 (2 * Sub + L / 2))
         / 16 ** (L mod 2)) mod 16;
      Grid_Index : constant Natural :=
        Byte_At (At_Block + Interfaces.Unsigned_64 (4 * Sub + L))
        + 256 * (Nibble mod 8);
      Shift : constant Long_Float := (if Nibble >= 8 then -0.125 else 0.125);
   begin
      return D * Long_Float (2 * Scale + 1)
        * (Signed_Grid_Byte (IQ1S_Grid_Ref (Grid_Index), J) + Shift);
   end Decode_IQ1_M;

   --  One element of an IQ3_S super-block: two hundred and fifty-six elements
   --  in eight sub-blocks of thirty-two, a half-precision block scale, and a
   --  four-bit sub-block scale that multiplies it by an odd number one to
   --  thirty-one. Each group of four elements reads a nine-bit grid index --
   --  a qs byte and a high bit out of a qh byte -- and takes its four
   --  magnitudes from the entry, each signed by a bit of a sign byte.
   function Decode_IQ3_S
     (Image : Model_Runner.Bytes.Byte_Array;
      Base  : Interfaces.Unsigned_64;
      Index : Natural) return Long_Float
   is
      Block  : constant Interfaces.Unsigned_64 :=
        Interfaces.Unsigned_64 (Index / 256);
      Within : constant Natural := Index mod 256;
      Sub    : constant Natural := Within / 32;
      In_Sub : constant Natural := Within mod 32;
      L      : constant Natural := In_Sub / 8;
      Is_G2  : constant Boolean := (In_Sub mod 8) >= 4;
      G      : constant Natural := 2 * L + (if Is_G2 then 1 else 0);
      J      : constant Natural := In_Sub mod 4;

      At_Block : constant Interfaces.Unsigned_64 := Base + Block * 110;

      function Byte_At (Offset : Interfaces.Unsigned_64) return Natural
      is (Natural
            (Image (Image'First + Model_Runner.Bytes.Byte_Count (Offset))));

      function Half_At (Offset : Interfaces.Unsigned_64) return Long_Float is
         Raw      : constant Natural :=
           Byte_At (Offset) + 256 * Byte_At (Offset + 1);
         Sign     : constant Long_Float :=
           (if Raw >= 16#8000# then -1.0 else 1.0);
         Exponent : constant Integer := (Raw / 1024) mod 32;
         Mantissa : constant Integer := Raw mod 1024;
      begin
         if Exponent = 0 then
            return Sign * Long_Float (Mantissa) * (2.0 ** (-24));
         elsif Exponent = 31 then
            return 0.0;
         else
            return Sign * (1.0 + Long_Float (Mantissa) / 1024.0)
              * (2.0 ** (Exponent - 15));
         end if;
      end Half_At;

      D : constant Long_Float := Half_At (At_Block);

      Scale_Byte : constant Natural :=
        Byte_At (At_Block + 106 + Interfaces.Unsigned_64 (Sub / 2));
      Nibble : constant Natural :=
        (if Sub mod 2 = 0 then Scale_Byte mod 16 else Scale_Byte / 16);
      DB : constant Long_Float := D * Long_Float (1 + 2 * Nibble);

      QS   : constant Natural :=
        Byte_At (At_Block + 2 + Interfaces.Unsigned_64 (Sub * 8 + G));
      QH   : constant Natural :=
        Byte_At (At_Block + 66 + Interfaces.Unsigned_64 (Sub));
      High : constant Natural := (if (QH / (2 ** G)) mod 2 = 1 then 256 else 0);

      Entry_Word : constant Interfaces.Unsigned_32 :=
        IQ3S_Grid_Ref (QS + High);
      Magnitude  : constant Natural :=
        (Natural (Entry_Word) / (2 ** (8 * J))) mod 256;

      Sign_Byte : constant Natural :=
        Byte_At (At_Block + 74 + Interfaces.Unsigned_64 (Sub * 4 + L));
      Bit  : constant Natural := (if Is_G2 then J + 4 else J);
      Sign : constant Long_Float :=
        (if (Sign_Byte / (2 ** Bit)) mod 2 = 1 then -1.0 else 1.0);
   begin
      return DB * Long_Float (Magnitude) * Sign;
   end Decode_IQ3_S;

   --  Whether a layer of a patterned model slides its window: the file's
   --  mark where it lists them, else all but the last of each period, and
   --  every layer for a period of nought.
   function Windowed (Item : Model; Layer : Natural) return Boolean
   is (Item.Patterned
       and then (if Item.Window_Listed
                 then Layer <= Item.Window_List'Last
                      and then Item.Window_List (Layer)
                 else Item.Window_Every = 0
                      or else Layer mod Item.Window_Every
                              < Item.Window_Every - 1));

   --  Read a metadata integer, or a default.
   function Metadata
     (Source  : Containers.Container;
      Key     : String;
      Default : Natural) return Natural
   is
      Value  : Long_Long_Integer;
      Status : Model_Runner.Errors.Error_Info;
   begin
      Containers.Get_Integer (Source, Key, 0, 1_000_000, Value, Status);
      if Model_Runner.Errors.Is_Ok (Status) then
         return Natural (Value);
      else
         return Default;
      end if;
   end Metadata;

   ----------
   -- Load --
   ----------

   --  The prefix a model's metadata keys carry.
   function Prefix (Item : Model) return String
   is (case Item.Kind is
         when Llama     => "llama.",
         when Qwen2     => "qwen2.",
         when Qwen3     => "qwen3.",
         when Qwen3_MoE => "qwen3moe.",
         when Qwen3_VL  => "qwen3vl.",
         when Qwen2_VL  => "qwen2vl.",
         when Mellum => "mellum.",
         when GPT_OSS   => "gpt-oss.",
         when Gemma     => "gemma.",
         when Gemma2    => "gemma2.",
         when Gemma3    => "gemma3.",
         when Phi3      => "phi3.",
         when Falcon    => "falcon.",
         when Phi2      => "phi2.",
         when GPT2      => "gpt2.",
         when Bert      => "bert.",
         when Nomic_Bert => "nomic-bert.",
         when Jina_Bert_V2 => "jina-bert-v2.",
         when Qwen35 => "qwen35.",
         when Qwen35_MoE => "qwen35moe.",
         when Granite => "granite.",
         when Olmo2 => "olmo2.",
         when Glm4 => "glm4.",
         when Starcoder2 => "starcoder2.",
         when Granite_MoE => "granitemoe.",
         when Stablelm => "stablelm.",
         when Gptneox => "gptneox.",
         when Internlm2 => "internlm2.",
         when Baichuan => "baichuan.",
         when Mpt => "mpt.",
         when Chatglm => "chatglm.",
         when Command_R => "command-r.",
         when Mamba => "mamba.",
         when Mamba2 => "mamba2.",
         when Rwkv6 => "rwkv6.",
         when Jamba => "jamba.",
         when Deepseek2 => "deepseek2.",
         when Lfm3 => "lfm3.");

   --  The largest power of two not above a head count, which is where the
   --  slope ladder changes step.
   function Ladder (Heads : Natural) return Natural is
      Power : Natural := 1;
   begin
      while Power * 2 <= Heads loop
         Power := Power * 2;
      end loop;
      return Power;
   end Ladder;

   procedure Load
     (Item   : in out Model;
      Source : Containers.Container;
      Image  : B.Byte_Array;
      Ok     : out Boolean;
      Asked  : access Ada.Strings.Unbounded.Unbounded_String := null;
      Opened : Natural := 0)
   is
      use type Model_Runner.GGUF.Tensor_Type;

      --  Read a two-dimensional tensor. GGUF dimension 1 is contiguous and is
      --  the input width; the remaining extent is the output width.
      --  Every lookup goes through one of the two readers below, so
      --  recording the name here records every name this asked for.
      procedure Note (Name : String) is
      begin
         if Asked /= null then
            Ada.Strings.Unbounded.Append (Asked.all, Name & Character'Val (10));
         end if;
      end Note;

      function Read_Matrix (Name : String; Present : out Boolean)
        return Matrix_Access
      is
         Index : constant Natural := Containers.Find_Tensor (Source, Name);
      begin
         Note (Name);
         Present := False;

         if Index = 0
           or else Containers.Tensor_Format (Source, Index)
                   not in Model_Runner.GGUF.Type_F32
                        | Model_Runner.GGUF.Type_Q8_0
                        | Model_Runner.GGUF.Type_Q4_K
                        | Model_Runner.GGUF.Type_Q2_K
                        | Model_Runner.GGUF.Type_BF16
                        | Model_Runner.GGUF.Type_Q4_0
                        | Model_Runner.GGUF.Type_Q4_1
                        | Model_Runner.GGUF.Type_F16
                        | Model_Runner.GGUF.Type_Q5_0
                        | Model_Runner.GGUF.Type_Q5_1
                        | Model_Runner.GGUF.Type_Q6_K
                        | Model_Runner.GGUF.Type_Q5_K
                        | Model_Runner.GGUF.Type_Q3_K
                        | Model_Runner.GGUF.Type_IQ4_NL
                        | Model_Runner.GGUF.Type_IQ4_XS
                        | Model_Runner.GGUF.Type_IQ3_S
                        | Model_Runner.GGUF.Type_IQ2_XXS
                        | Model_Runner.GGUF.Type_IQ2_XS
                        | Model_Runner.GGUF.Type_IQ2_S
                        | Model_Runner.GGUF.Type_IQ3_XXS
                        | Model_Runner.GGUF.Type_IQ1_S
                        | Model_Runner.GGUF.Type_IQ1_M
                        | Model_Runner.GGUF.Type_MXFP4
                        | Model_Runner.GGUF.Type_TQ1_0
                        | Model_Runner.GGUF.Type_TQ2_0
                        | Model_Runner.GGUF.Type_Q1_0
                        | Model_Runner.GGUF.Type_Q2_0
                        | Model_Runner.GGUF.Type_NVFP4
         then
            return null;
         end if;

         declare
            Columns : constant Natural :=
              Natural (Containers.Tensor_Dimension (Source, Index, 1));
            Rows    : Natural := 1;
            Offset  : constant Interfaces.Unsigned_64 :=
              Containers.Tensor_Offset (Source, Index);
            Result  : Matrix_Access;
         begin
            for Axis in 2 .. Containers.Tensor_Rank (Source, Index) loop
               Rows :=
                 Rows * Natural (Containers.Tensor_Dimension (Source, Index, Axis));
            end loop;

            Result := new Matrix (0 .. Rows - 1, 0 .. Columns - 1);

            for Row in 0 .. Rows - 1 loop
               for Column in 0 .. Columns - 1 loop
                  if Containers.Tensor_Format (Source, Index)
                       = Model_Runner.GGUF.Type_Q8_0
                  then
                     Result (Row, Column) :=
                       Decode_Q8_0
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 34
                            * Interfaces.Unsigned_64 (Columns / 32),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          in Model_Runner.GGUF.Type_Q5_0
                           | Model_Runner.GGUF.Type_Q5_1
                  then
                     declare
                        Centred : constant Boolean :=
                          Containers.Tensor_Format (Source, Index)
                            = Model_Runner.GGUF.Type_Q5_0;
                        Width   : constant Interfaces.Unsigned_64 :=
                          (if Centred then 22 else 24);
                     begin
                        Result (Row, Column) :=
                          Decode_Five_Bit
                            (Image,
                             Offset
                             + Interfaces.Unsigned_64 (Row) * Width
                               * Interfaces.Unsigned_64 (Columns / 32),
                             Column, Centred);
                     end;
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_Q3_K
                  then
                     Result (Row, Column) :=
                       Decode_Q3_K
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 110
                            * Interfaces.Unsigned_64 (Columns / 256),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_Q5_K
                  then
                     Result (Row, Column) :=
                       Decode_Q5_K
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 176
                            * Interfaces.Unsigned_64 (Columns / 256),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_Q6_K
                  then
                     Result (Row, Column) :=
                       Decode_Q6_K
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 210
                            * Interfaces.Unsigned_64 (Columns / 256),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_F16
                  then
                     Result (Row, Column) :=
                       Decode_Half
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row * Columns + Column)
                            * 2);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_BF16
                  then
                     Result (Row, Column) :=
                       Decode_BF16
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row * Columns + Column)
                            * 2);
                  elsif Containers.Tensor_Format (Source, Index)
                          in Model_Runner.GGUF.Type_Q4_0
                           | Model_Runner.GGUF.Type_Q4_1
                  then
                     declare
                        Centred : constant Boolean :=
                          Containers.Tensor_Format (Source, Index)
                            = Model_Runner.GGUF.Type_Q4_0;
                        Width   : constant Interfaces.Unsigned_64 :=
                          (if Centred then 18 else 20);
                     begin
                        Result (Row, Column) :=
                          Decode_Four_Bit
                            (Image,
                             Offset
                             + Interfaces.Unsigned_64 (Row) * Width
                               * Interfaces.Unsigned_64 (Columns / 32),
                             Column, Centred);
                     end;
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_Q2_K
                  then
                     Result (Row, Column) :=
                       Decode_Q2_K
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 84
                            * Interfaces.Unsigned_64 (Columns / 256),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_Q4_K
                  then
                     Result (Row, Column) :=
                       Decode_Q4_K
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 144
                            * Interfaces.Unsigned_64 (Columns / 256),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_IQ4_NL
                  then
                     Result (Row, Column) :=
                       Decode_IQ4_NL
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 18
                            * Interfaces.Unsigned_64 (Columns / 32),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_IQ4_XS
                  then
                     Result (Row, Column) :=
                       Decode_IQ4_XS
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 136
                            * Interfaces.Unsigned_64 (Columns / 256),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_IQ3_S
                  then
                     Result (Row, Column) :=
                       Decode_IQ3_S
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 110
                            * Interfaces.Unsigned_64 (Columns / 256),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_IQ2_XXS
                  then
                     Result (Row, Column) :=
                       Decode_IQ2_XXS
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 66
                            * Interfaces.Unsigned_64 (Columns / 256),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_IQ2_XS
                  then
                     Result (Row, Column) :=
                       Decode_IQ2_XS
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 74
                            * Interfaces.Unsigned_64 (Columns / 256),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_IQ2_S
                  then
                     Result (Row, Column) :=
                       Decode_IQ2_S
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 82
                            * Interfaces.Unsigned_64 (Columns / 256),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_IQ3_XXS
                  then
                     Result (Row, Column) :=
                       Decode_IQ3_XXS
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 98
                            * Interfaces.Unsigned_64 (Columns / 256),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_IQ1_S
                  then
                     Result (Row, Column) :=
                       Decode_IQ1_S
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 50
                            * Interfaces.Unsigned_64 (Columns / 256),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_IQ1_M
                  then
                     Result (Row, Column) :=
                       Decode_IQ1_M
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 56
                            * Interfaces.Unsigned_64 (Columns / 256),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_TQ1_0
                  then
                     Result (Row, Column) :=
                       Decode_TQ1_0
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 54
                            * Interfaces.Unsigned_64 (Columns / 256),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_TQ2_0
                  then
                     Result (Row, Column) :=
                       Decode_TQ2_0
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 66
                            * Interfaces.Unsigned_64 (Columns / 256),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_Q1_0
                  then
                     Result (Row, Column) :=
                       Decode_Q1_0
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 18
                            * Interfaces.Unsigned_64 (Columns / 128),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_Q2_0
                  then
                     Result (Row, Column) :=
                       Decode_Q2_0
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 18
                            * Interfaces.Unsigned_64 (Columns / 64),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_NVFP4
                  then
                     Result (Row, Column) :=
                       Decode_NVFP4
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 36
                            * Interfaces.Unsigned_64 (Columns / 64),
                          Column);
                  elsif Containers.Tensor_Format (Source, Index)
                          = Model_Runner.GGUF.Type_MXFP4
                  then
                     Result (Row, Column) :=
                       Decode_MXFP4
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row) * 17
                            * Interfaces.Unsigned_64 (Columns / 32),
                          Column);
                  else
                     Result (Row, Column) :=
                       Decode_Float
                         (Image,
                          Offset
                          + Interfaces.Unsigned_64 (Row * Columns + Column) * 4);
                  end if;
               end loop;
            end loop;

            if Containers.Tensor_Format (Source, Index)
                 in Model_Runner.GGUF.Type_Q8_0 | Model_Runner.GGUF.Type_Q4_0
              and then Columns mod 32 = 0
            then
               Item.Byte_Matrices.Append (Result);
            end if;
            Present := True;
            return Result;
         end;
      end Read_Matrix;

      --  Read a one-dimensional tensor.
      --  One projection out of a tensor that holds several.
      --
      --  Phi3 writes its queries, keys and values as one tensor and its gate
      --  and up projection as another. This reads the whole thing and takes
      --  the rows it wants, which is the slow and obvious way -- the engine
      --  makes a view at an offset instead, and the two agreeing is the
      --  point of doing it differently.
      --
      --  @param First Row the part starts at.
      --  @param Count Rows the part holds.
      function Read_Part
        (Name : String; First, Count : Natural; Present : out Boolean)
        return Matrix_Access
      is
         Whole : Matrix_Access := Read_Matrix (Name, Present);
         Byte_Inputs : Boolean := False;

         procedure Forget_Whole is
         begin
            for Index in Item.Byte_Matrices.First_Index .. Item.Byte_Matrices.Last_Index loop
               if Item.Byte_Matrices (Index) = Whole then
                  Item.Byte_Matrices.Delete (Index);
                  Byte_Inputs := True;
                  exit;
               end if;
            end loop;
         end Forget_Whole;
      begin
         if not Present or else Whole = null then
            Present := False;
            return null;
         end if;

         if Whole'Last (1) < First + Count - 1 then
            Forget_Whole;
            Free_Matrix (Whole);
            Present := False;
            return null;
         end if;

         declare
            Part : constant Matrix_Access :=
              new Matrix (0 .. Count - 1, Whole'Range (2));
         begin
            for Row in 0 .. Count - 1 loop
               for Column in Whole'Range (2) loop
                  Part (Row, Column) := Whole (First + Row, Column);
               end loop;
            end loop;

            Forget_Whole;
            Free_Matrix (Whole);
            if Byte_Inputs then
               Item.Byte_Matrices.Append (Part);
            end if;
            Present := True;
            return Part;
         end;
      end Read_Part;

      --  A run of elements of a one-dimensional tensor, for the
      --  architectures whose fused projections carry a fused bias. Written
      --  here rather than shared with the engine's own splitting, for the
      --  reason the whole of this file exists.
      function Read_Vector_Part
        (Name : String; First, Count : Natural; Present : out Boolean)
        return Vector_Access;

      function Read_Vector (Name : String; Present : out Boolean)
        return Vector_Access
      is
         Index : constant Natural := Containers.Find_Tensor (Source, Name);
      begin
         Note (Name);
         Present := False;

         if Index = 0
           or else Containers.Tensor_Format (Source, Index)
                   /= Model_Runner.GGUF.Type_F32
         then
            return null;
         end if;

         declare
            --  Every element, whatever the shape: a vector a file keeps as
            --  a column of one-element rows -- Mamba2's {1, n_head} -- is
            --  the same numbers in the same order.
            Width  : constant Natural :=
              Natural (Containers.Tensor_Elements (Source, Index));
            Offset : constant Interfaces.Unsigned_64 :=
              Containers.Tensor_Offset (Source, Index);
            Result : constant Vector_Access := new Real_Vector (0 .. Width - 1);
         begin
            for Position in 0 .. Width - 1 loop
               Result (Position) :=
                 Decode_Float
                   (Image, Offset + Interfaces.Unsigned_64 (Position) * 4);
            end loop;
            Present := True;
            return Result;
         end;
      end Read_Vector;

      function Read_Vector_Part
        (Name : String; First, Count : Natural; Present : out Boolean)
        return Vector_Access
      is
         Whole : Vector_Access := Read_Vector (Name, Present);
      begin
         if not Present or else Whole = null then
            Present := False;
            return null;
         end if;

         if Whole'Length < First + Count then
            Free_Vector (Whole);
            Present := False;
            return null;
         end if;

         declare
            Part : constant Vector_Access :=
              new Real_Vector (0 .. Count - 1);
         begin
            for Index in Part'Range loop
               Part (Index) := Whole (Whole'First + First + Index);
            end loop;
            Free_Vector (Whole);
            Present := True;
            return Part;
         end;
      end Read_Vector_Part;

      function Layer_Name (Index : Natural; Suffix : String) return String is
         Digits_Text : constant String := Natural'Image (Index);
      begin
         return "blk." & Digits_Text (Digits_Text'First + 1 .. Digits_Text'Last)
           & "." & Suffix;
      end Layer_Name;

      Present : Boolean;
   begin
      Close (Item);
      Ok := False;

      --  The architectures this reference knows, which must be the ones the
      --  engine knows: a conformance run compares two implementations of
      --  the same function, and a reference that computes a different one
      --  reports the engine as wrong. Qwen2 was added to the engine and not
      --  to here, so its arithmetic had nothing independent to be checked
      --  against at all.
      declare
         Named : constant String :=
           Containers.String_Value (Source, "general.architecture");
      begin
         if Named = "llama" then
            Item.Kind := Llama;
         elsif Named = "qwen2" then
            Item.Kind := Qwen2;
         elsif Named = "qwen3" then
            Item.Kind := Qwen3;
         elsif Named = "qwen3moe" then
            Item.Kind := Qwen3_MoE;
         elsif Named = "qwen3vl" then
            Item.Kind := Qwen3_VL;
         elsif Named = "qwen2vl" then
            Item.Kind := Qwen2_VL;
         elsif Named = "mellum" then
            Item.Kind := Mellum;
         elsif Named = "gpt-oss" then
            Item.Kind := GPT_OSS;
         elsif Named = "gemma" then
            Item.Kind := Gemma;
         elsif Named = "gemma2" then
            Item.Kind := Gemma2;
         elsif Named = "gemma3" then
            Item.Kind := Gemma3;
         elsif Named = "phi3" then
            Item.Kind := Phi3;
         elsif Named = "falcon" then
            Item.Kind := Falcon;
         elsif Named = "phi2" then
            Item.Kind := Phi2;
         elsif Named = "gpt2" then
            Item.Kind := GPT2;
         elsif Named = "bert" then
            Item.Kind := Bert;
         elsif Named = "nomic-bert" then
            Item.Kind := Nomic_Bert;
         elsif Named = "jina-bert-v2" then
            Item.Kind := Jina_Bert_V2;

            --  Not read from the file. No published jina-bert-v2 states a
            --  bias, and the architecture carries eight.
            Item.Max_Bias := 8.0;
         elsif Named = "qwen35" then
            Item.Kind := Qwen35;
         elsif Named = "qwen35moe" then
            Item.Kind := Qwen35_MoE;
         elsif Named = "granite" then
            Item.Kind := Granite;
         elsif Named = "olmo2" then
            Item.Kind := Olmo2;
         elsif Named = "glm4" then
            Item.Kind := Glm4;
         elsif Named = "starcoder2" then
            Item.Kind := Starcoder2;
         elsif Named = "granitemoe" then
            Item.Kind := Granite_MoE;
         elsif Named = "stablelm" then
            Item.Kind := Stablelm;
         elsif Named = "gptneox" then
            Item.Kind := Gptneox;
         elsif Named = "internlm2" then
            Item.Kind := Internlm2;
         elsif Named = "baichuan" then
            Item.Kind := Baichuan;
         elsif Named = "mpt" then
            Item.Kind := Mpt;

            --  Not read from the file for MPT either: the architecture
            --  carries eight, and the fixture states its own to prove it.
            Item.Max_Bias := 8.0;
         elsif Named = "chatglm" then
            Item.Kind := Chatglm;
         elsif Named = "command-r" then
            Item.Kind := Command_R;
         elsif Named = "mamba" then
            Item.Kind := Mamba;
         elsif Named = "mamba2" then
            Item.Kind := Mamba2;
         elsif Named = "rwkv6" then
            Item.Kind := Rwkv6;
         elsif Named = "jamba" then
            Item.Kind := Jamba;
         elsif Named = "deepseek2" then
            Item.Kind := Deepseek2;
         elsif Named = "lfm3" then
            Item.Kind := Lfm3;
         else
            return;
         end if;
      end;

      Item.Embedding := Metadata (Source, Prefix (Item) & "embedding_length", 0);
      Item.Feed_Forward := Metadata (Source, Prefix (Item) & "feed_forward_length", 0);
      Item.Layers := Metadata (Source, Prefix (Item) & "block_count", 0);

      --  Baichuan-13B drops rotation for an alibi fall-off, and the size is
      --  told from the 7B only by its depth -- forty layers -- as the other
      --  runtime tells it, no key in the file saying so. The bias is eight,
      --  carried by the architecture rather than stated.
      if Item.Kind = Baichuan and then Item.Layers = 40 then
         Item.Max_Bias := 8.0;
      end if;

      Item.Heads := Metadata (Source, Prefix (Item) & "attention.head_count", 0);

      --  A state-space model and RWKV6 state nought heads, having no
      --  attention for the count to describe; one stands in for the
      --  bookkeeping that divides by it.
      if Item.Kind in Mamba | Mamba2 | Rwkv6 and then Item.Heads = 0 then
         Item.Heads := 1;
      end if;
      --  Jamba writes its key-value head count as a per-layer array -- nought
      --  where a layer keeps a Mamba state, the attention count where it
      --  attends -- so a scalar read finds nothing and falls back to the query
      --  count, which is wrong wherever the model groups its queries. Read the
      --  array and take the first attending layer's count, which every
      --  attending layer shares. LFM3 states it the same way, nought where
      --  a layer convolves.
      if Item.Kind in Jamba | Lfm3 then
         declare
            Value   : Long_Long_Integer := 0;
            Ignored : Model_Runner.Errors.Error_Info;
            Key     : constant String :=
              Prefix (Item) & "attention.head_count_kv";
         begin
            Item.KV_Heads := Item.Heads;
            for Slot in 1 .. Item.Layers loop
               Value := 0;
               Containers.Get_Integer_Element (Source, Key, Slot, Value, Ignored);
               if Value > 0 then
                  Item.KV_Heads := Natural (Value);
                  exit;
               end if;
            end loop;
         end;
      else
         --  A per-layer array (llama.cpp's get_key_or_arr) where the file
         --  writes one; the fixtures that do keep every layer equal, so
         --  the first entry stands for all.
         declare
            Value  : Long_Long_Integer := 0;
            Status : Model_Runner.Errors.Error_Info;
         begin
            Containers.Get_Integer_Element
              (Source, Prefix (Item) & "attention.head_count_kv", 1, Value,
               Status);
            if Model_Runner.Errors.Is_Ok (Status) and then Value > 0 then
               Item.KV_Heads := Natural (Value);
            else
               Item.KV_Heads :=
                 Metadata
                   (Source, Prefix (Item) & "attention.head_count_kv",
                    Item.Heads);
            end if;
         end;
      end if;
      Item.Context := Metadata (Source, Prefix (Item) & "context_length", 0);

      if Item.Embedding = 0 or else Item.Layers = 0 or else Item.Heads = 0
        or else Item.KV_Heads = 0
        or else Item.Heads mod Item.KV_Heads /= 0
      then
         return;
      end if;

      --  The key width the file states, or the embedding divided by the
      --  head count when it states none; and the value width beside it.
      Item.Head_Size :=
        Metadata
          (Source, Prefix (Item) & "attention.key_length",
           Item.Embedding / Item.Heads);
      Item.Value_Size :=
        Metadata
          (Source, Prefix (Item) & "attention.value_length", Item.Head_Size);

      --  A window at least as wide as the context sees everything the
      --  context holds, which is no window at all. The engine folds that
      --  case away too; here it is folded for the same reason and not
      --  because the engine does.
      Item.Window :=
        Metadata (Source, Prefix (Item) & "attention.sliding_window", 0);

      --  Gemma2 windows four thousand and ninety-six positions back where
      --  its file says nothing, as the reference runtime has it.
      if Item.Kind = Gemma2 and then Item.Window = 0 then
         Item.Window := 4_096;
      end if;

      --  Phi3 attends to everything whatever window its file states:
      --  phi3.cpp sets swa_type NONE.
      if Item.Kind = Phi3 then
         Item.Window := 0;
      end if;

      --  Read as floats, because that is what they are: a bound on a score
      --  rather than a count of anything.
      declare
         Value  : Model_Runner.Numerics.Wide_Real;
         Status : Model_Runner.Errors.Error_Info;
      begin
         --  Gemma2's bounds are fifty and thirty where the file says
         --  nothing.
         if Item.Kind = Gemma2 then
            Item.Attention_Cap := 50.0;
            Item.Logit_Cap := 30.0;
         end if;

         Containers.Get_Float
           (Source, Prefix (Item) & "attn_logit_softcapping",
            1.0, 1.0E6, Value, Status);
         if Model_Runner.Errors.Is_Ok (Status) then
            Item.Attention_Cap := Long_Float (Value);
         end if;

         Containers.Get_Float
           (Source, Prefix (Item) & "final_logit_softcapping",
            1.0, 1.0E6, Value, Status);
         if Model_Runner.Errors.Is_Ok (Status) then
            Item.Logit_Cap := Long_Float (Value);
         end if;

         Containers.Get_Float
           (Source, Prefix (Item) & "embedding_scale",
            1.0E-6, 1.0E6, Value, Status);
         if Model_Runner.Errors.Is_Ok (Status) then
            Item.Embedding_Mul := Long_Float (Value);
         end if;

         Containers.Get_Float
           (Source, Prefix (Item) & "residual_scale",
            1.0E-6, 1.0E6, Value, Status);
         if Model_Runner.Errors.Is_Ok (Status) then
            Item.Residual_Mul := Long_Float (Value);
         end if;

         Containers.Get_Float
           (Source, Prefix (Item) & "attention.scale",
            1.0E-6, 1.0E6, Value, Status);
         if Model_Runner.Errors.Is_Ok (Status) then
            Item.Attention_Mul := Long_Float (Value);
         end if;

         Containers.Get_Float
           (Source, Prefix (Item) & "logit_scale",
            1.0E-6, 1.0E6, Value, Status);
         if Model_Runner.Errors.Is_Ok (Status) then
            --  The same key, the opposite operation: Command-R multiplies
            --  by it where Granite divides, so it is kept apart and applied
            --  apart.
            if Item.Kind = Command_R then
               Item.Logit_Scale := Long_Float (Value);
            else
               Item.Logit_Mul := Long_Float (Value);
            end if;
         end if;
      end;

      --  The window pattern. Gemma2 and GPT_OSS always have one, every
      --  second layer seeing everything; Gemma3 (every sixth) and OLMo2
      --  (every fourth) only where the file states a window at all. A
      --  period the file states replaces the architecture's, and a list of
      --  one mark a layer replaces both.
      Item.Patterned :=
        Item.Kind in Gemma2 | GPT_OSS
        or else (Item.Kind in Gemma3 | Olmo2 | Mellum | Lfm3
                 and then Item.Window > 0);
      if Item.Patterned then
         Item.Window_Every :=
           (case Item.Kind is
               when Gemma3 => 6,
               when Olmo2 | Mellum | Lfm3 => 4,
               when others => 2);

         declare
            Key    : constant String :=
              Prefix (Item) & "attention.sliding_window_pattern";
            Length : Natural;
            Mark   : Boolean;
            Status : Model_Runner.Errors.Error_Info;
         begin
            Containers.Get_Array_Length
              (Source, Key, Model_Runner.GGUF.Value_Bool, Length, Status);
            if Model_Runner.Errors.Is_Ok (Status) then
               Item.Window_Listed := True;
               for Index in 1 .. Length loop
                  Containers.Get_Boolean_Element
                    (Source, Key, Index, Mark, Status);
                  Item.Window_List (Index - 1) := Mark;
               end loop;
            else
               Item.Window_Every := Metadata (Source, Key, Item.Window_Every);
            end if;
         end;

         --  The base the windowed layers turn on: rope.freq_base_swa
         --  where the file states it; else Gemma3's own ten thousand, and
         --  the model's base for the rest.
         declare
            Value  : Model_Runner.Numerics.Wide_Real;
            Status : Model_Runner.Errors.Error_Info;
         begin
            Containers.Get_Float
              (Source, Prefix (Item) & "rope.freq_base_swa",
               1.0, 1.0E12, Value, Status);
            if Model_Runner.Errors.Is_Ok (Status) then
               Item.Local_Base := Long_Float (Value);
            elsif Item.Kind = Gemma3 then
               Item.Local_Base := 10_000.0;
            end if;
         end;
      end if;

      Item.Experts := Metadata (Source, Prefix (Item) & "expert_count", 0);
      Item.Experts_Used :=
        Metadata (Source, Prefix (Item) & "expert_used_count", 0);
      Item.Expert_Feed :=
        Metadata
          (Source, Prefix (Item) & "expert_feed_forward_length",
           Item.Feed_Forward);
      Item.Shared_Feed :=
        Metadata
          (Source, Prefix (Item) & "expert_shared_feed_forward_length", 0);

      --  DeepSeek2 states a count of shared experts and no width: the width
      --  is that many experts' worth.
      if Item.Kind = Deepseek2 and then Item.Shared_Feed = 0 then
         Item.Shared_Feed :=
           Item.Expert_Feed
           * Metadata (Source, Prefix (Item) & "expert_shared_count", 0);
      end if;

      declare
         Value  : Model_Runner.Numerics.Wide_Real;
         Status : Model_Runner.Errors.Error_Info;
      begin
         Containers.Get_Float
           (Source, Prefix (Item) & "expert_weights_scale",
            1.0E-6, 1.0E6, Value, Status);
         if Model_Runner.Errors.Is_Ok (Status) then
            Item.Expert_Scale := Long_Float (Value);
         end if;
      end;

      --  The gate, and whether the few are put back on a scale of one:
      --  as the file says, else every mixture but Jamba's and DeepSeek-V2's.
      --  Jamba takes its few as they are whatever the file says.
      Item.Sigmoid_Gate :=
        Metadata (Source, Prefix (Item) & "expert_gating_func", 1) = 2;
      Item.Expert_Groups :=
        Metadata (Source, Prefix (Item) & "expert_group_count", 0);
      Item.Expert_Groups_Used :=
        Metadata (Source, Prefix (Item) & "expert_group_used_count",
                  Item.Expert_Groups);
      declare
         Stated : Boolean;
         Status : Model_Runner.Errors.Error_Info;
      begin
         Containers.Get_Boolean
           (Source, Prefix (Item) & "expert_weights_norm", Stated, Status);
         Item.Renormalize :=
           (if Item.Kind = Jamba then False
            elsif Model_Runner.Errors.Is_Ok (Status) then Stated
            else Item.Kind /= Deepseek2);
      end;

      --  GPT-NeoX's parallel residual, on by default where the file says
      --  nothing, as its published files leave it.
      if Item.Kind = Gptneox then
         Item.Parallel := True;
         declare
            Flag   : Boolean;
            Status : Model_Runner.Errors.Error_Info;
         begin
            Containers.Get_Boolean
              (Source, Prefix (Item) & "use_parallel_residual", Flag, Status);
            if Model_Runner.Errors.Is_Ok (Status) then
               Item.Parallel := Flag;
            end if;
         end;
      end if;

      --  The hybrid's shape, all of it required but the interval, which
      --  the architecture puts at four when the file is silent; and the
      --  blocks past the stack, which the block count includes and the
      --  stack does not run. A hybrid's gate beside each attention head
      --  has the head's width and scales the head's blend, so its value
      --  width is its head size and a file saying otherwise describes no
      --  model of this kind.
      if Item.Kind in Qwen35 | Qwen35_MoE then
         Item.Linear_Every :=
           Metadata (Source, Prefix (Item) & "full_attention_interval", 4);
         Item.State_Size :=
           Metadata (Source, Prefix (Item) & "ssm.state_size", 0);
         Item.Key_Heads :=
           Metadata (Source, Prefix (Item) & "ssm.group_count", 0);
         Item.Value_Heads :=
           Metadata (Source, Prefix (Item) & "ssm.time_step_rank", 0);
         Item.Conv_Taps :=
           Metadata (Source, Prefix (Item) & "ssm.conv_kernel", 0);
         Item.Next_Layers :=
           Metadata (Source, Prefix (Item) & "nextn_predict_layers", 0);

         if Item.Linear_Every = 0 or else Item.State_Size = 0
           or else Item.Key_Heads = 0 or else Item.Value_Heads = 0
           or else Item.Value_Heads mod Item.Key_Heads /= 0
           or else Item.Conv_Taps < 2
           or else Item.Next_Layers >= Item.Layers
           or else Item.Value_Size /= Item.Head_Size
         then
            return;
         end if;

         Item.Layers := Item.Layers - Item.Next_Layers;
      end if;

      --  Mamba's widths, with the defaults the other runtime carries where
      --  the file leaves a key out.
      if Item.Kind in Mamba | Mamba2 | Jamba then
         Item.State_Size :=
           Metadata (Source, Prefix (Item) & "ssm.state_size", 16);
         Item.Conv_Taps :=
           Metadata (Source, Prefix (Item) & "ssm.conv_kernel", 4);
         Item.Inner_Size :=
           Metadata (Source, Prefix (Item) & "ssm.inner_size",
                     2 * Item.Embedding);
         Item.Time_Rank :=
           Metadata (Source, Prefix (Item) & "ssm.time_step_rank",
                     (Item.Embedding + 15) / 16);
      end if;
      --  LFM3's convolution taps: shortconv.l_cache, the position the
      --  convolution is at among them, and three where the file is silent,
      --  as LiquidAI's configuration defaults it.
      if Item.Kind = Lfm3 then
         Item.Conv_Taps :=
           Metadata (Source, Prefix (Item) & "shortconv.l_cache", 3);
         if Item.Conv_Taps < 2 then
            return;
         end if;
      end if;
      if Item.Kind = Mamba then
         declare
            Flag   : Boolean;
            Status : Model_Runner.Errors.Error_Info;
         begin
            Containers.Get_Boolean
              (Source, Prefix (Item) & "ssm.dt_b_c_rms", Flag, Status);
            Item.Unit_Ssm_Norms := Model_Runner.Errors.Is_Ok (Status) and then Flag;
         end;
      end if;
      if Item.Kind = Glm4 then
         declare
            Key    : constant String := Prefix (Item) & "rope.dimension_sections";
            Length : Natural;
            First, Second : Long_Long_Integer := 0;
            Status : Model_Runner.Errors.Error_Info;
         begin
            Containers.Get_Array_Length
              (Source, Key, Model_Runner.GGUF.Value_Int32, Length, Status);
            if Model_Runner.Errors.Is_Ok (Status) and then Length >= 2 then
               Containers.Get_Integer_Element (Source, Key, 1, First, Status);
               Containers.Get_Integer_Element (Source, Key, 2, Second, Status);
               Item.Split_Pairs := First > 0 and then Second > 0;
            end if;
         end;
      end if;
      if Item.Kind = Mamba2 then
         Item.Groups :=
           Metadata (Source, Prefix (Item) & "ssm.group_count", 1);
         Item.Ssm_Heads := Item.Time_Rank;
         Item.Head_Dim := Item.Inner_Size / Item.Ssm_Heads;
      end if;
      if Item.Kind = Rwkv6 then
         Item.Head_Dim :=
           Metadata (Source, Prefix (Item) & "wkv.head_size", 0);
         Item.Mix_Extra :=
           Metadata (Source, Prefix (Item) & "time_mix_extra_dim", 0);
         Item.Decay_Extra :=
           Metadata (Source, Prefix (Item) & "time_decay_extra_dim", 0);
         Item.Rescale_Every :=
           Metadata (Source, Prefix (Item) & "rescale_every_n_layers", 0);
         if Item.Head_Dim > 0 then
            Item.Ssm_Heads := Item.Embedding / Item.Head_Dim;
         end if;
      end if;
      if Item.Window >= Item.Context then
         Item.Window := 0;
      end if;
      --  How wide the rotation is. An absent key means the head's whole
      --  width for the architectures that rotate -- and nothing at all for
      --  the one that does not, which states no such key because it is told
      --  where a token is by a fall-off in its attention scores. Read the
      --  other way it rotates a model that never rotates, which is the same
      --  trap bert's absent key was and is why the fixture states nothing
      --  here either.
      Item.Rotary :=
        (if Item.Kind in GPT2 | Jina_Bert_V2 | Mpt | Jamba
            or else (Item.Kind = Baichuan and then Item.Layers = 40)
          then 0
         else Metadata
                (Source, Prefix (Item) & "rope.dimension_count",
                 Item.Head_Size));

      --  DeepSeek's latent ranks and its leading dense layers. The query
      --  latent is nought where the file states none -- the lite models --
      --  and the key-value latent is always stated.
      if Item.Kind = Deepseek2 then
         Item.Q_Lora_Rank :=
           Metadata (Source, Prefix (Item) & "attention.q_lora_rank", 0);
         Item.KV_Lora_Rank :=
           Metadata (Source, Prefix (Item) & "attention.kv_lora_rank", 0);
         Item.Leading_Dense :=
           Metadata (Source, Prefix (Item) & "leading_dense_block_count", 0);
      end if;

      declare
         Value  : Model_Runner.Numerics.Wide_Real;
         Status : Model_Runner.Errors.Error_Info;
      begin
         --  Bert names the key after the normalization it belongs to,
         --  which is not the root-mean-square one. Read from the file's own
         --  key rather than from the other with a fallback, because this
         --  implementation is here to disagree with the engine when the
         --  engine is wrong, and inheriting its fallback would be one
         --  fewer thing that can.
         Containers.Get_Float
           (Source,
            Prefix (Item)
            & (if Item.Kind in Bert | Nomic_Bert | Jina_Bert_V2 | Starcoder2 | Stablelm | Gptneox | Mpt
               | Command_R | Falcon | Phi2 | GPT2 | Rwkv6
               then "attention.layer_norm_epsilon"
               else "attention.layer_norm_rms_epsilon"),
            0.0, 1.0, Value, Status);
         if Model_Runner.Errors.Is_Ok (Status) then
            Item.Epsilon := Long_Float (Value);
         end if;

         Containers.Get_Float
           (Source, Prefix (Item) & "rope.freq_base", 1.0, 1.0E12, Value, Status);
         if Model_Runner.Errors.Is_Ok (Status) then
            Item.Rope_Base := Long_Float (Value);
         end if;

         --  The alibi bias, where the file states its own rather than
         --  leaving the eight the architecture defaults to.
         if Item.Kind in Jina_Bert_V2 | Mpt then
            Containers.Get_Float
              (Source, Prefix (Item) & "attention.max_alibi_bias",
               0.0, 1.0E6, Value, Status);
            if Model_Runner.Errors.Is_Ok (Status) then
               Item.Max_Bias := Long_Float (Value);
            end if;
         end if;

         --  MPT's clamp on the queries, keys and values, where the file
         --  states one.
         if Item.Kind = Mpt then
            Containers.Get_Float
              (Source, Prefix (Item) & "attention.clamp_kqv",
               0.0, 1.0E6, Value, Status);
            if Model_Runner.Errors.Is_Ok (Status) then
               Item.Clip_QKV := Long_Float (Value);
            end if;
         end if;

         --  How the rotation is stretched, read from the same keys the
         --  method is described by.
         declare
            Named : constant String :=
              Containers.String_Value
                (Source, Prefix (Item) & "rope.scaling.type");
         begin
            if Named = "yarn" then
               Item.Stretch := Yarn;
            elsif Named = "linear" then
               Item.Stretch := Linear;
            end if;

            Containers.Get_Float
              (Source, Prefix (Item) & "rope.scaling.factor",
               0.0, 1.0E6, Value, Status);
            if Model_Runner.Errors.Is_Ok (Status)
              and then Long_Float (Value) > 0.0
            then
               Item.Frequency := 1.0 / Long_Float (Value);
               if Named = "" and then Long_Float (Value) /= 1.0 then
                  Item.Stretch := Linear;
               end if;
            end if;

            Containers.Get_Float
              (Source, Prefix (Item) & "rope.scaling.attn_factor",
               0.0, 1.0E3, Value, Status);
            if Model_Runner.Errors.Is_Ok (Status) then
               Item.Attenuation := Long_Float (Value);
            end if;

            Containers.Get_Float
              (Source, Prefix (Item) & "rope.scaling.yarn_log_multiplier",
               0.0, 1.0E3, Value, Status);
            if Model_Runner.Errors.Is_Ok (Status)
              and then Item.Kind = Deepseek2
              and then Item.Frequency > 0.0
              and then Item.Frequency < 1.0
            then
               declare
                  M : constant Long_Float :=
                    1.0 + Long_Float (Value)
                          * Functions.Log (1.0 / Item.Frequency);
               begin
                  Item.Score_Gain := M * M;
               end;
            end if;

            Containers.Get_Float
              (Source, Prefix (Item) & "rope.scaling.beta_fast",
               0.0, 1.0E6, Value, Status);
            if Model_Runner.Errors.Is_Ok (Status)
              and then Long_Float (Value) > 0.0
            then
               Item.Beta_Fast := Long_Float (Value);
            end if;

            Containers.Get_Float
              (Source, Prefix (Item) & "rope.scaling.beta_slow",
               0.0, 1.0E6, Value, Status);
            if Model_Runner.Errors.Is_Ok (Status)
              and then Long_Float (Value) > 0.0
            then
               Item.Beta_Slow := Long_Float (Value);
            end if;
         end;
      end;

      Item.Trained :=
        Metadata
          (Source, Prefix (Item) & "rope.scaling.original_context_length",
           Item.Context);

      Item.Embeddings := Read_Matrix ("token_embd.weight", Present);
      if not Present then
         return;
      end if;
      Item.Words := Item.Embeddings'Length (1);

      --  The table of positions, for the architecture that learns where a
      --  token is rather than rotating for it.
      if Item.Kind in GPT2 | Bert then
         Item.Positions := Read_Matrix ("position_embd.weight", Present);
         if not Present then
            return;
         end if;
      end if;

      --  Bert's segment table and the normalization over the sum of the
      --  three embeddings.
      if Item.Kind in Bert | Nomic_Bert | Jina_Bert_V2 then
         Item.Segments := Read_Matrix ("token_types.weight", Present);
         if not Present then
            return;
         end if;

         Item.Embedding_Norm := Read_Vector ("token_embd_norm.weight", Present);
         if not Present then
            return;
         end if;

         Item.Embedding_Norm_Bias :=
           Read_Vector ("token_embd_norm.bias", Present);
         if not Present then
            return;
         end if;
      end if;

      --  RWKV6 normalizes the embedding once before the first block, as
      --  Bert does, but by centring with a shift (ln0).
      if Item.Kind = Rwkv6 then
         Item.Embedding_Norm := Read_Vector ("token_embd_norm.weight", Present);
         if not Present then
            return;
         end if;
         Item.Embedding_Norm_Bias :=
           Read_Vector ("token_embd_norm.bias", Present);
         if not Present then
            return;
         end if;
      end if;

      --  Every architecture but Bert normalizes between the last layer and
      --  whatever reads it. Bert's last layer normalized what it produced.
      if Item.Kind not in Bert | Nomic_Bert | Jina_Bert_V2 then
         Item.Output_Norm := Read_Vector ("output_norm.weight", Present);
         if Present and then Item.Kind in Falcon | Phi2 | GPT2 | Starcoder2
                                        | Stablelm | Gptneox | Rwkv6
         then
            Item.Output_Norm_Bias :=
              Read_Vector ("output_norm.bias", Present);
         end if;
         if not Present then
            return;
         end if;
      end if;

      --  The per-dimension divisors, when the file carries them. Absent is
      --  not a failure: most files have none.
      declare
         Ignored : Boolean;
      begin
         Item.Rope_Factors := Read_Vector ("rope_freqs.weight", Ignored);
      end;

      --  Or LongRoPE's pair, of which the model opened past the context
      --  it was trained on reads the long one and the model opened within
      --  it the short.
      if Item.Rope_Factors = null
        and then Containers.Find_Tensor (Source, "rope_factors_long.weight")
                 /= 0
      then
         declare
            Trained : constant Natural :=
              Metadata
                (Source, Prefix (Item) & "rope.scaling.original_context_length",
                 Item.Context);
            Reach   : constant Natural :=
              (if Opened = 0 then Item.Context else Opened);
            Ignored : Boolean;
         begin
            Item.Rope_Factors :=
              Read_Vector
                ((if Reach > Trained then "rope_factors_long.weight"
                  else "rope_factors_short.weight"),
                 Ignored);
         end;
      end if;

      Item.Output := Read_Matrix ("output.weight", Present);
      if not Present and then Item.Kind in Bert | Nomic_Bert | Jina_Bert_V2 then
         --  No projection and nothing to tie one to. What this model
         --  produces is states, and the comparison against the engine is of
         --  those rather than of logits.
         Item.Output := null;
      elsif not Present then
         --  A tied model reuses the embedding table as the output projection.
         Item.Output := Item.Embeddings;
      elsif Item.Kind = Phi2 then
         Item.Output_Bias := Read_Vector ("output.bias", Present);
         if not Present then
            return;
         end if;
      end if;

      Item.Blocks := new Layer_Array (0 .. Item.Layers + Item.Next_Layers - 1);

      for Index in Item.Blocks'Range loop
         declare
            Current : Layer renames Item.Blocks (Index);

            --  Whether this block of a hybrid keeps a state: every
            --  Linear_Every-th attends in full, counting from one, and
            --  the blocks past the stack attend in full whatever their
            --  number.
            --  Jamba states which layers are Mamba and which attend, in the
            --  per-layer key-value head count: nought heads is a Mamba
            --  layer. The reference reads the same array the engine does.
            function Jamba_Mamba return Boolean is
               Value  : Long_Long_Integer := 0;
               Ignored : Model_Runner.Errors.Error_Info;
            begin
               Containers.Get_Integer_Element
                 (Source, Prefix (Item) & "attention.head_count_kv",
                  Index + 1, Value, Ignored);
               return Value = 0;
            end Jamba_Mamba;

            --  LFM3 marks its convolution layers the same way.
            Is_Linear : constant Boolean :=
              Item.Kind in Mamba | Mamba2 | Rwkv6
              or else (Item.Kind in Jamba | Lfm3 and then Jamba_Mamba)
              or else (Item.Kind in Qwen35 | Qwen35_MoE
                       and then Index < Item.Layers
                       and then (Index + 1) mod Item.Linear_Every /= 0);
         begin
            Current.Linear := Is_Linear;
            --  Every architecture but Bert normalizes on the way into the
            --  block; Bert's two normalizations are on the way out of its
            --  two sublayers and are read below.
            if Item.Kind not in Bert | Nomic_Bert | Jina_Bert_V2 | Olmo2 then
               Current.Attention_Norm :=
                 Read_Vector (Layer_Name (Index, "attn_norm.weight"), Present);
               if not Present then
                  return;
               end if;
            end if;

            if Item.Kind in Bert | Nomic_Bert | Jina_Bert_V2 then
               Current.Post_Attention_Norm :=
                 Read_Vector
                   (Layer_Name (Index, "attn_output_norm.weight"), Present);
               if not Present then
                  return;
               end if;

               Current.Post_Attention_Norm_Bias :=
                 Read_Vector
                   (Layer_Name (Index, "attn_output_norm.bias"), Present);
               if not Present then
                  return;
               end if;

               Current.Post_Feed_Norm :=
                 Read_Vector
                   (Layer_Name (Index, "layer_output_norm.weight"), Present);
               if not Present then
                  return;
               end if;

               Current.Post_Feed_Norm_Bias :=
                 Read_Vector
                   (Layer_Name (Index, "layer_output_norm.bias"), Present);
               if not Present then
                  return;
               end if;
            end if;

            --  Gemma2's two extra normalizations, required where the
            --  architecture states them.
            if Item.Kind in Falcon | Phi2 | GPT2 | Starcoder2 | Stablelm
                           | Gptneox | Rwkv6
            then
               Current.Attention_Norm_Bias :=
                 Read_Vector (Layer_Name (Index, "attn_norm.bias"), Present);
               if not Present then
                  return;
               end if;
            end if;

            if Item.Kind = Falcon
              and then Containers.Find_Tensor
                         (Source, Layer_Name (Index, "attn_norm_2.weight"))
                       /= 0
            then
               Current.Second_Attention_Norm :=
                 Read_Vector (Layer_Name (Index, "attn_norm_2.weight"),
                              Present);
               if not Present then
                  return;
               end if;
               Current.Second_Attention_Norm_Bias :=
                 Read_Vector (Layer_Name (Index, "attn_norm_2.bias"),
                              Present);
               if not Present then
                  return;
               end if;
            end if;

            if Item.Kind in Gemma2 | Gemma3 | Olmo2 | Glm4 | Lfm3 then
               Current.Post_Attention_Norm :=
                 Read_Vector
                   (Layer_Name (Index, "post_attention_norm.weight"),
                    Present);
               if not Present then
                  return;
               end if;

               Current.Post_Feed_Norm :=
                 Read_Vector
                   (Layer_Name (Index, "post_ffw_norm.weight"), Present);
               if not Present then
                  return;
               end if;
            end if;

            --  A linear block's own tensors, and none of attention's.
            if Is_Linear and then Item.Kind = Rwkv6 then
               --  RWKV6's second normalization and the two mixes' matrices
               --  and vectors. ln1 was read above; the eight wide matrices,
               --  the four low projections and the interpolation matrix, and
               --  the vectors the products do not touch.
               declare
                  procedure M (Name : String; Into : out Matrix_Access) is
                  begin
                     if Present then
                        Into := Read_Matrix (Layer_Name (Index, Name), Present);
                     end if;
                  end M;
                  procedure V (Name : String; Into : out Vector_Access) is
                  begin
                     if Present then
                        Into := Read_Vector (Layer_Name (Index, Name), Present);
                     end if;
                  end V;
               begin
                  Current.Second_Attention_Norm :=
                    Read_Vector
                      (Layer_Name (Index, "attn_norm_2.weight"), Present);
                  V ("attn_norm_2.bias", Current.Second_Attention_Norm_Bias);
                  M ("time_mix_receptance.weight", Current.Rwkv_R);
                  M ("time_mix_key.weight", Current.Rwkv_K);
                  M ("time_mix_value.weight", Current.Rwkv_V);
                  M ("time_mix_gate.weight", Current.Rwkv_G);
                  M ("time_mix_output.weight", Current.Rwkv_TM_Out);
                  M ("channel_mix_key.weight", Current.Rwkv_CM_K);
                  M ("channel_mix_value.weight", Current.Rwkv_CM_V);
                  M ("channel_mix_receptance.weight", Current.Rwkv_CM_R);
                  M ("time_mix_w1.weight", Current.Rwkv_TM_W1);
                  M ("time_mix_w2.weight", Current.Rwkv_TM_W2);
                  M ("time_mix_decay_w1.weight", Current.Rwkv_Decay_W1);
                  M ("time_mix_decay_w2.weight", Current.Rwkv_Decay_W2);
                  M ("time_mix_lerp_fused.weight", Current.Rwkv_Lerp_F);
                  V ("time_mix_lerp_x.weight", Current.Rwkv_Lerp_X);
                  V ("time_mix_first.weight", Current.Rwkv_First);
                  V ("time_mix_decay.weight", Current.Rwkv_Decay);
                  V ("time_mix_ln.weight", Current.Rwkv_TM_LN);
                  V ("time_mix_ln.bias", Current.Rwkv_TM_LN_Bias);
                  V ("channel_mix_lerp_k.weight", Current.Rwkv_CM_Lerp_K);
                  V ("channel_mix_lerp_r.weight", Current.Rwkv_CM_Lerp_R);
                  if not Present then
                     return;
                  end if;
               end;
            elsif Is_Linear and then Item.Kind = Mamba2 then
               --  Mamba2's one projection in, the convolution over the
               --  activation and B and C, the per-head A, D and step bias,
               --  the gated normalization and the projection out. No ssm_x
               --  or ssm_dt: B, C and the step come out of the split.
               Current.Ssm_In :=
                 Read_Matrix (Layer_Name (Index, "ssm_in.weight"), Present);
               if not Present then
                  return;
               end if;
               Current.Conv :=
                 Read_Matrix (Layer_Name (Index, "ssm_conv1d.weight"), Present);
               if not Present then
                  return;
               end if;
               Current.Conv_Bias :=
                 Read_Vector (Layer_Name (Index, "ssm_conv1d.bias"), Present);
               if not Present then
                  return;
               end if;
               Current.A_Log :=
                 Read_Vector (Layer_Name (Index, "ssm_a"), Present);
               if not Present then
                  return;
               end if;
               Current.Ssm_D :=
                 Read_Vector (Layer_Name (Index, "ssm_d"), Present);
               if not Present then
                  return;
               end if;
               Current.DT_Bias :=
                 Read_Vector (Layer_Name (Index, "ssm_dt.bias"), Present);
               if not Present then
                  return;
               end if;
               Current.State_Norm :=
                 Read_Vector (Layer_Name (Index, "ssm_norm.weight"), Present);
               if not Present then
                  return;
               end if;
               Current.Linear_Out :=
                 Read_Matrix (Layer_Name (Index, "ssm_out.weight"), Present);
               if not Present then
                  return;
               end if;
            elsif Is_Linear and then Item.Kind in Mamba | Jamba then
               Current.Ssm_In :=
                 Read_Matrix (Layer_Name (Index, "ssm_in.weight"), Present);
               if not Present then
                  return;
               end if;
               Current.Conv :=
                 Read_Matrix (Layer_Name (Index, "ssm_conv1d.weight"), Present);
               if not Present then
                  return;
               end if;
               Current.Conv_Bias :=
                 Read_Vector (Layer_Name (Index, "ssm_conv1d.bias"), Present);
               if not Present then
                  return;
               end if;
               Current.Ssm_X :=
                 Read_Matrix (Layer_Name (Index, "ssm_x.weight"), Present);
               if not Present then
                  return;
               end if;

               --  Jamba's three normalizations of the ssm_x slices.
               if Item.Kind = Jamba then
                  Current.Ssm_Dt_Norm :=
                    Read_Vector
                      (Layer_Name (Index, "ssm_dt_norm.weight"), Present);
                  if Present then
                     Current.Ssm_B_Norm :=
                       Read_Vector
                         (Layer_Name (Index, "ssm_b_norm.weight"), Present);
                  end if;
                  if Present then
                     Current.Ssm_C_Norm :=
                       Read_Vector
                         (Layer_Name (Index, "ssm_c_norm.weight"), Present);
                  end if;
                  if not Present then
                     return;
                  end if;
               end if;

               Current.Ssm_Dt :=
                 Read_Matrix (Layer_Name (Index, "ssm_dt.weight"), Present);
               if not Present then
                  return;
               end if;
               Current.DT_Bias :=
                 Read_Vector (Layer_Name (Index, "ssm_dt.bias"), Present);
               if not Present then
                  return;
               end if;
               Current.Ssm_A :=
                 Read_Matrix (Layer_Name (Index, "ssm_a"), Present);
               if not Present then
                  return;
               end if;
               Current.Ssm_D :=
                 Read_Vector (Layer_Name (Index, "ssm_d"), Present);
               if not Present then
                  return;
               end if;
               Current.Linear_Out :=
                 Read_Matrix (Layer_Name (Index, "ssm_out.weight"), Present);
               if not Present then
                  return;
               end if;
            elsif Is_Linear and then Item.Kind = Lfm3 then
               --  LFM3's gated short convolution: one projection in to B,
               --  C and x end to end, the taps a channel, and the way
               --  back. No bias on the convolution.
               Current.Mix :=
                 Read_Matrix
                   (Layer_Name (Index, "shortconv.in_proj.weight"), Present);
               if not Present then
                  return;
               end if;
               Current.Conv :=
                 Read_Matrix
                   (Layer_Name (Index, "shortconv.conv.weight"), Present);
               if not Present then
                  return;
               end if;
               Current.Linear_Out :=
                 Read_Matrix
                   (Layer_Name (Index, "shortconv.out_proj.weight"), Present);
               if not Present then
                  return;
               end if;

               if Current.Mix'Length (1) /= 3 * Item.Embedding
                 or else Current.Mix'Length (2) /= Item.Embedding
                 or else Current.Conv'Length (1) /= Item.Embedding
                 or else Current.Conv'Length (2) /= Item.Conv_Taps
                 or else Current.Linear_Out'Length (1) /= Item.Embedding
                 or else Current.Linear_Out'Length (2) /= Item.Embedding
               then
                  return;
               end if;
            elsif Is_Linear then
               Current.Mix :=
                 Read_Matrix (Layer_Name (Index, "attn_qkv.weight"), Present);
               if not Present then
                  return;
               end if;
               Current.Z_Gate :=
                 Read_Matrix (Layer_Name (Index, "attn_gate.weight"), Present);
               if not Present then
                  return;
               end if;
               Current.Alpha :=
                 Read_Matrix (Layer_Name (Index, "ssm_alpha.weight"), Present);
               if not Present then
                  return;
               end if;
               Current.Beta :=
                 Read_Matrix (Layer_Name (Index, "ssm_beta.weight"), Present);
               if not Present then
                  return;
               end if;
               Current.A_Log :=
                 Read_Vector (Layer_Name (Index, "ssm_a"), Present);
               if not Present then
                  return;
               end if;
               Current.DT_Bias :=
                 Read_Vector (Layer_Name (Index, "ssm_dt.bias"), Present);
               if not Present then
                  return;
               end if;
               Current.Conv :=
                 Read_Matrix (Layer_Name (Index, "ssm_conv1d.weight"), Present);
               if not Present then
                  return;
               end if;
               Current.State_Norm :=
                 Read_Vector (Layer_Name (Index, "ssm_norm.weight"), Present);
               if not Present then
                  return;
               end if;
               Current.Linear_Out :=
                 Read_Matrix (Layer_Name (Index, "ssm_out.weight"), Present);
               if not Present then
                  return;
               end if;

               --  The shapes the file has to have, checked here because
               --  the loops below index by them: the projection over the
               --  three at once, the gate over the values, the decay and
               --  the rate a value head, the taps a channel.
               declare
                  Keys_Wide : constant Natural :=
                    Item.Key_Heads * Item.State_Size;
                  Vals_Wide : constant Natural :=
                    Item.Value_Heads * Item.State_Size;
                  Mix_Wide  : constant Natural := 2 * Keys_Wide + Vals_Wide;
               begin
                  if Current.Mix'Length (1) /= Mix_Wide
                    or else Current.Mix'Length (2) /= Item.Embedding
                    or else Current.Z_Gate'Length (1) /= Vals_Wide
                    or else Current.Alpha'Length (1) /= Item.Value_Heads
                    or else Current.Beta'Length (1) /= Item.Value_Heads
                    or else Current.A_Log'Length /= Item.Value_Heads
                    or else Current.DT_Bias'Length /= Item.Value_Heads
                    or else Current.Conv'Length (1) /= Mix_Wide
                    or else Current.Conv'Length (2) /= Item.Conv_Taps
                    or else Current.State_Norm'Length /= Item.State_Size
                    or else Current.Linear_Out'Length (1) /= Item.Embedding
                    or else Current.Linear_Out'Length (2) /= Vals_Wide
                  then
                     return;
                  end if;
               end;
            end if;

            --  Phi3's three attention projections come out of one tensor,
            --  in the order the rows are written: queries, keys, values.
            if Item.Kind = Deepseek2 then
               --  DeepSeek's latent projections, all read here: the query
               --  through a latent and a norm or straight, then the shared
               --  key-value latent, its norm, and the up projection.
               if Item.Q_Lora_Rank > 0 then
                  Current.Q_A :=
                    Read_Matrix (Layer_Name (Index, "attn_q_a.weight"),
                                 Present);
                  if Present then
                     Current.Q_A_Norm :=
                       Read_Vector
                         (Layer_Name (Index, "attn_q_a_norm.weight"),
                          Present);
                  end if;
                  if Present then
                     Current.Q_B :=
                       Read_Matrix (Layer_Name (Index, "attn_q_b.weight"),
                                    Present);
                  end if;
               else
                  Current.Query :=
                    Read_Matrix (Layer_Name (Index, "attn_q.weight"),
                                 Present);
               end if;
               if Present then
                  Current.KV_A_MQA :=
                    Read_Matrix (Layer_Name (Index, "attn_kv_a_mqa.weight"),
                                 Present);
               end if;
               if Present then
                  Current.KV_A_Norm :=
                    Read_Vector (Layer_Name (Index, "attn_kv_a_norm.weight"),
                                 Present);
               end if;
               if Present then
                  Current.KV_B :=
                    Read_Matrix (Layer_Name (Index, "attn_kv_b.weight"),
                                 Present);
               end if;
            elsif Is_Linear then
               Present := True;
            elsif Item.Kind in Phi3 | Falcon | Phi2 | GPT2 | Nomic_Bert | Gptneox | Mpt
              | Chatglm
            then
               Current.Query :=
                 Read_Part (Layer_Name (Index, "attn_qkv.weight"),
                            0, Item.Heads * Item.Head_Size, Present);
            else
               Current.Query :=
                 Read_Matrix (Layer_Name (Index, "attn_q.weight"), Present);
            end if;
            if not Present then
               return;
            end if;

            if Is_Linear or else Item.Kind = Deepseek2 then
               Present := True;
            elsif Item.Kind in Phi3 | Falcon | Phi2 | GPT2 | Nomic_Bert | Gptneox | Mpt
              | Chatglm
            then
               Current.Key :=
                 Read_Part (Layer_Name (Index, "attn_qkv.weight"),
                            Item.Heads * Item.Head_Size,
                            Item.KV_Heads * Item.Head_Size, Present);
            else
               Current.Key :=
                 Read_Matrix (Layer_Name (Index, "attn_k.weight"), Present);
            end if;
            if not Present then
               return;
            end if;

            if Is_Linear or else Item.Kind = Deepseek2 then
               Present := True;
            elsif Item.Kind in Phi3 | Falcon | Phi2 | GPT2 | Nomic_Bert | Gptneox | Mpt
              | Chatglm
            then
               Current.Value :=
                 Read_Part (Layer_Name (Index, "attn_qkv.weight"),
                            (Item.Heads + Item.KV_Heads) * Item.Head_Size,
                            Item.KV_Heads * Item.Value_Size, Present);
            else
               Current.Value :=
                 Read_Matrix (Layer_Name (Index, "attn_v.weight"), Present);
            end if;
            if not Present then
               return;
            end if;

            --  The projection biases, required for the architecture that
            --  has them and absent from the one that does not.
            --  Phi2 carries the same three biases in one vector, taken at
            --  the offsets its matrices are taken at.
            if Item.Kind in Phi2 | GPT2 | Gptneox | Chatglm then
               Current.Query_Bias :=
                 Read_Vector_Part
                   (Layer_Name (Index, "attn_qkv.bias"),
                    0, Item.Heads * Item.Head_Size, Present);
               if not Present then
                  return;
               end if;

               Current.Key_Bias :=
                 Read_Vector_Part
                   (Layer_Name (Index, "attn_qkv.bias"),
                    Item.Heads * Item.Head_Size,
                    Item.KV_Heads * Item.Head_Size, Present);
               if not Present then
                  return;
               end if;

               Current.Value_Bias :=
                 Read_Vector_Part
                   (Layer_Name (Index, "attn_qkv.bias"),
                    (Item.Heads + Item.KV_Heads) * Item.Head_Size,
                    Item.KV_Heads * Item.Value_Size, Present);
               if not Present then
                  return;
               end if;
            end if;

            --  Bert biases the same three and writes them apart, as
            --  Qwen2 does.
            if Item.Kind in Qwen2 | Qwen2_VL | Bert | Jina_Bert_V2 | Glm4
                          | Starcoder2 | Stablelm | GPT_OSS
            then
               Current.Query_Bias :=
                 Read_Vector (Layer_Name (Index, "attn_q.bias"), Present);
               if not Present then
                  return;
               end if;

               Current.Key_Bias :=
                 Read_Vector (Layer_Name (Index, "attn_k.bias"), Present);
               if not Present then
                  return;
               end if;

               Current.Value_Bias :=
                 Read_Vector (Layer_Name (Index, "attn_v.bias"), Present);
               if not Present then
                  return;
               end if;
            end if;

            --  Gemma3 normalizes query and key heads as Qwen3 does. The
            --  application below is keyed on the gain being there rather
            --  than on the architecture, so loading it is all that this
            --  needs -- which is why the engine and this disagreed by two
            --  logits in three when only the engine loaded it.
            if Item.Kind in Qwen3 | Qwen3_MoE | Qwen3_VL | Gemma3 | Mellum
              or else (Item.Kind in Qwen35 | Qwen35_MoE | Lfm3
                       and then not Is_Linear)
            then
               Current.Query_Norm :=
                 Read_Vector (Layer_Name (Index, "attn_q_norm.weight"),
                              Present);
               if not Present then
                  return;
               end if;

               Current.Key_Norm :=
                 Read_Vector (Layer_Name (Index, "attn_k_norm.weight"),
                              Present);
               if not Present then
                  return;
               end if;
            end if;

            --  Command-R+ normalizes its heads under the same names, but
            --  centred and with a gain a head; so does StableLM-2-12B
            --  (stablelm.cpp: LLM_NORM, no bias). Read where present so
            --  both sizes load.
            if Item.Kind in Command_R | Stablelm
              and then Containers.Find_Tensor
                         (Source, Layer_Name (Index, "attn_q_norm.weight"))
                       /= 0
            then
               Current.Query_Head_Norm :=
                 Read_Vector (Layer_Name (Index, "attn_q_norm.weight"),
                              Present);
               if not Present then
                  return;
               end if;

               Current.Key_Head_Norm :=
                 Read_Vector (Layer_Name (Index, "attn_k_norm.weight"),
                              Present);
               if not Present then
                  return;
               end if;
            end if;

            --  The code variant of jina-bert-v2, told from the text one by
            --  its tensors: six of them, and all six once any is there.
            if Item.Kind = Jina_Bert_V2
              and then Containers.Find_Tensor
                         (Source, Layer_Name (Index, "attn_norm_2.weight"))
                       /= 0
            then
               Current.Query_Whole_Norm :=
                 Read_Vector (Layer_Name (Index, "attn_q_norm.weight"),
                              Present);
               if not Present then
                  return;
               end if;
               Current.Query_Whole_Norm_Bias :=
                 Read_Vector (Layer_Name (Index, "attn_q_norm.bias"),
                              Present);
               if not Present then
                  return;
               end if;
               Current.Key_Whole_Norm :=
                 Read_Vector (Layer_Name (Index, "attn_k_norm.weight"),
                              Present);
               if not Present then
                  return;
               end if;
               Current.Key_Whole_Norm_Bias :=
                 Read_Vector (Layer_Name (Index, "attn_k_norm.bias"),
                              Present);
               if not Present then
                  return;
               end if;
               Current.Second_Attention_Norm :=
                 Read_Vector (Layer_Name (Index, "attn_norm_2.weight"),
                              Present);
               if not Present then
                  return;
               end if;
               Current.Second_Attention_Norm_Bias :=
                 Read_Vector (Layer_Name (Index, "attn_norm_2.bias"),
                              Present);
               if not Present then
                  return;
               end if;

            elsif Item.Kind = Olmo2 then
               --  OLMo2 normalizes the whole of the query and key
               --  projections, root-mean-square and without a shift.
               Current.Query_Whole_Norm :=
                 Read_Vector (Layer_Name (Index, "attn_q_norm.weight"),
                              Present);
               if not Present then
                  return;
               end if;
               Current.Key_Whole_Norm :=
                 Read_Vector (Layer_Name (Index, "attn_k_norm.weight"),
                              Present);
               if not Present then
                  return;
               end if;

            elsif Item.Kind = Mpt
              and then Containers.Find_Tensor
                         (Source, Layer_Name (Index, "attn_q_norm.weight"))
                       /= 0
            then
               --  MPT with qk_ln (mpt.cpp): LLM_NORM over the whole of Q
               --  and of K, each with an optional shift.
               Current.Query_Whole_Norm :=
                 Read_Vector (Layer_Name (Index, "attn_q_norm.weight"),
                              Present);
               if not Present then
                  return;
               end if;
               Current.Key_Whole_Norm :=
                 Read_Vector (Layer_Name (Index, "attn_k_norm.weight"),
                              Present);
               if not Present then
                  return;
               end if;
               if Containers.Find_Tensor
                    (Source, Layer_Name (Index, "attn_q_norm.bias")) /= 0
               then
                  Current.Query_Whole_Norm_Bias :=
                    Read_Vector (Layer_Name (Index, "attn_q_norm.bias"),
                                 Present);
                  if not Present then
                     return;
                  end if;
                  Current.Key_Whole_Norm_Bias :=
                    Read_Vector (Layer_Name (Index, "attn_k_norm.bias"),
                                 Present);
                  if not Present then
                     return;
                  end if;
               end if;
            end if;

            if Is_Linear then
               Present := True;
            else
               Current.Attention_Out :=
                 Read_Matrix (Layer_Name (Index, "attn_output.weight"),
                              Present);
            end if;
            if not Present then
               return;
            end if;

            --  LFM3's gate a head, a row of the embedding's width each.
            if Item.Kind = Lfm3 and then not Is_Linear then
               Current.Head_Gate :=
                 Read_Matrix (Layer_Name (Index, "attn_gate.weight"),
                              Present);
               if not Present then
                  return;
               end if;
               if Current.Head_Gate'Length (1) /= Item.Heads
                 or else Current.Head_Gate'Length (2) /= Item.Embedding
               then
                  return;
               end if;
            end if;

            if Item.Kind in Phi2 | GPT2 | Bert | Jina_Bert_V2 | GPT_OSS
                          | Starcoder2 | Gptneox
            then
               Current.Out_Bias :=
                 Read_Vector (Layer_Name (Index, "attn_output.bias"), Present);
               if not Present then
                  return;
               end if;
            end if;

            if Item.Kind = GPT_OSS then
               Current.Sinks :=
                 Read_Vector (Layer_Name (Index, "attn_sinks.weight"),
                              Present);
               if not Present then
                  return;
               end if;
            end if;

            --  Falcon and Phi2 have one normalization a block: their
            --  feed-forward reads what attention read.
            --  Bert has none either, for the other reason: it normalizes
            --  on the way out of each sublayer rather than into it.
            --  The hybrids name the normalization before the feed-forward
            --  for what it follows rather than what it precedes: it is the
            --  same normalization in the same place.
            --  Nor Mamba, Mamba2 and RWKV6, which have no feed-forward
            --  after the block: a published file of any of them carries no
            --  ffn_norm, and reading one made this refuse it.
            if Item.Kind
                 not in Falcon | Phi2 | Bert | Nomic_Bert | Jina_Bert_V2 | Command_R
                        | Olmo2 | Mamba | Mamba2 | Rwkv6
            then
               Current.Feed_Norm :=
                 Read_Vector
                   (Layer_Name
                      (Index,
                       (if Item.Kind in Qwen35 | Qwen35_MoE | GPT_OSS
                        then "post_attention_norm.weight"
                        else "ffn_norm.weight")),
                    Present);
               if not Present then
                  return;
               end if;

               --  The shift beside it, for the architectures that centre.
               --  Optional: a file need not carry one, and this reads what
               --  is there rather than what a fixture happens to write.
               if Item.Kind in GPT2 | Starcoder2 | Stablelm | Gptneox then
                  Current.Feed_Norm_Bias :=
                    Read_Vector
                      (Layer_Name (Index, "ffn_norm.bias"), Present);
               end if;
            end if;

            if Item.Kind in Mamba | Mamba2 | Rwkv6 then
               --  No feed-forward to read: see the normalization above.
               null;
            elsif Item.Experts > 0
              and then (Item.Kind not in Jamba | Deepseek2
                        or else Containers.Find_Tensor
                                  (Source,
                                   Layer_Name (Index, "ffn_gate_inp.weight"))
                                /= 0)
            then
               Current.Router :=
                 Read_Matrix (Layer_Name (Index, "ffn_gate_inp.weight"),
                              Present);
               if not Present then
                  return;
               end if;

               declare
                  Ignored : Boolean;
               begin
                  Current.Select_Bias :=
                    Read_Vector (Layer_Name (Index, "exp_probs_b.bias"),
                                 Ignored);
               end;

               if Item.Kind = GPT_OSS then
                  Current.Router_Bias :=
                    Read_Vector (Layer_Name (Index, "ffn_gate_inp.bias"),
                                 Present);
                  if not Present then
                     return;
                  end if;

                  Current.Gate_Expert_Bias :=
                    Read_Vector (Layer_Name (Index, "ffn_gate_exps.bias"),
                                 Present);
                  if not Present then
                     return;
                  end if;

                  Current.Up_Expert_Bias :=
                    Read_Vector (Layer_Name (Index, "ffn_up_exps.bias"),
                                 Present);
                  if not Present then
                     return;
                  end if;

                  Current.Down_Expert_Bias :=
                    Read_Vector (Layer_Name (Index, "ffn_down_exps.bias"),
                                 Present);
                  if not Present then
                     return;
                  end if;
               end if;

               Current.Gate_Experts :=
                 Read_Matrix (Layer_Name (Index, "ffn_gate_exps.weight"),
                              Present);
               if not Present then
                  return;
               end if;

               Current.Up_Experts :=
                 Read_Matrix (Layer_Name (Index, "ffn_up_exps.weight"),
                              Present);
               if not Present then
                  return;
               end if;

               Current.Down_Experts :=
                 Read_Matrix (Layer_Name (Index, "ffn_down_exps.weight"),
                              Present);
               if not Present then
                  return;
               end if;

               --  The shared expert, where the mixture has one: the same
               --  gate-up-down block and the row that gates it.
               if Item.Shared_Feed > 0 then
                  Current.Shared_Gate :=
                    Read_Matrix (Layer_Name (Index, "ffn_gate_shexp.weight"),
                                 Present);
                  if not Present then
                     return;
                  end if;
                  Current.Shared_Up :=
                    Read_Matrix (Layer_Name (Index, "ffn_up_shexp.weight"),
                                 Present);
                  if not Present then
                     return;
                  end if;
                  Current.Shared_Down :=
                    Read_Matrix (Layer_Name (Index, "ffn_down_shexp.weight"),
                                 Present);
                  if not Present then
                     return;
                  end if;
                  --  The gating row, which DeepSeek2 and Granite's
                  --  mixture (granite.cpp) do not have: their shared
                  --  experts are added as they are.
                  if Item.Kind not in Deepseek2 | Granite_MoE then
                     Current.Shared_Router :=
                       Read_Vector
                         (Layer_Name (Index, "ffn_gate_inp_shexp.weight"),
                          Present);
                     if not Present then
                        return;
                     end if;
                  end if;
               end if;
            else
               if Item.Kind in Falcon | Phi2 | GPT2 | Bert | Starcoder2 | Gptneox | Mpt then
                  --  No gate at all: one projection up, a Gaussian unit,
                  --  one projection down.
                  Current.Gate := null;
                  Present := True;
               elsif Item.Kind in Phi3 | Glm4 | Chatglm then
                  Current.Gate :=
                    Read_Part (Layer_Name (Index, "ffn_up.weight"),
                               0, Item.Feed_Forward, Present);
               else
                  Current.Gate :=
                    Read_Matrix
                      (Layer_Name (Index, "ffn_gate.weight"), Present);
               end if;
               if not Present then
                  return;
               end if;

               if Item.Kind in Phi3 | Glm4 | Chatglm then
                  Current.Up :=
                    Read_Part (Layer_Name (Index, "ffn_up.weight"),
                               Item.Feed_Forward, Item.Feed_Forward, Present);
               else
                  Current.Up :=
                    Read_Matrix (Layer_Name (Index, "ffn_up.weight"), Present);
               end if;
               if not Present then
                  return;
               end if;

               Current.Down :=
                 Read_Matrix (Layer_Name (Index, "ffn_down.weight"), Present);
               if not Present then
                  return;
               end if;

               --  The one gated architecture here that shifts what it
               --  projects down, and shifts nothing else.
               if Item.Kind = Jina_Bert_V2 then
                  Current.Down_Bias :=
                    Read_Vector (Layer_Name (Index, "ffn_down.bias"), Present);
                  if not Present then
                     return;
                  end if;
               end if;

               --  A bias on each side of the block, which Phi2 has and
               --  Falcon does not.
               if Item.Kind in Phi2 | GPT2 | Bert | Starcoder2 | Gptneox then
                  Current.Up_Bias :=
                    Read_Vector (Layer_Name (Index, "ffn_up.bias"), Present);
                  if not Present then
                     return;
                  end if;

                  Current.Down_Bias :=
                    Read_Vector (Layer_Name (Index, "ffn_down.bias"), Present);
                  if not Present then
                     return;
                  end if;
               end if;
            end if;
         end;
      end loop;

      --  What the block past the stack reads besides a full attention
      --  block's own: the projection of the next token's embedding beside
      --  the state, each normalized, and the normalization of the state
      --  it hands on.
      if Item.Next_Layers > 0 then
         Item.Next_Proj :=
           Read_Matrix (Layer_Name (Item.Layers, "nextn.eh_proj.weight"),
                        Present);
         if not Present then
            return;
         end if;
         Item.Next_Enorm :=
           Read_Vector (Layer_Name (Item.Layers, "nextn.enorm.weight"),
                        Present);
         if not Present then
            return;
         end if;
         Item.Next_Hnorm :=
           Read_Vector (Layer_Name (Item.Layers, "nextn.hnorm.weight"),
                        Present);
         if not Present then
            return;
         end if;
         Item.Next_Head_Norm :=
           Read_Vector
             (Layer_Name (Item.Layers, "nextn.shared_head_norm.weight"),
              Present);
         if not Present then
            return;
         end if;
      end if;

      Item.Loaded := True;
      Ok := True;
   end Load;

   -----------
   -- Close --
   -----------

   procedure Close (Item : in out Model) is
      Tied : constant Boolean := Item.Output = Item.Embeddings;
   begin
      if Item.Blocks /= null then
         for Index in Item.Blocks'Range loop
            Free_Vector (Item.Blocks (Index).Attention_Norm);
            Free_Vector (Item.Blocks (Index).Post_Attention_Norm);
            Free_Vector (Item.Blocks (Index).Attention_Norm_Bias);
            Free_Vector (Item.Blocks (Index).Post_Feed_Norm);
            Free_Vector (Item.Blocks (Index).Post_Attention_Norm_Bias);
            Free_Vector (Item.Blocks (Index).Post_Feed_Norm_Bias);
            Free_Matrix (Item.Blocks (Index).Query);
            Free_Matrix (Item.Blocks (Index).Key);
            Free_Matrix (Item.Blocks (Index).Value);
            Free_Vector (Item.Blocks (Index).Query_Norm);
            Free_Vector (Item.Blocks (Index).Key_Norm);
            Free_Vector (Item.Blocks (Index).Query_Head_Norm);
            Free_Vector (Item.Blocks (Index).Key_Head_Norm);
            Free_Vector (Item.Blocks (Index).Query_Whole_Norm);
            Free_Vector (Item.Blocks (Index).Query_Whole_Norm_Bias);
            Free_Vector (Item.Blocks (Index).Key_Whole_Norm);
            Free_Vector (Item.Blocks (Index).Key_Whole_Norm_Bias);
            Free_Vector (Item.Blocks (Index).Second_Attention_Norm);
            Free_Vector (Item.Blocks (Index).Second_Attention_Norm_Bias);
            Free_Matrix (Item.Blocks (Index).Attention_Out);
            Free_Matrix (Item.Blocks (Index).Head_Gate);
            Free_Vector (Item.Blocks (Index).Feed_Norm);
            Free_Vector (Item.Blocks (Index).Feed_Norm_Bias);
            Free_Matrix (Item.Blocks (Index).Router);
            Free_Matrix (Item.Blocks (Index).Gate_Experts);
            Free_Matrix (Item.Blocks (Index).Up_Experts);
            Free_Matrix (Item.Blocks (Index).Down_Experts);
            Free_Matrix (Item.Blocks (Index).Shared_Gate);
            Free_Matrix (Item.Blocks (Index).Shared_Up);
            Free_Matrix (Item.Blocks (Index).Shared_Down);
            Free_Vector (Item.Blocks (Index).Shared_Router);
            Free_Matrix (Item.Blocks (Index).Gate);
            Free_Matrix (Item.Blocks (Index).Up);
            Free_Matrix (Item.Blocks (Index).Down);
            Free_Matrix (Item.Blocks (Index).Mix);
            Free_Matrix (Item.Blocks (Index).Z_Gate);
            Free_Matrix (Item.Blocks (Index).Alpha);
            Free_Matrix (Item.Blocks (Index).Beta);
            Free_Vector (Item.Blocks (Index).A_Log);
            Free_Vector (Item.Blocks (Index).DT_Bias);
            Free_Matrix (Item.Blocks (Index).Conv);
            Free_Vector (Item.Blocks (Index).State_Norm);
            Free_Matrix (Item.Blocks (Index).Linear_Out);
         end loop;
         Free_Layers (Item.Blocks);
      end if;
      Free_Matrix (Item.Next_Proj);
      Free_Vector (Item.Next_Enorm);
      Free_Vector (Item.Next_Hnorm);
      Free_Vector (Item.Next_Head_Norm);

      if not Tied then
         Free_Matrix (Item.Output);
      end if;
      Item.Output := null;

      Free_Matrix (Item.Embeddings);
      Free_Matrix (Item.Positions);
      Free_Matrix (Item.Segments);
      Free_Vector (Item.Embedding_Norm);
      Free_Vector (Item.Embedding_Norm_Bias);
      Free_Vector (Item.Output_Norm);
      Free_Vector (Item.Output_Norm_Bias);
      Free_Vector (Item.Rope_Factors);
      Item.Loaded := False;
      Item.Words := 0;
      Item.Byte_Inputs := False;
      Item.Byte_Matrices.Clear;
   end Close;

   ----------------
   -- Vocabulary --
   ----------------

   function Vocabulary (Item : Model) return Natural is (Item.Words);

   -----------
   -- Width --
   -----------

   function Width (Item : Model) return Natural is (Item.Embedding);

   --------------
   -- Evaluate --
   --------------

   --  One pass, for both of the things a caller may want out of it: the
   --  distribution after the last position, and what the model made of
   --  every position. Written once because they are one computation, and a
   --  model that has only one of them to give -- Bert has no projection at
   --  all -- would otherwise be a second forward pass to keep in step with
   --  this one.
   procedure Evaluate
     (Item        : in out Model;
      Tokens      : Token_Vector;
      Logits      : out Real_Vector;
      States      : out Real_Vector;
      Want_States : Boolean;
      Ok          : out Boolean;
      Draft_Token : Integer := -1)
   is
      Width    : constant Natural := Item.Embedding;
      KV_Width : constant Natural := Item.KV_Heads * Item.Head_Size;
      V_Width  : constant Natural := Item.KV_Heads * Item.Value_Size;
      Q_Width  : constant Natural := Item.Heads * Item.Head_Size;
      B_Width  : constant Natural := Item.Heads * Item.Value_Size;
      Steps    : constant Natural := Tokens'Length;

      --  The whole key and value history, rather than a cache with reserved
      --  and committed positions.
      type History is array (Natural range <>, Natural range <>) of Long_Float;
      type History_Access is access History;
      procedure Free_History is
        new Ada.Unchecked_Deallocation (History, History_Access);

      Keys   : History_Access := null;
      Values : History_Access := null;

      --  What a block-major pass has to hold that a token-major one did
      --  not: every position's state between blocks, and between a block's
      --  two passes its queries and the input its feed-forward reads.
      Whole   : History_Access := null;
      Queries : History_Access := null;
      Kept    : History_Access := null;

      --  What a hybrid's linear block made of each position, held for the
      --  second pass where the residual is joined and the feed-forward
      --  runs, as an attention block's blend is.
      Linear_Rows : History_Access := null;

      --  The logistic unit and the softplus, each saturating where the
      --  exponential would not be worth taking: past twenty the logistic
      --  is one to this format's precision, and softplus is its argument.
      function Logistic (Value : Long_Float) return Long_Float is
      begin
         if Value > 20.0 then
            return 1.0;
         elsif Value < -20.0 then
            return 0.0;
         else
            return 1.0 / (1.0 + Functions.Exp (-Value));
         end if;
      end Logistic;

      function Softplus (Value : Long_Float) return Long_Float is
      begin
         if Value > 20.0 then
            return Value;
         else
            return Functions.Log (1.0 + Functions.Exp (Value));
         end if;
      end Softplus;

      State  : Real_Vector (0 .. Width - 1) := [others => 0.0];
      Normed : Real_Vector (0 .. Width - 1) := [others => 0.0];

      --  What the block normalized on the way in, for the architecture whose
      --  two sublayers both read it.
      Held_Norm : Real_Vector (0 .. Width - 1) := [others => 0.0];

      --  Root-mean-square normalization with a per-element gain.
      --  The hyperbolic tangent, for the two bounds Gemma2 states.
      --
      --  Saturating past twenty rather than computing an exponential that
      --  cannot be represented, for the reason written beside the gate: the
      --  difference from one is below what this format holds well before
      --  the exponential overflows.
      function Hyperbolic (Value : Long_Float) return Long_Float is
      begin
         if Value > 20.0 then
            return 1.0;
         elsif Value < -20.0 then
            return -1.0;
         end if;

         declare
            Twice : constant Long_Float := Functions.Exp (2.0 * Value);
         begin
            return (Twice - 1.0) / (Twice + 1.0);
         end;
      end Hyperbolic;

      --  The gate this architecture was trained with, written as the two
      --  formulas rather than as a call into the engine's kernels.
      --
      --  Gemma's is the Gaussian error unit in its hyperbolic-tangent form,
      --  which is what the models were trained against; everything else here
      --  is the logistic one. They agree to about a hundredth of the input
      --  at the worst, which is near enough to look right in generated text
      --  and far enough to be a different model.
      function Gated (Value : Long_Float) return Long_Float is
         Root : constant Long_Float := 0.797_884_560_802_865_4;
         Bend : constant Long_Float := 0.044_715;
      begin
         if Item.Kind
            in Gemma | Gemma2 | Gemma3 | Falcon | Phi2 | GPT2 | Bert
               | Jina_Bert_V2 | Starcoder2 | Gptneox | Mpt
         then
            declare
               Inner : constant Long_Float :=
                 Root * (Value + Bend * Value * Value * Value);
            begin
               --  The tangent saturates, and this says so rather than
               --  computing an exponential that cannot be represented. Past
               --  about twenty the difference from one is below what this
               --  format holds, and the cubic inside makes twenty a value
               --  an ordinary activation reaches: at an input of three the
               --  argument is already four, and at eight it is over three
               --  hundred, where the exponential of twice it overflows.
               --
               --  Found by the engine and this disagreeing about Gemma by
               --  six logits, with both computing the same function for
               --  every input either of them printed. What they did not
               --  agree about was the inputs neither of them prints.
               if Inner > 20.0 then
                  return Value;
               elsif Inner < -20.0 then
                  return 0.0;
               end if;

               declare
                  Twice : constant Long_Float := Functions.Exp (2.0 * Inner);
               begin
                  return 0.5 * Value * (1.0 + (Twice - 1.0) / (Twice + 1.0));
               end;
            end;
         end if;

         return Value / (1.0 + Functions.Exp (-Value));
      end Gated;

      --  Falcon centres and biases; everything else divides by the root
      --  mean square. Written as the two formulas rather than as a flag on
      --  one of them, because they are two different normalizations that
      --  happen to agree on a vector whose mean is zero.
      procedure Normalize_Centred
        (Source : Real_Vector;
         Gain   : Real_Vector;
         Bias   : Vector_Access;
         Target : out Real_Vector)
      is
         Mean   : Long_Float := 0.0;
         Spread : Long_Float := 0.0;
      begin
         for Value of Source loop
            Mean := Mean + Value;
         end loop;
         Mean := Mean / Long_Float (Source'Length);

         for Value of Source loop
            Spread := Spread + (Value - Mean) * (Value - Mean);
         end loop;
         Spread := Spread / Long_Float (Source'Length) + Item.Epsilon;

         declare
            Scale : constant Long_Float :=
              (if Spread > 0.0 then 1.0 / Functions.Sqrt (Spread) else 1.0);
         begin
            for Index in Source'Range loop
               Target (Index) :=
                 (Source (Index) - Mean) * Scale * Gain (Index)
                 + (if Bias = null then 0.0
                    else Bias (Bias'First + Index - Source'First));
            end loop;
         end;
      end Normalize_Centred;

      procedure Normalize
        (Source : Real_Vector;
         Gain   : Real_Vector;
         Target : out Real_Vector)
      is
         Total : Long_Float := 0.0;
      begin
         for Index in Source'Range loop
            Total := Total + Source (Index) * Source (Index);
         end loop;

         declare
            Scale : constant Long_Float :=
              1.0 / Functions.Sqrt
                      (Total / Long_Float (Source'Length) + Item.Epsilon);

         begin
            --  The gain as the file stores it, for every architecture.
            --  Gemma trains its gains around zero and adds one at the
            --  point of use, and this used to add that one here as the
            --  architecture states it -- but the converter that writes a
            --  Gemma file has already added it to every norm weight, so
            --  the addition here made the gain two plus the weight. The
            --  engine had the same belief, which is why crossing the two
            --  found nothing: what tells them apart from the published
            --  runtime is the file, which neither of them was asked about.
            for Index in Source'Range loop
               Target (Index) := Source (Index) * Scale * Gain (Index);
            end loop;
         end;
      end Normalize;

      --  The input rounding belongs to the matrix's file format, not its
      --  architecture or dimensions alone: an LFM3 head gate remains F32.
      function Matrix_Input (Weight : Matrix_Access; Input : Real_Vector) return Real_Vector is
         type Stored is digits 6;
         for Stored'Size use 32;
         Rounded : Real_Vector (Input'Range) := Input;
      begin
         if not Item.Byte_Inputs
           or else not (for some Matrix of Item.Byte_Matrices => Matrix = Weight)
         then
            return Rounded;
         end if;
         for Block in 0 .. Input'Length / 32 - 1 loop
            declare
               First : constant Natural := Input'First + 32 * Block;
               Peak : Stored := 0.0;
               Scale, Inverse : Stored;
            begin
               for Index in First .. First + 31 loop
                  Peak := Stored'Max (Peak, abs Stored (Input (Index)));
               end loop;
               Scale := Peak / 127.0;
               Inverse := (if Scale > 0.0 then 1.0 / Scale else 0.0);
               for Index in First .. First + 31 loop
                  declare
                     Step : constant Stored := Stored'Rounding (Stored (Input (Index)) * Inverse);
                     Code : constant Integer := Integer'Max (-127, Integer'Min (127, Integer (Step)));
                  begin
                     Rounded (Index) := Long_Float (Scale) * Long_Float (Code);
                  end;
               end loop;
            end;
         end loop;
         return Rounded;
      end Matrix_Input;

      --  Matrix-vector product, one row at a time.
      procedure Project
        (Weight : Matrix_Access;
         Input  : Real_Vector;
         Target : out Real_Vector)
      is
         Vector : constant Real_Vector := Matrix_Input (Weight, Input);
      begin
         for Row in Weight'Range (1) loop
            declare
               Total : Long_Float := 0.0;
            begin
               for Column in Weight'Range (2) loop
                  Total := Total + Weight (Row, Column) * Vector (Column);
               end loop;
               Target (Row) := Total;
            end;
         end loop;
      end Project;

      --  The same product over a band of rows starting at First, which is
      --  how one expert is reached inside the stack the file writes.
      procedure Project_Rows
        (Weight : Matrix_Access;
         First  : Natural;
         Input  : Real_Vector;
         Target : out Real_Vector)
      is
         Vector : constant Real_Vector := Matrix_Input (Weight, Input);
      begin
         for Row in Target'Range loop
            declare
               Total : Long_Float := 0.0;
            begin
               for Column in Weight'Range (2) loop
                  Total := Total
                    + Weight (First + Row, Column) * Vector (Column);
               end loop;
               Target (Row) := Total;
            end;
         end loop;
      end Project_Rows;

      --  Rotary encoding over the leading Rotary elements of each head.
      --  Root-mean-square normalization of each head of a projection,
      --  against itself, with one gain per element of a head.
      procedure Normalize_Heads
        (Vector : in out Real_Vector;
         Heads  : Natural;
         Width  : Natural;
         Gain   : Real_Vector)
      is
      begin
         for Head in 0 .. Heads - 1 loop
            declare
               Origin : constant Natural := Vector'First + Head * Width;
               Total  : Long_Float := 0.0;
               Factor : Long_Float;
            begin
               for Index in 0 .. Width - 1 loop
                  Total := Total
                    + Vector (Origin + Index) * Vector (Origin + Index);
               end loop;

               Factor :=
                 1.0 / Functions.Sqrt (Total / Long_Float (Width)
                                       + Item.Epsilon);

               for Index in 0 .. Width - 1 loop
                  Vector (Origin + Index) :=
                    Vector (Origin + Index) * Factor
                    * Gain (Gain'First + Index);
               end loop;
            end;
         end loop;
      end Normalize_Heads;

      --  Command-R+ normalizes each head centred rather than by the root
      --  mean square, and with a gain a head rather than one shared across
      --  them: the mean subtracted, the spread from that mean, and the
      --  head's own slice of the gain. Written out separately so it is
      --  arrived at rather than inherited.
      procedure Normalize_Heads_Centred
        (Vector : in out Real_Vector;
         Heads  : Natural;
         Width  : Natural;
         Gain   : Real_Vector)
      is
      begin
         for Head in 0 .. Heads - 1 loop
            declare
               Origin : constant Natural := Vector'First + Head * Width;
               Mean   : Long_Float := 0.0;
               Spread : Long_Float := 0.0;
               Factor : Long_Float;
            begin
               for Index in 0 .. Width - 1 loop
                  Mean := Mean + Vector (Origin + Index);
               end loop;
               Mean := Mean / Long_Float (Width);

               for Index in 0 .. Width - 1 loop
                  Spread := Spread
                    + (Vector (Origin + Index) - Mean)
                      * (Vector (Origin + Index) - Mean);
               end loop;

               Factor :=
                 1.0 / Functions.Sqrt
                         (Spread / Long_Float (Width) + Item.Epsilon);

               for Index in 0 .. Width - 1 loop
                  Vector (Origin + Index) :=
                    (Vector (Origin + Index) - Mean) * Factor
                    * Gain (Gain'First + Head * Width + Index);
               end loop;
            end;
         end loop;
      end Normalize_Heads_Centred;

      --  Where a pair sits in the band Yarn mixes across: one where the
      --  angle is kept as trained, zero where it is fully stretched.
      --
      --  The band's edges are worked out from the base the layer turns on,
      --  not from the model's, because they are the dimensions that turn a
      --  given number of times over the trained context and that depends on
      --  the base being used. Gemma3 is the first architecture here where
      --  the two differ; the engine passes one base into its kernel and
      --  uses it throughout, and this used the model's for the edges and
      --  the layer's for the frequency, which disagreed on eight logits of
      --  a stretched fixture.
      function Ramp (Pair : Long_Float; Base : Long_Float)
                     return Long_Float is
         --  The dimension that turns Turns times over the trained context.
         function Edge (Turns : Long_Float) return Long_Float is
           (Long_Float (Item.Rotary)
            * Functions.Log
                (Long_Float (Item.Trained) / (Turns * 2.0 * Ada.Numerics.Pi))
            / (2.0 * Functions.Log (Base)));

         Low  : constant Long_Float :=
           Long_Float'Max (0.0, Long_Float'Floor (Edge (Item.Beta_Fast)));
         High : constant Long_Float :=
           Long_Float'Min
             (Long_Float (Item.Rotary / 2 - 1),
              Long_Float'Ceiling (Edge (Item.Beta_Slow)));
      begin
         return Long_Float'Max
           (0.0,
            Long_Float'Min
              (1.0,
               1.0 - (Pair - Low) / Long_Float'Max (0.001, High - Low)));
      end Ramp;

      procedure Rotate
        (Vector   : in out Real_Vector;
         Heads    : Natural;
         Position : Natural;

         --  Which layer is turning, because Gemma3's windowed layers turn
         --  on a base of their own.
         Layer    : Natural;

         --  Where in a head the rotated slice begins. Nought for every
         --  architecture that rotates the head from its first element;
         --  DeepSeek rotates the trailing slice a head, past the part that
         --  is not rotated, so it turns from there.
         Offset   : Natural := 0)
      is
      begin
         for Head in 0 .. Heads - 1 loop
            for Pair in 0 .. Item.Rotary / 2 - 1 loop
               declare
                  --  LFM3's table is its full layers': a windowed layer
                  --  turns every pair as plainly trained.
                  Divisor : constant Long_Float :=
                    (if Item.Kind = Lfm3 and then Windowed (Item, Layer)
                     then 1.0
                     elsif Item.Rope_Factors /= null
                       and then Item.Rope_Factors'Length = Item.Rotary / 2
                     then Item.Rope_Factors (Item.Rope_Factors'First + Pair)
                     else 1.0);

                  --  The base this layer turns on. Gemma3 gives its
                  --  windowed layers one of their own -- a small base for a
                  --  layer that looks a few positions back -- and the layer
                  --  that sees everything turns on the model's.
                  Base : constant Long_Float :=
                    (if Item.Local_Base > 0.0 and then Windowed (Item, Layer)
                     then Item.Local_Base
                     else Item.Rope_Base);

                  Frequency : constant Long_Float :=
                    1.0 / Functions."**"
                            (Base,
                             2.0 * Long_Float (Pair)
                             / Long_Float (Item.Rotary))
                    / Divisor;

                  --  Whether this layer is a windowed one of Gemma3's,
                  --  which the file's stretch does not reach: the factor a
                  --  Gemma 3 states is for the layers that see the whole
                  --  context, and a windowed layer turns as it was trained.
                  --  The other family that windows on a base of its own,
                  --  GPT-OSS, stretches every layer; LFM3's windowed
                  --  layers turn as trained, as llama.cpp's do.
                  Unstretched : constant Boolean :=
                    Item.Kind in Gemma3 | Olmo2 | Mellum | Lfm3
                    and then Windowed (Item, Layer);

                  --  The angle as trained, and the angle the model's factor
                  --  stretches it to.
                  Trained_Angle : constant Long_Float :=
                    Long_Float (Position) * Frequency;
                  Stretched : constant Long_Float :=
                    (if Unstretched then Trained_Angle
                     else Item.Frequency * Trained_Angle);

                  --  Yarn keeps the fast dimensions as trained and stretches
                  --  the slow ones, mixing across the band between them. The
                  --  band's edges are the dimensions that turn Beta_Fast and
                  --  Beta_Slow times over the context the model was trained
                  --  on, which is what solving the frequency for the
                  --  dimension gives.
                  Mixed : constant Long_Float :=
                    (if Item.Stretch /= Yarn or else Unstretched then 0.0
                     else Ramp (Long_Float (Pair), Base));

                  Angle : constant Long_Float :=
                    (if Item.Stretch = Yarn and then not Unstretched
                     then Stretched * (1.0 - Mixed) + Trained_Angle * Mixed
                     else Stretched);

                  --  And it scales what comes out, because interpolating
                  --  angles brings the scores they produce together.
                  --  DeepSeek2 keeps the file's attenuation as it is and
                  --  puts its YaRN factor on the scores instead.
                  --  Any other stretch, or none, still takes the file's
                  --  own multiplier: LongRoPE states one.
                  Size : constant Long_Float :=
                    (if Unstretched then 1.0
                     elsif Item.Stretch = Yarn
                     then (if Item.Kind = Deepseek2 then Item.Attenuation
                           else Item.Attenuation
                                * (1.0 + 0.1 * Functions.Log
                                                 (1.0 / Item.Frequency)))
                     else Item.Attenuation);
                  --  Llama pairs an element with its neighbour; Qwen2
                  --  pairs it with the one half a rotation later. Written
                  --  out here rather than shared with the engine: the point
                  --  of this implementation is to be arrived at separately,
                  --  and a shared rotation would agree with itself.
                  Even  : constant Natural :=
                    (if Item.Kind in Llama | Granite | Granite_MoE | Glm4 | Internlm2 | Chatglm
                        | Command_R
                        | Baichuan | Deepseek2
                       and then not Item.Split_Pairs
                     then Head * Item.Head_Size + Offset + 2 * Pair
                     else Head * Item.Head_Size + Offset + Pair);
                  Odd   : constant Natural :=
                    (if Item.Kind in Llama | Granite | Granite_MoE | Glm4 | Internlm2 | Chatglm
                        | Command_R
                        | Baichuan | Deepseek2
                       and then not Item.Split_Pairs
                     then Even + 1
                     else Even + Item.Rotary / 2);
                  Left  : constant Long_Float := Vector (Even);
                  Right : constant Long_Float := Vector (Odd);
               begin
                  Vector (Even) :=
                    (Left * Functions.Cos (Angle)
                     - Right * Functions.Sin (Angle)) * Size;
                  Vector (Odd) :=
                    (Left * Functions.Sin (Angle)
                     + Right * Functions.Cos (Angle)) * Size;
               end;
            end loop;
         end loop;
      end Rotate;

      --  The feed-forward of a block, dense or a mixture, over what the
      --  block normalized for it and back into the same vector. Factored
      --  out of the second pass so that the block past the stack, which
      --  is a full attention block with a feed-forward of its own, can
      --  take it too.
      procedure Feed_Forward (Current : Layer; Normed : in out Real_Vector);

      procedure Feed_Forward (Current : Layer; Normed : in out Real_Vector)
      is
      begin
         if Current.Router /= null then
            --  A mixture: the router scores the experts, the softmax
            --  turns the scores into shares, the highest few are kept
            --  and their shares put back on a scale of one, and each
            --  of them runs the block a dense model has one of.
            declare
               Width_Feed : constant Natural := Item.Expert_Feed;

               Scores : Real_Vector (0 .. Item.Experts - 1) :=
                 [others => 0.0];
               Taken  : array (0 .. Item.Experts - 1) of Boolean :=
                 [others => False];
               Picked : array (0 .. Item.Experts_Used - 1) of Natural :=
                 [others => 0];
               Share  : array (0 .. Item.Experts_Used - 1) of Long_Float
                 := [others => 0.0];

               Input  : constant Real_Vector := Normed;
               Sum    : Real_Vector (0 .. Width - 1) := [others => 0.0];

               Largest, Total : Long_Float;
            begin
               Project (Current.Router, Input, Scores);

               if Current.Router_Bias /= null then
                  for Index in Scores'Range loop
                     Scores (Index) := Scores (Index)
                       + Current.Router_Bias.all (Index);
                  end loop;
               end if;

               --  The logistic of each score where the file names that gate,
               --  and a softmax over every expert otherwise.
               if Item.Sigmoid_Gate then
                  for Index in Scores'Range loop
                     Scores (Index) := Logistic (Scores (Index));
                  end loop;
               else
                  Largest := Scores (0);
                  for Index in Scores'Range loop
                     if Scores (Index) > Largest then
                        Largest := Scores (Index);
                     end if;
                  end loop;

                  Total := 0.0;
                  for Index in Scores'Range loop
                     Scores (Index) := Functions.Exp (Scores (Index)
                                                      - Largest);
                     Total := Total + Scores (Index);
                  end loop;
                  for Index in Scores'Range loop
                     Scores (Index) := Scores (Index) / Total;
                  end loop;
               end if;

               --  Within groups, where the file says so: a group is worth
               --  the two best of its experts as they are chosen, the
               --  best few groups are kept, and every expert of the rest
               --  is out of the running. Written as the DeepSeek-V3
               --  reference writes it: a group's members sorted, the top
               --  two summed; the groups sorted, the top few kept.
               if Item.Expert_Groups > 1
                 and then Item.Expert_Groups_Used < Item.Expert_Groups
               then
                  declare
                     Per    : constant Natural :=
                       Item.Experts / Item.Expert_Groups;
                     Worth  : array (0 .. Item.Expert_Groups - 1) of Long_Float;
                     Order  : array (0 .. Item.Expert_Groups - 1) of Natural;
                     Moving : Natural;

                     function Chosen_By (Index : Natural) return Long_Float
                     is (Scores (Index)
                         + (if Current.Select_Bias = null then 0.0
                            else Current.Select_Bias.all (Index)));
                  begin
                     for Group in Worth'Range loop
                        declare
                           Members : array (0 .. Per - 1) of Long_Float;
                           Held    : Long_Float;
                        begin
                           for Member in Members'Range loop
                              Members (Member) := Chosen_By (Group * Per + Member);
                           end loop;
                           --  Descending, by insertion.
                           for I in 1 .. Per - 1 loop
                              Held := Members (I);
                              Moving := I;
                              while Moving > 0 and then Members (Moving - 1) < Held loop
                                 Members (Moving) := Members (Moving - 1);
                                 Moving := Moving - 1;
                              end loop;
                              Members (Moving) := Held;
                           end loop;
                           Worth (Group) := Members (0) + Members (1);
                        end;
                        Order (Group) := Group;
                     end loop;

                     --  Best first, a stable sort, so equal groups keep the
                     --  lower number first.
                     for I in 1 .. Order'Last loop
                        Moving := I;
                        while Moving > 0
                          and then Worth (Order (Moving - 1)) < Worth (Order (Moving))
                        loop
                           declare
                              Swap : constant Natural := Order (Moving);
                           begin
                              Order (Moving) := Order (Moving - 1);
                              Order (Moving - 1) := Swap;
                           end;
                           Moving := Moving - 1;
                        end loop;
                     end loop;

                     for Place in Item.Expert_Groups_Used .. Order'Last loop
                        for Member in 0 .. Per - 1 loop
                           Taken (Order (Place) * Per + Member) := True;
                        end loop;
                     end loop;
                  end;
               end if;

               --  The highest few, ties going to the lower-numbered
               --  expert; chosen with the selection bias where the layer
               --  carries one, and weighted without it.
               Total := 0.0;
               for Slot in Picked'Range loop
                  declare
                     Best : Integer := -1;

                     function Chosen_By (Index : Natural) return Long_Float
                     is (Scores (Index)
                         + (if Current.Select_Bias = null then 0.0
                            else Current.Select_Bias.all (Index)));
                  begin
                     for Index in Scores'Range loop
                        if not Taken (Index)
                          and then (Best < 0
                                    or else Chosen_By (Index)
                                            > Chosen_By (Best))
                        then
                           Best := Index;
                        end if;
                     end loop;

                     Taken (Best) := True;
                     Picked (Slot) := Best;
                     Share (Slot) := Scores (Best);
                     Total := Total + Share (Slot);
                  end;
               end loop;

               --  The highest few put back on a scale of one, except where
               --  the model takes them as they are -- Jamba and DeepSeek-V2
               --  softmax over every expert and keep the few's shares
               --  without renormalizing them over the few.
               for Slot in Share'Range loop
                  Share (Slot) :=
                    (if not Item.Renormalize then Share (Slot)
                     else Share (Slot) / Total) * Item.Expert_Scale;
               end loop;

               for Slot in Picked'Range loop
                  declare
                     --  Where this expert's rows start in each stack.
                     Rows_Feed : constant Natural :=
                       Picked (Slot) * Width_Feed;
                     Rows_Down : constant Natural :=
                       Picked (Slot) * Width;

                     Gate : Real_Vector (0 .. Width_Feed - 1) :=
                       [others => 0.0];
                     Up   : Real_Vector (0 .. Width_Feed - 1) :=
                       [others => 0.0];
                     Out_Row : Real_Vector (0 .. Width - 1) :=
                       [others => 0.0];
                  begin
                     Project_Rows
                       (Current.Gate_Experts, Rows_Feed, Input,
                        Gate);
                     Project_Rows
                       (Current.Up_Experts, Rows_Feed, Input, Up);

                     --  The biases, where the architecture carries
                     --  them, indexed as the weights are: one
                     --  expert's run at its own place in an array
                     --  holding every expert's.
                     if Current.Gate_Expert_Bias /= null then
                        for Index in Gate'Range loop
                           Gate (Index) := Gate (Index)
                             + Current.Gate_Expert_Bias.all
                                 (Rows_Feed + Index);
                           Up (Index) := Up (Index)
                             + Current.Up_Expert_Bias.all
                                 (Rows_Feed + Index);
                        end loop;
                     end if;

                     --  Through the same gate the dense block uses,
                     --  which is the architecture's and not a copy of
                     --  one. This was the logistic written out, and a
                     --  mixture under an architecture with a
                     --  different gate then disagreed with the engine
                     --  by two logits in three -- while every gate
                     --  either implementation printed matched, because
                     --  the dense blocks were never the ones that
                     --  differed.
                     --
                     --  GPT_OSS is the exception and cannot go
                     --  through Gated at all: it holds both
                     --  projections at a limit, takes the logistic
                     --  at a steeper slope, and adds one to the up
                     --  projection, so the gate reaches the second
                     --  vector as well as the first.
                     if Item.Kind = GPT_OSS then
                        for Index in Gate'Range loop
                           declare
                              Limit : constant Long_Float := 7.0;
                              Alpha : constant Long_Float := 1.702;

                              X : constant Long_Float :=
                                Long_Float'Min (Gate (Index), Limit);
                              Y : constant Long_Float :=
                                Long_Float'Max
                                  (-Limit,
                                   Long_Float'Min (Up (Index),
                                                   Limit));
                           begin
                              Gate (Index) :=
                                X / (1.0 + Functions.Exp (-Alpha * X))
                                * (Y + 1.0);
                           end;
                        end loop;
                     else
                        for Index in Gate'Range loop
                           Gate (Index) :=
                             Gated (Gate (Index)) * Up (Index);
                        end loop;
                     end if;

                     Project_Rows
                       (Current.Down_Experts, Rows_Down, Gate,
                        Out_Row);

                     if Current.Down_Expert_Bias /= null then
                        for Index in Out_Row'Range loop
                           Out_Row (Index) := Out_Row (Index)
                             + Current.Down_Expert_Bias.all
                                 (Rows_Down + Index);
                        end loop;
                     end if;

                     for Index in Sum'Range loop
                        Sum (Index) :=
                          Sum (Index) + Share (Slot) * Out_Row (Index);
                     end loop;
                  end;
               end loop;

               --  The shared expert, where the mixture has one: the same
               --  gate-up-down block over the whole input, scaled by the
               --  sigmoid of its own router row against the input, and
               --  added to what the chosen experts said.
               if Current.Shared_Gate /= null then
                  declare
                     S_Feed : constant Natural := Item.Shared_Feed;
                     S_Gate : Real_Vector (0 .. S_Feed - 1) :=
                       [others => 0.0];
                     S_Up   : Real_Vector (0 .. S_Feed - 1) :=
                       [others => 0.0];
                     S_Out  : Real_Vector (0 .. Width - 1) :=
                       [others => 0.0];
                     G_Sum  : Long_Float := 0.0;
                     Scale  : Long_Float;
                  begin
                     Project (Current.Shared_Gate, Input, S_Gate);
                     Project (Current.Shared_Up, Input, S_Up);
                     for Index in S_Gate'Range loop
                        S_Gate (Index) := Gated (S_Gate (Index)) * S_Up (Index);
                     end loop;
                     Project (Current.Shared_Down, S_Gate, S_Out);
                     if Current.Shared_Router = null then
                        Scale := 1.0;
                     else
                        for Index in Input'Range loop
                           G_Sum := G_Sum
                             + Input (Index) * Current.Shared_Router (Index);
                        end loop;
                        Scale := 1.0 / (1.0 + Functions.Exp (-G_Sum));
                     end if;
                     for Index in Sum'Range loop
                        Sum (Index) := Sum (Index) + Scale * S_Out (Index);
                     end loop;
                  end;
               end if;

               Normed := Sum;
            end;
         else
            declare
               Gate : Real_Vector (0 .. Item.Feed_Forward - 1) :=
                 [others => 0.0];
               Up   : Real_Vector (0 .. Item.Feed_Forward - 1) :=
                 [others => 0.0];
            begin
               --  No gate is its own arrangement, not a gate of ones:
               --  one projection up, a Gaussian unit, one down.
               if Current.Gate = null then
                  Project (Current.Up, Normed, Gate);

                  --  The bias belongs to the projection, so it is
                  --  added before the unit rather than after it.
                  if Current.Up_Bias /= null then
                     for Index in Gate'Range loop
                        Gate (Index) :=
                          Gate (Index) + Current.Up_Bias.all (Index);
                     end loop;
                  end if;

                  for Index in Gate'Range loop
                     Gate (Index) := Gated (Gate (Index));
                  end loop;
               else
                  Project (Current.Gate, Normed, Gate);
                  Project (Current.Up, Normed, Up);

                  for Index in Gate'Range loop
                     Gate (Index) := Gated (Gate (Index)) * Up (Index);
                  end loop;
               end if;

               Project (Current.Down, Gate, Normed);

               if Current.Down_Bias /= null then
                  for Index in 0 .. Width - 1 loop
                     Normed (Index) :=
                       Normed (Index) + Current.Down_Bias.all (Index);
                  end loop;
               end if;
            end;
         end if;
      end Feed_Forward;

   begin
      Ok := False;
      Logits := [others => 0.0];
      States := [others => 0.0];

      if not Item.Loaded or else Steps = 0 then
         return;
      end if;

      --  What the caller asked for has to be the size of what there is. A
      --  model with no projection has no vocabulary-sized answer, so the
      --  logits are not checked against one.
      if Want_States then
         if States'Length /= Steps * Width then
            return;
         end if;
      elsif Logits'Length /= Item.Words then
         return;
      end if;

      for Token of Tokens loop
         if Token >= Item.Words then
            return;
         end if;
      end loop;

      Keys := new History (0 .. Item.Layers * Steps - 1, 0 .. KV_Width - 1);
      Values := new History (0 .. Item.Layers * Steps - 1, 0 .. V_Width - 1);

      --  Every position's state, its queries and the normalized input its
      --  feed-forward reads, all held across the two passes a block takes.
      Whole   := new History (0 .. Steps - 1, 0 .. Width - 1);
      Queries :=
        new History
          (0 .. Steps - 1,
           0 .. (if Item.Kind in Qwen35 | Qwen35_MoE then 2 * Q_Width
                 else Q_Width) - 1);
      Linear_Rows := new History (0 .. Steps - 1, 0 .. Width - 1);
      Kept    := new History (0 .. Steps - 1, 0 .. Width - 1);

      --  Every position embedded before any block runs, because a
      --  model that attends both ways cannot be evaluated a position
      --  at a time: position zero reads the last position of the text
      --  and there is no order in which each is computed after what it
      --  reads. Block-major is the order that works for both, and for
      --  a causal model it is the same arithmetic in the same order --
      --  every key a position reads was written before it looks.
      for Step in 0 .. Steps - 1 loop
         --  Embedding lookup, scaled by what the architecture says.
         --
         --  Gemma multiplies the row by the square root of the embedding
         --  width before the first layer. Written as the square root of the
         --  width because that is what the architecture states; the engine
         --  computes the same number once per token from the same field.
         declare
            Lift : constant Long_Float :=
              (if Item.Kind in Gemma | Gemma2 | Gemma3
               then Functions.Sqrt (Long_Float (Width))
               elsif Item.Kind in Granite | Granite_MoE and then Item.Embedding_Mul /= 0.0
               then Item.Embedding_Mul
               else 1.0);
         begin
            for Index in 0 .. Width - 1 loop
               State (Index) :=
                 Item.Embeddings (Tokens (Tokens'First + Step), Index) * Lift;
            end loop;

            --  And where the token is, for the architecture that learns it.
            --  A model with a table of positions has no rotation and a model
            --  with rotation has no table, so this and Rotate below are
            --  never both at work.
            if Item.Positions /= null then
               for Index in 0 .. Width - 1 loop
                  State (Index) :=
                    State (Index) + Item.Positions (Step, Index);
               end loop;
            end if;

            --  And which segment the token belongs to, which is the first
            --  of them for every position of a text embedded here.
            if Item.Segments /= null then
               for Index in 0 .. Width - 1 loop
                  State (Index) := State (Index) + Item.Segments (0, Index);
               end loop;
            end if;

            --  Bert normalizes the sum of the three before layer zero sees
            --  it, and the normalization centres and carries a shift.
            if Item.Embedding_Norm /= null then
               declare
                  Room : Real_Vector (0 .. Width - 1) := [others => 0.0];
               begin
                  Normalize_Centred
                    (State, Item.Embedding_Norm.all,
                     Item.Embedding_Norm_Bias, Room);
                  State (0 .. Width - 1) := Room;
               end;
            end if;
         end;

         for Index in 0 .. Width - 1 loop
            Whole (Step, Index) := State (Index);
         end loop;
      end loop;

      for Block in 0 .. Item.Layers - 1 loop
         declare
            Current : Layer renames Item.Blocks (Block);
         begin
            --  A hybrid's linear block: the whole of its attention half,
            --  position by position in order, since each position's state
            --  is the one before decayed and corrected. Written out from
            --  the architecture's description -- the state S_t = a_t S_t-1
            --  + k_t u_t', with u_t = b_t (v_t - a_t S_t-1' k_t), read at
            --  the query, normalized, and gated -- one position and one
            --  head at a time over the state itself, which is the plain
            --  form the engine's chunked one unrolls.
            if Current.Linear and then Item.Kind = Rwkv6 then
               --  RWKV6's block, position by position and carrying its two
               --  token-shift slots and its linear-attention state. Two
               --  sublayers each with its own residual: a time mix where
               --  attention would be and a channel mix where the feed-forward
               --  would be, each shifted against the position before through
               --  a data-dependent interpolation. Written out independently
               --  and joined the residual way -- the block's whole output
               --  less the row it started from -- so the rescale is carried
               --  as the engine carries it.
               declare
                  RW    : constant Natural := Width;
                  Heads : constant Natural := Item.Ssm_Heads;
                  HN    : constant Natural := Item.Head_Dim;
                  D_TM  : constant Natural := Item.Mix_Extra;
                  D_Dec : constant Natural := Item.Decay_Extra;
                  Group_Eps : constant Long_Float := 64.0e-5;

                  Att_Shift : Real_Vector (0 .. RW - 1) := [others => 0.0];
                  Ffn_Shift : Real_Vector (0 .. RW - 1) := [others => 0.0];
                  S_St : Real_Vector (0 .. Heads * HN * HN - 1) :=
                    [others => 0.0];
               begin
                  for Step in 0 .. Steps - 1 loop
                     declare
                        Cur  : Real_Vector (0 .. RW - 1);
                        Sx   : Real_Vector (0 .. RW - 1);
                        Xs   : Real_Vector (0 .. RW - 1);
                        W1o  : Real_Vector (0 .. 5 * D_TM - 1);
                        Lora : Real_Vector (0 .. 5 * RW - 1);
                        Rr   : Real_Vector (0 .. RW - 1);
                        Kk   : Real_Vector (0 .. RW - 1);
                        Vv   : Real_Vector (0 .. RW - 1);
                        Gg   : Real_Vector (0 .. RW - 1);
                        Ww   : Real_Vector (0 .. RW - 1);
                        Yy   : Real_Vector (0 .. RW - 1);
                        Inp  : Real_Vector (0 .. RW - 1);
                        Cur2 : Real_Vector (0 .. RW - 1);
                        Ck   : Real_Vector (0 .. Item.Feed_Forward - 1);
                        Cr   : Real_Vector (0 .. RW - 1);
                        Cv   : Real_Vector (0 .. RW - 1);

                        procedure Stream (S_At : Natural; Into : out Real_Vector)
                        is
                        begin
                           for C in 0 .. RW - 1 loop
                              Into (C) :=
                                Cur (C)
                                + Sx (C)
                                  * (Current.Rwkv_Lerp_F (S_At, C)
                                     + Lora (S_At * RW + C));
                           end loop;
                        end Stream;
                     begin
                        for Index in 0 .. RW - 1 loop
                           State (Index) := Whole (Step, Index);
                        end loop;
                        Normalize_Centred
                          (State, Current.Attention_Norm.all,
                           Current.Attention_Norm_Bias, Cur);

                        --  === Time mix ===
                        for C in 0 .. RW - 1 loop
                           Sx (C) := Att_Shift (C) - Cur (C);
                        end loop;
                        for C in 0 .. RW - 1 loop
                           Xs (C) := Cur (C)
                             + Sx (C) * Current.Rwkv_Lerp_X (C);
                        end loop;
                        for J in 0 .. 5 * D_TM - 1 loop
                           declare
                              Acc : Long_Float := 0.0;
                           begin
                              for C in 0 .. RW - 1 loop
                                 Acc := Acc
                                   + Current.Rwkv_TM_W1 (J, C) * Xs (C);
                              end loop;
                              W1o (J) := Functions.Tanh (Acc);
                           end;
                        end loop;
                        for Str in 0 .. 4 loop
                           for Out_C in 0 .. RW - 1 loop
                              declare
                                 Acc : Long_Float := 0.0;
                              begin
                                 for K in 0 .. D_TM - 1 loop
                                    Acc := Acc
                                      + Current.Rwkv_TM_W2 (Str * RW + Out_C, K)
                                        * W1o (Str * D_TM + K);
                                 end loop;
                                 Lora (Str * RW + Out_C) := Acc;
                              end;
                           end loop;
                        end loop;

                        Stream (3, Xs);
                        Project (Current.Rwkv_R, Xs, Rr);
                        Stream (1, Xs);
                        Project (Current.Rwkv_K, Xs, Kk);
                        Stream (2, Xs);
                        Project (Current.Rwkv_V, Xs, Vv);
                        Stream (4, Xs);
                        Project (Current.Rwkv_G, Xs, Gg);

                        --  The decay a channel.
                        Stream (0, Xs);
                        declare
                           D1 : Real_Vector (0 .. D_Dec - 1);
                        begin
                           for I in 0 .. D_Dec - 1 loop
                              declare
                                 Acc : Long_Float := 0.0;
                              begin
                                 for C in 0 .. RW - 1 loop
                                    Acc := Acc
                                      + Current.Rwkv_Decay_W1 (I, C) * Xs (C);
                                 end loop;
                                 D1 (I) := Functions.Tanh (Acc);
                              end;
                           end loop;
                           for C in 0 .. RW - 1 loop
                              declare
                                 Acc : Long_Float := Current.Rwkv_Decay (C);
                              begin
                                 for I in 0 .. D_Dec - 1 loop
                                    Acc := Acc
                                      + Current.Rwkv_Decay_W2 (C, I) * D1 (I);
                                 end loop;
                                 Ww (C) :=
                                   Functions.Exp (-Functions.Exp (Acc));
                              end;
                           end loop;
                        end;

                        --  The linear-attention recurrence, a head at a time.
                        for H in 0 .. Heads - 1 loop
                           declare
                              Base : constant Natural := H * HN;
                              SB   : constant Natural := H * HN * HN;
                           begin
                              for J in 0 .. HN - 1 loop
                                 declare
                                    Acc : Long_Float := 0.0;
                                 begin
                                    for I in 0 .. HN - 1 loop
                                       declare
                                          KV : constant Long_Float :=
                                            Kk (Base + I) * Vv (Base + J);
                                          Old : constant Long_Float :=
                                            S_St (SB + I * HN + J);
                                       begin
                                          Acc := Acc
                                            + Rr (Base + I)
                                              * (Current.Rwkv_First (Base + I)
                                                 * KV + Old);
                                          S_St (SB + I * HN + J) :=
                                            Ww (Base + I) * Old + KV;
                                       end;
                                    end loop;
                                    Yy (Base + J) := Acc;
                                 end;
                              end loop;
                           end;
                        end loop;

                        --  Per-head normalization, gain and shift, then gate.
                        for H in 0 .. Heads - 1 loop
                           declare
                              Base : constant Natural := H * HN;
                              Mean : Long_Float := 0.0;
                              Var  : Long_Float := 0.0;
                              Inv  : Long_Float;
                           begin
                              for I in 0 .. HN - 1 loop
                                 Mean := Mean + Yy (Base + I);
                              end loop;
                              Mean := Mean / Long_Float (HN);
                              for I in 0 .. HN - 1 loop
                                 Var := Var
                                   + (Yy (Base + I) - Mean)
                                     * (Yy (Base + I) - Mean);
                              end loop;
                              Inv := 1.0
                                / Functions.Sqrt (Var / Long_Float (HN)
                                                  + Group_Eps);
                              for I in 0 .. HN - 1 loop
                                 Yy (Base + I) :=
                                   (Yy (Base + I) - Mean) * Inv
                                   * Current.Rwkv_TM_LN (Base + I)
                                   + Current.Rwkv_TM_LN_Bias (Base + I);
                              end loop;
                           end;
                        end loop;
                        for C in 0 .. RW - 1 loop
                           Yy (C) := Yy (C) * (Gg (C) * Logistic (Gg (C)));
                        end loop;

                        Project (Current.Rwkv_TM_Out, Yy, Cr);
                        for C in 0 .. RW - 1 loop
                           Inp (C) := Cr (C) + Whole (Step, C);
                        end loop;
                        for C in 0 .. RW - 1 loop
                           Att_Shift (C) := Cur (C);
                        end loop;

                        --  === Channel mix ===
                        Normalize_Centred
                          (Inp, Current.Second_Attention_Norm.all,
                           Current.Second_Attention_Norm_Bias, Cur2);
                        for C in 0 .. RW - 1 loop
                           Sx (C) := Ffn_Shift (C) - Cur2 (C);
                        end loop;
                        for C in 0 .. RW - 1 loop
                           Xs (C) := Cur2 (C)
                             + Sx (C) * Current.Rwkv_CM_Lerp_K (C);
                        end loop;
                        Project (Current.Rwkv_CM_K, Xs, Ck);
                        for C in 0 .. Item.Feed_Forward - 1 loop
                           Ck (C) :=
                             (if Ck (C) > 0.0 then Ck (C) * Ck (C) else 0.0);
                        end loop;
                        for C in 0 .. RW - 1 loop
                           Xs (C) := Cur2 (C)
                             + Sx (C) * Current.Rwkv_CM_Lerp_R (C);
                        end loop;
                        Project (Current.Rwkv_CM_R, Xs, Cr);
                        Project (Current.Rwkv_CM_V, Ck, Cv);
                        for C in 0 .. RW - 1 loop
                           Cur (C) := Inp (C) + Logistic (Cr (C)) * Cv (C);
                        end loop;
                        for C in 0 .. RW - 1 loop
                           Ffn_Shift (C) := Cur2 (C);
                        end loop;

                        if Item.Rescale_Every > 0
                          and then (Block + 1) mod Item.Rescale_Every = 0
                        then
                           for C in 0 .. RW - 1 loop
                              Cur (C) := Cur (C) * 0.5;
                           end loop;
                        end if;

                        for Index in 0 .. RW - 1 loop
                           Linear_Rows (Step, Index) :=
                             Cur (Index) - Whole (Step, Index);
                        end loop;
                     end;
                  end loop;
               end;
            elsif Current.Linear and then Item.Kind = Mamba2 then
               --  Mamba2's block, position by position and carrying the
               --  convolution's memory and the scan's state. One projection
               --  in lays out the gate, the activation, B and C and a step a
               --  head; the convolution runs over the activation with B and
               --  C beside it, all through the unit; the scan is a head, its
               --  decay one scalar, its B and C shared across its group, its
               --  skip one number; the answer is gated by the front of the
               --  projection in and normalized in groups before the way out.
               declare
                  Inner  : constant Natural := Item.Inner_Size;
                  S_Size : constant Natural := Item.State_Size;
                  Taps   : constant Natural := Item.Conv_Taps;
                  Grps   : constant Natural := Item.Groups;
                  Heads  : constant Natural := Item.Ssm_Heads;
                  Wide   : constant Natural := Item.Head_Dim;

                  DXBC   : constant Natural := Inner + 2 * Grps * S_Size;
                  In_Out : constant Natural := Inner + DXBC + Heads;
                  Grp_W  : constant Natural := Inner / Grps;
                  Per_G  : constant Natural := Heads / Grps;

                  Memory : Real_Vector (0 .. (Taps - 1) * DXBC - 1) :=
                    [others => 0.0];
                  H_St   : Real_Vector (0 .. Inner * S_Size - 1) :=
                    [others => 0.0];
               begin
                  for Step in 0 .. Steps - 1 loop
                     declare
                        XZ  : Real_Vector (0 .. In_Out - 1) := [others => 0.0];
                        Xc  : Real_Vector (0 .. DXBC - 1) := [others => 0.0];
                        DT  : Real_Vector (0 .. Heads - 1) := [others => 0.0];
                        Yc  : Real_Vector (0 .. Inner - 1) := [others => 0.0];
                        Out_V : Real_Vector (0 .. Width - 1) :=
                          [others => 0.0];
                     begin
                        for Index in 0 .. Width - 1 loop
                           State (Index) := Whole (Step, Index);
                        end loop;
                        Normalize (State, Current.Attention_Norm.all, Normed);

                        Project (Current.Ssm_In, Normed, XZ);

                        --  The convolution over the activation and B and C,
                        --  the block past the gate.
                        for C in 0 .. DXBC - 1 loop
                           declare
                              Total : Long_Float := Current.Conv_Bias (C);
                           begin
                              for K in 0 .. Taps - 1 loop
                                 declare
                                    Val : constant Long_Float :=
                                      (if K < Taps - 1
                                       then Memory (K * DXBC + C)
                                       else XZ (Inner + C));
                                 begin
                                    Total := Total + Current.Conv (C, K) * Val;
                                 end;
                              end loop;
                              Xc (C) := Total;
                           end;
                        end loop;
                        for K in 0 .. Taps - 3 loop
                           for C in 0 .. DXBC - 1 loop
                              Memory (K * DXBC + C) :=
                                Memory ((K + 1) * DXBC + C);
                           end loop;
                        end loop;
                        if Taps >= 2 then
                           for C in 0 .. DXBC - 1 loop
                              Memory ((Taps - 2) * DXBC + C) := XZ (Inner + C);
                           end loop;
                        end if;
                        for C in 0 .. DXBC - 1 loop
                           Xc (C) := Xc (C) * Logistic (Xc (C));
                        end loop;

                        for Hd in 0 .. Heads - 1 loop
                           DT (Hd) :=
                             XZ (Inner + DXBC + Hd) + Current.DT_Bias (Hd);
                        end loop;

                        --  The scan a head: the state a channel by a state,
                        --  its decay one scalar, its B and C its group's.
                        for Hd in 0 .. Heads - 1 loop
                           declare
                              Dt_Soft : constant Long_Float :=
                                Softplus (DT (Hd));
                              dA : constant Long_Float :=
                                Functions.Exp (Dt_Soft * Current.A_Log (Hd));
                              G_At : constant Natural :=
                                Inner + (Hd / Per_G) * S_Size;
                           begin
                              for P in 0 .. Wide - 1 loop
                                 declare
                                    Ch : constant Natural := Hd * Wide + P;
                                    X_Dt : constant Long_Float :=
                                      Xc (Ch) * Dt_Soft;
                                    Sum : Long_Float := 0.0;
                                 begin
                                    for S in 0 .. S_Size - 1 loop
                                       declare
                                          B_S : constant Long_Float :=
                                            Xc (G_At + S);
                                          C_S : constant Long_Float :=
                                            Xc (G_At + Grps * S_Size + S);
                                          New_H : constant Long_Float :=
                                            H_St (Ch * S_Size + S) * dA
                                            + B_S * X_Dt;
                                       begin
                                          H_St (Ch * S_Size + S) := New_H;
                                          Sum := Sum + C_S * New_H;
                                       end;
                                    end loop;
                                    Yc (Ch) := Sum + Current.Ssm_D (Hd) * Xc (Ch);
                                 end;
                              end loop;
                           end;
                        end loop;

                        --  The gate first, then a grouped root-mean-square
                        --  normalization scaled by the stored gain.
                        for C in 0 .. Inner - 1 loop
                           Yc (C) := Yc (C) * (XZ (C) * Logistic (XZ (C)));
                        end loop;
                        for Grp in 0 .. Grps - 1 loop
                           declare
                              Sum : Long_Float := 0.0;
                              Rms : Long_Float;
                           begin
                              for I in 0 .. Grp_W - 1 loop
                                 Sum := Sum + Yc (Grp * Grp_W + I)
                                              * Yc (Grp * Grp_W + I);
                              end loop;
                              Rms := 1.0 / Functions.Sqrt
                                             (Sum / Long_Float (Grp_W)
                                              + Item.Epsilon);
                              for I in 0 .. Grp_W - 1 loop
                                 Yc (Grp * Grp_W + I) :=
                                   Yc (Grp * Grp_W + I) * Rms
                                   * Current.State_Norm (Grp * Grp_W + I);
                              end loop;
                           end;
                        end loop;

                        Project (Current.Linear_Out, Yc, Out_V);
                        for Index in 0 .. Width - 1 loop
                           Linear_Rows (Step, Index) := Out_V (Index);
                        end loop;
                     end;
                  end loop;
               end;
            elsif Current.Linear and then Item.Kind in Mamba | Jamba then
               --  Mamba's block, position by position and carrying the
               --  convolution's memory and the scan's state: the input
               --  projected and split, the convolution over each channel
               --  with its bias and unit, the projection to the time step
               --  and B and C, the time step up and biased, the selective
               --  scan a channel over the state, the skip and the gate, and
               --  the projection back added to the residual. Its transition
               --  is already the negative exponential the file stores, and
               --  its time step goes through the softplus in the scan.
               declare
                  Inner  : constant Natural := Item.Inner_Size;
                  S_Size : constant Natural := Item.State_Size;
                  Rank   : constant Natural := Item.Time_Rank;
                  Taps   : constant Natural := Item.Conv_Taps;

                  Memory : Real_Vector (0 .. (Taps - 1) * Inner - 1) :=
                    [others => 0.0];
                  H_St   : Real_Vector (0 .. Inner * S_Size - 1) :=
                    [others => 0.0];
               begin
                  for Step in 0 .. Steps - 1 loop
                     declare
                        XZ  : Real_Vector (0 .. 2 * Inner - 1) :=
                          [others => 0.0];
                        Xc  : Real_Vector (0 .. Inner - 1) := [others => 0.0];
                        DBC : Real_Vector (0 .. Rank + 2 * S_Size - 1) :=
                          [others => 0.0];
                        DTr : Real_Vector (0 .. Rank - 1) := [others => 0.0];
                        DT  : Real_Vector (0 .. Inner - 1) := [others => 0.0];
                        Yc  : Real_Vector (0 .. Inner - 1) := [others => 0.0];
                        Out_V : Real_Vector (0 .. Width - 1) :=
                          [others => 0.0];
                     begin
                        for Index in 0 .. Width - 1 loop
                           State (Index) := Whole (Step, Index);
                        end loop;
                        Normalize (State, Current.Attention_Norm.all, Normed);

                        Project (Current.Ssm_In, Normed, XZ);

                        for C in 0 .. Inner - 1 loop
                           declare
                              Total : Long_Float :=
                                Current.Conv_Bias (C);
                           begin
                              for K in 0 .. Taps - 1 loop
                                 declare
                                    Val : constant Long_Float :=
                                      (if K < Taps - 1
                                       then Memory (K * Inner + C)
                                       else XZ (C));
                                 begin
                                    Total := Total + Current.Conv (C, K) * Val;
                                 end;
                              end loop;
                              Xc (C) := Total;
                           end;
                        end loop;
                        for K in 0 .. Taps - 3 loop
                           for C in 0 .. Inner - 1 loop
                              Memory (K * Inner + C) :=
                                Memory ((K + 1) * Inner + C);
                           end loop;
                        end loop;
                        if Taps >= 2 then
                           for C in 0 .. Inner - 1 loop
                              Memory ((Taps - 2) * Inner + C) := XZ (C);
                           end loop;
                        end if;
                        for C in 0 .. Inner - 1 loop
                           Xc (C) := Xc (C) * Logistic (Xc (C));
                        end loop;

                        Project (Current.Ssm_X, Xc, DBC);

                        --  Jamba normalizes the time step and the B and C
                        --  the projection produced, each its own slice, by
                        --  root mean square with a gain of its own.
                        if Current.Ssm_Dt_Norm /= null then
                           declare
                              procedure RMS
                                (First, Count : Natural; Gain : Real_Vector)
                              is
                                 Sum : Long_Float := 0.0;
                                 Inv : Long_Float;
                              begin
                                 for I in 0 .. Count - 1 loop
                                    Sum := Sum + DBC (First + I)
                                               * DBC (First + I);
                                 end loop;
                                 Inv := 1.0
                                   / Functions.Sqrt
                                       (Sum / Long_Float (Count) + Item.Epsilon);
                                 for I in 0 .. Count - 1 loop
                                    DBC (First + I) :=
                                      DBC (First + I) * Inv
                                      * Gain (Gain'First + I);
                                 end loop;
                              end RMS;
                           begin
                              RMS (0, Rank, Current.Ssm_Dt_Norm.all);
                              RMS (Rank, S_Size, Current.Ssm_B_Norm.all);
                              RMS (Rank + S_Size, S_Size, Current.Ssm_C_Norm.all);
                           end;
                        end if;

                        --  Falcon-Mamba's: each slice by root mean square,
                        --  no gain, its own epsilon (llama.cpp's build_norm
                        --  with a null weight).
                        if Item.Unit_Ssm_Norms then
                           declare
                              procedure Unit (First, Count : Natural) is
                                 Sum : Long_Float := 0.0;
                                 Inv : Long_Float;
                              begin
                                 for I in 0 .. Count - 1 loop
                                    Sum := Sum + DBC (First + I) ** 2;
                                 end loop;
                                 Inv := 1.0
                                   / Functions.Sqrt
                                       (Sum / Long_Float (Count) + Item.Epsilon);
                                 for I in 0 .. Count - 1 loop
                                    DBC (First + I) := DBC (First + I) * Inv;
                                 end loop;
                              end Unit;
                           begin
                              Unit (0, Rank);
                              Unit (Rank, S_Size);
                              Unit (Rank + S_Size, S_Size);
                           end;
                        end if;

                        for I in 0 .. Rank - 1 loop
                           DTr (I) := DBC (I);
                        end loop;
                        Project (Current.Ssm_Dt, DTr, DT);
                        for C in 0 .. Inner - 1 loop
                           DT (C) := DT (C) + Current.DT_Bias (C);
                        end loop;

                        for C in 0 .. Inner - 1 loop
                           declare
                              Dt_Soft : constant Long_Float :=
                                Softplus (DT (C));
                              X_Dt : constant Long_Float := Xc (C) * Dt_Soft;
                              Sum  : Long_Float := 0.0;
                           begin
                              for S in 0 .. S_Size - 1 loop
                                 declare
                                    dA : constant Long_Float :=
                                      Functions.Exp
                                        (Dt_Soft * Current.Ssm_A (C, S));
                                    B_S : constant Long_Float := DBC (Rank + S);
                                    C_S : constant Long_Float :=
                                      DBC (Rank + S_Size + S);
                                    New_H : constant Long_Float :=
                                      H_St (C * S_Size + S) * dA + B_S * X_Dt;
                                 begin
                                    H_St (C * S_Size + S) := New_H;
                                    Sum := Sum + C_S * New_H;
                                 end;
                              end loop;
                              Yc (C) := Sum + Current.Ssm_D (C) * Xc (C);
                           end;
                        end loop;

                        for C in 0 .. Inner - 1 loop
                           Yc (C) :=
                             Yc (C)
                             * (XZ (Inner + C) * Logistic (XZ (Inner + C)));
                        end loop;

                        --  The block's answer, left for the second pass to
                        --  join to the residual, as a hybrid's linear layer
                        --  leaves its own; Mamba runs no feed-forward after.
                        Project (Current.Linear_Out, Yc, Out_V);
                        for Index in 0 .. Width - 1 loop
                           Linear_Rows (Step, Index) := Out_V (Index);
                        end loop;
                     end;
                  end loop;
               end;
            elsif Current.Linear and then Item.Kind = Lfm3 then
               --  LFM3's gated short convolution, position by position: the
               --  normalized input projected to B, C and x; B times x
               --  convolved causally a channel over this position and the
               --  Conv_Taps - 1 before it, the last tap on this one and
               --  noughts before the first position; C times that; and the
               --  way back. Written from LiquidAI's description, sharing
               --  nothing with the engine's convolution.
               declare
                  Taps   : constant Natural := Item.Conv_Taps;
                  Memory : Real_Vector (0 .. (Taps - 1) * Width - 1) :=
                    [others => 0.0];
               begin
                  for Step in 0 .. Steps - 1 loop
                     declare
                        Mixed : Real_Vector (0 .. 3 * Width - 1) :=
                          [others => 0.0];
                        BX    : Real_Vector (0 .. Width - 1) :=
                          [others => 0.0];
                        Y     : Real_Vector (0 .. Width - 1) :=
                          [others => 0.0];
                        Out_V : Real_Vector (0 .. Width - 1) :=
                          [others => 0.0];
                     begin
                        for Index in 0 .. Width - 1 loop
                           State (Index) := Whole (Step, Index);
                        end loop;
                        Normalize (State, Current.Attention_Norm.all, Normed);
                        Project (Current.Mix, Normed, Mixed);

                        for C in 0 .. Width - 1 loop
                           BX (C) := Mixed (C) * Mixed (2 * Width + C);
                        end loop;

                        for C in 0 .. Width - 1 loop
                           declare
                              Total : Long_Float :=
                                BX (C) * Current.Conv (C, Taps - 1);
                           begin
                              for K in 0 .. Taps - 2 loop
                                 Total := Total
                                   + Memory (K * Width + C)
                                     * Current.Conv (C, K);
                              end loop;
                              Y (C) := Mixed (Width + C) * Total;
                           end;
                        end loop;

                        --  The memory moved up a position, this one's
                        --  B times x last.
                        for K in 0 .. Taps - 3 loop
                           for C in 0 .. Width - 1 loop
                              Memory (K * Width + C) :=
                                Memory ((K + 1) * Width + C);
                           end loop;
                        end loop;
                        for C in 0 .. Width - 1 loop
                           Memory ((Taps - 2) * Width + C) := BX (C);
                        end loop;

                        Project (Current.Linear_Out, Y, Out_V);
                        for Index in 0 .. Width - 1 loop
                           Linear_Rows (Step, Index) := Out_V (Index);
                        end loop;
                     end;
                  end loop;
               end;
            elsif Current.Linear then
               declare
                  S_Size    : constant Natural := Item.State_Size;
                  Keys_Wide : constant Natural := Item.Key_Heads * S_Size;
                  Vals_Wide : constant Natural := Item.Value_Heads * S_Size;
                  Mix_Wide  : constant Natural := 2 * Keys_Wide + Vals_Wide;
                  Taps      : constant Natural := Item.Conv_Taps;

                  --  The last Taps - 1 positions' projections a channel,
                  --  oldest first, zero before the first position; and a
                  --  state a value head, zero at the start of the text.
                  Memory : Real_Vector (0 .. (Taps - 1) * Mix_Wide - 1) :=
                    [others => 0.0];
                  States : Real_Vector
                    (0 .. Item.Value_Heads * S_Size * S_Size - 1) :=
                    [others => 0.0];
               begin
                  for Step in 0 .. Steps - 1 loop
                     declare
                        Mixed  : Real_Vector (0 .. Mix_Wide - 1) :=
                          [others => 0.0];
                        Made   : Real_Vector (0 .. Mix_Wide - 1) :=
                          [others => 0.0];
                        Gate   : Real_Vector (0 .. Vals_Wide - 1) :=
                          [others => 0.0];
                        Alphas : Real_Vector (0 .. Item.Value_Heads - 1) :=
                          [others => 0.0];
                        Betas  : Real_Vector (0 .. Item.Value_Heads - 1) :=
                          [others => 0.0];
                        Blend  : Real_Vector (0 .. Vals_Wide - 1) :=
                          [others => 0.0];
                     begin
                        for Index in 0 .. Width - 1 loop
                           State (Index) := Whole (Step, Index);
                        end loop;
                        Normalize (State, Current.Attention_Norm.all, Normed);

                        Project (Current.Mix, Normed, Mixed);
                        Project (Current.Z_Gate, Normed, Gate);
                        Project (Current.Alpha, Normed, Alphas);
                        Project (Current.Beta, Normed, Betas);

                        --  The convolution a channel over this position and
                        --  the remembered ones, the last tap on this one;
                        --  then the memory moved up a position.
                        for C in 0 .. Mix_Wide - 1 loop
                           declare
                              Total : Long_Float :=
                                Mixed (C) * Current.Conv (C, Taps - 1);
                           begin
                              for K in 0 .. Taps - 2 loop
                                 Total := Total
                                   + Memory (K * Mix_Wide + C)
                                     * Current.Conv (C, K);
                              end loop;
                              Made (C) := Total;
                           end;
                        end loop;
                        for K in 0 .. Taps - 3 loop
                           for C in 0 .. Mix_Wide - 1 loop
                              Memory (K * Mix_Wide + C) :=
                                Memory ((K + 1) * Mix_Wide + C);
                           end loop;
                        end loop;
                        for C in 0 .. Mix_Wide - 1 loop
                           Memory ((Taps - 2) * Mix_Wide + C) := Mixed (C);
                        end loop;

                        --  The unit, and each query and key head to unit
                        --  length, the length floored at the epsilon.
                        for C in 0 .. Mix_Wide - 1 loop
                           Made (C) := Made (C) * Logistic (Made (C));
                        end loop;
                        for H in 0 .. 2 * Item.Key_Heads - 1 loop
                           declare
                              Total : Long_Float := 0.0;
                              Unit  : Long_Float;
                           begin
                              for C in 0 .. S_Size - 1 loop
                                 Total := Total
                                   + Made (H * S_Size + C) * Made (H * S_Size + C);
                              end loop;
                              Unit :=
                                1.0 / Long_Float'Max
                                        (Functions.Sqrt (Total), Item.Epsilon);
                              for C in 0 .. S_Size - 1 loop
                                 Made (H * S_Size + C) :=
                                   Made (H * S_Size + C) * Unit;
                              end loop;
                           end;
                        end loop;

                        --  The rule, a value head at a time, each reading
                        --  the key head it shares with the others of its
                        --  group. The file keeps minus the exponential of
                        --  the decay's shape, so what it stores is what
                        --  multiplies the rate's softplus.
                        for H in 0 .. Item.Value_Heads - 1 loop
                           declare
                              KH : constant Natural := H mod Item.Key_Heads;
                              Q0 : constant Natural := KH * S_Size;
                              K0 : constant Natural := Keys_Wide + KH * S_Size;
                              V0 : constant Natural :=
                                2 * Keys_Wide + H * S_Size;
                              S0 : constant Natural := H * S_Size * S_Size;
                              Decay : constant Long_Float :=
                                Functions.Exp
                                  (Current.A_Log (H)
                                   * Softplus
                                       (Alphas (H) + Current.DT_Bias (H)));
                              Rate  : constant Long_Float :=
                                Logistic (Betas (H));
                              Fix   : Real_Vector (0 .. S_Size - 1) :=
                                [others => 0.0];
                              Read  : Real_Vector (0 .. S_Size - 1) :=
                                [others => 0.0];
                              Total : Long_Float := 0.0;
                           begin
                              --  u = b (v - a S' k)
                              for J in 0 .. S_Size - 1 loop
                                 declare
                                    Of_Key : Long_Float := 0.0;
                                 begin
                                    for I in 0 .. S_Size - 1 loop
                                       Of_Key := Of_Key
                                         + States (S0 + I * S_Size + J)
                                           * Made (K0 + I);
                                    end loop;
                                    Fix (J) :=
                                      Rate * (Made (V0 + J) - Decay * Of_Key);
                                 end;
                              end loop;

                              --  S = a S + k u'
                              for I in 0 .. S_Size - 1 loop
                                 for J in 0 .. S_Size - 1 loop
                                    States (S0 + I * S_Size + J) :=
                                      Decay * States (S0 + I * S_Size + J)
                                      + Made (K0 + I) * Fix (J);
                                 end loop;
                              end loop;

                              --  o = S' q, scaled by the root of the width
                              for J in 0 .. S_Size - 1 loop
                                 declare
                                    Of_Query : Long_Float := 0.0;
                                 begin
                                    for I in 0 .. S_Size - 1 loop
                                       Of_Query := Of_Query
                                         + States (S0 + I * S_Size + J)
                                           * Made (Q0 + I);
                                    end loop;
                                    Read (J) :=
                                      Of_Query
                                      / Functions.Sqrt (Long_Float (S_Size));
                                    Total := Total + Read (J) * Read (J);
                                 end;
                              end loop;

                              --  Normalized over the head with the shared
                              --  gain, and gated by the unit of the gate.
                              declare
                                 Root : constant Long_Float :=
                                   1.0 / Functions.Sqrt
                                           (Total / Long_Float (S_Size)
                                            + Item.Epsilon);
                              begin
                                 for J in 0 .. S_Size - 1 loop
                                    Blend (H * S_Size + J) :=
                                      Read (J) * Root * Current.State_Norm (J)
                                      * Gate (H * S_Size + J)
                                      * Logistic (Gate (H * S_Size + J));
                                 end loop;
                              end;
                           end;
                        end loop;

                        Project (Current.Linear_Out, Blend, Normed);
                        for Index in 0 .. Width - 1 loop
                           Linear_Rows (Step, Index) := Normed (Index);
                        end loop;
                     end;
                  end loop;
               end;
            end if;

            --  What every position projects, and its keys and values
            --  written into the history before any attention reads one.
            for Step in 0 .. Steps - 1 loop
               declare
                  Query   : Real_Vector (0 .. Q_Width - 1) :=
                    [others => 0.0];
                  Key_Row : Real_Vector (0 .. KV_Width - 1) :=
                    [others => 0.0];
                  Val_Row : Real_Vector (0 .. V_Width - 1) :=
                    [others => 0.0];
                  Slot    : constant Natural := Block * Steps + Step;

                  --  A hybrid's query projection is twice as wide: each
                  --  head's queries and then its gate.
                  Wide_Query : Real_Vector
                    (0 .. (if Item.Kind in Qwen35 | Qwen35_MoE
                           then 2 * Q_Width else Q_Width) - 1) :=
                    [others => 0.0];
               begin
                  if Current.Linear then
                     goto Projected;
                  end if;
                  for Index in 0 .. Width - 1 loop
                     State (Index) := Whole (Step, Index);
                  end loop;

                  --  Bert's block reads the residual as it stands: what
                  --  normalized it was the block before this one, on the
                  --  way out.
                  if Current.Attention_Norm = null then
                     Normed (0 .. Width - 1) := State (0 .. Width - 1);
                  elsif Item.Kind in Falcon | Phi2 | GPT2 | Starcoder2 | Stablelm | Gptneox | Mpt
                    | Command_R
                  then
                     Normalize_Centred
                       (State, Current.Attention_Norm.all,
                        Current.Attention_Norm_Bias, Normed);
                  else
                     Normalize (State, Current.Attention_Norm.all, Normed);
                  end if;

                  --  Kept, because Falcon's feed-forward reads this and not
                  --  what attention produced. Asked of the architecture and
                  --  not of the feed normalization being absent: Bert has
                  --  none either and does not run its sublayers in
                  --  parallel.
                  if Item.Kind in Falcon | Phi2 | Command_R then
                     Held_Norm (0 .. Width - 1) := Normed (0 .. Width - 1);
                  end if;

                  --  Falcon-40B (falcon.cpp): with attn_norm_2 present,
                  --  attention reads the input normalized by it, while
                  --  the feed-forward keeps attn_norm's, held above.
                  if Item.Kind = Falcon
                    and then Current.Second_Attention_Norm /= null
                  then
                     Normalize_Centred
                       (State, Current.Second_Attention_Norm.all,
                        Current.Second_Attention_Norm_Bias, Normed);
                  end if;
                  if Item.Kind = Deepseek2 then
                     declare
                        QK_Nope   : constant Natural :=
                          Item.Head_Size - Item.Rotary;
                        KV_Stride : constant Natural :=
                          QK_Nope + Item.Value_Size;
                        KV_Lat : Real_Vector
                          (0 .. Item.KV_Lora_Rank + Item.Rotary - 1) :=
                            [others => 0.0];
                        C_KV   : Real_Vector (0 .. Item.KV_Lora_Rank - 1) :=
                          [others => 0.0];
                        C_Norm : Real_Vector (0 .. Item.KV_Lora_Rank - 1) :=
                          [others => 0.0];
                        KV     : Real_Vector
                          (0 .. Item.Heads * KV_Stride - 1) :=
                            [others => 0.0];
                     begin
                        --  The query, through its latent and a norm or
                        --  straight where the file states no query latent.
                        if Item.Q_Lora_Rank > 0 then
                           declare
                              Q_Lat  : Real_Vector
                                (0 .. Item.Q_Lora_Rank - 1) := [others => 0.0];
                              Q_Norm : Real_Vector
                                (0 .. Item.Q_Lora_Rank - 1) := [others => 0.0];
                           begin
                              Project (Current.Q_A, Normed, Q_Lat);
                              Normalize (Q_Lat, Current.Q_A_Norm.all, Q_Norm);
                              Project (Current.Q_B, Q_Norm, Query);
                           end;
                        else
                           Project (Current.Query, Normed, Query);
                        end if;

                        --  The key-value latent and the rotated slice it
                        --  shares across the heads; the latent normalized
                        --  by itself and projected out a head.
                        Project (Current.KV_A_MQA, Normed, KV_Lat);
                        for I in 0 .. Item.KV_Lora_Rank - 1 loop
                           C_KV (I) := KV_Lat (I);
                        end loop;
                        Normalize (C_KV, Current.KV_A_Norm.all, C_Norm);
                        Project (Current.KV_B, C_Norm, KV);

                        --  A head's key is the nope part from the up
                        --  projection and the shared rope part; its value
                        --  the rest of the up projection.
                        for Head in 0 .. Item.Heads - 1 loop
                           for I in 0 .. QK_Nope - 1 loop
                              Key_Row (Head * Item.Head_Size + I) :=
                                KV (Head * KV_Stride + I);
                           end loop;
                           for I in 0 .. Item.Rotary - 1 loop
                              Key_Row (Head * Item.Head_Size + QK_Nope + I) :=
                                KV_Lat (Item.KV_Lora_Rank + I);
                           end loop;
                           for I in 0 .. Item.Value_Size - 1 loop
                              Val_Row (Head * Item.Value_Size + I) :=
                                KV (Head * KV_Stride + QK_Nope + I);
                           end loop;
                        end loop;

                        --  Rotate the trailing slice of each head: the
                        --  query's own and the shared key slice, one angle
                        --  for every head at this position.
                        Rotate (Query, Item.Heads, Step, Block,
                                Offset => QK_Nope);
                        Rotate (Key_Row, Item.Heads, Step, Block,
                                Offset => QK_Nope);

                        --  The keys and values go to the cache as the
                        --  session rounds them, the same as a plain
                        --  attention's do.
                        Round_As (Key_Row, Item.Key_Rounding);
                        Round_As (Val_Row, Item.Value_Rounding);

                        for Index in 0 .. Q_Width - 1 loop
                           Queries (Step, Index) := Query (Index);
                        end loop;
                        for Index in 0 .. KV_Width - 1 loop
                           Keys (Slot, Index) := Key_Row (Index);
                        end loop;
                        for Index in 0 .. V_Width - 1 loop
                           Values (Slot, Index) := Val_Row (Index);
                        end loop;
                     end;
                     goto Projected;
                  end if;
                  if Item.Kind in Qwen35 | Qwen35_MoE then
                     Project (Current.Query, Normed, Wide_Query);
                     for Head in 0 .. Item.Heads - 1 loop
                        for Index in 0 .. Item.Head_Size - 1 loop
                           Query (Head * Item.Head_Size + Index) :=
                             Wide_Query (Head * 2 * Item.Head_Size + Index);
                           Queries (Step, Q_Width + Head * Item.Head_Size + Index)
                             := Wide_Query
                                  (Head * 2 * Item.Head_Size + Item.Head_Size
                                   + Index);
                        end loop;
                     end loop;
                  else
                     Project (Current.Query, Normed, Query);
                  end if;
                  Project (Current.Key, Normed, Key_Row);
                  Project (Current.Value, Normed, Val_Row);

                  --  The bias belongs to the projection, so it is added to
                  --  what the projection produced and before the rotation acts
                  --  on it. That ordering is the one thing the engine's own
                  --  tests cannot check, because a fixture has nothing to be
                  --  right against; this is the something.
                  if Current.Query_Bias /= null then
                     for Index in Query'Range loop
                        Query (Index) :=
                          Query (Index) + Current.Query_Bias.all (Index);
                     end loop;
                     for Index in Key_Row'Range loop
                        Key_Row (Index) :=
                          Key_Row (Index) + Current.Key_Bias.all (Index);
                     end loop;
                     for Index in Val_Row'Range loop
                        Val_Row (Index) :=
                          Val_Row (Index) + Current.Value_Bias.all (Index);
                     end loop;
                  end if;

                  --  MPT clamps the queries, keys and values to a magnitude
                  --  the file states, on what the projection produced and
                  --  before anything reads them. Written out here as the two
                  --  bounds rather than shared with the engine's clamp.
                  if Item.Clip_QKV > 0.0 then
                     for Index in Query'Range loop
                        Query (Index) :=
                          Long_Float'Max
                            (-Item.Clip_QKV,
                             Long_Float'Min (Item.Clip_QKV, Query (Index)));
                     end loop;
                     for Index in Key_Row'Range loop
                        Key_Row (Index) :=
                          Long_Float'Max
                            (-Item.Clip_QKV,
                             Long_Float'Min (Item.Clip_QKV, Key_Row (Index)));
                     end loop;
                     for Index in Val_Row'Range loop
                        Val_Row (Index) :=
                          Long_Float'Max
                            (-Item.Clip_QKV,
                             Long_Float'Min (Item.Clip_QKV, Val_Row (Index)));
                     end loop;
                  end if;

                  --  Qwen3 normalizes each head against itself before the
                  --  rotation, with a gain shared across the heads. Written out
                  --  here rather than shared with the engine, as the rotation
                  --  is.
                  if Current.Query_Norm /= null then
                     Normalize_Heads
                       (Query, Item.Heads, Item.Head_Size,
                        Current.Query_Norm.all);
                     Normalize_Heads
                       (Key_Row, Item.KV_Heads, Item.Head_Size,
                        Current.Key_Norm.all);
                  elsif Current.Query_Head_Norm /= null then
                     Normalize_Heads_Centred
                       (Query, Item.Heads, Item.Head_Size,
                        Current.Query_Head_Norm.all);
                     Normalize_Heads_Centred
                       (Key_Row, Item.KV_Heads, Item.Head_Size,
                        Current.Key_Head_Norm.all);
                  end if;

                  --  The code variant of jina-bert-v2 normalizes the whole
                  --  of the queries and the whole of the keys instead --
                  --  centred, with a shift, over the projection and not a
                  --  head of it -- after the bias and before the heads are
                  --  cut.
                  --  OLMo2 divides by the root mean square and carries no
                  --  shift; jina-bert-v2's code variant centres and carries
                  --  one. The same two tensors, two different normalizations.
                  if Current.Query_Whole_Norm /= null then
                     declare
                        Room : Real_Vector (Query'Range) := [others => 0.0];
                     begin
                        if Item.Kind = Olmo2 then
                           Normalize
                             (Query, Current.Query_Whole_Norm.all, Room);
                        else
                           Normalize_Centred
                             (Query, Current.Query_Whole_Norm.all,
                              Current.Query_Whole_Norm_Bias, Room);
                        end if;
                        Query := Room;
                     end;
                     declare
                        Room : Real_Vector (Key_Row'Range) := [others => 0.0];
                     begin
                        if Item.Kind = Olmo2 then
                           Normalize
                             (Key_Row, Current.Key_Whole_Norm.all, Room);
                        else
                           Normalize_Centred
                             (Key_Row, Current.Key_Whole_Norm.all,
                              Current.Key_Whole_Norm_Bias, Room);
                        end if;
                        Key_Row := Room;
                     end;
                  end if;

                  Rotate (Query, Item.Heads, Step, Block);
                  Rotate (Key_Row, Item.KV_Heads, Step, Block);

                  Round_As (Key_Row, Item.Key_Rounding);
                  Round_As (Val_Row, Item.Value_Rounding);
                  for Index in 0 .. KV_Width - 1 loop
                     Keys (Slot, Index) := Key_Row (Index);
                  end loop;
                  for Index in 0 .. V_Width - 1 loop
                     Values (Slot, Index) := Val_Row (Index);
                  end loop;

                  --  Held for the second pass, which is where this
                  --  position attends: the queries it just made, and
                  --  the normalized input its feed-forward reads where
                  --  the architecture runs its two sublayers from the
                  --  same one.
                  for Index in 0 .. Q_Width - 1 loop
                     Queries (Step, Index) := Query (Index);
                  end loop;

                  if Item.Kind in Falcon | Phi2 | Command_R then
                     for Index in 0 .. Width - 1 loop
                        Kept (Step, Index) := Held_Norm (Index);
                     end loop;
                  end if;
                  <<Projected>>
               end;
            end loop;

            --  And now that every key and value of this block is
            --  written, what each position makes of them.
            for Step in 0 .. Steps - 1 loop
               declare
                  Query   : Real_Vector (0 .. Q_Width - 1) :=
                    [others => 0.0];
                  Blended : Real_Vector (0 .. B_Width - 1) :=
                    [others => 0.0];
               begin
                  for Index in 0 .. Width - 1 loop
                     State (Index) := Whole (Step, Index);
                  end loop;

                  --  A linear block's answer was made in the first pass,
                  --  and it wrote no queries to read.
                  if Current.Linear then
                     for Index in 0 .. Width - 1 loop
                        Normed (Index) := Linear_Rows (Step, Index);
                     end loop;
                     goto Attended;
                  end if;

                  for Index in 0 .. Q_Width - 1 loop
                     Query (Index) := Queries (Step, Index);
                  end loop;
                  if Item.Kind in Falcon | Phi2 | Command_R then
                     for Index in 0 .. Width - 1 loop
                        Held_Norm (Index) := Kept (Step, Index);
                     end loop;
                  end if;

                  --  Attention. The key and value heads are expanded to one per
                  --  query head rather than mapped, so a grouping mistake in the
                  --  engine cannot be reproduced here.
                  --  The scores are scaled by the root of the head's width,
                  --  except in Gemma 3's 27B, which scales by the root of
                  --  the width its embedding implies -- 168 to its heads'
                  --  128, the reference's query_pre_attn_scalar. No key in
                  --  the file says which; the depth does, sixty-two layers.
                  --  Gemma 2's 27B the same, at forty-six.
                  declare
                     Group : constant Natural := Item.Heads / Item.KV_Heads;
                     Scale : constant Long_Float :=
                       (if Item.Kind in Granite | Granite_MoE
                          and then Item.Attention_Mul /= 0.0
                        then Item.Attention_Mul
                        elsif (Item.Kind = Gemma3 and then Item.Layers = 62)
                          or else (Item.Kind = Gemma2 and then Item.Layers = 46)
                        then 1.0 / Functions.Sqrt
                                     (Long_Float (Item.Embedding / Item.Heads))
                        else Item.Score_Gain
                             / Functions.Sqrt (Long_Float (Item.Head_Size)));
                  begin
                     for Head in 0 .. Item.Heads - 1 loop
                        declare
                           Source_Head : constant Natural := Head / Group;

                           --  How steeply this head's attention falls off
                           --  with distance, for the one architecture told
                           --  where a token is by the scores.
                           --
                           --  Written as one exponent rather than as a base
                           --  raised to a rung: the heads below the largest
                           --  power of two not above the head count step
                           --  down by max_bias over that power a head, and
                           --  the heads above it step down by the same
                           --  amount offset half a step, which is what
                           --  interleaving the odd rungs of twice the
                           --  ladder comes to. Twelve heads and a bias of
                           --  eight give exponents 1 through 8 and then
                           --  0.5, 1.5, 2.5, 3.5.
                           Rungs : constant Natural := Ladder (Item.Heads);
                           Falls : constant Long_Float :=
                             (if Item.Max_Bias <= 0.0 then 0.0
                              else Item.Max_Bias / Long_Float (Rungs));
                           Slope : constant Long_Float :=
                             (if Falls = 0.0 then 0.0
                              elsif Head < Rungs
                              then Functions."**"
                                     (2.0,
                                      -(Falls * Long_Float (Head + 1)))
                              else Functions."**"
                                     (2.0,
                                      -(Falls
                                        * (Long_Float (Head - Rungs)
                                           + 0.5))));
                           --  The earliest position this one may look at. With
                           --  a window of four, a query at position ten reads
                           --  seven through ten.
                           --  Gemma2 windows every other layer, starting with
                           --  the first; everything else here windows all of
                           --  them or none.
                           --  Which layers slide a window: all of them where
                           --  the architecture states no pattern, and where it
                           --  does, all but the last of each period -- every
                           --  second layer for Gemma2 and every sixth for
                           --  Gemma3.
                           Windowed : constant Boolean :=
                             Item.Window /= 0
                             and then (not Item.Patterned
                                       or else Reference_Transformer.Windowed
                                                 (Item, Block));

                           --  The last position this query may read: its
                           --  own where the model generates, and the end of
                           --  the text where it attends both ways.
                           Ends : constant Natural :=
                             (if Item.Kind in Bert | Nomic_Bert | Jina_Bert_V2
                              then Steps - 1 else Step);

                           First : constant Natural :=
                             (if not Windowed or else Step < Item.Window
                              then 0 else Step - Item.Window + 1);

                           Scores : Real_Vector (First .. Ends) :=
                             [others => 0.0];
                           Largest : Long_Float;
                           Total   : Long_Float := 0.0;
                        begin
                           for Past in First .. Ends loop
                              declare
                                 Where : constant Natural := Block * Steps + Past;
                                 Total_Score : Long_Float := 0.0;
                              begin
                                 for Component in 0 .. Item.Head_Size - 1 loop
                                    Total_Score := Total_Score
                                      + Query (Head * Item.Head_Size + Component)
                                        * Keys (Where,
                                                Source_Head * Item.Head_Size
                                                + Component);
                                 end loop;
                                 --  Scaled, then the fall-off with
                                 --  distance, then the bound: that is the
                                 --  order, and it is not free -- a bias
                                 --  taken off before the scale would be
                                 --  scaled with the score.
                                 --
                                 --  Held under the bound the architecture
                                 --  states, before the softmax reads it: a
                                 --  bound applied afterwards would be a bound
                                 --  on a probability and mean something else.
                                 declare
                                    Sized : constant Long_Float :=
                                      Total_Score * Scale
                                      - Slope
                                        * Long_Float (abs (Step - Past));
                                 begin
                                    Scores (Past) :=
                                      (if Item.Attention_Cap > 0.0
                                       then Item.Attention_Cap
                                            * Hyperbolic
                                                (Sized / Item.Attention_Cap)
                                       else Sized);
                                 end;
                              end;
                           end loop;

                           Largest := Scores (First);
                           for Past in Scores'Range loop
                              if Scores (Past) > Largest then
                                 Largest := Scores (Past);
                              end if;
                           end loop;

                           --  This head's sink, where the architecture
                           --  states one: a score that joins the maximum
                           --  and the total and takes none of the weight,
                           --  so a head with nothing worth attending to
                           --  answers small rather than answering with
                           --  whatever is nearest.
                           if Current.Sinks /= null then
                              declare
                                 Sink : constant Long_Float :=
                                   Current.Sinks.all (Head);
                              begin
                                 if Sink > Largest then
                                    Largest := Sink;
                                 end if;
                              end;
                           end if;

                           for Past in Scores'Range loop
                              Scores (Past) := Functions.Exp (Scores (Past) - Largest);
                              Total := Total + Scores (Past);
                           end loop;

                           if Current.Sinks /= null then
                              Total := Total
                                + Functions.Exp
                                    (Current.Sinks.all (Head) - Largest);
                           end if;

                           for Component in 0 .. Item.Value_Size - 1 loop
                              declare
                                 Sum : Long_Float := 0.0;
                              begin
                                 for Past in First .. Ends loop
                                    Sum := Sum + Scores (Past)
                                      * Values (Block * Steps + Past,
                                                Source_Head * Item.Value_Size
                                                + Component);
                                 end loop;
                                 Blended (Head * Item.Value_Size + Component) :=
                                   Sum / Total;
                              end;
                           end loop;
                        end;
                     end loop;
                  end;

                  --  LFM3 gates a head as a whole: the logistic of the
                  --  head's row of its gate against the block's normalized
                  --  input, made again here from the input Whole still
                  --  holds for this position.
                  if Current.Head_Gate /= null then
                     declare
                        Input : Real_Vector (0 .. Width - 1) :=
                          [others => 0.0];
                     begin
                        Normalize (State, Current.Attention_Norm.all, Input);
                        for Head in 0 .. Item.Heads - 1 loop
                           declare
                              Total : Long_Float := 0.0;
                              Gain  : Long_Float;
                           begin
                              for C in 0 .. Width - 1 loop
                                 Total := Total
                                   + Current.Head_Gate (Head, C) * Input (C);
                              end loop;
                              Gain := Logistic (Total);
                              for C in 0 .. Item.Value_Size - 1 loop
                                 Blended (Head * Item.Value_Size + C) :=
                                   Blended (Head * Item.Value_Size + C) * Gain;
                              end loop;
                           end;
                        end loop;
                     end;
                  end if;

                  --  Each head's blend through the unit of its gate, where
                  --  the query projection carried one.
                  if Item.Kind in Qwen35 | Qwen35_MoE then
                     for Index in 0 .. B_Width - 1 loop
                        Blended (Index) :=
                          Blended (Index)
                          * Logistic (Queries (Step, Q_Width + Index));
                     end loop;
                  end if;

                  Project (Current.Attention_Out, Blended, Normed);

                  <<Attended>>
                  if Current.Out_Bias /= null then
                     for Index in 0 .. Width - 1 loop
                        Normed (Index) :=
                          Normed (Index) + Current.Out_Bias.all (Index);
                     end loop;
                  end if;

                  --  Gemma2 normalizes what the sublayer produced before it
                  --  goes back into the residual; Bert adds it and then
                  --  normalizes the sum. The same tensor on either side of
                  --  the same addition, and two different models.
                  if Current.Post_Attention_Norm /= null
                    and then Item.Kind not in Bert | Nomic_Bert | Jina_Bert_V2
                  then
                     declare
                        Room : Real_Vector (0 .. Width - 1) := [others => 0.0];
                     begin
                        Normalize (Normed, Current.Post_Attention_Norm.all, Room);
                        Normed (0 .. Width - 1) := Room;
                     end;
                  end if;

                  --  Granite damps each sublayer's output before it joins
                  --  the residual; every other architecture adds it whole.
                  for Index in 0 .. Width - 1 loop
                     State (Index) := State (Index)
                       + (if Item.Kind in Granite | Granite_MoE
                            and then Item.Residual_Mul /= 0.0
                          then Item.Residual_Mul * Normed (Index)
                          else Normed (Index));
                  end loop;

                  if Current.Post_Attention_Norm /= null
                    and then Item.Kind in Bert | Nomic_Bert | Jina_Bert_V2
                  then
                     declare
                        Room : Real_Vector (0 .. Width - 1) := [others => 0.0];
                     begin
                        Normalize_Centred
                          (State, Current.Post_Attention_Norm.all,
                           Current.Post_Attention_Norm_Bias, Room);
                        State (0 .. Width - 1) := Room;
                     end;
                  end if;

                  --  And the code variant's second: the layer's input,
                  --  which Whole still holds for this step, is added once
                  --  more to what the first normalized, and the sum is
                  --  normalized again by a gain and shift of its own. This is
                  --  jina-bert-v2's alone; RWKV6 carries a second
                  --  normalization under the same field but uses it inside
                  --  its own block, not here.
                  if Current.Second_Attention_Norm /= null
                    and then Item.Kind = Jina_Bert_V2
                  then
                     declare
                        Room : Real_Vector (0 .. Width - 1) := [others => 0.0];
                     begin
                        for Index in 0 .. Width - 1 loop
                           State (Index) := State (Index) + Whole (Step, Index);
                        end loop;
                        Normalize_Centred
                          (State, Current.Second_Attention_Norm.all,
                           Current.Second_Attention_Norm_Bias, Room);
                        State (0 .. Width - 1) := Room;
                     end;
                  end if;

                  --  Mamba has no feed-forward: its block is the whole
                  --  layer, joined to the residual just above.
                  if Item.Kind in Mamba | Mamba2 | Rwkv6 then
                     goto Layer_Written;
                  end if;

                  --  Feed-forward block. It reads the block's own
                  --  normalized input where the two sublayers run in
                  --  parallel, the residual as it stands where the block
                  --  normalized it on the way out of attention, and a fresh
                  --  normalization of the residual where they run one after
                  --  the other.
                  if Item.Kind = Gptneox and then Item.Parallel then
                     --  Parallel residual: the feed-forward reads the layer's
                     --  input, still held in Whole, normalized by its own
                     --  centred normalization -- not the residual the
                     --  attention was added to.
                     declare
                        Original : Real_Vector (0 .. Width - 1);
                     begin
                        for Index in 0 .. Width - 1 loop
                           Original (Index) := Whole (Step, Index);
                        end loop;
                        Normalize_Centred
                          (Original, Current.Feed_Norm.all,
                           Current.Feed_Norm_Bias, Normed);
                     end;
                  elsif Item.Kind in Falcon | Phi2 | Command_R then
                     Normed (0 .. Width - 1) := Held_Norm (0 .. Width - 1);
                  elsif Current.Feed_Norm = null then
                     Normed (0 .. Width - 1) := State (0 .. Width - 1);
                  elsif Item.Kind in Falcon | Phi2 | GPT2 | Starcoder2 | Stablelm | Gptneox | Mpt then
                     Normalize_Centred
                       (State, Current.Feed_Norm.all,
                        Current.Feed_Norm_Bias, Normed);
                  else
                     Normalize (State, Current.Feed_Norm.all, Normed);
                  end if;

                  Feed_Forward (Current, Normed);

                  if Current.Post_Feed_Norm /= null
                    and then Item.Kind not in Bert | Nomic_Bert | Jina_Bert_V2
                  then
                     declare
                        Room : Real_Vector (0 .. Width - 1) := [others => 0.0];
                     begin
                        Normalize (Normed, Current.Post_Feed_Norm.all, Room);
                        Normed (0 .. Width - 1) := Room;
                     end;
                  end if;

                  --  Granite damps the feed-forward output the same way it
                  --  damps the attention output before the residual add.
                  for Index in 0 .. Width - 1 loop
                     State (Index) := State (Index)
                       + (if Item.Kind in Granite | Granite_MoE
                            and then Item.Residual_Mul /= 0.0
                          then Item.Residual_Mul * Normed (Index)
                          else Normed (Index));
                  end loop;

                  if Current.Post_Feed_Norm /= null
                    and then Item.Kind in Bert | Nomic_Bert | Jina_Bert_V2
                  then
                     declare
                        Room : Real_Vector (0 .. Width - 1) := [others => 0.0];
                     begin
                        Normalize_Centred
                          (State, Current.Post_Feed_Norm.all,
                           Current.Post_Feed_Norm_Bias, Room);
                        State (0 .. Width - 1) := Room;
                     end;
                  end if;

                  <<Layer_Written>>
                  for Index in 0 .. Width - 1 loop
                     Whole (Step, Index) := State (Index);
                  end loop;

               end;
            end loop;
         end;
      end loop;

      --  The last position, which is the one a caller asking for a
      --  distribution is asking about.
      for Index in 0 .. Width - 1 loop
         State (Index) := Whole (Steps - 1, Index);
      end loop;

      --  Every position's state, for the caller who asked for those. Taken
      --  from what the last block left rather than from a normalization
      --  after it: Bert is the model this is for and Bert's last block
      --  normalized what it produced.
      if Want_States then
         for Step in 0 .. Steps - 1 loop
            for Index in 0 .. Width - 1 loop
               States (States'First + Step * Width + Index) :=
                 Whole (Step, Index);
            end loop;
         end loop;
      end if;

      --  The block past the stack, asked for a draft: run through every
      --  position of the text in order, each position given the token
      --  after it beside the stack's state at it, both normalized and
      --  projected together into one input; then a full attention block
      --  over its own keys and values, with the gate beside each head;
      --  and at the last position the token the caller proposes for the
      --  one after the text, whose successor the head then draws. The
      --  stack's state is what the model's own head would read: the
      --  residual through the output normalization.
      if Draft_Token >= 0 then
         if Item.Next_Layers = 0 or else Draft_Token >= Item.Words
           or else Item.Output = null
           or else Logits'Length /= Item.Words
         then
            raise Constraint_Error;
         end if;

         declare
            Block : Layer renames Item.Blocks (Item.Layers);
            Group : constant Natural := Item.Heads / Item.KV_Heads;
            Scale : constant Long_Float :=
              1.0 / Functions.Sqrt (Long_Float (Item.Head_Size));

            Block_Keys   : History_Access :=
              new History (0 .. Steps - 1, 0 .. KV_Width - 1);
            Block_Values : History_Access :=
              new History (0 .. Steps - 1, 0 .. V_Width - 1);

            Input   : Real_Vector (0 .. Width - 1) := [others => 0.0];
            Joined  : Real_Vector (0 .. 2 * Width - 1) := [others => 0.0];
            Row     : Real_Vector (0 .. Width - 1) := [others => 0.0];
         begin
            for Step in 0 .. Steps - 1 loop
               declare
                  Tok : constant Natural :=
                    (if Step < Steps - 1
                     then Tokens (Tokens'First + Step + 1)
                     else Draft_Token);

                  Wide_Query : Real_Vector (0 .. 2 * Q_Width - 1) :=
                    [others => 0.0];
                  Query      : Real_Vector (0 .. Q_Width - 1) :=
                    [others => 0.0];
                  Head_Gate  : Real_Vector (0 .. Q_Width - 1) :=
                    [others => 0.0];
                  Key_Row    : Real_Vector (0 .. KV_Width - 1) :=
                    [others => 0.0];
                  Val_Row    : Real_Vector (0 .. V_Width - 1) :=
                    [others => 0.0];
                  Blended    : Real_Vector (0 .. B_Width - 1) :=
                    [others => 0.0];
               begin
                  --  The next token's embedding and the stack's state at
                  --  this position, each normalized, side by side.
                  for Index in 0 .. Width - 1 loop
                     Row (Index) := Item.Embeddings (Tok, Index);
                  end loop;
                  Normalize (Row, Item.Next_Enorm.all, Normed);
                  Joined (0 .. Width - 1) := Normed;

                  for Index in 0 .. Width - 1 loop
                     State (Index) := Whole (Step, Index);
                  end loop;
                  Normalize (State, Item.Output_Norm.all, Row);
                  Normalize (Row, Item.Next_Hnorm.all, Normed);
                  Joined (Width .. 2 * Width - 1) := Normed;

                  Project (Item.Next_Proj, Joined, Input);

                  --  The block's attention, as the stack's full blocks
                  --  attend, over what the block was given at the
                  --  positions before.
                  Normalize (Input, Block.Attention_Norm.all, Normed);
                  Project (Block.Query, Normed, Wide_Query);
                  for Head in 0 .. Item.Heads - 1 loop
                     for Index in 0 .. Item.Head_Size - 1 loop
                        Query (Head * Item.Head_Size + Index) :=
                          Wide_Query (Head * 2 * Item.Head_Size + Index);
                        Head_Gate (Head * Item.Head_Size + Index) :=
                          Wide_Query
                            (Head * 2 * Item.Head_Size + Item.Head_Size
                             + Index);
                     end loop;
                  end loop;
                  Project (Block.Key, Normed, Key_Row);
                  Project (Block.Value, Normed, Val_Row);
                  Normalize_Heads
                    (Query, Item.Heads, Item.Head_Size, Block.Query_Norm.all);
                  Normalize_Heads
                    (Key_Row, Item.KV_Heads, Item.Head_Size,
                     Block.Key_Norm.all);
                  Rotate (Query, Item.Heads, Step, Item.Layers);
                  Rotate (Key_Row, Item.KV_Heads, Step, Item.Layers);
                  for Index in 0 .. KV_Width - 1 loop
                     Block_Keys (Step, Index) := Key_Row (Index);
                  end loop;
                  for Index in 0 .. V_Width - 1 loop
                     Block_Values (Step, Index) := Val_Row (Index);
                  end loop;

                  for Head in 0 .. Item.Heads - 1 loop
                     declare
                        Source_Head : constant Natural := Head / Group;
                        Scores  : Real_Vector (0 .. Step) := [others => 0.0];
                        Largest : Long_Float;
                        Total   : Long_Float := 0.0;
                     begin
                        for Past in 0 .. Step loop
                           for Component in 0 .. Item.Head_Size - 1 loop
                              Scores (Past) := Scores (Past)
                                + Query (Head * Item.Head_Size + Component)
                                  * Block_Keys
                                      (Past,
                                       Source_Head * Item.Head_Size
                                       + Component);
                           end loop;
                           Scores (Past) := Scores (Past) * Scale;
                        end loop;

                        Largest := Scores (0);
                        for Past in 0 .. Step loop
                           if Scores (Past) > Largest then
                              Largest := Scores (Past);
                           end if;
                        end loop;
                        for Past in 0 .. Step loop
                           Scores (Past) :=
                             Functions.Exp (Scores (Past) - Largest);
                           Total := Total + Scores (Past);
                        end loop;

                        for Component in 0 .. Item.Value_Size - 1 loop
                           declare
                              Sum : Long_Float := 0.0;
                           begin
                              for Past in 0 .. Step loop
                                 Sum := Sum
                                   + Scores (Past)
                                     * Block_Values
                                         (Past,
                                          Source_Head * Item.Value_Size
                                          + Component);
                              end loop;
                              Blended (Head * Item.Value_Size + Component) :=
                                Sum / Total;
                           end;
                        end loop;
                     end;
                  end loop;

                  for Index in 0 .. B_Width - 1 loop
                     Blended (Index) :=
                       Blended (Index) * Logistic (Head_Gate (Index));
                  end loop;
                  Project (Block.Attention_Out, Blended, Normed);
                  for Index in 0 .. Width - 1 loop
                     Input (Index) := Input (Index) + Normed (Index);
                  end loop;

                  Normalize (Input, Block.Feed_Norm.all, Normed);
                  Feed_Forward (Block, Normed);
                  for Index in 0 .. Width - 1 loop
                     Input (Index) := Input (Index) + Normed (Index);
                  end loop;
               end;
            end loop;

            --  What the block made at the last position, through the
            --  block's own normalization and the model's head.
            Normalize (Input, Item.Next_Head_Norm.all, Normed);
            Project (Item.Output, Normed, Logits);

            Free_History (Block_Keys);
            Free_History (Block_Values);
         end;
      elsif Item.Output /= null then
         --  RWKV6 among them: its last normalization is a layer norm with a
         --  shift, like its per-block ones, as llama.cpp's graph states it
         --  (LLM_NORM over output_norm and output_norm_b). Both this and
         --  the engine divided by the root mean square here and agreed with
         --  each other about a model neither computed.
         if Item.Kind in Falcon | Phi2 | GPT2 | Starcoder2 | Stablelm | Gptneox | Mpt
           | Command_R | Rwkv6
         then
            Normalize_Centred
              (State, Item.Output_Norm.all, Item.Output_Norm_Bias, Normed);
         else
            Normalize (State, Item.Output_Norm.all, Normed);
         end if;
         Project (Item.Output, Normed, Logits);
      end if;

      if Item.Output_Bias /= null then
         for Index in Logits'Range loop
            Logits (Index) :=
              Logits (Index)
              + Item.Output_Bias.all
                  (Item.Output_Bias'First + Index - Logits'First);
         end loop;
      end if;

      --  Granite divides its logits by a scalar the file carries, before
      --  any bound. It states no bound, so the order is moot, but the
      --  division is the last thing the model does to them.
      if Item.Kind in Granite | Granite_MoE and then Item.Logit_Mul /= 0.0 then
         for Index in Logits'Range loop
            Logits (Index) := Logits (Index) / Item.Logit_Mul;
         end loop;
      end if;

      --  Command-R multiplies by its scale where Granite divides by its.
      if Item.Kind = Command_R and then Item.Logit_Scale /= 0.0 then
         for Index in Logits'Range loop
            Logits (Index) := Logits (Index) * Item.Logit_Scale;
         end loop;
      end if;

      --  And the bound on the logits, which is the last thing the model
      --  does and the first thing a caller sees.
      if Item.Logit_Cap > 0.0 then
         for Index in Logits'Range loop
            Logits (Index) :=
              Item.Logit_Cap * Hyperbolic (Logits (Index) / Item.Logit_Cap);
         end loop;
      end if;

      Free_History (Keys);
      Free_History (Values);
      Free_History (Whole);
      Free_History (Queries);
      Free_History (Kept);
      Free_History (Linear_Rows);
      Ok := True;
   exception
      when others =>
         Free_History (Keys);
         Free_History (Values);
         Free_History (Whole);
         Free_History (Queries);
         Free_History (Kept);
         Free_History (Linear_Rows);
         Ok := False;
   end Evaluate;

   procedure Round_Byte_Inputs (Item : in out Model; On : Boolean) is
   begin
      Item.Byte_Inputs := On;
   end Round_Byte_Inputs;

   function Has_Byte_Inputs (Item : Model) return Boolean is
     (not Item.Byte_Matrices.Is_Empty);

   ----------------------------
   -- Round_Cache_To_Nibbles --
   ----------------------------

   procedure Round_Cache_To_Nibbles (Item : in out Model; On : Boolean) is
   begin
      Item.Key_Rounding := (if On then To_Nibbles else Unrounded);
      Item.Value_Rounding := Item.Key_Rounding;
   end Round_Cache_To_Nibbles;

   -----------------
   -- Round_Cache --
   -----------------

   procedure Round_Cache
     (Item : in out Model; Keys, Values : Cache_Rounding) is
   begin
      Item.Key_Rounding := Keys;
      Item.Value_Rounding := Values;
   end Round_Cache;

   ---------
   -- Run --
   ---------

   procedure Run
     (Item   : in out Model;
      Tokens : Token_Vector;
      Logits : out Real_Vector;
      Ok     : out Boolean)
   is
      Nothing : Real_Vector (1 .. 0);
   begin
      Evaluate (Item, Tokens, Logits, Nothing, False, Ok);
   end Run;

   ----------------
   -- Run_States --
   ----------------

   function Drafts (Item : Model) return Boolean
   is (Item.Loaded and then Item.Next_Layers > 0);

   -----------
   -- Draft --
   -----------

   procedure Draft
     (Item   : in out Model;
      Tokens : Token_Vector;
      Next   : Natural;
      Logits : out Real_Vector;
      Ok     : out Boolean)
   is
      Nothing : Real_Vector (1 .. 0);
   begin
      Evaluate (Item, Tokens, Logits, Nothing, False, Ok, Draft_Token => Next);
   end Draft;

   procedure Run_States
     (Item   : in out Model;
      Tokens : Token_Vector;
      States : out Real_Vector;
      Ok     : out Boolean)
   is
      Nothing : Real_Vector (1 .. 0);
   begin
      Evaluate (Item, Tokens, Nothing, States, True, Ok);
   end Run_States;

end Reference_Transformer;
