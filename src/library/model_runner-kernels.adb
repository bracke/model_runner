with Ada.Unchecked_Conversion;
with Interfaces;
with System;
with System.Storage_Elements;
with System.Machine_Code;

package body Model_Runner.Kernels is

   --  Every value here derives from weights a model file supplied, so a
   --  not-a-number or an infinity is possible input, and this package guards
   --  against it explicitly: RMS_Norm rejects a non-finite gain, Softmax a
   --  non-finite term or total, and All_Finite exists for callers to ask.
   --  Validity checking raises when such a value is read, which is before any
   --  of those guards can run, so it would replace each diagnostic with an
   --  exception. Bounds and range checking are untouched.
   pragma Suppress (Validity_Check);

   use type Model_Runner.Numerics.Element_Count;
   use type Model_Runner.Numerics.Real;
   use type Model_Runner.Numerics.Wide_Real;

   package N renames Model_Runner.Numerics;

   --  Set by the host backend before evaluation; model arithmetic never queries the host.
   Wide_Lanes : Boolean := False;
   Deep_Lanes : Boolean := False;

   --  Written out rather than taken from Ada.Numerics, which declares it in
   --  a fixed precision this package does not otherwise depend on.
   Pi : constant N.Wide_Real := 3.14159_26535_89793_23846;

   ---------
   -- Add --
   ---------

   procedure Add (Target : in out Real_Array; Addend : Real_Array) is
   begin
      if Target'Length /= Addend'Length then
         return;
      end if;

      --  The guard above is the whole proof: every index below is First
      --  plus something under Length, on both arrays. Left in, the checks
      --  were a compare and a jump on overflow for every element, and
      --  the residual add of a 2048-wide row ran at a scalar's pace --
      --  a mixture's eight scaled answers summed into a row cost 0.07 ms
      --  a layer for four positions. Without them the loop is lanes.
      declare
         pragma Suppress (Index_Check);
         pragma Suppress (Range_Check);
         pragma Suppress (Overflow_Check);
      begin
         for Index in 0 .. Element_Count (Target'Length) - 1 loop
            Target (Target'First + Index) :=
              Target (Target'First + Index) + Addend (Addend'First + Index);
         end loop;
      end;
   end Add;

   --------------
   -- Multiply --
   --------------

   procedure Multiply (Target : in out Real_Array; Factor : Real_Array) is
   begin
      if Target'Length /= Factor'Length then
         return;
      end if;

      --  As Add: the guard is the proof, and the loop is lanes without
      --  the checks.
      declare
         pragma Suppress (Index_Check);
         pragma Suppress (Range_Check);
         pragma Suppress (Overflow_Check);
      begin
         for Index in 0 .. Element_Count (Target'Length) - 1 loop
            Target (Target'First + Index) :=
              Target (Target'First + Index) * Factor (Factor'First + Index);
         end loop;
      end;
   end Multiply;

   -----------
   -- Scale --
   -----------

   procedure Scale (Target : in out Real_Array; Factor : Real) is
      --  Nothing here can be out of range: the loop is the array's own.
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Overflow_Check);
   begin
      for Index in Target'Range loop
         Target (Index) := Target (Index) * Factor;
      end loop;
   end Scale;

   procedure Weighted_Sum (Target : in out Real_Array; Values, Weights : Real_Array) is
      Width : constant Element_Count := Target'Length;
      At_Index : Element_Count := 0;
      procedure Wide (Count : Element_Count);
      pragma Machine_Attribute (Wide, "target", "avx2");
      pragma No_Inline (Wide);
      procedure Wide (Count : Element_Count) is
         use System.Storage_Elements;
         type Address_Table is array (0 .. 5) of System.Address;
         Arguments : aliased Address_Table :=
           [Target (Target'First)'Address, Values (Values'First)'Address, Weights (Weights'First)'Address,
            To_Address (Integer_Address (Width * 4)), To_Address (Integer_Address (Weights'Length)),
            To_Address (Integer_Address (Count * 4))];
      begin
         --  Four independent output vectors stay in registers through every
         --  expert in the original rank order. No intermediate sum or scaled
         --  expert row is written back; raw expert scratch is not consumed again.
         System.Machine_Code.Asm
          ("movq 0(%0), %%rdi" & ASCII.LF &
           "movq 8(%0), %%rsi" & ASCII.LF &
           "movq 16(%0), %%r8" & ASCII.LF &
           "movq 24(%0), %%rcx" & ASCII.LF &
           "movq 32(%0), %%r9" & ASCII.LF &
           "movq 40(%0), %%r12" & ASCII.LF &
           "xorq %%r10, %%r10" & ASCII.LF &
           "1:" & ASCII.LF &
           "vxorps %%ymm1, %%ymm1, %%ymm1" & ASCII.LF &
           "vxorps %%ymm2, %%ymm2, %%ymm2" & ASCII.LF &
           "vxorps %%ymm3, %%ymm3, %%ymm3" & ASCII.LF &
           "vxorps %%ymm4, %%ymm4, %%ymm4" & ASCII.LF &
           "leaq (%%rsi,%%r10), %%rax" & ASCII.LF &
           "xorq %%rdx, %%rdx" & ASCII.LF &
           "2:" & ASCII.LF &
           "vbroadcastss (%%r8,%%rdx,4), %%ymm0" & ASCII.LF &
           "vmovups 0(%%rax), %%ymm5" & ASCII.LF &
           "vmovups 32(%%rax), %%ymm6" & ASCII.LF &
           "vmovups 64(%%rax), %%ymm7" & ASCII.LF &
           "vmovups 96(%%rax), %%ymm8" & ASCII.LF &
           "vmulps %%ymm0, %%ymm5, %%ymm5" & ASCII.LF &
           "vmulps %%ymm0, %%ymm6, %%ymm6" & ASCII.LF &
           "vmulps %%ymm0, %%ymm7, %%ymm7" & ASCII.LF &
           "vmulps %%ymm0, %%ymm8, %%ymm8" & ASCII.LF &
           "vaddps %%ymm5, %%ymm1, %%ymm1" & ASCII.LF &
           "vaddps %%ymm6, %%ymm2, %%ymm2" & ASCII.LF &
           "vaddps %%ymm7, %%ymm3, %%ymm3" & ASCII.LF &
           "vaddps %%ymm8, %%ymm4, %%ymm4" & ASCII.LF &
           "addq %%rcx, %%rax" & ASCII.LF &
           "incq %%rdx" & ASCII.LF &
           "cmpq %%r9, %%rdx" & ASCII.LF &
           "jne 2b" & ASCII.LF &
           "vmovups %%ymm1, 0(%%rdi,%%r10)" & ASCII.LF &
           "vmovups %%ymm2, 32(%%rdi,%%r10)" & ASCII.LF &
           "vmovups %%ymm3, 64(%%rdi,%%r10)" & ASCII.LF &
           "vmovups %%ymm4, 96(%%rdi,%%r10)" & ASCII.LF &
           "addq $128, %%r10" & ASCII.LF &
           "cmpq %%r12, %%r10" & ASCII.LF &
           "jne 1b" & ASCII.LF &
           "vzeroupper",
           Inputs => System.Address'Asm_Input ("r", Arguments'Address),
           Clobber => "rax,rcx,rdx,rsi,rdi,r8,r9,r10,r12,"
             & "ymm0,ymm1,ymm2,ymm3,ymm4,ymm5,ymm6,ymm7,ymm8,cc,memory", Volatile => True);
      end Wide;
   begin
      if Width = 0 then
         return;
      end if;
      if Values'Length mod Width /= 0 or else Values'Length / Width /= Weights'Length then
         return;
      end if;
      if Weights'Length = 0 then
         Target := [others => 0.0];
         return;
      end if;
      if Wide_Lanes and then Width >= 32 then
         At_Index := Width / 32 * 32;
         Wide (At_Index);
      end if;
      declare
         Scratch : Real_Array (0 .. 31);
         First : Element_Count := At_Index;
      begin
         --  Use the original primitives for short tails and unsupported
         --  hosts, including their operand order for non-finite payloads.
         --  Scratch is bounded independently of the model width.
         while First < Width loop
            declare
               Here : constant Element_Count := Element_Count'Min (32, Width - First);
               Into : Real_Array renames Target (Target'First + First .. Target'First + First + Here - 1);
            begin
               Into := [others => 0.0];
               for Expert in Element_Count range 0 .. Element_Count (Weights'Length) - 1 loop
                  Scratch (0 .. Here - 1) := Values
                    (Values'First + Expert * Width + First .. Values'First + Expert * Width + First + Here - 1);
                  Scale (Scratch (0 .. Here - 1), Weights (Weights'First + Expert));
                  Add (Into, Scratch (0 .. Here - 1));
               end loop;
               First := First + Here;
            end;
         end loop;
      end;
   end Weighted_Sum;

   ---------
   -- Dot --
   ---------

   function Dot (Left, Right : Real_Array) return Real is
      Sum : Wide_Real := 0.0;
   begin
      if Left'Length /= Right'Length then
         return 0.0;
      end if;

      for Index in 0 .. Element_Count (Left'Length) - 1 loop
         Sum := Sum
           + Wide_Real (Left (Left'First + Index))
             * Wide_Real (Right (Right'First + Index));
      end loop;

      return Real (Sum);
   end Dot;

   --------------
   -- Head_Dot --
   --------------

   --  Set once at a backend's elaboration and read thereafter.
   procedure Use_Wide_Lanes (Allowed : Boolean) is
   begin
      Wide_Lanes := Allowed;
   end Use_Wide_Lanes;

   procedure Use_Deep_Lanes (Allowed : Boolean) is
   begin
      Deep_Lanes := Allowed;
   end Use_Deep_Lanes;

   procedure Relative_Scores_Eight
     (Scores : in out Real_Array; Relative, Table : Real_Array;
      Distance, Extent : Element_Count; Scale, Sink : Real; Handled : out Boolean)
   is
      type Indices is array (Element_Count range 0 .. 7) of Interfaces.Integer_32;
      Offsets, Masks : Indices := [others => 0];
      use type Interfaces.Integer_32;
      Width : constant Element_Count := Relative'Length;
      Active : Boolean := False;
   begin
      Handled := False;
      if not Wide_Lanes or else Scores'Length /= 8 or else Distance < 7
        or else Width = 0 or else Extent > Element_Count (Table'Length) / Width
        or else Extent > Element_Count (Interfaces.Integer_32'Last) / Width
      then
         return;
      end if;
      if Width = 16 and then Distance < Extent then
         --  The native Inkling table has sixteen channels per distance.
         --  Load eight complete rows in two halves and transpose in registers,
         --  rather than gathering each channel. Channels still accumulate in
         --  order with separate binary32 multiplies and adds. Partial windows
         --  retain the masked gather below.
         System.Machine_Code.Asm
           ("movq %0, %%r8" & ASCII.LF
            & "movq %1, %%rsi" & ASCII.LF
            & "movq %2, %%rdi" & ASCII.LF
            & "movl $2, %%ecx" & ASCII.LF
            & "vxorps %%ymm0, %%ymm0, %%ymm0" & ASCII.LF
            & "1:" & ASCII.LF
            & "vmovups 0(%%rdi), %%ymm1" & ASCII.LF
            & "vmovups -64(%%rdi), %%ymm2" & ASCII.LF
            & "vmovups -128(%%rdi), %%ymm3" & ASCII.LF
            & "vmovups -192(%%rdi), %%ymm4" & ASCII.LF
            & "vmovups -256(%%rdi), %%ymm5" & ASCII.LF
            & "vmovups -320(%%rdi), %%ymm6" & ASCII.LF
            & "vmovups -384(%%rdi), %%ymm7" & ASCII.LF
            & "vmovups -448(%%rdi), %%ymm8" & ASCII.LF
            & "vunpcklps %%ymm2, %%ymm1, %%ymm9" & ASCII.LF
            & "vunpckhps %%ymm2, %%ymm1, %%ymm10" & ASCII.LF
            & "vunpcklps %%ymm4, %%ymm3, %%ymm11" & ASCII.LF
            & "vunpckhps %%ymm4, %%ymm3, %%ymm12" & ASCII.LF
            & "vunpcklps %%ymm6, %%ymm5, %%ymm13" & ASCII.LF
            & "vunpckhps %%ymm6, %%ymm5, %%ymm14" & ASCII.LF
            & "vunpcklps %%ymm8, %%ymm7, %%ymm15" & ASCII.LF
            & "vunpckhps %%ymm8, %%ymm7, %%ymm8" & ASCII.LF
            & "vshufps $0x44, %%ymm11, %%ymm9, %%ymm1" & ASCII.LF
            & "vshufps $0xee, %%ymm11, %%ymm9, %%ymm2" & ASCII.LF
            & "vshufps $0x44, %%ymm12, %%ymm10, %%ymm3" & ASCII.LF
            & "vshufps $0xee, %%ymm12, %%ymm10, %%ymm4" & ASCII.LF
            & "vshufps $0x44, %%ymm15, %%ymm13, %%ymm5" & ASCII.LF
            & "vshufps $0xee, %%ymm15, %%ymm13, %%ymm6" & ASCII.LF
            & "vshufps $0x44, %%ymm8, %%ymm14, %%ymm7" & ASCII.LF
            & "vshufps $0xee, %%ymm8, %%ymm14, %%ymm8" & ASCII.LF
            & "vperm2f128 $0x20, %%ymm5, %%ymm1, %%ymm9" & ASCII.LF
            & "vperm2f128 $0x20, %%ymm6, %%ymm2, %%ymm10" & ASCII.LF
            & "vperm2f128 $0x20, %%ymm7, %%ymm3, %%ymm11" & ASCII.LF
            & "vperm2f128 $0x20, %%ymm8, %%ymm4, %%ymm12" & ASCII.LF
            & "vperm2f128 $0x31, %%ymm5, %%ymm1, %%ymm13" & ASCII.LF
            & "vperm2f128 $0x31, %%ymm6, %%ymm2, %%ymm14" & ASCII.LF
            & "vperm2f128 $0x31, %%ymm7, %%ymm3, %%ymm15" & ASCII.LF
            & "vperm2f128 $0x31, %%ymm8, %%ymm4, %%ymm8" & ASCII.LF
            & "vbroadcastss 0(%%rsi), %%ymm1" & ASCII.LF
            & "vmulps %%ymm9, %%ymm1, %%ymm1" & ASCII.LF
            & "vaddps %%ymm1, %%ymm0, %%ymm0" & ASCII.LF
            & "vbroadcastss 4(%%rsi), %%ymm1" & ASCII.LF
            & "vmulps %%ymm10, %%ymm1, %%ymm1" & ASCII.LF
            & "vaddps %%ymm1, %%ymm0, %%ymm0" & ASCII.LF
            & "vbroadcastss 8(%%rsi), %%ymm1" & ASCII.LF
            & "vmulps %%ymm11, %%ymm1, %%ymm1" & ASCII.LF
            & "vaddps %%ymm1, %%ymm0, %%ymm0" & ASCII.LF
            & "vbroadcastss 12(%%rsi), %%ymm1" & ASCII.LF
            & "vmulps %%ymm12, %%ymm1, %%ymm1" & ASCII.LF
            & "vaddps %%ymm1, %%ymm0, %%ymm0" & ASCII.LF
            & "vbroadcastss 16(%%rsi), %%ymm1" & ASCII.LF
            & "vmulps %%ymm13, %%ymm1, %%ymm1" & ASCII.LF
            & "vaddps %%ymm1, %%ymm0, %%ymm0" & ASCII.LF
            & "vbroadcastss 20(%%rsi), %%ymm1" & ASCII.LF
            & "vmulps %%ymm14, %%ymm1, %%ymm1" & ASCII.LF
            & "vaddps %%ymm1, %%ymm0, %%ymm0" & ASCII.LF
            & "vbroadcastss 24(%%rsi), %%ymm1" & ASCII.LF
            & "vmulps %%ymm15, %%ymm1, %%ymm1" & ASCII.LF
            & "vaddps %%ymm1, %%ymm0, %%ymm0" & ASCII.LF
            & "vbroadcastss 28(%%rsi), %%ymm1" & ASCII.LF
            & "vmulps %%ymm8, %%ymm1, %%ymm1" & ASCII.LF
            & "vaddps %%ymm1, %%ymm0, %%ymm0" & ASCII.LF
            & "addq $32, %%rsi" & ASCII.LF
            & "addq $32, %%rdi" & ASCII.LF
            & "decl %%ecx" & ASCII.LF
            & "jnz 1b" & ASCII.LF
            & "vbroadcastss %3, %%ymm1" & ASCII.LF
            & "vbroadcastss %4, %%ymm2" & ASCII.LF
            & "vsubps %%ymm2, %%ymm0, %%ymm0" & ASCII.LF
            & "vmulps (%%r8), %%ymm1, %%ymm1" & ASCII.LF
            & "vaddps %%ymm0, %%ymm1, %%ymm1" & ASCII.LF
            & "vmovups %%ymm1, (%%r8)" & ASCII.LF
            & "vzeroupper",
            Inputs => [System.Address'Asm_Input ("r", Scores (Scores'First)'Address),
                       System.Address'Asm_Input ("r", Relative (Relative'First)'Address),
                       System.Address'Asm_Input ("r", Table (Table'First + Distance * Width)'Address),
                       Real'Asm_Input ("m", Scale), Real'Asm_Input ("m", Sink)],
            Clobber => "r8,rsi,rdi,rcx,ymm0,ymm1,ymm2,ymm3,ymm4,ymm5,ymm6,ymm7,ymm8,ymm9,"
              & "ymm10,ymm11,ymm12,ymm13,ymm14,ymm15,cc,memory", Volatile => True);
         Handled := True; return;
      end if;
      for Lane in Offsets'Range loop
         if Distance - Lane < Extent then
            Offsets (Lane) := Interfaces.Integer_32 ((Distance - Lane) * Width);
            Masks (Lane) := -1; Active := True;
         end if;
      end loop;
      if not Active then
         for Index in Scores'Range loop Scores (Index) := Scores (Index) * Scale + (0.0 - Sink); end loop;
         Handled := True; return;
      end if;
      System.Machine_Code.Asm
        ("vxorps %%ymm0, %%ymm0, %%ymm0" & ASCII.LF
         & "vmovdqu (%1), %%ymm1" & ASCII.LF
         & "vmovdqu (%2), %%ymm2" & ASCII.LF
         & "movq %3, %%rsi" & ASCII.LF
         & "movq %4, %%rdi" & ASCII.LF
         & "movq %5, %%rcx" & ASCII.LF
         & "1:" & ASCII.LF
         & "vxorps %%ymm4, %%ymm4, %%ymm4" & ASCII.LF
         & "vmovaps %%ymm2, %%ymm3" & ASCII.LF
         & "vgatherdps %%ymm3, (%%rdi,%%ymm1,4), %%ymm4" & ASCII.LF
         & "vbroadcastss (%%rsi), %%ymm5" & ASCII.LF
         & "vmulps %%ymm5, %%ymm4, %%ymm4" & ASCII.LF
         & "vandps %%ymm2, %%ymm4, %%ymm4" & ASCII.LF
         & "vaddps %%ymm4, %%ymm0, %%ymm0" & ASCII.LF
         & "addq $4, %%rsi" & ASCII.LF
         & "addq $4, %%rdi" & ASCII.LF
         & "decq %%rcx" & ASCII.LF
         & "jnz 1b" & ASCII.LF
         & "vbroadcastss %6, %%ymm5" & ASCII.LF
         & "vbroadcastss %7, %%ymm6" & ASCII.LF
         & "vsubps %%ymm6, %%ymm0, %%ymm0" & ASCII.LF
         & "vmulps (%0), %%ymm5, %%ymm5" & ASCII.LF
         & "vaddps %%ymm0, %%ymm5, %%ymm5" & ASCII.LF
         & "vmovups %%ymm5, (%0)" & ASCII.LF
         & "vzeroupper",
         Inputs => [System.Address'Asm_Input ("r", Scores (Scores'First)'Address),
                    System.Address'Asm_Input ("r", Offsets'Address),
                    System.Address'Asm_Input ("r", Masks'Address),
                    System.Address'Asm_Input ("r", Relative (Relative'First)'Address),
                    System.Address'Asm_Input ("r", Table (Table'First)'Address),
                    Element_Count'Asm_Input ("r", Width), Real'Asm_Input ("m", Scale), Real'Asm_Input ("m", Sink)],
         Clobber => "rsi,rdi,rcx,xmm0,xmm1,xmm2,xmm3,xmm4,xmm5,xmm6,cc,memory", Volatile => True);
      Handled := True;
   end Relative_Scores_Eight;

   --  Values into binary16, eight a step through VCVTPS2PH where every one
   --  of the eight is finite and either zero or at least the smallest
   --  binary16 subnormal -- where the instruction's rounding, to nearest
   --  and ties to even, is To_Half's to the bit -- and through To_Half
   --  where any is not: a NaN keeps To_Half's payload. Finite values,
   --  including those that round to the smallest subnormal, use the instruction. A
   --  picture's keys and values are ten million a block, converted one at
   --  a time they were a third of its attention.
   procedure To_Halves
     (Values : Real_Array;
      Halves : out Half_Array)
   is

      Count  : constant Element_Count := Values'Length;
      Blocks : constant Element_Count := Count / 8;
      Odd    : Interfaces.Unsigned_32 := 0;
   begin
      if Wide_Lanes and then Blocks > 0 then
         System.Machine_Code.Asm
           ("movl $0x7fffffff, %%eax"          & ASCII.LF
            & "vmovd %%eax, %%xmm3"            & ASCII.LF
            & "vbroadcastss %%xmm3, %%ymm3"    & ASCII.LF
            & "movl $0x7f800000, %%eax"        & ASCII.LF
            & "vmovd %%eax, %%xmm5"            & ASCII.LF
            & "vbroadcastss %%xmm5, %%ymm5"    & ASCII.LF
            & "xorl %0, %0"                    & ASCII.LF
            & "movq %1, %%rsi"                 & ASCII.LF
            & "movq %2, %%rdi"                 & ASCII.LF
            & "movq %3, %%rcx"                 & ASCII.LF
            & "1:"                             & ASCII.LF
            & "vmovups (%%rsi), %%ymm0"        & ASCII.LF
            & "vandps %%ymm3, %%ymm0, %%ymm1"  & ASCII.LF
            & "vcmpps $0x11, %%ymm5, %%ymm1, %%ymm2" & ASCII.LF
            & "vmovmskps %%ymm2, %%eax"        & ASCII.LF
            & "xorl $0xff, %%eax"              & ASCII.LF
            & "orl %%eax, %0"                  & ASCII.LF
            & "vcvtps2ph $0, %%ymm0, (%%rdi)"  & ASCII.LF
            & "addq $32, %%rsi"                & ASCII.LF
            & "addq $16, %%rdi"                & ASCII.LF
            & "decq %%rcx"                     & ASCII.LF
            & "jnz 1b"                         & ASCII.LF
            & "vzeroupper",
            Outputs  => Interfaces.Unsigned_32'Asm_Output ("=&r", Odd),
            Inputs   =>
              [System.Address'Asm_Input ("r", Values (Values'First)'Address),
               System.Address'Asm_Input ("r", Halves (Halves'First)'Address),
               Interfaces.Unsigned_64'Asm_Input
                 ("r", Interfaces.Unsigned_64 (Blocks))],
            Clobber  =>
              "rax,rcx,rsi,rdi,xmm0,xmm1,xmm2,xmm3,xmm5,cc,memory",
            Volatile => True);
      end if;

      if not Wide_Lanes or else Interfaces."/=" (Odd, 0) then
         for Index in Halves'Range loop
            Halves (Index) := N.To_Half
              (Values (Values'First + (Index - Halves'First)));
         end loop;
         return;
      end if;

      for Index in Blocks * 8 .. Count - 1 loop
         Halves (Halves'First + Index) :=
           N.To_Half (Values (Values'First + Index));
      end loop;
   end To_Halves;

   procedure From_Halves (Halves : Half_Array; Values : out Real_Array) is
      Whole : constant Element_Count := (if Wide_Lanes then Halves'Length / 8 * 8 else 0);
      Exceptional : Interfaces.Unsigned_32 := 0;
   begin
      if Whole > 0 then
         System.Machine_Code.Asm
           ("movl $0x7c007c00, %%eax" & ASCII.LF
            & "vmovd %%eax, %%xmm3" & ASCII.LF
            & "vpshufd $0, %%xmm3, %%xmm3" & ASCII.LF
            & "xorl %0, %0" & ASCII.LF
            & "movq %1, %%r8" & ASCII.LF
            & "movq %2, %%r9" & ASCII.LF
            & "movq %3, %%rcx" & ASCII.LF
            & "1:" & ASCII.LF
            & "vmovdqu (%%r8), %%xmm1" & ASCII.LF
            & "vpand %%xmm3, %%xmm1, %%xmm2" & ASCII.LF
            & "vpcmpeqw %%xmm3, %%xmm2, %%xmm2" & ASCII.LF
            & "vpmovmskb %%xmm2, %%eax" & ASCII.LF
            & "orl %%eax, %0" & ASCII.LF
            & "vcvtph2ps %%xmm1, %%ymm0" & ASCII.LF
            & "vmovups %%ymm0, (%%r9)" & ASCII.LF
            & "addq $16, %%r8" & ASCII.LF
            & "addq $32, %%r9" & ASCII.LF
            & "decq %%rcx" & ASCII.LF
            & "jnz 1b" & ASCII.LF
            & "vzeroupper",
            Outputs => Interfaces.Unsigned_32'Asm_Output ("=&r", Exceptional),
            Inputs => [System.Address'Asm_Input ("r", Halves (Halves'First)'Address),
                       System.Address'Asm_Input ("r", Values (Values'First)'Address),
                       Interfaces.Unsigned_64'Asm_Input ("r", Interfaces.Unsigned_64 (Whole / 8))],
            Clobber => "rax,r8,r9,rcx,ymm0,ymm1,ymm2,ymm3,cc,memory", Volatile => True);
      end if;
      --  The common finite vector path needs no per-element repair scan.
      if Interfaces."/=" (Exceptional, 0) then
         for Index in Element_Count range 0 .. Whole - 1 loop
            if Interfaces."="
              (Interfaces."and" (Interfaces.Unsigned_16 (Halves (Halves'First + Index)), 16#7C00#), 16#7C00#)
            then
               Values (Values'First + Index) := N.To_Real (Halves (Halves'First + Index));
            end if;
         end loop;
      end if;
      for Index in Whole .. Element_Count (Halves'Length) - 1 loop
         Values (Values'First + Index) := N.To_Real (Halves (Halves'First + Index));
      end loop;
   end From_Halves;

   function Head_Dot
     (Left     : Real_Array;
      At_Left  : Element_Count;
      Right    : Real_Array;
      At_Right : Element_Count;
      Span     : Element_Count) return Real is
   begin
      --  Written as sums rather than differences: Element_Count starts at
      --  zero and an empty vector's Last is below its First.
      if Span = 0
        or else At_Left < Left'First
        or else At_Right < Right'First
        or else At_Left - Left'First + Span > Element_Count (Left'Length)
        or else At_Right - Right'First + Span > Element_Count (Right'Length)
      then
         return 0.0;
      end if;

      --  Eight pairs a turn, accumulated in the eight lanes and folded once
      --  at the end. The addresses it advances are its own copies and not
      --  the caller's, which is the rule every insertion here keeps.
      if Wide_Lanes and then Span mod 8 = 0 then
         declare
            LF : constant Character := ASCII.LF;

            Left_At  : System.Address := Left (At_Left)'Address;
            Right_At : System.Address := Right (At_Right)'Address;
            Blocks   : Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Span / 8);
            Result   : N.Real;
         begin
            System.Machine_Code.Asm
              ("vxorps %%ymm0, %%ymm0, %%ymm0"           & LF
               & "1:"                                    & LF
               & "vmovups (%1), %%ymm1"                  & LF
               & "vmovups (%2), %%ymm2"                  & LF
               & "vfmadd231ps %%ymm1, %%ymm2, %%ymm0"    & LF
               & "addq $32, %1"                          & LF
               & "addq $32, %2"                          & LF
               & "decq %3"                               & LF
               & "jnz 1b"                                & LF

               --  Eight lanes down to one: the high half onto the low, then
               --  two pairwise adds.
               & "vextractf128 $1, %%ymm0, %%xmm1"       & LF
               & "vaddps %%xmm1, %%xmm0, %%xmm0"         & LF
               & "vhaddps %%xmm0, %%xmm0, %%xmm0"        & LF
               & "vhaddps %%xmm0, %%xmm0, %%xmm0"        & LF
               & "vmovss %%xmm0, %0"                     & LF
               & "vzeroupper",
               Outputs =>
                 [N.Real'Asm_Output ("=m", Result),
                  System.Address'Asm_Output ("+r", Left_At),
                  System.Address'Asm_Output ("+r", Right_At),
                  Interfaces.Unsigned_64'Asm_Output ("+r", Blocks)],
               Clobber  => "ymm0, ymm1, ymm2, cc, memory",
               Volatile => True);

            return Result;
         end;
      end if;

      declare
         Sum : N.Wide_Real := 0.0;
      begin
         for Index in 0 .. Span - 1 loop
            Sum := Sum
              + N.Wide_Real (Left (At_Left + Index))
                * N.Wide_Real (Right (At_Right + Index));
         end loop;

         return N.Real (Sum);
      end;
   end Head_Dot;

   ------------------
   -- Head_Scores --
   ------------------

   --  Sixty-four wide and eight keys a turn, which is what the insertion
   --  below is written for.
   Held_Span : constant Element_Count := 64;
   Held_Keys : constant Element_Count := 8;

   --  The run itself, named because two procedures issue it: one
   --  group of eight keys against a query head held in registers,
   --  and the loop around it. Sharing the text is what makes the
   --  two bit for bit the same arithmetic rather than two copies
   --  that have to be kept so.
   --
   --  %0 counts the groups, %1 walks the keys, %2 the scores, %3 is
   --  the query head, %4 the bytes between key rows and %5 the
   --  scale.
   Score_Run : constant String :=
     "vmovups 0(%3), %%ymm8"                     & ASCII.LF
     & "vmovups 32(%3), %%ymm9"                  & ASCII.LF
     & "vmovups 64(%3), %%ymm10"                 & ASCII.LF
     & "vmovups 96(%3), %%ymm11"                 & ASCII.LF
     & "vmovups 128(%3), %%ymm12"                & ASCII.LF
     & "vmovups 160(%3), %%ymm13"                & ASCII.LF
     & "vmovups 192(%3), %%ymm14"                & ASCII.LF
     & "vmovups 224(%3), %%ymm15"                & ASCII.LF
     & "1:"                                      & ASCII.LF
     & "vxorps %%ymm0, %%ymm0, %%ymm0"           & ASCII.LF
     & "vxorps %%ymm1, %%ymm1, %%ymm1"           & ASCII.LF
     & "vxorps %%ymm2, %%ymm2, %%ymm2"           & ASCII.LF
     & "vxorps %%ymm3, %%ymm3, %%ymm3"           & ASCII.LF
     & "vxorps %%ymm4, %%ymm4, %%ymm4"           & ASCII.LF
     & "vxorps %%ymm5, %%ymm5, %%ymm5"           & ASCII.LF
     & "vxorps %%ymm6, %%ymm6, %%ymm6"           & ASCII.LF
     & "vxorps %%ymm7, %%ymm7, %%ymm7"           & ASCII.LF
     & "vfmadd231ps 0(%1), %%ymm8, %%ymm0"       & ASCII.LF
     & "vfmadd231ps 32(%1), %%ymm9, %%ymm0"      & ASCII.LF
     & "vfmadd231ps 64(%1), %%ymm10, %%ymm0"     & ASCII.LF
     & "vfmadd231ps 96(%1), %%ymm11, %%ymm0"     & ASCII.LF
     & "vfmadd231ps 128(%1), %%ymm12, %%ymm0"    & ASCII.LF
     & "vfmadd231ps 160(%1), %%ymm13, %%ymm0"    & ASCII.LF
     & "vfmadd231ps 192(%1), %%ymm14, %%ymm0"    & ASCII.LF
     & "vfmadd231ps 224(%1), %%ymm15, %%ymm0"    & ASCII.LF
     & "addq %4, %1"                             & ASCII.LF
     & "vfmadd231ps 0(%1), %%ymm8, %%ymm1"       & ASCII.LF
     & "vfmadd231ps 32(%1), %%ymm9, %%ymm1"      & ASCII.LF
     & "vfmadd231ps 64(%1), %%ymm10, %%ymm1"     & ASCII.LF
     & "vfmadd231ps 96(%1), %%ymm11, %%ymm1"     & ASCII.LF
     & "vfmadd231ps 128(%1), %%ymm12, %%ymm1"    & ASCII.LF
     & "vfmadd231ps 160(%1), %%ymm13, %%ymm1"    & ASCII.LF
     & "vfmadd231ps 192(%1), %%ymm14, %%ymm1"    & ASCII.LF
     & "vfmadd231ps 224(%1), %%ymm15, %%ymm1"    & ASCII.LF
     & "addq %4, %1"                             & ASCII.LF
     & "vfmadd231ps 0(%1), %%ymm8, %%ymm2"       & ASCII.LF
     & "vfmadd231ps 32(%1), %%ymm9, %%ymm2"      & ASCII.LF
     & "vfmadd231ps 64(%1), %%ymm10, %%ymm2"     & ASCII.LF
     & "vfmadd231ps 96(%1), %%ymm11, %%ymm2"     & ASCII.LF
     & "vfmadd231ps 128(%1), %%ymm12, %%ymm2"    & ASCII.LF
     & "vfmadd231ps 160(%1), %%ymm13, %%ymm2"    & ASCII.LF
     & "vfmadd231ps 192(%1), %%ymm14, %%ymm2"    & ASCII.LF
     & "vfmadd231ps 224(%1), %%ymm15, %%ymm2"    & ASCII.LF
     & "addq %4, %1"                             & ASCII.LF
     & "vfmadd231ps 0(%1), %%ymm8, %%ymm3"       & ASCII.LF
     & "vfmadd231ps 32(%1), %%ymm9, %%ymm3"      & ASCII.LF
     & "vfmadd231ps 64(%1), %%ymm10, %%ymm3"     & ASCII.LF
     & "vfmadd231ps 96(%1), %%ymm11, %%ymm3"     & ASCII.LF
     & "vfmadd231ps 128(%1), %%ymm12, %%ymm3"    & ASCII.LF
     & "vfmadd231ps 160(%1), %%ymm13, %%ymm3"    & ASCII.LF
     & "vfmadd231ps 192(%1), %%ymm14, %%ymm3"    & ASCII.LF
     & "vfmadd231ps 224(%1), %%ymm15, %%ymm3"    & ASCII.LF
     & "addq %4, %1"                             & ASCII.LF
     & "vfmadd231ps 0(%1), %%ymm8, %%ymm4"       & ASCII.LF
     & "vfmadd231ps 32(%1), %%ymm9, %%ymm4"      & ASCII.LF
     & "vfmadd231ps 64(%1), %%ymm10, %%ymm4"     & ASCII.LF
     & "vfmadd231ps 96(%1), %%ymm11, %%ymm4"     & ASCII.LF
     & "vfmadd231ps 128(%1), %%ymm12, %%ymm4"    & ASCII.LF
     & "vfmadd231ps 160(%1), %%ymm13, %%ymm4"    & ASCII.LF
     & "vfmadd231ps 192(%1), %%ymm14, %%ymm4"    & ASCII.LF
     & "vfmadd231ps 224(%1), %%ymm15, %%ymm4"    & ASCII.LF
     & "addq %4, %1"                             & ASCII.LF
     & "vfmadd231ps 0(%1), %%ymm8, %%ymm5"       & ASCII.LF
     & "vfmadd231ps 32(%1), %%ymm9, %%ymm5"      & ASCII.LF
     & "vfmadd231ps 64(%1), %%ymm10, %%ymm5"     & ASCII.LF
     & "vfmadd231ps 96(%1), %%ymm11, %%ymm5"     & ASCII.LF
     & "vfmadd231ps 128(%1), %%ymm12, %%ymm5"    & ASCII.LF
     & "vfmadd231ps 160(%1), %%ymm13, %%ymm5"    & ASCII.LF
     & "vfmadd231ps 192(%1), %%ymm14, %%ymm5"    & ASCII.LF
     & "vfmadd231ps 224(%1), %%ymm15, %%ymm5"    & ASCII.LF
     & "addq %4, %1"                             & ASCII.LF
     & "vfmadd231ps 0(%1), %%ymm8, %%ymm6"       & ASCII.LF
     & "vfmadd231ps 32(%1), %%ymm9, %%ymm6"      & ASCII.LF
     & "vfmadd231ps 64(%1), %%ymm10, %%ymm6"     & ASCII.LF
     & "vfmadd231ps 96(%1), %%ymm11, %%ymm6"     & ASCII.LF
     & "vfmadd231ps 128(%1), %%ymm12, %%ymm6"    & ASCII.LF
     & "vfmadd231ps 160(%1), %%ymm13, %%ymm6"    & ASCII.LF
     & "vfmadd231ps 192(%1), %%ymm14, %%ymm6"    & ASCII.LF
     & "vfmadd231ps 224(%1), %%ymm15, %%ymm6"    & ASCII.LF
     & "addq %4, %1"                             & ASCII.LF
     & "vfmadd231ps 0(%1), %%ymm8, %%ymm7"       & ASCII.LF
     & "vfmadd231ps 32(%1), %%ymm9, %%ymm7"      & ASCII.LF
     & "vfmadd231ps 64(%1), %%ymm10, %%ymm7"     & ASCII.LF
     & "vfmadd231ps 96(%1), %%ymm11, %%ymm7"     & ASCII.LF
     & "vfmadd231ps 128(%1), %%ymm12, %%ymm7"    & ASCII.LF
     & "vfmadd231ps 160(%1), %%ymm13, %%ymm7"    & ASCII.LF
     & "vfmadd231ps 192(%1), %%ymm14, %%ymm7"    & ASCII.LF
     & "vfmadd231ps 224(%1), %%ymm15, %%ymm7"    & ASCII.LF
     & "addq %4, %1"                             & ASCII.LF
     --  Eight accumulators folded together: pairs within each
     --  half, then pairs of those, then the two halves added.
     --  Twelve instructions where eight separate folds are
     --  forty-eight, and two dependent chains where there are
     --  eight.
     & "vhaddps %%ymm1, %%ymm0, %%ymm0"          & ASCII.LF
     & "vhaddps %%ymm3, %%ymm2, %%ymm2"          & ASCII.LF
     & "vhaddps %%ymm5, %%ymm4, %%ymm4"          & ASCII.LF
     & "vhaddps %%ymm7, %%ymm6, %%ymm6"          & ASCII.LF
     & "vhaddps %%ymm2, %%ymm0, %%ymm0"          & ASCII.LF
     & "vhaddps %%ymm6, %%ymm4, %%ymm4"          & ASCII.LF
     & "vextractf128 $1, %%ymm0, %%xmm1"         & ASCII.LF
     & "vaddps %%xmm1, %%xmm0, %%xmm0"           & ASCII.LF
     & "vextractf128 $1, %%ymm4, %%xmm5"         & ASCII.LF
     & "vaddps %%xmm5, %%xmm4, %%xmm4"           & ASCII.LF
     & "vbroadcastss %5, %%xmm6"                 & ASCII.LF
     & "vmulps %%xmm6, %%xmm0, %%xmm0"           & ASCII.LF
     & "vmulps %%xmm6, %%xmm4, %%xmm4"           & ASCII.LF
     & "vmovups %%xmm0, (%2)"                    & ASCII.LF
     & "vmovups %%xmm4, 16(%2)"                  & ASCII.LF
     & "addq $32, %2"                            & ASCII.LF
     & "decq %0"                                 & ASCII.LF
     & "jnz 1b"                                  & ASCII.LF
     & "vzeroupper"                              & ASCII.LF
     & "vzeroupper";

   procedure Head_Scores
     (Query    : Real_Array;
      At_Query : Element_Count;
      Keys     : Real_Array;
      At_Key   : Element_Count;
      Stride   : Element_Count;
      Steps    : Element_Count;
      Span     : Element_Count;
      Scale    : Real;
      Scores   : in out Real_Array;
      At_Score : Element_Count)
   is
      Groups : Element_Count := 0;
      Done   : Element_Count := 0;
   begin
      if Steps = 0
        or else Span = 0
        or else At_Query < Query'First
        or else At_Key < Keys'First
        or else At_Score < Scores'First
        or else At_Query - Query'First + Span > Element_Count (Query'Length)
        or else Stride < Span
        or else At_Key - Keys'First + (Steps - 1) * Stride + Span
                  > Element_Count (Keys'Length)
        or else At_Score - Scores'First + Steps
                  > Element_Count (Scores'Length)
      then
         return;
      end if;

      if Wide_Lanes and then Span = Held_Span then
         Groups := Steps / Held_Keys;
      end if;

      if Groups > 0 then
         declare
            Key_At   : System.Address := Keys (At_Key)'Address;
            Left     : Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Groups);
            Query_At : constant System.Address := Query (At_Query)'Address;
            Out_At   : System.Address := Scores (At_Score)'Address;
            Apart    : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Stride * (N.Real'Size / 8));
            Times    : constant N.Real := Scale;
         begin
            System.Machine_Code.Asm
              (Score_Run,
               Outputs =>
                 [Interfaces.Unsigned_64'Asm_Output ("+r", Left),
                  System.Address'Asm_Output ("+r", Key_At),
                  System.Address'Asm_Output ("+r", Out_At)],
               Inputs   =>
                 [System.Address'Asm_Input ("r", Query_At),
                  Interfaces.Unsigned_64'Asm_Input ("r", Apart),
                  N.Real'Asm_Input ("m", Times)],
               Clobber  =>
                 "ymm0, ymm1, ymm2, ymm3, ymm4, ymm5, ymm6, ymm7, "
                 & "ymm8, ymm9, ymm10, ymm11, ymm12, ymm13, ymm14, ymm15, "
                 & "cc, memory",
               Volatile => True);
         end;

         Done := Groups * Held_Keys;
      end if;

      --  Whatever the groups did not cover, a score at a time.
      for Step in Done .. Steps - 1 loop
         Scores (At_Score + Step) :=
           Head_Dot (Query, At_Query, Keys, At_Key + Step * Stride, Span)
           * Scale;
      end loop;
   end Head_Scores;

   ------------------------
   -- Head_Scores_Across --
   ------------------------

   procedure Head_Scores_Across
     (Query     : Real_Array;
      At_Query  : Element_Count;
      Keys      : Real_Array;
      At_Key    : Element_Count;
      Stride    : Element_Count;
      Steps     : Element_Count;
      Span      : Element_Count;
      From_Head : Element_Count;
      To_Head   : Element_Count;
      Share     : Element_Count;
      Room      : Element_Count;
      Scale     : Real;
      Scores    : in out Real_Array;
      At_Score  : Element_Count)
   is
      --  The one procedure in this package that suppresses them, and only
      --  after the block below has proved what they would check.
      --
      --  A profile said why. This kernel is sixty-four multiply-adds behind
      --  a key block and a head, and with the loops outside it forty-six per
      --  cent of its samples were getting there rather than arithmetic: ten
      --  arguments and six reach comparisons a head, and an index check on
      --  each of the three arrays every time an address was taken. Moving
      --  the two loops in here left thirty per cent, and it was the checks.
      --
      --  So the reach is proved once for the widest head and the last key
      --  this call will touch -- the same footing the row kernels and the
      --  blend in Model_Runner.Llama stand on -- and what the loops then
      --  form is a fixed function of the block and the head they are on. A
      --  call that would step outside returns having written nothing.
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Overflow_Check);

      Top    : constant Element_Count :=
        (if Share = 0 then 0 else To_Head / Share);
      Groups : Element_Count := 0;
      Done   : Element_Count := 0;
   begin
      if To_Head < From_Head or else Share = 0 or else Steps = 0 then
         return;
      end if;

      if Span = 0
        or else Stride < Span
        or else At_Query < Query'First
        or else At_Key < Keys'First
        or else At_Score < Scores'First
        or else At_Query - Query'First + To_Head * Span + Span
                  > Element_Count (Query'Length)
        or else At_Key - Keys'First + (Steps - 1) * Stride + Top * Span
                  + Span > Element_Count (Keys'Length)
        or else At_Score - Scores'First + To_Head * Room + Steps
                  > Element_Count (Scores'Length)
      then
         return;
      end if;

      if Wide_Lanes and then Span = Held_Span then
         Groups := Steps / Held_Keys;
      end if;

      --  Blocks of eight keys outside and the heads inside, which is the
      --  order the caller had and the order the cache wants: the eight key
      --  rows a block needs stay in the nearest cache while every head of
      --  the share reads them.
      if Groups > 0 then
         declare
            First_Group : constant Element_Count := From_Head / Share;
            First_Rest  : constant Element_Count :=
              Share - From_Head mod Share;
            Apart       : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Stride * (N.Real'Size / 8));
            Times       : constant N.Real := Scale;
         begin
            for Block in 0 .. Groups - 1 loop
               declare
                  Origin : constant Element_Count :=
                    At_Key + Block * Held_Keys * Stride;
                  Score  : constant Element_Count :=
                    At_Score + Block * Held_Keys;
                  Group  : Element_Count := First_Group;
                  Rest   : Element_Count := First_Rest;
               begin
                  for Head in From_Head .. To_Head loop
                     declare
                        Key_At   : System.Address :=
                          Keys (Origin + Group * Span)'Address;
                        Left     : Interfaces.Unsigned_64 := 1;
                        Query_At : constant System.Address :=
                          Query (At_Query + Head * Span)'Address;
                        Out_At   : System.Address :=
                          Scores (Score + Head * Room)'Address;
                     begin
                        System.Machine_Code.Asm
                          (Score_Run,
                           Outputs  =>
                             [Interfaces.Unsigned_64'Asm_Output ("+r", Left),
                              System.Address'Asm_Output ("+r", Key_At),
                              System.Address'Asm_Output ("+r", Out_At)],
                           Inputs   =>
                             [System.Address'Asm_Input ("r", Query_At),
                              Interfaces.Unsigned_64'Asm_Input ("r", Apart),
                              N.Real'Asm_Input ("m", Times)],
                           Clobber  =>
                             "ymm0, ymm1, ymm2, ymm3, ymm4, ymm5, ymm6, "
                             & "ymm7, ymm8, ymm9, ymm10, ymm11, ymm12, "
                             & "ymm13, ymm14, ymm15, cc, memory",
                           Volatile => True);
                     end;

                     Rest := Rest - 1;

                     if Rest = 0 then
                        Group := Group + 1;
                        Rest := Share;
                     end if;
                  end loop;
               end;
            end loop;
         end;

         Done := Groups * Held_Keys;
      end if;

      --  Whatever the blocks did not cover -- a width that is not
      --  sixty-four, a run shorter than eight, or a host without the lanes
      --  -- a score at a time, which is what Head_Scores does with the
      --  same remainder and the same expression.
      for Head in From_Head .. To_Head loop
         declare
            Origin : constant Element_Count :=
              At_Key + (Head / Share) * Span;
            Q_At   : constant Element_Count := At_Query + Head * Span;
            S_At   : constant Element_Count := At_Score + Head * Room;
         begin
            for Step in Done .. Steps - 1 loop
               Scores (S_At + Step) :=
                 Head_Dot (Query, Q_At, Keys, Origin + Step * Stride, Span)
                 * Scale;
            end loop;
         end;
      end loop;
   end Head_Scores_Across;

   ---------------
   -- Blend_Run --
   ---------------

   --  Sixty-four components, which is eight registers of eight lanes. A
   --  run of another width goes to the loop below, which is what every
   --  host without the instructions runs anyway.
   Held_Run : constant Element_Count := 64;

   procedure Blend_Run
     (Sums      : in out Real_Array;
      Weights   : Real_Array;
      At_Weight : Element_Count;
      Values    : Real_Array;
      At_Value  : Element_Count;
      Stride    : Element_Count;
      Steps     : Element_Count)
   is
      Span : constant Element_Count := Element_Count (Sums'Length);
   begin
      --  Written as sums rather than differences: Element_Count starts at
      --  zero and an empty vector's Last is below its First.
      if Steps = 0
        or else Span = 0
        or else At_Weight < Weights'First
        or else At_Value < Values'First
        or else At_Weight - Weights'First + Steps
                  > Element_Count (Weights'Length)
        or else Stride < Span
        or else At_Value - Values'First + (Steps - 1) * Stride + Span
                  > Element_Count (Values'Length)
      then
         return;
      end if;

      if Wide_Lanes and then Span = Held_Run then
         declare
            LF : constant Character := ASCII.LF;

            Sums_At   : constant System.Address := Sums (Sums'First)'Address;
            Weight_At : System.Address := Weights (At_Weight)'Address;
            Value_At  : System.Address := Values (At_Value)'Address;
            Left      : Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Steps);
            Apart     : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Stride * (N.Real'Size / 8));
         begin
            System.Machine_Code.Asm
              ("vmovups 0(%3), %%ymm0"                   & LF
               & "vmovups 32(%3), %%ymm1"                & LF
               & "vmovups 64(%3), %%ymm2"                & LF
               & "vmovups 96(%3), %%ymm3"                & LF
               & "vmovups 128(%3), %%ymm4"               & LF
               & "vmovups 160(%3), %%ymm5"               & LF
               & "vmovups 192(%3), %%ymm6"               & LF
               & "vmovups 224(%3), %%ymm7"               & LF

               --  One position a turn: its score into all eight lanes,
               --  then eight fused multiply-adds reading its values where
               --  they lie.
               & "1:"                                    & LF
               & "vbroadcastss (%0), %%ymm8"             & LF
               & "vfmadd231ps 0(%1), %%ymm8, %%ymm0"     & LF
               & "vfmadd231ps 32(%1), %%ymm8, %%ymm1"    & LF
               & "vfmadd231ps 64(%1), %%ymm8, %%ymm2"    & LF
               & "vfmadd231ps 96(%1), %%ymm8, %%ymm3"    & LF
               & "vfmadd231ps 128(%1), %%ymm8, %%ymm4"   & LF
               & "vfmadd231ps 160(%1), %%ymm8, %%ymm5"   & LF
               & "vfmadd231ps 192(%1), %%ymm8, %%ymm6"   & LF
               & "vfmadd231ps 224(%1), %%ymm8, %%ymm7"   & LF
               & "addq $4, %0"                           & LF
               & "addq %4, %1"                           & LF
               & "decq %2"                               & LF
               & "jnz 1b"                                & LF

               & "vmovups %%ymm0, 0(%3)"                 & LF
               & "vmovups %%ymm1, 32(%3)"                & LF
               & "vmovups %%ymm2, 64(%3)"                & LF
               & "vmovups %%ymm3, 96(%3)"                & LF
               & "vmovups %%ymm4, 128(%3)"               & LF
               & "vmovups %%ymm5, 160(%3)"               & LF
               & "vmovups %%ymm6, 192(%3)"               & LF
               & "vmovups %%ymm7, 224(%3)"               & LF
               & "vzeroupper",
               Outputs =>
                 [System.Address'Asm_Output ("+r", Weight_At),
                  System.Address'Asm_Output ("+r", Value_At),
                  Interfaces.Unsigned_64'Asm_Output ("+r", Left)],
               Inputs   =>
                 [System.Address'Asm_Input ("r", Sums_At),
                  Interfaces.Unsigned_64'Asm_Input ("r", Apart)],
               Clobber  =>
                 "ymm0, ymm1, ymm2, ymm3, ymm4, ymm5, ymm6, ymm7, ymm8, "
                 & "cc, memory",
               Volatile => True);

            return;
         end;
      end if;

      for Step in 0 .. Steps - 1 loop
         declare
            Weight : constant N.Real := Weights (At_Weight + Step);
            Here   : constant Element_Count := At_Value + Step * Stride;
         begin
            for Component in 0 .. Span - 1 loop
               Sums (Sums'First + Component) :=
                 Sums (Sums'First + Component)
                 + Weight * Values (Here + Component);
            end loop;
         end;
      end loop;
   end Blend_Run;

   ---------------------
   -- Head_Dot_Eighth --
   ---------------------

   function Head_Dot_Eighth
     (Left     : Real_Array;
      At_Left  : Element_Count;
      Right    : Model_Runner.Bytes.Byte_Array;
      At_Right : Model_Runner.Bytes.Byte_Index;
      Scale    : Real;
      Span     : Element_Count) return Real
   is
      use type Model_Runner.Bytes.Byte_Count;
   begin
      if Span = 0
        or else At_Left < Left'First
        or else At_Right < Right'First
        or else At_Left - Left'First + Span > Element_Count (Left'Length)
        or else At_Right - Right'First
                  + Model_Runner.Bytes.Byte_Count (Span) > Right'Length
      then
         return 0.0;
      end if;

      if Wide_Lanes and then Span mod 8 = 0 then
         declare
            LF : constant Character := ASCII.LF;

            Left_At  : System.Address := Left (At_Left)'Address;
            Right_At : System.Address := Right (At_Right)'Address;
            Blocks   : Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Span / 8);
            Result   : N.Real;
         begin
            System.Machine_Code.Asm
              ("movl $128, %%eax"                        & LF
               & "vmovd %%eax, %%xmm3"                   & LF
               & "vpbroadcastd %%xmm3, %%ymm3"           & LF
               & "vxorps %%ymm0, %%ymm0, %%ymm0"         & LF
               & "1:"                                    & LF
               & "vmovups (%1), %%ymm1"                  & LF
               & "vpmovzxbd (%2), %%ymm2"                & LF
               & "vpsubd %%ymm3, %%ymm2, %%ymm2"         & LF
               & "vcvtdq2ps %%ymm2, %%ymm2"              & LF
               & "vfmadd231ps %%ymm1, %%ymm2, %%ymm0"    & LF
               & "addq $32, %1"                          & LF
               & "addq $8, %2"                           & LF
               & "decq %3"                               & LF
               & "jnz 1b"                                & LF

               & "vextractf128 $1, %%ymm0, %%xmm1"       & LF
               & "vaddps %%xmm1, %%xmm0, %%xmm0"         & LF
               & "vhaddps %%xmm0, %%xmm0, %%xmm0"        & LF
               & "vhaddps %%xmm0, %%xmm0, %%xmm0"        & LF
               & "vmovss %%xmm0, %0"                     & LF
               & "vzeroupper",
               Outputs =>
                 [N.Real'Asm_Output ("=m", Result),
                  System.Address'Asm_Output ("+r", Left_At),
                  System.Address'Asm_Output ("+r", Right_At),
                  Interfaces.Unsigned_64'Asm_Output ("+r", Blocks)],
               Clobber  => "rax, ymm0, ymm1, ymm2, ymm3, cc, memory",
               Volatile => True);

            return Result * Scale;
         end;
      end if;

      declare
         Sum : N.Wide_Real := 0.0;
      begin
         for Index in 0 .. Span - 1 loop
            Sum := Sum
              + N.Wide_Real (Left (At_Left + Index))
                * N.Wide_Real
                    (N.Real
                       (Integer
                          (Right
                             (At_Right
                              + Model_Runner.Bytes.Byte_Count (Index)))
                        - 128)
                     * Scale);
         end loop;

         return N.Real (Sum);
      end;
   end Head_Dot_Eighth;

   ---------------------
   -- Head_Dot_Fourth --
   ---------------------

   function Head_Dot_Fourth
     (Left     : Real_Array;
      At_Left  : Element_Count;
      Right    : Model_Runner.Bytes.Byte_Array;
      At_Row   : Model_Runner.Bytes.Byte_Index;
      Offset   : Element_Count;
      Scales   : Real_Array;
      At_Scale : Element_Count;
      Span     : Element_Count) return Real
   is
      use type Model_Runner.Bytes.Byte_Count;
      use type Model_Runner.Bytes.Byte;

      Last_Byte : constant Model_Runner.Bytes.Byte_Count :=
        At_Row + Model_Runner.Bytes.Byte_Count ((Offset + Span - 1) / 2);
      Last_Scale : constant Element_Count :=
        At_Scale + (Offset + Span - 1) / Nibble_Block;
      Sum : N.Wide_Real := 0.0;
   begin
      if Span = 0
        or else At_Left < Left'First
        or else At_Row < Right'First
        or else At_Scale < Scales'First
        or else At_Left - Left'First + Span > Element_Count (Left'Length)
        or else Last_Byte > Right'Last
        or else Last_Scale > Scales'Last
      then
         return 0.0;
      end if;

      --  Whole blocks of thirty-two at a block's start, eight lanes at a
      --  time: a block's sixteen bytes split into their low and high
      --  nibbles, laid back in element order, widened, less eight, and
      --  multiplied into the query; the block's sum scaled into the whole.
      --  One nibble at a time, unchecked by nothing, this was most of a
      --  prompt on the processor with --kv-cache q4: 52 s of 72 attending
      --  over 1,289 tokens, where q8, which had lanes, took 4. Summed in
      --  another order than the loop below, so not to the bit its answer.
      if Wide_Lanes
        and then Offset mod Nibble_Block = 0
        and then Span mod Nibble_Block = 0
      then
         declare
            LF : constant Character := ASCII.LF;

            Left_At  : constant System.Address := Left (At_Left)'Address;
            Bytes_At : constant System.Address :=
              Right (At_Row + Model_Runner.Bytes.Byte_Count (Offset / 2))'Address;
            Scale_At : constant System.Address :=
              Scales (At_Scale + Offset / Nibble_Block)'Address;
            Count    : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Span / Nibble_Block);
            Result   : N.Real;
         begin
            System.Machine_Code.Asm
              ("movl $0x0F0F0F0F, %%eax"                 & LF
               & "vmovd %%eax, %%xmm15"                  & LF
               & "vpbroadcastd %%xmm15, %%xmm15"         & LF
               & "movl $0x41000000, %%eax"               & LF
               & "vmovd %%eax, %%xmm14"                  & LF
               & "vbroadcastss %%xmm14, %%ymm14"         & LF
               & "vxorps %%ymm13, %%ymm13, %%ymm13"      & LF
               & "movq %1, %%r8"                         & LF
               & "movq %2, %%r9"                         & LF
               & "movq %3, %%r10"                        & LF
               & "movq %4, %%r11"                        & LF
               & "1:"                                    & LF
               & "vmovdqu (%%r9), %%xmm0"                & LF
               & "vpand %%xmm15, %%xmm0, %%xmm1"         & LF
               & "vpsrlw $4, %%xmm0, %%xmm2"             & LF
               & "vpand %%xmm15, %%xmm2, %%xmm2"         & LF
               & "vpunpcklbw %%xmm2, %%xmm1, %%xmm3"     & LF
               & "vpunpckhbw %%xmm2, %%xmm1, %%xmm4"     & LF
               & "vpmovzxbd %%xmm3, %%ymm5"              & LF
               & "vpsrldq $8, %%xmm3, %%xmm3"            & LF
               & "vpmovzxbd %%xmm3, %%ymm6"              & LF
               & "vpmovzxbd %%xmm4, %%ymm7"              & LF
               & "vpsrldq $8, %%xmm4, %%xmm4"            & LF
               & "vpmovzxbd %%xmm4, %%ymm8"              & LF
               & "vcvtdq2ps %%ymm5, %%ymm5"              & LF
               & "vcvtdq2ps %%ymm6, %%ymm6"              & LF
               & "vcvtdq2ps %%ymm7, %%ymm7"              & LF
               & "vcvtdq2ps %%ymm8, %%ymm8"              & LF
               & "vsubps %%ymm14, %%ymm5, %%ymm5"        & LF
               & "vsubps %%ymm14, %%ymm6, %%ymm6"        & LF
               & "vsubps %%ymm14, %%ymm7, %%ymm7"        & LF
               & "vsubps %%ymm14, %%ymm8, %%ymm8"        & LF
               & "vmulps (%%r8), %%ymm5, %%ymm12"        & LF
               & "vfmadd231ps 32(%%r8), %%ymm6, %%ymm12" & LF
               & "vfmadd231ps 64(%%r8), %%ymm7, %%ymm12" & LF
               & "vfmadd231ps 96(%%r8), %%ymm8, %%ymm12" & LF
               & "vbroadcastss (%%r10), %%ymm9"          & LF
               & "vfmadd231ps %%ymm9, %%ymm12, %%ymm13"  & LF
               & "addq $128, %%r8"                       & LF
               & "addq $16, %%r9"                        & LF
               & "addq $4, %%r10"                        & LF
               & "decq %%r11"                            & LF
               & "jnz 1b"                                & LF
               & "vextractf128 $1, %%ymm13, %%xmm0"      & LF
               & "vaddps %%xmm0, %%xmm13, %%xmm0"        & LF
               & "vhaddps %%xmm0, %%xmm0, %%xmm0"        & LF
               & "vhaddps %%xmm0, %%xmm0, %%xmm0"        & LF
               & "vmovss %%xmm0, %0"                     & LF
               & "vzeroupper",
               Outputs  => N.Real'Asm_Output ("=m", Result),
               Inputs   =>
                 [System.Address'Asm_Input ("r", Left_At),
                  System.Address'Asm_Input ("r", Bytes_At),
                  System.Address'Asm_Input ("r", Scale_At),
                  Interfaces.Unsigned_64'Asm_Input ("r", Count)],
               Clobber  =>
                 "rax, r8, r9, r10, r11, ymm0, ymm1, ymm2, ymm3, ymm4, ymm5, "
                 & "ymm6, ymm7, ymm8, ymm9, ymm12, ymm13, ymm14, ymm15, "
                 & "cc, memory",
               Volatile => True);

            return Result;
         end;
      end if;

      --  A block at a time, its scale taken out of the sum: the nibbles
      --  are small whole numbers and the query's components are added up
      --  against them in binary32, eight at a time where the compiler
      --  finds the lanes, and the block's scale multiplies the total once.
      declare
         Index : Element_Count := 0;
      begin
         while Index < Span loop
            declare
               Element : constant Element_Count := Offset + Index;
               In_Block : constant Element_Count :=
                 Element_Count'Min
                   (Nibble_Block - Element mod Nibble_Block, Span - Index);
               Part : N.Real := 0.0;
            begin
               for Within in 0 .. In_Block - 1 loop
                  declare
                     E    : constant Element_Count := Element + Within;
                     Held : constant Model_Runner.Bytes.Byte :=
                       Right (At_Row + Model_Runner.Bytes.Byte_Count (E / 2));
                     Nibble : constant Integer :=
                       Integer (if E mod 2 = 0 then Held and 15 else Held / 16);
                  begin
                     Part := Part
                       + Left (At_Left + Index + Within) * N.Real (Nibble - 8);
                  end;
               end loop;
               Sum := Sum
                 + N.Wide_Real (Part)
                   * N.Wide_Real (Scales (At_Scale + Element / Nibble_Block));
               Index := Index + In_Block;
            end;
         end loop;
      end;

      return N.Real (Sum);
   end Head_Dot_Fourth;

   ----------------------
   -- Blend_Run_Fourth --
   ----------------------

   procedure Blend_Run_Fourth
     (Sums      : in out Real_Array;
      Weights   : Real_Array;
      At_Weight : Element_Count;
      Scales    : Real_Array;
      At_Scale  : Element_Count;
      Blocks    : Element_Count;
      Values    : Model_Runner.Bytes.Byte_Array;
      At_Row    : Model_Runner.Bytes.Byte_Index;
      Row_Bytes : Model_Runner.Bytes.Byte_Count;
      Offset    : Element_Count;
      Steps     : Element_Count)
   is
      use type Model_Runner.Bytes.Byte_Count;
      use type Model_Runner.Bytes.Byte;

      Span : constant Element_Count := Element_Count (Sums'Length);
   begin
      if Steps = 0
        or else Span = 0
        or else At_Weight < Weights'First
        or else At_Scale < Scales'First
        or else At_Row < Values'First
        or else At_Weight - Weights'First + Steps
                  > Element_Count (Weights'Length)
        or else At_Scale + (Steps - 1) * Blocks
                  + (Offset + Span - 1) / Nibble_Block > Scales'Last
        or else At_Row + Model_Runner.Bytes.Byte_Count (Steps - 1) * Row_Bytes
                  + Model_Runner.Bytes.Byte_Count ((Offset + Span - 1) / 2)
                  > Values'Last
      then
         return;
      end if;

      --  A run of sixty-four at a block's start, a position a turn: its two
      --  blocks' factors -- the weight times each block's scale -- and its
      --  thirty-two bytes split, laid in element order, widened, less
      --  eight, and multiplied and added into eight registers of sums, as
      --  the loop below multiplies and adds each one: the same answer to
      --  the bit, eight lanes at a time.
      if Wide_Lanes
        and then Span = Held_Run
        and then Offset mod Nibble_Block = 0
      then
         declare
            LF : constant Character := ASCII.LF;

            Sums_At   : constant System.Address := Sums (Sums'First)'Address;
            Weight_At : constant System.Address := Weights (At_Weight)'Address;
            Scale_At  : constant System.Address :=
              Scales (At_Scale + Offset / Nibble_Block)'Address;
            Bytes_At  : constant System.Address :=
              Values (At_Row + Model_Runner.Bytes.Byte_Count (Offset / 2))'Address;
            Left      : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Steps);
            Row_Step  : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Row_Bytes);
            Scale_Step : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Blocks * 4);
         begin
            System.Machine_Code.Asm
              ("movl $0x0F0F0F0F, %%eax"                 & LF
               & "vmovd %%eax, %%xmm15"                  & LF
               & "vpbroadcastd %%xmm15, %%xmm15"         & LF
               & "movl $0x41000000, %%eax"               & LF
               & "vmovd %%eax, %%xmm14"                  & LF
               & "vbroadcastss %%xmm14, %%ymm14"         & LF
               & "vmovups 0(%0), %%ymm0"                 & LF
               & "vmovups 32(%0), %%ymm1"                & LF
               & "vmovups 64(%0), %%ymm2"                & LF
               & "vmovups 96(%0), %%ymm3"                & LF
               & "vmovups 128(%0), %%ymm4"               & LF
               & "vmovups 160(%0), %%ymm5"               & LF
               & "vmovups 192(%0), %%ymm6"               & LF
               & "vmovups 224(%0), %%ymm7"               & LF
               & "movq %1, %%r8"                         & LF
               & "movq %2, %%r10"                        & LF
               & "movq %3, %%r9"                         & LF
               & "movq %4, %%r11"                        & LF
               & "1:"                                    & LF
               --  The first block, sums 0 to 3.
               & "vmovss (%%r8), %%xmm10"                & LF
               & "vmulss (%%r10), %%xmm10, %%xmm10"      & LF
               & "vbroadcastss %%xmm10, %%ymm10"         & LF
               & "vmovdqu (%%r9), %%xmm8"                & LF
               & "vpand %%xmm15, %%xmm8, %%xmm9"         & LF
               & "vpsrlw $4, %%xmm8, %%xmm8"             & LF
               & "vpand %%xmm15, %%xmm8, %%xmm8"         & LF
               & "vpunpcklbw %%xmm8, %%xmm9, %%xmm12"    & LF
               & "vpunpckhbw %%xmm8, %%xmm9, %%xmm13"    & LF
               & "vpmovzxbd %%xmm12, %%ymm11"            & LF
               & "vcvtdq2ps %%ymm11, %%ymm11"            & LF
               & "vsubps %%ymm14, %%ymm11, %%ymm11"      & LF
               & "vmulps %%ymm10, %%ymm11, %%ymm11"      & LF
               & "vaddps %%ymm11, %%ymm0, %%ymm0"        & LF
               & "vpsrldq $8, %%xmm12, %%xmm12"          & LF
               & "vpmovzxbd %%xmm12, %%ymm11"            & LF
               & "vcvtdq2ps %%ymm11, %%ymm11"            & LF
               & "vsubps %%ymm14, %%ymm11, %%ymm11"      & LF
               & "vmulps %%ymm10, %%ymm11, %%ymm11"      & LF
               & "vaddps %%ymm11, %%ymm1, %%ymm1"        & LF
               & "vpmovzxbd %%xmm13, %%ymm11"            & LF
               & "vcvtdq2ps %%ymm11, %%ymm11"            & LF
               & "vsubps %%ymm14, %%ymm11, %%ymm11"      & LF
               & "vmulps %%ymm10, %%ymm11, %%ymm11"      & LF
               & "vaddps %%ymm11, %%ymm2, %%ymm2"        & LF
               & "vpsrldq $8, %%xmm13, %%xmm13"          & LF
               & "vpmovzxbd %%xmm13, %%ymm11"            & LF
               & "vcvtdq2ps %%ymm11, %%ymm11"            & LF
               & "vsubps %%ymm14, %%ymm11, %%ymm11"      & LF
               & "vmulps %%ymm10, %%ymm11, %%ymm11"      & LF
               & "vaddps %%ymm11, %%ymm3, %%ymm3"        & LF
               --  The second block, sums 4 to 7.
               & "vmovss (%%r8), %%xmm10"                & LF
               & "vmulss 4(%%r10), %%xmm10, %%xmm10"     & LF
               & "vbroadcastss %%xmm10, %%ymm10"         & LF
               & "vmovdqu 16(%%r9), %%xmm8"              & LF
               & "vpand %%xmm15, %%xmm8, %%xmm9"         & LF
               & "vpsrlw $4, %%xmm8, %%xmm8"             & LF
               & "vpand %%xmm15, %%xmm8, %%xmm8"         & LF
               & "vpunpcklbw %%xmm8, %%xmm9, %%xmm12"    & LF
               & "vpunpckhbw %%xmm8, %%xmm9, %%xmm13"    & LF
               & "vpmovzxbd %%xmm12, %%ymm11"            & LF
               & "vcvtdq2ps %%ymm11, %%ymm11"            & LF
               & "vsubps %%ymm14, %%ymm11, %%ymm11"      & LF
               & "vmulps %%ymm10, %%ymm11, %%ymm11"      & LF
               & "vaddps %%ymm11, %%ymm4, %%ymm4"        & LF
               & "vpsrldq $8, %%xmm12, %%xmm12"          & LF
               & "vpmovzxbd %%xmm12, %%ymm11"            & LF
               & "vcvtdq2ps %%ymm11, %%ymm11"            & LF
               & "vsubps %%ymm14, %%ymm11, %%ymm11"      & LF
               & "vmulps %%ymm10, %%ymm11, %%ymm11"      & LF
               & "vaddps %%ymm11, %%ymm5, %%ymm5"        & LF
               & "vpmovzxbd %%xmm13, %%ymm11"            & LF
               & "vcvtdq2ps %%ymm11, %%ymm11"            & LF
               & "vsubps %%ymm14, %%ymm11, %%ymm11"      & LF
               & "vmulps %%ymm10, %%ymm11, %%ymm11"      & LF
               & "vaddps %%ymm11, %%ymm6, %%ymm6"        & LF
               & "vpsrldq $8, %%xmm13, %%xmm13"          & LF
               & "vpmovzxbd %%xmm13, %%ymm11"            & LF
               & "vcvtdq2ps %%ymm11, %%ymm11"            & LF
               & "vsubps %%ymm14, %%ymm11, %%ymm11"      & LF
               & "vmulps %%ymm10, %%ymm11, %%ymm11"      & LF
               & "vaddps %%ymm11, %%ymm7, %%ymm7"        & LF
               & "addq $4, %%r8"                         & LF
               & "addq %6, %%r10"                        & LF
               & "addq %5, %%r9"                         & LF
               & "decq %%r11"                            & LF
               & "jnz 1b"                                & LF
               & "vmovups %%ymm0, 0(%0)"                 & LF
               & "vmovups %%ymm1, 32(%0)"                & LF
               & "vmovups %%ymm2, 64(%0)"                & LF
               & "vmovups %%ymm3, 96(%0)"                & LF
               & "vmovups %%ymm4, 128(%0)"               & LF
               & "vmovups %%ymm5, 160(%0)"               & LF
               & "vmovups %%ymm6, 192(%0)"               & LF
               & "vmovups %%ymm7, 224(%0)"               & LF
               & "vzeroupper",
               Inputs   =>
                 [System.Address'Asm_Input ("r", Sums_At),
                  System.Address'Asm_Input ("r", Weight_At),
                  System.Address'Asm_Input ("r", Scale_At),
                  System.Address'Asm_Input ("r", Bytes_At),
                  Interfaces.Unsigned_64'Asm_Input ("r", Left),
                  Interfaces.Unsigned_64'Asm_Input ("r", Row_Step),
                  Interfaces.Unsigned_64'Asm_Input ("r", Scale_Step)],
               Clobber  =>
                 "rax, r8, r9, r10, r11, ymm0, ymm1, ymm2, ymm3, ymm4, ymm5, "
                 & "ymm6, ymm7, ymm8, ymm9, ymm10, ymm11, ymm12, ymm13, "
                 & "ymm14, ymm15, cc, memory",
               Volatile => True);

            return;
         end;
      end if;

      --  A position at a time: its weight times each block's scale is one
      --  factor for the block's nibbles, so the innermost loop is a
      --  small whole number times a factor, added to the run's sums.
      for Step in 0 .. Steps - 1 loop
         declare
            Weight : constant N.Real := Weights (At_Weight + Step);
            Row    : constant Model_Runner.Bytes.Byte_Count :=
              At_Row + Model_Runner.Bytes.Byte_Count (Step) * Row_Bytes;
            Scale_Row : constant Element_Count := At_Scale + Step * Blocks;
            Index : Element_Count := 0;
         begin
            while Index < Span loop
               declare
                  Element : constant Element_Count := Offset + Index;
                  In_Block : constant Element_Count :=
                    Element_Count'Min
                      (Nibble_Block - Element mod Nibble_Block, Span - Index);
                  Factor : constant N.Real :=
                    Weight * Scales (Scale_Row + Element / Nibble_Block);
               begin
                  for Within in 0 .. In_Block - 1 loop
                     declare
                        E    : constant Element_Count := Element + Within;
                        Held : constant Model_Runner.Bytes.Byte :=
                          Values (Row + Model_Runner.Bytes.Byte_Count (E / 2));
                        Nibble : constant Integer :=
                          Integer (if E mod 2 = 0 then Held and 15 else Held / 16);
                     begin
                        Sums (Sums'First + Index + Within) :=
                          Sums (Sums'First + Index + Within)
                          + Factor * N.Real (Nibble - 8);
                     end;
                  end loop;
                  Index := Index + In_Block;
               end;
            end loop;
         end;
      end loop;
   end Blend_Run_Fourth;

   ----------------------
   -- Blend_Run_Eighth --
   ----------------------

   procedure Blend_Run_Eighth
     (Sums      : in out Real_Array;
      Weights   : Real_Array;
      At_Weight : Element_Count;
      Scales    : Real_Array;
      At_Scale  : Element_Count;
      Values    : Model_Runner.Bytes.Byte_Array;
      At_Value  : Model_Runner.Bytes.Byte_Index;
      Stride    : Element_Count;
      Steps     : Element_Count)
   is
      use type Model_Runner.Bytes.Byte_Count;

      Span : constant Element_Count := Element_Count (Sums'Length);
   begin
      if Steps = 0
        or else Span = 0
        or else At_Weight < Weights'First
        or else At_Scale < Scales'First
        or else At_Value < Values'First
        or else At_Weight - Weights'First + Steps
                  > Element_Count (Weights'Length)
        or else At_Scale - Scales'First + Steps
                  > Element_Count (Scales'Length)
        or else Stride < Span
        or else At_Value - Values'First
                  + Model_Runner.Bytes.Byte_Count
                      ((Steps - 1) * Stride + Span) > Values'Length
      then
         return;
      end if;

      if Wide_Lanes and then Span = Held_Run then
         declare
            LF : constant Character := ASCII.LF;

            Sums_At   : constant System.Address := Sums (Sums'First)'Address;
            Weight_At : System.Address := Weights (At_Weight)'Address;
            Scale_At  : System.Address := Scales (At_Scale)'Address;
            Value_At  : System.Address := Values (At_Value)'Address;
            Left      : Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Steps);
            Apart     : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Stride);
         begin
            System.Machine_Code.Asm
              ("movl $128, %%eax"                        & LF
               & "vmovd %%eax, %%xmm10"                  & LF
               & "vpbroadcastd %%xmm10, %%ymm10"         & LF
               & "vmovups 0(%4), %%ymm0"                 & LF
               & "vmovups 32(%4), %%ymm1"                & LF
               & "vmovups 64(%4), %%ymm2"                & LF
               & "vmovups 96(%4), %%ymm3"                & LF
               & "vmovups 128(%4), %%ymm4"               & LF
               & "vmovups 160(%4), %%ymm5"               & LF
               & "vmovups 192(%4), %%ymm6"               & LF
               & "vmovups 224(%4), %%ymm7"               & LF

               --  One position a turn: its score times its row's scale into
               --  all eight lanes, then eight widen-unbias-convert-multiply
               --  groups reading sixty-four bytes where the exact path
               --  reads two hundred and fifty-six.
               & "1:"                                    & LF
               & "vbroadcastss (%0), %%ymm8"             & LF
               & "vbroadcastss (%1), %%ymm9"             & LF
               & "vmulps %%ymm9, %%ymm8, %%ymm8"         & LF
               & "vpmovzxbd 0(%2), %%ymm9"             & LF
               & "vpsubd %%ymm10, %%ymm9, %%ymm9"      & LF
               & "vcvtdq2ps %%ymm9, %%ymm9"             & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm0"   & LF
               & "vpmovzxbd 8(%2), %%ymm9"             & LF
               & "vpsubd %%ymm10, %%ymm9, %%ymm9"      & LF
               & "vcvtdq2ps %%ymm9, %%ymm9"             & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm1"   & LF
               & "vpmovzxbd 16(%2), %%ymm9"            & LF
               & "vpsubd %%ymm10, %%ymm9, %%ymm9"      & LF
               & "vcvtdq2ps %%ymm9, %%ymm9"             & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm2"   & LF
               & "vpmovzxbd 24(%2), %%ymm9"            & LF
               & "vpsubd %%ymm10, %%ymm9, %%ymm9"      & LF
               & "vcvtdq2ps %%ymm9, %%ymm9"             & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm3"   & LF
               & "vpmovzxbd 32(%2), %%ymm9"            & LF
               & "vpsubd %%ymm10, %%ymm9, %%ymm9"      & LF
               & "vcvtdq2ps %%ymm9, %%ymm9"             & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm4"   & LF
               & "vpmovzxbd 40(%2), %%ymm9"            & LF
               & "vpsubd %%ymm10, %%ymm9, %%ymm9"      & LF
               & "vcvtdq2ps %%ymm9, %%ymm9"             & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm5"   & LF
               & "vpmovzxbd 48(%2), %%ymm9"            & LF
               & "vpsubd %%ymm10, %%ymm9, %%ymm9"      & LF
               & "vcvtdq2ps %%ymm9, %%ymm9"             & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm6"   & LF
               & "vpmovzxbd 56(%2), %%ymm9"            & LF
               & "vpsubd %%ymm10, %%ymm9, %%ymm9"      & LF
               & "vcvtdq2ps %%ymm9, %%ymm9"             & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm7"   & LF
               & "addq $4, %0"                           & LF
               & "addq $4, %1"                           & LF
               & "addq %5, %2"                           & LF
               & "decq %3"                               & LF
               & "jnz 1b"                                & LF

               & "vmovups %%ymm0, 0(%4)"                 & LF
               & "vmovups %%ymm1, 32(%4)"                & LF
               & "vmovups %%ymm2, 64(%4)"                & LF
               & "vmovups %%ymm3, 96(%4)"                & LF
               & "vmovups %%ymm4, 128(%4)"               & LF
               & "vmovups %%ymm5, 160(%4)"               & LF
               & "vmovups %%ymm6, 192(%4)"               & LF
               & "vmovups %%ymm7, 224(%4)"               & LF
               & "vzeroupper",
               Outputs =>
                 [System.Address'Asm_Output ("+r", Weight_At),
                  System.Address'Asm_Output ("+r", Scale_At),
                  System.Address'Asm_Output ("+r", Value_At),
                  Interfaces.Unsigned_64'Asm_Output ("+r", Left)],
               Inputs   =>
                 [System.Address'Asm_Input ("r", Sums_At),
                  Interfaces.Unsigned_64'Asm_Input ("r", Apart)],
               Clobber  =>
                 "rax, ymm0, ymm1, ymm2, ymm3, ymm4, ymm5, ymm6, ymm7, "
                 & "ymm8, ymm9, ymm10, cc, memory",
               Volatile => True);

            return;
         end;
      end if;

      for Step in 0 .. Steps - 1 loop
         declare
            Weight : constant N.Real :=
              Weights (At_Weight + Step) * Scales (At_Scale + Step);
            Here   : constant Model_Runner.Bytes.Byte_Count :=
              At_Value + Model_Runner.Bytes.Byte_Count (Step * Stride);
         begin
            for Index in 0 .. Span - 1 loop
               Sums (Sums'First + Index) :=
                 Sums (Sums'First + Index)
                 + Weight
                   * N.Real
                       (Integer
                          (Values
                             (Here + Model_Runner.Bytes.Byte_Count (Index)))
                        - 128);
            end loop;
         end;
      end loop;
   end Blend_Run_Eighth;

   ---------------------
   -- Head_Dot_Halved --
   ---------------------

   function Head_Dot_Halved
     (Left     : Real_Array;
      At_Left  : Element_Count;
      Right    : Half_Array;
      At_Right : Element_Count;
      Span     : Element_Count) return Real is
   begin
      if Span = 0
        or else At_Left < Left'First
        or else At_Right < Right'First
        or else At_Left - Left'First + Span > Element_Count (Left'Length)
        or else At_Right - Right'First + Span > Element_Count (Right'Length)
      then
         return 0.0;
      end if;

      if Wide_Lanes and then Span mod 8 = 0 then
         declare
            LF : constant Character := ASCII.LF;

            Left_At  : System.Address := Left (At_Left)'Address;
            Right_At : System.Address := Right (At_Right)'Address;
            Blocks   : Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Span / 8);
            Result   : N.Real;
         begin
            System.Machine_Code.Asm
              ("vxorps %%ymm0, %%ymm0, %%ymm0"           & LF
               & "1:"                                    & LF
               & "vmovups (%1), %%ymm1"                  & LF
               & "vcvtph2ps (%2), %%ymm2"                & LF
               & "vfmadd231ps %%ymm1, %%ymm2, %%ymm0"    & LF
               & "addq $32, %1"                          & LF
               & "addq $16, %2"                          & LF
               & "decq %3"                               & LF
               & "jnz 1b"                                & LF

               & "vextractf128 $1, %%ymm0, %%xmm1"       & LF
               & "vaddps %%xmm1, %%xmm0, %%xmm0"         & LF
               & "vhaddps %%xmm0, %%xmm0, %%xmm0"        & LF
               & "vhaddps %%xmm0, %%xmm0, %%xmm0"        & LF
               & "vmovss %%xmm0, %0"                     & LF
               & "vzeroupper",
               Outputs =>
                 [N.Real'Asm_Output ("=m", Result),
                  System.Address'Asm_Output ("+r", Left_At),
                  System.Address'Asm_Output ("+r", Right_At),
                  Interfaces.Unsigned_64'Asm_Output ("+r", Blocks)],
               Clobber  => "ymm0, ymm1, ymm2, cc, memory",
               Volatile => True);

            return Result;
         end;
      end if;

      declare
         Sum : N.Wide_Real := 0.0;
      begin
         for Index in 0 .. Span - 1 loop
            Sum := Sum
              + N.Wide_Real (Left (At_Left + Index))
                * N.Wide_Real (N.To_Real (Right (At_Right + Index)));
         end loop;

         return N.Real (Sum);
      end;
   end Head_Dot_Halved;

   --------------------
   -- Head_Dots_Four --
   --------------------

   procedure Head_Dots_Four
     (Left        : Real_Array;
      At_Left     : Element_Count;
      Left_Stride : Element_Count;
      Right       : Real_Array;
      At_Right    : Element_Count;
      Span        : Element_Count;
      Dots        : out Real_Array) is
   begin
      Dots := [others => 0.0];

      if Span = 0
        or else Left_Stride < Span
        or else At_Left < Left'First
        or else At_Right < Right'First
        or else At_Left - Left'First + 3 * Left_Stride + Span
                  > Element_Count (Left'Length)
        or else At_Right - Right'First + Span > Element_Count (Right'Length)
      then
         return;
      end if;

      if Wide_Lanes and then Span mod 8 = 0 then
         declare
            LF : constant Character := ASCII.LF;

            Left_At  : constant System.Address := Left (At_Left)'Address;
            Right_At : constant System.Address := Right (At_Right)'Address;
            Blocks   : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Span / 8);
            Apart    : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Left_Stride * 4);
            Into     : constant System.Address := Dots (Dots'First)'Address;
         begin
            --  The key's eight values read once a turn and multiplied
            --  into four running sums, a query each; the four then folded
            --  into one register of four, a lane a query.
            System.Machine_Code.Asm
              ("vxorps %%ymm0, %%ymm0, %%ymm0"           & LF
               & "vxorps %%ymm1, %%ymm1, %%ymm1"         & LF
               & "vxorps %%ymm2, %%ymm2, %%ymm2"         & LF
               & "vxorps %%ymm3, %%ymm3, %%ymm3"         & LF
               & "movq %0, %%r8"                         & LF
               & "movq %1, %%r9"                         & LF
               & "movq %2, %%r10"                        & LF
               & "leaq (%%r8,%3), %%r11"                 & LF
               & "1:"                                    & LF
               & "vmovups (%%r9), %%ymm4"              & LF
               & "vfmadd231ps (%%r8), %%ymm4, %%ymm0"    & LF
               & "vfmadd231ps (%%r11), %%ymm4, %%ymm1"   & LF
               & "vfmadd231ps (%%r11,%3), %%ymm4, %%ymm2" & LF
               & "vfmadd231ps (%%r11,%3,2), %%ymm4, %%ymm3" & LF
               & "addq $32, %%r8"                        & LF
               & "addq $32, %%r11"                       & LF
               & "addq $32, %%r9"                        & LF
               & "decq %%r10"                            & LF
               & "jnz 1b"                                & LF
               --  Each sum folded as Head_Dot folds its one --
               --  the upper half onto the lower, then two pairwise adds --
               --  so a query's score is the same to the bit whichever
               --  kernel took it; the pairwise adds of four at once.
               & "vextractf128 $1, %%ymm0, %%xmm4"       & LF
               & "vaddps %%xmm4, %%xmm0, %%xmm0"         & LF
               & "vextractf128 $1, %%ymm1, %%xmm4"       & LF
               & "vaddps %%xmm4, %%xmm1, %%xmm1"         & LF
               & "vextractf128 $1, %%ymm2, %%xmm4"       & LF
               & "vaddps %%xmm4, %%xmm2, %%xmm2"         & LF
               & "vextractf128 $1, %%ymm3, %%xmm4"       & LF
               & "vaddps %%xmm4, %%xmm3, %%xmm3"         & LF
               & "vhaddps %%xmm1, %%xmm0, %%xmm0"        & LF
               & "vhaddps %%xmm3, %%xmm2, %%xmm2"        & LF
               & "vhaddps %%xmm2, %%xmm0, %%xmm0"        & LF
               & "vmovups %%xmm0, (%4)"                  & LF
               & "vzeroupper",
               Inputs   =>
                 [System.Address'Asm_Input ("r", Left_At),
                  System.Address'Asm_Input ("r", Right_At),
                  Interfaces.Unsigned_64'Asm_Input ("r", Blocks),
                  Interfaces.Unsigned_64'Asm_Input ("r", Apart),
                  System.Address'Asm_Input ("r", Into)],
               Clobber  =>
                 "ymm0, ymm1, ymm2, ymm3, ymm4, r8, r9, r10, r11, cc, memory",
               Volatile => True);

            return;
         end;
      end if;

      for Which in 0 .. 3 loop
         Dots (Dots'First + Element_Count (Which)) :=
           Head_Dot
             (Left, At_Left + Element_Count (Which) * Left_Stride,
              Right, At_Right, Span);
      end loop;
   end Head_Dots_Four;

   ---------------------
   -- Head_Dots_Eight --
   ---------------------

   procedure Head_Dots_Eight
     (Left        : Real_Array;
      At_Left     : Element_Count;
      Left_Stride : Element_Count;
      Right       : Real_Array;
      At_Right    : Element_Count;
      Span        : Element_Count;
      Dots        : out Real_Array) is
   begin
      Dots := [others => 0.0];

      if Span = 0
        or else Left_Stride < Span
        or else At_Left < Left'First
        or else At_Right < Right'First
        or else At_Left - Left'First + 7 * Left_Stride + Span
                  > Element_Count (Left'Length)
        or else At_Right - Right'First + Span > Element_Count (Right'Length)
      then
         return;
      end if;

      if Wide_Lanes and then Span mod 8 = 0 then
         declare
            LF : constant Character := ASCII.LF;

            Left_At  : constant System.Address := Left (At_Left)'Address;
            Right_At : constant System.Address := Right (At_Right)'Address;
            Blocks   : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Span / 8);
            Apart    : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Left_Stride * 4);
            Into     : constant System.Address := Dots (Dots'First)'Address;
         begin
            --  Rows 0 to 5 through r8 and r11 = r8 + one stride, scaled by
            --  one, two and four; rows 6 and 7 through r12 = r8 + six.
            System.Machine_Code.Asm
              ("vxorps %%ymm0, %%ymm0, %%ymm0"           & LF
               & "vxorps %%ymm1, %%ymm1, %%ymm1"         & LF
               & "vxorps %%ymm2, %%ymm2, %%ymm2"         & LF
               & "vxorps %%ymm3, %%ymm3, %%ymm3"         & LF
               & "vxorps %%ymm4, %%ymm4, %%ymm4"         & LF
               & "vxorps %%ymm5, %%ymm5, %%ymm5"         & LF
               & "vxorps %%ymm6, %%ymm6, %%ymm6"         & LF
               & "vxorps %%ymm7, %%ymm7, %%ymm7"         & LF
               & "movq %0, %%r8"                         & LF
               & "movq %1, %%r9"                         & LF
               & "movq %2, %%r10"                        & LF
               & "leaq (%%r8,%3), %%r11"                 & LF
               & "leaq (%%r11,%3,4), %%r12"              & LF
               & "addq %3, %%r12"                        & LF
               & "1:"                                    & LF
               & "vmovups (%%r9), %%ymm8"              & LF
               & "vfmadd231ps (%%r8), %%ymm8, %%ymm0"    & LF
               & "vfmadd231ps (%%r11), %%ymm8, %%ymm1"   & LF
               & "vfmadd231ps (%%r8,%3,2), %%ymm8, %%ymm2" & LF
               & "vfmadd231ps (%%r11,%3,2), %%ymm8, %%ymm3" & LF
               & "vfmadd231ps (%%r8,%3,4), %%ymm8, %%ymm4" & LF
               & "vfmadd231ps (%%r11,%3,4), %%ymm8, %%ymm5" & LF
               & "vfmadd231ps (%%r12), %%ymm8, %%ymm6"   & LF
               & "vfmadd231ps (%%r12,%3), %%ymm8, %%ymm7" & LF
               & "addq $32, %%r8"                        & LF
               & "addq $32, %%r11"                       & LF
               & "addq $32, %%r12"                       & LF
               & "addq $32, %%r9"                        & LF
               & "decq %%r10"                            & LF
               & "jnz 1b"                                & LF
               --  Folded as Head_Dots_Four folds, for the same bits.
               & "vextractf128 $1, %%ymm0, %%xmm8"       & LF
               & "vaddps %%xmm8, %%xmm0, %%xmm0"         & LF
               & "vextractf128 $1, %%ymm1, %%xmm8"       & LF
               & "vaddps %%xmm8, %%xmm1, %%xmm1"         & LF
               & "vextractf128 $1, %%ymm2, %%xmm8"       & LF
               & "vaddps %%xmm8, %%xmm2, %%xmm2"         & LF
               & "vextractf128 $1, %%ymm3, %%xmm8"       & LF
               & "vaddps %%xmm8, %%xmm3, %%xmm3"         & LF
               & "vextractf128 $1, %%ymm4, %%xmm8"       & LF
               & "vaddps %%xmm8, %%xmm4, %%xmm4"         & LF
               & "vextractf128 $1, %%ymm5, %%xmm8"       & LF
               & "vaddps %%xmm8, %%xmm5, %%xmm5"         & LF
               & "vextractf128 $1, %%ymm6, %%xmm8"       & LF
               & "vaddps %%xmm8, %%xmm6, %%xmm6"         & LF
               & "vextractf128 $1, %%ymm7, %%xmm8"       & LF
               & "vaddps %%xmm8, %%xmm7, %%xmm7"         & LF
               & "vhaddps %%xmm1, %%xmm0, %%xmm0"        & LF
               & "vhaddps %%xmm3, %%xmm2, %%xmm2"        & LF
               & "vhaddps %%xmm2, %%xmm0, %%xmm0"        & LF
               & "vmovups %%xmm0, (%4)"                  & LF
               & "vhaddps %%xmm5, %%xmm4, %%xmm4"        & LF
               & "vhaddps %%xmm7, %%xmm6, %%xmm6"        & LF
               & "vhaddps %%xmm6, %%xmm4, %%xmm4"        & LF
               & "vmovups %%xmm4, 16(%4)"                & LF
               & "vzeroupper",
               Inputs   =>
                 [System.Address'Asm_Input ("r", Left_At),
                  System.Address'Asm_Input ("r", Right_At),
                  Interfaces.Unsigned_64'Asm_Input ("r", Blocks),
                  Interfaces.Unsigned_64'Asm_Input ("r", Apart),
                  System.Address'Asm_Input ("r", Into)],
               Clobber  =>
                 "ymm0, ymm1, ymm2, ymm3, ymm4, ymm5, ymm6, ymm7, ymm8, "
                 & "r8, r9, r10, r11, r12, cc, memory",
               Volatile => True);

            return;
         end;
      end if;

      for Which in 0 .. 7 loop
         Dots (Dots'First + Element_Count (Which)) :=
           Head_Dot
             (Left, At_Left + Element_Count (Which) * Left_Stride,
              Right, At_Right, Span);
      end loop;
   end Head_Dots_Eight;

   ------------------------
   -- Blend_Sixteen_Four --
   ------------------------

   procedure Blend_Sixteen_Four
     (Sums          : in out Real_Array;
      Weights       : Real_Array;
      At_Weight     : Element_Count;
      Weight_Stride : Element_Count;
      Values        : Real_Array;
      At_Value      : Element_Count;
      Stride        : Element_Count;
      Steps         : Element_Count) is
   begin
      if Steps = 0
        or else Stride < 16
        or else Weight_Stride < Steps
        or else At_Weight < Weights'First
        or else At_Value < Values'First
        or else At_Weight - Weights'First + 3 * Weight_Stride + Steps
                  > Element_Count (Weights'Length)
        or else At_Value - Values'First + (Steps - 1) * Stride + 16
                  > Element_Count (Values'Length)
      then
         return;
      end if;

      if Wide_Lanes then
         declare
            LF : constant Character := ASCII.LF;

            Sums_At   : constant System.Address := Sums (Sums'First)'Address;
            Weight_At : constant System.Address := Weights (At_Weight)'Address;
            Value_At  : constant System.Address := Values (At_Value)'Address;
            Left      : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Steps);
            Apart     : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Stride * 4);
            Rows      : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Weight_Stride * 4);
         begin
            --  A position a turn: its sixteen values read once, and
            --  each of the four queries' weights broadcast and multiplied
            --  into that query's two registers of sums.
            System.Machine_Code.Asm
              ("vmovups 0(%0), %%ymm0"                   & LF
               & "vmovups 32(%0), %%ymm1"                & LF
               & "vmovups 64(%0), %%ymm2"                & LF
               & "vmovups 96(%0), %%ymm3"                & LF
               & "vmovups 128(%0), %%ymm4"               & LF
               & "vmovups 160(%0), %%ymm5"               & LF
               & "vmovups 192(%0), %%ymm6"               & LF
               & "vmovups 224(%0), %%ymm7"               & LF
               & "movq %1, %%r8"                         & LF
               & "movq %2, %%r9"                         & LF
               & "movq %3, %%r10"                        & LF
               & "leaq (%%r8,%5), %%r11"                 & LF
               & "1:"                                    & LF
               & "vmovups 0(%%r9), %%ymm8"             & LF
               & "vmovups 32(%%r9), %%ymm9"            & LF
               & "vbroadcastss (%%r8), %%ymm10"          & LF
               & "vfmadd231ps %%ymm8, %%ymm10, %%ymm0"   & LF
               & "vfmadd231ps %%ymm9, %%ymm10, %%ymm1"   & LF
               & "vbroadcastss (%%r11), %%ymm11"         & LF
               & "vfmadd231ps %%ymm8, %%ymm11, %%ymm2"   & LF
               & "vfmadd231ps %%ymm9, %%ymm11, %%ymm3"   & LF
               & "vbroadcastss (%%r11,%5), %%ymm12"      & LF
               & "vfmadd231ps %%ymm8, %%ymm12, %%ymm4"   & LF
               & "vfmadd231ps %%ymm9, %%ymm12, %%ymm5"   & LF
               & "vbroadcastss (%%r11,%5,2), %%ymm13"    & LF
               & "vfmadd231ps %%ymm8, %%ymm13, %%ymm6"   & LF
               & "vfmadd231ps %%ymm9, %%ymm13, %%ymm7"   & LF
               & "addq $4, %%r8"                         & LF
               & "addq $4, %%r11"                        & LF
               & "addq %4, %%r9"                         & LF
               & "decq %%r10"                            & LF
               & "jnz 1b"                                & LF
               & "vmovups %%ymm0, 0(%0)"                 & LF
               & "vmovups %%ymm1, 32(%0)"                & LF
               & "vmovups %%ymm2, 64(%0)"                & LF
               & "vmovups %%ymm3, 96(%0)"                & LF
               & "vmovups %%ymm4, 128(%0)"               & LF
               & "vmovups %%ymm5, 160(%0)"               & LF
               & "vmovups %%ymm6, 192(%0)"               & LF
               & "vmovups %%ymm7, 224(%0)"               & LF
               & "vzeroupper",
               Inputs   =>
                 [System.Address'Asm_Input ("r", Sums_At),
                  System.Address'Asm_Input ("r", Weight_At),
                  System.Address'Asm_Input ("r", Value_At),
                  Interfaces.Unsigned_64'Asm_Input ("r", Left),
                  Interfaces.Unsigned_64'Asm_Input ("r", Apart),
                  Interfaces.Unsigned_64'Asm_Input ("r", Rows)],
               Clobber  =>
                 "ymm0, ymm1, ymm2, ymm3, ymm4, ymm5, ymm6, ymm7, ymm8, "
                 & "ymm9, ymm10, ymm11, ymm12, ymm13, r8, r9, r10, r11, "
                 & "cc, memory",
               Volatile => True);

            return;
         end;
      end if;

      for Which in 0 .. 3 loop
         for Step in 0 .. Steps - 1 loop
            declare
               Weight : constant N.Real :=
                 Weights (At_Weight + Element_Count (Which) * Weight_Stride
                          + Step);
               Here   : constant Element_Count := At_Value + Step * Stride;
               Run    : constant Element_Count :=
                 Sums'First + Element_Count (Which) * 16;
            begin
               for Index in Element_Count range 0 .. 15 loop
                  Sums (Run + Index) :=
                    Sums (Run + Index)
                    + Weight * Values (Here + Index);
               end loop;
            end;
         end loop;
      end loop;
   end Blend_Sixteen_Four;

   --------------------------
   -- Key_Dots_Halved_Four --
   --------------------------

   procedure Key_Dots_Halved_Four
     (Left         : Real_Array;
      At_Left      : Element_Count;
      Right        : Half_Array;
      At_Right     : Element_Count;
      Right_Stride : Element_Count;
      Span         : Element_Count;
      Dots         : out Real_Array) is
   begin
      Dots := [others => 0.0];

      if Span = 0
        or else Right_Stride < Span
        or else At_Left < Left'First
        or else At_Right < Right'First
        or else At_Left - Left'First + Span > Element_Count (Left'Length)
        or else At_Right - Right'First + 3 * Right_Stride + Span
                  > Element_Count (Right'Length)
      then
         return;
      end if;

      if Wide_Lanes and then Span mod 8 = 0 then
         declare
            LF : constant Character := ASCII.LF;

            Left_At  : constant System.Address := Left (At_Left)'Address;
            Right_At : constant System.Address := Right (At_Right)'Address;
            Blocks   : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Span / 8);
            Apart    : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Right_Stride * 2);
            Into     : constant System.Address := Dots (Dots'First)'Address;
         begin
            --  The query's eight components read once a turn and multiplied
            --  into four running sums, a key each, every key's eight halves
            --  converted where it lies; the four then folded as
            --  Head_Dots_Halved_Four folds its four.
            System.Machine_Code.Asm
              ("vxorps %%ymm0, %%ymm0, %%ymm0"           & LF
               & "vxorps %%ymm1, %%ymm1, %%ymm1"         & LF
               & "vxorps %%ymm2, %%ymm2, %%ymm2"         & LF
               & "vxorps %%ymm3, %%ymm3, %%ymm3"         & LF
               & "movq %0, %%r8"                         & LF
               & "movq %1, %%r9"                         & LF
               & "movq %2, %%r10"                        & LF
               & "leaq (%%r9,%3), %%r11"                 & LF
               & "1:"                                    & LF
               & "vmovups (%%r8), %%ymm4"                & LF
               & "vcvtph2ps (%%r9), %%ymm5"              & LF
               & "vfmadd231ps %%ymm4, %%ymm5, %%ymm0"    & LF
               & "vcvtph2ps (%%r11), %%ymm6"             & LF
               & "vfmadd231ps %%ymm4, %%ymm6, %%ymm1"    & LF
               & "vcvtph2ps (%%r11,%3), %%ymm7"          & LF
               & "vfmadd231ps %%ymm4, %%ymm7, %%ymm2"    & LF
               & "vcvtph2ps (%%r11,%3,2), %%ymm8"        & LF
               & "vfmadd231ps %%ymm4, %%ymm8, %%ymm3"    & LF
               & "addq $32, %%r8"                        & LF
               & "addq $16, %%r9"                        & LF
               & "addq $16, %%r11"                       & LF
               & "decq %%r10"                            & LF
               & "jnz 1b"                                & LF
               & "vextractf128 $1, %%ymm0, %%xmm4"       & LF
               & "vaddps %%xmm4, %%xmm0, %%xmm0"         & LF
               & "vextractf128 $1, %%ymm1, %%xmm4"       & LF
               & "vaddps %%xmm4, %%xmm1, %%xmm1"         & LF
               & "vextractf128 $1, %%ymm2, %%xmm4"       & LF
               & "vaddps %%xmm4, %%xmm2, %%xmm2"         & LF
               & "vextractf128 $1, %%ymm3, %%xmm4"       & LF
               & "vaddps %%xmm4, %%xmm3, %%xmm3"         & LF
               & "vhaddps %%xmm1, %%xmm0, %%xmm0"        & LF
               & "vhaddps %%xmm3, %%xmm2, %%xmm2"        & LF
               & "vhaddps %%xmm2, %%xmm0, %%xmm0"        & LF
               & "vmovups %%xmm0, (%4)"                  & LF
               & "vzeroupper",
               Inputs   =>
                 [System.Address'Asm_Input ("r", Left_At),
                  System.Address'Asm_Input ("r", Right_At),
                  Interfaces.Unsigned_64'Asm_Input ("r", Blocks),
                  Interfaces.Unsigned_64'Asm_Input ("r", Apart),
                  System.Address'Asm_Input ("r", Into)],
               Clobber  =>
                 "ymm0, ymm1, ymm2, ymm3, ymm4, ymm5, ymm6, ymm7, ymm8, "
                 & "r8, r9, r10, r11, cc, memory",
               Volatile => True);

            return;
         end;
      end if;

      for Which in 0 .. 3 loop
         Dots (Dots'First + Element_Count (Which)) :=
           Head_Dot_Halved
             (Left, At_Left,
              Right, At_Right + Element_Count (Which) * Right_Stride, Span);
      end loop;
   end Key_Dots_Halved_Four;

   ---------------------------
   -- Head_Dots_Halved_Four --
   ---------------------------

   procedure Head_Dots_Halved_Four
     (Left        : Real_Array;
      At_Left     : Element_Count;
      Left_Stride : Element_Count;
      Right       : Half_Array;
      At_Right    : Element_Count;
      Span        : Element_Count;
      Dots        : out Real_Array) is
   begin
      Dots := [others => 0.0];

      if Span = 0
        or else Left_Stride < Span
        or else At_Left < Left'First
        or else At_Right < Right'First
        or else At_Left - Left'First + 3 * Left_Stride + Span
                  > Element_Count (Left'Length)
        or else At_Right - Right'First + Span > Element_Count (Right'Length)
      then
         return;
      end if;

      if Wide_Lanes and then Span mod 8 = 0 then
         declare
            LF : constant Character := ASCII.LF;

            Left_At  : constant System.Address := Left (At_Left)'Address;
            Right_At : constant System.Address := Right (At_Right)'Address;
            Blocks   : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Span / 8);
            Apart    : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Left_Stride * 4);
            Into     : constant System.Address := Dots (Dots'First)'Address;
         begin
            --  The key's eight halves converted once a turn and multiplied
            --  into four running sums, a query each; the four then folded
            --  into one register of four, a lane a query.
            System.Machine_Code.Asm
              ("vxorps %%ymm0, %%ymm0, %%ymm0"           & LF
               & "vxorps %%ymm1, %%ymm1, %%ymm1"         & LF
               & "vxorps %%ymm2, %%ymm2, %%ymm2"         & LF
               & "vxorps %%ymm3, %%ymm3, %%ymm3"         & LF
               & "movq %0, %%r8"                         & LF
               & "movq %1, %%r9"                         & LF
               & "movq %2, %%r10"                        & LF
               & "leaq (%%r8,%3), %%r11"                 & LF
               & "1:"                                    & LF
               & "vcvtph2ps (%%r9), %%ymm4"              & LF
               & "vfmadd231ps (%%r8), %%ymm4, %%ymm0"    & LF
               & "vfmadd231ps (%%r11), %%ymm4, %%ymm1"   & LF
               & "vfmadd231ps (%%r11,%3), %%ymm4, %%ymm2" & LF
               & "vfmadd231ps (%%r11,%3,2), %%ymm4, %%ymm3" & LF
               & "addq $32, %%r8"                        & LF
               & "addq $32, %%r11"                       & LF
               & "addq $16, %%r9"                        & LF
               & "decq %%r10"                            & LF
               & "jnz 1b"                                & LF
               --  Each sum folded as Head_Dot_Halved folds its one --
               --  the upper half onto the lower, then two pairwise adds --
               --  so a query's score is the same to the bit whichever
               --  kernel took it; the pairwise adds of four at once.
               & "vextractf128 $1, %%ymm0, %%xmm4"       & LF
               & "vaddps %%xmm4, %%xmm0, %%xmm0"         & LF
               & "vextractf128 $1, %%ymm1, %%xmm4"       & LF
               & "vaddps %%xmm4, %%xmm1, %%xmm1"         & LF
               & "vextractf128 $1, %%ymm2, %%xmm4"       & LF
               & "vaddps %%xmm4, %%xmm2, %%xmm2"         & LF
               & "vextractf128 $1, %%ymm3, %%xmm4"       & LF
               & "vaddps %%xmm4, %%xmm3, %%xmm3"         & LF
               & "vhaddps %%xmm1, %%xmm0, %%xmm0"        & LF
               & "vhaddps %%xmm3, %%xmm2, %%xmm2"        & LF
               & "vhaddps %%xmm2, %%xmm0, %%xmm0"        & LF
               & "vmovups %%xmm0, (%4)"                  & LF
               & "vzeroupper",
               Inputs   =>
                 [System.Address'Asm_Input ("r", Left_At),
                  System.Address'Asm_Input ("r", Right_At),
                  Interfaces.Unsigned_64'Asm_Input ("r", Blocks),
                  Interfaces.Unsigned_64'Asm_Input ("r", Apart),
                  System.Address'Asm_Input ("r", Into)],
               Clobber  =>
                 "ymm0, ymm1, ymm2, ymm3, ymm4, r8, r9, r10, r11, cc, memory",
               Volatile => True);

            return;
         end;
      end if;

      for Which in 0 .. 3 loop
         Dots (Dots'First + Element_Count (Which)) :=
           Head_Dot_Halved
             (Left, At_Left + Element_Count (Which) * Left_Stride,
              Right, At_Right, Span);
      end loop;
   end Head_Dots_Halved_Four;

   ----------------------------
   -- Head_Dots_Halved_Eight --
   ----------------------------

   procedure Head_Dots_Halved_Eight
     (Left        : Real_Array;
      At_Left     : Element_Count;
      Left_Stride : Element_Count;
      Right       : Half_Array;
      At_Right    : Element_Count;
      Span        : Element_Count;
      Dots        : out Real_Array) is
   begin
      Dots := [others => 0.0];

      if Span = 0
        or else Left_Stride < Span
        or else At_Left < Left'First
        or else At_Right < Right'First
        or else At_Left - Left'First + 7 * Left_Stride + Span
                  > Element_Count (Left'Length)
        or else At_Right - Right'First + Span > Element_Count (Right'Length)
      then
         return;
      end if;

      if Wide_Lanes and then Span mod 8 = 0 then
         declare
            LF : constant Character := ASCII.LF;

            Left_At  : constant System.Address := Left (At_Left)'Address;
            Right_At : constant System.Address := Right (At_Right)'Address;
            Blocks   : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Span / 8);
            Apart    : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Left_Stride * 4);
            Into     : constant System.Address := Dots (Dots'First)'Address;
         begin
            --  Rows 0 to 5 through r8 and r11 = r8 + one stride, scaled by
            --  one, two and four; rows 6 and 7 through r12 = r8 + six.
            System.Machine_Code.Asm
              ("vxorps %%ymm0, %%ymm0, %%ymm0"           & LF
               & "vxorps %%ymm1, %%ymm1, %%ymm1"         & LF
               & "vxorps %%ymm2, %%ymm2, %%ymm2"         & LF
               & "vxorps %%ymm3, %%ymm3, %%ymm3"         & LF
               & "vxorps %%ymm4, %%ymm4, %%ymm4"         & LF
               & "vxorps %%ymm5, %%ymm5, %%ymm5"         & LF
               & "vxorps %%ymm6, %%ymm6, %%ymm6"         & LF
               & "vxorps %%ymm7, %%ymm7, %%ymm7"         & LF
               & "movq %0, %%r8"                         & LF
               & "movq %1, %%r9"                         & LF
               & "movq %2, %%r10"                        & LF
               & "leaq (%%r8,%3), %%r11"                 & LF
               & "leaq (%%r11,%3,4), %%r12"              & LF
               & "addq %3, %%r12"                        & LF
               & "1:"                                    & LF
               & "vcvtph2ps (%%r9), %%ymm8"              & LF
               & "vfmadd231ps (%%r8), %%ymm8, %%ymm0"    & LF
               & "vfmadd231ps (%%r11), %%ymm8, %%ymm1"   & LF
               & "vfmadd231ps (%%r8,%3,2), %%ymm8, %%ymm2" & LF
               & "vfmadd231ps (%%r11,%3,2), %%ymm8, %%ymm3" & LF
               & "vfmadd231ps (%%r8,%3,4), %%ymm8, %%ymm4" & LF
               & "vfmadd231ps (%%r11,%3,4), %%ymm8, %%ymm5" & LF
               & "vfmadd231ps (%%r12), %%ymm8, %%ymm6"   & LF
               & "vfmadd231ps (%%r12,%3), %%ymm8, %%ymm7" & LF
               & "addq $32, %%r8"                        & LF
               & "addq $32, %%r11"                       & LF
               & "addq $32, %%r12"                       & LF
               & "addq $16, %%r9"                        & LF
               & "decq %%r10"                            & LF
               & "jnz 1b"                                & LF
               --  Folded as Head_Dots_Halved_Four folds, for the same bits.
               & "vextractf128 $1, %%ymm0, %%xmm8"       & LF
               & "vaddps %%xmm8, %%xmm0, %%xmm0"         & LF
               & "vextractf128 $1, %%ymm1, %%xmm8"       & LF
               & "vaddps %%xmm8, %%xmm1, %%xmm1"         & LF
               & "vextractf128 $1, %%ymm2, %%xmm8"       & LF
               & "vaddps %%xmm8, %%xmm2, %%xmm2"         & LF
               & "vextractf128 $1, %%ymm3, %%xmm8"       & LF
               & "vaddps %%xmm8, %%xmm3, %%xmm3"         & LF
               & "vextractf128 $1, %%ymm4, %%xmm8"       & LF
               & "vaddps %%xmm8, %%xmm4, %%xmm4"         & LF
               & "vextractf128 $1, %%ymm5, %%xmm8"       & LF
               & "vaddps %%xmm8, %%xmm5, %%xmm5"         & LF
               & "vextractf128 $1, %%ymm6, %%xmm8"       & LF
               & "vaddps %%xmm8, %%xmm6, %%xmm6"         & LF
               & "vextractf128 $1, %%ymm7, %%xmm8"       & LF
               & "vaddps %%xmm8, %%xmm7, %%xmm7"         & LF
               & "vhaddps %%xmm1, %%xmm0, %%xmm0"        & LF
               & "vhaddps %%xmm3, %%xmm2, %%xmm2"        & LF
               & "vhaddps %%xmm2, %%xmm0, %%xmm0"        & LF
               & "vmovups %%xmm0, (%4)"                  & LF
               & "vhaddps %%xmm5, %%xmm4, %%xmm4"        & LF
               & "vhaddps %%xmm7, %%xmm6, %%xmm6"        & LF
               & "vhaddps %%xmm6, %%xmm4, %%xmm4"        & LF
               & "vmovups %%xmm4, 16(%4)"                & LF
               & "vzeroupper",
               Inputs   =>
                 [System.Address'Asm_Input ("r", Left_At),
                  System.Address'Asm_Input ("r", Right_At),
                  Interfaces.Unsigned_64'Asm_Input ("r", Blocks),
                  Interfaces.Unsigned_64'Asm_Input ("r", Apart),
                  System.Address'Asm_Input ("r", Into)],
               Clobber  =>
                 "ymm0, ymm1, ymm2, ymm3, ymm4, ymm5, ymm6, ymm7, ymm8, "
                 & "r8, r9, r10, r11, r12, cc, memory",
               Volatile => True);

            return;
         end;
      end if;

      for Which in 0 .. 7 loop
         Dots (Dots'First + Element_Count (Which)) :=
           Head_Dot_Halved
             (Left, At_Left + Element_Count (Which) * Left_Stride,
              Right, At_Right, Span);
      end loop;
   end Head_Dots_Halved_Eight;

   -------------------------------
   -- Blend_Sixteen_Halved_Four --
   -------------------------------

   procedure Blend_Sixteen_Halved_Four
     (Sums          : in out Real_Array;
      Weights       : Real_Array;
      At_Weight     : Element_Count;
      Weight_Stride : Element_Count;
      Values        : Half_Array;
      At_Value      : Element_Count;
      Stride        : Element_Count;
      Steps         : Element_Count) is
   begin
      if Steps = 0
        or else Stride < 16
        or else Weight_Stride < Steps
        or else At_Weight < Weights'First
        or else At_Value < Values'First
        or else At_Weight - Weights'First + 3 * Weight_Stride + Steps
                  > Element_Count (Weights'Length)
        or else At_Value - Values'First + (Steps - 1) * Stride + 16
                  > Element_Count (Values'Length)
      then
         return;
      end if;

      if Wide_Lanes then
         declare
            LF : constant Character := ASCII.LF;

            Sums_At   : constant System.Address := Sums (Sums'First)'Address;
            Weight_At : constant System.Address := Weights (At_Weight)'Address;
            Value_At  : constant System.Address := Values (At_Value)'Address;
            Left      : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Steps);
            Apart     : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Stride * 2);
            Rows      : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Weight_Stride * 4);
         begin
            --  A position a turn: its sixteen values converted once, and
            --  each of the four queries' weights broadcast and multiplied
            --  into that query's two registers of sums.
            System.Machine_Code.Asm
              ("vmovups 0(%0), %%ymm0"                   & LF
               & "vmovups 32(%0), %%ymm1"                & LF
               & "vmovups 64(%0), %%ymm2"                & LF
               & "vmovups 96(%0), %%ymm3"                & LF
               & "vmovups 128(%0), %%ymm4"               & LF
               & "vmovups 160(%0), %%ymm5"               & LF
               & "vmovups 192(%0), %%ymm6"               & LF
               & "vmovups 224(%0), %%ymm7"               & LF
               & "movq %1, %%r8"                         & LF
               & "movq %2, %%r9"                         & LF
               & "movq %3, %%r10"                        & LF
               & "leaq (%%r8,%5), %%r11"                 & LF
               & "1:"                                    & LF
               & "vcvtph2ps 0(%%r9), %%ymm8"             & LF
               & "vcvtph2ps 16(%%r9), %%ymm9"            & LF
               & "vbroadcastss (%%r8), %%ymm10"          & LF
               & "vfmadd231ps %%ymm8, %%ymm10, %%ymm0"   & LF
               & "vfmadd231ps %%ymm9, %%ymm10, %%ymm1"   & LF
               & "vbroadcastss (%%r11), %%ymm11"         & LF
               & "vfmadd231ps %%ymm8, %%ymm11, %%ymm2"   & LF
               & "vfmadd231ps %%ymm9, %%ymm11, %%ymm3"   & LF
               & "vbroadcastss (%%r11,%5), %%ymm12"      & LF
               & "vfmadd231ps %%ymm8, %%ymm12, %%ymm4"   & LF
               & "vfmadd231ps %%ymm9, %%ymm12, %%ymm5"   & LF
               & "vbroadcastss (%%r11,%5,2), %%ymm13"    & LF
               & "vfmadd231ps %%ymm8, %%ymm13, %%ymm6"   & LF
               & "vfmadd231ps %%ymm9, %%ymm13, %%ymm7"   & LF
               & "addq $4, %%r8"                         & LF
               & "addq $4, %%r11"                        & LF
               & "addq %4, %%r9"                         & LF
               & "decq %%r10"                            & LF
               & "jnz 1b"                                & LF
               & "vmovups %%ymm0, 0(%0)"                 & LF
               & "vmovups %%ymm1, 32(%0)"                & LF
               & "vmovups %%ymm2, 64(%0)"                & LF
               & "vmovups %%ymm3, 96(%0)"                & LF
               & "vmovups %%ymm4, 128(%0)"               & LF
               & "vmovups %%ymm5, 160(%0)"               & LF
               & "vmovups %%ymm6, 192(%0)"               & LF
               & "vmovups %%ymm7, 224(%0)"               & LF
               & "vzeroupper",
               Inputs   =>
                 [System.Address'Asm_Input ("r", Sums_At),
                  System.Address'Asm_Input ("r", Weight_At),
                  System.Address'Asm_Input ("r", Value_At),
                  Interfaces.Unsigned_64'Asm_Input ("r", Left),
                  Interfaces.Unsigned_64'Asm_Input ("r", Apart),
                  Interfaces.Unsigned_64'Asm_Input ("r", Rows)],
               Clobber  =>
                 "ymm0, ymm1, ymm2, ymm3, ymm4, ymm5, ymm6, ymm7, ymm8, "
                 & "ymm9, ymm10, ymm11, ymm12, ymm13, r8, r9, r10, r11, "
                 & "cc, memory",
               Volatile => True);

            return;
         end;
      end if;

      for Which in 0 .. 3 loop
         for Step in 0 .. Steps - 1 loop
            declare
               Weight : constant N.Real :=
                 Weights (At_Weight + Element_Count (Which) * Weight_Stride
                          + Step);
               Here   : constant Element_Count := At_Value + Step * Stride;
               Run    : constant Element_Count :=
                 Sums'First + Element_Count (Which) * 16;
            begin
               for Index in Element_Count range 0 .. 15 loop
                  Sums (Run + Index) :=
                    Sums (Run + Index)
                    + Weight * N.To_Real (Values (Here + Index));
               end loop;
            end;
         end loop;
      end loop;
   end Blend_Sixteen_Halved_Four;

   ----------------------
   -- Blend_Run_Halved --
   ----------------------

   procedure Blend_Run_Halved
     (Sums      : in out Real_Array;
      Weights   : Real_Array;
      At_Weight : Element_Count;
      Values    : Half_Array;
      At_Value  : Element_Count;
      Stride    : Element_Count;
      Steps     : Element_Count)
   is
      Span : constant Element_Count := Element_Count (Sums'Length);
   begin
      if Steps = 0
        or else Span = 0
        or else At_Weight < Weights'First
        or else At_Value < Values'First
        or else At_Weight - Weights'First + Steps
                  > Element_Count (Weights'Length)
        or else Stride < Span
        or else At_Value - Values'First + (Steps - 1) * Stride + Span
                  > Element_Count (Values'Length)
      then
         return;
      end if;

      if Wide_Lanes and then Span = Held_Run then
         declare
            LF : constant Character := ASCII.LF;

            Sums_At   : constant System.Address := Sums (Sums'First)'Address;
            Weight_At : System.Address := Weights (At_Weight)'Address;
            Value_At  : System.Address := Values (At_Value)'Address;
            Left      : Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Steps);
            Apart     : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Stride * 2);
         begin
            System.Machine_Code.Asm
              ("vmovups 0(%3), %%ymm0"                   & LF
               & "vmovups 32(%3), %%ymm1"                & LF
               & "vmovups 64(%3), %%ymm2"                & LF
               & "vmovups 96(%3), %%ymm3"                & LF
               & "vmovups 128(%3), %%ymm4"               & LF
               & "vmovups 160(%3), %%ymm5"               & LF
               & "vmovups 192(%3), %%ymm6"               & LF
               & "vmovups 224(%3), %%ymm7"               & LF

               --  One position a turn: its score into all eight lanes,
               --  then eight converts and eight fused multiply-adds. The
               --  convert is what the narrow cache costs and the sixteen
               --  bytes it reads instead of thirty-two are what it buys.
               & "1:"                                    & LF
               & "vbroadcastss (%0), %%ymm8"             & LF
               & "vcvtph2ps 0(%1), %%ymm9"               & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm0"    & LF
               & "vcvtph2ps 16(%1), %%ymm9"              & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm1"    & LF
               & "vcvtph2ps 32(%1), %%ymm9"              & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm2"    & LF
               & "vcvtph2ps 48(%1), %%ymm9"              & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm3"    & LF
               & "vcvtph2ps 64(%1), %%ymm9"              & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm4"    & LF
               & "vcvtph2ps 80(%1), %%ymm9"              & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm5"    & LF
               & "vcvtph2ps 96(%1), %%ymm9"              & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm6"    & LF
               & "vcvtph2ps 112(%1), %%ymm9"             & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm7"    & LF
               & "addq $4, %0"                           & LF
               & "addq %4, %1"                           & LF
               & "decq %2"                               & LF
               & "jnz 1b"                                & LF

               & "vmovups %%ymm0, 0(%3)"                 & LF
               & "vmovups %%ymm1, 32(%3)"                & LF
               & "vmovups %%ymm2, 64(%3)"                & LF
               & "vmovups %%ymm3, 96(%3)"                & LF
               & "vmovups %%ymm4, 128(%3)"               & LF
               & "vmovups %%ymm5, 160(%3)"               & LF
               & "vmovups %%ymm6, 192(%3)"               & LF
               & "vmovups %%ymm7, 224(%3)"               & LF
               & "vzeroupper",
               Outputs =>
                 [System.Address'Asm_Output ("+r", Weight_At),
                  System.Address'Asm_Output ("+r", Value_At),
                  Interfaces.Unsigned_64'Asm_Output ("+r", Left)],
               Inputs   =>
                 [System.Address'Asm_Input ("r", Sums_At),
                  Interfaces.Unsigned_64'Asm_Input ("r", Apart)],
               Clobber  =>
                 "ymm0, ymm1, ymm2, ymm3, ymm4, ymm5, ymm6, ymm7, ymm8, "
                 & "ymm9, cc, memory",
               Volatile => True);

            return;
         end;

      --  And the shorter runs a head ends in: 96 is 64 and 32 (phi-3),
      --  80 is 64 and 16 (phi-2). The remainder went through the loop
      --  below, a software conversion an element, and a phi-3 token's
      --  attention took 3.6 ms over 67 MB of cache.
      elsif Wide_Lanes and then Span = 32 then
         declare
            LF : constant Character := ASCII.LF;

            Sums_At   : constant System.Address := Sums (Sums'First)'Address;
            Weight_At : System.Address := Weights (At_Weight)'Address;
            Value_At  : System.Address := Values (At_Value)'Address;
            Left      : Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Steps);
            Apart     : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Stride * 2);
         begin
            System.Machine_Code.Asm
              ("vmovups 0(%3), %%ymm0"                  & LF
               & "vmovups 32(%3), %%ymm1"                 & LF
               & "vmovups 64(%3), %%ymm2"                 & LF
               & "vmovups 96(%3), %%ymm3"                 & LF
               & "1:"                                     & LF
               & "vbroadcastss (%0), %%ymm8"              & LF
               & "vcvtph2ps 0(%1), %%ymm9"                & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm0"     & LF
               & "vcvtph2ps 16(%1), %%ymm9"               & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm1"     & LF
               & "vcvtph2ps 32(%1), %%ymm9"               & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm2"     & LF
               & "vcvtph2ps 48(%1), %%ymm9"               & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm3"     & LF
               & "addq $4, %0"                            & LF
               & "addq %4, %1"                            & LF
               & "decq %2"                                & LF
               & "jnz 1b"                                 & LF
               & "vmovups %%ymm0, 0(%3)"                  & LF
               & "vmovups %%ymm1, 32(%3)"                 & LF
               & "vmovups %%ymm2, 64(%3)"                 & LF
               & "vmovups %%ymm3, 96(%3)"                 & LF
               & "vzeroupper",
               Outputs =>
                 [System.Address'Asm_Output ("+r", Weight_At),
                  System.Address'Asm_Output ("+r", Value_At),
                  Interfaces.Unsigned_64'Asm_Output ("+r", Left)],
               Inputs   =>
                 [System.Address'Asm_Input ("r", Sums_At),
                  Interfaces.Unsigned_64'Asm_Input ("r", Apart)],
               Clobber  =>
                 "ymm0, ymm1, ymm2, ymm3, ymm8, ymm9, cc, memory",
               Volatile => True);

            return;
         end;
      elsif Wide_Lanes and then Span = 16 then
         declare
            LF : constant Character := ASCII.LF;

            Sums_At   : constant System.Address := Sums (Sums'First)'Address;
            Weight_At : System.Address := Weights (At_Weight)'Address;
            Value_At  : System.Address := Values (At_Value)'Address;
            Left      : Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Steps);
            Apart     : constant Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Stride * 2);
         begin
            System.Machine_Code.Asm
              ("vmovups 0(%3), %%ymm0"                  & LF
               & "vmovups 32(%3), %%ymm1"                 & LF
               & "1:"                                     & LF
               & "vbroadcastss (%0), %%ymm8"              & LF
               & "vcvtph2ps 0(%1), %%ymm9"                & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm0"     & LF
               & "vcvtph2ps 16(%1), %%ymm9"               & LF
               & "vfmadd231ps %%ymm9, %%ymm8, %%ymm1"     & LF
               & "addq $4, %0"                            & LF
               & "addq %4, %1"                            & LF
               & "decq %2"                                & LF
               & "jnz 1b"                                 & LF
               & "vmovups %%ymm0, 0(%3)"                  & LF
               & "vmovups %%ymm1, 32(%3)"                 & LF
               & "vzeroupper",
               Outputs =>
                 [System.Address'Asm_Output ("+r", Weight_At),
                  System.Address'Asm_Output ("+r", Value_At),
                  Interfaces.Unsigned_64'Asm_Output ("+r", Left)],
               Inputs   =>
                 [System.Address'Asm_Input ("r", Sums_At),
                  Interfaces.Unsigned_64'Asm_Input ("r", Apart)],
               Clobber  =>
                 "ymm0, ymm1, ymm8, ymm9, cc, memory",
               Volatile => True);

            return;
         end;
      end if;

      for Step in 0 .. Steps - 1 loop
         declare
            Weight : constant N.Real := Weights (At_Weight + Step);
            Here   : constant Element_Count := At_Value + Step * Stride;
         begin
            for Index in 0 .. Span - 1 loop
               Sums (Sums'First + Index) :=
                 Sums (Sums'First + Index)
                 + Weight * N.To_Real (Values (Here + Index));
            end loop;
         end;
      end loop;
   end Blend_Run_Halved;

   --------------
   -- RMS_Norm --
   --------------

   function RMS_Scale (Value : Real_Array; Epsilon : Real) return Real is
      Sum : Wide_Real := 0.0;
   begin
      if Value'Length = 0 then
         return 0.0;
      end if;
      for X of Value loop Sum := Sum + Wide_Real (X * X); end loop;
      declare
         Mean : constant Real := Real (Sum / Wide_Real (Value'Length));
      begin
         return 1.0 / Real (N.Sqrt (Wide_Real (Mean + Epsilon)));
      end;
   end RMS_Scale;

   procedure RMS_Norm_In_Place (Value : in out Real_Array; Weight : Real_Array; Epsilon : Real;
      Finite : access Boolean := null) is
      Valid : Boolean := True;
   begin
      if Finite /= null then
         Finite.all := True;
      end if;
      if Value'Length = 0 or else Value'Length /= Weight'Length then
         Value := [others => 0.0];
         return;
      end if;
      declare
         Scale : constant Real := RMS_Scale (Value, Epsilon);
      begin
         if Finite = null then
            for Index in 0 .. Element_Count (Value'Length) - 1 loop
               Value (Value'First + Index) := Value (Value'First + Index) * Scale * Weight (Weight'First + Index);
            end loop;
         else
            for Index in 0 .. Element_Count (Value'Length) - 1 loop
               declare
                  Result : constant Real := Value (Value'First + Index) * Scale * Weight (Weight'First + Index);
               begin
                  Value (Value'First + Index) := Result;
                  Valid := N.Is_Finite (Result) and then Valid;
               end;
            end loop;
            Finite.all := Valid;
         end if;
      end;
   end RMS_Norm_In_Place;

   procedure RMS_Norm
     (Source  : Real_Array;
      Weight  : Real_Array;
      Epsilon : Real;
      Target  : out Real_Array;
      Arithmetic : RMS_Arithmetic := Extended_Stages)
   is
      --  The three lengths are proved equal below before either loop reads
      --  them, and every index is the first plus a count under that length.
      --  Checked, each element paid three index checks and an overflow
      --  check in the second loop, and a norm of 2048 took 4 us warm.
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Overflow_Check);

      Sum   : Wide_Real := 0.0;
      Gain  : Wide_Real;
   begin
      --  Zeroed only where the shapes do not agree, which is the one path
      --  that leaves without writing every element. It used to be zeroed
      --  first and then written over, which is a whole pass across the
      --  activation for nothing -- a generated token normalizes twice a
      --  layer and paid for it forty-four times.
      if Source'Length /= Weight'Length
        or else Source'Length /= Target'Length
        or else Source'Length = 0
      then
         Target := [others => 0.0];
         return;
      end if;

      if Arithmetic = Binary32_Stages then
         for Value of Source loop
            Sum := Sum + Wide_Real (Value * Value);
         end loop;
         declare
            Mean : constant Real := Real (Sum / Wide_Real (Source'Length));
            Scale : constant Real := 1.0 / Real (N.Sqrt (Wide_Real (Mean + Epsilon)));
         begin
            for Index in 0 .. Element_Count (Source'Length) - 1 loop
               Target (Target'First + Index) := Source (Source'First + Index) * Scale
                 * Weight (Weight'First + Index);
            end loop;
         end;
         return;
      end if;

      declare
         type Lanes is array (0 .. 7) of Wide_Real;
         Part  : Lanes := [others => 0.0];
         Whole : constant Element_Count :=
           Element_Count (Source'Length) / 8 * 8;
      begin
         for Base in 0 .. Whole / 8 - 1 loop
            for Lane in 0 .. 7 loop
               declare
                  Value : constant Wide_Real :=
                    Wide_Real (Source (Source'First + Base * 8
                                       + Element_Count (Lane)));
               begin
                  Part (Lane) := Part (Lane) + Value * Value;
               end;
            end loop;
         end loop;

         Sum := ((Part (0) + Part (1)) + (Part (2) + Part (3)))
           + ((Part (4) + Part (5)) + (Part (6) + Part (7)));

         for Index in Whole .. Element_Count (Source'Length) - 1 loop
            declare
               Value : constant Wide_Real :=
                 Wide_Real (Source (Source'First + Index));
            begin
               Sum := Sum + Value * Value;
            end;
         end loop;
      end;

      Gain := N.Sqrt (Sum / Wide_Real (Source'Length) + Wide_Real (Epsilon));

      --  A zero or non-finite scale means the input was degenerate. Falling
      --  back to a unit gain keeps the layer's output finite so that the
      --  caller's own finiteness check reports the condition rather than the
      --  arithmetic trapping here.
      if Gain = 0.0 or else not N.Is_Finite (Gain) then
         Gain := 1.0;
      else
         Gain := 1.0 / Gain;
      end if;

      --  The gain as the file stores it, for every architecture. This once
      --  took a flag to read it as one plus the weight, for Gemma, whose
      --  trained gains sit around zero -- and a Gemma GGUF already holds
      --  the one added, so the flag doubled it and every Gemma answered in
      --  nonsense for a month. Nothing in a GGUF asks for a lift.
      for Index in 0 .. Element_Count (Source'Length) - 1 loop
         Target (Target'First + Index) :=
           Real (Wide_Real (Source (Source'First + Index)) * Gain)
           * Weight (Weight'First + Index);
      end loop;
   end RMS_Norm;

   procedure RMS_Norm (Source : Real_Array; Epsilon : Real; Target : out Real_Array) is
      Sum : Wide_Real := 0.0;
   begin
      if Source'Length = 0 or else Source'Length /= Target'Length then
         Target := [others => 0.0];
         return;
      end if;
      for Value of Source loop
         Sum := Sum + Wide_Real (Value * Value);
      end loop;
      declare
         pragma Suppress (Index_Check);
         pragma Suppress (Range_Check);
         pragma Suppress (Overflow_Check);
         Mean : constant Real := Real (Sum / Wide_Real (Source'Length));
         Scale : constant Real := 1.0 / Real (N.Sqrt (Wide_Real (Mean + Epsilon)));
      begin
         for Index in 0 .. Element_Count (Source'Length) - 1 loop
            Target (Target'First + Index) := Source (Source'First + Index) * Scale;
         end loop;
      end;
   end RMS_Norm;

   -----------------
   -- Layer_Norm --
   -----------------

   procedure Layer_Norm
     (Source  : Real_Array;
      Weight  : Real_Array;
      Bias    : Real_Array;
      Epsilon : Real;
      Target  : out Real_Array)
   is
      --  The four lengths are proved equal below before either loop
      --  reads them, as RMS_Norm's are.
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Overflow_Check);

      Count : constant Element_Count := Element_Count (Source'Length);
      Mean  : Wide_Real := 0.0;
      Spread : Wide_Real := 0.0;
   begin
      Target := [others => 0.0];

      if Weight'Length /= Source'Length
        or else Bias'Length /= Source'Length
        or else Target'Length /= Source'Length
        or else Count = 0
      then
         return;
      end if;

      for Value of Source loop
         Mean := Mean + Wide_Real (Value);
      end loop;
      Mean := Mean / Wide_Real (Count);

      for Value of Source loop
         declare
            Off : constant Wide_Real := Wide_Real (Value) - Mean;
         begin
            Spread := Spread + Off * Off;
         end;
      end loop;
      Spread := Spread / Wide_Real (Count) + Wide_Real (Epsilon);

      --  A vector with no spread at all has nothing to divide by. The same
      --  answer the root-mean-square form gives in that case: leave the
      --  scale at one rather than divide by zero, and let the caller's
      --  finiteness check speak if the input was already wrong.
      declare
         Scale : constant Wide_Real :=
           (if Spread > 0.0 and then N.Is_Finite (Spread)
            then 1.0 / N.Sqrt (Spread) else 1.0);
      begin
         for Index in 0 .. Count - 1 loop
            Target (Target'First + Index) :=
              Real ((Wide_Real (Source (Source'First + Index)) - Mean)
                    * Scale
                    * Wide_Real (Weight (Weight'First + Index)))
              + Bias (Bias'First + Index);
         end loop;
      end;
   end Layer_Norm;

   --------------------
   -- Exponentiate --
   --------------------

   --  Two raised to a fraction in [-0.5, 0.5], to about the last bit
   --  binary32 keeps, with the whole part built as an exponent field.
   --
   --  Shared by Exponentiate and SiLU rather than written twice, and inline
   --  so that the loops around it stay one basic block and keep vectorizing:
   --  a call in either would put them back on one lane, which is the whole
   --  point of not calling the library's.
   --
   --  Clamped at both ends. Past eighty-seven either way the result is
   --  outside what binary32 holds, and the exponent this builds would wrap
   --  rather than saturate -- which for the softmax means a score far
   --  behind the leader coming back ahead of it, and for SiLU a large
   --  negative input coming back large instead of at zero.
   function Raised (X : N.Real) return N.Real with Inline;

   function Raised (X : N.Real) return N.Real is
      use type Interfaces.Unsigned_32;

      --  Neither check can fire and both stop the loops around this
      --  vectorizing: the clamp bounds what the exponent is built from,
      --  and an overflow check is a branch and a call.
      pragma Suppress (Overflow_Check);
      pragma Suppress (Range_Check);

      function To_Real is
        new Ada.Unchecked_Conversion (Interfaces.Unsigned_32, N.Real);

      Log2_E : constant N.Real := 1.44269504088896;
      Edge   : constant N.Real := 87.0;
      Magic  : constant N.Real := 12_582_912.0;

      C1 : constant N.Real := 0.693147180559945;
      C2 : constant N.Real := 0.240226506959101;
      C3 : constant N.Real := 0.055504108664822;
      C4 : constant N.Real := 0.009618129107629;
      C5 : constant N.Real := 0.001333355814643;

      Held  : constant N.Real :=
        N.Real'Min (N.Real'Max (X, -Edge), Edge) * Log2_E;
      Whole : constant N.Real := (Held + Magic) - Magic;
      F     : constant N.Real := Held - Whole;

      P : constant N.Real :=
        1.0 + F * (C1 + F * (C2 + F * (C3 + F * (C4 + F * C5))));

      Bits : constant Interfaces.Unsigned_32 :=
        Interfaces.Shift_Left
          (Interfaces.Unsigned_32 (Integer (Whole) + 127), 23);
   begin
      return P * To_Real (Bits);
   end Raised;

   --  The largest value of a run and whether every one of them is finite,
   --  in one pass over eight lanes.
   --
   --  What this replaces was a scalar loop and stayed one: the finiteness
   --  test is an integer test of the exponent field, and a compiler that
   --  sees a float array turned into bits one element at a time will not
   --  make eight lanes of it. Written out, both questions are lane work --
   --  a maximum, and an ordered compare of the magnitude against infinity
   --  whose mask is accumulated. A value that is not finite fails that
   --  compare whether it is infinite or a NaN, which is the whole of the
   --  test the caller wanted.
   procedure Largest_Finite
     (Target  : Real_Array;
      Largest : out Real;
      Finite  : out Boolean)
   is
      Count : constant Element_Count := Element_Count (Target'Length);
      Whole : constant Element_Count := (Count / 8) * 8;
      Index : Element_Count := 0;
   begin
      Largest := Target (Target'First);
      Finite  := True;

      if Wide_Lanes and then Whole > 0 then
         declare
            LF : constant Character := ASCII.LF;

            At_Value : System.Address := Target (Target'First)'Address;
            Blocks   : Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Whole / 8);
            Top      : N.Real;
            Flags    : Interfaces.Unsigned_32;
         begin
            System.Machine_Code.Asm
              ("movl $0x7fffffff, %%eax"                  & LF
               & "vmovd %%eax, %%xmm3"                    & LF
               & "vbroadcastss %%xmm3, %%ymm3"            & LF
               & "movl $0x7f800000, %%eax"                & LF
               & "vmovd %%eax, %%xmm4"                    & LF
               & "vbroadcastss %%xmm4, %%ymm4"            & LF
               & "vpcmpeqd %%ymm5, %%ymm5, %%ymm5"        & LF
               & "vbroadcastss (%2), %%ymm0"              & LF
               & "1:"                                     & LF
               & "vmovups (%2), %%ymm1"                   & LF
               & "vmaxps %%ymm1, %%ymm0, %%ymm0"          & LF
               & "vandps %%ymm3, %%ymm1, %%ymm2"          & LF
               & "vcmpltps %%ymm4, %%ymm2, %%ymm2"        & LF
               & "vandps %%ymm2, %%ymm5, %%ymm5"          & LF
               & "addq $32, %2"                           & LF
               & "decq %3"                                & LF
               & "jnz 1b"                                 & LF

               --  Eight lanes down to one, by halves.
               & "vextractf128 $1, %%ymm0, %%xmm1"        & LF
               & "vmaxps %%xmm1, %%xmm0, %%xmm0"          & LF
               & "vmovhlps %%xmm0, %%xmm0, %%xmm1"        & LF
               & "vmaxps %%xmm1, %%xmm0, %%xmm0"          & LF
               & "vshufps $1, %%xmm0, %%xmm0, %%xmm1"     & LF
               & "vmaxps %%xmm1, %%xmm0, %%xmm0"          & LF
               & "vmovss %%xmm0, %0"                      & LF

               --  One bit a lane, and all eight set is all eight finite.
               & "vmovmskps %%ymm5, %%eax"                & LF
               & "movl %%eax, %1"                         & LF
               & "vzeroupper",
               Outputs =>
                 [N.Real'Asm_Output ("=m", Top),
                  Interfaces.Unsigned_32'Asm_Output ("=m", Flags),
                  System.Address'Asm_Output ("+r", At_Value),
                  Interfaces.Unsigned_64'Asm_Output ("+r", Blocks)],
               Clobber  =>
                 "rax, ymm0, ymm1, ymm2, ymm3, ymm4, ymm5, cc, memory",
               Volatile => True);

            Largest := Top;
            Finite  := Interfaces."=" (Flags, 255);
            Index   := Whole;
         end;
      end if;

      while Index < Count loop
         declare
            Value : constant Real := Target (Target'First + Index);
         begin
            if not N.Is_Finite (Value) then
               Finite := False;
            elsif Value > Largest then
               Largest := Value;
            end if;
         end;

         Index := Index + 1;
      end loop;
   end Largest_Finite;

   procedure Exponentiate (Target : in out Real_Array; Less : Real) is
      --  Neither check can fire here and both stop the loop vectorizing:
      --  the exponent is built from a value Raised bounds, and the index
      --  walks the array it was given.
      pragma Suppress (Overflow_Check);
      pragma Suppress (Range_Check);

      Count : constant Element_Count := Element_Count (Target'Length);
      Whole : constant Element_Count := (Count / 8) * 8;
      Index : Element_Count := 0;
   begin
      --  Raised written out over eight lanes. This unit is compiled for
      --  baseline x86-64, so what the compiler makes of the loop below is
      --  four lanes and separate multiplies and adds; written out it is
      --  eight and the polynomial is five fused multiply-adds. Everything
      --  in it is arithmetic on lanes already -- the clamp is a minimum and
      --  a maximum, the round is the magic constant added and taken away,
      --  and the power of two is a convert, an add and a shift -- so there
      --  is nothing here that had to stay narrow and nothing that a branch
      --  makes awkward.
      --
      --  The polynomial rounds once a term where the compiled form rounds
      --  twice, which is the more accurate of the two and still a different
      --  answer: the sweep is what decides about that, as it did for the
      --  head dot product.
      if Wide_Lanes and then Whole > 0 then
         declare
            LF : constant Character := ASCII.LF;

            type Constants is array (0 .. 10) of N.Real
              with Alignment => 32;

            Held : constant Constants :=
              [0  => Less,
               1  => 87.0,
               2  => -87.0,
               3  => 1.44269504088896,
               4  => 12_582_912.0,
               5  => 0.693147180559945,
               6  => 0.240226506959101,
               7  => 0.055504108664822,
               8  => 0.009618129107629,
               9  => 0.001333355814643,
               10 => 1.0];

            At_It   : System.Address := Target (Target'First)'Address;
            At_Held : constant System.Address := Held (0)'Address;
            Blocks  : Interfaces.Unsigned_64 :=
              Interfaces.Unsigned_64 (Whole / 8);
         begin
            System.Machine_Code.Asm
              ("vbroadcastss 0(%2), %%ymm10"             & LF
               & "vbroadcastss 4(%2), %%ymm11"           & LF
               & "vbroadcastss 8(%2), %%ymm12"           & LF
               & "vbroadcastss 12(%2), %%ymm13"          & LF
               & "vbroadcastss 16(%2), %%ymm14"          & LF
               & "vbroadcastss 20(%2), %%ymm2"           & LF
               & "vbroadcastss 24(%2), %%ymm3"           & LF
               & "vbroadcastss 28(%2), %%ymm4"           & LF
               & "vbroadcastss 32(%2), %%ymm5"           & LF
               & "vbroadcastss 36(%2), %%ymm6"           & LF
               & "vbroadcastss 40(%2), %%ymm9"           & LF
               & "movl $127, %%eax"                      & LF
               & "vmovd %%eax, %%xmm7"                   & LF
               & "vpbroadcastd %%xmm7, %%ymm7"           & LF

               & "1:"                                    & LF
               & "vmovups (%0), %%ymm0"                  & LF
               & "vsubps %%ymm10, %%ymm0, %%ymm0"        & LF
               & "vminps %%ymm11, %%ymm0, %%ymm0"        & LF
               & "vmaxps %%ymm12, %%ymm0, %%ymm0"        & LF
               & "vmulps %%ymm13, %%ymm0, %%ymm0"        & LF

               --  The magic constant added and taken away, which is a
               --  round to nearest without a rounding instruction.
               & "vaddps %%ymm14, %%ymm0, %%ymm1"        & LF
               & "vsubps %%ymm14, %%ymm1, %%ymm1"        & LF
               & "vsubps %%ymm1, %%ymm0, %%ymm0"         & LF

               --  Horner, innermost first, and *not* fused. A fused
               --  multiply-add rounds once a term where this rounds twice,
               --  which is the more accurate of the two and a different
               --  answer -- and the difference showed up somewhere no
               --  tolerance would have caught it. A drafted run is
               --  published here as producing exactly the text the model
               --  produces alone, and it does so by two evaluations of the
               --  same positions agreeing to the last bit: one a batch and
               --  one a token at a time. Rounding the exponential
               --  differently moved a near-tie across, and the drafted run
               --  stopped matching. The conformance sweep passed it, the
               --  suite passed it, and the sitting's digest is what caught
               --  it. So the lanes are the change and the arithmetic is
               --  the arithmetic that was there.
               & "vmulps %%ymm0, %%ymm6, %%ymm8"         & LF
               & "vaddps %%ymm5, %%ymm8, %%ymm8"         & LF
               & "vmulps %%ymm0, %%ymm8, %%ymm8"         & LF
               & "vaddps %%ymm4, %%ymm8, %%ymm8"         & LF
               & "vmulps %%ymm0, %%ymm8, %%ymm8"         & LF
               & "vaddps %%ymm3, %%ymm8, %%ymm8"         & LF
               & "vmulps %%ymm0, %%ymm8, %%ymm8"         & LF
               & "vaddps %%ymm2, %%ymm8, %%ymm8"         & LF
               & "vmulps %%ymm0, %%ymm8, %%ymm8"         & LF
               & "vaddps %%ymm9, %%ymm8, %%ymm8"         & LF

               --  And the power of two, built in the exponent field.
               & "vcvttps2dq %%ymm1, %%ymm1"             & LF
               & "vpaddd %%ymm7, %%ymm1, %%ymm1"         & LF
               & "vpslld $23, %%ymm1, %%ymm1"            & LF
               & "vmulps %%ymm1, %%ymm8, %%ymm8"         & LF
               & "vmovups %%ymm8, (%0)"                  & LF

               & "addq $32, %0"                          & LF
               & "decq %1"                               & LF
               & "jnz 1b"                                & LF
               & "vzeroupper",
               Outputs =>
                 [System.Address'Asm_Output ("+r", At_It),
                  Interfaces.Unsigned_64'Asm_Output ("+r", Blocks)],
               Inputs   => [System.Address'Asm_Input ("r", At_Held)],
               Clobber  =>
                 "rax, ymm0, ymm1, ymm2, ymm3, ymm4, ymm5, ymm6, ymm7, "
                 & "ymm8, ymm9, ymm10, ymm11, ymm12, ymm13, ymm14, "
                 & "cc, memory",
               Volatile => True);

            Index := Whole;
         end;
      end if;

      while Index < Count loop
         Target (Target'First + Index) :=
           Raised (Target (Target'First + Index) - Less);
         Index := Index + 1;
      end loop;
   end Exponentiate;

   -------------
   -- Softmax --
   -------------

   --  Both softmaxes, with and without a sink, are this one procedure: the
   --  sink changes two lines of it and duplicating the rest to save a
   --  parameter would be two reductions to keep in step.
   procedure Weigh
     (Target  : in out Real_Array;
      Sink    : Real;
      Sinking : Boolean;
      Ok      : out Boolean);

   procedure Softmax (Target : in out Real_Array; Ok : out Boolean) is
   begin
      Weigh (Target, 0.0, False, Ok);
   end Softmax;

   procedure Softmax
     (Target : in out Real_Array; Sink : Real; Ok : out Boolean) is
   begin
      Weigh (Target, Sink, True, Ok);
   end Softmax;

   procedure Weigh
     (Target  : in out Real_Array;
      Sink    : Real;
      Sinking : Boolean;
      Ok      : out Boolean)
   is
      Largest : Real;
      Sum     : Wide_Real := 0.0;
   begin
      Ok := False;

      if Target'Length = 0 then
         return;
      end if;

      declare
         Finite : Boolean;
      begin
         Largest_Finite (Target, Largest, Finite);

         if not Finite then
            return;
         end if;

         --  The sink joins the maximum before anything is exponentiated,
         --  which is what keeps the whole of it in range when the sink is
         --  the largest of them.
         if Sinking then
            if not N.Is_Finite (Sink) then
               return;
            end if;
            Largest := Real'Max (Largest, Sink);
         end if;
      end;

      --  The exponentials as a map, then the total as a pass of its own.
      --  Written apart because they are different shapes: the first
      --  vectorizes and the second is a reduction, and leaving them
      --  together left the whole of it on one lane.
      Exponentiate (Target, Largest);

      --  Four running totals rather than one. Binary64 addition is not
      --  associative and the compiler will not split a reduction chain
      --  itself, so every add waited on the one before it -- four cycles
      --  each down the whole run of scores. Four independent chains cost
      --  the same instructions and wait for none of them, and the four are
      --  put back together in a fixed order so the answer is a function of
      --  the input and not of the length.
      declare
         pragma Suppress (Index_Check);
         pragma Suppress (Range_Check);

         Parts : array (0 .. 3) of Wide_Real := [others => 0.0];
         Index : N.Element_Index := Target'First;
      begin
         while Index + 3 <= Target'Last loop
            Parts (0) := Parts (0) + Wide_Real (Target (Index));
            Parts (1) := Parts (1) + Wide_Real (Target (Index + 1));
            Parts (2) := Parts (2) + Wide_Real (Target (Index + 2));
            Parts (3) := Parts (3) + Wide_Real (Target (Index + 3));
            Index := Index + 4;
         end loop;

         while Index <= Target'Last loop
            Parts (0) := Parts (0) + Wide_Real (Target (Index));
            Index := Index + 1;
         end loop;

         Sum := (Parts (0) + Parts (1)) + (Parts (2) + Parts (3));
      end;

      --  And the sink's own share of the denominator, which nothing will
      --  claim: this is the whole of what a sink does.
      if Sinking then
         Sum := Sum + Wide_Real (Raised (Sink - Largest));
      end if;

      if Sum <= 0.0 or else not N.Is_Finite (Sum) then
         return;
      end if;

      --  One reciprocal, taken in the wide format and rounded once, then a
      --  narrow multiply for every score. What this replaces converted each
      --  score up, divided in binary64 and converted back down -- four
      --  values a turn on a machine this file is compiled baseline for, and
      --  a divide is not a multiply. The scores move by a rounding of the
      --  reciprocal and the sweep is what says that is close enough.
      declare
         Over : constant Real := Real (1.0 / Sum);
      begin
         for Index in Target'Range loop
            Target (Index) := Target (Index) * Over;
         end loop;
      end;

      Ok := True;
   end Weigh;

   ----------
   -- SiLU --
   ----------

   --  Both of these spend nearly all their time in Exp, and replacing it with
   --  arithmetic was tried and measured slower. A branchless series in
   --  binary64 -- the usual one, a power of two from the exponent field times
   --  a polynomial in what is left -- cost softmax about ten per cent and the
   --  activation about ten, and the same in binary32, which halves the work
   --  and doubles the lanes, still lost.
   --
   --  The reason is that the call is not what it looks like. The mathematics
   --  library resolves Exp at load time to an implementation chosen for the
   --  processor it finds, so on this machine it runs an AVX2 one, while this
   --  crate is compiled for baseline x86-64 and cannot emit those
   --  instructions -- and compiling it for the host measured slower
   --  everywhere else, which is in the README. A call into hand-written wide
   --  code beats inline narrow code, even counting the call.
   --
   --  So the cost stands, and it is the largest one left in these kernels:
   --  five nanoseconds an element against half a nanosecond for a quantized
   --  row product. Anyone attacking it again needs either wider instructions
   --  than the build allows or an approximation loose enough to change what
   --  models say, and the second is a decision rather than an optimization.
   procedure Clamped_Gate
     (Gate  : in out Real_Array;
      Up    : Real_Array;
      Alpha : Real;
      Limit : Real)
   is
      pragma Suppress (Overflow_Check);
      pragma Suppress (Range_Check);

      Count : constant Element_Count :=
        Element_Count'Min (Gate'Length, Up'Length);
   begin
      for Index in 0 .. Count - 1 loop
         declare
            X : constant Real :=
              Real'Min (Gate (Gate'First + Index), Limit);
            Y : constant Real :=
              Real'Max (-Limit, Real'Min (Up (Up'First + Index), Limit));
         begin
            Gate (Gate'First + Index) :=
              X / (1.0 + Raised (-Alpha * X)) * (Y + 1.0);
         end;
      end loop;
   end Clamped_Gate;

   procedure SiLU (Target : in out Real_Array) is
      --  As in Exponentiate, and for the same reason.
      pragma Suppress (Overflow_Check);
      pragma Suppress (Range_Check);
   begin
      --  In binary32 through the exponential above rather than in binary64
      --  through the library's.
      --
      --  This one is worth more than its share of a profile suggests. The
      --  gate's activation runs on the calling task while the workers wait,
      --  so what it costs is paid once on the clock rather than divided
      --  among eight: it is about two per cent of a prompt's samples and
      --  eleven per cent of a prompt's seconds.
      for Index in Target'Range loop
         declare
            Value : constant Real := Target (Index);
         begin
            Target (Index) := Value / (1.0 + Raised (-Value));
         end;
      end loop;
   end SiLU;

   -------------
   -- Sigmoid --
   -------------

   --  Sixteen tanhf results at once, bit for bit (the subunit's
   --  binary32 expm1 is fdlibm's, which glibc's tanhf uses). Finite
   --  inputs only: a NaN lane comes back as one.
   type Sixteen_Reals is array (Natural range 0 .. 15) of Real;
   procedure Reference_Tanh_Sixteen (Values : in out Sixteen_Reals);
   pragma Machine_Attribute
     (Reference_Tanh_Sixteen, "target", "avx512f,avx512bw,avx512vl,avx512dq,avx2,fma");
   pragma No_Inline (Reference_Tanh_Sixteen);
   procedure Reference_Tanh_Sixteen (Values : in out Sixteen_Reals) is separate;

   --  One of them, by the same arithmetic in the baseline instruction set.
   --  Not the host library's tanhf: only glibc's is fdlibm's, and a host
   --  without the wide lanes would answer otherwise than one with them.
   function Reference_Tanh_One (Value : Real) return Real;
   function Reference_Tanh_One (Value : Real) return Real is separate;

   procedure Reference_SiTU
     (Gate : in out Real_Array; Up : Real_Array; Gate_Cap, Up_Cap : Real) is separate;

   procedure Reference_Tanh (Values : in out Real_Array) is
      At_Index : Element_Count := Values'First;
   begin
      if Deep_Lanes then
         while Values'Last - At_Index >= 15 loop
            declare
               Block : Sixteen_Reals;
               Finite : Boolean := True;
            begin
               for I in Block'Range loop
                  Block (I) := Values (At_Index + Element_Count (I));
                  Finite := Finite and then Block (I) = Block (I)
                    and then abs Block (I) <= Real'Last;
               end loop;
               if Finite then
                  Reference_Tanh_Sixteen (Block);
                  for I in Block'Range loop
                     Values (At_Index + Element_Count (I)) := Block (I);
                  end loop;
               else
                  for I in Block'Range loop
                     Values (At_Index + Element_Count (I)) :=
                       Reference_Tanh_One (Values (At_Index + Element_Count (I)));
                  end loop;
               end if;
            end;
            At_Index := At_Index + 16;
         end loop;
      end if;
      for I in At_Index .. Values'Last loop
         Values (I) := Reference_Tanh_One (Values (I));
      end loop;
   end Reference_Tanh;

   procedure Sigmoid (Target : in out Real_Array) is
      pragma Suppress (Overflow_Check);
      pragma Suppress (Range_Check);
   begin
      for Index in Target'Range loop
         Target (Index) := 1.0 / (1.0 + Raised (-Target (Index)));
      end loop;
   end Sigmoid;

   ----------
   -- GELU --
   ----------

   procedure GELU (Target : in out Real_Array) is
      --  As in SiLU, and for the same reason.
      pragma Suppress (Overflow_Check);
      pragma Suppress (Range_Check);

      --  Square root of two over pi, and the cubic term's weight. Both are
      --  the constants of the approximation rather than anything derived,
      --  and are written out so that a reader can compare them with the
      --  paper rather than with a computation.
      Root : constant Real := 0.797_884_560_802_865_4;
      Bend : constant Real := 0.044_715;
   begin
      --  Half of x (1 + tanh u) is x / (1 + e^(-2u)), the same function
      --  written as SiLU's, so it goes through the same binary32
      --  exponential rather than the library's binary64 one: a gate on
      --  the calling task while the workers wait, 3,072 of them a layer
      --  on GPT-2, was an eighth of a generated token.
      for Index in Target'Range loop
         declare
            Value : constant Real := Target (Index);
            Inner : constant Real :=
              Root * (Value + Bend * Value * Value * Value);
         begin
            Target (Index) := Value / (1.0 + Raised (-2.0 * Inner));
         end;
      end loop;
   end GELU;

   --------------
   -- Soft_Cap --
   --------------

   procedure Soft_Cap (Target : in out Real_Array; Cap : Real) is
      --  As in SiLU, and for the same reason.
      pragma Suppress (Overflow_Check);
      pragma Suppress (Range_Check);

      Over : constant Real := 1.0 / Cap;
   begin
      --  tanh u is 2 / (1 + e^(-2u)) - 1: one exponential, clamped
      --  where Raised clamps it, so a value far past the bound comes
      --  back at the bound and not as an overflow.
      for Index in Target'Range loop
         declare
            U : constant Real := Target (Index) * Over;
         begin
            Target (Index) := Cap * (2.0 / (1.0 + Raised (-2.0 * U)) - 1.0);
         end;
      end loop;
   end Soft_Cap;

   ----------------
   -- Exact_GELU --
   ----------------

   procedure Exact_GELU (Target : in out Real_Array) is
      --  Abramowitz and Stegun 7.1.26: erf x = 1 - (a1 t + ... + a5 t^5)
      --  exp (-x^2), t = 1 / (1 + p x), for x >= 0, and odd about zero.
      P  : constant Wide_Real := 0.327_591_1;
      A1 : constant Wide_Real := 0.254_829_592;
      A2 : constant Wide_Real := -0.284_496_736;
      A3 : constant Wide_Real := 1.421_413_741;
      A4 : constant Wide_Real := -1.453_152_027;
      A5 : constant Wide_Real := 1.061_405_429;
      Root_Half : constant Wide_Real := 0.707_106_781_186_547_5;

      function Erf (X : Wide_Real) return Wide_Real is
         Z : constant Wide_Real := abs X;
         T : constant Wide_Real := 1.0 / (1.0 + P * Z);
         Y : constant Wide_Real :=
           1.0 - (((((A5 * T + A4) * T) + A3) * T + A2) * T + A1) * T
                 * N.Exp (-Z * Z);
      begin
         return (if X < 0.0 then -Y else Y);
      end Erf;
   begin
      for Index in Target'Range loop
         declare
            Value : constant Wide_Real := Wide_Real (Target (Index));
         begin
            Target (Index) :=
              Real (0.5 * Value * (1.0 + Erf (Value * Root_Half)));
         end;
      end loop;
   end Exact_GELU;

   ----------------
   -- Quick_GELU --
   ----------------

   procedure Quick_GELU (Target : in out Real_Array) is
   begin
      for Index in Target'Range loop
         declare
            Value : constant Wide_Real := Wide_Real (Target (Index));
         begin
            --  The exponent held where binary64 holds it: past eighty
            --  the logistic is nought or one to the last bit anyway.
            Target (Index) :=
              Real (Value
                    / (1.0 + N.Exp (Wide_Real'Max
                                      (-80.0,
                                       Wide_Real'Min (80.0, -1.702 * Value)))));
         end;
      end loop;
   end Quick_GELU;

   -------------------
   -- Apply_Rotary --
   -------------------

   ------------------
   -- Rotary_Table --
   ------------------

   function Part_Of
     (Pair : Element_Count; Sections : Rotary_Sections; Place : Rotary_Place)
      return Natural
   is
      Dealt : constant Natural :=
        Sections.T + Sections.H + Sections.W + Sections.E;
   begin
      if Dealt = 0 then
         return Place.T;
      end if;

      declare
         Sector : constant Natural := Natural (Pair) mod Dealt;
      begin
         if Sections.Interleaved then
            if Sector mod 3 = 1 and then Sector < 3 * Sections.H then
               return Place.H;
            elsif Sector mod 3 = 2 and then Sector < 3 * Sections.W then
               return Place.W;
            else
               return Place.T;
            end if;
         elsif Sector < Sections.T then
            return Place.T;
         elsif Sector < Sections.T + Sections.H then
            return Place.H;
         elsif Sector < Sections.T + Sections.H + Sections.W then
            return Place.W;
         else
            return Place.T;
         end if;
      end;
   end Part_Of;

   procedure Rotary_Table
     (Rotary     : Element_Count;
      Position   : Natural;
      Base       : Wide_Real;
      Scaling    : Rotary_Scaling := No_Scaling;
      Factors    : Real_Array := No_Factors;
      Backwards  : Boolean := False;
      First_Pair : Element_Count := 0;
      Cosines    : out Wide_Real_Array;
      Sines      : out Wide_Real_Array;
      Sections   : Rotary_Sections := No_Sections;
      Place      : Rotary_Place := (others => 0))
   is
      Divided : constant Boolean := Factors'Length = Rotary / 2;

      --  Whether a pair's position is one of Place's parts rather than
      --  Position: only where sections deal the pairs.
      Dealt : constant Boolean :=
        Sections.T + Sections.H + Sections.W + Sections.E > 0;

      function Edge (Turns : Wide_Real) return Wide_Real is
        (Wide_Real (Rotary)
         * N.Log (Wide_Real (Scaling.Original)
                  / (Turns * 2.0 * Pi))
         / (2.0 * N.Log (Base)));

      Ramped : constant Boolean :=
        Scaling.Kind = Yarn
        and then Scaling.Original > 0
        and then Scaling.Frequency > 0.0
        and then Base > 1.0;

      Low  : Wide_Real := 0.0;
      High : Wide_Real := 0.0;

      Magnitude : Wide_Real := 1.0;

      Pairs : constant Element_Count := Rotary / 2;
   begin
      Cosines := [others => 1.0];
      Sines := [others => 0.0];

      if Rotary = 0 or else Rotary mod 2 /= 0 or else Base <= 0.0
        or else Cosines'Length /= Sines'Length
        or else First_Pair + Element_Count (Cosines'Length) > Pairs
      then
         return;
      end if;

      if Ramped then
         Low := Wide_Real'Max (0.0, Wide_Real'Floor (Edge (Scaling.Beta_Fast)));
         High := Wide_Real'Min
           (Wide_Real (Rotary / 2 - 1),
            Wide_Real'Ceiling (Edge (Scaling.Beta_Slow)));
         Magnitude :=
           Scaling.Attenuation
           * (1.0 + 0.1 * N.Log (1.0 / Scaling.Frequency));
      else
         --  The file's own multiplier, whatever the stretch: LongRoPE
         --  states one -- the root of one plus the log of the stretch over
         --  the log of the trained context, 1.19 for Phi-3.5 -- and turns
         --  by its tables with no ramp at all, which left it at one here.
         Magnitude := Scaling.Attenuation;
      end if;

      for Index in 0 .. Element_Count (Cosines'Length) - 1 loop
         declare
            Pair : constant Element_Count := First_Pair + Index;

            Exponent : constant Wide_Real :=
              -2.0 * Wide_Real (Pair) / Wide_Real (Rotary);

            Where : constant Natural :=
              (if Dealt then Part_Of (Pair, Sections, Place) else Position);

            Extended : constant Wide_Real :=
              (if Divided
               then Wide_Real (Where) * N.Power (Base, Exponent)
                    / Wide_Real (Factors (Factors'First + Pair))
               else Wide_Real (Where) * N.Power (Base, Exponent));
            Between  : constant Wide_Real := Scaling.Frequency * Extended;

            Mix : constant Wide_Real :=
              (if not Ramped
               then 0.0
               else Wide_Real'Max
                      (0.0,
                       Wide_Real'Min
                         (1.0,
                          1.0
                          - (Wide_Real (Pair) - Low)
                            / Wide_Real'Max (0.001, High - Low))));

            Theta : constant Wide_Real :=
              Between * (1.0 - Mix) + Extended * Mix;
         begin
            Cosines (Cosines'First + Index) :=
              (if Backwards then N.Cos (Theta) else N.Cos (Theta) * Magnitude);
            Sines (Sines'First + Index) :=
              (if Backwards then -N.Sin (Theta)
               else N.Sin (Theta) * Magnitude);
         end;
      end loop;
   end Rotary_Table;

   procedure Apply_Rotary_Pair
     (Vector          : in out Real_Array;
      Heads           : Element_Count;
      Second          : in out Real_Array;
      Second_Heads    : Element_Count;
      Head_Size       : Element_Count;
      Rotary          : Element_Count;
      Position        : Natural;
      Base            : Wide_Real;
      Scaling         : Rotary_Scaling := No_Scaling;
      Factors         : Real_Array := No_Factors;
      Pairing         : Rotary_Pairing := Interleaved;
      Backwards       : Boolean := False;
      Sections        : Rotary_Sections := No_Sections;
      Place           : Rotary_Place := (others => 0);
      Offset          : Element_Count := 0)
   is
      --  How many pairs there are, how many of them are tabulated at once,
      --  and where the run being tabulated begins. What goes into the table
      --  -- the stretch, its ramp, the divisors, the attenuation -- is
      --  Rotary_Table's, so that the one caller who wants the table without
      --  the loop gets the same numbers as this one rather than a second
      --  implementation of them.
      Pairs   : constant Element_Count := Rotary / 2;
      Run     : constant Element_Count := 128;
      At_Pair : Element_Count := 0;

   begin
      if Heads = 0 or else Head_Size = 0 or else Rotary = 0
        or else Rotary > Head_Size
        or else Rotary mod 2 /= 0
        or else Vector'Length /= Heads * Head_Size
        or else Base <= 0.0
      then
         return;
      end if;

      --  A second vector of no heads is the single-vector call, which is
      --  what Apply_Rotary below asks for. One of the wrong length is a
      --  caller's mistake and refuses the whole call rather than half of it.
      if Second_Heads /= 0
        and then Second'Length /= Second_Heads * Head_Size
      then
         return;
      end if;

      --  The angles first, then every head against them.
      --
      --  An angle depends on the pair and the position and on nothing else,
      --  so a head loop outside a pair loop computed the whole table once
      --  for each head: a power, a cosine and a sine per pair per head,
      --  where a power, a cosine and a sine per pair is all there is to
      --  know. On a model with thirty-two heads that is thirty-two times
      --  the transcendental calls the rotation needs, and they are the most
      --  expensive arithmetic in this package.
      --
      --  Bit for bit what it replaces. The same angle is computed by the
      --  same expression and kept in the same format -- rounding the table
      --  to Real would round twice where the rotation below rounds once,
      --  and move every rotated vector off the bits every other path
      --  produces. A pair touches two elements of one head and no other
      --  pair or head touches them, so the order the two loops run in is
      --  not part of the answer.
      --
      --  A run of pairs at a time because the table is on the stack and a
      --  head's width is a model's to choose.
      while At_Pair < Pairs loop
         declare
            Here    : constant Element_Count :=
              Element_Count'Min (Run, Pairs - At_Pair);
            Cosines : N.Wide_Real_Array (0 .. Here - 1);
            Sines   : N.Wide_Real_Array (0 .. Here - 1);
         begin
            Rotary_Table
              (Rotary, Position, Base, Scaling, Factors, Backwards,
               First_Pair => At_Pair, Cosines => Cosines, Sines => Sines,
               Sections => Sections, Place => Place);

            for Head in 0 .. Heads - 1 loop
               declare
                  Origin : constant Element_Count :=
                    Vector'First + Head * Head_Size + Offset;
               begin
                  for Index in 0 .. Here - 1 loop
                     declare
                        Pair   : constant Element_Count := At_Pair + Index;
                        Even   : constant Element_Count :=
                          (if Pairing = Interleaved
                           then Origin + 2 * Pair
                           else Origin + Pair);
                        Odd    : constant Element_Count :=
                          (if Pairing = Interleaved
                           then Even + 1
                           else Even + Pairs);
                        First  : constant Wide_Real :=
                          Wide_Real (Vector (Even));
                        Second : constant Wide_Real :=
                          Wide_Real (Vector (Odd));
                     begin
                        Vector (Even) :=
                          Real (First * Cosines (Index)
                                - Second * Sines (Index));
                        Vector (Odd) :=
                          Real (First * Sines (Index)
                                + Second * Cosines (Index));
                     end;
                  end loop;
               end;
            end loop;

            --  And the second vector against the same table, written out
            --  rather than shared with the loop above.
            --
            --  The two vectors a position rotates -- its queries and its
            --  keys -- turn by the same angles, and the table is the
            --  expensive part: a power, a cosine and a sine a pair, which
            --  is a third of what the rotation costs. Computing it once
            --  rather than twice is what this is for.
            --
            --  Factored into a procedure the two could share, the
            --  processor's prompt lost six per cent and inlining it did not
            --  give them back: the loop stopped being one the compiler
            --  could see the bounds of. So the loop is written twice and
            --  the table once, which is the way round that measures.
            for Head in 0 .. Second_Heads - 1 loop
               declare
                  Origin : constant Element_Count :=
                    Second'First + Head * Head_Size + Offset;
               begin
                  for Index in 0 .. Here - 1 loop
                     declare
                        Pair   : constant Element_Count := At_Pair + Index;
                        Even   : constant Element_Count :=
                          (if Pairing = Interleaved
                           then Origin + 2 * Pair
                           else Origin + Pair);
                        Odd    : constant Element_Count :=
                          (if Pairing = Interleaved
                           then Even + 1
                           else Even + Pairs);
                        Ahead  : constant Wide_Real :=
                          Wide_Real (Second (Even));
                        Behind : constant Wide_Real :=
                          Wide_Real (Second (Odd));
                     begin
                        Second (Even) :=
                          Real (Ahead * Cosines (Index)
                                - Behind * Sines (Index));
                        Second (Odd) :=
                          Real (Ahead * Sines (Index)
                                + Behind * Cosines (Index));
                     end;
                  end loop;
               end;
            end loop;

            At_Pair := At_Pair + Here;
         end;
      end loop;
   end Apply_Rotary_Pair;

   ------------------
   -- Apply_Rotary --
   ------------------

   procedure Apply_Rotary
     (Vector          : in out Real_Array;
      Heads           : Element_Count;
      Head_Size       : Element_Count;
      Rotary          : Element_Count;
      Position        : Natural;
      Base            : Wide_Real;
      Scaling         : Rotary_Scaling := No_Scaling;
      Factors         : Real_Array := No_Factors;
      Pairing         : Rotary_Pairing := Interleaved;
      Backwards       : Boolean := False;
      Sections        : Rotary_Sections := No_Sections;
      Place           : Rotary_Place := (others => 0);
      Offset          : Element_Count := 0)
   is
      Nothing : Real_Array (1 .. 0);
   begin
      Apply_Rotary_Pair
        (Vector, Heads, Nothing, 0, Head_Size, Rotary, Position, Base,
         Scaling, Factors, Pairing, Backwards, Sections, Place, Offset);
   end Apply_Rotary;

   -----------------
   -- All_Finite --
   -----------------

   procedure Apply_Rotary_Table
     (Vector    : in out Real_Array;
      Heads     : Element_Count;
      Head_Size : Element_Count;
      Rotary    : Element_Count;
      Cosines   : Wide_Real_Array;
      Sines     : Wide_Real_Array;
      Pairing   : Rotary_Pairing := Interleaved;
      Offset    : Element_Count := 0)
   is
      --  Every shape is proved below before the loops read anything.
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Overflow_Check);

      Pairs : constant Element_Count := Rotary / 2;
   begin
      --  The offset too: the rotated part of a head, from where it
      --  begins, within the head.
      if Heads = 0 or else Head_Size = 0 or else Rotary = 0
        or else Rotary > Head_Size
        or else Offset > Head_Size - Rotary
        or else Rotary mod 2 /= 0
        or else Vector'Length /= Heads * Head_Size
        or else Element_Count (Cosines'Length) /= Pairs
        or else Element_Count (Sines'Length) /= Pairs
      then
         return;
      end if;

      for Head in 0 .. Heads - 1 loop
         declare
            Origin : constant Element_Count :=
              Vector'First + Head * Head_Size + Offset;
         begin
            for Pair in 0 .. Pairs - 1 loop
               declare
                  Even   : constant Element_Count :=
                    (if Pairing = Interleaved
                     then Origin + 2 * Pair
                     else Origin + Pair);
                  Odd    : constant Element_Count :=
                    (if Pairing = Interleaved
                     then Even + 1
                     else Even + Pairs);
                  First  : constant Wide_Real := Wide_Real (Vector (Even));
                  Second : constant Wide_Real := Wide_Real (Vector (Odd));
                  Cosine : constant Wide_Real := Cosines (Cosines'First + Pair);
                  Sine   : constant Wide_Real := Sines (Sines'First + Pair);
               begin
                  Vector (Even) := Real (First * Cosine - Second * Sine);
                  Vector (Odd) := Real (First * Sine + Second * Cosine);
               end;
            end loop;
         end;
      end loop;
   end Apply_Rotary_Table;

   function All_Finite (Item : Real_Array) return Boolean is
      --  Classification accepts every IEEE encoding, including scalar tails.
      --  Keep validity checks from rejecting a value before its bits are read.
      pragma Suppress (Validity_Check);
      Whole : constant Element_Count := (if Wide_Lanes then Item'Length / 8 * 8 else 0);
      Bad : Interfaces.Unsigned_32 := 0;
      LF : constant Character := ASCII.LF;
      use type Interfaces.Unsigned_32;
   begin
      if Whole > 0 then
         --  Compare exponent bits, so even signalling NaNs are classified
         --  without floating-point arithmetic or a changed exception state.
         System.Machine_Code.Asm
           ("vpcmpeqd %%ymm0, %%ymm0, %%ymm0" & LF
            & "vpsrld $24, %%ymm0, %%ymm0" & LF
            & "vpslld $23, %%ymm0, %%ymm0" & LF
            & "xorq %%rcx, %%rcx" & LF
            & "1:" & LF
            & "vpand (%1, %%rcx, 4), %%ymm0, %%ymm1" & LF
            & "vpcmpeqd %%ymm0, %%ymm1, %%ymm1" & LF
            & "vpmovmskb %%ymm1, %%eax" & LF
            & "testl %%eax, %%eax" & LF
            & "jnz 2f" & LF
            & "addq $8, %%rcx" & LF
            & "cmpq %2, %%rcx" & LF
            & "jb 1b" & LF
            & "2:" & LF
            & "vzeroupper",
            Outputs => Interfaces.Unsigned_32'Asm_Output ("=&a", Bad),
            Inputs => [System.Address'Asm_Input ("r", Item (Item'First)'Address),
                       Interfaces.Unsigned_64'Asm_Input ("r", Interfaces.Unsigned_64 (Whole))],
            Clobber => "ymm0, ymm1, rcx, cc, memory", Volatile => True);
         if Bad /= 0 then
            return False;
         end if;
      end if;
      for Index in Whole .. Element_Count (Item'Length) - 1 loop
         if not N.Is_Finite (Item (Item'First + Index)) then
            return False;
         end if;
      end loop;
      return True;
   end All_Finite;

end Model_Runner.Kernels;
