with Ada.Strings.Fixed;
with Ada.Strings.Unbounded;
with AUnit.Test_Cases;
with AUnit.Assertions; use AUnit.Assertions;

with Model_Runner.Errors;
with Model_Runner.Grammar;
with Model_Runner.Schema;

package body Tests.Grammar_Cases is

   package E renames Model_Runner.Errors;
   package G renames Model_Runner.Grammar;

   use type E.Error_Code;

   overriding function Name (T : Case_Type) return AUnit.Message_String is
      pragma Unreferenced (T);
   begin
      return AUnit.Format ("output grammar");
   end Name;

   --  Compile a grammar and report whether a text is one it allows.
   --
   --  Accepts is asked about the whole text at once, which is what a token
   --  filter does with one token's text; a text of several tokens is fed a
   --  piece at a time by Advance, and both are exercised below.
   function Allows (Source, Text : String) return Boolean is
      Item   : G.Compiled;
      State  : G.Matcher;
      Status : E.Error_Info;
      Result : Boolean;
   begin
      G.Compile (Item, Source, Status);
      Assert (E.Is_Ok (Status),
              "the grammar did not compile: "
              & E.Error_Code'Image (Status.Code) & " for " & Source);

      G.Start (Item, State, Status);
      Assert (E.Is_Ok (Status), "the grammar would not start");

      Result := G.Accepts (Item, State, Text);
      G.Close (Item);
      return Result;
   end Allows;

   --  And whether it is a complete text rather than a prefix of one.
   function Completes (Source, Text : String) return Boolean is
      Item   : G.Compiled;
      State  : G.Matcher;
      Status : E.Error_Info;
      Result : Boolean;
   begin
      G.Compile (Item, Source, Status);
      Assert (E.Is_Ok (Status),
              "the grammar did not compile: "
              & E.Error_Code'Image (Status.Code) & " for " & Source);

      G.Start (Item, State, Status);
      Assert (E.Is_Ok (Status), "the grammar would not start");

      G.Advance (Item, State, Text, Status);
      if E.Is_Error (Status) then
         G.Close (Item);
         return False;
      end if;

      Result := G.Is_Complete (Item, State);
      G.Close (Item);
      return Result;
   end Completes;

   --  The code a grammar is refused with.
   function Refusal (Source : String) return E.Error_Code is
      Item   : G.Compiled;
      Status : E.Error_Info;
   begin
      G.Compile (Item, Source, Status);
      G.Close (Item);
      return Status.Code;
   end Refusal;

   --  Each construct of the notation means what it says.
   procedure Notation_Means_What_It_Says
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
   begin
      --  Literals and sequences.
      Assert (Allows ("root ::= ""ab""", "ab"), "a literal was refused");
      Assert (not Allows ("root ::= ""ab""", "ac"),
              "a literal accepted text it does not spell");
      Assert (Allows ("root ::= ""ab""", "a"),
              "a prefix of a literal was refused; a token filter has to "
              & "allow the first half of a word before the second arrives");
      Assert (not Completes ("root ::= ""ab""", "a"),
              "half a literal was reported as a complete text");

      --  Alternatives.
      Assert (Allows ("root ::= ""a"" | ""b""", "b"),
              "the second alternative was refused");
      Assert (not Allows ("root ::= ""a"" | ""b""", "c"),
              "an alternative nobody wrote was allowed");

      --  Sets, ranges and their complement.
      Assert (Allows ("root ::= [a-c]", "b"), "a range was refused");
      Assert (not Allows ("root ::= [a-c]", "d"),
              "a range accepted what is outside it");
      Assert (Allows ("root ::= [^a-c]", "d"),
              "a complement refused what is outside the range");
      Assert (not Allows ("root ::= [^a-c]", "b"),
              "a complement accepted what is inside the range");

      --  Repetition.
      Assert (Allows ("root ::= [a-c]+", "abc"), "one-or-more was refused");
      Assert (not Completes ("root ::= [a-c]+", ""),
              "one-or-more was complete with none");
      Assert (Completes ("root ::= [a-c]*", ""),
              "none-or-more was not complete with none");
      Assert (Completes ("root ::= ""a""? ""b""", "b"),
              "an optional was required");
      Assert (Completes ("root ::= ""a""? ""b""", "ab"),
              "an optional was refused when present");

      --  Counted repetition, which is where a bound has to be a bound.
      Assert (Completes ("root ::= ""a""{2}", "aa"),
              "exactly two was refused");
      Assert (not Completes ("root ::= ""a""{2}", "a"),
              "exactly two accepted one");
      Assert (not Allows ("root ::= ""a""{2}", "aaa"),
              "exactly two accepted three");
      Assert (Completes ("root ::= ""a""{2,3}", "aaa"),
              "two-to-three refused three");
      Assert (not Allows ("root ::= ""a""{2,3}", "aaaa"),
              "two-to-three accepted four");
      Assert (Allows ("root ::= ""a""{2,}", "aaaaa"),
              "two-or-more refused five");

      --  Grouping and references, including one written after its use.
      Assert (Completes ("root ::= (""a"" | ""b"") ""c""", "bc"),
              "a group was not read as one item");
      Assert (Completes
                ("root ::= greeting" & ASCII.LF & "greeting ::= ""hi""", "hi"),
              "a rule written after its use was refused");

      --  Escapes, and code points rather than bytes.
      Assert (Completes ("root ::= ""a\nb""", "a" & ASCII.LF & "b"),
              "an escape was not decoded");
      --  Written as a code point rather than as the two bytes it encodes
      --  to, and matched against those bytes: what a set holds is code
      --  points, whatever the tokenizer hands over.
      Assert (Completes ("root ::= [\u00E6]",
                         String'(1 => Character'Val (16#C3#),
                                 2 => Character'Val (16#A6#))),
              "a code point escape did not match its UTF-8");
      --  Half of its bytes -- a byte token -- is no match yet and no
      --  refusal: carried, it is not the whole text, and the other half
      --  finishes it; a half that becomes another character is refused.
      Assert (Allows ("root ::= [\u00E6]", String'(1 => Character'Val (16#C3#)))
              and then not Completes ("root ::= [\u00E6]", String'(1 => Character'Val (16#C3#))),
              "half of a code point's bytes was refused, or taken for the whole");
      --  Only a start the grammar could take: digits have no character a
      --  lead byte of three begins, and one past what a set holds is none.
      Assert (not Allows ("root ::= [0-9]+", String'(1 => Character'Val (16#E2#))),
              "a lead byte was taken where the grammar has no character it could begin");
      Assert (Allows ("root ::= [\u2014]", String'(1 => Character'Val (16#E2#)))
              and then Allows ("root ::= [\u2014]", Character'Val (16#E2#) & Character'Val (16#80#))
              and then not Allows ("root ::= [\u2014]", Character'Val (16#E2#) & Character'Val (16#81#)),
              "a held start was judged by another range than the one it can still become");
      Assert (Allows ("root ::= [^a-z]", String'(1 => Character'Val (16#E2#)))
              and then not Allows ("root ::= [^\u2000-\u2FFF]", String'(1 => Character'Val (16#E2#)))
              and then Allows ("root ::= [^\u2000-\u2010]", String'(1 => Character'Val (16#E2#))),
              "an inverted set was judged wrongly for a held start");
      --  Nor does a grammar that could end before it end with it begun.
      Assert (Completes ("root ::= ""a"" [\u00E6]?", "a")
              and then not Completes ("root ::= ""a"" [\u00E6]?",
                                      "a" & String'(1 => Character'Val (16#C3#))),
              "a grammar ended with a character begun and not finished");
      declare
         Item   : G.Compiled;
         State  : G.Matcher;
         Status : E.Error_Info;
      begin
         G.Compile (Item, "root ::= [\u00E6]", Status);
         G.Start (Item, State, Status);
         G.Advance (Item, State, String'(1 => Character'Val (16#C3#)), Status);
         Assert (E.Is_Ok (Status)
                 and then G.Accepts (Item, State, String'(1 => Character'Val (16#A6#)))
                 and then not G.Accepts (Item, State, String'(1 => Character'Val (16#A7#))),
                 "a carried half was not finished by its other half, or by another");
         G.Advance (Item, State, String'(1 => Character'Val (16#A6#)), Status);
         Assert (E.Is_Ok (Status) and then G.Is_Complete (Item, State),
                 "a character given a byte at a time did not complete the grammar");
         G.Close (Item);
      end;
      Assert (not Allows ("root ::= [a-z]",
                          String'(1 => Character'Val (16#FF#))),
              "a byte that is not UTF-8 was matched against a set");

      --  Comments and whitespace between the tokens of the notation.
      Assert (Completes ("# what this is" & ASCII.LF & "root ::= ""a""", "a"),
              "a comment was not skipped");
   end Notation_Means_What_It_Says;

   --  A grammar this build cannot read is refused by name.
   procedure Refusals_Name_What_Was_Wrong
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
   begin
      Assert (Refusal ("thing ::= ""a""") = E.Grammar_Missing_Root,
              "a grammar with no root was accepted");
      Assert (Refusal ("root ::= other") = E.Grammar_Unknown_Rule,
              "a reference to a rule nobody wrote was accepted");
      Assert (Refusal ("root ::= ""unterminated") = E.Grammar_Syntax_Error,
              "an unterminated literal was accepted");
      Assert (Refusal ("root ::= [a-") = E.Grammar_Syntax_Error,
              "an unterminated set was accepted");
      Assert (Refusal ("root ::= (""a""") = E.Grammar_Syntax_Error,
              "an unclosed group was accepted");
      Assert (Refusal ("root ""a""") = E.Grammar_Syntax_Error,
              "a rule with no ::= was accepted");
      Assert (Refusal ("root ::= ""a"" root ::= ""b""")
                = E.Grammar_Syntax_Error,
              "a rule defined twice was accepted");
      Assert (Refusal ("root ::= ""a\q""") = E.Grammar_Syntax_Error,
              "an escape nobody defines was accepted");

      --  A repeat of something that can match nothing: it would enter itself
      --  again without reading a character, without end -- left recursion,
      --  which llama.cpp refuses. A repeat whose body reads something is
      --  what it always was.
      Assert (Refusal ("root ::= (""a""?)*") = E.Grammar_Syntax_Error,
              "a repeat of an optional was accepted");
      Assert (Refusal ("root ::= (ws)*" & ASCII.LF & "ws ::= [ ]*")
                = E.Grammar_Syntax_Error,
              "a repeat of a rule that can match nothing was accepted");
      Assert (Refusal ("root ::= ([^\n]* ""\n""?)+") = E.Grammar_Syntax_Error,
              "a repeat of a line that may be empty was accepted");
      Assert (Refusal ("root ::= (""a"" ""b""?)* ""c""{2,}") = E.No_Error
              and then Completes ("root ::= (""a"" ""b""?)*", "aaba"),
              "a repeat whose body reads a character was refused");

      --  The bounds. Each is a refusal rather than an allocation.
      --  Nesting past the bound, written whole -- every group closed
      --  round one character -- so that what refuses it is the depth: the
      --  string this was, a run of opening brackets alone, was a syntax
      --  error at any bound, and the refusal it was held to took that too.
      declare
         Opens  : constant String (1 .. G.Max_Rules) := [others => '('];
         Closes : constant String (1 .. G.Max_Rules) := [others => ')'];
      begin
         Assert (Refusal ("root ::= " & Opens & """a""" & Closes)
                   = E.Grammar_Nesting_Too_Deep,
                 "nesting past the bound was not refused as nesting: "
                 & E.Error_Code'Image
                     (Refusal ("root ::= " & Opens & """a""" & Closes)));
         --  And a nesting inside the bound is taken.
         Assert (Refusal ("root ::= ((((""a""))))") = E.No_Error
                 and then Completes ("root ::= ((((""a""))))", "a"),
                 "nesting well inside the bound was refused");
      end;

      --  And more rules than the bound, each named once, wide rather than
      --  deep: refused as too large, not cut short to the rules that fit.
      declare
         Text : Ada.Strings.Unbounded.Unbounded_String :=
           Ada.Strings.Unbounded.To_Unbounded_String ("root ::= r1" & ASCII.LF);
      begin
         for Index in 1 .. G.Max_Rules + 8 loop
            declare
               Name : constant String :=
                 Ada.Strings.Fixed.Trim (Natural'Image (Index), Ada.Strings.Both);
               Next : constant String :=
                 Ada.Strings.Fixed.Trim (Natural'Image (Index + 1),
                                         Ada.Strings.Both);
            begin
               Ada.Strings.Unbounded.Append
                 (Text,
                  "r" & Name & " ::= ""a"" "
                  & (if Index < G.Max_Rules + 8 then "r" & Next else "")
                  & ASCII.LF);
            end;
         end loop;
         Assert (Refusal (Ada.Strings.Unbounded.To_String (Text))
                   = E.Grammar_Too_Large,
                 "more rules than the bound were not refused as too large: "
                 & E.Error_Code'Image
                     (Refusal (Ada.Strings.Unbounded.To_String (Text))));
      end;
   end Refusals_Name_What_Was_Wrong;

   --  A grammar that compiles and still cannot be matched is refused when
   --  it is asked for, not when it is read.
   --
   --  Depth at the point of matching is not depth in the text: a chain of
   --  rules, each with something after the reference, has to remember a
   --  return address for every link, and past a point there is nowhere to
   --  remember it. That is a bound the compiler cannot see, because the
   --  grammar itself is small.
   procedure Matching_Bounds_Are_Reached
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      Links : constant Natural := G.Max_Depth + 8;

      Source : String (1 .. 64 * (Links + 2)) := [others => ' '];
      Used   : Natural := 0;

      procedure Put (Text : String) is
      begin
         Source (Used + 1 .. Used + Text'Length) := Text;
         Used := Used + Text'Length;
      end Put;

      --  A number without the space Ada puts in front of it.
      function Digits_Of (Value : Natural) return String is
         Text : constant String := Natural'Image (Value);
      begin
         return Text (Text'First + 1 .. Text'Last);
      end Digits_Of;

      Item   : G.Compiled;
      State  : G.Matcher;
      Status : E.Error_Info;
   begin
      Put ("root ::= r1" & ASCII.LF);
      for Index in 1 .. Links loop
         Put ("r" & Digits_Of (Index) & " ::= r" & Digits_Of (Index + 1)
              & " ""x""" & ASCII.LF);
      end loop;
      Put ("r" & Digits_Of (Links + 1) & " ::= ""y""");

      G.Compile (Item, Source (1 .. Used), Status);
      Assert (E.Is_Ok (Status),
              "a grammar within every compile-time bound was refused: "
              & E.Error_Code'Image (Status.Code));

      G.Start (Item, State, Status);
      Assert (Status.Code = E.Grammar_Too_Ambiguous,
              "a grammar deeper than the matcher tracks was started: "
              & E.Error_Code'Image (Status.Code));

      G.Close (Item);
   end Matching_Bounds_Are_Reached;

   --  A grammar constrains what may come next, one token's text at a time.
   procedure Matching_Follows_The_Text
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      --  A small JSON-ish grammar, which is what these are usually for.
      Source : constant String :=
        "root ::= object" & ASCII.LF
        & "object ::= ""{"" ws pair (ws "","" ws pair)* ws ""}""" & ASCII.LF
        & "pair ::= string ws "":"" ws value" & ASCII.LF
        & "value ::= string | number | object" & ASCII.LF
        & "string ::= ""\"""" [a-z]* ""\""""" & ASCII.LF
        & "number ::= [0-9]+" & ASCII.LF
        & "ws ::= [ ]*";

      Item   : G.Compiled;
      State  : G.Matcher;
      Status : E.Error_Info;
   begin
      G.Compile (Item, Source, Status);
      Assert (E.Is_Ok (Status),
              "the object grammar did not compile: "
              & E.Error_Code'Image (Status.Code));

      G.Start (Item, State, Status);
      Assert (E.Is_Ok (Status), "the object grammar would not start");

      --  Only one character can begin it, which is the whole point: every
      --  other token of the vocabulary is out of the distribution.
      Assert (G.Accepts (Item, State, "{"), "the opening brace was refused");
      Assert (not G.Accepts (Item, State, "["),
              "a bracket the grammar does not allow was accepted");
      Assert (not G.Accepts (Item, State, "x"),
              "a letter was allowed where a brace was required");
      Assert (not G.Is_Complete (Item, State),
              "an empty text was reported as a complete object");

      --  Fed a piece at a time, as generation feeds it.
      declare
         type Piece_Text is access constant String;

         Pieces : constant array (1 .. 6) of Piece_Text :=
           [new String'("{"), new String'("""ab"""), new String'(":"),
            new String'("12"), new String'(""), new String'("}")];
      begin
         for Piece of Pieces loop
            Assert (G.Accepts (Item, State, Piece.all),
                    "a piece the grammar allows was refused: " & Piece.all);
            G.Advance (Item, State, Piece.all, Status);
            Assert (E.Is_Ok (Status),
                    "advancing over an allowed piece failed: "
                    & E.Error_Code'Image (Status.Code));
         end loop;
      end;

      Assert (G.Is_Complete (Item, State),
              "a complete object was not reported as complete");

      --  And nothing may follow it.
      Assert (not G.Accepts (Item, State, "{"),
              "the grammar allowed a second object after the first");

      G.Close (Item);
   end Matching_Follows_The_Text;

   -----------------------------------------
   -- Schemas_Become_Grammars_That_Hold --
   -----------------------------------------

   --  A JSON schema becomes a grammar that compiles, accepts what the schema
   --  describes, and refuses what it does not.
   --
   --  The grammar is checked by running it rather than by reading it: a
   --  converter that writes plausible text is exactly what a test comparing
   --  strings would pass. Each schema below is compiled and then fed the
   --  answers it should take and the answers it should not.
   --  The same schema as the parameters of a call written in tags, the
   --  way a Qwen3-Coder or MiniCPM call is: a tag per property in schema
   --  order, a required one mandatory and an optional one not, a string as
   --  text up to the next tag, an enum's words bare, an integer as digits,
   --  an object as JSON. What a tag holds is what the schema says and no
   --  more, and a schema that is not an object with properties is refused.
   procedure Schemas_Become_Tag_Grammars
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      package Sch renames Model_Runner.Schema;
      LF : constant Character := ASCII.LF;

      Calc : constant String :=
        "{""type"": ""object"", ""properties"": {"
        & """a"": {""allOf"":[{""type"":""number""},"
        & "{""type"":""integer""}]}, "
        & """op"": {""type"": ""string"", ""enum"": [""+"", ""-""]}, "
        & """note"": {""type"": ""string""}, "
        & """extra"": {""type"": ""object"", ""properties"": "
        & "{""k"": {""type"": ""boolean""}}}}, "
        & """required"": [""a"", ""op""]}";

      procedure Check (Text : String; Wanted : Boolean; Why : String) is
         Room   : String (1 .. Sch.Max_Grammar_Bytes);
         Last   : Natural;
         Status : E.Error_Info;
         Item   : G.Compiled;
         State  : G.Matcher;
         Taken  : Boolean := True;
      begin
         Sch.To_Tag_Grammar
           (Calc, "<parameter=", ">", "</parameter>", Room, Last, Status);
         Assert (E.Is_Ok (Status),
                 "the schema was refused as tags: "
                 & E.Error_Code'Image (Status.Code) & " -- " & Why);
         G.Compile (Item, Room (1 .. Last), Status);
         Assert (E.Is_Ok (Status),
                 "the tag grammar would not compile: "
                 & E.Error_Code'Image (Status.Code) & " -- " & Why);
         G.Start (Item, State, Status);
         Assert (E.Is_Ok (Status),
                 "the matcher would not start: "
                 & E.Error_Code'Image (Status.Code) & " -- " & Why);
         for Index in Text'Range loop
            if not G.Accepts (Item, State, Text (Index .. Index)) then
               Taken := False;
               exit;
            end if;
            --  A refusal is the grammar's, by Accepts or Is_Complete: an
            --  error here was a case that wanted refusing passing on a
            --  fault.
            G.Advance (Item, State, Text (Index .. Index), Status);
            Assert (E.Is_Ok (Status),
                    "advancing over an accepted character failed: "
                    & E.Error_Code'Image (Status.Code) & " -- " & Why);
         end loop;
         if Taken then
            Taken := G.Is_Complete (Item, State);
         end if;
         Assert (Taken = Wanted,
                 (if Wanted then "the tag grammar refused "
                  else "the tag grammar took ")
                 & """" & Text & """: " & Why);
         G.Close (Item);
      end Check;

      Room   : String (1 .. Sch.Max_Grammar_Bytes);
      Last   : Natural;
      Status : E.Error_Info;
   begin
      Check ("<parameter=a>" & LF & "47" & LF & "</parameter>" & LF
             & "<parameter=op>" & LF & "+" & LF & "</parameter>" & LF,
             True, "the two required parameters, values on their own lines");
      Check ("<parameter=a>47</parameter><parameter=op>-</parameter>"
             & "<parameter=note>a line, with a comma</parameter>"
             & "<parameter=extra>{""k"": true}</parameter>",
             True, "every parameter, the object as JSON");
      Check ("<parameter=a>47</parameter>",
             False, "a required parameter missing");
      Check ("<parameter=op>+</parameter><parameter=a>47</parameter>",
             False, "the parameters out of the schema's order");
      Check ("<parameter=a>x</parameter><parameter=op>+</parameter>",
             False, "an integer that is not digits");
      Check ("<parameter=a>1</parameter><parameter=op>*</parameter>",
             False, "an op outside the enum");
      Check ("<parameter=a>1</parameter><parameter=op>""+""</parameter>",
             False, "an enum word quoted as JSON would have it");
      Check ("<parameter/a>1</parameter><parameter=op>+</parameter>",
             False, "a malformed tag");

      Sch.To_Tag_Grammar
        ("{""type"": ""array"", ""items"": {""type"": ""string""}}",
         "<parameter=", ">", "</parameter>", Room, Last, Status);
      Assert (Status.Code = E.Grammar_Schema_Unsupported,
              "parameters that are not an object were accepted as tags");
   end Schemas_Become_Tag_Grammars;

   --  The same schema as a Python call's keyword arguments, as Gemma writes
   --  them: each name=value in the schema's order, a comma after each that
   --  the last may leave off, a string in any of Python's quotes -- three of
   --  them across lines -- a truth as True or False, an enum's choice
   --  quoted, an optional argument left out.
   procedure Schemas_Become_Call_Grammars
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      package Sch renames Model_Runner.Schema;
      LF : constant Character := ASCII.LF;

      Calc : constant String :=
        "{""type"": ""object"", ""properties"": {"
        & """a"": {""allOf"":[{""type"":""number""},"
        & "{""type"":""integer""}]}, "
        & """op"": {""type"": ""string"", ""enum"": [""+"", ""-""]}, "
        & """note"": {""type"": ""string""}, "
        & """loud"": {""type"": ""boolean""}}, "
        & """required"": [""a"", ""op""]}";

      procedure Check (Text : String; Wanted : Boolean; Why : String) is
         Room   : String (1 .. Sch.Max_Grammar_Bytes);
         Last   : Natural;
         Status : E.Error_Info;
         Item   : G.Compiled;
         State  : G.Matcher;
         Taken  : Boolean := True;
      begin
         Sch.To_Call_Grammar (Calc, Room, Last, Status);
         Assert (E.Is_Ok (Status),
                 "the schema was refused as a call: "
                 & E.Error_Code'Image (Status.Code) & " -- " & Why);
         G.Compile (Item, Room (1 .. Last), Status);
         Assert (E.Is_Ok (Status),
                 "the call grammar would not compile: "
                 & E.Error_Code'Image (Status.Code) & " -- " & Why);
         G.Start (Item, State, Status);
         Assert (E.Is_Ok (Status),
                 "the matcher would not start: "
                 & E.Error_Code'Image (Status.Code) & " -- " & Why);
         for Index in Text'Range loop
            if not G.Accepts (Item, State, Text (Index .. Index)) then
               Taken := False;
               exit;
            end if;
            --  A refusal is the grammar's, by Accepts or Is_Complete: an
            --  error here was a case that wanted refusing passing on a
            --  fault.
            G.Advance (Item, State, Text (Index .. Index), Status);
            Assert (E.Is_Ok (Status),
                    "advancing over an accepted character failed: "
                    & E.Error_Code'Image (Status.Code) & " -- " & Why);
         end loop;
         if Taken then
            Taken := G.Is_Complete (Item, State);
         end if;
         Assert (Taken = Wanted,
                 (if Wanted then "the call grammar refused "
                  else "the call grammar took ")
                 & """" & Text & """: " & Why);
         G.Close (Item);
      end Check;
   begin
      Check ("a=47, op=""+""", True, "the two required, no trailing comma");
      Check ("a=47, op=""-"", note='it\'s', loud=True,", True,
             "every argument, single quotes, a truth, a trailing comma");
      Check ("a=1, op=""+"", note=""""""one" & LF & "two""""""", True,
             "a string in three quotes across lines");
      Check ("a=47", False, "a required argument missing");
      Check ("a=1, op=""*""", False, "an op outside the enum");
      Check ("a=1, op=""+"", loud=true", False, "a truth spelled as JSON");
      Check ("op=""+"", a=1", False, "the arguments out of the schema's order");
   end Schemas_Become_Call_Grammars;

   procedure Schemas_Become_Grammars_That_Hold
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      package Sch renames Model_Runner.Schema;

      procedure Check
        (Schema : String;
         Text   : String;
         Wanted : Boolean;
         Why    : String)
      is
         Room   : String (1 .. Sch.Max_Grammar_Bytes);
         Last   : Natural;
         Status : E.Error_Info;

         Item  : G.Compiled;
         State : G.Matcher;

         Taken : Boolean := True;
      begin
         Sch.To_Grammar (Schema, Room, Last, Status);
         Assert (E.Is_Ok (Status),
                 "the schema was refused: "
                 & E.Error_Code'Image (Status.Code) & " -- " & Why);

         G.Compile (Item, Room (1 .. Last), Status);
         Assert (E.Is_Ok (Status),
                 "the grammar a schema produced would not compile: "
                 & E.Error_Code'Image (Status.Code) & " -- " & Why);

         G.Start (Item, State, Status);
         Assert (E.Is_Ok (Status), "the matcher would not start");

         for Index in Text'Range loop
            if not G.Accepts (Item, State, Text (Index .. Index)) then
               Taken := False;
               exit;
            end if;

            --  A refusal is the grammar's, by Accepts or Is_Complete: an
            --  error here was a case that wanted refusing passing on a
            --  fault.
            G.Advance (Item, State, Text (Index .. Index), Status);
            Assert (E.Is_Ok (Status),
                    "advancing over an accepted character failed: "
                    & E.Error_Code'Image (Status.Code) & " -- " & Why);
         end loop;

         if Taken then
            Taken := G.Is_Complete (Item, State);
         end if;

         Assert (Taken = Wanted,
                 (if Wanted then "the grammar refused "
                  else "the grammar took ")
                 & """" & Text & """: " & Why);

         G.Close (Item);
      end Check;

      procedure Refuses (Schema : String; Why : String) is
         Room   : String (1 .. Sch.Max_Grammar_Bytes);
         Last   : Natural;
         Status : E.Error_Info;
      begin
         Sch.To_Grammar (Schema, Room, Last, Status);
         Assert (Status.Code = E.Grammar_Schema_Unsupported,
                 "a schema that cannot be expressed was accepted: " & Why);
      end Refuses;

      procedure Rejects (Schema : String; Why : String) is
         Room   : String (1 .. Sch.Max_Grammar_Bytes);
         Last   : Natural;
         Status : E.Error_Info;
      begin
         Sch.To_Grammar (Schema, Room, Last, Status);
         Assert (Status.Code in E.Grammar_Schema_Unsupported | E.Grammar_Syntax_Error,
                 "an invalid schema was accepted: " & Why);
      end Rejects;

      procedure Tag_Refuses (Schema : String; Why : String) is
         Room   : String (1 .. Sch.Max_Grammar_Bytes);
         Last   : Natural;
         Status : E.Error_Info;
      begin
         Sch.To_Tag_Grammar
           (Schema, "<parameter=", ">", "</parameter>", Room, Last, Status);
         Assert (Status.Code in E.Grammar_Schema_Unsupported | E.Grammar_Syntax_Error,
                 "an invalid tag schema was accepted: " & Why);
      end Tag_Refuses;

      procedure Tag_Accepts (Schema : String; Why : String) is
         Room   : String (1 .. Sch.Max_Grammar_Bytes);
         Last   : Natural;
         Status : E.Error_Info;
      begin
         Sch.To_Tag_Grammar
           (Schema, "<parameter=", ">", "</parameter>", Room, Last, Status);
         Assert (E.Is_Ok (Status), "a supported tag schema was refused: " & Why);
      end Tag_Accepts;

      procedure Call_Accepts (Schema : String; Why : String) is
         Room   : String (1 .. Sch.Max_Grammar_Bytes);
         Last   : Natural;
         Status : E.Error_Info;
      begin
         Sch.To_Call_Grammar (Schema, Room, Last, Status);
         Assert (E.Is_Ok (Status), "a supported call schema was refused: " & Why);
      end Call_Accepts;
   begin
      Check ("{""type"":""integer""}", "-12", True, "an integer");
      Check ("{""type"":""integer""}", "1.5", False, "not an integer");
      Check ("{""type"":""boolean""}", "true", True, "a boolean");
      Check ("{""type"":""boolean""}", "yes", False, "not a boolean");
      Check ("{""type"":""null""}", "null", True, "null");

      --  Strings, and what may not be inside one. A raw control character is
      --  the case worth holding: JSON forbids it, and a set written a
      --  backslash wrong lets it through while excluding letters instead --
      --  which is what the first version of this converter did.
      Check ("{""type"":""string""}", """ab""", True, "a string");
      Check ("{""type"":""string""}", """a" & Character'Val (10) & "b""",
             False, "a newline inside a string");
      Check ("{""type"":""string""}", """a\nb""", True,
             "an escaped newline inside a string");
      Check ("{""type"":""string""}", """a\qb""", False,
             "an escape JSON does not have");

      Check ("{""type"":""object"",""properties"":"
             & "{""a"":{""type"":""integer""},""b"":{""type"":""boolean""}}}",
             "{""a"":1,""b"":true}", True, "an object of two properties");
      Check ("{""type"":""object"",""properties"":"
             & "{""a"":{""type"":""integer""},""b"":{""type"":""boolean""}}}",
             "{""a"":1}", False, "an object missing a property");
      Check ("{""type"":""object"",""properties"":"
             & "{""a"":{""type"":""integer""}}}",
             "{""a"":1,""c"":2}", False, "an object with one too many");
      Check ("{""type"":""object"",""properties"":{""a"":{""type"":""integer""}},"
             & """additionalProperties"":false}",
             "{""a"":1}", True, "an explicitly closed object");
      Check ("{""type"":""object"",""properties"":{""a"":{""type"":""integer""}},"
             & """additionalProperties"":false}",
             "{""a"":1,""extra"":2}", False, "an extra key in an explicitly closed object");
      Refuses ("{""allOf"":[{""type"":""object"",""properties"":{""a"":{""type"":""integer""}},"
               & """additionalProperties"":false},{""type"":""object"",""properties"":{"
               & """b"":{""type"":""integer""}}}]}", "closed allOf members cannot be merged permissively");
      Refuses ("{""type"":""object"",""properties"":{},""additionalProperties"":false,"
               & """anyOf"":[{""type"":""object"",""properties"":{""a"":{""type"":""integer""}}}]}",
               "a closed object constraint cannot be dropped beside anyOf");
      Refuses ("{""$ref"":""#/$defs/value"",""additionalProperties"":false,"
               & """$defs"":{""value"":{""type"":""object"",""properties"":{""a"":{""type"":""integer""}}}}}",
               "a closed object constraint cannot be dropped beside a reference");

      Check ("{""type"":""array"",""items"":{""type"":""integer""}}",
             "[]", True, "an empty array");
      Check ("{""type"":""array"",""items"":{""type"":""integer""}}",
             "[1,2,3]", True, "an array of three");
      Check ("{""type"":""array"",""items"":{""type"":""integer""}}",
             "[1,]", False, "a trailing comma");

      Check ("{""enum"":[""yes"",""no""]}", """yes""", True, "a choice");
      Check ("{""enum"":[""yes"",""no""]}", """maybe""", False,
             "not one of the choices");
      Check ("{""const"":42}", "42", True, "a fixed value");
      Check ("{""const"":42}", "43", False, "not the fixed value");

      Check ("{""type"":""object"",""properties"":{""xs"":"
             & "{""type"":""array"",""items"":{""type"":""integer""}}}}",
             "{""xs"":[1,2]}", True, "an array inside an object");

      --  Required and optional. A property the schema does not require may
      --  be absent; one it does may not; and a schema that says nothing
      --  requires everything, which is the narrow direction.
      Check ("{""type"":""object"",""properties"":"
             & "{""a"":{""type"":""integer""},""b"":{""type"":""integer""}},"
             & """required"":[""a""]}",
             "{""a"":1}", True, "an optional property left out");
      Check ("{""type"":""object"",""properties"":"
             & "{""a"":{""type"":""integer""},""b"":{""type"":""integer""}},"
             & """required"":[""a"",""b""]}",
             "{""a"":1}", False, "a required property left out");
      Check ("{""type"":""object"",""properties"":"
             & "{""a"":{""type"":""integer""},""b"":{""type"":""integer""}}}",
             "{""a"":1}", False,
             "a property left out of a schema that requires nothing by "
             & "saying nothing");

      --  A choice written with JSON's escapes is that text exactly: a quote
      --  inside it, a backslash and an n, each as JSON writes them.
      Check ("{""enum"":[""a\""b""]}", """a\""b""", True,
             "a choice holding an escaped quote");
      Check ("{""enum"":[""a\nb""]}", """a\nb""", True,
             "a choice holding an escaped newline, as JSON writes it");
      Check ("{""enum"":[""a\nb""]}", """a" & Character'Val (10) & "b""", False,
             "a raw line break where the choice says backslash and n");
      Check ("{""type"":""object"",""properties"":{""k\""q"":{""type"":""integer""}}}",
             "{""k\""q"":1}", True, "a property named with an escaped quote");

      --  Numbers as JSON writes them: no leading zero.
      Check ("{""type"":""integer""}", "007", False, "an integer with leading zeros");
      Check ("{""type"":""integer""}", "0", True, "zero");
      Check ("{""type"":""number""}", "-0.25e10", True, "a number with all its parts");
      Check ("{""type"":""number""}", "01.5", False, "a number with a leading zero");

      --  allOf intersects primitive types. Integer is the narrower part of
      --  number, nesting does not change the result, and incompatible
      --  primitive families are refused rather than approximated.
      Check
        ("{""allOf"":[{""type"":""number""},{""allOf"":"
         & "[{""type"":""integer""}]}]}",
         "-17", True, "nested allOf narrowing number to integer");
      Check
        ("{""allOf"":[{""type"":""number""},{""type"":""integer""}]}",
         "1.5", False, "allOf's integer intersection refusing a fraction");
      Check
        ("{""allOf"":[{""type"":""object"",""properties"":{""a"":"
         & "{""type"":""integer""}}},{""type"":""object"",""properties"":{""b"":"
         & "{""type"":""boolean""}}}]}",
         "{""a"":7,""b"":true}", True, "allOf merging object properties");
      Check
        ("{""anyOf"":[{""type"":""integer""},{""type"":""string""}]}",
         """word""", True, "anyOf taking its string alternative");
      Check
        ("{""oneOf"":[{""type"":""integer""},{""type"":""boolean""}]}",
         "false", True, "oneOf over provably disjoint alternatives");
      Check
        ("{""oneOf"":[{""type"":""object"",""properties"":{"
         & """kind"":{""const"":""a""},""n"":{""type"":""integer""}}},"
         & "{""type"":""object"",""properties"":{""kind"":{""const"":""b""},"
         & """s"":{""type"":""string""}}}]}",
         "{""kind"":""b"",""s"":""ok""}", True,
         "oneOf objects separated by a const discriminator");
      Check
        ("{""$defs"":{""count"":{""type"":""integer""}},"
         & """$ref"":""#/$defs/count""}",
         "42", True, "a document-local definition reference");
      Check
        ("{""$defs"":{""a/b"":{""type"":""boolean""}},"
         & """$ref"":""#/$defs/a~1b""}",
         "true", True, "an escaped JSON pointer component");
      Refuses
        ("{""allOf"":[{""type"":""string""},{""type"":""boolean""}]}",
         "incompatible types");
      Refuses
        ("{""oneOf"":[{""type"":""number""},{""type"":""integer""}]}",
         "overlapping oneOf alternatives");

      --  And whitespace bounded, as llama.cpp's converter bounds it: an
      --  indent of twenty, not of every token the model has left.
      Check ("{""type"":""array"",""items"":{""type"":""integer""}}",
             "[1," & Character'Val (10) & "  2]", True, "a line break and an indent");
      Check ("{""type"":""array"",""items"":{""type"":""integer""}}",
             "[1," & [1 .. 40 => ' '] & "2]", False, "forty spaces between items");

      --  And what it will not pretend to express.
      Refuses ("{""type"":""object"",""properties"":"
               & "{""a"":{""type"":""integer""}},""required"":[]}",
               "an optional first property");
      Refuses ("{""type"":""object"",""properties"":{""a"":"
               & "{""type"":""integer""}},""additionalProperties"":true}",
               "additionalProperties");
      Refuses ("{""type"":""integer"",""minimum"":3}", "minimum");
      Refuses ("{""type"":""object""}", "an object with no properties");

      --  Refusal paths are part of the converter's contract: it must reject
      --  constraints it cannot preserve instead of silently weakening them.
      Refuses ("{""$ref"":""https://example.invalid/schema""}", "a non-local reference");
      Refuses ("{""$ref"":""#//x""}", "an empty reference component");
      Refuses ("{""$ref"":""#/$defs/a~2b"",""$defs"":{""a~2b"":{""type"":""integer""}}}",
               "an invalid reference escape");
      Refuses ("{""$ref"":""#/$defs/missing"",""$defs"":{}}", "an unresolved reference");
      Refuses ("{""$ref"":""#/$defs/x"",""type"":""integer"",""$defs"":{""x"":{""type"":""integer""}}}",
               "a reference with a shape-bearing sibling");
      Refuses ("{""allOf"":[{""enum"":[1]}]}", "a non-plain allOf member");
      Refuses ("{""allOf"":[{""type"":""date""}]}", "an unknown allOf primitive");
      Refuses ("{""allOf"":[]}", "an empty primitive allOf");
      Refuses ("{""allOf"":[{""type"":""object"",""properties"":{""a"":{""type"":""integer""}}},"
               & "{""type"":""integer""}]}", "an object allOf with an incompatible member");
      Refuses ("{""allOf"":[{""type"":""object"",""properties"":{""a"":{""type"":""integer""}}},"
               & "{""type"":""object"",""properties"":{""a"":{""type"":""string""}}}]}",
               "conflicting allOf property schemas");
      Refuses ("{""allOf"":[{""type"":""object"",""properties"":{""a"":{""type"":""integer""}},"
               & """required"":[]}]}", "an allOf object with only optional properties");
      Refuses ("{""allOf"":[{""type"":""object"",""properties"":{}}]}",
               "an allOf object without properties");
      Refuses ("{""type"":""object"",""properties"":{""a"":{""type"":""integer""}},"
               & """required"":[""missing""]}", "a required property not described");
      Refuses ("{""type"":""array""}", "an array without items");
      Refuses ("{""oneOf"":[{""type"":""object"",""properties"":{""a"":{""type"":""integer""}}},"
               & "{""type"":""object"",""properties"":{""b"":{""type"":""integer""}}}]}",
               "object alternatives that may overlap");

      Rejects ("{""$ref"":1}", "a non-string reference");
      Rejects ("{""allOf"":{}}", "an allOf that is not an array");
      Rejects ("{""allOf"":[1]}", "a scalar allOf member");
      Rejects ("{""anyOf"":{}}", "an anyOf that is not an array");
      Rejects ("{""anyOf"":[]}", "an empty anyOf");
      Rejects ("{""anyOf"":[1]}", "a scalar anyOf member");
      Rejects ("{""enum"":{}}", "an enum that is not an array");
      Rejects ("{""enum"":[]}", "an empty enum");
      Rejects ("{""type"":""object"",""properties"":[]}", "properties that are not an object");

      Tag_Refuses
        ("{""type"":""object"",""properties"":{""x"":{""const"":1}}}",
         "a const in a tag");
      Tag_Refuses
        ("{""type"":""object"",""properties"":{""x"":{""description"":""missing shape""}}}",
         "a tag value with no type or enum");
      Tag_Refuses
        ("{""anyOf"":[{""type"":""object"",""properties"":{}}],""type"":""object""}",
         "tag anyOf with schema siblings");
      Tag_Refuses ("{""anyOf"":{}}", "tag anyOf that is not an array");
      Tag_Refuses ("{""anyOf"":[]}", "empty tag anyOf");
      Tag_Refuses ("{""anyOf"":[1]}", "scalar tag anyOf member");
      Tag_Accepts
        ("{""type"":""object"",""properties"":{""choice"":{""enum"":[""a\""b"",""a\\b""]}}}",
         "escaped enum choices in tags");
      Call_Accepts
        ("{""type"":""object"",""properties"":{""fixed"":{""const"":""yes""}}}",
         "a const keyword argument");

      Refuses ("{""type"":""date""}", "an unknown plain type");
      Refuses ("{""$ref"":""#""}", "a self reference that nests forever");
      Rejects ("", "an empty schema");
      Rejects ("{""type"":""string}", "an unterminated string");
      Rejects ("{""const"":{", "an unbalanced const value");
      Rejects ("{""type"":""object"",""properties"":{a:{""type"":""integer""}}}",
               "an unquoted property name");
      Rejects ("{""type"":""object"",""properties"":{""a"" {""type"":""integer""}}}",
               "a property without a colon");
      Rejects ("{""type"":""object"",""properties"":{""a"":}}", "a property without a value");
      Refuses ("{""type"":""object"",""properties"":{""a"":{""type"":""integer""}},"
               & """required"":[""a"",""missing""]}", "a later required property not described");
      Refuses ("{""type"":""object"",""properties"":{},"
               & """allOf"":[]}", "an empty object allOf");
      Check ("{""allOf"":[{""type"":""string""},{""type"":""string""}]}",
             """word""", True, "an allOf string");
      Check ("{""allOf"":[{""type"":""number""},{""type"":""number""}]}",
             "1.5", True, "an allOf number");
      Check ("{""allOf"":[{""type"":""boolean""},{""type"":""boolean""}]}",
             "false", True, "an allOf boolean");
      Check ("{""allOf"":[{""type"":""null""},{""type"":""null""}]}",
             "null", True, "an allOf null");
      Check ("{""allOf"":[{""type"":""object"",""properties"":{""a"":{""type"":""integer""}}},"
             & "{""type"":""object"",""properties"":{""a"":{""type"":""integer""}},"
             & """required"":[""a""]}]}",
             "{""a"":1}", True, "duplicate allOf properties merge their required flag");
      Check ("{""allOf"":[{""type"":""object"",""properties"":{"
             & """a"":{""type"":""integer""},""b"":{""type"":""string""}},"
             & """required"":[""a""]}]}",
             "{""a"":1}", True, "an optional allOf property is emitted after a required one");
      Check ("{""oneOf"":[{""const"":1},{""const"":2}]}", "2", True,
             "oneOf alternatives separated by direct constants");
      Check ("{""anyOf"":[{""type"":""object"",""properties"":{""a"":{""type"":""integer""}}},"
             & "{""type"":""string""}]}", """x""", True,
             "anyOf records a non-plain object alternative");
      Check ("{""type"":""object"",""properties"":{""base"":{""type"":""integer""}},"
             & """allOf"":[{""type"":""object"",""properties"":{""extra"":{""type"":""string""}}}]}",
             "{""base"":1,""extra"":""x""}", True,
             "an object with direct properties and an allOf member");
      Check ("{""oneOf"":["
             & "{""type"":""object"",""properties"":{""n"":{""type"":""integer""},"
             & """kind"":{""const"":""a""}}},"
             & "{""type"":""object"",""properties"":{""n"":{""type"":""integer""},"
             & """kind"":{""const"":""b""}}}]}",
             "{""n"":1,""kind"":""b""}", True,
             "a discriminator reached after another property still proves exclusivity");

      Tag_Refuses ("{""type"":""object""}", "a tag object without properties");
      Tag_Refuses
        ("{""type"":""object"",""properties"":{""x"":{""enum"":{}}}}",
         "a tag enum that is not an array");
      Tag_Refuses
        ("{""type"":""object"",""properties"":{""x"":{""enum"":[]}}}",
         "an empty tag enum");
      Tag_Refuses
        ("{""type"":""object"",""properties"":[]}",
         "tag properties that are not an object");
      Tag_Refuses
        ("{""type"":""object"",""properties"":{""x"" {""type"":""integer""}}}",
         "a tag property without a colon");
      Tag_Refuses
        ("{""type"":""object"",""properties"":{""x"":}}",
         "a tag property without a value");

      declare
         use Ada.Strings.Unbounded;
         Many : Unbounded_String := To_Unbounded_String ("{""anyOf"":[");
      begin
         for Index in 1 .. 65 loop
            Append (Many, (if Index = 1 then "" else ",") & "{""type"":""integer""}");
         end loop;
         Append (Many, "]}");
         Refuses (To_String (Many), "more alternatives than the converter can hold");
      end;

      declare
         use Ada.Strings.Unbounded;
         Many : Unbounded_String :=
           To_Unbounded_String ("{""allOf"":[{""type"":""object"",""properties"":{");
      begin
         for Index in 1 .. 257 loop
            Append
              (Many, (if Index = 1 then "" else ",") & """p"
               & Ada.Strings.Fixed.Trim (Natural'Image (Index), Ada.Strings.Both)
               & """:{""type"":""integer""}");
         end loop;
         Append (Many, "}}]}");
         Refuses (To_String (Many), "more allOf properties than the converter can hold");
      end;

      declare
         use Ada.Strings.Unbounded;
         Deep : Unbounded_String := To_Unbounded_String ("{""type"":""integer""}");
      begin
         for Level in 1 .. 40 loop
            Deep := To_Unbounded_String ("{""allOf"":[" & To_String (Deep) & "]}");
         end loop;
         Refuses (To_String (Deep), "a deeply nested primitive allOf");
      end;

      declare
         use Ada.Strings.Unbounded;
         Deep : Unbounded_String :=
           To_Unbounded_String
             ("{""type"":""object"",""properties"":{""x"":{""type"":""integer""}}}");
      begin
         for Level in 1 .. 40 loop
            Deep := To_Unbounded_String ("{""anyOf"":[" & To_String (Deep) & "]}");
         end loop;
         Tag_Refuses (To_String (Deep), "deeply nested tag alternatives");
      end;

      declare
         Tiny   : String (1 .. 16);
         Last   : Natural;
         Status : E.Error_Info;
      begin
         Sch.To_Grammar ("{""type"":""integer""}", Tiny, Last, Status);
         Assert (Status.Code = E.Grammar_Too_Large,
                 "a grammar that did not fit its output buffer was not bounded");
      end;
   end Schemas_Become_Grammars_That_Hold;

   overriding procedure Register_Tests (T : in out Case_Type) is
      use AUnit.Test_Cases.Registration;
   begin
      Register_Routine
        (T, Schemas_Become_Tag_Grammars'Access,
         "a JSON schema becomes the tag shape of a call's parameters, each "
         & "in its tag in order, holding what the schema says and no more");
      Register_Routine
        (T, Schemas_Become_Call_Grammars'Access,
         "a JSON schema becomes a Python call's keyword arguments, in order, "
         & "Python's quotes and truths, holding what the schema says");
      Register_Routine
        (T, Schemas_Become_Grammars_That_Hold'Access,
         "a JSON schema becomes a grammar that takes what the schema "
         & "describes and refuses what it does not");
      Register_Routine
        (T, Notation_Means_What_It_Says'Access,
         "each construct of the notation means what it says");
      Register_Routine
        (T, Refusals_Name_What_Was_Wrong'Access,
         "a grammar this build cannot read is refused by name");
      Register_Routine
        (T, Matching_Bounds_Are_Reached'Access,
         "a grammar that compiles and cannot be matched is refused when it "
         & "is asked for");
      Register_Routine
        (T, Matching_Follows_The_Text'Access,
         "a grammar constrains what may come next, one text at a time");
   end Register_Tests;

end Tests.Grammar_Cases;
