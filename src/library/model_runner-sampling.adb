with Ada.Containers.Generic_Sort;
with Ada.Containers.Generic_Array_Sort;
with Ada.Unchecked_Conversion;
with Ada.Unchecked_Deallocation;
with System.Machine_Code;

package body Model_Runner.Sampling is

   use type Interfaces.Unsigned_32;
   use type Interfaces.Unsigned_64;
   use type Model_Runner.Numerics.Element_Count;
   use type Model_Runner.Numerics.Wide_Real;
   use type Model_Runner.Tokenizer.Token_Id;

   package E renames Model_Runner.Errors;
   package N renames Model_Runner.Numerics;

   use type Model_Runner.Shares.Team_Access;

   subtype Element_Count is N.Element_Count;

   procedure Free_Candidates is
     new Ada.Unchecked_Deallocation (Candidate_Array, Candidate_Array_Access);
   procedure Free_History is
     new Ada.Unchecked_Deallocation (History_Array, History_Array_Access);
   procedure Free_Mask is
     new Ada.Unchecked_Deallocation (Mask_Array, Mask_Array_Access);

   function To_Bits is
     new Ada.Unchecked_Conversion (Real, Interfaces.Unsigned_32);
   function To_Real is
     new Ada.Unchecked_Conversion (Interfaces.Unsigned_32, Real);

   --  Below every number: what a walk's best starts at, so that its first
   --  token is asked about whatever it holds. Minus infinity, which a
   --  checking build's validity checks take for invalid data at
   --  elaboration; it is the one value meant here.
   package Infinities is
      pragma Suppress (Validity_Check);
      Minus : constant Real := To_Real (16#FF80_0000#);
   end Infinities;

   Below_All : Real renames Infinities.Minus;

   --  Whether any logit of a stretch is not a number or is infinite.
   --
   --  The walks below pass most tokens over after one comparison, which a
   --  logit that is not a number would slip through: it compares false
   --  with everything. So the stretch is asked first, all at once, and one
   --  that holds such a logit takes the walk that asks every token and
   --  reports the first.
   function Has_Non_Finite
     (Logits : Real_Array; First, Last : Element_Count) return Boolean
   is
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Overflow_Check);

      --  The whole exponent plus its lowest bit is the sign bit, and any
      --  smaller exponent plus it is not: so the sign bits of the sums,
      --  gathered by an or, say whether some logit's exponent is whole.
      --  An and, an add and an or, which the baseline vector instructions
      --  have; a greatest of the fields had to be pieced together out of
      --  comparisons and was slower than the walk it guards.
      Exponent : constant Interfaces.Unsigned_32 := 16#7F80_0000#;
      Lowest   : constant Interfaces.Unsigned_32 := 16#0080_0000#;
      Gathered : Interfaces.Unsigned_32 := 0;
   begin
      for Index in First .. Last loop
         Gathered := Gathered
           or ((To_Bits (Logits (Logits'First + Index)) and Exponent)
               + Lowest);
      end loop;
      return (Gathered and 16#8000_0000#) /= 0;
   end Has_Non_Finite;

   --  Total order over candidates: higher logit first, and among equal logits
   --  the lower token identifier first. Being a total order rather than a
   --  partial one is what makes the sort, and therefore every filter built on
   --  it, reproducible.
   function Ranks_Before (Left, Right : Candidate) return Boolean
   is (Left.Logit > Right.Logit
       or else (Left.Logit = Right.Logit and then Left.Token < Right.Token));

   --  The largest top-k selected rather than sorted.
   --
   --  Selection keeps the chosen few in order as it goes, so it costs about
   --  one comparison per candidate plus a shift whenever one displaces
   --  another. Sorting costs a logarithm per candidate whatever k is. Where
   --  the two cross is a judgement, and this is where it is made; both
   --  produce the same k in the same order, because the order below is
   --  total, so nothing but the time depends on which runs.
   Selection_Limit : constant := 512;

   procedure Sort is
     new Ada.Containers.Generic_Array_Sort
       (Index_Type   => Element_Count,
        Element_Type => Candidate,
        Array_Type   => Candidate_Array,
        "<"          => Ranks_Before);

   ---------------------------------------------------------------------------
   --  Pseudorandom generator
   ---------------------------------------------------------------------------

   --  SplitMix64, used only to expand a single seed into the four words
   --  xoshiro256++ needs. Seeding a xoshiro state directly from a small
   --  integer would leave it with too few set bits for many outputs.
   procedure Expand (Seed : in out Interfaces.Unsigned_64;
                     Value : out Interfaces.Unsigned_64) is
   begin
      Seed := Seed + 16#9E37_79B9_7F4A_7C15#;
      Value := Seed;
      Value := (Value xor Interfaces.Shift_Right (Value, 30))
        * 16#BF58_476D_1CE4_E5B9#;
      Value := (Value xor Interfaces.Shift_Right (Value, 27))
        * 16#94D0_49BB_1331_11EB#;
      Value := Value xor Interfaces.Shift_Right (Value, 31);
   end Expand;

   --  Initialize the generator from a seed.
   procedure Seed_Generator
     (State : out Generator_State;
      Seed  : Interfaces.Unsigned_64)
   is
      Running : Interfaces.Unsigned_64 := Seed;
   begin
      for Index in State'Range loop
         Expand (Running, State (Index));
      end loop;

      --  An all-zero state is the one fixed point of xoshiro; it cannot be
      --  produced by SplitMix64 in practice, but the guard costs nothing.
      if State = Generator_State'[others => 0] then
         State (0) := 16#9E37_79B9_7F4A_7C15#;
      end if;
   end Seed_Generator;

   --  xoshiro256++ next output.
   procedure Next (State : in out Generator_State;
                   Value : out Interfaces.Unsigned_64)
   is
      function Rotate
        (Item : Interfaces.Unsigned_64; Count : Natural)
         return Interfaces.Unsigned_64
      is (Interfaces.Rotate_Left (Item, Count));

      Temporary : constant Interfaces.Unsigned_64 :=
        Interfaces.Shift_Left (State (1), 17);
   begin
      Value := Rotate (State (0) + State (3), 23) + State (0);

      State (2) := State (2) xor State (0);
      State (3) := State (3) xor State (1);
      State (1) := State (1) xor State (2);
      State (0) := State (0) xor State (3);
      State (2) := State (2) xor Temporary;
      State (3) := Rotate (State (3), 45);
   end Next;

   --  Draw a value in the half-open interval 0 .. 1.
   procedure Uniform (State : in out Generator_State;
                      Value : out N.Wide_Real)
   is
      Raw : Interfaces.Unsigned_64;
   begin
      Next (State, Raw);
      --  53 bits is the mantissa width of the accumulation format, so every
      --  representable value in the interval is reachable and none is favoured.
      Value := N.Wide_Real (Interfaces.Shift_Right (Raw, 11))
        / N.Wide_Real (2 ** 53);
   end Uniform;

   --------------
   -- Validate --
   --------------

   procedure Validate
     (Item   : Configuration;
      Status : out E.Error_Info)
   is
      procedure Reject (Field : String; Value : Real) is
      begin
         Status := E.Make (E.Sampling_Invalid_Configuration);
         E.Add_Text (Status, "field", Field, E.Param_Identifier);
         E.Add_Real (Status, "value", Long_Float (Value));
      end Reject;
   begin
      Status := E.Success;

      if not N.Is_Finite (Item.Temperature) or else Item.Temperature < 0.0 then
         Reject ("temperature", Item.Temperature);
         return;
      end if;

      --  The band the dynamic temperature moves in cannot be negative, and
      --  it is meaningless at temperature zero, where there is no
      --  distribution to read an uncertainty from -- greedy is greedy. The
      --  exponent must be positive: a zero or negative one is not a curve
      --  the band can be walked along.
      if not N.Is_Finite (Item.Dynatemp_Range)
        or else Item.Dynatemp_Range < 0.0
        or else (Item.Dynatemp_Range > 0.0 and then Item.Temperature = 0.0)
      then
         Reject ("dynatemp_range", Item.Dynatemp_Range);
         return;
      end if;

      if not N.Is_Finite (Item.Dynatemp_Exponent)
        or else Item.Dynatemp_Exponent <= 0.0
      then
         Reject ("dynatemp_exponent", Item.Dynatemp_Exponent);
         return;
      end if;

      if not N.Is_Finite (Item.Top_P)
        or else Item.Top_P <= 0.0
        or else Item.Top_P > 1.0
      then
         Reject ("top_p", Item.Top_P);
         return;
      end if;

      if not N.Is_Finite (Item.Min_P)
        or else Item.Min_P < 0.0
        or else Item.Min_P > 1.0
      then
         Reject ("min_p", Item.Min_P);
         return;
      end if;

      if not N.Is_Finite (Item.Top_A)
        or else Item.Top_A < 0.0
        or else Item.Top_A > 1.0
      then
         Reject ("top_a", Item.Top_A);
         return;
      end if;

      if not N.Is_Finite (Item.Repeat_Penalty)
        or else Item.Repeat_Penalty <= 0.0
      then
         Reject ("repeat_penalty", Item.Repeat_Penalty);
         return;
      end if;

      --  Bounded on both sides rather than required positive: a negative
      --  value is meaningful here, and what has to be refused is a magnitude
      --  large enough to make every logit in the window infinite.
      if not N.Is_Finite (Item.Frequency_Penalty)
        or else abs Item.Frequency_Penalty > 100.0
      then
         Reject ("frequency_penalty", Item.Frequency_Penalty);
         return;
      end if;

      if not N.Is_Finite (Item.Presence_Penalty)
        or else abs Item.Presence_Penalty > 100.0
      then
         Reject ("presence_penalty", Item.Presence_Penalty);
         return;
      end if;

      if not N.Is_Finite (Item.Typical_P)
        or else Item.Typical_P <= 0.0
        or else Item.Typical_P > 1.0
      then
         Reject ("typical_p", Item.Typical_P);
         return;
      end if;

      if not N.Is_Finite (Item.Tail_Free)
        or else Item.Tail_Free <= 0.0
        or else Item.Tail_Free > 1.0
      then
         Reject ("tail_free", Item.Tail_Free);
         return;
      end if;

      if not N.Is_Finite (Item.XTC_Probability)
        or else Item.XTC_Probability < 0.0
        or else Item.XTC_Probability > 1.0
      then
         Reject ("xtc_probability", Item.XTC_Probability);
         return;
      end if;

      if not N.Is_Finite (Item.XTC_Threshold)
        or else Item.XTC_Threshold <= 0.0
        or else Item.XTC_Threshold > 1.0
      then
         Reject ("xtc_threshold", Item.XTC_Threshold);
         return;
      end if;

      if not N.Is_Finite (Item.DRY_Multiplier)
        or else Item.DRY_Multiplier < 0.0
        or else Item.DRY_Multiplier > 100.0
      then
         Reject ("dry_multiplier", Item.DRY_Multiplier);
         return;
      end if;

      --  Above one, because a base of one raises to one however long the
      --  repetition runs, which is a penalty that does not grow -- and
      --  below one it shrinks with length, which is the opposite of what
      --  this is for.
      if not N.Is_Finite (Item.DRY_Base) or else Item.DRY_Base <= 1.0
        or else Item.DRY_Base > 100.0
      then
         Reject ("dry_base", Item.DRY_Base);
         return;
      end if;

      --  Two versions exist and both are implemented. The first estimates
      --  the tail's shape from the top of the order and truncates to a
      --  count; the second truncates by surprise directly. They steer the
      --  same target differently, so a third number is refused by name
      --  rather than treated as either.
      if Item.Mirostat not in 0 | 1 | 2 then
         Status := E.Make (E.Sampling_Invalid_Configuration);
         E.Add_Text (Status, "field", "mirostat", E.Param_Identifier);
         E.Add_Integer (Status, "value", Long_Long_Integer (Item.Mirostat));
         return;
      end if;

      if not N.Is_Finite (Item.Mirostat_Tau)
        or else Item.Mirostat_Tau <= 0.0
        or else Item.Mirostat_Tau > 100.0
      then
         Reject ("mirostat_tau", Item.Mirostat_Tau);
         return;
      end if;

      if not N.Is_Finite (Item.Mirostat_Eta)
        or else Item.Mirostat_Eta <= 0.0
        or else Item.Mirostat_Eta > 10.0
      then
         Reject ("mirostat_eta", Item.Mirostat_Eta);
         return;
      end if;

      --  Mirostat replaces the truncation filters, so asking for both is
      --  asking for two answers to one question. Refused rather than
      --  resolved by precedence: a caller who set top-p and mirostat has a
      --  belief about what happens, and whichever way it were resolved that
      --  belief would be wrong half the time.
      if Item.Mirostat /= 0
        and then (Item.Top_K /= 0
                  or else Item.Top_P < 1.0
                  or else Item.Min_P > 0.0
                  or else Item.Top_A > 0.0
                  or else Item.Typical_P < 1.0
                  or else Item.Tail_Free < 1.0
                  or else Item.XTC_Probability > 0.0)
      then
         Status := E.Make (E.Sampling_Invalid_Configuration);
         E.Add_Text (Status, "field", "mirostat", E.Param_Identifier);
         return;
      end if;
   end Validate;

   ----------
   -- Open --
   ----------

   procedure Open
     (Item       : in out Sampler;
      Config     : Configuration;
      Vocabulary : Natural;
      Seed       : Seed_Value;
      Status     : out E.Error_Info) is
   begin
      Close (Item);
      Validate (Config, Status);
      if E.Is_Error (Status) then
         return;
      end if;

      if Vocabulary = 0 then
         Status := E.Make (E.Sampling_Vocabulary_Mismatch);
         E.Add_Integer (Status, "vocabulary", 0);
         return;
      end if;

      Item.Settings := Config;
      Item.Vocabulary := Vocabulary;
      Item.Seed := Seed;
      Seed_Generator (Item.State, Seed);

      begin
         Item.Working :=
           new Candidate_Array (0 .. Element_Count (Vocabulary) - 1);

         --  A top-k of a few dozen out of tens of thousands is worth
         --  selecting rather than sorting, and selecting needs somewhere to
         --  keep what it has chosen so far that is not the array it is
         --  reading. A large top-k is not worth it -- keeping k in order
         --  costs more per candidate than sorting does -- so only a small
         --  one gets the room.
         if Config.Top_K > 0
           and then Element_Count (Config.Top_K) <= Selection_Limit
         then
            Item.Chosen :=
              new Candidate_Array (0 .. Element_Count (Config.Top_K) - 1);
         end if;
         Item.Masked := new Mask_Array (0 .. Vocabulary - 1);
         Item.Masked.all := [others => False];
         Item.Stepped := new Mask_Array (0 .. Vocabulary - 1);
         Item.Stepped.all := [others => False];
         Item.History :=
           new History_Array (0 .. Natural'Max (Config.Repeat_Window, 1) - 1);
         Item.Ordered :=
           new History_Array (0 .. Natural'Max (Config.Repeat_Window, 1) - 1);
         Item.Recent := new Mask_Array (0 .. Vocabulary - 1);
         Item.Recent.all := [others => False];
         Item.History.all := [others => Model_Runner.Tokenizer.No_Token];
      exception
         when Storage_Error =>
            Close (Item);
            Status := E.Make (E.Memory_Allocation_Failed);
            E.Add_Text (Status, "category", "sampling_workspace",
                        E.Param_Identifier);
            return;
      end;

      Item.Used := 0;
      Item.Next_Slot := 0;
      Item.Ordered_Held := 0;
      Item.Mu := 2.0 * Config.Mirostat_Tau;
      Item.Open_Flag := True;
      Status := E.Success;
   end Open;

   -----------
   -- Close --
   -----------

   procedure Close (Item : in out Sampler) is
   begin
      if Item.Working /= null then
         Free_Candidates (Item.Working);
      end if;
      if Item.History /= null then
         Free_History (Item.History);
         Free_History (Item.Ordered);
      end if;
      if Item.Recent /= null then
         Free_Mask (Item.Recent);
      end if;
      if Item.Chosen /= null then
         Free_Candidates (Item.Chosen);
      end if;

      if Item.Stepped /= null then
         Free_Mask (Item.Stepped);
      end if;

      if Item.Masked /= null then
         Free_Mask (Item.Masked);
      end if;

      Item.Open_Flag := False;
      Item.Vocabulary := 0;
      Item.Used := 0;
      Item.Next_Slot := 0;
   exception
      when others =>
         Item.Open_Flag := False;
   end Close;

   --------------
   -- Finalize --
   --------------

   overriding procedure Finalize (Item : in out Sampler) is
   begin
      Close (Item);
   end Finalize;

   -----------
   -- Reset --
   -----------

   --  Biases survive a reset: they are what the caller asked for, not
   --  something the run accumulated.
   --  Mirostat starts each run with its target at twice tau, which is the
   --  value the algorithm is defined to start from.
   procedure Forget_Recent (Item : in out Sampler);

   procedure Reset (Item : in out Sampler) is
   begin
      Item.Used := 0;
      Item.Next_Slot := 0;
      Forget_Recent (Item);
      Item.Ordered_Held := 0;
      Item.Mu := 2.0 * Item.Settings.Mirostat_Tau;
      Seed_Generator (Item.State, Item.Seed);
   end Reset;

   -------------
   -- Is_Open --
   -------------

   function Is_Open (Item : Sampler) return Boolean is (Item.Open_Flag);

   ----------------
   -- Seed_Used --
   ----------------

   function Seed_Used (Item : Sampler) return Seed_Value is (Item.Seed);

   ------------
   -- Forbid --
   ------------

   procedure Forbid (Item : in out Sampler; Token : Token_Id) is
   begin
      if Item.Masked /= null
        and then Token >= 0
        and then Natural (Token) < Item.Vocabulary
      then
         Item.Masked.all (Natural (Token)) := True;
      end if;
   end Forbid;

   -------------------------
   -- Release_Step_Mask --
   -------------------------

   procedure Release_Step_Mask (Item : in out Sampler) is
   begin
      if Item.Stepped /= null then
         Item.Stepped.all := [others => False];
      end if;
   end Release_Step_Mask;

   ----------------------
   -- Forbid_For_Step --
   ----------------------

   procedure Forbid_For_Step (Item : in out Sampler; Token : Token_Id) is
   begin
      if Item.Stepped /= null
        and then Token >= 0
        and then Natural (Token) < Item.Vocabulary
      then
         Item.Stepped.all (Natural (Token)) := True;
      end if;
   end Forbid_For_Step;

   -------------------
   -- Record_Token --
   -------------------

   procedure Order_History (Item : in out Sampler);

   procedure Record_Token (Item : in out Sampler; Token : Token_Id) is
   begin
      if Item.History = null or else Item.Settings.Repeat_Window = 0 then
         return;
      end if;

      Item.History.all (Item.Next_Slot) := Token;
      Item.Next_Slot := (Item.Next_Slot + 1) mod Item.History.all'Length;
      if Item.Used < Item.History.all'Length then
         Item.Used := Item.Used + 1;
      end if;

      Order_History (Item);
   end Record_Token;

   --  How many times a token appears in the recent history.
   function Occurrences (Item : Sampler; Token : Token_Id) return Natural is
      Seen : Natural := 0;
   begin
      if Item.History = null then
         return 0;
      end if;

      for Index in 0 .. Item.Used - 1 loop
         if Item.History.all (Index) = Token then
            Seen := Seen + 1;
         end if;
      end loop;
      return Seen;
   end Occurrences;

   --  Report whether a token appears in the recent history.
   --  The window sorted and deduplicated, which Record_Token does once for
   --  every question In_History is then asked -- and it is asked once a
   --  token of the vocabulary.
   --
   --  An insertion sort because the window is sixty-four entries by default
   --  and never large: what it costs is bounded by the window and what it
   --  saves is bounded by the vocabulary, and the vocabulary is five
   --  hundred times the window.
   --  The window's mask cleared of what the window held, entry by entry:
   --  a window's worth of writes, never the vocabulary's.
   procedure Forget_Recent (Item : in out Sampler) is
   begin
      if Item.Recent = null or else Item.Ordered = null then
         return;
      end if;

      for Index in 0 .. Item.Ordered_Held - 1 loop
         Item.Recent.all (Natural (Item.Ordered.all (Index))) := False;
      end loop;
   end Forget_Recent;

   procedure Order_History (Item : in out Sampler) is
      Held : Natural := 0;
   begin
      Forget_Recent (Item);

      if Item.Ordered = null then
         Item.Ordered_Held := 0;
         return;
      end if;

      for Index in 0 .. Item.Used - 1 loop
         declare
            Token : constant Token_Id := Item.History.all (Index);
            Place : Natural := Held;
         begin
            while Place > 0
              and then Item.Ordered.all (Place - 1) > Token
            loop
               Item.Ordered.all (Place) := Item.Ordered.all (Place - 1);
               Place := Place - 1;
            end loop;

            --  Repeats are dropped: the question is membership, and
            --  Occurrences counts for itself.
            if Place > 0 and then Item.Ordered.all (Place - 1) = Token then
               while Place < Held loop
                  Item.Ordered.all (Place) := Item.Ordered.all (Place + 1);
                  Place := Place + 1;
               end loop;
            else
               Item.Ordered.all (Place) := Token;
               Held := Held + 1;
            end if;
         end;
      end loop;

      Item.Ordered_Held := Held;

      if Item.Recent /= null then
         for Index in 0 .. Held - 1 loop
            Item.Recent.all (Natural (Item.Ordered.all (Index))) := True;
         end loop;
      end if;
   end Order_History;

   function In_History (Item : Sampler; Token : Token_Id) return Boolean is
      Low  : Natural := 0;
      High : Integer := Item.Ordered_Held - 1;
   begin
      if Item.Ordered = null or else Item.Ordered_Held = 0 then
         return False;
      end if;

      --  The mask answers where there is one, and the search below is
      --  what it answers for.
      if Item.Recent /= null
        and then Natural (Token) in Item.Recent.all'Range
      then
         return Item.Recent.all (Natural (Token));
      end if;

      while Low <= High loop
         declare
            Middle : constant Natural := Low + (High - Low) / 2;
            Here   : constant Token_Id := Item.Ordered.all (Middle);
         begin
            if Here = Token then
               return True;
            elsif Here < Token then
               Low := Middle + 1;
            else
               High := Middle - 1;
            end if;
         end;
      end loop;

      return False;
   end In_History;

   --  The history in the order it happened, oldest first.
   --
   --  The ring above is written round and round; a sequence question needs
   --  it straightened out, because what it asks is what followed what.
   function In_Order (Item : Sampler; Index : Natural) return Token_Id is
      Room : constant Natural := Item.History.all'Length;
      From : constant Natural :=
        (if Item.Used < Room then 0 else Item.Next_Slot);
   begin
      return Item.History.all ((From + Index) mod Room);
   end In_Order;

   --  How hard to penalize a token for continuing something already said.
   --
   --  The recent tokens end in some suffix; if that suffix appeared earlier,
   --  whatever followed it then is a step down a path already walked, and
   --  this is what it costs to take it again. The longest such match wins,
   --  and the cost grows as the base raised to how far past the allowed
   --  length that match runs.
   --
   --  Bounded by the window the history keeps, which is what --repeat-window
   --  sets: this can only see repetition it can remember.
   function Sequence_Penalty
     (Item : Sampler; Token : Token_Id) return Real
   is
      Longest : Natural := 0;
      Found   : Boolean := False;
   begin
      if Item.History = null or else Item.Used < 2 then
         return 0.0;
      end if;

      --  Every place the token was said before. What matters is not that it
      --  was said but what came before it: if the words leading up to it
      --  then are the words leading up to now, saying it again continues
      --  the repetition.
      --  Earlier candidates have at most Where preceding tokens.
      for Where in reverse 0 .. Item.Used - 1 loop
         exit when Found and then Where <= Longest;
         if In_Order (Item, Where) = Token then
            declare
               Run : Natural := 0;
            begin
               while Run < Where
                 and then Run < Item.Used
                 and then In_Order (Item, Where - 1 - Run)
                          = In_Order (Item, Item.Used - 1 - Run)
               loop
                  Run := Run + 1;
               end loop;

               Found := True;
               if Run > Longest then
                  Longest := Run;
               end if;
            end;
         end if;
      end loop;

      --  A run as long as the allowed length is already penalised, at the
      --  base to the nought -- as llama.cpp does, repeat_len >= allowed --
      --  where this waited one token more.
      if not Found or else Longest < Item.Settings.DRY_Allowed_Length then
         return 0.0;
      end if;

      --  The multiplier can be 100. Bounding the power alone at
      --  Real'Last still overflowed for a long loop at base three.
      --  Adjusted also bounds the result for the remaining scaling.
      declare
         Base : constant Real := Item.Settings.DRY_Base;
         Exponent : constant Natural := Longest - Item.Settings.DRY_Allowed_Length;
      begin
         if N.Wide_Real (Exponent) * N.Log (N.Wide_Real (Base)) > 80.0 then
            return Item.Settings.DRY_Multiplier * Real (N.Exp (80.0));
         end if;
         return Item.Settings.DRY_Multiplier * Base ** Exponent;
      end;
   end Sequence_Penalty;

   --  What the caller added to this token, or nothing. Walked rather than
   --  looked up: the list is at most sixty-four long and a token that has no
   --  bias is the common case, which a vocabulary-sized table would make
   --  fast and expensive.
   function Bias_Of (Item : Sampler; Token : Token_Id) return Real is
   begin
      for Index in 1 .. Item.Bias_Used loop
         if Item.Biases (Index).Token = Token then
            return Item.Biases (Index).Amount;
         end if;
      end loop;
      return 0.0;
   end Bias_Of;

   --  One token's logit with everything that acts on tokens applied: the
   --  caller's bias, the sequence penalty, and the three repetition
   --  penalties. Not the temperature, which is not about the token.
   --
   --  Here rather than in the sampling loop because the greedy path needs
   --  the same answer. It did not get it: penalties were applied where the
   --  candidates are built, which greedy skips entirely, so every penalty
   --  this program has quietly did nothing at temperature zero. A run that
   --  repeats itself is exactly the run a caller reaches for --repeat-penalty
   --  and --temperature 0 together.
   function Adjusted
     (Item   : Sampler;
      Logits : Real_Array;
      Index  : Element_Count;
      Temperature : Real := 1.0) return Real
   is
      Value : Real := Logits (Logits'First + Index);
   begin
      if Item.Bias_Used > 0 then
         Value := Value + Bias_Of (Item, Token_Id (Index));
      end if;

      if Item.Settings.DRY_Multiplier > 0.0 then
         --  A repeated token can be multiplied by the repeat penalty
         --  and then divided by a small temperature in binary32. Leave
         --  room for the original logit and the additive penalties.
         declare
            Limit : constant Real := (Real'Last / 4.0) * Real'Min (Temperature, 1.0)
              / Real'Max (Item.Settings.Repeat_Penalty, 1.0);
         begin
            Value := Value - Real'Min (Limit, Sequence_Penalty (Item, Token_Id (Index)));
         end;
      end if;

      if Item.Settings.Repeat_Penalty /= 1.0
        and then In_History (Item, Token_Id (Index))
      then
         Value :=
           (if Value > 0.0
            then Value / Item.Settings.Repeat_Penalty
            else Value * Item.Settings.Repeat_Penalty);
      end if;

      --  Counted once, and used by both penalties. Asking the history twice
      --  for the same token would double the cost of a loop that already
      --  walks the window for every candidate.
      if Item.Settings.Frequency_Penalty /= 0.0
        or else Item.Settings.Presence_Penalty /= 0.0
      then
         declare
            Seen : constant Natural := Occurrences (Item, Token_Id (Index));
         begin
            if Seen > 0 then
               Value :=
                 Value
                 - Item.Settings.Frequency_Penalty * Real (Seen)
                 - Item.Settings.Presence_Penalty;
            end if;
         end;
      end if;

      return Value;
   end Adjusted;

   function Ranking_Logit
     (Item   : Sampler;
      Logits : Real_Array;
      Token  : Token_Id) return Real
   is (if Token < 0 or else Natural (Token) >= Item.Vocabulary
         or else (Item.Masked /= null and then Item.Masked.all (Natural (Token)))
         or else (Item.Stepped /= null
                  and then Item.Stepped.all (Natural (Token)))
       then Real'First
       else Adjusted (Item, Logits, Element_Count (Token)));

   ---------------------------
   -- Forbid_Outside_Ranked --
   ---------------------------

   procedure Forbid_Outside_Ranked
     (Item        : in out Sampler;
      Logits      : Real_Array;
      Allowed     : not null access function (Token : Token_Id) return Boolean;
      Taken_Count : out Natural;
      Possible    : access function (Token : Token_Id) return Boolean := null)
   is
      V : constant Natural := Item.Vocabulary;
      K : constant Positive := Positive'Max (1, Item.Settings.Top_K);

      type Score_Array is array (Natural range <>) of Real;
      type Index_Array is array (Natural range <>) of Natural;
      type Flag_Array is array (Natural range <>) of Boolean;
      type Score_Access is access Score_Array;
      type Index_Access is access Index_Array;
      type Flag_Access is access Flag_Array;
      procedure Free is new Ada.Unchecked_Deallocation (Score_Array, Score_Access);
      procedure Free is new Ada.Unchecked_Deallocation (Index_Array, Index_Access);
      procedure Free is new Ada.Unchecked_Deallocation (Flag_Array, Flag_Access);

      Score : Score_Access := new Score_Array (0 .. V - 1);
      Order : Index_Access := new Index_Array (0 .. V - 1);
      Taken : Flag_Access := new Flag_Array'(0 .. V - 1 => False);

      Live     : Natural := 0;
      Accepted : Natural := 0;
      Kth      : Real := Real'First;
      Checked  : Natural := 0;
      Upto     : Natural;
      Done     : Boolean := False;

      --  Better ranked: the higher logit, and the lower token between equals.
      function Before (A, B : Natural) return Boolean
      is (Score (A) > Score (B) or else (Score (A) = Score (B) and then A < B));

      --  Order (Lo .. Hi) partly ordered so the best Upto - Lo come first.
      procedure Select_Best (Lo_In, Hi_In : Natural) is
         Lo     : Integer := Lo_In;
         Hi     : Integer := Hi_In;
         Target : constant Integer := Upto - 1;
      begin
         while Lo < Hi loop
            declare
               Pivot : constant Natural := Order ((Lo + Hi) / 2);
               I     : Integer := Lo;
               J     : Integer := Hi;
            begin
               loop
                  while Before (Order (I), Pivot) loop
                     I := I + 1;
                  end loop;
                  while Before (Pivot, Order (J)) loop
                     J := J - 1;
                  end loop;
                  if I <= J then
                     declare
                        Held : constant Natural := Order (I);
                     begin
                        Order (I) := Order (J);
                        Order (J) := Held;
                     end;
                     I := I + 1;
                     J := J - 1;
                  end if;
                  exit when I > J;
               end loop;
               if Target <= J then
                  Hi := J;
               elsif Target >= I then
                  Lo := I;
               else
                  exit;
               end if;
            end;
         end loop;
      end Select_Best;

      --  Order (Lo .. Hi) sorted, best first.
      procedure Sort_Best (Lo, Hi : Natural) is
         function Ranks_Before (Left, Right : Natural) return Boolean
         is (Before (Order (Left), Order (Right)));
         procedure Swap (Left, Right : Natural) is
            Held : constant Natural := Order (Left);
         begin
            Order (Left) := Order (Right);
            Order (Right) := Held;
         end Swap;
         procedure Sort is new Ada.Containers.Generic_Sort
           (Index_Type => Natural, Before => Ranks_Before, Swap => Swap);
      begin
         if Hi > Lo then
            Sort (Lo, Hi);
         end if;
      end Sort_Best;
   begin
      for Candidate in 0 .. V - 1 loop
         Score (Candidate) :=
           (if Possible /= null and then not Possible (Token_Id (Candidate))
            then Real'First
            else Ranking_Logit (Item, Logits, Token_Id (Candidate)));
         if Score (Candidate) > Real'First then
            Order (Live) := Candidate;
            Live := Live + 1;
         end if;
      end loop;

      Upto := Natural'Min (Live, Natural'Max (4 * K, 256));
      while not Done and then Checked < Live loop
         Select_Best (Checked, Live - 1);
         Sort_Best (Checked, Upto - 1);
         for At_Rank in Checked .. Upto - 1 loop
            declare
               Which : constant Natural := Order (At_Rank);
            begin
               if Accepted >= K and then Score (Which) < Kth then
                  Done := True;
                  exit;
               end if;
               if Allowed (Token_Id (Which)) then
                  Taken (Which) := True;
                  Accepted := Accepted + 1;
                  if Accepted = K then
                     Kth := Score (Which);
                  end if;
               end if;
            end;
         end loop;
         Checked := Upto;
         Upto := Natural'Min (Live, 4 * Upto);
      end loop;

      for Candidate in 0 .. V - 1 loop
         if not Taken (Candidate) then
            Forbid_For_Step (Item, Token_Id (Candidate));
         end if;
      end loop;

      Free (Score);
      Free (Order);
      Free (Taken);
      Taken_Count := Accepted;
   end Forbid_Outside_Ranked;

   --  The two passes over the vocabulary, cut into blocks.
   --
   --  BOTH ARE REDUCTIONS AND BOTH ARE CUT ANYWAY, which is only sound
   --  because neither reduces into a shared place. The vocabulary is cut
   --  into a fixed number of blocks -- fixed, so that they do not depend on
   --  how many shares a team runs -- each block reduces into a slot of its
   --  own, and the slots are combined in block order afterwards. So the
   --  answer does not depend on the cuts, which is what
   --  Model_Runner.Shares asks of anything handed to a team, and a run with
   --  a team produces the token a run without one produces. A test asserts
   --  exactly that.
   --
   --  Fifty-six blocks because a team here has at most eight shares and a
   --  count with several small factors divides evenly into more of them
   --  than a round number does. A vocabulary shorter than that gets one
   --  token a block and empty blocks after.
   Blocks : constant Element_Count := 56;

   function Block_Span (Over : Element_Count) return Element_Count
   is ((Over + Blocks - 1) / Blocks);

   function Block_First
     (Block : Element_Count; Over : Element_Count) return Element_Count
   is (Element_Count'Min (Over, Block * Block_Span (Over)));

   function Block_Last
     (Block : Element_Count; Over : Element_Count) return Element_Count
   is (Element_Count'Min (Over, (Block + 1) * Block_Span (Over)) - 1);

   type Index_Slots is array (Element_Count range 0 .. Blocks - 1)
     of Element_Count;
   type Value_Slots is array (Element_Count range 0 .. Blocks - 1) of Real;
   type Found_Slots is array (Element_Count range 0 .. Blocks - 1) of Boolean;

   --  The largest top-k a pass over the vocabulary selects a block at a
   --  time, each block keeping its own best few; past it the pass is the
   --  one below it, which materializes every candidate first.
   Blocked_Limit : constant := 64;

   subtype Blocked_List is Candidate_Array (0 .. Blocked_Limit - 1);
   type Blocked_Lists is array (Element_Count range 0 .. Blocks - 1)
     of Blocked_List;
   type Count_Slots is array (Element_Count range 0 .. Blocks - 1)
     of Element_Count;

   --  Whether a sampling configuration selects its top-k a block at a
   --  time, in the one pass that also asks every logit whether it is
   --  finite.
   function Selects_By_Block (Item : Sampler) return Boolean
   is (Item.Chosen /= null
       and then Item.Settings.Top_K in 1 .. Blocked_Limit);

   --  Value into the best Wanted of Into (0 .. Kept - 1), which it keeps in
   --  rank order, as the selection below always has.
   procedure Keep_Best
     (Into   : in out Candidate_Array;
      Kept   : in out Element_Count;
      Wanted : Element_Count;
      Value  : Candidate) is
   begin
      if Kept < Wanted
        or else Ranks_Before (Value, Into (Into'First + Kept - 1))
      then
         declare
            Place : Element_Count := Kept;
         begin
            if Kept = Wanted then
               Place := Kept - 1;
            else
               Kept := Kept + 1;
            end if;

            while Place > 0
              and then Ranks_Before (Value, Into (Into'First + Place - 1))
            loop
               Into (Into'First + Place) := Into (Into'First + Place - 1);
               Place := Place - 1;
            end loop;

            Into (Into'First + Place) := Value;
         end;
      end if;
   end Keep_Best;

   --  The greedy walk over one block, where nothing can raise a logit.
   --
   --  A token whose logit as it stands is no higher than the best so far
   --  cannot become the best: a penalty of one or more only lowers a logit,
   --  and a mask only removes one. So a token that does not beat the best
   --  is passed over after one comparison, and only one that does is asked
   --  about the masks and the window. Asked of every token, that was
   --  nearly two nanoseconds a token -- half a millisecond of Gemma 3's
   --  quarter of a million, spent while the device waits for the host. A
   --  tie stays with the earlier token, since equal is passed over.
   --
   --  Eight bests rather than one, a token to each by its place, so that no
   --  comparison waits on the one before: one best is a chain, each
   --  comparison waiting to hear whether the last one moved. Named one by
   --  one rather than as an array so that they stay in registers -- as an
   --  array the walk was slower than the chain. Each lane keeps its
   --  earliest highest, so the highest of the lanes, the earliest among
   --  equals, is the walk's. And here rather than inside the work item so
   --  that the logits arrive as a parameter: read through the enclosing
   --  frame, every token cost three dependent loads to find the array.
   procedure Walk_Greedy
     (Logits  : Real_Array;
      Low     : Element_Count;
      High    : Element_Count;
      Masked  : Mask_Array;
      Stepped : Mask_Array;
      Window  : Mask_Array;
      Recent  : Boolean;
      Penalty : Real;
      Seen    : in out Boolean;
      Best    : in out Element_Count;
      Top     : in out Real;
      Floor   : Real := Below_All;
      Floored : Boolean := False)
   is
      pragma Suppress (Validity_Check);
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Overflow_Check);

      Below : Real renames Below_All;

      --  A lane starts below every number, so that its first token is
      --  asked about whatever it holds; a place of Nobody is a lane that
      --  has kept nothing yet.
      Nobody : constant Element_Count := Element_Count'Last;

      --  Started at the best of the blocks before, where there was one, as
      --  Walk_Greedy_Wide's lanes are.
      Start : constant Real := (if Floored then Floor else Below);

      Top_0, Top_1, Top_2, Top_3, Top_4, Top_5, Top_6, Top_7 : Real := Start;
      Place_0, Place_1, Place_2, Place_3,
      Place_4, Place_5, Place_6, Place_7 : Element_Count := Nobody;

      At_Index : Element_Count := Low;

      --  A token whose logit as it stands beats its lane's best: through
      --  the masks and the window, and then the same question of what it
      --  became.
      procedure Consider
        (Index : Element_Count;
         Top   : in out Real;
         Place : in out Element_Count)
        with No_Inline;

      procedure Consider
        (Index : Element_Count;
         Top   : in out Real;
         Place : in out Element_Count)
      is
         Here : Real := Logits (Logits'First + Index);
      begin
         if Masked (Natural (Index))
           or else Stepped (Natural (Index))
         then
            return;
         end if;

         if Recent and then Window (Natural (Index)) then
            Here := (if Here > 0.0 then Here / Penalty
                     else Here * Penalty);
         end if;

         if (Place = Nobody and then not Floored) or else Here > Top then
            Top := Here;
            Place := Index;
         end if;
      end Consider;

      procedure Fold (Lane_Top : Real; Lane_Place : Element_Count)
      is
      begin
         if Lane_Place /= Nobody
           and then (not Seen
                     or else Lane_Top > Top
                     or else (Lane_Top = Top
                              and then Lane_Place < Best))
         then
            Seen := True;
            Best := Lane_Place;
            Top := Lane_Top;
         end if;
      end Fold;
   begin
      while At_Index + 7 <= High loop
         --  All eight asked at once and one branch taken on the answer;
         --  almost always none beats. A plain or, because "or else" would
         --  be eight branches again.
         pragma Style_Checks (Off);
         if Logits (Logits'First + At_Index + 0) > Top_0 or
           Logits (Logits'First + At_Index + 1) > Top_1 or
           Logits (Logits'First + At_Index + 2) > Top_2 or
           Logits (Logits'First + At_Index + 3) > Top_3 or
           Logits (Logits'First + At_Index + 4) > Top_4 or
           Logits (Logits'First + At_Index + 5) > Top_5 or
           Logits (Logits'First + At_Index + 6) > Top_6 or
           Logits (Logits'First + At_Index + 7) > Top_7
         then
            pragma Style_Checks (On);
            if Logits (Logits'First + At_Index + 0) > Top_0 then
               Consider (At_Index + 0, Top_0, Place_0);
            end if;
            if Logits (Logits'First + At_Index + 1) > Top_1 then
               Consider (At_Index + 1, Top_1, Place_1);
            end if;
            if Logits (Logits'First + At_Index + 2) > Top_2 then
               Consider (At_Index + 2, Top_2, Place_2);
            end if;
            if Logits (Logits'First + At_Index + 3) > Top_3 then
               Consider (At_Index + 3, Top_3, Place_3);
            end if;
            if Logits (Logits'First + At_Index + 4) > Top_4 then
               Consider (At_Index + 4, Top_4, Place_4);
            end if;
            if Logits (Logits'First + At_Index + 5) > Top_5 then
               Consider (At_Index + 5, Top_5, Place_5);
            end if;
            if Logits (Logits'First + At_Index + 6) > Top_6 then
               Consider (At_Index + 6, Top_6, Place_6);
            end if;
            if Logits (Logits'First + At_Index + 7) > Top_7 then
               Consider (At_Index + 7, Top_7, Place_7);
            end if;
         end if;
         At_Index := At_Index + 8;
      end loop;

      while At_Index <= High loop
         if Logits (Logits'First + At_Index) > Top_0 then
            Consider (At_Index, Top_0, Place_0);
         end if;
         At_Index := At_Index + 1;
      end loop;

      Fold (Top_0, Place_0);
      Fold (Top_1, Place_1);
      Fold (Top_2, Place_2);
      Fold (Top_3, Place_3);
      Fold (Top_4, Place_4);
      Fold (Top_5, Place_5);
      Fold (Top_6, Place_6);
      Fold (Top_7, Place_7);
   end Walk_Greedy;

   --  Whether this processor has the sixteen-lane vector instructions the
   --  wide greedy walk is written in, as the processor backend was told.
   Wide_Held : Boolean := False;

   procedure Use_Wide_Walks (Allowed : Boolean) is
   begin
      Wide_Held := Allowed;
   end Use_Wide_Walks;

   function Wide_Walks return Boolean is (Wide_Held);

   --  The greedy walk of Walk_Greedy sixteen tokens a step, and the finite
   --  check of Has_Non_Finite in the same pass.
   --
   --  Sixteen bests, a token to each by its place, held in one register:
   --  sixteen logits are compared with them in one instruction and the
   --  loop leaves only where one beats its lane's best, which after the
   --  first few hundred tokens is almost never. Each lane then goes through
   --  Consider as Walk_Greedy's eight do, so a lane keeps its earliest
   --  highest and the fold gives the walk's -- the same token. The exponent
   --  test is Has_Non_Finite's, gathered into a second register; Broken
   --  says the block holds a logit that is not finite, and the caller then
   --  walks it the slow way and what this found is not used. Two passes over
   --  Gemma 3's quarter of a million logits were 186 us of a 5.7 ms token,
   --  read while the device waited.
   procedure Walk_Greedy_Wide
     (Logits  : Real_Array;
      Low     : Element_Count;
      High    : Element_Count;
      Masked  : Mask_Array;
      Stepped : Mask_Array;
      Window  : Mask_Array;
      Recent  : Boolean;
      Penalty : Real;
      Seen    : in out Boolean;
      Best    : in out Element_Count;
      Top     : in out Real;
      Floor   : Real;
      Floored : Boolean;
      Broken  : out Boolean)
   is
      pragma Suppress (Validity_Check);
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Overflow_Check);

      LF : constant Character := ASCII.LF;

      Nobody : constant Element_Count := Element_Count'Last;

      type Lane_Tops is array (0 .. 15) of Real with Alignment => 64;
      type Lane_Bits is array (0 .. 15) of Interfaces.Unsigned_32
        with Alignment => 64;
      type Lane_Places is array (0 .. 15) of Element_Count;

      --  Every lane starts at the best of the blocks walked before this
      --  one, where there was one: only a token above it can be the walk's
      --  -- an equal one comes later and the earlier wins -- and started
      --  below everything, each of the fifty-six blocks Gemma 3's
      --  vocabulary is cut into spent its first few hundred tokens leaving
      --  the vector loop for one that beat a best only just set.
      Tops     : Lane_Tops := [others => (if Floored then Floor else Below_All)];
      Places   : Lane_Places := [others => Nobody];
      Gathered : Lane_Bits := [others => 0];

      At_Index : Element_Count := Low;

      procedure Consider (Index : Element_Count; Lane : Natural)
        with No_Inline;

      procedure Consider (Index : Element_Count; Lane : Natural) is
         Here : Real := Logits (Logits'First + Index);
      begin
         if Masked (Natural (Index)) or else Stepped (Natural (Index)) then
            return;
         end if;

         if Recent and then Window (Natural (Index)) then
            Here := (if Here > 0.0 then Here / Penalty else Here * Penalty);
         end if;

         if (Places (Lane) = Nobody and then not Floored)
           or else Here > Tops (Lane)
         then
            Tops (Lane) := Here;
            Places (Lane) := Index;
         end if;
      end Consider;

      --  Steps of sixteen from From, as many as Steps, until one holds a
      --  logit above its lane's best: how many passed without one, and
      --  which lanes of the next did. Every step read is gathered into the
      --  exponent test, the one that stopped the loop too.
      procedure Scan
        (From   : System.Address;
         Steps  : Element_Count;
         Passed : out Element_Count;
         Lanes  : out Interfaces.Unsigned_32)
      is
      begin
         System.Machine_Code.Asm
           ("vmovups (%2), %%zmm1" & LF &
            "vmovdqu32 (%3), %%zmm3" & LF &
            "movl $0x7F800000, %%r10d" & LF &
            "vpbroadcastd %%r10d, %%zmm4" & LF &
            "movl $0x00800000, %%r10d" & LF &
            "vpbroadcastd %%r10d, %%zmm5" & LF &
            "movq %4, %%r9" & LF &
            "xorq %0, %0" & LF &
            "xorl %1, %1" & LF &
            "1:" & LF &
            "cmpq %5, %0" & LF &
            "jae 3f" & LF &
            "vmovups (%%r9), %%zmm0" & LF &
            "vpandd %%zmm4, %%zmm0, %%zmm2" & LF &
            "vpaddd %%zmm5, %%zmm2, %%zmm2" & LF &
            "vpord %%zmm2, %%zmm3, %%zmm3" & LF &
            "vcmpps $0x1E, %%zmm1, %%zmm0, %%k1" & LF &
            "kortestw %%k1, %%k1" & LF &
            "jnz 2f" & LF &
            "addq $64, %%r9" & LF &
            "incq %0" & LF &
            "jmp 1b" & LF &
            "2:" & LF &
            "kmovw %%k1, %1" & LF &
            "3:" & LF &
            "vmovdqu32 %%zmm3, (%3)",
            Outputs  =>
              [Element_Count'Asm_Output ("=&r", Passed),
               Interfaces.Unsigned_32'Asm_Output ("=&r", Lanes)],
            Inputs   =>
              [System.Address'Asm_Input ("r", Tops'Address),
               System.Address'Asm_Input ("r", Gathered'Address),
               System.Address'Asm_Input ("r", From),
               Element_Count'Asm_Input ("r", Steps)],
            Clobber  =>
              "r9,r10,xmm0,xmm1,xmm2,xmm3,xmm4,xmm5,memory,cc",
            Volatile => True);
      end Scan;

      procedure Fold (Lane_Top : Real; Lane_Place : Element_Count) is
      begin
         if Lane_Place /= Nobody
           and then (not Seen
                     or else Lane_Top > Top
                     or else (Lane_Top = Top and then Lane_Place < Best))
         then
            Seen := True;
            Best := Lane_Place;
            Top := Lane_Top;
         end if;
      end Fold;

      Any : Interfaces.Unsigned_32 := 0;
   begin
      while At_Index + 15 <= High loop
         declare
            Passed : Element_Count;
            Lanes  : Interfaces.Unsigned_32;
         begin
            Scan (Logits (Logits'First + At_Index)'Address,
                  (High - At_Index + 1) / 16, Passed, Lanes);
            At_Index := At_Index + Passed * 16;
            exit when Lanes = 0;

            for Lane in 0 .. 15 loop
               if (Interfaces.Shift_Right (Lanes, Lane) and 1) /= 0 then
                  Consider (At_Index + Element_Count (Lane), Lane);
               end if;
            end loop;

            At_Index := At_Index + 16;
         end;
      end loop;

      --  The last few, a lane each in turn and each through the finite
      --  test on its own.
      while At_Index <= High loop
         declare
            Lane : constant Natural := Natural ((At_Index - Low) mod 16);
            Bits : constant Interfaces.Unsigned_32 :=
              To_Bits (Logits (Logits'First + At_Index));
         begin
            Any := Any or ((Bits and 16#7F80_0000#) + 16#0080_0000#);
            if Logits (Logits'First + At_Index) > Tops (Lane) then
               Consider (At_Index, Lane);
            end if;
         end;
         At_Index := At_Index + 1;
      end loop;

      for Lane in Gathered'Range loop
         Any := Any or Gathered (Lane);
      end loop;
      Broken := (Any and 16#8000_0000#) /= 0;

      for Lane in 0 .. 15 loop
         Fold (Tops (Lane), Places (Lane));
      end loop;
   end Walk_Greedy_Wide;

   --  The top-k walk over one block, where nothing can raise a logit.
   --
   --  A token no higher as it stands than what the block's last kept one
   --  was before the temperature cannot be kept: the penalty only lowers a
   --  logit, and dividing by a positive temperature keeps order, so its
   --  value is at most the last kept one's; and an equal value from a later
   --  token does not displace it. So once the block holds its few, a token
   --  is passed over after one comparison, and only the few that could be
   --  kept are asked about the masks, the window and the division. What
   --  each kept one was before the temperature rides in its probability,
   --  which nothing reads until the softmax writes it. A logit so negative
   --  that the penalty or the division could overflow it is asked about in
   --  full, as the finite check that asks it was before.
   procedure Walk_Top_K
     (Logits      : Real_Array;
      Low         : Element_Count;
      High        : Element_Count;
      Masked      : Mask_Array;
      Stepped     : Mask_Array;
      Window      : Mask_Array;
      Penalized   : Boolean;
      Penalty     : Real;
      Temperature : Real;
      Wanted      : Element_Count;
      List        : in out Blocked_List;
      Held        : in out Element_Count;
      Found       : in out Boolean;
      Where       : in out Element_Count;
      Wide        : Boolean := False;
      Broken      : out Boolean)
   is
      pragma Suppress (Validity_Check);
      pragma Suppress (Index_Check);
      pragma Suppress (Range_Check);
      pragma Suppress (Access_Check);
      pragma Suppress (Overflow_Check);

      LF : constant Character := ASCII.LF;

      Low_Safe : constant Real :=
        -(Real'Last / 4.0) * Real'Min (Temperature, 1.0)
        / Real'Max (Penalty, 1.0);

      Floor     : Real := Real'First;
      Floor_Raw : Real := Below_All;

      --  One token through the screen and, past it, the list: the whole of
      --  the walk for the plain loop, and for the wide one each token of a
      --  step of sixteen that held one the screen lets through. Found ends
      --  the walk.
      procedure Take (Index : Element_Count) is
         Raw : constant Real := Logits (Logits'First + Index);
      begin
         if (Raw > Floor_Raw or else Raw < Low_Safe)
           and then not Masked (Natural (Index))
           and then not Stepped (Natural (Index))
         then
            declare
               Adjusted : constant Real :=
                 (if Penalized and then Window (Natural (Index))
                  then (if Raw > 0.0 then Raw / Penalty
                        else Raw * Penalty)
                  else Raw);
               Value    : constant Real := Adjusted / Temperature;
            begin
               if not N.Is_Finite (Value) then
                  Found := True;
                  Where := Index;
                  return;
               end if;

               if Value >= Floor then
                  Keep_Best
                    (List, Held, Wanted,
                     (Token => Token_Id (Index), Logit => Value,
                      Probability => Adjusted));
                  if Held = Wanted then
                     Floor := List (Wanted - 1).Logit;
                     Floor_Raw := List (Wanted - 1).Probability;
                  end if;
               end if;
            end;
         end if;
      end Take;

      --  Steps of sixteen from From until one holds a logit above Above or
      --  below Under: how many passed, and whether one stopped the loop.
      --  Has_Non_Finite's exponent test is gathered into Gathered on the
      --  way, as Walk_Greedy_Wide's is.
      type Lane_Bits is array (0 .. 15) of Interfaces.Unsigned_32
        with Alignment => 64;
      Gathered : Lane_Bits := [others => 0];

      procedure Scan
        (From   : System.Address;
         Steps  : Element_Count;
         Above  : Real;
         Under  : Real;
         Passed : out Element_Count;
         Lanes  : out Interfaces.Unsigned_32)
      is
      begin
         System.Machine_Code.Asm
           ("vbroadcastss %4, %%zmm1" & LF &
            "vbroadcastss %5, %%zmm6" & LF &
            "vmovdqu32 (%2), %%zmm3" & LF &
            "movl $0x7F800000, %%r10d" & LF &
            "vpbroadcastd %%r10d, %%zmm4" & LF &
            "movl $0x00800000, %%r10d" & LF &
            "vpbroadcastd %%r10d, %%zmm5" & LF &
            "movq %3, %%r9" & LF &
            "xorq %0, %0" & LF &
            "xorl %1, %1" & LF &
            "1:" & LF &
            "cmpq %6, %0" & LF &
            "jae 3f" & LF &
            "vmovups (%%r9), %%zmm0" & LF &
            "vpandd %%zmm4, %%zmm0, %%zmm2" & LF &
            "vpaddd %%zmm5, %%zmm2, %%zmm2" & LF &
            "vpord %%zmm2, %%zmm3, %%zmm3" & LF &
            "vcmpps $0x1E, %%zmm1, %%zmm0, %%k1" & LF &
            "vcmpps $0x11, %%zmm6, %%zmm0, %%k2" & LF &
            "korw %%k2, %%k1, %%k1" & LF &
            "kortestw %%k1, %%k1" & LF &
            "jnz 2f" & LF &
            "addq $64, %%r9" & LF &
            "incq %0" & LF &
            "jmp 1b" & LF &
            "2:" & LF &
            "kmovw %%k1, %1" & LF &
            "3:" & LF &
            "vmovdqu32 %%zmm3, (%2)",
            Outputs  =>
              [Element_Count'Asm_Output ("=&r", Passed),
               Interfaces.Unsigned_32'Asm_Output ("=&r", Lanes)],
            Inputs   =>
              [System.Address'Asm_Input ("r", Gathered'Address),
               System.Address'Asm_Input ("r", From),
               Real'Asm_Input ("m", Above),
               Real'Asm_Input ("m", Under),
               Element_Count'Asm_Input ("r", Steps)],
            Clobber  =>
              "r9,r10,xmm0,xmm1,xmm2,xmm3,xmm4,xmm5,xmm6,memory,cc",
            Volatile => True);
      end Scan;

      At_Index : Element_Count := Low;
      Any      : Interfaces.Unsigned_32 := 0;
   begin
      Broken := False;

      if not Wide then
         for Index in Low .. High loop
            Take (Index);
            exit when Found;
         end loop;
         return;
      end if;

      --  Sixteen at a time against the list's last raw value, as it stands
      --  at each stop; a step that held one is taken a token at a time, in
      --  order, so the list is the plain loop's.
      while At_Index + 15 <= High loop
         declare
            Passed : Element_Count;
            Lanes  : Interfaces.Unsigned_32;
         begin
            Scan (Logits (Logits'First + At_Index)'Address,
                  (High - At_Index + 1) / 16, Floor_Raw, Low_Safe,
                  Passed, Lanes);
            At_Index := At_Index + Passed * 16;
            exit when Lanes = 0;

            for Index in At_Index .. At_Index + 15 loop
               Take (Index);
               exit when Found;
            end loop;
            exit when Found;

            At_Index := At_Index + 16;
         end;
      end loop;

      while not Found and then At_Index <= High loop
         Any := Any
           or ((To_Bits (Logits (Logits'First + At_Index)) and 16#7F80_0000#)
               + 16#0080_0000#);
         Take (At_Index);
         At_Index := At_Index + 1;
      end loop;

      for Lane in Gathered'Range loop
         Any := Any or Gathered (Lane);
      end loop;
      Broken := (Any and 16#8000_0000#) /= 0;
   end Walk_Top_K;

   --  What an element of the greedy walk costs when the penalties are on,
   --  against an element of the blend the pool's inline bound was chosen
   --  on. It is a mask read, a second mask read and a binary search of the
   --  window the repetition penalty keeps -- about six unpredictable
   --  branches -- where that is a multiply and an add. The walk over the
   --  logits looking for one that is not a number carries no weight at all
   --  and stays below the bound, which is right: it is a bit test an
   --  element and there is nothing in it to divide.
   Greedy_Weight : constant Element_Count := 8;

   --  Whether anything the greedy walk does per token beyond reading the
   --  logit is switched on. Exactly the branches Adjusted takes, asked once
   --  rather than thirty-two thousand times.
   function Penalized (Item : Sampler) return Boolean
   is (Item.Bias_Used > 0
       or else Item.Settings.DRY_Multiplier > 0.0
       or else Item.Settings.Repeat_Penalty /= 1.0
       or else Item.Settings.Frequency_Penalty /= 0.0
       or else Item.Settings.Presence_Penalty /= 0.0);

   --  Select greedily: the highest logit, breaking ties towards the lowest
   --  token identifier. Deliberately separate from the probabilistic path so
   --  that it cannot touch the generator.

   procedure Select_Greedy
     (Item   : Sampler;
      Logits : Real_Array;
      Token  : out Token_Id;
      Status : out E.Error_Info;
      Across : Model_Runner.Shares.Team_Access)
   is
      Over : constant Element_Count := Element_Count (Item.Vocabulary);

      --  The highest adjusted logit of a block, and which token it was.
      --
      --  Declared here rather than at the top of the body because it reads
      --  the sampler and the caller's logits, and neither can be named from
      --  out there. A tagged type declared in a subprogram is elaborated on
      --  every call, which the engine measures at about two microseconds;
      --  this is once a token against a quarter of a millisecond of
      --  scanning, where the engine's own shares are once a layer and are
      --  declared outside their loop for that reason.
      type Greedy_Work is limited new Model_Runner.Shares.Work with record
         Found : Found_Slots := [others => False];
         Where : Index_Slots := [others => 0];
         Value : Value_Slots := [others => 0.0];

         --  A logit that is not a number, and the first such of the
         --  block: the finite pass folded into this walk, so a greedy
         --  token reads the vocabulary once rather than twice.
         Broken : Found_Slots := [others => False];
         Broke  : Index_Slots := [others => 0];
      end record;

      overriding procedure Run
        (Work : in out Greedy_Work; First : Element_Count;
         Last : Element_Count);

      overriding procedure Run
        (Work : in out Greedy_Work; First : Element_Count;
         Last : Element_Count)
      is
         --  Suppressed for the reason the loop it replaces suppressed it:
         --  the arithmetic can leave a value the check would fire on before
         --  anything can ask whether it did.
         pragma Suppress (Validity_Check);
         pragma Suppress (Index_Check);
         pragma Suppress (Range_Check);
         pragma Suppress (Overflow_Check);

         --  What the walk has to do to a logit beyond reading it, asked
         --  once. The repetition penalty on its own is the common case --
         --  it is on by default -- and is applied in the loop below from
         --  the window's mask; the rest go through Adjusted as before.
         General : constant Boolean :=
           Item.Bias_Used > 0
           or else Item.Settings.DRY_Multiplier > 0.0
           or else Item.Settings.Frequency_Penalty /= 0.0
           or else Item.Settings.Presence_Penalty /= 0.0;

         Penalty : constant Real := Item.Settings.Repeat_Penalty;
         Recent  : constant Boolean :=
           Penalty /= 1.0
           and then Item.Recent /= null
           and then Item.Ordered_Held > 0;

         --  The masks, named once: an access dereference and a bounds
         --  check a token of the vocabulary were most of what the walk
         --  spent, and the walk was the largest thing a generated token
         --  spent off the device -- 1.4 ms of 29 for a hundred and fifty
         --  thousand tokens, nine nanoseconds each.
         Masked  : Mask_Array renames Item.Masked.all;
         Stepped : Mask_Array renames Item.Stepped.all;
         Window  : constant Mask_Array_Access :=
           (if Item.Recent /= null then Item.Recent else Item.Masked);

         --  Whether no adjustment can raise a logit, which is what lets a
         --  token be passed over on its logit as it stands.
         Screens : constant Boolean :=
           not General and then (not Recent or else Penalty >= 1.0);

         --  The best of the blocks walked so far, which a later block's
         --  token has to beat.
         Floor   : Real := Below_All;
         Floored : Boolean := False;
      begin
         if First > Last then
            return;
         end if;

         for Block in First .. Last loop
            declare
               Best : Element_Count := 0;
               Top  : Real := 0.0;
               Seen : Boolean := False;
            begin
               --  Screened where nothing can raise a logit and every one
               --  of the block is finite; see Walk_Greedy.
               --  Sixteen at a time, the finite test in the same pass,
               --  where the processor has the instructions; a block that
               --  is not all finite is walked below as it always was.
               if Screens and then Wide_Walks then
                  declare
                     Broken : Boolean;
                  begin
                     Walk_Greedy_Wide
                       (Logits, Block_First (Block, Over),
                        Block_Last (Block, Over), Masked, Stepped,
                        Window.all, Recent, Penalty, Seen, Best, Top,
                        Floor, Floored, Broken);

                     if not Broken then
                        goto Block_Done;
                     end if;

                     Seen := False;
                     Best := 0;
                     Top := 0.0;
                  end;
               elsif Screens
                 and then not Has_Non_Finite
                                (Logits, Block_First (Block, Over),
                                 Block_Last (Block, Over))
               then
                  Walk_Greedy
                    (Logits, Block_First (Block, Over),
                     Block_Last (Block, Over), Masked, Stepped, Window.all,
                     Recent, Penalty, Seen, Best, Top, Floor, Floored);

                  goto Block_Done;
               end if;

               for Index in Block_First (Block, Over)
                            .. Block_Last (Block, Over)
               loop
                  declare
                     Here : Real := Logits (Logits'First + Index);
                  begin
                     --  A logit that is not a number is what the finite
                     --  pass looked for over the whole vocabulary before
                     --  this walk began; it is found here instead, masked
                     --  or not, and reported ahead of any answer.
                     if not N.Is_Finite (Here) then
                        if not Work.Broken (Block) then
                           Work.Broken (Block) := True;
                           Work.Broke (Block) := Index;
                        end if;
                     elsif not Masked (Natural (Index))
                       and then not Stepped (Natural (Index))
                     then
                        if General then
                           Here := Adjusted (Item, Logits, Index);
                        elsif Recent and then Window.all (Natural (Index))
                        then
                           Here := (if Here > 0.0 then Here / Penalty
                                    else Here * Penalty);
                        end if;

                        if not Seen or else Here > Top then
                           Seen := True;
                           Best := Index;
                           Top := Here;
                        end if;
                     end if;
                  end;
               end loop;

               <<Block_Done>>
               Work.Found (Block) := Seen;
               Work.Where (Block) := Best;
               Work.Value (Block) := Top;

               if Seen and then (not Floored or else Top > Floor) then
                  Floor := Top;
                  Floored := True;
               end if;
            end;
         end loop;
      end Run;

      Work  : aliased Greedy_Work;
      Whole : Boolean := False;

      Best       : Token_Id := Model_Runner.Tokenizer.No_Token;
      Best_Logit : Real := 0.0;
   begin
      Status := E.Success;

      --  A screened walk is kept on this task: it costs less than waking
      --  the team, and a team woken for it measured slower in what the
      --  host did next -- the token's first layer went to the device a
      --  seventh of a millisecond later.
      if Across /= null
        and then not
          (Item.Bias_Used = 0
           and then Item.Settings.DRY_Multiplier <= 0.0
           and then Item.Settings.Frequency_Penalty = 0.0
           and then Item.Settings.Presence_Penalty = 0.0
           and then (Item.Settings.Repeat_Penalty >= 1.0
                     or else Item.Recent = null
                     or else Item.Ordered_Held = 0))
      then
         Across.all.Divide
           (Blocks, Work'Unchecked_Access, Whole,
            Cost => Over * (if Penalized (Item) then Greedy_Weight else 1));
      end if;

      --  No team, or one that could not take the whole of it: the blocks
      --  are the same blocks and this does all of them.
      if not Whole then
         Work.Run (0, Blocks - 1);
      end if;

      --  A logit that is not a number anywhere, reported first and in
      --  block order, as the finite pass reported it.
      for Block in 0 .. Blocks - 1 loop
         if Work.Broken (Block) then
            Token := Model_Runner.Tokenizer.No_Token;
            Status := E.Make (E.Sampling_Non_Finite_Logit);
            E.Add_Integer
              (Status, "token", Long_Long_Integer (Work.Broke (Block)));
            return;
         end if;
      end loop;

      --  Combined in block order, and only a strictly higher value takes
      --  the answer, so a tie goes to the lowest token identifier exactly
      --  as one walk over the vocabulary gave it.
      for Block in 0 .. Blocks - 1 loop
         if Work.Found (Block)
           and then (Best = Model_Runner.Tokenizer.No_Token
                     or else Work.Value (Block) > Best_Logit)
         then
            Best := Token_Id (Work.Where (Block));
            Best_Logit := Work.Value (Block);
         end if;
      end loop;

      Token := Best;

      if Best = Model_Runner.Tokenizer.No_Token then
         Status := E.Make (E.Sampling_No_Candidates);
      end if;
   end Select_Greedy;

   ----------
   -- Bias --
   ----------

   procedure Bias
     (Item   : in out Sampler;
      Token  : Token_Id;
      Amount : Real;
      Status : out E.Error_Info) is
   begin
      Status := E.Success;

      if not Item.Open_Flag
        or else Natural (Token) >= Item.Vocabulary
      then
         Status := E.Make (E.Sampling_Vocabulary_Mismatch);
         E.Add_Integer (Status, "token", Long_Long_Integer (Token));
         E.Add_Integer
           (Status, "expected", Long_Long_Integer (Item.Vocabulary));
         return;
      end if;

      for Index in 1 .. Item.Bias_Used loop
         if Item.Biases (Index).Token = Token then
            Item.Biases (Index).Amount := Amount;
            return;
         end if;
      end loop;

      if Item.Bias_Used = Max_Biases then
         Status := E.Make (E.Sampling_Invalid_Configuration);
         E.Add_Text (Status, "field", "logit_bias", E.Param_Identifier);
         return;
      end if;

      Item.Bias_Used := Item.Bias_Used + 1;
      Item.Biases (Item.Bias_Used) := (Token => Token, Amount => Amount);
   end Bias;

   function Bias_Count (Item : Sampler) return Natural is (Item.Bias_Used);

   -------------
   -- Explain --
   -------------

   procedure Explain
     (Item   : Sampler;
      Logits : Real_Array;
      Chosen : Token_Id;
      Wanted : Natural;
      Report : out Explanation;
      Status : out E.Error_Info)
   is
      Room : constant Natural := Natural'Min (Wanted, Max_Alternatives);

      Largest : Real := 0.0;
      Total   : N.Wide_Real := 0.0;

      --  The best few, kept as they are met rather than by sorting the
      --  vocabulary: a caller wants five of thirty-two thousand, and sorting
      --  the rest to find them is the mistake the sampler already made once.
      Best_Token : Token_List (1 .. Max_Alternatives) :=
        [others => Model_Runner.Tokenizer.No_Token];
      Best_Logit : Model_Runner.Numerics.Real_List (1 .. Max_Alternatives) :=
        [others => 0.0];
      Kept : Natural := 0;
   begin
      Report := (others => <>);

      if not Item.Open_Flag then
         Status := E.Make (E.Sampling_Invalid_Configuration);
         return;
      end if;

      if Logits'Length /= Element_Count (Item.Vocabulary) then
         Status := E.Make (E.Sampling_Vocabulary_Mismatch);
         E.Add_Integer
           (Status, "expected", Long_Long_Integer (Item.Vocabulary));
         E.Add_Integer (Status, "actual", Long_Long_Integer (Logits'Length));
         return;
      end if;

      declare
         pragma Suppress (Validity_Check);
      begin
         for Index in Logits'Range loop
            if not N.Is_Finite (Logits (Index)) then
               Status := E.Make (E.Sampling_Non_Finite_Logit);
               E.Add_Integer
                 (Status, "token", Long_Long_Integer (Index - Logits'First));
               return;
            end if;
         end loop;
      end;

      Largest := Logits (Logits'First);
      for Index in Logits'Range loop
         if Logits (Index) > Largest then
            Largest := Logits (Index);
         end if;
      end loop;

      for Index in Logits'Range loop
         Total := Total
           + N.Exp (N.Wide_Real (Logits (Index)) - N.Wide_Real (Largest));
      end loop;

      if Total <= 0.0 or else not N.Is_Finite (Total) then
         Status := E.Make (E.Sampling_Invalid_Distribution);
         return;
      end if;

      --  The chosen one, whatever the sampler made of the rest.
      if Natural (Chosen) < Item.Vocabulary then
         Report.Chosen := Chosen;
         Report.Log_Of :=
           Real (N.Wide_Real (Logits (Logits'First + Element_Count (Chosen)))
                 - N.Wide_Real (Largest) - N.Log (Total));
      end if;

      for Index in 0 .. Element_Count (Item.Vocabulary) - 1 loop
         declare
            Value : constant Real := Logits (Logits'First + Index);
            Where : Natural := 0;
         begin
            if Kept < Room then
               Kept := Kept + 1;
               Where := Kept;
            elsif Room > 0 and then Value > Best_Logit (Kept) then
               Where := Kept;
            end if;

            if Where > 0 then
               --  Into place, so the list stays in order and the last of it
               --  is always the weakest kept.
               while Where > 1 and then Best_Logit (Where - 1) < Value loop
                  Best_Logit (Where) := Best_Logit (Where - 1);
                  Best_Token (Where) := Best_Token (Where - 1);
                  Where := Where - 1;
               end loop;

               Best_Logit (Where) := Value;
               Best_Token (Where) := Token_Id (Index);
            end if;
         end;
      end loop;

      Report.Count := Kept;
      for Index in 1 .. Kept loop
         Report.Tokens (Index) := Best_Token (Index);
         Report.Log_Values (Index) :=
           Real (N.Wide_Real (Best_Logit (Index)) - N.Wide_Real (Largest)
                 - N.Log (Total));
      end loop;

      Status := E.Success;
   end Explain;

   ------------
   -- Sample --
   ------------

   procedure Sample_Allowed
     (Item : in out Sampler; Logits : Real_Array;
      Allowed : Model_Runner.Shares.Member_Rows; Token : out Token_Id; Status : out E.Error_Info)
   is
      pragma Suppress (Validity_Check);
      Best : Real := 0.0;
   begin
      Token := Model_Runner.Tokenizer.No_Token;
      Status := E.Make (E.Sampling_Invalid_Configuration);
      if not Item.Open_Flag or else not Is_Greedy (Item.Settings) or else Allowed'Length = 0 then
         return;
      end if;
      if Logits'Length /= Item.Vocabulary then
         Status := E.Make (E.Sampling_Vocabulary_Mismatch);
         return;
      end if;
      for I in Allowed'Range loop
         if Allowed (I) >= Item.Vocabulary
           or else (I > Allowed'First and then Allowed (I) <= Allowed (I - 1))
         then
            return;
         end if;
      end loop;
      Status := E.Success;
      for I of Allowed loop
         declare
            Value : Real := Logits (Logits'First + Element_Count (I));
         begin
            if not N.Is_Finite (Value) then
               Token := Model_Runner.Tokenizer.No_Token; Status := E.Make (E.Sampling_Non_Finite_Logit);
               E.Add_Integer (Status, "token", Long_Long_Integer (I)); return;
            end if;
            if not Item.Masked (I) and then not Item.Stepped (I) then
               Value := Adjusted (Item, Logits, Element_Count (I));
               if not N.Is_Finite (Value) then
                  Token := Model_Runner.Tokenizer.No_Token; Status := E.Make (E.Sampling_Non_Finite_Logit);
                  E.Add_Integer (Status, "token", Long_Long_Integer (I)); return;
               end if;
               if Token = Model_Runner.Tokenizer.No_Token or else Value > Best then
                  Token := Token_Id (I); Best := Value;
               end if;
            end if;
         end;
      end loop;
      if Token = Model_Runner.Tokenizer.No_Token then
         Status := E.Make (E.Sampling_No_Candidates);
      end if;
   end Sample_Allowed;

   procedure Sample
     (Item   : in out Sampler;
      Logits : Real_Array;
      Token  : out Token_Id;
      Status : out E.Error_Info;
      Across : Model_Runner.Shares.Team_Access := null;
      Probs  : access Real_Array := null)
   is
      Count     : Element_Count := 0;
      Surviving : Element_Count := 0;

      --  Whether the temperature comes last, as llama.cpp's chain has it:
      --  top-k, typical, top-p, min-p and XTC read the step's own
      --  probabilities, and the temperature -- the dynamic band too, over
      --  what is left -- is applied to the survivors. Only where a filter
      --  reads a probability, or the band reads an entropy: with neither, a
      --  temperature first and a temperature last are one distribution, and
      --  the single pass that divides as it reads stays. Mirostat keeps its
      --  temperature first, as llama.cpp's mirostat chain does.
      Temperature_Last : constant Boolean :=
        Item.Settings.Mirostat not in 1 | 2
        and then (Item.Settings.Dynatemp_Range > 0.0
                  or else Item.Settings.Top_P < 1.0
                  or else Item.Settings.Min_P > 0.0
                  or else Item.Settings.Typical_P < 1.0
                  or else Item.Settings.Tail_Free < 1.0
                  or else Item.Settings.Top_A > 0.0
                  or else Item.Settings.XTC_Probability > 0.0);

      --  The survivors' probabilities made a distribution again, after a
      --  filter took some away: the next filter reads shares of what is
      --  left, as llama.cpp's softmax before each of them gives -- a top-p
      --  after a typical cut to nine tenths never reached its threshold.
      procedure Renormalize is
         Total : N.Wide_Real := 0.0;
      begin
         for Index in 0 .. Surviving - 1 loop
            Total := Total + N.Wide_Real (Item.Working.all (Index).Probability);
         end loop;
         if Total > 0.0 and then N.Is_Finite (Total) then
            for Index in 0 .. Surviving - 1 loop
               Item.Working.all (Index).Probability :=
                 Real (N.Wide_Real (Item.Working.all (Index).Probability) / Total);
            end loop;
         end if;
      end Renormalize;

      --  Whether the top-k was selected already, a block at a time.
      Selected  : Boolean := False;

      Over : constant Element_Count := Logits'Length;

      --  The first logit of a block that is not a number, if there is one.
      --  Here for the reason Select_Greedy's own work is: it reads the
      --  caller's logits, which cannot be named from the top of the body.
      type Finite_Work is limited new Model_Runner.Shares.Work with record
         Found : Found_Slots := [others => False];
         Where : Index_Slots := [others => 0];
      end record;

      overriding procedure Run
        (Work : in out Finite_Work; First : Element_Count;
         Last : Element_Count);

      overriding procedure Run
        (Work : in out Finite_Work; First : Element_Count;
         Last : Element_Count)
      is
         --  Suppressed at the call site as well as inside Is_Finite: the
         --  check fires when the argument is evaluated, before the
         --  predicate written to answer the question ever runs. A logit
         --  that is not a number is a diagnostic this reports, not a fault.
         pragma Suppress (Validity_Check);
      begin
         if First > Last then
            return;
         end if;

         for Block in First .. Last loop
            for Index in Block_First (Block, Over)
                         .. Block_Last (Block, Over)
            loop
               if not N.Is_Finite (Logits (Logits'First + Index)) then
                  Work.Found (Block) := True;
                  Work.Where (Block) := Index;
                  exit;
               end if;
            end loop;
         end loop;
      end Run;

      Finite : aliased Finite_Work;
      Whole  : Boolean := False;
   begin
      Token := Model_Runner.Tokenizer.No_Token;

      --  1  vocabulary size
      if not Item.Open_Flag then
         Status := E.Make (E.Sampling_Invalid_Configuration);
         return;
      end if;

      if Logits'Length /= Element_Count (Item.Vocabulary) then
         Status := E.Make (E.Sampling_Vocabulary_Mismatch);
         E.Add_Integer (Status, "expected", Long_Long_Integer (Item.Vocabulary));
         E.Add_Integer (Status, "actual", Long_Long_Integer (Logits'Length));
         return;
      end if;

      --  2  non-finite logits, in blocks so that a team can take them.
      --  Greedy mode short-circuits the whole probabilistic pipeline and
      --  does not consume random state. Its walk looks for a logit that
      --  is not a number as it goes, so the pass below is not made for
      --  it: the vocabulary is read once a token, not twice.
      if Is_Greedy (Item.Settings) then
         Select_Greedy (Item, Logits, Token, Status, Across);
         if Probs /= null and then E.Is_Ok (Status)
           and then Natural (Token) < Item.Vocabulary
         then
            Probs.all := [others => 0.0];
            Probs.all (Probs.all'First + Element_Count (Token)) := 1.0;
         end if;
         return;
      end if;

      --  The pass below that selects a small top-k asks every logit this
      --  as it goes, so where it runs this pass is not run: a second walk
      --  of the vocabulary and a second wake of the team, for an answer
      --  the first already gives.
      if not Selects_By_Block (Item) then
         if Across /= null then
            Across.all.Divide
              (Blocks, Finite'Unchecked_Access, Whole, Cost => Over);
         end if;

         if not Whole then
            Finite.Run (0, Blocks - 1);
         end if;
      end if;

      --  Read in block order, so the token reported is the first one in the
      --  vocabulary however the blocks were cut.
      for Block in 0 .. Blocks - 1 loop
         if Finite.Found (Block) then
            Status := E.Make (E.Sampling_Non_Finite_Logit);
            E.Add_Integer
              (Status, "token", Long_Long_Integer (Finite.Where (Block)));
            return;
         end if;
      end loop;

      --  3  forbidden-token masks, and 4  repetition penalty. Both act on the
      --  logits in token order, before any reordering, so that the history
      --  lookup stays a direct comparison.
      declare
         --  The temperature the loop below divides by. It is Temperature
         --  where the dynamic band is off, and the loop is then exactly what
         --  it was; where the band is on, it is read from how uncertain the
         --  step is before the loop runs, so the loop still divides by one
         --  number.
         Effective_Temp : Real :=
           (if Temperature_Last then 1.0 else Item.Settings.Temperature);
      begin
         if Item.Settings.Dynatemp_Range > 0.0 and then not Temperature_Last then
            declare
               pragma Suppress (Validity_Check);
               Max_L : Real := Real'First;
               Total : N.Wide_Real := 0.0;
               Load  : N.Wide_Real := 0.0;
               Seen  : Natural := 0;
            begin
               --  The most likely of the penalized logits, for a stable
               --  exponential, and how many there are.
               for Index in 0 .. Element_Count (Item.Vocabulary) - 1 loop
                  if not Item.Masked.all (Natural (Index))
                    and then not Item.Stepped.all (Natural (Index))
                  then
                     declare
                        L : constant Real := Adjusted (Item, Logits, Index);
                     begin
                        if L > Max_L then
                           Max_L := L;
                        end if;
                        Seen := Seen + 1;
                     end;
                  end if;
               end loop;

               --  The entropy of their softmax, in nats, gathered as the
               --  sum and the weighted shift so a second pass is enough:
               --  entropy is log(sum) minus the mean shift under the weights.
               for Index in 0 .. Element_Count (Item.Vocabulary) - 1 loop
                  if not Item.Masked.all (Natural (Index))
                    and then not Item.Stepped.all (Natural (Index))
                  then
                     declare
                        Shift : constant N.Wide_Real :=
                          N.Wide_Real (Adjusted (Item, Logits, Index))
                          - N.Wide_Real (Max_L);
                        Weight : constant N.Wide_Real := N.Exp (Shift);
                     begin
                        Total := Total + Weight;
                        Load := Load + Weight * Shift;
                     end;
                  end if;
               end loop;

               if Seen > 1 and then Total > 0.0 then
                  declare
                     Entropy : constant N.Wide_Real :=
                       N.Log (Total) - Load / Total;
                     Ceiling : constant N.Wide_Real :=
                       N.Log (N.Wide_Real (Seen));
                     Fraction : N.Wide_Real :=
                       (if Ceiling > 0.0 then Entropy / Ceiling else 0.0);
                     Low  : constant Real :=
                       Real'Max (0.0,
                                 Item.Settings.Temperature
                                 - Item.Settings.Dynatemp_Range);
                     High : constant Real :=
                       Item.Settings.Temperature
                       + Item.Settings.Dynatemp_Range;
                     Shape : N.Wide_Real;
                  begin
                     Fraction :=
                       N.Wide_Real'Max (0.0, N.Wide_Real'Min (1.0, Fraction));
                     Shape :=
                       (if Fraction <= 0.0 then 0.0
                        else N.Exp
                               (N.Wide_Real (Item.Settings.Dynatemp_Exponent)
                                * N.Log (Fraction)));
                     Effective_Temp := Low + (High - Low) * Real (Shape);
                  end;
               end if;

               --  A band that reaches zero and a step peaked enough to draw
               --  the bottom of it would divide by nothing; held just above,
               --  which is greedy in all but name.
               if Effective_Temp <= 0.0 then
                  Effective_Temp := 1.0E-6;
               end if;
            end;
         end if;

         --  Where the top-k is small, one pass that keeps each block's
         --  best few as it goes, the blocks dealt across the team, and the
         --  blocks' few merged in block order: the same candidates in the
         --  same order as materializing every one and selecting from them,
         --  because the order is total. Two passes over a vocabulary of
         --  248 thousand, on one thread, were five milliseconds of a
         --  sampled token.
         if Selects_By_Block (Item) then
            declare
               Wanted : constant Element_Count :=
                 Element_Count (Item.Settings.Top_K);

               --  The masks, read through once here rather than through
               --  the sampler at every token.
               Masked  : Mask_Array renames Item.Masked.all;
               Stepped : Mask_Array renames Item.Stepped.all;

               --  Whether the only adjustment Adjusted would make is the
               --  repeat penalty, over a window whose mask answers; and
               --  that penalty, where there is one.
               Penalty   : constant Real := Item.Settings.Repeat_Penalty;
               Penalized : constant Boolean :=
                 Penalty /= 1.0
                 and then Item.Ordered /= null
                 and then Item.Ordered_Held > 0;
               Plain     : constant Boolean :=
                 Item.Bias_Used = 0
                 and then Item.Settings.DRY_Multiplier <= 0.0
                 and then Item.Settings.Frequency_Penalty = 0.0
                 and then Item.Settings.Presence_Penalty = 0.0
                 and then (not Penalized
                           or else (Item.Recent /= null
                                    and then Item.Recent.all'Length
                                             >= Item.Vocabulary));
               Recent    : constant Mask_Array_Access :=
                 (if Item.Recent /= null then Item.Recent else Item.Masked);

               --  Whether no adjustment can raise a logit and none can be
               --  divided by a temperature that is not positive, which is
               --  what lets Walk_Top_K pass a token over on its logit.
               Screens   : constant Boolean :=
                 Plain
                 and then (not Penalized or else Penalty >= 1.0)
                 and then Effective_Temp > 0.0;

               type Pick_Work is limited new Model_Runner.Shares.Work
               with record
                  Lists  : Blocked_Lists;
                  Held   : Count_Slots := [others => 0];
                  Found  : Found_Slots := [others => False];
                  Where  : Index_Slots := [others => 0];
               end record;

               overriding procedure Run
                 (Work : in out Pick_Work; First : Element_Count;
                  Last : Element_Count);

               overriding procedure Run
                 (Work : in out Pick_Work; First : Element_Count;
                  Last : Element_Count)
               is
                  --  Every index below is a block's, which Block_First and
                  --  Block_Last keep inside the vocabulary, and the arrays
                  --  are the sampler's own, sized to it when it opened.
                  pragma Suppress (Validity_Check);
                  pragma Suppress (Index_Check);
                  pragma Suppress (Range_Check);
                  pragma Suppress (Access_Check);
                  pragma Suppress (Overflow_Check);
               begin
                  if First > Last then
                     return;
                  end if;

                  for Block in First .. Last loop
                     declare
                        --  The block's worst kept logit once it holds its
                        --  few: a candidate below it is no candidate, and
                        --  asking costs one comparison where handing every
                        --  one to Keep_Best cost a call and a record's
                        --  worth of copying -- 23 ns a token, a quarter of
                        --  a million of them.
                        Floor : Real := Real'First;
                     begin
                        for Index in Block_First (Block, Over)
                                     .. Block_Last (Block, Over)
                        loop
                           --  Every logit finite as it arrived, masked or
                           --  not, as the pass this stands in for asked.
                           if not N.Is_Finite (Logits (Logits'First + Index))
                           then
                              Work.Found (Block) := True;
                              Work.Where (Block) := Index;
                              exit;
                           end if;

                           if not Masked (Natural (Index))
                             and then not Stepped (Natural (Index))
                           then
                              declare
                                 --  What Adjusted gives, worked out here where
                                 --  the only adjustment is the repeat penalty
                                 --  over the window's mask: the call and its
                                 --  five questions a token were most of what
                                 --  a quarter of a million tokens cost.
                                 Raw   : constant Real :=
                                   Logits (Logits'First + Index);
                                 Value : constant Real :=
                                   (if not Plain then Adjusted (Item, Logits, Index, Effective_Temp)
                                    elsif Penalized
                                      and then Recent (Natural (Index))
                                    then (if Raw > 0.0 then Raw / Penalty
                                          else Raw * Penalty)
                                    else Raw)
                                   / Effective_Temp;
                              begin
                                 if not N.Is_Finite (Value) then
                                    Work.Found (Block) := True;
                                    Work.Where (Block) := Index;
                                    exit;
                                 end if;

                                 if Value >= Floor then
                                    Keep_Best
                                      (Work.Lists (Block), Work.Held (Block),
                                       Wanted,
                                       (Token => Token_Id (Index), Logit => Value,
                                        Probability => 0.0));
                                    if Work.Held (Block) = Wanted then
                                       Floor :=
                                         Work.Lists (Block) (Wanted - 1).Logit;
                                    end if;
                                 end if;
                              end;
                           end if;
                        end loop;
                     end;
                  end loop;
               end Run;

               Pick  : aliased Pick_Work;
               Dealt : Boolean := False;
               Kept  : Element_Count := 0;
            begin
               --  Screened, the walk is one list over the whole vocabulary
               --  on this task: a comparison a token is less than handing
               --  the blocks to the team costs, and one list keeps its few
               --  in a few hundred insertions where fifty-six lists took
               --  ten thousand between them.
               --  Sixteen at a time with the finite test in the same pass,
               --  where the processor has the instructions; a vocabulary
               --  that is not all finite is walked as it was below, its
               --  list started again.
               if Screens and then Wide_Walks then
                  declare
                     Broken : Boolean;
                  begin
                     Walk_Top_K
                       (Logits, 0, Over - 1, Masked, Stepped, Recent.all,
                        Penalized, Penalty, Effective_Temp, Wanted,
                        Pick.Lists (0), Pick.Held (0), Pick.Found (0),
                        Pick.Where (0), Wide => True, Broken => Broken);
                     Dealt := not Broken;

                     if Broken then
                        Pick.Held (0) := 0;
                        Pick.Found (0) := False;
                        Pick.Where (0) := 0;
                     end if;
                  end;
               end if;

               if Dealt then
                  null;
               elsif Screens
                 and then not Has_Non_Finite (Logits, 0, Over - 1)
               then
                  declare
                     Broken : Boolean;
                  begin
                     Walk_Top_K
                       (Logits, 0, Over - 1, Masked, Stepped, Recent.all,
                        Penalized, Penalty, Effective_Temp, Wanted,
                        Pick.Lists (0), Pick.Held (0), Pick.Found (0),
                        Pick.Where (0), Broken => Broken);
                  end;
                  Dealt := True;
               elsif Across /= null then
                  Across.all.Divide
                    (Blocks, Pick'Unchecked_Access, Dealt, Cost => Over);
               end if;

               if not Dealt then
                  Pick.Run (0, Blocks - 1);
               end if;

               for Block in 0 .. Blocks - 1 loop
                  if Pick.Found (Block) then
                     Status := E.Make (E.Sampling_Non_Finite_Logit);
                     E.Add_Integer
                       (Status, "token",
                        Long_Long_Integer (Pick.Where (Block)));
                     return;
                  end if;
               end loop;

               for Block in 0 .. Blocks - 1 loop
                  for Place in 0 .. Pick.Held (Block) - 1 loop
                     Keep_Best
                       (Item.Chosen.all, Kept, Wanted,
                        Pick.Lists (Block) (Place));
                  end loop;
               end loop;

               --  The screened walk carried each one's value before the
               --  temperature in its probability; nothing is to read it.
               for Place in 0 .. Kept - 1 loop
                  Item.Chosen.all (Place).Probability := 0.0;
               end loop;

               Item.Working.all (0 .. Kept - 1) :=
                 Item.Chosen.all (0 .. Kept - 1);
               Count := Kept;
               Selected := True;
            end;
         else
            for Index in 0 .. Element_Count (Item.Vocabulary) - 1 loop
               if not Item.Masked.all (Natural (Index))
                 and then not Item.Stepped.all (Natural (Index))
               then
                  declare
                     --  Suppressed for the same reason as the loop above: the
                     --  arithmetic below can leave a value the check would fire
                     --  on before anything can ask whether it did.
                     pragma Suppress (Validity_Check);

                     Value : Real := Adjusted (Item, Logits, Index, Effective_Temp);
                  begin
                     --  5  temperature
                     Value := Value / Effective_Temp;

                     --  The inputs were all finite and the result need not be: a
                     --  large logit divided by a small temperature overflows,
                     --  and a penalty below one multiplies. Reported, like a
                     --  logit that arrived non-finite, rather than trapping here.
                     if not N.Is_Finite (Value) then
                        Status := E.Make (E.Sampling_Non_Finite_Logit);
                        E.Add_Integer
                          (Status, "token", Long_Long_Integer (Index));
                        return;
                     end if;

                     Item.Working.all (Count) :=
                       (Token => Token_Id (Index), Logit => Value,
                        Probability => 0.0);
                     Count := Count + 1;
                  end;
               end if;
            end loop;
         end if;
      end;

      if Count = 0 then
         Status := E.Make (E.Sampling_No_Candidates);
         return;
      end if;

      --  5  order the candidates, or select the head of the order when
      --      that is all the filters below will look at.
      if Selected then
         null;
      elsif Item.Chosen /= null
        and then Element_Count (Item.Settings.Top_K) < Count
      then
         declare
            Wanted : constant Element_Count :=
              Element_Count (Item.Settings.Top_K);
            Kept   : Element_Count := 0;
         begin
            for Index in 0 .. Count - 1 loop
               declare
                  Value : constant Candidate := Item.Working.all (Index);
               begin
                  if Kept < Wanted
                    or else Ranks_Before (Value, Item.Chosen.all (Kept - 1))
                  then
                     --  Where it belongs among the ones kept so far.
                     declare
                        Place : Element_Count := Kept;
                     begin
                        if Kept = Wanted then
                           Place := Kept - 1;
                        else
                           Kept := Kept + 1;
                        end if;

                        while Place > 0
                          and then Ranks_Before
                                     (Value, Item.Chosen.all (Place - 1))
                        loop
                           Item.Chosen.all (Place) :=
                             Item.Chosen.all (Place - 1);
                           Place := Place - 1;
                        end loop;

                        Item.Chosen.all (Place) := Value;
                     end;
                  end if;
               end;
            end loop;

            Item.Working.all (0 .. Kept - 1) := Item.Chosen.all (0 .. Kept - 1);
            Count := Kept;
         end;
      else
         Sort (Item.Working.all (0 .. Count - 1));
      end if;

      --  6  top-k
      Surviving := Count;
      if Item.Settings.Top_K > 0
        and then Element_Count (Item.Settings.Top_K) < Surviving
      then
         Surviving := Element_Count (Item.Settings.Top_K);
      end if;

      --  Softmax over the surviving candidates, so that the probability
      --  filters below operate on a proper distribution.
      declare
         Largest : constant Real := Item.Working.all (0).Logit;
         Total   : N.Wide_Real := 0.0;
      begin
         for Index in 0 .. Surviving - 1 loop
            declare
               Weight : constant N.Wide_Real :=
                 N.Exp (N.Wide_Real (Item.Working.all (Index).Logit)
                        - N.Wide_Real (Largest));
            begin
               Item.Working.all (Index).Probability := Real (Weight);
               Total := Total + Weight;
            end;
         end loop;

         if Total <= 0.0 or else not N.Is_Finite (Total) then
            Status := E.Make (E.Sampling_Invalid_Distribution);
            return;
         end if;

         for Index in 0 .. Surviving - 1 loop
            Item.Working.all (Index).Probability :=
              Real (N.Wide_Real (Item.Working.all (Index).Probability) / Total);
         end loop;
      end;

      --  Mirostat, version one. It reads the shape of the tail from the top
      --  of the order -- how fast the sorted probabilities fall is the
      --  exponent of the power law they approximate -- and from that shape
      --  and the running target it solves for how many candidates to keep.
      --  The estimate wants a well-behaved head; where it is not one, the
      --  count comes out non-finite or out of range and the whole surviving
      --  set is kept, which is a truncation to nothing rather than a wrong
      --  one. The target moves after the choice as version two's does.
      if Item.Settings.Mirostat = 1 then
         declare
            Look   : constant Element_Count :=
              Element_Count'Min (100, Surviving);
            Sum_TB : N.Wide_Real := 0.0;
            Sum_TT : N.Wide_Real := 0.0;
            Vocab  : constant N.Wide_Real := N.Wide_Real (Count);
         begin
            for Index in 0 .. Look - 2 loop
               declare
                  P0 : constant N.Wide_Real :=
                    N.Wide_Real (Item.Working.all (Index).Probability);
                  P1 : constant N.Wide_Real :=
                    N.Wide_Real (Item.Working.all (Index + 1).Probability);
               begin
                  exit when P1 <= 0.0;
                  declare
                     T_I : constant N.Wide_Real :=
                       N.Log (N.Wide_Real (Index) + 2.0)
                       - N.Log (N.Wide_Real (Index) + 1.0);
                     B_I : constant N.Wide_Real := N.Log (P0 / P1);
                  begin
                     Sum_TB := Sum_TB + T_I * B_I;
                     Sum_TT := Sum_TT + T_I * T_I;
                  end;
               end;
            end loop;

            declare
               S_Hat : constant N.Wide_Real :=
                 (if Sum_TT > 0.0 then Sum_TB / Sum_TT else 1.0);
               Eps   : constant N.Wide_Real := S_Hat - 1.0;
               --  Two to the target, and the vocabulary to minus the tail's
               --  exponent, written through the logarithm because the power
               --  operator is not defined for a real exponent here.
               Power : constant N.Wide_Real :=
                 N.Exp (N.Wide_Real (Item.Mu) * N.Log (2.0));
               Denom : constant N.Wide_Real :=
                 1.0 - N.Exp (-Eps * N.Log (Vocab));
               Kept  : Element_Count;
            begin
               --  k as llama.cpp computes it, (eps 2^mu / (1 - V^-eps))^(1/s),
               --  for a tail of either slope, and max (int (k), 1) kept: an
               --  estimate under one keeps the likeliest alone. It kept
               --  every candidate, the draw from the whole tail was a
               --  surprise, the target fell, and the estimate stayed under
               --  one -- mirostat turned into plain sampling for good. Where
               --  k is not a number at all -- a flat or empty head -- every
               --  candidate stays.
               if S_Hat <= 0.0 or else Denom = 0.0
                 or else Eps * Power / Denom <= 0.0
               then
                  Kept := Surviving;
               else
                  declare
                     Estimate : constant N.Wide_Real :=
                       N.Exp
                         ((1.0 / S_Hat)
                          * N.Log (Eps * Power / Denom));
                  begin
                     --  Not a number, or past every candidate: all of them.
                     if Estimate /= Estimate
                       or else Estimate >= N.Wide_Real (Surviving)
                     then
                        Kept := Surviving;
                     elsif Estimate < 1.0 then
                        Kept := 1;
                     else
                        Kept := Element_Count'Max
                                  (1, Element_Count'Min
                                        (Surviving,
                                         Element_Count (N.Wide_Real'Truncation (Estimate))));
                     end if;
                  end;
               end if;

               Surviving := Kept;
               Renormalize;
            end;
         end;
      end if;

      --  Mirostat, version two, instead of the filters, when it is on. It
      --  keeps the candidates whose surprise is under a running target and
      --  leaves the rest; the target moves after the choice, at the end of
      --  this procedure. The configuration refuses mirostat together with
      --  any of the filters, so nothing below can also have run.
      if Item.Settings.Mirostat = 2 then
         declare
            Kept : Element_Count := 1;
         begin
            for Index in 0 .. Surviving - 1 loop
               exit when Item.Working.all (Index).Probability <= 0.0;

               --  Surprise in bits, which is what tau is in.
               declare
                  Bits : constant Real :=
                    Real (-N.Log
                            (N.Wide_Real
                               (Item.Working.all (Index).Probability))
                          / N.Log (2.0));
               begin
                  exit when Bits > Item.Mu;
                  Kept := Index + 1;
               end;
            end loop;

            Surviving := Kept;
            Renormalize;
         end;
      end if;

      --  6a  tail-free: cut where the sorted curve stops falling steeply.
      --
      --  The second differences of the sorted probabilities say how fast
      --  the curve is bending. Normalized, they are a distribution over
      --  where the bend happens, and the cut goes at the point their
      --  cumulative reaches the threshold.
      if Item.Settings.Tail_Free < 1.0 and then Surviving > 2 then
         declare
            Bend  : N.Wide_Real := 0.0;
            Taken : N.Wide_Real := 0.0;
            Kept  : Element_Count := Surviving;

            function Second (Index : Element_Count) return N.Wide_Real is
              (abs (N.Wide_Real (Item.Working.all (Index).Probability)
                    - 2.0 * N.Wide_Real
                              (Item.Working.all (Index + 1).Probability)
                    + N.Wide_Real
                        (Item.Working.all (Index + 2).Probability)));
         begin
            for Index in 0 .. Surviving - 3 loop
               Bend := Bend + Second (Index);
            end loop;

            if Bend > 0.0 then
               for Index in 0 .. Surviving - 3 loop
                  Taken := Taken + Second (Index);
                  if Taken / Bend >= N.Wide_Real (Item.Settings.Tail_Free)
                  then
                     Kept := Index + 2;
                     exit;
                  end if;
               end loop;

               Surviving := Element_Count'Max (1, Kept);
               Renormalize;
            end if;
         end;
      end if;

      --  6b  locally typical: keep the candidates whose surprise is nearest
      --  the distribution's own entropy, until they reach the threshold.
      --
      --  Nearest, not highest, so this reorders. The survivors are compacted
      --  back into probability order afterwards, because everything below
      --  and the draw itself read the array as sorted.
      if Item.Settings.Typical_P < 1.0 and then Surviving > 1 then
         declare
            Entropy : N.Wide_Real := 0.0;

            type Distance_Array is
              array (Element_Count range 0 .. Surviving - 1) of N.Wide_Real;
            Away : Distance_Array := [others => 0.0];

            type Order_Array is
              array (Element_Count range 0 .. Surviving - 1) of Element_Count;
            Order : Order_Array;

            Taken : N.Wide_Real := 0.0;
            Kept  : Element_Count := 0;

            type Keep_Array is
              array (Element_Count range 0 .. Surviving - 1) of Boolean;
            Keep : Keep_Array := [others => False];
         begin
            for Index in 0 .. Surviving - 1 loop
               declare
                  P : constant N.Wide_Real :=
                    N.Wide_Real (Item.Working.all (Index).Probability);
               begin
                  if P > 0.0 then
                     Entropy := Entropy - P * N.Log (P);
                  end if;
               end;
            end loop;

            for Index in 0 .. Surviving - 1 loop
               declare
                  P : constant N.Wide_Real :=
                    N.Wide_Real (Item.Working.all (Index).Probability);
               begin
                  Away (Index) :=
                    (if P > 0.0 then abs (-N.Log (P) - Entropy) else 0.0);
               end;
               Order (Index) := Index;
            end loop;

            --  Nearest first. Insertion sort over what top-k has already
            --  cut down to, which is tens of candidates rather than the
            --  vocabulary.
            for Index in 1 .. Surviving - 1 loop
               declare
                  Where : Element_Count := Index;
                  Held  : constant Element_Count := Order (Index);
               begin
                  while Where > 0
                    and then Away (Order (Where - 1)) > Away (Held)
                  loop
                     Order (Where) := Order (Where - 1);
                     Where := Where - 1;
                  end loop;
                  Order (Where) := Held;
               end;
            end loop;

            for Index in 0 .. Surviving - 1 loop
               Keep (Order (Index)) := True;
               Kept := Kept + 1;
               Taken := Taken
                 + N.Wide_Real
                     (Item.Working.all (Order (Index)).Probability);
               exit when Taken >= N.Wide_Real (Item.Settings.Typical_P);
            end loop;

            --  Back into probability order, which is the order they were
            --  already in: the kept ones keep their places relative to each
            --  other and the rest close up behind them.
            declare
               Into : Element_Count := 0;
            begin
               for Index in 0 .. Surviving - 1 loop
                  if Keep (Index) then
                     Item.Working.all (Into) := Item.Working.all (Index);
                     Into := Into + 1;
                  end if;
               end loop;
               Surviving := Element_Count'Max (1, Into);
               Renormalize;
            end;
         end;
      end if;

      --  7  top-p: the shortest prefix whose cumulative probability reaches
      --  the threshold. At least one candidate always survives.
      if Item.Settings.Top_P < 1.0 then
         declare
            Cumulative : N.Wide_Real := 0.0;
            Kept       : Element_Count := Surviving;
         begin
            for Index in 0 .. Surviving - 1 loop
               Cumulative :=
                 Cumulative + N.Wide_Real (Item.Working.all (Index).Probability);
               if Cumulative >= N.Wide_Real (Item.Settings.Top_P) then
                  Kept := Index + 1;
                  exit;
               end if;
            end loop;
            Surviving := Element_Count'Max (1, Kept);
            Renormalize;
         end;
      end if;

      --  8  minimum-p, relative to the most probable surviving candidate.
      if Item.Settings.Min_P > 0.0 then
         declare
            Threshold : constant Real :=
              Item.Settings.Min_P * Item.Working.all (0).Probability;
            Kept      : Element_Count := 1;
         begin
            for Index in 1 .. Surviving - 1 loop
               exit when Item.Working.all (Index).Probability < Threshold;
               Kept := Index + 1;
            end loop;
            Surviving := Kept;
            Renormalize;
         end;
      end if;

      --  8b  top-a, relative to the square of the most probable surviving
      --  candidate: a cut that tightens where min-p's holds, so a confident
      --  step keeps fewer and a hesitant one keeps more.
      if Item.Settings.Top_A > 0.0 then
         declare
            Peak      : constant Real := Item.Working.all (0).Probability;
            Threshold : constant Real := Item.Settings.Top_A * Peak * Peak;
            Kept      : Element_Count := 1;
         begin
            for Index in 1 .. Surviving - 1 loop
               exit when Item.Working.all (Index).Probability < Threshold;
               Kept := Index + 1;
            end loop;
            Surviving := Kept;
            Renormalize;
         end;
      end if;

      --  8a  exclude the top choices, some of the time.
      --
      --  Every filter above keeps the likeliest; this throws them away. When
      --  two or more candidates are above the threshold, all but the least
      --  probable of those go, and what is left begins with the one that was
      --  just under them.
      if Item.Settings.XTC_Probability > 0.0 and then Surviving > 1 then
         declare
            Draw : N.Wide_Real;
            Over : Element_Count := 0;
         begin
            Uniform (Item.State, Draw);

            if Draw < N.Wide_Real (Item.Settings.XTC_Probability) then
               for Index in 0 .. Surviving - 1 loop
                  exit when Item.Working.all (Index).Probability
                            < Item.Settings.XTC_Threshold;
                  Over := Index + 1;
               end loop;

               --  Two or more, or there is nothing to exclude: removing the
               --  only likely candidate would leave the tail alone, which is
               --  not what this is for.
               if Over > 1 then
                  for Index in 0 .. Surviving - Over loop
                     Item.Working.all (Index) :=
                       Item.Working.all (Index + Over - 1);
                  end loop;
                  Surviving := Surviving - Over + 1;
               end if;
            end if;
         end;
      end if;

      --  8c  the temperature, last, where a filter above read the step's
      --  own probabilities: over the survivors, at the dynamic band's
      --  temperature where the band is on -- read from their entropy, not
      --  the whole vocabulary's, as llama.cpp's temp_ext reads it.
      if Temperature_Last then
         declare
            Applied : Real := Item.Settings.Temperature;
         begin
            if Item.Settings.Dynatemp_Range > 0.0 and then Surviving > 1 then
               Renormalize;
               declare
                  Entropy  : N.Wide_Real := 0.0;
                  Ceiling  : constant N.Wide_Real :=
                    N.Log (N.Wide_Real (Surviving));
                  Fraction : N.Wide_Real;
                  Low      : constant Real :=
                    Real'Max (0.0, Item.Settings.Temperature - Item.Settings.Dynatemp_Range);
                  High     : constant Real :=
                    Item.Settings.Temperature + Item.Settings.Dynatemp_Range;
                  Shape    : N.Wide_Real;
               begin
                  for Index in 0 .. Surviving - 1 loop
                     declare
                        P : constant N.Wide_Real :=
                          N.Wide_Real (Item.Working.all (Index).Probability);
                     begin
                        if P > 0.0 then
                           Entropy := Entropy - P * N.Log (P);
                        end if;
                     end;
                  end loop;
                  Fraction :=
                    N.Wide_Real'Max (0.0, N.Wide_Real'Min (1.0, Entropy / Ceiling));
                  Shape :=
                    (if Fraction <= 0.0
                     then (if Item.Settings.Dynatemp_Exponent = 0.0 then 1.0 else 0.0)
                     else N.Exp (N.Wide_Real (Item.Settings.Dynatemp_Exponent)
                                 * N.Log (Fraction)));
                  Applied := Low + (High - Low) * Real (Shape);
               end;
               --  A band that reaches nought on a peaked step: greedy in all
               --  but name, held just above zero.
               if Applied <= 0.0 then
                  Applied := 1.0E-6;
               end if;
            end if;

            if Applied /= 1.0 and then Surviving > 0 then
               declare
                  Largest : Real := Item.Working.all (0).Logit;
               begin
                  for Index in 1 .. Surviving - 1 loop
                     Largest := Real'Max (Largest, Item.Working.all (Index).Logit);
                  end loop;
                  for Index in 0 .. Surviving - 1 loop
                     Item.Working.all (Index).Probability :=
                       Real (N.Exp ((N.Wide_Real (Item.Working.all (Index).Logit)
                                     - N.Wide_Real (Largest))
                                    / N.Wide_Real (Applied)));
                  end loop;
               end;
            end if;
         end;
      end if;

      --  9  renormalize the survivors
      declare
         Total : N.Wide_Real := 0.0;
      begin
         for Index in 0 .. Surviving - 1 loop
            Total := Total + N.Wide_Real (Item.Working.all (Index).Probability);
         end loop;

         if Total <= 0.0 or else not N.Is_Finite (Total) then
            Status := E.Make (E.Sampling_Invalid_Distribution);
            return;
         end if;

         --  10  selection by inverse transform over the sorted survivors.
         declare
            Draw       : N.Wide_Real;
            Cumulative : N.Wide_Real := 0.0;
         begin
            Uniform (Item.State, Draw);
            Draw := Draw * Total;

            Token := Item.Working.all (Surviving - 1).Token;
            for Index in 0 .. Surviving - 1 loop
               Cumulative :=
                 Cumulative + N.Wide_Real (Item.Working.all (Index).Probability);
               if Draw < Cumulative then
                  Token := Item.Working.all (Index).Token;
                  exit;
               end if;
            end loop;

            --  The distribution the token was drawn from, when it was asked
            --  for: each survivor's share of the whole, scattered by token,
            --  the rest zero. This is the p or q speculative sampling reads.
            if Probs /= null then
               Probs.all := [others => 0.0];
               for Index in 0 .. Surviving - 1 loop
                  Probs.all
                    (Probs.all'First
                     + Element_Count (Item.Working.all (Index).Token)) :=
                    Real (N.Wide_Real (Item.Working.all (Index).Probability)
                          / Total);
               end loop;
            end if;
         end;

         --  And what that choice was worth, for mirostat's target to steer
         --  by -- the same update for both versions. The surprise is
         --  measured against the distribution it drew from, which is the
         --  truncated one: measuring against the model's own would steer by
         --  a number this sampler does not control.
         if Item.Settings.Mirostat in 1 | 2 then
            declare
               Chosen : N.Wide_Real := 0.0;
            begin
               for Index in 0 .. Surviving - 1 loop
                  if Item.Working.all (Index).Token = Token then
                     Chosen :=
                       N.Wide_Real (Item.Working.all (Index).Probability)
                       / Total;
                     exit;
                  end if;
               end loop;

               if Chosen > 0.0 then
                  Item.Mu :=
                    Item.Mu
                    - Item.Settings.Mirostat_Eta
                      * (Real (-N.Log (Chosen) / N.Log (2.0))
                         - Item.Settings.Mirostat_Tau);
               end if;
            end;
         end if;
      end;

      Status := E.Success;
   end Sample;

   ------------------
   -- Draw_Uniform --
   ------------------

   procedure Draw_Uniform
     (Item : in out Sampler;
      X    : out Real)
   is
      W : N.Wide_Real;
   begin
      Uniform (Item.State, W);
      X := Real (W);
   end Draw_Uniform;

   ---------------------
   -- Sample_Residual --
   ---------------------

   procedure Sample_Residual
     (Item   : in out Sampler;
      Target : Real_Array;
      Draft  : Real_Array;
      Token  : out Token_Id;
      Status : out E.Error_Info)
   is
      Last  : constant Element_Count := Element_Count (Item.Vocabulary) - 1;
      Total : N.Wide_Real := 0.0;
      Draw  : N.Wide_Real;
      Run   : N.Wide_Real := 0.0;

      function Residual_At (Index : Element_Count) return N.Wide_Real
      is (N.Wide_Real'Max
            (0.0,
             N.Wide_Real (Target (Target'First + Index))
             - N.Wide_Real (Draft (Draft'First + Index))));
   begin
      Token := Model_Runner.Tokenizer.No_Token;

      if Target'Length /= Element_Count (Item.Vocabulary)
        or else Draft'Length /= Element_Count (Item.Vocabulary)
      then
         Status := E.Make (E.Sampling_Vocabulary_Mismatch);
         return;
      end if;

      for Index in 0 .. Last loop
         Total := Total + Residual_At (Index);
      end loop;

      if not N.Is_Finite (Total) then
         Status := E.Make (E.Sampling_Invalid_Distribution);
         return;
      end if;

      --  No residual left: the two distributions agree to the last bit of
      --  a float, and the rejection that led here was one by rounding. The
      --  target itself is drawn from, which is what an empty residual
      --  means; it ended the run as an invalid distribution.
      if Total <= 0.0 then
         for Index in 0 .. Last loop
            Total := Total + N.Wide_Real'Max (0.0, N.Wide_Real (Target (Target'First + Index)));
         end loop;
         if Total <= 0.0 or else not N.Is_Finite (Total) then
            Status := E.Make (E.Sampling_Invalid_Distribution);
            return;
         end if;
         Uniform (Item.State, Draw);
         Draw := Draw * Total;
         Token := Token_Id (Last);
         for Index in 0 .. Last loop
            Run := Run + N.Wide_Real'Max (0.0, N.Wide_Real (Target (Target'First + Index)));
            if Draw < Run then
               Token := Token_Id (Index);
               exit;
            end if;
         end loop;
         Status := E.Success;
         return;
      end if;

      Uniform (Item.State, Draw);
      Draw := Draw * Total;

      Token := Token_Id (Last);
      for Index in 0 .. Last loop
         Run := Run + Residual_At (Index);
         if Draw < Run then
            Token := Token_Id (Index);
            exit;
         end if;
      end loop;

      Status := E.Success;
   end Sample_Residual;

   --------------
   -- GGUF_Key --
   --------------

   function GGUF_Key (Key : Model_Key) return String
   is ("general.sampling."
       & (case Key is
            when Temp            => "temp",
            when Top_K           => "top_k",
            when Top_P           => "top_p",
            when Min_P           => "min_p",
            when XTC_Probability => "xtc_probability",
            when XTC_Threshold   => "xtc_threshold",
            when Penalty_Last_N  => "penalty_last_n",
            when Penalty_Repeat  => "penalty_repeat",
            when Mirostat        => "mirostat",
            when Mirostat_Tau    => "mirostat_tau",
            when Mirostat_Eta    => "mirostat_eta"));

   ------------
   -- Taking --
   ------------

   function Taking
     (Asked : Configuration;
      Given : Key_Set;
      File  : Configuration;
      Found : Key_Set) return Configuration
   is
      Result : Configuration := Asked;

      function Takes (Key : Model_Key) return Boolean is (Found (Key) and then not Given (Key));
   begin
      if Takes (Temp) then
         Result.Temperature := File.Temperature;
      end if;
      if Takes (Top_K) then
         Result.Top_K := File.Top_K;
      end if;
      if Takes (Top_P) then
         Result.Top_P := File.Top_P;
      end if;
      if Takes (Min_P) then
         Result.Min_P := File.Min_P;
      end if;
      if Takes (XTC_Probability) then
         Result.XTC_Probability := File.XTC_Probability;
      end if;
      if Takes (XTC_Threshold) then
         Result.XTC_Threshold := File.XTC_Threshold;
      end if;
      if Takes (Penalty_Last_N) then
         Result.Repeat_Window := File.Repeat_Window;
      end if;
      if Takes (Penalty_Repeat) then
         Result.Repeat_Penalty := File.Repeat_Penalty;
      end if;
      if Takes (Mirostat) then
         Result.Mirostat := File.Mirostat;
      end if;
      if Takes (Mirostat_Tau) then
         Result.Mirostat_Tau := File.Mirostat_Tau;
      end if;
      if Takes (Mirostat_Eta) then
         Result.Mirostat_Eta := File.Mirostat_Eta;
      end if;
      --  Mirostat replaces the truncation filters, and Validate refuses the
      --  two together: a file that asks for it has the filters the caller
      --  did not name set aside, as llama.cpp does -- left at this program's
      --  defaults, every generation on that file was refused.
      if Takes (Mirostat) and then Result.Mirostat /= 0 then
         if not Given (Top_K) then
            Result.Top_K := 0;
         end if;
         if not Given (Top_P) then
            Result.Top_P := 1.0;
         end if;
         if not Given (Min_P) then
            Result.Min_P := 0.0;
         end if;
         if not Given (XTC_Probability) then
            Result.XTC_Probability := 0.0;
         end if;
      end if;
      return Result;
   end Taking;

end Model_Runner.Sampling;
