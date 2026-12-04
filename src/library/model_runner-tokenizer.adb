with Ada.Characters.Handling;
with Ada.Exceptions;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded;
with Ada.Unchecked_Deallocation;

with Model_Runner.Numerics;
with Model_Runner.Tokenizer.Cutting;
with Model_Runner.Tokenizer.Folding;
with Model_Runner.UTF8;

package body Model_Runner.Tokenizer is

   --  A token score comes out of the file as a float and any bit pattern is
   --  possible, so a not-a-number is ordinary input here rather than a
   --  fault. Validity checking raises when one is read, before anything can
   --  decide what to do about it, which turns a vocabulary with a strange
   --  score into the program reporting a defect in itself. The same reason
   --  the kernels give. Bounds and range checking are untouched.
   pragma Suppress (Validity_Check);

   use type Model_Runner.Errors.Error_Code;

   package E renames Model_Runner.Errors;
   package Containers renames Model_Runner.GGUF.Containers;

   --  SentencePiece writes a space as U+2581 LOWER ONE EIGHTH BLOCK.
   Space_Marker : constant String :=
     [1 => Character'Val (16#E2#),
      2 => Character'Val (16#96#),
      3 => Character'Val (16#81#)];

   --  Largest token text accepted from a vocabulary entry.
   Max_Token_Bytes : constant := 1024;

   --  How large a normalization table this will read. A published one is
   --  about a quarter of a megabyte; four is room for one much larger and
   --  a refusal for a file that states a hundred, which costs the reader
   --  nothing to state and would cost this the memory to hold.
   Max_Charsmap : constant := 4 * 1024 * 1024;

   --  How long a normalized text this will find a best path through. The
   --  path costs one record a byte of it, and the table the file carries
   --  may make a byte into several, so the bound is on what comes out of
   --  the normalization rather than on what went into it.
   Max_Normalized : constant := 1024 * 1024;

   --  How many pieces one word may be spelled from on the WordPiece road.
   --  A word longer than this is one unknown token rather than a spelling
   --  that grows with the input: the bound refuses rather than allocates,
   --  as every bound here does. The longest word in a published vocabulary
   --  is spelled from a handful.
   Max_Pieces  : constant := 128;

   Hex : constant String := "0123456789ABCDEF";

   procedure Deallocate is
     new Ada.Unchecked_Deallocation (String, Text_Pool);

   procedure Free_Nodes is
     new Ada.Unchecked_Deallocation (Trie_Nodes, Trie_Access);

   procedure Free_Charsmap is
     new Ada.Unchecked_Deallocation (Charsmap_Table, Charsmap_Access);

   -----------
   -- Close --
   -----------

   procedure Close (Item : in out Vocabulary) is
   begin
      if Item.Pool /= null then
         Deallocate (Item.Pool);
      end if;
      Item.Pool_Used := 0;
      Item.Entries.Clear;
      Item.Lookup.Clear;
      Item.Markers.Clear;
      Item.Loaded := False;
      Item.Model := Kind_Unsupported;
      Item.Beginning := No_Token;
      Item.Ending := No_Token;
      Item.Unknown := No_Token;
      Item.Turn_Ends := [others => No_Token];
      Item.Turn_End_Count := 0;
      Item.Byte_Tokens := [others => No_Token];
      Item.Byte_Fallback := False;
      Item.Longest_Marker := 0;
      Item.Marker_Starts := [others => False];
      Item.Space_Prefix := True;
      Item.Lowercase := True;
      Item.Strip_Accents := True;
      Item.Right_Strips := False;
      Item.Left_Strip := No_Token;
      Item.Merge_Spaces := False;
      Item.Longest_Piece := 0;
      Item.Unknown_Cost := 0.0;
      --  And what a load sets only where a file says so: a vocabulary
      --  loaded again in its place kept whole-word lookup, and the flags,
      --  of the one before.
      Item.Whole_First := False;
      Item.Raw_Pieces := False;
      Item.Add_Beginning := True;
      Item.Add_End := False;
      Item.Pair := (others => <>);
      Item.Cutting := Rule_Default;
      Item.Model_Text := Model_Runner.Text.Empty;

      if Item.Charsmap /= null then
         if Item.Charsmap.Nodes /= null then
            Free_Nodes (Item.Charsmap.Nodes);
         end if;
         if Item.Charsmap.Replacements /= null then
            Deallocate (Item.Charsmap.Replacements);
         end if;
         Free_Charsmap (Item.Charsmap);
      end if;
   exception
      when others =>
         Item.Loaded := False;
   end Close;

   --------------
   -- Finalize --
   --------------

   overriding procedure Finalize (Item : in out Vocabulary) is
   begin
      Close (Item);
   end Finalize;

   ----------------
   -- Is_Loaded --
   ----------------

   function Is_Loaded (Item : Vocabulary) return Boolean is (Item.Loaded);

   ----------
   -- Size --
   ----------

   function Size (Item : Vocabulary) return Natural
   is (Natural (Item.Entries.Length));

   -------------------
   -- Storage_Bytes --
   -------------------

   function Storage_Bytes (Item : Vocabulary) return Natural
   is (Item.Pool_Used);

   ----------
   -- Kind --
   ----------

   function Kind (Item : Vocabulary) return Model_Kind is (Item.Model);

   -----------------
   -- Model_Name --
   -----------------

   function Model_Name (Item : Vocabulary) return String
   is (Model_Runner.Text.To_String (Item.Model_Text));

   ----------------------
   -- Beginning_Token --
   ----------------------

   function Beginning_Token (Item : Vocabulary) return Token_Id
   is (Item.Beginning);

   ----------------
   -- End_Token --
   ----------------

   function End_Token (Item : Vocabulary) return Token_Id is (Item.Ending);

   ---------------------
   -- Ends_Generation --
   ---------------------

   function Ends_Generation
     (Item : Vocabulary; Token : Token_Id) return Boolean is
   begin
      if Token = Item.Ending and then Token /= No_Token then
         return True;
      end if;
      for Index in 1 .. Item.Turn_End_Count loop
         if Item.Turn_Ends (Index) = Token then
            return True;
         end if;
      end loop;
      return False;
   end Ends_Generation;

   --------------------
   -- Unknown_Token --
   --------------------

   function Unknown_Token (Item : Vocabulary) return Token_Id is (Item.Unknown);

   ---------------------
   -- Adds_Beginning --
   ---------------------

   function Adds_Beginning (Item : Vocabulary) return Boolean
   is (Item.Add_Beginning and then Item.Beginning /= No_Token);

   ---------------
   -- Adds_End --
   ---------------

   function Adds_End (Item : Vocabulary) return Boolean
   is (Item.Add_End and then Item.Ending /= No_Token);

   ------------------
   -- Pair_Markers --
   ------------------

   function Pair_Markers (Item : Vocabulary) return Pair_Rule is (Item.Pair);

   -------------------------
   -- Has_Byte_Fallback --
   -------------------------

   function Has_Byte_Fallback (Item : Vocabulary) return Boolean
   is (Item.Byte_Fallback);

   ---------------
   -- Is_Valid --
   ---------------

   function Is_Valid (Item : Vocabulary; Token : Token_Id) return Boolean
   is (Token >= 0 and then Natural (Token) < Size (Item));

   -----------------
   -- Token_Text --
   -----------------

   function Token_Text (Item : Vocabulary; Token : Token_Id) return String is
   begin
      if not Is_Valid (Item, Token) or else Item.Pool = null then
         return "";
      end if;

      declare
         Found : Token_Entry renames Item.Entries (Natural (Token) + 1);
      begin
         if Found.Last < Found.First then
            return "";
         end if;
         return Item.Pool.all (Found.First .. Found.Last);
      end;
   end Token_Text;

   ---------------
   -- Class_Of --
   ---------------

   function Class_Of (Item : Vocabulary; Token : Token_Id) return Token_Class is
   begin
      if not Is_Valid (Item, Token) then
         return Class_Unused;
      else
         return Item.Entries (Natural (Token) + 1).Class;
      end if;
   end Class_Of;

   --  An RWKV piece as the bytes it stands for. The file writes each as a
   --  Python string literal's body: a backslash before t, n or r is that
   --  control character, before x it is two hexadecimal digits of a byte,
   --  and before anything else it is that thing itself.
   function Unescape_RWKV (Text : String) return String is
      Result : String (1 .. Text'Length);
      Filled : Natural := 0;
      At_Pos : Natural := Text'First;

      function Digit (C : Character) return Natural
      is (case C is
             when '0' .. '9' => Character'Pos (C) - Character'Pos ('0'),
             when 'a' .. 'f' => Character'Pos (C) - Character'Pos ('a') + 10,
             when 'A' .. 'F' => Character'Pos (C) - Character'Pos ('A') + 10,
             when others => 0);
   begin
      while At_Pos <= Text'Last loop
         if Text (At_Pos) = '\' and then At_Pos < Text'Last then
            declare
               Next : constant Character := Text (At_Pos + 1);
            begin
               Filled := Filled + 1;
               case Next is
                  when 't' =>
                     Result (Filled) := ASCII.HT;
                     At_Pos := At_Pos + 2;
                  when 'n' =>
                     Result (Filled) := ASCII.LF;
                     At_Pos := At_Pos + 2;
                  when 'r' =>
                     Result (Filled) := ASCII.CR;
                     At_Pos := At_Pos + 2;
                  when 'x' =>
                     if At_Pos + 3 <= Text'Last then
                        Result (Filled) :=
                          Character'Val (Digit (Text (At_Pos + 2)) * 16
                                         + Digit (Text (At_Pos + 3)));
                        At_Pos := At_Pos + 4;
                     else
                        Result (Filled) := Next;
                        At_Pos := At_Pos + 2;
                     end if;
                  when others =>
                     Result (Filled) := Next;
                     At_Pos := At_Pos + 2;
               end case;
            end;
         else
            Filled := Filled + 1;
            Result (Filled) := Text (At_Pos);
            At_Pos := At_Pos + 1;
         end if;
      end loop;
      return Result (1 .. Filled);
   end Unescape_RWKV;

   ----------
   -- Find --
   ----------

   function Find (Item : Vocabulary; Text : String) return Token_Id is
      Found : Boolean;
      Value : Token_Id;
   begin
      Item.Lookup.Find (Text, Found, Value);
      return (if Found then Value else No_Token);
   end Find;

   --  Score of a token, used to order candidate merges.
   function Score_Of (Item : Vocabulary; Token : Token_Id) return Float is
   begin
      if not Is_Valid (Item, Token) then
         return Float'First;
      else
         return Item.Entries (Natural (Token) + 1).Score;
      end if;
   end Score_Of;

   ----------
   -- Load --
   ----------

   procedure Load
     (Item   : in out Vocabulary;
      Source : Containers.Container;
      Bounds : Model_Runner.Limits.Model_Limits :=
        Model_Runner.Limits.Default_Model_Limits;
      Status : out E.Error_Info)
   is
      Count      : Natural;
      Has_Scores : Boolean := False;
      Has_Types  : Boolean := False;
      Scratch    : E.Error_Info;
      Number     : Long_Long_Integer;

      --  Where the vocabulary's arrays are among the file's entries,
      --  found once rather than once an element: a hundred and fifty
      --  thousand pieces read three ways each hashed the key every time.
      Tokens_At   : constant Natural :=
        Containers.Find (Source, "tokenizer.ggml.tokens");
      Scores_At   : constant Natural :=
        Containers.Find (Source, "tokenizer.ggml.scores");
      Types_At    : constant Natural :=
        Containers.Find (Source, "tokenizer.ggml.token_type");
      Merges_At   : constant Natural :=
        Containers.Find (Source, "tokenizer.ggml.merges");
      Charsmap_At : constant Natural :=
        Containers.Find (Source, "tokenizer.ggml.precompiled_charsmap");

      --  Whether the byte-pair rule the file names is one whose files
      --  begin a text with a marker where they do not say: the Llama 3
      --  family's, Tekken's and Chameleon's, as llama.cpp reads them.
      Rule_Begins : Boolean := False;
   begin
      Close (Item);

      declare
         Name : constant String :=
           Containers.String_Value (Source, "tokenizer.ggml.model");
      begin
         if Name = "" then
            Status := E.Make (E.Tokenizer_Missing_Model);
            return;
         end if;

         Item.Model_Text := Model_Runner.Text.To_Bounded (Name);

         if Name = "llama" then
            Item.Model := Kind_SentencePiece;
         elsif Name = "bert" then
            --  No cutting rule to name and no merge table to read. What a
            --  WordPiece vocabulary states beyond its pieces is how the text
            --  is changed before they are looked up: lower-cased, and the
            --  accents taken off, each where the file's normalizer says --
            --  tokenizer.ggml.normalizer.lowercase, true where absent, and
            --  normalizer.strip_accents, which follows the lowercasing where
            --  absent, as the other runtime reads the two. A cased bert's
            --  vocabulary holds capitals, and folding the text before
            --  looking them up spelled every capital word unknown. The older
            --  do_lower_case is read where the newer key is not written.
            Item.Model := Kind_WordPiece;

            declare
               Folds, Strips : Boolean;
               Local         : E.Error_Info;
            begin
               Containers.Get_Boolean
                 (Source, "tokenizer.ggml.normalizer.lowercase", Folds, Local);
               if not E.Is_Ok (Local) then
                  Containers.Get_Boolean
                    (Source, "tokenizer.ggml.do_lower_case", Folds, Local);
               end if;
               Item.Lowercase := (if E.Is_Ok (Local) then Folds else True);

               Containers.Get_Boolean
                 (Source, "tokenizer.ggml.normalizer.strip_accents", Strips,
                  Local);
               Item.Strip_Accents :=
                 (if E.Is_Ok (Local) then Strips else Item.Lowercase);
            end;
         elsif Name = "gemma4" then
            --  A byte-pair vocabulary of the text's own characters,
            --  which llama.cpp begins every text with its marker for.
            Item.Model := Kind_BPE;
            Item.Raw_Pieces := True;
            Rule_Begins := True;
         elsif Name = "t5" then
            Item.Model := Kind_Unigram;
         elsif Name = "rwkv" then
            Item.Model := Kind_RWKV;
         elsif Name = "gpt2" then
            Item.Model := Kind_BPE;

            --  Which rule cuts the text before any merging happens. The
            --  vocabularies differ here and the difference is not small:
            --  under the original rule only a space may lead a word, while
            --  the later ones let any single character that is neither
            --  letter nor digit do it, so "tab<TAB>and" is three pieces
            --  under one and two under the other, and the models are
            --  trained on one answer each.
            --
            --  Only a rule this implements is accepted. The others are
            --  refused by name rather than cut by the wrong rule, because a
            --  wrong cut yields tokens that decode back to the same text
            --  and mean something else to the model -- there is nothing
            --  downstream that would notice. Three names the other runtime
            --  knows are refused here on purpose: gemma4, sarvam-moe and
            --  whitespace are not cutting rules but another road, pieces
            --  looked up as the bytes they are rather than through the
            --  stand-in alphabet, and this road does not take it.
            declare
               Cutting : constant String :=
                 Containers.String_Value (Source, "tokenizer.ggml.pre");
            begin
               if Cutting = "" or else Cutting = "default" then
                  --  What a vocabulary that names no rule is cut by,
                  --  and what the name "default" asks for outright. It is
                  --  not the original rule: it cuts every run of
                  --  punctuation out of the text first, which loses the
                  --  contractions and the space before a full stop, and it
                  --  takes digits in threes with nothing before them. The
                  --  other runtime says as much when it reads such a file,
                  --  in four lines of capitals about degraded quality.
                  Item.Cutting := Rule_Default;
               elsif Cutting = "gpt-2" or else Cutting = "mpt"
                 or else Cutting = "olmo" or else Cutting = "jais"
                 or else Cutting = "trillion"
                 or else Cutting = "granite-docling" or else Cutting = "phi-2"
                 or else Cutting = "gigachat" or else Cutting = "a.x-4.0"
                 or else Cutting = "mellum" or else Cutting = "modern-bert"
                 or else Cutting = "roberta-bpe" or else Cutting = "exaone4"
                 or else Cutting = "jina-es" or else Cutting = "jina-de"
                 or else Cutting = "jina-v1-en" or else Cutting = "jina-v2-es"
                 or else Cutting = "jina-v2-de"
                 or else Cutting = "jina-v2-code"
               then
                  Item.Cutting := Rule_GPT2;
               elsif Cutting = "falcon" then
                  --  Leads a run as the original does, but cuts
                  --  punctuation out first and groups digits in threes,
                  --  which only shows on a run of three or more.
                  Item.Cutting := Rule_Falcon;
               elsif Cutting = "llama3" or else Cutting = "llama-v3"
                 or else Cutting = "llama-bpe" or else Cutting = "falcon3"
                 or else Cutting = "falcon-h1" or else Cutting = "pixtral"
                 or else Cutting = "midm-2.0" or else Cutting = "lfm2"
                 or else Cutting = "jina-v5-nano"
               then
                  --  These vocabularies take a piece whole when they hold
                  --  it; the four below cut the same way and do not.
                  Item.Cutting := Rule_Llama3;
                  Item.Whole_First := True;
                  Rule_Begins := True;
               elsif Cutting = "dbrx" or else Cutting = "smaug-bpe"
                 or else Cutting = "glm4" or else Cutting = "chatglm-bpe"
               then
                  Item.Cutting := Rule_Llama3;
               elsif Cutting = "minicpm5" then
                  --  Digits in threes first and then Llama 3's expression
                  --  with a whole run of digits. Not Llama 3's rule, though
                  --  it reads as one: a run of spaces before a digit is cut
                  --  by the first pass into a piece of its own, and Llama 3
                  --  leaves that run's last space to stand alone.
                  Item.Cutting := Rule_MiniCPM5;
                  Item.Whole_First := True;
               elsif Cutting = "jais-2" then
                  Item.Cutting := Rule_Jais2;
               elsif Cutting = "qwen2" or else Cutting = "stablelm2"
                 or else Cutting = "deepseek-r1-qwen"
                 or else Cutting = "kormo" or else Cutting = "f2llmv2"
                 or else Cutting = "megrez" or else Cutting = "hunyuan"
                 or else Cutting = "grok-2" or else Cutting = "solar-open"
               then
                  Item.Cutting := Rule_Qwen2;
               elsif Cutting = "qwen35" then
                  --  Qwen 2's rule with combining marks kept in the word
                  --  they follow rather than cut out as symbols.
                  Item.Cutting := Rule_Qwen35;
               elsif Cutting = "qwen4" then
                  --  Qwen 3.5's rule, a word the vocabulary holds taken
                  --  whole: Qwen4's vocabulary is tiktoken's, whose merges
                  --  need not build every token (llama.cpp ignore_merges).
                  Item.Cutting := Rule_Qwen35;
                  Item.Whole_First := True;
               elsif Cutting = "bailingmoe" or else Cutting = "bailingmoe2"
                 or else Cutting = "llada-moe"
               then
                  Item.Cutting := Rule_Bailing;
               elsif Cutting = "seed-coder" then
                  Item.Cutting := Rule_Seed_Coder;
               elsif Cutting = "laguna" then
                  Item.Cutting := Rule_Laguna;
               elsif Cutting = "exaone-moe" then
                  Item.Cutting := Rule_ExaOne_MoE;
               elsif Cutting = "tekken" then
                  Item.Cutting := Rule_Tekken;
                  Item.Whole_First := True;
                  Rule_Begins := True;
               elsif Cutting = "gpt-4o" or else Cutting = "llama4"
                 or else Cutting = "kanana2" or else Cutting = "talkie"
                 or else Cutting = "minimax-m2"
                 or else Cutting = "inkling2"
               then
                  --  Inkling 2 uses this same expression and has no implicit
                  --  beginning marker. Its explicit metadata is read below.
                  Item.Cutting := Rule_GPT4o;
               elsif Cutting = "granite-embed-multi-97m" then
                  --  GPT-4o's expression with the marks named beside the
                  --  letters, which the category-based reading of that
                  --  expression already has; and pieces taken whole.
                  Item.Cutting := Rule_GPT4o;
                  Item.Whole_First := True;
               elsif Cutting = "tiny_aya" or else Cutting = "cohere2moe" then
                  Item.Cutting := Rule_Tiny_Aya;
               elsif Cutting = "youtu" then
                  Item.Cutting := Rule_Youtu;
                  Item.Whole_First := True;
               elsif Cutting = "kimi-k2" then
                  Item.Cutting := Rule_Kimi_K2;
               elsif Cutting = "deepseek-llm" then
                  Item.Cutting := Rule_DeepSeek_LLM;
               elsif Cutting = "deepseek-coder" then
                  Item.Cutting := Rule_DeepSeek_Coder;
               elsif Cutting = "deepseek-v3" or else Cutting = "hunyuan-dense"
                 or else Cutting = "joyai-llm"
               then
                  Item.Cutting := Rule_DeepSeek3;
               elsif Cutting = "afmoe" then
                  Item.Cutting := Rule_AFMoE;
               elsif Cutting = "bloom" or else Cutting = "poro-chat"
                 or else Cutting = "gpt3-finnish"
               then
                  Item.Cutting := Rule_Bloom;
               elsif Cutting = "viking" then
                  Item.Cutting := Rule_Viking;
               elsif Cutting = "superbpe" then
                  Item.Cutting := Rule_SuperBPE;
               elsif Cutting = "chameleon" then
                  Item.Cutting := Rule_Chameleon;
                  Rule_Begins := True;
               elsif Cutting = "smollm" or else Cutting = "starcoder"
                 or else Cutting = "refact" or else Cutting = "command-r"
                 or else Cutting = "codeshell" or else Cutting = "exaone"
                 or else Cutting = "minerva-7b" or else Cutting = "mellum2"
               then
                  --  Leads a run as the original does -- a space may, a
                  --  tab may not -- and takes digits one at a time with
                  --  nothing before them, as qwen2 does. Starcoder is on
                  --  this rule and not the original one: the two are one
                  --  block in the other runtime, and the vocabulary
                  --  starcoder ships cannot tell them apart because no
                  --  piece of it spans a digit and anything else.
                  Item.Cutting := Rule_SmolLM;
               else
                  Item.Model := Kind_Unsupported;
                  Status := E.Make (E.Tokenizer_Unsupported_Model);
                  E.Add_Text (Status, "model", Cutting, E.Param_Identifier);
                  return;
               end if;
            end;
         else
            Item.Model := Kind_Unsupported;
            Status := E.Make (E.Tokenizer_Unsupported_Model);
            E.Add_Text (Status, "model", Name, E.Param_Identifier);
            return;
         end if;
      end;

      Containers.Get_Array_Length
        (Source, "tokenizer.ggml.tokens",
         Model_Runner.GGUF.Value_String, Count, Status);
      if E.Is_Error (Status) then
         Status := E.Make (E.Tokenizer_Missing_Tokens);
         return;
      end if;

      if Count = 0 or else Count > Bounds.Max_Vocabulary then
         Status := E.Make (E.Tokenizer_Vocabulary_Too_Large);
         E.Add_Integer (Status, "size", Long_Long_Integer (Count));
         E.Add_Integer (Status, "limit", Long_Long_Integer (Bounds.Max_Vocabulary));
         return;
      end if;

      declare
         Probe : Natural;
      begin
         --  A table that is absent is not an error: a vocabulary without
         --  scores merges left to right, and one without token types has no
         --  added tokens. A table that is there and does not match the
         --  vocabulary is another matter. Scores decide which merge wins, so
         --  quietly dropping a short table tokenizes the same text
         --  differently and says nothing.
         Containers.Get_Array_Length
           (Source, "tokenizer.ggml.scores",
            Model_Runner.GGUF.Value_Float32, Probe, Scratch);
         if E.Is_Ok (Scratch) then
            if Probe /= Count then
               Status := E.Make (E.Tokenizer_Invalid_Scores);
               E.Add_Integer (Status, "size", Long_Long_Integer (Probe));
               E.Add_Integer (Status, "expected", Long_Long_Integer (Count));
               return;
            end if;
            Has_Scores := True;
         elsif Scratch.Code /= E.GGUF_Missing_Metadata_Key then
            Status := E.Make (E.Tokenizer_Invalid_Scores);
            return;
         else
            Has_Scores := False;
         end if;

         --  On the unigram road the scores are not an aid to the answer,
         --  they are the answer: what is chosen is the cut whose scores sum
         --  highest. A vocabulary without them merges left to right on
         --  every other road and means nothing at all on this one, so it is
         --  refused rather than read as a vocabulary of equals.
         if Item.Model = Kind_Unigram and then not Has_Scores then
            Status := E.Make (E.Tokenizer_Invalid_Scores);
            return;
         end if;

         Containers.Get_Array_Length
           (Source, "tokenizer.ggml.token_type",
            Model_Runner.GGUF.Value_Int32, Probe, Scratch);
         if E.Is_Ok (Scratch) then
            if Probe /= Count then
               Status := E.Make (E.Tokenizer_Invalid_Token_Type);
               E.Add_Integer (Status, "size", Long_Long_Integer (Probe));
               E.Add_Integer (Status, "expected", Long_Long_Integer (Count));
               return;
            end if;
            Has_Types := True;
         elsif Scratch.Code /= E.GGUF_Missing_Metadata_Key then
            Status := E.Make (E.Tokenizer_Invalid_Token_Type);
            return;
         else
            Has_Types := False;
         end if;
      end;

      --  Two passes: size the pool exactly, then fill it. This avoids a
      --  growth policy in a path a hostile file controls the length of.
      declare
         Total : Natural := 0;
      begin
         for Index in 1 .. Count loop
            declare
               Length : Natural;
            begin
               Containers.Get_String_Element_Length
                 (Source, "tokenizer.ggml.tokens", Index, Length, Scratch,
                  Tokens_At);
               if E.Is_Error (Scratch) or else Length > Max_Token_Bytes then
                  Status := E.Make (E.Tokenizer_Invalid_Token_Text);
                  E.Add_Integer (Status, "index", Long_Long_Integer (Index));
                  return;
               end if;
               Total := Total + Length;
            end;
         end loop;

         Item.Pool := new String (1 .. Natural'Max (Total, 1));
      end;

      --  The running lowest score, which becomes what an unseen character
      --  costs once every piece has been read.
      Item.Unknown_Cost := Float'Last;

      --  Room for every piece and every entry at once: grown as they came,
      --  the maps rehashed every piece read so far a dozen times over.
      Item.Lookup.Reserve (Count, Item.Pool'Length);
      Item.Entries.Reserve_Capacity (Ada.Containers.Count_Type (Count));

      for Index in 1 .. Count loop
         declare
            Buffer : String (1 .. Max_Token_Bytes);
            Last   : Natural;
            Entry_Value : Token_Entry;
         begin
            Containers.Get_String_Element
              (Source, "tokenizer.ggml.tokens", Index, Buffer, Last, Scratch,
               Tokens_At);
            if E.Is_Error (Scratch) then
               Status := E.Make (E.Tokenizer_Invalid_Token_Text);
               E.Add_Integer (Status, "index", Long_Long_Integer (Index));
               return;
            end if;

            Entry_Value.First := Item.Pool_Used + 1;
            Entry_Value.Last := Item.Pool_Used + Last;
            if Last > 0 then
               Item.Pool.all (Entry_Value.First .. Entry_Value.Last) :=
                 Buffer (1 .. Last);
            end if;
            Item.Pool_Used := Item.Pool_Used + Last;

            if Has_Scores then
               declare
                  Value : Model_Runner.Numerics.Wide_Real;
               begin
                  Containers.Get_Float_Element
                    (Source, "tokenizer.ggml.scores", Index, Value, Scratch,
                     Scores_At);
                  if E.Is_Ok (Scratch) then
                     Entry_Value.Score := Float (Value);
                  end if;
               end;
            end if;

            if Has_Types then
               Containers.Get_Integer_Element
                 (Source, "tokenizer.ggml.token_type", Index, Number, Scratch,
                  Types_At);
               if E.Is_Ok (Scratch) then
                  --  GGUF token types: 1 normal, 2 unknown, 3 control,
                  --  4 user defined, 5 unused, 6 byte.
                  case Number is
                     when 2      => Entry_Value.Class := Class_Unknown;
                     when 3      => Entry_Value.Class := Class_Control;
                     when 4      => Entry_Value.Class := Class_User_Defined;
                     when 5      => Entry_Value.Class := Class_Unused;
                     when 6      => Entry_Value.Class := Class_Byte;
                     when others => Entry_Value.Class := Class_Normal;
                  end case;
               end if;
            end if;

            Item.Entries.Append (Entry_Value);

            --  A marker is a control piece, an author's own, or the unknown
            --  piece written out -- "<unk>" in a text is that token, as the
            --  other runtime partitions its special pieces out of a text.
            if Entry_Value.Class
                 in Class_Control | Class_User_Defined | Class_Unknown
              and then Last > 0
            then
               Item.Longest_Marker := Natural'Max (Item.Longest_Marker, Last);
               Item.Marker_Starts (Buffer (1)) := True;
            end if;

            --  What the best-path road needs about the vocabulary as a
            --  whole: how far ahead a piece can reach, and the lowest score
            --  an ordinary piece carries. The lowest is taken over the
            --  ordinary pieces alone, because the special ones are written
            --  with a score of zero or with a filler and neither says
            --  anything about what a rare piece costs.
            --  Over the pieces a road looks up in a text: a control piece
            --  and an author's own are cut out of the text before any road
            --  sees it (Marker_At), and one long added piece made the
            --  best-path walk try every length up to it at every byte.
            --  RWKV's walk takes every piece.
            if Last > 0
              and then (Item.Model = Kind_RWKV
                        or else Entry_Value.Class
                                  not in Class_Control | Class_User_Defined)
            then
               Item.Longest_Piece :=
                 Natural'Max
                   (Item.Longest_Piece,
                    (if Item.Model = Kind_RWKV
                     then Unescape_RWKV (Buffer (1 .. Last))'Length
                     else Last));
            end if;

            --  Over the scores that are numbers: one of -inf made the
            --  unknown's cost -inf, and no path through an unknown was ever
            --  better than none.
            if Entry_Value.Class = Class_Normal
              and then Entry_Value.Score = Entry_Value.Score
              and then Entry_Value.Score > Float'First
              and then Entry_Value.Score < Item.Unknown_Cost
            then
               Item.Unknown_Cost := Entry_Value.Score;
            end if;

            declare
               --  An RWKV piece is looked up by the bytes it stands for,
               --  which is what a text is cut into.
               Text : constant String :=
                 (if Last = 0 then ""
                  elsif Item.Model = Kind_RWKV
                  then Unescape_RWKV (Buffer (1 .. Last))
                  else Buffer (1 .. Last));
            begin
               if Text /= "" then
                  begin
                     --  A repeated piece is its last id, as llama.cpp reads
                     --  one: the text a later entry repeats is that entry's.
                     Item.Lookup.Include (Text, Token_Id (Index - 1));
                     if Entry_Value.Class
                          in Class_Control | Class_User_Defined | Class_Unknown
                     then
                        Item.Markers.Include (Text, Token_Id (Index - 1));
                     end if;
                  end;
               end if;
            end;
         end;
      end loop;

      --  The pieces the other runtime makes control by their text, whatever
      --  the file types them: a turn's or a generation's end, and a fill-in
      --  marker the file names no identifier for (llama-vocab.cpp). A
      --  Qwen2 file types its "</s>" and a Falcon file its "<|endoftext|>"
      --  as ordinary pieces, and llama.cpp reads either written in a text
      --  as the token, where this read it as its characters. And the one
      --  it makes ordinary: "</s>" beside Gemma 4's "<|tool_response>".
      declare
         procedure Make_Control (Text : String) is
            Token : constant Token_Id := Find (Item, Text);
         begin
            if Token /= No_Token
              and then Item.Entries (Natural (Token) + 1).Class
                         not in Class_Control | Class_User_Defined
                              | Class_Unknown
            then
               Item.Entries (Natural (Token) + 1).Class := Class_Control;
               Item.Markers.Include (Text, Token);
               Item.Longest_Marker :=
                 Natural'Max (Item.Longest_Marker, Text'Length);
               Item.Marker_Starts (Text (Text'First)) := True;
            end if;
         end Make_Control;

         --  The names of a list, each ended by a nought byte.
         Stop : constant Character := ASCII.NUL;

         --  Every name of a list: the ends of a turn or of a generation.
         procedure Every_Named (Names : String) is
            From : Positive := Names'First;
         begin
            for Index in Names'Range loop
               if Names (Index) = Stop then
                  Make_Control (Names (From .. Index - 1));
                  From := Index + 1;
               end if;
            end loop;
         end Every_Named;

         --  A fill-in group: the first of its names the vocabulary holds,
         --  where the file names no identifier for it.
         procedure First_Named (Key, Old_Key : String; Names : String) is
            From : Positive := Names'First;
         begin
            if Containers.Has (Source, Key)
              or else (Old_Key /= "" and then Containers.Has (Source, Old_Key))
            then
               return;
            end if;
            for Index in Names'Range loop
               if Names (Index) = Stop then
                  if Find (Item, Names (From .. Index - 1)) /= No_Token then
                     Make_Control (Names (From .. Index - 1));
                     return;
                  end if;
                  From := Index + 1;
               end if;
            end loop;
         end First_Named;

         --  DeepSeek's full-width bar and SentencePiece's space, in bytes.
         Bar   : constant String :=
           Character'Val (16#EF#) & Character'Val (16#BD#)
           & Character'Val (16#9C#);
         Space : constant String :=
           Character'Val (16#E2#) & Character'Val (16#96#)
           & Character'Val (16#81#);
      begin
         Every_Named
           ("<|eot_id|>" & Stop & "<|im_end|>" & Stop & "<|end|>" & Stop
            & "<|return|>" & Stop & "<|call|>" & Stop & "<|flush|>" & Stop
            & "<|calls|>" & Stop & "<end_of_turn>" & Stop
            & "<|endoftext|>" & Stop & "</s>" & Stop & "<|eom_id|>" & Stop
            & "<EOT>" & Stop & "_<EOT>" & Stop & "[EOT]" & Stop & "[EOS]"
            & Stop & "<|end_of_text|>" & Stop & "<end_of_utterance>" & Stop
            & "<eos>" & Stop & "<turn|>" & Stop & "<|tool_response>" & Stop
            & "<" & Bar & "end" & Space & "of" & Space & "sentence" & Bar
            & ">" & Stop & "[e~[" & Stop);

         First_Named
           ("tokenizer.ggml.fim_pre_token_id", "tokenizer.ggml.prefix_token_id",
            "<|fim_prefix|>" & Stop & "<fim-prefix>" & Stop & "<fim_prefix>"
            & Stop & "<" & Bar & "fim" & Space & "begin" & Bar & ">" & Stop
            & "<PRE>" & Stop & Space & "<PRE>" & Stop & "<|code_prefix|>"
            & Stop & "<|prefix|>" & Stop);
         First_Named
           ("tokenizer.ggml.fim_suf_token_id", "tokenizer.ggml.suffix_token_id",
            "<|fim_suffix|>" & Stop & "<fim-suffix>" & Stop & "<fim_suffix>"
            & Stop & "<" & Bar & "fim" & Space & "hole" & Bar & ">" & Stop
            & "<SUF>" & Stop & Space & "<SUF>" & Stop & "<|code_suffix|>"
            & Stop & "<|suffix|>" & Stop);
         First_Named
           ("tokenizer.ggml.fim_mid_token_id", "tokenizer.ggml.middle_token_id",
            "<|fim_middle|>" & Stop & "<fim-middle>" & Stop & "<fim_middle>"
            & Stop & "<" & Bar & "fim" & Space & "end" & Bar & ">" & Stop
            & "<MID>" & Stop & Space & "<MID>" & Stop & "<|code_middle|>"
            & Stop & "<|middle|>" & Stop);
         First_Named
           ("tokenizer.ggml.fim_pad_token_id", "",
            "<|fim_pad|>" & Stop & "<fim-pad>" & Stop & "<fim_pad>" & Stop
            & "<PAD>" & Stop & "[PAD]" & Stop);
         First_Named
           ("tokenizer.ggml.fim_rep_token_id", "",
            "<|fim_repo|>" & Stop & "<|repo_name|>" & Stop & "<fim-repo>"
            & Stop & "<REPO>" & Stop & "<reponame>" & Stop);
         First_Named
           ("tokenizer.ggml.fim_sep_token_id", "", "<|file_sep|>" & Stop);

         if Find (Item, "<|tool_response>") /= No_Token
           and then Find (Item, "</s>") /= No_Token
         then
            Item.Entries (Natural (Find (Item, "</s>")) + 1).Class :=
              Class_Normal;
            Item.Markers.Exclude ("</s>");
         end if;
      end;

      --  Special tokens.
      --
      --  A missing key leaves the identifier unset: not every model declares
      --  every special token. A key that is present but names no token is a
      --  different thing and is refused. Treating the two alike meant a file
      --  declaring token 999999 tokenized as though it had declared nothing,
      --  which changes the prompt the model sees without saying so.
      --
      --  Minus one is accepted and means the model has no such token. Files
      --  that carry the key without having the token write it that way, and
      --  it is already this vocabulary's No_Token.
      declare
         --  Read one identifier. Failed is set when the load cannot continue.
         procedure Special
           (Key    : String;
            Target : in out Token_Id;
            Failed : out Boolean)
         is
            Local : E.Error_Info;
            Value : Long_Long_Integer;
         begin
            Failed := False;

            Containers.Get_Integer
              (Source, Key, Long_Long_Integer (No_Token),
               Long_Long_Integer (Count - 1), Value, Local);

            if E.Is_Ok (Local) then
               Target := Token_Id (Value);
            elsif Local.Code /= E.GGUF_Missing_Metadata_Key then
               --  Reported as the container saw it: the diagnostic already
               --  names the key and whether it was the type or the value.
               Status := Local;
               Failed := True;
            end if;
         end Special;

         Refused : Boolean;
      begin
         --  The WordPiece road carries its own identifiers before any key is
         --  read, because the road is what decides them and not the file.
         --  The other runtime sets 101, 102 and 100 for a `bert` vocabulary
         --  and lets the file override; a published jina-bert-v2 states
         --  `cls_token_id` and `seperator_token_id` and neither
         --  `bos_token_id` nor `eos_token_id`, so read the two keys alone it
         --  wraps its text in nothing at all -- six tokens where the model
         --  was trained on eight, which is the same fault the all-MiniLM
         --  flags were and in a different key.
         --
         --  Guarded by the vocabulary's own size, because a fixture may be
         --  smaller than the identifiers a real one uses and an identifier
         --  outside the vocabulary is worse than none.
         if Item.Model = Kind_WordPiece then
            if Count > 103 then
               Item.Beginning := 101;
               Item.Ending := 102;
               Item.Unknown := 100;
            end if;
         end if;

         Special ("tokenizer.ggml.bos_token_id", Item.Beginning, Refused);
         if Refused then
            return;
         end if;

         Special ("tokenizer.ggml.eos_token_id", Item.Ending, Refused);
         if Refused then
            return;
         end if;

         --  And the name this road's own files use for the piece that ends
         --  a text, which the other runtime reads with the format's own
         --  spelling of "separator".
         if Item.Model = Kind_WordPiece then
            Special ("tokenizer.ggml.seperator_token_id", Item.Ending,
                     Refused);
            if Refused then
               return;
            end if;
         end if;

         Special ("tokenizer.ggml.unknown_token_id", Item.Unknown, Refused);
         if Refused then
            return;
         end if;

         --  The tokens that end a turn without ending the sequence: the two
         --  the file may declare, then the markers the chat formats write,
         --  looked up by text and taken only when the vocabulary marks them
         --  special -- a normal token that happens to spell <|end|> is text.
         --  Each is kept once, and Ending is not kept here at all, since
         --  Ends_Generation asks it first.
         declare
            procedure Keep (Token : Token_Id) is
            begin
               if Token = No_Token or else Token = Item.Ending then
                  return;
               end if;
               for Index in 1 .. Item.Turn_End_Count loop
                  if Item.Turn_Ends (Index) = Token then
                     return;
                  end if;
               end loop;
               if Item.Turn_End_Count < Item.Turn_Ends'Last then
                  Item.Turn_End_Count := Item.Turn_End_Count + 1;
                  Item.Turn_Ends (Item.Turn_End_Count) := Token;
               end if;
            end Keep;

            procedure Keep_Marked (Text : String) is
               Token : constant Token_Id := Find (Item, Text);
            begin
               if Token /= No_Token
                 and then Class_Of (Item, Token)
                            in Class_Control | Class_User_Defined
               then
                  Keep (Token);
               end if;
            end Keep_Marked;

            Declared : Token_Id;

            --  The harmony format's <|end|> ends a message, not the
            --  reply: gpt-oss writes its analysis, <|end|>, and then the
            --  answer, ended by <|return|> or by <|call|> for a tool. Taken
            --  as the end, every gpt-oss answer stopped after its thinking.
            --  A vocabulary carrying the pair is harmony's, as llama.cpp
            --  tells it (and solar-open's, with <|calls|> and <|flush|>).
            Harmony : constant Boolean :=
              (Find (Item, "<|return|>") /= No_Token
               and then Find (Item, "<|call|>") /= No_Token)
              or else (Find (Item, "<|calls|>") /= No_Token
                       and then Find (Item, "<|flush|>") /= No_Token);
         begin
            Declared := No_Token;
            Special ("tokenizer.ggml.eot_token_id", Declared, Refused);
            if Refused then
               return;
            end if;
            Keep (Declared);

            Declared := No_Token;
            Special ("tokenizer.ggml.eom_token_id", Declared, Refused);
            if Refused then
               return;
            end if;
            Keep (Declared);

            Keep_Marked ("<|im_end|>");
            Keep_Marked ("<|eot_id|>");
            if Harmony then
               Keep_Marked ("<|return|>");
               Keep_Marked ("<|call|>");
               Keep_Marked ("<|calls|>");
               Keep_Marked ("<|flush|>");
            else
               Keep_Marked ("<|end|>");
            end if;
            Keep_Marked ("<end_of_turn>");
            --  Gemma4's end of a turn, and the opening of a tool's answer,
            --  which the model writes after its call where it means to stop.
            Keep_Marked ("<turn|>");
            Keep_Marked ("<|tool_response>");
            Keep_Marked ("<|endoftext|>");
            Keep_Marked ("<|eom_id|>");
            Keep_Marked ("<|end_of_text|>");
            Keep_Marked ("<EOT>");
         end;

         --  The best-path road needs a piece to stand for what it cannot
         --  spell: the edge across an unseen character is the only thing
         --  keeping the lattice connected, so a vocabulary naming no
         --  unknown identifier has no answer at all for one character it
         --  has never seen. Refused here rather than at the first
         --  surprising prompt.
         if Item.Model = Kind_Unigram and then Item.Unknown = No_Token then
            Status := E.Make (E.Tokenizer_Missing_Byte_Fallback);
            return;
         end if;
      end;

      --  The same rule for the flags: absent means the model does not say,
      --  present but not a boolean means the file is wrong about itself.
      --
      --  Except on the WordPiece road, where absent does not mean the model
      --  does not say. A word-piece text is wrapped in its two markers by
      --  construction -- that is what the road is, not a policy a file
      --  chooses -- and a published all-MiniLM states the two identifiers
      --  and neither flag. Read as "does not say", it embedded six tokens
      --  where the model was trained on eight, and the vector that came
      --  back was a plausible 0.994 away from the right one: close enough
      --  to look correct beside anything but a second runtime.
      declare
         Flag : Boolean;
      begin
         --  What each road's files mean when they say nothing, as llama.cpp
         --  reads them: SentencePiece a marker in front; byte-pair none,
         --  but for the rules above; unigram (T5, XLM-R) one at the end.
         --  A GPT-2, Falcon or StarCoder file that named its beginning
         --  token and no flag had one put before every text here.
         case Item.Model is
            when Kind_WordPiece =>
               Item.Add_Beginning := True;
               Item.Add_End := True;
            when Kind_BPE =>
               Item.Add_Beginning := Rule_Begins;
               Item.Add_End := False;
            when Kind_Unigram =>
               Item.Add_Beginning := False;
               Item.Add_End := True;
            when others =>
               Item.Add_Beginning := True;
               Item.Add_End := False;
         end case;

         Containers.Get_Boolean
           (Source, "tokenizer.ggml.add_bos_token", Flag, Scratch);
         if E.Is_Ok (Scratch) then
            Item.Add_Beginning := Flag;
         elsif Scratch.Code /= E.GGUF_Missing_Metadata_Key then
            Status := Scratch;
            return;
         end if;

         Containers.Get_Boolean
           (Source, "tokenizer.ggml.add_eos_token", Flag, Scratch);
         if E.Is_Ok (Scratch) then
            Item.Add_End := Flag;
         elsif Scratch.Code /= E.GGUF_Missing_Metadata_Key then
            Status := Scratch;
            return;
         end if;

         --  A reranker's pair, joined as the other runtime joins it: the
         --  flags as the file and each road's defaults give them (WordPiece
         --  adds a separator and no end of its own; a byte-pair rule of the
         --  RoBERTa family adds a separator; unigram an end), before the
         --  single-text forcing below; the end marker as the file names
         --  it (none on WordPiece unless it does), the separator likewise
         --  over WordPiece's [SEP] -- its end marker, in a vocabulary too
         --  small to hold the 102 a real one uses. See Pair_Rule.
         declare
            Pre  : constant String :=
              Containers.String_Value (Source, "tokenizer.ggml.pre");
            Said : E.Error_Info;

            function Id_Of (Key : String; Default : Token_Id) return Token_Id
            is
               Value : Long_Long_Integer;
               Local : E.Error_Info;
            begin
               Containers.Get_Integer
                 (Source, Key, Long_Long_Integer (No_Token),
                  Long_Long_Integer (Count - 1), Value, Local);
               return (if E.Is_Ok (Local) then Token_Id (Value) else Default);
            end Id_Of;
         begin
            Item.Pair.Begins := Item.Add_Beginning;
            Item.Pair.Ends :=
              (case Item.Model is
                 when Kind_Unigram => True,
                 when others       => False);
            Containers.Get_Boolean
              (Source, "tokenizer.ggml.add_eos_token", Flag, Said);
            if E.Is_Ok (Said) then
               Item.Pair.Ends := Flag;
            end if;
            Item.Pair.Separates :=
              Item.Model = Kind_WordPiece
              or else (Item.Model = Kind_BPE
                       and then (Pre = "jina-v1-en" or else Pre = "jina-v2-code"
                                 or else Pre = "roberta-bpe"));
            Containers.Get_Boolean
              (Source, "tokenizer.ggml.add_sep_token", Flag, Said);
            if E.Is_Ok (Said) then
               Item.Pair.Separates := Flag;
            elsif Said.Code /= E.GGUF_Missing_Metadata_Key then
               Status := Said;
               return;
            end if;
            if Item.Model = Kind_RWKV then
               Item.Pair.Begins := False;
               Item.Pair.Ends := False;
            end if;

            Item.Pair.Beginning := Item.Beginning;
            Item.Pair.Separator :=
              Id_Of ("tokenizer.ggml.seperator_token_id",
                     (if Item.Model /= Kind_WordPiece then No_Token
                      elsif Count > 103 then 102
                      else Item.Ending));
            Item.Pair.Ending :=
              (if Item.Model = Kind_WordPiece
               then Id_Of ("tokenizer.ggml.eos_token_id", No_Token)
               else Item.Ending);
            if Item.Pair.Ending = No_Token then
               Item.Pair.Ending := Item.Pair.Separator;
            end if;
         end;

         --  RWKV adds nothing at either end, whatever a file says: its
         --  vocabulary has no beginning or ending to add, as llama.cpp
         --  reads it.
         if Item.Model = Kind_RWKV then
            Item.Add_Beginning := False;
            Item.Add_End := False;
         end if;

         --  And WordPiece adds both, whatever a file says: the classifier
         --  token first and the separator last are what every bert was
         --  trained to read, and the other runtime writes them for this
         --  road without asking the beginning and end flags. A file whose
         --  add_eos_token said false lost the separator here.
         if Item.Model = Kind_WordPiece then
            Item.Add_Beginning := True;
            Item.Add_End := True;
         end if;

         --  Which markers take the whitespace beside them off the text, by
         --  the names the other runtime knows them by (llama-vocab.cpp):
         --  a Phi-3 file's markers what follows them, so its template's
         --  "<|user|>\nHi<|end|>\n" reads no line ends; the mask of the
         --  jina-v2 and later embedders, and of ModernBERT, what comes
         --  before it.
         declare
            function Lower (Text : String) return String
            is (Ada.Characters.Handling.To_Lower (Text));

            function Holds (Text, Part : String) return Boolean
            is (Ada.Strings.Fixed.Index (Text, Part) > 0);

            Named : constant String :=
              Lower (Containers.String_Value (Source, "general.name"));
            Rule  : constant String :=
              Containers.String_Value (Source, "tokenizer.ggml.pre");
            Arch  : constant String :=
              Containers.String_Value (Source, "general.architecture");

            function Marker (Text : String) return Token_Id is
               Position : constant Token_Maps.Cursor :=
                 Item.Markers.Find (Text);
            begin
               return (if Token_Maps.Has_Element (Position)
                       then Token_Maps.Element (Position) else No_Token);
            end Marker;
         begin
            if Holds (Rule, "jina-v2-de") or else Holds (Rule, "jina-v2-es")
              or else Holds (Rule, "jina-v2-code")
              or else Holds (Arch, "nomic-bert-moe")
              or else Holds (Arch, "jina-bert-v3")
            then
               Item.Left_Strip := Marker ("<mask>");
            elsif Holds (Named, "phi-3") or else Holds (Named, "phi3") then
               Item.Right_Strips := True;
            elsif Holds (Named, "modern-bert") then
               Item.Left_Strip := Marker ("[MASK]");
            end if;
         end;

         --  And whether the SentencePiece road writes a marker before the
         --  first character. Absent means it does, which is what every such
         --  vocabulary meant until gemma2 and gemma3 said otherwise; this
         --  had not been read at all, so both were given every prompt with
         --  a marker they were not trained to see and answered a question
         --  spelled differently from the one asked.
         Containers.Get_Boolean
           (Source, "tokenizer.ggml.add_space_prefix", Flag, Scratch);
         if E.Is_Ok (Scratch) then
            Item.Space_Prefix := Flag;
         elsif Scratch.Code /= E.GGUF_Missing_Metadata_Key then
            Status := Scratch;
            return;
         elsif Item.Model = Kind_Unigram then
            --  A unigram file that does not say puts no marker first, as
            --  the other runtime reads one: its default is off, and only
            --  the SentencePiece road turns it on unasked.
            Item.Space_Prefix := False;
         end if;

         --  And whether a run of whitespace becomes one marker or as many
         --  markers as there were spaces, which a unigram file states and
         --  the other roads do not ask.
         Containers.Get_Boolean
           (Source, "tokenizer.ggml.remove_extra_whitespaces", Flag, Scratch);
         if E.Is_Ok (Scratch) then
            Item.Merge_Spaces := Flag;
         elsif Scratch.Code /= E.GGUF_Missing_Metadata_Key then
            Status := Scratch;
            return;
         end if;
      end;

      --  What an unseen character costs on the best-path road: the lowest
      --  score any ordinary piece carries, less ten. The ten is what the
      --  architecture's own implementations use; what matters about it is
      --  that it is worse than any piece and by enough that a path through
      --  an unknown is never taken where a path through pieces exists.
      --  Zero where nothing set a lowest, which is a vocabulary of no
      --  ordinary pieces and no road at all.
      Item.Unknown_Cost :=
        (if Item.Unknown_Cost = Float'Last then 0.0
         else Item.Unknown_Cost - 10.0);

      --  Byte fallback is a property of the vocabulary, not a claim in the
      --  metadata: it holds only when every byte value has a token.
      Item.Byte_Fallback := True;
      for Value in Item.Byte_Tokens'Range loop
         declare
            Name : constant String :=
              "<0x" & Hex (Value / 16 + 1) & Hex (Value mod 16 + 1) & ">";
            Token : constant Token_Id := Find (Item, Name);
         begin
            Item.Byte_Tokens (Value) := Token;
            if Token = No_Token then
               Item.Byte_Fallback := False;
            end if;
         end;
      end loop;

      --  The merge table, for a vocabulary that has one.
      --
      --  Each entry is the two pieces with a space between them, and its
      --  position is its rank: earlier entries are applied first. The file
      --  writes them in that order, so the rank is the index and nothing has
      --  to be sorted.
      --
      --  A byte-pair vocabulary without merges cannot tokenize anything but
      --  single characters, so an absent or empty table is refused rather
      --  than accepted into silently wrong output. For SentencePiece the
      --  table is meaningless and is not read at all.
      if Item.Model = Kind_BPE then
         declare
            Merge_Count : Natural := 0;
         begin
            Containers.Get_Array_Length
              (Source, "tokenizer.ggml.merges",
               Model_Runner.GGUF.Value_String, Merge_Count, Scratch);

            if E.Is_Error (Scratch) or else Merge_Count = 0 then
               Status := E.Make (E.Tokenizer_Invalid_Merges);
               return;
            end if;

            if Merge_Count > Bounds.Max_Vocabulary then
               Status := E.Make (E.Tokenizer_Vocabulary_Too_Large);
               E.Add_Integer (Status, "size", Long_Long_Integer (Merge_Count));
               E.Add_Integer
                 (Status, "limit",
                  Long_Long_Integer (Bounds.Max_Vocabulary));
               return;
            end if;

            Item.Merges.Reserve (Merge_Count, 0);

            for Index in 1 .. Merge_Count loop
               declare
                  Buffer : String (1 .. Max_Token_Bytes * 2 + 1);
                  Last   : Natural;
               begin
                  Containers.Get_String_Element
                    (Source, "tokenizer.ggml.merges", Index,
                     Buffer, Last, Scratch, Merges_At);
                  if E.Is_Error (Scratch) or else Last = 0 then
                     Status := E.Make (E.Tokenizer_Invalid_Merges);
                     E.Add_Integer (Status, "index", Long_Long_Integer (Index));
                     return;
                  end if;

                  --  Kept keyed exactly as written, so looking one up is
                  --  joining the two pieces with a space rather than parsing
                  --  anything. A repeated pair keeps its first, lower rank.
                  declare
                     Inserted : Boolean;
                  begin
                     Item.Merges.Insert (Buffer (1 .. Last), Index, Inserted);
                  end;
               end;
            end loop;
         end;
      end if;

      --  The normalization table, for the road that carries one.
      --
      --  A unigram file states the text it was trained on already changed:
      --  a table from an input prefix to what replaces it, compiled into a
      --  double array and carried in the file itself. It is the model's own
      --  table and no two files need agree about it, which is why it is
      --  read rather than worked out here -- and why a file that states one
      --  and is tokenized as though it had not is a file answered in the
      --  wrong pieces.
      --
      --  The layout, as the format writes it: four bytes of length, that
      --  many bytes of trie, and the rest a pool of replacement strings the
      --  trie points into, each ended by a zero byte.
      if E.Is_Ok (Status) and then Item.Model = Kind_Unigram then
         declare
            Bytes : Natural := 0;
            Value : Long_Long_Integer;
            Span  : Natural;
         begin
            Containers.Get_Array_Length
              (Source, "tokenizer.ggml.precompiled_charsmap",
               Model_Runner.GGUF.Value_UInt8, Bytes, Scratch);
            --  Written as signed bytes by some converters, which llama.cpp
            --  takes the same: the bytes are the bytes.
            if E.Is_Error (Scratch) and then Scratch.Code /= E.GGUF_Missing_Metadata_Key then
               Containers.Get_Array_Length
                 (Source, "tokenizer.ggml.precompiled_charsmap",
                  Model_Runner.GGUF.Value_Int8, Bytes, Scratch);
            end if;

            if E.Is_Error (Scratch)
              and then Scratch.Code /= E.GGUF_Missing_Metadata_Key
            then
               Status := E.Make (E.Tokenizer_Invalid_Vocabulary);
               return;
            end if;

            if E.Is_Ok (Scratch) and then Bytes > 0 then
               if Bytes < 8 or else Bytes > Max_Charsmap then
                  Status := E.Make (E.Tokenizer_Invalid_Vocabulary);
                  E.Add_Integer (Status, "size", Long_Long_Integer (Bytes));
                  E.Add_Integer
                    (Status, "limit", Long_Long_Integer (Max_Charsmap));
                  return;
               end if;

               declare
                  Whole : String (1 .. Bytes);
               begin
                  for Index in 1 .. Bytes loop
                     Containers.Get_Integer_Element
                       (Source, "tokenizer.ggml.precompiled_charsmap",
                        Index, Value, Scratch, Charsmap_At);
                     if E.Is_Error (Scratch) then
                        Status := E.Make (E.Tokenizer_Invalid_Vocabulary);
                        return;
                     end if;
                     Whole (Index) :=
                       Character'Val (Natural (Value mod 256));
                  end loop;

                  --  The trie's length, little-endian as the format writes
                  --  every number, and a whole number of four-byte nodes
                  --  that leaves room for a replacement pool after it.
                  Span :=
                    Character'Pos (Whole (1))
                    + Character'Pos (Whole (2)) * 256
                    + Character'Pos (Whole (3)) * 65_536
                    + Character'Pos (Whole (4)) * 16_777_216;

                  if Span mod 4 /= 0 or else Span + 4 >= Bytes then
                     Status := E.Make (E.Tokenizer_Invalid_Vocabulary);
                     E.Add_Integer (Status, "size", Long_Long_Integer (Span));
                     return;
                  end if;

                  Item.Charsmap := new Charsmap_Table;
                  Item.Charsmap.Nodes := new Trie_Nodes (0 .. Span / 4 - 1);
                  for Node in Item.Charsmap.Nodes'Range loop
                     declare
                        At_Byte : constant Natural := 5 + Node * 4;
                        use type Interfaces.Unsigned_32;
                     begin
                        Item.Charsmap.Nodes (Node) :=
                          Interfaces.Unsigned_32
                            (Character'Pos (Whole (At_Byte)))
                          + Interfaces.Shift_Left
                              (Interfaces.Unsigned_32
                                 (Character'Pos (Whole (At_Byte + 1))), 8)
                          + Interfaces.Shift_Left
                              (Interfaces.Unsigned_32
                                 (Character'Pos (Whole (At_Byte + 2))), 16)
                          + Interfaces.Shift_Left
                              (Interfaces.Unsigned_32
                                 (Character'Pos (Whole (At_Byte + 3))), 24);
                     end;
                  end loop;

                  Item.Charsmap.Replacements :=
                    new String'(Whole (Span + 5 .. Bytes));
               end;
            end if;
         end;
      end if;

      Item.Loaded := True;
      E.Clear (Status);
   exception
      when Occurrence : others =>
         Close (Item);
         Status := E.Make (E.Internal_Invariant_Violated);
         E.Add_Frame (Status, "tokenizer.load");
         E.Add_Frame
           (Status, Ada.Exceptions.Exception_Name (Occurrence));
   end Load;

   ------------
   -- Encode --
   ------------

   --  Byte-pair encoding.
   --
   --  Three steps, in this order, and the order is the whole of it. The text
   --  is cut into pieces at boundaries the vocabulary's own rule defines, so
   --  that no merge can ever join a word to the one after it. Each piece is
   --  rewritten so that every byte becomes a printable character, which is
   --  what lets a merge table written as text describe arbitrary bytes. Then
   --  the pieces are merged, lowest rank first, until no adjacent pair
   --  appears in the table -- unless the vocabulary is one that takes a
   --  piece whole when it holds it, in which case that comes first.
   --
   --  The first step is the one the vocabularies disagree about. They name a
   --  pre-tokenizer -- gpt-2, llama3, qwen2, tekken and the rest -- and
   --  Tokenizer.Cutting carries the twenty-six rules this build accepts,
   --  each as the passes the other runtime's expressions make over the
   --  text, refusing any other name at load. What a letter is, and what a
   --  digit, is asked of Ada.Wide_Wide_Characters, which knows the Unicode
   --  categories, so a CJK ideograph is a letter and a CJK comma is not, in
   --  any script and not only in ASCII.
   --
   --  Whether a rule is the boundary a given model was trained on is a
   --  question about that model. The tests here settle that the engine cuts
   --  as the expressions say -- an independent reader in the suite
   --  interprets the expressions themselves and is held to agree -- and
   --  what they cannot settle is the transcription of a model's tokenizer
   --  into those expressions, which needs a second runtime and a real
   --  vocabulary; see docs/reference-runtime.md.

   --  Unicode punctuation, category P, which the standard library does not
   --  answer for and Tokenizer.Cutting carries the table of. Both roads
   --  need it, and both need punctuation and not "everything that is
   --  neither letter nor digit".
   function Is_Punctuation (Code_Point : Natural) return Boolean
     renames Cutting.Is_Punctuation;

   package BPE is

      --  Each byte as the printable character that stands for it, as the
      --  original byte-level vocabularies define. Bytes that are already
      --  printable ASCII stand for themselves; the rest are moved into a
      --  range where no byte value collides with a real character.
      type Byte_Character_Table is array (0 .. 255) of Natural;

      Byte_Character : constant Byte_Character_Table :=
        [256, 257, 258, 259, 260, 261, 262, 263,
         264, 265, 266, 267, 268, 269, 270, 271,
         272, 273, 274, 275, 276, 277, 278, 279,
         280, 281, 282, 283, 284, 285, 286, 287,
         288,  33,  34,  35,  36,  37,  38,  39,
          40,  41,  42,  43,  44,  45,  46,  47,
          48,  49,  50,  51,  52,  53,  54,  55,
          56,  57,  58,  59,  60,  61,  62,  63,
          64,  65,  66,  67,  68,  69,  70,  71,
          72,  73,  74,  75,  76,  77,  78,  79,
          80,  81,  82,  83,  84,  85,  86,  87,
          88,  89,  90,  91,  92,  93,  94,  95,
          96,  97,  98,  99, 100, 101, 102, 103,
         104, 105, 106, 107, 108, 109, 110, 111,
         112, 113, 114, 115, 116, 117, 118, 119,
         120, 121, 122, 123, 124, 125, 126, 289,
         290, 291, 292, 293, 294, 295, 296, 297,
         298, 299, 300, 301, 302, 303, 304, 305,
         306, 307, 308, 309, 310, 311, 312, 313,
         314, 315, 316, 317, 318, 319, 320, 321,
         322, 161, 162, 163, 164, 165, 166, 167,
         168, 169, 170, 171, 172, 323, 174, 175,
         176, 177, 178, 179, 180, 181, 182, 183,
         184, 185, 186, 187, 188, 189, 190, 191,
         192, 193, 194, 195, 196, 197, 198, 199,
         200, 201, 202, 203, 204, 205, 206, 207,
         208, 209, 210, 211, 212, 213, 214, 215,
         216, 217, 218, 219, 220, 221, 222, 223,
         224, 225, 226, 227, 228, 229, 230, 231,
         232, 233, 234, 235, 236, 237, 238, 239,
         240, 241, 242, 243, 244, 245, 246, 247,
         248, 249, 250, 251, 252, 253, 254, 255];

   end BPE;

   package body BPE is

   end BPE;

   --  The WordPiece road, which is Bert's.
   --
   --  Three steps, and the first is the one that surprises: the text is
   --  changed before anything is looked up. It is lower-cased, its accents
   --  are taken off, and its punctuation and its ideographs are cut away
   --  from the words around them -- so "Cafe", "cafe" and "cafe" with an
   --  acute are one word by the time the vocabulary sees them, and a model
   --  trained that way is a model that never saw the other two.
   --
   --  Then each word is spelled from the vocabulary, longest piece first,
   --  with every piece after the first written with two leading hashes: a
   --  vocabulary carries "play" and "##ing" and spells "playing" from the
   --  pair. A word no run of pieces spells is one unknown token, not a word
   --  partly spelled -- the pieces already matched are given back.
   --
   --  There is no merge table and no rank. Where byte-pair encoding builds a
   --  word up from characters by the order the pairs were learned, this cuts
   --  a word down from the front by what the vocabulary happens to carry,
   --  and the two arrive at different pieces for the same word.
   package Word_Piece is

      --  The mark a piece that *starts* a word is written with, which is
      --  the same U+2581 SentencePiece writes a space as.
      --
      --  This is the opposite of the convention the architecture's own
      --  papers describe, where a word starts bare and a continuation
      --  carries two leading hashes. A GGUF vocabulary is written the other
      --  way round: of the thirty thousand pieces in a published
      --  all-MiniLM, not one begins with the hashes and twenty-four
      --  thousand begin with this. The conversion rewrites them, and what
      --  this road reads is the file rather than the paper.
      --
      --  Written the paper's way first, and every word came back as a
      --  continuation piece: "a" found the bare "a" that continues a word
      --  rather than the marked one that starts it, so a real model
      --  embedded text nobody wrote. The fixture had invented the hashes
      --  and agreed with itself, which is what a fixture written from a
      --  description does when the description is of something else.
      Starts_Word : constant String := Space_Marker;

      --  Whether a code point ends the word before it and stands alone.
      --
      --  Punctuation does, and so does every ideograph: a run of Chinese is
      --  not spaced, and a vocabulary trained on it carries one piece a
      --  character rather than one a phrase. The rule reaches every script
      --  the standard library knows a category for rather than a range of
      --  code points written out here.
      function Stands_Alone (Code_Point : Natural) return Boolean;

      --  Whether a code point is thrown away rather than read: a control --
      --  any of Cc, Cf, Co and Cs, so a zero-width space or a soft hyphen
      --  goes rather than turning its word unknown -- a combining mark left
      --  after the accents come off, where they come off, or the
      --  replacement character a decoder leaves where it could not read.
      function Discarded
        (Code_Point : Natural; Strip_Accents : Boolean) return Boolean;

      --  Whether a code point separates words without being one.
      function Breaks (Code_Point : Natural) return Boolean;

   end Word_Piece;

   package body Word_Piece is

      --  An ideograph is a letter that is not written with an alphabet, and
      --  what tells one is that it has no case: neither its lower nor its
      --  upper form differs from itself, and it is outside the scripts that
      --  space their words. Rather than test that indirectly, the blocks the
      --  architecture's own preprocessing names are used, which is what a
      --  vocabulary trained by that preprocessing was cut with.
      function Ideograph (Code_Point : Natural) return Boolean
      is (Code_Point in 16#4E00# .. 16#9FFF#
          or else Code_Point in 16#3400# .. 16#4DBF#
          or else Code_Point in 16#20000# .. 16#2A6DF#
          or else Code_Point in 16#2A700# .. 16#2B73F#
          or else Code_Point in 16#2B740# .. 16#2B81F#
          --  From U+2B920, not U+2B820: the bound the reference tokenizer's
          --  own code states, and the other runtime with it.
          or else Code_Point in 16#2B920# .. 16#2CEAF#
          or else Code_Point in 16#F900# .. 16#FAFF#
          or else Code_Point in 16#2F800# .. 16#2FA1F#);

      --  Punctuation as this preprocessing counts it, which is wider than
      --  the category of that name in ASCII and exactly it outside: every
      --  ASCII character that is neither letter nor digit counts, so "$"
      --  and "+" and "`" cut a word even though Unicode files them under
      --  symbol -- and no character above ASCII does unless the category
      --  says so. Reading "graphic and not alphanumeric" for those instead
      --  cut a word at every currency, degree and trademark sign, which the
      --  published bge vocabulary settles: it spells "±5" as one word.
      function Punctuation (Code_Point : Natural) return Boolean
      is (Code_Point in 33 .. 47
          or else Code_Point in 58 .. 64
          or else Code_Point in 91 .. 96
          or else Code_Point in 123 .. 126
          or else (Code_Point > 127 and then Is_Punctuation (Code_Point)));

      function Stands_Alone (Code_Point : Natural) return Boolean
      is (Ideograph (Code_Point) or else Punctuation (Code_Point));

      function Discarded
        (Code_Point : Natural; Strip_Accents : Boolean) return Boolean
      is (Code_Point = 0
          or else Code_Point = 16#FFFD#
          or else (Strip_Accents and then Cutting.Is_Mark (Code_Point))
          or else Cutting.Is_Control (Code_Point));

      function Breaks (Code_Point : Natural) return Boolean
      is (Cutting.Is_Space (Code_Point));

   end Word_Piece;

   --  The longest piece starting at From that the vocabulary calls a control
   --  token or one of its author's own, with how many characters it spans.
   --
   --  A marker such as <|im_start|> or </s> is one token, not the dozen its
   --  spelling would merge into. A chat template writes them into the text it
   --  renders -- bos_token and eos_token are substituted as their spelling
   --  before anything is tokenized -- so a model reading that text has to see
   --  the token the template meant rather than its letters, and a model that
   --  sees the letters answers in letters, ending its turn by spelling the
   --  marker out instead of stopping.
   --
   --  Only positions whose byte some piece begins with are tried, so
   --  ordinary text costs one array read a position, and the longest match
   --  wins, so a marker that is a prefix of another cannot take its place.
   --  The control or hand-written piece spelled so, or No_Token.
   function Find_Marker (Item : Vocabulary; Text : String) return Token_Id is
      Position : constant Token_Maps.Cursor := Item.Markers.Find (Text);
   begin
      return (if Token_Maps.Has_Element (Position)
              then Token_Maps.Element (Position) else No_Token);
   end Find_Marker;

   procedure Marker_At
     (Item   : Vocabulary;
      Text   : String;
      From   : Positive;
      Token  : out Token_Id;
      Length : out Natural) is
   begin
      Token := No_Token;
      Length := 0;

      if Item.Longest_Marker = 0
        or else not Item.Marker_Starts (Text (From))
      then
         return;
      end if;

      --  As far as the longest marker this vocabulary holds and no further.
      --  The bound used to be Max_Token_Bytes, which is thirty times longer
      --  than any real marker, and the cost of that fell on whoever wrote
      --  the text rather than on whoever wrote the file.
      for Reach in reverse 1 .. Natural'Min
        (Item.Longest_Marker, Text'Last - From + 1)
      loop
         declare
            Candidate : constant Token_Id :=
              Find_Marker (Item, Text (From .. From + Reach - 1));
         begin
            if Candidate /= No_Token
              and then Class_Of (Item, Candidate) in
                         Class_Control | Class_User_Defined | Class_Unknown
            then
               Token := Candidate;
               Length := Reach;
               return;
            end if;
         end;
      end loop;
   end Marker_At;

   --  The noncharacter Defused puts inside a control marker, and Encode
   --  takes out of what it encodes as text.
   Guard_Mark : constant String :=
     Character'Val (16#EF#) & Character'Val (16#B7#) & Character'Val (16#90#);

   function Without_Guard (Text : String) return String is
      Result : String (1 .. Text'Length);
      Last   : Natural := 0;
      Index  : Natural := Text'First;
   begin
      if Ada.Strings.Fixed.Index (Text, Guard_Mark) = 0 then
         return Text;
      end if;
      while Index <= Text'Last loop
         if Index + 2 <= Text'Last and then Text (Index .. Index + 2) = Guard_Mark then
            Index := Index + 3;
         else
            Last := Last + 1;
            Result (Last) := Text (Index);
            Index := Index + 1;
         end if;
      end loop;
      return Result (1 .. Last);
   end Without_Guard;

   function Defused
     (Item : Vocabulary; Text : String; Also : Token_Array := [1 .. 0 => No_Token])
      return String
   is
      Result : Ada.Strings.Unbounded.Unbounded_String;
      Index  : Natural := Text'First;
      Token  : Token_Id;
      Span   : Natural;
   begin
      if Item.Longest_Marker = 0 then
         return Text;
      end if;
      while Index <= Text'Last loop
         Marker_At (Item, Text, Index, Token, Span);
         if Token /= No_Token
           and then (Class_Of (Item, Token) = Class_Control
                     or else (for some Named of Also => Named = Token))
         then
            declare
               --  Its first character whole, so the mark falls between
               --  characters.
               First : Natural := 1;
            begin
               while Index + First <= Index + Span - 1
                 and then Character'Pos (Text (Index + First)) in 16#80# .. 16#BF#
               loop
                  First := First + 1;
               end loop;
               Ada.Strings.Unbounded.Append (Result, Text (Index .. Index + First - 1) & Guard_Mark
                                                     & Text (Index + First .. Index + Span - 1));
               Index := Index + Span;
            end;
         else
            Ada.Strings.Unbounded.Append (Result, Text (Index));
            Index := Index + 1;
         end if;
      end loop;
      return Ada.Strings.Unbounded.To_String (Result);
   end Defused;

   --  What the unigram road tokenizes: the caller's text with the file's own
   --  normalization table applied to it and its spaces written as the marker.
   --
   --  Three things happen here and each of them is the file's decision
   --  rather than this program's. A prefix the table names is replaced by
   --  what the table says; a piece the file's author wrote in by hand is
   --  passed through untouched, so a marker survives a table that would
   --  otherwise rewrite it; and a byte sequence that is no character at all
   --  becomes the replacement character, one byte at a time, rather than
   --  failing the encode.
   --
   --  Then the spaces. A run of them becomes one marker where the file says
   --  to merge them and one marker each where it does not, and a marker goes
   --  in front of the first run of non-spaces either way -- which is the
   --  dummy prefix, and is written for every stretch between two markers
   --  rather than only for the first, because that is where the other
   --  runtime puts it.
   procedure Normalize_For_Unigram
     (Item  : Vocabulary;
      Text  : String;
      Store : out Text_Pool)
   is
      --  How far the table's replacement pool may be walked for one entry.
      --  A replacement is a short string; the bound is what keeps a file
      --  whose pool is missing its final zero from being walked off the end.
      Max_Replacement : constant := 256;

      --  Where the trie says the prefix starting at From is replaced, and
      --  by how much of the input. Zero length means the table says nothing.
      procedure Table_Match
        (From : Positive; At_Pool : out Natural; Span : out Natural)
      is
         use type Interfaces.Unsigned_32;

         function Node (Index : Interfaces.Unsigned_32)
            return Interfaces.Unsigned_32
         is (if Item.Charsmap = null
               or else Item.Charsmap.Nodes = null
               or else Natural (Index) > Item.Charsmap.Nodes'Last
             then 0
             else Item.Charsmap.Nodes (Natural (Index)));

         --  The three fields packed into one word: where this node's
         --  children begin, which byte reached it, and whether it ends a
         --  prefix the table names.
         function Base (Index : Interfaces.Unsigned_32)
            return Interfaces.Unsigned_32
         is (Interfaces.Shift_Left
               (Interfaces.Shift_Right (Node (Index), 10),
                Natural (Interfaces.Shift_Right
                           (Node (Index) and 2 ** 9, 6))));

         function Check (Index : Interfaces.Unsigned_32)
            return Interfaces.Unsigned_32
         is (Node (Index) and (2 ** 31 or 16#FF#));

         function Leaf (Index : Interfaces.Unsigned_32) return Boolean
         is ((Interfaces.Shift_Right (Node (Index), 8) and 1) = 1);

         function Value (Index : Interfaces.Unsigned_32)
            return Interfaces.Unsigned_32
         is (Node (Index) and (2 ** 31 - 1));

         Walk : Interfaces.Unsigned_32;
      begin
         At_Pool := 0;
         Span := 0;

         if Item.Charsmap = null
           or else Item.Charsmap.Nodes = null
           or else Item.Charsmap.Nodes'Length = 0
         then
            return;
         end if;

         Walk := Base (0);
         for Index in From .. Text'Last loop
            declare
               Byte : constant Interfaces.Unsigned_32 :=
                 Interfaces.Unsigned_32 (Character'Pos (Text (Index)));
               Ends : Boolean;
            begin
               exit when Byte = 0;
               Walk := Walk xor Byte;
               exit when Check (Walk) /= Byte;
               Ends := Leaf (Walk);
               Walk := Walk xor Base (Walk);
               if Ends then
                  Span := Index - From + 1;
                  At_Pool := Natural (Value (Walk));
               end if;
            end;
         end loop;
      end Table_Match;

      --  The longest piece the file's author wrote in by hand that starts
      --  here, which the table is not allowed to rewrite.
      function Hand_Written (From : Positive) return Natural is
         Reach : constant Natural :=
           Natural'Min (Item.Longest_Marker, Text'Last - From + 1);
      begin
         if Item.Longest_Marker = 0
           or else not Item.Marker_Starts (Text (From))
         then
            return 0;
         end if;

         for Span in reverse 1 .. Reach loop
            declare
               Piece : constant Token_Id :=
                 Find_Marker (Item, Text (From .. From + Span - 1));
            begin
               if Piece /= No_Token
                 and then Class_Of (Item, Piece) = Class_User_Defined
               then
                  return Span;
               end if;
            end;
         end loop;

         return 0;
      end Hand_Written;

      Needed : Natural := 0;
      Filled : Natural := 0;

      --  Both passes are this walk: the first counts what it would write
      --  and the second writes it. One walk written twice would be one walk
      --  that can disagree with itself about the size of its own answer.
      procedure Walk_Text (Counting : Boolean) is
         Prepended : Boolean := False;
         In_Word   : Boolean := False;

         procedure Put (Piece : String) is
         begin
            if Counting then
               Needed := Needed + Piece'Length;
            else
               Store (Filled + 1 .. Filled + Piece'Length) := Piece;
               Filled := Filled + Piece'Length;
            end if;
         end Put;

         procedure Put_Byte (Item_Byte : Character) is
         begin
            if Item_Byte /= ' ' then
               if not In_Word then
                  In_Word := True;
                  if (Item.Space_Prefix and then not Prepended)
                    or else Item.Merge_Spaces
                  then
                     Put (Space_Marker);
                     Prepended := True;
                  end if;
               end if;
               Put ([1 => Item_Byte]);
            else
               In_Word := False;
               if not Item.Merge_Spaces then
                  Put (Space_Marker);
               end if;
            end if;
         end Put_Byte;

         At_Byte : Positive := Text'First;
      begin
         while At_Byte <= Text'Last loop
            declare
               Kept    : constant Natural := Hand_Written (At_Byte);
               At_Pool : Natural;
               Span    : Natural;
               Eaten   : Natural;
            begin
               if Kept > 0 then
                  --  Passed through as written, and past the space rules
                  --  as well: a hand-written piece is the text the author
                  --  meant and not a run of words and spaces.
                  if Counting then
                     Needed := Needed + Kept;
                  else
                     Store (Filled + 1 .. Filled + Kept) :=
                       Text (At_Byte .. At_Byte + Kept - 1);
                     Filled := Filled + Kept;
                  end if;
                  In_Word := True;
                  Eaten := Kept;
               else
                  Table_Match (At_Byte, At_Pool, Span);

                  if Span > 0 then
                     declare
                        Pool : String renames Item.Charsmap.Replacements.all;
                        Stop : constant Natural := Pool'First + At_Pool;
                        Room : constant Natural :=
                          Natural'Min (Max_Replacement, Pool'Last - Stop + 1);
                        Seen : Natural := 0;
                     begin
                        while Seen < Room
                          and then Pool (Stop + Seen) /= Character'Val (0)
                        loop
                           Seen := Seen + 1;
                        end loop;

                        for Offset in 0 .. Seen - 1 loop
                           Put_Byte (Pool (Stop + Offset));
                        end loop;
                        Eaten := Span;
                     end;
                  else
                     declare
                        Value, Width : Natural;
                     begin
                        Model_Runner.UTF8.Decode_First
                          (Text (At_Byte .. Text'Last), Value, Width);
                        if Width = 0 then
                           Put_Byte (Character'Val (16#EF#));
                           Put_Byte (Character'Val (16#BF#));
                           Put_Byte (Character'Val (16#BD#));
                           Eaten := 1;
                        else
                           for Offset in 0 .. Width - 1 loop
                              Put_Byte (Text (At_Byte + Offset));
                           end loop;
                           Eaten := Width;
                        end if;
                     end;
                  end if;
               end if;

               At_Byte := At_Byte + Natural'Max (Eaten, 1);
            end;
         end loop;
      end Walk_Text;
   begin
      Store := null;
      Walk_Text (Counting => True);

      if Needed = 0 then
         return;
      end if;

      Store := new String (1 .. Needed);
      Walk_Text (Counting => False);
   end Normalize_For_Unigram;

   --  Encode text that holds no marker, on whichever road the vocabulary
   --  names. Lead says whether this text begins the caller's text, which is
   --  the only place SentencePiece puts its dummy word marker.
   procedure Encode_Plain
     (Item   : Vocabulary;
      Text   : String;
      Lead   : Boolean;
      Target : out Token_Array;
      Last   : out Natural;
      Status : out E.Error_Info)
   is
      --  A symbol is a slice of the working text. Symbols form a doubly
      --  linked list so that a merge is a constant-time splice.
      type Symbol is record
         First    : Natural := 0;
         Length   : Natural := 0;
         Previous : Integer := -1;
         Next     : Integer := -1;
         Alive    : Boolean := True;
      end record;

      type Symbol_Array is array (Positive range <>) of Symbol;
      type Symbol_Access is access Symbol_Array;
      procedure Free is
        new Ada.Unchecked_Deallocation (Symbol_Array, Symbol_Access);

      --  SentencePiece works on text in which every space is the marker and,
      --  where the file asks for it, a dummy marker precedes the first
      --  character. Substituting up front keeps every symbol a slice of one
      --  string, which is what makes a merge a constant-time splice of two
      --  adjacent slices.
      --  The working text is built on the heap and in the statement part.
      --  It is up to three times the length of the input, and a prompt of a
      --  few megabytes -- well inside the documented limit -- would exhaust
      --  the stack here in the declarative part, where this body's own
      --  handler could not contain the failure.
      procedure Build_Working (Store : out Text_Pool) is
         Needed : Natural := 0;
      begin
         if Item.Model /= Kind_SentencePiece then
            Store := new String'(Text);
            return;
         end if;

         --  Measure first so the buffer is exact rather than a worst case.
         Needed :=
           (if Lead and then Item.Space_Prefix then Space_Marker'Length
            else 0);
         for Character_Value of Text loop
            Needed := Needed
              + (if Character_Value = ' ' then Space_Marker'Length else 1);
         end loop;

         Store := new String (1 .. Needed);

         declare
            Length : Natural := 0;

            procedure Put (Piece : String) is
            begin
               Store (Length + 1 .. Length + Piece'Length) := Piece;
               Length := Length + Piece'Length;
            end Put;
         begin
            if Lead and then Item.Space_Prefix then
               Put (Space_Marker);
            end if;

            for Character_Value of Text loop
               if Character_Value = ' ' then
                  Put (Space_Marker);
               else
                  Put ([1 => Character_Value]);
               end if;
            end loop;
         end;
      end Build_Working;

      Working : Text_Pool := null;

      Symbols : Symbol_Access := null;
      Count   : Natural := 0;

      --  Release everything this call allocated. Every exit path goes through
      --  it, including the handler, which previously leaked the symbol array.
      procedure Release is
      begin
         Free (Symbols);
         Deallocate (Working);
      end Release;

      --  Append a token, reporting a full target buffer.
      procedure Emit (Token : Token_Id; Ok : out Boolean) is
      begin
         if Last >= Target'Length then
            Ok := False;
         else
            Last := Last + 1;
            Target (Target'First + Last - 1) := Token;
            Ok := True;
         end if;
      end Emit;

      --  Emit one symbol, falling back to byte tokens when its text is not in
      --  the vocabulary.
      procedure Emit_Symbol (Index : Positive; Ok : out Boolean) is
         Piece : constant String :=
           Working (Symbols (Index).First
                    .. Symbols (Index).First + Symbols (Index).Length - 1);
         Token : constant Token_Id := Find (Item, Piece);
      begin
         Ok := True;

         if Token /= No_Token then
            Emit (Token, Ok);
            return;
         end if;

         --  Its bytes, where the vocabulary has a token for every one of
         --  them; else one unknown for the symbol, as SentencePiece writes
         --  one for a piece it cannot spell -- not one a byte, three for a
         --  CJK character.
         if (for all Letter of Piece => Item.Byte_Tokens (Character'Pos (Letter)) /= No_Token) then
            for Letter of Piece loop
               Emit (Item.Byte_Tokens (Character'Pos (Letter)), Ok);
               exit when not Ok;
            end loop;
         elsif Item.Unknown /= No_Token then
            Emit (Item.Unknown, Ok);
         end if;
      end Emit_Symbol;

      Ok : Boolean;
   begin
      Last := 0;
      E.Clear (Status);

      if not Item.Loaded then
         Status := E.Make (E.Tokenizer_Invalid_Vocabulary);
         return;
      end if;

      if not Model_Runner.UTF8.Is_Valid (Text) then
         Status := E.Make (E.Tokenizer_Invalid_UTF8);
         return;
      end if;

      --  RWKV's road: the longest piece the text's next bytes begin with,
      --  then the next, to the end -- the answer llama.cpp's walk of a trie
      --  of the pieces gives. A byte no piece begins with is the unknown
      --  token, where there is one, and is passed over.
      if Item.Model = Kind_RWKV then
         declare
            At_Pos : Natural := Text'First;
            Done   : Boolean := True;
         begin
            while At_Pos <= Text'Last loop
               declare
                  Reach : constant Natural :=
                    Natural'Min (Item.Longest_Piece, Text'Last - At_Pos + 1);
                  Found : Token_Id := No_Token;
                  Taken : Natural := 1;
               begin
                  for Length in reverse 1 .. Reach loop
                     Found := Find (Item, Text (At_Pos .. At_Pos + Length - 1));
                     if Found /= No_Token then
                        Taken := Length;
                        exit;
                     end if;
                  end loop;

                  if Found = No_Token then
                     Found := Item.Unknown;
                  end if;
                  if Found /= No_Token then
                     Emit (Found, Done);
                     exit when not Done;
                  end if;
                  At_Pos := At_Pos + Taken;
               end;
            end loop;
            if not Done then
               Status := E.Make (E.Tokenizer_Buffer_Too_Small);
            end if;
            return;
         end;
      end if;

      --  A WordPiece vocabulary takes a third road: the text is changed,
      --  then cut into words, then each word spelled from the front.
      if Item.Model = Kind_WordPiece then
         declare
            Produced : Natural := 0;
            Refused  : Boolean := False;

            --  The folded text, and where each word in it begins and ends.
            --  Folding can only shorten a code point's encoding or leave it
            --  as it was -- a letter with its accent off is never wider than
            --  the letter with it -- so the input's own length is room
            --  enough, and the count of words cannot exceed the count of
            --  code points.
            --  On the heap and sized by the text, as the other roads' are:
            --  on the stack, a text of a few megabytes was past what the
            --  stack holds, and the word table's fixed bound refused a text
            --  of sixty-five thousand words that nothing else limits.
            type Place_Array is array (Positive range <>) of Natural;
            type Place_Access is access Place_Array;
            type Room_Access is access String;
            procedure Free_Places is
              new Ada.Unchecked_Deallocation (Place_Array, Place_Access);
            procedure Free_Room is
              new Ada.Unchecked_Deallocation (String, Room_Access);

            Room  : Room_Access := new String (1 .. Text'Length * 4);
            Held  : Natural := 0;

            Starts : Place_Access := new Place_Array (1 .. Text'Length + 1);
            Ends   : Place_Access := new Place_Array (1 .. Text'Length + 1);
            Words  : Natural := 0;

            --  Whether the word being built has anything in it yet, which is
            --  what says a break has a word to close.
            Open   : Boolean := False;

            --  Add one token, or say why not. As on the byte-pair road: a
            --  buffer with no room is a refusal and not a short answer.
            procedure Put (Token : Token_Id) is
            begin
               if Refused then
                  return;
               end if;

               if Produced >= Target'Length then
                  Status := E.Make (E.Tokenizer_Buffer_Too_Small);
                  E.Add_Integer
                    (Status, "size", Long_Long_Integer (Target'Length));
                  Refused := True;
                  return;
               end if;

               Produced := Produced + 1;
               Target (Target'First + Produced - 1) := Token;
            end Put;

            --  Close the word being built, if one is open.
            procedure Close_Word is
            begin
               if Open then
                  Ends (Words) := Held;
                  Open := False;
               end if;
            end Close_Word;

            --  Put one folded code point into the word being built,
            --  starting a word where none is open.
            procedure Extend (Code_Point : Natural) is
               One : constant String := Model_Runner.UTF8.Encode (Code_Point);
            begin
               if not Open then
                  Words := Words + 1;
                  Starts (Words) := Held + 1;
                  Open := True;
               end if;

               Room (Held + 1 .. Held + One'Length) := One;
               Held := Held + One'Length;
            end Extend;

            --  Spell one word from the vocabulary, longest piece first.
            --
            --  Every piece after the first is looked up with the two hashes
            --  in front of it. A word that runs out of pieces part way is
            --  one unknown token and not the pieces it managed: half a word
            --  spelled is a different word.
            procedure Spell (Word : String) is
               Held_Pieces : array (1 .. Max_Pieces) of Token_Id;
               Count : Natural := 0;
               From  : Positive := Word'First;
            begin
               while From <= Word'Last loop
                  declare
                     --  No longer than the longest piece the vocabulary
                     --  holds, at a character: a word of a hundred thousand
                     --  letters was tried at every length from the whole
                     --  down, for every piece of it.
                     Stop  : Natural :=
                       Natural'Min (Word'Last, From + Natural'Max (Item.Longest_Piece, 1) - 1);
                     Found : Token_Id := No_Token;
                  begin
                     while Stop >= From and then Stop < Word'Last
                       and then Character'Pos (Word (Stop + 1)) in 128 .. 191
                     loop
                        Stop := Stop - 1;
                     end loop;
                     --  Longest first, shrinking by a code point at a time
                     --  so that a piece never ends inside a character.
                     while Stop >= From loop
                        declare
                           Piece : constant String :=
                             (if From = Word'First
                              then Word_Piece.Starts_Word
                                   & Word (From .. Stop)
                              else Word (From .. Stop));
                        begin
                           Found := Find (Item, Piece);
                           exit when Found /= No_Token;
                        end;

                        --  Back up to the previous character boundary.
                        Stop := Stop - 1;
                        while Stop >= From
                          and then Stop < Word'Last
                          and then Character'Pos (Word (Stop + 1)) in 128 .. 191
                        loop
                           Stop := Stop - 1;
                        end loop;
                     end loop;

                     if Found = No_Token or else Count >= Max_Pieces then
                        Count := 0;
                        exit;
                     end if;

                     Count := Count + 1;
                     Held_Pieces (Count) := Found;
                     From := Stop + 1;
                  end;
               end loop;

               if Count = 0 then
                  --  Nothing the vocabulary can spell. A WordPiece file
                  --  always carries an unknown token; one that does not is
                  --  refused rather than quietly dropping the word, which is
                  --  the defect the byte-pair road already had once.
                  if Item.Unknown /= No_Token then
                     Put (Item.Unknown);
                  elsif not Refused then
                     Status := E.Make (E.Tokenizer_Missing_Byte_Fallback);
                     E.Add_Text (Status, "value", Word, E.Param_Identifier);
                     Refused := True;
                  end if;
                  return;
               end if;

               for Index in 1 .. Count loop
                  Put (Held_Pieces (Index));
                  exit when Refused;
               end loop;
            end Spell;

            Index : Natural := Text'First;
         begin
            --  Fold and cut in one pass over the text.
            while Index <= Text'Last loop
               declare
                  Code, Width : Natural;
               begin
                  Model_Runner.UTF8.Decode_First
                    (Text (Index .. Text'Last), Code, Width);
                  exit when Width = 0;
                  Index := Index + Width;

                  --  As the other runtime reads a code point: its first
                  --  decomposed one, where the accents come off; then
                  --  whether it breaks a word, goes, or stands alone, by
                  --  that code point's own class; and lower-cased last.
                  declare
                     Taken : constant Natural :=
                       (if Item.Strip_Accents
                        then Folding.First_Of_Decomposition (Code)
                        else Code);
                     Cased : constant Natural :=
                       (if Item.Lowercase then Folding.Lower (Taken)
                        else Taken);
                  begin
                     if Word_Piece.Breaks (Taken) then
                        Close_Word;
                     elsif Word_Piece.Discarded (Taken, Item.Strip_Accents)
                     then
                        null;
                     elsif Word_Piece.Stands_Alone (Taken) then
                        Close_Word;
                        Extend (Cased);
                        Close_Word;
                     else
                        Extend (Cased);
                     end if;
                  end;
               end;

               exit when Refused;
            end loop;

            Close_Word;

            for Which in 1 .. Words loop
               exit when Refused;
               if Ends (Which) >= Starts (Which) then
                  Spell (Room (Starts (Which) .. Ends (Which)));
               end if;
            end loop;

            Free_Room (Room);
            Free_Places (Starts);
            Free_Places (Ends);

            Last := Produced;

            if Refused then
               Last := 0;
            end if;
            return;
         exception
            --  Given back on the way out too, as long as the text as they
            --  are; the failure is the body's handler's to report.
            when others =>
               Free_Room (Room);
               Free_Places (Starts);
               Free_Places (Ends);
               raise;
         end;
      end if;

      --  Byte-pair vocabularies take a different road entirely: the text is
      --  cut first, and each piece merged on its own.
      if Item.Model = Kind_BPE then
         declare
            Produced : Natural := 0;
            From     : Positive := Text'First;
            Refused  : Boolean := False;

            --  Add one token, or say why not.
            --
            --  This road used to write straight into Target under a test for
            --  room and do nothing when there was none, so a caller whose
            --  buffer was too small got a short answer and a success -- the
            --  other road reports MR-TOK-0013 for exactly that, and an
            --  independent reader written from the description is what
            --  showed the two apart.
            procedure Put (Token : Token_Id) is
            begin
               if Refused then
                  return;
               end if;

               if Produced >= Target'Length then
                  Status := E.Make (E.Tokenizer_Buffer_Too_Small);
                  E.Add_Integer
                    (Status, "size", Long_Long_Integer (Target'Length));
                  Refused := True;
                  return;
               end if;

               Produced := Produced + 1;
               Target (Target'First + Produced - 1) := Token;
            end Put;

            procedure Emit (Piece : String) is
               type Text_Room is access String;
               type Index_Room is array (Positive range <>) of Natural;
               type Index_Access is access Index_Room;
               procedure Free is new Ada.Unchecked_Deallocation (String, Text_Room);
               procedure Free is new Ada.Unchecked_Deallocation (Index_Room, Index_Access);

               --  A candidate merge: the pair's rank, its left symbol, the
               --  one right of it, and how long the two were together when
               --  it was found -- a pair either has grown since is stale.
               type Pair is record
                  Rank, Left, Right, Size : Natural := 0;
               end record;
               type Pair_Room is array (Positive range <>) of Pair;
               type Pair_Access is access Pair_Room;
               procedure Free is new Ada.Unchecked_Deallocation (Pair_Room, Pair_Access);

               --  Every byte as its printable stand-in, which is the form
               --  the vocabulary and the merge table are written in; on the
               --  heap, as everything here is sized by the piece, and a
               --  piece -- a run of digits, of blanks -- may be megabytes.
               Mapped : Text_Room := new String (1 .. Piece'Length * 3);
               Filled : Natural := 0;

               --  One symbol per stand-in character, linked to its
               --  neighbours; a merged one is linked past.
               Count  : Natural := 0;
               Starts : Index_Access := new Index_Room (1 .. Piece'Length + 1);
               Ends   : Index_Access := new Index_Room (1 .. Piece'Length + 1);
               Prev   : Index_Access := new Index_Room (1 .. Piece'Length + 1);
               Next   : Index_Access := new Index_Room (1 .. Piece'Length + 1);

               --  The candidates, a heap ordered by rank and then by where
               --  the pair stands, leftmost first -- llama.cpp's order, and
               --  the order a pass that took the first lowest pair kept.
               Heap   : Pair_Access := new Pair_Room (1 .. 3 * Piece'Length + 3);
               Held   : Natural := 0;

               function Before (A, B : Pair) return Boolean is
                 (A.Rank < B.Rank or else (A.Rank = B.Rank and then A.Left < B.Left));

               procedure Push (Item_Pair : Pair) is
                  At_Pos : Natural;
               begin
                  Held := Held + 1;
                  Heap (Held) := Item_Pair;
                  At_Pos := Held;
                  while At_Pos > 1 and then Before (Heap (At_Pos), Heap (At_Pos / 2)) loop
                     declare
                        Swap : constant Pair := Heap (At_Pos / 2);
                     begin
                        Heap (At_Pos / 2) := Heap (At_Pos);
                        Heap (At_Pos) := Swap;
                     end;
                     At_Pos := At_Pos / 2;
                  end loop;
               end Push;

               procedure Pop (Item_Pair : out Pair) is
                  At_Pos : Natural := 1;
               begin
                  Item_Pair := Heap (1);
                  Heap (1) := Heap (Held);
                  Held := Held - 1;
                  loop
                     declare
                        Least : Natural := At_Pos;
                     begin
                        if 2 * At_Pos <= Held and then Before (Heap (2 * At_Pos), Heap (Least)) then
                           Least := 2 * At_Pos;
                        end if;
                        if 2 * At_Pos + 1 <= Held and then Before (Heap (2 * At_Pos + 1), Heap (Least)) then
                           Least := 2 * At_Pos + 1;
                        end if;
                        exit when Least = At_Pos;
                        declare
                           Swap : constant Pair := Heap (Least);
                        begin
                           Heap (Least) := Heap (At_Pos);
                           Heap (At_Pos) := Swap;
                        end;
                        At_Pos := Least;
                     end;
                  end loop;
               end Pop;

               --  The pair a symbol makes with the one after it, where the
               --  merge table has it.
               procedure Offer (Left : Natural) is
                  Right : constant Natural := (if Left = 0 then 0 else Next (Left));
               begin
                  if Left = 0 or else Right = 0 then
                     return;
                  end if;
                  declare
                     Key : constant String :=
                       Mapped (Starts (Left) .. Ends (Left)) & " " & Mapped (Starts (Right) .. Ends (Right));
                     Found : Boolean;
                     Rank  : Natural;
                  begin
                     Item.Merges.Find (Key, Found, Rank);
                     if Found then
                        Push ((Rank => Rank, Left => Left, Right => Right,
                               Size => Ends (Right) - Starts (Left) + 1));
                     end if;
                  end;
               end Offer;

               procedure Give_Back is
               begin
                  Free (Mapped);
                  Free (Starts);
                  Free (Ends);
                  Free (Prev);
                  Free (Next);
                  Free (Heap);
               end Give_Back;
               --  One symbol more, linked after the last.
               procedure Add_Symbol (One : String) is
               begin
                  Count := Count + 1;
                  Starts (Count) := Filled + 1;
                  Mapped (Filled + 1 .. Filled + One'Length) := One;
                  Filled := Filled + One'Length;
                  Ends (Count) := Filled;
                  Prev (Count) := Count - 1;
                  Next (Count) := 0;
                  if Count > 1 then
                     Next (Count - 1) := Count;
                  end if;
               end Add_Symbol;
            begin
               --  A symbol a character as the text writes it, where the
               --  vocabulary is written so (Raw_Pieces); a symbol a byte,
               --  as its stand-in, everywhere else.
               if Item.Raw_Pieces then
                  declare
                     At_Byte     : Natural := Piece'First;
                     Code, Width : Natural;
                  begin
                     while At_Byte <= Piece'Last loop
                        Model_Runner.UTF8.Decode_First
                          (Piece (At_Byte .. Piece'Last), Code, Width);
                        Width := Natural'Max (1, Width);
                        Add_Symbol (Piece (At_Byte .. At_Byte + Width - 1));
                        At_Byte := At_Byte + Width;
                     end loop;
                  end;
               else
                  for Letter of Piece loop
                     Add_Symbol
                       (Model_Runner.UTF8.Encode
                          (BPE.Byte_Character (Character'Pos (Letter))));
                  end loop;
               end if;

               --  A vocabulary that takes a piece whole does so here, before
               --  any merge: the piece as one symbol, if the file names a
               --  token for exactly that. A piece the merge table cannot
               --  build is then the token the file holds for it rather than
               --  what the table can build out of it. Gemma4's takes a run
               --  of line breaks whole so, as llama.cpp reads it.
               if (Item.Whole_First
                   or else (Item.Raw_Pieces
                            and then (for all Letter of Piece => Letter = ASCII.LF)))
                 and then Count > 1
                 and then Find (Item, Mapped (1 .. Filled)) /= No_Token
               then
                  Ends (1) := Filled;
                  Next (1) := 0;
                  Count := 1;
               end if;

               --  Merge the lowest-ranked adjacent pair until none is in the
               --  table: every pair offered once, and the two a merge makes
               --  with its new neighbours offered as it is made. A pass over
               --  every pair a merge was a piece's length squared, which a
               --  run of ten thousand letters took seconds over.
               if Count > 1 then
                  for Left in 1 .. Count - 1 loop
                     Offer (Left);
                  end loop;
                  while Held > 0 loop
                     declare
                        Best : Pair;
                     begin
                        Pop (Best);
                        --  Still the pair it was: both there, side by side,
                        --  neither grown since.
                        if Ends (Best.Left) >= Starts (Best.Left)
                          and then Next (Best.Left) = Best.Right
                          and then Ends (Best.Right) - Starts (Best.Left) + 1 = Best.Size
                        then
                           Ends (Best.Left) := Ends (Best.Right);
                           Next (Best.Left) := Next (Best.Right);
                           if Next (Best.Right) /= 0 then
                              Prev (Next (Best.Right)) := Best.Left;
                           end if;
                           --  The right one is gone: empty, linked to nothing.
                           Ends (Best.Right) := Starts (Best.Right) - 1;
                           Next (Best.Right) := 0;
                           Offer (Prev (Best.Left));
                           Offer (Best.Left);
                        end if;
                     end;
                  end loop;
               end if;

               declare
                  Index : Natural := (if Count = 0 then 0 else 1);
               begin
                  while Index /= 0 loop
                     declare
                        Token : constant Token_Id :=
                          Find (Item, Mapped (Starts (Index) .. Ends (Index)));
                        --  A symbol the vocabulary does not carry. A byte-level
                        --  vocabulary carries a piece for every one of the 256
                        --  stand-in characters, so this cannot happen to a file
                        --  that was written properly -- and a file that was not
                        --  is the case this program exists to survive. It used
                        --  to be dropped, which deleted a piece of the caller's
                        --  own prompt without saying so.
                        --  And where it does not carry the symbol, each of its
                        --  stand-ins alone, as llama.cpp falls back to a byte
                        --  a token, before it is said not carried at all.
                        Symbol : constant String := Mapped (Starts (Index) .. Ends (Index));
                        function Each_Carried return Boolean is
                           At_Byte : Natural := Symbol'First;
                           Code, Width : Natural;
                        begin
                           while At_Byte <= Symbol'Last loop
                              Model_Runner.UTF8.Decode_First (Symbol (At_Byte .. Symbol'Last), Code, Width);
                              if Width = 0 or else Find (Item, Symbol (At_Byte .. At_Byte + Width - 1)) = No_Token then
                                 return False;
                              end if;
                              At_Byte := At_Byte + Width;
                           end loop;
                           return True;
                        end Each_Carried;
                     begin
                        if Token /= No_Token then
                           Put (Token);

                        --  Gemma4's fallback: each byte as the <0xNN> token
                        --  the vocabulary carries for it, one not carried
                        --  left out, as llama.cpp does.
                        elsif Item.Raw_Pieces then
                           for Byte of Symbol loop
                              declare
                                 Hex  : constant String := "0123456789ABCDEF";
                                 Code : constant Natural := Character'Pos (Byte);
                                 Each : constant Token_Id :=
                                   Find (Item, "<0x" & Hex (Hex'First + Code / 16)
                                               & Hex (Hex'First + Code mod 16) & ">");
                              begin
                                 if Each /= No_Token then
                                    Put (Each);
                                 end if;
                              end;
                           end loop;
                        elsif Each_Carried then
                           declare
                              At_Byte : Natural := Symbol'First;
                              Code, Width : Natural;
                           begin
                              while At_Byte <= Symbol'Last loop
                                 Model_Runner.UTF8.Decode_First (Symbol (At_Byte .. Symbol'Last), Code, Width);
                                 Put (Find (Item, Symbol (At_Byte .. At_Byte + Width - 1)));
                                 At_Byte := At_Byte + Width;
                              end loop;
                           end;
                        --  The pieces before the unknown token, as llama.cpp
                        --  tries them: with an unknown token there the
                        --  pieces were never reached.
                        elsif Item.Unknown /= No_Token then
                           Put (Item.Unknown);
                        elsif not Refused then
                           Status := E.Make (E.Tokenizer_Missing_Byte_Fallback);
                           E.Add_Text
                             (Status, "value",
                              Mapped (Starts (Index) .. Ends (Index)),
                              E.Param_Identifier);
                           Refused := True;
                        end if;
                     end;

                     exit when Refused;
                     Index := Next (Index);
                  end loop;
               end;
               Give_Back;
            exception
               when others =>
                  Give_Back;
                  raise;
            end Emit;
            Ends  : Cutting.Piece_Ends_Access;
            Count : Natural;
         begin
            --  Gemma4's road: its spaces written as the marker, and the
            --  text cut where a run of line breaks begins and ends.
            if Item.Raw_Pieces then
               declare
                  type Text_Room is access String;
                  procedure Free is new Ada.Unchecked_Deallocation (String, Text_Room);
                  Escaped : Text_Room := new String (1 .. Text'Length * 3);
                  Length  : Natural := 0;
                  First   : Positive := 1;
               begin
                  for Letter of Text loop
                     if Letter = ' ' then
                        Escaped (Length + 1 .. Length + 3) := Space_Marker;
                        Length := Length + 3;
                     else
                        Length := Length + 1;
                        Escaped (Length) := Letter;
                     end if;
                  end loop;
                  for At_Char in 1 .. Length loop
                     if At_Char = Length
                       or else (Escaped (At_Char) = ASCII.LF) /= (Escaped (At_Char + 1) = ASCII.LF)
                     then
                        Emit (Escaped (First .. At_Char));
                        First := At_Char + 1;
                        exit when Refused;
                     end if;
                  end loop;
                  Free (Escaped);
               exception
                  when others =>
                     Free (Escaped);
                     raise;
               end;
               Last := (if Refused then 0 else Produced);
               return;
            end if;

            Cutting.Cut (Text, Item.Cutting, Ends, Count);
            --  A piece of any length: its merge is a heap's logarithm a
            --  merge and its room on the heap, where a piece past 65,536
            --  bytes -- a run of blank lines a file can hold -- was refused.
            for Piece in 1 .. Count loop
               Emit (Text (From .. Ends (Piece)));
               From := Ends (Piece) + 1;
               exit when Refused;
            end loop;
            Cutting.Free (Ends);

            Last := (if Refused then 0 else Produced);
            return;
         end;
      end if;

      --  The unigram road.
      --
      --  Two steps and neither is a merge. The text is normalized first --
      --  through the table the file carries, then with its spaces written as
      --  the marker -- and then cut into the pieces whose scores sum highest
      --  over the whole of it.
      --
      --  That second step is why this is a road and not a setting on the
      --  SentencePiece one. Merging the best-scoring adjacent pair is a
      --  greedy walk: it never reconsiders, so a merge taken early can
      --  foreclose a split that would have scored higher whole, and a piece
      --  that lies on the best path but never appears as the join of two
      --  survivors is unreachable by merging at all. The scores are log
      --  probabilities, which is what makes summing them the right thing to
      --  do with them and comparing them the wrong one.
      if Item.Model = Kind_Unigram then
         declare
            --  What the text becomes once the file's table has been applied
            --  to it and its spaces written as the marker. On the heap for
            --  the reason the other working text is: a prompt of a few
            --  megabytes would exhaust the stack in a declarative part.
            Normal : Text_Pool := null;

            --  The best sum reaching each byte boundary of that text, and
            --  the edge that reached it: where the piece began and which
            --  piece it was.
            type Edge is record
               From  : Natural := 0;
               Token : Token_Id := No_Token;
               Sum   : Long_Float := Long_Float'First;
            end record;

            type Edge_Array is array (Natural range <>) of Edge;
            type Edge_Access is access Edge_Array;

            procedure Free_Edges is
              new Ada.Unchecked_Deallocation (Edge_Array, Edge_Access);

            Best : Edge_Access := null;

            --  Report a full target buffer and leave nothing behind.
            procedure Put (Code : E.Error_Code) is
            begin
               Status := E.Make (Code);
               Last := 0;
            end Put;

            procedure Release is
            begin
               if Normal /= null then
                  Deallocate (Normal);
               end if;
               if Best /= null then
                  Free_Edges (Best);
               end if;
            end Release;
         begin
            --  Lead is not asked for here. The other runtime writes
            --  the dummy prefix once a stretch rather than once a text, so
            --  a marker in the middle of a prompt begins a new one; asking
            --  Lead would put it in front of the first stretch alone.
            Normalize_For_Unigram (Item, Text, Normal);

            if Normal = null or else Normal'Length = 0 then
               Release;
               return;
            end if;

            if Normal'Length > Max_Normalized then
               Put (E.Tokenizer_Input_Too_Long);
               E.Add_Integer
                 (Status, "limit", Long_Long_Integer (Max_Normalized));
               Release;
               return;
            end if;

            Best := new Edge_Array (0 .. Normal'Length);
            Best (0) := (From => 0, Token => Item.Unknown, Sum => 0.0);

            --  One code point at a time, and from each boundary every piece
            --  the vocabulary holds that starts there. A boundary the walk
            --  never reached carries Long_Float'First and cannot win anything,
            --  which is what keeps a partial character from being an edge.
            declare
               At_Byte : Natural := 1;
            begin
               while At_Byte <= Normal'Length loop
                  declare
                     Value, Width : Natural;
                     Covered : Boolean := False;
                     Reach   : constant Natural :=
                       Natural'Min (Item.Longest_Piece,
                                    Normal'Length - At_Byte + 1);
                  begin
                     Model_Runner.UTF8.Decode_First
                       (Normal (At_Byte .. Normal'Length), Value, Width);
                     if Width = 0 then
                        Width := 1;
                     end if;

                     if Best (At_Byte - 1).Sum > Long_Float'First then
                        for Span in 1 .. Reach loop
                           declare
                              Piece : constant Token_Id :=
                                Find (Item,
                                      Normal (At_Byte .. At_Byte + Span - 1));
                           begin
                              --  The pieces the other runtime's matcher
                              --  holds: normal, an author's own and the
                              --  unused. The unknown piece and the bytes
                              --  are not text a word is spelled with.
                              if Piece /= No_Token
                                and then Class_Of (Item, Piece)
                                         in Class_Normal | Class_User_Defined
                                          | Class_Unused
                              then
                                 --  Covered only from a boundary that is
                                 --  reached, at a worth that is a number:
                                 --  a piece of -inf or NaN covered nothing,
                                 --  and the unknown's edge was left out.
                                 if Span = Width
                                   and then Best (At_Byte - 1).Sum > Long_Float'First
                                   and then Score_Of (Item, Piece) = Score_Of (Item, Piece)
                                   and then Score_Of (Item, Piece) > Float'First
                                 then
                                    Covered := True;
                                 end if;

                                 declare
                                    --  A piece the file's author wrote in
                                    --  by hand is scored zero rather than
                                    --  by its own score, which is what
                                    --  makes it beat the pieces it spells
                                    --  out to.
                                    Worth : constant Long_Float :=
                                      (if Class_Of (Item, Piece)
                                          = Class_User_Defined
                                       then 0.0
                                       else Long_Float (Score_Of (Item, Piece)));
                                    Reached : constant Long_Float :=
                                      Best (At_Byte - 1).Sum + Worth;
                                 begin
                                    if Reached
                                       > Best (At_Byte + Span - 1).Sum
                                    then
                                       Best (At_Byte + Span - 1) :=
                                         (From  => At_Byte - 1,
                                          Token => Piece,
                                          Sum   => Reached);
                                    end if;
                                 end;
                              end if;
                           end;
                        end loop;
                     end if;

                     --  Where no piece covers this code point on its own,
                     --  an edge across it at the unknown's cost. Without it
                     --  one unseen character would leave the lattice
                     --  unconnected and fail the whole encode.
                     if not Covered
                       and then Best (At_Byte - 1).Sum > Long_Float'First
                     then
                        declare
                           Reached : constant Long_Float :=
                             Best (At_Byte - 1).Sum + Long_Float (Item.Unknown_Cost);
                        begin
                           if Reached > Best (At_Byte + Width - 1).Sum then
                              Best (At_Byte + Width - 1) :=
                                (From  => At_Byte - 1,
                                 Token => Item.Unknown,
                                 Sum   => Reached);
                           end if;
                        end;
                     end if;

                     At_Byte := At_Byte + Width;
                  end;
               end loop;
            end;

            --  Walk the edges back from the end, then reverse. A run of
            --  unknowns becomes one unknown: the model was never trained to
            --  see the same piece twice for one unreadable stretch.
            --  Written into the target from its far end and turned round in
            --  place: a copy the target's size on the stack overflowed it
            --  for a text near the bound. An end no path reaches -- every
            --  piece across a stretch unknown and no unknown to stand for
            --  it -- is said, not walked into a token of minus one.
            if Best (Normal'Length).Sum <= Long_Float'First or else Best (Normal'Length).Token = No_Token then
               Put (E.Tokenizer_Missing_Byte_Fallback);
               Release;
               return;
            end if;
            declare
               Room  : Token_Array renames Target;
               Held  : Natural := 0;
               Where : Natural := Normal'Length;
               Prior_Unknown : Boolean := False;
            begin
               loop
                  declare
                     This : constant Edge := Best (Where);
                     Is_Unknown : constant Boolean :=
                       This.Token = Item.Unknown;
                  begin
                     if not (Prior_Unknown and then Is_Unknown) then
                        if Held >= Room'Length then
                           Put (E.Tokenizer_Buffer_Too_Small);
                           Release;
                           return;
                        end if;
                        Held := Held + 1;
                        Room (Room'First + Held - 1) := This.Token;
                     end if;

                     exit when This.From = 0;
                     Prior_Unknown := Is_Unknown;
                     Where := This.From;
                  end;
               end loop;

               for Index in 1 .. Held / 2 loop
                  declare
                     Swap : constant Token_Id := Room (Room'First + Index - 1);
                  begin
                     Room (Room'First + Index - 1) := Room (Room'First + Held - Index);
                     Room (Room'First + Held - Index) := Swap;
                  end;
               end loop;
               Last := Held;
            end;

            Release;
            return;
         exception
            when others =>
               Last := 0;
               Status := E.Make (E.Internal_Invariant_Violated);
               raise;
         end;
      end if;

      Build_Working (Working);

      --  Split into code points, substituting the space marker.
      declare
         Position : Natural := Working'First;
      begin
         Symbols := new Symbol_Array
           (1 .. Natural'Max
                   (1, Model_Runner.UTF8.Code_Point_Count (Working.all)));

         while Position <= Working'Last loop
            declare
               Length : constant Natural :=
                 Model_Runner.UTF8.Sequence_Length (Working (Position));
               Span   : constant Natural :=
                 (if Length = 0 or else Position + Length - 1 > Working'Last
                  then 1
                  else Length);
            begin
               Count := Count + 1;

               Symbols (Count) :=
                 (First    => Position,
                  Length   => Span,
                  Previous => (if Count = 1 then -1 else Count - 1),
                  Next     => Count + 1,
                  Alive    => True);

               Position := Position + Span;
            end;
         end loop;
      end;

      if Count > 0 then
         Symbols (Count).Next := -1;
      end if;

      --  Merge the best-scoring adjacent pair until no adjacent pair names a
      --  vocabulary entry. Each pass is linear in the surviving symbols and
      --  every pass removes one, so the loop terminates in at most Count
      --  passes.
      --
      --  What a pair is worth is kept rather than asked for again. Asking
      --  builds the two symbols into one string and looks that up, and the
      --  pass below used to do it for every surviving pair every time round:
      --  a six-thousand-character prompt is some five thousand merges over
      --  an average of four thousand pairs, which is twenty-one million
      --  concatenations and lookups and measured 2.05 seconds -- more of a
      --  run's wall clock than evaluating the prompt it produces.
      --
      --  A merge changes what two pairs are worth and no others: the one
      --  that begins where the merged symbol begins, and the one that ends
      --  there. So the worth of every pair is worked out once and those two
      --  are worked out again, which is two lookups a merge rather than a
      --  pass of them. The pass that remains compares floats.
      --
      --  Bit for bit what it replaces. The scan runs over the same symbols
      --  in the same order -- a merge keeps the left symbol's index, so the
      --  living symbols stay in increasing index order -- and takes a pair
      --  only on a strictly greater score, so the leftmost of equals still
      --  wins.
      declare
         type Worth_Array is array (Positive range <>) of Float;
         type Worth_Access is access Worth_Array;
         procedure Free_Worth is
           new Ada.Unchecked_Deallocation (Worth_Array, Worth_Access);

         Worth : Worth_Access :=
           new Worth_Array'(1 .. Natural'Max (1, Count) => Float'First);

         --  The pairs worth merging, best first: the highest worth, and
         --  among equals the leftmost, which is what the scan this
         --  replaces took. A pair a merge has since changed is still in
         --  it, and is passed over when it comes up: its worth is no
         --  longer the one beside its symbol. Every pair's worth is put in
         --  whenever it is worked out, so the best living pair is always
         --  in it. A whole-text scan a merge was quadratic in the text,
         --  and a prompt of sixty-five thousand characters was refused
         --  for it; this is a logarithm a merge.
         type Candidate is record
            W : Float := Float'First;
            I : Integer := 0;
         end record;
         type Candidate_Array is array (Positive range <>) of Candidate;
         type Candidate_Access is access Candidate_Array;
         procedure Free_Heap is
           new Ada.Unchecked_Deallocation (Candidate_Array, Candidate_Access);

         Heap : Candidate_Access :=
           new Candidate_Array (1 .. 3 * Natural'Max (1, Count) + 1);
         Held : Natural := 0;

         function Before (A, B : Candidate) return Boolean
         is (A.W > B.W or else (A.W = B.W and then A.I < B.I));

         procedure Push (Index : Integer) is
            At_Slot : Natural;
            Moving  : Candidate;
         begin
            if Index < 1 or else Worth (Index) = Float'First then
               return;
            end if;
            Held := Held + 1;
            At_Slot := Held;
            Moving := (W => Worth (Index), I => Index);
            while At_Slot > 1 and then Before (Moving, Heap (At_Slot / 2)) loop
               Heap (At_Slot) := Heap (At_Slot / 2);
               At_Slot := At_Slot / 2;
            end loop;
            Heap (At_Slot) := Moving;
         end Push;

         procedure Pop (Top : out Candidate) is
            Last_One : constant Candidate := Heap (Held);
            At_Slot  : Positive := 1;
            Child    : Positive;
         begin
            Top := Heap (1);
            Held := Held - 1;
            if Held = 0 then
               return;
            end if;
            loop
               Child := 2 * At_Slot;
               exit when Child > Held;
               if Child < Held and then Before (Heap (Child + 1), Heap (Child))
               then
                  Child := Child + 1;
               end if;
               exit when not Before (Heap (Child), Last_One);
               Heap (At_Slot) := Heap (Child);
               At_Slot := Child;
            end loop;
            Heap (At_Slot) := Last_One;
         end Pop;

         --  What merging this symbol with the one after it is worth, or
         --  Float'First where there is nothing after it, no vocabulary
         --  entry for the join, or an entry the file marked unused.
         function Pair_Worth (Index : Integer) return Float is
         begin
            if Index < 1 or else not Symbols (Index).Alive then
               return Float'First;
            end if;

            declare
               Next : constant Integer := Symbols (Index).Next;
            begin
               if Next < 1 then
                  return Float'First;
               end if;

               declare
                  Merged : constant String :=
                    Working (Symbols (Index).First
                             .. Symbols (Index).First
                                + Symbols (Index).Length - 1)
                    & Working (Symbols (Next).First
                               .. Symbols (Next).First
                                  + Symbols (Next).Length - 1);
                  Token  : constant Token_Id := Find (Item, Merged);
               begin
                  if Token /= No_Token
                    and then Class_Of (Item, Token) /= Class_Unused
                  then
                     return Score_Of (Item, Token);
                  end if;
                  return Float'First;
               end;
            end;
         end Pair_Worth;
      begin
         for Index in 1 .. Count loop
            Worth (Index) := Pair_Worth (Index);
            Push (Index);
         end loop;

         loop
            declare
               Best_Left : Integer := -1;
               Top       : Candidate;
            begin
               while Held > 0 loop
                  Pop (Top);
                  if Symbols (Top.I).Alive
                    and then Symbols (Top.I).Next >= 1
                    and then Worth (Top.I) = Top.W
                  then
                     Best_Left := Top.I;
                     exit;
                  end if;
               end loop;

               exit when Best_Left < 1;

               declare
                  Right : constant Integer := Symbols (Best_Left).Next;
               begin
                  --  Splice the right symbol out and extend the left one. This is
                  --  only correct because the two slices are adjacent in Working,
                  --  which the split above guarantees.
                  Symbols (Best_Left).Length :=
                    Symbols (Best_Left).Length + Symbols (Right).Length;
                  Symbols (Best_Left).Next := Symbols (Right).Next;
                  if Symbols (Right).Next >= 1 then
                     Symbols (Symbols (Right).Next).Previous := Best_Left;
                  end if;
                  Symbols (Right).Alive := False;
                  Worth (Right) := Float'First;

                  --  The two pairs a merge changes: the one this symbol now
                  --  begins, and the one that ends where it begins.
                  Worth (Best_Left) := Pair_Worth (Best_Left);
                  Push (Best_Left);
                  if Symbols (Best_Left).Previous >= 1 then
                     Worth (Symbols (Best_Left).Previous) :=
                       Pair_Worth (Symbols (Best_Left).Previous);
                     Push (Symbols (Best_Left).Previous);
                  end if;
               end;
            end;
         end loop;

         Free_Heap (Heap);
         Free_Worth (Worth);
      exception
         --  Given back on the way out too: the handler below this body's
         --  sees neither, and they are as long as the text.
         when others =>
            Free_Heap (Heap);
            Free_Worth (Worth);
            raise;
      end;

      declare
         Index : Integer := (if Count = 0 then -1 else 1);
      begin
         while Index >= 1 loop
            if Symbols (Index).Alive and then Symbols (Index).Length > 0 then
               Emit_Symbol (Index, Ok);
               if not Ok then
                  Release;
                  Status := E.Make (E.Tokenizer_Buffer_Too_Small);
                  return;
               end if;
            end if;
            Index := Symbols (Index).Next;
         end loop;
      end;

      Release;
   exception
      when Occurrence : others =>
         Release;
         Status := E.Make (E.Internal_Invariant_Violated);
         E.Add_Frame (Status, "tokenizer.encode");
         E.Add_Frame
           (Status, Ada.Exceptions.Exception_Name (Occurrence));
   end Encode_Plain;

   ------------
   -- Encode --
   ------------

   ---------
   -- Cut --
   ---------

   procedure Cut
     (Item   : Vocabulary;
      Text   : String;
      Ends   : out Piece_Ends;
      Count  : out Natural;
      Status : out E.Error_Info)
   is
      Made  : Cutting.Piece_Ends_Access;
      Total : Natural;
   begin
      E.Clear (Status);
      Count := 0;

      if not Item.Loaded then
         Status := E.Make (E.Tokenizer_Invalid_Vocabulary);
         return;
      end if;

      if not Model_Runner.UTF8.Is_Valid (Text) then
         Status := E.Make (E.Tokenizer_Invalid_UTF8);
         return;
      end if;

      if Item.Model /= Kind_BPE then
         if Text'Length > 0 then
            if Ends'Length < 1 then
               Status := E.Make (E.Tokenizer_Buffer_Too_Small);
               E.Add_Integer (Status, "size", 0);
               return;
            end if;
            Count := 1;
            Ends (Ends'First) := Text'Last;
         end if;
         return;
      end if;

      Cutting.Cut (Text, Item.Cutting, Made, Total);
      if Total > Ends'Length then
         Status := E.Make (E.Tokenizer_Buffer_Too_Small);
         E.Add_Integer (Status, "size", Long_Long_Integer (Ends'Length));
      else
         Count := Total;
         for Piece in 1 .. Total loop
            Ends (Ends'First + Piece - 1) := Made (Piece);
         end loop;
      end if;
      Cutting.Free (Made);
   end Cut;

   --  What the stripping beside a marker takes off: the ASCII whitespace
   --  C's isspace answers for, which is what the other runtime trims.
   function Blank (Char : Character) return Boolean
   is (Char in ' ' | ASCII.HT | ASCII.LF | ASCII.VT | ASCII.FF | ASCII.CR);

   --  Whether a marker takes the whitespace after it off the text: every
   --  one in a vocabulary that says so but the three the other runtime
   --  leaves alone.
   function Strips_Right (Item : Vocabulary; Token : Token_Id) return Boolean
   is (Item.Right_Strips
       and then Token_Text (Item, Token) /= "<unk>"
       and then Token_Text (Item, Token) /= "<s>"
       and then Token_Text (Item, Token) /= "<|endoftext|>");

   procedure Encode
     (Item          : Vocabulary;
      Text          : String;
      Add_Beginning : Boolean;
      Add_End       : Boolean;
      Target        : out Token_Array;
      Last          : out Natural;
      Status        : out E.Error_Info)
   is
      Produced : Natural := 0;

      --  Append a token, reporting a full target buffer.
      procedure Put (Token : Token_Id; Ok : out Boolean) is
      begin
         if Produced >= Target'Length then
            Status := E.Make (E.Tokenizer_Buffer_Too_Small);
            E.Add_Integer (Status, "size", Long_Long_Integer (Target'Length));
            Ok := False;
         else
            Produced := Produced + 1;
            Target (Target'First + Produced - 1) := Token;
            Ok := True;
         end if;
      end Put;

      --  Encode one stretch of ordinary text into what is left of Target.
      procedure Part (Text : String; Lead : Boolean; Ok : out Boolean) is
         Made  : Natural;
         --  A defused marker read as its characters: the mark out.
         Plain : constant String := Without_Guard (Text);
      begin
         if Plain = "" and then Text /= "" then
            Ok := True;
            return;
         end if;
         Encode_Plain
           (Item, Plain, Lead,
            Target (Target'First + Produced .. Target'Last), Made, Status);
         Ok := E.Is_Ok (Status);
         if Ok then
            Produced := Produced + Made;
         end if;
      end Part;

      From : Positive := Text'First;
      Lead : Boolean := True;
      Ok   : Boolean;
   begin
      Last := 0;
      E.Clear (Status);

      if not Item.Loaded then
         Status := E.Make (E.Tokenizer_Invalid_Vocabulary);
         return;
      end if;

      if not Model_Runner.UTF8.Is_Valid (Text) then
         Status := E.Make (E.Tokenizer_Invalid_UTF8);
         return;
      end if;

      if Add_Beginning and then Item.Beginning /= No_Token then
         Put (Item.Beginning, Ok);
         if not Ok then
            return;
         end if;
      end if;

      --  Cut the text at every marker and encode what lies between. Both
      --  roads come through here, so the rule is one rule: it used to live
      --  inside the byte-pair road alone, which left a SentencePiece model
      --  reading its own template's end marker as a run of bytes.
      --
      --  The dummy word marker SentencePiece puts in front goes on the
      --  first stretch and on every stretch after a marker, as llama.cpp
      --  and the original tokenizer in its legacy mode write it: after
      --  <s> or [/INST] the text begins again. It went on the first alone,
      --  and "</s><s>[INST] Hi" read "[" where both read "▁[". Empty text
      --  is no stretch: nothing, as both give for it -- not the marker.
      while From <= Text'Last loop
         declare
            Token : Token_Id;
            Span  : Natural;
            Found : Natural := 0;
            Reach : Natural := 0;
            Scan  : Positive := From;
         begin
            loop
               Marker_At (Item, Text, Scan, Token, Span);
               if Token /= No_Token then
                  Found := Scan;
                  Reach := Span;
                  exit;
               end if;

               exit when Scan = Text'Last;
               Scan := Scan + 1;
            end loop;

            declare
               Stop : Natural :=
                 (if Found = 0 then Text'Last else Found - 1);
            begin
               if Found /= 0 and then Token = Item.Left_Strip then
                  while Stop >= From and then Blank (Text (Stop)) loop
                     Stop := Stop - 1;
                  end loop;
               end if;

               if Stop >= From then
                  Part (Text (From .. Stop), Lead, Ok);
                  if not Ok then
                     Last := 0;
                     return;
                  end if;
                  Lead := False;
               end if;
            end;

            exit when Found = 0;

            Put (Token, Ok);
            if not Ok then
               Last := 0;
               return;
            end if;

            Lead := Item.Model = Kind_SentencePiece;
            From := Found + Reach;

            if Strips_Right (Item, Token) then
               while From <= Text'Last and then Blank (Text (From)) loop
                  From := From + 1;
               end loop;
            end if;
         end;
      end loop;

      if Add_End and then Item.Ending /= No_Token then
         Put (Item.Ending, Ok);
         if not Ok then
            Last := 0;
            return;
         end if;
      end if;

      Last := Produced;
   end Encode;

   --------------------
   -- Decode_Token --
   --------------------

   function Decode_Token
     (Item  : Vocabulary;
      Token : Token_Id;
      First : Boolean := False) return String
   is
      Raw : constant String := Token_Text (Item, Token);
   begin
      if Raw = "" then
         return "";
      end if;

      --  An RWKV piece is the bytes its escapes stand for.
      if Item.Model = Kind_RWKV then
         return Unescape_RWKV (Raw);
      end if;

      --  WordPiece writes a piece that continues a word with two leading
      --  hashes and a piece that starts one with nothing, so the spaces are
      --  in neither: they are what the hashes are absent for. Decoding puts
      --  them back -- a hashed piece joins what came before, an unhashed one
      --  begins a word and takes a space in front of it unless it is the
      --  first thing said.
      --
      --  What this cannot put back is the text as it was written. The road
      --  folded the case and took the accents off before anything was looked
      --  up, so what comes out of a round trip is the folded text and not
      --  the caller's. That is a property of the vocabulary rather than of
      --  this decoder, and it is why nothing here claims a round trip for
      --  this road.
      if Item.Model = Kind_WordPiece then
         if Raw'Length >= Word_Piece.Starts_Word'Length
           and then Raw (Raw'First .. Raw'First
                         + Word_Piece.Starts_Word'Length - 1)
                    = Word_Piece.Starts_Word
         then
            declare
               Body_Of : constant String :=
                 Raw (Raw'First + Word_Piece.Starts_Word'Length .. Raw'Last);
            begin
               return (if First then Body_Of else " " & Body_Of);
            end;
         else
            --  A bare piece continues the word before it, so it joins what
            --  came before with nothing between.
            return Raw;
         end if;
      end if;

      --  Byte-pair token text is written in stand-in characters, one for
      --  each byte, so that a merge table written as text can describe
      --  arbitrary bytes. Decoding has to undo that: without it a model's
      --  output arrives as the stand-ins themselves, and a space reads as
      --  the character that stands for one.
      --  An added token and a marker are written as they read, not in the
      --  stand-ins: a character in one that is also a stand-in for a byte
      --  -- U+00A1 to U+0143 -- turned into that byte, which is no UTF-8.
      --  llama.cpp copies them as written.
      --  Gemma4's reasoning opens with <|channel> and closes with
      --  <channel|>, each a token of its own: read as the <think> and
      --  </think> every reader of a reply here knows reasoning by.
      if Item.Raw_Pieces and then Raw = "<|channel>" then
         return "<think>";
      elsif Item.Raw_Pieces and then Raw = "<channel|>" then
         return "</think>";
      end if;

      if Item.Model = Kind_BPE
        and then Class_Of (Item, Token) in Class_Control | Class_User_Defined
      then
         return Raw;
      end if;

      if Item.Model = Kind_BPE and then not Item.Raw_Pieces then
         declare
            Result : String (1 .. Raw'Length);
            Filled : Natural := 0;
            Index  : Natural := Raw'First;
         begin
            while Index <= Raw'Last loop
               declare
                  Code, Width : Natural;
                  Found : Boolean := False;
               begin
                  Model_Runner.UTF8.Decode_First
                    (Raw (Index .. Raw'Last), Code, Width);
                  exit when Width = 0;

                  for Value in BPE.Byte_Character'Range loop
                     if BPE.Byte_Character (Value) = Code then
                        Filled := Filled + 1;
                        Result (Filled) := Character'Val (Value);
                        Found := True;
                        exit;
                     end if;
                  end loop;

                  --  A character that stands for no byte is passed through
                  --  as it was written, which is what an added token such as
                  --  a marker is made of.
                  if not Found then
                     Result (Filled + 1 .. Filled + Width) :=
                       Raw (Index .. Index + Width - 1);
                     Filled := Filled + Width;
                  end if;

                  Index := Index + Width;
               end;
            end loop;

            return Result (1 .. Filled);
         end;
      end if;

      --  A byte-fallback token contributes exactly one raw byte.
      if Class_Of (Item, Token) = Class_Byte
        and then Raw'Length = 6
        and then Raw (Raw'First .. Raw'First + 2) = "<0x"
        and then Raw (Raw'Last) = '>'
      then
         declare
            function Digit (Item : Character) return Natural is
              (if Item in '0' .. '9' then Character'Pos (Item) - Character'Pos ('0')
               elsif Item in 'A' .. 'F'
               then Character'Pos (Item) - Character'Pos ('A') + 10
               elsif Item in 'a' .. 'f'
               then Character'Pos (Item) - Character'Pos ('a') + 10
               else 16);
            High : constant Natural := Digit (Raw (Raw'First + 3));
            Low  : constant Natural := Digit (Raw (Raw'First + 4));
         begin
            if High < 16 and then Low < 16 then
               return [1 => Character'Val (High * 16 + Low)];
            end if;
         end;
      end if;

      --  Control tokens contribute no text.
      if Class_Of (Item, Token) = Class_Control then
         return "";
      end if;

      --  Replace every space marker with a space. The first token of a
      --  sequence loses the one leading marker SentencePiece added -- one,
      --  and only where the vocabulary adds it: "▁▁▁def" is two spaces and
      --  def, and a Gemma file that adds none keeps a space it was given.
      declare
         Result : String (1 .. Raw'Length);
         Length : Natural := 0;
         Index  : Natural := Raw'First;
         Leading : Boolean := First and then Item.Space_Prefix;
      begin
         while Index <= Raw'Last loop
            if Index + Space_Marker'Length - 1 <= Raw'Last
              and then Raw (Index .. Index + Space_Marker'Length - 1)
                       = Space_Marker
            then
               if not Leading then
                  Length := Length + 1;
                  Result (Length) := ' ';
               end if;
               Leading := False;
               Index := Index + Space_Marker'Length;
            else
               Length := Length + 1;
               Result (Length) := Raw (Index);
               Index := Index + 1;
               Leading := False;
            end if;
         end loop;

         return Result (1 .. Length);
      end;
   end Decode_Token;

   ------------
   -- Decode --
   ------------

   function Decode (Item : Vocabulary; Tokens : Token_Array) return String is
      use Ada.Strings.Unbounded;
      State  : Decoder;
      Result : Unbounded_String;
   begin
      Reset (State);

      for Index in Tokens'Range loop
         Append (Result, Push (State, Item, Tokens (Index)));
      end loop;

      Append (Result, Flush (State));
      return To_String (Result);
   end Decode;

   -------------
   -- Reset --
   -------------

   procedure Reset (Item : out Decoder; Continuing : Boolean := False) is
   begin
      Item :=
        (Started => Continuing, Pending => [others => ' '], Length => 0);
   end Reset;

   ----------
   -- Push --
   ----------

   function Push
     (Item   : in out Decoder;
      Source : Vocabulary;
      Token  : Token_Id) return String
   is
      Fragment : constant String :=
        Decode_Token (Source, Token, not Item.Started);
      Combined : constant String :=
        Item.Pending (1 .. Item.Length) & Fragment;
      Safe     : constant Natural :=
        Model_Runner.UTF8.Safe_Prefix_Length (Combined);
      Held     : constant Natural := Combined'Length - Safe;
   begin
      --  The dummy prefix belongs to the first piece that actually carries
      --  text. A leading control token such as the beginning-of-sequence
      --  marker contributes nothing, so it must not consume the suppression.
      --  A text piece does, even one that came out empty: a lone "▁" lost
      --  its marker as the first, and the next piece's was taken too --
      --  " def" read back as "def".
      if Fragment /= ""
        or else (Is_Valid (Source, Token)
                 and then Class_Of (Source, Token) /= Class_Control)
      then
         Item.Started := True;
      end if;

      --  A held remainder longer than the buffer can only happen if a token
      --  contributed a very long incomplete sequence, which no well-formed
      --  vocabulary produces. Release everything rather than lose bytes.
      if Held > Max_Pending then
         Item.Length := 0;
         return Combined;
      end if;

      Item.Length := Held;
      if Held > 0 then
         Item.Pending (1 .. Held) :=
           Combined (Combined'Last - Held + 1 .. Combined'Last);
      end if;

      return Combined (Combined'First .. Combined'First + Safe - 1);
   end Push;

   ----------------
   -- Decode_All --
   ----------------

   procedure Decode_All (Item : Vocabulary; Into : in out Decoded_Texts) is
      Count : constant Natural := Size (Item);
      Total : Natural := 0;
   begin
      Free (Into);
      Into.Starts := new Starts_Array (0 .. Count);

      --  Two passes: the lengths first, so the pool is allocated once at
      --  its size, then the texts.
      for Index in 0 .. Count - 1 loop
         Into.Starts (Index) := Total;
         Total := Total + Decode_Token (Item, Token_Id (Index))'Length;
      end loop;
      Into.Starts (Count) := Total;

      Into.Pool := new String (1 .. Total);
      for Index in 0 .. Count - 1 loop
         declare
            Text : constant String := Decode_Token (Item, Token_Id (Index));
         begin
            Into.Pool (Into.Starts (Index) + 1
                       .. Into.Starts (Index) + Text'Length) := Text;
         end;
      end loop;
   end Decode_All;

   -------------
   -- Text_Of --
   -------------

   function Text_Of (Table : Decoded_Texts; Token : Token_Id) return String is
   begin
      if Table.Pool = null
        or else Token < 0
        or else Natural (Token) >= Table.Starts'Last
      then
         return "";
      end if;
      return Table.Pool (Table.Starts (Natural (Token)) + 1
                         .. Table.Starts (Natural (Token) + 1));
   end Text_Of;

   ----------
   -- Free --
   ----------

   procedure Free (Table : in out Decoded_Texts) is
      procedure Release is new Ada.Unchecked_Deallocation
        (String, Text_Pool_Access);
      procedure Release is new Ada.Unchecked_Deallocation
        (Starts_Array, Starts_Access);
   begin
      Release (Table.Pool);
      Release (Table.Starts);
   end Free;

   -----------
   -- Flush --
   -----------

   function Flush (Item : in out Decoder) return String is
      Remaining : constant String := Item.Pending (1 .. Item.Length);
   begin
      Item.Length := 0;
      return Remaining;
   end Flush;

end Model_Runner.Tokenizer;
