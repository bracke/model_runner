with AUnit.Test_Cases;
with Ada.Strings.Fixed;
with GNAT.OS_Lib;
with GNAT.Sockets;
with Ada.Real_Time;
with Ada.Strings.Unbounded;
with AUnit.Assertions; use AUnit.Assertions;

with Ada.Directories;
with Project_Tools.Files;
with Ada.Streams.Stream_IO;
with Ada.Text_IO;

with Zlib;
with Jsonlib.Serializers;

with Ada.Environment_Variables;

with Model_Runner.Agent;
with Model_Runner.Cancellation;
with Model_Runner.Agent.Recall;
with Model_Runner.Errors;
with Model_Runner.Framework.Permissions;
with Model_Runner.Numerics;
with Model_Runner.Grammar;
with Hostkit.Durability;
with Hostkit.Fs;
with Hostkit.Host;
with Hostkit.Metadata;
with Model_Runner.Tools;
with Model_Runner.Conversation;
with Model_Runner.Templates;
with Model_Runner.UTF8;
with Model_Runner.Tools.Builtin;
with Model_Runner.CLI.Command_Lines;
with Model_Runner.CLI.Project_Commands;
with Model_Runner.Processes;
with Model_Runner.Agent_Runtime;
with Model_Runner.Tools.Python_Calls;
with Model_Runner.Tools.Registry;
with Model_Runner.Tools.Schemas;
with Model_Runner.Race_Points;
with Model_Runner.Durable_Syncs;
with Model_Runner.Tools.Editing;
with Model_Runner.Tools.Constraint;
with Model_Runner.Tools.Runner;
with Model_Runner.Sampling;
with Model_Runner.Tokenizer.Folding;
with Model_Runner.Tools.RTF;
with Model_Runner.Framework;
with Model_Runner.Framework.Configurations;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Tasks;
with Model_Runner.Framework.Templates;
with Model_Runner.CLI.Options;
with Model_Runner.Drafts;
with Model_Runner.Video;
with Model_Runner.Text;
with Model_Runner.Tools.Text_Util;
with Model_Runner.Tools.OOXML;
with Model_Runner.Tools.PDF;

package body Tests.Tools_Cases is

   use type Model_Runner.Numerics.Element_Count;
   package E renames Model_Runner.Errors;
   package G renames Model_Runner.Grammar;
   package Tools renames Model_Runner.Tools;
   package Builtin renames Model_Runner.Tools.Builtin;
   package Constraint renames Model_Runner.Tools.Constraint;
   package OOXML renames Model_Runner.Tools.OOXML;
   package Pdf_Tool renames Model_Runner.Tools.PDF;
   use type OOXML.Document_Kind;

   --  A file's bytes, whole.
   function Whole_File (Path : String) return String is
      File : Ada.Streams.Stream_IO.File_Type;
   begin
      Ada.Streams.Stream_IO.Open (File, Ada.Streams.Stream_IO.In_File, Path);
      declare
         Text : String (1 .. Natural (Ada.Streams.Stream_IO.Size (File)));
      begin
         String'Read (Ada.Streams.Stream_IO.Stream (File), Text);
         Ada.Streams.Stream_IO.Close (File);
         return Text;
      end;
   end Whole_File;

   --  A file of exactly these bytes.
   procedure Put_Bytes (Path, Text : String) is
      File : Ada.Streams.Stream_IO.File_Type;
   begin
      Ada.Streams.Stream_IO.Create (File, Ada.Streams.Stream_IO.Out_File, Path);
      String'Write (Ada.Streams.Stream_IO.Stream (File), Text);
      Ada.Streams.Stream_IO.Close (File);
   end Put_Bytes;

   overriding function Name (T : Case_Type) return AUnit.Message_String is
      pragma Unreferenced (T);
   begin
      return AUnit.Format ("built-in tools and the call grammar");
   end Name;

   --  Run one built-in call and return its answer.
   function Answer (Named, Arguments : String) return String is
      Runner : Builtin.Instance;
      Room   : String (1 .. Tools.Max_Call_Bytes);
      Last   : Natural;
      Status : E.Error_Info;
   begin
      Runner.Run (Named, Arguments, Room, Last, Status);
      Assert (E.Is_Ok (Status),
              "a built-in tool would not answer: "
              & E.Error_Code'Image (Status.Code));
      return Room (1 .. Last);
   end Answer;

   --  Whether the call grammar, compiled from the built-in tools, accepts a
   --  text whole and calls it complete.
   function Grammar_Takes (Text : String; Required : Boolean := False) return Boolean is
      Defs   : Tools.Definitions;
      Rules  : G.Compiled;
      State  : G.Matcher;
      Status : E.Error_Info;
      Held   : Boolean;
   begin
      Tools.Read (Defs, Builtin.Definitions_Text, Status);
      Assert (E.Is_Ok (Status), "the built-in definitions would not read");

      Constraint.Compile_Call_Grammar (Defs, Rules, Status, Call_Required => Required);
      Assert (E.Is_Ok (Status),
              "the call grammar would not compile: "
              & E.Error_Code'Image (Status.Code));
      Assert (G.Is_Ready (Rules), "the call grammar is not ready");

      G.Start (Rules, State, Status);
      Assert (E.Is_Ok (Status), "the call grammar would not start");

      G.Advance (Rules, State, Text, Status);
      if E.Is_Error (Status) then
         G.Close (Rules);
         Tools.Close (Defs);
         return False;
      end if;

      Held := G.Is_Complete (Rules, State);
      G.Close (Rules);
      Tools.Close (Defs);
      return Held;
   end Grammar_Takes;

   --  Whether the call grammar, compiled with an answer schema, accepts a
   --  text whole and calls it complete.
   function Grammar_Takes_Answer (Text, Schema : String) return Boolean is
      Defs   : Tools.Definitions;
      Rules  : G.Compiled;
      State  : G.Matcher;
      Status : E.Error_Info;
      Held   : Boolean;
   begin
      Tools.Read (Defs, Builtin.Definitions_Text, Status);
      Assert (E.Is_Ok (Status), "the built-in definitions would not read");

      Constraint.Compile_Call_Grammar
        (Defs, Rules, Status, Answer_Schema => Schema);
      Assert (E.Is_Ok (Status),
              "the call grammar would not compile with an answer schema: "
              & E.Error_Code'Image (Status.Code));
      Assert (G.Is_Ready (Rules), "the answer-schema grammar is not ready");

      G.Start (Rules, State, Status);
      Assert (E.Is_Ok (Status), "the answer-schema grammar would not start");

      G.Advance (Rules, State, Text, Status);
      if E.Is_Error (Status) then
         G.Close (Rules);
         Tools.Close (Defs);
         return False;
      end if;

      Held := G.Is_Complete (Rules, State);
      G.Close (Rules);
      Tools.Close (Defs);
      return Held;
   end Grammar_Takes_Answer;

   --  With an answer schema, a reply is a tool call or an answer in that
   --  shape -- never free prose and never an answer of the wrong shape.
   procedure Answer_Schema_Shapes_The_Answer
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Schema : constant String :=
        "{""type"":""object"",""properties"":"
        & "{""answer"":{""type"":""integer""}},""required"":[""answer""]}";
   begin
      --  A well-formed call is still taken: the loop must still be able to
      --  reach a tool on the way to the answer.
      Assert
        (Grammar_Takes_Answer
           ("<tool_call>{""name"": ""calculator"", ""arguments"": "
            & "{""a"":47,""op"":""*"",""b"":89}}</tool_call>", Schema),
         "a call was refused once an answer schema was set");
      --  An answer object in the schema's shape is taken whole.
      Assert
        (Grammar_Takes_Answer ("{""answer"":4183}", Schema),
         "a schema-valid answer was refused");
      --  Prose is no longer an answer.
      Assert
        (not Grammar_Takes_Answer ("The answer is 4183.", Schema),
         "prose was taken where a shaped answer was required");
      --  An answer of the wrong type is refused.
      Assert
        (not Grammar_Takes_Answer ("{""answer"":""x""}", Schema),
         "an answer whose type did not match the schema was taken");
      --  An answer missing the required field is refused.
      Assert
        (not Grammar_Takes_Answer ("{}", Schema),
         "an answer missing a required field was taken");
   end Answer_Schema_Shapes_The_Answer;

   --  Whether the grammar compiled from the whole built-in set accepts a
   --  text whole. The full set must build the tight grammar -- one that
   --  pins each tool's arguments -- and not fall back to the loose one.
   function Full_Set_Takes (Text : String) return Boolean is
      Defs   : Tools.Definitions;
      Rules  : G.Compiled;
      State  : G.Matcher;
      Status : E.Error_Info;
      Held   : Boolean;
   begin
      Tools.Read (Defs, Builtin.All_Definitions_Text, Status);
      Assert (E.Is_Ok (Status), "the full definitions would not read");
      Constraint.Compile_Call_Grammar (Defs, Rules, Status);
      Assert (E.Is_Ok (Status) and then G.Is_Ready (Rules),
              "the full-set call grammar would not compile");
      G.Start (Rules, State, Status);
      G.Advance (Rules, State, Text, Status);
      if E.Is_Error (Status) then
         G.Close (Rules);
         Tools.Close (Defs);
         return False;
      end if;
      Held := G.Is_Complete (Rules, State);
      G.Close (Rules);
      Tools.Close (Defs);
      return Held;
   end Full_Set_Takes;

   --  The whole built-in set -- all eighteen tools -- builds the tight
   --  grammar: a call names a tool and its arguments match that tool's
   --  schema. It must not outgrow the grammar and fall back to the loose
   --  form, which would leave arguments (and an answer schema) unconstrained.
   procedure Full_Set_Is_Tight
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
   begin
      --  A well-formed calculator call is taken.
      Assert
        (Full_Set_Takes
           ("<tool_call>{""name"": ""calculator"", ""arguments"": "
            & "{""a"":47,""op"":""*"",""b"":89}}</tool_call>"),
         "the full set refused a well-formed calculator call");
      --  A call missing required arguments is refused -- which only the
      --  tight grammar does; the loose one would take it.
      Assert
        (not Full_Set_Takes
           ("<tool_call>{""name"": ""calculator"", ""arguments"": "
            & "{""a"":47}}</tool_call>"),
         "the full set took a calculator call missing arguments "
         & "(it fell back to the loose grammar)");
   end Full_Set_Is_Tight;

   --  An offered tool whose parameter schema cannot be translated still
   --  gets a safe, name-bounded loose grammar.  Every call dialect must keep
   --  that fallback usable, and an invalid answer schema with no tools must
   --  fall back to prose rather than disabling generation.
   procedure Loose_Grammar_Fallbacks_Are_Usable
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      function Takes
        (Defs   : in out Tools.Definitions;
         Syntax : Tools.Call_Syntax;
         Text   : String;
         Answer : String := "") return Boolean
      is
         Rules  : G.Compiled;
         State  : G.Matcher;
         Status : E.Error_Info;
         Result : Boolean;
      begin
         Constraint.Compile_Call_Grammar
           (Defs, Rules, Status, Answer_Schema => Answer, Syntax => Syntax);
         Assert (E.Is_Ok (Status) and then G.Is_Ready (Rules),
                 "a loose call grammar did not compile in "
                 & Tools.Call_Syntax'Image (Syntax));
         G.Start (Rules, State, Status);
         G.Advance (Rules, State, Text, Status);
         Result := E.Is_Ok (Status) and then G.Is_Complete (Rules, State);
         G.Close (Rules);
         return Result;
      end Takes;

      Loose : Tools.Definitions;
      None  : Tools.Definitions;
      Shaped : Tools.Definitions;
      Status : E.Error_Info;
      Answer_Schema : constant String :=
        "{""type"":""object"",""properties"":{""answer"":{""type"":""string""}},"
        & """required"": [""answer""],""additionalProperties"":false}";
   begin
      Tools.Read
        (Loose,
         "[{""type"":""function"",""function"":{""name"":""loose"",""description"":""fallback"",""parameters"":7}}]",
         Status);
      Assert (E.Is_Ok (Status), "the deliberately unsupported definition did not read");

      Assert
        (Takes
           (Loose, Tools.Tool_Call_JSON,
            "<tool_call>{""name"":""loose"",""arguments"":{""anything"":[1,true]}}</tool_call>",
            Answer => "not a JSON schema"),
         "the JSON loose fallback refused a general argument value");
      Assert
        (Takes
           (Loose, Tools.Qwen_XML,
            "<tool_call><function=loose><parameter=anything>some text</parameter></function></tool_call>"),
         "the Qwen tag loose fallback refused a parameter");
      Assert
        (Takes
           (Loose, Tools.Function_XML,
            "<function name=""loose""><param name=""anything"">some text</param></function>"),
         "the function tag loose fallback refused a parameter");

      --  These families are intentionally unconstrained: their trained
      --  control tokens or relaxed object syntax are parsed after sampling.
      Assert (Takes (Loose, Tools.Gemma4_Call, "free <text> and {objects}"),
              "Gemma4's free-text grammar was not usable");
      Assert (Takes (Loose, Tools.Inkling_Call, "free <text> and {objects}"),
              "Inkling's free-text grammar was not usable");
      Assert (Takes (Loose, Tools.Harmony_Call, "free <text> and {objects}"),
              "Harmony's free-text grammar was not usable");
      Tools.Close (Loose);

      Tools.Read (None, "[]", Status);
      Assert (E.Is_Ok (Status)
              and then Takes (None, Tools.Tool_Call_JSON, "ordinary prose",
                              Answer => "not a JSON schema"),
              "an invalid answer schema with no tools disabled prose");
      Assert (Takes (None, Tools.Recipient_JSON, "ordinary prose"),
              "a recipient grammar with no tools refused prose");
      Assert (Takes (None, Tools.Tool_Call_JSON, "{""answer"":""done""}",
                     Answer => Answer_Schema),
              "a valid answer schema with no tools did not shape the whole reply");
      Tools.Close (None);

      --  Python calls and typed answers share the schema helpers.  Exercise
      --  both valid roots in one grammar, and a multi-name loose fallback so
      --  alternation is kept name-bounded rather than accepting any tool.
      Tools.Read
        (Shaped,
         "[{""type"":""function"",""function"":{""name"":""answerer"",""description"":""answers"","
         & """parameters"":{""type"":""object"",""properties"":{""value"":{""type"":""string""}},"
         & """required"": [""value""],""additionalProperties"":false}}}]",
         Status);
      Assert (E.Is_Ok (Status)
              and then Takes
                (Shaped, Tools.Python_Code,
                 "```tool_code" & ASCII.LF & "answerer(value=""done"")" & ASCII.LF & "```",
                 Answer => Answer_Schema)
              and then Takes
                (Shaped, Tools.Python_Code, "{""answer"":""done""}", Answer => Answer_Schema),
              "Python calls and typed answers did not share their valid grammar");
      Tools.Close (Shaped);

      Tools.Read
        (Loose,
         "[{""type"":""function"",""function"":{""name"":""loose"",""description"":""fallback"",""parameters"":7}},"
         & "{""type"":""function"",""function"":{""name"":""other"",""description"":""fallback"",""parameters"":7}}]",
         Status);
      Assert (E.Is_Ok (Status)
              and then Takes
                (Loose, Tools.Tool_Call_JSON,
                 "<tool_call>{""name"":""other"",""arguments"":{}}</tool_call>"),
              "a multi-tool loose grammar lost its second bounded name");
      Tools.Close (Loose);
   end Loose_Grammar_Fallbacks_Are_Usable;

   --  Whether the grammar compiled from the whole built-in set in a tag
   --  syntax accepts a text whole.
   function Full_Set_Takes_In
     (Syntax : Tools.Call_Syntax; Text : String) return Boolean
   is
      Defs   : Tools.Definitions;
      Rules  : G.Compiled;
      State  : G.Matcher;
      Status : E.Error_Info;
      Held   : Boolean;
   begin
      Tools.Read (Defs, Builtin.All_Definitions_Text, Status);
      Assert (E.Is_Ok (Status), "the full definitions would not read");
      Constraint.Compile_Call_Grammar (Defs, Rules, Status, Syntax => Syntax);
      Assert (E.Is_Ok (Status) and then G.Is_Ready (Rules),
              "the full-set call grammar would not compile in the tag "
              & "syntax: " & E.Error_Code'Image (Status.Code));
      G.Start (Rules, State, Status);
      G.Advance (Rules, State, Text, Status);
      if E.Is_Error (Status) then
         G.Close (Rules);
         Tools.Close (Defs);
         return False;
      end if;
      Held := G.Is_Complete (Rules, State);
      G.Close (Rules);
      Tools.Close (Defs);
      return Held;
   end Full_Set_Takes_In;

   procedure Edit_Selectors_Are_Required (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package Sc renames Model_Runner.Tools.Schemas;
      function Call (Args : String) return String is
        ("<tool_call>{""name"":""edit_file"",""arguments"":" & Args & "}</tool_call>");
      function Tag_Call (Selector : String) return String is
        ("<tool_call><function=edit_file><parameter=path>src/demo.adb</parameter>" & Selector
         & "<parameter=new_text>fixed</parameter></function></tool_call>");
      Path : constant String := """path"":""src/demo.adb""";
      Ref : constant String := """ref"":""src/demo.adb:1-3@0123456789abcdef""";
      Old : constant String := """old_text"":""old""";
      Neww : constant String := """new_text"":""fixed""";
   begin
      declare
         Defs : Tools.Definitions;
         Rules : G.Compiled;
         State : G.Matcher;
         Status : E.Error_Info;
      begin
         Tools.Read
           (Defs, "[" & Sc.Alternative_Definition
              ("edit_file", "selectors",
               [Sc.Text ("path"), Sc.Text ("ref"), Sc.Text ("new_text")],
               [Sc.Text ("path"), Sc.Text ("old_text"), Sc.Text ("new_text")]) & "]", Status);
         Assert (E.Is_Ok (Status), "the alternative definition was not valid tool JSON");
         Constraint.Compile_Call_Grammar (Defs, Rules, Status);
         Assert (E.Is_Ok (Status) and then G.Is_Ready (Rules), "alternative parameters would not compile");
         G.Start (Rules, State, Status);
         G.Advance (Rules, State, Call ("{" & Path & "," & Neww & "}"), Status);
         Assert (E.Is_Error (Status) or else not G.Is_Complete (Rules, State),
                 "the schema helper lost its alternative required selectors");
         G.Close (Rules);
         Tools.Close (Defs);
      end;
      --  These reproduce the selector-less calls observed in both trained native timeouts.
      Assert (not Full_Set_Takes (Call ("{" & Path & "," & Neww & "}")),
              "a selector-less edit remained possible in the constrained call grammar");
      Assert (not Full_Set_Takes_In (Tools.Open_JSON, Call ("{" & Path & "," & Neww & "}")),
              "the open reader's marked calls admitted a selector-less edit");
      Assert (Full_Set_Takes_In (Tools.Open_JSON, "Example: {""name"":""sample""}"),
              "the open reader's prose lost ordinary JSON examples");
      Assert (Full_Set_Takes (Call ("{" & Path & "," & Ref & "," & Neww & "}")),
              "the constrained grammar refused a valid body-reference edit");
      Assert (Full_Set_Takes (Call ("{" & Path & "," & Old & "," & Neww & "}")),
              "the constrained grammar refused a valid exact-passage edit");
      Assert (Full_Set_Takes (Call ("{" & Path & "," & Old & "," & Neww & ",""revision"":""v1""}")),
              "an optional passage revision was lost");
      Assert (not Full_Set_Takes (Call ("{" & Path & "," & Ref & "," & Old & "," & Neww & "}")),
              "the grammar admitted two conflicting edit selectors");
      Assert (not Full_Set_Takes (Call ("{" & Path & "," & Ref & "}")),
              "a replacement-free edit was admitted");
      Assert (not Full_Set_Takes_In (Tools.Qwen_XML, Tag_Call ("")),
              "the tag grammar fell back to admitting selector-less edits");
      Assert (Full_Set_Takes_In
                (Tools.Qwen_XML, Tag_Call
                   ("<parameter=ref>src/demo.adb:1-3@0123456789abcdef</parameter>")),
              "the tag grammar refused a body-reference selector");
      Assert (Full_Set_Takes_In (Tools.Qwen_XML, Tag_Call ("<parameter=old_text>old</parameter>")),
              "the tag grammar refused an exact-passage selector");
      Assert (not Full_Set_Takes_In
                (Tools.Function_XML,
                 "<function name=""edit_file""><param name=""path"">src/demo.adb</param>"
                 & "<param name=""new_text"">fixed</param></function>"),
              "a second tag dialect admitted a selector-less edit");
      Assert (Ada.Strings.Fixed.Index
                (Answer ("edit_file", "{" & Path & "," & Neww & "}"), "exactly one of ref or old_text") > 0,
              "runtime recovery failed to name both valid selector modes");
   end Edit_Selectors_Are_Required;

   --  The two tag syntaxes are shaped by the grammar as the envelope is:
   --  a call in the Qwen3-Coder form or the MiniCPM form names a tool on
   --  offer and gives each parameter in its own tag, with the tool's
   --  schema saying what goes in it. A reasoning block ahead of the reply
   --  is admitted, since those families write one. What the grammar
   --  refuses is what a 0.8B model wrote unconstrained -- <parameter/op>
   --  -- and a call missing a required parameter; and the JSON envelope is
   --  not a call in either tag syntax.
   procedure Tag_Syntaxes_Are_Shaped
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      LF : constant Character := ASCII.LF;
      Qwen_Call : constant String :=
        "<think>" & LF & LF & "</think>" & LF & LF
        & "<tool_call>" & LF & "<function=calculator>" & LF
        & "<parameter=a>" & LF & "47" & LF & "</parameter>" & LF
        & "<parameter=op>" & LF & "+" & LF & "</parameter>" & LF
        & "<parameter=b>" & LF & "89" & LF & "</parameter>" & LF
        & "</function>" & LF & "</tool_call>";
      Qwen_Typo : constant String :=
        "<tool_call>" & LF & "<function=calculator>" & LF
        & "<parameter=a>" & LF & "47" & LF & "</parameter>" & LF
        & "<parameter=b>" & LF & "89" & LF & "</parameter>" & LF
        & "<parameter/op>" & LF & "+" & LF & "</parameter>" & LF
        & "</function>" & LF & "</tool_call>";
      Qwen_Short : constant String :=
        "<tool_call>" & LF & "<function=calculator>" & LF
        & "<parameter=a>" & LF & "47" & LF & "</parameter>" & LF
        & "</function>" & LF & "</tool_call>";
      Func_Call : constant String :=
        "Let me add those." & LF
        & "<function name=""calculator""><param name=""a"">47</param>"
        & "<param name=""op"">+</param><param name=""b"">89</param>"
        & "</function>";
      Func_Bad_Op : constant String :=
        "<function name=""calculator""><param name=""a"">47</param>"
        & "<param name=""op"">plus</param><param name=""b"">89</param>"
        & "</function>";
      Envelope : constant String :=
        "<tool_call>{""name"": ""calculator"", ""arguments"": "
        & "{""a"":47,""op"":""+"",""b"":89}}</tool_call>";
   begin
      Assert (Full_Set_Takes_In (Tools.Qwen_XML, Qwen_Call),
              "a well-formed Qwen call behind a think block was refused");
      Assert (not Full_Set_Takes_In (Tools.Qwen_XML, Qwen_Typo),
              "<parameter/op> was taken as a parameter");
      Assert (not Full_Set_Takes_In (Tools.Qwen_XML, Qwen_Short),
              "a Qwen call missing required parameters was taken");
      --  Code compares with '<': in a value, and in the prose before a
      --  call, it is text -- where it used to end the value, and an edit
      --  with it was cut short mid-line.
      Assert (Full_Set_Takes_In
                (Tools.Qwen_XML,
                 "When A + B < Integer'First it saturates." & LF
                 & "<tool_call>" & LF & "<function=write_file>" & LF
                 & "<parameter=path>" & LF & "calc.adb" & LF & "</parameter>" & LF
                 & "<parameter=content>" & LF & "if A < B then" & LF & "   null;" & LF & "end if;" & LF
                 & "</parameter>" & LF & "</function>" & LF & "</tool_call>"),
              "a '<' in prose or in a value was not taken as text");
      --  A reply begun inside a think block the prompt opened -- Qwen3.5's
      --  generation prompt ends "<think>" -- closes it before its call.
      Assert (Full_Set_Takes_In
                (Tools.Qwen_XML,
                 "I should read the file first, since A < B matters." & LF & "</think>" & LF & LF
                 & "<tool_call>" & LF & "<function=read_file>" & LF
                 & "<parameter=path>" & LF & "calc.adb" & LF & "</parameter>" & LF
                 & "</function>" & LF & "</tool_call>"),
              "a reply closing the think block its prompt opened was refused");
      Assert (Model_Runner.Agent.Answer_Of ("reasoning" & LF & "</think>" & LF & LF & "The sum.") = "The sum."
              and then Model_Runner.Agent.Answer_Of ("The sum.") = "The sum.",
              "an answer was not what follows its reasoning");
      Assert (not Full_Set_Takes_In (Tools.Qwen_XML, Envelope),
              "the JSON envelope was taken as a Qwen call");
      Assert (Full_Set_Takes_In (Tools.Qwen_XML, "Just an answer."),
              "prose was refused in the Qwen syntax");

      Assert (Full_Set_Takes_In (Tools.Function_XML, Func_Call),
              "a well-formed MiniCPM call after prose was refused");
      Assert (not Full_Set_Takes_In (Tools.Function_XML, Func_Bad_Op),
              "an op outside the calculator's enum was taken");
      Assert (not Full_Set_Takes_In (Tools.Function_XML, Envelope),
              "the JSON envelope was taken as a MiniCPM call");
   end Tag_Syntaxes_Are_Shaped;

   --  Functionary's recipient form is shaped as the tag syntaxes are. A reply
   --  is a run of ">>>"-parted blocks: "all" and free text is what the model
   --  said, a tool name and its arguments object is a call, and the two may
   --  stand in one reply -- spoken text, then a call. A call missing a
   --  required argument is refused, and the JSON envelope is not a call here.
   procedure Recipient_Is_Shaped
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      LF     : constant Character := ASCII.LF;
      Spoken : constant String := "all" & LF & "Just an answer.";
      Call   : constant String :=
        "calculator" & LF & "{""a"":47,""op"":""+"",""b"":89}";
      Spoken_Then_Call : constant String :=
        "all" & LF & "Let me compute that." & ">>>"
        & "calculator" & LF & "{""a"":47,""op"":""+"",""b"":89}";
      Short    : constant String := "calculator" & LF & "{""a"":47}";
      Envelope : constant String :=
        "<tool_call>{""name"": ""calculator"", ""arguments"": "
        & "{""a"":47,""op"":""+"",""b"":89}}</tool_call>";
   begin
      Assert (Full_Set_Takes_In (Tools.Recipient_JSON, Spoken),
              "the recipient form refused a spoken 'all' reply");
      Assert (Full_Set_Takes_In (Tools.Recipient_JSON, Call),
              "the recipient form refused a well-formed call");
      Assert (Full_Set_Takes_In (Tools.Recipient_JSON, Spoken_Then_Call),
              "the recipient form refused spoken text followed by a call");
      Assert (not Full_Set_Takes_In (Tools.Recipient_JSON, Short),
              "a recipient call missing required arguments was taken");
      Assert (not Full_Set_Takes_In (Tools.Recipient_JSON, Envelope),
              "the JSON envelope was taken as a recipient call");
   end Recipient_Is_Shaped;

   --  A Functionary recipient reply keeps its spoken words apart from its
   --  calls. Spoken_Span answers the ">>>all" block's body -- not the raw
   --  blocks -- so a mixed reply round-trips as words beside its calls, a
   --  pure call carries none, and the tag and JSON forms keep their prefix.
   procedure Recipient_Spoken_Splits
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      LF : constant Character := ASCII.LF;

      function Span
        (Reply : String; Syntax : Tools.Call_Syntax) return String
      is
         First, Last : Natural;
      begin
         Tools.Spoken_Span (Reply, Syntax, First, Last);
         return Reply (First .. Last);
      end Span;
   begin
      --  Spoken text and then a call: the words alone.
      Assert
        (Span ("all" & LF & "Let me check." & LF & ">>>get_weather" & LF
               & "{""city"":""Paris""}", Tools.Recipient_JSON)
         = "Let me check.",
         "the recipient spoken span did not isolate the words before a call");

      --  A pure call: no words.
      Assert
        (Span ("get_weather" & LF & "{""city"":""Paris""}",
               Tools.Recipient_JSON) = "",
         "a recipient pure call carried words it did not say");

      --  Spoken only: all of it.
      Assert
        (Span ("all" & LF & "Just an answer.", Tools.Recipient_JSON)
         = "Just an answer.",
         "a spoken-only recipient reply lost its words");

      --  The JSON form is unchanged: the prose before the envelope.
      Assert
        (Span ("Here you go.<tool_call>{""name"":""x"",""arguments"":{}}"
               & "</tool_call>", Tools.Tool_Call_JSON) = "Here you go.",
         "the JSON form's spoken prefix changed");
   end Recipient_Spoken_Splits;

   --  A delegator wired in runs the delegate tool's subtask; an inquirer
   --  wired in answers ask_user; an embedder wired in is what retrieve
   --  ranks with. Each is given as a stub that records what it was handed
   --  and answers something the tool's reply must carry, so the test sees
   --  the wiring reach the tool and the tool reach back through it -- and
   --  each unwired again declines as it did before, so a runner handed a
   --  null is the runner it started as.
   type Counting_Delegator is limited new Builtin.Delegator with record
      Calls : Natural := 0;

      --  How its sub-agent ends, and what it was handed to run within.
      Ending  : Builtin.Sub_State := Builtin.Completed;
      Handed  : Model_Runner.Tools.Runner.Tool_Context;
   end record;

   overriding procedure Run_Sub
     (Self        : in out Counting_Delegator;
      Instruction : String;
      Context     : Model_Runner.Tools.Runner.Tool_Context;
      Result      : out String;
      Last        : out Natural;
      Ended       : out Builtin.Sub_Outcome;
      Status      : out E.Error_Info);

   overriding procedure Run_Sub
     (Self        : in out Counting_Delegator;
      Instruction : String;
      Context     : Model_Runner.Tools.Runner.Tool_Context;
      Result      : out String;
      Last        : out Natural;
      Ended       : out Builtin.Sub_Outcome;
      Status      : out E.Error_Info)
   is
      Reply : constant String := "sub-agent did: " & Instruction;
   begin
      Self.Calls := Self.Calls + 1;
      Self.Handed := Context;
      Ended := (State  => Self.Ending,
                Reason => Ada.Strings.Unbounded.To_Unbounded_String
                            (if Builtin."=" (Self.Ending, Builtin.Exhausted) then "step limit" else "answered"),
                Steps  => 3, Calls => 2, Tokens => 40, others => <>);
      Last := Result'First + Natural'Min (Reply'Length, Result'Length) - 1;
      Result (Result'First .. Last) :=
        Reply (Reply'First .. Reply'First + Last - Result'First);
      Status := E.Success;
   end Run_Sub;

   type Fixed_Inquirer is limited new Builtin.Inquirer with record
      Asked : Natural := 0;
   end record;

   overriding procedure Ask
     (Self     : in out Fixed_Inquirer;
      Question : String;
      Answer   : out String;
      Last     : out Natural;
      Status   : out E.Error_Info);

   overriding procedure Ask
     (Self     : in out Fixed_Inquirer;
      Question : String;
      Answer   : out String;
      Last     : out Natural;
      Status   : out E.Error_Info)
   is
      Reply : constant String := "the second one, to " & Question;
   begin
      Self.Asked := Self.Asked + 1;
      Last := Natural'Min (Reply'Length, Answer'Length);
      Answer (Answer'First .. Answer'First + Last - 1) :=
        Reply (Reply'First .. Reply'First + Last - 1);
      Status := E.Success;
   end Ask;

   --  An embedder that puts a text on one of two axes by a word in it, so
   --  that a passage about the moon and a query about the moon lie
   --  together and everything else lies apart.
   type Axis_Embedder is limited new Builtin.Embedder with record
      Embedded : Natural := 0;
   end record;

   overriding procedure Embed
     (Self   : in out Axis_Embedder;
      Text   : String;
      Vector : out Model_Runner.Numerics.Real_Array;
      Last   : out Natural;
      Status : out E.Error_Info);

   overriding procedure Embed
     (Self   : in out Axis_Embedder;
      Text   : String;
      Vector : out Model_Runner.Numerics.Real_Array;
      Last   : out Natural;
      Status : out E.Error_Info)
   is
      Lunar : Boolean := False;
   begin
      Self.Embedded := Self.Embedded + 1;
      for I in Text'First .. Text'Last - 3 loop
         if Text (I .. I + 3) = "moon" then
            Lunar := True;
         end if;
      end loop;
      Vector := [others => 0.0];
      if Lunar then
         Vector (Vector'First) := 1.0;
      else
         Vector (Vector'First + 1) := 1.0;
      end if;
      Last := 1;
      Status := E.Success;
   end Embed;

   procedure Wired_Helpers_Reach_Their_Tools
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Runner    : Builtin.Instance;
      Delegator : aliased Counting_Delegator;
      Inquirer  : aliased Fixed_Inquirer;
      Embedder  : aliased Axis_Embedder;
      Room      : String (1 .. Tools.Max_Call_Bytes);
      Last      : Natural;
      Status    : E.Error_Info;
      Dir       : constant String := "obj/wired_case";

      function Has (Whole, Part : String) return Boolean is
      begin
         if Part'Length = 0 or else Whole'Length < Part'Length then
            return False;
         end if;
         for P in Whole'First .. Whole'Last - Part'Length + 1 loop
            if Whole (P .. P + Part'Length - 1) = Part then
               return True;
            end if;
         end loop;
         return False;
      end Has;

      procedure Write_File (Name, Text : String) is
         F : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (F, Ada.Text_IO.Out_File, Dir & "/" & Name);
         Ada.Text_IO.Put_Line (F, Text);
         Ada.Text_IO.Close (F);
      end Write_File;
   begin
      Runner.Use_Delegator (Delegator'Unchecked_Access);
      Runner.Run ("delegate", "{""task"":""count the stars""}", Room, Last,
                  Status);
      Assert (E.Is_Ok (Status), "delegate through a delegator failed");
      Assert (Has (Room (1 .. Last), "sub-agent did: count the stars"),
              "the delegator's answer did not come back: " & Room (1 .. Last));
      Assert (Delegator.Calls = 1, "the delegator was not run once");

      Runner.Use_Inquirer (Inquirer'Unchecked_Access);
      Runner.Run ("ask_user", "{""question"":""which one?""}", Room, Last,
                  Status);
      Assert (E.Is_Ok (Status), "ask_user through an inquirer failed");
      Assert (Has (Room (1 .. Last), "the second one, to which one?"),
              "the inquirer's answer did not come back: " & Room (1 .. Last));
      Assert (Inquirer.Asked = 1, "the inquirer was not asked once");

      if Ada.Directories.Exists (Dir) then
         Ada.Directories.Delete_Tree (Dir);
      end if;
      Ada.Directories.Create_Path (Dir);
      Write_File ("a.txt", "the tides follow the moon across the bay");
      Write_File ("b.txt", "a ledger of grain sold at the autumn market");

      Runner.Use_Embedder (Embedder'Unchecked_Access);
      Runner.Run
        ("retrieve",
         "{""folder"":""" & Dir & """,""query"":""where is the moon""}",
         Room, Last, Status);
      Assert (E.Is_Ok (Status), "retrieve through an embedder failed");
      Assert (Embedder.Embedded >= 3,
              "the embedder was not asked for the query and each passage:"
              & Natural'Image (Embedder.Embedded));
      Assert (Has (Room (1 .. Last), "tides follow the moon"),
              "retrieve did not rank the passage the embedder put beside "
              & "the query first: " & Room (1 .. Last));

      --  Unwired again, each declines as a runner given nothing does.
      Runner.Use_Delegator (null);
      Runner.Use_Inquirer (null);
      Runner.Use_Embedder (null);
      Runner.Run ("delegate", "{""task"":""again""}", Room, Last, Status);
      Assert (Room (1 .. 5) = "error", "delegate did not decline unwired");
      Runner.Run ("ask_user", "{""question"":""again?""}", Room, Last,
                  Status);
      Assert (Room (1 .. 5) = "error", "ask_user did not decline unwired");
      Assert (Delegator.Calls = 1 and then Inquirer.Asked = 1,
              "an unwired helper was still reached");

      Ada.Directories.Delete_Tree (Dir);
   end Wired_Helpers_Reach_Their_Tools;

   --  A child's run is held to how it ended: only an answer is a result,
   --  and what it spent is its parent's. A tool is offered only where the
   --  runner can carry it out, and a call runs within the run's limits --
   --  a process stopped at the run's cancellation and its deadline, not
   --  waited out. And each stop says what it asks of whoever acts on it.
   procedure Calls_Run_Within_The_Run
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Tr renames Model_Runner.Tools.Runner;
      package Ag renames Model_Runner.Agent;
      use type Tr.Answer_Kind;
      use type Ada.Real_Time.Time;
      use type Ada.Real_Time.Time_Span;
      Runner    : Builtin.Instance;
      Delegator : aliased Counting_Delegator;
      Inquirer  : aliased Fixed_Inquirer;
      Room      : String (1 .. Tools.Max_Call_Bytes);
      Last      : Natural;
      Ended     : Tr.Call_Outcome;
      Status    : E.Error_Info;

      function Offers (Text, Named : String) return Boolean is
        (Ada.Strings.Fixed.Index (Text, """" & Named & """") > 0);
   begin
      --  Offered what it can run, and nothing it would decline.
      Assert (not Offers (Runner.Offered_Text, "delegate")
              and then not Offers (Runner.Offered_Text, "ask_user")
              and then Offers (Runner.Offered_Text, "read_file"),
              "an unwired runner offered a tool it declines, or not one it runs");
      Runner.Use_Delegator (Delegator'Unchecked_Access);
      Runner.Use_Inquirer (Inquirer'Unchecked_Access);
      Assert (Offers (Runner.Offered_Text, "delegate") and then Offers (Runner.Offered_Text, "ask_user"),
              "a wired runner did not offer what it was wired for");

      --  A child that ran out of steps did not do the task, whatever it
      --  said on the way; what it generated is the caller's spent.
      Delegator.Ending := Builtin.Exhausted;
      Runner.Set_Context ((Cancel => null, Deadline => Ada.Real_Time.Time_Last, Tokens_Left => 100, Depth => 0));
      Runner.Run ("delegate", "{""task"":""count the stars""}", Room, Last, Ended, Status);
      Assert (Ended.Answer = Tr.Failed and then Ended.Tokens = 40
              and then Ada.Strings.Fixed.Index (Room (1 .. Last), "stopped before answering: step limit") > 0,
              "a child that ran out of steps was taken for an answer: " & Room (1 .. Last));
      Assert (Delegator.Handed.Tokens_Left = 100,
              "the child was not handed what its parent had left");
      Delegator.Ending := Builtin.Completed;
      Runner.Run ("delegate", "{""task"":""count the stars""}", Room, Last, Ended, Status);
      Assert (Ended.Answer = Tr.Answered and then Ended.Tokens = 40
              and then Ada.Strings.Fixed.Index (Room (1 .. Last), "sub-agent did: count the stars") > 0,
              "a child that answered was not its answer");

      --  A process stops at the run's cancellation, and at its deadline.
      declare
         Stop  : aliased Model_Runner.Cancellation.Token;
         Began : Ada.Real_Time.Time;
      begin
         Stop.Request;
         Runner.Set_Context ((Cancel => Stop'Unchecked_Access, others => <>));
         Runner.Run ("shell", "{""command"":""sleep 5""}", Room, Last, Ended, Status);
         Assert (Ended.Answer = Tr.Cancelled,
                 "a program run for a cancelled run was not stopped as cancelled: " & Room (1 .. Last));

         Began := Ada.Real_Time.Clock;
         Runner.Set_Context
           ((Cancel => null, Deadline => Ada.Real_Time.Clock + Ada.Real_Time.Milliseconds (500), others => <>));
         Runner.Run ("shell", "{""command"":""sleep 5""}", Room, Last, Ended, Status);
         Assert (Ended.Answer = Tr.Timed_Out
                 and then Ada.Real_Time.Clock - Began < Ada.Real_Time.Seconds (4),
                 "a program outlasting the run's deadline was waited out: " & Room (1 .. Last));
      end;
      Runner.Set_Context (Tr.No_Context);

      --  What each stop asks.
      Assert (Ag.Traits_Of (Ag.Answered).Finished
              and then Ag.Traits_Of (Ag.Step_Limit).Exhausted
              and then Ag.Traits_Of (Ag.Timed_Out).Exhausted
              and then Ag.Traits_Of (Ag.Generation_Failed).Retryable
              and then Ag.Traits_Of (Ag.Repeating).Needs_Change
              and then Ag.Traits_Of (Ag.Cancelled).Needs_User
              and then not Ag.Traits_Of (Ag.Repeating).Exhausted,
              "a stop did not say what it asks");
      Assert (Ag.Reason_Words (Ag.Step_Limit) = "step limit", "a stop was not said in words");
   end Calls_Run_Within_The_Run;

   --  A file is changed in part, and only as it was read: an exact passage
   --  in one place, refused where it is not there, there twice, or where
   --  the file changed since the revision the edit names; and said with
   --  where and in what. Part of a file is read by its lines, a file and a
   --  tree are searched, and a file too large to read whole is said to be.
   procedure Files_Are_Edited_In_Part
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Ed renames Model_Runner.Tools.Editing;
      Dir  : constant String := "obj/editing_case";
      Path : constant String := Dir & "/calc.adb";
      Body_Text : constant String :=
        "package body Calc is" & ASCII.LF
        & "   function Add (A, B : Integer) return Integer is" & ASCII.LF
        & "   begin" & ASCII.LF
        & "      return A + B;" & ASCII.LF
        & "   end Add;" & ASCII.LF
        & "   function Twice (A : Integer) return Integer is (A + A);" & ASCII.LF
        & "end Calc;" & ASCII.LF;

      function Has (Item : Ed.Said; Part : String) return Boolean is
        (Ada.Strings.Fixed.Index (Ada.Strings.Unbounded.To_String (Item.Text), Part) > 0);

      function Logical (Value : String) return String is
         Result : Ada.Strings.Unbounded.Unbounded_String;
      begin
         for C of Value loop
            if C /= ASCII.CR then
               Ada.Strings.Unbounded.Append (Result, C);
            end if;
         end loop;
         return Ada.Strings.Unbounded.To_String (Result);
      end Logical;

      procedure Put (Name, Text : String) is
         F : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (F, Ada.Text_IO.Out_File, Name);
         Ada.Text_IO.Put (F, Text);
         Ada.Text_IO.Close (F);
      end Put;
   begin
      if Ada.Directories.Exists (Dir) then
         Ada.Directories.Delete_Tree (Dir);
      end if;
      Ada.Directories.Create_Path (Dir);
      Put (Path, Body_Text);

      --  Public boundary failures are specific: a directory is not a text
      --  file, edit needs a nonempty passage, and line ranges are ordered.
      declare
         Text : Ada.Strings.Unbounded.Unbounded_String;
         Got  : E.Error_Info;
      begin
         Ed.Read_Text (Dir, Text, Got);
         Assert (E."=" (Got.Code, E.IO_Not_A_Regular_File),
                 "a directory was read as a text file");
      end;
      Assert (Ed.Edit (Path, "", "x", "").Failed
              and then Has (Ed.Edit (Path, "", "x", ""), "old_text is empty"),
              "an empty old_text was accepted");
      Assert (not Ed.Edit (Path, "end Calc;", "end Calc;", "").Failed
              and then not Ed.Edit (Path, "end Calc;", "end Calc;", "").Changed,
              "an exact no-op edit was reported as a change");
      Assert (Ed.Read_Range (Path, 0, 0).Failed
              and then Ed.Read_Range (Path, 3, 2).Failed,
              "an invalid line range was accepted");
      Assert (Ed.Read_Range (Path, 99, 0).Failed,
              "a range beginning after the file was accepted");
      Assert (Ed.Read_Range (Dir & "/missing.txt", 1, 1).Failed
              and then Has (Ed.Read_Range (Dir & "/missing.txt", 1, 1), "no file at"),
              "a missing file was not refused by read_range");
      Assert (Ed.Search_File (Dir, "x").Failed
              and then Has (Ed.Search_File (Dir, "x"), "is a directory"),
              "a directory was not refused by search_file");
      Assert (Ed.Search_File (Path, "").Failed
              and then Has (Ed.Search_File (Path, ""), "needs a pattern"),
              "an empty file-search pattern was accepted");
      Assert (Ed.Search_File (Dir & "/missing.txt", "x").Failed,
              "a missing file was accepted by search_file");
      Assert (Ed.Search_Code (Dir, "").Failed
              and then Has (Ed.Search_Code (Dir, ""), "needs a pattern"),
              "an empty code-search pattern was accepted");
      Assert (Ed.Search_Code (Dir & "/missing", "x").Failed
              and then Has (Ed.Search_Code (Dir & "/missing", "x"), "no folder"),
              "a missing search folder was accepted");

      declare
         Read  : constant String := Ed.Revision_Of (Path);
         Done  : constant Ed.Said := Ed.Edit (Path, "return A + B;", "return B + A;", Read);
      begin
         Assert (Read'Length = 16 and then not Done.Failed and then Done.Changed
                 and then Has (Done, "line 4") and then Has (Done, "in Add"),
                 "an edit of one passage was not made, or not said where: "
                 & Ada.Strings.Unbounded.To_String (Done.Text));
         --  And the declaration it landed in, whole, as it now reads: what
         --  stands around the change is seen with it -- qwen3-8b put its
         --  right guard inside the else of its wrong one, told only where.
         Assert (Has (Done, "it now reads:" & ASCII.LF & "2:    function Add (A, B : Integer) return Integer is"
                            & ASCII.LF & "3:    begin" & ASCII.LF & "4:       return B + A;" & ASCII.LF
                            & "5:    end Add;")
                 and then not Has (Done, "6:"),
                 "an edit did not show the declaration it landed in: " & Ada.Strings.Unbounded.To_String (Done.Text));
         --  The file has moved on from what was read: refused, untouched.
         declare
            Late : constant Ed.Said := Ed.Edit (Path, "return B + A;", "return 0;", Read);
         begin
            Assert (Late.Failed and then Has (Late, "changed since you read it")
                    and then Ed.Revision_Of (Path) /= Read,
                    "an edit of a file changed since it was read was made");
         end;
      end;
      Assert (Ed.Edit (Path, "return A - B;", "x", "").Failed
              and then Has (Ed.Edit (Path, "return A - B;", "x", ""), "is not in"),
              "an edit of a passage not there was made");
      Assert (Ed.Edit (Path, "Integer", "Natural", "").Failed
              and then Has (Ed.Edit (Path, "Integer", "Natural", ""), "times"),
              "an edit of a passage there more than once was made");
      --  An edit of a file not there points at write_file, which makes one.
      Assert (Ed.Edit ("no-such-dir/new.md", "", "x", "").Failed
              and then Has (Ed.Edit ("no-such-dir/new.md", "", "x", ""), "write_file makes a new one"),
              "an edit of a file not there did not point at write_file");

      --  Lines by number, and searches.
      Assert (Has (Ed.Read_Range (Path, 2, 3), "2:    function Add")
              and then Has (Ed.Read_Range (Path, 2, 3), "3:    begin")
              and then not Has (Ed.Read_Range (Path, 2, 3), "A + B"),
              "a range of lines was not those lines");
      --  An edit of a passage there many times, within the lines last
      --  read, is chosen in time: each place's line counted from the file's
      --  start, a file of thousands of them held the edit for minutes.
      declare
         Many_Path : constant String := Dir & "/many.adb";
         Lines     : Ada.Strings.Unbounded.Unbounded_String;
         use type Ada.Real_Time.Time;
      begin
         for Count in 1 .. 60_000 loop
            Ada.Strings.Unbounded.Append (Lines, "end;" & ASCII.LF);
         end loop;
         Put (Many_Path, Ada.Strings.Unbounded.To_String (Lines));
         declare
            Began_Edit : constant Ada.Real_Time.Time := Ada.Real_Time.Clock;
            Done       : constant Ed.Said := Ed.Edit (Many_Path, "end;", "end Many;", "", "", 2, 2);
            Took       : constant Duration := Ada.Real_Time.To_Duration (Ada.Real_Time.Clock - Began_Edit);
         begin
            Assert (not Done.Failed and then Took < 1.5,
                    "an edit among many places took" & Took'Image & " s: "
                    & Ada.Strings.Unbounded.To_String (Done.Text));
         end;
         Ada.Directories.Delete_File (Many_Path);
      end;
      --  A file past what is read whole is read by its lines and searched
      --  all the same: refused, each tool sent the model to the other.
      declare
         --  A file of COUNT of one character and then TAIL, written a slice at
         --  a time: whole, it was more than a stack holds.
         procedure Put_Repeated (Name : String; C : Character; Count : Natural; Tail : String) is
            F     : Ada.Streams.Stream_IO.File_Type;
            Slice : constant String (1 .. 65_536) := [others => C];
            Left  : Natural := Count;
         begin
            Ada.Streams.Stream_IO.Create (F, Ada.Streams.Stream_IO.Out_File, Name);
            while Left > 0 loop
               String'Write (Ada.Streams.Stream_IO.Stream (F), Slice (1 .. Natural'Min (Left, Slice'Length)));
               Left := Left - Natural'Min (Left, Slice'Length);
            end loop;
            String'Write (Ada.Streams.Stream_IO.Stream (F), Tail);
            Ada.Streams.Stream_IO.Close (F);
         end Put_Repeated;
         Huge_Path : constant String := Dir & "/huge.log";
         Lines     : Ada.Strings.Unbounded.Unbounded_String;
      begin
         for Count in 1 .. 100_000 loop
            Ada.Strings.Unbounded.Append
              (Lines, (if Count = 70_000 then "the needle"
                       else "a line of the log, long enough that the whole is past four mebibytes") & ASCII.LF);
         end loop;
         Put (Huge_Path, Ada.Strings.Unbounded.To_String (Lines));
         Assert (Has (Ed.Search_File (Huge_Path, "needle"), "70000: the needle")
                 and then Has (Ed.Read_Range (Huge_Path, 70_000, 70_001), "70000: the needle")
                 and then not Ed.Read_Range (Huge_Path, 70_000, 70_001).Failed,
                 "a file too large to read whole was not read by its lines or searched: "
                 & Ada.Strings.Unbounded.To_String (Ed.Search_File (Huge_Path, "needle").Text));
         --  Its first line longer than an answer holds is shown in part:
         --  shown as nothing, it was asked for again and again. And one
         --  past what a line is held to says so, where nothing was found.
         Put_Repeated (Huge_Path, 'x', 5_000_000, ASCII.LF & "second" & ASCII.LF);
         Assert (Has (Ed.Read_Range (Huge_Path, 1, 1), "is longer than can be shown"),
                 "a long first line of a large file was not shown in part: "
                 & Ada.Strings.Unbounded.To_String (Ed.Read_Range (Huge_Path, 1, 1).Text)
                     (1 .. Natural'Min (200, Ada.Strings.Unbounded.Length (Ed.Read_Range (Huge_Path, 1, 1).Text))));
         Put_Repeated (Huge_Path, 'y', 17_000_000, "needle" & ASCII.LF);
         Assert (Has (Ed.Search_File (Huge_Path, "needle"), "in what was read"),
                 "a search of a line read only in part said no line holds it");
         --  Bytes are not text, however large: given as lines, a binary
         --  file was handed to the model raw.
         Put_Repeated (Huge_Path, 'z', 5_000_000, ASCII.NUL & "tail" & ASCII.LF);
         Assert (Ed.Read_Range (Huge_Path, 1, 2).Failed and then Has (Ed.Read_Range (Huge_Path, 1, 2), "not text")
                 and then Has (Ed.Search_File (Huge_Path, "tail"), "not text"),
                 "a large file of bytes was read by its lines");
         --  Nor sent round to tools that cannot change it.
         Assert (Has (Ed.Edit (Huge_Path, "z", "y", ""), "no tool here changes it")
                 or else Has (Ed.Edit (Huge_Path, "z", "y", ""), "not text"),
                 "a file too large to edit sent the model to another tool: "
                 & Ada.Strings.Unbounded.To_String (Ed.Edit (Huge_Path, "z", "y", "").Text));
         Ada.Directories.Delete_File (Huge_Path);
      end;
      --  A range of long lines is held to what one answer holds, and says
      --  where to read on; a line longer than all of it is shown in part.
      --  Held to the lines alone, it was too large to return, every time.
      declare
         Long_Path : constant String := Dir & "/long.txt";
         Long_Line : constant String := [1 .. 20_000 => 'x'];
      begin
         Put (Long_Path, Long_Line & ASCII.LF & Long_Line & ASCII.LF & Long_Line & ASCII.LF);
         declare
            Got : constant Ed.Said := Ed.Read_Range (Long_Path, 1, 3);
         begin
            Assert (not Got.Failed and then Got.Truncated and then Has (Got, "1: x")
                    and then not Has (Got, "2: x") and then Has (Got, "read on from line 2")
                    and then Ada.Strings.Unbounded.Length (Got.Text) <= Model_Runner.Tools.Max_Call_Bytes - 1024,
                    "a range of long lines was not held to one answer");
         end;
         Put (Long_Path, [1 .. 40_000 => 'y'] & ASCII.LF & "z" & ASCII.LF);
         declare
            Got : constant Ed.Said := Ed.Read_Range (Long_Path, 1, 2);
         begin
            Assert (not Got.Failed and then Has (Got, "1: y") and then Has (Got, "is longer than can be shown")
                    and then Has (Got, "read on from line 2")
                    and then Ada.Strings.Unbounded.Length (Got.Text) <= Model_Runner.Tools.Max_Call_Bytes - 1024,
                    "a line longer than one answer was not shown in part");
         end;
      end;
      --  A search is held to what one answer holds, as a range is: a
      --  hundred hits of long paths and lines were too large to return.
      declare
         Deep  : constant String := Dir & "/" & [1 .. 140 => 'd'];
         Lines : Ada.Strings.Unbounded.Unbounded_String;
      begin
         Ada.Directories.Create_Path (Deep);
         for Count in 1 .. 100 loop
            Ada.Strings.Unbounded.Append (Lines, "needle " & [1 .. 250 => 'n'] & ASCII.LF);
         end loop;
         Put (Deep & "/hay.txt", Ada.Strings.Unbounded.To_String (Lines));
         declare
            Got : constant Ed.Said := Ed.Search_Code (Dir, "needle");
         begin
            Assert (not Got.Failed and then Got.Truncated
                    and then Ada.Strings.Unbounded.Length (Got.Text) <= Model_Runner.Tools.Max_Call_Bytes - 1024,
                    "a search of long paths and lines was not held to one answer:"
                    & Ada.Strings.Unbounded.Length (Got.Text)'Image);
         end;
         Ada.Directories.Delete_Tree (Deep);
      end;
      Assert (Has (Ed.Search_File (Path, "Twice"), "6: ")
              and then Has (Ed.Search_File (Path, "nowhere"), "no line"),
              "a search of a file did not give the lines that hold it");
      Assert (Has (Ed.Search_Code (Dir, "Twice"), "calc.adb:6:"),
              "a search of a tree did not give path and line");
      --  A regular text search is bounded by its hit count independently
      --  of the byte bound, and tells the caller that only the first hits
      --  were returned.
      declare
         Hits_Path : constant String := Dir & "/many_hits.txt";
         Lines     : Ada.Strings.Unbounded.Unbounded_String;
         Got       : Ed.Said;
      begin
         for Count in 1 .. 101 loop
            Ada.Strings.Unbounded.Append (Lines, "needle" & ASCII.LF);
         end loop;
         Put (Hits_Path, Ada.Strings.Unbounded.To_String (Lines));
         Got := Ed.Search_File (Hits_Path, "needle");
         Assert (not Got.Failed and then Got.Truncated and then Has (Got, "only; a longer pattern"),
                 "a file search was not bounded at its hit limit");
      end;
      --  A search for a file's name that no file holds says the file is
      --  there: "no file holds that" was read as no such file.
      Assert (Has (Ed.Search_Code (Dir, "calc.adb"), "there is a file of that name")
              and then Has (Ed.Search_Code (Dir, "calc.adb"), "calc.adb")
              and then not Has (Ed.Search_Code (Dir, "nowhere.md"), "of that name"),
              "a search for a file's name did not say the file is there: "
              & Ada.Strings.Unbounded.To_String (Ed.Search_Code (Dir, "calc.adb").Text));

      --  Too large to read whole, and not text: said, not read.
      declare
         Huge : constant String := Dir & "/huge.log";
         F    : Ada.Text_IO.File_Type;
         Line : constant String (1 .. 1023) := [others => 'x'];
         Text : Ada.Strings.Unbounded.Unbounded_String;
         Got  : E.Error_Info;
      begin
         Ada.Text_IO.Create (F, Ada.Text_IO.Out_File, Huge);
         for Index in 1 .. Ed.Text_Most / 1024 + 1 loop
            Ada.Text_IO.Put_Line (F, Line);
         end loop;
         Ada.Text_IO.Close (F);
         Ed.Read_Text (Huge, Text, Got);
         Assert (E."=" (Got.Code, E.IO_File_Too_Large),
                 "a file past the bound was read whole");
         Put (Dir & "/blob.bin", "ab" & ASCII.NUL & "cd");
         Ed.Read_Text (Dir & "/blob.bin", Text, Got);
         Assert (E."=" (Got.Code, E.IO_Read_Failed), "a binary file was read as text");
      end;

      --  Not there as given, but there line for line with the spaces at the
      --  lines' ends left out, and in one place: edited there, the new text
      --  moved to the file's indentation and said so. In two places, not.
      declare
         Loose_Path : constant String := Dir & "/loose.adb";
      begin
         Put (Loose_Path,
              "procedure P is" & ASCII.LF & "begin" & ASCII.LF & "   X := 1;" & ASCII.LF
              & "   Y := 2;" & ASCII.LF & "end P;" & ASCII.LF);
         declare
            Before : Ada.Strings.Unbounded.Unbounded_String;
            Text   : Ada.Strings.Unbounded.Unbounded_String;
            Got    : E.Error_Info;
         begin
            Ed.Read_Text (Loose_Path, Before, Got);
            declare
               --  The file's own line ending -- CRLF where the host writes
               --  text so -- on the lines put in.
               Was  : constant String := Ada.Strings.Unbounded.To_String (Before);
               At_X : constant Natural := Ada.Strings.Fixed.Index (Was, "   X := 1;");
               At_Y : constant Natural := Ada.Strings.Fixed.Index (Was, "   Y := 2;");
               Ends : constant String :=
                 (if Was (At_X + 10) = ASCII.CR then ASCII.CR & ASCII.LF else [1 => ASCII.LF]);
               Want : constant String :=
                 Was (Was'First .. At_X - 1) & "   X := 3;" & Ends & "   Y := 4;"
                 & Was (At_Y + 10 .. Was'Last);
               Done : constant Ed.Said :=
                 Ed.Edit (Loose_Path, "    X := 1;" & ASCII.LF & "    Y := 2;",
                          "    X := 3;" & ASCII.LF & "    Y := 4;", "");
            begin
               Ed.Read_Text (Loose_Path, Text, Got);
               Assert (not Done.Failed and then Has (Done, "matched with the spaces")
                       and then Ada.Strings.Unbounded.To_String (Text) = Want,
                       "a passage there but for its lines' indentation was not edited in the file's: "
                       & Ada.Strings.Unbounded.To_String (Done.Text) & " -> "
                       & Ada.Strings.Unbounded.To_String (Text));
            end;
         end;
         --  Matched loosely, and what it would put there is what is there:
         --  said unchanged, not edited.
         declare
            Same : constant Ed.Said := Ed.Edit (Loose_Path, "    X := 3;", "    X := 3;", "");
         begin
            Assert (not Same.Failed and then not Same.Changed and then Has (Same, "unchanged"),
                    "a loose edit that changed nothing was said to have edited: "
                    & Ada.Strings.Unbounded.To_String (Same.Text));
         end;
         Put (Loose_Path, "   A := 1;" & ASCII.LF & "   A := 1;" & ASCII.LF);
         declare
            Twice : constant Ed.Said := Ed.Edit (Loose_Path, "    A := 1;", "    A := 2;", "");
         begin
            --  Said to be there twice, and where -- not "not there".
            Assert (Twice.Failed and then Has (Twice, "2 times, at lines 1, 2"),
                    "a passage there loosely in two places was edited in one, or not said to be in two: "
                    & Ada.Strings.Unbounded.To_String (Twice.Text));
         end;
      end;
      --  New lines for a passage that starts after a line's indentation:
      --  set at that indentation, each kept where it stood from the first,
      --  whether the first was given with no indentation or its own; lines
      --  given already standing there are put in as given.
      declare
         Laid_Path : constant String := Dir & "/laid.adb";

         --  The file, its line ends read as LF: a host may write CRLF.
         function Now return String is
            Text : Ada.Strings.Unbounded.Unbounded_String;
            Got  : E.Error_Info;
            Kept : Ada.Strings.Unbounded.Unbounded_String;
         begin
            Ed.Read_Text (Laid_Path, Text, Got);
            for C of Ada.Strings.Unbounded.To_String (Text) loop
               if C /= ASCII.CR then
                  Ada.Strings.Unbounded.Append (Kept, C);
               end if;
            end loop;
            return Ada.Strings.Unbounded.To_String (Kept);
         end Now;

         procedure Try (New_Text, Want, Why : String) is
            Done : Ed.Said;
         begin
            Put (Laid_Path, "begin" & ASCII.LF & "   return A + B;" & ASCII.LF & "end P;" & ASCII.LF);
            Done := Ed.Edit (Laid_Path, "return A + B;", New_Text, "");
            Assert (not Done.Failed
                    --  Put ends the file with a line break of its own.
                    and then Ada.Strings.Fixed.Index
                               (Now, "begin" & ASCII.LF & Want & ASCII.LF & "end P;" & ASCII.LF) = 1,
                    Why & ": " & Ada.Strings.Unbounded.To_String (Done.Text) & " -> " & Now);
         end Try;

         Laid : constant String :=
           "   if X then" & ASCII.LF & "      return 1;" & ASCII.LF & "   end if;";
      begin
         Try ("if X then" & ASCII.LF & "   return 1;" & ASCII.LF & "end if;", Laid,
              "new lines given from the margin were not set at the line's indentation");
         Try ("   if X then" & ASCII.LF & "      return 1;" & ASCII.LF & "   end if;", Laid,
              "new lines given with an indentation of their own went in at twice it");
         Try ("return A + B;" & ASCII.LF & "   null;", "   return A + B;" & ASCII.LF & "   null;",
              "new lines given already standing at the line's indentation were moved");
         --  An old_text of more than one line, matched exactly, gives its
         --  later lines as the file has them, and the new ones alike: a
         --  later line left of the first's indentation is where it stands.
         Put (Laid_Path, "begin" & ASCII.LF & Laid & ASCII.LF & "end P;" & ASCII.LF);
         declare
            Done : constant Ed.Said :=
              Ed.Edit (Laid_Path, "return 1;" & ASCII.LF & "   end if;", "return 2;" & ASCII.LF & "   end if;", "");
         begin
            Assert (not Done.Failed
                    and then Ada.Strings.Fixed.Index
                               (Now, "begin" & ASCII.LF & "   if X then" & ASCII.LF & "      return 2;" & ASCII.LF
                                & "   end if;" & ASCII.LF & "end P;") = 1,
                    "new lines for an old_text of several lines were moved off the file's layout: " & Now);
         end;
      end;
      --  An exact edit that leaves the file as it was is said unchanged:
      --  told it edited, it was counted a change.
      declare
         Same_Path : constant String := Dir & "/same.adb";
      begin
         Put (Same_Path, "begin" & ASCII.LF & "    X := 1;" & ASCII.LF & "    Y := 2;" & ASCII.LF);
         declare
            Done : constant Ed.Said :=
              Ed.Edit (Same_Path, "X := 1;" & ASCII.LF & "    Y := 2;", "    X := 1;" & ASCII.LF & "    Y := 2;", "");
         begin
            Assert (not Done.Failed and then not Done.Changed and then Has (Done, "unchanged"),
                    "an edit that left the file as it was was said to change it: "
                    & Ada.Strings.Unbounded.To_String (Done.Text));
         end;
      end;
      --  A loose edit at the end of a file with no last line break adds
      --  none.
      declare
         End_Path   : constant String := Dir & "/end.txt";
         Bytes_File : Ada.Streams.Stream_IO.File_Type;
      begin
         Ada.Directories.Delete_File (Dir & "/same.adb");
         Ada.Streams.Stream_IO.Create (Bytes_File, Ada.Streams.Stream_IO.Out_File, End_Path);
         String'Write (Ada.Streams.Stream_IO.Stream (Bytes_File), "a" & ASCII.LF & "b" & ASCII.LF & "c");
         Ada.Streams.Stream_IO.Close (Bytes_File);
         declare
            Done : constant Ed.Said := Ed.Edit (End_Path, "b " & ASCII.LF & "c", "B" & ASCII.LF & "C", "");
            Text : Ada.Strings.Unbounded.Unbounded_String;
            Got  : E.Error_Info;
         begin
            Ed.Read_Text (End_Path, Text, Got);
            Assert (not Done.Failed
                    and then Ada.Strings.Unbounded.To_String (Text) = "a" & ASCII.LF & "B" & ASCII.LF & "C",
                    "a loose edit at the end of a file with no last line break added one: "
                    & Ada.Strings.Unbounded.To_String (Done.Text));
         end;
      end;
      --  Not there: said with the file's lines where a line of it stands.
      declare
         Gone_Path : constant String := Dir & "/gone.adb";
      begin
         Put (Gone_Path, "begin" & ASCII.LF & "   X := 1;" & ASCII.LF & "   Y := 2;" & ASCII.LF & "end P;" & ASCII.LF);
         declare
            Missed : constant Ed.Said := Ed.Edit (Gone_Path, "   W := 0;" & ASCII.LF & "   X := 1;" & ASCII.LF
                                                  & "   Z := 9;", "x", "");
         begin
            Assert (Missed.Failed and then Has (Missed, "where its line 2 is, the file reads:")
                    and then Has (Missed, ASCII.LF & "1: begin" & ASCII.LF & "2:    X := 1;")
                    and then Has (Missed, "4: end P;"),
                    "a passage not there was not said with the lines where it would be: "
                    & Ada.Strings.Unbounded.To_String (Missed.Text));
         end;
         Assert (not Has (Ed.Edit (Gone_Path, "Q := 7;", "x", ""), "the file reads"),
                 "a passage none of whose lines is there was said with lines");
         --  One line of it otherwise there: that line named, and the file's.
         declare
            Near : constant Ed.Said :=
              Ed.Edit (Gone_Path, "begin" & ASCII.LF & "   X := 1;" & ASCII.LF & "   Y := 3;", "x", "");
         begin
            Assert (Near.Failed
                    and then Has (Near, "old_text's line 3, ""Y := 3;"", is not the file's line 3, ""Y := 2;"""
                                        & " -- the rest of it matches"),
                    "the one line of a passage the file has otherwise was not named: "
                    & Ada.Strings.Unbounded.To_String (Near.Text));
         end;
         --  Its front there and its back further on, lines between them it
         --  has not: those named, and the block as it now stands.
         Put (Gone_Path, "   if A then" & ASCII.LF & "      X := 1;" & ASCII.LF & "   else" & ASCII.LF
              & "      if B then" & ASCII.LF & "         Y := 2;" & ASCII.LF & "      end if;" & ASCII.LF
              & "      Z := 3;" & ASCII.LF & "   end if;" & ASCII.LF);
         declare
            Split : constant Ed.Said :=
              Ed.Edit (Gone_Path, "if A then" & ASCII.LF & "   X := 1;" & ASCII.LF & "else" & ASCII.LF
                                  & "   Z := 3;" & ASCII.LF & "end if;", "x", "");
         begin
            Assert (Split.Failed
                    and then Has (Split, "but the file has lines 4 to 6 between them, which old_text has not")
                    and then Has (Split, "The block as the file holds it now is lines 1 to 8"),
                    "lines put in the middle of a passage were not named: "
                    & Ada.Strings.Unbounded.To_String (Split.Text));
         end;
      end;
      --  Copied from a check's quotation, its front and its hint with it:
      --  taken off, and the edit made.
      declare
         Quoted_Path : constant String := Dir & "/quoted.adb";
         Text        : Ada.Strings.Unbounded.Unbounded_String;
         Got         : E.Error_Info;
      begin
         Put (Quoted_Path, "   if A = B then" & ASCII.LF & "      X := 1;");
         declare
            Done : constant Ed.Said :=
              Ed.Edit (Quoted_Path, "src/quoted.adb line 1 is: if A = B then -- in Ada: =, not ==",
                       "if A /= B then", "");
         begin
            Ed.Read_Text (Quoted_Path, Text, Got);
            Assert (not Done.Failed and then Has (Done, "was taken off old_text")
                    and then Logical (Ada.Strings.Unbounded.To_String (Text))
                               in "   if A /= B then" & ASCII.LF & "      X := 1;"
                                | "   if A /= B then" & ASCII.LF & "      X := 1;" & ASCII.LF,
                    "old_text copied with a check's quotation was not edited: "
                    & Ada.Strings.Unbounded.To_String (Done.Text) & " / " & Ada.Strings.Unbounded.To_String (Text));
         end;
      end;
      --  Spelled in an Ada file as another language spells it: read as
      --  Ada, new_text written so too, strings and comments left as given.
      declare
         Spelled_Path : constant String := Dir & "/spelled.adb";
         Text         : Ada.Strings.Unbounded.Unbounded_String;
         Got          : E.Error_Info;
      begin
         Put (Spelled_Path, "   if A then" & ASCII.LF & "      X := 1;" & ASCII.LF & "   elsif B /= C then");
         declare
            Done : constant Ed.Said :=
              Ed.Edit (Spelled_Path, "   elif B != C then", "   elif B == C && D then  -- not ""elif""", "");
         begin
            Ed.Read_Text (Spelled_Path, Text, Got);
            Assert (not Done.Failed and then Has (Done, "read as Ada spells it")
                    and then Logical (Ada.Strings.Unbounded.To_String (Text))
                               in "   if A then" & ASCII.LF & "      X := 1;" & ASCII.LF
                                    & "   elsif B = C and then D then  -- not ""elif"""
                                | "   if A then" & ASCII.LF & "      X := 1;" & ASCII.LF
                                    & "   elsif B = C and then D then  -- not ""elif""" & ASCII.LF,
                    "old_text spelled as another language was not read as Ada: "
                    & Ada.Strings.Unbounded.To_String (Done.Text) & " / " & Ada.Strings.Unbounded.To_String (Text));
         end;
      end;

      --  There twice, exactly or loosely: edited where it starts within
      --  the lines last read, where only one place does; refused without.
      declare
         Twice_Path : constant String := Dir & "/twice.adb";
         Text       : Ada.Strings.Unbounded.Unbounded_String;
         Got        : E.Error_Info;
      begin
         Put (Twice_Path, "   A := 1;" & ASCII.LF & "   B := 2;" & ASCII.LF & "   A := 1;" & ASCII.LF);
         declare
            Exact : constant Ed.Said := Ed.Edit (Twice_Path, "A := 1;", "A := 3;", "", "", 2, 3);
         begin
            Ed.Read_Text (Twice_Path, Text, Got);
            Assert (not Exact.Failed and then Has (Exact, "within the lines you last read")
                    and then Ada.Strings.Fixed.Index (Ada.Strings.Unbounded.To_String (Text), "A := 1;") > 0
                    and then Ada.Strings.Fixed.Index (Ada.Strings.Unbounded.To_String (Text), "A := 3;")
                             > Ada.Strings.Fixed.Index (Ada.Strings.Unbounded.To_String (Text), "B := 2;"),
                    "a passage there twice was not edited where the lines last read hold it: "
                    & Ada.Strings.Unbounded.To_String (Exact.Text));
         end;
         Put (Twice_Path, "   A := 1;" & ASCII.LF & "   B := 2;" & ASCII.LF & "   A := 1;" & ASCII.LF);
         declare
            Loose : constant Ed.Said := Ed.Edit (Twice_Path, "    A := 1;", "    A := 3;", "", "", 1, 2);
         begin
            Ed.Read_Text (Twice_Path, Text, Got);
            Assert (not Loose.Failed and then Has (Loose, "within the lines you last read")
                    and then Ada.Strings.Fixed.Index (Ada.Strings.Unbounded.To_String (Text), "A := 3;")
                             < Ada.Strings.Fixed.Index (Ada.Strings.Unbounded.To_String (Text), "B := 2;"),
                    "a passage there twice loosely was not edited where the lines last read hold it: "
                    & Ada.Strings.Unbounded.To_String (Loose.Text));
         end;
         Put (Twice_Path, "   A := 1;" & ASCII.LF & "   B := 2;" & ASCII.LF & "   A := 1;" & ASCII.LF);
         Assert (Ed.Edit (Twice_Path, "A := 1;", "A := 4;", "").Failed
                 and then Ed.Edit (Twice_Path, "A := 1;", "A := 4;", "", "", 1, 3).Failed,
                 "a passage there twice was edited with no lines read, or lines holding both, to tell which");
      end;
      Ada.Directories.Delete_Tree (Dir);
   end Files_Are_Edited_In_Part;

   --  One runtime, configured two ways: what a run's agent and a project's
   --  are offered comes from one registry by their capabilities, and a call
   --  is let through by the same; a helper is asked by one contract and its
   --  outputs checked by one check; a program's failure is said with its
   --  exit status and what it wrote to its standard error.
   procedure One_Runtime_For_Every_Agent
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Rg renames Model_Runner.Tools.Registry;
      package Rt renames Model_Runner.Agent_Runtime;
      package Pr renames Model_Runner.Processes;
      use type Model_Runner.Tools.Runner.Call_Kind;

      function Has (Text, Part : String) return Boolean is (Ada.Strings.Fixed.Index (Text, Part) > 0);

      Reading : constant Rg.Capabilities := [Rg.Read_Files => True, others => False];
      Working : constant Rg.Capabilities :=
        [Rg.Read_Files | Rg.Write_Files | Rg.Project_Graph | Rg.Project_Checks => True, others => False];
   begin
      --  A failure that said a lot on both streams is told cut, within
      --  what an answer may hold -- not refused as too large to tell.
      declare
         Loud : constant Pr.Result :=
           (Started => True, Stopped => False, Overflowed => False, Exit_Status => 2,
            Output => Ada.Strings.Unbounded.To_Unbounded_String ([1 .. 30_000 => 'o']),
            Errors => Ada.Strings.Unbounded.To_Unbounded_String ([1 .. 20_000 => 'e']),
            Truncated => False);
         Said : constant String := Pr.Told (Loud, "'make'");
      begin
         Assert (Said'Length <= Model_Runner.Tools.Max_Call_Bytes and then Has (Said, "bytes left out")
                 and then Has (Said, "exit status 2"),
                 "a long failure was told past what an answer may hold:" & Said'Length'Image);
      end;
      --  Offered by capability: reading alone is offered read_file,
      --  list_directory and find -- find by text only, with no graph -- and
      --  nothing that writes; a project's agent is offered the graph's
      --  kinds, the checks, and the writes.
      Assert (Has (Rg.Offered (Reading), """read_file""") and then Has (Rg.Offered (Reading), """find""")
              and then not Has (Rg.Offered (Reading), """edit_file""")
              and then not Has (Rg.Offered (Reading), """references""")
              and then not Has (Rg.Offered (Reading), """read_range"""),
              "a reading agent was offered what it cannot do, or a tool find took over");
      Assert (Has (Rg.Offered (Working), """references""") and then Has (Rg.Offered (Working), """run_checks""")
              and then Has (Rg.Offered (Working), """edit_file""")
              and then not Has (Rg.Offered (Working), """delegate"""),
              "a project's agent was not offered the graph, the checks and the writes, or was offered a helper");
      --  Let through by the same: a known tool whose capability it has,
      --  and a tool find took over still runs by name.
      Assert (Rg.Allows (Reading, "read_file") and then Rg.Allows (Reading, "search_code")
              and then not Rg.Allows (Reading, "write_file") and then not Rg.Allows (Working, "shell")
              and then not Rg.Allows (Working, "no_such_tool"),
              "a call was let through against the capabilities that chose the offer");
      Assert (Rg.Kind_Of ("find") = Model_Runner.Tools.Runner.Reads
              and then Rg.Kind_Of ("edit_file") = Model_Runner.Tools.Runner.Changes
              and then Rg.Kind_Of ("now") = Model_Runner.Tools.Runner.Varies,
              "a tool's kind was not the registry's");

      --  One contract: the brief says each part as what it is, and the
      --  outputs are checked by what they hold.
      declare
         Found   : Boolean;
         Asked   : constant Rt.Contract :=
           Rt.Contract_Of ("{""task"": ""write the notes"", ""outputs"": [""obj/rt_a.txt"", ""obj/rt_b.txt""],"
                           & " ""inputs"": [""docs/my notes.md""], ""acceptance"": ""both exist""}", Found);
         Outputs : constant Rt.Paths.Vector := Asked.Outputs;
         Before  : Rt.Paths.Vector;
         F       : Ada.Text_IO.File_Type;
      begin
         Assert (Found and then Has (Rt.Brief (Asked), "write the notes")
                 and then Has (Rt.Brief (Asked), "Write: obj/rt_a.txt")
                 and then Has (Rt.Brief (Asked), "Done when: both exist")
                 and then Natural (Outputs.Length) = 2
                 and then Has (Rt.Brief (Asked), "Start from: docs/my notes.md")
                 and then Ada.Strings.Unbounded.Length (Asked.Refusal) = 0,
                 "a helper's contract was not briefed as what it is: " & Rt.Brief (Asked));
         if Ada.Directories.Exists ("obj/rt_a.txt") then
            Ada.Directories.Delete_File ("obj/rt_a.txt");
         end if;
         if Ada.Directories.Exists ("obj/rt_b.txt") then
            Ada.Directories.Delete_File ("obj/rt_b.txt");
         end if;
         Before := Rt.Prints (Outputs);
         Ada.Text_IO.Create (F, Ada.Text_IO.Out_File, "obj/rt_a.txt");
         Ada.Text_IO.Put_Line (F, "written");
         Ada.Text_IO.Close (F);
         Assert (Rt.Unwritten (Outputs, Before) = "obj/rt_b.txt",
                 "an output not written was not named, or a written one was: " & Rt.Unwritten (Outputs, Before));
         Ada.Directories.Delete_File ("obj/rt_a.txt");
         --  Read in the tree the helper writes in -- a workspace's -- not
         --  the process's directory: written there, an output is written.
         declare
            Tree : constant String := Ada.Directories.Full_Name ("obj/rt-tree");
         begin
            if Ada.Directories.Exists (Tree) then
               Ada.Directories.Delete_Tree (Tree);
            end if;
            Ada.Directories.Create_Path (Tree & "/obj");
            Before := Rt.Prints (Outputs, Tree);
            Ada.Text_IO.Create (F, Ada.Text_IO.Out_File, Tree & "/obj/rt_a.txt");
            Ada.Text_IO.Put_Line (F, "written in the tree");
            Ada.Text_IO.Close (F);
            Assert (Rt.Unwritten (Outputs, Before, Tree) = "obj/rt_b.txt"
                    and then Rt.Unwritten (Outputs, Rt.Prints (Outputs), "") = "obj/rt_a.txt, obj/rt_b.txt",
                    "an output written in the helper's tree was read in another: "
                    & Rt.Unwritten (Outputs, Before, Tree));
            Ada.Directories.Delete_Tree (Tree);
         end;
         --  What a task's words name that is not there: the note a parent
         --  that named no outputs is given. A path or a name.ext, its
         --  quotes and closing stop off, each once; one there, an address,
         --  a version number and plain words are not named.
         declare
            Said : constant String :=
              Rt.Named_But_Absent
                ("Write `docs/never.md` (from src/never.adb) and NOTES.txt, docs/never.md again;"
                 & " see https://example.org/x.md and version 2.5, and alire.toml.");
         begin
            Assert (Said = "docs/never.md, src/never.adb, NOTES.txt",
                    "the paths a task names that are not there were not read as they are: " & Said);
         end;
         --  A list argument is read as the list it is, and one written as
         --  a string is not taken for one.
         declare
            Items       : Model_Runner.Tools.Schemas.Choice_Lists.Vector;
            Given       : Boolean;
            Well_Formed : Boolean;
         begin
            Builtin.Text_List_Argument
              ("{""outputs"": [""a b.txt"", ""src/c.adb""]}", "outputs", Items, Given, Well_Formed);
            Assert (Given and then Well_Formed and then Natural (Items.Length) = 2
                    and then Items (1) = "a b.txt" and then Items (2) = "src/c.adb",
                    "a list of strings was not read as it is");
            Builtin.Text_List_Argument ("{""outputs"": ""a.txt""}", "outputs", Items, Given, Well_Formed);
            Assert (Given and then not Well_Formed and then Items.Is_Empty,
                    "a string was taken for a list");
            Builtin.Text_List_Argument
              ("{""outputs"": [""a.txt"", 2]}", "outputs", Items, Given, Well_Formed);
            Assert (Given and then not Well_Formed and then Items.Is_Empty,
                    "a mixed list was partially taken for a list of strings");
            Builtin.Text_List_Argument ("{""task"": ""t""}", "outputs", Items, Given, Well_Formed);
            Assert (not Given and then Well_Formed, "a list not given was said to be there");
         end;

         declare
            Found : Boolean;
         begin
            Assert (Builtin.Text_Argument ("{""path"": 2}", "path", Found) = "" and then not Found
                    and then Builtin.Text_Argument ("{""other"": ""x""}", "path", Found) = ""
                    and then not Found,
                    "a non-string or absent string argument was read as text");
         end;

         --  Outputs written as words are no list of paths: refused, not
         --  read for what might be one.
         declare
            Worded : constant Rt.Contract :=
              Rt.Contract_Of ("{""task"": ""t"", ""outputs"": ""write src/foo.adb; then docs/a.md""}", Found);
         begin
            Assert (Worded.Outputs.Is_Empty
                    and then Has (Ada.Strings.Unbounded.To_String (Worded.Refusal), "outputs is a list of file paths"),
                    "outputs written as words were read for paths, or not refused");
         end;
         Assert (Has (Rt.Helper_Rules, "status: done") and then Has (Rt.Helper_Opening ("reviewer"), "as its reviewer"),
                 "a helper was not told how to work and report");
         --  A schema given for arguments is known for one, with the names it
         --  requires -- or describes, where it requires none -- and values
         --  that happen to hold a "type" are not.
         Assert (Builtin.Schema_Given
                   ("{""type"": ""object"", ""properties"": {""path"": {}, ""content"": {}},"
                    & " ""required"": [""path"", ""content""]}") = "path, content"
                 and then Builtin.Schema_Given
                   ("{""type"": ""object"", ""properties"": {""scope"": {""type"": ""string""}}}") = "scope"
                 and then Builtin.Schema_Given ("{""type"": ""object"", ""properties"": {}}") = "(none)"
                 and then Builtin.Schema_Given ("{""type"": ""object"", ""path"": ""a.txt""}") = ""
                 and then Builtin.Schema_Given ("{""path"": ""a.txt""}") = "",
                 "a schema given for a call's arguments was misread");
      end;

      --  A program's failure, said with what the model needs to put it
      --  right; its success as it printed it; a long run stopped.
      declare
         Asked : Pr.Request;
         Ran   : Pr.Result;
      begin
         Asked.Program := Ada.Strings.Unbounded.To_Unbounded_String ("sh");
         Asked.Arguments.Append (Ada.Strings.Unbounded.To_Unbounded_String ("-c"));
         Asked.Arguments.Append
           (Ada.Strings.Unbounded.To_Unbounded_String ("echo out; echo 'calc.adb:4: bad' >&2; exit 3"));
         Ran := Pr.Run (Asked);
         Assert (Ran.Started and then Ran.Exit_Status = 3 and then not Pr.Succeeded (Ran)
                 and then Has (Pr.Told (Ran, "the tool command"), "exit status 3")
                 and then Has (Pr.Told (Ran, "the tool command"), "stderr:")
                 and then Has (Pr.Told (Ran, "the tool command"), "calc.adb:4: bad"),
                 "a failing program's exit status and standard error were not said: " & Pr.Told (Ran, "it"));
         Asked.Arguments.Replace_Element (2, Ada.Strings.Unbounded.To_Unbounded_String ("echo fine"));
         Ran := Pr.Run (Asked);
         Assert (Pr.Succeeded (Ran) and then Has (Pr.Told (Ran, "it"), "fine")
                 and then not Has (Pr.Told (Ran, "it"), "error"),
                 "a program that succeeded was not said as its output");
         Asked.Arguments.Replace_Element (2, Ada.Strings.Unbounded.To_Unbounded_String ("sleep 5"));
         Asked.Limit := 0.3;
         Ran := Pr.Run (Asked);
         Assert (Ran.Started and then Ran.Stopped, "a program past its limit was not stopped");
         Asked.Program := Ada.Strings.Unbounded.To_Unbounded_String ("no-such-program-anywhere");
         Ran := Pr.Run (Asked);
         Assert (not Ran.Started and then Has (Pr.Told (Ran, "it"), "could not be run"),
                 "a program not there was not said to be");
      end;

      --  find, here with no project: text in a file and in a tree; what
      --  asks a graph is said to need one.
      declare
         Runner : Builtin.Instance;
         Room   : String (1 .. Tools.Max_Call_Bytes);
         Last   : Natural;
         Status : E.Error_Info;
      begin
         Runner.Run ("find", "{""kind"": ""text"", ""query"": ""package Model_Runner.Tools.Registry"","
                     & " ""path"": ""../src/library""}", Room, Last, Status);
         Assert (Has (Room (1 .. Last), "model_runner-tools-registry.ads:"),
                 "find text did not find a line in a tree: " & Room (1 .. Natural'Min (Last, 300)));
         Runner.Run ("find", "{""kind"": ""symbol"", ""query"": ""Run""}", Room, Last, Status);
         Assert (Has (Room (1 .. Last), "error:") and then Has (Room (1 .. Last), "graph"),
                 "find symbol with no project did not say it needs one");
      end;
   end One_Runtime_For_Every_Agent;

   --  Every project command's line is read into a request by one reader,
   --  and the request written back reads as the same request.
   procedure Command_Lines_Read_Back
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Pc renames Model_Runner.CLI.Project_Commands;
      package Cl renames Model_Runner.CLI.Command_Lines;
      use type Cl.Request;
      Previous : constant String := Ada.Directories.Current_Directory;
      Directory : constant String := Previous & "/obj/command-reader-fixture";

      procedure Create_Project is
         package Cf renames Model_Runner.Framework.Configurations;
         package St renames Model_Runner.Framework.Stores;
         package Tk renames Model_Runner.Framework.Tasks;
         package Tp renames Model_Runner.Framework.Templates;
         Registry : Tp.Registry;
         Template : Tp.Template;
         Composed : Tp.Composition;
         Planned : Cf.Plan;
         Done : Cf.Outcome;
         Store : St.Store;
         Change : St.Transaction;
         Fields : Tk.Field_Map;
         Id : Ada.Strings.Unbounded.Unbounded_String;
         Status : E.Error_Info;
      begin
         Tp.Parse
           ("template = reader" & ASCII.LF & "name = Reader" & ASCII.LF
            & "description = Command reader fixture" & ASCII.LF & "version = 1" & ASCII.LF
            & "task_kind analysis = estimate?" & ASCII.LF & "map task_field.estimate = text" & ASCII.LF,
            "memory", Template, Status);
         Assert (E.Is_Ok (Status), "reader fixture template did not parse");
         Tp.Add (Registry, Template);
         Tp.Compose (Registry, "reader", Composed, Status);
         Assert (E.Is_Ok (Status), "reader fixture template did not compose");
         Cf.Prepare (Composed, Directory, Cf.Value_Maps.Empty_Map, Planned, Status);
         Assert (E.Is_Ok (Status), "reader fixture configuration did not prepare");
         Cf.Initialize (Store, Directory, Planned, Done, Status);
         Assert (E.Is_Ok (Status), "reader fixture project did not initialize");
         Fields.Include ("kind", "analysis");
         for Number in 1 .. 2 loop
            Fields.Include ("title", "Reader fixture" & Positive'Image (Number));
            Tk.Create (Store, Change, Fields, "user", "", Id, Status);
            Assert (E.Is_Ok (Status), "reader fixture task did not create");
            St.Commit (Store, Change, Status);
            Assert (E.Is_Ok (Status), "reader fixture task did not commit");
         end loop;
         St.Close (Store);
      exception
         when others =>
            St.Close (Store);
            raise;
      end Create_Project;

      type Line_Ref is access constant String;
      Lines : constant array (1 .. 9) of Line_Ref :=
        [new String'("/work TASK-017 profile=review"),
         new String'("/task new Count the stars kind=analysis notes=for the night sky"),
         new String'("/accept TASK-008,TASK-009"),
         new String'("/task note TASK-003 remember the ""quoted"" bit and a=b"),
         new String'("/reconfigure scalar.agents.max_steps=12 confirm=yes"),
         new String'("/req new ""Stars counted"" text=the stars are counted"),
         new String'("/config diff 3 5"),
         new String'("/why 7"),
         new String'("/history")];
   begin
      if Ada.Directories.Exists (Directory) then
         Ada.Directories.Delete_Tree (Directory);
      end if;
      Ada.Directories.Create_Path (Directory);
      --  Resolve identifiers against this fixture's native project and tasks,
      --  independently of any project above the checkout or test tree.
      Create_Project;
      Ada.Directories.Set_Directory (Directory);
      for Line of Lines loop
         declare
            Asked : constant Cl.Request := Pc.Request_Of (Line.all);
            Again : constant Cl.Request := Pc.Request_Of (Cl.Canonical (Asked));
         begin
            Assert (Again = Asked and then Cl.Canonical (Again) = Cl.Canonical (Asked),
                    "a command's line did not read back as the same request: " & Line.all
                    & " -> " & Cl.Canonical (Asked));
         end;
      end loop;
      --  And what the reader makes of a list and of a value that runs on.
      Assert (Natural (Pc.Request_Of ("/accept TASK-008,TASK-009").Positional.Length) = 2
              and then Pc.Request_Of ("/task new X notes=for the sky").Settings.First_Element
                       = "notes=for the sky",
              "a list was not split at its commas, or a value did not run on");
      --  A quoted value ends at its quote: a word after it is a word.
      declare
         Asked : constant Cl.Request := Pc.Request_Of ("/task new X notes=""for the sky"" extra");
      begin
         Assert (Asked.Settings.First_Element = "notes=for the sky"
                 and then Asked.Positional.Contains ("extra"),
                 "a quoted value took the word after its quote: " & Cl.Canonical (Asked));
         --  And said: notes="see" the file named a task "TASK-001 the file".
         Assert (Ada.Strings.Unbounded.To_String (Asked.Stray) = "extra", "a word after a quoted value was not said");
      end;
      --  IDs a comma apart, however typed, each as the project keeps it;
      --  text in quotes is text, never NAME=VALUE; --verbose and words
      --  matched to a title stay as typed.
      --  In a project that holds TASK-001 and TASK-002: outside one, an
      --  identifier held neither way stays as typed, and this read the
      --  checkout's own project state -- a clone without it failed.
      declare
         Here    : constant String := Ada.Directories.Current_Directory;
         Project : constant String := Ada.Directories.Full_Name ("obj/kept-ids");
      begin
         Ada.Directories.Create_Path (Project & "/.model_runner/tasks");
         Project_Tools.Files.Write_Raw_File (Project & "/.model_runner/tasks/TASK-001.rec", "");
         Project_Tools.Files.Write_Raw_File (Project & "/.model_runner/tasks/TASK-002.rec", "");
         Ada.Directories.Set_Directory (Project);
         declare
            Lower  : constant Cl.Request := Pc.Request_Of ("/task show task-1,task-2");
            Spaced : constant Cl.Request := Pc.Request_Of ("/work 1, 2");
            Equals : constant Cl.Request := Pc.Request_Of ("/task new ""a=b is broken"" kind=bugfix");
            Worded : constant Cl.Request := Pc.Request_Of ("/work fix issue 42");
         begin
            Assert (Lower.Positional.Contains ("TASK-001") and then Lower.Positional.Contains ("TASK-002"),
                    "a list in lower case was not read as tasks: " & Cl.Canonical (Lower));
            Assert (Spaced.Positional.Contains ("TASK-001") and then Spaced.Positional.Contains ("TASK-002"),
                    "1, 2 was not read as tasks: " & Cl.Canonical (Spaced));
            Assert (Equals.Positional.Contains ("a=b is broken")
                    and then Equals.Settings.First_Element = "kind=bugfix",
                    "quoted text was taken as a setting: " & Cl.Canonical (Equals));
            Assert (Worded.Positional.Contains ("42"),
                    "a number among words to match became a task: " & Cl.Canonical (Worded));
         end;
         Ada.Directories.Set_Directory (Here);
      exception
         when others =>
            Ada.Directories.Set_Directory (Here);
            raise;
      end;
      --  A setting quoted whole past the title is the setting; a word after
      --  a value closed in quotes is an operand where one is taken; a
      --  title's commas, and a quoted one's, are its own.
      declare
         Kind    : constant Cl.Request := Pc.Request_Of ("/task new Fix it ""component=parser core"" kind=bugfix");
         Blocked : constant Cl.Request := Pc.Request_Of ("/req block reason=""needs input"" 1");
         Titled  : constant Cl.Request := Pc.Request_Of ("/task new Fix TASK-1,TASK-2 overlap kind=bugfix");
         Quoted  : constant Cl.Request := Pc.Request_Of ("/task new ""TASK-1, then cleanup"" kind=bugfix");
      begin
         Assert (Kind.Settings.Contains ("component=parser core"),
                 "a setting quoted whole was taken as text: " & Cl.Canonical (Kind));
         Assert (Ada.Strings.Unbounded.To_String (Blocked.Stray) = ""
                 and then Blocked.Positional.Contains ("REQ-001"),
                 "an entry after a quoted reason was refused or not made an ID: " & Cl.Canonical (Blocked));
         Assert (Titled.Positional.Contains ("TASK-1,TASK-2"),
                 "a title's comma list was split into IDs: " & Cl.Canonical (Titled));
         Assert (Quoted.Positional.Contains ("TASK-1, then cleanup"),
                 "a quoted title was split at its comma: " & Cl.Canonical (Quoted));
      end;
      --  A quoted title after a setting is the title; numbers a comma apart
      --  are each a task to /accept; a title after a quoted value is no
      --  stray word, a word after the entry's quoted value is.
      declare
         Late   : constant Cl.Request := Pc.Request_Of ("/task new kind=bugfix ""a=b is broken""");
         Listed : constant Cl.Request := Pc.Request_Of ("/accept 1,2");
         After  : constant Cl.Request := Pc.Request_Of ("/task new notes=""see"" Fix lexer");
         Edited : constant Cl.Request := Pc.Request_Of ("/task edit TASK-001 notes=""see"" the file");
      begin
         Assert (Late.Positional.Contains ("a=b is broken"),
                 "a quoted title after a setting became a setting: " & Cl.Canonical (Late));
         Assert (Listed.Positional.Contains ("1") and then Listed.Positional.Contains ("2"),
                 "/accept 1,2 was not two tasks: " & Cl.Canonical (Listed));
         Assert (Ada.Strings.Unbounded.To_String (After.Stray) = "",
                 "a title after a quoted value was taken as stray: " & Cl.Canonical (After));
         Assert (Ada.Strings.Unbounded.To_String (Edited.Stray) = "the",
                 "a word after an edit's quoted value was not said: " & Cl.Canonical (Edited));
      end;
      --  A setting quoted whole ends where its quotes do: the number after
      --  it is the entry. A reason's list of tasks is its words.
      declare
         Whole  : constant Cl.Request := Pc.Request_Of ("/req block ""reason=needs input"" 1");
         Reason : constant Cl.Request :=
           Pc.Request_Of ("/task move TASK-005 blocked waiting for TASK-3,TASK-4");
      begin
         Assert (Whole.Positional.Contains ("REQ-001"),
                 "a number after a setting quoted whole stayed a number: " & Cl.Canonical (Whole));
         Assert (Reason.Positional.Contains ("TASK-3,TASK-4"),
                 "a reason's comma list was split: " & Cl.Canonical (Reason));
      end;
      --  A value that names rather than says runs on into nothing, and no
      --  value runs on into an ID: the word after it is a word.
      declare
         Work : constant Cl.Request := Pc.Request_Of ("/work profile=fast TASK-003");
         Made : constant Cl.Request := Pc.Request_Of ("/task new kind=code Fix parser");
         Note : constant Cl.Request := Pc.Request_Of ("/task edit TASK-003 notes=a spec-compliant reader");
         Init : constant Cl.Request := Pc.Request_Of ("/init generic check_command=make test");
      begin
         Assert (Work.Settings.First_Element = "profile=fast" and then Work.Positional.Contains ("TASK-003"),
                 "a setting took the ID after it: " & Cl.Canonical (Work));
         Assert (Made.Settings.First_Element = "kind=code" and then Made.Positional.Contains ("Fix"),
                 "a setting took the title after it: " & Cl.Canonical (Made));
         Assert (Note.Settings.First_Element = "notes=a spec-compliant reader",
                 "notes did not run on: " & Cl.Canonical (Note));
         Assert (Init.Settings.First_Element = "check_command=make test",
                 "a template's input to /init did not run on: " & Cl.Canonical (Init));
      end;
      --  A number a comma groups stays one; a list of bare numbers names
      --  tasks; a number in a reason stays a number; a quoted title after
      --  a setting that names loses its quotes; a backslash keeps a space.
      declare
         Rows   : constant Cl.Request := Pc.Request_Of ("/task new Support 1,000 users kind=code");
         Listed : constant Cl.Request := Pc.Request_Of ("/task show 3,4");
         Why    : constant Cl.Request := Pc.Request_Of ("/task reject 5 reason=fails 2 tests");
         Titled : constant Cl.Request := Pc.Request_Of ("/task new kind=code 'Fix parser'");
         Spaced : constant Cl.Request := Pc.Request_Of ("/bootstrap my\ notes.md");
      begin
         Assert (Rows.Positional.Contains ("1,000"), "a grouped number was split: " & Cl.Canonical (Rows));
         Assert (Listed.Positional.Contains ("TASK-003") and then Listed.Positional.Contains ("TASK-004"),
                 "a list of numbers was not read as tasks: " & Cl.Canonical (Listed));
         Assert (Why.Settings.First_Element = "reason=fails 2 tests",
                 "a number in a reason became an ID: " & Cl.Canonical (Why));
         Assert (Titled.Positional.Contains ("Fix parser"),
                 "a quoted title kept its quotes: " & Cl.Canonical (Titled));
         Assert (Spaced.Positional.Contains ("my notes.md"),
                 "an escaped space did not join the name: " & Cl.Canonical (Spaced));
      end;
      Ada.Directories.Set_Directory (Previous);
   exception
      when others =>
         Ada.Directories.Set_Directory (Previous);
         raise;
   end Command_Lines_Read_Back;

   --  Every built-in tool answers the same way every time.
   procedure Answers_Are_Fixed
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
   begin
      Assert
        (Answer ("calculator", "{""a"": 47, ""op"": ""*"", ""b"": 89}")
         = "4183",
         "the calculator did not multiply");
      Assert
        (Answer ("calculator", "{""a"": 10, ""op"": ""-"", ""b"": 4}")
         = "6",
         "the calculator did not subtract");
      Assert
        (Answer ("calculator", "{""a"": 5, ""op"": ""/"", ""b"": 0}")
         = "error: division by zero",
         "the calculator divided by zero");
      Assert
        (Answer ("string_length", "{""text"": ""hello""}") = "5",
         "string_length miscounted");
      Assert
        (Answer ("reverse_text", "{""text"": ""abc""}") = "cba",
         "reverse_text did not reverse");
      Assert
        (Answer ("lookup", "{""key"": ""capital_of_france""}") = "Paris",
         "lookup did not find the fact");
      Assert
        (Answer ("base64_encode", "{""text"": ""ab""}") = "YWI="
         and then Answer ("base64_decode", "{""text"": ""YQ==""}") = "a"
         and then Answer ("base64_decode", "{""text"": ""YWI=""}") = "ab"
         and then Answer ("base64_decode", "{""text"": ""YWJj""}") = "abc",
         "base64 did not decode one-, two-, and three-byte groups");
      Assert
        (Answer ("nonesuch", "{}")
           (1 .. 5) = "error",
         "an unknown tool was not reported as one");
   end Answers_Are_Fixed;

   --  The definitions read as the four tools they describe.
   procedure Definitions_Read
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Defs   : Tools.Definitions;
      Status : E.Error_Info;
   begin
      Tools.Read (Defs, Builtin.Definitions_Text, Status);
      Assert (E.Is_Ok (Status), "the built-in definitions would not read");
      Assert (Tools.Count (Defs) = 4, "the definitions are not four tools");
      Assert (Tools.Offers (Defs, "calculator"), "calculator is not offered");
      Assert (Tools.Offers (Defs, "lookup"), "lookup is not offered");
      Assert (not Tools.Offers (Defs, "danger"),
              "a tool nobody defined is offered");
      Tools.Close (Defs);

      --  The full set reads too, and offers the tools that reach the world.
      declare
         All_Defs : Tools.Definitions;
         Rules    : G.Compiled;
         G_Status : E.Error_Info;
      begin
         Tools.Read (All_Defs, Builtin.All_Definitions_Text, Status);
         Assert (E.Is_Ok (Status), "the full definitions would not read");
         Assert (Tools.Count (All_Defs) = 23,
                 "the full set is not twenty-three tools");
         Assert (Tools.Offers (All_Defs, "todo"), "todo is not offered");
         Assert (Tools.Offers (All_Defs, "shell"), "shell is not offered");
         Assert (Tools.Offers (All_Defs, "http_get"),
                 "http_get is not offered");
         Assert (Tools.Offers (All_Defs, "memory_put"),
                 "memory_put is not offered");
         Assert (Tools.Offers (All_Defs, "retrieve"),
                 "retrieve is not offered");
         Assert (Tools.Offers (All_Defs, "delegate"),
                 "delegate is not offered");
         Assert (Tools.Offers (All_Defs, "ask_user"),
                 "ask_user is not offered");

         --  The grammar compiles over the full set (the tight form, which
         --  the rule bound is now wide enough to hold -- see Full_Set_Is_Tight).
         Constraint.Compile_Call_Grammar (All_Defs, Rules, G_Status);
         Assert (E.Is_Ok (G_Status) and then G.Is_Ready (Rules),
                 "the call grammar would not compile over the full set");
         G.Close (Rules);
         Tools.Close (All_Defs);
      end;
   end Definitions_Read;

   --  The stateless new pure tools answer the same way every time.
   procedure Pure_Additions
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
   begin
      Assert (Answer ("base64_encode", "{""text"":""hi""}") = "aGk=",
              "base64_encode is wrong");
      Assert (Answer ("base64_decode", "{""text"":""aGk=""}") = "hi",
              "base64_decode did not round-trip");
   end Pure_Additions;

   --  Memory keeps what one call wrote for a later call to read.
   procedure Memory_Round_Trips
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Runner : Builtin.Instance;
      Room   : String (1 .. Tools.Max_Call_Bytes);
      Last   : Natural;
      Status : E.Error_Info;
   begin
      Runner.Run ("memory_put", "{""key"":""x"",""value"":""42""}",
                  Room, Last, Status);
      Assert (E.Is_Ok (Status) and then Room (1 .. Last) = "ok",
              "memory_put did not accept the note");
      Runner.Run ("memory_get", "{""key"":""x""}", Room, Last, Status);
      Assert (E.Is_Ok (Status) and then Room (1 .. Last) = "42",
              "memory_get did not recall what was put");
      Runner.Run ("memory_get", "{""key"":""nope""}", Room, Last, Status);
      Assert (Room (1 .. Last) (1 .. 5) = "error",
              "memory_get invented a value for an unknown key");
   end Memory_Round_Trips;

   --  With no delegator wired -- the state of a runner given none, and of a
   --  sub-agent's own runner -- delegate declines in words the model reads,
   --  rather than crashing or recursing, so the loop goes on.
   procedure Delegate_Declines_Undelegated
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Reply : constant String := Answer ("delegate", "{""task"":""do it""}");
   begin
      Assert (Reply'Length >= 5 and then Reply (Reply'First .. Reply'First + 4)
              = "error",
              "delegate with no delegator did not decline as an error");
   end Delegate_Declines_Undelegated;

   --  With no inquirer wired -- the state of a runner given none, as an eval
   --  or a sub-agent is -- ask_user declines rather than blocking on input no
   --  one will give, so the loop goes on.
   procedure Ask_User_Declines_Unwired
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Reply : constant String :=
        Answer ("ask_user", "{""question"":""which one?""}");
   begin
      Assert (Reply'Length >= 5 and then Reply (Reply'First .. Reply'First + 4)
              = "error",
              "ask_user with no inquirer did not decline as an error");
   end Ask_User_Declines_Unwired;

   --  A note written with a memory file behind it is there for a later run:
   --  a fresh runner pointed at the same file reads it back, value and all,
   --  a space in the value included (the store is length-prefixed, so no byte
   --  of a value is a delimiter).
   procedure Memory_Persists_To_A_File
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Dir    : constant String := "obj/memory_case";
      Store  : constant String := Dir & "/notes.mem";
      Room   : String (1 .. Tools.Max_Call_Bytes);
      Last   : Natural;
      Status : E.Error_Info;
   begin
      if Ada.Directories.Exists (Dir) then
         Ada.Directories.Delete_Tree (Dir);
      end if;
      Ada.Directories.Create_Path (Dir);

      --  One runner writes a note; the file now holds it.
      declare
         Writer : Builtin.Instance;
      begin
         Writer.Use_Memory_File (Store, Status);
         Assert (E.Is_Ok (Status), "a memory file not there yet was refused");
         Writer.Run
           ("memory_put", "{""key"":""greeting"",""value"":""hello world""}",
            Room, Last, Status);
         Assert (E.Is_Ok (Status) and then Room (1 .. Last) = "ok",
                 "memory_put did not accept the note");
      end;

      --  A fresh runner, as a later run would be, reads it back.
      declare
         Reader : Builtin.Instance;
      begin
         Reader.Use_Memory_File (Store, Status);
         Reader.Run ("memory_get", "{""key"":""greeting""}",
                     Room, Last, Status);
         Assert (E.Is_Ok (Status) and then Room (1 .. Last) = "hello world",
                 "memory_get did not read the persisted note back whole");
      end;

      Ada.Directories.Delete_Tree (Dir);
   end Memory_Persists_To_A_File;

   --  A store file that will not parse is said, leaves the runner with no
   --  notes and raises nothing: a sound record followed by a damaged one keeps
   --  neither, a length longer than any number is refused, and one that
   --  reaches the largest number is refused rather than added to a position
   --  past it.
   procedure Damaged_Memory_File_Leaves_No_Notes
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Dir    : constant String := "obj/memory_damaged";
      Store  : constant String := Dir & "/notes.mem";
      Room   : String (1 .. Tools.Max_Call_Bytes);
      Last   : Natural;
      Status : E.Error_Info;

      procedure Write (Content : String) is
         use Ada.Streams;
         F     : Stream_IO.File_Type;
         Block : Stream_Element_Array
           (1 .. Stream_Element_Offset (Content'Length));
      begin
         for I in Content'Range loop
            Block (Stream_Element_Offset (I - Content'First + 1)) :=
              Stream_Element (Character'Pos (Content (I)));
         end loop;
         Stream_IO.Create (F, Stream_IO.Out_File, Store);
         Stream_IO.Write (F, Block);
         Stream_IO.Close (F);
      end Write;

      --  What a fresh runner reading the store says for the key -- and, where
      --  the store would not read, that it said so: "refused".
      function Recalled (Key : String) return String is
         Reader : Builtin.Instance;
         Opened : E.Error_Info;
      begin
         Reader.Use_Memory_File (Store, Opened);
         Reader.Run ("memory_get", "{""key"":""" & Key & """}",
                     Room, Last, Status);
         return (if E.Is_Error (Opened)
                   and then Room (1 .. Last) = "error: nothing remembered under that key"
                 then "refused"
                 elsif E.Is_Error (Opened) then "refused, yet held notes"
                 else Room (1 .. Last));
      end Recalled;

   begin
      if Ada.Directories.Exists (Dir) then
         Ada.Directories.Delete_Tree (Dir);
      end if;
      Ada.Directories.Create_Path (Dir);

      Write ("1 a1 b");
      Assert (Recalled ("a") = "b", "a sound store was not read");

      --  Damaged: said, and nothing of it taken -- not an empty store.
      Write ("1 a1 b" & "3 cd");
      Assert (Recalled ("a") = "refused",
              "a store damaged after its first record kept that record, or was not said damaged");

      Write ("99999999999999999999999 a1 b");
      Assert (Recalled ("a") = "refused",
              "a length past any number was read as one, or not said");

      Write ("1 a" & Natural'Image (Natural'Last) (2 .. 11) & " b");
      Assert (Recalled ("a") = "refused",
              "a value length reaching the largest number was read, or not said");

      --  A note the file cannot take is said, not answered ok.
      declare
         Blocked : Builtin.Instance;
         Opened  : E.Error_Info;
      begin
         Write ("1 a1 b");
         Blocked.Use_Memory_File (Store & "/inner.mem", Opened);
         Blocked.Run ("memory_put", "{""key"":""k"",""value"":""v""}", Room, Last, Status);
         Assert (Ada.Strings.Fixed.Index (Room (1 .. Last), "was not kept for a later one") > 0,
                 "a note the memory file could not take was answered ok: " & Room (1 .. Last));
      end;

      Ada.Directories.Delete_Tree (Dir);
   end Damaged_Memory_File_Leaves_No_Notes;

   --  A result too big for the call buffer keeps its head and its tail, with
   --  the middle dropped and its size noted, rather than losing everything
   --  past the head. read_file over an oversized file shows it: the file's
   --  first bytes and last bytes both come back, inside the buffer.
   procedure Large_Result_Keeps_Head_And_Tail
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Dir    : constant String := "obj/cap_case";
      Path   : constant String := Dir & "/big.txt";
      Filler : constant String (1 .. 50_000) := [others => 'x'];
      Big    : constant String := "HEAD-MARKER-START" & Filler & "TAIL-MARKER-END";
      Room   : String (1 .. Tools.Max_Call_Bytes);
      Last   : Natural;
      Status : E.Error_Info;
   begin
      if Ada.Directories.Exists (Dir) then
         Ada.Directories.Delete_Tree (Dir);
      end if;
      Ada.Directories.Create_Path (Dir);
      --  Write the bytes exactly, so no trailing newline creeps onto the
      --  tail and the test can check the file's true last bytes.
      declare
         use Ada.Streams;
         F     : Stream_IO.File_Type;
         Block : Stream_Element_Array (1 .. Stream_Element_Offset (Big'Length));
      begin
         for I in Big'Range loop
            Block (Stream_Element_Offset (I - Big'First + 1)) :=
              Stream_Element (Character'Pos (Big (I)));
         end loop;
         Stream_IO.Create (F, Stream_IO.Out_File, Path);
         Stream_IO.Write (F, Block);
         Stream_IO.Close (F);
      end;

      declare
         Runner : Builtin.Instance;
      begin
         Runner.Run ("read_file", "{""path"":""" & Path & """}",
                     Room, Last, Status);
      end;
      Assert (E.Is_Ok (Status), "read_file would not answer");

      declare
         --  The file as read, and its revision on the line after it.
         Whole  : constant String := Room (1 .. Last);
         Break  : constant Natural := Ada.Strings.Fixed.Index (Whole, [1 => ASCII.LF], Ada.Strings.Backward);
         Result : constant String := (if Break = 0 then Whole else Whole (Whole'First .. Break - 1));
      begin
         Assert (Break > 0 and then Ada.Strings.Fixed.Index (Whole (Break .. Whole'Last), "(revision ") > 0,
                 "a whole read did not end with the file's revision");
         Assert (Result'Length <= Tools.Max_Call_Bytes,
                 "the kept result does not fit the call buffer");
         Assert (Result'Length < Big'Length,
                 "an oversized result was not cut down at all");
         Assert (Result'Length >= 17
                 and then Result (Result'First .. Result'First + 16)
                   = "HEAD-MARKER-START",
                 "the head of the oversized result was lost");
         Assert (Result'Length >= 15
                 and then Result (Result'Last - 14 .. Result'Last)
                   = "TAIL-MARKER-END",
                 "the tail of the oversized result was lost");
      end;

      Ada.Directories.Delete_Tree (Dir);
   end Large_Result_Keeps_Head_And_Tail;

   --  The runner marks the tools that may overlap and the tools that may not:
   --  reads and network fetches and lexical retrieve overlap; a shared
   --  scratchpad, a waited-on process, a single session or the console do not.
   procedure Parallel_Safety_Is_Marked
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Runner : Builtin.Instance;
   begin
      Assert (Runner.Parallel_Safe ("http_get"),
              "http_get should be parallel-safe");
      Assert (Runner.Parallel_Safe ("web_search"),
              "web_search should be parallel-safe");
      Assert (Runner.Parallel_Safe ("read_file"),
              "read_file should be parallel-safe");
      Assert (Runner.Parallel_Safe ("calculator"),
              "calculator should be parallel-safe");
      Assert (Runner.Parallel_Safe ("retrieve"),
              "lexical retrieve (no embedder) should be parallel-safe");
      Assert (not Runner.Parallel_Safe ("shell"),
              "shell must not be parallel-safe (it waits on a process)");
      Assert (not Runner.Parallel_Safe ("run_python"),
              "run_python must not be parallel-safe");
      Assert (not Runner.Parallel_Safe ("sql"),
              "sql must not be parallel-safe");
      Assert (not Runner.Parallel_Safe ("memory_put"),
              "memory_put must not be parallel-safe (shared scratchpad)");
      Assert (not Runner.Parallel_Safe ("write_file"),
              "write_file must not be parallel-safe");
      Assert (not Runner.Parallel_Safe ("delegate"),
              "delegate must not be parallel-safe (a helper may read, write and run anything)");
      Assert (not Runner.Parallel_Safe ("ask_user"),
              "ask_user must not be parallel-safe (one console)");
   end Parallel_Safety_Is_Marked;

   --  The grammar takes a well-formed call to an offered tool, takes prose,
   --  and refuses a call to a tool nobody offered.
   procedure Grammar_Constrains
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
   begin
      --  A well-formed call whose arguments match the calculator's schema.
      --  The arguments are compact, which is what the schema grammar allows;
      --  whitespace is still fine in the envelope around them.
      Assert
        (Grammar_Takes
           ("<tool_call>{""name"": ""calculator"", ""arguments"": "
            & "{""a"":47,""op"":""*"",""b"":89}}</tool_call>"),
         "the grammar refused a well-formed call to an offered tool");
      Assert
        (Grammar_Takes
           ("<tool_call>{""name"": ""lookup"", ""arguments"": "
            & "{""key"":""capital_of_france""}}</tool_call>"),
         "the grammar refused a well-formed lookup call");
      --  The same call spaced the way a model naturally writes it -- a space
      --  after each colon and comma -- is taken too: the schema grammar
      --  tolerates whitespace rather than forcing compact JSON.
      Assert
        (Grammar_Takes
           ("<tool_call>{""name"": ""calculator"", ""arguments"": "
            & "{""a"": 47, ""op"": ""*"", ""b"": 89}}</tool_call>"),
         "the grammar refused a schema-valid call with natural spacing");
      --  As many calls in a reply as one reply's are read, and not one
      --  more: past them none would run, and GSQ-RCO Qwen4 wrote calls
      --  on, sixty-five, until the work's time ran out.
      declare
         One : constant String :=
           "<tool_call>{""name"": ""lookup"", ""arguments"": "
           & "{""key"":""capital_of_france""}}</tool_call>";
         function Calls (Count : Positive) return String
         is (if Count = 1 then One else One & " " & Calls (Count - 1));
      begin
         Assert (Grammar_Takes (Calls (Tools.Max_Calls)),
                 "the grammar refused as many calls as one reply's are read");
         Assert (not Grammar_Takes (Calls (Tools.Max_Calls + 1)),
                 "the grammar took one call more than one reply's are read");
      end;
      Assert
        (Grammar_Takes ("The answer is 4183."),
         "the grammar refused plain prose");
      Assert
        (not Grammar_Takes
           ("<tool_call>{""name"": ""danger"", ""arguments"": {}}"
            & "</tool_call>"),
         "the grammar took a call to a tool nobody offered");
      Assert
        (not Grammar_Takes
           ("<tool_call>{""name"": ""calculator"", ""arguments"": "
            & "{""a"":47</tool_call>"),
         "the grammar took a call whose arguments never closed");

      --  Arguments that do not match the named tool's schema are refused:
      --  the calculator requires a, op and b, so a call missing op and b is
      --  not a call the grammar allows.
      Assert
        (not Grammar_Takes
           ("<tool_call>{""name"": ""calculator"", ""arguments"": "
            & "{""a"":47}}</tool_call>"),
         "the grammar took a calculator call missing required arguments");
      --  A string where the schema asks for an integer is refused too.
      Assert
        (not Grammar_Takes
           ("<tool_call>{""name"": ""calculator"", ""arguments"": "
            & "{""a"":""x"",""op"":""*"",""b"":89}}</tool_call>"),
         "the grammar took a calculator call with a non-integer argument");
      --  And the lookup's key is one of a fixed set: another string is not
      --  a call the grammar allows.
      Assert
        (not Grammar_Takes
           ("<tool_call>{""name"": ""lookup"", ""arguments"": "
            & "{""key"":""nonesuch""}}</tool_call>"),
         "the grammar took a lookup call with a key outside its enum");

      --  A step that must act takes calls and nothing else: a call, and a
      --  thought before it, but no report in its place -- told in words to
      --  call, a 14B helper wrote "status: done" for a file it never wrote.
      Assert
        (Grammar_Takes
           ("<tool_call>{""name"": ""calculator"", ""arguments"": "
            & "{""a"": 47, ""op"": ""*"", ""b"": 89}}</tool_call>", Required => True)
         and then Grammar_Takes
           ("<think>multiply</think><tool_call>{""name"": ""calculator"", ""arguments"": "
            & "{""a"": 47, ""op"": ""*"", ""b"": 89}}</tool_call>", Required => True),
         "a grammar that requires a call refused one");
      --  And ends after the newline that follows a call: taken as the space
      --  before another, it left the 14B no end but its token limit.
      Assert
        (Grammar_Takes
           ("<tool_call>{""name"": ""calculator"", ""arguments"": "
            & "{""a"": 47, ""op"": ""*"", ""b"": 89}}</tool_call>" & ASCII.LF, Required => True)
         and then Grammar_Takes
           ("<tool_call>{""name"": ""calculator"", ""arguments"": "
            & "{""a"": 47, ""op"": ""*"", ""b"": 89}}</tool_call>" & ASCII.LF),
         "a call grammar refused to end after the newline that follows a call");
      --  And it is one call: let write calls on, the 14B wrote call after
      --  call without an answer between, to its token limit.
      Assert
        (not Grammar_Takes
           ("<tool_call>{""name"": ""calculator"", ""arguments"": "
            & "{""a"": 47, ""op"": ""*"", ""b"": 89}}</tool_call>" & ASCII.LF & ASCII.LF
            & "<tool_call>{""name"": ""calculator"", ""arguments"": "
            & "{""a"": 1, ""op"": ""+"", ""b"": 2}}</tool_call>", Required => True),
         "a grammar that requires a call took a second one");
      Assert
        (not Grammar_Takes ("status: done" & ASCII.LF & "summary: wrote it", Required => True)
         and then not Grammar_Takes
           ("I will call it." & ASCII.LF & "<tool_call>{""name"": ""calculator"", ""arguments"": "
            & "{""a"": 47, ""op"": ""*"", ""b"": 89}}</tool_call>", Required => True),
         "a grammar that requires a call took a reply that is not only calls");
      --  Its thought is opened in the reply: prose taken as the inside of a
      --  thought the prompt never opened let the 14B write its report there,
      --  unclosed, to its token limit.
      Assert
        (not Grammar_Takes
           ("status: done</think><tool_call>{""name"": ""calculator"", ""arguments"": "
            & "{""a"": 47, ""op"": ""*"", ""b"": 89}}</tool_call>", Required => True)
         and then Grammar_Takes
           ("status: done</think><tool_call>{""name"": ""calculator"", ""arguments"": "
            & "{""a"": 47, ""op"": ""*"", ""b"": 89}}</tool_call>"),
         "a grammar that requires a call took a thought it never opened");
   end Grammar_Constrains;

   --  retrieve ranks a folder's passages against a query: the file that
   --  carries the query's words comes back first, and a query whose words
   --  are nowhere finds nothing. Deterministic, so it is scored here rather
   --  than left to a model.
   procedure Retrieve_Ranks_The_Folder
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Dir    : constant String := "obj/retrieve_case";
      Runner : Builtin.Instance;
      Room   : String (1 .. Tools.Max_Call_Bytes);
      Last   : Natural;
      Status : E.Error_Info;
      LF     : constant Character := ASCII.LF;

      --  A minimal PDF: a header, one uncompressed content stream showing a
      --  line of text, and a trailer. Enough for the extractor to find the
      --  stream, see the text block, and read the shown string.
      PDF    : constant String :=
        "%PDF-1.4" & LF
        & "1 0 obj" & LF
        & "<< /Length 51 >>" & LF
        & "stream" & LF
        & "BT /F1 12 Tf (neptune tides fill the document) Tj ET" & LF
        & "endstream" & LF
        & "endobj" & LF
        & "%%EOF" & LF;

      procedure Write_File (Name, Text : String) is
         F : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (F, Ada.Text_IO.Out_File, Dir & "/" & Name);
         Ada.Text_IO.Put_Line (F, Text);
         Ada.Text_IO.Close (F);
      end Write_File;

      --  Write exact bytes, for a file that carries binary (a compressed
      --  PDF stream) a line writer would mangle.
      procedure Write_Bytes (Name, Content : String) is
         use Ada.Streams;
         F   : Stream_IO.File_Type;
         Buf : Stream_Element_Array (1 .. Content'Length);
      begin
         for I in Content'Range loop
            Buf (Stream_Element_Offset (I - Content'First + 1)) :=
              Stream_Element (Character'Pos (Content (I)));
         end loop;
         Stream_IO.Create (F, Stream_IO.Out_File, Dir & "/" & Name);
         Stream_IO.Write (F, Buf);
         Stream_IO.Close (F);
      end Write_Bytes;

      --  A PDF whose content stream is FlateDecode-compressed, built by
      --  deflating the stream here so the extractor's inflate path is tried.
      function Compressed_PDF return String is
         use Zlib;
         Content : constant String :=
           "BT /F1 12 Tf (kraken lurks in the compressed deep) Tj ET";
         Raw     : Byte_Array (0 .. Content'Length - 1);
         Status  : Status_Code;
      begin
         for I in Raw'Range loop
            Raw (I) := Byte (Character'Pos (Content (Content'First + I)));
         end loop;
         declare
            Comp : constant Byte_Array := Deflate_Stored (Raw, Status);
            Bytes : String (1 .. Comp'Length);
         begin
            for I in Comp'Range loop
               Bytes (Bytes'First + (I - Comp'First)) :=
                 Character'Val (Integer (Comp (I)));
            end loop;
            return "%PDF-1.4" & LF
              & "1 0 obj" & LF
              & "<< /Filter /FlateDecode >>" & LF
              & "stream" & LF
              & Bytes & LF
              & "endstream" & LF
              & "endobj" & LF
              & "%%EOF" & LF;
         end;
      end Compressed_PDF;

      --  Little-endian fields for a hand-built ZIP.
      function LE16 (V : Natural) return String
      is (Character'Val (V mod 256) & Character'Val (V / 256 mod 256));
      function LE32 (V : Natural) return String
      is (LE16 (V mod 65536) & LE16 (V / 65536));

      --  A one-entry ZIP holding Entry_Name with Xml, deflate-compressed --
      --  the shape a .docx or .pptx has. CRC is left zero; the extractor
      --  reads the sizes and the data, not the checksum.
      function Zip_One (Entry_Name, Xml : String) return String is
         use Zlib;
         In_B   : Byte_Array (0 .. Xml'Length - 1);
         Status : Status_Code;
      begin
         for I in In_B'Range loop
            In_B (I) := Byte (Character'Pos (Xml (Xml'First + I)));
         end loop;
         declare
            Comp_B : constant Byte_Array :=
              Deflate_Raw (In_B, Status => Status);
            Comp   : String (1 .. Comp_B'Length);
            Nm     : constant Natural := Entry_Name'Length;
         begin
            for I in Comp_B'Range loop
               Comp (Comp'First + (I - Comp_B'First)) :=
                 Character'Val (Integer (Comp_B (I)));
            end loop;
            declare
               Local : constant String :=
                 "PK" & Character'Val (3) & Character'Val (4)
                 & LE16 (20) & LE16 (0) & LE16 (8) & LE16 (0) & LE16 (0)
                 & LE32 (0) & LE32 (Comp'Length) & LE32 (Xml'Length)
                 & LE16 (Nm) & LE16 (0) & Entry_Name & Comp;
               Central : constant String :=
                 "PK" & Character'Val (1) & Character'Val (2)
                 & LE16 (20) & LE16 (20) & LE16 (0) & LE16 (8) & LE16 (0)
                 & LE16 (0) & LE32 (0) & LE32 (Comp'Length) & LE32 (Xml'Length)
                 & LE16 (Nm) & LE16 (0) & LE16 (0) & LE16 (0) & LE16 (0)
                 & LE32 (0) & LE32 (0) & Entry_Name;
            begin
               return Local & Central
                 & "PK" & Character'Val (5) & Character'Val (6)
                 & LE16 (0) & LE16 (0) & LE16 (1) & LE16 (1)
                 & LE32 (Central'Length) & LE32 (Local'Length) & LE16 (0);
            end;
         end;
      end Zip_One;

      function Begins (Hay, Head : String) return Boolean
      is (Hay'Length >= Head'Length
          and then Hay (Hay'First .. Hay'First + Head'Length - 1) = Head);

      --  Each character followed by a zero byte -- UTF-16LE, as a .doc keeps
      --  Unicode text.
      function Utf16 (S : String) return String is
         R : String (1 .. S'Length * 2);
      begin
         for I in S'Range loop
            R (2 * (I - S'First) + 1) := S (I);
            R (2 * (I - S'First) + 2) := ASCII.NUL;
         end loop;
         return R;
      end Utf16;

      --  A legacy .doc: the OLE2 magic, then a single-byte run and a
      --  UTF-16LE run, the way real ones carry their text.
      Ole    : constant String :=
        Character'Val (16#D0#) & Character'Val (16#CF#)
        & Character'Val (16#11#) & Character'Val (16#E0#)
        & Character'Val (16#A1#) & Character'Val (16#B1#)
        & Character'Val (16#1A#) & Character'Val (16#E1#);
      Doc    : constant String :=
        Ole & ASCII.NUL & ASCII.NUL
        & "walrus legacy manuscript"
        & ASCII.NUL & ASCII.NUL
        & Utf16 ("moonlight equinox verse")
        & ASCII.NUL & ASCII.NUL;

      --  A legacy .xls: OLE2, like the .doc, with a run of cell text.
      Xls    : constant String :=
        Ole & ASCII.NUL & ASCII.NUL
        & "xlsledger quarterly figures"
        & ASCII.NUL & ASCII.NUL;

      --  An RTF document: a font table to skip, then the body text.
      Rtf    : constant String :=
        "{\rtf1\ansi {\fonttbl{\f0\froman Times;}} "
        & "\b0 salmontrout lighthouse manuscript\par }";

      --  An HTML page: tags around the text.
      Html   : constant String :=
        "<html><head><title>t</title></head><body>"
        & "<h1>peregrine beacon heading</h1>"
        & "<p>and some more prose</p></body></html>";
      Xlsx : constant String := Zip_One
        ("xl/sharedStrings.xml",
         "<sst><si><t>otter&amp; badger &#65; &#x42; &#X43; "
         & "&lt; &gt; &quot; &apos; &unknown; &#999;</t></si></sst>");
      Pptx : constant String := Zip_One
        ("ppt/slides/slide1.xml", "<p:sld><a:t>falcon pptx lantern</a:t></p:sld>");
      Odt : constant String := Zip_One
        ("content.xml", "<office:text><text:p>heron odt estuary</text:p></office:text>");
      Epub : constant String := Zip_One
        ("chapter.xhtml", "<html><body><p>ibis epub compass</p></body></html>");
   begin
      declare
         Raw : constant String :=
           "{\rtf1\ansi "
           & "{\fonttbl hidden font text}"
           & "{\*\unknown hidden extension text}"
           & "plain \\ \{left\} "
           & "\'41\'4a\'4F\'zz "
           & "one\par two\line three\sect four\page five "
           & "a\tab b\cell c\row d "
           & "\u65? \u-1? \u9731? \~ end}";
         Text : constant String := Model_Runner.Tools.RTF.Extract_Text (Raw);
      begin
         Assert (Model_Runner.Tools.RTF.Extract_Text ("short") = ""
                 and then Model_Runner.Tools.RTF.Extract_Text ("{\rtx invalid}") = "",
                 "non-RTF input produced text");
         Assert (Ada.Strings.Fixed.Index (Text, "hidden") = 0,
                 "an RTF destination or ignorable group leaked text: " & Text);
         Assert (Ada.Strings.Fixed.Index (Text, "plain \ {left} AJO") > 0,
                 "RTF punctuation or hexadecimal escapes were not decoded: " & Text);
         Assert (Ada.Strings.Fixed.Index (Text, "one two three four five") > 0
                 and then Ada.Strings.Fixed.Index (Text, "a b c d") > 0,
                 "RTF paragraph or table controls were not separated: " & Text);
         Assert (Ada.Strings.Fixed.Index (Text, "A end") > 0,
                 "RTF signed Unicode or control-symbol handling changed: " & Text);
      end;

      --  PDF literal and hexadecimal strings: every escape form, nested
      --  parentheses, mixed-case and odd hex, dictionaries, line
      --  continuations, non-text and broken compressed streams.
      declare
         Escaped : constant String :=
           "endstream" & LF
           & "<< /Length 200 >>" & LF & "stream" & ASCII.CR & LF
           & "BT (alpha\nbeta\rgamma\tdelta\b\f "
           & "\(inside\) slash\\ octal\101\102\103 "
           & "outer(inner\) still)tail "
           & "line\" & LF & "joined carriage\" & ASCII.CR & LF & "joined) Tj "
           & "<48656c6C6f2> << /Name /Value >> <7A-7a> ET" & LF
           & "endstream" & LF
           & "<< /Filter /FlateDecode >>" & LF & "stream" & LF
           & "not-zlib" & LF & "endstream" & LF
           & "<< /Length 4 >>" & LF & "stream" & LF
           & "image bytes only" & LF & "endstream" & LF;
         Text : constant String := Pdf_Tool.Extract_Text (Escaped);
      begin
         Assert (Ada.Strings.Fixed.Index (Text, "alpha beta gamma delta") > 0,
                 "PDF control escapes were not decoded: " & Text);
         Assert (Ada.Strings.Fixed.Index (Text, "(inside) slash\ octalABC") > 0,
                 "PDF punctuation or octal escapes were not decoded: " & Text);
         Assert (Ada.Strings.Fixed.Index (Text, "outer(inner) still)tail") > 0,
                 "PDF nested parentheses were not balanced: " & Text);
         Assert (Ada.Strings.Fixed.Index (Text, "linejoined carriagejoined") > 0,
                 "PDF continued lines were not joined: " & Text);
         Assert (Ada.Strings.Fixed.Index (Text, "Hello") > 0
                 and then Ada.Strings.Fixed.Index (Text, "zz") > 0,
                 "PDF mixed, odd, or separated hex was not decoded: " & Text);
         Assert (Pdf_Tool.Extract_Text
                   ("<< /Filter /FlateDecode >>" & LF & "stream" & LF & "endstream") = "",
                 "an empty compressed PDF stream produced text");
         Assert (Pdf_Tool.Extract_Text ("stream" & LF & "BT (unfinished)") = "",
                 "a PDF stream without an end marker produced text");
      end;

      declare
         Found : Boolean;
         Kind : OOXML.Document_Kind;
         Text : constant String := OOXML.Extract_Text (Xlsx, OOXML.Excel);
      begin
         Kind := OOXML.Kind_Of ("REPORT.DOCX", Found);
         Assert (Found and then Kind = OOXML.Word, "case-insensitive Word kind");
         Kind := OOXML.Kind_Of ("sheet.xlsx", Found);
         Assert (Found and then Kind = OOXML.Excel, "Excel kind");
         Kind := OOXML.Kind_Of ("slides.pptx", Found);
         Assert (Found and then Kind = OOXML.Powerpoint, "PowerPoint kind");
         Kind := OOXML.Kind_Of ("text.odt", Found);
         Assert (Found and then Kind = OOXML.Open_Document, "ODT kind");
         Kind := OOXML.Kind_Of ("sheet.ods", Found);
         Assert (Found and then Kind = OOXML.Open_Document, "ODS kind");
         Kind := OOXML.Kind_Of ("slides.odp", Found);
         Assert (Found and then Kind = OOXML.Open_Document, "ODP kind");
         Kind := OOXML.Kind_Of ("book.epub", Found);
         Assert (Found and then Kind = OOXML.Epub, "EPUB kind");
         Kind := OOXML.Kind_Of ("plain.txt", Found);
         Assert (not Found, "an unrelated extension was called OOXML");

         Assert (Ada.Strings.Fixed.Index (Text, "otter& badger A B C < >") > 0,
                 "spreadsheet XML entities were not decoded: " & Text);
         Assert (Ada.Strings.Fixed.Index (Text, "'") > 0,
                 "apostrophe entity was not decoded: " & Text);
         Assert (Ada.Strings.Fixed.Index
                   (OOXML.Extract_Text (Pptx, OOXML.Powerpoint), "falcon pptx lantern") > 0,
                 "PowerPoint slide text was not extracted");
         Assert (Ada.Strings.Fixed.Index
                   (OOXML.Extract_Text (Odt, OOXML.Open_Document), "heron odt estuary") > 0,
                 "OpenDocument text was not extracted");
         Assert (Ada.Strings.Fixed.Index
                   (OOXML.Extract_Text (Epub, OOXML.Epub), "ibis epub compass") > 0,
                 "EPUB text was not extracted");
         Assert (OOXML.Extract_Text ("short", OOXML.Word) = "",
                 "a truncated archive produced text");
         Assert (OOXML.Extract_Text
                   (Zip_One ("not/the/wanted/part.xml", "<p>secret</p>"), OOXML.Word) = "",
                 "an unrelated archive member was extracted");
      end;
      if Ada.Directories.Exists (Dir) then
         Ada.Directories.Delete_Tree (Dir);
      end if;
      Ada.Directories.Create_Path (Dir);
      Write_File ("cats.txt", "Cats are small carnivorous mammals that purr.");
      Write_File
        ("dogs.txt",
         "Dogs are loyal domestic animals that bark and guard the home.");
      Write_File ("space.txt", "A planet orbits a star within a galaxy.");
      --  A file in a subdirectory, to prove the walk descends into it.
      Ada.Directories.Create_Path (Dir & "/notes");
      Write_File
        ("notes/ocean.txt",
         "The ocean is a vast body of saltwater covering most of the earth.");
      --  A binary file: a NUL byte among words found nowhere else. It must
      --  be skipped, so a query for those words finds nothing.
      Write_File
        ("blob.bin", "xyzzy" & Character'Val (0) & "hidden treasure trove");
      --  A PDF, whose text lives in a content stream, not in the source.
      Write_File ("paper.pdf", PDF);
      --  A PDF whose stream is compressed, to exercise the inflate path.
      Write_Bytes ("deep.pdf", Compressed_PDF);
      --  A .docx: a ZIP whose word/document.xml holds the text.
      Write_Bytes
        ("report.docx",
         Zip_One
           ("word/document.xml",
            "<w:document><w:body><w:p><w:r><w:t>kingfisher docx "
            & "paragraph</w:t></w:r></w:p></w:body></w:document>"));
      --  A legacy .doc, OLE2 with single-byte and UTF-16LE text runs.
      Write_Bytes ("old.doc", Doc);
      --  A legacy .xls (OLE2), an .rtf, and an .html.
      Write_Bytes ("book.xls", Xls);
      Write_File ("note.rtf", Rtf);
      Write_File ("page.html", Html);
      --  A file with a byte that is not valid UTF-8 (Latin-1 e-acute) among
      --  ASCII words -- what a PDF or a cut window can produce.
      Write_Bytes
        ("latin.txt",
         "kestrel" & Character'Val (16#E9#) & " headland manuscript");

      --  A query whose words are in the dogs file: it ranks first.
      Runner.Run
        ("retrieve",
         "{""folder"":""" & Dir & """,""query"":""loyal domestic guard "
         & "dogs""}",
         Room, Last, Status);
      Assert (E.Is_Ok (Status), "retrieve did not answer");
      Assert (Begins (Room (1 .. Last), "[dogs.txt]"),
              "retrieve did not rank the dogs passage first: "
              & Room (1 .. Last));

      --  A query whose words are in the nested file: retrieve descended into
      --  the subdirectory and labelled the passage with its path.
      Runner.Run
        ("retrieve",
         "{""folder"":""" & Dir & """,""query"":""vast saltwater ocean""}",
         Room, Last, Status);
      Assert (Begins (Room (1 .. Last), "[notes/ocean.txt]"),
              "retrieve did not find the passage in the subdirectory: "
              & Room (1 .. Last));

      --  A query for words that live only inside the PDF's content stream:
      --  the extractor pulled them out of the compressed-format file, so the
      --  passage comes back labelled with the .pdf.
      Runner.Run
        ("retrieve",
         "{""folder"":""" & Dir & """,""query"":""neptune tides document""}",
         Room, Last, Status);
      Assert (Begins (Room (1 .. Last), "[paper.pdf]"),
              "retrieve did not extract text from the PDF: "
              & Room (1 .. Last));

      --  Words that live only inside the compressed PDF's stream: the
      --  extractor inflated it and read them out.
      Runner.Run
        ("retrieve",
         "{""folder"":""" & Dir & """,""query"":""kraken compressed deep""}",
         Room, Last, Status);
      Assert (Begins (Room (1 .. Last), "[deep.pdf]"),
              "retrieve did not inflate and extract the compressed PDF: "
              & Room (1 .. Last));

      --  Words that live only inside the .docx's XML part: the ZIP was read,
      --  the part inflated, and the tags stripped to the text.
      Runner.Run
        ("retrieve",
         "{""folder"":""" & Dir & """,""query"":""kingfisher docx""}",
         Room, Last, Status);
      Assert (Begins (Room (1 .. Last), "[report.docx]"),
              "retrieve did not extract text from the .docx: "
              & Room (1 .. Last));

      --  The legacy .doc's single-byte run.
      Runner.Run
        ("retrieve",
         "{""folder"":""" & Dir & """,""query"":""walrus legacy manuscript""}",
         Room, Last, Status);
      Assert (Begins (Room (1 .. Last), "[old.doc]"),
              "retrieve did not read the legacy .doc's text: "
              & Room (1 .. Last));

      --  And its UTF-16LE run.
      Runner.Run
        ("retrieve",
         "{""folder"":""" & Dir & """,""query"":""moonlight equinox verse""}",
         Room, Last, Status);
      Assert (Begins (Room (1 .. Last), "[old.doc]"),
              "retrieve did not read the .doc's UTF-16 text: "
              & Room (1 .. Last));

      --  The legacy .xls (OLE2), read the same way as the .doc.
      Runner.Run
        ("retrieve",
         "{""folder"":""" & Dir & """,""query"":""xlsledger quarterly""}",
         Room, Last, Status);
      Assert (Begins (Room (1 .. Last), "[book.xls]"),
              "retrieve did not read the legacy .xls: " & Room (1 .. Last));

      --  The RTF's body text, its font table skipped.
      Runner.Run
        ("retrieve",
         "{""folder"":""" & Dir & """,""query"":""salmontrout lighthouse""}",
         Room, Last, Status);
      Assert (Begins (Room (1 .. Last), "[note.rtf]"),
              "retrieve did not read the .rtf's text: " & Room (1 .. Last));

      --  The HTML page's text, its tags stripped.
      Runner.Run
        ("retrieve",
         "{""folder"":""" & Dir & """,""query"":""peregrine beacon""}",
         Room, Last, Status);
      Assert (Begins (Room (1 .. Last), "[page.html]"),
              "retrieve did not strip the .html tags: " & Room (1 .. Last));

      --  A passage with an invalid byte is found by its ASCII words, and
      --  what comes back is valid UTF-8 -- the byte scrubbed to a space, so
      --  the embedder and the model it is handed to both accept it.
      Runner.Run
        ("retrieve",
         "{""folder"":""" & Dir & """,""query"":""kestrel headland""}",
         Room, Last, Status);
      Assert (Begins (Room (1 .. Last), "[latin.txt]"),
              "retrieve did not find the Latin-1 file: " & Room (1 .. Last));
      Assert (Model_Runner.UTF8.Is_Valid (Room (1 .. Last)),
              "retrieve returned bytes that are not valid UTF-8");

      --  The binary file's words are searched for: it was skipped, so
      --  nothing matches even though the bytes are there.
      Runner.Run
        ("retrieve",
         "{""folder"":""" & Dir & """,""query"":""xyzzy hidden treasure""}",
         Room, Last, Status);
      Assert (Begins (Room (1 .. Last), "no passage"),
              "retrieve searched a binary file it should have skipped: "
              & Room (1 .. Last));

      --  A query whose words are in no file: nothing matches.
      Runner.Run
        ("retrieve",
         "{""folder"":""" & Dir & """,""query"":""xylophone zebra""}",
         Room, Last, Status);
      Assert (Begins (Room (1 .. Last), "no passage"),
              "retrieve found a match for words in no file: "
              & Room (1 .. Last));

      Ada.Directories.Delete_Tree (Dir);
   end Retrieve_Ranks_The_Folder;

   --  MiniCPM writes a call as a <function> element with a <param> per
   --  argument, not a <tool_call> JSON object. Read in that syntax, a call
   --  comes out the same shape as any other: a name and its arguments as one
   --  JSON object, each param value a JSON string, a CDATA wrapper removed.
   procedure Function_XML_Calls_Parse
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Asked  : Tools.Calls;
      Status : E.Error_Info;
   begin
      --  One call, three params; the values become JSON strings.
      Tools.Read_Calls
        (Asked,
         "<function name=""calculator"">"
         & "<param name=""a"">47</param>"
         & "<param name=""op"">*</param>"
         & "<param name=""b"">89</param></function>",
         Status, Syntax => Tools.Function_XML);
      Assert (E.Is_Ok (Status), "the function-form call would not read");
      Assert (Tools.Count (Asked) = 1, "not one call");
      --  Prose that speaks of <functions> is no call begun: read as one
      --  never closed, it dropped the reply's real call.
      Tools.Close (Asked);
      Tools.Read_Calls
        (Asked,
         "The tools are listed as <functions> above." & ASCII.LF
         & "<function name=""calculator""><param name=""a"">1</param></function>",
         Status, Syntax => Tools.Function_XML);
      Assert (E.Is_Ok (Status) and then Tools.Count (Asked) = 1,
              "prose naming <functions> lost the call after it");
      Tools.Close (Asked);
      Tools.Read_Calls
        (Asked,
         "<function name=""calculator"">"
         & "<param name=""a"">47</param>"
         & "<param name=""op"">*</param>"
         & "<param name=""b"">89</param></function>",
         Status, Syntax => Tools.Function_XML);
      Assert (Tools.Called (Asked, 1) = "calculator",
              "wrong name: " & Tools.Called (Asked, 1));
      --  A numeric param value becomes a JSON number, so a typed tool gets a
      --  number; a non-numeric one (the op) stays a string.
      Assert (Tools.Arguments (Asked, 1)
              = "{""a"": 47, ""op"": ""*"", ""b"": 89}",
              "wrong arguments: " & Tools.Arguments (Asked, 1));
      Tools.Close (Asked);

      --  Two calls, and a CDATA value with a newline becomes an escaped
      --  JSON string.
      Tools.Read_Calls
        (Asked,
         "<function name=""first""><param name=""x"">1</param></function>"
         & "<function name=""note""><param name=""body"">"
         & "<![CDATA[a" & ASCII.LF & "b]]></param></function>",
         Status, Syntax => Tools.Function_XML);
      Assert (E.Is_Ok (Status), "the two function-form calls would not read");
      Assert (Tools.Count (Asked) = 2, "not two calls");
      Assert (Tools.Called (Asked, 2) = "note", "wrong second name");
      Assert (Tools.Arguments (Asked, 2) = "{""body"": ""a\nb""}",
              "CDATA value not read as an escaped JSON string: "
              & Tools.Arguments (Asked, 2));
      Tools.Close (Asked);

      --  The function form read as the JSON form finds nothing, and that is
      --  not an error: the syntaxes do not collide.
      Tools.Read_Calls
        (Asked, "<function name=""x""></function>", Status,
         Syntax => Tools.Tool_Call_JSON);
      Assert (E.Is_Ok (Status) and then Tools.Count (Asked) = 0,
              "the function form was mistaken for a tool_call");
      Tools.Close (Asked);
   end Function_XML_Calls_Parse;

   --  Recipient_JSON reads Functionary's form: blocks parted by ">>>", each a
   --  recipient and a body across a line break. "all" is what the model said;
   --  any other name is a call whose body is its arguments object.
   procedure Recipient_JSON_Calls_Parse
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Asked  : Tools.Calls;
      Status : E.Error_Info;
   begin
      --  The model spoke, then called two functions. The reply begins at the
      --  first recipient -- the generation prompt's own ">>>" primed it -- and
      --  the rest carry their own.
      Tools.Read_Calls
        (Asked,
         "all" & ASCII.LF & "Let me check both." & ASCII.LF
         & ">>>get_weather" & ASCII.LF & "{""city"": ""Hanoi""}"
         & ">>>get_time" & ASCII.LF & "{""tz"": ""Asia/Bangkok""}",
         Status, Syntax => Tools.Recipient_JSON);
      Assert (E.Is_Ok (Status), "the recipient-form calls would not read");
      Assert (Tools.Count (Asked) = 2,
              "not two calls:" & Tools.Count (Asked)'Image);
      Assert (Tools.Called (Asked, 1) = "get_weather",
              "wrong first name: " & Tools.Called (Asked, 1));
      Assert (Tools.Arguments (Asked, 1) = "{""city"": ""Hanoi""}",
              "wrong first args: " & Tools.Arguments (Asked, 1));
      Assert (Tools.Called (Asked, 2) = "get_time", "wrong second name");
      Tools.Close (Asked);

      --  A reply that only spoke calls nothing, and is not an error.
      Tools.Read_Calls
        (Asked, "all" & ASCII.LF & "The weather is fine.",
         Status, Syntax => Tools.Recipient_JSON);
      Assert (E.Is_Ok (Status) and then Tools.Count (Asked) = 0,
              "a spoken-only reply named a call");
      Tools.Close (Asked);

      --  A lone call, the reply beginning at the function name, no arguments.
      Tools.Read_Calls
        (Asked, "now" & ASCII.LF & "{}",
         Status, Syntax => Tools.Recipient_JSON);
      Assert (E.Is_Ok (Status) and then Tools.Count (Asked) = 1
              and then Tools.Called (Asked, 1) = "now",
              "a lone call did not read");
      Tools.Close (Asked);
   end Recipient_JSON_Calls_Parse;

   --  Python_Code reads Gemma's form: calls written as Python in a
   --  ```tool_code block, keyword arguments read as a JSON object -- a
   --  string in any of Python's quotes, True, None, a list -- with a
   --  print(..) around a call and a module before its name taken off. A
   --  "```" inside a string is the string's, not the end of the block. A
   --  positional argument names nothing and is refused; a reply with no
   --  block is read as open JSON.
   procedure Python_Code_Calls_Parse
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      LF     : constant Character := ASCII.LF;
      Asked  : Tools.Calls;
      Status : E.Error_Info;
   begin
      Tools.Read_Calls
        (Asked,
         "I will add them." & LF & "```tool_code" & LF
         & "calculator(a=47, op='+', b=89.)" & LF
         & "print(api.lookup(words=[""x"", 'y\'s'], exact=True, "
         & "near=None,))" & LF & "```",
         Status, Syntax => Tools.Python_Code);
      Assert (E.Is_Ok (Status), "the Python calls would not read");
      Assert (Tools.Count (Asked) = 2,
              "not two calls:" & Tools.Count (Asked)'Image);
      Assert (Tools.Called (Asked, 1) = "calculator",
              "wrong first name: " & Tools.Called (Asked, 1));
      Assert (Tools.Arguments (Asked, 1)
              = "{""a"": 47, ""op"": ""+"", ""b"": 89.0}",
              "wrong first args: " & Tools.Arguments (Asked, 1));
      Assert (Tools.Called (Asked, 2) = "lookup",
              "wrong second name: " & Tools.Called (Asked, 2));
      Assert (Tools.Arguments (Asked, 2)
              = "{""words"": [""x"", ""y's""], ""exact"": true, "
                & """near"": null}",
              "wrong second args: " & Tools.Arguments (Asked, 2));
      Tools.Close (Asked);

      --  Text across lines in triple quotes, a fence inside it.
      Tools.Read_Calls
        (Asked,
         "```tool_code" & LF & "write_file(path=""a.md"", content="""""""
         & "one" & LF & "```ada" & LF & "two" & LF & "```"""""")" & LF
         & "```",
         Status, Syntax => Tools.Python_Code);
      Assert (E.Is_Ok (Status) and then Tools.Count (Asked) = 1,
              "a triple-quoted string holding a fence did not read");
      Assert (Tools.Arguments (Asked, 1)
              = "{""path"": ""a.md"", ""content"": "
                & """one\n```ada\ntwo\n```""}",
              "wrong triple-quoted args: " & Tools.Arguments (Asked, 1));
      Tools.Close (Asked);

      Tools.Read_Calls
        (Asked, "```tool_code" & LF & "calculator(47, op=""+"")" & LF & "```",
         Status, Syntax => Tools.Python_Code);
      Assert (E.Is_Error (Status)
              and then E."=" (Status.Code, E.Tools_Call_Malformed),
              "a positional argument was read as a call");
      Tools.Close (Asked);

      --  A raw tab or line break inside a string of a model's call is the
      --  escape it stands for, not a call dropped as no JSON.
      Tools.Read_Calls
        (Asked, "<tool_call>{""name"": ""edit_file"", ""arguments"": {""old_text"": """ & ASCII.HT
                & "X := 1;" & LF & "Y"", ""new_text"": ""Z""}}</tool_call>", Status);
      Assert (E.Is_Ok (Status) and then Tools.Count (Asked) = 1
              and then Ada.Strings.Fixed.Index (Tools.Arguments (Asked, 1), "\tX := 1;\nY") > 0,
              "a call with a raw tab in a string was not read: "
              & (if Tools.Count (Asked) = 1 then Tools.Arguments (Asked, 1) else E.Error_Code'Image (Status.Code)));
      Tools.Close (Asked);

      --  Given the tools offered, an argument in its place is the
      --  parameter the definition names there; one after a keyword is not.
      declare
         Defs : aliased Tools.Definitions;
      begin
         Tools.Read (Defs, Builtin.All_Definitions_Text, Status);
         Tools.Read_Calls
           (Asked, "```tool_code" & LF & "calculator(47, ""+"", b=89)" & LF & "```",
            Status, Syntax => Tools.Python_Code, Offered => Defs'Access);
         Assert (E.Is_Ok (Status) and then Tools.Count (Asked) = 1
                 and then Tools.Arguments (Asked, 1) = "{""a"": 47, ""op"": ""+"", ""b"": 89}",
                 "arguments in their places were not named by the definition: "
                 & (if Tools.Count (Asked) = 1 then Tools.Arguments (Asked, 1) else "none"));
         Tools.Close (Asked);
         Tools.Read_Calls
           (Asked, "```tool_code" & LF & "calculator(a=47, ""+"")" & LF & "```",
            Status, Syntax => Tools.Python_Code, Offered => Defs'Access);
         Assert (E.Is_Error (Status), "an argument in its place after a keyword was read");
         Tools.Close (Asked);
         --  A list a Qwen writes in a tag is the list its schema says it
         --  is, where the tools offered are known; text that looks like
         --  JSON where the schema says text stays text.
         declare
            Offered_Defs : aliased Tools.Definitions;
         begin
            Tools.Read
              (Offered_Defs,
               "[{""type"": ""function"", ""function"": {""name"": ""delegate"", ""description"": ""d"","
               & " ""parameters"": {""type"": ""object"", ""properties"": {""task"": {""type"": ""string""},"
               & " ""outputs"": {""type"": ""array"", ""items"": {""type"": ""string""}}}}}}]",
               Status);
            Tools.Read_Calls
              (Asked, "<tool_call>" & LF & "<function=delegate>" & LF & "<parameter=task>" & LF
               & "[not a list]" & LF & "</parameter>" & LF & "<parameter=outputs>" & LF
               & "[""docs/calc.md""]" & LF & "</parameter>" & LF & "</function>" & LF & "</tool_call>",
               Status, Syntax => Tools.Qwen_XML, Offered => Offered_Defs'Access);
            Assert (E.Is_Ok (Status) and then Tools.Count (Asked) = 1
                    and then Tools.Arguments (Asked, 1)
                             = "{""task"": ""[not a list]"", ""outputs"": [""docs/calc.md""]}",
                    "a list in a tag was not read as its schema says: "
                    & (if Tools.Count (Asked) = 1 then Tools.Arguments (Asked, 1) else "none"));
            Tools.Close (Asked);
            Assert (Model_Runner.Tools.Python_Calls.Parameter_Type (Tools.Definition (Offered_Defs, 1), "outputs")
                    = "array"
                    and then Model_Runner.Tools.Python_Calls.Parameter_Type
                               (Tools.Definition (Offered_Defs, 1), "task") = "string"
                    and then Model_Runner.Tools.Python_Calls.Parameter_Type
                               (Tools.Definition (Offered_Defs, 1), "none") = "",
                    "a parameter's type was not the one its definition gives");
            Tools.Close (Offered_Defs);
         end;
         Assert (Model_Runner.Tools.Python_Calls.Parameter_At
                   ("{""function"": {""name"": ""f"", ""parameters"": {""type"": ""object"", ""properties"": "
                    & "{""x"": {""type"": ""object"", ""properties"": {""in"": {}}}, ""y"": {}}}}}", 2) = "y",
                 "a definition's second parameter was not the one it names second");
         Tools.Close (Defs);
      end;

      Tools.Read_Calls
        (Asked, "{""name"": ""now"", ""arguments"": {}}",
         Status, Syntax => Tools.Python_Code);
      Assert (E.Is_Ok (Status) and then Tools.Count (Asked) = 1
              and then Tools.Called (Asked, 1) = "now",
              "the open JSON was not read where no block was written");
      Tools.Close (Asked);

      Tools.Read_Calls
        (Asked, "Here is code:" & LF & "```ada" & LF & "X := 1;" & LF & "```",
         Status, Syntax => Tools.Python_Code);
      Assert (E.Is_Ok (Status) and then Tools.Count (Asked) = 0,
              "a fence of code in an answer was read as a call");
      Tools.Close (Asked);
   end Python_Code_Calls_Parse;

   --  Gemma's form is shaped by the grammar: prose that may show code in
   --  fences of its own, then calls in ```tool_code blocks naming a tool on
   --  offer, each argument as its schema says. A call missing a required
   --  argument, a choice off the schema's list, or a name not offered is
   --  refused; so is the JSON envelope.
   procedure Python_Calls_Are_Shaped
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      LF : constant Character := ASCII.LF;
      Call : constant String :=
        "Adding." & LF & "```tool_code" & LF
        & "calculator(a=47, op=""+"", b=89)" & LF & "```";

      procedure Reads (Text, Contains : String) is
         From      : Positive := Text'First;
         Name      : String (1 .. 64);
         Name_Last : Natural;
         Args      : String (1 .. 4_096);
         Args_Last : Natural;
         Found     : Boolean;
         Ok        : Boolean;
      begin
         Model_Runner.Tools.Python_Calls.Read_Call
           (Text, From, Name, Name_Last, Args, Args_Last, Found, Ok);
         Assert
           (Found and then Ok and then Name (1 .. Name_Last) = "probe"
            and then Ada.Strings.Fixed.Index (Args (1 .. Args_Last), Contains) > 0,
            "Python literal call did not read: " & Text
            & (if Found and then Args_Last in Args'Range
               then " -> " & Args (1 .. Args_Last) else ""));
      end Reads;

      procedure Refuses (Text : String) is
         From      : Positive := Text'First;
         Name      : String (1 .. 64);
         Name_Last : Natural;
         Args      : String (1 .. 4_096);
         Args_Last : Natural;
         Found     : Boolean;
         Ok        : Boolean;
      begin
         Model_Runner.Tools.Python_Calls.Read_Call
           (Text, From, Name, Name_Last, Args, Args_Last, Found, Ok);
         Assert (not Ok, "malformed Python literal call was accepted: " & Text);
      end Refuses;
   begin
      Assert (Full_Set_Takes_In (Tools.Python_Code, Call),
              "a well-formed Python call was refused");
      Assert (Full_Set_Takes_In
                (Tools.Python_Code,
                 "Like this:" & LF & "```ada" & LF & "X := 1;" & LF & "```"
                 & LF & "and `Y`." & LF & LF & Call),
              "code fenced in prose was refused ahead of a call");
      Assert (Full_Set_Takes_In (Tools.Python_Code, "Just an answer, `X`."),
              "an answer ending on a backtick was refused");
      Assert (not Full_Set_Takes_In
                (Tools.Python_Code,
                 "```tool_code" & LF & "calculator(a=47, b=89)" & LF & "```"),
              "a call missing a required argument was taken");
      Assert (not Full_Set_Takes_In
                (Tools.Python_Code,
                 "```tool_code" & LF & "calculator(a=47, op=""plus"", b=89)"
                 & LF & "```"),
              "a choice off the schema's list was taken");
      Assert (not Full_Set_Takes_In
                (Tools.Python_Code,
                 "```tool_code" & LF & "nonesuch(a=1)" & LF & "```"),
              "a tool not offered was taken");

      Reads ("# comment" & LF & ";; probe(value=r'C:\tmp')", """value"":""C:\\tmp""");
      Reads ("probe(value={""key"": [True, False, None], -1: +.5e-2})",
             """-1"":0.5e-2");
      Reads ("probe(value=(1_000, -2.5E+3,))", "[1000,-2.5E+3]");
      Reads ("probe(value=""\n\t\r\b\f\v\a\\\""\0\u0041\x42\q"")", "\u0041");
      Reads ("print(api.probe(value=['a' 'b', {2: False}]))", """value"":[""ab""");
      Reads ("probe(value=""continued\" & LF & "line"")", """continuedline""");

      Refuses ("probe(value='line" & LF & "break')");
      Refuses ("probe(value=""\u12x4"")");
      Refuses ("probe(value=""\xq1"")");
      Refuses ("probe(value={word: 1})");
      Refuses ("probe(value={""key"" 1})");
      Refuses ("probe(value=[1})");
      Refuses ("probe(value=unknown)");
      Refuses ("1probe(value=1)");
      Refuses ("probe(value=+)");
   end Python_Calls_Are_Shaped;

   --  Open_JSON reads the envelope, and the object a model trained on no
   --  envelope writes instead: bare on a line, or in a ```json fence, with
   --  prose around it. It is read only where it names a function and
   --  carries arguments; an object with a name and nothing else is text,
   --  as is a brace in prose, and neither is an error. A reply that wrote
   --  the envelope is read once, not once as an envelope and again as an
   --  open object. A call written back in the shape the offer took -- a
   --  <name> and its <arguments> -- is read too. And read as Tool_Call_JSON,
   --  the open shapes are text, so no other format's reading changes.
   procedure Open_JSON_Calls_Parse
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      LF     : constant Character := ASCII.LF;
      Asked  : Tools.Calls;
      Status : E.Error_Info;

      Bare : constant String :=
        "{""name"": ""lookup"", ""arguments"": {""key"": ""capital_of_france""}}"
        & LF & "The capital of France is Paris.";
      Fenced : constant String :=
        "```json" & LF
        & "{""name"": ""reverse_text"", ""arguments"": {""text"": ""stressed""}}"
        & LF & "```" & LF & "stressedstressed";
      Wrapped : constant String :=
        "Sure." & LF & "<tool_call>{""name"": ""calc"", ""arguments"": "
        & "{""a"": 1}}</tool_call>";
      Text_Only : constant String :=
        "The set {1, 2} and {""name"": ""Paris""} and {""arguments"": {}} "
        & "and {not json} are all text.";
      Tagged_Call : constant String :=
        "<tools>" & LF & "  <tool>" & LF & "    <name>write_file</name>" & LF
        & "    <arguments>{""path"": ""a.txt"", ""content"": ""x""}</arguments>" & LF
        & "  </tool>" & LF & "  <tool>" & LF & "    <name>run_checks</name>" & LF
        & "    <arguments>{}</arguments>" & LF & "  </tool>" & LF & "</tools>";
   begin
      --  The call dressed as the offer was: each <name> with its
      --  <arguments> object.
      Tools.Read_Calls (Asked, Tagged_Call, Status, Syntax => Tools.Open_JSON);
      Assert (E.Is_Ok (Status) and then Tools.Count (Asked) = 2
              and then Tools.Called (Asked, 1) = "write_file"
              and then Tools.Arguments (Asked, 1) = "{""path"": ""a.txt"", ""content"": ""x""}"
              and then Tools.Called (Asked, 2) = "run_checks",
              "the tagged calls were not read:" & Natural'Image (Tools.Count (Asked)));
      Tools.Close (Asked);

      Tools.Read_Calls (Asked, Bare, Status, Syntax => Tools.Open_JSON);
      Assert (E.Is_Ok (Status), "the bare object would not read");
      Assert (Tools.Count (Asked) = 1, "the bare object was not one call");
      Assert (Tools.Called (Asked, 1) = "lookup",
              "wrong name: " & Tools.Called (Asked, 1));
      Assert (Tools.Arguments (Asked, 1) = "{""key"": ""capital_of_france""}",
              "wrong arguments: " & Tools.Arguments (Asked, 1));
      Tools.Close (Asked);

      Tools.Read_Calls (Asked, Fenced, Status, Syntax => Tools.Open_JSON);
      Assert (E.Is_Ok (Status) and then Tools.Count (Asked) = 1,
              "the fenced object was not read as one call");
      Assert (Tools.Called (Asked, 1) = "reverse_text",
              "wrong fenced name: " & Tools.Called (Asked, 1));
      Tools.Close (Asked);

      Tools.Read_Calls (Asked, Wrapped, Status, Syntax => Tools.Open_JSON);
      Assert (E.Is_Ok (Status) and then Tools.Count (Asked) = 1,
              "the envelope was not read exactly once:"
              & Natural'Image (Tools.Count (Asked)));
      Tools.Close (Asked);

      Tools.Read_Calls (Asked, Text_Only, Status, Syntax => Tools.Open_JSON);
      Assert (E.Is_Ok (Status),
              "a brace in prose was an error: "
              & E.Error_Code'Image (Status.Code));
      Assert (Tools.Count (Asked) = 0,
              "prose with braces was read as calls:"
              & Natural'Image (Tools.Count (Asked)));
      Tools.Close (Asked);

      Tools.Read_Calls (Asked, Bare, Status, Syntax => Tools.Tool_Call_JSON);
      Assert (E.Is_Ok (Status) and then Tools.Count (Asked) = 0,
              "the bare object was read in the envelope syntax");
      Tools.Close (Asked);
   end Open_JSON_Calls_Parse;

   -------------------
   -- Register_Tests --
   -------------------

   --  The loop's memory of calls: a read made again is answered from the
   --  first, until a call that changes state runs; then every call before
   --  it is forgotten and runs again -- a file read after it was written
   --  is read, not answered with what it held. The change itself is kept:
   --  made twice with nothing between, the second is answered.
   procedure A_Change_Makes_Earlier_Calls_Run_Again
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Tr renames Model_Runner.Tools.Runner;
      use type Tr.Answer_Kind;

      package Rc renames Model_Runner.Agent.Recall;
      Read  : constant String := Rc.Identity ("read_file", "{""path"": ""a.adb"", ""line"": 1}");
      Write : constant String := Rc.Identity ("write_file", "{""path"": ""a.adb"", ""content"": ""x""}");
      Made  : Rc.Memory;
   begin
      --  A call is its name and its arguments as an object, whatever order
      --  its members were written in and however spaced; another value,
      --  another tool or text that is not JSON is another call.
      Assert (Rc.Identity ("read_file", "{""line"":1,""path"":""a.adb""}") = Read
              and then Rc.Identity ("read_file", " { ""path"" : ""a.adb"" , ""line"" : 1 } ") = Read,
              "the same arguments in another order or spacing were taken for another call");
      Assert (Rc.Identity ("read_file", "{""path"": ""a.adb"", ""line"": 2}") /= Read
              and then Rc.Identity ("list_directory", "{""path"": ""a.adb"", ""line"": 1}") /= Read
              and then Rc.Identity ("read_file", "{""path"": ""a b""}")
                       /= Rc.Identity ("read_file", "{""path"": ""ab""}"),
              "different calls were taken for the same, or space inside a string was dropped");
      --  One string however it is escaped is one call -- \/ and /, \u0041 and
      --  A -- as the tools read it; a quote escaped inside a string is not
      --  taken for the string's end.
      Assert (Rc.Identity ("read_file", "{""path"": ""src\/a.adb"", ""line"": 1}")
              = Rc.Identity ("read_file", "{""path"": ""src/a.adb"", ""line"": 1}")
              and then Rc.Identity ("read_file", "{""path"": ""\u0041.adb""}")
                       = Rc.Identity ("read_file", "{""path"": ""A.adb""}")
              and then Rc.Identity ("read_file", "{""a"": ""x\"",\""b\"":\""y""}")
                       /= Rc.Identity ("read_file", "{""a"": ""x"", ""b"": ""y""}"),
              "one string spelled two ways was taken for two calls, or an escaped quote ended a string");
      declare
         Have : Boolean;
         Read : constant String :=
           Builtin.Text_Argument ("{""path"": ""\u0041\/b.adb""}", "path", Have);
      begin
         Assert (Read = "A/b.adb" and then Have,
                 "a \u escape in an argument was not read as its character");
      end;
      Assert (Rc.Canonical ("{""b"": [ {""d"":1, ""c"":2} ], ""a"": null}") = "{""a"":null,""b"":[{""c"":2,""d"":1}]}"
              and then Rc.Canonical ("not json  at all") = "notjsonatall",
              "arguments were not put in canonical order, or text that is not JSON was not squeezed: "
              & Rc.Canonical ("{""b"": [ {""d"":1, ""c"":2} ], ""a"": null}"));

      --  However many calls are made, each is remembered: the protection
      --  does not lapse past a count.
      declare
         Many : Rc.Memory;
      begin
         for Index in 1 .. 1_000 loop
            Many.Remember (Rc.Identity ("read_file", "{""path"": ""f" & Integer'Image (Index) & """}"));
         end loop;
         Assert (Many.Holds (Rc.Identity ("read_file", "{""path"": ""f 1000""}"))
                 and then Many.Holds (Rc.Identity ("read_file", "{""path"": ""f 1""}")),
                 "a call past the first few hundred was not remembered");
      end;

      --  What was seen once is seen again; a new pair is not.
      declare
         Sighted : Model_Runner.Agent.Recall.Sightings;
      begin
         Assert (not Sighted.Seen_Again ("a", "ten") and then not Sighted.Seen_Again ("a", "eleven")
                 and then Sighted.Seen_Again ("a", "ten") and then not Sighted.Seen_Again ("b", "ten")
                 and then not Sighted.Seen_Again ("a" & ASCII.NUL & "t", "en"),
                 "a pair seen before was not noticed, or a new one was taken for it");
      end;

      --  The files put back as they stood when the checks failed are told
      --  what failed there; the same file at that version beside another
      --  changed since is not, nor is a state the checks never failed at.
      declare
         Tried  : Rc.Failed_Versions;
         Report : constant String :=
           "checks failed, VER-000003" & ASCII.LF & "build: failed" & ASCII.LF & ASCII.LF
           & "calc.adb:5:48: error: mixed logical operators in expression" & ASCII.LF
           & "test: failed" & ASCII.LF & "calc.adb:5:48: error: again";
      begin
         Assert (Rc.Failure_Of (Report)
                   = "build failed (VER-000003): calc.adb:5:48: error: mixed logical operators in expression"
                 and then Rc.Failure_Of ("checks passed, VER-000004" & ASCII.LF & "build: passed") = ""
                 and then Rc.Failure_Of ("scope: full -- x" & ASCII.LF & "run: failed") = "run failed",
                 "a failing check was not said with its first line: " & Rc.Failure_Of (Report));
         Tried.Now_At ("src/calc.adb", "aaaa");
         Tried.Checked (Report);
         Tried.Now_At ("src/calc.adb", "bbbb");
         Assert (Tried.Failed_Here = "", "a version never checked was said to have failed");
         Tried.Checked ("checks passed, VER-000004" & ASCII.LF & "build: passed");
         Tried.Now_At ("src/calc.adb", "aaaa");
         Assert (Ada.Strings.Fixed.Index (Tried.Failed_Here, "mixed logical operators") > 0,
                 "a change back to a version the checks failed on was not told so");
         Tried.Now_At ("src/other.adb", "cccc");
         Assert (Tried.Failed_Here = "", "a version that failed beside another file's old version was said to fail");
      end;

      --  A thought is open where the reply opened it, or the prompt did,
      --  and it is not closed; a prompt that closed an empty one leaves none.
      Assert (Model_Runner.Agent.Thought_Open ("<think>\nmulling", "<|im_start|>assistant\n")
              and then Model_Runner.Agent.Thought_Open ("mulling", "<|im_start|>assistant\n<think>\n")
              and then not Model_Runner.Agent.Thought_Open ("<think>\nmulled</think>\ncall", "assistant\n")
              and then not Model_Runner.Agent.Thought_Open
                             ("answer", "<|im_start|>assistant\n<think>\n\n</think>\n\n")
              and then not Model_Runner.Agent.Thought_Open ("plain answer", "")
              --  "<think>" in a call's file text opens nothing: closed there,
              --  the closing went into the file.
              and then not Model_Runner.Agent.Thought_Open
                             ("<tool_call>{""content"": ""if Tag = ""<think>"" then", "assistant\n")
              and then Model_Runner.Agent.Thought_Open ("  <think>mulling", "assistant\n")
              --  A prompt whose tail closed the thought it opened opened none.
              and then not Model_Runner.Agent.Thought_Open ("answer", "assistant<think></think>"),
              "a thought was taken as open where it was closed or never opened, or the other way");

      --  And an Inkling reply's thinking block: open until a message end, a
      --  text block or a call block follows it, in the reply or the prompt's
      --  end before it -- what lets its thought be closed at its budget.
      declare
         package Tl renames Model_Runner.Tools;
         Model : constant String := Tl.Inkling_Model;
      begin
         Assert (Model_Runner.Agent.Inkling_Thinking_Open (Tl.Inkling_Thinking & "mulling", Model)
                 and then Model_Runner.Agent.Inkling_Thinking_Open ("mulling", Model & Tl.Inkling_Thinking)
                 and then not Model_Runner.Agent.Inkling_Thinking_Open
                   (Tl.Inkling_Thinking & "mulled" & Tl.Inkling_Tool_JSON & "{""name"":", Model)
                 and then not Model_Runner.Agent.Inkling_Thinking_Open
                   (Tl.Inkling_Thinking & "mulled" & Tl.Inkling_End_Message & Model, Model)
                 and then not Model_Runner.Agent.Inkling_Thinking_Open
                   (Tl.Inkling_Thinking & "mulled" & Tl.Inkling_Text & "answer", Model)
                 and then not Model_Runner.Agent.Inkling_Thinking_Open ("plain answer", Model)
                 and then Model_Runner.Agent.Inkling_Thinking_Open
                   (Tl.Inkling_Tool_JSON & "{}" & Tl.Inkling_End_Message & Model & Tl.Inkling_Thinking & "again",
                    Model),
                 "an Inkling thinking block was taken as open where it was ended, or the other way");
      end;

      --  The harness's notes on a call: a file put back at a revision seen
      --  earlier, by an edit; a read answering as before the last change,
      --  its evidence names aside; quiet calls counted -- and carried into
      --  a second run on the same conversation, as /work's rounds are.
      declare
         Kept : Model_Runner.Agent.Recall.Carried;

         function Note (Path, Said : String; Reads, Changed : Boolean; After : String;
                        Quiet : Natural := 0) return String
         is (Rc.Note_For (Kept, Rc.Identity ((if Reads then "run_checks" else "edit_file"), Path), Path, Said,
                          Ran => True, Reads => Reads, Answered => True, Changed => Changed,
                          After => After, Quiet => Quiet));
      begin
         Assert (Note ("calc.adb", "edited", False, True, "aaaaaaaaaaaaaaaa") = "",
                 "a first edit was noted");
         Kept.Made_Change := True;
         Assert (Note ("", "checks failed, VER-000001", True, False, "") = ""
                 and then Note ("calc.adb", "edited", False, True, "bbbbbbbbbbbbbbbb") = "",
                 "a first check, or an edit to a new revision, was noted");
         declare
            --  A second run, carrying what the first saw.
            Again : constant String := Note ("calc.adb", "edited", False, True, "aaaaaaaaaaaaaaaa");
            Same  : constant String := Note ("", "checks failed, VER-000002", True, False, "");
         begin
            Assert (Ada.Strings.Fixed.Index (Again, "back to a version it had earlier") > 0
                    and then Ada.Strings.Fixed.Index (Again, "aaaaaaaaaaaaaaaa") > 0,
                    "a file put back at a revision seen earlier was not noted: " & Again);
            Assert (Ada.Strings.Fixed.Index (Same, "answers exactly as it did before") > 0,
                    "a check failing as before, under a new evidence name, was not noted: " & Same);
         end;
         Assert (Ada.Strings.Fixed.Index (Note ("", "x", True, False, "", Quiet => Rc.Quiet_Note),
                                          "calls in a row have changed nothing") > 0,
                 "calls in a row changing nothing were not noted");
      end;

      Made.Remember (Read);
      Assert (Made.Holds (Read) and then not Made.Answered (Read),
              "a call made was not held, or held answered before it was");
      Made.Keep (Read, "old text", Tr.Done);
      Made.Keep (Read, "a second answer", Tr.Done);
      Assert (Made.Answer (Read) = "old text",
              "a held call's answer was not its first: " & Made.Answer (Read));

      Made.Changed (Write);
      Assert (not Made.Holds (Read),
              "a read was still held after a change, and would be answered stale");
      Assert (Made.Holds (Write), "the change itself was not held");
      Made.Keep (Write, "wrote 8 bytes", Tr.Done);

      Made.Remember (Read);
      Made.Keep (Read, "new text", (Answer => Tr.Failed, others => <>));
      Assert (Made.Answer (Read) = "new text"
              and then Made.Ended (Read).Answer = Tr.Failed,
              "the read after the change did not keep its own answer and ending");
      Assert (Made.Answer (Write) = "wrote 8 bytes",
              "a change with nothing after it lost its answer");

      --  A change makes stale only what read what it changes: a note put
      --  in the scratchpad leaves a file read standing, a sum stands
      --  through anything, and a program, which may change anything,
      --  leaves nothing but the sum.
      declare
         use type Tr.Resource;
         Sum  : constant String := Rc.Identity ("calculator", "{""a"":1,""b"":1,""op"":""+""}");
         Note : constant String := Rc.Identity ("memory_get", "{""key"":""k""}");
         Put  : constant String := Rc.Identity ("memory_put", "{""key"":""k"",""value"":""v""}");
         Run  : constant String := Rc.Identity ("shell", "{""command"":""true""}");
         Kept : Rc.Memory;
      begin
         Kept.Remember (Read, Tr.Files);
         Kept.Remember (Sum, Tr.Pure);
         Kept.Remember (Note, Tr.Agent_Memory);
         Kept.Changed (Put, Tr.Agent_Memory);
         Assert (Kept.Holds (Read) and then Kept.Holds (Sum) and then not Kept.Holds (Note),
                 "a scratchpad note made a file read stale, or left the note's read standing");
         Kept.Changed (Write, Tr.Files);
         Assert (not Kept.Holds (Read) and then Kept.Holds (Sum) and then Kept.Holds (Put),
                 "a write left a file read standing, or took the sum or the note's change with it");
         Kept.Remember (Read, Tr.Files);
         Kept.Changed (Run, Tr.Anything);
         Assert (Kept.Holds (Sum) and then not Kept.Holds (Read) and then not Kept.Holds (Put)
                 and then not Kept.Holds (Write),
                 "a program, which may change anything, left a read or a change standing");

         --  An answer is kept with the stamp of what it read.
         Kept.Remember (Read, Tr.Files);
         Kept.Keep (Read, "text", Tr.Done, Stamp => "file 1234");
         Assert (Kept.Stamp_Of (Read) = "file 1234", "an answer's stamp was not kept");
         Kept.Forget (Read);
         Assert (not Kept.Holds (Read), "a call forgotten was still held");
      end;
   end A_Change_Makes_Earlier_Calls_Run_Again;

   --  Each built-in tool says what it does to the state later calls read,
   --  and each call how it ended -- answered, failed, or refused and by
   --  what -- beside its words, which nothing need read for that.
   procedure Built_In_Calls_Say_How_They_Ended
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Tr renames Model_Runner.Tools.Runner;
      package Pm renames Model_Runner.Framework.Permissions;
      package Env renames Ada.Environment_Variables;
      use type Tr.Call_Kind;
      use type Tr.Call_Outcome;
      use type Tr.Answer_Kind;

      Runner : Builtin.Instance;
      Root   : constant String := "tools-outcome-root";

      function Ended (Named, Arguments : String) return Tr.Call_Outcome is
         Room   : String (1 .. Tools.Max_Call_Bytes);
         Last   : Natural;
         Status : E.Error_Info;
         Result : Tr.Call_Outcome;
      begin
         Runner.Run (Named, Arguments, Room, Last, Result, Status);
         Assert (E.Is_Ok (Status), "a built-in tool would not answer " & Named);
         return Result;
      end Ended;

      function Answer (Named, Arguments : String) return String is
         Room   : String (1 .. Tools.Max_Call_Bytes);
         Last   : Natural;
         Status : E.Error_Info;
      begin
         Runner.Run (Named, Arguments, Room, Last, Status);
         Assert (E.Is_Ok (Status), "a built-in tool would not answer " & Named);
         return Room (Room'First .. Last);
      end Answer;

      procedure Refuses (Named, Arguments, Marker : String) is
         Said : constant String := Answer (Named, Arguments);
      begin
         Assert (Ada.Strings.Fixed.Index (Said, Marker) > 0,
                 Named & " did not explain its refusal of " & Arguments & ": " & Said);
      end Refuses;
   begin
      Assert (Runner.Kind ("read_file") = Tr.Reads
              and then Runner.Kind ("list_directory") = Tr.Reads
              and then Runner.Kind ("calculator") = Tr.Reads
              and then Runner.Kind ("write_file") = Tr.Changes
              and then Runner.Kind ("shell") = Tr.Changes
              and then Runner.Kind ("delegate") = Tr.Changes
              and then Runner.Kind ("now") = Tr.Varies
              and then Runner.Kind ("no such tool") = Tr.Changes,
              "a built-in tool's kind is not what it does");
      --  Every grammatical call has an answer: a number past the range, a
      --  result past it, and the one division past it are said, not raised.
      declare
         Room   : String (1 .. Tools.Max_Call_Bytes);
         Last   : Natural;
         Status : E.Error_Info;
         function Calc (A, Op, B : String) return String is
         begin
            Runner.Run ("calculator", "{""a"": " & A & ", ""op"": """ & Op & """, ""b"": " & B & "}",
                        Room, Last, Status);
            return Room (1 .. Last);
         end Calc;
      begin
         Assert (Ada.Strings.Fixed.Index (Calc ("99999999999999999999999", "+", "1"), "outside the supported") > 0
                 and then Ada.Strings.Fixed.Index (Calc ("9223372036854775807", "+", "1"), "outside the supported") > 0
                 and then Ada.Strings.Fixed.Index (Calc ("-9223372036854775808", "/", "-1"), "outside the supported")
                          > 0
                 and then Calc ("6", "*", "7") = "42",
                 "a number or a result past the range was not said: " & Calc ("9223372036854775807", "+", "1"));
      end;

      --  Every built-in with required arguments refuses an incomplete or
      --  ill-typed call in its own vocabulary.  These are the public tool
      --  contract, not parser implementation details.
      Refuses ("calculator", "{}", "needs integers");
      Refuses ("calculator", "{""a"":1,""b"":2,""op"":""%""}", "op must be");
      Refuses ("string_length", "{}", "needs a string");
      Refuses ("reverse_text", "{}", "needs a string");
      Refuses ("lookup", "{}", "needs a string key");
      Assert (Answer ("lookup", "{""key"":""speed_of_light""}") = "299792458 metres per second"
              and then Answer ("lookup", "{""key"":""ada_year""}") = "1983",
              "the built-in facts were not returned exactly");
      Refuses ("lookup", "{""key"":""missing""}", "no fact");
      Refuses ("base64_encode", "{}", "needs a string");
      Refuses ("base64_decode", "{}", "needs a string");
      Refuses ("base64_decode", "{""text"":""%%%""}", "not valid base64");
      Refuses ("memory_put", "{}", "needs a key and a value");
      Refuses ("memory_get", "{}", "needs a key");
      Refuses ("read_file", "{}", "needs a path");
      Refuses ("read_range", "{}", "needs a path and a first_line");
      Refuses ("search_file", "{}", "needs a path and a pattern");
      Refuses ("search_code", "{}", "needs a pattern");
      Refuses ("list_directory", "{}", "needs a path");
      Refuses ("list_directory", "{""path"":""phase12-no-such-directory""}", "no directory");
      Refuses ("find", "{}", "needs a kind and a query");
      Refuses ("find", "{""kind"":""number"",""query"":""x""}", "takes kind text");
      Refuses ("shell", "{}", "needs a command");
      Refuses ("run_python", "{}", "needs code");
      Refuses ("ask_user", "{}", "needs a question string");
      Refuses ("delegate", "{}", "needs a task string");
      Refuses ("retrieve", "{}", "needs a folder and a query");
      Refuses ("retrieve", "{""folder"":""phase12-no-such-directory"",""query"":""word""}", "no folder");
      Refuses ("http_get", "{}", "needs a url");
      Refuses ("web_search", "{}", "needs a query");
      Refuses ("sql", "{}", "needs a database and a query");
      Refuses ("phase12_no_such_tool", "{}", "no tool by the name");
      Assert (Answer ("now", "{}")'Length > 10, "now returned no timestamp");
      Assert (Answer ("base64_encode", "{""text"":""a""}") = "YQ=="
              and then Answer ("base64_encode", "{""text"":""ab""}") = "YWI="
              and then Answer ("base64_encode", "{""text"":""abc""}") = "YWJj",
              "base64 padding did not follow one-, two-, and three-byte groups");
      Assert (Answer ("run_python", "{""code"":""print('phase12')""}") = "phase12" & ASCII.LF,
              "run_python did not return standard output");
      Refuses ("todo", "{}", "needs items");
      declare
         Long_Text : constant String (1 .. 24_500) := [others => 'x'];
         Encoded   : constant String := Answer ("base64_encode", "{""text"":""" & Long_Text & """}");
      begin
         Assert (Ada.Strings.Fixed.Index (Encoded, "bytes elided") > 0,
                 "a long built-in answer was not capped with its head and tail");
      end;
      declare
         Empty  : constant String := "obj/builtin-contract-empty.txt";
         Folder : constant String := "obj/builtin-contract-empty-folder";
      begin
         Put_Bytes (Empty, "");
         if Ada.Directories.Exists (Folder) then
            Ada.Directories.Delete_Tree (Folder);
         end if;
         Ada.Directories.Create_Path (Folder);
         Env.Set (Pm.Agent_Root_Variable, Ada.Directories.Full_Name ("."));
         Env.Set (Pm.Agent_Permissions_Variable, Pm.Image (Pm.Unrestricted));
         declare
            Read_Empty : constant String := Answer ("read_file", "{""path"":""" & Empty & """}");
         begin
            Assert (Ada.Strings.Fixed.Index (Read_Empty, "error:") = 0,
                    "an empty file was not read: " & Read_Empty);
         end;
         Refuses ("read_file", "{""path"":""" & Folder & """}", "is a directory");
         Refuses ("list_directory", "{""path"":""" & Empty & """}", "is a file");
      end;
      declare
         Filled : Builtin.Instance;
         Room   : String (1 .. Tools.Max_Call_Bytes);
         Last   : Natural;
         Status : E.Error_Info;
      begin
         for I in 1 .. 64 loop
            Filled.Run
              ("memory_put", "{""key"":""k" & Natural'Image (I) & """,""value"":""v""}",
               Room, Last, Status);
            Assert (E.Is_Ok (Status) and then Room (1 .. Last) = "ok", "a bounded note was not kept");
         end loop;
         Filled.Run ("memory_put", "{""key"":""k 1"",""value"":""new""}", Room, Last, Status);
         Assert (Room (1 .. Last) = "ok", "an existing note could not be replaced at capacity");
         Filled.Run ("memory_put", "{""key"":""overflow"",""value"":""v""}", Room, Last, Status);
         Assert (Ada.Strings.Fixed.Index (Room (1 .. Last), "memory is full") > 0,
                 "a sixty-fifth note was not refused");
      end;

      --  Every tool the registry describes is carried out by one row --
      --  here, or for a project's checks, graph questions and observations
      --  by its work.
      declare
         package Rg renames Model_Runner.Tools.Registry;
      begin
         for Index in 1 .. Rg.Count loop
            Assert (Builtin.Handles (Rg.Name_At (Index))
                    or else Rg.Needs (Rg.Name_At (Index))
                              in Rg.Project_Graph | Rg.Project_Checks | Rg.Project_Knowledge,
                    "a tool the registry describes is carried out nowhere: " & Rg.Name_At (Index));
         end loop;
      end;
      Assert (not Builtin.Handles ("no_such_tool"), "a tool the registry does not name was handled");

      --  What answers anew though nothing here changed is never answered
      --  from before: somebody may answer a question differently, and the
      --  web is not the harness's.
      Assert (Runner.Kind ("ask_user") = Tr.Varies
              and then Runner.Kind ("http_get") = Tr.Varies
              and then Runner.Kind ("web_search") = Tr.Varies,
              "a question to the user or a fetch from the web was taken as a read that stands");
      declare
         use type Tr.Resource;
      begin
         Assert (Runner.Touches ("read_file") = Tr.Files
                 and then Runner.Touches ("memory_get") = Tr.Agent_Memory
                 and then Runner.Touches ("calculator") = Tr.Pure
                 and then Runner.Touches ("shell") = Tr.Anything
                 and then Runner.Touches ("no such tool") = Tr.Anything,
                 "a built-in tool's resource is not what it reads or changes");
      end;

      --  Given a tree, the file tools work in it, whatever directory the
      --  process is in, and say a path as the model gave it.
      declare
         Tree   : constant String := Ada.Directories.Full_Name ("obj") & "/tools-base";
         Placed : Builtin.Instance;
         Room   : String (1 .. Tools.Max_Call_Bytes);
         Last   : Natural;
         Ended  : Tr.Call_Outcome;
         Status : E.Error_Info;
      begin
         --  Afresh: a run stopped part way leaves its files.
         if Ada.Directories.Exists (Tree) then
            Ada.Directories.Delete_Tree (Tree);
         end if;
         Ada.Directories.Create_Path (Tree);
         Placed.Set_Base (Tree);
         Placed.Run ("write_file", "{""path"": ""note.txt"", ""content"": ""placed""}", Room, Last, Ended, Status);
         Assert (E.Is_Ok (Status) and then Ada.Directories.Exists (Tree & "/note.txt")
                 and then not Ada.Directories.Exists ("note.txt")
                 and then Room (Room'First .. Last) = "wrote 6 bytes to note.txt",
                 "a write went to the process's directory, not the tree named: " & Room (Room'First .. Last));
         Placed.Run ("read_file", "{""path"": ""note.txt""}", Room, Last, Ended, Status);
         Assert (Ada.Strings.Fixed.Index (Room (Room'First .. Last), "placed") > 0,
                 "a read was not of the tree named: " & Room (Room'First .. Last));
         Assert (Ended.After_Revision = Tr.Mark (Model_Runner.Tools.Editing.Revision ("placed")),
                 "a read did not say, as a value, the revision it read");
         --  A path from the root, a file near the cap: the note of the
         --  path taken is room held under the call's answer, and with 64
         --  bytes held the read was an answer too large to return.
         Put_Bytes (Tree & "/big.txt", [1 .. Tools.Max_Call_Bytes - 64 => 'b']);
         Ada.Environment_Variables.Set (Model_Runner.Framework.Permissions.Agent_Root_Variable, Tree);
         Ada.Environment_Variables.Set
           (Model_Runner.Framework.Permissions.Agent_Permissions_Variable,
            Model_Runner.Framework.Permissions.Image (Model_Runner.Framework.Permissions.Unrestricted));
         Placed.Run ("read_file", "{""path"": ""/big.txt""}", Room, Last, Ended, Status);
         --  Stamped as it is run, by the file it names in the project: as
         --  given, it named nothing on the host, and a read of it again was
         --  answered from memory after the file changed.
         declare
            Before : constant String := Placed.Stamp ("read_file", "{""path"": ""/big.txt""}");
         begin
            Put_Bytes (Tree & "/big.txt", "changed");
            Assert (Before /= Placed.Stamp ("read_file", "{""path"": ""/big.txt""}")
                    and then Ada.Strings.Fixed.Index (Before, "absent") = 0,
                    "a read by a path from the root was stamped alike before and after its file changed: " & Before);
         end;
         Ada.Environment_Variables.Clear (Model_Runner.Framework.Permissions.Agent_Root_Variable);
         Ada.Environment_Variables.Clear (Model_Runner.Framework.Permissions.Agent_Permissions_Variable);
         Ada.Directories.Delete_File (Tree & "/big.txt");
         Assert (E.Is_Ok (Status) and then Ada.Strings.Fixed.Index (Room (Room'First .. Last), "taken as") > 0,
                 "a rooted read of a file near the cap was too large to return: "
                 & E.Error_Code'Image (Status.Code));

         --  Shown before any call, at the revision it was read at: written
         --  over as it stands, and refused where it changed since.
         declare
            Outside : Ada.Text_IO.File_Type;
         begin
            Ada.Text_IO.Create (Outside, Ada.Text_IO.Out_File, Tree & "/shown.txt");
            Ada.Text_IO.Put (Outside, "as shown");
            Ada.Text_IO.Close (Outside);
            Placed.Note_Seen ("shown.txt", Model_Runner.Tools.Editing.Revision_Of (Tree & "/shown.txt"));
            --  An excerpt shown is not the whole: written over whole, it
            --  is read whole first.
            Placed.Run ("write_file", "{""path"": ""shown.txt"", ""content"": ""mine""}", Room, Last, Ended, Status);
            Assert (not Ended.Changed
                    and then Ada.Strings.Fixed.Index (Room (Room'First .. Last), "not read the whole") > 0,
                    "a file seen only as shown was written over whole: " & Room (Room'First .. Last));
            Placed.Run ("read_file", "{""path"": ""./shown.txt""}", Room, Last, Ended, Status);
            Placed.Run ("write_file", "{""path"": ""shown.txt"", ""content"": ""mine""}", Room, Last, Ended, Status);
            Assert (Ended.Changed, "a file read whole as it stands was refused: " & Room (Room'First .. Last));
            Placed.Note_Seen ("shown.txt", Model_Runner.Tools.Editing.Revision ("an older excerpt"));
            Placed.Run ("write_file", "{""path"": ""shown.txt"", ""content"": ""again""}", Room, Last, Ended, Status);
            Assert (Ada.Strings.Fixed.Index (Room (Room'First .. Last), "has changed since you last read") > 0,
                    "a file changed since it was shown was written over: " & Room (Room'First .. Last));
         end;

         --  Read in part, it is said which part, and how to read the rest.
         declare
            Outside : Ada.Text_IO.File_Type;
         begin
            Ada.Text_IO.Create (Outside, Ada.Text_IO.Out_File, Tree & "/part.txt");
            Ada.Text_IO.Put (Outside, "a" & ASCII.LF & "b" & ASCII.LF & "c" & ASCII.LF & "d" & ASCII.LF);
            Ada.Text_IO.Close (Outside);
         end;
         Placed.Run ("read_file", "{""path"": ""part.txt"", ""first_line"": 1, ""last_line"": 2}",
                     Room, Last, Ended, Status);
         Placed.Run ("write_file", "{""path"": ""part.txt"", ""content"": ""z\n""}", Room, Last, Ended, Status);
         Assert (not Ended.Changed
                 and then Ada.Strings.Fixed.Index (Room (Room'First .. Last), "you read lines 1 to 2 of it") > 0
                 and then Ada.Strings.Fixed.Index (Room (Room'First .. Last), "with no first_line or last_line") > 0,
                 "a file read in part was refused without saying which part: " & Room (Room'First .. Last));
         --  The refused write's stamp moves with what was read of the file:
         --  read whole as told, the same write is let run, not answered
         --  from memory with its refusal.
         declare
            Refused : constant String := Placed.Stamp ("write_file", "{""path"": ""part.txt"", ""content"": ""z\n""}");
         begin
            Placed.Run ("read_file", "{""path"": ""part.txt""}", Room, Last, Ended, Status);
            Assert (Refused /= Placed.Stamp ("write_file", "{""path"": ""part.txt"", ""content"": ""z\n""}"),
                    "a write refused for a part read kept its stamp once the file was read whole");
         end;

         --  A passage there twice is edited where the lines it last read
         --  hold it.
         Placed.Run ("write_file", "{""path"": ""twice.txt"", ""content"": ""x\ny\nx\n""}",
                     Room, Last, Ended, Status);
         Placed.Run ("read_file", "{""path"": ""twice.txt"", ""first_line"": 3, ""last_line"": 3}",
                     Room, Last, Ended, Status);
         Placed.Run ("edit_file", "{""path"": ""twice.txt"", ""old_text"": ""x"", ""new_text"": ""z""}",
                     Room, Last, Ended, Status);
         Assert (Ada.Strings.Fixed.Index (Room (Room'First .. Last), "within the lines you last read") > 0,
                 "an edit there twice was not taken where the lines last read hold it: "
                 & Room (Room'First .. Last));

         --  Its own edit moves the lines it read: the range is no guide
         --  after, and a passage there twice is asked about again.
         Placed.Run ("edit_file", "{""path"": ""twice.txt"", ""old_text"": ""y"", ""new_text"": ""z\nx""}",
                     Room, Last, Ended, Status);
         Placed.Run ("edit_file", "{""path"": ""twice.txt"", ""old_text"": ""x"", ""new_text"": ""w""}",
                     Room, Last, Ended, Status);
         Assert (not Ended.Changed,
                 "an edit took a place by lines read before its own edit moved them: "
                 & Room (Room'First .. Last));

         --  A passage overlapping itself is there more than once.
         Placed.Run ("write_file", "{""path"": ""ends.txt"", ""content"": ""end;\nend;\nend;\n""}",
                     Room, Last, Ended, Status);
         Placed.Run ("edit_file", "{""path"": ""ends.txt"", ""old_text"": ""end;\nend;"", ""new_text"": ""x""}",
                     Room, Last, Ended, Status);
         Assert (not Ended.Changed,
                 "a passage there twice, overlapping, was taken as there once: " & Room (Room'First .. Last));

         --  Lines ended as the file ends them, exactly matched or not.
         declare
            Read : Ada.Strings.Unbounded.Unbounded_String;
            use Ada.Strings.Unbounded;
         begin
            Put_Bytes (Tree & "/crlf.txt", "a();" & ASCII.CR & ASCII.LF & "b();" & ASCII.CR & ASCII.LF);
            Placed.Run ("read_file", "{""path"": ""crlf.txt""}", Room, Last, Ended, Status);
            Placed.Run ("edit_file", "{""path"": ""crlf.txt"", ""old_text"": ""a();"", ""new_text"": ""a();\nc();""}",
                        Room, Last, Ended, Status);
            Read := To_Unbounded_String (Whole_File (Tree & "/crlf.txt"));
            Assert (To_String (Read) = "a();" & ASCII.CR & ASCII.LF & "c();" & ASCII.CR & ASCII.LF
                                       & "b();" & ASCII.CR & ASCII.LF,
                    "an edit to a file of CRLF lines left a bare line break");
         end;

         --  Matched with the spaces at line ends left out, what is put has
         --  no blank line the given text did not hold.
         Placed.Run ("write_file", "{""path"": ""loose.txt"", ""content"": ""foo  \nbaz\n""}",
                     Room, Last, Ended, Status);
         Placed.Run ("edit_file", "{""path"": ""loose.txt"", ""old_text"": ""foo\n"", ""new_text"": ""bar\n""}",
                     Room, Last, Ended, Status);
         Assert (Whole_File (Tree & "/loose.txt") = "bar" & ASCII.LF & "baz" & ASCII.LF,
                 "a loose edit put a blank line in: " & Whole_File (Tree & "/loose.txt"));

         --  A loose match across a tab is refused, not moved by spaces: the
         --  file's tab was lost to them.
         Placed.Run ("write_file", "{""path"": ""tabbed.txt"", ""content"": ""all:\n\tgcc foo  \n""}",
                     Room, Last, Ended, Status);
         Placed.Run ("edit_file", "{""path"": ""tabbed.txt"", ""old_text"": ""    gcc foo\n"","
                     & " ""new_text"": ""    gcc bar\n""}", Room, Last, Ended, Status);
         Assert (not Ended.Changed and then Whole_File (Tree & "/tabbed.txt") = "all:" & ASCII.LF & ASCII.HT
                 & "gcc foo  " & ASCII.LF,
                 "a loose edit moved a tabbed line by spaces: " & Room (Room'First .. Last));
         --  An old_text found part way into a line's indentation: the new
         --  lines stand from where its first line stood, not from the
         --  spaces before the match.
         Placed.Run ("write_file",
                     "{""path"": ""deep.adb"", ""content"": ""   begin\n      return A + B;\n   end Add;\n""}",
                     Room, Last, Ended, Status);
         Placed.Run ("read_file", "{""path"": ""deep.adb""}", Room, Last, Ended, Status);
         Placed.Run ("edit_file", "{""path"": ""deep.adb"", ""old_text"": ""   return A + B;"","
                     & " ""new_text"": ""   if A > 0 then\n      return 1;\n   end if;""}", Room, Last, Ended, Status);
         Assert (Whole_File (Tree & "/deep.adb") = "   begin" & ASCII.LF & "      if A > 0 then" & ASCII.LF
                 & "         return 1;" & ASCII.LF & "      end if;" & ASCII.LF & "   end Add;" & ASCII.LF,
                 "an edit matched inside an indentation was laid out from the match: "
                 & Whole_File (Tree & "/deep.adb"));
         --  A first line given with none of the line's indentation, the
         --  rest laid out from where the model meant it: the lines that
         --  close it stand with it.
         Placed.Run ("write_file",
                     "{""path"": ""after.adb"", ""content"": ""   begin\n      return A + B;\n   end Add;\n""}",
                     Room, Last, Ended, Status);
         Placed.Run ("read_file", "{""path"": ""after.adb""}", Room, Last, Ended, Status);
         Placed.Run ("edit_file", "{""path"": ""after.adb"", ""old_text"": ""return A + B;"","
                     & " ""new_text"": ""if A > 0 then\n      return 1;\n   end if;""}", Room, Last, Ended, Status);
         Assert (Whole_File (Tree & "/after.adb") = "   begin" & ASCII.LF & "      if A > 0 then" & ASCII.LF
                 & "         return 1;" & ASCII.LF & "      end if;" & ASCII.LF & "   end Add;" & ASCII.LF,
                 "an edit's lines after an unindented first were shifted by the whole indentation: "
                 & Whole_File (Tree & "/after.adb"));
         --  So with an old_text of several lines, where the new ones stand
         --  left of all of its: they were given from a shallower first.
         Placed.Run ("write_file",
                     "{""path"": ""short.adb"","
                     & " ""content"": ""   begin\n      return (A\n        + B);\n   end Add;\n""}",
                     Room, Last, Ended, Status);
         Placed.Run ("read_file", "{""path"": ""short.adb""}", Room, Last, Ended, Status);
         Placed.Run ("edit_file", "{""path"": ""short.adb"", ""old_text"": ""return (A\n        + B);"","
                     & " ""new_text"": ""if A > 0 then\n      return 1;\n   end if;\n   return 0;""}",
                     Room, Last, Ended, Status);
         Assert (Whole_File (Tree & "/short.adb") = "   begin" & ASCII.LF & "      if A > 0 then" & ASCII.LF
                 & "         return 1;" & ASCII.LF & "      end if;" & ASCII.LF & "      return 0;" & ASCII.LF
                 & "   end Add;" & ASCII.LF,
                 "an edit of several lines kept new lines left of all of old_text's: "
                 & Whole_File (Tree & "/short.adb"));
         --  An if's first line given as old_text and a whole if as new_text
         --  is refused: the old if's elsif and end if would be left over.
         Placed.Run ("write_file",
                     "{""path"": ""block.adb"", ""content"": ""if A then\n   X;\nelsif B then\n   Y;\nend if;\n""}",
                     Room, Last, Ended, Status);
         Placed.Run ("edit_file", "{""path"": ""block.adb"", ""old_text"": ""if A then"","
                     & " ""new_text"": ""if C then\n   Z;\nend if;""}", Room, Last, Ended, Status);
         Assert (not Ended.Changed
                 and then Ada.Strings.Fixed.Index (Room (Room'First .. Last), "Give old_text through the end") > 0
                 and then Whole_File (Tree & "/block.adb")
                          = "if A then" & ASCII.LF & "   X;" & ASCII.LF & "elsif B then" & ASCII.LF & "   Y;"
                            & ASCII.LF & "end if;" & ASCII.LF,
                 "an edit that left an if's tail over was not refused: " & Room (Room'First .. Last));
         Placed.Run ("edit_file", "{""path"": ""block.adb"", ""old_text"": ""if A then"","
                     & " ""new_text"": ""if C then""}", Room, Last, Ended, Status);
         Assert (Ended.Changed, "an if's first line was not edited alone: " & Room (Room'First .. Last));
         --  A whole function holding a declare block, given whole: the
         --  declare's begin is the same block, so nothing is left open.
         Placed.Run ("write_file",
                     "{""path"": ""declared.adb"", ""content"": ""function Add return Integer is\nbegin\n"
                     & "   declare\n      S : Integer := 1;\n   begin\n      return S;\n   end;\nend Add;\n""}",
                     Room, Last, Ended, Status);
         Placed.Run ("edit_file", "{""path"": ""declared.adb"", ""old_text"": ""function Add return Integer is\nbegin\n"
                     & "   declare\n      S : Integer := 1;\n   begin\n      return S;\n   end;\nend Add;"","
                     & " ""new_text"": ""function Add return Integer is\nbegin\n   return 2;\nend Add;""}",
                     Room, Last, Ended, Status);
         Assert (Ended.Changed,
                 "a whole function holding a declare block was refused as leaving a block open: "
                 & Room (Room'First .. Last));
         --  An if's first line given as an if with an else, and no end if,
         --  is refused where the old if's elsif would follow that else; an
         --  else the file's block has none of after it is taken.
         Placed.Run ("edit_file", "{""path"": ""block.adb"", ""old_text"": ""if C then"","
                     & " ""new_text"": ""if C then\n   Z;\nelse\n   W;""}", Room, Last, Ended, Status);
         Assert (not Ended.Changed
                 and then Ada.Strings.Fixed.Index (Room (Room'First .. Last), "come after your else") > 0,
                 "an edit that put the file's elsif after an else was not refused: " & Room (Room'First .. Last));
         Placed.Run ("write_file", "{""path"": ""lone.adb"", ""content"": ""if A then\n   X;\nend if;\n""}",
                     Room, Last, Ended, Status);
         Placed.Run ("edit_file", "{""path"": ""lone.adb"", ""old_text"": ""   X;"","
                     & " ""new_text"": ""   X;\nelse\n   W;""}", Room, Last, Ended, Status);
         Assert (Ended.Changed, "an else added to an if with none was refused: " & Room (Room'First .. Last));
         --  A statement given a new_text that ends with the end the file
         --  already ends its block with is refused: the block would end
         --  twice. One whose end is its own block's is taken.
         Placed.Run ("write_file",
                     "{""path"": ""twice.adb"", ""content"": ""function Add return Integer is\nbegin\n   return 1;\n"
                     & "end Add;\n""}", Room, Last, Ended, Status);
         Placed.Run ("edit_file", "{""path"": ""twice.adb"", ""old_text"": ""   return 1;"","
                     & " ""new_text"": ""begin\n   return 2;\nend Add;""}", Room, Last, Ended, Status);
         Assert (not Ended.Changed
                 and then Ada.Strings.Fixed.Index (Room (Room'First .. Last), "it would end twice") > 0,
                 "an edit that ended a block twice was not refused: " & Room (Room'First .. Last));
         Placed.Run ("edit_file", "{""path"": ""twice.adb"", ""old_text"": ""   return 1;"","
                     & " ""new_text"": ""   declare\n   begin\n      return 2;\n   end;""}", Room, Last, Ended, Status);
         Assert (Ended.Changed, "a block of its own put in a statement's place was refused: "
                 & Room (Room'First .. Last));
         --  A line put before old_text is taken once; the same edit again,
         --  the line there already, is refused and the file left as it is.
         Placed.Run ("write_file", "{""path"": ""head.txt"", ""content"": ""with Calc;\nbody;\n""}",
                     Room, Last, Ended, Status);
         Placed.Run ("edit_file", "{""path"": ""head.txt"", ""old_text"": ""with Calc;"","
                     & " ""new_text"": ""-- MIT\nwith Calc;""}", Room, Last, Ended, Status);
         Assert (Ended.Changed, "a line put before old_text was refused: " & Room (Room'First .. Last));
         Placed.Run ("edit_file", "{""path"": ""head.txt"", ""old_text"": ""with Calc;"","
                     & " ""new_text"": ""-- MIT\nwith Calc;""}", Room, Last, Ended, Status);
         Assert (not Ended.Changed
                 and then Ada.Strings.Fixed.Index (Room (Room'First .. Last), "put them in twice") > 0
                 and then Whole_File (Tree & "/head.txt") = "-- MIT" & ASCII.LF & "with Calc;" & ASCII.LF & "body;"
                                                          & ASCII.LF,
                 "the same insert made again was not refused: " & Room (Room'First .. Last));
         --  An old_text given with a listing's line numbers on it is found
         --  without them, and new_text's numbers go too.
         Placed.Run ("write_file", "{""path"": ""listed.adb"", ""content"": ""a;\n   b;\nc;\n""}",
                     Room, Last, Ended, Status);
         Placed.Run ("edit_file", "{""path"": ""listed.adb"", ""old_text"": ""2:    b;"","
                     & " ""new_text"": ""2:    d;\n3:    e;""}", Room, Last, Ended, Status);
         Assert (Ended.Changed
                 and then Whole_File (Tree & "/listed.adb") = "a;" & ASCII.LF & "   d;" & ASCII.LF & "   e;"
                                                            & ASCII.LF & "c;" & ASCII.LF,
                 "an old_text with a listing's line numbers was not found without them: "
                 & Whole_File (Tree & "/listed.adb"));
         --  The old_text an edit replaced, given again where it now stands
         --  only inside a line that edit wrote: refused, not edited there.
         Placed.Run ("write_file",
                     "{""path"": ""again.adb"", ""content"": ""   begin\n      return A + B;\n   end Add;\n""}",
                     Room, Last, Ended, Status);
         Placed.Run ("read_file", "{""path"": ""again.adb""}", Room, Last, Ended, Status);
         Placed.Run ("edit_file", "{""path"": ""again.adb"", ""old_text"": ""      return A + B;"","
                     & " ""new_text"": ""      if A > 0 then\n         return A + B;\n      end if;""}",
                     Room, Last, Ended, Status);
         Placed.Run ("edit_file", "{""path"": ""again.adb"", ""old_text"": ""      return A + B;"","
                     & " ""new_text"": ""      return 0;""}", Room, Last, Ended, Status);
         Assert (not Ended.Changed and then Ada.Strings.Fixed.Index (Room (Room'First .. Last), "your last edit") > 0
                 and then Whole_File (Tree & "/again.adb") = "   begin" & ASCII.LF & "      if A > 0 then" & ASCII.LF
                                                             & "         return A + B;" & ASCII.LF & "      end if;"
                                                             & ASCII.LF & "   end Add;" & ASCII.LF,
                 "an edit's old_text given again inside what it wrote was taken: "
                 & Room (Room'First .. Last) & " / " & Whole_File (Tree & "/again.adb"));
         --  Asked directly: inside a deeper line's indentation only, not at
         --  a line's start, and not a passage that starts with no space.
         Assert (Model_Runner.Tools.Editing.Only_Inside_Indentation (Tree & "/again.adb", "      return A + B;")
                 and then not Model_Runner.Tools.Editing.Only_Inside_Indentation
                                (Tree & "/again.adb", "      if A > 0 then")
                 and then not Model_Runner.Tools.Editing.Only_Inside_Indentation
                                (Tree & "/again.adb", "return A + B;"),
                 "a passage was not told inside a line's indentation only");
         --  Matched loosely and given nothing in its place: the lines go,
         --  not a blank line left for them.
         Placed.Run ("write_file", "{""path"": ""gone.txt"", ""content"": ""a\nb  \nc\n""}",
                     Room, Last, Ended, Status);
         Placed.Run ("edit_file", "{""path"": ""gone.txt"", ""old_text"": ""b\n"", ""new_text"": """"}",
                     Room, Last, Ended, Status);
         Assert (Whole_File (Tree & "/gone.txt") = "a" & ASCII.LF & "c" & ASCII.LF,
                 "a loose edit to nothing left a blank line: " & Whole_File (Tree & "/gone.txt"));
         --  A revision no read gave -- "0", filled in by a model held to a
         --  call before it read the file -- is no revision; one of a read's
         --  shape that is not the file's is still refused.
         Placed.Run ("edit_file", "{""path"": ""gone.txt"", ""old_text"": ""c\n"", ""new_text"": ""d\n"","
                     & " ""revision"": ""0""}", Room, Last, Ended, Status);
         Assert (Ended.Changed and then Whole_File (Tree & "/gone.txt") = "a" & ASCII.LF & "d" & ASCII.LF,
                 "an edit naming revision 0 was refused: " & Room (Room'First .. Last));
         Placed.Run ("edit_file", "{""path"": ""gone.txt"", ""old_text"": ""d\n"", ""new_text"": ""e\n"","
                     & " ""revision"": ""0123456789abcdef""}", Room, Last, Ended, Status);
         Assert (not Ended.Changed and then Whole_File (Tree & "/gone.txt") = "a" & ASCII.LF & "d" & ASCII.LF,
                 "an edit naming another revision was taken: " & Room (Room'First .. Last));
         --  A file no one may write is not written over.
         Placed.Run ("write_file", "{""path"": ""locked.txt"", ""content"": ""mine""}", Room, Last, Ended, Status);
         declare
            Kept : constant Boolean := Hostkit.Metadata.Set_Permissions (Tree & "/locked.txt", 8#444#);
         begin
            Placed.Run ("read_file", "{""path"": ""locked.txt""}", Room, Last, Ended, Status);
            Placed.Run ("write_file", "{""path"": ""locked.txt"", ""content"": ""theirs""}", Room, Last, Ended,
                        Status);
            Assert (not Kept or else Hostkit.Host."=" (Hostkit.Host.Current, Hostkit.Host.Windows)
                    or else (not Ended.Changed and then Whole_File (Tree & "/locked.txt") = "mine"),
                    "a read-only file was written over: " & Room (Room'First .. Last));
            Assert (Hostkit.Metadata.Set_Permissions (Tree & "/locked.txt", 8#644#) or else not Kept,
                    "the read-only file could not be made writable again");
         end;
         --  Through a link to a file in the tree: the file named is written,
         --  and the link stays a link.
         Placed.Run ("write_file", "{""path"": ""target.txt"", ""content"": ""one""}", Room, Last, Ended, Status);
         if Hostkit.Fs.Create_Link ("target.txt", Tree & "/linked.txt") then
            Placed.Run ("read_file", "{""path"": ""linked.txt""}", Room, Last, Ended, Status);
            Placed.Run ("write_file", "{""path"": ""linked.txt"", ""content"": ""two""}", Room, Last, Ended,
                        Status);
            Assert (Hostkit.Fs.Is_Link (Tree & "/linked.txt") and then Whole_File (Tree & "/target.txt") = "two",
                    "a write through a link made the link a file and left what it named: "
                    & Room (Room'First .. Last));
         end if;
         --  A file of two names, written in place, while another task reads
         --  it: written all the same, both names holding the new text -- the
         --  run time refuses a second open of a file under its default form.
         Placed.Run ("write_file", "{""path"": ""twice.txt"", ""content"": ""one""}", Room, Last, Ended, Status);
         if Hostkit.Fs.Create_Hard_Link (Tree & "/twice.txt", Tree & "/again.txt") then
            declare
               Held : Ada.Streams.Stream_IO.File_Type;
            begin
               Placed.Run ("read_file", "{""path"": ""twice.txt""}", Room, Last, Ended, Status);
               Ada.Streams.Stream_IO.Open (Held, Ada.Streams.Stream_IO.In_File, Tree & "/twice.txt");
               Placed.Run ("write_file", "{""path"": ""twice.txt"", ""content"": ""two""}", Room, Last, Ended,
                           Status);
               Ada.Streams.Stream_IO.Close (Held);
               Assert (Whole_File (Tree & "/twice.txt") = "two" and then Whole_File (Tree & "/again.txt") = "two",
                       "a file of two names was not written while another task read it: "
                       & Room (Room'First .. Last));
            end;
         end if;
         --  A long name is written: the partial beside it was past a name's
         --  limit.
         declare
            Long_Name : constant String :=
              [1 .. (if Hostkit.Host."=" (Hostkit.Host.Current, Hostkit.Host.Windows) then 120 else 240) => 'n']
              & ".txt";
         begin
            Placed.Run ("write_file", "{""path"": """ & Long_Name & """, ""content"": ""long""}",
                        Room, Last, Ended, Status);
            Assert (Ended.Changed, "a file of a long name could not be written: " & Room (Room'First .. Last));
         end;

         --  A write that fails leaves no folder it made: a name past the
         --  limit fails after its folders were made, and they stayed.
         Placed.Run ("write_file", "{""path"": ""made/deep/" & [1 .. 300 => 'n'] & ".txt"", ""content"": ""x""}",
                     Room, Last, Ended, Status);
         Assert (not Ended.Changed and then not Ada.Directories.Exists (Tree & "/made"),
                 "a failed write left the folders it made");
         --  A file of two names, written under one, holds the new text under
         --  both: renamed over, the other name kept the old.
         Placed.Run ("write_file", "{""path"": ""hard.txt"", ""content"": ""one""}", Room, Last, Ended, Status);
         declare
            Linked : Boolean;
            Args   : GNAT.OS_Lib.Argument_List :=
              [new String'(Tree & "/hard.txt"), new String'(Tree & "/hard2.txt")];
         begin
            GNAT.OS_Lib.Spawn ("/bin/ln", Args, Linked);
            for One of Args loop
               GNAT.OS_Lib.Free (One);
            end loop;
            if Linked then
               Placed.Run ("read_file", "{""path"": ""hard.txt""}", Room, Last, Ended, Status);
               Placed.Run ("write_file", "{""path"": ""hard.txt"", ""content"": ""two""}", Room, Last, Ended,
                           Status);
               Assert (Whole_File (Tree & "/hard2.txt") = "two",
                       "a file of two names written under one kept the old text under the other");
               --  Shorter than it was: emptied first, not written over the
               --  start and the old tail left.
               Placed.Run ("read_file", "{""path"": ""hard.txt""}", Room, Last, Ended, Status);
               Placed.Run ("write_file", "{""path"": ""hard.txt"", ""content"": ""a""}", Room, Last, Ended,
                           Status);
               Assert (Whole_File (Tree & "/hard2.txt") = "a" and then Whole_File (Tree & "/hard.txt") = "a",
                       "a file of two names written shorter kept its old tail: " & Whole_File (Tree & "/hard.txt"));
               --  Written in place and the file would not open: its new
               --  text is kept whole in the partial, and said -- deleted,
               --  it was lost with the old. Its owner may not write it,
               --  its group may: not read-only, and not opened.
               if Hostkit.Metadata.Set_Permissions (Tree & "/hard.txt", 8#464#) then
                  Placed.Run ("read_file", "{""path"": ""hard.txt""}", Room, Last, Ended, Status);
                  Placed.Run ("write_file", "{""path"": ""hard.txt"", ""content"": ""three""}", Room, Last,
                              Ended, Status);
                  declare
                     Said : constant String := Room (Room'First .. Last);
                     Mark : constant Natural := Ada.Strings.Fixed.Index (Said, "kept whole in ");
                     Kept : constant String :=
                       (if Mark = 0 then "" else Ada.Strings.Fixed.Trim (Said (Mark + 14 .. Said'Last),
                                                                        Ada.Strings.Both));
                     Only : Natural := Kept'Last;
                  begin
                     while Only >= Kept'First and then Kept (Only) not in '0' .. '9' loop
                        Only := Only - 1;
                     end loop;
                     Assert (not Ended.Changed and then Mark > 0
                             and then Ada.Directories.Exists (Kept (Kept'First .. Only))
                             and then Whole_File (Kept (Kept'First .. Only)) = "three",
                             "a write in place that failed lost its new text: " & Said);
                     if Mark > 0 and then Ada.Directories.Exists (Kept (Kept'First .. Only)) then
                        Ada.Directories.Delete_File (Kept (Kept'First .. Only));
                     end if;
                  end;
                  Assert (Hostkit.Metadata.Set_Permissions (Tree & "/hard.txt", 8#644#),
                          "the file of two names could not be made writable again");
               end if;
            end if;
         end;
         --  A link to a file outside the tree a write is held to is
         --  replaced as itself, never written through: the state's restore
         --  and the take-in of work write with no tree, and a link planted
         --  there wrote to a file outside the project. A read-only file it
         --  names is no refusal: the link is what is written.
         declare
            Away    : constant String := Ada.Directories.Full_Name ("obj") & "/tools-away";
            Outside : constant String := Away & "/outside.txt";
            Put     : Model_Runner.Tools.Editing.Said;
            Ignored : Boolean;
         begin
            if Ada.Directories.Exists (Away) then
               Ada.Directories.Delete_Tree (Away);
            end if;
            Ada.Directories.Create_Path (Away);
            Put_Bytes (Outside, "theirs");
            --  Of two names, as a written-in-place file is: a link's count
            --  is what it names, and the write went through it.
            declare
               Linked : Boolean;
               Args   : GNAT.OS_Lib.Argument_List := [new String'(Outside), new String'(Away & "/second.txt")];
            begin
               GNAT.OS_Lib.Spawn ("/bin/ln", Args, Linked);
               for One of Args loop
                  GNAT.OS_Lib.Free (One);
               end loop;
            end;
            Ignored := Hostkit.Metadata.Set_Permissions (Outside, 8#444#);
            if Hostkit.Fs.Create_Link (Outside, Tree & "/away.txt")
              and then Hostkit.Fs.Create_Link (Outside, Tree & "/away2.txt")
            then
               Model_Runner.Tools.Editing.Replace ("away.txt", "mine", Put, Base => Tree);
               Assert (not Put.Failed and then Whole_File (Outside) = "theirs"
                       and then not Hostkit.Fs.Is_Link (Tree & "/away.txt")
                       and then Whole_File (Tree & "/away.txt") = "mine",
                       "a write held to a tree went through a link to a file outside it");
               Model_Runner.Tools.Editing.Replace (Tree & "/away2.txt", "mine", Put);
               Assert (not Put.Failed and then Whole_File (Outside) = "theirs"
                       and then not Hostkit.Fs.Is_Link (Tree & "/away2.txt"),
                       "a write with no tree went through a link to a file outside");
               Ada.Directories.Delete_File (Tree & "/away.txt");
               Ada.Directories.Delete_File (Tree & "/away2.txt");
            end if;
            Ignored := Hostkit.Metadata.Set_Permissions (Outside, 8#644#);
            Ada.Directories.Delete_Tree (Away);
         end;
         --  A long name's stale partial, an hour old, is cleared at its next
         --  write: looked for under the whole name, it was never found.
         declare
            Long_Name : constant String :=
              [1 .. (if Hostkit.Host."=" (Hostkit.Host.Current, Hostkit.Host.Windows) then 120 else 240) => 'n']
              & ".txt";
            Prefix    : constant String :=
              Long_Name (Long_Name'First .. Long_Name'First + Natural'Min (Long_Name'Length, 160) - 1);
            Stale     : constant String :=
              Tree & "/." & Prefix & ".model_runner-partial.1.1";
         begin
            Put_Bytes (Stale, "left by a crash");
            GNAT.OS_Lib.Set_File_Last_Modify_Time_Stamp (Stale, GNAT.OS_Lib.GM_Time_Of (2020, 1, 1, 0, 0, 0));
            Placed.Run ("read_file", "{""path"": """ & Long_Name & """}", Room, Last, Ended, Status);
            Placed.Run ("write_file", "{""path"": """ & Long_Name & """, ""content"": ""longer""}",
                        Room, Last, Ended, Status);
            Assert (Ended.Changed and then not Ada.Directories.Exists (Stale),
                    "a long name's stale partial was left: " & Room (Room'First .. Last));
         end;
         --  Changed after it was read and before its stamp was given: the
         --  stamp is of what was read, so a write over the change is
         --  refused -- stamped after, the old bytes went over the new.
         declare
            procedure Someone_Saves is
            begin
               Put_Bytes (Tree & "/raced.txt", "saved meanwhile");
            end Someone_Saves;
         begin
            Placed.Run ("write_file", "{""path"": ""raced.txt"", ""content"": ""first""}", Room, Last, Ended, Status);
            Model_Runner.Race_Points.Arm (Model_Runner.Race_Points.Read_File_Stamps,
                                          Someone_Saves'Unrestricted_Access);
            Placed.Run ("read_file", "{""path"": ""raced.txt""}", Room, Last, Ended, Status);
            Placed.Run ("write_file", "{""path"": ""raced.txt"", ""content"": ""mine""}", Room, Last, Ended,
                        Status);
            Assert (not Ended.Changed and then Whole_File (Tree & "/raced.txt") = "saved meanwhile",
                    "a write over a file saved as it was read went through: " & Room (Room'First .. Last));
         end;
         --  A sync the device would not take: what was written but not made
         --  durable is not put in place over the file, and a change already
         --  in place -- written into a file of two names, or renamed into a
         --  folder that would not sync -- is told as not durable.
         declare
            package Syncs renames Model_Runner.Durable_Syncs;
            Put : Model_Runner.Tools.Editing.Said;

            --  Whether a partial of NAME was left in the tree.
            function Partial_Left (Name : String) return Boolean is
               Search : Ada.Directories.Search_Type;
               Left   : Boolean;
            begin
               Ada.Directories.Start_Search (Search, Tree, "." & Name & ".model_runner-partial*");
               Left := Ada.Directories.More_Entries (Search);
               Ada.Directories.End_Search (Search);
               return Left;
            end Partial_Left;
            use type Hostkit.Durability.Outcome;
         begin
            --  The one after those passed fails, once.
            Syncs.Fail_Next (Syncs.Folder, Passing => 1);
            Assert (Syncs.Sync_Directory (Tree) = Hostkit.Durability.Synced
                    and then Syncs.Sync_Directory (Tree) = Hostkit.Durability.Failed
                    and then Syncs.Sync_Directory (Tree) = Hostkit.Durability.Synced,
                    "a sync said to fail after one passed did not fail once, then pass");
            Put_Bytes (Tree & "/synced.txt", "old");
            Assert (Syncs.Sync_File (Tree & "/synced.txt") = Hostkit.Durability.Synced,
                    "a sync no test said to fail did not pass");
            Syncs.Fail_Next (Syncs.File);
            Model_Runner.Tools.Editing.Replace ("synced.txt", "new", Put, Base => Tree);
            Assert (Put.Failed and then Whole_File (Tree & "/synced.txt") = "old"
                    and then not Partial_Left ("synced.txt"),
                    "a write that could not be made durable was put in place, or its partial left");
            Syncs.Fail_Next (Syncs.Folder);
            Model_Runner.Tools.Editing.Replace ("synced.txt", "new", Put, Base => Tree);
            Assert (not Put.Failed and then not Put.Durable and then Whole_File (Tree & "/synced.txt") = "new"
                    and then Model_Runner.Tools.Editing.Kept_Note (Put) /= "",
                    "a change renamed into a folder that would not sync was told as durable");
            declare
               Linked : Boolean;
               Args   : GNAT.OS_Lib.Argument_List :=
                 [new String'(Tree & "/synced.txt"), new String'(Tree & "/synced2.txt")];
            begin
               GNAT.OS_Lib.Spawn ("/bin/ln", Args, Linked);
               for One of Args loop
                  GNAT.OS_Lib.Free (One);
               end loop;
               if Linked then
                  --  The partial's sync passes; the file's own, after the
                  --  text was written into it, does not.
                  Syncs.Fail_Next (Syncs.File, Passing => 1);
                  Model_Runner.Tools.Editing.Replace ("synced.txt", "newer", Put, Base => Tree);
                  Assert (not Put.Failed and then not Put.Durable
                          and then Whole_File (Tree & "/synced2.txt") = "newer"
                          and then not Partial_Left ("synced.txt"),
                          "a change written in place that would not sync was told as durable");
                  Ada.Directories.Delete_File (Tree & "/synced2.txt");
               end if;
            end;
            Model_Runner.Tools.Editing.Replace ("synced.txt", "last", Put, Base => Tree);
            Assert (not Put.Failed and then Put.Durable, "a change that synced was told as not durable");
            Ada.Directories.Delete_File (Tree & "/synced.txt");
         end;
         --  A page larger than an answer holds is given head and tail, as a
         --  file is: held to the cap itself, the client refused it, and the
         --  call failed. Served here, once, from a socket of its own.
         declare
            use GNAT.Sockets;
            Listener : Socket_Type;
            Address  : Sock_Addr_Type := (Family => Family_Inet, Addr => Loopback_Inet_Addr, Port => 0);
            Page     : constant String := [1 .. 40_000 => 'p'];

            task Serve_Once is
               entry Start;
            end Serve_Once;

            task body Serve_Once is
               Peer   : Socket_Type;
               From   : Sock_Addr_Type;
               Stream : Stream_Access;
               Asked  : String (1 .. 4_096);
               Last   : Natural := 0;
               Ended  : Boolean := False;
            begin
               --  Socket setup can fail before Start. Let the parent's unwinding finish in that case.
               select
                  accept Start;
               or
                  terminate;
               end select;
               Accept_Socket (Listener, Peer, From);
               Stream := GNAT.Sockets.Stream (Peer);
               --  The request, to its blank line.
               while not Ended and then Last < Asked'Last loop
                  Last := Last + 1;
                  Character'Read (Stream, Asked (Last));
                  Ended := Last >= 4 and then Asked (Last - 3 .. Last) = ASCII.CR & ASCII.LF & ASCII.CR & ASCII.LF;
               end loop;
               String'Write (Stream, "HTTP/1.1 200 OK" & ASCII.CR & ASCII.LF & "Content-Type: text/plain"
                             & ASCII.CR & ASCII.LF & "Content-Length:" & Page'Length'Image & ASCII.CR & ASCII.LF
                             & "Connection: close" & ASCII.CR & ASCII.LF & ASCII.CR & ASCII.LF & Page);
               Free (Stream);
               Close_Socket (Peer);
            exception
               when others =>
                  null;
            end Serve_Once;
         begin
            Create_Socket (Listener);
            Bind_Socket (Listener, Address);
            Listen_Socket (Listener);
            Address := Get_Socket_Name (Listener);
            Ada.Environment_Variables.Set ("NO_PROXY", "127.0.0.1");
            Serve_Once.Start;
            Placed.Run ("http_get", "{""url"": ""http://127.0.0.1:" & Ada.Strings.Fixed.Trim (Address.Port'Image,
                                                                                            Ada.Strings.Left)
                        & "/page""}", Room, Last, Ended, Status);
            Close_Socket (Listener);
            Assert (E.Is_Ok (Status) and then Ada.Strings.Fixed.Index (Room (Room'First .. Last), "ppp") > 0
                    and then Ada.Strings.Fixed.Index (Room (Room'First .. Last), "request failed") = 0,
                    "a page larger than an answer holds was refused, not given head and tail: "
                    & Room (Room'First .. Natural'Min (Last, Room'First + 200)));
         end;
         --  A listing is stamped by its dot-named entries too, and retrieve
         --  by the folder it reads: a .env made beside a listing, or a note
         --  added to a folder outside the tree, left the answers as they were.
         declare
            Listed  : constant String := Placed.Stamp ("list_directory", "{""path"": "".""}");
            Notes   : constant String := Ada.Directories.Full_Name ("obj") & "/tools-notes";
            Retrieve_Arguments : constant String :=
              "{""folder"": """ & Jsonlib.Serializers.Escape (Notes) & """, ""query"": ""x""}";
         begin
            Ada.Directories.Create_Path (Tree & "/out");
            Assert (Listed /= Placed.Stamp ("list_directory", "{""path"": "".""}"),
                    "an empty folder made beside a listing left its stamp as it was");
            Ada.Directories.Delete_Directory (Tree & "/out");
            Put_Bytes (Tree & "/.env", "KEY=1");
            Assert (Listed /= Placed.Stamp ("list_directory", "{""path"": "".""}"),
                    "a dot-named file made beside a listing left its stamp as it was");
            Ada.Directories.Delete_File (Tree & "/.env");
            if Ada.Directories.Exists (Notes) then
               Ada.Directories.Delete_Tree (Notes);
            end if;
            Ada.Directories.Create_Path (Notes);
            declare
               Before : constant String := Placed.Stamp ("retrieve", Retrieve_Arguments);
            begin
               Put_Bytes (Notes & "/note.txt", "a note");
               Assert (Before /= Placed.Stamp ("retrieve", Retrieve_Arguments),
                       "a note added to the folder retrieve reads left its stamp as it was");
            end;
            Ada.Directories.Delete_Tree (Notes);
         end;
         --  A file with no revision -- bytes, or past what is read whole --
         --  is stamped by its change: one stamp for every version of it, a
         --  read again was answered from memory as it first was.
         declare
            First_Stamp : Ada.Strings.Unbounded.Unbounded_String;
         begin
            Put_Bytes (Tree & "/bytes.dat", "a" & ASCII.NUL & "b");
            First_Stamp := Ada.Strings.Unbounded.To_Unbounded_String
              (Placed.Stamp ("read_file", "{""path"": ""bytes.dat""}"));
            Put_Bytes (Tree & "/bytes.dat", "a" & ASCII.NUL & "bc");
            Assert (Ada.Strings.Unbounded.To_String (First_Stamp)
                    /= Placed.Stamp ("read_file", "{""path"": ""bytes.dat""}"),
                    "a file of bytes was stamped alike before and after it changed");
         end;
         --  A loose edit keeps the blank line the model gave its new text.
         Placed.Run ("write_file", "{""path"": ""blank.txt"", ""content"": ""foo  \nbaz\n""}",
                     Room, Last, Ended, Status);
         Placed.Run ("edit_file", "{""path"": ""blank.txt"", ""old_text"": ""foo\n"", ""new_text"": ""bar\n\n""}",
                     Room, Last, Ended, Status);
         Assert (Whole_File (Tree & "/blank.txt") = "bar" & ASCII.LF & ASCII.LF & "baz" & ASCII.LF,
                 "a loose edit dropped the blank line it was given: " & Whole_File (Tree & "/blank.txt"));

         --  Seen, and gone since: not made again over what was seen.
         Placed.Run ("read_file", "{""path"": ""loose.txt""}", Room, Last, Ended, Status);
         Ada.Directories.Delete_File (Tree & "/loose.txt");
         Placed.Run ("write_file", "{""path"": ""loose.txt"", ""content"": ""back""}", Room, Last, Ended, Status);
         Assert (not Ended.Changed and then not Ada.Directories.Exists (Tree & "/loose.txt"),
                 "a file seen and gone since was made again unseen: " & Room (Room'First .. Last));
         --  Read again, as it is told, and found gone: then it is made anew --
         --  remembered as seen, no write could ever make it again.
         Placed.Run ("read_file", "{""path"": ""loose.txt""}", Room, Last, Ended, Status);
         Placed.Run ("write_file", "{""path"": ""loose.txt"", ""content"": ""back""}", Room, Last, Ended, Status);
         Assert (Ended.Changed and then Whole_File (Tree & "/loose.txt") = "back",
                 "a file read again and found gone could not be made anew: " & Room (Room'First .. Last));

         --  A search held to what may be read shows nothing of a place
         --  denied; let go, it shows it again.
         declare
            package Pm renames Model_Runner.Framework.Permissions;
            Held : Pm.Permission_Set := Pm.Unrestricted;
         begin
            Ada.Directories.Create_Path (Tree & "/secret");
            Put_Bytes (Tree & "/secret/key.txt", "hidden value" & ASCII.LF);
            Held (Pm.Read_Source).Deny.Append ("secret");
            Held (Pm.Read_Specs).Deny.Append ("secret");
            Builtin.Hold_Reads (Tree, Held);
            Placed.Run ("search_code", "{""path"": ""."", ""pattern"": ""hidden value""}", Room, Last, Ended, Status);
            Builtin.Let_Reads_Go;
            Assert (Ada.Strings.Fixed.Index (Room (Room'First .. Last), "secret/key.txt") = 0,
                    "a search showed a file the agent may not read: " & Room (Room'First .. Last));
            Placed.Run ("search_code", "{""path"": ""."", ""pattern"": ""hidden value""}", Room, Last, Ended, Status);
            Assert (Ada.Strings.Fixed.Index (Room (Room'First .. Last), "key.txt") > 0,
                    "a search let go still held what it shows: " & Room (Room'First .. Last));
         end;

         --  Completion offers every command the table runs.
         Assert (Ada.Strings.Fixed.Index (Model_Runner.CLI.Project_Commands.Command_Names, " /why ") > 0
                 and then Ada.Strings.Fixed.Index (Model_Runner.CLI.Project_Commands.Command_Names, " /brief ") > 0,
                 "a project command was left out of the names offered");

         --  One argument given anew, by its name, not where its text first
         --  appears.
         Assert (Model_Runner.Tools.Builtin.With_Text_Argument
                   ("{""content"": ""/a"", ""path"": ""/a""}", "path", "a")
                 = "{""content"":""/a"",""path"":""a""}",
                 "an argument given anew changed another that spelt the same: "
                 & Model_Runner.Tools.Builtin.With_Text_Argument
                     ("{""content"": ""/a"", ""path"": ""/a""}", "path", "a"));

         --  Changed under it since it read it: refused, not made over what
         --  it did not see; read again, it may.
         declare
            Outside : Ada.Text_IO.File_Type;
         begin
            Ada.Text_IO.Open (Outside, Ada.Text_IO.Out_File, Tree & "/note.txt");
            Ada.Text_IO.Put (Outside, "theirs");
            Ada.Text_IO.Close (Outside);
         end;
         Placed.Run ("write_file", "{""path"": ""note.txt"", ""content"": ""mine""}", Room, Last, Ended, Status);
         Assert (Ada.Strings.Fixed.Index (Room (Room'First .. Last), "has changed since you last read") > 0,
                 "a write over a change made since the agent read the file was made: " & Room (Room'First .. Last));
         Placed.Run ("read_file", "{""path"": ""note.txt""}", Room, Last, Ended, Status);
         Placed.Run ("write_file", "{""path"": ""note.txt"", ""content"": ""mine""}", Room, Last, Ended, Status);
         Assert (Ended.Changed and then not Ended.Created
                 and then Ended.Before_Revision /= Tr.No_Revision
                 and then Ended.After_Revision = Tr.Mark (Model_Runner.Tools.Editing.Revision ("mine")),
                 "a write after reading again was not made, or did not say its revisions");

         --  Nothing written over something: refused, the file kept; an
         --  empty new file is a file.
         Placed.Run ("write_file", "{""path"": ""note.txt"", ""content"": """"}", Room, Last, Ended, Status);
         Assert (Ada.Strings.Fixed.Index (Room (Room'First .. Last), "would empty note.txt") > 0
                 and then Ada.Directories.">" (Ada.Directories.Size (Tree & "/note.txt"), 0),
                 "an empty write emptied a file that held text: " & Room (Room'First .. Last));
         if Ada.Directories.Exists (Tree & "/empty.txt") then
            Ada.Directories.Delete_File (Tree & "/empty.txt");
         end if;
         Placed.Run ("write_file", "{""path"": ""empty.txt"", ""content"": """"}", Room, Last, Ended, Status);
         Assert (Ended.Created, "an empty new file was refused");
         Ada.Directories.Delete_File (Tree & "/empty.txt");

         --  A file made: said as made; a folder that cannot be made: said
         --  why, not only that the write failed.
         if Ada.Directories.Exists (Tree & "/fresh.txt") then
            Ada.Directories.Delete_File (Tree & "/fresh.txt");
         end if;
         Placed.Run ("write_file", "{""path"": ""fresh.txt"", ""content"": ""new""}", Room, Last, Ended, Status);
         Assert (Ended.Created and then Ended.Before_Revision = Tr.No_Revision,
                 "a file made was not said to be made");
         --  Made durable, and no partial file of its making left beside it.
         declare
            Search : Ada.Directories.Search_Type;
            Item   : Ada.Directories.Directory_Entry_Type;
            Left   : Boolean := False;
         begin
            Ada.Directories.Start_Search (Search, Tree, "*model_runner-partial*");
            while Ada.Directories.More_Entries (Search) loop
               Ada.Directories.Get_Next_Entry (Search, Item);
               Left := True;
            end loop;
            Ada.Directories.End_Search (Search);
            Assert (not Left and then Ada.Strings.Fixed.Index (Room (Room'First .. Last), "durable") = 0,
                    "a write left its partial file behind, or was said not durable: " & Room (Room'First .. Last));
         end;
         Placed.Run ("write_file", "{""path"": ""note.txt/inner.txt"", ""content"": ""x""}", Room, Last, Ended, Status);
         Assert (Ada.Strings.Fixed.Index (Room (Room'First .. Last), "could not make the folder") > 0,
                 "a folder that could not be made was not said: " & Room (Room'First .. Last));
         Ada.Directories.Delete_File (Tree & "/fresh.txt");
         Ada.Directories.Delete_File (Tree & "/note.txt");

         --  A search that could not look everywhere does not say what is
         --  absent.
         declare
            Locked : constant String := Tree & "/locked.txt";
            Outside : Ada.Text_IO.File_Type;
            Ignored : Boolean;
            Found  : Model_Runner.Tools.Editing.Said;
         begin
            --  One left by a run that stopped before giving it back its
            --  permissions, given them back and gone first.
            if Ada.Directories.Exists (Locked) then
               Ignored := Hostkit.Metadata.Set_Permissions (Locked, 8#644#);
               Ada.Directories.Delete_File (Locked);
            end if;
            Ada.Text_IO.Create (Outside, Ada.Text_IO.Out_File, Locked);
            Ada.Text_IO.Put (Outside, "needle");
            Ada.Text_IO.Close (Outside);
            if Hostkit.Metadata.Set_Permissions (Locked, 0) then
               Found := Model_Runner.Tools.Editing.Search_Code (Tree, "needle");
               --  And retrieve says so too, beside what it ranked.
               Placed.Run ("retrieve", "{""folder"": ""."", ""query"": ""needle""}", Room, Last, Ended, Status);
               Assert (Ada.Strings.Fixed.Index (Room (Room'First .. Last), "(incomplete:") > 0
                       or else Ada.Strings.Fixed.Index (Room (Room'First .. Last), "needle") > 0,
                       "retrieve over a file it could not read said nothing of it: " & Room (Room'First .. Last));
               Ignored := Hostkit.Metadata.Set_Permissions (Locked, 8#644#);
               --  Root reads it anyway: then it is found, and nothing is said.
               Assert (Found.Incomplete
                       or else Ada.Strings.Fixed.Index (Ada.Strings.Unbounded.To_String (Found.Text), "needle") > 0,
                       "a search that could not read a file said nothing holds the text: "
                       & Ada.Strings.Unbounded.To_String (Found.Text));
            end if;
            Ada.Directories.Delete_File (Locked);
         end;
      end;

      --  A file read is stamped by what the file holds, so one changed
      --  under it -- by an editor, a build -- is read again; a tree read
      --  by the files under it; a call that reads no files by nothing.
      declare
         Path  : constant String := "tools-stamp.txt";
         Args  : constant String := "{""path"": """ & Path & """}";
         File  : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Path);
         Ada.Text_IO.Put (File, "one");
         Ada.Text_IO.Close (File);
         declare
            Before : constant String := Runner.Stamp ("read_file", Args);
            Tree   : constant String := Runner.Stamp ("find", "{""kind"": ""text"", ""query"": ""x""}");
         begin
            --  The same size where the host stamps a file to the nanosecond;
            --  where it gives only size and time, an edit the same size within
            --  its time's grain is one the tree's stamp cannot see -- so there
            --  the size moves.
            declare
               Fine : Boolean;
               Held : constant String := Hostkit.Metadata.Change_Stamp (Path, Fine);
               pragma Unreferenced (Held);
            begin
               Ada.Text_IO.Open (File, Ada.Text_IO.Out_File, Path);
               Ada.Text_IO.Put (File, (if Fine then "two" else "three"));
               Ada.Text_IO.Close (File);
            end;
            Assert (Before /= "" and then Runner.Stamp ("read_file", Args) /= Before,
                    "a file changed under a read kept its stamp: " & Before);
            Assert (Tree /= "" and then Runner.Stamp ("find", "{""kind"": ""text"", ""query"": ""x""}") /= Tree,
                    "a tree with a file changed in it kept its stamp");
            --  A file change is stamped too, by the file it would change: one
            --  that failed may run again once that has moved, or once it
            --  has been read whole -- the read said after the file's stamp.
            Assert (Runner.Stamp ("calculator", "{}") = ""
                    and then Ada.Strings.Fixed.Index
                               (Runner.Stamp ("write_file", Args), Runner.Stamp ("read_file", Args)) = 1
                    and then Ada.Strings.Fixed.Index
                               (Runner.Stamp ("edit_file", Args), Runner.Stamp ("read_file", Args)) = 1,
                    "a call that touches no files was given a stamp, or a file change none");
         end;
         Ada.Directories.Delete_File (Path);
      end;

      --  A file of megabytes is read on a stack of one: read a slice at a
      --  time, not copied onto the stack whole, twice.
      declare
         Path : constant String := "tools-big.txt";
         File : Ada.Text_IO.File_Type;
         Read : Boolean := False;
      begin
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Path);
         for Line in 1 .. 32 * 1024 loop
            --  Put_Line writes CRLF on Windows and LF elsewhere: keep each
            --  record at 64 bytes so the file is exactly two megabytes.
            Ada.Text_IO.Put_Line
              (File, [1 .. (if Hostkit.Host."=" (Hostkit.Host.Current, Hostkit.Host.Windows) then 62 else 63) => 'x']);
         end loop;
         Ada.Text_IO.Close (File);
         declare
            task Reader with Storage_Size => 1024 * 1024;
            task body Reader is
               Text   : Ada.Strings.Unbounded.Unbounded_String;
               Status : Model_Runner.Errors.Error_Info;
            begin
               Model_Runner.Tools.Editing.Read_Text (Path, Text, Status);
               Read := Model_Runner.Errors.Is_Ok (Status)
                 and then Ada.Strings.Unbounded.Length (Text) = 2 * 1024 * 1024;
            exception
               when others =>
                  Read := False;
            end Reader;
         begin
            null;
         end;
         Ada.Directories.Delete_File (Path);
         Assert (Read, "a file of two megabytes was not read on a stack of one");
      end;

      --  A tree with a link back up in it is stamped without following
      --  the link -- which walked the tree again at every level -- and the
      --  same twice.
      declare
         Folder : constant String := "tools-stamp-loop";
         Args   : constant String := "{""path"": """ & Folder & """}";
         Made   : Boolean;
         Gone   : Boolean;
      begin
         Ada.Directories.Create_Path (Folder);
         Made := Hostkit.Fs.Create_Link ("..", Folder & "/up");
         if Made then
            declare
               First  : constant String := Runner.Stamp ("list_directory", Args);
               Second : constant String := Runner.Stamp ("list_directory", Args);
            begin
               --  Taken down before anything is asserted: a link back up
               --  left in the tree is one every walk of it follows.
               Gone := Hostkit.Fs.Delete_Link (Folder & "/up");
               Ada.Directories.Delete_Directory (Folder);
               Assert (Gone and then First /= "" and then Second = First,
                       "a tree with a link back up was not stamped the same twice: " & First);
            end;
         else
            Ada.Directories.Delete_Directory (Folder);
         end if;
      end;

      Assert (Ended ("calculator", "{""a"": 2, ""b"": 2, ""op"": ""+""}") = Tr.Done,
              "an answered call did not end answered");
      --  A write changes the file; the same write again changes nothing,
      --  and says so.
      declare
         First  : constant Tr.Call_Outcome :=
           Ended ("write_file", "{""path"": ""tools-outcome-write.txt"", ""content"": ""same""}");
         Second : constant Tr.Call_Outcome :=
           Ended ("write_file", "{""path"": ""tools-outcome-write.txt"", ""content"": ""same""}");
         Third  : constant Tr.Call_Outcome :=
           Ended ("write_file", "{""path"": ""tools-outcome-write.txt"", ""content"": ""other""}");
      begin
         Ada.Directories.Delete_File ("tools-outcome-write.txt");
         Assert (First.Changed and then not Second.Changed and then Third.Changed
                 and then Second.Answer = Tr.Answered,
                 "a write of what a file already held was not told from one that changed it");
      end;
      Assert (Ended ("read_file", "{""path"": ""no-such-file-anywhere.txt""}")
              = Tr.Call_Outcome'(Answer => Tr.Failed, Refusal => Tr.Not_Refused, Changed => False, others => <>),
              "a read of a file not there did not end failed");

      --  Held where the harness said: refused, and by what.
      if not Ada.Directories.Exists (Root) then
         Ada.Directories.Create_Path (Root & "/.model_runner");
      end if;
      Env.Set (Pm.Agent_Root_Variable, Root);
      Env.Set (Pm.Agent_Permissions_Variable, Pm.Image (Pm.Unrestricted));
      declare
         Outside : constant Tr.Call_Outcome :=
           Ended ("read_file", "{""path"": ""../elsewhere.txt""}");
         State   : constant Tr.Call_Outcome :=
           Ended ("write_file", "{""path"": "".model_runner/evil"", ""content"": ""x""}");
         Program : constant Tr.Call_Outcome :=
           Ended ("shell", "{""command"": ""echo ran-it""}");
      begin
         Env.Clear (Pm.Agent_Root_Variable);
         Env.Clear (Pm.Agent_Permissions_Variable);
         Ada.Directories.Delete_Tree (Root);
         Assert (Outside =
                   Tr.Call_Outcome'(Answer => Tr.Refused, Refusal => Tr.Outside_Project,
                                   Changed => False, others => <>),
                 "a path out of the tree was not refused as outside the project");
         Assert (State =
                   Tr.Call_Outcome'(Answer => Tr.Refused, Refusal => Tr.Harness_Owned, Changed => False, others => <>),
                 "a write into the state was not refused as the harness's");
         Assert (Program =
                   Tr.Call_Outcome'(Answer => Tr.Refused, Refusal => Tr.Not_Permitted, Changed => False, others => <>),
                 "a program an agent may not run was not refused as not permitted");
      end;
   end Built_In_Calls_Say_How_They_Ended;

   --  What the loop does about a failure is the harness's decision, by
   --  the failure's class: room made for one that ran out of it, a backend
   --  error tried again while retries last, an unreadable call given back
   --  while chances last, and the rest an end.
   procedure Failures_Are_Recovered_By_Their_Class
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package A renames Model_Runner.Agent;
      use type A.Recovery_Action;
      use type A.Failure_Class;
   begin
      Assert (A.Class_Of (E.Make (E.Template_Output_Too_Large)) = A.Too_Large_To_Render
              and then A.Class_Of (E.Make (E.Generation_Context_Exhausted)) = A.Context_Exhausted
              and then A.Class_Of (E.Make (E.Generation_Cancelled)) = A.Interrupted
              and then A.Class_Of (E.Make (E.Tools_Call_Malformed)) = A.Unreadable_Call
              and then A.Class_Of (E.Make (E.IO_Read_Failed)) = A.Backend_Error,
              "a failure was put in the wrong class");
      Assert (A.Recovery_For (A.Context_Exhausted, True, 0, 0) = A.Compact_And_Retry
              and then A.Recovery_For (A.Context_Exhausted, False, 3, 3) = A.Stop
              and then A.Recovery_For (A.Backend_Error, True, 1, 0) = A.Retry_Same
              and then A.Recovery_For (A.Backend_Error, True, 0, 2) = A.Stop
              and then A.Recovery_For (A.Unreadable_Call, False, 0, 1) = A.Return_To_Model
              and then A.Recovery_For (A.Unreadable_Call, False, 5, 0) = A.Stop
              and then A.Recovery_For (A.Interrupted, True, 5, 5) = A.Stop,
              "a failure was not answered as its class is");
   end Failures_Are_Recovered_By_Their_Class;

   --  gpt-oss's harmony form: its template recognised, a call read out of
   --  a message addressed to "functions.NAME" in either place the header
   --  names it, the reasoning before a call taken as the turn's words, and
   --  an answer read off the final channel -- the reply's own markers kept
   --  out of the turn, which the template refuses.
   procedure Harmony_Calls_Are_Read
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      Offer : constant String :=
        "[{""type"": ""function"", ""function"": {""name"": ""list_directory"", "
        & """parameters"": {""type"": ""object"", ""properties"": {"
        & """path"": {""type"": ""string""}}}}}]";

      Defs   : aliased Tools.Definitions;
      Status : E.Error_Info;

      Call_Reply : constant String :=
        "<|channel|>analysis<|message|>Look at src first; A < B.<|end|>"
        & "<|start|>assistant<|channel|>commentary to=functions.list_directory"
        & " <|constrain|>json<|message|>{""path"": ""src""}";
      Header_Reply : constant String :=
        "<|start|>assistant to=functions.list_directory<|channel|>commentary"
        & " json<|message|>{""path"": "".""}";
      Answer_Reply : constant String :=
        "<|channel|>analysis<|message|>Done.<|end|><|start|>assistant"
        & "<|channel|>final<|message|>status: done" & ASCII.LF
        & "summary: listed<|return|>";

      function Read (Reply : String) return String is
         Asked : Tools.Calls;
         Said  : Ada.Strings.Unbounded.Unbounded_String;
      begin
         Tools.Read_Calls (Asked, Reply, Status, Syntax => Tools.Harmony_Call,
                           Offered => Defs'Unchecked_Access);
         if E.Is_Error (Status) then
            Tools.Close (Asked);
            return "error " & E.Error_Code'Image (Status.Code);
         end if;
         for Index in 1 .. Tools.Count (Asked) loop
            Ada.Strings.Unbounded.Append
              (Said, Tools.Called (Asked, Index) & "("
                     & Tools.Arguments (Asked, Index) & ")");
         end loop;
         Tools.Close (Asked);
         return Ada.Strings.Unbounded.To_String (Said);
      end Read;

      procedure Same (Got, Wanted, What : String) is
      begin
         Assert (Got = Wanted, What & ": [" & Got & "] where [" & Wanted
                 & "] was meant");
      end Same;
   begin
      Tools.Read (Defs, Offer, Status);
      Assert (E.Is_Ok (Status), "the offer did not parse");

      declare
         use Ada.Streams.Stream_IO;
         File : File_Type;
      begin
         Open (File, In_File, "fixtures/gpt-oss-own.jinja");
         declare
            Text : String (1 .. Natural (Size (File)));
            Last : Ada.Streams.Stream_Element_Offset;
            Raw  : Ada.Streams.Stream_Element_Array
              (1 .. Ada.Streams.Stream_Element_Offset (Text'Length));
         begin
            Read (File, Raw, Last);
            for Index in Text'Range loop
               Text (Index) := Character'Val
                 (Raw (Ada.Streams.Stream_Element_Offset (Index)));
            end loop;
            Same (Model_Runner.Templates.Recognise (Text),
                  Model_Runner.Templates.Harmony_Shape,
                  "gpt-oss's own template was not recognised");
         end;
         Close (File);
      end;
      Assert (Tools."=" (Model_Runner.Templates.Reading_Syntax
                           (Model_Runner.Templates.Harmony_Shape),
                         Tools.Harmony_Call),
              "a harmony template's calls were not read in its syntax");

      Same (Read (Call_Reply), "list_directory({""path"": ""src""})",
            "a call named on the channel was not read");
      Same (Read (Header_Reply), "list_directory({""path"": "".""})",
            "a call named in the header was not read");
      Same (Read ("<|start|>assistant to=functions.list_directorycommentary json<|message|>{""path"": "".""}"),
            "list_directory({""path"": "".""})",
            "a channel's name run into the recipient's, its marker left out, was read as part of the name");
      Same (Read (Answer_Reply), "", "an answer was read as a call");
      Same (Read ("<|channel|>commentary to=functions.list_directory json"),
            "error TOOLS_CALL_MALFORMED",
            "a call cut off before its body was not refused");

      declare
         First, Last : Natural;
      begin
         Tools.Spoken_Span (Call_Reply, Tools.Harmony_Call, First, Last);
         Same (Call_Reply (First .. Last), "Look at src first; A < B.",
               "the reasoning before a call was not the turn's words");
      end;

      Same (Tools.Harmony_Answer (Answer_Reply),
            "status: done" & ASCII.LF & "summary: listed",
            "the final channel's message was not the answer");
      Same (Tools.Harmony_Answer (Call_Reply), "",
            "a reply that only called answered something");
      Same (Model_Runner.Agent.Answer_Of (Answer_Reply),
            "status: done" & ASCII.LF & "summary: listed",
            "the agent did not take the final channel as the answer");

      --  And a chat's turn, as the interactive mode keeps it: the final
      --  message for harmony, the reply with its reasoning closed else.
      Same (Model_Runner.Conversation.Reply_Turn
              (Answer_Reply, Tools.Harmony_Call),
            "status: done" & ASCII.LF & "summary: listed",
            "a harmony chat turn kept more than its final message");
      Same (Model_Runner.Conversation.Reply_Turn
              ("<think>" & ASCII.LF & "hm", Tools.Tool_Call_JSON),
            Model_Runner.Conversation.Closed_Reasoning
              ("<think>" & ASCII.LF & "hm"),
            "another chat turn was not its reply with the reasoning closed");

      --  And a turn appended as the template will read it back: the
      --  answer alone, the call's reasoning beside its call.
      declare
         Talk    : Model_Runner.Conversation.History;
         Reading : E.Error_Info;
      begin
         Model_Runner.Conversation.Open (Talk, Status => Status);
         Model_Runner.Conversation.Append
           (Talk, Model_Runner.Conversation.User_Role, "go", Status);
         Model_Runner.Conversation.Append_Reply
           (Talk, Call_Reply, Status, Reading, Syntax => Tools.Harmony_Call,
            Offered => Defs'Unchecked_Access);
         Same (Model_Runner.Conversation.Content_At (Talk, 2),
               "Look at src first; A < B.",
               "a calling turn kept more than its reasoning");
         Assert (Model_Runner.Conversation.Call_Count (Talk, 2) = 1,
                 "a calling turn did not carry its call");
         Model_Runner.Conversation.Append_Reply
           (Talk, Answer_Reply, Status, Reading, Syntax => Tools.Harmony_Call,
            Offered => Defs'Unchecked_Access);
         Same (Model_Runner.Conversation.Content_At (Talk, 3),
               "status: done" & ASCII.LF & "summary: listed",
               "an answering turn kept the channels' markers");
         Model_Runner.Conversation.Close (Talk);
      end;

      Tools.Close (Defs);
   end Harmony_Calls_Are_Read;

   --  Calls read as each family writes them, round 13 of the review:
   --  a Qwen3-Coder value keeps its indent and is typed by its schema;
   --  Llama 3's "parameters" is read; Mistral's [TOOL_CALLS] and
   --  DeepSeek's two forms are read, recognised in a template and held
   --  by the grammar; a MiniCPM reply's words end where its first call
   --  begins; prose, reasoning and a tag's value may hold any tag but
   --  the call's own; a call is read past the reasoning, never in it; an
   --  answer is what follows the first close of the reasoning; a
   --  Functionary recipient is a tool on offer; an object standing open
   --  is a call only where it names one.
   procedure Calls_Are_Read_As_Families_Write_Them
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      LF : constant Character := ASCII.LF;

      Offer : constant String :=
        "[{""type"": ""function"", ""function"": {""name"": ""edit"", "
        & """parameters"": {""type"": ""object"", ""properties"": {"
        & """old_string"": {""type"": ""string""}, "
        & """version"": {""type"": ""string""}, "
        & """count"": {""type"": ""integer""}, "
        & """flag"": {""type"": ""boolean""}, "
        & """tags"": {""type"": ""array""}, "
        & """amount"": {""type"": ""number""}, "
        & """nothing"": {""type"": ""null""}, "
        & """meta"": {""type"": ""object""}}}}}]";

      Defs : aliased Tools.Definitions;

      --  The calls a reply carries in a syntax, as name(arguments) one
      --  after another; or the error it was refused with.
      function Read
        (Reply   : String;
         Syntax  : Tools.Call_Syntax;
         Offered : Boolean := True) return String
      is
         Asked  : Tools.Calls;
         Status : E.Error_Info;
         Said   : Ada.Strings.Unbounded.Unbounded_String;
      begin
         Tools.Read_Calls
           (Asked, Reply, Status, Syntax => Syntax,
            Offered => (if Offered then Defs'Unchecked_Access else null));
         if E.Is_Error (Status) then
            Tools.Close (Asked);
            return "error " & E.Error_Code'Image (Status.Code);
         end if;
         for Index in 1 .. Tools.Count (Asked) loop
            Ada.Strings.Unbounded.Append
              (Said, Tools.Called (Asked, Index) & "("
                     & Tools.Arguments (Asked, Index) & ")");
         end loop;
         Tools.Close (Asked);
         return Ada.Strings.Unbounded.To_String (Said);
      end Read;

      --  The calls read and what the reading said, a call that would not
      --  read beside them.
      function Read_Kept (Reply : String; Syntax : Tools.Call_Syntax) return String is
         Asked  : Tools.Calls;
         Status : E.Error_Info;
         Said   : Ada.Strings.Unbounded.Unbounded_String;
      begin
         Tools.Read_Calls (Asked, Reply, Status, Syntax => Syntax, Offered => Defs'Unchecked_Access);
         for Index in 1 .. Tools.Count (Asked) loop
            Ada.Strings.Unbounded.Append
              (Said, Tools.Called (Asked, Index) & "(" & Tools.Arguments (Asked, Index) & ")");
         end loop;
         Tools.Close (Asked);
         return Ada.Strings.Unbounded.To_String (Said) & " | " & E.Error_Code'Image (Status.Code);
      end Read_Kept;

      function Span
        (Reply : String; Syntax : Tools.Call_Syntax) return String
      is
         First, Last : Natural;
      begin
         Tools.Spoken_Span (Reply, Syntax, First, Last);
         return Reply (First .. Last);
      end Span;

      procedure Same (Got, Wanted, What : String) is
      begin
         Assert (Got = Wanted, What & ": [" & Got & "] where [" & Wanted
                 & "] was meant");
      end Same;

      Status : E.Error_Info;

      Ds_Fenced : constant String :=
        Tools.DeepSeek_Calls_Begin & Tools.DeepSeek_Call_Begin & "function"
        & Tools.DeepSeek_Sep & "edit" & LF & "```json" & LF
        & "{""count"": 2}" & LF & "```" & Tools.DeepSeek_Call_End
        & Tools.DeepSeek_Calls_End;
      Ds_Plain  : constant String :=
        Tools.DeepSeek_Calls_Begin & Tools.DeepSeek_Call_Begin & "edit"
        & Tools.DeepSeek_Sep & "{""count"": 3}" & Tools.DeepSeek_Call_End
        & Tools.DeepSeek_Calls_End;
   begin
      Tools.Read (Defs, Offer, Status);
      Assert (E.Is_Ok (Status), "the offer would not read");
      Same (Tools.Definition (Defs, Tools.Max_Definitions), "",
            "a definition outside the offer was not empty");

      --  Qwen3-Coder: one line break either side of a value is the form's;
      --  the rest, and the schema's type, are the value's.
      Same (Read ("<tool_call>" & LF & "<function=edit>" & LF
                  & "<parameter=old_string>" & LF & "    return x" & LF
                  & "</parameter>" & LF
                  & "<parameter=version>" & LF & "3.10" & LF & "</parameter>"
                  & LF & "<parameter=count>" & LF & "42" & LF & "</parameter>"
                  & LF & "<parameter=flag>" & LF & "true" & LF & "</parameter>"
                  & LF & "</function>" & LF & "</tool_call>", Tools.Qwen_XML),
            "edit({""old_string"": ""    return x"", ""version"": ""3.10"", "
            & """count"": 42, ""flag"": true})",
            "a Qwen3-Coder call's values were trimmed or typed by their look");
      --  A value that spells the call's closing tag -- a file about such
      --  calls -- is the value whole: the call was cut there, and the file
      --  written short.
      Same (Read ("<tool_call>" & LF & "<function=edit>" & LF
                  & "<parameter=old_string>" & LF & "a</function>b" & LF & "</parameter>" & LF
                  & "</function>" & LF & "</tool_call>", Tools.Qwen_XML),
            "edit({""old_string"": ""a</function>b""})",
            "a Qwen3-Coder value spelling </function> cut the call there");
      --  A parameter left open does not swallow the next call: its value
      --  ends where its call's envelope does.
      Same (Read ("<tool_call>" & LF & "<function=edit>" & LF & "<parameter=old_string>" & LF & "a" & LF
                  & "</function>" & LF & "</tool_call>" & LF
                  & "<tool_call>" & LF & "<function=edit>" & LF & "<parameter=old_string>" & LF & "b" & LF
                  & "</parameter>" & LF & "</function>" & LF & "</tool_call>", Tools.Qwen_XML),
            "edit({""old_string"": ""a""})edit({""old_string"": ""b""})",
            "a Qwen3-Coder parameter left open swallowed the call after it");
      --  A value that spells the envelope's close -- a file about calls --
      --  is the value whole too: bounded at the spelled tag, it was cut.
      Same (Read ("<tool_call>" & LF & "<function=edit>" & LF
                  & "<parameter=old_string>" & LF & "a</tool_call></function>b" & LF & "</parameter>" & LF
                  & "</function>" & LF & "</tool_call>", Tools.Qwen_XML),
            "edit({""old_string"": ""a</tool_call></function>b""})",
            "a Qwen3-Coder value spelling </tool_call> cut the call there");
      Same (Read ("<function=other>" & LF & "<parameter=n>" & LF & "0123" & LF
                  & "</parameter>" & LF & "</function>", Tools.Qwen_XML,
                  Offered => False),
            "other({""n"": ""0123""})",
            "a leading nought was written as a bare number");

      --  MiniCPM's XML form applies the offered schema too.  JSON scalar,
      --  collection and null values remain typed; text which does not match
      --  that type remains a string so the tool can report it precisely.
      Same (Read ("<function name=""edit"">"
                  & "<param name=""amount""> -1.25e+2 </param>"
                  & "<param name=""flag"">false</param>"
                  & "<param name=""nothing"">null</param>"
                  & "<param name=""tags"">[""x"", 3]</param>"
                  & "<param name=""meta"">{""ok"": true}</param>"
                  & "</function>", Tools.Function_XML),
            "edit({""amount"": -1.25e+2, ""flag"": false, ""nothing"": null, "
            & """tags"": [""x"", 3], ""meta"": {""ok"": true}})",
            "a MiniCPM call did not preserve values matching its schema");
      Same (Read ("<function name=""edit"">"
                  & "<param name=""amount"">1.</param>"
                  & "<param name=""flag"">yes</param>"
                  & "<param name=""nothing"">none</param>"
                  & "<param name=""tags"">not a list</param>"
                  & "<param name=""meta"">not an object</param>"
                  & "</function>", Tools.Function_XML),
            "edit({""amount"": ""1."", ""flag"": ""yes"", ""nothing"": ""none"", "
            & """tags"": ""not a list"", ""meta"": ""not an object""})",
            "a MiniCPM call did not retain values which miss their schema");
      declare
         Raw : constant String :=
           "<function name=""edit""><param name=""old_string"">a"
           & [1 => '"'] & [1 => '\'] & [1 => ASCII.CR]
           & [1 => ASCII.HT] & [1 => ASCII.FF]
           & "b</param></function>";
         Got : constant String := Read (Raw, Tools.Function_XML);
      begin
         Assert (Ada.Strings.Fixed.Index (Got, [1 => '\'] & [1 => '"']) > 0
                 and then Ada.Strings.Fixed.Index (Got, "\\") > 0
                 and then Ada.Strings.Fixed.Index (Got, "\r") > 0
                 and then Ada.Strings.Fixed.Index (Got, "\t") > 0
                 and then Ada.Strings.Fixed.Index (Got, "\u000c") > 0,
                 "a MiniCPM string did not JSON-escape its controls: [" & Got & "]");
      end;

      --  Raw controls in a JSON string are normalised before parsing, and
      --  escapes inside arguments written as a JSON string are decoded and
      --  emitted again as valid JSON.
      declare
         Raw : constant String :=
           "<tool_call>{""name"": ""edit"", ""arguments"": "
           & "{""old_string"": ""a" & [1 => '\'] & [1 => '\']
           & [1 => ASCII.CR]
           & "\f\u0001b""}}</tool_call>";
         Got : constant String := Read (Raw, Tools.Tool_Call_JSON);
      begin
         Assert (Ada.Strings.Fixed.Index (Got, "\\") > 0
                 and then Ada.Strings.Fixed.Index (Got, "\r") > 0
                 and then Ada.Strings.Fixed.Index (Got, "\f") > 0
                 and then Ada.Strings.Fixed.Index (Got, "\u0001") > 0,
                 "raw JSON controls were not normalised: [" & Got & "]");
      end;
      Same (Read ("<tool_call>{""name"": ""edit"", ""arguments"": "
                  & """{\""old_string\"": \""a\t\rb\""}""}</tool_call>",
                  Tools.Tool_Call_JSON),
            "edit({""old_string"": ""a\t\rb""})",
            "tab and return escapes in string-held arguments were not preserved");
      Same (Read ("<tool_call>{""name"": ""edit"", ""arguments"": "
                  & """{\""old_string\"": \""a\b\fb\""}""}</tool_call>",
                  Tools.Tool_Call_JSON),
            "error TOOLS_CALL_MALFORMED",
            "backspace and form-feed decoded into invalid nested JSON were accepted");

      --  CRLF framing and missing parameter names in Qwen's XML form.
      Same (Read ("<function=edit>" & ASCII.CR & LF
                  & "<parameter=old_string>" & ASCII.CR & LF
                  & "x" & ASCII.CR & LF & "</parameter>" & ASCII.CR & LF
                  & "<parameter>" & LF & "ignored" & LF & "</parameter>" & LF
                  & "</function>", Tools.Qwen_XML),
            "edit({""old_string"": ""x""})",
            "a Qwen CRLF value or unnamed parameter was not handled");
      Same (Read_Kept ("<function=>" & LF & "</function>", Tools.Qwen_XML),
            " | TOOLS_CALL_MALFORMED",
            "a Qwen function without a name was not refused");

      --  Expansion while producing JSON is bounded in both XML forms.
      Same (Read_Kept
              ("<function name=""edit""><param name=""old_string"">"
               & [1 .. Tools.Max_Call_Bytes => '"']
               & "</param></function>", Tools.Function_XML),
            " | TOOLS_TOO_LARGE",
            "a MiniCPM call grown too large as JSON was not bounded");
      Same (Read_Kept
              ("<function=edit>" & LF & "<parameter=old_string>" & LF
               & [1 .. Tools.Max_Call_Bytes => '"'] & LF
               & "</parameter>" & LF & "</function>", Tools.Qwen_XML),
            " | TOOLS_TOO_LARGE",
            "a Qwen call grown too large as JSON was not bounded");
      Same (Read_Kept
              ("<function name=""" & [1 .. Tools.Max_Call_Bytes => 'x']
               & """></function>", Tools.Function_XML),
            " | TOOLS_TOO_LARGE",
            "a MiniCPM function name larger than the call pool was not bounded");
      declare
         Reply : Ada.Strings.Unbounded.Unbounded_String;
      begin
         for Index in 1 .. Tools.Max_Calls + 1 loop
            Ada.Strings.Unbounded.Append
              (Reply, "<function name=""x""></function>");
         end loop;
         declare
            Got : constant String :=
              Read_Kept
                (Ada.Strings.Unbounded.To_String (Reply),
                 Tools.Function_XML);
         begin
            Assert (Ada.Strings.Fixed.Index
                      (Got, " | TOOLS_TOO_MANY") > 0,
                    "more calls than the bounded call table were accepted: ["
                    & Got & "]");
         end;
      end;

      --  An opening named in prose before the call is the prose's, and a
      --  call whose close was never written ends where the next opens: read
      --  to the next close, each took the real call with it.
      Same (Read ("I'll use a <tool_call> block." & LF
                  & "<tool_call>{""name"": ""edit"", ""arguments"": {""count"": 1}}</tool_call>",
                  Tools.Tool_Call_JSON),
            "edit({""count"": 1})",
            "a <tool_call> named in prose took the call after it");
      Same (Read ("<tool_call>{""name"": ""edit"", ""arguments"": {""count"": 1}}" & LF
                  & "<tool_call>{""name"": ""edit"", ""arguments"": {""count"": 2}}</tool_call>",
                  Tools.Tool_Call_JSON),
            "edit({""count"": 1})edit({""count"": 2})",
            "a call whose close was missing took the next call with it");

      --  Gemma4's calls: bare keys, strings between its marks, numbers,
      --  truth, lists and objects, each written again as JSON; the words
      --  before the first call are what it said.
      declare
         Q     : constant String := Tools.Gemma4_Quote;
         Reply : constant String :=
           "Let me edit." & Tools.Gemma4_Call_Open & "edit{count:2,text:" & Q & "a, b: {c}" & Q
           & ",tags:[" & Q & "x" & Q & ",3],deep:{on:true,off:null}}" & Tools.Gemma4_Call_Close;
      begin
         Same (Read_Kept (Reply, Tools.Gemma4_Call),
               "edit({""count"": 2, ""text"": ""a, b: {c}"", ""tags"": [""x"", 3], ""deep"": "
               & "{""on"": true, ""off"": null}}) | NO_ERROR",
               "a Gemma4 call was not read as the JSON it means");
         Same (Span (Reply, Tools.Gemma4_Call), "Let me edit.", "a Gemma4 reply's words were not cut at its call");
      end;

      --  In every syntax a call that will not read leaves the calls after
      --  it, and is said: stopped at it, the rest were dropped and the
      --  model told the others ran.
      declare
         Kept : constant String := "edit({""count"": 2}) | TOOLS_CALL_MALFORMED";
      begin
         Same (Read_Kept ("<function><param name=""count"">1</param></function>"
                          & "<function name=""edit""><param name=""count"">2</param></function>",
                          Tools.Function_XML),
               Kept, "a Llama function call that would not read dropped the next");
         Same (Read_Kept (Tools.Mistral_Calls & "edit" & Tools.Mistral_Args & "{""count"": 1,}"
                          & Tools.Mistral_Calls & "edit" & Tools.Mistral_Args & "{""count"": 2}",
                          Tools.Mistral_Call),
               Kept, "a Mistral call that would not read dropped the next");
         Same (Read_Kept (Tools.DeepSeek_Calls_Begin
                          & Tools.DeepSeek_Call_Begin & "edit" & Tools.DeepSeek_Sep & "{""count"": 1,}"
                          & Tools.DeepSeek_Call_End
                          & Tools.DeepSeek_Call_Begin & "edit" & Tools.DeepSeek_Sep & "{""count"": 2}"
                          & Tools.DeepSeek_Call_End & Tools.DeepSeek_Calls_End,
                          Tools.DeepSeek_Plain),
               Kept, "a DeepSeek call that would not read dropped the next");
         --  A DeepSeek call whose string never closes is passed, and the
         --  next read: string and all, it hid every marker after it.
         Same (Read_Kept (Tools.DeepSeek_Calls_Begin
                          & Tools.DeepSeek_Call_Begin & "edit" & Tools.DeepSeek_Sep & "{""old_string"": ""x}"
                          & Tools.DeepSeek_Call_End
                          & Tools.DeepSeek_Call_Begin & "edit" & Tools.DeepSeek_Sep & "{""count"": 2}"
                          & Tools.DeepSeek_Call_End & Tools.DeepSeek_Calls_End,
                          Tools.DeepSeek_Plain),
               Kept, "a DeepSeek call with a string never closed took the next with it");
         Same (Read_Kept (">>>edit" & LF & "{""count"": 1" & LF & ">>>edit" & LF & "{""count"": 2}",
                          Tools.Recipient_JSON),
               Kept, "a recipient call that would not read dropped the next");
         Same (Read_Kept (Tools.Gemma4_Call_Open & "edit{count:}" & Tools.Gemma4_Call_Close
                          & Tools.Gemma4_Call_Open & "edit{count:2}" & Tools.Gemma4_Call_Close,
                          Tools.Gemma4_Call),
               Kept, "a Gemma4 call that would not read dropped the next");
         Same (Read_Kept ("<|channel|>commentary " & Tools.Harmony_Recipient & "edit" & Tools.Harmony_Message
                          & "{""count"": 1" & "<|call|>"
                          & "<|channel|>commentary " & Tools.Harmony_Recipient & "edit"
                          & Tools.Harmony_Message & "{""count"": 2}<|call|>",
                          Tools.Harmony_Call),
               Kept, "a harmony call that would not read dropped the next");
         Same (Read_Kept ("```tool_code" & LF & "edit(count=)" & LF & "```" & LF
                          & "```tool_code" & LF & "edit(count=2)" & LF & "```", Tools.Python_Code),
               Kept, "a Python call that would not read dropped the next");
         --  A call whose close was never written ends where the next
         --  opens: run to the next one's close, the two were read as one,
         --  or the next dropped.
         Same (Read_Kept ("<function name=""edit""><param name=""count"">1</param>"
                          & "<function name=""edit""><param name=""count"">2</param></function>",
                          Tools.Function_XML),
               Kept, "a Llama function call never closed took the next with it");
         Same (Read_Kept ("<function=edit>" & LF & "<parameter=count>" & LF & "1" & LF & "</parameter>" & LF
                          & "<function=edit>" & LF & "<parameter=count>" & LF & "2" & LF & "</parameter>" & LF
                          & "</function>",
                          Tools.Qwen_XML),
               Kept, "a Qwen3-Coder call never closed took the next with it");
         Same (Read_Kept (Tools.DeepSeek_Calls_Begin
                          & Tools.DeepSeek_Call_Begin & "edit" & Tools.DeepSeek_Sep & "{""count"": 1}"
                          & Tools.DeepSeek_Call_Begin & "edit" & Tools.DeepSeek_Sep & "{""count"": 2}"
                          & Tools.DeepSeek_Call_End & Tools.DeepSeek_Calls_End,
                          Tools.DeepSeek_Plain),
               Kept, "a DeepSeek call never closed took the next with it");
         --  A Mistral call with no arguments before the next, and a Python
         --  call that will not read before another in the same block.
         Same (Read_Kept (Tools.Mistral_Calls & "edit"
                          & Tools.Mistral_Calls & "edit" & Tools.Mistral_Args & "{""count"": 2}",
                          Tools.Mistral_Call),
               Kept, "a Mistral call with no arguments dropped the next");
         Same (Read_Kept ("```tool_code" & LF & "edit(count=)" & LF & "edit(count=2)" & LF & "```",
                          Tools.Python_Code),
               Kept, "a Python call that would not read dropped the next in its block");
      end;
      --  A Llama function value that spells the call's close is the value
      --  whole, and one never closed runs to the call's end: cut at the
      --  spelled close, the file was written short, and an open one lost
      --  its last seven characters.
      declare
         Kept : constant String := "edit({""old_string"": ""a</function>b""}) | NO_ERROR";
      begin
         Same (Read_Kept ("<function name=""edit""><param name=""old_string"">a</function>b</param></function>",
                          Tools.Function_XML),
               Kept, "a Llama function value spelling </function> cut the call there");
         Same (Read_Kept ("<function name=""edit""><param name=""old_string"">abcdefghij</function>",
                          Tools.Function_XML),
               "edit({""old_string"": ""abcdefghij""}) | NO_ERROR", "a Llama function value left open lost its end");
      end;

      --  The shape the tools are offered in, its arguments inside its
      --  "function" beside its name: looked for at the top alone, the call
      --  ran with none.
      Same (Read ("<tool_call>{""type"": ""function"", ""function"": {""name"": ""edit"", "
                  & """arguments"": {""count"": 1}}}</tool_call>", Tools.Tool_Call_JSON),
            "edit({""count"": 1})",
            "a call's arguments inside its ""function"" were not read");
      --  Arguments written as a string whose text holds a line break: read
      --  back out, the break is raw, and is escaped as every call's is.
      Same (Read ("<tool_call>{""name"": ""edit"", ""arguments"": ""{\""old_string\"": \""x\ny\""}""}"
                  & "</tool_call>", Tools.Tool_Call_JSON),
            "edit({""old_string"": ""x\ny""})",
            "arguments written as a string holding a line break were refused");
      --  One call larger than a reply's calls may be is too large, not
      --  malformed: told to write it again in the format, a model wrote it
      --  again as large.
      Same (Read_Kept ("<tool_call>{""name"": ""edit"", ""arguments"": {""old_string"": """
                       & [1 .. Tools.Max_Call_Bytes => 'x'] & """}}</tool_call>", Tools.Tool_Call_JSON),
            " | TOOLS_TOO_LARGE", "a call too large to read was said to be malformed");
      --  Arguments that spell the form's own marker -- a file about such
      --  calls, a doctest -- are the arguments: taken for the next call's
      --  marker, the call was cut and lost.
      Same (Read ("<|channel|>commentary " & Tools.Harmony_Recipient & "edit" & Tools.Harmony_Message
                  & "{""old_string"": ""see " & Tools.Harmony_Recipient & "read_file""}<|call|>", Tools.Harmony_Call),
            "edit({""old_string"": ""see " & Tools.Harmony_Recipient & "read_file""})",
            "a harmony call whose text spells its marker was lost");
      Same (Read (Tools.Mistral_Calls & "edit" & Tools.Mistral_Args & "{""old_string"": ""a " & Tools.Mistral_Calls
                  & " b""}", Tools.Mistral_Call),
            "edit({""old_string"": ""a " & Tools.Mistral_Calls & " b""})",
            "a Mistral call whose text spells its marker was lost");
      Same (Read (Tools.DeepSeek_Calls_Begin & Tools.DeepSeek_Call_Begin & "edit" & Tools.DeepSeek_Sep
                  & "{""old_string"": ""x" & Tools.DeepSeek_Call_End & "y""}" & Tools.DeepSeek_Call_End
                  & Tools.DeepSeek_Calls_End, Tools.DeepSeek_Plain),
            "edit({""old_string"": ""x" & Tools.DeepSeek_Call_End & "y""})",
            "a DeepSeek call whose text spells its marker was lost");
      Same (Read (">>>edit" & LF & "{""old_string"": "">>> f(1)""}", Tools.Recipient_JSON),
            "edit({""old_string"": "">>> f(1)""})",
            "a recipient call whose text spells its marker was lost");
      --  A brace or a quote in prose is the prose's: taken for an object,
      --  it hid the next block's marker, and the call was lost in the words.
      Same (Read ("all" & LF & "A dict literal starts with ""{"" in Python." & LF & ">>>edit" & LF
                  & "{""count"": 1}", Tools.Recipient_JSON),
            "edit({""count"": 1})",
            "a recipient call after prose holding a brace was lost");
      --  So too in the newer forms, where the arguments are an object of
      --  their own: told malformed, the model wrote the call again as large.
      declare
         Big : constant String := "{""old_string"": """ & [1 .. Tools.Max_Call_Bytes => 'x'] & """}";
      begin
         Same (Read_Kept (Tools.Mistral_Calls & "edit" & Tools.Mistral_Args & Big, Tools.Mistral_Call),
               " | TOOLS_TOO_LARGE", "a Mistral call too large to read was said to be malformed");
         Same (Read_Kept (">>>edit" & LF & Big, Tools.Recipient_JSON),
               " | TOOLS_TOO_LARGE", "a recipient call too large to read was said to be malformed");
         Same (Read_Kept ("<|channel|>commentary " & Tools.Harmony_Recipient & "edit" & Tools.Harmony_Message
                          & Big & "<|call|>", Tools.Harmony_Call),
               " | TOOLS_TOO_LARGE", "a harmony call too large to read was said to be malformed");
         --  The open form, the object naming a tool on offer: dropped as no
         --  call, the reply was taken for the answer.
         Same (Read_Kept ("{""name"": ""edit"", ""arguments"": " & Big & "}", Tools.Open_JSON),
               " | TOOLS_TOO_LARGE", "an open call too large to read was taken for the answer");
         Same (Read_Kept ("```tool_code" & LF & "edit(old_string=""" & [1 .. Tools.Max_Call_Bytes => 'x'] & """)"
                          & LF & "```", Tools.Python_Code),
               " | TOOLS_TOO_LARGE", "a Gemma call too large to read was said to be malformed");
      end;
      --  A Gemma call whose arguments grow past the room as JSON is too
      --  large, though its source fits: quotes are escaped, and it was told
      --  malformed, and written again the same.
      Same (Read_Kept ("```tool_code" & LF & "edit(old_string='" & [1 .. 20_000 => '"'] & "')" & LF & "```",
                       Tools.Python_Code),
            " | TOOLS_TOO_LARGE", "a Gemma call grown too large as JSON was said to be malformed");
      --  An example of many braces before a bare call: each of its own
      --  counted against the bound, the call after it was never reached.
      declare
         Example : Ada.Strings.Unbounded.Unbounded_String := Ada.Strings.Unbounded.To_Unbounded_String ("{""x"": [");
      begin
         for Count in 1 .. 80 loop
            Ada.Strings.Unbounded.Append (Example, (if Count = 1 then "" else ", ") & "{}");
         end loop;
         Ada.Strings.Unbounded.Append (Example, "]}");
         Same (Read (Ada.Strings.Unbounded.To_String (Example) & LF
                     & "{""name"": ""edit"", ""arguments"": {""count"": 1}}", Tools.Open_JSON),
               "edit({""count"": 1})", "a call after an example of many braces was not reached");
      end;
      --  A harmony call to a function not on offer is a call, to be told
      --  no tool goes by that name: passed over, the reply was its answer.
      Same (Read ("<|channel|>commentary " & Tools.Harmony_Recipient & "reed_file" & Tools.Harmony_Message
                  & "{}<|call|>", Tools.Harmony_Call),
            "reed_file({})",
            "a harmony call to a function not on offer was passed over");
      --  Where a call read standing loose began, and none for one in its
      --  envelope.
      declare
         Asked  : Tools.Calls;
         Loose  : constant String := "Sure: {""name"": ""edit"", ""arguments"": {""count"": 1}}";
      begin
         Tools.Read_Calls (Asked, Loose, Status, Syntax => Tools.Open_JSON, Offered => Defs'Unchecked_Access);
         Assert (Tools.Loose_Start (Asked) = Loose'First + 6, "a loose call's start was not where it began");
         Tools.Read_Calls (Asked, "<tool_call>" & Loose (Loose'First + 6 .. Loose'Last) & "</tool_call>", Status,
                           Syntax => Tools.Open_JSON, Offered => Defs'Unchecked_Access);
         Assert (Tools.Loose_Start (Asked) = 0, "a call in its envelope was said to stand loose");
         Tools.Close (Asked);
      end;
      --  Llama 3's own spelling.
      Same (Read ("{""name"": ""edit"", ""parameters"": {""count"": 1}}",
                  Tools.Open_JSON),
            "edit({""count"": 1})",
            "a call under ""parameters"" was not read");

      --  An object naming a tool not offered is the answer's text.
      Same (Read ("{""answer"": {""name"": ""other"", ""arguments"": {}}}",
                  Tools.Open_JSON),
            "", "an object naming no tool on offer was read as a call");

      --  Mistral's, both forms.
      Same (Read ("Sure.[TOOL_CALLS]edit[ARGS]{""count"": 1}"
                  & "[TOOL_CALLS]edit[ARGS]{""count"": 2}", Tools.Mistral_Call),
            "edit({""count"": 1})edit({""count"": 2})",
            "Mistral's [TOOL_CALLS]name[ARGS] calls were not read");
      Same (Read ("[TOOL_CALLS][{""name"": ""edit"", ""arguments"": "
                  & "{""count"": 3}}]", Tools.Mistral_Call),
            "edit({""count"": 3})",
            "Mistral's older list of calls was not read");
      Same (Read ("[TOOL_CALLS]edit{""count"": 1}", Tools.Mistral_Call),
            "error TOOLS_CALL_MALFORMED",
            "a Mistral call with no [ARGS] was not refused");

      --  DeepSeek's, both forms, in either syntax.
      Same (Read ("Let me." & Ds_Fenced, Tools.DeepSeek_Fenced),
            "edit({""count"": 2})", "DeepSeek R1's fenced call was not read");
      Same (Read (Ds_Plain, Tools.DeepSeek_Plain),
            "edit({""count"": 3})", "DeepSeek V3.1's call was not read");
      Same (Read (Ds_Plain, Tools.DeepSeek_Fenced),
            "edit({""count"": 3})",
            "DeepSeek's two forms were not read by one reader");

      --  And the templates that write them recognised.
      Same (Model_Runner.Templates.Recognise
              ("{{ '[TOOL_CALLS]' + name + '[ARGS]' + args }}"),
            Model_Runner.Templates.Mistral_Shape,
            "a Mistral template was not recognised");
      Same (Model_Runner.Templates.Recognise
              ("{{ '" & Tools.DeepSeek_Call_Begin & "' + tool['type'] + '"
               & Tools.DeepSeek_Sep & "' }}"),
            Model_Runner.Templates.DeepSeek_Shape,
            "a DeepSeek R1 template was not recognised");
      Same (Model_Runner.Templates.Recognise
              ("{{ '" & Tools.DeepSeek_Call_Begin & "' + name + '"
               & Tools.DeepSeek_Sep & "' }}"),
            Model_Runner.Templates.DeepSeek_Plain_Shape,
            "a DeepSeek V3.1 template was not recognised");
      Assert (Tools."=" (Model_Runner.Templates.Syntax_Of
                           (Model_Runner.Templates.Mistral_Shape),
                         Tools.Mistral_Call)
              and then Tools."=" (Model_Runner.Templates.Syntax_Of
                                    (Model_Runner.Templates.DeepSeek_Shape),
                                  Tools.DeepSeek_Fenced)
              and then Tools."=" (Model_Runner.Templates.Syntax_Of
                                    (Model_Runner.Templates.DeepSeek_Plain_Shape),
                                  Tools.DeepSeek_Plain),
              "a recognised shape was not read in its own syntax");
      Assert (Model_Runner.Templates.Built_In
                (Model_Runner.Templates.Mistral_Shape) = "",
              "a shape no carried format writes had a template to stand in");

      --  A run reads in the format's syntax, the envelope opened up.
      Assert (Tools."=" (Model_Runner.Templates.Reading_Syntax
                           (Model_Runner.Templates.Format_Name
                              (Model_Runner.Templates.Format_Qwen3_Coder)),
                         Tools.Qwen_XML)
              and then Tools."=" (Model_Runner.Templates.Reading_Syntax (""),
                                  Tools.Open_JSON),
              "a run read calls in a syntax other than its format's");

      --  The grammar holds the new forms as it holds the others.
      Assert (Full_Set_Takes_In
                (Tools.Mistral_Call,
                 "Sure.[TOOL_CALLS]calculator[ARGS]{""a"":47,""op"":""+"","
                 & """b"":89}"),
              "a Mistral call was refused by its grammar");
      Assert (not Full_Set_Takes_In
                (Tools.Mistral_Call,
                 "[TOOL_CALLS]calculator[ARGS]{""a"":47}"),
              "a Mistral call missing arguments was taken");
      Assert (Full_Set_Takes_In
                (Tools.DeepSeek_Fenced,
                 Tools.DeepSeek_Calls_Begin & Tools.DeepSeek_Call_Begin
                 & "function" & Tools.DeepSeek_Sep & "calculator" & LF
                 & "```json" & LF & "{""a"":47,""op"":""+"",""b"":89}" & LF
                 & "```" & Tools.DeepSeek_Call_End & Tools.DeepSeek_Calls_End),
              "a DeepSeek R1 call was refused by its grammar");
      Assert (Full_Set_Takes_In
                (Tools.DeepSeek_Plain,
                 Tools.DeepSeek_Calls_Begin & Tools.DeepSeek_Call_Begin
                 & "calculator" & Tools.DeepSeek_Sep
                 & "{""a"":47,""op"":""+"",""b"":89}" & Tools.DeepSeek_Call_End
                 & Tools.DeepSeek_Calls_End),
              "a DeepSeek V3.1 call was refused by its grammar");

      --  Any tag in prose, reasoning or a value but the call's own.
      Assert (Full_Set_Takes_In
                (Tools.Tool_Call_JSON,
                 "<table><tr><td>a</td></tr></table> List<typename> <"),
              "prose holding <table>, </td> or List<typename> was refused");
      Assert (Full_Set_Takes_In
                (Tools.Qwen_XML,
                 "<think>the old one closed with </div> here</think>" & LF
                 & "<tool_call>" & LF & "<function=write_file>" & LF
                 & "<parameter=path>" & LF & "a.html" & LF & "</parameter>"
                 & LF & "<parameter=content>" & LF & "<div>x</div>" & LF
                 & "</parameter>" & LF & "</function>" & LF & "</tool_call>"),
              "a </div> in reasoning or in a value was refused");
      Assert (Full_Set_Takes_In
                (Tools.Tool_Call_JSON,
                 "std::cout << x << 1; cat <<EOF" & LF & "<<</div>"),
              "prose holding << was refused");
      Assert (Full_Set_Takes_In
                (Tools.Mistral_Call,
                 "[[1, 2], [3, 4]] [[x]][TOOL_CALLS]calculator[ARGS]"
                 & "{""a"":47,""op"":""+"",""b"":89}"),
              "prose holding [[ was refused ahead of a Mistral call");
      Assert (not Full_Set_Takes_In
                (Tools.Tool_Call_JSON, "<tool_call>not a call"),
              "the call's own opener was taken as prose");
      Assert (not Full_Set_Takes_In
                (Tools.Tool_Call_JSON, "a <<tool_call>not a call"),
              "the call's opener after a '<' was taken as prose");
      --  Where an answer schema leaves no prose, reasoning holding a tag.
      Assert (Grammar_Takes_Answer
                ("<think>a </div> b</think>{""answer"":4183}",
                 "{""type"":""object"",""properties"":{""answer"":"
                 & "{""type"":""integer""}},""required"":[""answer""]}"),
              "reasoning holding </div> was refused ahead of a shaped answer");
      --  The rule itself, over two literals: any text that holds neither.
      declare
         Rules : G.Compiled;
         State : G.Matcher;

         function Takes (Text : String) return Boolean is
         begin
            G.Start (Rules, State, Status);
            G.Advance (Rules, State, Text, Status);
            return E.Is_Ok (Status) and then G.Is_Complete (Rules, State);
         end Takes;
      begin
         G.Compile
           (Rules, Model_Runner.Grammar.Excluding ("root", "<ab>" & LF & "<cd>"),
            Status);
         Assert (E.Is_Ok (Status), "the excluding rule would not compile");
         Assert (Takes ("x <a <c <abc <ce > <") and then not Takes ("x <ab> y")
                 and then not Takes ("<<cd>") and then Takes (""),
                 "the excluding rule took a literal or refused other text");
         G.Close (Rules);
      end;

      --  And with nothing offered, any reply at all.
      declare
         None_Offered : Tools.Definitions;
         Rules  : G.Compiled;
         State  : G.Matcher;
      begin
         Tools.Read (None_Offered, "[]", Status);
         Constraint.Compile_Call_Grammar (None_Offered, Rules, Status);
         G.Start (Rules, State, Status);
         G.Advance (Rules, State, "<div>x</div> </tool_call>", Status);
         Assert (E.Is_Ok (Status) and then G.Is_Complete (Rules, State),
                 "a reply with nothing offered was held from a closing tag");
         G.Close (Rules);
         Tools.Close (None_Offered);
      end;

      --  A MiniCPM or Mistral reply's words end at its first call.
      Same (Span ("Let me add." & LF & "<function name=""calculator"">"
                  & "<param name=""a"">1</param></function>",
                  Tools.Function_XML),
            "Let me add.", "a MiniCPM reply's words held its calls");
      Same (Span ("Sure.[TOOL_CALLS]edit[ARGS]{}", Tools.Mistral_Call),
            "Sure.", "a Mistral reply's words held its calls");
      Same (Span ("#include <functional>" & LF & "<function=edit>" & LF
                  & "</function>", Tools.Qwen_XML),
            "#include <functional>",
            "a Qwen reply's words were cut at text that is no call");

      --  A call is read past the reasoning, not in it.
      declare
         Talk    : Model_Runner.Conversation.History;
         Reading : E.Error_Info;
      begin
         Model_Runner.Conversation.Open (Talk, Status => Status);
         Model_Runner.Conversation.Append
           (Talk, Model_Runner.Conversation.User_Role, "go", Status);
         Model_Runner.Conversation.Append_Reply
           (Talk, "<think>I will write a <tool_call> block.</think>" & LF
                  & "<tool_call>{""name"": ""edit"", ""arguments"": "
                  & "{""count"": 1}}</tool_call>",
            Status, Reading, Syntax => Tools.Tool_Call_JSON,
            Offered => Defs'Unchecked_Access);
         Assert (E.Is_Ok (Reading)
                 and then Model_Runner.Conversation.Call_Count
                            (Talk, Model_Runner.Conversation.Length (Talk)) = 1,
                 "a <tool_call> named in the reasoning lost the real call: "
                 & E.Error_Code'Image (Reading.Code));
         Model_Runner.Conversation.Append_Reply
           (Talk, "<think>{""name"": ""edit"", ""arguments"": {}}</think>"
                  & " It is three.",
            Status, Reading, Syntax => Tools.Open_JSON,
            Offered => Defs'Unchecked_Access);
         Assert (Model_Runner.Conversation.Call_Count
                   (Talk, Model_Runner.Conversation.Length (Talk)) = 0,
                 "a call drafted in the reasoning was taken");
         Model_Runner.Conversation.Close (Talk);
      end;

      --  The answer follows the first close; reasoning cut short is none.
      Same (Model_Runner.Agent.Answer_Of ("a</think>b</think>c"), "b</think>c",
            "the answer followed the last close of the reasoning");
      Same (Model_Runner.Agent.Answer_Of ("<think>still thinking"), "",
            "reasoning cut short was taken for the answer");

      --  A recipient is a name, and one on offer.
      Same (Read (">>> import os" & LF & "print (1)", Tools.Recipient_JSON),
            "", "prose after >>> was read as a call");
      Same (Read (">>> import os" & LF & "print (1)", Tools.Recipient_JSON,
                  Offered => False),
            "", "prose after >>> was read as a call where nothing was offered");

      --  Python's other escapes in a Gemma call, as the characters.
      Same (Read ("```tool_code" & LF & "edit(old_string=""a\bb"")" & LF
                  & "```", Tools.Python_Code),
            "edit({""old_string"": ""a\bb""})",
            "a \b in a Python call reached the tool as a backslash and a b");
      Same (Span ("all" & ASCII.CR & LF & "Hello", Tools.Recipient_JSON),
            "Hello", "a recipient of all written with CRLF was not all");
      Tools.Close (Defs);
   end Calls_Are_Read_As_Families_Write_Them;

   --  Reasoning is what opens a reply, as llama.cpp reads it: an answer
   --  that mentions <think> further on, with no close, is an answer -- it
   --  was emptied, and the calls it made dropped -- while a reply that
   --  opens on <think>, after any spaces, and never closes it is none,
   --  but for the calls that end it: qwen3-8b wrote its call in a thought
   --  it never closed, and the work was blocked for want of an answer.
   procedure A_Reply_Mentioning_Think_Keeps_Its_Answer
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      LF      : constant String := [1 => ASCII.LF];
      Mention : constant String :=
        "Models write <think> before their reasoning.";
      Status  : E.Error_Info;
      Defs    : aliased Tools.Definitions;
   begin
      Assert (Model_Runner.Agent.Answer_Of (Mention) = Mention,
              "an answer that mentions <think> was taken for reasoning");
      Assert (Model_Runner.Agent.Answer_Of (LF & "  <think>still thinking")
              = "",
              "reasoning opened after spaces and cut short was an answer");

      Tools.Read
        (Defs,
         "[{""type"":""function"",""function"":{""name"":""edit"","
         & """parameters"":{""type"":""object"",""properties"":"
         & "{""count"":{""type"":""integer""}}}}}]",
         Status);
      Assert (E.Is_Ok (Status), "the tool would not read");
      declare
         Talk    : Model_Runner.Conversation.History;
         Reading : E.Error_Info;
      begin
         Model_Runner.Conversation.Open (Talk, Status => Status);
         Model_Runner.Conversation.Append
           (Talk, Model_Runner.Conversation.User_Role, "go", Status);
         Model_Runner.Conversation.Append_Reply
           (Talk, Mention & LF
                  & "<tool_call>{""name"": ""edit"", ""arguments"": "
                  & "{""count"": 1}}</tool_call>",
            Status, Reading, Syntax => Tools.Tool_Call_JSON,
            Offered => Defs'Unchecked_Access);
         Assert (E.Is_Ok (Reading)
                 and then Model_Runner.Conversation.Call_Count
                            (Talk, Model_Runner.Conversation.Length (Talk)) = 1,
                 "a call after an answer mentioning <think> was dropped");
         Model_Runner.Conversation.Append_Reply
           (Talk, "  <think>I will call edit"
                  & "<tool_call>{""name"": ""edit"", ""arguments"": "
                  & "{""count"": 1}}</tool_call>",
            Status, Reading, Syntax => Tools.Tool_Call_JSON,
            Offered => Defs'Unchecked_Access);
         Assert (E.Is_Ok (Reading)
                 and then Model_Runner.Conversation.Call_Count
                            (Talk, Model_Runner.Conversation.Length (Talk)) = 1,
                 "a call ending reasoning that never closed was dropped");
         Assert (Ada.Strings.Fixed.Index
                   (Model_Runner.Conversation.Content_At
                      (Talk, Model_Runner.Conversation.Length (Talk)), "</think>") > 0,
                 "the reasoning a call ended was kept unclosed");
         --  As /work reads a JSON template's calls, the envelope or the
         --  bare object: qwen3-8b's thought ended in a call, dropped there.
         Model_Runner.Conversation.Append_Reply
           (Talk, "<think>" & LF & "<tool_call>" & LF
                  & "{""name"": ""edit"", ""arguments"": {""count"": 2}}" & LF
                  & "</tool_call>" & LF,
            Status, Reading, Syntax => Tools.Open_JSON,
            Offered => Defs'Unchecked_Access);
         Assert (E.Is_Ok (Reading)
                 and then Model_Runner.Conversation.Call_Count
                            (Talk, Model_Runner.Conversation.Length (Talk)) = 1,
                 "a call ending an unclosed thought was dropped where the bare object is read too");
         Model_Runner.Conversation.Append_Reply
           (Talk, "<think>I could send {""name"": ""edit"", ""arguments"": {}}",
            Status, Reading, Syntax => Tools.Open_JSON,
            Offered => Defs'Unchecked_Access);
         Assert (Model_Runner.Conversation.Call_Count
                   (Talk, Model_Runner.Conversation.Length (Talk)) = 0,
                 "a bare object in an unclosed thought was taken for a call");
         --  A thought that opens with a call, before any reasoning, made
         --  it: qwen3-8b began a second thought after its edit and called
         --  run_checks, and the edit was dropped.
         Model_Runner.Conversation.Append_Reply
           (Talk, "<think>" & LF & "<tool_call>" & LF
                  & "{""name"": ""edit"", ""arguments"": {""count"": 3}}" & LF
                  & "</tool_call>" & LF & "<think>Now check it.</think>" & LF
                  & "<tool_call>{""name"": ""edit"", ""arguments"": {""count"": 4}}</tool_call>",
            Status, Reading, Syntax => Tools.Open_JSON,
            Offered => Defs'Unchecked_Access);
         Assert (E.Is_Ok (Reading)
                 and then Model_Runner.Conversation.Call_Count
                            (Talk, Model_Runner.Conversation.Length (Talk)) = 2
                 and then Ada.Strings.Fixed.Index
                            (Model_Runner.Conversation.Call_Arguments
                               (Talk, Model_Runner.Conversation.Length (Talk), 1), "3") > 0,
                 "a call a thought opened with was dropped, or not taken first");
         Assert (Ada.Strings.Fixed.Index
                   (Model_Runner.Conversation.Content_At (Talk, Model_Runner.Conversation.Length (Talk)),
                    """count"": 3") = 0,
                 "a call a thought opened with was kept in its reasoning too, to be written twice");
         --  A bare call written out over lines is the call, not the prose:
         --  read by its first line alone, it was kept as the turn's text
         --  and attached as its call.
         Model_Runner.Conversation.Append_Reply
           (Talk, "I will edit it." & LF & "{" & LF & "  ""name"": ""edit""," & LF
                  & "  ""arguments"": {""count"": 5}" & LF & "}",
            Status, Reading, Syntax => Tools.Open_JSON,
            Offered => Defs'Unchecked_Access);
         Assert (E.Is_Ok (Reading)
                 and then Model_Runner.Conversation.Call_Count
                            (Talk, Model_Runner.Conversation.Length (Talk)) = 1
                 and then Ada.Strings.Fixed.Index
                            (Model_Runner.Conversation.Content_At (Talk, Model_Runner.Conversation.Length (Talk)),
                             """count""") = 0,
                 "a call written out over lines was kept as the prose too");
         --  A call read standing loose anywhere is the call, not the
         --  prose: mid-line, in the tagged <name> form, or Gemma's open
         --  JSON with no fence -- each was kept as the turn's text too.
         declare
            procedure Once (Reply : String; Syntax : Tools.Call_Syntax; Why : String) is
            begin
               Model_Runner.Conversation.Append_Reply
                 (Talk, Reply, Status, Reading, Syntax => Syntax, Offered => Defs'Unchecked_Access);
               Assert (E.Is_Ok (Reading)
                       and then Model_Runner.Conversation.Call_Count
                                  (Talk, Model_Runner.Conversation.Length (Talk)) = 1
                       and then Model_Runner.Conversation.Content_At
                                  (Talk, Model_Runner.Conversation.Length (Talk)) = "Sure:",
                       Why & ": [" & Model_Runner.Conversation.Content_At
                                       (Talk, Model_Runner.Conversation.Length (Talk)) & "]");
            end Once;
         begin
            Once ("Sure: {""name"": ""edit"", ""arguments"": {""count"": 6}}", Tools.Open_JSON,
                  "a call in the middle of a line was kept as the prose too");
            Once ("Sure:" & LF & "<name>edit</name><arguments>{""count"": 7}</arguments>", Tools.Open_JSON,
                  "a call in the <name> form was kept as the prose too");
            Once ("Sure: {""name"": ""edit"", ""arguments"": {""count"": 8}}", Tools.Python_Code,
                  "Gemma's open call with no fence was kept as the prose too");
         end;
         --  A call quoted whole in a thought the template opened, the real
         --  one after its close: the close is the thought's, and the call after it read.
         --  Read from the quoted call, the close was taken for inside one.
         Model_Runner.Conversation.Append_Reply
           (Talk, "I could send <tool_call>{""name"": ""edit"", ""arguments"": {""count"": 6}}"
                  & "</tool_call> but not yet.</think>" & LF
                  & "<tool_call>{""name"": ""edit"", ""arguments"": {""count"": 7}}</tool_call>",
            Status, Reading, Syntax => Tools.Tool_Call_JSON,
            Offered => Defs'Unchecked_Access);
         Assert (E.Is_Ok (Reading)
                 and then Model_Runner.Conversation.Call_Count
                            (Talk, Model_Runner.Conversation.Length (Talk)) = 1
                 and then Ada.Strings.Fixed.Index
                            (Model_Runner.Conversation.Call_Arguments
                               (Talk, Model_Runner.Conversation.Length (Talk), 1), "7") > 0,
                 "a call quoted in a closed thought hid the thought's close");
         --  A reply that never thought, whose call's arguments spell
         --  </think> or </tool_call>: the call is read whole -- cut at the
         --  spelled tag, it was dropped.
         Model_Runner.Conversation.Append_Reply
           (Talk, "<tool_call>{""name"": ""edit"", ""arguments"": {""count"": 8, ""note"": ""a </think> b""}}"
                  & "</tool_call>",
            Status, Reading, Syntax => Tools.Open_JSON,
            Offered => Defs'Unchecked_Access);
         Assert (E.Is_Ok (Reading)
                 and then Model_Runner.Conversation.Call_Count (Talk, Model_Runner.Conversation.Length (Talk)) = 1,
                 "a call whose arguments spell </think> was cut there");
         Model_Runner.Conversation.Append_Reply
           (Talk, "<tool_call>{""name"": ""edit"", ""arguments"": {""count"": 9, ""note"": ""x </tool_call> y""}}"
                  & "</tool_call>",
            Status, Reading, Syntax => Tools.Open_JSON,
            Offered => Defs'Unchecked_Access);
         Assert (E.Is_Ok (Reading)
                 and then Model_Runner.Conversation.Call_Count (Talk, Model_Runner.Conversation.Length (Talk)) = 1,
                 "a call whose arguments spell </tool_call> was cut there");
         --  A bare call on its own line after prose: the prose is the turn's
         --  text, the call its call, and not the call's text twice.
         Model_Runner.Conversation.Append_Reply
           (Talk, "I will edit it." & LF & "{""name"": ""edit"", ""arguments"": {""count"": 10}}",
            Status, Reading, Syntax => Tools.Open_JSON,
            Offered => Defs'Unchecked_Access);
         Assert (Model_Runner.Conversation.Call_Count (Talk, Model_Runner.Conversation.Length (Talk)) = 1
                 and then Ada.Strings.Fixed.Index
                            (Model_Runner.Conversation.Content_At (Talk, Model_Runner.Conversation.Length (Talk)),
                             """count""") = 0,
                 "a bare call was kept as its turn's text beside the call");
         --  A good call beside a block that will not read: the good one is
         --  the turn's call, and the reading says one was lost -- all of
         --  them went for one.
         Model_Runner.Conversation.Append_Reply
           (Talk, "<tool_call>{""name"": ""edit"", ""arguments"": {""count"": 11}}</tool_call>" & LF
                  & "<tool_call>{""name"": ""edit"", ""arguments"": {""count"": }</tool_call>",
            Status, Reading, Syntax => Tools.Open_JSON,
            Offered => Defs'Unchecked_Access);
         Assert (E.Is_Error (Reading) and then E."=" (Reading.Code, E.Tools_Call_Malformed)
                 and then Model_Runner.Conversation.Call_Count (Talk, Model_Runner.Conversation.Length (Talk)) = 1,
                 "a block that would not read took the reply's good call with it");
         --  A thought the prompt opened -- no <think> of its own -- that
         --  talks of <tool_call> before it closes: its close still ends it,
         --  and the call after it is read.
         Model_Runner.Conversation.Append_Reply
           (Talk, "I will emit a <tool_call> for it." & LF & "</think>" & LF
                  & "<tool_call>{""name"": ""edit"", ""arguments"": {""count"": 12}}</tool_call>",
            Status, Reading, Syntax => Tools.Open_JSON,
            Offered => Defs'Unchecked_Access);
         Assert (E.Is_Ok (Reading)
                 and then Model_Runner.Conversation.Call_Count (Talk, Model_Runner.Conversation.Length (Talk)) = 1,
                 "a thought the prompt opened lost its close to a <tool_call> it talked of");
         --  An object shown in the prose, naming no call, is the prose's.
         Model_Runner.Conversation.Append_Reply
           (Talk, "The settings are:" & LF & "{""depth"": 3}" & LF & "Now the call."
                  & LF & "{""name"": ""edit"", ""arguments"": {""count"": 13}}",
            Status, Reading, Syntax => Tools.Open_JSON,
            Offered => Defs'Unchecked_Access);
         Assert (Ada.Strings.Fixed.Index
                   (Model_Runner.Conversation.Content_At (Talk, Model_Runner.Conversation.Length (Talk)),
                    "Now the call.") > 0,
                 "prose after an object it showed was cut from the turn");
         --  Drafted first and then made, as written: made once.
         Model_Runner.Conversation.Append_Reply
           (Talk, "<think>" & LF & "<tool_call>{""name"": ""edit"", ""arguments"": {""count"": 5}}</tool_call>"
                  & LF & "<think>Yes.</think>" & LF
                  & "<tool_call>{""name"": ""edit"", ""arguments"": {""count"": 5}}</tool_call>",
            Status, Reading, Syntax => Tools.Open_JSON,
            Offered => Defs'Unchecked_Access);
         Assert (Model_Runner.Conversation.Call_Count (Talk, Model_Runner.Conversation.Length (Talk)) = 1,
                 "a call a thought opened with and the answer made again was made twice");
         --  A thought that talks of the tag, drafts a call, and ends in the
         --  real one: the real one is what is made.
         Model_Runner.Conversation.Append_Reply
           (Talk, "<think>I will use <tool_call> tags. Maybe "
                  & "<tool_call>{""name"": ""edit"", ""arguments"": {""count"": 6}} -- no." & LF
                  & "<tool_call>{""name"": ""edit"", ""arguments"": {""count"": 7}}</tool_call>",
            Status, Reading, Syntax => Tools.Open_JSON,
            Offered => Defs'Unchecked_Access);
         Assert (E.Is_Ok (Reading)
                 and then Model_Runner.Conversation.Call_Count
                            (Talk, Model_Runner.Conversation.Length (Talk)) = 1
                 and then Ada.Strings.Fixed.Index
                            (Model_Runner.Conversation.Call_Arguments
                               (Talk, Model_Runner.Conversation.Length (Talk), 1), "7") > 0,
                 "the real call ending a thought was lost to a draft or a mention before it");
         Model_Runner.Conversation.Append_Reply
           (Talk, "  <think>I could call "
                  & "<tool_call>{""name"": ""edit"", ""arguments"": "
                  & "{""count"": 1}}</tool_call> but first I will look",
            Status, Reading, Syntax => Tools.Tool_Call_JSON,
            Offered => Defs'Unchecked_Access);
         Assert (Model_Runner.Conversation.Call_Count
                   (Talk, Model_Runner.Conversation.Length (Talk)) = 0,
                 "a call drafted inside reasoning that never closed was taken");
         Model_Runner.Conversation.Close (Talk);
      end;
      Tools.Close (Defs);
   end A_Reply_Mentioning_Think_Keeps_Its_Answer;

   --  A Qwen3-Coder value its schema types as other than a string is read
   --  as JSON reads one, the spaces around it none of it: a number written
   --  on a line of its own between more than the one line break either
   --  side stayed the string " 42 ", where the tool asked a number. A
   --  string keeps every space but those two line breaks.
   procedure A_Typed_Qwen_Value_Is_Read_Without_Its_Spaces
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      LF     : constant String := [1 => ASCII.LF];
      Status : E.Error_Info;
      Defs   : aliased Tools.Definitions;
      Asked  : Tools.Calls;
   begin
      Tools.Read
        (Defs,
         "[{""type"":""function"",""function"":{""name"":""edit"","
         & """parameters"":{""type"":""object"",""properties"":"
         & "{""count"":{""type"":""integer""},"
         & """flag"":{""type"":""boolean""},"
         & """list"":{""type"":""array""},"
         & """text"":{""type"":""string""}}}}}]",
         Status);
      Assert (E.Is_Ok (Status), "the tool would not read");
      Tools.Read_Calls
        (Asked,
         "<tool_call>" & LF & "<function=edit>" & LF
         & "<parameter=count>" & LF & "  42 " & LF & "</parameter>" & LF
         & "<parameter=flag>" & LF & " true" & LF & LF & "</parameter>" & LF
         & "<parameter=list>" & LF & "  [1, 2]" & LF & "</parameter>" & LF
         & "<parameter=text>" & LF & "  7 " & LF & "</parameter>" & LF
         & "</function>" & LF & "</tool_call>",
         Status, Syntax => Tools.Qwen_XML,
         Offered => Defs'Unchecked_Access);
      Assert (E.Is_Ok (Status) and then Tools.Count (Asked) = 1,
              "the call was not read");
      Assert (Tools.Arguments (Asked, 1)
              = "{""count"": 42, ""flag"": true, ""list"": [1, 2], "
                & """text"": ""  7 ""}",
              "the typed values were read with their spaces: "
              & Tools.Arguments (Asked, 1));
      Tools.Close (Asked);
      Tools.Close (Defs);
   end A_Typed_Qwen_Value_Is_Read_Without_Its_Spaces;

   --  The excluding rule takes every text that holds none of its literals
   --  -- and, held not to end on a beginning of one, ends on none -- and
   --  no other, over every text of up to six characters drawn from the
   --  literals' own characters and one more. "<<" and "[[" are among
   --  them: a beginning before a fresh first character was refused, so a
   --  call grammar's prose could hold no C++ shift and no nested list. A
   --  set whose literals hold a first character past their front is
   --  written narrower, and held only to take nothing that holds one.
   procedure Excluding_Takes_What_Holds_No_Literal
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      LF : constant String := [1 => ASCII.LF];

      --  Whether Text holds Literal anywhere.
      function Holds (Text, Literal : String) return Boolean
      is (Ada.Strings.Fixed.Index (Text, Literal) /= 0);

      --  Whether Text ends on a proper, non-empty beginning of Literal.
      function Ends_Begun (Text, Literal : String) return Boolean is
      begin
         for Count in 1 .. Literal'Length - 1 loop
            if Text'Length >= Count
              and then Text (Text'Last - Count + 1 .. Text'Last)
                       = Literal (Literal'First .. Literal'First + Count - 1)
            then
               return True;
            end if;
         end loop;
         return False;
      end Ends_Begun;

      type Text_Access is access constant String;
      type Text_List is array (Positive range <>) of Text_Access;

      procedure Check
        (Literals : Text_List;
         Alphabet : String;
         Exact    : Boolean)
      is
         Joined : Ada.Strings.Unbounded.Unbounded_String;
      begin
         for L of Literals loop
            if Ada.Strings.Unbounded.Length (Joined) > 0 then
               Ada.Strings.Unbounded.Append (Joined, LF);
            end if;
            Ada.Strings.Unbounded.Append (Joined, L.all);
         end loop;

         for Ending in Boolean loop
            declare
               Rules  : G.Compiled;
               State  : G.Matcher;
               Status : E.Error_Info;
               Text   : String (1 .. 6);
               Tried  : Natural := 0;

               function Takes (Item : String) return Boolean is
               begin
                  G.Start (Rules, State, Status);
                  Assert (E.Is_Ok (Status), "the excluding rule would not start");
                  G.Advance (Rules, State, Item, Status);
                  return E.Is_Ok (Status) and then G.Is_Complete (Rules, State);
               end Takes;

               function Wanted (Item : String) return Boolean is
               begin
                  for L of Literals loop
                     if Holds (Item, L.all)
                       or else (not Ending and then Ends_Begun (Item, L.all))
                     then
                        return False;
                     end if;
                  end loop;
                  return True;
               end Wanted;

               procedure Try (Length : Natural) is
                  Item : constant String := Text (1 .. Length);
                  Took : constant Boolean := Takes (Item);
               begin
                  Tried := Tried + 1;
                  if Exact then
                     Assert (Took = Wanted (Item),
                             "the excluding rule over "
                             & Ada.Strings.Unbounded.To_String (Joined)
                             & (if Ending then "" else " (no ending)")
                             & (if Took then " took """ else " refused """)
                             & Item & """");
                  else
                     Assert (not Took or else Wanted (Item),
                             "the narrower excluding rule took """ & Item
                             & """, which holds a literal");
                  end if;
               end Try;

               procedure Walk (Length : Natural) is
               begin
                  Try (Length);
                  if Length < Text'Last then
                     for C of Alphabet loop
                        Text (Length + 1) := C;
                        Walk (Length + 1);
                     end loop;
                  end if;
               end Walk;
            begin
               G.Compile
                 (Rules,
                  G.Excluding
                    ("root", Ada.Strings.Unbounded.To_String (Joined), Ending),
                  Status);
               Assert (E.Is_Ok (Status),
                       "the excluding rule over "
                       & Ada.Strings.Unbounded.To_String (Joined)
                       & " would not compile");
               Walk (0);
               Assert (Tried > 1000, "too few texts were tried");
               G.Close (Rules);
            end;
         end loop;
      end Check;

      Tag   : aliased constant String := "<ab>";
      Other : aliased constant String := "<cd>";
      Close : aliased constant String := "</t>";
      Open  : aliased constant String := "<f=";
      List  : aliased constant String := "[TC]";
      Sign  : aliased constant String := "$";
      Inner : aliased constant String := "a<b";
   begin
      Check ([Tag'Access, Other'Access], "<abcd>", Exact => True);
      Check ([Close'Access, Open'Access], "</tf=", Exact => True);
      Check ([List'Access], "[TC]", Exact => True);
      Check ([Sign'Access, Tag'Access], "$<ab>", Exact => True);
      Check ([Inner'Access, Other'Access], "a<bcd>", Exact => False);
   end Excluding_Takes_What_Holds_No_Literal;

   --  Small helpers that answer as their documentation says: what the
   --  surface check found named by no test once it saw functions.
   procedure Small_Helpers_Answer_As_Said (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package Util renames Model_Runner.Tools.Text_Util;
      package Opt renames Model_Runner.CLI.Options;
      LF   : constant Character := ASCII.LF;
      Defs : Tools.Definitions;
      Status : E.Error_Info;

      function Has (Text, Part : String) return Boolean is (Ada.Strings.Fixed.Index (Text, Part) > 0);
   begin
      Assert (Util.Collapse_Blanks ("  a " & ASCII.HT & " b" & LF & " ") = "a b",
              "blanks were not collapsed: [" & Util.Collapse_Blanks ("  a " & ASCII.HT & " b" & LF & " ") & "]");
      Assert (Has (Util.Strip_Tags ("<p>fish &amp; chips</p><p>peas</p>"), "fish & chips")
              and then Has (Util.Strip_Tags ("<p>fish &amp; chips</p><p>peas</p>"), "chips peas"),
              "tags were not taken out, or entities not resolved: "
              & Util.Strip_Tags ("<p>fish &amp; chips</p><p>peas</p>"));
      declare
         Decoded : constant String := Util.Strip_Tags
           ("&lt;&gt;&quot;&apos;&#39;&nbsp;&#65;&#6x5;&#x42;&#X43;&#x4Z1;"
            & "&unknown;&#999;&tail");
      begin
         Assert (Has (Decoded, "<>") and then Has (Decoded, "AABCA")
                 and then Has (Decoded, "&tail"),
                 "named, numeric or unterminated entities were not normalized: " & Decoded);
      end;
      Assert (Util.To_Valid_Utf8 ("ok" & Character'Val (16#FF#)) = "ok ", "an ill-formed byte was kept");
      Assert (Model_Runner.Text.JSON_Quoted ("a""b\" & LF) = """a\""b\\\n""",
              "a string was not quoted as JSON: " & Model_Runner.Text.JSON_Quoted ("a""b\" & LF));
      Assert (Model_Runner.UTF8.Code_Point_Columns (65) = 1
              and then Model_Runner.UTF8.Code_Point_Columns (16#0301#) = 0
              and then Model_Runner.UTF8.Code_Point_Columns (16#4E00#) = 2,
              "a code point was given the wrong width");
      Assert (Has (Model_Runner.Tools.Schemas.Definition
                     ("count", "count", [Model_Runner.Tools.Schemas.Whole_Number ("n")]), """integer"""),
              "a whole-number parameter was not an integer");
      Tools.Read (Defs, Builtin.Definitions_Text, Status);
      Assert (E.Is_Ok (Status) and then Tools.Tool_Name (Defs, 1) /= ""
              and then Tools.Tool_Name (Defs, Tools.Count (Defs) + 1) = "",
              "a tool's name was not given, or one past the last was");
      Assert (Tools.Spoken_Length ("just words") = 10, "a reply with no call was not spoken whole");
      --  An example object with a name alone is the prose's, and so is
      --  what follows it: cut there, the rest was lost from later prompts.
      declare
         Said  : constant String := "Here is the config:" & LF & "```json" & LF & "{""name"": ""demo""}" & LF
                                    & "```" & LF & "Now I write it.";
         Reply : constant String := Said & LF & "{""name"": ""edit"", ""arguments"": {""count"": 1}}";
         First, Last : Natural;
      begin
         Tools.Spoken_Span (Reply, Tools.Open_JSON, First, Last);
         Assert (Reply (First .. Last) = Said, "the prose was cut at an example object: " & Reply (First .. Last));
      end;
      --  A <tool_call> named in the prose is the prose's: cut there, the
      --  rest of what was said was lost from later prompts.
      Assert (Tools.Spoken_Length ("Use a <tool_call> block." & LF & "<tool_call>{""name"": ""x""}</tool_call>")
              = 24,
              "the spoken part was cut at a <tool_call> named in the prose");
      Assert (Tools.Controls_Escaped ("{""a"": ""x" & LF & "y""}") = "{""a"": ""x\ny""}",
              "a raw line end in a string was not escaped: " & Tools.Controls_Escaped ("{""a"": ""x" & LF & "y""}"));
      Assert (Model_Runner.Video.Half_Even (2.5) = 2 and then Model_Runner.Video.Half_Even (3.5) = 4
              and then Model_Runner.Video.Half_Even (2.4) = 2,
              "a half was not rounded to the even");
      Assert (Model_Runner.Drafts.Alike_Enough (0, 100) and then not Model_Runner.Drafts.Alike_Enough (100, 100),
              "a draft's likeness was misjudged");
      for Kind in Opt.Pooling_Kind loop
         Assert (Has (Opt.Pooling_Names, Opt.Pooling_Word (Kind)), "a pooling was not named");
      end loop;
      Assert (Opt.Cache_Names /= "" and then Opt.Value_Names /= "" and then Has (Opt.Arithmetic_Names, "f32"),
              "the names a caller may give were not said");
      Assert (Model_Runner.Framework.Timestamp_After (60) > Model_Runner.Framework.Timestamp,
              "a moment ahead was not later than now");
   end Small_Helpers_Answer_As_Said;

   --  More helpers, as their documentation says.
   procedure More_Helpers_Answer_As_Said (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package Rg renames Model_Runner.Tools.Registry;
      package Ed renames Model_Runner.Tools.Editing;
      package Tr renames Model_Runner.Tools.Runner;
      use type Rg.Path_Use;
      use type Tr.Tool_Context;
      LF : constant Character := ASCII.LF;
      function Has (Text, Part : String) return Boolean is (Ada.Strings.Fixed.Index (Text, Part) > 0);
   begin
      --  The registry: the tools offered by name, a tool's path, whether it
      --  asks the graph, and which findings do.
      Assert (Has (Rg.Offered_Names ([others => True]), "read_file"), "the tools offered were not named");
      Assert (Rg.Path_Of ("read_file") /= Rg.No_Path and then Rg.Path_Of ("no_such_tool") = Rg.No_Path,
              "a tool's path use was not given");
      Assert (not Rg.Asks_Graph ("read_file") and then Rg.Graph_Finding ("symbol")
              and then not Rg.Graph_Finding ("text"),
              "whether a tool or a finding asks the graph was misjudged");

      --  Editing: a path on disk, a durable change's note, declarations.
      Assert (Ed.On_Disk ("/b", "x/y") = "/b/x/y" and then Ed.On_Disk ("", "x") = "x"
              and then Ed.On_Disk ("/b", "C:\\x") = "C:\\x"
              and then Ed.On_Disk ("/b", "\\\\server\\share\\x") = "\\\\server\\share\\x",
              "a path was not placed on disk as said");
      Assert (Ed.Kept_Note ((others => <>)) = "", "a durable change was given a note");
      Assert (Ed.Declarations_In ("procedure A;" & LF & "function B return X;" & LF & "C := 1;" & LF, 1, 3)
                = "A, B",
              "declarations were not named: " & Ed.Declarations_In ("procedure A;" & LF & "function B return X;"
                                                                     & LF & "C := 1;" & LF, 1, 3));

      --  The runner: a task that entered no context has none, and no stop.
      Assert (Tr.Entered_Context = Tr.No_Context and then not Tr.Stop_Now,
              "a task that entered no context had one, or was told to stop");

      --  Documents' text, a letter's first decomposition.
      Assert (Has (Model_Runner.Tools.RTF.Extract_Text ("{\rtf1\ansi hello world}"), "hello world"),
              "an RTF document's text was not read: " & Model_Runner.Tools.RTF.Extract_Text
                                                          ("{\rtf1\ansi hello world}"));
      Assert (Model_Runner.Tokenizer.Folding.First_Of_Decomposition (16#E9#) = 16#65#
              and then Model_Runner.Tokenizer.Folding.First_Of_Decomposition (65) = 65,
              "a letter's decomposition was not begun as Unicode begins it");

      --  The sampler's chain ranks first by top-k, unless greedy.
      Assert (Model_Runner.Sampling.Ranks_First ((others => <>))
              and then not Model_Runner.Sampling.Ranks_First (Model_Runner.Sampling.Greedy_Configuration),
              "whether top-k comes first was misjudged");
   end More_Helpers_Answer_As_Said;

   procedure Inkling_Blocks_Are_Validated (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package Tool renames Model_Runner.Tools;
      Asked : Tool.Calls;
      Status : E.Error_Info;
      Valid : constant String := Tool.Inkling_Model & "read_file" & Tool.Inkling_Tool_JSON
        & "{""name"":""read_file"",""args"":{""path"":""README.md""}}" & Tool.Inkling_End_Message;
   begin
      Tool.Read_Calls (Asked, Valid, Status, Syntax => Tool.Inkling_Call);
      Assert (E.Is_Ok (Status) and then Tool.Count (Asked) = 1
              and then Tool.Called (Asked, 1) = "read_file"
              and then Tool.Arguments (Asked, 1) = "{""path"": ""README.md""}",
              "Inkling's typed call was not read with its object arguments");
      Tool.Read_Calls
        (Asked, Valid & Tool.Inkling_Model & "other" & Tool.Inkling_Tool_JSON
         & "{""name"":""read_file"",""args"":{}}" & Tool.Inkling_End_Message,
         Status, Syntax => Tool.Inkling_Call);
      Assert (E.Is_Error (Status), "mismatched header and body tool identity was accepted");
      Tool.Read_Calls
        (Asked, Tool.Inkling_Model & "read_file" & Tool.Inkling_Tool_JSON
         & "{""name"":""read_file"",""args"":""{}""}" & Tool.Inkling_End_Message,
         Status, Syntax => Tool.Inkling_Call);
      Assert (E.Is_Error (Status) and then Tool.Count (Asked) = 0, "string arguments bypassed typed object checks");
      Tool.Read_Calls (Asked, Valid (1 .. Valid'Last - Tool.Inkling_End_Message'Length),
                       Status, Syntax => Tool.Inkling_Call);
      Assert (E.Is_Error (Status) and then Tool.Count (Asked) = 0, "truncated Inkling call was accepted");
      Assert (Tool.Inkling_Answer
                (Tool.Inkling_Model & Tool.Inkling_Thinking & "private" & Tool.Inkling_End_Message
                 & Tool.Inkling_Model & Tool.Inkling_Text & "Visible." & Tool.Inkling_End_Message
                 & Valid & Tool.Inkling_End_Sampling) = "Visible.",
              "thinking, call blocks or control tokens escaped into the visible answer");
      Assert (Tool.Inkling_Thought
                (" " & Tool.Inkling_Model & Tool.Inkling_Thinking & "private" & Tool.Inkling_End_Message
                 & Tool.Inkling_Model & Tool.Inkling_Text & "Visible.") = "private",
              "closed leading thought was not isolated from the answer");
      Assert (Tool.Inkling_Thought (Tool.Inkling_Model & Tool.Inkling_Thinking & "unfinished") = "",
              "an unfinished thought was reported as complete");
      Assert (Tool.Inkling_Thought (Tool.Inkling_Model & Tool.Inkling_Text & "answer") = "",
              "visible text was mistaken for a thought");
      Assert (Tool.Inkling_Thought ("") = "", "empty reply produced a thought");
      Tool.Close (Asked);
   end Inkling_Blocks_Are_Validated;

   overriding procedure Register_Tests (T : in out Case_Type) is
      use AUnit.Test_Cases.Registration;
   begin
      Register_Routine (T, Inkling_Blocks_Are_Validated'Access, "Inkling typed calls, identity and visible text");
      Register_Routine
        (T, A_Typed_Qwen_Value_Is_Read_Without_Its_Spaces'Access,
         "a Qwen value typed other than a string is read without the spaces "
         & "around it");
      Register_Routine
        (T, A_Reply_Mentioning_Think_Keeps_Its_Answer'Access,
         "a reply that mentions <think> past its start keeps its answer and "
         & "its calls");
      Register_Routine
        (T, Excluding_Takes_What_Holds_No_Literal'Access,
         "the excluding rule takes every text that holds none of its "
         & "literals and no other, << and [[ among them");
      Register_Routine
        (T, Failures_Are_Recovered_By_Their_Class'Access,
         "a failure in the agent loop is recovered from as its class says");
      Register_Routine
        (T, A_Change_Makes_Earlier_Calls_Run_Again'Access,
         "a call that changes state makes every call before it run again, "
         & "and is itself answered from the first when made again");
      Register_Routine
        (T, Built_In_Calls_Say_How_They_Ended'Access,
         "each built-in tool says what it does to state, and each call how "
         & "it ended and what refused it");
      Register_Routine
        (T, Open_JSON_Calls_Parse'Access,
         "an Open_JSON reply reads a bare or fenced object naming a function "
         & "with arguments as a call, the envelope once, and prose as prose");
      Register_Routine
        (T, Answers_Are_Fixed'Access,
         "every built-in tool answers the same way every time");
      Register_Routine
        (T, Definitions_Read'Access,
         "the built-in definitions read as the tools they describe");
      Register_Routine
        (T, Pure_Additions'Access,
         "the added pure tools answer the same way every time");
      Register_Routine
        (T, Memory_Round_Trips'Access,
         "memory keeps what one call wrote for a later call to read");
      Register_Routine
        (T, Recipient_JSON_Calls_Parse'Access,
         "the recipient form parses Functionary's calls");
      Register_Routine
        (T, Python_Code_Calls_Parse'Access,
         "Gemma's Python calls in a tool_code block read as JSON arguments");
      Register_Routine
        (T, Python_Calls_Are_Shaped'Access,
         "Gemma's Python calls are shaped by the call grammar, code fences "
         & "in prose kept");
      Register_Routine
        (T, Function_XML_Calls_Parse'Access,
         "a MiniCPM function/param reply reads as calls with JSON arguments");
      Register_Routine
        (T, Wired_Helpers_Reach_Their_Tools'Access,
         "a delegator, an inquirer and an embedder wired into the runner "
         & "are what delegate, ask_user and retrieve reach, and unwired "
         & "each declines again");
      Register_Routine
        (T, Calls_Run_Within_The_Run'Access,
         "a call runs within its run: a child is held to how it ended, a tool offered only where it runs,"
         & " a process stopped at the run's cancellation and deadline");
      Register_Routine
        (T, Files_Are_Edited_In_Part'Access,
         "a file is edited in part and only as it was read, read by lines, searched, and refused whole"
         & " past the bound");
      Register_Routine
        (T, One_Runtime_For_Every_Agent'Access,
         "every agent is offered and fenced from one registry, helpers have one contract, and a"
         & " program's failure is said with its exit status and standard error");
      Register_Routine
        (T, Command_Lines_Read_Back'Access,
         "every project command's line is read into a request by one reader, and reads back the same");
      Register_Routine
        (T, Delegate_Declines_Undelegated'Access,
         "delegate with no delegator declines rather than crashing or "
         & "recursing");
      Register_Routine
        (T, Ask_User_Declines_Unwired'Access,
         "ask_user with no inquirer declines rather than blocking on input");
      Register_Routine
        (T, Parallel_Safety_Is_Marked'Access,
         "the runner marks which tools may overlap and which may not");
      Register_Routine
        (T, Damaged_Memory_File_Leaves_No_Notes'Access,
         "a damaged memory file is said, leaves no notes and raises nothing; a note the file"
         & " cannot take is said");
      Register_Routine
        (T, Memory_Persists_To_A_File'Access,
         "a note written with a memory file behind it is read back by a "
         & "later runner");
      Register_Routine
        (T, Large_Result_Keeps_Head_And_Tail'Access,
         "a result too big for the buffer keeps its head and its tail, "
         & "not only its head");
      Register_Routine
        (T, Grammar_Constrains'Access,
         "the call grammar takes a readable call and prose and refuses the "
         & "rest");
      Register_Routine
        (T, Answer_Schema_Shapes_The_Answer'Access,
         "an answer schema makes the reply a call or an answer in that "
         & "shape, not prose");
      Register_Routine
        (T, Tag_Syntaxes_Are_Shaped'Access,
         "the Qwen3-Coder and MiniCPM tag syntaxes are shaped by the call "
         & "grammar: a parameter per tag, the schema in it, a think block "
         & "ahead, and a malformed tag refused");
      Register_Routine
        (T, Calls_Are_Read_As_Families_Write_Them'Access,
         "calls are read as Qwen3-Coder, Llama 3, Mistral, DeepSeek, MiniCPM "
         & "and Functionary write them, past the reasoning and not in it");
      Register_Routine
        (T, Harmony_Calls_Are_Read'Access,
         "calls are read as gpt-oss's harmony form writes them, and its "
         & "answer off the final channel");
      Register_Routine
        (T, Recipient_Is_Shaped'Access,
         "Functionary's recipient form is shaped by the call grammar: a "
         & "recipient on offer, its arguments object per the tool's schema, "
         & "spoken text and calls in one reply, and a short call refused");
      Register_Routine
        (T, Recipient_Spoken_Splits'Access,
         "a Functionary recipient reply's spoken words are kept apart from "
         & "its calls, a pure call carries none, and the JSON prefix holds");
      Register_Routine
        (T, Full_Set_Is_Tight'Access,
         "the whole built-in set builds the tight grammar, not the loose "
         & "fallback");
      Register_Routine
        (T, Loose_Grammar_Fallbacks_Are_Usable'Access,
         "unsupported tool and answer schemas retain usable bounded fallback grammars");
      Register_Routine
        (T, Edit_Selectors_Are_Required'Access, "edit calls require exactly one selector in JSON and tag grammars");
      Register_Routine
        (T, Retrieve_Ranks_The_Folder'Access,
         "retrieve ranks a folder tree's passages against a query, descends "
         & "into subfolders, and finds nothing for words in no file");
      Register_Routine
        (T, Small_Helpers_Answer_As_Said'Access,
         "small helpers answer as their documentation says");
      Register_Routine
        (T, More_Helpers_Answer_As_Said'Access,
         "more helpers answer as their documentation says");
   end Register_Tests;

end Tests.Tools_Cases;
