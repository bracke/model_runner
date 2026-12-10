with Model_Runner.Numerics;
with Model_Runner.Llama;

--  How a run drafts when nobody said how: from the model's own block past
--  its stack where that is cheap, else from a draft model found in the
--  store, else out of its own context where a round pays; and how many
--  proposals a round. One decision, which the run command takes and a tool
--  measuring the run takes with it -- copies of it drifted apart, and a
--  tool then measured a run nobody starts.
package Model_Runner.Draft_Policy is
   --  How a run drafts when nobody said how: from the model's own block past
   --  its stack where that is cheap, else from a draft model found in the
   --  store, else out of its own context where a round pays; and how many
   --  proposals a round. One decision, which the run command takes and a tool
   --  measuring the run takes with it -- copies of it drifted apart, and a
   --  tool then measured a run nobody starts.

   --  The most of a token a draft from the block past the stack may cost
   --  and still be taken without being asked for, and the least a token
   --  must read for any unasked draft to pay.
   Next_Draft_Share : constant Float := 0.25;
   --  Minimum per-token target weight bytes for selecting an automatic next-block draft.
   Next_Draft_Bytes : constant Float := 2.0 * 1024.0 ** 3;

   --  Proposals a round: three from the block, four where a split dense
   --  model streams its feed-forward for every check, three from a draft
   --  model found in the store (Steelman-14B with Qwen2.5-Coder-0.5B, 12.75
   --  tokens a second against 12.0, 11.8 and 11.3 for four, five and six;
   --  with its distilled draft, which keeps 87% of three, rounds adapting
   --  from three, four and five read 20.6, 20.5 and 20.6 -- the adapting
   --  finds the length -- against 19.6, 20.0 and 20.5 held at those).
   Next_Draft_Tokens       : constant := 3;
   --  Fixed next-block proposal length used for large or streamed models.
   Large_Next_Draft_Tokens : constant := 4;
   --  Proposal-token allowance for the stored-context draft policy.
   Store_Draft_Tokens      : constant := 3;
   --  And three from Qwen4's block (Decide), each past the first only
   --  where the block gave the one before it this much or more: on the
   --  device, where its trunk splits, and on the processor.
   Qwen4_Next_Draft_Tokens : constant := 3;
   --  Minimum accepted-proposal share for drafting with a split Qwen4 trunk.
   Qwen4_Split_Draft_Floor : constant := 0.7;
   --  Minimum accepted-proposal share for drafting with a processor Qwen4 trunk.
   Qwen4_Processor_Draft_Floor : constant := 0.9;

   --  Whether rounds from the block follow what the rounds before kept,
   --  as a draft model's do: where a token reads less than this, or the
   --  model is a mixture. Unasked, a short prompt, tokens a second, held
   --  at three against adapting from three: qwen3.5-4b 40.3-40.8 -> 44.3-
   --  44.5, Qwen3.6-35B-A3B 39.9-40.2 -> 40.9-41.1; but Swift-1.5-Qwen3.8-
   --  27B 13.2-13.3 -> 13.1-13.2 (level at 24,702 positions) and Underdog-
   --  Saluki-27B 14.3-14.5 -> 13.8, whose longer rounds cost more of a
   --  token than they keep.
   Large_Dense_Bytes : constant Float := 6.0 * 1024.0 ** 3;

   --  Return true where the block's rounds adapt.
   --  @param Experts The model's experts, nought for a dense one.
   --  @param Token_Bytes What a generated token reads of its weights.
   --  @return True where the block's rounds adapt.
   function Next_Adapts (Experts : Natural; Token_Bytes : Float) return Boolean
   is (Experts > 0 or else Token_Bytes < Large_Dense_Bytes);

   --  How many a round proposes from the block, unasked: four for a split
   --  dense model, whose round streams its feed-forward once a proposal
   --  (ThinkingCap 7.80 -> 7.93 tokens a second at four over three), and
   --  for a large dense one, whose rounds are held (Next_Adapts) and
   --  whose check reads no weight more for a position more --
   --  Swift-1.5-Qwen3.8-27B 15.3-15.6 -> 16.5-16.8 tokens a second on a
   --  short prompt, the same text, 10.1 -> 10.4 at 24,702 positions;
   --  three for the rest, which adapt from it.
   --
   --  @param Experts The model's experts, nought for a dense one.
   --  @param Token_Bytes What a generated token reads of its weights.
   --  @param Split Whether the model is dense and split, its feed-forward
   --    streamed.
   --  @return The round's length.
   function Next_Length
     (Experts : Natural; Token_Bytes : Float; Split : Boolean) return Positive
   is (if Split or else not Next_Adapts (Experts, Token_Bytes)
       then Large_Next_Draft_Tokens else Next_Draft_Tokens);

   --  What the caller asked of drafting.
   --  @field Tokens_Set Whether the user explicitly supplied the draft-token setting.
   type Asked is record
      --  --draft-tokens, and whether it was named; 0 turns drafting off.
      Tokens      : Natural := 4;
      Tokens_Set  : Boolean := False;
      --  --draft-lookup.
      Lookup      : Boolean := False;
      --  A draft model named.
      Model_Named : Boolean := False;
   end record;

   --  Whether a draft the model names beside itself is looked for
   --  (Drafts.Paired): never for a model nothing drafts on
   --  (Llama.Rewinds_Drafts), whose draft was loaded, counted against the
   --  device's budget and never used.
   --
   --  @param Prepared The model.
   --  @param Request What was asked.
   --  @return True where run looks for one.
   function Seeks_Paired_Draft
     (Prepared : Model_Runner.Llama.Model; Request : Asked) return Boolean;

   --  Whether, with no draft named or paired, one is looked for in the
   --  store and beside the model (Drafts.Find): a dense model whose token
   --  reads Next_Draft_Bytes or more, with no block past its stack, that
   --  can be drafted on at all.
   --
   --  @param Prepared The model.
   --  @param Session A session open on it.
   --  @param Request What was asked.
   --  @return True where run looks for one.
   function Seeks_Store_Draft
     (Prepared : Model_Runner.Llama.Model;
      Session  : Model_Runner.Llama.Session;
      Request  : Asked) return Boolean;

   --  How a run drafts: from the block past the stack, out of its context,
   --  or (neither) from the draft model loaded, if any; whether a draft
   --  model is asked only where the context offers nothing; how many
   --  proposals a round; whether that length follows what was kept.
   --  @field From_Next Whether proposals come from the target next-block head.
   --  @field From_Context Whether proposals come from an exact context lookup.
   --  @field Lookup_First Whether a context proposal is tried before the draft model.
   --  @field Adapts Whether accepted proposal lengths adapt later round lengths.
   --  @field Tokens Maximum draft proposals for one round.
   type Plan is record
      From_Next    : Boolean := False;
      From_Context : Boolean := False;
      Lookup_First : Boolean := False;
      Adapts       : Boolean := False;
      Tokens       : Natural := 0;
      --  The draft's probability below which a round stops drafting
      --  (Generation.Request.Draft_Floor); nought for none.
      Floor        : Model_Runner.Numerics.Real := 0.0;
   end record;

   --  The drafting a run's request takes.
   --
   --  @param Prepared The model.
   --  @param Session The session the run generates in.
   --  @param Request What was asked.
   --  @param Draft_Ready A draft model, named or found, is loaded.
   --  @param Auto_Drafted That draft was found, not named.
   --  @param Feature_Draft A feature-conditioned block drafter: seven slots,
   --    no automatic lookup or adaptive length. Explicit lookup stays visible
   --    so unsupported combinations are rejected by generation.
   --  @return The plan: whence proposals come, how many a round, and
   --    whether the round length adapts.
   function Decide
     (Prepared     : Model_Runner.Llama.Model;
      Session      : Model_Runner.Llama.Session;
      Request      : Asked;
      Draft_Ready  : Boolean;
      Auto_Drafted : Boolean;
      Feature_Draft : Boolean := False) return Plan;

   --  Get a model ready for the drafting a plan decided: a draft from the
   --  block past the stack reads a four-bit slice of the head, and on the
   --  device the block's own eight-bit matrices at four bits too
   --  (Llama.Lighten_Next_Block). Proposals only: nothing the run writes
   --  changes. The run command and a tool measuring it both call this.
   --
   --  @param Prepared The model.
   --  @param Decided The plan Decide returned.
   --  @param On_Device The run evaluates on the device.
   --  @param Threads Workers to encode with.
   procedure Prepare
     (Prepared  : in out Model_Runner.Llama.Model;
      Decided   : Plan;
      On_Device : Boolean;
      Threads   : Positive);

end Model_Runner.Draft_Policy;
