with Ada.Unchecked_Deallocation;

with Model_Runner.Schema;

package body Model_Runner.Tools.Constraint is

   package E renames Model_Runner.Errors;

   --  A grammar with no calls in it: the model was offered nothing, so its
   --  reply is prose and nothing follows it -- any prose: it was held from
   --  every "</", and an answer could close no HTML tag it opened.
   Prose_Only : constant String := "root ::= [^\x00]*" & ASCII.LF;

   --  Any text at all: where a form cannot be shaped, a reply that is not
   --  held to it, rather than one held away from its own calls.
   Free_Text : constant String := "root ::= [^\x00]*" & ASCII.LF;

   --  A general JSON value and the space between its tokens, which every
   --  loose grammar with JSON arguments leans on. The quote and backslash
   --  are written as \x22 and \x5C throughout, to spare a reader counting
   --  backslashes through two layers of quoting.
   Loose_Values : constant String :=
     "value ::= object | array | string | number | ""true"" | ""false"" "
       & "| ""null""" & ASCII.LF &
     "object ::= ""{"" ws ( member ( ws "","" ws member )* )? ws ""}""" &
       ASCII.LF &
     "member ::= string ws "":"" ws value" & ASCII.LF &
     "array ::= ""["" ws ( value ( ws "","" ws value )* )? ws ""]""" &
       ASCII.LF &
     "string ::= ""\x22"" char* ""\x22""" & ASCII.LF &
     "char ::= [^\x22\x5C] | escaped" & ASCII.LF &
     "escaped ::= ""\x5C"" ( ""\x22"" | ""\x5C"" | ""/"" | ""b"" | ""f"" "
       & "| ""n"" | ""r"" | ""t"" | uesc )" & ASCII.LF &
     "uesc ::= ""u"" hex hex hex hex" & ASCII.LF &
     "hex ::= [0-9a-fA-F]" & ASCII.LF &
     "number ::= ""-""? intp fracp? expp?" & ASCII.LF &
     "intp ::= ""0"" | [1-9] [0-9]*" & ASCII.LF &
     "fracp ::= ""."" [0-9]+" & ASCII.LF &
     "expp ::= [eE] [+-]? [0-9]+" & ASCII.LF &
     "ws ::= [ \x09\x0A\x0D]*" & ASCII.LF;

   --  The loose grammar's call in the JSON envelope: a general JSON value
   --  for the arguments, with the one hole -- the name rule -- filled from
   --  the tools offered. This is the fallback, used when a tool's argument
   --  schema cannot be turned into a grammar of its own; it still
   --  guarantees a readable call naming a tool on offer, only without
   --  pinning the argument shape.
   Loose_Envelope : constant String :=
     "call ::= ""<tool_call>"" ws obj ws ""</tool_call>""" & ASCII.LF &
     "obj ::= ""{"" ws ""\x22name\x22"" ws "":"" ws name ws "","" ws "
       & """\x22arguments\x22"" ws "":"" ws value ws ""}""" & ASCII.LF;

   --  What opens a call in each syntax, as the grammar writes it: what a
   --  reply's prose may not hold. Everything else it may: refused every "<"
   --  followed by t, f or /, a reply could hold no <table>, no </div> and
   --  no List<typename> beside its calls.
   function Opener (Syntax : Call_Syntax) return String
   is (case Syntax is
         when Function_XML => "<function name=""",
         when Mistral_Call => Mistral_Calls,
         when DeepSeek_Fenced | DeepSeek_Plain => DeepSeek_Calls_Begin,
         when others => "<tool_call>");

   --  MiniCPM's prose holds no JSON envelope either: a model offered the
   --  element form is not let drift into the envelope, which its reader
   --  would not take for a call.
   function Prose_Rule (Syntax : Call_Syntax) return String
   is (Model_Runner.Grammar.Excluding
         ("prose",
          Opener (Syntax)
          & (if Syntax = Function_XML then ASCII.LF & "<tool_call>" else "")));

   --  Whether a syntax's arguments are a JSON object after a marked name,
   --  rather than in the JSON envelope or in tags.
   function Marked_JSON (Syntax : Call_Syntax) return Boolean
   is (Syntax in Mistral_Call | DeepSeek_Fenced | DeepSeek_Plain);

   --  How a run of calls is written: Mistral's each opened by its own
   --  marker and nothing between them, DeepSeek's inside the calls'
   --  envelope, the rest one after another with space between.
   --  At most as many as one reply's are read (Max_Calls): a reply of
   --  more had none of them run, and GSQ-RCO Qwen4 wrote sixty-five,
   --  fifty-nine of them the same read, until the work's time ran out.
   Most_More  : constant String := Natural'Image (Max_Calls - 1);
   More_Calls : constant String := "{0," & Most_More (2 .. Most_More'Last) & "}";

   function Calls_Rule (Syntax : Call_Syntax) return String
   is (case Syntax is
         when Mistral_Call => "calls ::= call ( call )" & More_Calls & ASCII.LF,
         when DeepSeek_Fenced | DeepSeek_Plain =>
           "calls ::= """ & DeepSeek_Calls_Begin & """ ws call ( ws call )" & More_Calls & " ws """
           & DeepSeek_Calls_End & """" & ASCII.LF,
         when others => "calls ::= call ( ws call )" & More_Calls & ASCII.LF);

   --  One call in a marked JSON syntax, the name and the arguments the
   --  grammar fragments given: as Mistral writes it, [TOOL_CALLS]name[ARGS]
   --  and the object; as DeepSeek R1 and V3 write it, the call's marker,
   --  "function", the separator, the name on its own line and the object
   --  in a ```json fence; as V3.1 writes it, the name, the separator and
   --  the object.
   function Marked_Call (Syntax : Call_Syntax; Name, Args : String) return String
   is (case Syntax is
         when Mistral_Call =>
           """" & Mistral_Calls & """ " & Name & " """ & Mistral_Args & """ "
           & Args,
         when DeepSeek_Fenced =>
           """" & DeepSeek_Call_Begin & "function" & DeepSeek_Sep & """ "
           & Name & " ""\x0A```json\x0A"" " & Args & " ws ""```"" ws """
           & DeepSeek_Call_End & """",
         when others =>
           """" & DeepSeek_Call_Begin & """ " & Name & " """ & DeepSeek_Sep
           & """ " & Args & " """ & DeepSeek_Call_End & """");

   type Text_Access is access String;
   procedure Free is new Ada.Unchecked_Deallocation (String, Text_Access);

   --  A small decimal image, no leading space.
   function Image (Value : Positive) return String is
      Raw : constant String := Positive'Image (Value);
   begin
      return Raw (Raw'First + 1 .. Raw'Last);
   end Image;

   --  The index just past a JSON string whose opening quote is at Index.
   function After_String (Text : String; Index : Positive) return Positive is
      I : Natural := Index + 1;
   begin
      while I <= Text'Last loop
         if Text (I) = '\' then
            I := I + 2;
         elsif Text (I) = '"' then
            return I + 1;
         else
            I := I + 1;
         end if;
      end loop;
      return Text'Last + 1;
   end After_String;

   --  The "parameters" object of a tool definition: the slice from its
   --  opening brace to its closing one. Found is false when the definition
   --  names no parameters object -- a tool without arguments, or one this
   --  cannot read -- and the caller then falls back to the loose grammar.
   procedure Parameters_Of
     (Def   : String;
      First : out Natural;
      Last  : out Natural;
      Found : out Boolean)
   is
      Key : constant String := """parameters""";
      I   : Natural := Def'First;

      function White (C : Character) return Boolean
      is (C in ' ' | ASCII.HT | ASCII.LF | ASCII.CR);
   begin
      First := 0;
      Last  := 0;
      Found := False;

      while I + Key'Length - 1 <= Def'Last loop
         if Def (I .. I + Key'Length - 1) = Key then
            declare
               J : Natural := I + Key'Length;
            begin
               while J <= Def'Last and then White (Def (J)) loop
                  J := J + 1;
               end loop;
               if J <= Def'Last and then Def (J) = ':' then
                  J := J + 1;
                  while J <= Def'Last and then White (Def (J)) loop
                     J := J + 1;
                  end loop;
                  if J <= Def'Last and then Def (J) = '{' then
                     First := J;
                     declare
                        Depth : Natural := 0;
                     begin
                        while J <= Def'Last loop
                           case Def (J) is
                              when '"' =>
                                 J := After_String (Def, J);
                              when '{' =>
                                 Depth := Depth + 1;
                                 J := J + 1;
                              when '}' =>
                                 Depth := Depth - 1;
                                 J := J + 1;
                                 if Depth = 0 then
                                    Last  := J - 1;
                                    Found := True;
                                    return;
                                 end if;
                              when others =>
                                 J := J + 1;
                           end case;
                        end loop;
                     end;
                     return;   --  unbalanced; leave Found false
                  end if;
               end if;
            end;
         end if;
         I := I + 1;
      end loop;
   end Parameters_Of;

   ---------------------------------------------------------------------------
   --  Building the two grammars
   ---------------------------------------------------------------------------

   --  Append into a bounded buffer, noting an overflow rather than raising.
   type Builder is record
      Room : Text_Access;
      Used : Natural := 0;
      Full : Boolean := False;
   end record;

   procedure Put (B : in out Builder; Text : String) is
   begin
      if B.Full or else B.Used + Text'Length > B.Room'Length then
         B.Full := True;
         return;
      end if;
      B.Room (B.Room'First + B.Used .. B.Room'First + B.Used + Text'Length - 1)
        := Text;
      B.Used := B.Used + Text'Length;
   end Put;

   --  The shape of a call in each syntax: what opens it, what follows the
   --  name, what closes it, and the three spellings that make a parameter's
   --  tag. The JSON envelope has no tag spellings; its arguments are JSON.
   type Spelling is record
      Opens   : access constant String;
      Named   : access constant String;
      Closes  : access constant String;
      Before  : access constant String;
      After   : access constant String;
      Close   : access constant String;
   end record;

   Qwen_Opens  : aliased constant String := "<tool_call>"" ws ""<function=";
   Qwen_Named  : aliased constant String := ">";
   Qwen_Closes : aliased constant String :=
     "</function>"" ws ""</tool_call>";
   Qwen_Before : aliased constant String := "<parameter=";
   Qwen_After  : aliased constant String := ">";
   Qwen_Close  : aliased constant String := "</parameter>";

   Func_Opens  : aliased constant String := "<function name=\x22";
   Func_Named  : aliased constant String := "\x22>";
   Func_Closes : aliased constant String := "</function>";
   Func_Before : aliased constant String := "<param name=\x22";
   Func_After  : aliased constant String := "\x22>";
   Func_Close  : aliased constant String := "</param>";

   Qwen_Spelling : constant Spelling :=
     (Qwen_Opens'Access, Qwen_Named'Access, Qwen_Closes'Access,
      Qwen_Before'Access, Qwen_After'Access, Qwen_Close'Access);
   Func_Spelling : constant Spelling :=
     (Func_Opens'Access, Func_Named'Access, Func_Closes'Access,
      Func_Before'Access, Func_After'Access, Func_Close'Access);

   function In_Tags (Syntax : Call_Syntax) return Boolean
   is (Syntax in Qwen_XML | Function_XML);

   function Spelled (Syntax : Call_Syntax) return Spelling
   is (if Syntax = Qwen_XML then Qwen_Spelling else Func_Spelling);

   --  What may stand ahead of a reply in a tag syntax: the families that
   --  write one reason in a <think> block, whose opening '<' the prose rule
   --  refuses -- a '<' followed by t, f or / is where a tag may begin, and
   --  any other is text: "A < B" in reasoning is reasoning, not a call.
   --  Admitted once, at the start, closed before anything else; a reply
   --  with no reasoning writes none.
   --  Its opening tag is optional: a template whose generation prompt ends
   --  "<think>" -- Qwen3.5's, whenever thinking is not turned off -- has
   --  the reply begin inside the block, and the reply's first tag is the
   --  one that closes it. Refused that, a reasoning model never left its
   --  reasoning: it wrote fences for "</think>" and was forced into a call
   --  by the first '<' it wrote.
   --  Its body any reasoning but the close: held from every "</" once, it
   --  could close no tag it quoted.
   --  Where calls are all a reply may be, the opening tag is not optional:
   --  with it so, any prose that closed a think block was a reply's start,
   --  and Steelman, held from writing its report, wrote it as reasoning it
   --  never closed, to its token limit -- 965 s for an edit against 71.
   function Think_Rule (Opened : Boolean := False) return String
   is ("think ::= ""<think>""" & (if Opened then "" else "?")
       & " think_body ""</think>"" ws" & ASCII.LF
       & Model_Runner.Grammar.Excluding ("think_body", "</think>"));

   --  The loose grammar for a tag syntax: the envelope around parameters
   --  named freely, each holding text. Names still constrained to the
   --  tools offered. The spellings of the tags are filled in per syntax.
   procedure Put_Loose_Tags
     (B : in out Builder; Sp : Spelling; Syntax : Call_Syntax) is
   begin
      Put (B, "root ::= think? prose ( calls ws )?" & ASCII.LF);
      Put (B, Think_Rule);
      Put (B, Prose_Rule (Syntax));
      Put (B, "calls ::= call ( ws call )" & More_Calls & ASCII.LF);
      Put (B, "call ::= """ & Sp.Opens.all & """ name """ & Sp.Named.all
              & """ ws params """ & Sp.Closes.all & """" & ASCII.LF);
      Put (B, "params ::= ( """ & Sp.Before.all & """ pname """
              & Sp.After.all & """ text """ & Sp.Close.all & """ ws )*"
              & ASCII.LF);
      Put (B, "pname ::= [A-Za-z_] [A-Za-z0-9_.-]*" & ASCII.LF);
      --  A value is anything up to its own close.
      Put (B, Model_Runner.Grammar.Excluding ("text", Sp.Close.all));
      Put (B, "ws ::= [ \x09\x0A\x0D]*" & ASCII.LF);
   end Put_Loose_Tags;

   --  The loose grammar (§a): envelope + general JSON arguments, names
   --  constrained to those offered.
   procedure Build_Loose
     (Offered : Definitions; B : in out Builder; Syntax : Call_Syntax) is
   begin
      if In_Tags (Syntax) then
         Put_Loose_Tags (B, Spelled (Syntax), Syntax);
      else
         Put (B, "root ::= think? prose ( calls ws )?" & ASCII.LF);
         Put (B, Think_Rule);
         Put (B, Prose_Rule (Syntax));
         Put (B, Calls_Rule (Syntax));
         if Marked_JSON (Syntax) then
            Put (B, "call ::= " & Marked_Call (Syntax, "name", "value")
                 & ASCII.LF);
         else
            Put (B, Loose_Envelope);
         end if;
         Put (B, Loose_Values);
      end if;
      --  The names, quoted as JSON has them in the envelope and bare in a
      --  tag or after a marker.
      Put (B, "name ::= ");
      for Index in 1 .. Count (Offered) loop
         if Index > 1 then
            Put (B, " | ");
         end if;
         if In_Tags (Syntax) or else Marked_JSON (Syntax) then
            Put (B, """" & Tool_Name (Offered, Index) & """");
         else
            Put (B, """\x22" & Tool_Name (Offered, Index) & "\x22""");
         end if;
      end loop;
      Put (B, "" & ASCII.LF);
   end Build_Loose;

   --  The tight grammar (§b): each offered tool paired with a grammar for
   --  its own argument schema, so a call names a tool and its arguments
   --  match that tool's parameters. Ok is false when any tool's schema
   --  cannot be read or turned into a grammar, and the caller then builds
   --  the loose grammar instead.
   --  Given a Schema.To_Grammar output filling Text, the slice of its first
   --  line that follows "root ::= " -- the body every helper below leans on.
   --  Found is false when the output is not shaped "root ::= <body>".
   procedure Schema_Body
     (Text  : String;
      First : out Natural;
      Last  : out Natural;
      Found : out Boolean)
   is
      Head       : constant String := "root ::= ";
      Break      : Natural := Text'First;
      Body_First : constant Natural := Text'First + Head'Length;
   begin
      First := 0;
      Last  := 0;
      Found := False;
      while Break <= Text'Last and then Text (Break) /= ASCII.LF loop
         Break := Break + 1;
      end loop;
      if Break - 1 < Body_First
        or else Text'Length < Head'Length
        or else Text (Text'First .. Body_First - 1) /= Head
      then
         return;
      end if;
      First := Body_First;
      Last  := Break - 1;
      Found := True;
   end Schema_Body;

   procedure Build_Tight
     (Offered       : Definitions;
      Answer_Schema : String;
      Scratch       : Text_Access;
      B             : in out Builder;
      Ok            : out Boolean;
      Syntax        : Call_Syntax;
      Call_Required : Boolean := False)
   is
      Count_Of     : constant Natural := Count (Offered);
      Typed_Answer : constant Boolean := Answer_Schema /= "";
      Tags         : constant Boolean := In_Tags (Syntax);
      Sp           : constant Spelling := Spelled (Syntax);
   begin
      Ok := True;

      --  Note: ws is not defined here. Each tool's schema grammar defines
      --  it (Model_Runner.Schema emits a shared ws rule), and those helpers
      --  are emitted once below; defining it here too would be a duplicate
      --  rule and refuse the grammar.
      if Call_Required then
         --  One call and nothing else: a step that must act. Its answer is
         --  read before the next, unheld, step: Steelman-14B, let write
         --  calls on, wrote run_checks, read_file and record_observation
         --  after its one write_file -- 8 KB of them -- to its token limit,
         --  never pausing for an answer. The call ends in the space after
         --  it, the newline it writes after "</tool_call>" taken as the end.
         Put (B, "root ::= think? call ws" & ASCII.LF);
      elsif Typed_Answer then
         --  A reply is a call or the answer, in the shape asked for -- no
         --  free prose. The answer rule is defined after the tools, from the
         --  same shared helpers.
         Put (B, "root ::= think? ( ( calls ws ) | answer )" & ASCII.LF);
      else
         Put (B, "root ::= think? prose ( calls ws )?" & ASCII.LF);
         Put (B, Prose_Rule (Syntax));
      end if;
      Put (B, Think_Rule (Opened => Call_Required));
      Put (B, Calls_Rule (Syntax));

      Put (B, "call ::= ");
      for Index in 1 .. Count_Of loop
         if Index > 1 then
            Put (B, " | ");
         end if;
         Put (B, "call_" & Image (Index));
      end loop;
      Put (B, "" & ASCII.LF);

      for Index in 1 .. Count_Of loop
         declare
            Def         : constant String := Definition (Offered, Index);
            First, Last : Natural;
            Present     : Boolean;
         begin
            Parameters_Of (Def, First, Last, Present);
            if not Present then
               Ok := False;
               return;
            end if;

            declare
               Grammar_Last : Natural;
               St           : E.Error_Info;
            begin
               if Tags then
                  Model_Runner.Schema.To_Tag_Grammar
                    (Def (First .. Last),
                     Sp.Before.all, Sp.After.all, Sp.Close.all,
                     Scratch.all, Grammar_Last, St);
               else
                  Model_Runner.Schema.To_Grammar
                    (Def (First .. Last), Scratch.all, Grammar_Last, St);
               end if;
               if E.Is_Error (St) or else Grammar_Last = 0 then
                  Ok := False;
                  return;
               end if;

               --  The schema grammar is "root ::= <body>" on the first line
               --  and its shared helper rules (str, num, int, ...) after it.
               --  Rename root to this tool's args rule and keep the body; the
               --  helpers are identical for every schema and are emitted once
               --  below, from the last tool read.
               declare
                  Text : String renames Scratch.all (1 .. Grammar_Last);
                  Break : Natural := Text'First;
               begin
                  while Break <= Text'Last
                    and then Text (Break) /= ASCII.LF
                  loop
                     Break := Break + 1;
                  end loop;

                  --  The body follows "root ::= ".
                  declare
                     Head : constant String := "root ::= ";
                     Body_First : constant Natural := Text'First + Head'Length;
                  begin
                     if Break - 1 < Body_First
                       or else Text (Text'First .. Body_First - 1) /= Head
                     then
                        Ok := False;
                        return;
                     end if;

                     if Tags then
                        Put (B, "call_" & Image (Index)
                             & " ::= """ & Sp.Opens.all
                             & Tool_Name (Offered, Index) & Sp.Named.all
                             & """ ws args_" & Image (Index)
                             & " """ & Sp.Closes.all & """" & ASCII.LF);
                     elsif Marked_JSON (Syntax) then
                        Put (B, "call_" & Image (Index) & " ::= "
                             & Marked_Call
                                 (Syntax,
                                  """" & Tool_Name (Offered, Index) & """",
                                  "args_" & Image (Index))
                             & ASCII.LF);
                     else
                        Put (B, "call_" & Image (Index)
                             & " ::= ""<tool_call>"" ws ""{"" ws "
                             & """\x22name\x22"" ws "":"" ws ""\x22"
                             & Tool_Name (Offered, Index)
                             & "\x22"" ws "","" ws ""\x22arguments\x22"" ws "
                             & """:"" ws args_" & Image (Index)
                             & " ws ""}"" ws ""</tool_call>""" & ASCII.LF);
                     end if;
                     Put (B, "args_" & Image (Index) & " ::= "
                          & Text (Body_First .. Break - 1) & ASCII.LF);

                     --  The shared helpers, once, taken from the last tool.
                     if Index = Count_Of and then Break < Text'Last then
                        Put (B, Text (Break + 1 .. Text'Last));
                     end if;
                  end;
               end;
            end;
         end;
      end loop;

      --  The answer rule, from the answer schema, sharing the helpers the
      --  tools above already emitted. Its own helpers are discarded; only
      --  its body becomes the answer.
      if Typed_Answer then
         declare
            Grammar_Last : Natural;
            St           : E.Error_Info;
         begin
            Model_Runner.Schema.To_Grammar
              (Answer_Schema, Scratch.all, Grammar_Last, St);
            if E.Is_Error (St) or else Grammar_Last = 0 then
               Ok := False;
               return;
            end if;
            declare
               Text        : String renames Scratch.all (1 .. Grammar_Last);
               First, Last : Natural;
               Found       : Boolean;
            begin
               Schema_Body (Text, First, Last, Found);
               if not Found then
                  Ok := False;
                  return;
               end if;
               Put (B, "answer ::= " & Text (First .. Last) & ASCII.LF);
            end;
         end;
      end if;

      if B.Full then
         Ok := False;
      end if;
   end Build_Tight;

   ---------------------
   -- Build_Recipient --
   ---------------------

   --  Functionary's recipient form (§b for ">>>"). A reply is a run of
   --  blocks parted by ">>>"; the first carries none because the generation
   --  prompt ends with one. A block is either the spoken "all" -- free text
   --  up to the next delimiter -- or a named call whose body is the
   --  arguments object, shaped by the tool's own schema. This holds the
   --  model to a recipient the tools offer and to each call's argument
   --  shape, where the reply was admitted whole as prose before.
   procedure Build_Recipient
     (Offered : Definitions;
      Scratch : Text_Access;
      B       : in out Builder;
      Ok      : out Boolean)
   is
      Count_Of : constant Natural := Count (Offered);
   begin
      Ok := True;

      --  A block, then any number of ">>>"-led blocks after it. "all" is
      --  what the model said; spoken text is anything not opening the
      --  three-character delimiter, so a lone ">" or ">>" in prose is kept.
      Put (B, "root ::= block ( "">>>"" block )*" & ASCII.LF);
      Put (B, "block ::= ""all\x0A"" spoken | call" & ASCII.LF);
      Put (B, "spoken ::= ( [^>] | "">"" [^>] | "">>"" [^>] )*" & ASCII.LF);

      Put (B, "call ::= ");
      for Index in 1 .. Count_Of loop
         if Index > 1 then
            Put (B, " | ");
         end if;
         Put (B, "call_" & Image (Index));
      end loop;
      Put (B, "" & ASCII.LF);

      for Index in 1 .. Count_Of loop
         declare
            Def         : constant String := Definition (Offered, Index);
            First, Last : Natural;
            Present     : Boolean;
         begin
            Parameters_Of (Def, First, Last, Present);
            if not Present then
               Ok := False;
               return;
            end if;

            declare
               Grammar_Last : Natural;
               St           : E.Error_Info;
            begin
               Model_Runner.Schema.To_Grammar
                 (Def (First .. Last), Scratch.all, Grammar_Last, St);
               if E.Is_Error (St) or else Grammar_Last = 0 then
                  Ok := False;
                  return;
               end if;

               --  As in Build_Tight: the schema grammar is "root ::= <body>"
               --  and its shared helpers after. Rename root to this tool's
               --  args rule; the helpers (str, num, ws, ...) are identical for
               --  every schema and are emitted once, from the last tool.
               declare
                  Text  : String renames Scratch.all (1 .. Grammar_Last);
                  Break : Natural := Text'First;
               begin
                  while Break <= Text'Last
                    and then Text (Break) /= ASCII.LF
                  loop
                     Break := Break + 1;
                  end loop;

                  declare
                     Head       : constant String := "root ::= ";
                     Body_First : constant Natural := Text'First + Head'Length;
                  begin
                     if Break - 1 < Body_First
                       or else Text (Text'First .. Body_First - 1) /= Head
                     then
                        Ok := False;
                        return;
                     end if;

                     --  A named recipient, a line break, then the arguments
                     --  object: ">>>name\n{...}", the object as the schema
                     --  shapes it. The reader allows space before the object,
                     --  so ws stands between the break and the args.
                     Put (B, "call_" & Image (Index) & " ::= """
                          & Tool_Name (Offered, Index) & "\x0A"" ws args_"
                          & Image (Index) & ASCII.LF);
                     Put (B, "args_" & Image (Index) & " ::= "
                          & Text (Body_First .. Break - 1) & ASCII.LF);

                     if Index = Count_Of and then Break < Text'Last then
                        Put (B, Text (Break + 1 .. Text'Last));
                     end if;
                  end;
               end;
            end;
         end;
      end loop;

      if B.Full then
         Ok := False;
      end if;
   end Build_Recipient;

   ------------------
   -- Build_Python --
   ------------------

   --  Gemma's form: prose, then calls written as Python in ```tool_code
   --  blocks, each call a tool on offer with its keyword arguments shaped
   --  by the tool's schema (Schema.To_Call_Grammar). Prose may hold any
   --  fence but the one that opens a call: the rule spells out every way a
   --  run of backticks can stop being "```tool_code", so code an answer
   --  shows in a fence of its own is still prose, and a reply may end on
   --  any of those prefixes. With an answer schema, a reply is calls or
   --  that answer.
   procedure Build_Python
     (Offered       : Definitions;
      Answer_Schema : String;
      Scratch       : Text_Access;
      B             : in out Builder;
      Ok            : out Boolean)
   is
      Count_Of : constant Natural := Count (Offered);
      Fence    : constant String := "```tool_code";
   begin
      Ok := True;

      if Answer_Schema /= "" then
         Put (B, "root ::= ( calls ws ) | answer" & ASCII.LF);
      else
         Put (B, "root ::= prose ( calls ws )?" & ASCII.LF);
      end if;

      --  "`" [^`], "``" [^`], "```" [^t], "```t" [^o], ... "```tool_cod" [^e].
      Put (B, "prose ::= ( [^`]");
      for Length in 1 .. Fence'Length - 1 loop
         Put (B, " | """ & Fence (1 .. Length) & """ [^"
              & Fence (Length + 1) & "]");
      end loop;
      Put (B, " )* prose_end?" & ASCII.LF);
      Put (B, "prose_end ::= ");
      for Length in 1 .. Fence'Length - 1 loop
         if Length > 1 then
            Put (B, " | ");
         end if;
         Put (B, """" & Fence (1 .. Length) & """");
      end loop;
      Put (B, "" & ASCII.LF);

      Put (B, "calls ::= block ( ws block )*" & ASCII.LF);
      Put (B, "block ::= """ & Fence & "\x0A"" ws call ( ws call )* ws ""```"""
           & ASCII.LF);
      Put (B, "call ::= ");
      for Index in 1 .. Count_Of loop
         if Index > 1 then
            Put (B, " | ");
         end if;
         Put (B, "call_" & Image (Index));
      end loop;
      Put (B, "" & ASCII.LF);

      for Index in 1 .. Count_Of loop
         declare
            Def          : constant String := Definition (Offered, Index);
            First, Last  : Natural;
            Present      : Boolean;
            Grammar_Last : Natural;
            St           : E.Error_Info;
         begin
            Parameters_Of (Def, First, Last, Present);
            if not Present then
               Ok := False;
               return;
            end if;

            Model_Runner.Schema.To_Call_Grammar
              (Def (First .. Last), Scratch.all, Grammar_Last, St);
            if E.Is_Error (St) or else Grammar_Last = 0 then
               Ok := False;
               return;
            end if;

            declare
               Text        : String renames Scratch.all (1 .. Grammar_Last);
               Body_First  : Natural;
               Body_Last   : Natural;
               Found       : Boolean;
            begin
               Schema_Body (Text, Body_First, Body_Last, Found);
               if not Found then
                  Ok := False;
                  return;
               end if;
               Put (B, "call_" & Image (Index) & " ::= """
                    & Tool_Name (Offered, Index) & "("" ws args_"
                    & Image (Index) & " "")""" & ASCII.LF);
               Put (B, "args_" & Image (Index) & " ::= "
                    & Text (Body_First .. Body_Last) & ASCII.LF);

               --  The shared helpers, once, from the last tool.
               if Index = Count_Of and then Body_Last + 1 < Text'Last then
                  Put (B, Text (Body_Last + 2 .. Text'Last));
               end if;
            end;
         end;
      end loop;

      if Answer_Schema /= "" then
         declare
            Grammar_Last : Natural;
            St           : E.Error_Info;
         begin
            Model_Runner.Schema.To_Grammar
              (Answer_Schema, Scratch.all, Grammar_Last, St);
            if E.Is_Error (St) or else Grammar_Last = 0 then
               Ok := False;
               return;
            end if;
            declare
               Text        : String renames Scratch.all (1 .. Grammar_Last);
               First, Last : Natural;
               Found       : Boolean;
            begin
               Schema_Body (Text, First, Last, Found);
               if not Found then
                  Ok := False;
                  return;
               end if;
               Put (B, "answer ::= " & Text (First .. Last) & ASCII.LF);
            end;
         end;
      end if;

      if B.Full then
         Ok := False;
      end if;
   end Build_Python;

   ------------------------
   -- Compile_Call_Grammar --
   ------------------------

   procedure Compile_Call_Grammar
     (Offered       : Model_Runner.Tools.Definitions;
      Into          : in out Model_Runner.Grammar.Compiled;
      Status        : out Model_Runner.Errors.Error_Info;
      Answer_Schema : String := "";
      Syntax        : Model_Runner.Tools.Call_Syntax :=
        Model_Runner.Tools.Tool_Call_JSON;
      Call_Required : Boolean := False)
   is
      Tool_Count : constant Natural := Count (Offered);
   begin
      if Syntax = Model_Runner.Tools.Python_Code and then Tool_Count > 0 then
         --  Gemma's Python calls. A tool whose schema will not compile
         --  leaves the reply free, as Gemma's was before: its reader also
         --  takes the open JSON a Gemma writes now and then.
         declare
            Scratch : Text_Access :=
              new String (1 .. Model_Runner.Schema.Max_Grammar_Bytes);
            Shaped  : Builder :=
              (Room => new String (1 .. 256 * 1024), others => <>);
            Ok      : Boolean;
         begin
            Build_Python (Offered, Answer_Schema, Scratch, Shaped, Ok);
            if Ok then
               Model_Runner.Grammar.Compile
                 (Into, Shaped.Room (1 .. Shaped.Used), Status);
            end if;
            if not Ok or else E.Is_Error (Status) then
               Model_Runner.Grammar.Compile (Into, Free_Text, Status);
            end if;
            Free (Scratch);
            Free (Shaped.Room);
         end;
         return;
      end if;

      if Syntax in Model_Runner.Tools.Gemma4_Call | Model_Runner.Tools.Inkling_Call then
         --  Gemma4's form: its calls open with a token it was trained to
         --  place, and their arguments are an object no JSON grammar
         --  describes; held by none here, the reader takes the calls out
         --  of what it wrote.
         Model_Runner.Grammar.Compile (Into, Free_Text, Status);
         return;
      end if;

      if Syntax = Model_Runner.Tools.Harmony_Call then
         --  gpt-oss's harmony form: its calls and its channels are written
         --  in special tokens the model was trained to place, and held by
         --  no grammar here -- the reader takes the calls out of whatever
         --  it wrote.
         Model_Runner.Grammar.Compile (Into, Free_Text, Status);
         return;
      end if;

      if Syntax = Model_Runner.Tools.Recipient_JSON then
         --  Functionary's ">>>" recipient form. With no tools offered the
         --  reply is prose; with tools, a tight grammar holds the model to a
         --  recipient on offer and to each call's argument shape. A tool whose
         --  schema will not compile falls back to prose, as this form did
         --  whole before -- the model was trained on it and writes it unheld.
         if Tool_Count = 0 then
            Model_Runner.Grammar.Compile (Into, Prose_Only, Status);
            return;
         end if;

         declare
            Scratch : Text_Access :=
              new String (1 .. Model_Runner.Schema.Max_Grammar_Bytes);
            Recip   : Builder :=
              (Room => new String (1 .. 256 * 1024), others => <>);
            Ok      : Boolean;
         begin
            Build_Recipient (Offered, Scratch, Recip, Ok);
            if Ok then
               Model_Runner.Grammar.Compile
                 (Into, Recip.Room (1 .. Recip.Used), Status);
               if E.Is_Ok (Status) then
                  Free (Scratch);
                  Free (Recip.Room);
                  return;
               end if;
            end if;

            Model_Runner.Grammar.Compile (Into, Prose_Only, Status);
            Free (Scratch);
            Free (Recip.Room);
         end;
         return;
      end if;

      if Tool_Count = 0 then
         if Answer_Schema = "" then
            Model_Runner.Grammar.Compile (Into, Prose_Only, Status);
            return;
         end if;

         --  No tools, but an answer to shape: the whole reply is that
         --  answer, so the schema grammar stands on its own. A schema that
         --  will not compile falls back to prose rather than failing.
         declare
            Scratch : Text_Access :=
              new String (1 .. Model_Runner.Schema.Max_Grammar_Bytes);
            Last    : Natural;
            St      : E.Error_Info;
         begin
            Model_Runner.Schema.To_Grammar
              (Answer_Schema, Scratch.all, Last, St);
            if E.Is_Error (St) or else Last = 0 then
               Model_Runner.Grammar.Compile (Into, Prose_Only, Status);
            else
               Model_Runner.Grammar.Compile
                 (Into, Scratch.all (1 .. Last), Status);
               if E.Is_Error (Status) then
                  Model_Runner.Grammar.Compile (Into, Prose_Only, Status);
               end if;
            end if;
            Free (Scratch);
         end;
         return;
      end if;

      declare
         Scratch : Text_Access :=
           new String (1 .. Model_Runner.Schema.Max_Grammar_Bytes);
         Tight   : Builder :=
           (Room => new String (1 .. 256 * 1024), others => <>);
         Loose   : Builder :=
           (Room => new String (1 .. Loose_Values'Length + 64 * 1024),
            others => <>);
         Ok      : Boolean;
      begin
         --  Try the tight grammar first; fall back to the loose one when a
         --  tool's schema cannot be read or the result will not compile. The
         --  answer schema is honoured only on the tight path; the loose
         --  fallback leaves the answer as free text.
         Build_Tight (Offered, (if Call_Required then "" else Answer_Schema), Scratch, Tight, Ok, Syntax,
                      Call_Required => Call_Required);
         if Ok then
            Model_Runner.Grammar.Compile
              (Into, Tight.Room (1 .. Tight.Used), Status);
            if E.Is_Ok (Status) then
               Free (Scratch);
               Free (Tight.Room);
               Free (Loose.Room);
               return;
            end if;
         end if;

         Build_Loose (Offered, Loose, Syntax);
         if Loose.Full then
            Status := E.Make (E.Tools_Too_Large);
         else
            Model_Runner.Grammar.Compile
              (Into, Loose.Room (1 .. Loose.Used), Status);
         end if;

         Free (Scratch);
         Free (Tight.Room);
         Free (Loose.Room);
      end;
   end Compile_Call_Grammar;

end Model_Runner.Tools.Constraint;
