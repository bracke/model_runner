package body Model_Runner.Cache_Codecs.Transformed_Four_Bit is

   use type Interfaces.Unsigned_32;
   use type Interfaces.Unsigned_8;
   use type N.Real;
   use type N.Wide_Real;

   type Direction is (Forward, Inverse);

   function Buffers_Match
     (Elements : Element_Count;
      Codes    : Byte_Array;
      Scales   : Real_Array) return Boolean
   is (Element_Count (Codes'Length) = Code_Bytes (Elements)
       and then Element_Count (Scales'Length) = Scale_Count (Elements));

   function Positive_Sign (Offset : Element_Count) return Boolean
   is ((Interfaces.Shift_Right
          (Sign_Mask, Natural (Offset mod Group_Size)) and 1) = 0);

   procedure Clear (Item : out Byte_Array) is
   begin
      Item := [others => 0];
   end Clear;

   procedure Clear (Item : out Real_Array) is
   begin
      Item := [others => 0.0];
   end Clear;

   --  Apply one side of R = H.D, independently in each group. H is the
   --  normalized Walsh-Hadamard matrix and D is Sign_Mask. R preserves dot
   --  products. Its inverse is D.H.
   procedure Transform
     (Source : Real_Array;
      Target : out Real_Array;
      Way    : Direction;
      Valid  : out Boolean)
   is
      Scratch : N.Wide_Real_Array (0 .. Group_Size - 1);
      Base    : Element_Count := 0;
   begin
      Clear (Target);
      Valid := Target'Length = Source'Length;
      if not Valid or else Source'Length = 0 then
         return;
      end if;

      while Base < Element_Count (Source'Length) loop
         declare
            Span : constant Element_Count :=
              Element_Count'Min
                (Group_Size, Element_Count (Source'Length) - Base);
            Used : Element_Count := 0;
         begin
            while Used < Span loop
               declare
                  Left  : constant Element_Count := Span - Used;
                  Width : Element_Count := 1;
               begin
                  while Width * 2 <= Left loop
                     Width := Width * 2;
                  end loop;

                  for Index in 0 .. Width - 1 loop
                     declare
                        Value : constant Real :=
                          Source
                            (Source'First + Base + Used + Index);
                     begin
                        if not N.Is_Finite (Value) then
                           Valid := False;
                           return;
                        end if;
                        Scratch (Index) := N.Wide_Real (Value);
                        if Way = Forward
                          and then not Positive_Sign (Used + Index)
                        then
                           Scratch (Index) := -Scratch (Index);
                        end if;
                     end;
                  end loop;

                  declare
                     Step : Element_Count := 1;
                  begin
                     while Step < Width loop
                        declare
                           Block : Element_Count := 0;
                        begin
                           while Block < Width loop
                              for Index in 0 .. Step - 1 loop
                                 declare
                                    A : constant Wide_Real :=
                                      Scratch (Block + Index);
                                    B : constant Wide_Real :=
                                      Scratch (Block + Step + Index);
                                 begin
                                    Scratch (Block + Index) := A + B;
                                    Scratch (Block + Step + Index) := A - B;
                                 end;
                              end loop;
                              Block := Block + Step * 2;
                           end loop;
                        end;
                        Step := Step * 2;
                     end loop;
                  end;

                  declare
                     Normalizer : constant Wide_Real :=
                       1.0 / N.Sqrt (Wide_Real (Width));
                  begin
                     for Index in 0 .. Width - 1 loop
                        declare
                           Value : Wide_Real := Scratch (Index) * Normalizer;
                        begin
                           if Way = Inverse
                             and then not Positive_Sign (Used + Index)
                           then
                              Value := -Value;
                           end if;
                           if not N.Is_Finite (Value)
                             or else abs Value > Wide_Real (Real'Last)
                           then
                              Valid := False;
                              return;
                           end if;
                           Target
                             (Target'First + Base + Used + Index) := Real (Value);
                        end;
                     end loop;
                  end;
                  Used := Used + Width;
               end;
            end loop;
            Base := Base + Span;
         end;
      end loop;
   exception
      when Constraint_Error =>
         Clear (Target);
         Valid := False;
   end Transform;

   procedure Rotate_Key
     (Source : Real_Array;
      Target : out Real_Array;
      Valid  : out Boolean;
      Wide   : Boolean := False)
   is
      Whole : constant Element_Count := Element_Count (Source'Length) / Group_Size * Group_Size;
   begin
      --  The whole groups through the batched rotation, the same bits as
      --  Transform's (Encode_Key's test holds the two together); the
      --  short tail, if any, through Transform, which starts it as a group
      --  of its own exactly as it would have.
      if Whole = 0 or else Target'Length /= Source'Length then
         Transform (Source, Target, Forward, Valid);
         return;
      end if;
      begin
         Target := Source;
         Rotate_Rows (Target (Target'First .. Target'First + Whole - 1), Group_Size, Whole / Group_Size, Valid, Wide);
         if Valid then
            for Index in 0 .. Whole - 1 loop
               if not N.Is_Finite (Target (Target'First + Index)) then
                  Valid := False;
               end if;
            end loop;
         end if;
      exception
         when Constraint_Error => Valid := False;
      end;
      if Valid and then Whole < Element_Count (Source'Length) then
         declare
            Tail : Real_Array (0 .. Element_Count (Source'Length) - Whole - 1);
         begin
            Transform (Source (Source'First + Whole .. Source'Last), Tail, Forward, Valid);
            Target (Target'First + Whole .. Target'Last) := Tail;
         end;
      end if;
      if not Valid then
         Clear (Target);
      end if;
   end Rotate_Key;

   --  Groups First .. First + Taken - 1 of rows that are whole groups end
   --  to end, a group a lane, Taken being Group_Lanes or 1: each lane's
   --  arithmetic is Transform's -- the same sign, the same butterflies in
   --  the same order, the same normalizer -- with every loop's bounds
   --  fixed, so that the lanes run side by side.
   Group_Lanes : constant := 8;
   subtype Coordinate is Element_Count range 0 .. Group_Size - 1;
   subtype Group_Lane is Element_Count range 0 .. Group_Lanes - 1;
   type Wide_Signs is array (Coordinate) of Wide_Real;

   procedure Rotate_Block
     (Rows : in out Real_Array; First : Element_Count; Taken : Element_Count);
   procedure Rotate_Block_Wide
     (Rows : in out Real_Array; First : Element_Count; Taken : Element_Count);
   --  The same block for processors with the 512-bit set: eight binary64
   --  lanes a register where the baseline has two. Sign changes are exact,
   --  so whether GCC fuses a product into an addition changes no result.
   pragma Machine_Attribute
     (Rotate_Block_Wide, "target", "avx512f,avx512vl,avx512dq,avx2,fma");

   procedure Rotate_Block
     (Rows : in out Real_Array; First : Element_Count; Taken : Element_Count)
   is
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      Normalizer : constant Wide_Real := 1.0 / N.Sqrt (Wide_Real (Group_Size));
      Signs : constant Wide_Signs :=
        [for C in Coordinate => (if Positive_Sign (C) then 1.0 else -1.0)];
      Scratch : array (Coordinate, Group_Lane) of Wide_Real := [others => [others => 0.0]];
      Step : Element_Count := 1;
   begin
      for L in 0 .. Taken - 1 loop
         for C in Coordinate loop
            Scratch (C, L) :=
              Wide_Real (Rows (Rows'First + (First + L) * Group_Size + C)) * Signs (C);
         end loop;
      end loop;
      while Step < Group_Size loop
         for Pair in 0 .. Group_Size / 2 - 1 loop
            declare
               Low : constant Coordinate := (Pair / Step) * 2 * Step + Pair mod Step;
               High : constant Coordinate := Low + Step;
            begin
               for L in Group_Lane loop
                  declare
                     A : constant Wide_Real := Scratch (Low, L);
                     B : constant Wide_Real := Scratch (High, L);
                  begin
                     Scratch (Low, L) := A + B;
                     Scratch (High, L) := A - B;
                  end;
               end loop;
            end;
         end loop;
         Step := Step * 2;
      end loop;
      for L in 0 .. Taken - 1 loop
         for C in Coordinate loop
            Rows (Rows'First + (First + L) * Group_Size + C) :=
              Real (Scratch (C, L) * Normalizer);
         end loop;
      end loop;
   end Rotate_Block;

   procedure Rotate_Block_Wide
     (Rows : in out Real_Array; First : Element_Count; Taken : Element_Count)
   is
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      Normalizer : constant Wide_Real := 1.0 / N.Sqrt (Wide_Real (Group_Size));
      Signs : constant Wide_Signs :=
        [for C in Coordinate => (if Positive_Sign (C) then 1.0 else -1.0)];
      Scratch : array (Coordinate, Group_Lane) of Wide_Real := [others => [others => 0.0]];
      Step : Element_Count := 1;
   begin
      for L in 0 .. Taken - 1 loop
         for C in Coordinate loop
            Scratch (C, L) :=
              Wide_Real (Rows (Rows'First + (First + L) * Group_Size + C)) * Signs (C);
         end loop;
      end loop;
      while Step < Group_Size loop
         for Pair in 0 .. Group_Size / 2 - 1 loop
            declare
               Low : constant Coordinate := (Pair / Step) * 2 * Step + Pair mod Step;
               High : constant Coordinate := Low + Step;
            begin
               for L in Group_Lane loop
                  declare
                     A : constant Wide_Real := Scratch (Low, L);
                     B : constant Wide_Real := Scratch (High, L);
                  begin
                     Scratch (Low, L) := A + B;
                     Scratch (High, L) := A - B;
                  end;
               end loop;
            end;
         end loop;
         Step := Step * 2;
      end loop;
      for L in 0 .. Taken - 1 loop
         for C in Coordinate loop
            Rows (Rows'First + (First + L) * Group_Size + C) :=
              Real (Scratch (C, L) * Normalizer);
         end loop;
      end loop;
   end Rotate_Block_Wide;

   procedure Rotate_Rows
     (Rows : in out Real_Array; Width, Count : Element_Count; Valid : out Boolean;
      Wide : Boolean := False)
   is
      Groups : Element_Count;
      At_Group : Element_Count := 0;
   begin
      Valid := False;
      if Width = 0 or else Width mod Group_Size /= 0 or else Count = 0
        or else Count > Rows'Length / Width
      then
         return;
      end if;
      Groups := Count * Width / Group_Size;
      for Index in 0 .. Count * Width - 1 loop
         declare
            --  Inspect the representation before loading an untrusted element as a finite Ada scalar.
            Raw : Interfaces.Unsigned_32 with Import, Address => Rows (Rows'First + Index)'Address;
         begin
            if (Raw and 16#7F80_0000#) = 16#7F80_0000# then
               return;
            end if;
         end;
      end loop;
      while At_Group < Groups loop
         declare
            Taken : constant Element_Count := (if Groups - At_Group >= Group_Lanes then Group_Lanes else 1);
         begin
            if Wide then
               Rotate_Block_Wide (Rows, At_Group, Taken);
            else
               Rotate_Block (Rows, At_Group, Taken);
            end if;
            At_Group := At_Group + Taken;
         end;
      end loop;
      Valid := True;
   end Rotate_Rows;

   procedure Restore_Key
     (Source : Real_Array;
      Target : out Real_Array;
      Valid  : out Boolean) is
   begin
      Transform (Source, Target, Inverse, Valid);
   end Restore_Key;

   procedure Pack
     (Source : Real_Array;
      Codes  : out Byte_Array;
      Scales : out Real_Array;
      Valid  : out Boolean)
   is
      Base : Element_Count := 0;
   begin
      Clear (Codes);
      Clear (Scales);
      Valid := Buffers_Match
        (Element_Count (Source'Length), Codes, Scales);
      if not Valid or else Source'Length = 0 then
         return;
      end if;

      while Base < Element_Count (Source'Length) loop
         declare
            Span : constant Element_Count :=
              Element_Count'Min
                (Group_Size, Element_Count (Source'Length) - Base);
            Largest : Real := 0.0;
            Signed  : Real := 0.0;
         begin
            for Index in 0 .. Span - 1 loop
               declare
                  Value : constant Real := Source (Source'First + Base + Index);
               begin
                  if not N.Is_Finite (Value) then
                     Valid := False;
                     return;
                  end if;
                  if abs Value > Largest then
                     Largest := abs Value;
                     Signed := Value;
                  end if;
               end;
            end loop;

            declare
               Scale   : constant Real := Signed / (-8.0);
               Inverse : constant Real :=
                 (if Scale = 0.0 then 0.0 else 1.0 / Scale);
            begin
               Scales (Scales'First + Base / Group_Size) := Scale;
               for Index in 0 .. Span - 1 loop
                  declare
                     Level : constant Real :=
                       N.Floor
                         (Source (Source'First + Base + Index) * Inverse + 8.5);
                     Nibble : constant Byte :=
                       Byte
                         (Integer
                            (Real'Max (0.0, Real'Min (15.0, Level))));
                     Where : constant Element_Count :=
                       Codes'First + (Base + Index) / 2;
                  begin
                     if (Base + Index) mod 2 = 0 then
                        Codes (Where) := Nibble;
                     else
                        Codes (Where) := Codes (Where) or Nibble * 16;
                     end if;
                  end;
               end loop;
            end;
            Base := Base + Span;
         end;
      end loop;
   exception
      when Constraint_Error =>
         Clear (Codes);
         Clear (Scales);
         Valid := False;
   end Pack;

   function Unpack
     (Codes   : Byte_Array;
      Scales  : Real_Array;
      Element : Element_Count) return Real
   is
      Octet : constant Byte := Codes (Codes'First + Element / 2);
      Level : constant Integer :=
        (if Element mod 2 = 0
         then Integer (Octet and 15)
         else Integer (Interfaces.Shift_Right (Octet, 4) and 15));
   begin
      return Real (Level - 8)
        * Scales (Scales'First + Element / Group_Size);
   end Unpack;

   procedure Encode_Key
     (Source : Real_Array;
      Codes  : out Byte_Array;
      Scales : out Real_Array;
      Valid  : out Boolean;
      Wide   : Boolean := False)
   is
      Rotated : Real_Array (Source'Range);
   begin
      --  Whole groups take the batched rotation, a group a lane: the same
      --  signs, butterflies and normalizer in the same order as Transform,
      --  so the same bits, at a tenth of the cost a generated token's keys
      --  paid in Transform's general loops.
      if Source'Length > 0 and then Element_Count (Source'Length) mod Group_Size = 0 then
         begin
            Rotated := Source;
            Rotate_Rows (Rotated, Group_Size, Element_Count (Source'Length) / Group_Size, Valid, Wide);
            if Valid then
               for Value of Rotated loop
                  if not N.Is_Finite (Value) then
                     Valid := False;
                  end if;
               end loop;
            end if;
         exception
            when Constraint_Error => Valid := False;
         end;
         if not Valid then
            Clear (Codes);
            Clear (Scales);
            return;
         end if;
         Pack (Rotated, Codes, Scales, Valid);
         return;
      end if;
      Rotate_Key (Source, Rotated, Valid);
      if not Valid then
         Clear (Codes);
         Clear (Scales);
         return;
      end if;
      Pack (Rotated, Codes, Scales, Valid);
   end Encode_Key;

   procedure Decode_Key
     (Codes  : Byte_Array;
      Scales : Real_Array;
      Target : out Real_Array;
      Valid  : out Boolean)
   is
      Rotated : Real_Array (Target'Range);
   begin
      Clear (Target);
      Valid := Buffers_Match
        (Element_Count (Target'Length), Codes, Scales);
      if not Valid or else Target'Length = 0 then
         return;
      end if;
      for Offset in 0 .. Element_Count (Target'Length) - 1 loop
         Rotated (Rotated'First + Offset) := Unpack (Codes, Scales, Offset);
      end loop;
      Restore_Key (Rotated, Target, Valid);
   end Decode_Key;

   function Score_Key
     (Query  : Real_Array;
      Codes  : Byte_Array;
      Scales : Real_Array;
      Valid  : out Boolean) return Wide_Real
   is
      Rotated : Real_Array (Query'Range);
      Total   : Wide_Real := 0.0;
   begin
      Valid := Buffers_Match
        (Element_Count (Query'Length), Codes, Scales);
      if not Valid or else Query'Length = 0 then
         return 0.0;
      end if;
      Rotate_Key (Query, Rotated, Valid);
      if not Valid then
         return 0.0;
      end if;
      for Offset in 0 .. Element_Count (Query'Length) - 1 loop
         Total := Total
           + Wide_Real (Rotated (Rotated'First + Offset))
             * Wide_Real (Unpack (Codes, Scales, Offset));
      end loop;
      Valid := N.Is_Finite (Total);
      return (if Valid then Total else 0.0);
   exception
      when Constraint_Error =>
         Valid := False;
         return 0.0;
   end Score_Key;

   procedure Encode_Value
     (Source : Real_Array;
      Codes  : out Byte_Array;
      Scales : out Real_Array;
      Valid  : out Boolean) is
   begin
      Pack (Source, Codes, Scales, Valid);
   end Encode_Value;

   procedure Accumulate_Value
     (Weight : Real;
      Codes  : Byte_Array;
      Scales : Real_Array;
      Target : in out Real_Array;
      Valid  : out Boolean) is
   begin
      Valid := N.Is_Finite (Weight)
        and then Buffers_Match
          (Element_Count (Target'Length), Codes, Scales);
      if not Valid or else Target'Length = 0 then
         return;
      end if;
      for Offset in 0 .. Element_Count (Target'Length) - 1 loop
         declare
            Value : constant Wide_Real :=
              Wide_Real (Target (Target'First + Offset))
              + Wide_Real (Weight) * Wide_Real (Unpack (Codes, Scales, Offset));
         begin
            if not N.Is_Finite (Value)
              or else abs Value > Wide_Real (Real'Last)
            then
               Valid := False;
               return;
            end if;
            Target (Target'First + Offset) := Real (Value);
         end;
      end loop;
   exception
      when Constraint_Error =>
         Valid := False;
   end Accumulate_Value;

   procedure Finish_Value
     (Target : Real_Array;
      Valid  : out Boolean) is
   begin
      Valid := (for all Value of Target => N.Is_Finite (Value));
   end Finish_Value;

end Model_Runner.Cache_Codecs.Transformed_Four_Bit;
