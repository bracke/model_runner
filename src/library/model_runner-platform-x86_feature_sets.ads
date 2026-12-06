--  The architected inputs to the x86 multiversioning decision.
--
--  Kept separate from CPUID so the complete predicates can be tested with
--  synthetic feature sets.  A missing member is always a refusal: entering a
--  unit compiled for an ISA level is safe only when every inherited feature
--  of that level and the operating-system vector state are present.
package Model_Runner.Platform.X86_Feature_Sets is
   --  CPU feature bits and operating-system register-state support used by ISA admission gates.
   --  @field OS_XMM_YMM Whether the operating system enabled the XMM and YMM state required for AVX execution.
   --  @field OS_ZMM Whether the operating system enabled opmask and ZMM state required for AVX-512 execution.
   --  @field LAHF_SAHF CPU support for loading and storing status flags in 64-bit mode.
   --  @field SSE3 CPU support for the SSE3 instruction set.
   --  @field SSSE3 CPU support for supplemental SSE3 integer instructions.
   --  @field CMPXCHG16B CPU support for atomic 16-byte compare-and-exchange.
   --  @field SSE4_1 CPU support for the SSE4.1 instruction set.
   --  @field SSE4_2 CPU support for the SSE4.2 instruction set.
   --  @field POPCNT CPU support for population-count instructions.
   --  @field AVX CPU support for AVX vector instructions; OS state admission is checked separately.
   --  @field FMA CPU support for fused multiply-add instructions.
   --  @field MOVBE CPU support for byte-swapping memory load/store instructions.
   --  @field XSAVE CPU support for the extended register-state save/restore facility.
   --  @field F16C CPU support for half-precision conversion instructions.
   --  @field BMI1 CPU support for the first bit-manipulation instruction set.
   --  @field AVX2 CPU support for AVX2 integer vector instructions.
   --  @field BMI2 CPU support for the second bit-manipulation instruction set.
   --  @field LZCNT CPU support for leading-zero count instructions.
   --  @field AVX512F CPU support for AVX-512 foundation instructions.
   --  @field AVX512DQ CPU support for AVX-512 doubleword and quadword instructions.
   --  @field AVX512CD CPU support for AVX-512 conflict-detection instructions.
   --  @field AVX512BW CPU support for AVX-512 byte and word instructions.
   --  @field AVX512VL CPU support for shorter vector forms of AVX-512 instructions.
   --  @field AVX512VNNI CPU support for AVX-512 integer dot-product instructions.
   --  @field AVX512BF16 CPU support for AVX-512 brain-float16 conversion and dot products.
   type Feature_Set is record
      OS_XMM_YMM : Boolean := False;
      OS_ZMM     : Boolean := False;

      LAHF_SAHF  : Boolean := False;
      SSE3       : Boolean := False;
      SSSE3      : Boolean := False;
      CMPXCHG16B : Boolean := False;
      SSE4_1     : Boolean := False;
      SSE4_2     : Boolean := False;
      POPCNT     : Boolean := False;

      AVX        : Boolean := False;
      FMA        : Boolean := False;
      MOVBE      : Boolean := False;
      XSAVE      : Boolean := False;
      F16C       : Boolean := False;
      BMI1       : Boolean := False;
      AVX2       : Boolean := False;
      BMI2       : Boolean := False;
      LZCNT      : Boolean := False;

      AVX512F    : Boolean := False;
      AVX512DQ   : Boolean := False;
      AVX512CD   : Boolean := False;
      AVX512BW   : Boolean := False;
      AVX512VL   : Boolean := False;
      AVX512VNNI : Boolean := False;
      AVX512BF16 : Boolean := False;
   end record;

   --  Empty host instruction-set capability set.
   No_Features : constant Feature_Set := (others => False);

   --  Whether Item contains the complete x86-64-v3 feature set and the
   --  operating-system state required by AVX instructions.
   --
   --  @param Item Feature and operating-system state to evaluate.
   --  @return True only when every x86-64-v3 prerequisite is present.
   function Supports_V3 (Item : Feature_Set) return Boolean;

   --  Whether Item contains x86-64-v4, its inherited v3 set, and VNNI used
   --  by the byte-product kernel.  VNNI is an additional kernel requirement,
   --  not part of the architectural v4 level itself.
   --
   --  @param Item Feature and operating-system state to evaluate.
   --  @return True only when every x86-64-v4 and VNNI prerequisite is present.
   function Supports_V4_VNNI (Item : Feature_Set) return Boolean;

   --  Whether native BF16 conversion and pairwise dot products are safe.
   --  @param Item Architected CPU and operating-system feature set.
   --  @return True only with inherited v3, ZMM state and every used AVX-512 feature.
   function Supports_BF16 (Item : Feature_Set) return Boolean;

end Model_Runner.Platform.X86_Feature_Sets;
