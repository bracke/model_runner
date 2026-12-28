with Ada.Text_IO;
with Ada.Numerics.Long_Elementary_Functions;
with AUnit.Test_Cases;
with Ada.Numerics.Generic_Elementary_Functions;
with Ada.Unchecked_Deallocation;
with Fixtures;
with AUnit.Assertions;

with Model_Runner.Backend.CPU;
with Model_Runner.Conversation;
with Model_Runner.Entropy;
with Interfaces;
with Model_Runner.Errors;
with Model_Runner.Limits;
with Model_Runner.Platform;
with Model_Runner.Kernels;
with Model_Runner.Numerics;
with Model_Runner.Sampling;
with Model_Runner.Shares;
with Model_Runner.Stops;
with Model_Runner.Templates;
with Model_Runner.Text;
with Model_Runner.Tokenizer;

package body Tests.Sampling_Cases is

   use AUnit.Assertions;
   use type Model_Runner.Errors.Error_Code;
   use type Model_Runner.Numerics.Element_Count;
   use type Model_Runner.Numerics.Real;
   use type Model_Runner.Numerics.Wide_Real;
   use type Model_Runner.Tokenizer.Token_Id;

   package Conv renames Model_Runner.Conversation;
   package E renames Model_Runner.Errors;
   package N renames Model_Runner.Numerics;
   package S renames Model_Runner.Sampling;
   package Stop renames Model_Runner.Stops;
   package Tmpl renames Model_Runner.Templates;
   package Vocab renames Model_Runner.Tokenizer;

   Vocabulary : constant := 8;

   subtype Logit_Vector is N.Real_Array (0 .. Vocabulary - 1);

   --  The sampler refuses what it cannot sample from.
   --
   --  Four checks stood unheld: a configuration whose temperature is not a
   --  number a distribution can be built from, a sampler opened for a
   --  vocabulary of nothing, sampling from a sampler that was never opened
   --  or has been closed, and sampling when every candidate has been
   --  forbidden. The last is not exotic -- forbidding tokens is a caller's
   --  own operation, and forbidding all of them is a thing a loop can do.
   procedure Allowed_Greedy (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Config : S.Configuration := S.Greedy_Configuration;
      Full, Small : S.Sampler;
      Status : E.Error_Info;
      Expected, Actual : Vocab.Token_Id;
      Allowed : constant Model_Runner.Shares.Member_Rows := [0, 2, 5, 7];
      Logits : N.Real_Array (11 .. 18);
   begin
      Config.Repeat_Penalty := 1.2; Config.Frequency_Penalty := 0.3; Config.Presence_Penalty := 0.5;
      Config.DRY_Multiplier := 0.7;
      S.Open (Full, Config, 8, 91, Status); Assert (E.Is_Ok (Status), "full greedy open");
      S.Open (Small, Config, 8, 91, Status); Assert (E.Is_Ok (Status), "subset greedy open");
      for I of Vocab.Token_Array'[2, 5, 2, 5] loop S.Record_Token (Full, I); S.Record_Token (Small, I); end loop;
      S.Bias (Full, 7, 1.75, Status); S.Bias (Small, 7, 1.75, Status);
      for I in Vocab.Token_Id range 0 .. 7 loop
         if I not in 0 | 2 | 5 | 7 then
            S.Forbid (Full, I);
         end if;
      end loop;
      for Trial in 0 .. 63 loop
         Logits := Fixtures.Sequence (8, Interfaces.Unsigned_64 (Trial + 17), 4.0);
         if Trial = 0 then
            Logits := [others => 1.0];
         end if;
         S.Sample (Full, Logits, Expected, Status); Assert (E.Is_Ok (Status), "full adjusted greedy");
         S.Sample_Allowed (Small, Logits, Allowed, Actual, Status);
         Assert (E.Is_Ok (Status) and then Actual = Expected, "subset changed greedy adjustments or ties");
      end loop;
      S.Forbid_For_Step (Full, 7); S.Forbid_For_Step (Small, 7);
      S.Sample (Full, Logits, Expected, Status);
      S.Sample_Allowed (Small, Logits, Allowed, Actual, Status);
      Assert (E.Is_Ok (Status) and then Actual = Expected, "subset ignored step mask");
      S.Sample_Allowed (Small, Logits, [2, 2], Actual, Status);
      Assert (Status.Code = E.Sampling_Invalid_Configuration, "subset accepted duplicate IDs");
      S.Sample_Allowed (Small, Logits, [8], Actual, Status);
      Assert (Status.Code = E.Sampling_Invalid_Configuration, "subset accepted out-of-range ID");
      S.Sample_Allowed (Small, Logits, [], Actual, Status);
      Assert (Status.Code = E.Sampling_Invalid_Configuration, "subset accepted empty IDs");
      for I of Allowed loop S.Forbid (Small, Vocab.Token_Id (I)); end loop;
      S.Sample_Allowed (Small, Logits, Allowed, Actual, Status);
      Assert (Status.Code = E.Sampling_No_Candidates and then Actual = Vocab.No_Token,
              "subset ignored permanent masks");
      S.Close (Full); S.Close (Small);
      Config.Temperature := 0.5;
      S.Open (Small, Config, 8, 91, Status);
      S.Sample_Allowed (Small, Logits, Allowed, Actual, Status);
      Assert (Status.Code = E.Sampling_Invalid_Configuration, "subset accepted sampled configuration");
      S.Close (Small);
   exception
      when others => S.Close (Full); S.Close (Small); raise;
   end Allowed_Greedy;

   procedure Sampler_Refuses_What_It_Cannot_Sample
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      Config  : S.Configuration;
      Sampler : S.Sampler;
      Status  : E.Error_Info;
      Token   : Vocab.Token_Id;
      Logits  : Logit_Vector := [others => 0.0];
   begin
      --  A temperature that is not a number, and one below zero. Both would
      --  otherwise reach the softmax, where a negative temperature does not
      --  fail: it quietly ranks the least likely token first.
      Config := S.Greedy_Configuration;
      Config.Temperature := -1.0;
      S.Validate (Config, Status);
      Assert (Status.Code = E.Sampling_Invalid_Configuration,
              "a negative temperature was accepted: "
              & E.Error_Code'Image (Status.Code));

      Config.Temperature := 0.8;
      S.Validate (Config, Status);
      Assert (E.Is_Ok (Status),
              "an ordinary temperature was refused: "
              & E.Error_Code'Image (Status.Code));

      --  A vocabulary of nothing has no token to return.
      S.Open (Sampler, S.Greedy_Configuration, 0, 1, Status);
      Assert (Status.Code = E.Sampling_Vocabulary_Mismatch,
              "a sampler opened for an empty vocabulary: "
              & E.Error_Code'Image (Status.Code));
      Assert (not S.Is_Open (Sampler),
              "a refused open left the sampler open");

      --  Sampling from a sampler that was never opened.
      S.Sample (Sampler, Logits, Token, Status);
      Assert (Status.Code = E.Sampling_Invalid_Configuration,
              "an unopened sampler produced a token: "
              & E.Error_Code'Image (Status.Code));
      Assert (Token = Vocab.No_Token,
              "an unopened sampler named a token anyway");

      --  And from one that was opened and then closed, which is the same
      --  state reached the way a caller actually reaches it.
      S.Open (Sampler, S.Greedy_Configuration, Vocabulary, 1, Status);
      Assert (E.Is_Ok (Status), "sampler did not open");
      S.Close (Sampler);

      S.Sample (Sampler, Logits, Token, Status);
      Assert (Status.Code = E.Sampling_Invalid_Configuration,
              "a closed sampler produced a token: "
              & E.Error_Code'Image (Status.Code));

      --  Every candidate forbidden. There is nothing left to choose, and
      --  saying so is better than choosing something forbidden.
      S.Open (Sampler, S.Greedy_Configuration, Vocabulary, 1, Status);
      Assert (E.Is_Ok (Status), "sampler did not reopen");

      Logits := [others => 1.0];
      --  A token is ranked by its own logit where nothing adjusts it, and
      --  by the lowest there is once it is forbidden.
      Assert (S.Ranking_Logit (Sampler, Logits, Vocab.Token_Id (0)) = 1.0,
              "a token was not ranked by its own logit");
      for Token_Index in 0 .. Vocabulary - 1 loop
         S.Forbid (Sampler, Vocab.Token_Id (Token_Index));
      end loop;
      Assert (S.Ranking_Logit (Sampler, Logits, Vocab.Token_Id (0)) < 0.0,
              "a forbidden token was ranked as though it could be drawn");

      S.Sample (Sampler, Logits, Token, Status);
      Assert (Status.Code = E.Sampling_No_Candidates,
              "a sampler with everything forbidden produced a token: "
              & E.Error_Code'Image (Status.Code));
      Assert (Token = Vocab.No_Token,
              "a refused sample named a token anyway");

      --  The same with a temperature, which is a different path through the
      --  sampler: greedy selection scans the mask itself, while sampling
      --  gathers candidates first and has its own reason to find none.
      S.Close (Sampler);
      Config := S.Greedy_Configuration;
      Config.Temperature := 0.8;
      Config.Top_P := 1.0;
      S.Open (Sampler, Config, Vocabulary, 1, Status);
      Assert (E.Is_Ok (Status), "sampling sampler did not open");

      for Token_Index in 0 .. Vocabulary - 1 loop
         S.Forbid (Sampler, Vocab.Token_Id (Token_Index));
      end loop;

      S.Sample (Sampler, Logits, Token, Status);
      Assert (Status.Code = E.Sampling_No_Candidates,
              "sampling with everything forbidden produced a token: "
              & E.Error_Code'Image (Status.Code));
      Assert (Token = Vocab.No_Token,
              "a refused sampling named a token anyway");

      --  With one token left it picks that one, so the refusal above is
      --  about there being nothing rather than about forbidding at all.
      --
      --  Reopened rather than reset: a reset clears the history and reseeds
      --  the generator, and a forbidden token is forbidden ever, which is
      --  what the operation says and what a caller masking a control token
      --  for a whole run depends on.
      S.Close (Sampler);
      S.Open (Sampler, S.Greedy_Configuration, Vocabulary, 1, Status);
      Assert (E.Is_Ok (Status), "sampler did not reopen for the last case");

      for Token_Index in 0 .. Vocabulary - 1 loop
         if Token_Index /= 5 then
            S.Forbid (Sampler, Vocab.Token_Id (Token_Index));
         end if;
      end loop;

      S.Sample (Sampler, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token = 5,
              "the one candidate left was not chosen: "
              & E.Error_Code'Image (Status.Code));

      S.Close (Sampler);
   end Sampler_Refuses_What_It_Cannot_Sample;

   --  Greedy selection picks the maximum and breaks ties towards the lowest
   --  token identifier, without touching the generator.
   procedure Greedy_Selects_Maximum (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Sampler : S.Sampler;
      Status  : E.Error_Info;
      Token   : Vocab.Token_Id;
      Logits  : Logit_Vector := [others => 0.0];
   begin
      S.Open (Sampler, S.Greedy_Configuration, Vocabulary, 12345, Status);
      Assert (E.Is_Ok (Status), "greedy sampler did not open");

      Logits := [0 => 1.0, 1 => 3.0, 2 => 2.0, others => 0.0];
      S.Sample (Sampler, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token = 1,
              "greedy did not select the maximum");

      --  Two equally maximal candidates: the lower identifier wins.
      Logits := [0 => 0.0, 3 => 5.0, 6 => 5.0, others => 0.0];
      S.Sample (Sampler, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token = 3,
              "greedy tie-breaking did not prefer the lower token");

      S.Close (Sampler);
   end Greedy_Selects_Maximum;

   --  Greedy over vocabularies of every shape the walk cuts into steps:
   --  shorter than a step, a step and one over, many steps and a remainder,
   --  with the maximum planted early, late, twice (the earlier wins) and
   --  in the remainder -- against the plain earliest-highest answer. The
   --  wide walk takes sixteen at a time where the processor has it, and a
   --  lane's best compared with the wrong token, or a tail given the wrong
   --  lane, is a different token here.
   procedure Greedy_Agrees_At_Every_Length
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      use type Interfaces.Unsigned_32;

      --  The last two are cut into several blocks, each walked from the
      --  best of those before: a tie across blocks, and a maximum in a
      --  later block than an early high one.
      Lengths : constant array (1 .. 9) of Natural :=
        [1, 15, 16, 17, 63, 1000, 4099, 70_000, 262_144];
      Seed    : Interfaces.Unsigned_32 := 16#1234_5678#;

      function Next return Float is
      begin
         Seed := Seed * 1_664_525 + 1_013_904_223;
         return Float (Interfaces.Shift_Right (Seed, 8)) / 2.0 ** 24 * 20.0
           - 10.0;
      end Next;
   begin
      --  Both walks: the eight-lane one everywhere, the wide one where
      --  this processor has it; told back as the backend told it after.
      for Wide in Boolean loop
         S.Use_Wide_Walks (Wide and then Model_Runner.Platform.Byte_Products);
         for Length of Lengths loop
            for Plant in 0 .. 3 loop
               declare
                  Sampler : S.Sampler;
                  Status  : E.Error_Info;
                  Token   : Vocab.Token_Id;
                  Logits  : N.Real_Array (0 .. N.Element_Count (Length) - 1);
                  Want    : Natural := 0;
               begin
                  for Index in Logits'Range loop
                     Logits (Index) := N.Real (Next);
                  end loop;

                  --  The planted maximum: first, last, twice, or one past
                  --  the last whole step of sixteen.
                  declare
                     Spot : constant Natural :=
                       (case Plant is
                          when 0 => 0,
                          when 1 => Length - 1,
                          when 2 => Length / 3,
                          when others => Natural'Min (Length - 1, (Length / 16) * 16));
                  begin
                     Logits (N.Element_Count (Spot)) := 50.0;
                     if Plant = 2 and then Length > 1 then
                        Logits (N.Element_Count (Length - 1)) := 50.0;
                     end if;
                  end;

                  for Index in Logits'Range loop
                     if Logits (Index) > Logits (N.Element_Count (Want)) then
                        Want := Natural (Index);
                     end if;
                  end loop;

                  S.Open (Sampler, S.Greedy_Configuration, Length, 1, Status);
                  Assert (E.Is_Ok (Status), "greedy sampler did not open");
                  S.Sample (Sampler, Logits, Token, Status);
                  Assert (E.Is_Ok (Status) and then Natural (Token) = Want,
                          "greedy over" & Natural'Image (Length)
                          & " logits chose" & Vocab.Token_Id'Image (Token)
                          & " where the earliest highest is"
                          & Natural'Image (Want));
                  S.Close (Sampler);
               end;
            end loop;
         end loop;
      end loop;

      S.Use_Wide_Walks (Model_Runner.Platform.Byte_Products);
   end Greedy_Agrees_At_Every_Length;

   --  The top-k walk sixteen at a time and one at a time draw the same
   --  tokens with the same probabilities from the same seed, at lengths
   --  that end inside a step and over a whole vocabulary of Gemma 3's
   --  size: the wide screen lets through every token the plain one does,
   --  in the same order, so the kept few and the draw are the same.
   procedure Top_K_Walks_Agree (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Interfaces.Unsigned_32;
      use type N.Real_Array;

      Lengths : constant array (1 .. 5) of Natural :=
        [17, 1000, 4099, 70_000, 262_144];
      Draws   : constant := 5;

      type Token_List is array (1 .. Draws) of Vocab.Token_Id;
      type Real_Access is access N.Real_Array;
      procedure Free is new Ada.Unchecked_Deallocation
        (N.Real_Array, Real_Access);
   begin
      --  Without the wide walk the two arms are one, and would agree for
      --  nothing.
      if not Model_Runner.Platform.Byte_Products then
         Ada.Text_IO.Put_Line
           (Ada.Text_IO.Standard_Error,
            "note: this processor has no byte dot product; the top-k walks "
            & "have no second arm to compare here");
         return;
      end if;

      for Length of Lengths loop
         declare
            Seed    : Interfaces.Unsigned_32 := 16#BEEF_0001#;
            Logits  : Real_Access :=
              new N.Real_Array (0 .. N.Element_Count (Length) - 1);
            Taken   : array (Boolean) of Token_List;
            Chances : array (Boolean) of Real_Access;
         begin
            for Index in Logits'Range loop
               Seed := Seed * 1_664_525 + 1_013_904_223;
               Logits (Index) :=
                 N.Real (Interfaces.Shift_Right (Seed, 8)) / 2.0 ** 24
                 * 12.0 - 6.0;
            end loop;

            for Wide in Boolean loop
               S.Use_Wide_Walks (Wide and then Model_Runner.Platform.Byte_Products);
               Chances (Wide) := new N.Real_Array (Logits'Range);
               declare
                  Sampler : S.Sampler;
                  Config  : S.Configuration;
                  Status  : E.Error_Info;
               begin
                  S.Open (Sampler, Config, Length, 99, Status);
                  Assert (E.Is_Ok (Status), "the sampler did not open");
                  for Draw in 1 .. Draws loop
                     S.Sample (Sampler, Logits.all, Taken (Wide) (Draw), Status,
                               Probs => Chances (Wide));
                     Assert (E.Is_Ok (Status), "a draw failed");
                  end loop;
                  S.Close (Sampler);
               end;
            end loop;

            S.Use_Wide_Walks (Model_Runner.Platform.Byte_Products);

            Assert (Taken (False) = Taken (True),
                    "the wide and plain top-k walks drew different tokens over"
                    & Natural'Image (Length) & " logits");
            Assert (Chances (False).all = Chances (True).all,
                    "the wide and plain top-k walks gave different chances over"
                    & Natural'Image (Length) & " logits");

            Free (Logits);
            Free (Chances (False));
            Free (Chances (True));
         end;
      end loop;
   end Top_K_Walks_Agree;

   --  Greedy mode must not consume random state, so two samplers with
   --  different seeds agree exactly.
   procedure Greedy_Ignores_Entropy (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      First, Second : S.Sampler;
      Status        : E.Error_Info;
      Left, Right   : Vocab.Token_Id;
      Logits        : constant Logit_Vector :=
        [0 => 0.5, 1 => 0.25, 2 => 4.0, 3 => 1.0, others => 0.0];
   begin
      S.Open (First, S.Greedy_Configuration, Vocabulary, 1, Status);
      Assert (E.Is_Ok (Status), "first sampler did not open");
      S.Open (Second, S.Greedy_Configuration, Vocabulary, 999_999, Status);
      Assert (E.Is_Ok (Status), "second sampler did not open");

      for Step in 1 .. 8 loop
         S.Sample (First, Logits, Left, Status);
         Assert (E.Is_Ok (Status), "first sample failed");
         S.Sample (Second, Logits, Right, Status);
         Assert (E.Is_Ok (Status), "second sample failed");
         Assert (Left = Right,
                 "greedy selection depended on the seed at step"
                 & Integer'Image (Step));
         Assert (Left = 2,
                 "greedy selection did not take the highest logit:"
                 & Vocab.Token_Id'Image (Left));
      end loop;

      S.Close (First);
      S.Close (Second);

      --  A grammar's shortcut -- draw unmasked, redraw masked on a refusal
      --  -- is only the masked draw where no filter reads what is in the
      --  distribution: greedily, or with every such filter off.
      declare
         Plain : S.Configuration := S.Greedy_Configuration;
      begin
         Assert (S.Masking_Commutes (S.Greedy_Configuration), "greedy was said not to commute with a mask");
         Plain.Temperature := 0.8;
         Assert (S.Masking_Commutes (Plain), "a filterless sampled draw was said not to commute with a mask");
         Assert (not S.Masking_Commutes (S.Configuration'(others => <>)),
                 "the default filters were said to commute with a mask");
         Plain.Top_K := 40;
         Assert (not S.Masking_Commutes (Plain), "top-k was said to commute with a mask");
         Plain.Top_K := 0;
         Plain.Min_P := 0.05;
         Assert (not S.Masking_Commutes (Plain), "min-p was said to commute with a mask");
         Plain.Min_P := 0.0;
         Plain.Dynatemp_Range := 0.5;
         Assert (not S.Masking_Commutes (Plain), "a dynamic temperature was said to commute with a mask");
      end;
   end Greedy_Ignores_Entropy;

   --  A fixed seed reproduces the same token sequence exactly.
   procedure Fixed_Seed_Reproduces (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Config : constant S.Configuration :=
        (Temperature => 1.0, Top_K => 0, Top_P => 1.0, Min_P => 0.0,
         Repeat_Penalty => 1.0, Repeat_Window => 0,
         others => <>);
      Logits : constant Logit_Vector :=
        [0 => 0.1, 1 => 0.9, 2 => 0.4, 3 => 0.7,
         4 => 0.2, 5 => 0.6, 6 => 0.3, 7 => 0.8];
      Runs   : array (1 .. 2, 1 .. 24) of Vocab.Token_Id :=
        [others => [others => 0]];

      --  Recorded from this build, and identical on any host that runs the
      --  same arithmetic on the same seed.
      Expected : constant array (1 .. 24) of Vocab.Token_Id :=
        [1, 1, 6, 3, 4, 7, 5, 2, 7, 1, 1, 3, 1, 3, 1, 6, 6, 1, 0, 4, 1, 3,
         0, 2];
   begin
      for Attempt in 1 .. 2 loop
         declare
            Sampler : S.Sampler;
            Status  : E.Error_Info;
            Token   : Vocab.Token_Id;
         begin
            S.Open (Sampler, Config, Vocabulary, 16#DEAD_BEEF#, Status);
            Assert (E.Is_Ok (Status), "sampler did not open");

            for Step in 1 .. 24 loop
               S.Sample (Sampler, Logits, Token, Status);
               Assert (E.Is_Ok (Status), "sample failed");
               Runs (Attempt, Step) := Token;
            end loop;

            S.Close (Sampler);
         end;
      end loop;

      for Step in 1 .. 24 loop
         --  The same run twice says the generator is deterministic within a
         --  build. What it cannot say is that the stream is the same
         --  elsewhere, and the specification claims exactly that: xoshiro256++
         --  was chosen because it "produces the same stream on every host".
         --  So the tokens are written down. This suite runs on Linux, macOS
         --  and Windows, and a host that disagreed would say so here.
         --
         --  The pipeline order decides which token a stream position becomes,
         --  and the specification says changing that order changes the answer
         --  for a given seed. So this fails for two different reasons: the
         --  generator drifting, or the pipeline being reordered. Both are
         --  changes to a published behaviour and both should be deliberate.
         Assert (Runs (1, Step) = Expected (Step),
                 "step" & Natural'Image (Step) & " produced token"
                 & Vocab.Token_Id'Image (Runs (1, Step))
                 & " where this build has always produced"
                 & Vocab.Token_Id'Image (Expected (Step)));

         Assert (Runs (1, Step) = Runs (2, Step),
                 "fixed seed did not reproduce step" & Integer'Image (Step));
      end loop;
   end Fixed_Seed_Reproduces;

   --  Which tokens a sampler draws, Draws times from one seed: what the
   --  restricting tests read, each beside an unfiltered control that does
   --  reach the candidates the filter is meant to drop -- without it, a
   --  tail too improbable to be drawn at all passes for a filter.
   type Seen_Tokens is array (Vocab.Token_Id range 0 .. Vocabulary - 1)
     of Boolean;

   function Drawn
     (Config : S.Configuration;
      Logits : Logit_Vector;
      Draws  : Positive := 256) return Seen_Tokens
   is
      Sampler : S.Sampler;
      Status  : E.Error_Info;
      Token   : Vocab.Token_Id;
      Seen    : Seen_Tokens := [others => False];
   begin
      S.Open (Sampler, Config, Vocabulary, 7, Status);
      Assert (E.Is_Ok (Status), "sampler did not open");
      for Step in 1 .. Draws loop
         S.Sample (Sampler, Logits, Token, Status);
         Assert (E.Is_Ok (Status), "sample failed");
         Seen (Token) := True;
      end loop;
      S.Close (Sampler);
      return Seen;
   end Drawn;

   --  Whether any token outside Kept was drawn.
   function Outside (Seen : Seen_Tokens; Kept : Seen_Tokens) return Boolean
   is (for some Token in Seen'Range => Seen (Token) and then not Kept (Token));

   --  Top-k restricts selection to the k highest-scoring candidates.
   procedure Top_K_Restricts (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Config : constant S.Configuration :=
        (Temperature => 1.0, Top_K => 2, Top_P => 1.0, Min_P => 0.0,
         Repeat_Penalty => 1.0, Repeat_Window => 0,
         others => <>);
      --  The six others carry most of the mass unfiltered.
      Logits : constant Logit_Vector :=
        [2 => 1.0, 5 => 0.9, others => 0.5];
      Kept : constant Seen_Tokens := [2 | 5 => True, others => False];
      Seen : constant Seen_Tokens := Drawn (Config, Logits);
      Free : S.Configuration := Config;
   begin
      Assert (not Outside (Seen, Kept),
              "top-k admitted a candidate outside the two highest");
      Assert (Seen (2) and then Seen (5),
              "top-k never drew one of the two it keeps");
      Free.Top_K := 0;
      Assert (Outside (Drawn (Free, Logits), Kept),
              "unfiltered, the draws never left the two highest: the "
              & "test cannot tell a filter from none");
   end Top_K_Restricts;

   --  Top-p keeps the smallest set of candidates whose probability reaches
   --  the threshold, and keeps the one that crosses it.
   --
   --  This was the option nothing checked. Top-k and minimum-p each had a
   --  test of what they do; top-p was set below one in exactly two places,
   --  once at zero to prove it is refused and once at a random value in a
   --  test that asserts only that some usable token comes back. A build in
   --  which top-p did nothing at all passed the suite.
   --
   --  The logits are the natural logarithms of one half, one quarter and two
   --  eighths, so the probabilities are known rather than measured, and the
   --  three thresholds below fall either side of each boundary: 0.4 is
   --  reached by the first candidate alone, 0.6 needs the second, and 0.9 is
   --  not reached until the fourth.
   --
   --  What this does not settle is a threshold that falls exactly on a
   --  cumulative sum, where reaching it and passing it part company. Writing
   --  that would mean asking two floating-point sums to be equal, and the
   --  answer would turn on the last bit of a logarithm rather than on the
   --  rule; the three cases here each survive a change of the comparison at
   --  that one point, and that is the honest extent of them.
   procedure Top_P_Restricts (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Logits : constant Logit_Vector :=
        [0 => 0.0, 1 => -0.693_147_2, 2 => -1.386_294_4, 3 => -1.386_294_4,
         4 => -50.0, 5 => -50.0, 6 => -50.0, 7 => -50.0];

      --  Draw many times under one threshold and report what was admitted.
      procedure Admitted
        (Threshold : N.Real;
         Highest   : out Vocab.Token_Id;
         Saw_Second : out Boolean)
      is
         Config : constant S.Configuration :=
           (Temperature => 1.0, Top_K => 0, Top_P => Threshold, Min_P => 0.0,
            Repeat_Penalty => 1.0, Repeat_Window => 0,
            others => <>);
         Sampler : S.Sampler;
         Status  : E.Error_Info;
         Token   : Vocab.Token_Id;
      begin
         Highest := 0;
         Saw_Second := False;

         S.Open (Sampler, Config, Vocabulary, 7, Status);
         Assert (E.Is_Ok (Status), "sampler did not open");

         for Step in 1 .. 256 loop
            S.Sample (Sampler, Logits, Token, Status);
            Assert (E.Is_Ok (Status), "sample failed");
            if Token > Highest then
               Highest := Token;
            end if;
            if Token = 1 then
               Saw_Second := True;
            end if;
         end loop;

         S.Close (Sampler);
      end Admitted;

      Highest : Vocab.Token_Id;
      Second  : Boolean;
   begin
      --  Half is already four tenths, so nothing joins the most probable
      --  candidate. A reader that dropped the crossing candidate instead of
      --  keeping it would have nothing left to sample from here.
      Admitted (0.4, Highest, Second);
      Assert (Highest = 0,
              "top-p at four tenths admitted more than the most probable"
              & " candidate: token" & Vocab.Token_Id'Image (Highest));

      --  Six tenths needs the second, and stops there: three quarters is
      --  past the threshold, so the third never enters.
      Admitted (0.6, Highest, Second);
      Assert (Highest = 1,
              "top-p at six tenths admitted a candidate past the one that"
              & " reached it: token" & Vocab.Token_Id'Image (Highest));
      Assert (Second,
              "top-p at six tenths never admitted the candidate that reaches"
              & " it in two hundred and fifty-six draws");

      --  Nine tenths is not reached until the last of the four, so all four
      --  are in. Without this a build that kept only ever two would pass the
      --  two checks above.
      Admitted (0.9, Highest, Second);
      Assert (Highest = 3,
              "top-p at nine tenths kept fewer candidates than reaching it"
              & " requires: highest admitted was token"
              & Vocab.Token_Id'Image (Highest));
   end Top_P_Restricts;

   --  Minimum-p drops candidates far below the most probable one.
   procedure Min_P_Restricts (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Config : constant S.Configuration :=
        (Temperature => 1.0, Top_K => 0, Top_P => 1.0, Min_P => 0.5,
         Repeat_Penalty => 1.0, Repeat_Window => 0,
         others => <>);
      --  The others at e^-1 of the most probable, under half of it; the
      --  second at e^-0.1, over.
      Logits : constant Logit_Vector :=
        [0 => 5.0, 1 => 4.9, others => 4.0];
      Kept : constant Seen_Tokens := [0 | 1 => True, others => False];
      Seen : constant Seen_Tokens := Drawn (Config, Logits);
      Free : S.Configuration := Config;
   begin
      Assert (not Outside (Seen, Kept),
              "min-p admitted a candidate under half the most probable");
      Assert (Seen (0) and then Seen (1),
              "min-p never drew one of the two it keeps");
      Free.Min_P := 0.0;
      Assert (Outside (Drawn (Free, Logits), Kept),
              "unfiltered, the draws never left the two most probable: the "
              & "test cannot tell a filter from none");
   end Min_P_Restricts;

   --  Top-a drops candidates below the square of the most probable, so where
   --  the model is confident the cut is tight enough to keep only the peak.
   procedure Top_A_Restricts (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Config : constant S.Configuration :=
        (Temperature => 1.0, Top_K => 0, Top_P => 1.0, Top_A => 0.5,
         Repeat_Penalty => 1.0, Repeat_Window => 0,
         others => <>);
      --  Four to one: the peak at 0.8, the second at 0.2, under half of
      --  0.8 squared.
      Logits : constant Logit_Vector :=
        [0 => 8.0, 1 => 8.0 - 1.386_294_4, others => -20.0];
      Kept : constant Seen_Tokens := [0 => True, others => False];
      Seen : constant Seen_Tokens := Drawn (Config, Logits);
      Free : S.Configuration := Config;
   begin
      Assert (not Outside (Seen, Kept),
              "top-a admitted a candidate under its cut");
      Free.Top_A := 0.0;
      Assert (Outside (Drawn (Free, Logits), Kept),
              "unfiltered, the second candidate was never drawn: the test "
              & "cannot tell a filter from none");
   end Top_A_Restricts;

   --  A repetition penalty pushes a recently produced token down.
   procedure Repetition_Penalty_Applies
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Config : constant S.Configuration :=
        (Temperature => 0.01, Top_K => 0, Top_P => 1.0, Min_P => 0.0,
         Repeat_Penalty => 10.0, Repeat_Window => 8,
         others => <>);
      Logits : constant Logit_Vector :=
        [0 => 4.0, 1 => 3.0, others => -10.0];
      Sampler : S.Sampler;
      Status  : E.Error_Info;
      Token   : Vocab.Token_Id;
   begin
      S.Open (Sampler, Config, Vocabulary, 11, Status);
      Assert (E.Is_Ok (Status), "sampler did not open");

      S.Sample (Sampler, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token = 0,
              "the highest logit was not selected first");

      --  After recording token 0, its logit is divided by the penalty and
      --  token 1 becomes the most probable.
      S.Record_Token (Sampler, 0);
      S.Sample (Sampler, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token = 1,
              "the repetition penalty did not demote the repeated token");

      S.Close (Sampler);
   end Repetition_Penalty_Applies;

   --  A token that has left the window is penalized no longer, and a reset
   --  empties the window whole.
   --
   --  The window is asked about through a mask over the vocabulary now,
   --  kept in step with the sorted window as tokens enter and leave it,
   --  and a mask that was set and never cleared would go on penalizing a
   --  token the window forgot. Two entries wide, so that the third token
   --  recorded pushes the first out; greedy, so the answer is the logit
   --  and nothing else.
   procedure A_Token_Leaving_The_Window_Is_Penalized_No_Longer
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Config : S.Configuration := S.Greedy_Configuration;
      Logits : constant Logit_Vector :=
        [0 => 4.0, 1 => 3.0, 2 => 2.0, 3 => 1.0, others => -10.0];
      Sampler : S.Sampler;
      Status  : E.Error_Info;
      Token   : Vocab.Token_Id;
   begin
      Config.Repeat_Penalty := 10.0;
      Config.Repeat_Window := 2;

      S.Open (Sampler, Config, Vocabulary, 11, Status);
      Assert (E.Is_Ok (Status), "sampler did not open");

      S.Sample (Sampler, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token = 0,
              "the highest logit was not selected first");

      --  Token 0 in the window: token 1 wins.
      S.Record_Token (Sampler, 0);
      S.Sample (Sampler, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token = 1,
              "the repeated token was not demoted");

      --  Tokens 1 and 2 recorded after it: the window is two wide, so
      --  token 0 has left it and wins again, while 1 and 2 are held down.
      S.Record_Token (Sampler, 1);
      S.Record_Token (Sampler, 2);
      S.Sample (Sampler, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token = 0,
              "a token that left the window was still penalized: chose"
              & Vocab.Token_Id'Image (Token));

      --  And with 0 back in the window beside 2, token 3 is the best of
      --  what is not: 1 left when 0 came back.
      S.Record_Token (Sampler, 0);
      S.Sample (Sampler, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token = 1,
              "the window did not move on: chose"
              & Vocab.Token_Id'Image (Token));

      --  A reset forgets everything at once.
      S.Reset (Sampler);
      S.Sample (Sampler, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token = 0,
              "a reset did not empty the window: chose"
              & Vocab.Token_Id'Image (Token));

      S.Close (Sampler);
   end A_Token_Leaving_The_Window_Is_Penalized_No_Longer;

   --  Presence subtracts once however often; frequency subtracts every time.
   --
   --  The two are told apart by counting. A token said twice must be pushed
   --  down twice as far by a frequency penalty and no further by a presence
   --  one, which is the whole difference between them and the only thing that
   --  can go wrong in a way the compiler will not catch.
   procedure Frequency_And_Presence_Differ
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      --  Half a point apart, so one subtraction of one point flips them and
      --  a second changes nothing that the first did not.
      Logits : constant Logit_Vector :=
        [0 => 2.0, 1 => 1.5, others => -10.0];

      Sampler : S.Sampler;
      Status  : E.Error_Info;
      Token   : Vocab.Token_Id;

      procedure Say_Zero_Twice (Config : S.Configuration; Expect : Vocab.Token_Id;
                                What : String) is
      begin
         S.Open (Sampler, Config, Vocabulary, 11, Status);
         Assert (E.Is_Ok (Status), "sampler did not open for " & What);

         S.Record_Token (Sampler, 0);
         S.Record_Token (Sampler, 0);
         S.Sample (Sampler, Logits, Token, Status);

         Assert (E.Is_Ok (Status) and then Token = Expect,
                 What & " selected" & Vocab.Token_Id'Image (Token)
                 & " rather than" & Vocab.Token_Id'Image (Expect));
         S.Close (Sampler);
      end Say_Zero_Twice;
   begin
      --  Presence, once: token 0 falls to 1.4 and token 1 wins.
      Say_Zero_Twice
        ((Temperature => 0.01, Top_K => 0, Top_P => 1.0, Min_P => 0.0,
          Repeat_Penalty => 1.0, Repeat_Window => 8,
          Presence_Penalty => 0.6, others => <>),
         1, "a presence penalty");

      --  Presence again, larger than one repetition but applied only once:
      --  it is subtracted a single time whatever the count, so a penalty of
      --  0.4 leaves token 0 at 1.6 and it still wins.
      Say_Zero_Twice
        ((Temperature => 0.01, Top_K => 0, Top_P => 1.0, Min_P => 0.0,
          Repeat_Penalty => 1.0, Repeat_Window => 8,
          Presence_Penalty => 0.4, others => <>),
         0, "a presence penalty below the gap");

      --  Frequency, twice: the same 0.4 is subtracted once per occurrence,
      --  so token 0 falls to 1.2 and loses. This is the case that separates
      --  the two, and it fails if the count is treated as a flag.
      Say_Zero_Twice
        ((Temperature => 0.01, Top_K => 0, Top_P => 1.0, Min_P => 0.0,
          Repeat_Penalty => 1.0, Repeat_Window => 8,
          Frequency_Penalty => 0.4, others => <>),
         1, "a frequency penalty counted twice");

      --  And a token never said is untouched by either.
      Say_Zero_Twice
        ((Temperature => 0.01, Top_K => 0, Top_P => 1.0, Min_P => 0.0,
          Repeat_Penalty => 1.0, Repeat_Window => 8,
          Frequency_Penalty => 5.0, Presence_Penalty => 5.0,
          others => <>),
         1, "penalties that spare an unsaid token");
   end Frequency_And_Presence_Differ;

   --  A penalty large enough to make every logit infinite is refused.
   procedure Penalty_Range_Rejected
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Status : E.Error_Info;
   begin
      S.Validate
        ((Temperature => 1.0, Top_K => 0, Top_P => 1.0, Min_P => 0.0,
          Repeat_Penalty => 1.0, Repeat_Window => 8,
          Frequency_Penalty => 1.0E6, others => <>), Status);
      Assert (E.Is_Error (Status), "an enormous frequency penalty was accepted");

      S.Validate
        ((Temperature => 1.0, Top_K => 0, Top_P => 1.0, Min_P => 0.0,
          Repeat_Penalty => 1.0, Repeat_Window => 8,
          Presence_Penalty => -1.0E6, others => <>), Status);
      Assert (E.Is_Error (Status), "an enormous presence penalty was accepted");

      --  A negative value of ordinary size is meaningful: it encourages
      --  repetition rather than discouraging it, and is accepted.
      S.Validate
        ((Temperature => 1.0, Top_K => 0, Top_P => 1.0, Min_P => 0.0,
          Repeat_Penalty => 1.0, Repeat_Window => 8,
          Frequency_Penalty => -0.5, others => <>), Status);
      Assert (E.Is_Ok (Status), "a negative frequency penalty was refused");
   end Penalty_Range_Rejected;

   --  Non-finite logits and impossible configurations are rejected.
   procedure Invalid_Inputs_Rejected
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Sampler : S.Sampler;
      Status  : E.Error_Info;
      Token   : Vocab.Token_Id;
      Logits  : Logit_Vector := [others => 1.0];
      Broken  : S.Configuration;

      procedure Rejects
        (Config : S.Configuration; Field : String; Why : String)
      is
      begin
         S.Validate (Config, Status);
         Assert (Status.Code = E.Sampling_Invalid_Configuration
                 and then E.Text_Of (Status, "field") = Field,
                 "an invalid sampling setting was accepted: " & Why);
      end Rejects;
   begin
      Broken := S.Greedy_Configuration;
      Broken.Top_P := 0.0;
      S.Validate (Broken, Status);
      Assert (Status.Code = E.Sampling_Invalid_Configuration,
              "top_p of zero was accepted");

      Broken := S.Greedy_Configuration;
      Broken.Min_P := 2.0;
      S.Validate (Broken, Status);
      Assert (Status.Code = E.Sampling_Invalid_Configuration,
              "min_p above one was accepted");

      Broken := S.Greedy_Configuration;
      Broken.Repeat_Penalty := 0.0;
      S.Validate (Broken, Status);
      Assert (Status.Code = E.Sampling_Invalid_Configuration,
              "a zero repetition penalty was accepted");

      Broken := S.Greedy_Configuration;
      Broken.Dynatemp_Range := -1.0;
      Rejects (Broken, "dynatemp_range", "negative dynamic-temperature range");
      Broken := S.Greedy_Configuration;
      Broken.Dynatemp_Exponent := 0.0;
      Rejects (Broken, "dynatemp_exponent", "zero dynamic-temperature exponent");
      Broken := S.Greedy_Configuration;
      Broken.Top_A := 2.0;
      Rejects (Broken, "top_a", "top-a above one");
      Broken := S.Greedy_Configuration;
      Broken.Typical_P := 0.0;
      Rejects (Broken, "typical_p", "typical-p of zero");
      Broken := S.Greedy_Configuration;
      Broken.Tail_Free := 0.0;
      Rejects (Broken, "tail_free", "tail-free of zero");
      Broken := S.Greedy_Configuration;
      Broken.XTC_Probability := 2.0;
      Rejects (Broken, "xtc_probability", "XTC probability above one");
      Broken := S.Greedy_Configuration;
      Broken.XTC_Threshold := 0.0;
      Rejects (Broken, "xtc_threshold", "XTC threshold of zero");
      Broken := S.Greedy_Configuration;
      Broken.DRY_Multiplier := -1.0;
      Rejects (Broken, "dry_multiplier", "negative DRY multiplier");
      Broken := S.Greedy_Configuration;
      Broken.DRY_Base := 1.0;
      Rejects (Broken, "dry_base", "DRY base that cannot grow");
      Broken := S.Greedy_Configuration;
      Broken.Mirostat := 3;
      Rejects (Broken, "mirostat", "an unknown mirostat version");
      Broken := S.Greedy_Configuration;
      Broken.Mirostat_Tau := 0.0;
      Rejects (Broken, "mirostat_tau", "zero mirostat target");
      Broken := S.Greedy_Configuration;
      Broken.Mirostat_Eta := 0.0;
      Rejects (Broken, "mirostat_eta", "zero mirostat learning rate");
      Broken := S.Greedy_Configuration;
      Broken.Temperature := 1.0;
      Broken.Mirostat := 1;
      Broken.Top_K := 2;
      Rejects (Broken, "mirostat", "mirostat combined with a truncation filter");

      declare
         Report : S.Explanation;
      begin
         S.Explain (Sampler, Logits, Vocab.No_Token, 2, Report, Status);
         Assert (Status.Code = E.Sampling_Invalid_Configuration,
                 "an unopened sampler explained a distribution");
      end;

      S.Open (Sampler, S.Greedy_Configuration, Vocabulary, 1, Status);
      Assert (E.Is_Ok (Status), "sampler did not open");

      --  This test manufactures the values a hostile model file could carry
      --  and checks they are refused. Storing and passing them is the point,
      --  so validity checking is suppressed here for the same reason the
      --  engine suppresses it where it inspects them: the check fires on the
      --  read, before anything can decide the value is unacceptable.
      declare
         pragma Suppress (Validity_Check);
         Report : S.Explanation;
      begin
         Logits (2) := N.From_Bits (16#7FC0_0000#);
         S.Sample (Sampler, Logits, Token, Status);
         Assert (Status.Code = E.Sampling_Non_Finite_Logit,
                 "a NaN logit was accepted");
         S.Sample_Allowed (Sampler, Logits, [2], Token, Status);
         Assert (Status.Code = E.Sampling_Non_Finite_Logit,
                 "a NaN allowed logit was accepted");
         S.Explain (Sampler, Logits, 0, 2, Report, Status);
         Assert (Status.Code = E.Sampling_Non_Finite_Logit,
                 "a NaN logit was explained");

         Logits (2) := N.From_Bits (16#7F80_0000#);
         S.Sample (Sampler, Logits, Token, Status);
         Assert (Status.Code = E.Sampling_Non_Finite_Logit,
                 "an infinite logit was accepted");

         Logits (2) := 1.0;
      end;

      declare
         Wrong : constant N.Real_Array (0 .. 2) := [others => 0.0];
         Report : S.Explanation;
      begin
         S.Sample (Sampler, Wrong, Token, Status);
         Assert (Status.Code = E.Sampling_Vocabulary_Mismatch,
                 "a wrongly sized logit vector was accepted");
         S.Sample_Allowed (Sampler, Wrong, [0], Token, Status);
         Assert (Status.Code = E.Sampling_Vocabulary_Mismatch,
                 "allowed sampling accepted a wrongly sized logit vector");
         S.Explain (Sampler, Wrong, 0, 2, Report, Status);
         Assert (Status.Code = E.Sampling_Vocabulary_Mismatch,
                 "a wrongly sized logit vector was explained");
      end;

      S.Close (Sampler);

      declare
         Big : S.Sampler;
      begin
         S.Open (Big, S.Greedy_Configuration, S.Max_Biases + 1, 1, Status);
         Assert (E.Is_Ok (Status), "the bias-capacity sampler did not open");
         for Index in 0 .. S.Max_Biases - 1 loop
            S.Bias (Big, Vocab.Token_Id (Index), 0.1, Status);
            Assert (E.Is_Ok (Status), "a bias below capacity was refused");
         end loop;
         S.Bias (Big, Vocab.Token_Id (S.Max_Biases), 0.1, Status);
         Assert (Status.Code = E.Sampling_Invalid_Configuration,
                 "more biases than the bounded table holds were accepted");
         S.Close (Big);
      exception
         when others =>
            S.Close (Big);
            raise;
      end;

      --  Mirostat keeps temperature in the early pass. With a dynamic band
      --  as well, that pass reads the whole distribution's uncertainty.
      Broken := S.Greedy_Configuration;
      Broken.Temperature := 1.0;
      Broken.Dynatemp_Range := 0.5;
      Broken.Dynatemp_Exponent := 2.0;
      Broken.Mirostat := 1;
      S.Open (Sampler, Broken, Vocabulary, 7, Status);
      Assert (E.Is_Ok (Status), "the dynamic mirostat sampler did not open");
      Logits := [0 => 3.0, 1 => 2.0, 2 => 1.0, others => -1.0];
      S.Sample (Sampler, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token /= Vocab.No_Token,
              "dynamic mirostat did not produce a token");
      S.Close (Sampler);

      Broken := S.Greedy_Configuration;
      Broken.Temperature := 1.0;
      Broken.Top_K := 2;
      S.Open (Sampler, Broken, Vocabulary, 9, Status);
      Assert (E.Is_Ok (Status), "the small top-k sampler did not open");
      S.Sample (Sampler, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token in 0 | 1,
              "small top-k selected outside the two leaders");
      S.Close (Sampler);
   end Invalid_Inputs_Rejected;

   --  Stop strings match across a boundary and the longest wins at the
   --  earliest position.
   procedure Stop_Strings_Match (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Set    : Stop.Set;
      Status : E.Error_Info;
      First  : Natural;
      Length : Natural;
   begin
      Stop.Open (Set);

      --  A token that is not a token. Stop conditions come from the command
      --  line, and a negative identifier compared against generated tokens
      --  would simply never match, which looks like a stop condition that
      --  was accepted and then ignored.
      Stop.Add_Token (Set, -1, Status);
      Assert (Status.Code = E.Tokenizer_Invalid_Token_Id,
              "a negative stop token was accepted: "
              & E.Error_Code'Image (Status.Code));

      Stop.Add_Token (Set, 0, Status);
      Assert (E.Is_Ok (Status),
              "token zero was refused as a stop token: "
              & E.Error_Code'Image (Status.Code));

      Stop.Add_String (Set, "END", Status);
      Assert (E.Is_Ok (Status), "adding a stop string failed");
      Stop.Add_String (Set, "ENDING", Status);
      Assert (E.Is_Ok (Status), "adding an overlapping stop string failed");

      Assert (Stop.Longest_String (Set) = 6, "longest stop string is wrong");

      Stop.Scan (Set, "abc", First, Length);
      Assert (First = 0, "a match was reported where there is none");

      --  Both stop strings start here; the longest must win.
      Stop.Scan (Set, "xxENDINGyy", First, Length);
      Assert (First = 3 and then Length = 6,
              "overlapping stop strings did not resolve to the longest");

      --  Only the short one fits.
      Stop.Scan (Set, "xxENDyy", First, Length);
      Assert (First = 3 and then Length = 3,
              "the short stop string was not matched");

      --  The earliest position wins even when a later match is longer.
      Stop.Scan (Set, "aENDbENDING", First, Length);
      Assert (First = 2 and then Length = 3,
              "a later match was preferred over an earlier one");

      --  A copy holds the same, and extending it leaves the set it came
      --  from as it was: /work stops at a tool answer's opener, the
      --  session's own conversation does not.
      declare
         Wider : Stop.Set;
      begin
         Stop.Copy (Set, Wider);
         Stop.Add_String (Wider, "<tool_response>", Status);
         Assert (E.Is_Ok (Status) and then Stop.Token_Count (Wider) = Stop.Token_Count (Set)
                 and then Stop.Is_Stop_Token (Wider, 0)
                 and then Stop.String_Count (Wider) = Stop.String_Count (Set) + 1
                 and then Stop.String_Count (Set) = 2,
                 "a copied stop set did not hold the same, or extending it changed the first");
         Stop.Scan (Wider, "xxENDINGyy", First, Length);
         Assert (First = 3 and then Length = 6, "a copy's strings did not match as the first's");
         Stop.Scan (Wider, "a call" & ASCII.LF & "<tool_response>", First, Length);
         Assert (First = 8 and then Length = 15, "a copy's added string did not match");
         Stop.Scan (Set, "a call" & ASCII.LF & "<tool_response>", First, Length);
         Assert (First = 0, "the set copied from matched the copy's added string");
      end;

      Stop.Close (Set);
   end Stop_Strings_Match;

   --  Stop-set bounds are enforced.
   procedure Stop_Bounds_Enforced (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Set    : Stop.Set;
      Status : E.Error_Info;
      Bounds : Model_Runner.Limits.Session_Limits :=
        Model_Runner.Limits.Default_Session_Limits;
   begin
      Bounds.Max_Stop_Strings := 1;
      Bounds.Max_Stop_String_Bytes := 4;
      Stop.Open (Set, Bounds);

      Stop.Add_String (Set, "", Status);
      Assert (E.Is_Error (Status), "an empty stop string was accepted");

      Stop.Add_String (Set, "abcde", Status);
      Assert (E.Is_Error (Status), "an oversized stop string was accepted");

      Stop.Add_String (Set, "abc", Status);
      Assert (E.Is_Ok (Status), "a legal stop string was rejected");

      Stop.Add_String (Set, "def", Status);
      Assert (E.Is_Error (Status), "the stop-string count bound was not applied");

      Stop.Close (Set);
   end Stop_Bounds_Enforced;

   --  A ChatML-style template renders exactly, including the generation
   --  prompt and the whitespace-control markers.
   procedure Template_Renders_Exactly
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Source : constant String :=
        "{% for message in messages %}"
        & "{{ '<|im_start|>' + message['role'] + '\n' + message['content']"
        & " + '<|im_end|>' + '\n' }}"
        & "{% endfor %}"
        & "{% if add_generation_prompt %}{{ '<|im_start|>assistant\n' }}"
        & "{% endif %}";

      Item     : Tmpl.Compiled;
      Messages : Conv.History;
      Status   : E.Error_Info;
      Target   : String (1 .. 1024);
      Last     : Natural;
   begin
      Tmpl.Compile (Item, Source, Status => Status);
      Assert (E.Is_Ok (Status),
              "template did not compile: " & E.Error_Code'Image (Status.Code));
      Assert (Tmpl.Is_Compiled (Item), "template not marked compiled");

      Conv.Open (Messages, Status => Status);
      Assert (E.Is_Ok (Status), "history did not open");
      Conv.Append (Messages, Conv.System_Role, "be brief", Status);
      Assert (E.Is_Ok (Status), "system message rejected");
      Conv.Append (Messages, Conv.User_Role, "hello", Status);
      Assert (E.Is_Ok (Status), "user message rejected");

      Tmpl.Render (Item, Messages, "<s>", "</s>", True, Target, Last, Status);
      Assert (E.Is_Ok (Status),
              "render failed: " & E.Error_Code'Image (Status.Code));

      declare
         Expected : constant String :=
           "<|im_start|>system" & ASCII.LF & "be brief<|im_end|>" & ASCII.LF
           & "<|im_start|>user" & ASCII.LF & "hello<|im_end|>" & ASCII.LF
           & "<|im_start|>assistant" & ASCII.LF;
      begin
         Assert (Target (1 .. Last) = Expected,
                 "rendered """ & Target (1 .. Last) & """");
      end;

      --  Without the generation prompt the trailing marker disappears.
      Tmpl.Render (Item, Messages, "<s>", "</s>", False, Target, Last, Status);
      Assert (E.Is_Ok (Status), "second render failed");
      Assert (Model_Runner.Text.Ends_With
                (Target (1 .. Last), "<|im_end|>" & ASCII.LF),
              "output did not end with the last message marker");
      Assert (not Model_Runner.Text.Ends_With
                    (Target (1 .. Last), "assistant" & ASCII.LF),
              "the generation prompt was emitted when not requested");

      Conv.Close (Messages);
      Tmpl.Close (Item);
   end Template_Renders_Exactly;

   --  Conditionals, elif, else, loop.last and whitespace control all work.
   procedure Template_Branches (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Source : constant String :=
        "{% for message in messages %}"
        & "{%- if message['role'] == 'user' -%}U:{{ message['content'] }}"
        & "{%- elif message['role'] == 'system' -%}S:{{ message['content'] }}"
        & "{%- else -%}A:{{ message['content'] }}{%- endif -%}"
        & "{% if not loop.last %}|{% endif %}"
        & "{% endfor %}";

      Item     : Tmpl.Compiled;
      Messages : Conv.History;
      Status   : E.Error_Info;
      Target   : String (1 .. 512);
      Last     : Natural;
   begin
      Tmpl.Compile (Item, Source, Status => Status);
      Assert (E.Is_Ok (Status),
              "branching template did not compile: "
              & E.Error_Code'Image (Status.Code));

      Conv.Open (Messages, Status => Status);
      Conv.Append (Messages, Conv.System_Role, "s", Status);
      Conv.Append (Messages, Conv.User_Role, "u", Status);
      Conv.Append (Messages, Conv.Assistant_Role, "a", Status);
      Assert (E.Is_Ok (Status), "messages rejected");

      Tmpl.Render (Item, Messages, "<s>", "</s>", False, Target, Last, Status);
      Assert (E.Is_Ok (Status), "branching render failed");
      Assert (Target (1 .. Last) = "S:s|U:u|A:a",
              "rendered """ & Target (1 .. Last) & """");

      Conv.Close (Messages);
      Tmpl.Close (Item);
   end Template_Branches;

   --------------------------------
   -- Built_In_Formats_Compile --
   --------------------------------

   --  The chat formats this build carries are ordinary templates.
   --
   --  They exist because some models ship a template this engine will not
   --  compile, and the point of writing them in the supported subset is that
   --  they are not a second mechanism with second rules. So they must compile
   --  through the same door, render the same way, and an unknown name must
   --  produce nothing rather than something empty that later reads as the
   --  model having no template at all.

   procedure Built_In_Formats_Compile
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Item     : Tmpl.Compiled;
      Status   : E.Error_Info;
      Messages : Conv.History;
      Room     : String (1 .. 4096);
      Last     : Natural;
   begin
      Assert (Tmpl.Built_In ("nope") = "",
              "an unknown format name returned a template");
      for Format in Tmpl.Chat_Format loop
         Assert (Tmpl.Built_In (Tmpl.Format_Name (Format)) /= "",
                 Tmpl.Format_Name (Format) & " is not carried");
      end loop;

      Conv.Open (Messages, Status => Status);
      Assert (E.Is_Ok (Status), "could not open a conversation");
      Conv.Append (Messages, Conv.User_Role, "Hi", Status);
      Assert (E.Is_Ok (Status), "could not build a conversation");

      for Format in Tmpl.Chat_Format loop
         declare
            Name : constant String := Tmpl.Format_Name (Format);
         begin
            Tmpl.Compile (Item, Tmpl.Built_In (Name), Status => Status);
            Assert (E.Is_Ok (Status),
                    "the " & Name & " format did not compile");

            Tmpl.Render
              (Item, Messages, "<bos>", "<eos>", True, Room, Last, Status);
            Assert (E.Is_Ok (Status),
                    "the " & Name & " format did not render");

            --  Whatever the markers are, the message has to be in there and
            --  the turn has to be opened for the assistant to answer.
            declare
               Text : constant String := Room (1 .. Last);
               Held : Boolean := False;
            begin
               for Index in Text'First .. Text'Last - 1 loop
                  if Text (Index .. Index + 1) = "Hi" then
                     Held := True;
                  end if;
               end loop;
               Assert (Held,
                       "the " & Name & " format dropped the message: "
                       & Text);
               Assert (Last > 10,
                       "the " & Name & " format rendered almost nothing");
            end;

            Tmpl.Close (Item);
         end;
      end loop;

      Conv.Close (Messages);
   end Built_In_Formats_Compile;

   --  The two rotary pairings rotate different elements.
   --
   --  A position in three parts turns each pair by the part its section
   --  names: with the two pairs of a head of four dealt one to time and
   --  one to the row, interleaved, the first pair turns by the time and
   --  the second by the row, at the frequency the pair's index gives
   --  either way. A place with the three parts equal is the plain
   --  rotation to the bit, which is every text token.
   procedure Sections_Deal_The_Pairs
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package K renames Model_Runner.Kernels;
      package Math is new Ada.Numerics.Generic_Elementary_Functions (N.Wide_Real);
      Rotary : constant N.Element_Count := 4;
      Dealt  : constant K.Rotary_Sections :=
        (T => 1, H => 1, W => 0, E => 0, Interleaved => True);
      Cosines, Sines, Plain_C, Plain_S : N.Wide_Real_Array (0 .. 1);
      Base : constant N.Wide_Real := 10_000.0;
      use type N.Wide_Real_Array;
   begin
      K.Rotary_Table
        (Rotary, 0, Base, Cosines => Cosines, Sines => Sines,
         Sections => Dealt, Place => (T => 2, H => 5, W => 9));
      Assert (abs (Cosines (0) - Math.Cos (2.0)) < 1.0e-12
              and then abs (Sines (0) - Math.Sin (2.0)) < 1.0e-12,
              "the first pair did not turn by the time");
      Assert (abs (Cosines (1) - Math.Cos (5.0 * Math."**" (Base, -0.5))) < 1.0e-12
              and then abs (Sines (1) - Math.Sin (5.0 * Math."**" (Base, -0.5))) < 1.0e-12,
              "the second pair did not turn by the row at its own frequency");

      K.Rotary_Table (Rotary, 7, Base, Cosines => Plain_C, Sines => Plain_S);
      K.Rotary_Table
        (Rotary, 0, Base, Cosines => Cosines, Sines => Sines,
         Sections => Dealt, Place => K.Everywhere (7));
      Assert (Cosines = Plain_C and then Sines = Plain_S,
              "a place with equal parts is not the plain rotation");

      --  Every pair to time where nothing is dealt, whatever the place.
      K.Rotary_Table
        (Rotary, 7, Base, Cosines => Cosines, Sines => Sines,
         Place => (T => 1, H => 2, W => 3));
      Assert (Cosines = Plain_C and then Sines = Plain_S,
              "an undealt place moved a pair");

      --  The interleaved deal, at the sections Qwen3.5 states: pair 30
      --  is time and 31 the row, being sector 30 and 31 of thirty-two.
      declare
         Q : constant K.Rotary_Sections :=
           (T => 11, H => 11, W => 10, E => 0, Interleaved => True);
         P : constant K.Rotary_Place := (T => 1, H => 2, W => 3);
      begin
         Assert (K.Part_Of (0, Q, P) = 1 and then K.Part_Of (1, Q, P) = 2
                 and then K.Part_Of (2, Q, P) = 3 and then K.Part_Of (3, Q, P) = 1
                 and then K.Part_Of (30, Q, P) = 1 and then K.Part_Of (31, Q, P) = 2
                 and then K.Part_Of (32, Q, P) = 1,
                 "the interleaved deal is not time, row, column, round");
      end;

      --  And in runs, at the sections Qwen2-VL states, as llama.cpp's
      --  MROPE deals them: sixteen pairs to time, twenty-four to the row,
      --  twenty-four to the column, round again past sixty-four.
      declare
         Q : constant K.Rotary_Sections :=
           (T => 16, H => 24, W => 24, E => 0, Interleaved => False);
         P : constant K.Rotary_Place := (T => 1, H => 2, W => 3);
      begin
         Assert (K.Part_Of (0, Q, P) = 1 and then K.Part_Of (15, Q, P) = 1
                 and then K.Part_Of (16, Q, P) = 2 and then K.Part_Of (39, Q, P) = 2
                 and then K.Part_Of (40, Q, P) = 3 and then K.Part_Of (63, Q, P) = 3
                 and then K.Part_Of (64, Q, P) = 1,
                 "the deal in runs is not time, then row, then column");
      end;
   end Sections_Deal_The_Pairs;

   --  A head is rotated in pairs. Llama's weights are laid out for the pairs
   --  next to each other; Qwen2's are laid out for an element and the one
   --  half a head later. Both are the same rotation by the same angle, and
   --  applying the wrong one to a model produces grammatical sentences that
   --  do not mean what the model meant -- which is exactly how it presented
   --  itself: a 0.5B model answering "the capital of France is the capital
   --  of the country" instead of "Paris".
   --
   --  Nothing but a real model would have shown that, so this pins the two
   --  apart where a fixture can: rotating by zero changes nothing under
   --  either, and rotating by anything else moves different elements.
   procedure Rotary_Pairings_Differ
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      Head_Size : constant N.Element_Count := 4;

      function Rotated
        (Pairing  : Model_Runner.Kernels.Rotary_Pairing;
         Position : Natural) return N.Real_Array
      is
         Values : N.Real_Array (0 .. Head_Size - 1) := [1.0, 2.0, 3.0, 4.0];
      begin
         Model_Runner.Kernels.Apply_Rotary
           (Values, 1, Head_Size, Head_Size, Position, 10_000.0,
            Pairing => Pairing);
         return Values;
      end Rotated;
   begin
      --  At position zero the angle is zero, so neither pairing moves
      --  anything and the two agree. Without this the test below could be
      --  satisfied by a pairing that corrupts its input.
      declare
         Still : constant N.Real_Array :=
           Rotated (Model_Runner.Kernels.Interleaved, 0);
         Also  : constant N.Real_Array :=
           Rotated (Model_Runner.Kernels.Split, 0);
      begin
         for Index in Still'Range loop
            Assert (abs (Still (Index) - N.Real (Index + 1)) < 1.0e-6,
                    "interleaved rotation by zero changed an element");
            Assert (abs (Also (Index) - N.Real (Index + 1)) < 1.0e-6,
                    "split rotation by zero changed an element");
         end loop;
      end;

      --  At any other position they differ, because they pair different
      --  elements: interleaved turns (0,1) and (2,3), split turns (0,2)
      --  and (1,3).
      declare
         One : constant N.Real_Array :=
           Rotated (Model_Runner.Kernels.Interleaved, 1);
         Two : constant N.Real_Array :=
           Rotated (Model_Runner.Kernels.Split, 1);
         Apart : Boolean := False;
      begin
         for Index in One'Range loop
            if abs (One (Index) - Two (Index)) > 1.0e-4 then
               Apart := True;
            end if;
         end loop;
         Assert (Apart,
                 "the two rotary pairings produced the same vector, so one "
                 & "of them is not doing what it says");

         --  And each keeps the length of the pair it turned, which is what
         --  makes it a rotation rather than a rearrangement.
         Assert (abs ((One (0) * One (0) + One (1) * One (1))
                      - (1.0 * 1.0 + 2.0 * 2.0)) < 1.0e-3,
                 "interleaved rotation did not preserve its pair");
         Assert (abs ((Two (0) * Two (0) + Two (2) * Two (2))
                      - (1.0 * 1.0 + 3.0 * 3.0)) < 1.0e-3,
                 "split rotation did not preserve its pair");
      end;

      --  And a rotation by a table made beforehand is the same rotation to
      --  the bit, under both pairings, with a slice that starts inside the
      --  head and leaves its tail alone: Apply_Rotary_Table is what every
      --  layer of a generated token now turns by, its table made once.
      for Pairing in Model_Runner.Kernels.Rotary_Pairing loop
         declare
            Heads  : constant N.Element_Count := 3;
            Size   : constant N.Element_Count := 16;
            Rotary : constant N.Element_Count := 8;
            Shift  : constant N.Element_Count := 4;
            Want   : N.Real_Array (0 .. Heads * Size - 1);
            Got    : N.Real_Array (0 .. Heads * Size - 1);
            Cosines, Sines : N.Wide_Real_Array (0 .. Rotary / 2 - 1);
         begin
            for Index in Want'Range loop
               Want (Index) := N.Real (Index mod 7) - 2.75;
            end loop;
            Got := Want;

            Model_Runner.Kernels.Apply_Rotary
              (Want, Heads, Size, Rotary, 37, 10_000.0,
               Pairing => Pairing, Offset => Shift);

            Model_Runner.Kernels.Rotary_Table
              (Rotary, 37, 10_000.0, Cosines => Cosines, Sines => Sines);
            Model_Runner.Kernels.Apply_Rotary_Table
              (Got, Heads, Size, Rotary, Cosines, Sines, Pairing, Shift);

            for Index in Want'Range loop
               Assert (Got (Index) = Want (Index),
                       "a rotation by a table made beforehand differs at"
                       & N.Element_Count'Image (Index));
            end loop;
         end;
      end loop;
   end Rotary_Pairings_Differ;

   --  Constructs outside the supported subset are rejected at compile time,
   --  and the engine has no operation that could reach a file or a process.
   procedure Template_Rejects_Unsupported
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Item   : Tmpl.Compiled;
      Status : E.Error_Info;

      procedure Reject (Source : String; Why : String) is
      begin
         Tmpl.Compile (Item, Source, Status => Status);
         Assert (E.Is_Error (Status), Why & " was accepted");
         Assert (not Tmpl.Is_Compiled (Item),
                 Why & " left a compiled template");
      end Reject;

      --  Compiles, and then refuses when the value is asked for.
      procedure Refuse (Source : String; Why : String) is
         Talk : Conv.History;
         Room : String (1 .. 1024);
         Last : Natural;
      begin
         Tmpl.Compile (Item, Source, Status => Status);
         Assert (not E.Is_Error (Status),
                 Why & " was refused before anything asked for it");

         Conv.Open (Talk, Status => Status);
         Conv.Append (Talk, Conv.User_Role, "Hi", Status);
         Tmpl.Render (Item, Talk, "<s>", "</s>", True, Room, Last, Status);
         Assert (E.Is_Error (Status), Why & " rendered");
         Assert (Last = 0, Why & " left output behind");
         Conv.Close (Talk);
         Tmpl.Close (Item);
      end Refuse;
   begin
      --  A statement whose shape the engine cannot read stops compilation:
      --  everything after it is text of unknown meaning.
      Reject ("{% extends 'other' %}", "extends");
      Reject ("{% include 'other' %}", "include");
      Reject ("{% import 'other' as o %}", "import");
      Reject ("{% if true %}", "an unbalanced if");
      Reject ("{% endfor %}", "a stray endfor");
      Reject ("{{ oops", "an unterminated tag");
      Reject ("{# oops", "an unterminated comment");

      --  A value the engine cannot compute stops the render instead, naming
      --  itself. Nothing here is approximated: each of these ends generation
      --  with an error, and none of them can reach a file or a process,
      --  because the engine has no operation that does.
      --  raise_exception refuses too, as the template's own no.
      Refuse ("{{ raise_exception('no') }}", "raise_exception");
      Refuse ("{{ messages[i]['role'] }}", "indexing by a variable");
      Refuse ("{{ messages[0] }}", "a message printed whole");
      Refuse ("{% for x in other %}x{% endfor %}", "iteration over a non-list");
      Refuse ("{{ unknown_variable }}", "an unknown variable");
      Refuse ("{% set p = open('/etc/passwd') %}{{ p }}", "a function call");
      Refuse ("{{ message['content'] | xmlattr }}", "an unknown filter");

      --  And the constructs that moved into the subset.
      declare
         Fine : Tmpl.Compiled;
         How  : E.Error_Info;

         procedure Accept_It (Source : String; What : String) is
         begin
            Tmpl.Compile (Fine, Source, Status => How);
            Assert (not E.Is_Error (How), What & " was refused: "
                    & E.Error_Code'Image (How.Code));
            Tmpl.Close (Fine);
         end Accept_It;
      begin
         Accept_It
           ("{% for message in messages %}"
            & "{% if loop.first and messages[0]['role'] != 'system' %}S"
            & "{% endif %}{{ message['content'] }}{% endfor %}",
            "naming a message by position");
         Accept_It ("{% set x = 'a' %}{{ x }}", "set");
         Accept_It ("{{ message['content'] | trim }}", "the trim filter");
         Accept_It ("{# a comment #}", "a comment");
      end;

      Tmpl.Close (Item);
   end Template_Rejects_Unsupported;

   --------------------------
   -- Automatic_Seed_Works --
   --------------------------

   --  Every other test pins a seed so that its result is reproducible, which
   --  left the path a user actually takes -- no --seed at all -- with no
   --  coverage. It was broken: the host source computed the span from the
   --  real-time epoch as a Duration in its declarative part, that conversion
   --  overflowed, and the resulting Constraint_Error escaped past the
   --  subprogram's own handler, since a handler does not cover the
   --  declarations of the body it belongs to.
   procedure Automatic_Seed_Works (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Model_Runner.Entropy.Seed_Value;

      Host   : aliased Model_Runner.Entropy.Host_Source;
      Drawn  : array (1 .. 32) of Model_Runner.Entropy.Seed_Value;
      Varies : Boolean := False;
   begin
      for Index in Drawn'Range loop
         Model_Runner.Entropy.Draw (Host'Unchecked_Access, Drawn (Index));
      end loop;

      --  A source that always returned the documented fallback would satisfy
      --  a "did not raise" assertion while silently making every automatic
      --  run identical, so require that the values actually move.
      for Index in Drawn'First + 1 .. Drawn'Last loop
         Varies := Varies or else Drawn (Index) /= Drawn (Drawn'First);
      end loop;

      Assert (Varies, "automatic seeding returned the same value every time");

      for Index in Drawn'Range loop
         Assert
           (Drawn (Index) /= Model_Runner.Entropy.Fallback_Seed,
            "automatic seeding fell back to the fixed seed, so the host"
            & " source failed and was silently absorbed");
      end loop;

      --  A null source is a documented, non-raising case.
      declare
         Absent : Model_Runner.Entropy.Seed_Value;
      begin
         Model_Runner.Entropy.Draw (null, Absent);
         Assert
           (Absent = Model_Runner.Entropy.Fallback_Seed,
            "an absent source must yield the documented fallback seed");
      end;
   end Automatic_Seed_Works;

   --  How often each token comes back, over many draws from one sampler.
   procedure Tally
     (Config : S.Configuration;
      Logits : N.Real_Array;
      Draws  : Positive;
      Counts : out Model_Runner.Text.Number_List)
   is
      Sampler : S.Sampler;
      Status  : E.Error_Info;
      Token   : Vocab.Token_Id;
   begin
      Counts := [others => 0];

      S.Open (Sampler, Config, Natural (Logits'Length), 4242, Status);
      Assert (E.Is_Ok (Status), "the sampler would not open");

      for Draw in 1 .. Draws loop
         S.Sample (Sampler, Logits, Token, Status);
         Assert (E.Is_Ok (Status),
                 "the sampler refused a draw: "
                 & E.Error_Code'Image (Status.Code));
         Counts (Counts'First + Natural (Token)) :=
           Counts (Counts'First + Natural (Token)) + 1;
      end loop;

      S.Close (Sampler);
   end Tally;

   --------------------------------
   -- Typical_Drops_The_Obvious --
   --------------------------------

   --  Typical sampling asks which candidates are least surprising, which is
   --  not the same question as which are likeliest.
   --
   --  The fixture is three groups: one candidate at about a half, four at
   --  about a tenth each, and a long tail. The entropy of that sits near the
   --  surprise of the middle group, so the middle group is the typical one
   --  -- and both the favourite and the tail are further from it than they
   --  are from each other. Top-p would keep the favourite and drop the rest;
   --  this drops the favourite and keeps the middle.
   --
   --  Written the other way round first, on a distribution with one
   --  overwhelming favourite, on the assumption that an overwhelming
   --  favourite must be the surprising one. It is not: when one candidate
   --  holds nearly all the probability it also holds nearly all the
   --  entropy, so its surprise is what the entropy is and it is the most
   --  typical candidate there is. The fixture had to be built to make the
   --  claim false before the test could tell anybody anything.
   procedure Typical_Drops_The_Obvious
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Vocabulary : constant := 96;

      --  Logits are log probabilities up to a constant, so writing the
      --  logarithms directly is writing the distribution directly.
      Logits : N.Real_Array (0 .. Vocabulary - 1) := [others => 0.0];

      Config : S.Configuration := S.Greedy_Configuration;
      Counts : Model_Runner.Text.Number_List (1 .. Vocabulary);
   begin
      Logits (0) := -0.69;                     --  about a half
      for Index in 1 .. 4 loop
         Logits (N.Element_Count (Index)) := -2.30;   --  about a tenth each
      end loop;
      for Index in 5 .. Logits'Last loop
         Logits (Index) := -6.80;              --  the tail
      end loop;

      Config.Temperature := 1.0;
      Config.Typical_P := 0.2;

      Tally (Config, Logits, 200, Counts);

      Assert (Counts (1) = 0,
              "typical sampling kept the favourite, whose surprise is "
              & "further from the entropy than the middle group's");

      declare
         Middle : Long_Long_Integer := 0;
      begin
         for Index in 2 .. 5 loop
            Middle := Middle + Counts (Index);
         end loop;
         Assert (Middle = 200,
                 "the draws did not come from the middle group:"
                 & Long_Long_Integer'Image (Middle) & " of 200");
      end;

      --  And with the filter off, the favourite is what comes back most.
      Config.Typical_P := 1.0;
      Tally (Config, Logits, 200, Counts);
      Assert (Counts (1) > 60,
              "without the filter the favourite was chosen only"
              & Long_Long_Integer'Image (Counts (1)) & " times in 200");
   end Typical_Drops_The_Obvious;

   ---------------------------------
   -- Tail_Free_Cuts_At_The_Bend --
   ---------------------------------

   --  Tail-free sampling cuts where the sorted curve stops falling steeply.
   --
   --  The fixture is a step: four candidates of equal probability well above
   --  a long flat tail that still carries about a third of the mass. Cutting
   --  by cumulative probability would keep some of that tail; cutting by the
   --  bend takes the step exactly, because the second differences are zero
   --  everywhere except where the shape changes.
   --
   --  The head is exactly flat on purpose. Sloped, as this had it first, the
   --  bend is spread over the head as well and the cut lands a candidate or
   --  two late -- which is the filter working, but it makes a test that
   --  reads as though it were failing.
   procedure Tail_Free_Cuts_At_The_Bend
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Vocabulary : constant := 40;

      Logits : N.Real_Array (0 .. Vocabulary - 1) := [others => 0.0];

      Config : S.Configuration := S.Greedy_Configuration;
      Counts : Model_Runner.Text.Number_List (1 .. Vocabulary);

      Tail : Long_Long_Integer := 0;
   begin
      for Index in 0 .. 3 loop
         Logits (N.Element_Count (Index)) := 4.0;
      end loop;
      for Index in 4 .. Logits'Last loop
         Logits (Index) := 1.0;
      end loop;

      Config.Temperature := 1.0;
      Config.Tail_Free := 0.5;

      Tally (Config, Logits, 300, Counts);

      for Index in 5 .. Counts'Last loop
         Tail := Tail + Counts (Index);
      end loop;
      Assert (Tail = 0,
              "tail-free sampling drew" & Long_Long_Integer'Image (Tail)
              & " times from the flat tail");

      --  And that the tail was worth cutting: without the filter it is a
      --  third of the draws, so this is a fixture where the answer differs.
      Config.Tail_Free := 1.0;
      Tally (Config, Logits, 300, Counts);

      Tail := 0;
      for Index in 5 .. Counts'Last loop
         Tail := Tail + Counts (Index);
      end loop;
      Assert (Tail > 50,
              "without the filter the tail was drawn only"
              & Long_Long_Integer'Image (Tail) & " times, so the fixture "
              & "does not tell the two apart");
   end Tail_Free_Cuts_At_The_Bend;

   -------------------------------
   -- XTC_Removes_The_Likeliest --
   -------------------------------

   --  Excluding top choices does the opposite of every other filter: with
   --  two or more candidates above the threshold, all but the least of those
   --  go and the draw comes from what is left.
   procedure XTC_Removes_The_Likeliest
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Vocabulary : constant := 8;

      Logits : N.Real_Array (0 .. Vocabulary - 1) := [others => 0.0];

      Config : S.Configuration := S.Greedy_Configuration;
      Counts : Model_Runner.Text.Number_List (1 .. Vocabulary);
   begin
      --  Three clearly above a threshold of a tenth, and a tail well below.
      Logits (0) := 3.0;
      Logits (1) := 2.8;
      Logits (2) := 2.6;
      for Index in 3 .. Logits'Last loop
         Logits (Index) := -4.0;
      end loop;

      Config.Temperature := 1.0;
      Config.XTC_Probability := 1.0;
      Config.XTC_Threshold := 0.1;

      Tally (Config, Logits, 200, Counts);

      Assert (Counts (1) = 0 and then Counts (2) = 0,
              "excluding top choices kept one of them");
      Assert (Counts (3) > 0,
              "excluding top choices removed the least of them too, which "
              & "leaves the tail and not the third choice");

      --  At probability zero it does nothing at all.
      Config.XTC_Probability := 0.0;
      Tally (Config, Logits, 200, Counts);
      Assert (Counts (1) > 0,
              "the exclusion happened with its probability at zero");
   end XTC_Removes_The_Likeliest;

   -------------------------------------
   -- Sequence_Penalty_Breaks_A_Loop --
   -------------------------------------

   --  The sequence penalty falls on the token that would continue something
   --  already said, and not on tokens that merely appeared.
   --
   --  History: a b c a b. Saying c again continues the repeat, so c is
   --  penalized. a and b were both said as often and are not, because
   --  nothing about the last two tokens leads to them. That distinction is
   --  the whole of what this penalty is and what tells it apart from the
   --  repetition penalty beside it.
   --
   --  At temperature zero, so the answer is a choice rather than a
   --  distribution.
   procedure Sequence_Penalty_Breaks_A_Loop
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Vocabulary : constant := 8;

      Logits : N.Real_Array (0 .. Vocabulary - 1) := [others => 0.0];

      Config : S.Configuration := S.Greedy_Configuration;

      Sampler : S.Sampler;
      Status  : E.Error_Info;
      Token   : Vocab.Token_Id;
   begin
      --  c is the favourite, by enough that only a penalty moves it.
      Logits (2) := 5.0;
      Logits (3) := 4.0;

      Config.Repeat_Window := 16;
      Config.DRY_Multiplier := 4.0;
      Config.DRY_Base := 2.0;
      Config.DRY_Allowed_Length := 1;

      S.Open (Sampler, Config, Vocabulary, 1, Status);
      Assert (E.Is_Ok (Status), "the sampler would not open");

      for Token_Said of Vocab.Token_Array'(0, 1, 2, 0, 1) loop
         S.Record_Token (Sampler, Token_Said);
      end loop;

      S.Sample (Sampler, Logits, Token, Status);
      Assert (E.Is_Ok (Status), "the sampler refused the logits");
      Assert (Token = 3,
              "the sequence penalty did not fall on the token that would "
              & "continue the repetition; it chose"
              & Vocab.Token_Id'Image (Token));

      S.Close (Sampler);

      --  Without it, the repetition continues.
      Config.DRY_Multiplier := 0.0;
      S.Open (Sampler, Config, Vocabulary, 1, Status);
      Assert (E.Is_Ok (Status), "the sampler would not open");

      for Token_Said of Vocab.Token_Array'(0, 1, 2, 0, 1) loop
         S.Record_Token (Sampler, Token_Said);
      end loop;

      S.Sample (Sampler, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token = 2,
              "without the penalty the favourite was not chosen");

      S.Close (Sampler);

      --  A run exactly the allowed length is penalised already, at the
      --  base to the nought -- llama.cpp's repeat_len >= allowed: a b
      --  before c is two, and two are allowed.
      Config.DRY_Multiplier := 4.0;
      Config.DRY_Allowed_Length := 2;
      S.Open (Sampler, Config, Vocabulary, 1, Status);
      Assert (E.Is_Ok (Status), "the sampler would not open");
      for Token_Said of Vocab.Token_Array'(0, 1, 2, 0, 1) loop
         S.Record_Token (Sampler, Token_Said);
      end loop;
      S.Sample (Sampler, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token = 3,
              "a repeat exactly the allowed length went unpenalised; it chose"
              & Vocab.Token_Id'Image (Token));
      S.Close (Sampler);

      --  And a long loop at a steep base is penalised hard, not to
      --  infinity: three to the ninety-odd is past what a float holds,
      --  and the run ended on a non-finite logit in the loop this is for.
      Config.DRY_Base := 3.0;
      Config.DRY_Allowed_Length := 2;
      Config.Repeat_Window := 128;
      --  Sampled, where every logit is held to being finite: the greedy
      --  choice takes a logit of minus infinity as merely the lowest.
      for Trial in 1 .. 4 loop
         Config.DRY_Multiplier := (if Trial = 1 then 1.0 else 100.0);
         Config.Temperature := (if Trial <= 2 then 1.0 else 0.01);
         Config.Repeat_Penalty := (if Trial = 4 then 10.0 else 1.0);
         S.Open (Sampler, Config, Vocabulary, 1, Status);
         Assert (E.Is_Ok (Status), "the sampler would not open");
         for Round in 1 .. 60 loop
            S.Record_Token (Sampler, 2);
            S.Record_Token (Sampler, 3);
         end loop;
         S.Sample (Sampler, Logits, Token, Status);
         Assert (E.Is_Ok (Status) and then Token /= 2,
                 "a long loop at a steep base ended the run or went on: "
                 & E.Error_Code'Image (Status.Code));
         S.Close (Sampler);
      end loop;
   end Sequence_Penalty_Breaks_A_Loop;

   ------------------------------------------
   -- Mirostat_Steers_Towards_Its_Target --
   ------------------------------------------

   --  Mirostat moves its target by how surprising each choice turned out to
   --  be, so a smaller target produces less surprising text.
   --
   --  Measured as the average surprise of what it drew, in the model's own
   --  bits, at three targets: two and three bits are each met within half
   --  a bit, and eight is above both.
   --
   --  The algorithm measures the surprise of its choice against the
   --  distribution it truncated, not against the model's, so the two
   --  measures differ by however much the truncation removed. On a
   --  power-law tail that is little at these targets: llama.cpp's own
   --  chain lands at 2.37 and 3.05 bits here. The test used to hold only
   --  the ordering, over a near-flat fixture no target under seven bits
   --  can reach, and a sampler steering to four bits at a target of two
   --  passed it.
   procedure Mirostat_Steers_Towards_Its_Target
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Vocabulary : constant := 256;

      Logits : N.Real_Array (0 .. Vocabulary - 1) := [others => 0.0];

      Draws : constant := 400;

      Largest : N.Real := 0.0;
      Total   : N.Wide_Real := 0.0;

      --  Average surprise, in bits of the model's own distribution, over a
      --  run at one target.
      function Surprise_At (Tau : N.Real) return N.Wide_Real is
         Config  : S.Configuration := S.Greedy_Configuration;
         Sampler : S.Sampler;
         Status  : E.Error_Info;
         Token   : Vocab.Token_Id;
         Sum     : N.Wide_Real := 0.0;
      begin
         Config.Temperature := 1.0;
         Config.Top_K := 0;
         Config.Top_P := 1.0;
         Config.Min_P := 0.0;
         Config.Mirostat := 2;
         Config.Mirostat_Tau := Tau;
         Config.Mirostat_Eta := 0.2;

         S.Validate (Config, Status);
         Assert (E.Is_Ok (Status),
                 "a mirostat configuration was refused: "
                 & E.Error_Code'Image (Status.Code));

         S.Open (Sampler, Config, Vocabulary, 99, Status);
         Assert (E.Is_Ok (Status), "the sampler would not open");

         for Draw in 1 .. Draws loop
            S.Sample (Sampler, Logits, Token, Status);
            Assert (E.Is_Ok (Status),
                    "mirostat refused a draw: "
                    & E.Error_Code'Image (Status.Code));

            declare
               P : constant N.Wide_Real :=
                 N.Exp (N.Wide_Real (Logits (N.Element_Count (Token)))
                        - N.Wide_Real (Largest)) / Total;
            begin
               Sum := Sum + (-N.Log (P) / N.Log (2.0));
            end;
         end loop;

         S.Close (Sampler);
         return Sum / N.Wide_Real (Draws);
      end Surprise_At;
   begin
      --  A power-law tail, as version one's test has: a near-flat one has
      --  no truncation that reaches a low target -- every candidate is
      --  more surprising than two bits -- and could hold only the order.
      for Index in Logits'Range loop
         Logits (Index) :=
           N.Real (-1.5 * N.Log (N.Wide_Real (Index) + 1.0));
      end loop;

      Largest := Logits (0);
      for Index in Logits'Range loop
         if Logits (Index) > Largest then
            Largest := Logits (Index);
         end if;
      end loop;
      for Index in Logits'Range loop
         Total := Total
           + N.Exp (N.Wide_Real (Logits (Index)) - N.Wide_Real (Largest));
      end loop;

      declare
         Quiet : constant N.Wide_Real := Surprise_At (2.0);
         Loud  : constant N.Wide_Real := Surprise_At (8.0);
         Third : constant N.Wide_Real := Surprise_At (3.0);
      begin
         --  And near each target it can reach: the two, the three. Eight
         --  is past what this tail holds once the head is kept, so it is
         --  only above them. What llama.cpp's own chain gives here, run
         --  apart: 2.37 and 3.05.
         Assert (abs (Quiet - 2.0) <= 0.5 and then abs (Third - 3.0) <= 0.5,
                 "mirostat steered to" & N.Wide_Real'Image (Quiet)
                 & " bits at a target of two and"
                 & N.Wide_Real'Image (Third) & " at three");
         Assert (Quiet < Loud - 0.5,
                 "mirostat produced" & N.Wide_Real'Image (Quiet)
                 & " bits at a target of two and"
                 & N.Wide_Real'Image (Loud) & " at eight, which is not a "
                 & "target it is steering by");
      end;
   end Mirostat_Steers_Towards_Its_Target;

   ------------------------------------------------
   -- Mirostat_One_Steers_Towards_Its_Target --
   ------------------------------------------------

   --  Version one, which estimates the tail's shape and solves for a count,
   --  steers the same target the same way version two does: a larger target
   --  leaves more of the distribution and the text it draws is more
   --  surprising. Asserted the same way, so that the count-from-shape path
   --  is held to the same behaviour as the surprise-under-target one.
   procedure Mirostat_One_Steers_Towards_Its_Target
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Vocabulary : constant := 256;

      Logits : N.Real_Array (0 .. Vocabulary - 1) := [others => 0.0];

      Draws : constant := 400;

      Largest : N.Real := 0.0;
      Total   : N.Wide_Real := 0.0;

      function Surprise_At (Tau : N.Real) return N.Wide_Real is
         Config  : S.Configuration := S.Greedy_Configuration;
         Sampler : S.Sampler;
         Status  : E.Error_Info;
         Token   : Vocab.Token_Id;
         Sum     : N.Wide_Real := 0.0;
      begin
         Config.Temperature := 1.0;
         Config.Top_K := 0;
         Config.Top_P := 1.0;
         Config.Min_P := 0.0;
         Config.Mirostat := 1;
         Config.Mirostat_Tau := Tau;
         Config.Mirostat_Eta := 0.2;

         S.Validate (Config, Status);
         Assert (E.Is_Ok (Status),
                 "a mirostat-one configuration was refused: "
                 & E.Error_Code'Image (Status.Code));

         S.Open (Sampler, Config, Vocabulary, 99, Status);
         Assert (E.Is_Ok (Status), "the sampler would not open");

         for Draw in 1 .. Draws loop
            S.Sample (Sampler, Logits, Token, Status);
            Assert (E.Is_Ok (Status),
                    "mirostat one refused a draw: "
                    & E.Error_Code'Image (Status.Code));

            declare
               P : constant N.Wide_Real :=
                 N.Exp (N.Wide_Real (Logits (N.Element_Count (Token)))
                        - N.Wide_Real (Largest)) / Total;
            begin
               Sum := Sum + (-N.Log (P) / N.Log (2.0));
            end;
         end loop;

         S.Close (Sampler);
         return Sum / N.Wide_Real (Draws);
      end Surprise_At;
   begin
      --  A power-law tail, which is the shape version one estimates: the
      --  probability of the i-th candidate falls as (i+1) to a power, so
      --  the log-ratios it reads are a straight line and the exponent it
      --  solves for is real. A stepped or flat distribution gives it
      --  nothing to read, and it keeps the whole of the order -- correct,
      --  but not a test of the steering.
      for Index in Logits'Range loop
         Logits (Index) :=
           N.Real (-1.5 * N.Log (N.Wide_Real (Index) + 1.0));
      end loop;

      Largest := Logits (0);
      for Index in Logits'Range loop
         if Logits (Index) > Largest then
            Largest := Logits (Index);
         end if;
      end loop;
      for Index in Logits'Range loop
         Total := Total
           + N.Exp (N.Wide_Real (Logits (Index)) - N.Wide_Real (Largest));
      end loop;

      declare
         Quiet : constant N.Wide_Real := Surprise_At (2.0);
         Loud  : constant N.Wide_Real := Surprise_At (8.0);
         Third : constant N.Wide_Real := Surprise_At (3.0);
      begin
         --  And near each target it can reach: the two, the three. Eight
         --  is past what this tail holds once the head is kept, so it is
         --  only above them. What llama.cpp's own chain gives here, run
         --  apart: 2.37 and 3.05.
         Assert (abs (Quiet - 2.0) <= 0.5 and then abs (Third - 3.0) <= 0.5,
                 "mirostat steered to" & N.Wide_Real'Image (Quiet)
                 & " bits at a target of two and"
                 & N.Wide_Real'Image (Third) & " at three");
         Assert (Quiet < Loud - 0.5,
                 "mirostat one produced" & N.Wide_Real'Image (Quiet)
                 & " bits at a target of two and"
                 & N.Wide_Real'Image (Loud) & " at eight, which is not a "
                 & "target it is steering by");
      end;
   end Mirostat_One_Steers_Towards_Its_Target;

   --------------------------------------------------
   -- Dynamic_Temperature_Reads_The_Uncertainty --
   --------------------------------------------------

   --  The dynamic band moves the temperature by how uncertain the step is.
   --  On a peaked distribution -- one token far ahead, little entropy -- it
   --  draws the bottom of the band, a temperature below the flat one, and so
   --  sharpens the choice: the top token is taken more often than a fixed
   --  temperature at the band's centre would take it. The direction is the
   --  whole of the claim, so it is what is asserted.
   procedure Dynamic_Temperature_Reads_The_Uncertainty
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Vocabulary : constant := 64;

      --  Peaked: three tokens carry almost all the mass, the leading one
      --  ahead of the other two, over a floor pushed far down so the step's
      --  entropy is a fifth of the most it could be and the band is drawn
      --  towards its bottom.
      Logits : N.Real_Array (0 .. Vocabulary - 1) := [others => -10.0];

      Draws : constant := 600;

      --  How often the leading token is taken over a run, under a config.
      function Top_Share (Config : S.Configuration) return N.Real is
         Sampler : S.Sampler;
         Status  : E.Error_Info;
         Token   : Vocab.Token_Id;
         Hits    : Natural := 0;
      begin
         S.Validate (Config, Status);
         Assert (E.Is_Ok (Status),
                 "a dynamic-temperature configuration was refused: "
                 & E.Error_Code'Image (Status.Code));
         S.Open (Sampler, Config, Vocabulary, 7, Status);
         Assert (E.Is_Ok (Status), "the sampler would not open");
         for Draw in 1 .. Draws loop
            S.Sample (Sampler, Logits, Token, Status);
            Assert (E.Is_Ok (Status),
                    "a draw was refused: " & E.Error_Code'Image (Status.Code));
            if Natural (Token) = 0 then
               Hits := Hits + 1;
            end if;
         end loop;
         S.Close (Sampler);
         return N.Real (Hits) / N.Real (Draws);
      end Top_Share;

      Flat_Config : S.Configuration := S.Greedy_Configuration;
      Dyn_Config  : S.Configuration := S.Greedy_Configuration;
   begin
      Logits (0) := 5.0;
      Logits (1) := 4.0;
      Logits (2) := 3.0;

      Flat_Config.Temperature := 1.0;
      Flat_Config.Top_K := 0;
      Flat_Config.Top_P := 1.0;
      Flat_Config.Min_P := 0.0;

      Dyn_Config := Flat_Config;
      Dyn_Config.Dynatemp_Range := 0.9;

      declare
         Flat : constant N.Real := Top_Share (Flat_Config);
         Dyn  : constant N.Real := Top_Share (Dyn_Config);
      begin
         Assert (Dyn > Flat + 0.05,
                 "the dynamic temperature took the leading token"
                 & N.Real'Image (Dyn) & " of the time against"
                 & N.Real'Image (Flat) & " at a flat temperature, which is "
                 & "not the sharpening a low-entropy step should draw");
      end;
   end Dynamic_Temperature_Reads_The_Uncertainty;

   ----------------------------------------
   -- Penalties_Reach_The_Greedy_Path --
   ----------------------------------------

   --  A penalty acts at temperature zero.
   --
   --  It did not: the penalties were applied where the candidate list is
   --  built and the greedy path does not build one, so every penalty this
   --  program has quietly did nothing at temperature zero. That is the one
   --  temperature where a caller can check by hand what a penalty did, and
   --  the combination -- greedy, plus a penalty to stop it looping -- is
   --  exactly what a caller reaches for.
   procedure Penalties_Reach_The_Greedy_Path
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Vocabulary : constant := 8;

      Logits : N.Real_Array (0 .. Vocabulary - 1) := [others => 0.0];

      Sampler : S.Sampler;
      Token   : Vocab.Token_Id;

      procedure Choose
        (Config : S.Configuration;
         Said   : Boolean;
         Result : out Vocab.Token_Id)
      is
         Local : E.Error_Info;
      begin
         S.Open (Sampler, Config, Vocabulary, 1, Local);
         Assert (E.Is_Ok (Local), "the sampler would not open");

         if Said then
            for Repeat in 1 .. 3 loop
               S.Record_Token (Sampler, 5);
            end loop;
         end if;

         S.Sample (Sampler, Logits, Result, Local);
         Assert (E.Is_Ok (Local), "the sampler refused the logits");
         S.Close (Sampler);
      end Choose;

      Config : S.Configuration := S.Greedy_Configuration;
   begin
      Logits (5) := 3.0;
      Logits (6) := 2.0;

      --  Nothing said: the favourite wins whatever the penalties are.
      Config.Repeat_Window := 8;
      Config.Presence_Penalty := 2.0;
      Choose (Config, Said => False, Result => Token);
      Assert (Token = 5, "the favourite was not chosen with nothing said");

      --  Said three times: the presence penalty is enough to move it.
      Choose (Config, Said => True, Result => Token);
      Assert (Token = 6,
              "a presence penalty did nothing at temperature zero");

      --  And the same for the repetition penalty, which divides rather than
      --  subtracts.
      Config.Presence_Penalty := 0.0;
      Config.Repeat_Penalty := 4.0;
      Choose (Config, Said => True, Result => Token);
      Assert (Token = 6,
              "a repetition penalty did nothing at temperature zero");
   end Penalties_Reach_The_Greedy_Path;

   -------------------------
   -- Bias_Moves_A_Token --
   -------------------------

   --  A bias raises the token it names and leaves the others where they
   --  were, and it does so at temperature zero as well as above it.
   --
   --  The greedy path is the half worth testing hardest: it is a different
   --  loop from the probabilistic one and the obvious way to write this
   --  feature -- fold the bias into the candidate list the filters read --
   --  leaves greedy sampling untouched, so a caller checking the option by
   --  hand at temperature zero would see nothing happen.
   procedure Bias_Moves_A_Token
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Vocabulary : constant := 8;

      Logits : N.Real_Array (0 .. Vocabulary - 1) :=
        [others => 0.0];

      Sampler : S.Sampler;
      Status  : E.Error_Info;
      Token   : Vocab.Token_Id;
   begin
      --  A clear favourite, so that a bias has something to overturn.
      Logits (0) := 4.0;
      for Index in 1 .. Logits'Last loop
         Logits (Index) := 1.0 - N.Real (Index) * 0.1;
      end loop;

      S.Open (Sampler, S.Greedy_Configuration, Vocabulary, 1, Status);
      Assert (E.Is_Ok (Status), "the sampler would not open");

      S.Sample (Sampler, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token = 0,
              "the favourite was not chosen before any bias");

      --  Enough to overturn it, and on a token that was nowhere near.
      S.Bias (Sampler, 5, 10.0, Status);
      Assert (E.Is_Ok (Status), "a bias was refused");
      Assert (S.Bias_Count (Sampler) = 1, "the bias was not recorded");

      S.Sample (Sampler, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token = 5,
              "a bias of ten did not move the greedy choice");

      --  Replaced rather than added to, and negative biases push down.
      S.Bias (Sampler, 5, -10.0, Status);
      Assert (E.Is_Ok (Status), "a second bias on the same token was refused");
      Assert (S.Bias_Count (Sampler) = 1,
              "biasing the same token twice made two entries");

      S.Sample (Sampler, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token = 0,
              "a negative bias did not put the choice back");

      S.Close (Sampler);

      --  And above temperature zero, where the whole pipeline runs. A bias
      --  large enough leaves the token as the only survivor of the filters,
      --  so this is a statement about the arithmetic rather than about the
      --  draw.
      declare
         Config : S.Configuration := S.Greedy_Configuration;
      begin
         Config.Temperature := 1.0;
         Config.Top_K := 1;
         Config.Top_P := 1.0;
         Config.Min_P := 0.0;

         S.Open (Sampler, Config, Vocabulary, 1, Status);
         Assert (E.Is_Ok (Status), "the sampler would not open");

         S.Bias (Sampler, 7, 20.0, Status);
         Assert (E.Is_Ok (Status), "a bias was refused");

         for Pass in 1 .. 4 loop
            S.Sample (Sampler, Logits, Token, Status);
            Assert (E.Is_Ok (Status) and then Token = 7,
                    "a bias of twenty did not survive the filters");
         end loop;

         S.Close (Sampler);
      end;

      --  What it refuses: a token that is not in the vocabulary, and more
      --  biases than it holds.
      S.Open (Sampler, S.Greedy_Configuration, Vocabulary, 1, Status);
      Assert (E.Is_Ok (Status), "the sampler would not open");

      S.Bias (Sampler, Vocab.Token_Id (Vocabulary), 1.0, Status);
      Assert (Status.Code = E.Sampling_Vocabulary_Mismatch,
              "a bias on a token outside the vocabulary was accepted");

      S.Close (Sampler);
   end Bias_Moves_A_Token;

   -------------------------------------
   -- Explanation_Describes_The_Model --
   -------------------------------------

   --  An explanation reports the model's own distribution: a softmax over
   --  the raw logits, with none of the sampling applied.
   --
   --  Three things are held. The probabilities are a distribution -- the
   --  exponentials of every logprob sum to one over the whole vocabulary.
   --  The alternatives come back in order, strongest first. And explaining
   --  changes nothing: the same seed produces the same tokens whether or not
   --  anybody asked.
   procedure Explanation_Describes_The_Model
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Vocabulary : constant := 64;

      Logits : N.Real_Array (0 .. Vocabulary - 1);

      Sampler : S.Sampler;
      Status  : E.Error_Info;
      Token   : Vocab.Token_Id;
      Report  : S.Explanation;
   begin
      for Index in Logits'Range loop
         Logits (Index) :=
           N.Real (Index mod 7) * 0.5 - N.Real (Index) * 0.03;
      end loop;

      S.Open (Sampler, S.Greedy_Configuration, Vocabulary, 1, Status);
      Assert (E.Is_Ok (Status), "the sampler would not open");

      S.Sample (Sampler, Logits, Token, Status);
      Assert (E.Is_Ok (Status), "the sampler refused the logits");

      --  Every token, so that the sum is over the whole distribution.
      S.Explain (Sampler, Logits, Token, S.Max_Alternatives, Report, Status);
      Assert (E.Is_Ok (Status), "the explanation was refused");
      Assert (Report.Chosen = Token, "the explanation names another token");
      Assert (Report.Count = S.Max_Alternatives,
              "the explanation carries" & Natural'Image (Report.Count)
              & " alternatives, not" & Natural'Image (S.Max_Alternatives));

      --  In order, strongest first.
      for Index in 2 .. Report.Count loop
         Assert (Report.Log_Values (Index) <= Report.Log_Values (Index - 1),
                 "the alternatives are not in order at"
                 & Natural'Image (Index));
      end loop;

      --  The greedy choice is the likeliest, so the two agree here.
      Assert (Report.Tokens (1) = Token,
              "the likeliest alternative is not the token greedy chose");
      Assert (abs (Report.Log_Values (1) - Report.Log_Of) < 1.0E-6,
              "the chosen token's probability differs from its own entry");

      --  A distribution: the exponentials over the whole vocabulary sum to
      --  one. Summed here from the logits directly, because the explanation
      --  carries only the best few.
      declare
         Largest : N.Real := Logits (0);
         Total   : N.Wide_Real := 0.0;
         Sum     : N.Wide_Real := 0.0;
      begin
         for Index in Logits'Range loop
            if Logits (Index) > Largest then
               Largest := Logits (Index);
            end if;
         end loop;

         for Index in Logits'Range loop
            Total := Total
              + N.Exp (N.Wide_Real (Logits (Index)) - N.Wide_Real (Largest));
         end loop;

         for Index in Logits'Range loop
            Sum := Sum
              + N.Exp (N.Wide_Real (Logits (Index)) - N.Wide_Real (Largest))
                / Total;
         end loop;

         Assert (abs (Sum - 1.0) < 1.0E-6,
                 "the distribution the explanation reports does not sum to "
                 & "one");
      end;

      S.Close (Sampler);

      --  And it changes nothing. The same configuration, the same seed, the
      --  same logits: explaining between draws must not move the generator
      --  on, or a run with --logprobs would produce different text from the
      --  same run without it.
      declare
         Config : S.Configuration := S.Greedy_Configuration;

         type Draw_List is array (1 .. 8) of Vocab.Token_Id;

         Plain : Draw_List := [others => Vocab.No_Token];
         Told  : Draw_List := [others => Vocab.No_Token];
         Ignored : S.Explanation;
      begin
         Config.Temperature := 0.9;
         Config.Top_K := 0;
         Config.Top_P := 1.0;
         Config.Min_P := 0.0;

         S.Open (Sampler, Config, Vocabulary, 12_345, Status);
         Assert (E.Is_Ok (Status), "the sampler would not open");
         for Index in Plain'Range loop
            S.Sample (Sampler, Logits, Plain (Index), Status);
            Assert (E.Is_Ok (Status), "the sampler refused a draw");
         end loop;
         S.Close (Sampler);

         S.Open (Sampler, Config, Vocabulary, 12_345, Status);
         Assert (E.Is_Ok (Status), "the sampler would not open");
         for Index in Told'Range loop
            S.Sample (Sampler, Logits, Told (Index), Status);
            Assert (E.Is_Ok (Status), "the sampler refused a draw");
            S.Explain (Sampler, Logits, Told (Index), 4, Ignored, Status);
            Assert (E.Is_Ok (Status), "the explanation was refused");
         end loop;
         S.Close (Sampler);

         Assert (Plain = Told,
                 "explaining changed what was sampled");
      end;
   end Explanation_Describes_The_Model;

   ---------------------------------
   -- Rotation_Undoes_A_Shift --
   ---------------------------------

   --  Rotating at a position and then turning back by N is rotating at N
   --  positions earlier.
   --
   --  That identity is what lets a context drop its oldest tokens: the keys
   --  that stay were rotated for where they were, and moving them down needs
   --  them turned back by exactly the angle those positions stand for. If it
   --  were not exact the cache would describe positions the text no longer
   --  has, and a model reading that produces fluent text and no error --
   --  which is the failure that has to be caught here, because nothing
   --  downstream can catch it.
   --
   --  Held for every pairing and every stretch, because the angle is a
   --  different function of the position in each.
   procedure Rotation_Undoes_A_Shift
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      package K renames Model_Runner.Kernels;

      Heads     : constant N.Element_Count := 2;
      Head_Size : constant N.Element_Count := 8;
      Rotary    : constant N.Element_Count := 8;

      Where : constant := 11;
      Back  : constant := 4;

      Stretches : constant array (1 .. 3) of K.Rotary_Scaling :=
        [(Kind => K.Unscaled, others => <>),
         (Kind => K.Linear, Frequency => 0.5, others => <>),
         (Kind => K.Yarn, Frequency => 0.5, Original => 2048,
          Attenuation => 1.1, others => <>)];
   begin
      for Pairing in K.Rotary_Pairing loop
         for Stretch of Stretches loop
            declare
               Moved, Direct : N.Real_Array (0 .. Heads * Head_Size - 1);
            begin
               for Index in Moved'Range loop
                  Moved (Index) :=
                    N.Real (Index mod 5) * 0.25 - 0.5;
               end loop;
               Direct := Moved;

               --  Rotated where it was, then turned back.
               K.Apply_Rotary
                 (Moved, Heads, Head_Size, Rotary, Where, 10000.0, Stretch,
                  Pairing => Pairing);
               K.Apply_Rotary
                 (Moved, Heads, Head_Size, Rotary, Back, 10000.0, Stretch,
                  Pairing => Pairing, Backwards => True);

               --  Rotated where it now is.
               K.Apply_Rotary
                 (Direct, Heads, Head_Size, Rotary, Where - Back, 10000.0,
                  Stretch, Pairing => Pairing);

               for Index in Moved'Range loop
                  Assert (abs (Moved (Index) - Direct (Index)) < 1.0E-5,
                          "turning back by" & Natural'Image (Back)
                          & " is not the same as rotating"
                          & Natural'Image (Back) & " earlier, at"
                          & N.Element_Count'Image (Index) & ": "
                          & N.Real'Image (Moved (Index)) & " against "
                          & N.Real'Image (Direct (Index)));
               end loop;
            end;
         end loop;
      end loop;
   end Rotation_Undoes_A_Shift;

   ----------
   -- Name --
   ----------

   --  A grammar asked only of the best ranked tokens draws what it draws
   --  asked of every token: where the chain's first filter is a top-k,
   --  Forbid_Outside_Ranked leaves the draw that forbidding every token the
   --  grammar refuses leaves, seed for seed -- with the logits ranked as
   --  the top-k ranks them, a bias, a recent token's penalty and ties at
   --  the K-th included, and with a screen asked before the ranking or
   --  without one.
   procedure Ranked_Masking_Draws_As_The_Whole_Mask
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Vocabulary : constant := 600;
      Config : constant S.Configuration :=
        (Temperature => 0.8, Top_K => 12, Top_P => 0.9, Min_P => 0.02,
         Repeat_Penalty => 1.3, Repeat_Window => 8, others => <>);
      Logits : Model_Runner.Numerics.Real_Array
        (0 .. Model_Runner.Numerics.Element_Count (Vocabulary) - 1);
      Status : E.Error_Info;

      --  Every third token refused, and the best of all with it.
      function Allowed (Token : Vocab.Token_Id) return Boolean
      is (Natural (Token) mod 3 /= 0 and then Natural (Token) /= 7);

      --  A screen that refuses only what Allowed refuses -- every third.
      function Possible (Token : Vocab.Token_Id) return Boolean
      is (Natural (Token) mod 3 /= 0);

      Taken_Count : Natural;
      Differ : Natural := 0;
   begin
      for Index in Logits'Range loop
         --  Bands of equal logits, so the K-th is tied.
         Logits (Index) :=
           Model_Runner.Numerics.Real ((Natural (Index) * 37) mod 23) / 4.0;
      end loop;
      Logits (7) := 9.0;

      for Seed in 1 .. 200 loop
         declare
            Whole, Ranked : S.Sampler;
            A, B : Vocab.Token_Id;
         begin
            S.Open (Whole, Config, Vocabulary, S.Seed_Value (Seed), Status);
            S.Open (Ranked, Config, Vocabulary, S.Seed_Value (Seed), Status);
            S.Bias (Whole, 11, 5.0, Status);
            S.Bias (Ranked, 11, 5.0, Status);
            S.Record_Token (Whole, 14);
            S.Record_Token (Ranked, 14);

            for Candidate in 0 .. Vocabulary - 1 loop
               if not Allowed (Vocab.Token_Id (Candidate)) then
                  S.Forbid_For_Step (Whole, Vocab.Token_Id (Candidate));
               end if;
            end loop;
            S.Forbid_Outside_Ranked
              (Ranked, Logits, Allowed'Access, Taken_Count,
               Possible => (if Seed mod 2 = 0 then Possible'Access else null));
            Assert (Taken_Count >= Config.Top_K,
                    "fewer than the top-k were taken:" & Taken_Count'Image);

            S.Sample (Whole, Logits, A, Status);
            S.Sample (Ranked, Logits, B, Status);
            if A /= B then
               Differ := Differ + 1;
            end if;
            S.Close (Whole);
            S.Close (Ranked);
         end;
      end loop;
      Assert (Differ = 0,
              "the ranked mask drew otherwise than the whole one in"
              & Differ'Image & " of 200 seeds");
   end Ranked_Masking_Draws_As_The_Whole_Mask;

   --  No repetition penalty unless one is asked for, as llama.cpp has it:
   --  the recent tokens it reads include the prompt's, and at 1.1 a model
   --  told to repeat what a tool had just answered was pushed off it --
   --  gpt-oss's delegating /work tasks came back in gibberish in two runs
   --  of five.
   procedure No_Repetition_Penalty_Unless_Asked
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Default : constant S.Configuration := (others => <>);
   begin
      Assert (Default.Repeat_Penalty = 1.0,
              "the default repetition penalty is"
              & Model_Runner.Numerics.Real'Image (Default.Repeat_Penalty));
   end No_Repetition_Penalty_Unless_Asked;

   --  Model-file sampling settings fill every key the caller did not name.
   procedure Model_File_Fills_Unset_Sampling_Keys
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Asked : constant S.Configuration := (others => <>);
      File  : S.Configuration := Asked;
      Got   : S.Configuration;
   begin
      File.Temperature := 0.7;
      File.Top_K := 17;
      File.Top_P := 0.8;
      File.Min_P := 0.2;
      File.XTC_Probability := 0.3;
      File.XTC_Threshold := 0.4;
      File.Repeat_Window := 19;
      File.Repeat_Penalty := 1.2;
      File.Mirostat_Tau := 4.0;
      File.Mirostat_Eta := 0.2;
      Got := S.Taking
        (Asked, S.No_Keys, File,
         [S.Temp | S.Top_K | S.Top_P | S.Min_P | S.XTC_Probability
          | S.XTC_Threshold | S.Penalty_Last_N | S.Penalty_Repeat
          | S.Mirostat_Tau | S.Mirostat_Eta => True,
          others => False]);
      Assert (Got.Temperature = File.Temperature
              and then Got.Top_K = File.Top_K
              and then Got.Top_P = File.Top_P
              and then Got.Min_P = File.Min_P
              and then Got.XTC_Probability = File.XTC_Probability
              and then Got.XTC_Threshold = File.XTC_Threshold
              and then Got.Repeat_Window = File.Repeat_Window
              and then Got.Repeat_Penalty = File.Repeat_Penalty
              and then Got.Mirostat_Tau = File.Mirostat_Tau
              and then Got.Mirostat_Eta = File.Mirostat_Eta,
              "model-file sampling keys did not fill the unset configuration");
   end Model_File_Fills_Unset_Sampling_Keys;

   overriding function Name (T : Case_Type) return AUnit.Message_String is
      pragma Unreferenced (T);
   begin
      return AUnit.Format ("sampling, stops and templates");
   end Name;

   --  A sampler with nothing left to choose says so.
   --
   --  Every token can be forbidden, and then there is no answer to give. The
   --  refusal exists and nothing named it; without a test, a sampler that
   --  returned a forbidden token instead would look the same from outside.
   procedure Sampling_Without_Candidates
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      Width  : constant := 8;
      Item   : S.Sampler;
      Status : E.Error_Info;
      Logits : N.Real_Array (0 .. Width - 1) := [others => 0.0];
      Token  : S.Token_Id;
   begin
      S.Open
        (Item, S.Greedy_Configuration, Width, 1, Status);
      Assert (E.Is_Ok (Status), "the sampler did not open");

      --  With one token left, that is the one chosen however small its logit.
      for Index in 1 .. Width - 1 loop
         S.Forbid (Item, S.Token_Id (Index));
      end loop;
      Logits (0) := -100.0;

      S.Sample (Item, Logits, Token, Status);
      Assert (E.Is_Ok (Status),
              "a sampler with one candidate refused: "
              & E.Error_Code'Image (Status.Code));
      Assert (Token = 0,
              "the only permitted token was not chosen:"
              & S.Token_Id'Image (Token));

      --  With none left there is no answer, and saying so is the answer.
      S.Forbid (Item, 0);
      S.Sample (Item, Logits, Token, Status);
      Assert (Status.Code = E.Sampling_No_Candidates,
              "a sampler with every token forbidden chose one anyway: "
              & E.Error_Code'Image (Status.Code));

      S.Close (Item);
   end Sampling_Without_Candidates;

   --  The kernels answer degenerate input instead of trapping on it.
   --
   --  Conformance checks the kernels against an independent implementation,
   --  but only on a model that makes sense. What a hostile file can produce is
   --  a layer of zeros, a weight vector of the wrong length, or logits that
   --  are not finite -- and each of those reaches the arithmetic before any
   --  check the caller performs on the result.
   --
   --  The engine's rule is that the arithmetic stays finite and the caller's
   --  own finiteness check reports the condition. A kernel that divided by a
   --  zero scale instead would take the process with it.
   ------------------------------------------
   -- Gemma_Differs_Where_It_Says_It_Does --
   ------------------------------------------

   --  The three kernels Gemma needs, each against what it should be.
   --
   --  These are the differences that make a Gemma file a Gemma file, and
   --  each of them produces a plausible wrong answer rather than a refusal
   --  when it is missed. The conformance sweep crosses the whole
   --  architecture against an independent implementation, which is what says
   --  they compose; this says what each of them is, against a number worked
   --  out by hand rather than by either implementation.
   procedure Gemma_Differs_Where_It_Says_It_Does
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package K renames Model_Runner.Kernels;

      --  The Gaussian error unit in the form the models were trained
      --  against, at three points worked out from the formula:
      --
      --    0     -> 0
      --    1     -> 0.5 * 1 * (1 + tanh(0.7978845 * 1.044715)) = 0.8411920
      --    -1    -> 0.5 * -1 * (1 + tanh(-0.8332217))          = -0.1588080
      --
      --  The two either side of zero sum to zero's neighbourhood, which is
      --  the property that tells this apart from SiLU: SiLU at 1 is
      --  0.7310586, a twentieth away, and at -1 is -0.2689414.
      Values : N.Real_Array (0 .. 2) := [0.0, 1.0, -1.0];
   begin
      K.GELU (Values);

      Assert (abs (Values (0)) < 1.0E-6,
              "the gate at zero is not zero:" & N.Real'Image (Values (0)));
      Assert (abs (Values (1) - 0.841_192) < 1.0E-4,
              "the gate at one is" & N.Real'Image (Values (1))
              & " where the formula gives 0.841192 -- SiLU would give "
              & "0.731059");
      Assert (abs (Values (2) + 0.158_808) < 1.0E-4,
              "the gate at minus one is" & N.Real'Image (Values (2))
              & " where the formula gives -0.158808 -- SiLU would give "
              & "-0.268941");

      --  A large magnitude saturates rather than overflowing: the argument
      --  to the tangent grows as the cube, so an activation of ten already
      --  asks for the exponential of eighty-seven.
      declare
         Large : N.Real_Array (0 .. 1) := [40.0, -40.0];
      begin
         K.GELU (Large);
         Assert (abs (Large (0) - 40.0) < 1.0E-3,
                 "a large positive value did not pass through:"
                 & N.Real'Image (Large (0)));
         Assert (abs (Large (1)) < 1.0E-3,
                 "a large negative value did not go to zero:"
                 & N.Real'Image (Large (1)));
      end;

      --  And the normalization gain, which is the stored weight and
      --  nothing added to it: a Gemma file already holds the one its
      --  architecture adds, so a gain of zero scales to nothing here, as
      --  it would for any other file. The kernel used to take a flag that
      --  added the one again.
      declare
         Source : constant N.Real_Array (0 .. 3) := [1.0, 1.0, 1.0, 1.0];
         Zeroed : constant N.Real_Array (0 .. 3) := [others => 0.0];
         Plain  : N.Real_Array (0 .. 3) := [others => 9.0];
      begin
         K.RMS_Norm (Source, Zeroed, 1.0E-5, Plain);
         for Index in Plain'Range loop
            Assert (Plain (Index) = 0.0,
                    "a gain of zero did not scale to nothing");
         end loop;
      end;
   end Gemma_Differs_Where_It_Says_It_Does;

   --  The centred normalization Falcon reads its weights through: the mean
   --  subtracted, the standard deviation divided out, a gain and a bias
   --  applied. Worked out by hand rather than against the engine, because a
   --  test that computes the thing it is checking agrees with itself.
   procedure Layer_Norm_Centres_And_Biases
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package K renames Model_Runner.Kernels;

      --  Mean 2.5, deviations -1.5, -0.5, 0.5 and 1.5, so the variance is
      --  1.25 and the standard deviation is 1.118033988749895. The four
      --  normalized values are those deviations divided by it.
      Source : constant N.Real_Array (0 .. 3) := [1.0, 2.0, 3.0, 4.0];
      Whole  : constant N.Real_Array (0 .. 3) := [others => 1.0];
      None   : constant N.Real_Array (0 .. 3) := [others => 0.0];
      Twice  : constant N.Real_Array (0 .. 3) := [others => 2.0];
      Result : N.Real_Array (0 .. 3) := [others => 9.0];

      Wanted : constant N.Real_Array (0 .. 3) :=
        [-1.341_640_786_499_874, -0.447_213_595_499_958,
          0.447_213_595_499_958,  1.341_640_786_499_874];
   begin
      K.Layer_Norm (Source, Whole, None, 0.0, Result);
      for Index in Result'Range loop
         Assert (abs (Result (Index) - Wanted (Index)) < 1.0E-5,
                 "the centred normalization did not produce the value"
                 & " worked out for this input:" & N.Real'Image
                   (Result (Index)));
      end loop;

      --  The gain multiplies what the normalization produced and the bias is
      --  added to it, in that order: a gain of two and a bias of one give
      --  twice the value plus one, not twice the sum.
      K.Layer_Norm (Source, Twice, Whole, 0.0, Result);
      for Index in Result'Range loop
         Assert (abs (Result (Index) - (2.0 * Wanted (Index) + 1.0)) < 1.0E-5,
                 "the gain and the bias were not applied in that order:"
                 & N.Real'Image (Result (Index)));
      end loop;

      --  A vector with no spread at all centres to nothing, and what is left
      --  is the bias. This is where the centred form and the root-mean-square
      --  form differ most visibly: the latter would return the gain.
      declare
         Flat : constant N.Real_Array (0 .. 3) := [others => 7.0];
      begin
         K.Layer_Norm (Flat, Twice, Whole, 0.0, Result);
         for Value of Result loop
            Assert (abs (Value - 1.0) < 1.0E-5,
                    "a vector with no spread did not centre to its bias:"
                    & N.Real'Image (Value));
         end loop;
      end;

      --  A bias of the wrong length is refused the way a gain of the wrong
      --  length is: the target is left zeroed rather than read past.
      declare
         Short : constant N.Real_Array (0 .. 1) := [others => 1.0];
      begin
         K.Layer_Norm (Source, Whole, Short, 0.0, Result);
         for Value of Result loop
            Assert (Value = 0.0,
                    "a bias of the wrong length left something behind in the"
                    & " target");
         end loop;
      end;
   end Layer_Norm_Centres_And_Biases;

   procedure Kernels_Survive_Degenerate_Input
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package K renames Model_Runner.Kernels;

      Zeros  : constant N.Real_Array (0 .. 3) := [others => 0.0];
      Ones   : constant N.Real_Array (0 .. 3) := [others => 1.0];
      Result : N.Real_Array (0 .. 3) := [others => 9.0];
   begin
      --  A layer of zeros has no scale to normalize by. The fallback keeps
      --  the output finite rather than dividing by zero.
      K.RMS_Norm (Zeros, Ones, 0.0, Result);
      for Value of Result loop
         Assert (N.Is_Finite (Value),
                 "normalizing a zero vector produced a value that is not"
                 & " finite");
      end loop;

      --  A weight vector of the wrong length is refused by leaving the target
      --  zeroed, rather than by reading past either array.
      declare
         Short  : constant N.Real_Array (0 .. 1) := [others => 1.0];
         Filled : N.Real_Array (0 .. 3) := [others => 9.0];
      begin
         K.RMS_Norm (Zeros, Short, 1.0E-5, Filled);
         for Value of Filled loop
            Assert (Value = 0.0,
                    "a length mismatch left something behind in the target");
         end loop;
      end;

      --  Softmax over logits that are not finite leaves the target alone
      --  rather than propagating them into a distribution.
      declare
         Broken : N.Real_Array (0 .. 3) := [others => 0.0];
         Usable : Boolean;
      begin
         Broken (1) := N.Real'Last;
         Broken (2) := -N.Real'Last;
         K.Softmax (Broken, Usable);
         for Value of Broken loop
            Assert (N.Is_Finite (Value),
                    "softmax produced a value that is not finite");
         end loop;
      end;

      --  And an ordinary vector still normalizes to one, so none of the
      --  above can come from kernels that decline to compute.
      declare
         Ordinary : N.Real_Array (0 .. 3) := [1.0, 2.0, 3.0, 4.0];
         Total    : N.Real := 0.0;
         Usable   : Boolean;
      begin
         K.Softmax (Ordinary, Usable);
         Assert (Usable, "an ordinary softmax was reported unusable");
         for Value of Ordinary loop
            Total := Total + Value;
         end loop;
         Assert (abs (Total - 1.0) < 1.0E-5,
                 "an ordinary softmax did not sum to one:"
                 & N.Real'Image (Total));
      end;
   end Kernels_Survive_Degenerate_Input;

   --  Whatever it is given, the sampler returns a usable token or says it
   --  cannot.
   --
   --  The token this returns is used as an index: into the vocabulary to find
   --  its text, into the cache to place its position, into the history for
   --  the repetition penalty. A token outside the vocabulary would be a fault
   --  in three places at once, and the hand-written cases each exercise one
   --  setting at a time.
   --
   --  So this varies all of them together, over logits that include the
   --  values a model produces when something has gone wrong, and asks for the
   --  property the rest of the engine relies on: either an error, or a token
   --  that is inside the vocabulary and not one that was forbidden.
   procedure Any_Sampling_Returns_A_Usable_Token
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Interfaces.Unsigned_64;

      Width : constant := 16;

      State : Interfaces.Unsigned_64 := 3_141_592_653_589_793_238;

      function Draw (Bound : Positive) return Natural is
      begin
         State := State xor Interfaces.Shift_Left (State, 13);
         State := State xor Interfaces.Shift_Right (State, 7);
         State := State xor Interfaces.Shift_Left (State, 17);
         return Natural (State mod Interfaces.Unsigned_64 (Bound));
      end Draw;

      --  A logit, including the values that mean something went wrong.
      function Some_Logit return N.Real is
      begin
         case Draw (8) is
            when 0 => return 0.0;
            when 1 => return 1.0;
            when 2 => return -1.0;
            when 3 => return N.Real (Draw (2_000)) / 100.0 - 10.0;
            when 4 => return N.Real'Last;
            when 5 => return -N.Real'Last;
            when 6 => return N.Real (Draw (1_000_000));
            when others => return N.Real (Draw (100)) / 1000.0;
         end case;
      end Some_Logit;

      Errored : Natural := 0;
      Sampled  : Natural := 0;
      Refused  : Natural := 0;
   begin
      for Case_Number in 1 .. 2_000 loop
         declare
            Config  : S.Configuration;
            Item    : S.Sampler;
            Logits  : N.Real_Array (0 .. Width - 1);
            Token   : S.Token_Id;
            Status  : E.Error_Info;
            Opened  : E.Error_Info;
            Forbid  : constant Natural := Draw (Width);
            Barred  : array (0 .. Width - 1) of Boolean := [others => False];
         begin
            --  Every setting varied together, including the combinations a
            --  person writing cases would not think to pair.
            Config.Temperature := N.Real (Draw (300)) / 100.0;
            Config.Top_K := Draw (Width + 4);
            Config.Top_P := N.Real (Draw (101)) / 100.0;
            Config.Min_P := N.Real (Draw (101)) / 100.0;
            Config.Repeat_Penalty := N.Real (Draw (300)) / 100.0;
            Config.Repeat_Window := Draw (Width + 4);

            S.Open (Item, Config, Width,
                    Interfaces.Unsigned_64 (Case_Number), Opened);

            if E.Is_Ok (Opened) then
               for Index in Logits'Range loop
                  Logits (Index) := Some_Logit;
               end loop;

               for Ignored in 1 .. Forbid loop
                  declare
                     Barring : constant Natural := Draw (Width);
                  begin
                     S.Forbid (Item, S.Token_Id (Barring));
                     Barred (Barring) := True;
                  end;
               end loop;

               S.Sample (Item, Logits, Token, Status);

               if E.Is_Ok (Status) then
                  Sampled := Sampled + 1;
                  Assert (Token >= 0 and then Natural (Token) < Width,
                          "case" & Natural'Image (Case_Number)
                          & " chose a token outside the vocabulary:"
                          & S.Token_Id'Image (Token));
                  Assert (not Barred (Natural (Token)),
                          "case" & Natural'Image (Case_Number)
                          & " chose a forbidden token:"
                          & S.Token_Id'Image (Token));
               else
                  --  Said it cannot: an error, never a token.
                  Errored := Errored + 1;
               end if;
            else
               --  A configuration the sampler will not accept is a refusal
               --  too, and refusing before opening is the safest of the
               --  outcomes.
               Refused := Refused + 1;
            end if;

            S.Close (Item);
         end;
      end loop;

      --  Every case one of the three: a token, an error, a refusal.
      Assert (Sampled + Errored + Refused = 2_000,
              "only" & Natural'Image (Sampled + Errored + Refused)
              & " of two thousand configurations were answered");

      --  And that they were answered both ways. Every configuration being
      --  refused before it opened would satisfy the count above while
      --  sampling nothing at all, and the property this exists for -- that
      --  a token which comes back is one the vocabulary has -- would then
      --  be tested by no case.
      Assert (Sampled > 1_000,
              "only" & Natural'Image (Sampled)
              & " configurations reached a token, so the check on which "
              & "token came back had almost nothing to look at");

      --  Refusals are the thin side here: the generator draws mostly
      --  configurations the sampler accepts, and about one in a hundred is
      --  turned away before it opens. That is the shape this test has, and
      --  the bound is set to catch it collapsing rather than to claim the
      --  refusal path is well covered -- which it is not, here. The
      --  refusals that matter are held by name elsewhere, one condition at
      --  a time.
      Assert (Refused > 5,
              "only" & Natural'Image (Refused)
              & " configurations were refused, so the generator has stopped "
              & "producing any that are");
   end Any_Sampling_Returns_A_Usable_Token;

   --  The stop-string matcher agrees with a plain reading of its rule.
   --
   --  The rule is that the earliest match wins and the longest at that
   --  position wins among those. The engine's matcher is written to scan once
   --  and stop early; this test writes the rule out the slow, obvious way and
   --  compares them over generated sets and buffers.
   --
   --  Comparing an implementation against itself proves nothing, which is the
   --  trap a streaming test in this suite fell into. The reference below is
   --  written from the rule rather than from the code, so a disagreement is a
   --  fault in one of them and not a restatement.
   --
   --  What rests on it: the text before a match is released and the match
   --  itself never is, so a matcher that reported a position one byte late
   --  would emit the first byte of a stop string to the reader.
   procedure Stop_Matching_Agrees_With_Its_Rule
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Interfaces.Unsigned_64;

      State : Interfaces.Unsigned_64 := 1_442_695_040_888_963_407;

      function Draw (Bound : Positive) return Natural is
      begin
         State := State xor Interfaces.Shift_Left (State, 13);
         State := State xor Interfaces.Shift_Right (State, 7);
         State := State xor Interfaces.Shift_Left (State, 17);
         return Natural (State mod Interfaces.Unsigned_64 (Bound));
      end Draw;

      --  Two letters, so that matches and overlaps are common rather than
      --  rare enough to make the comparison decorative.
      function Letters (Length : Natural) return String is
         Result : String (1 .. Length);
      begin
         for Index in Result'Range loop
            Result (Index) := (if Draw (2) = 0 then 'a' else 'b');
         end loop;
         return Result;
      end Letters;

      Matched : Natural := 0;
   begin
      for Case_Number in 1 .. 2_000 loop
         declare
            Count  : constant Natural := 1 + Draw (4);
            Buffer : constant String := Letters (Draw (21));

            type Piece is record
               Text : String (1 .. 5);
               Size : Natural;
            end record;

            Wanted : array (1 .. 4) of Piece;
            Set    : Model_Runner.Stops.Set;
            Status : E.Error_Info;

            Found_First  : Natural;
            Found_Length : Natural;

            Rule_First  : Natural := 0;
            Rule_Length : Natural := 0;
         begin
            Model_Runner.Stops.Open (Set);

            for Index in 1 .. Count loop
               declare
                  Text : constant String := Letters (1 + Draw (5));
               begin
                  Wanted (Index).Size := Text'Length;
                  Wanted (Index).Text (1 .. Text'Length) := Text;
                  Model_Runner.Stops.Add_String (Set, Text, Status);
               end;
            end loop;

            --  The rule, written out: walk the buffer from the left, and at
            --  the first position where anything matches take the longest.
            Position_Loop :
            for Start in Buffer'Range loop
               for Index in 1 .. Count loop
                  declare
                     Text : String renames
                       Wanted (Index).Text (1 .. Wanted (Index).Size);
                  begin
                     if Start + Text'Length - 1 <= Buffer'Last
                       and then Buffer (Start .. Start + Text'Length - 1) = Text
                       and then Text'Length > Rule_Length
                     then
                        Rule_First := Start;
                        Rule_Length := Text'Length;
                     end if;
                  end;
               end loop;

               exit Position_Loop when Rule_First /= 0;
            end loop Position_Loop;

            Model_Runner.Stops.Scan (Set, Buffer, Found_First, Found_Length);

            Assert (Found_First = Rule_First and then Found_Length = Rule_Length,
                    "case" & Natural'Image (Case_Number)
                    & " over """ & Buffer & """: the matcher said"
                    & Natural'Image (Found_First) & " for"
                    & Natural'Image (Found_Length)
                    & " and the rule says" & Natural'Image (Rule_First)
                    & " for" & Natural'Image (Rule_Length));

            if Rule_First /= 0 then
               Matched := Matched + 1;
            end if;

            Model_Runner.Stops.Close (Set);
         end;
      end loop;

      --  Reached, rather than agreeing because nothing ever matched.
      Assert (Matched > 1_000,
              "too few buffers contained a stop string to be comparing:"
              & Natural'Image (Matched));
   end Stop_Matching_Agrees_With_Its_Rule;

   --------------------
   -- Register_Tests --
   --------------------

   --  A mask that belongs to one step does not outlive it.
   --
   --  Two kinds of mask share one sampler. A permanent one -- the
   --  beginning-of-sequence marker -- is set once and meant to stay; a
   --  grammar sets and clears its own at every step, because what may
   --  follow here is not what may follow next. Clearing the second kind
   --  must leave the first, and a step mask must not survive its step.
   procedure Step_Mask_Does_Not_Outlive_Its_Step
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      Words  : constant := 4;
      Logits : constant N.Real_Array (0 .. Words - 1) :=
        [0.0, 10.0, 5.0, 1.0];

      Item   : S.Sampler;
      Token  : Vocab.Token_Id;
      Status : E.Error_Info;
   begin
      S.Open (Item, S.Greedy_Configuration, Words, 1, Status);
      Assert (E.Is_Ok (Status), "the sampler did not open");

      --  Greedy, so the largest logit wins unless something masks it.
      S.Sample (Item, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token = 1,
              "the largest logit was not chosen");

      --  Permanently out, and out it stays.
      S.Forbid (Item, 1);
      S.Sample (Item, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token = 2,
              "a forbidden token was chosen");

      --  Out for this step only.
      S.Forbid_For_Step (Item, 2);
      S.Sample (Item, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token = 3,
              "a token masked for the step was chosen");

      --  Released: the step mask is gone and the permanent one is not.
      S.Release_Step_Mask (Item);
      S.Sample (Item, Logits, Token, Status);
      Assert (E.Is_Ok (Status) and then Token = 2,
              "releasing the step mask did not restore what it masked, or "
              & "released the permanent mask with it: chose"
              & Vocab.Token_Id'Image (Token));

      S.Close (Item);
   end Step_Mask_Does_Not_Outlive_Its_Step;

   --  Selecting the highest few and sorting all of them choose the same
   --  token.
   --
   --  A small top-k out of a large vocabulary is selected rather than
   --  sorted, because sorting thirty-two thousand candidates to look at
   --  forty of them is most of what sampling used to cost. The two are
   --  meant to be indistinguishable: the order candidates are ranked by is
   --  total -- the logit, then the token, so that equal logits still have
   --  an order -- and any correct way of taking the first k of a total
   --  order takes the same k in the same places.
   --
   --  Held here by construction. The logits below give ten tokens a real
   --  probability and the rest none worth keeping, so a top-k of twenty
   --  and a top-k of seven hundred describe the same surviving set; what
   --  differs between the two runs is only which of the two code paths
   --  produced it. Ties are deliberate, because a tie is where two orders
   --  that disagree would disagree.
   procedure Selecting_And_Sorting_Agree
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      Words  : constant := 1_000;
      Logits : N.Real_Array (0 .. Words - 1) := [others => -1000.0];

      --  What one sampler makes of them, at a given top-k.
      function Drawn (Top_K : Natural; Seed : Natural) return Vocab.Token_Id
      is
         Item     : S.Sampler;
         Settings : S.Configuration;
         Token    : Vocab.Token_Id;
         Status   : E.Error_Info;
      begin
         Settings.Temperature := 1.0;
         Settings.Top_K := Top_K;
         Settings.Top_P := 1.0;
         Settings.Min_P := 0.05;
         Settings.Repeat_Penalty := 1.0;

         S.Open (Item, Settings, Words, S.Seed_Value (Seed), Status);
         Assert (E.Is_Ok (Status), "the sampler did not open");

         S.Sample (Item, Logits, Token, Status);
         Assert (E.Is_Ok (Status),
                 "sampling failed: " & E.Error_Code'Image (Status.Code));

         S.Close (Item);
         return Token;
      end Drawn;
   begin
      --  Ten that matter, two pairs of which are exactly equal.
      Logits (3) := 2.0;
      Logits (17) := 2.0;
      Logits (42) := 1.9;
      Logits (99) := 1.9;
      Logits (128) := 1.8;
      Logits (255) := 1.7;
      Logits (301) := 1.6;
      Logits (512) := 1.5;
      Logits (700) := 1.4;
      Logits (999) := 1.3;

      for Seed in 1 .. 24 loop
         declare
            --  Twenty is selected; seven hundred is sorted.
            Blocked : constant Vocab.Token_Id := Drawn (20, Seed);
            Picked : constant Vocab.Token_Id := Drawn (100, Seed);
            Sorted : constant Vocab.Token_Id := Drawn (700, Seed);
         begin
            Assert (Blocked = Picked and then Picked = Sorted,
                    "block selection, array selection and sorting all "
                    & "chose differently at seed" & Natural'Image (Seed)
                    & ":" & Vocab.Token_Id'Image (Blocked)
                    & "," & Vocab.Token_Id'Image (Picked)
                    & " against" & Vocab.Token_Id'Image (Sorted));
         end;
      end loop;
   end Selecting_And_Sorting_Agree;

   --  A team does not change the token, whatever it is cut into.
   --
   --  Sampling walks the vocabulary twice a token -- once for logits that
   --  are not numbers, once for the highest -- and both walks are now
   --  handed to whatever team the caller has. Both are reductions, so what
   --  makes that sound is not that the work is independent but that no
   --  block reduces into a shared place: the vocabulary is cut into blocks
   --  whose boundaries do not depend on the team, each block answers into a
   --  slot of its own, and the slots are combined in block order
   --  afterwards.
   --
   --  So the assertion is equality, at every worker count and against no
   --  team at all. And it is not one draw: the greedy path breaks a tie
   --  towards the lowest token identifier, which a combination in the wrong
   --  order would get wrong only when two blocks hold the same highest
   --  value -- so the run below plants exactly that, twice, in blocks that
   --  are far apart.
   procedure A_Team_Does_Not_Change_The_Token
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      package CPU renames Model_Runner.Backend.CPU;
      use type Model_Runner.Shares.Team_Access;

      Vocabulary : constant := 4096;

      Logits : N.Real_Array (0 .. Vocabulary - 1);
      Broken : N.Real_Array (0 .. Vocabulary - 1);
      Rules  : S.Configuration;

      --  What each worker count answered, gathered rather than asserted.
      --
      --  Nothing is asserted while a pool is alive. An assertion that fails
      --  raises, and a raise inside the block that declares a pool leaves
      --  the frame through finalization while its workers are still
      --  waiting -- which is a hang rather than a failure, and a mutation
      --  that hangs is a mutation nobody can read. So the loop collects and
      --  the assertions come after it, where there is no pool left.
      type Answer is record
         Alone      : Model_Runner.Tokenizer.Token_Id :=
           Model_Runner.Tokenizer.No_Token;
         Shared     : Model_Runner.Tokenizer.Token_Id :=
           Model_Runner.Tokenizer.No_Token;
         Had_Team   : Boolean := False;
         Both_Ok    : Boolean := False;
         Said_Alone : Long_Long_Integer := -1;
         Said_Team  : Long_Long_Integer := -1;
      end record;

      Answers : array (CPU.Worker_Count range 1 .. 8) of Answer;
   begin
      --  A spread with no repeats but for the ties planted below, so that a
      --  walk reading the wrong element answers differently.
      for Index in Logits'Range loop
         Logits (Index) :=
           N.Real (Integer (Index) mod 977) * 0.001
           - N.Real (Integer (Index) / 977) * 0.5;
      end loop;

      --  The highest value twice, a long way apart, and again lower down.
      --  The lower identifier of each pair is the answer.
      Logits (11) := 9.0;
      Logits (3000) := 9.0;
      Logits (500) := 8.5;
      Logits (2500) := 8.5;

      Broken := Logits;

      Fixtures.Put_Infinity (Broken, 2222);
      Fixtures.Put_Infinity (Broken, 3333);

      Rules.Temperature := 0.0;

      for Workers in Answers'Range loop
         declare
            Pool : aliased CPU.Pool (Workers);
            Team : constant Model_Runner.Shares.Team_Access :=
              CPU.Sharing (Pool'Unchecked_Access);

            Sampler : S.Sampler;

            Alone, Shared, Bad_Alone, Bad_Team :
              Model_Runner.Tokenizer.Token_Id;
            One, Two, Three, Four, Opened : E.Error_Info;
         begin
            Answers (Workers).Had_Team := Team /= null;

            S.Open (Sampler, Rules, Vocabulary, 1234, Opened);

            S.Sample (Sampler, Logits, Alone, One);
            S.Sample (Sampler, Logits, Shared, Two, Team);
            S.Sample (Sampler, Broken, Bad_Alone, Three);
            S.Sample (Sampler, Broken, Bad_Team, Four, Team);

            Answers (Workers).Alone := Alone;
            Answers (Workers).Shared := Shared;
            Answers (Workers).Both_Ok :=
              E.Is_Ok (Opened) and then E.Is_Ok (One) and then E.Is_Ok (Two)
              and then Three.Code = E.Sampling_Non_Finite_Logit
              and then Four.Code = E.Sampling_Non_Finite_Logit;

            if Three.Code = E.Sampling_Non_Finite_Logit then
               Answers (Workers).Said_Alone := Three.Parameters (1).Int_Value;
            end if;

            if Four.Code = E.Sampling_Non_Finite_Logit then
               Answers (Workers).Said_Team := Four.Parameters (1).Int_Value;
            end if;

            S.Close (Sampler);
            CPU.Close (Pool);
         exception
            --  Closed on the way out as well: a pool left open by an
            --  exception kept its workers waiting, and leaving the block
            --  waited on them for ever instead of saying what went wrong.
            when others =>
               CPU.Close (Pool);
               raise;
         end;
      end loop;

      for Workers in Answers'Range loop
         declare
            Said : constant String :=
              " at" & CPU.Worker_Count'Image (Workers) & " workers";
         begin
            Assert (Answers (Workers).Had_Team,
                    "a pool that exists answered no team" & Said);
            Assert (Answers (Workers).Both_Ok,
                    "a sampling call answered wrongly" & Said);
            Assert (Answers (Workers).Alone = Answers (Workers).Shared,
                    "a team chose"
                    & Model_Runner.Tokenizer.Token_Id'Image
                        (Answers (Workers).Shared)
                    & " where no team chose"
                    & Model_Runner.Tokenizer.Token_Id'Image
                        (Answers (Workers).Alone) & Said);
            Assert (Answers (Workers).Alone = 11,
                    "the tie did not go to the lowest identifier:"
                    & Model_Runner.Tokenizer.Token_Id'Image
                        (Answers (Workers).Alone) & Said);
            Assert (Answers (Workers).Said_Alone
                    = Answers (Workers).Said_Team,
                    "the team named token"
                    & Long_Long_Integer'Image (Answers (Workers).Said_Team)
                    & " where no team named"
                    & Long_Long_Integer'Image (Answers (Workers).Said_Alone)
                    & Said);
            Assert (Answers (Workers).Said_Alone = 2222,
                    "the first logit that is not a number was not the one "
                    & "reported" & Said);
         end;
      end loop;

      --  And a team that is not there is a null access, which every caller
      --  already handles by doing the work itself.
      Assert (CPU.Sharing (null) = null,
              "a pool that is not there answered a team");
   end A_Team_Does_Not_Change_The_Token;

   --  Speculative sampling's guarantee: a token drawn by proposing from the
   --  draft q, accepting with probability min(1, p/q) and, on rejection,
   --  drawing from the residual max(0, p - q), is distributed as the target p.
   --  This runs the exact primitives the drafting loop uses -- Sample with its
   --  Probs, Draw_Uniform, Sample_Residual -- over a draft and a target that
   --  disagree sharply, and the emitted tokens land on p, not q.
   procedure Speculative_Sampling_Keeps_The_Target
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      type Prob_Access is access N.Real_Array;
      procedure Free is new Ada.Unchecked_Deallocation
        (N.Real_Array, Prob_Access);

      Sampler : S.Sampler;
      Config  : S.Configuration;
      Status  : E.Error_Info;

      P : constant N.Real_Array (0 .. 3) := [0.4, 0.3, 0.2, 0.1];
      Q : constant N.Real_Array (0 .. 3) := [0.1, 0.2, 0.3, 0.4];
      Log_P, Log_Q : N.Real_Array (0 .. 3);

      P_Probs : Prob_Access := new N.Real_Array (0 .. 3);
      Q_Probs : Prob_Access := new N.Real_Array (0 .. 3);

      Trials : constant := 400_000;
      Tally  : array (N.Element_Count range 0 .. 3) of Natural :=
        [others => 0];
      X, Emit : Vocab.Token_Id;
      R       : N.Real;
   begin
      for I in P'Range loop
         Log_P (I) := N.Real (N.Log (N.Wide_Real (P (I))));
         Log_Q (I) := N.Real (N.Log (N.Wide_Real (Q (I))));
      end loop;

      --  A plain softmax, every filter and penalty disabled, so Sample's Probs
      --  is exactly the distribution its logits name.
      Config := S.Greedy_Configuration;
      Config.Temperature := 1.0;
      Config.Top_K := 0;
      Config.Top_P := 1.0;
      Config.Min_P := 0.0;
      Config.Top_A := 0.0;
      Config.Repeat_Penalty := 1.0;
      Config.Typical_P := 1.0;
      Config.Tail_Free := 1.0;

      S.Open (Sampler, Config, 4, 20240607, Status);
      Assert (E.Is_Ok (Status), "the sampler would not open");

      --  p, once: it does not change between trials.
      S.Sample (Sampler, Log_P, X, Status, Probs => P_Probs);
      Assert (E.Is_Ok (Status), "sampling p failed");

      for Trial in 1 .. Trials loop
         --  Draw a proposal from q and its distribution.
         S.Sample (Sampler, Log_Q, X, Status, Probs => Q_Probs);
         Assert (E.Is_Ok (Status), "sampling q failed");
         S.Draw_Uniform (Sampler, R);

         declare
            P_X : constant N.Real := P_Probs (N.Element_Count (X));
            Q_X : constant N.Real := Q_Probs (N.Element_Count (X));
         begin
            if Q_X <= 0.0 or else R * Q_X <= P_X then
               Emit := X;
            else
               S.Sample_Residual (Sampler, P_Probs.all, Q_Probs.all,
                                  Emit, Status);
               Assert (E.Is_Ok (Status), "the residual would not draw");
            end if;
         end;

         Tally (N.Element_Count (Emit)) :=
           Tally (N.Element_Count (Emit)) + 1;
      end loop;

      S.Close (Sampler);
      Free (P_Probs);
      Free (Q_Probs);

      for I in P'Range loop
         declare
            Got : constant N.Real := N.Real (Tally (I)) / N.Real (Trials);
         begin
            Assert (abs (Got - P (I)) < 0.01,
                    "token" & N.Element_Count'Image (I) & " came out at"
                    & N.Real'Image (Got) & ", target is"
                    & N.Real'Image (P (I)) & " -- the draft's is"
                    & N.Real'Image (Q (I)));
         end;
      end loop;
   end Speculative_Sampling_Keeps_The_Target;

   --  And under a grammar: the token speculative sampling gives, kept where
   --  the grammar takes it and drawn again where it does not -- unmasked
   --  first, then under the mask, as a drafted round under a grammar does
   --  -- is distributed as the target restricted to what the grammar takes.
   procedure Speculative_Sampling_Keeps_The_Grammar_Share
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      type Prob_Access is access N.Real_Array;
      procedure Free is new Ada.Unchecked_Deallocation
        (N.Real_Array, Prob_Access);

      Sampler : S.Sampler;
      Config  : S.Configuration;
      Status  : E.Error_Info;

      P : constant N.Real_Array (0 .. 3) := [0.4, 0.3, 0.2, 0.1];
      Q : constant N.Real_Array (0 .. 3) := [0.1, 0.2, 0.3, 0.4];
      --  The grammar refuses token 2: the target's share elsewhere is p/0.8.
      Refused : constant Vocab.Token_Id := 2;
      Log_P, Log_Q : N.Real_Array (0 .. 3);

      P_Probs : Prob_Access := new N.Real_Array (0 .. 3);
      Q_Probs : Prob_Access := new N.Real_Array (0 .. 3);

      Trials : constant := 400_000;
      Tally  : array (N.Element_Count range 0 .. 3) of Natural :=
        [others => 0];
      X, Emit : Vocab.Token_Id;
      R       : N.Real;
   begin
      for I in P'Range loop
         Log_P (I) := N.Real (N.Log (N.Wide_Real (P (I))));
         Log_Q (I) := N.Real (N.Log (N.Wide_Real (Q (I))));
      end loop;

      Config := S.Greedy_Configuration;
      Config.Temperature := 1.0;
      Config.Top_K := 0;
      Config.Top_P := 1.0;
      Config.Min_P := 0.0;
      Config.Top_A := 0.0;
      Config.Repeat_Penalty := 1.0;
      Config.Typical_P := 1.0;
      Config.Tail_Free := 1.0;

      S.Open (Sampler, Config, 4, 20240608, Status);
      Assert (E.Is_Ok (Status), "the sampler would not open");

      S.Sample (Sampler, Log_P, X, Status, Probs => P_Probs);
      Assert (E.Is_Ok (Status), "sampling p failed");

      for Trial in 1 .. Trials loop
         S.Sample (Sampler, Log_Q, X, Status, Probs => Q_Probs);
         Assert (E.Is_Ok (Status), "sampling q failed");
         S.Draw_Uniform (Sampler, R);

         declare
            P_X : constant N.Real := P_Probs (N.Element_Count (X));
            Q_X : constant N.Real := Q_Probs (N.Element_Count (X));
         begin
            if Q_X <= 0.0 or else R * Q_X <= P_X then
               Emit := X;
            else
               S.Sample_Residual (Sampler, P_Probs.all, Q_Probs.all,
                                  Emit, Status);
               Assert (E.Is_Ok (Status), "the residual would not draw");
            end if;
         end;

         if Emit = Refused then
            S.Sample (Sampler, Log_P, Emit, Status);
            if Emit = Refused then
               S.Forbid_For_Step (Sampler, Refused);
               S.Sample (Sampler, Log_P, Emit, Status);
               S.Release_Step_Mask (Sampler);
            end if;
            Assert (E.Is_Ok (Status), "the draw under the mask failed");
         end if;

         Tally (N.Element_Count (Emit)) :=
           Tally (N.Element_Count (Emit)) + 1;
      end loop;

      S.Close (Sampler);
      Free (P_Probs);
      Free (Q_Probs);

      for I in P'Range loop
         declare
            Want : constant N.Real :=
              (if Vocab.Token_Id (I) = Refused then 0.0 else P (I) / 0.8);
            Got  : constant N.Real := N.Real (Tally (I)) / N.Real (Trials);
         begin
            Assert (abs (Got - Want) < 0.01,
                    "token" & N.Element_Count'Image (I) & " came out at"
                    & N.Real'Image (Got) & ", the grammar's share is"
                    & N.Real'Image (Want));
         end;
      end loop;
   end Speculative_Sampling_Keeps_The_Grammar_Share;

   ------------------------------------------
   -- Screened_Walks_Choose_As_Full_Ones --
   ------------------------------------------

   --  The greedy choice and the top-k few over a large vocabulary are what
   --  asking every token gives, with forbidden tokens, a penalized window
   --  and ties about.
   --
   --  Both walks pass a token over on its logit as it stands when it cannot
   --  beat what they hold, which is exact only because a penalty of one or
   --  more lowers and a positive temperature keeps order -- and the top-k
   --  walk compares against what its last kept token was before the
   --  temperature, not after. Each is checked here against the choice made
   --  by hand: the favourites forbidden or penalized so that the answer is
   --  not simply the highest logit, and the logits on a coarse grid so that
   --  ties are everywhere.
   procedure Screened_Walks_Choose_As_Full_Ones
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Size : constant := 20_011;

      type Logit_Access is access N.Real_Array;
      procedure Free is
        new Ada.Unchecked_Deallocation (N.Real_Array, Logit_Access);

      Logits : Logit_Access := new N.Real_Array (0 .. Size - 1);
      Probs  : aliased N.Real_Array := [0 .. Size - 1 => 0.0];

      Penalty : constant N.Real := 1.5;
      Said    : array (1 .. 12) of Vocab.Token_Id;
      Barred  : array (1 .. 6) of Vocab.Token_Id;

      function Is_Said (Token : Natural) return Boolean is
        (for some Each of Said => Natural (Each) = Token);
      function Is_Barred (Token : Natural) return Boolean is
        (for some Each of Barred => Natural (Each) = Token);

      function Adjusted (Token : Natural) return N.Real is
        (if Is_Said (Token)
         then (if Logits (N.Element_Count (Token)) > 0.0
               then Logits (N.Element_Count (Token)) / Penalty
               else Logits (N.Element_Count (Token)) * Penalty)
         else Logits (N.Element_Count (Token)));

      --  Before the other in the order both walks keep: higher first, the
      --  lower token among equals.
      function Before (Left, Right : Natural) return Boolean is
        (Adjusted (Left) > Adjusted (Right)
         or else (Adjusted (Left) = Adjusted (Right) and then Left < Right));

      --  The same by the logits as they stand, before anything is said.
      function Raw_Before (Left, Right : Natural) return Boolean is
        (Logits (N.Element_Count (Left)) > Logits (N.Element_Count (Right))
         or else (Logits (N.Element_Count (Left))
                    = Logits (N.Element_Count (Right))
                  and then Left < Right));

      Seed : Interfaces.Unsigned_32 := 12_345;

      function Next return Natural is
         use type Interfaces.Unsigned_32;
      begin
         Seed := Seed * 1_664_525 + 1_013_904_223;
         return Natural (Interfaces.Shift_Right (Seed, 8));
      end Next;
   begin
      for Trial in 1 .. 6 loop
         --  On a grid of halves, mostly low, with a few high ones: the ties.
         for Index in Logits'Range loop
            Logits (Index) := N.Real (Next mod 40) * 0.5 - 12.0;
         end loop;
         for Count in 1 .. 60 loop
            Logits (N.Element_Count (Next mod Size)) :=
              N.Real (Next mod 8) * 0.5 + 8.0;
         end loop;

         --  A tie above all the rest that the lanes of one block must
         --  settle: the earlier token in the later lane. And one higher
         --  still, which the favourite's penalty below takes under it.
         Logits (7) := 12.5;
         Logits (9) := 12.5;
         Logits (15) := 12.5;
         Logits (30) := 13.0;

         --  The highest few, and a few elsewhere, forbidden or said.
         declare
            Order : array (1 .. 24) of Natural := [others => 0];
            Held  : Natural := 0;
         begin
            for Index in 0 .. Size - 1 loop
               if Held < Order'Last or else Raw_Before (Index, Order (Held))
               then
                  declare
                     Place : Natural := Natural'Min (Held + 1, Order'Last);
                  begin
                     Held := Place;
                     while Place > 1
                       and then Raw_Before (Index, Order (Place - 1))
                     loop
                        Order (Place) := Order (Place - 1);
                        Place := Place - 1;
                     end loop;
                     Order (Place) := Index;
                  end;
               end if;
            end loop;

            for Place in Barred'Range loop
               Barred (Place) :=
                 Vocab.Token_Id
                   (if Place <= 3 then Order (Place * 2 + 3 + Trial mod 2)
                    else Next mod Size);
            end loop;
            --  The favourite always said, so that the greedy answer is
            --  one the penalty moved.
            for Place in Said'Range loop
               Said (Place) :=
                 Vocab.Token_Id
                   (if Place = 1 then Order (1)
                    elsif Place <= 6 then Order (Place * 3 + Trial mod 3)
                    else Next mod Size);
            end loop;
         end;

         --  The negative ones among the said, so that a penalty that
         --  multiplies is exercised as well as one that divides.
         Logits (N.Element_Count (Said (Said'Last))) := -3.0;

         for Greedy in Boolean loop
            declare
               Sampler : S.Sampler;
               Config  : S.Configuration :=
                 (if Greedy then S.Greedy_Configuration
                  else S.Configuration'(others => <>));
               Status  : E.Error_Info;
               Token   : Vocab.Token_Id;
            begin
               Config.Repeat_Penalty := Penalty;
               Config.Repeat_Window := Said'Length;
               if not Greedy then
                  Config.Temperature := 0.7;
                  Config.Top_K := 40;
                  Config.Top_P := 1.0;
                  Config.Min_P := 0.0;
               end if;

               S.Open (Sampler, Config, Size, 7, Status);
               Assert (E.Is_Ok (Status), "the sampler would not open");
               for Each of Said loop
                  S.Record_Token (Sampler, Each);
               end loop;
               for Place in Barred'Range loop
                  if Place mod 2 = 0 then
                     S.Forbid (Sampler, Barred (Place));
                  else
                     S.Forbid_For_Step (Sampler, Barred (Place));
                  end if;
               end loop;

               S.Sample
                 (Sampler, Logits.all, Token, Status,
                  Probs => Probs'Unchecked_Access);
               Assert (E.Is_Ok (Status), "the sampler refused the logits");

               --  By hand: every token asked.
               declare
                  Kept  : array (1 .. 40) of Natural := [others => 0];
                  Held  : Natural := 0;
               begin
                  for Index in 0 .. Size - 1 loop
                     if not Is_Barred (Index)
                       and then (Held < Kept'Last
                                 or else Before (Index, Kept (Held)))
                     then
                        declare
                           Place : Natural :=
                             Natural'Min (Held + 1, Kept'Last);
                        begin
                           Held := Place;
                           while Place > 1
                             and then Before (Index, Kept (Place - 1))
                           loop
                              Kept (Place) := Kept (Place - 1);
                              Place := Place - 1;
                           end loop;
                           Kept (Place) := Index;
                        end;
                     end if;
                  end loop;

                  if Greedy then
                     Assert (Natural (Token) = Kept (1),
                             "trial" & Trial'Image & ": greedy chose"
                             & Token'Image & " where asking every token "
                             & "chose" & Kept (1)'Image);
                  else
                     for Index in 0 .. Size - 1 loop
                        declare
                           Chosen : constant Boolean :=
                             (for some Each of Kept => Each = Index);
                        begin
                           Assert
                             (Chosen = (Probs (N.Element_Count (Index)) > 0.0),
                              "trial" & Trial'Image & ": token"
                              & Index'Image
                              & (if Chosen then " is one of the top 40 "
                                 & "and was given no chance"
                                 else " is not one of the top 40 and was "
                                 & "given a chance"));
                        end;
                     end loop;
                  end if;
               end;

               S.Close (Sampler);
            end;
         end loop;
      end loop;

      --  A logit that is not a number, late in the vocabulary, is still
      --  found by both: the walks pass tokens over on a comparison that
      --  such a logit fails.
      declare
         pragma Suppress (Validity_Check);
      begin
         Logits (Size - 3) := N.From_Bits (16#7FC0_0000#);
         for Greedy in Boolean loop
            declare
               Sampler : S.Sampler;
               Status  : E.Error_Info;
               Token   : Vocab.Token_Id;
            begin
               S.Open
                 (Sampler,
                  (if Greedy then S.Greedy_Configuration
                   else S.Configuration'(others => <>)),
                  Size, 7, Status);
               S.Sample (Sampler, Logits.all, Token, Status);
               Assert (Status.Code = E.Sampling_Non_Finite_Logit,
                       "a logit that is not a number went unnoticed"
                       & (if Greedy then " choosing greedily" else ""));
               S.Close (Sampler);
            end;
         end loop;
      end;

      Free (Logits);
   end Screened_Walks_Choose_As_Full_Ones;

   ---------------------------------------
   -- The_Chain_Runs_As_Llama_Runs_It --
   ---------------------------------------

   --  The filters read the step's own probabilities and the temperature
   --  comes last, as llama.cpp's chain has it; each filter reads shares of
   --  what the one before left; mirostat's first version keeps the
   --  likeliest alone where its estimate falls under one; and a residual
   --  with nothing in it draws from the target rather than failing.
   procedure The_Chain_Runs_As_Llama_Runs_It
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      function Of_Shares (P0, P1, P2 : Long_Float) return Logit_Vector is
        [0 => N.Real (Ada.Numerics.Long_Elementary_Functions.Log (P0)),
         1 => N.Real (Ada.Numerics.Long_Elementary_Functions.Log (P1)),
         2 => N.Real (Ada.Numerics.Long_Elementary_Functions.Log (P2)),
         others => -40.0];

      --  Whether every one of a number of draws is the likeliest token.
      function Only_The_Top (Config : S.Configuration; Logits : Logit_Vector)
        return Boolean
      is
         Sampler : S.Sampler;
         Status  : E.Error_Info;
         Token   : Vocab.Token_Id;
         Only    : Boolean := True;
      begin
         S.Open (Sampler, Config, Vocabulary, 7, Status);
         Assert (E.Is_Ok (Status), "the sampler would not open: "
                 & E.Error_Code'Image (Status.Code));
         for Draw in 1 .. 200 loop
            S.Sample (Sampler, Logits, Token, Status);
            Assert (E.Is_Ok (Status), "a draw failed: "
                    & E.Error_Code'Image (Status.Code));
            if Token /= 0 then
               Only := False;
            end if;
         end loop;
         S.Close (Sampler);
         return Only;
      end Only_The_Top;

      Base : constant S.Configuration :=
        (Temperature => 1.0, Top_K => 0, Top_P => 1.0, Min_P => 0.0,
         Repeat_Penalty => 1.0, Repeat_Window => 0, others => <>);
   begin
      --  Top-p at a half over 0.55, 0.3, 0.15 keeps the first alone. At a
      --  temperature of two applied first the first is 0.43, and the
      --  second came in too.
      declare
         Config : S.Configuration := Base;
      begin
         Config.Temperature := 2.0;
         Config.Top_P := 0.5;
         Assert (Only_The_Top (Config, Of_Shares (0.55, 0.3, 0.15)),
                 "top-p read the tempered distribution, not the step's own");
      end;

      --  Top-p at three quarters over 0.5, 0.3, 0.2 keeps two, 0.625 and
      --  0.375 of what is left; top-a at one then cuts at the square of the
      --  first share, 0.39, which the second is under. Read as shares of
      --  the whole, 0.3 against 0.25, it stayed.
      declare
         Config : S.Configuration := Base;
      begin
         Config.Top_P := 0.75;
         Config.Top_A := 1.0;
         Assert (Only_The_Top (Config, Of_Shares (0.5, 0.3, 0.2)),
                 "a filter read shares of the whole after another had cut it");
      end;

      --  Mirostat one over a tail falling as the rank to the minus three
      --  halves, with a target near nothing: its estimate is under one, and
      --  the likeliest alone is kept.
      declare
         Config : S.Configuration := S.Greedy_Configuration;
         Logits : Logit_Vector;
      begin
         for Index in Logits'Range loop
            Logits (Index) :=
              N.Real (-1.5 * Ada.Numerics.Long_Elementary_Functions.Log
                               (Long_Float (Index) + 1.0));
         end loop;
         Config.Temperature := 1.0;
         Config.Mirostat := 1;
         Config.Mirostat_Tau := 0.01;
         Config.Mirostat_Eta := 0.1;
         Assert (Only_The_Top (Config, Logits),
                 "mirostat one kept more than the likeliest with its estimate under one");
      end;

      --  The dynamic band reads the entropy of what the filters left, not
      --  of the whole vocabulary: top-k two over 1 and 0, the rest at minus
      --  three. Over the two the band gives about 1.68, and the first is
      --  drawn about 0.64 of the time; over all eight it gave 0.9, and 0.75.
      declare
         Config  : S.Configuration := Base;
         Logits  : constant Logit_Vector := [0 => 1.0, 1 => 0.0, others => -3.0];
         Sampler : S.Sampler;
         Status  : E.Error_Info;
         Token   : Vocab.Token_Id;
         Firsts  : Natural := 0;
         Draws   : constant := 4000;
      begin
         Config.Top_K := 2;
         Config.Dynatemp_Range := 1.0;
         Config.Dynatemp_Exponent := 1.0;
         S.Open (Sampler, Config, Vocabulary, 11, Status);
         Assert (E.Is_Ok (Status), "the dynamic sampler would not open");
         for Draw in 1 .. Draws loop
            S.Sample (Sampler, Logits, Token, Status);
            if Token = 0 then
               Firsts := Firsts + 1;
            end if;
         end loop;
         S.Close (Sampler);
         Assert (Firsts in 2_440 .. 2_720,
                 "the dynamic band did not read the survivors' entropy: the first was drawn"
                 & Natural'Image (Firsts) & " times in" & Natural'Image (Draws));
      end;

      --  A residual of nothing -- the draft's distribution the target's to
      --  the bit -- draws from the target.
      declare
         Sampler : S.Sampler;
         Status  : E.Error_Info;
         Token   : Vocab.Token_Id;
         Same    : constant N.Real_Array (0 .. Vocabulary - 1) :=
           [0 => 0.25, 1 => 0.75, others => 0.0];
      begin
         S.Open (Sampler, Base, Vocabulary, 3, Status);
         S.Sample_Residual (Sampler, Same, Same, Token, Status);
         Assert (E.Is_Ok (Status) and then Token in 0 | 1,
                 "an empty residual failed the draw: "
                 & E.Error_Code'Image (Status.Code));

         S.Sample_Residual
           (Sampler, Same (Same'First .. Same'Last - 1), Same, Token, Status);
         Assert (Status.Code = E.Sampling_Vocabulary_Mismatch,
                 "a residual of the wrong vocabulary length was accepted");
         S.Sample_Residual
           (Sampler, [Same'Range => 0.0], [Same'Range => 0.0], Token, Status);
         Assert (Status.Code = E.Sampling_Invalid_Distribution,
                 "two empty distributions produced a residual token");
         S.Close (Sampler);
      end;
   end The_Chain_Runs_As_Llama_Runs_It;

   overriding procedure Register_Tests (T : in out Case_Type) is
      use AUnit.Test_Cases.Registration;
   begin
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Allowed_Greedy'Access, "allowed-ID greedy selection preserves penalties, masks, ties and validation");
      Register_Routine
        (T, Ranked_Masking_Draws_As_The_Whole_Mask'Access,
         "a grammar asked only of the best ranked tokens draws what it draws "
         & "asked of every token");
      Register_Routine
        (T, No_Repetition_Penalty_Unless_Asked'Access,
         "no repetition penalty unless one is asked for");
      Register_Routine
        (T, Model_File_Fills_Unset_Sampling_Keys'Access,
         "model-file sampling settings fill every key the caller did not name");
      Register_Routine
        (T, The_Chain_Runs_As_Llama_Runs_It'Access,
         "the filters read the step's own probabilities, each the shares the "
         & "one before left, the temperature last, as llama.cpp's chain does");
      Register_Routine
        (T, Selecting_And_Sorting_Agree'Access,
         "selecting the highest few and sorting all of them agree");
      Register_Routine
        (T, Step_Mask_Does_Not_Outlive_Its_Step'Access,
         "a mask that belongs to one step does not outlive it");
      Register_Routine
        (T, Sampler_Refuses_What_It_Cannot_Sample'Access,
         "the sampler refuses what it cannot sample from");
      Register_Routine
        (T, Stop_Matching_Agrees_With_Its_Rule'Access,
         "the stop-string matcher agrees with a plain reading of its rule");
      Register_Routine
        (T, Any_Sampling_Returns_A_Usable_Token'Access,
         "any configuration returns a usable token or says it cannot");
      Register_Routine
        (T, Gemma_Differs_Where_It_Says_It_Does'Access,
         "the three kernels gemma needs are what they say they are");
      Register_Routine
        (T, Layer_Norm_Centres_And_Biases'Access,
         "the centred normalization subtracts the mean and adds the bias");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Kernels_Survive_Degenerate_Input'Access,
         "the kernels answer degenerate input instead of trapping on it");
      Register_Routine
        (T, Sampling_Without_Candidates'Access,
         "a sampler with nothing left to choose says so");
      Register_Routine
        (T, Greedy_Selects_Maximum'Access,
         "greedy selects the maximum and breaks ties towards the lowest token");
      Register_Routine
        (T, Greedy_Agrees_At_Every_Length'Access,
         "greedy chooses the earliest highest at every length the walk cuts");
      Register_Routine
        (T, Top_K_Walks_Agree'Access,
         "the top-k walk draws the same sixteen at a time as one at a time");
      Register_Routine
        (T, Greedy_Ignores_Entropy'Access,
         "greedy selection does not depend on the seed");
      Register_Routine
        (T, Fixed_Seed_Reproduces'Access,
         "a fixed seed reproduces the same token sequence");
      Register_Routine
        (T, Top_K_Restricts'Access,
         "top-k restricts selection to the highest-scoring candidates");
      Register_Routine
        (T, Top_P_Restricts'Access,
         "top-p keeps the smallest set that reaches the threshold");
      Register_Routine
        (T, Min_P_Restricts'Access,
         "minimum-p drops candidates far below the most probable one");
      Register_Routine
        (T, Top_A_Restricts'Access,
         "top-a drops candidates below the square of the most probable one");
      Register_Routine
        (T, Repetition_Penalty_Applies'Access,
         "the repetition penalty demotes a recently produced token");
      Register_Routine
        (T, Invalid_Inputs_Rejected'Access,
         "non-finite logits and impossible configurations are rejected");
      Register_Routine
        (T, Stop_Strings_Match'Access,
         "stop strings resolve to the earliest and then longest match");
      Register_Routine
        (T, Stop_Bounds_Enforced'Access,
         "stop-set count and length bounds are enforced");
      Register_Routine
        (T, Template_Renders_Exactly'Access,
         "a chat template renders exactly");
      Register_Routine
        (T, Template_Branches'Access,
         "template conditionals and whitespace control behave");
      Register_Routine
        (T, Template_Rejects_Unsupported'Access,
         "constructs outside the supported subset are rejected");
      Register_Routine
        (T, Automatic_Seed_Works'Access,
         "the default seeding path produces varying seeds without raising");

      Register_Routine
        (T, Frequency_And_Presence_Differ'Access,
         "a frequency penalty counts repetitions and a presence penalty "
         & "does not");
      Register_Routine
        (T, Penalty_Range_Rejected'Access,
         "a penalty large enough to make every logit infinite is refused, "
         & "and an ordinary negative one is not");
      Register_Routine
        (T, Typical_Drops_The_Obvious'Access,
         "typical sampling drops a candidate whose surprise is far from the "
         & "distribution's own, however likely it is");
      Register_Routine
        (T, Tail_Free_Cuts_At_The_Bend'Access,
         "tail-free sampling cuts where the sorted curve stops falling and "
         & "not where the probabilities happen to add up");
      Register_Routine
        (T, XTC_Removes_The_Likeliest'Access,
         "excluding top choices removes the candidates above the threshold "
         & "and keeps the one below them");
      Register_Routine
        (T, Sequence_Penalty_Breaks_A_Loop'Access,
         "the sequence penalty falls on the token that would continue a "
         & "repetition, not on tokens that were merely said");
      Register_Routine
        (T, Mirostat_One_Steers_Towards_Its_Target'Access,
         "mirostat version one steers the surprise of its text towards its "
         & "target");
      Register_Routine
        (T, Dynamic_Temperature_Reads_The_Uncertainty'Access,
         "the dynamic temperature sharpens a low-entropy step below the flat "
         & "temperature at the band's centre");
      Register_Routine
        (T, Mirostat_Steers_Towards_Its_Target'Access,
         "mirostat moves its target by how surprising each choice was, and "
         & "settles near the surprise it was asked for");
      Register_Routine
        (T, A_Token_Leaving_The_Window_Is_Penalized_No_Longer'Access,
         "a token that has left the repetition window is penalized no "
         & "longer, and a reset empties the window whole");
      Register_Routine
        (T, Penalties_Reach_The_Greedy_Path'Access,
         "the penalties act at temperature zero, which is where a caller "
         & "reaches for them");
      Register_Routine
        (T, Speculative_Sampling_Keeps_The_Target'Access,
         "accepting a draft by the p-over-q test and drawing the rest from "
         & "the residual leaves the target's own distribution");
      Register_Routine
        (T, Speculative_Sampling_Keeps_The_Grammar_Share'Access,
         "a drafted token the grammar refuses, drawn again under it, leaves "
         & "the target's share of what the grammar takes");
      Register_Routine
        (T, Bias_Moves_A_Token'Access,
         "a per-token bias moves that token and only that token, on both "
         & "the greedy path and the probabilistic one");
      Register_Routine
        (T, Explanation_Describes_The_Model'Access,
         "an explanation reports the model's own distribution, in order, "
         & "and changes nothing about what is sampled");
      Register_Routine
        (T, Rotation_Undoes_A_Shift'Access,
         "turning a rotated vector back by N positions is the same as "
         & "having rotated it at N positions earlier");
      Register_Routine
        (T, Rotary_Pairings_Differ'Access,
         "the two rotary pairings rotate different elements");
      Register_Routine
        (T, Sections_Deal_The_Pairs'Access,
         "a position in three parts turns each pair by the part its section "
         & "names, and equal parts are the plain rotation to the bit");
      Register_Routine
        (T, A_Team_Does_Not_Change_The_Token'Access,
         "a team does not change the token, at every worker count and "
         & "against no team at all");
      Register_Routine
        (T, Built_In_Formats_Compile'Access,
         "the chat formats this build carries compile and render through "
         & "the same door as a model's own");
      Register_Routine
        (T, Screened_Walks_Choose_As_Full_Ones'Access,
         "the greedy choice and the top-k few over a large vocabulary are "
         & "what asking every token gives");
   end Register_Tests;

end Tests.Sampling_Cases;
