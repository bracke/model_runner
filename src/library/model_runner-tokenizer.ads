private with Model_Runner.String_Tables;
private with Ada.Containers.Indefinite_Hashed_Maps;
private with Ada.Containers.Vectors;
private with Ada.Finalization;
private with Ada.Strings.Hash;

with Interfaces;

with Model_Runner.Errors;
with Model_Runner.GGUF.Containers;
with Model_Runner.Limits;
with Model_Runner.Text;

--  Tokenization for the supported model corpus.
--
--  Supported capability declaration. V1 implements exactly one tokenizer
--  model, the SentencePiece unigram vocabulary that GGUF names "llama":
--
--    Vocabulary        token strings with per-token scores and token types
--    Merge behaviour   greedy highest-score adjacent merge over code points
--    Normalization     none beyond the SentencePiece space substitution
--    Pre-tokenization  optional dummy space prefix; U+2581 stands for a space
--    Byte fallback     tokens named <0xNN> for bytes with no vocabulary entry
--    Added tokens      recognized through the token-type array
--    Special tokens    beginning, end, unknown, padding and separator ids
--    BOS and EOS       controlled by the model's add_bos_token/add_eos_token
--    Incremental       decoding buffers partial UTF-8 across token boundaries
--
--  Any other tokenizer model is rejected as unsupported before generation.
--  Nothing here infers behaviour from a file name.
--
--  Task safety: a Vocabulary is built once and is immutable afterwards; a
--  Decoder is mutable state owned by one session.
package Model_Runner.Tokenizer is
   --  Tokenization for the supported model corpus.

   --  A vocabulary index. Negative and out-of-range values are rejected
   --  wherever a token identifier is accepted.
   type Token_Id is range -1 .. 2 ** 31 - 1;

   --  Sentinel indicating that no vocabulary token identity is available.
   No_Token : constant Token_Id := -1;

   --  Unconstrained token sequence indexed by the tokenizer position type.
   type Token_Array is array (Positive range <>) of Token_Id;

   --  Tokenizer models this crate can name.
   --  Which algorithm a vocabulary is tokenized with.
   --
   --  SentencePiece merges by score and marks a space with a visible
   --  character; byte-pair encoding merges by rank from a table the file
   --  carries, and represents every byte as a printable character first so
   --  that no merge ever straddles a partial character.
   --
   --  WordPiece neither merges nor ranks: it changes the text first --
   --  lower-cased, accents off, punctuation and ideographs cut loose -- and
   --  then spells each word from the front with the longest piece the
   --  vocabulary carries. A piece that starts a word is written with a
   --  leading U+2581 and one that continues it is written bare, which is
   --  the reverse of the two-hash convention the architecture's papers
   --  describe and is what a converted vocabulary actually holds.
   --
   --  Unigram neither merges nor spells: it chooses, out of every way the
   --  text could be cut into pieces the vocabulary holds, the one whose
   --  scores sum highest -- the scores being log probabilities, which is
   --  why they are summed rather than compared. That is a different answer
   --  from the SentencePiece road's, not a better-computed one: merging the
   --  best-scoring adjacent pair first can foreclose a split that would
   --  have scored higher whole, and a piece that lies on the best path but
   --  never appears as the join of two survivors is unreachable by merging
   --  at all. The two roads share their vocabulary's shape and nothing else.
   --
   --  RWKV's "World" vocabulary is a fourth road and the simplest: its
   --  pieces are byte strings, written in the file with Python-style escapes,
   --  and a text is cut by taking the longest piece its next bytes begin
   --  with, again and again. No merging, no scores, no markers.
   --  @enum Kind_SentencePiece SentencePiece tokenizer road.
   --  @enum Kind_BPE Byte-pair-encoding tokenizer road.
   --  @enum Kind_WordPiece WordPiece tokenizer road.
   --  @enum Kind_Unigram Unigram tokenizer road.
   --  @enum Kind_RWKV RWKV tokenizer road.
   --  @enum Kind_Unsupported Tokenizer family not supported by this implementation.
   type Model_Kind is
     (Kind_SentencePiece, Kind_BPE, Kind_WordPiece, Kind_Unigram,
      Kind_RWKV, Kind_Unsupported);

   --  Per-token classification carried by the model.
   --  @enum Class_Normal Ordinary vocabulary piece.
   --  @enum Class_Unknown Unknown-input token.
   --  @enum Class_Control Control marker outside ordinary text pieces.
   --  @enum Class_User_Defined User-defined special vocabulary piece.
   --  @enum Class_Unused Vocabulary entry marked unused.
   --  @enum Class_Byte Byte-fallback vocabulary piece.
   type Token_Class is
     (Class_Normal,
      Class_Unknown,
      Class_Control,
      Class_User_Defined,
      Class_Unused,
      Class_Byte);

   --  A loaded vocabulary. Release with Close, which is idempotent.
   type Vocabulary is tagged limited private;

   --  Load a vocabulary from container metadata.
   --
   --  @param Item Vocabulary to fill in; closed first.
   --  @param Source Validated container.
   --  A key that is absent and a key that is wrong are not the same. Not every
   --  model declares every special token, so a missing identifier leaves it
   --  unset. An identifier that is present but names no token, or a flag that
   --  is present but is not a boolean, stops the load: ignoring it would
   --  tokenize as though the file had said nothing, and change the prompt the
   --  model sees without saying so. Minus one is accepted and means the model
   --  has no such token, which is how files without one write it.
   --
   --  @param Bounds Limits applied to the vocabulary size and token lengths.
   --  @param Status Success, a Tokenizer diagnostic, or the container's own
   --    diagnostic for a metadata key that is present and wrong.
   procedure Load
     (Item   : in out Vocabulary;
      Source : Model_Runner.GGUF.Containers.Container;
      Bounds : Model_Runner.Limits.Model_Limits :=
        Model_Runner.Limits.Default_Model_Limits;
      Status : out Model_Runner.Errors.Error_Info);

   --  Release a vocabulary.
   --
   --  @param Item Vocabulary to release.
   procedure Close (Item : in out Vocabulary);

   --  Report whether a vocabulary is loaded.
   --
   --  @param Item Vocabulary to inspect.
   --  @return True when Load succeeded.
   function Is_Loaded (Item : Vocabulary) return Boolean;

   --  Number of tokens.
   --
   --  @param Item Vocabulary to inspect.
   --  @return Token count.
   function Size (Item : Vocabulary) return Natural;

   --  Bytes of token text this vocabulary holds.
   --
   --  A real vocabulary is tens of thousands of strings and megabytes of
   --  pool. It was allocated and never accounted for, so a memory report
   --  read zero against the category named for it.
   --
   --  @param Item Vocabulary to measure.
   --  @return Bytes in use, zero when the vocabulary is not loaded.
   function Storage_Bytes (Item : Vocabulary) return Natural;

   --  Tokenizer model the vocabulary was loaded from.
   --
   --  @param Item Vocabulary to inspect.
   --  @return Model kind.
   function Kind (Item : Vocabulary) return Model_Kind;

   --  Stable identifier of the tokenizer model, as written by the file.
   --
   --  @param Item Vocabulary to inspect.
   --  @return Model name such as "llama"; never localized.
   function Model_Name (Item : Vocabulary) return String;

   --  Beginning-of-sequence token, or No_Token.
   --
   --  @param Item Vocabulary to inspect.
   --  @return Token identifier.
   function Beginning_Token (Item : Vocabulary) return Token_Id;

   --  End-of-sequence token, or No_Token.
   --
   --  @param Item Vocabulary to inspect.
   --  @return Token identifier.
   function End_Token (Item : Vocabulary) return Token_Id;

   --  Whether a token ends what the model is generating.
   --
   --  The end-of-sequence token, and the tokens that end a turn without
   --  ending the sequence. A model whose chat format closes a turn with a
   --  token other than its end-of-sequence one -- MiniCPM5 ends a sequence
   --  with </s> and a turn with <|im_end|> -- would otherwise be read past
   --  the end of its answer into whatever it says next. Read from the
   --  file's tokenizer.ggml.eot_token_id and eom_token_id when they are
   --  there, and otherwise from the vocabulary itself: a control or
   --  user-defined token whose text is one of the turn-end markers the
   --  chat formats write -- <|im_end|>, <|eot_id|>, <|end|>, <end_of_turn>,
   --  <|endoftext|>, <|eom_id|>, <|end_of_text|>, <EOT> -- which is how the
   --  reference runtime answers the same question. Decided once at load.
   --
   --  @param Item Vocabulary to inspect.
   --  @param Token Token identifier.
   --  @return True when generation should stop at this token.
   function Ends_Generation
     (Item : Vocabulary; Token : Token_Id) return Boolean;

   --  Unknown token, or No_Token.
   --
   --  @param Item Vocabulary to inspect.
   --  @return Token identifier.
   function Unknown_Token (Item : Vocabulary) return Token_Id;

   --  Whether the model asks for a beginning token to be prepended.
   --
   --  @param Item Vocabulary to inspect.
   --  @return True when add_bos_token was set or defaulted on.
   function Adds_Beginning (Item : Vocabulary) return Boolean;

   --  Whether the model asks for an end token to be appended.
   --
   --  @param Item Vocabulary to inspect.
   --  @return True when add_eos_token was set.
   function Adds_End (Item : Vocabulary) return Boolean;

   --  How a reranker's query and document are joined, as the other runtime
   --  joins them where the file carries no template for it
   --  (format_prompt_rerank): the beginning marker where Begins, the
   --  query, the end marker where Ends, the separator where Separates, the
   --  document, the end marker where Ends. The three flags are the file's
   --  add_bos_token, add_eos_token and add_sep_token over each road's own
   --  defaults -- not Adds_Beginning and Adds_End, which for WordPiece are
   --  forced on for a single text -- and the end marker falls back to the
   --  separator where the file names none. A BERT file says begin and end
   --  and its end is [SEP]: [CLS] q [SEP] d [SEP]. An XLM-R file adds a
   --  separator: <s> q </s></s> d </s>.
   --  @field Begins Prepend the configured beginning marker to the pair.
   --  @field Ends Append an ending marker to each paired text according to the tokenizer road.
   --  @field Separates Insert the additional configured separator between paired texts.
   --  @field Beginning Beginning marker token identity.
   --  @field Ending Ending marker token identity.
   --  @field Separator Additional separator token identity.
   type Pair_Rule is record
      Begins     : Boolean := False;
      Ends       : Boolean := False;
      Separates  : Boolean := False;
      Beginning  : Token_Id := No_Token;
      Ending     : Token_Id := No_Token;
      Separator  : Token_Id := No_Token;
   end record;

   --  The rule a reranker's pair is joined by; see Pair_Rule.
   --
   --  @param Item Vocabulary to inspect.
   --  @return The flags and markers.
   function Pair_Markers (Item : Vocabulary) return Pair_Rule;

   --  Report whether byte fallback tokens are present.
   --
   --  @param Item Vocabulary to inspect.
   --  @return True when every byte value has a <0xNN> token.
   function Has_Byte_Fallback (Item : Vocabulary) return Boolean;

   --  Raw text of a token, exactly as the vocabulary stores it.
   --
   --  The SentencePiece space marker is not translated here; Decode does that.
   --
   --  @param Item Vocabulary to inspect.
   --  @param Token Token identifier.
   --  @return Stored text, or an empty string when out of range.
   function Token_Text (Item : Vocabulary; Token : Token_Id) return String;

   --  Classification of a token.
   --
   --  @param Item Vocabulary to inspect.
   --  @param Token Token identifier.
   --  @return Token class; Class_Unused when out of range.
   function Class_Of (Item : Vocabulary; Token : Token_Id) return Token_Class;

   --  Look up a token by its exact stored text.
   --
   --  @param Item Vocabulary to inspect.
   --  @param Text Stored text to find.
   --  @return Token identifier, or No_Token.
   function Find (Item : Vocabulary; Text : String) return Token_Id;

   --  Report whether a token identifier is inside the vocabulary.
   --
   --  @param Item Vocabulary to inspect.
   --  @param Token Token identifier.
   --  @return True when the identifier is usable.
   function Is_Valid (Item : Vocabulary; Token : Token_Id) return Boolean;

   ---------------------------------------------------------------------------
   --  Encoding
   ---------------------------------------------------------------------------

   --  The last byte of each piece a text is cut into.
   type Piece_Ends is array (Positive range <>) of Natural;

   --  Where the byte-pair road cuts a text before anything is merged: the
   --  pieces the vocabulary's cutting rule makes, each named by its last
   --  byte, the first beginning at Text'First. Chat-template markers are
   --  not cut out here; this is the rule alone, asked of the text as given.
   --  On any other road the text is one piece.
   --
   --  Exposed because the cut is what a vocabulary's rule decides and the
   --  tokens are what the merge table then makes of it: a caller comparing
   --  two implementations of the rule wants the cut, where a token stream
   --  shows a difference only when a merge happens to straddle it.
   --
   --  @param Item Loaded vocabulary.
   --  @param Text UTF-8 input.
   --  @param Ends Buffer receiving the pieces' last bytes; a text of N bytes
   --    makes at most N pieces.
   --  @param Count Pieces made.
   --  @param Status Success, Tokenizer_Invalid_Vocabulary,
   --    Tokenizer_Invalid_UTF8, Tokenizer_Input_Too_Long or
   --    Tokenizer_Buffer_Too_Small.
   procedure Cut
     (Item   : Vocabulary;
      Text   : String;
      Ends   : out Piece_Ends;
      Count  : out Natural;
      Status : out Model_Runner.Errors.Error_Info);

   --  Text with every control marker in it -- <|im_end|>, <start_of_turn>,
   --  [INST] as the vocabulary has them -- made text: a noncharacter,
   --  U+FDD0, put after its first character, so Encode does not take it
   --  for the marker, and taken out again by Encode, so the model reads
   --  the marker's characters as any other text, as llama.cpp reads a
   --  message's content without parse_special. For what a user, a file
   --  or a tool wrote, which is not to open or close a turn. A marker the
   --  vocabulary's author added as a word of its own -- <think> -- is
   --  left as it is: it is no turn of the template's.
   --
   --  Also names markers to defuse whatever their class: a projector's
   --  picture tokens, which a file may mark as words of its own -- a
   --  pasted "<image>" read as MiniCPM-V's picture marker refused the
   --  prompt as a count of pictures that did not match.
   --
   --  @param Item Vocabulary whose markers are meant.
   --  @param Text Message content.
   --  @param Also Further markers to defuse.
   --  @return Text, each control marker in it defused.
   function Defused
     (Item : Vocabulary; Text : String; Also : Token_Array := [1 .. 0 => No_Token])
      return String;

   --  Encode text into tokens.
   --
   --  @param Item Loaded vocabulary.
   --  @param Text UTF-8 input.
   --  @param Add_Beginning Prepend the beginning token when the model has one.
   --  @param Add_End Append the end token when the model has one.
   --  @param Target Buffer receiving the tokens.
   --  @param Last Number of tokens written.
   --  @param Status Success, Tokenizer_Invalid_UTF8, Tokenizer_Input_Too_Long
   --    or Tokenizer_Buffer_Too_Small.
   procedure Encode
     (Item          : Vocabulary;
      Text          : String;
      Add_Beginning : Boolean;
      Add_End       : Boolean;
      Target        : out Token_Array;
      Last          : out Natural;
      Status        : out Model_Runner.Errors.Error_Info);

   ---------------------------------------------------------------------------
   --  Decoding
   ---------------------------------------------------------------------------

   --  Text a token contributes, with the space marker and byte tokens
   --  resolved.
   --
   --  @param Item Loaded vocabulary.
   --  @param Token Token identifier.
   --  @param First True when this is the first token of a sequence, which
   --    suppresses the leading space SentencePiece adds.
   --  @return Contributed bytes, possibly an incomplete UTF-8 sequence when
   --    the token is a byte-fallback token.
   function Decode_Token
     (Item  : Vocabulary;
      Token : Token_Id;
      First : Boolean := False) return String;

   --  Decode a whole token sequence.
   --
   --  @param Item Loaded vocabulary.
   --  @param Tokens Tokens to decode.
   --  @return Decoded text.
   function Decode (Item : Vocabulary; Tokens : Token_Array) return String;

   --  Incremental decoder state.
   --
   --  Generated text is released only up to a UTF-8 sequence boundary, so a
   --  code point split across two tokens is never emitted malformed.
   type Decoder is private;

   --  Reset a decoder.
   --
   --  SentencePiece encodes a leading space as part of the token, and a
   --  sequence encoded from its beginning carries a dummy prefix that must
   --  be dropped when decoding. Tokens that continue text already emitted --
   --  a generated continuation after a prompt -- carry no such prefix, and
   --  dropping a space there deletes a character the model produced.
   --
   --  @param Item Decoder to reset.
   --  @param Continuing True when the tokens that follow continue text that
   --    has already been emitted, so the first piece keeps its leading space.
   procedure Reset (Item : out Decoder; Continuing : Boolean := False);

   --  Push one token and return the text that is safe to emit.
   --
   --  @param Item Decoder state.
   --  @param Source Loaded vocabulary.
   --  @param Token Token to decode.
   --  @return Bytes that form complete UTF-8 sequences; possibly empty.
   function Push
     (Item   : in out Decoder;
      Source : Vocabulary;
      Token  : Token_Id) return String;

   --  Release any buffered bytes at the end of a sequence.
   --
   --  Bytes that never completed a sequence are returned as they are, so the
   --  caller sees the model's actual output rather than silence.
   --
   --  @param Item Decoder state.
   --  @return Remaining buffered bytes.
   function Flush (Item : in out Decoder) return String;

   --  Every token's decoded text, held once.
   --
   --  A grammar filters the whole vocabulary before each token is sampled,
   --  and it asks what each token spells: decoded on the spot, that is a
   --  hundred and fifty thousand decodings a token on a Qwen vocabulary,
   --  each of them allocating -- four tenths of a second a token, against
   --  the twenty milliseconds the filter itself takes. Decoded here once
   --  for a run, a token's text is a slice of one pool. Release with Free.
   type Decoded_Texts is limited private;

   --  Decode every token of a vocabulary into the table.
   --
   --  @param Item Loaded vocabulary.
   --  @param Into Table to fill; released first.
   procedure Decode_All (Item : Vocabulary; Into : in out Decoded_Texts);

   --  A token's decoded text, as Decode_Token gives it.
   --
   --  @param Table Filled table.
   --  @param Token Token to look up; one outside the table is empty.
   --  @return The text, possibly empty.
   function Text_Of (Table : Decoded_Texts; Token : Token_Id) return String;

   --  Release the table; idempotent.
   --
   --  @param Table Table to release.
   procedure Free (Table : in out Decoded_Texts);

private

   Max_Pending : constant := 8;

   type Text_Pool_Access is access String;
   type Starts_Array is array (Natural range <>) of Natural;
   type Starts_Access is access Starts_Array;

   --  The texts end to end in Pool; token T's runs from Starts (T) to
   --  Starts (T + 1) - 1, so Starts has one entry more than there are
   --  tokens. Both null until Decode_All fills them.
   type Decoded_Texts is limited record
      Pool   : Text_Pool_Access := null;
      Starts : Starts_Access := null;
   end record;

   type Decoder is record
      Started : Boolean := False;
      Pending : String (1 .. Max_Pending) := [others => ' '];
      Length  : Natural := 0;
   end record;

   type Token_Entry is record
      First  : Natural := 0;
      Last   : Natural := 0;
      Score  : Float := 0.0;
      Class  : Token_Class := Class_Normal;
   end record;

   package Token_Vectors is
     new Ada.Containers.Vectors (Positive, Token_Entry);

   package Token_Maps is
     new Ada.Containers.Indefinite_Hashed_Maps
       (Key_Type        => String,
        Element_Type    => Token_Id,
        Hash            => Ada.Strings.Hash,
        Equivalent_Keys => "=");

   --  Byte-pair merges, keyed by the two pieces with a space between them,
   --  which is how the file writes them. The value is the rank: the lower it
   --  is the earlier the merge is applied, and a pair that is absent is one
   --  the vocabulary never merges.
   --  Which rule cuts text into pieces before any merging.
   --
   --  They differ in what may lead a word, in how digits are grouped, in
   --  whether a run of punctuation is cut out of the text before anything
   --  else looks at it, in whether a word is cut where its case changes,
   --  and in which scripts are cut as runs of their own. The differences
   --  are not cosmetic: a model is trained on one answer, and a wrong cut
   --  yields tokens that decode back to the same text and mean something
   --  else to it. Each rule is a list of passes over the text, written out
   --  in Tokenizer.Cutting from the expressions the other runtime applies.
   --
   --  Rule_Default is what a vocabulary that names no rule at all is cut by.
   --  It is a rule of its own and not the original one: the file that names
   --  nothing is not thereby the file the original was written for, and
   --  reading it as though it were gets the digits, the contractions and a
   --  space before a full stop each wrong.
   type Cut_Rule is
     (Rule_Default, Rule_GPT2, Rule_Falcon, Rule_SmolLM, Rule_Llama3,
      Rule_MiniCPM5, Rule_Jais2, Rule_Qwen2, Rule_Qwen35, Rule_Bailing, Rule_Seed_Coder,
      Rule_Laguna, Rule_ExaOne_MoE, Rule_Tekken, Rule_GPT4o, Rule_Tiny_Aya,
      Rule_Youtu, Rule_Kimi_K2, Rule_DeepSeek_LLM, Rule_DeepSeek_Coder,
      Rule_DeepSeek3, Rule_AFMoE, Rule_Bloom, Rule_Viking, Rule_SuperBPE,
      Rule_Chameleon);

   package Merge_Maps is
     new Ada.Containers.Indefinite_Hashed_Maps
       (Key_Type        => String,
        Element_Type    => Natural,
        Hash            => Ada.Strings.Hash,
        Equivalent_Keys => "=");

   --  The pieces' and the merges' own tables: flat, where hashed maps of
   --  indefinite keys took an allocation a key (String_Tables).
   package Token_Tables is new Model_Runner.String_Tables (Token_Id);
   package Merge_Tables is new Model_Runner.String_Tables (Natural);

   type Text_Pool is access String;

   --  A unigram file's normalization table, as it is written: a count of
   --  trie entries, the entries themselves, and the pool of replacement
   --  strings they point into.
   type Trie_Nodes is array (Natural range <>) of Interfaces.Unsigned_32;
   type Trie_Access is access Trie_Nodes;

   type Charsmap_Table is record
      Nodes        : Trie_Access := null;
      Replacements : Text_Pool := null;
   end record;

   type Charsmap_Access is access Charsmap_Table;

   type Byte_Token_Array is array (0 .. 255) of Token_Id;

   --  Which bytes a marker in the text may begin with.
   type Byte_Set is array (Character) of Boolean;

   type Vocabulary is
     limited new Ada.Finalization.Limited_Controlled with record
      Loaded        : Boolean := False;
      Model         : Model_Kind := Kind_Unsupported;
      Model_Text    : Model_Runner.Text.Bounded;
      Pool          : Text_Pool := null;
      Pool_Used     : Natural := 0;
      Entries       : Token_Vectors.Vector;
      Lookup        : Token_Tables.Table;
      --  The control and hand-written pieces alone, by text: a marker is
      --  found here, so a later ordinary piece spelled the same -- which
      --  Lookup gives, last id winning -- does not hide it.
      Markers       : Token_Maps.Map;
      Beginning     : Token_Id := No_Token;
      Ending        : Token_Id := No_Token;
      Unknown       : Token_Id := No_Token;

      --  The tokens that end a turn without being Ending; see
      --  Ends_Generation. A few at most: the declared eot and eom, and the
      --  markers found by text.
      Turn_Ends     : Token_Array (1 .. 10) := [others => No_Token];
      Turn_End_Count : Natural := 0;
      Add_Beginning : Boolean := True;
      Add_End       : Boolean := False;
      --  The joining of a reranker's pair, as the file and its road say.
      Pair          : Pair_Rule;
      Byte_Tokens   : Byte_Token_Array := [others => No_Token];
      Byte_Fallback : Boolean := False;
      Merges        : Merge_Tables.Table;
      Cutting       : Cut_Rule := Rule_Default;

      --  Whether a piece the vocabulary holds whole is taken whole, before
      --  any merge is tried on it. Some vocabularies are written that way
      --  -- the other runtime calls it ignoring merges -- and a piece the
      --  merge table cannot build is then the token the file names for it
      --  rather than the pieces the table can build.
      Whole_First   : Boolean := False;

      --  Gemma4's road: a byte-pair vocabulary written in the text's own
      --  characters rather than in a stand-in a byte, its spaces as the
      --  marker SentencePiece writes, and cut only where a run of line
      --  breaks begins or ends. A symbol the vocabulary does not carry
      --  falls back to its bytes as <0xNN> tokens.
      Raw_Pieces    : Boolean := False;

      --  What the unigram road needs beyond the pieces and their scores:
      --  the longest piece in bytes, which bounds how far ahead the best
      --  path has to look, and what an unseen character costs, which is the
      --  lowest score in the vocabulary less ten. Without an unknown edge
      --  the lattice is not connected and one unseen character fails the
      --  whole encode.
      Longest_Piece : Natural := 0;
      Unknown_Cost  : Float := 0.0;

      --  Whether runs of whitespace collapse to one, which a file states
      --  and which is not the same question as the marker below.
      Merge_Spaces  : Boolean := False;

      --  The normalization table a unigram file carries: a compressed trie
      --  from an input prefix to the text that replaces it, and the pool of
      --  replacements the trie points into. Read from the file rather than
      --  worked out here -- it is the model's own table and no two files
      --  need agree about it.
      Charsmap      : Charsmap_Access := null;

      --  Whether the SentencePiece road puts a marker before the first
      --  character of a text, which stands for the space a word would have
      --  had if it had not been first. Every such vocabulary did until one
      --  did not: gemma2 and gemma3 state tokenizer.ggml.add_space_prefix
      --  as false, and reading it as though they had not said so spells
      --  every prompt they are given as a word that begins a sentence.
      Space_Prefix  : Boolean := True;

      --  Whether the WordPiece road lower-cases the text and takes its
      --  accents off before looking pieces up, as the file's normalizer
      --  says; see Load.
      Lowercase     : Boolean := True;
      Strip_Accents : Boolean := True;

      --  Whether the whitespace beside a marker is taken off the text
      --  around it, as the other runtime marks a few vocabularies' special
      --  pieces by name: every marker of a Phi-3 file strips what follows
      --  it but for <unk>, <s> and <|endoftext|>, and the mask of the jina
      --  and ModernBERT embedders strips what comes before it. See
      --  Strips_Right and Strips_Left in the body.
      Right_Strips  : Boolean := False;
      Left_Strip    : Token_Id := No_Token;

      --  The longest piece this vocabulary calls a control token or one of
      --  its author's own, which is as far as the scan for a marker in the
      --  text can ever have to look. Zero when there is no such piece, and
      --  then the scan does not run at all.
      --
      --  It is here because the scan used to reach Max_Token_Bytes at every
      --  bracket in the text, and text is untrusted: sixty thousand brackets
      --  -- well inside the documented input limit -- took twenty-five
      --  seconds where the same length of ordinary text took four
      --  hundredths.
      Longest_Marker : Natural := 0;

      --  And the bytes such a piece may begin with. The scan used to look
      --  only where the text opened a bracket, which is where the markers a
      --  chat template writes begin -- but not where every marker begins. A
      --  published GPT-NeoX vocabulary calls its runs of two to twenty-four
      --  spaces its author's own pieces, and a bert vocabulary spells its
      --  own with square brackets; neither was seen, and a run of spaces
      --  came back as one space and a led word rather than as the piece the
      --  file names for it.
      --
      --  A byte set rather than one character, because the bound this
      --  replaces is what keeps the scan from costing the reader of a
      --  hostile text: a position whose byte no piece begins with is
      --  answered without a single lookup, as before.
      Marker_Starts : Byte_Set := [others => False];
   end record;

   --  Release prepared vocabulary storage owned by the finalized tokenizer.
   --  @param Item Vocabulary whose owned tokenizer data is being released.
   overriding procedure Finalize (Item : in out Vocabulary);

end Model_Runner.Tokenizer;
