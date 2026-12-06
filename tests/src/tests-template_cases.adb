with AUnit.Test_Cases;
with Ada.Unchecked_Deallocation;
with AUnit.Assertions;
with Ada.Calendar.Formatting;
with Ada.Directories;
with Ada.Exceptions;
with Ada.Strings.Unbounded;
with Ada.Streams.Stream_IO;
with Ada.Strings.Fixed;
with Ada.Calendar.Time_Zones;

with Interfaces;
with Jsonlib.Documents;
with Jsonlib.Errors;
with Jsonlib.Parsers;
with Jsonlib.Serializers;
with Project_Tools.Files;

with Model_Runner.CLI.Checkpoint;
with Model_Runner.Conversation;
with Model_Runner.Agent.Recall;
with Model_Runner.Errors;
with Model_Runner.Tools.Runner;
with Model_Runner.Limits;
with Model_Runner.Templates;
with Model_Runner.Text;
with Model_Runner.Tools;
with Model_Runner.UTF8;

package body Tests.Template_Cases is

   use AUnit.Assertions;
   use type Model_Runner.Errors.Error_Code;

   package Conv renames Model_Runner.Conversation;
   package E renames Model_Runner.Errors;
   package Tmpl renames Model_Runner.Templates;

   --  Compile Source and report the resulting code.
   function Compile_Status (Source : String) return E.Error_Code is
      Item   : Tmpl.Compiled;
      Status : E.Error_Info;
      Result : E.Error_Code;
   begin
      Tmpl.Compile (Item, Source, Status => Status);
      Result := Status.Code;
      Tmpl.Close (Item);
      return Result;
   end Compile_Status;

   --  Compile Source, render it over Messages messages, and report the
   --  resulting code. A construct the compiler carries rather than answers
   --  shows up here and not in Compile_Status.
   function Render_Status
     (Source : String; Messages : Natural := 2) return E.Error_Code;

   --  A conversation of Count alternating messages.
   procedure Fill (Item : in out Conv.History; Count : Natural) is
      Status : E.Error_Info;
   begin
      Conv.Open (Item, Status => Status);
      for Index in 1 .. Count loop
         Conv.Append
           (Item,
            (if Index mod 2 = 1 then Conv.User_Role else Conv.Assistant_Role),
            "m", Status);
      end loop;
   end Fill;

   function Render_Status
     (Source : String; Messages : Natural := 2) return E.Error_Code
   is
      Item    : Tmpl.Compiled;
      Status  : E.Error_Info;
      Talk    : Conv.History;
      Room    : String (1 .. 8192);
      Last    : Natural;
      Result  : E.Error_Code;
   begin
      Tmpl.Compile (Item, Source, Status => Status);
      if E.Is_Error (Status) then
         Tmpl.Close (Item);
         return Status.Code;
      end if;

      Fill (Talk, Messages);
      Tmpl.Render (Item, Talk, "<s>", "</s>", True, Room, Last, Status);
      Result := Status.Code;
      Conv.Close (Talk);
      Tmpl.Close (Item);
      return Result;
   end Render_Status;

   --  Today's date as "%d %b %Y" or "%Y-%m-%d" would write it, worked out
   --  here from the calendar rather than asked of the engine, so that the
   --  engine's answer is checked against something it did not compute.
   function Today (Format : String) return String is
      package Fmt renames Ada.Calendar.Formatting;
      Now   : constant Ada.Calendar.Time := Ada.Calendar.Clock;
      Zone  : constant Ada.Calendar.Time_Zones.Time_Offset :=
        Ada.Calendar.Time_Zones.UTC_Time_Offset (Now);
      Month : constant Ada.Calendar.Month_Number := Fmt.Month (Now, Zone);
      Day   : constant Ada.Calendar.Day_Number := Fmt.Day (Now, Zone);
      Year  : constant Ada.Calendar.Year_Number := Fmt.Year (Now, Zone);
      Names : constant String := "JanFebMarAprMayJunJulAugSepOctNovDec";
      function Two (N : Natural) return String
      is ((if N < 10 then "0" else "")
          & Model_Runner.Text.Trim (Natural'Image (N)));
   begin
      if Format = "%d %b %Y" then
         return Two (Day) & " " & Names (Month * 3 - 2 .. Month * 3) & " "
           & Model_Runner.Text.Trim (Natural'Image (Year));
      else
         return Model_Runner.Text.Trim (Natural'Image (Year)) & "-"
           & Two (Month) & "-" & Two (Day);
      end if;
   end Today;

   --  Today's date through the less common strftime directives supported
   --  by model templates.  Kept independent of the renderer.
   function Detailed_Today return String is
      package Fmt renames Ada.Calendar.Formatting;
      Now   : constant Ada.Calendar.Time := Ada.Calendar.Clock;
      Zone  : constant Ada.Calendar.Time_Zones.Time_Offset :=
        Ada.Calendar.Time_Zones.UTC_Time_Offset (Now);
      Year  : constant Ada.Calendar.Year_Number := Fmt.Year (Now, Zone);
      Month : constant Ada.Calendar.Month_Number := Fmt.Month (Now, Zone);
      Day   : constant Ada.Calendar.Day_Number := Fmt.Day (Now, Zone);
      Week  : constant Fmt.Day_Name := Fmt.Day_Of_Week (Now);
      Months : constant array (Ada.Calendar.Month_Number) of String (1 .. 9) :=
        ["January  ", "February ", "March    ", "April    ",
         "May      ", "June     ", "July     ", "August   ",
         "September", "October  ", "November ", "December "];
      Days : constant array (Fmt.Day_Name) of String (1 .. 9) :=
        ["Monday   ", "Tuesday  ", "Wednesday", "Thursday ",
         "Friday   ", "Saturday ", "Sunday   "];
      Lengths : constant array (Ada.Calendar.Month_Number) of Natural :=
        [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
      Total : Natural := Day;

      function Plain (N : Natural) return String
      is (Model_Runner.Text.Trim (Natural'Image (N)));
      function Two (N : Natural) return String
      is ((if N < 10 then "0" else "") & Plain (N));
   begin
      for M in 1 .. Month - 1 loop
         Total := Total + Lengths (M)
           + (if M = 2 and then
                 ((Year mod 4 = 0 and then Year mod 100 /= 0) or else Year mod 400 = 0)
              then 1 else 0);
      end loop;
      return Two (Year mod 100) & "|" & Plain (Month) & "|" & Plain (Day)
        & "|" & (if Day < 10 then " " else "") & Plain (Day)
        & "|" & Model_Runner.Text.Trim (Months (Month))
        & "|" & Days (Week) (1 .. 3)
        & "|" & Model_Runner.Text.Trim (Days (Week))
        & "|" & Plain (Total) & "|%";
   end Detailed_Today;

   --  Nested "for message in messages" blocks, Levels deep.
   function Nested (Levels : Positive) return String is
      Opening : constant String := "{% for message in messages %}";
      Closing : constant String := "{% endfor %}";
      Result  : String (1 .. Levels * (Opening'Length + Closing'Length));
      Used    : Natural := 0;
   begin
      for Level in 1 .. Levels loop
         Result (Used + 1 .. Used + Opening'Length) := Opening;
         Used := Used + Opening'Length;
      end loop;
      for Level in 1 .. Levels loop
         Result (Used + 1 .. Used + Closing'Length) := Closing;
         Used := Used + Closing'Length;
      end loop;
      return Result (1 .. Used);
   end Nested;

   --  A template the program would actually meet compiles and renders.
   --
   --  Without this the refusals below would be satisfied by an engine that
   --  refuses everything.
   --  Each built-in chat format renders the turns its architecture expects.
   --
   --  Written out here rather than derived, because a rendering derived from
   --  the template it is checking agrees with itself. What these strings are
   --  is what a llama3, chatml, gemma or phi3 model was trained to read, and
   --  a format that renders something else produces fluent text answering a
   --  conversation the model was never shown.
   procedure Built_In_Formats_Render_Their_Turns
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      LF : constant Character := Character'Val (10);

      type Expectation is record
         Which : Tmpl.Chat_Format;
         Text  : access constant String;
      end record;

      Llama3_Text : aliased constant String :=
        "<s><|start_header_id|>user<|end_header_id|>" & LF & LF
        & "hi<|eot_id|><|start_header_id|>assistant<|end_header_id|>" & LF & LF
        & "yo<|eot_id|><|start_header_id|>assistant<|end_header_id|>" & LF & LF;

      ChatML_Text : aliased constant String :=
        "<|im_start|>user" & LF & "hi<|im_end|>" & LF
        & "<|im_start|>assistant" & LF & "yo<|im_end|>" & LF
        & "<|im_start|>assistant" & LF;

      --  The assistant is called "model", which is the whole reason this
      --  format needs a comparison the others do not.
      Gemma_Text : aliased constant String :=
        "<s><start_of_turn>user" & LF & "hi<end_of_turn>" & LF
        & "<start_of_turn>model" & LF & "yo<end_of_turn>" & LF
        & "<start_of_turn>model" & LF;

      Phi3_Text : aliased constant String :=
        "<|user|>" & LF & "hi<|end|>" & LF
        & "<|assistant|>" & LF & "yo<|end|>" & LF
        & "<|assistant|>" & LF;

      --  ChatML's turns exactly, for a conversation of plain messages.
      --  Where this format differs from ChatML is the tool answers, which
      --  this conversation has none of and the case below has.
      Coder_Text : aliased constant String :=
        "<|im_start|>user" & LF & "hi<|im_end|>" & LF
        & "<|im_start|>assistant" & LF & "yo<|im_end|>" & LF
        & "<|im_start|>assistant" & LF;

      --  MiniCPM's plain turns are ChatML's, after a leading bos_token the
      --  model needs; where it differs is the folded tool answers, which the
      --  case below covers.
      MiniCPM_Text : aliased constant String :=
        "<s>"
        & "<|im_start|>user" & LF & "hi<|im_end|>" & LF
        & "<|im_start|>assistant" & LF & "yo<|im_end|>" & LF
        & "<|im_start|>assistant" & LF;

      --  Functionary always opens with a system turn -- its instructions --
      --  where the plain Llama-3 format opens straight at the user; an
      --  assistant's words are its >>>all block, and the prompt ends at >>>.
      Functionary_Text : aliased constant String :=
        "<s><|start_header_id|>system<|end_header_id|>" & LF & LF
        & "You are a helpful assistant." & LF & "<|eot_id|>"
        & "<|start_header_id|>user<|end_header_id|>" & LF & LF
        & "hi<|eot_id|>"
        & "<|start_header_id|>assistant<|end_header_id|>" & LF & LF
        & ">>>all" & LF & "yo" & LF & "<|eot_id|>"
        & "<|start_header_id|>assistant<|end_header_id|>" & LF & LF & ">>>";

      Wanted : constant array (1 .. 7) of Expectation :=
        [(Tmpl.Format_Llama3, Llama3_Text'Access),
         (Tmpl.Format_ChatML, ChatML_Text'Access),
         (Tmpl.Format_Gemma, Gemma_Text'Access),
         (Tmpl.Format_Phi3, Phi3_Text'Access),
         (Tmpl.Format_Qwen3_Coder, Coder_Text'Access),
         (Tmpl.Format_MiniCPM, MiniCPM_Text'Access),
         (Tmpl.Format_Functionary, Functionary_Text'Access)];

      Item     : Tmpl.Compiled;
      Messages : Conv.History;
      Status   : E.Error_Info;
      Target   : String (1 .. 512);
      Last     : Natural;
   begin
      --  Every format the enumeration has, so one added without a rendering
      --  here fails rather than passes unexamined.
      Assert (Wanted'Length = Tmpl.Chat_Format'Pos (Tmpl.Chat_Format'Last) + 1,
              "a chat format was added and this test was not told");

      for Each of Wanted loop
         declare
            Name : constant String := Tmpl.Format_Name (Each.Which);
         begin
            Tmpl.Compile (Item, Tmpl.Built_In (Name), Status => Status);
            Assert (E.Is_Ok (Status),
                    "the " & Name & " template did not compile: "
                    & E.Error_Code'Image (Status.Code));

            Conv.Open (Messages, Status => Status);
            Conv.Append (Messages, Conv.User_Role, "hi", Status);
            Conv.Append (Messages, Conv.Assistant_Role, "yo", Status);

            Tmpl.Render
              (Item, Messages, "<s>", "</s>", True, Target, Last, Status);
            Assert (E.Is_Ok (Status),
                    "the " & Name & " template did not render: "
                    & E.Error_Code'Image (Status.Code));
            Assert (Target (1 .. Last) = Each.Text.all,
                    "the " & Name & " format rendered [" & Target (1 .. Last)
                    & "] where [" & Each.Text.all & "] is what that "
                    & "architecture reads");

            Conv.Close (Messages);
            Tmpl.Close (Item);
         end;
      end loop;

      --  Where the Qwen3-Coder format is not ChatML: a run of tool answers
      --  is folded into one user turn, opened before the first and closed
      --  after the last, where ChatML would wrap each of them on its own.
      --  Taken from the template that model ships, which this format exists
      --  because this engine will not compile -- it opens with a macro.
      declare
         Wanted : constant String :=
           "<|im_start|>user" & LF & "P.<|im_end|>" & LF
           & "<|im_start|>user" & LF
           & "<tool_response>" & LF & "a" & LF & "</tool_response>" & LF
           & "<tool_response>" & LF & "b" & LF & "</tool_response>" & LF
           & "<|im_end|>" & LF
           & "<|im_start|>assistant" & LF;
      begin
         Tmpl.Compile
           (Item, Tmpl.Built_In (Tmpl.Format_Name (Tmpl.Format_Qwen3_Coder)),
            Status => Status);
         Assert (E.Is_Ok (Status), "the qwen3-coder format did not compile");

         Conv.Open (Messages, Status => Status);
         Conv.Append (Messages, Conv.User_Role, "P.", Status);
         Conv.Append (Messages, Conv.Tool_Role, "a", Status);
         Conv.Append (Messages, Conv.Tool_Role, "b", Status);

         Tmpl.Render
           (Item, Messages, "<s>", "</s>", True, Target, Last, Status);
         Assert (E.Is_Ok (Status),
                 "the qwen3-coder format did not render tool answers: "
                 & E.Error_Code'Image (Status.Code));
         Assert (Target (1 .. Last) = Wanted,
                 "a run of tool answers rendered [" & Target (1 .. Last)
                 & "] where [" & Wanted & "] is what that model reads");

         Conv.Close (Messages);
         Tmpl.Close (Item);
      end;

      --  Its calls are covered on their own in Qwen3_Coder_Renders_Tool_Calls,
      --  where the tools it offers and the <function=..> call it writes need
      --  a definitions list to render against.

      --  A template compiled into a Compiled that held another answers for
      --  itself. The name table and the slots that point into it are not
      --  storage and were not being released with the storage, so a format
      --  that never mentions tools reported that it reads them when the
      --  template before it did -- and a caller offering tools to such a
      --  format had them dropped rather than being told.
      Tmpl.Compile
        (Item,
         "{% for message in messages %}{% if tools %}x{% endif %}{% endfor %}",
         Status => Status);
      Assert (E.Is_Ok (Status), "the first template did not compile");
      Assert (Tmpl.Reads_Tools (Item),
              "a template naming tools was read as not naming them");

      Tmpl.Compile
        (Item, Tmpl.Built_In (Tmpl.Format_Name (Tmpl.Format_ChatML)),
         Status => Status);
      Assert (E.Is_Ok (Status), "the second template did not compile");
      Assert (not Tmpl.Reads_Tools (Item),
              "a template that never mentions tools reported that it reads "
              & "them, which is the answer the template before it gave");
      Tmpl.Close (Item);
   end Built_In_Formats_Render_Their_Turns;

   --  The minicpm format, unlike qwen3-coder, does write the tool half: the
   --  tools offered as a <tools> block, and a call as a <function> element
   --  whose arguments the params filter turns into <param> children -- the
   --  shape MiniCPM emits and Tools.Read_Calls reads back in Function_XML.
   --  A template's own text names the carried format it is written in.
   --
   --  Each carried format is recognised in its own source -- what Recognise
   --  reads are the markers Built_In writes -- and in the shape a model's
   --  real template takes: Qwen3-Coder's opens its turns the ChatML way and
   --  is told apart by its call form, and a Zephyr-style template shares
   --  Phi3's turn markers without being Phi3. What no carried format is
   --  written in is not recognised as one. And the syntax a format's calls
   --  are read in follows from the name, for every name the build carries.
   procedure Templates_Are_Recognised_By_Their_Markers
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Model_Runner.Tools.Call_Syntax;
   begin
      for Which in Tmpl.Chat_Format loop
         Assert
           (Tmpl.Recognise (Tmpl.Built_In (Tmpl.Format_Name (Which)))
              = Tmpl.Format_Name (Which),
            "the " & Tmpl.Format_Name (Which)
            & " format is recognised in its own source");
      end loop;

      --  The shapes real templates take, reduced to their markers: a
      --  Qwen3-Coder template is ChatML turns plus its call form, a
      --  MiniCPM one ChatML turns plus its own, and a Qwen3 one that
      --  calls in the JSON envelope is ChatML.
      Assert
        (Tmpl.Recognise
           ("<|im_start|>{{ m.role }} {% if tools %}<tool_call>"
            & "<function={{ c.name }}><parameter={{ k }}>{{ v }}"
            & "</parameter></function></tool_call>{% endif %}")
           = "qwen3-coder",
         "ChatML turns with the <function=..> call form are qwen3-coder");
      Assert
        (Tmpl.Recognise
           ("<|im_start|>{{ m.role }} <function name=""{{ c.name }}"">"
            & "<param name=""{{ k }}"">{{ v }}</param></function>")
           = "minicpm",
         "ChatML turns with the <function name=..> call form are minicpm");
      Assert
        (Tmpl.Recognise
           ("<|im_start|>{{ m.role }} <tool_call>{{ c | tojson }}</tool_call>")
           = "chatml",
         "ChatML turns calling in the JSON envelope are chatml");
      Assert
        (Tmpl.Recognise ("<|user|>{{ m.content }}</s><|assistant|>") = "",
         "a Zephyr-style template shares phi3's turn markers and is not "
         & "recognised as phi3");
      Assert
        (Tmpl.Recognise ("[INST] {{ m.content }} [/INST]") = "",
         "a template in no carried format is not recognised as one");
      Assert (Tmpl.Recognise ("") = "", "an empty template is not recognised");
      --  Gemma4's own template, by the call it writes, read in its form.
      Assert (Tmpl.Recognise ("{{- '<|turn>model' -}}{{- '<|tool_call>call:' + name -}}") = Tmpl.Gemma4_Shape
              and then Model_Runner.Tools."=" (Tmpl.Syntax_Of (Tmpl.Gemma4_Shape),
                                               Model_Runner.Tools.Gemma4_Call),
              "a Gemma4 template was not recognised by its call, or not read in its form");

      Assert (Tmpl.Syntax_Of ("qwen3-coder") = Model_Runner.Tools.Qwen_XML,
              "qwen3-coder calls are read as <function=..>");
      Assert (Tmpl.Syntax_Of ("minicpm") = Model_Runner.Tools.Function_XML,
              "minicpm calls are read as <function name=..>");
      Assert (Tmpl.Syntax_Of ("chatml") = Model_Runner.Tools.Tool_Call_JSON,
              "chatml calls are read from the JSON envelope");
      Assert (Tmpl.Syntax_Of ("") = Model_Runner.Tools.Tool_Call_JSON,
              "a model's own template is read from the JSON envelope");
   end Templates_Are_Recognised_By_Their_Markers;

   --  The gemma format offers tools in the first user turn as Python
   --  definitions, writes a call as Python in a ```tool_code block, and
   --  folds a tool's answer into a user turn in a ```tool_output block --
   --  Gemma having no system turn and no tool turn of its own.
   --
   --  The system message goes ahead of the tools and both ahead of what the
   --  user said, in the one turn, as the model's own template folds a
   --  system message. Crossed against jinja2 reading the same source on
   --  five conversation shapes, every byte agreeing; what is checked here
   --  is that each part is where the model will look for it.
   procedure Gemma_Renders_Tool_Calls
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      LF       : constant Character := Character'Val (10);
      Item     : Tmpl.Compiled;
      Messages : Conv.History;
      Defs     : aliased Model_Runner.Tools.Definitions;
      Asked    : Model_Runner.Tools.Calls;
      Status   : E.Error_Info;
      Target   : String (1 .. 4096);
      Last     : Natural;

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
   begin
      Model_Runner.Tools.Read
        (Defs,
         "[{""type"": ""function"", ""function"": {""name"": ""calc"", "
         & """description"": ""d"", ""parameters"": {""type"": ""object"", "
         & """properties"": {""a"": {""type"": ""number""}}}}}]",
         Status);
      Assert (E.Is_Ok (Status), "the tool definitions would not read");

      Tmpl.Compile
        (Item, Tmpl.Built_In (Tmpl.Format_Name (Tmpl.Format_Gemma)),
         Status => Status);
      Assert (E.Is_Ok (Status), "the gemma format did not compile");
      Assert (Tmpl.Reads_Tools (Item), "the gemma format does not read tools");

      Conv.Open (Messages, Status => Status);
      Conv.Set_System (Messages, "Be brief.", Status);
      Conv.Append (Messages, Conv.User_Role, "hi", Status);
      Conv.Append_Asking (Messages, "", Status);
      Model_Runner.Tools.Read_Calls
        (Asked,
         "<tool_call>{""name"": ""calc"", ""arguments"": "
         & "{""a"": 47, ""op"": ""*"", ""b"": 89}}</tool_call>",
         Status);
      Conv.Append_Call
        (Messages, Model_Runner.Tools.Called (Asked, 1),
         Model_Runner.Tools.Arguments (Asked, 1), Status);
      Model_Runner.Tools.Close (Asked);
      Conv.Append (Messages, Conv.Tool_Role, "4183", Status);

      Tmpl.Render
        (Item, Messages, "<bos>", "<eos>", True, Target, Last, Status,
         Tools => Defs'Access);
      Assert (E.Is_Ok (Status),
              "the gemma format did not render with tools: "
              & E.Error_Code'Image (Status.Code));

      declare
         R : constant String := Target (1 .. Last);
      begin
         Assert (Has (R, "<bos><start_of_turn>user" & LF & "Be brief." & LF & LF
                          & "At each turn, if you decide to invoke any of the "
                          & "function(s), it should be wrapped with "
                          & "```tool_code```."),
                 "the system message does not open the first user turn "
                 & "ahead of the tools: " & R);
         Assert (Has (R, "```python" & LF
                          & "def calc(a: float = None) -> dict:" & LF
                          & "    """"""d" & LF & LF & "    Args:" & LF
                          & "      a: " & LF & "    """"""" & LF),
                 "the tools were not offered as Python definitions: " & R);
         Assert (Has (R, "```" & LF & LF & "hi<end_of_turn>"),
                 "the user's words do not close the first turn: " & R);
         Assert (not Has (R, "<start_of_turn>system"),
                 "a system turn was written, which Gemma has none of: " & R);
         Assert (Has (R, "<start_of_turn>model" & LF & "```tool_code" & LF
                          & "calc(a=47, op=""*"", b=89)" & LF
                          & "```<end_of_turn>"),
                 "the call was not written as Python: " & R);
         Assert (Has (R, "<start_of_turn>user" & LF & "```tool_output" & LF
                          & "4183" & LF & "```" & LF
                          & "<end_of_turn>"),
                 "the tool's answer was not folded into a user turn: " & R);
         Assert (R (R'Last - 20 .. R'Last) = "<start_of_turn>model" & LF,
                 "the generation prompt does not end the rendering: " & R);
      end;

      Conv.Close (Messages);
      Tmpl.Close (Item);
      Model_Runner.Tools.Close (Defs);
   end Gemma_Renders_Tool_Calls;

   procedure MiniCPM_Renders_Tool_Calls
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      LF       : constant Character := Character'Val (10);
      pragma Unreferenced (LF);
      Item     : Tmpl.Compiled;
      Messages : Conv.History;
      Defs     : aliased Model_Runner.Tools.Definitions;
      Asked    : Model_Runner.Tools.Calls;
      Status   : E.Error_Info;
      Target   : String (1 .. 4096);
      Last     : Natural;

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
   begin
      Model_Runner.Tools.Read
        (Defs,
         "[{""type"": ""function"", ""function"": {""name"": ""calc"", "
         & """description"": ""d"", ""parameters"": {""type"": ""object"", "
         & """properties"": {""a"": {""type"": ""number""}}}}}]",
         Status);
      Assert (E.Is_Ok (Status), "the tool definitions would not read");

      Tmpl.Compile
        (Item, Tmpl.Built_In (Tmpl.Format_Name (Tmpl.Format_MiniCPM)),
         Status => Status);
      Assert (E.Is_Ok (Status), "the minicpm format did not compile");

      Conv.Open (Messages, Status => Status);
      Conv.Append (Messages, Conv.User_Role, "hi", Status);
      Conv.Append_Asking (Messages, "", Status);
      Model_Runner.Tools.Read_Calls
        (Asked,
         "<tool_call>{""name"": ""calc"", ""arguments"": "
         & "{""a"": 47, ""op"": ""*"", ""b"": 89}}</tool_call>",
         Status);
      Conv.Append_Call
        (Messages, Model_Runner.Tools.Called (Asked, 1),
         Model_Runner.Tools.Arguments (Asked, 1), Status);
      Model_Runner.Tools.Close (Asked);

      Tmpl.Render
        (Item, Messages, "<s>", "</s>", True, Target, Last, Status,
         Tools => Defs'Access);
      Assert (E.Is_Ok (Status),
              "the minicpm format did not render with tools: "
              & E.Error_Code'Image (Status.Code));

      declare
         R : constant String := Target (1 .. Last);
      begin
         Assert (Has (R, "<tools>") and then Has (R, """name"": ""calc"""),
                 "the tools were not offered: " & R);
         Assert (Has (R, "<function name=""calc"">"),
                 "the call was not written as a function element: " & R);
         Assert (Has (R, "<param name=""a"">47</param>"),
                 "a param was not written from the arguments: " & R);
         Assert (Has (R, "<param name=""op"">*</param>"),
                 "the op param was not written: " & R);
      end;

      --  The generation prompt's reasoning block, as MiniCPM's own template
      --  writes it and as the carried qwen3-coder does: opened for a caller
      --  who asked, closed and empty for one who asked it off, absent for
      --  one who said nothing. The carried format wrote none of these, so
      --  --no-think reached a MiniCPM as nothing at all.
      declare
         Nl : constant String := "" & Character'Val (10);
         function Ends (Whole, Tail : String) return Boolean
         is (Whole'Length >= Tail'Length
             and then Whole (Whole'Last - Tail'Length + 1 .. Whole'Last)
                      = Tail);
         function Rendered (Choice : Tmpl.Thinking_Choice) return String is
            Room : String (1 .. 4096);
            Used : Natural;
            St   : E.Error_Info;
         begin
            Tmpl.Render (Item, Messages, "<s>", "</s>", True, Room, Used, St,
                         Thinking => Choice);
            Assert (E.Is_Ok (St), "the format did not render");
            return Room (1 .. Used);
         end Rendered;
         Silent : constant String := Rendered (Tmpl.Thinking_Unstated);
         Asked  : constant String := Rendered (Tmpl.Thinking_On);
         Off    : constant String := Rendered (Tmpl.Thinking_Off);
      begin
         Assert (Ends (Silent, "<|im_start|>assistant" & Nl),
                 "a caller who said nothing got a reasoning block: " & Silent);
         Assert (Ends (Asked, "<|im_start|>assistant" & Nl & "<think>" & Nl),
                 "thinking on did not open the block: " & Asked);
         Assert (Ends (Off, "<|im_start|>assistant" & Nl & "<think>" & Nl & Nl
                            & "</think>" & Nl & Nl),
                 "thinking off did not write the empty block: " & Off);
      end;

      --  And an earlier exchange's reasoning is dropped while the one in
      --  progress keeps its own, which is what the model's own template
      --  does with its last_query_index.
      declare
         Nl     : constant String := "" & Character'Val (10);
         Again  : Conv.History;
         Room   : String (1 .. 4096);
         Used   : Natural;
         St     : E.Error_Info;
      begin
         Conv.Open (Again, Status => St);
         Conv.Append (Again, Conv.User_Role, "q one", St);
         Conv.Append (Again, Conv.Assistant_Role,
                      "<think>" & Nl & "first thoughts" & Nl & "</think>"
                      & Nl & Nl & "First answer.", St);
         Conv.Append (Again, Conv.User_Role, "q two", St);
         Conv.Append (Again, Conv.Assistant_Role,
                      "<think>" & Nl & "second thoughts" & Nl & "</think>"
                      & Nl & Nl & "Second answer.", St);
         Tmpl.Render (Item, Again, "", "", True, Room, Used, St);
         Assert (E.Is_Ok (St), "the two-exchange history did not render");
         Assert (Has (Room (1 .. Used),
                      "<|im_start|>assistant" & Nl & "First answer.<|im_end|>"),
                 "an earlier turn kept its reasoning: " & Room (1 .. Used));
         Assert (not Has (Room (1 .. Used), "first thoughts"),
                 "an earlier turn's reasoning was written: " & Room (1 .. Used));
         Assert (Has (Room (1 .. Used),
                      "<|im_start|>assistant" & Nl & "<think>" & Nl
                      & "second thoughts" & Nl & "</think>" & Nl & Nl
                      & "Second answer.<|im_end|>"),
                 "the current exchange lost its reasoning: " & Room (1 .. Used));
         Conv.Close (Again);
      end;

      Conv.Close (Messages);
      Tmpl.Close (Item);
      Model_Runner.Tools.Close (Defs);
   end MiniCPM_Renders_Tool_Calls;

   --  The qwen3-coder format writes the tool half in its own shape: the tools
   --  offered inside a <tools> block with the model's exact call-format
   --  instructions, and a call as <tool_call><function=name><parameter=k>v
   --  </parameter></function></tool_call> -- the shape Qwen3-Coder emits and
   --  Tools.Read_Calls reads back in Qwen_XML, the qwen_params filter standing
   --  in for that template's arguments mapping-walk.
   procedure Qwen3_Coder_Renders_Tool_Calls
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      LF       : constant Character := Character'Val (10);
      pragma Unreferenced (LF);
      Item     : Tmpl.Compiled;
      Messages : Conv.History;
      Defs     : aliased Model_Runner.Tools.Definitions;
      Asked    : Model_Runner.Tools.Calls;
      Status   : E.Error_Info;
      Target   : String (1 .. 4096);
      Last     : Natural;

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
   begin
      Model_Runner.Tools.Read
        (Defs,
         "[{""type"": ""function"", ""function"": {""name"": ""calc"", "
         & """description"": ""d"", ""parameters"": {""type"": ""object"", "
         & """properties"": {""a"": {""type"": ""number""}}}}}]",
         Status);
      Assert (E.Is_Ok (Status), "the tool definitions would not read");

      Tmpl.Compile
        (Item, Tmpl.Built_In (Tmpl.Format_Name (Tmpl.Format_Qwen3_Coder)),
         Status => Status);
      Assert (E.Is_Ok (Status), "the qwen3-coder format did not compile");

      Conv.Open (Messages, Status => Status);
      Conv.Append (Messages, Conv.User_Role, "hi", Status);
      Conv.Append_Asking (Messages, "", Status);
      Model_Runner.Tools.Read_Calls
        (Asked,
         "<tool_call>{""name"": ""calc"", ""arguments"": "
         & "{""a"": 47, ""op"": ""*"", ""b"": 89}}</tool_call>",
         Status);
      Conv.Append_Call
        (Messages, Model_Runner.Tools.Called (Asked, 1),
         Model_Runner.Tools.Arguments (Asked, 1), Status);
      Model_Runner.Tools.Close (Asked);

      Tmpl.Render
        (Item, Messages, "<s>", "</s>", True, Target, Last, Status,
         Tools => Defs'Access);
      Assert (E.Is_Ok (Status),
              "the qwen3-coder format did not render with tools: "
              & E.Error_Code'Image (Status.Code));

      declare
         R  : constant String := Target (1 .. Last);
         Nl : constant String := "" & Character'Val (10);
      begin
         --  The tool as the model's own template writes it: a <function>
         --  element with the schema walked into <parameter> elements, not
         --  the JSON the format used to offer. Crossed against jinja2
         --  reading the model's own template with enums, defaults, nested
         --  items, required lists and a return, byte for byte.
         Assert (Has (R, "<tools>" & Nl & "<function>" & Nl
                      & "<name>calc</name>" & Nl & "<description>d</description>"
                      & Nl & "<parameters>" & Nl & "<parameter>" & Nl
                      & "<name>a</name>" & Nl & "<type>number</type>" & Nl
                      & "</parameter>" & Nl & "</parameters>" & Nl
                      & "</function>" & Nl & "</tools>"),
                 "the tools were not offered as the model writes them: " & R);
         Assert (Has (R, "<function=calc>"),
                 "the call was not written in the qwen3-coder form: " & R);
         Assert (Has (R, "<parameter=a>" & Character'Val (10)
                 & "47" & Character'Val (10) & "</parameter>"),
                 "a parameter was not written from the arguments: " & R);
         Assert (Has (R, "<parameter=op>" & Character'Val (10)
                 & "*" & Character'Val (10) & "</parameter>"),
                 "the op parameter was not written: " & R);
         Assert (Has (R, "</function>" & Character'Val (10) & "</tool_call>"),
                 "the call envelope was not closed: " & R);
      end;

      --  The generation prompt's reasoning block, as Qwen3.5's own
      --  template writes it: opened for a caller who asked, closed and
      --  empty for one who asked it off, and absent -- the prompt
      --  Qwen3-Coder was trained on -- for a caller who said nothing.
      declare
         Nl : constant String := "" & Character'Val (10);
         function Ends (Whole, Tail : String) return Boolean
         is (Whole'Length >= Tail'Length
             and then Whole (Whole'Last - Tail'Length + 1 .. Whole'Last)
                      = Tail);
         function Rendered (Choice : Tmpl.Thinking_Choice) return String is
            Room : String (1 .. 4096);
            Used : Natural;
            St   : E.Error_Info;
         begin
            Tmpl.Render (Item, Messages, "<s>", "</s>", True, Room, Used, St,
                         Thinking => Choice);
            Assert (E.Is_Ok (St), "the format did not render");
            return Room (1 .. Used);
         end Rendered;
         Silent : constant String := Rendered (Tmpl.Thinking_Unstated);
         Asked  : constant String := Rendered (Tmpl.Thinking_On);
         Off    : constant String := Rendered (Tmpl.Thinking_Off);
      begin
         Assert (Ends (Silent, "<|im_start|>assistant" & Nl),
                 "a caller who said nothing got a reasoning block: " & Silent);
         Assert (Ends (Asked, "<|im_start|>assistant" & Nl & "<think>" & Nl),
                 "thinking on did not open the block: " & Asked);
         Assert (Ends (Off, "<|im_start|>assistant" & Nl & "<think>" & Nl & Nl
                            & "</think>" & Nl & Nl),
                 "thinking off did not write the empty block: " & Off);
      end;

      --  And the reasoning an earlier turn carried is not written back,
      --  while the exchange in progress keeps its own -- as Qwen3.5's own
      --  template keeps only what follows the last thing the user said.
      --  Crossed against jinja2 on the same source, byte for byte.
      declare
         Nl     : constant String := "" & Character'Val (10);
         Again  : Conv.History;
         Room   : String (1 .. 4096);
         Used   : Natural;
         St     : E.Error_Info;
      begin
         Conv.Open (Again, Status => St);
         Conv.Append (Again, Conv.User_Role, "q one", St);
         Conv.Append (Again, Conv.Assistant_Role,
                      "<think>" & Nl & "first thoughts" & Nl & "</think>"
                      & Nl & Nl & "First answer.", St);
         Conv.Append (Again, Conv.User_Role, "q two", St);
         Conv.Append (Again, Conv.Assistant_Role,
                      "<think>" & Nl & "second thoughts" & Nl & "</think>"
                      & Nl & Nl & "Second answer.", St);
         Tmpl.Render (Item, Again, "", "", True, Room, Used, St);
         Assert (E.Is_Ok (St), "the two-exchange history did not render");
         Assert (Has (Room (1 .. Used),
                      "<|im_start|>assistant" & Nl & "First answer.<|im_end|>"),
                 "an earlier turn kept its reasoning: " & Room (1 .. Used));
         Assert (not Has (Room (1 .. Used), "first thoughts"),
                 "an earlier turn's reasoning was written: " & Room (1 .. Used));
         Assert (Has (Room (1 .. Used),
                      "<|im_start|>assistant" & Nl & "<think>" & Nl
                      & "second thoughts" & Nl & "</think>" & Nl & Nl
                      & "Second answer.<|im_end|>"),
                 "the current exchange lost its reasoning: " & Room (1 .. Used));
         Conv.Close (Again);
      end;

      Conv.Close (Messages);
      Tmpl.Close (Item);
      Model_Runner.Tools.Close (Defs);
   end Qwen3_Coder_Renders_Tool_Calls;

   --  Arithmetic, the text filters, the date and the template's own
   --  refusal: the constructs that used to be refused where they were
   --  read, each rendered against what the language would write.
   procedure Expressions_Render_As_The_Language_Would
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      --  What a template renders with two messages, or the code it
      --  refused with, as text.
      function Rendered
        (Source : String; With_Call : Boolean := False) return String
      is
         Item   : Tmpl.Compiled;
         Status : E.Error_Info;
         Talk   : Conv.History;
         Room   : String (1 .. 8192);
         Last   : Natural;
      begin
         Tmpl.Compile (Item, Source, Status => Status);
         if E.Is_Error (Status) then
            Tmpl.Close (Item);
            return "compile: " & E.Error_Code'Image (Status.Code);
         end if;
         Fill (Talk, 2);
         --  The assistant's turn asking for one tool, where wanted.
         if With_Call then
            Conv.Append_Call (Talk, "f", "{""a"": 1}", Status);
         end if;
         Tmpl.Render (Item, Talk, "<s>", "</s>", True, Room, Last, Status);
         Conv.Close (Talk);
         Tmpl.Close (Item);
         if E.Is_Error (Status) then
            return "render: " & E.Error_Code'Image (Status.Code)
              & (if Status.Parameter_Total > 0
                 then " " & Model_Runner.Text.To_String
                              (Status.Parameters (1).Text_Value)
                 else "");
         end if;
         return Room (1 .. Last);
      end Rendered;

      procedure Same
        (Source, Expected, What : String; With_Call : Boolean := False)
      is
         Got : constant String := Rendered (Source, With_Call);
      begin
         Assert (Got = Expected,
                 What & ": " & Source & " rendered (" & Got
                 & ") where the language writes (" & Expected & ")");
      end Same;
   begin
      --  Products bind before sums, brackets bind tightest, and the
      --  language's floor division and remainder round towards minus
      --  infinity together.
      Same ("{{ 2 + 3 * 4 }}", "14", "a product inside a sum");
      Same ("{{ (2 + 3) * 4 }}", "20", "a bracketed sum in a product");
      Same ("{{ 20 - 2 * 3 - 4 }}", "10", "products and minuses mixed");
      Same ("{{ 7 // 2 }}", "3", "floor division");
      Same ("{{ -7 // 2 }}", "-4", "floor division rounds down");
      Same ("{{ -7 % 2 }}", "1", "a remainder pairs with the floor");
      Same ("{{ 8 / 2 }}", "4.0", "a division is binary64, whole or not");
      Same ("{{ 2 * (3 + 4) * 2 }}", "28", "a group in the middle");
      Same ("{{ (messages | length) * 10 + 1 }}", "21",
            "a length in a product");
      Same ("{{ 'a' ~ 1 + 2 ~ 'b' }}", "a12b",
            "a tilde binds before a plus and makes text of it all");
      Same ("{{ (1 + 2) ~ 'b' }}", "3b", "a bracketed sum beside a tilde");
      Same ("{{ 7 / 2 }}", "3.5", "a division that does not come out whole");
      Same ("{{ 0.1 + 0.2 }}|{{ 1.5 + 1 }}|{{ 2.5 * 2 }}|{{ 7.5 // 2 }}"
            & "|{{ 7.5 % 2 }}|{{ 1e16 * 1.0 }}|{{ 1.0e15 }}|{{ 0.00001 * 1 }}"
            & "|{{ 2.0 }}|{{ 1 / 3 }}|{{ -1.5 - 1 }}|{{ [2.5, 1.5, 3] | min }}"
            & "|{{ [2.5, 1.5, 3] | sort | join(',') }}"
            & "|{% if 1.5 > 1 and 0.5 < 1 %}c{% endif %}|{{ '3.7' | int }}"
            & "{{ '3' | float }}{{ 1.25 | tojson }}|{{ 100.0 * 100 }}"
            & "|{% if 1.5 is number %}n{% endif %}",
            "0.30000000000000004|2.5|5.0|3.0|1.5|1e+16|1000000000000000.0"
            & "|1e-05|2.0|0.3333333333333333|-2.5|1.5|1.5,2.5,3|c|33.01.25"
            & "|10000.0|n",
            "numbers that are not whole, written as Python writes them");
      Same ("{{ 7 // (2 - 2) }}",
            "render: TEMPLATE_UNSUPPORTED_CONSTRUCT //",
            "a division by zero");

      --  The value tests are operations in their own right, not aliases
      --  for truthiness.  Exercise each public kind and comparison spelling
      --  that a model template can select.
      Same ("{% if 'x' is string %}s{% endif %}"
            & "{% if 1 is number %}n{% endif %}"
            & "{% if true is boolean %}b{% endif %}"
            & "{% if {'a': 1} is mapping %}m{% endif %}"
            & "{% if [1] is iterable %}i{% endif %}"
            & "{% if true is true %}t{% endif %}"
            & "{% if false is false %}f{% endif %}",
            "snbmitf", "the value-kind tests");
      Same ("{% if 3 is odd %}o{% endif %}"
            & "{% if 4 is even %}e{% endif %}"
            & "{% if 3 is integer %}i{% endif %}"
            & "{% if 3.5 is float %}f{% endif %}"
            & "{% if 'lower' is lower %}l{% endif %}"
            & "{% if 'UPPER' is upper %}u{% endif %}",
            "oeiflu", "the numeric and case tests");
      Same ("{% if 2 is equalto(2) %}a{% endif %}"
            & "{% if 1 is lt(2) %}b{% endif %}"
            & "{% if 2 is le(2) %}c{% endif %}"
            & "{% if 3 is gt(2) %}d{% endif %}"
            & "{% if 3 is ge(3) %}e{% endif %}"
            & "{% if 2 is ne(3) %}f{% endif %}",
            "abcdef", "the named comparison tests");
      Same ("{% for i in range(5, 0, -2) %}{{ i }}{% endfor %}",
            "531", "a descending range");
      Same ("{{ 'abcd' | length }}", "4", "the length of text");
      Same ("{{ 'a b'.split() }}",
            "render: TEMPLATE_UNSUPPORTED_CONSTRUCT ()",
            "a split with no delimiter");

      --  The text filters, alone and in a chain.
      Same ("{{ 'Hello World' | lower }}", "hello world", "lower");
      Same ("{{ 'Hello World' | upper }}", "HELLO WORLD", "upper");
      Same ("{{ 'hello WORLD' | capitalize }}", "Hello world", "capitalize");
      Same ("{{ 'hello big WORLD' | title }}", "Hello Big World", "title");
      --  As jinja2's int reads text: whole or not at all, the spaces
      --  round it aside; ' 42x' is no number and is nought, '3.9' is 3.
      Same ("{{ ' 42x' | int }} {{ ' 42 ' | int }} {{ '3.9' | int }}",
            "0 42 3", "int reads a number whole or not at all");
      Same ("{{ 'x' | string }}", "x", "string is the text as it is");
      Same ("{{ 'x' | safe }}", "x", "safe is the text as it is");
      Same ("{{ '' | default('d') }}|{{ '' | default('d', true) }}"
            & "|{{ never_set | default('d') }}"
            & "|{% if never_set | default(false) %}T{% else %}F{% endif %}",
            "|d|d|F",
            "default stands in for what was never set, and for anything "
            & "false only when told; its stand-in is what it is");
      Same ("{{ 'v' | default('d') }}", "v", "default keeps a value");
      Same ("{{ '" & ASCII.BS & ASCII.FF & ASCII.HT & ASCII.CR & "' | tojson }}",
            """\b\f\t\r""", "tojson escapes the named ASCII controls");
      Same ("{{ '" & ASCII.VT & "' | tojson }}", """\u000b""",
            "tojson escapes an unnamed ASCII control as Unicode");
      Same ("{{ 'a-b-c' | replace('-', '+') }}", "a+b+c", "replace");
      Same ("{{ ' Ab ' | trim | lower | replace('a', 'x') }}", "xb",
            "filters in a chain");
      Same ("{% set n = 5 %}{{ n | int + 1 }}", "6",
            "int makes a number of a name");

      --  The date, checked against a calendar the engine did not read.
      Same ("{{ strftime_now('%d %b %Y') }}", Today ("%d %b %Y"),
            "strftime_now with the directives Llama 3 uses");
      Same ("{{ strftime_now('%Y-%m-%d') }}", Today ("%Y-%m-%d"),
            "strftime_now with numeric directives");
      Same ("{{ strftime_now('%y|%-m|%-d|%e|%B|%a|%A|%j|%%') }}",
            Detailed_Today,
            "strftime_now with bare, named, weekday and ordinal directives");
      Same ("{{ strftime_now('%H%I%M%S%p') | length }}", "10",
            "strftime_now with time-of-day directives");
      Same ("{% if strftime_now is defined %}yes{% endif %}", "yes",
            "strftime_now is defined");

      --  The template refusing, in its author's words.
      Same ("{{ raise_exception('System role not supported') }}",
            "render: TEMPLATE_REFUSED System role not supported",
            "raise_exception");

      --  A block set gathers what is written into the name and not the
      --  prompt; a macro is a body run where it is called, its parameters
      --  bound by the call and given back after, defaults and all, and a
      --  macro may call itself.
      Same ("{% set x %}a{{ 1 + 1 }}b{% endset %}[{{ x }}]", "[a2b]",
            "a block set");
      Same ("{% set x %}{% for message in messages %}{{ message.role }}"
            & "{% endfor %}{% endset %}<{{ x | upper }}>",
            "<USERASSISTANT>", "a block set holding a loop, then filtered");
      Same ("{% macro hi(name, mark='!') %}hi {{ name }}{{ mark }}"
            & "{% endmacro %}{{ hi('a') }} {{ hi('b', '?') }}",
            "hi a! hi b?", "a macro with a default parameter");
      Same ("{% macro twice(t) %}{{ t }}{{ t }}{% endmacro %}"
            & "{{ twice('ab') | upper }}", "ABAB", "a macro's text filtered");
      Same
        ("{% macro four(a, b, c=0, d=0) %}{{ a }}{{ b }}{{ c }}{{ d }}"
         & "{% endmacro %}{% set pair = [1, 2] %}"
         & "{% set named = {'c': 3, 'd': 4} %}{{ four(*pair, **named) }}"
         & "|{{ four(1, *[2], c=3, **{'d': 4}) }}"
         & "|{{ four(*[], **{'a': 1, 'b': 2, 'c': 3, 'd': 4}) }}",
         "1234|1234|1234", "positional and keyword arguments unpacked");
      Same
        ("{% macro one(a) %}{{ a }}{% endmacro %}{{ one(*{'a': 1}) }}",
         "render: TEMPLATE_UNSUPPORTED_CONSTRUCT one",
         "a mapping refused as positional arguments");
      Same
        ("{% macro one(a) %}{{ a }}{% endmacro %}{{ one(**[1]) }}",
         "render: TEMPLATE_UNSUPPORTED_CONSTRUCT one",
         "a list refused as keyword arguments");
      Same ("{% set p = 'outer' %}{% macro m(p) %}{{ p }}{% endmacro %}"
            & "{{ m('inner') }}{{ p }}", "innerouter",
            "a parameter given back after the call");
      Same ("{% macro count(n) %}{{ n }}{% if n > 1 %},"
            & "{{ count(n - 1) }}{% endif %}{% endmacro %}{{ count(4) }}",
            "4,3,2,1", "a macro calling itself");
      Same ("{% macro m() %}x{% endmacro %}{% for message in messages %}"
            & "{{ m() }}{% endfor %}", "xx", "a macro called in a loop");
      Same ("{% macro loop_forever(n) %}{{ loop_forever(n) }}{% endmacro %}"
            & "{{ loop_forever(1) }}",
            "render: TEMPLATE_NESTING_TOO_DEEP loop_forever",
            "a macro that never returns");

      --  What the crossing of other runtimes' templates found, each
      --  against what jinja2 writes. A name holding false is false, and
      --  text that says false is not.
      Same ("{% set e = false %}{% if e is false %}F{% endif %}"
            & "{% if e is true %}T{% endif %}{% set w = 'false' %}"
            & "{% if w is false %}W{% endif %}",
            "F", "is false of a name holding false, and of text");
      --  A tag's indentation goes where the tag begins its line in the
      --  file, though the tag before took that line's break.
      Same ("{% for m in messages %}" & ASCII.LF
            & "    {%- if true %}" & ASCII.LF
            & "        {% set x = 1 -%}" & ASCII.LF
            & "    {%- endif %}" & ASCII.LF
            & "{%- endfor %}" & ASCII.LF & "Z",
            "Z", "indentation before a tag after a trimmed break");
      --  A message's field it has not got, asked in brackets, is undefined
      --  rather than refused.
      Same ("{% for message in messages %}{% if message['reasoning_content']"
            & " %}R{% else %}n{% endif %}{% endfor %}",
            "nn", "a message field it has not got, in brackets");
      --  A turn's calls kept whole in a name, and a call read the way
      --  the conversation's JSON writes it.
      Same ("{% for message in messages %}{% set calls = message.tool_calls %}"
            & "{% for c in message.tool_calls %}{{ c.function.name }}|"
            & "{{ c.get('function').name }}|{{ c.type }}{% endfor %}"
            & "{% endfor %}",
            "f|f|function", "a call's function and type", With_Call => True);

      --  The second crossing, each against what jinja2 writes: tuples,
      --  a cut made once, a filtered loop, the generation tag, a list of
      --  messages cut, a brace inside a string, a mapping's pairs.
      Same ("{% for a in [('x', 1), ('y', 2)] %}{{ a[0] }}{{ a[1] }}"
            & "{% endfor %}", "x1y2", "a list of tuples");
      Same ("{{ 'a=b=c'.split('=', 1)[1] }}|{{ 'a=b=c'.split('=', 1)[0] }}",
            "b=c|a", "a cut at the first marker");
      Same ("{% for x in [1, 2, 3, 4] if x > 2 %}{{ x }}{% endfor %}", "34",
            "a loop with a filter");
      Same ("{% generation %}g{% endgeneration %}", "g",
            "the generation tag writes its body");
      Same ("{% for message in messages[1:] %}{{ message.role }}{% endfor %}",
            "assistant", "a list of messages cut at the front");
      Same ("{{ '{""a"": {""b"": 1}}' }}", "{""a"": {""b"": 1}}",
            "closing braces inside a string");
      Same ("{% for k, v in {'a': 1}.items() %}{{ k }}{{ v }}{% endfor %}"
            & "|{{ {'a': 1}.items() | list | length }}", "a1|1",
            "a mapping's items as pairs");
      Same ("{{ nope is iterable }}|{% set m = {'a': 1} %}"
            & "{{ m[nope] is defined }}", "True|False",
            "undefined is iterable, and no key finds nothing");

      --  Messages: compared with what a filter kept of them, indexed from
      --  the end, cut at the end, asked for a field, taken as a mapping.
      Same ("{% set u = messages | selectattr('role', 'equalto', 'user')"
            & " | list %}{% for message in messages %}{{ message == u[-1] }}"
            & "{{ u[0].role }}{% endfor %}", "TrueuserFalseuser",
            "a message against what selectattr kept");
      Same ("{{ messages[-1].role }}|{{ messages[:-1] | length }}|"
            & "{% for message in messages[:-1] %}{{ message.role }}"
            & "{{ loop.last }}{% endfor %}", "assistant|1|userTrue",
            "the last message, and the list without it");
      Same ("{% for message in messages %}{{ loop.first }}{% endfor %}",
            "TrueFalse", "loop.first printed");
      Same ("{% for message in messages %}{{ 'role' not in message }}"
            & "{{ message is mapping }}{% endfor %}", "FalseTrueFalseTrue",
            "a message's fields, not in, and a message is a mapping");

      --  Namespaces: a field on a line of its own and a quoted comma,
      --  one made below the macro that reads it, a list in one grown
      --  and cut, and one made in a macro hiding the template's.
      Same ("{% set ns = namespace(a='1,2'," & ASCII.LF
            & " b=[1, 2]) %}{{ ns.a }}{{ ns.b | length }}", "1,22",
            "a namespace over two lines");
      Same ("{% macro m() %}{{ t.s }}{% endmacro %}"
            & "{% set t = namespace(s='S') %}{{ m() }}", "S",
            "a namespace made below the macro that reads it");
      Same ("{% set q = namespace(ids=[]) %}{% set _ = q.ids.append('a') %}"
            & "{% set _ = q.ids.append('b') %}{{ q.ids[0] }}"
            & "{% set v = q.ids.pop(0) %}{{ v }}{{ q.ids }}", "aa['b']",
            "append and pop on a namespace's list");
      Same ("{% macro m() %}{% set ns = namespace(o='in') %}{{ ns.o }}"
            & "{% endmacro %}{% set ns = namespace(o='top') %}{{ m() }}"
            & "{{ ns.o }}", "intop", "a macro's namespace is its own");

      --  Macros: one defined below its caller, keyword arguments.
      Same ("{% macro a(x) %}[{{ b(x, c=2) }}]{% endmacro %}"
            & "{% macro b(y, c=1, d=3) %}{{ y }}{{ c }}{{ d }}{% endmacro %}"
            & "{{ a(0) }}", "[023]",
            "a macro defined below its caller, called with a keyword");

      --  Values: tests, text, sums.
      Same ("{% set t = true %}{{ t is boolean }}{{ t is number }}"
            & "{{ 1 is boolean }}", "TrueTrueFalse", "is boolean");
      Same ("{{ 3 is odd }}{{ 4 is even }}{{ 4 is not odd }}"
            & "{{ 9 is divisibleby(3) }}{{ 9 is not divisibleby(2) }}",
            "TrueTrueTrueTrueTrue", "numeric is tests");
      Same ("{{ 3 is eq(3) }}{{ 3 is equalto(3) }}{{ 2 is ne(3) }}"
            & "{{ 3 is not equalto(4) }}{{ 3 is ge(3) }}{{ 3 is gt(2) }}"
            & "{{ 3 is greaterthan(2) }}{{ 2 is lt(3) }}"
            & "{{ 2 is lessthan(3) }}{{ 2 is le(2) }}",
            "TrueTrueTrueTrueTrueTrueTrueTrueTrueTrue",
            "comparison test aliases");
      Same ("{{ 'lowercase' is lower }}{{ 'UPPERCASE' is upper }}"
            & "{{ '123' is not lower }}{{ false is sameas(false) }}"
            & "{{ false is not sameas(0) }}{{ 1 is integer }}"
            & "{{ 1.0 is float }}{{ true is not integer }}",
            "TrueTrueTrueTrueTrueTrueTrueTrue",
            "case, identity and numeric-kind tests");
      Same ("{{ 2 is in([1, 2, 3]) }}{{ 'bc' is in('abcde') }}"
            & "{{ 5 is not in([1, 2, 3]) }}",
            "TrueTrueTrue", "the in test form");
      Same ("{{ [1, 2, 3, 4] | select('odd') | join }}|"
            & "{{ [1, 2, 3, 4] | reject('even') | join }}|"
            & "{{ [1, 2, 3, 4] | select('divisibleby', 2) | join }}|"
            & "{{ [1, 2, 3, 4] | select('ge', 3) | join }}",
            "13|13|24|34", "is tests used by select and reject");
      Same ("{% set bos_token = '<b>' %}{{ bos_token }}", "<b>",
            "a template's own bos_token");
      Same ("{% set bos_token = bos_token or '' %}[{{ bos_token }}]", "[<s>]",
            "a template's bos_token set from the model's");
      Same ("{{ 4 - 'ab' | length }}", "2", "the length of a literal");
      Same ("{{ '<{}|{}>'.format('a', 1) }}", "<a|1>", "str.format");
      Same ("{{ '" & ASCII.LF & " a " & ASCII.LF & "' | trim }}", "a",
            "trim takes line breaks");
      Same ("{% set d = {'a': 1} %}{{ d.get('b') is none }}", "True",
            "get answers None");
      Same ("{{ 'ab' * 2 }}|{{ ('x' * 3) | length }}", "abab|3",
            "text times a number");
      Same ("{% set h = '" & [1 .. 600 => 'a'] & "' + 'X' + '"
            & [1 .. 600 => 'b'] & "' + 'Y' %}{{ h | length }}{{ h[-1] }}",
            "1202Y", "a sum longer than a kilobyte");
      Same ("{% if 0 or 0 or 0 or 0 or 0 or 0 or 0 or 0 or 1 %}Y{% endif %}",
            "Y", "a long chain of or");
      Same ("{% for k, v in {'c': 1, 'a': 2, 'b': 3} | dictsort %}{{ k }}"
            & "{% endfor %}", "abc", "dictsort in key order");
      Same ("{{ ('a', 1) }}|{{ (1,) }}|{{ {'b': 2, 'a': 1} | dictsort }}"
            & "|{{ [('a', 1)] | tojson }}",
            "('a', 1)|(1,)|[('a', 1), ('b', 2)]|[[""a"", 1]]",
            "a tuple prints as a tuple and writes as a list");
      Same ("{% set n = 'a""b&c' %}{{ ""'"" | safe + n + ""'"" | safe }}"
            & "|{{ n ~ 'x' | safe }}", "'a&#34;b&amp;c'|a""b&cx",
            "text added to markup is escaped, and run together it is not");
      Same ("{% for message in messages %}{% if message.tool_calls %}"
            & "{% set d = {'c': message.tool_calls[0]} %}"
            & "{{ d.c.function.name }}{{ d.c.type }}{{ d.c.name is defined }}"
            & "{% endif %}{% endfor %}", "ffunctionFalse",
            "a call held as data has the conversation's shape",
            With_Call => True);
   end Expressions_Render_As_The_Language_Would;

   --  The value model: what a template holds that is not text -- a list it
   --  wrote out, a mapping read out of a schema, a turn's calls and their
   --  arguments -- walked, indexed, asked about and written, the way the
   --  language does it. Everything here is a construct Qwen3-Coder's or
   --  MiniCPM's own template uses, and the two are set beside jinja2
   --  reading those templates conversation for conversation.
   procedure Values_Render_As_The_Language_Would
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Defs : aliased Model_Runner.Tools.Definitions;

      --  What a template renders with two messages and one tool whose
      --  schema has an enum, a nested list and a required list, plus a
      --  turn that called it; or the code it refused with, as text.
      function Rendered (Source : String) return String is
         Item   : Tmpl.Compiled;
         Status : E.Error_Info;
         Talk   : Conv.History;
         Asked  : Model_Runner.Tools.Calls;
         Room   : String (1 .. 8192);
         Last   : Natural;
      begin
         Tmpl.Compile (Item, Source, Status => Status);
         if E.Is_Error (Status) then
            Tmpl.Close (Item);
            return "compile: " & E.Error_Code'Image (Status.Code);
         end if;
         Conv.Open (Talk, Status => Status);
         Conv.Append (Talk, Conv.User_Role, "<tool_response>x", Status);
         Conv.Append_Asking (Talk, "Let me see.", Status);
         Model_Runner.Tools.Read_Calls
           (Asked,
            "<tool_call>{""name"": ""calc"", ""arguments"": "
            & "{""a"": 2, ""op"": ""+"", ""tags"": [""x"", ""y""]}}"
            & "</tool_call>",
            Status);
         Conv.Append_Call
           (Talk, Model_Runner.Tools.Called (Asked, 1),
            Model_Runner.Tools.Arguments (Asked, 1), Status);
         Model_Runner.Tools.Close (Asked);
         Conv.Append (Talk, Conv.Tool_Role, "5", Status);
         Tmpl.Render (Item, Talk, "<s>", "</s>", True, Room, Last, Status,
                      Tools => Defs'Access);
         Conv.Close (Talk);
         Tmpl.Close (Item);
         if E.Is_Error (Status) then
            return "render: " & E.Error_Code'Image (Status.Code)
              & (if Status.Parameter_Total > 0
                 then " " & Model_Runner.Text.To_String
                              (Status.Parameters (1).Text_Value)
                 else "");
         end if;
         return Room (1 .. Last);
      end Rendered;

      procedure Same (Source, Expected, What : String) is
         Got : constant String := Rendered (Source);
      begin
         Assert (Got = Expected,
                 What & ": " & Source & " rendered (" & Got
                 & ") where the language writes (" & Expected & ")");
      end Same;

      Status : E.Error_Info;
   begin
      Model_Runner.Tools.Read
        (Defs,
         "[{""type"": ""function"", ""function"": {""name"": ""calc"", "
         & """description"": "" \u0041\u0022\u005C "", ""parameters"": {""type"": ""object"", "
         & """properties"": {""a"": {""type"": ""integer"", "
         & """description"": ""left"", ""limit"": 2, ""enabled"": true, "
         & """nested"": {""x"": 1}, ""samples"": [1, 2.5, true, ""x"", {""k"": 1}], "
         & """numbers"": [1, 2.5, 3]}, "
         & """op"": {""type"": ""string"", "
         & """enum"": [""+"", ""-""]}, ""tags"": {""type"": ""array"", "
         & """items"": {""type"": ""string""}}}, "
         & """required"": [""a"", ""op""]}}}]",
         Status);
      Assert (E.Is_Ok (Status), "the tool definitions would not read");

      --  Text is true when it is not empty, whatever it says: a tool's "0"
      --  or a user's "false" is a turn with something in it.
      Same ("{% if '0' %}yes{% endif %}{% if 'false' %}!{% endif %}{% if '' %}no{% endif %}", "yes!",
            "a text that reads as a number or a no was taken for nothing");
      --  A counting loop's own first, last and index, not the message
      --  loop's around it or the one no loop has.
      Same ("{% for i in range(3) %}{% if not loop.first %}, {% endif %}{{ loop.index0 }}{{ i }}"
            & "{% if loop.last %}.{% endif %}{% endfor %}", "00, 11, 22.",
            "a counting loop's first, last and index were another loop's");
      --  One inside another counts as two, the outer on from where it was.
      Same ("{% for i in range(2) %}{% for j in range(3) %}{{ i }}{{ j }} {% endfor %}{% endfor %}",
            "00 01 02 10 11 12 ", "a counting loop inside another ran the outer one on from the inner");
      --  And each name the loops bind is given back as each ends: an
      --  inner loop by the outer's name left the outer's at the inner's
      --  first, and an inner name stayed bound after its loop.
      --  An inner range from the outer loop's place to a length, as
      --  Gemma4's template counts the turns after the one it is at.
      Same ("{% for i in range(2) %}{% for j in range(loop.index0 + 1, 3) %}{{ i }}{{ j }} {% endfor %}{% endfor %}",
            "01 02 12 ", "a range from the outer loop's place was refused or miscounted");
      Same ("{% set xs = [1, 2, 3] %}{% for j in range(1, xs | length) %}{{ j }}{% endfor %}",
            "12", "a range to a filtered length was refused or miscounted");
      --  And inside a loop over the turns, counting the turns after the
      --  one it is at, as Gemma4's template scans ahead.
      Same ("{% set lm = messages %}{% for message in lm %}{% for j in range(loop.index0 + 1, lm | length) %}"
            & "{{ j }}{% endfor %};{% endfor %}",
            "12;2;;", "a range inside a loop over the turns was refused or miscounted");
      Same ("{% for message in messages %}{% set c %}x{% endset %}{% for j in range(loop.index0 + 1, 3) %}"
            & "{{ j }}{% endfor %};{% endfor %}",
            "12;2;;", "a range after a set block in a loop over the turns was refused or miscounted");
      Same ("{% for i in range(2) %}{% for i in range(3) %}{% endfor %}{{ i }}{% endfor %}",
            "01", "an inner loop by the same name left the outer's name at its own first");
      Same ("{% for i in range(2) %}{% for j in range(3) %}{% endfor %}{{ j is defined }}{% endfor %}",
            "FalseFalse", "a loop's name stayed bound after it ended");
      --  A turn's calls walked from a message bound as a mapping -- a loop
      --  over a filtered list -- as from the conversation: refused once,
      --  and written as they are now.
      Same ("{% for message in messages if message.role == 'assistant' %}"
            & "{% for tool_call in message.tool_calls %}{{ loop.index }}"
            & "{{ tool_call.function.name }}{{ tool_call.function.arguments.a }}"
            & "{{ tool_call.name }}"
            & "{{ loop.last }}{% endfor %}{{ tool_call is defined }}{% endfor %}",
            "1calc2calcTrueFalse",
            "a filtered turn's calls were not walked as the turn's own");
      --  A marker written as escapes in a part's text, or in a call's
      --  arguments, is seen by the content filter as the marker it reads
      --  as: \u003c|x|> passed the filter and was <|x|> once decoded.
      declare
         function Lit (Text : String) return String is
            Cut : constant Natural := Ada.Strings.Fixed.Index (Text, "<|x|>");
         begin
            return (if Cut = 0 then Text else Text (Text'First .. Cut - 1) & "[x]" & Text (Cut + 5 .. Text'Last));
         end Lit;
         Item   : Tmpl.Compiled;
         Talk   : Conv.History;
         Room   : String (1 .. 4096);
         Last   : Natural;
      begin
         Tmpl.Compile (Item, "{% for m in messages %}{{ m.content }}|{% endfor %}", Status => Status);
         Conv.Open (Talk, Status => Status);
         Conv.Append_Parts
           (Talk, Conv.User_Role, "[{""type"": ""text"", ""text"": ""say \u003C|x|> now""}]", Status);
         Tmpl.Render (Item, Talk, "", "", False, Room, Last, Status,
                      Image_Marker => "<img>", Literal => Lit'Access);
         Assert (E.Is_Ok (Status) and then Ada.Strings.Fixed.Index (Room (1 .. Last), "[x]") > 0
                 and then Ada.Strings.Fixed.Index (Room (1 .. Last), "<|x|>") = 0,
                 "an escaped marker in a part passed the content filter: " & Room (1 .. Last));
         Conv.Close (Talk);
         Tmpl.Close (Item);
      end;

      --  A slice's ends both against the whole: from the end as well.
      Same ("{{ 'abcdef'[-3:-1] }}|{{ 'abcdef'[1:-1] }}|{{ 'abcdef'[-2:] }}", "de|bcde|ef",
            "a slice counted from the end was measured against the cut text");
      --  A cut at nothing named is refused, not cut at a marker made up.
      declare
         Got : constant String := Rendered ("{{ 'a b'.split()[0] }}");
      begin
         Assert (Got'Length >= 7 and then Got (Got'First .. Got'First + 6) in "compile" | "render:",
                 "a cut at no marker was taken: " & Got);
      end;
      --  A raw block's own markers strip as a tag's do: the raw tag's
      --  what follows it, the endraw's what comes before and after.
      Same ("{% raw %}a{{b}}{% endraw %}|{% raw -%}  x {{y}} {%- endraw %}|", "a{{b}}|x {{y}}|",
            "a raw block's text began with a stray brace or kept what its markers strip");
      --  A loop's jump out of a set block opened in it is refused, not
      --  left with the block open round after round.
      declare
         Got : constant String :=
           Rendered ("{% for i in range(2) %}{% set x %}a{% continue %}b{% endset %}{% endfor %}");
      begin
         Assert (Got'Length >= 7 and then Got (Got'First .. Got'First + 6) in "compile" | "render:",
                 "a continue out of a set block was taken: " & Got);
      end;
      --  A macro added to text runs once: its counting is seen once.
      Same ("{% set ns = namespace(n=0) %}{% macro m() %}{% set ns.n = ns.n + 1 %}{{ ns.n }}{% endmacro %}"
            & "{{ m() + '' }}", "1", "a macro added to text ran more than once");
      --  A list of lists past any a template writes is refused where it
      --  is read, not read until the stack is gone.
      declare
         Deep : constant String := "{{ " & [1 .. 24 => '['] & "1" & [1 .. 24 => ']'] & " }}";
         Got  : constant String := Rendered (Deep);
      begin
         Assert (Got'Length >= 8 and then Got (Got'First .. Got'First + 6) in "compile" | "render:",
                 "a list nested twenty-four deep was not refused: " & Got);
      end;
      --  The deepest a template may nest -- groups, lists, conditions --
      --  compiled within a stack of two megabytes: a level of a recursion
      --  is a small frame, not a list's room of a megabyte, so the bound on
      --  the levels is reached long before the stack is. And past the
      --  bound, refused: a list too deep in a group was read again as a
      --  condition, and printed True.
      declare
         use Ada.Strings.Unbounded;

         function Times (Count : Natural; Text : String) return String
         is (if Count = 0 then "" else Text & Times (Count - 1, Text));

         type Pair is record
            Source, Wanted : Unbounded_String;
         end record;

         function P (Source, Wanted : String) return Pair
         is (To_Unbounded_String (Source), To_Unbounded_String (Wanted));

         Refused : constant String := "compile: TEMPLATE_NESTING_TOO_DEEP";
         Cases   : constant array (1 .. 6) of Pair :=
           [P ("{{ " & Times (8, "[") & "1" & Times (8, "]") & " }}", Times (8, "[") & "1" & Times (8, "]")),
            P ("{{ " & Times (15, "(") & "1" & Times (15, ")") & " }}", "1"),
            P ("{% if " & Times (15, "(") & "1 == 1" & Times (15, ")") & " %}y{% endif %}", "y"),
            P ("{{ " & Times (6, "(") & "[[(1 if 2 else 3)]]" & Times (6, ")") & " }}", "[[1]]"),
            P ("{{ " & Times (7, "(") & "[[1]]" & Times (7, ")") & " }}", Refused),
            P ("{{ " & Times (17, "(") & "1" & Times (17, ")") & " }}", Refused)];
         Said : array (Cases'Range) of Unbounded_String;
      begin
         declare
            task Small_Stack with Storage_Size => 2 * 1024 * 1024;
            task body Small_Stack is
            begin
               for Index in Cases'Range loop
                  begin
                     Said (Index) := To_Unbounded_String (Rendered (To_String (Cases (Index).Source)));
                  exception
                     when Failure : others =>
                        Said (Index) := To_Unbounded_String ("raised " & Ada.Exceptions.Exception_Name (Failure));
                  end;
               end loop;
            end Small_Stack;
         begin
            null;
         end;
         for Index in Cases'Range loop
            Assert (Said (Index) = Cases (Index).Wanted,
                    To_String (Cases (Index).Source) & " gave " & To_String (Said (Index)) & ", not "
                    & To_String (Cases (Index).Wanted));
         end loop;
      end;
      --  Nothing however often is nothing, at once; a width past any a
      --  template means is held to one, not put on the stack.
      Same ("[{{ '' * 999999999999999 }}][{{ ''|indent(2000000000) }}]", "[][]",
            "an empty text repeated, or indented, past any bound did not come back empty");

      --  A list written out is a value: walked, measured, indexed, asked
      --  whether it holds something, and printed as Python prints one.
      Same ("{% set l = ['a', 'b'] %}{{ l }}", "['a', 'b']",
            "a list literal printed");
      Same ("{% set l = [] %}{{ l | length }}", "0", "an empty list");
      Same ("{% set l = [3, 1, 2] %}{{ l | min }}", "1", "min of a list");
      Same ("{% set l = ['a', 'b'] %}{% for x in l %}<{{ x }}>{% endfor %}",
            "<a><b>", "a list literal walked");
      Same ("{% set l = ['a', 'b'] %}{{ l[1] }}{{ l[1 - 1] }}", "ba",
            "a list indexed by a number and by a sum");
      Same ("{% set l = ['a', 'b'] %}{% if 'b' in l %}y{% endif %}"
            & "{% if 'c' not in l %}n{% endif %}", "yn",
            "in and not in on a list");
      Same ("{% set l = [1, 2] %}{% if l is iterable %}i{% endif %}"
            & "{% if l is not mapping %}m{% endif %}"
            & "{% if 'x' is iterable %}t{% endif %}", "imt",
            "is iterable and is mapping on a list and on text");

      --  A tool's schema is a mapping: members by path, walked two names
      --  at a time with items, asked whether they are there, written
      --  with tojson.
      Same ("{% for t in tools %}{{ t.function.name }}"
            & "{{ t.function.parameters.properties.a.type }}{% endfor %}",
            "calcinteger", "members along a path");
      Same ("{% for t in tools %}{% for k, v in "
            & "t.function.parameters.properties | items %}{{ k }}="
            & "{{ v.type }};{% endfor %}{% endfor %}",
            "a=integer;op=string;tags=array;", "a mapping walked with items");
      Same ("{% for t in tools %}{% for k in "
            & "t.function.parameters.properties %}{{ k }}{% endfor %}"
            & "{% endfor %}", "aoptags", "a mapping walked yields its keys");
      Same ("{% for t in tools %}{% set p = t.function.parameters %}"
            & "{% if p is mapping %}m{% endif %}"
            & "{% if p.required is defined %}r{% endif %}"
            & "{% if p.nothing is defined %}!{% endif %}"
            & "{{ p.required | length }}{% endfor %}", "mr2",
            "a mapping asked about and assigned by value");
      Same ("{% for t in tools %}{% for e in "
            & "t.function.parameters.properties.op.enum %}`{{ e }}`"
            & "{% endfor %}{{ t.function.parameters.properties.tags.items "
            & "| tojson }}{% endfor %}",
            "`+``-`{""type"": ""string""}",
            "a list inside a schema walked and a member written as JSON");
      Same ("{% for t in tools %}{{ t.function.description | trim }}"
            & "{{ t.function.parameters.properties.a.type | string }}"
            & "{% endfor %}", "A""\integer", "filters on schema members and escaped JSON strings");
      Same
        ("{% for t in tools %}{% set p = t.function.parameters.properties.a %}"
         & "{{ p.limit is number }}{{ p.limit is integer }}{{ p.limit is even }}"
         & "{{ p.enabled is boolean }}{{ p.enabled is true }}"
         & "{{ p.nested is mapping }}{{ p.nested is iterable }}"
         & "{{ p.type is string }}{{ p.type is lower }}"
         & "{{ p.limit is gt(1) }}{{ p.limit is le(2) }}{% endfor %}",
         "TrueTrueTrueTrueTrueTrueTrueTrueTrueTrueTrue",
         "JSON-backed schema values pass their value-kind and comparison tests");
      Same
        ("{% for t in tools %}{% set s = t.function.parameters.properties.a.samples %}"
         & "{{ s | select('number') | list | tojson }}|"
         & "{{ s | select('boolean') | list | tojson }}|"
         & "{{ s | select('mapping') | list | tojson }}|"
         & "{{ s | select('integer') | list | tojson }}|"
         & "{{ s | select('float') | list | tojson }}|"
         & "{{ s | select('odd') | list | tojson }}|"
         & "{{ s | select('divisibleby', 1) | list | tojson }}|"
         & "{{ t.function.parameters.properties.a.numbers | select('ge', 2) | list | tojson }}{% endfor %}",
         "[1, 2.5, true]|[true]|[{""k"": 1}]|[1]|[2.5]|[1]|[1]|[2.5, 3]",
         "select tests retain JSON-backed scalar kinds");
      Same ("{% for t in tools %}{% if t.function is defined %}"
            & "{% set t = t.function %}{% endif %}{{ t.name }}{% endfor %}",
            "calc", "a loop's name rebound to its own member");

      --  A turn's calls and their arguments walked the same way, and the
      --  loop's neighbours read through loop.previtem and loop.nextitem.
      Same ("{% for message in messages %}{% if message.tool_calls is "
            & "defined and message.tool_calls is iterable %}"
            & "{% for c in message.tool_calls %}{{ c.name }}("
            & "{% for k, v in c.arguments | items %}{{ k }}={{ v }},"
            & "{% endfor %}){% endfor %}{% endif %}{% endfor %}",
            "calc(a=2,op=+,tags=['x', 'y'],)",
            "a call's arguments walked and written");
      Same ("{% for message in messages %}{% if message.role == 'tool' %}"
            & "{% if loop.previtem and loop.previtem.role != 'tool' %}"
            & "[{% endif %}{{ message.content }}"
            & "{% if loop.last or loop.nextitem.role != 'tool' %}]"
            & "{% endif %}{% endif %}{% endfor %}", "[5]",
            "the neighbours of a loop's item");
      Same ("{% for message in messages[::-1] %}{{ message.role[0] }}"
            & "{% endfor %}", "tau", "the conversation walked backwards");
      Same ("{% for m in messages %}{{ loop.index }}{% for n in messages %}"
            & "{{ loop.index }}{% endfor %}{% endfor %}",
            "112321233123", "a loop inside a loop, each with its own count");

      --  Text methods with variables, and the string methods a template
      --  takes a reply apart with.
      Same ("{% set m = '<tool_response>' %}{% if messages[0].content"
            & ".startswith(m) %}s{% endif %}{% if not messages[0].content"
            & ".endswith('x') %}!{% endif %}", "s",
            "startswith and endswith with a variable");
      Same ("{% set d = 'A' %}{{ 'a-a'.replace('a', d) }}"
            & "{{ 'b'.replace('b', 'c' ~ 'd') }}", "A-Acd",
            "replace with a variable and an expression");
      Same ("{% set parts = 'a<s>b<s>c'.split('<s>') %}{{ parts[0] }}"
            & "{{ parts | length }}{{ parts[-1] }}", "a3c",
            "a cut kept whole, indexed and measured");

      --  A name assigned inside a loop's body is the body's own and the
      --  name outside is untouched, as the language scopes it; a
      --  namespace's field is what a loop assigns for after.
      Same ("{% set x = 'o' %}{% for m in messages %}{% set x = 'i' %}"
            & "{% endfor %}{{ x }}", "o", "a set in a loop does not leak");
      Same ("{% set ns = namespace(x='o') %}{% for m in messages %}"
            & "{% set ns.x = 'i' %}{% endfor %}{{ ns.x }}", "i",
            "a namespace field set in a loop is kept");
      Same ("{% for m in messages %}{% set x %}{{ m.role }}{% endset %}"
            & "{{ x }}{% endfor %}[{% if x is defined %}!{% endif %}]",
            "userassistanttool[]",
            "a block set inside a loop");

      --  A tag closed with -%} strips what follows it, in a macro as
      --  anywhere else.
      Same ("{% if true -%}   x{% endif %}", "x", "-%} strips the text after");
      Same ("{% macro m(l) %}{% for i in l -%}  <{{ i }}>{% endfor -%}"
            & " {% endmacro %}{{ m(['a', 'b']) }}", "<a><b>",
            "a list passed to a macro and -%} inside it");

      --  A comparison or test is a value: printed as Python prints a
      --  truth, assigned, compared with another, and true and false and
      --  none print as Python prints them.
      Same ("[{{ 1 == 1 }}][{{ nothing is defined }}][{{ true }}]"
            & "[{{ false }}][{{ none }}][{{ 'ab'.startswith('a') }}]",
            "[True][False][True][False][None][True]",
            "truths printed as Python prints them");
      Same ("{% set ok = 1 == 2 %}{% if ok %}T{% else %}F{% endif %}"
            & "{{ ok }}{{ ok | tojson }}", "FFalsefalse",
            "a comparison assigned and read back");
      Same ("{% if (1 == 1) != (2 == 3) %}y{% endif %}"
            & "{% if (1 == 1) == (2 == 3) %}n{% endif %}"
            & "{% if not (1 == 2) and (3 == 3) %}z{% endif %}", "yz",
            "two bracketed conditions compared");
      Same
        ("{% if 1 < 2 <= 2 < 3 %}a{% endif %}"
         & "{% if 1 < 3 < 2 %}x{% else %}b{% endif %}"
         & "{% if 1 != 2 == 2 %}c{% endif %}"
         & "{% if 1 < 2 in [1, 2, 3] %}d{% endif %}",
         "abcd", "comparisons chained as one conjunction");

      --  A choice written inside an expression, which is how Gemma's
      --  template puts a system message in front of the first turn only.
      Same ("{% for m in messages %}{{ m.role + ('!' if loop.first else '') }}"
            & "{% endfor %}", "user!assistanttool",
            "a choice inside a sum");
      Same ("{% set p = 'x' %}{{ (p if false) }}[{{ (p if true) }}]", "[x]",
            "a choice without an else");

      --  A set choice chained through its else, as LFM3's template
      --  picks a turn's thinking from one of three fields.
      Same ("{% for n in [1, 2, 3] %}{% set w = 'a' if n == 1 else 'b'"
            & " if n == 2 else 'c' %}{{ w }}{% endfor %}", "abc",
            "a set choice chained through its else");

      --  Positions and members chained after a term, however it began.
      Same ("{% set l = [['b', 'c'], 'd'] %}{{ l[0][1] }}{{ l[1][0] }}"
            & "{{ messages[0].role[0] }}{{ messages[0]['content'][0] }}"
            & "{{ 'a|b'.split('|')[1].upper() }}"
            & "{% for t in tools %}{{ t.function.parameters.properties"
            & ".op.enum[1] }}{{ t['function'].name }}{% endfor %}",
            "cdu<B-calc", "an index after an index, a path or a cut");

      --  A macro's body reads the names outside it and keeps its own
      --  assignments to itself, as the language scopes it.
      Same ("{% set x = 'o' %}{% macro m() %}{{ x }}{% set x = 'i' %}"
            & "{{ x }}{% endmacro %}{{ m() }}{{ x }}", "oio",
            "a macro reads outer names and its sets stay inside");

      --  A number is a number: written, counted, measured, read out of a
      --  schema or assigned, it adds where text runs together, and it is
      --  not the text of itself.
      Same ("{% set i = 1 %}{{ i + 1 }}{% set j = i %}{{ j + i }}"
            & "{% set t = '1' %}{{ t + '1' }}{{ t ~ i }}"
            & "{% if i == '1' %}!{% endif %}{% if i == 1 %}y{% endif %}"
            & "{% if t == '1' %}z{% endif %}"
            & "{% if i is number and t is not number %}n{% endif %}"
            & "{% if i is string %}!{% endif %}{% if (i | string) is string %}s"
            & "{% endif %}{{ messages | length + 1 }}{{ '7' | int + 1 }}",
            "221111yzns48", "numbers kept apart from text");
      Same ("{% for t in tools %}{{ t.function.parameters.properties.a"
            & ".minimum + 1 }}{% endfor %}{% set l = [1, 2] %}{{ l[0] + l[1] }}"
            & "{% for i in range(2) %}{{ i + 10 }}{% endfor %}"
            & "{% for m in messages %}{{ loop.index + 100 }}{% endfor %}",
            "131011101102103", "numbers read out, counted and looped");
      Same ("{% set i = 1 %}{% set i = 'a' %}{{ i + '1' }}", "a1",
            "a name reassigned text runs together");
      Same ("{% set a, b, c = [1, 2, 3] %}{{ a }}{{ b }}{{ c }}",
            "123", "a tuple assignment unpacked a list");
      Same ("{{ 'a-b-c'.replace('-', '+', 1) }}|"
            & "{{ 'a-b-c'.replace('-', '+', 0) }}|"
            & "{{ 'a-b-c'.rsplit('-', 1)[0] }}|"
            & "{{ 'a-b-c'.rsplit('-', 1)[1] }}",
            "a+b-c|a-b-c|a-b|c",
            "counted replacement and a right split");
      Same ("{{ 'abcdef'[::2] }}|{{ 'abcdef'[::-1] }}|"
            & "{{ [0,1,2,3,4][1:5:2] | join }}",
            "ace|fedcba|13", "slices with positive and negative steps");
      Same ("{% macro m() %}x{% endmacro %}"
            & "{% if m is callable %}c{% endif %}"
            & "{% if ('<b>' | safe) is escaped %}e{% endif %}"
            & "{% if 'plain' is not escaped %}p{% endif %}",
            "cep", "callable and escaped value tests");
      Same ("{{ '<{name}|{count}|{0}>'.format('x', name='ada', count=3) }}",
            "<ada|3|x>", "named and positional str.format fields");

      --  The list filters, on lists written out and on the conversation,
      --  a mapping written out with its methods, break and continue,
      --  loop.length and loop.revindex, a filter block, and a call block
      --  with caller(). Every one of these is crossed against jinja2.
      Same ("{% set l = ['b', 'a', 'c', 'a'] %}{{ l | join(', ') }}|"
            & "{{ l | sort | join }}|{{ l | sort(reverse=True) | join }}|"
            & "{{ l | unique | join }}|{{ [3, 1, 2] | sort | join('-') }}|"
            & "{{ l | select('equalto', 'a') | list | length }}|"
            & "{{ l | reject('equalto', 'a') | join }}|"
            & "{{ 'abc' | list | join('.') }}|"
            & "{{ ['B', 'a', 'C'] | sort | join }}"
            & "{{ ['B', 'a', 'C'] | sort(case_sensitive=True) | join }}",
            "b, a, c, a|aabc|cbaa|bac|1-2-3|2|bc|a.b.c|aBCBCa",
            "the list filters on a list written out");
      Same ("{{ messages | map(attribute='role') | join(',') }}|"
            & "{{ messages | selectattr('role', 'equalto', 'user')"
            & " | map(attribute='content') | join('+') }}|"
            & "{{ messages | rejectattr('role', 'equalto', 'user') | list"
            & " | length }}|{{ (messages | first).role }}|"
            & "{{ (messages | last)['role'] }}|"
            & "{{ messages | selectattr('role', 'in', ['user', 'tool'])"
            & " | list | length }}|{{ messages | last | tojson }}",
            "user,assistant,tool|<tool_response>x|2|user|tool|2|"
            & "{""role"": ""tool"", ""content"": ""5""}",
            "the list filters on the conversation");
      --  The numerical and collection filters that carried templates use
      --  less often still follow Jinja's value, ordering and fill rules.
      --  Keep several arms in each expression so their integer/real and
      --  scalar/mapping paths are checked together.
      Same
        ("{{ 2.26 | round(1, 'ceil') }}|{{ 2.24 | round(1, 'floor') }}|"
         & "{{ 2.25 | round(1) }}|{{ 2 | round }}|"
         & "{{ -7 | abs }}|{{ -2.5 | abs }}",
         "2.3|2.2|2.2|2|7|2.5",
         "round and abs preserve their numerical kinds and methods");
      Same
        ("{{ [1, 2, 3] | sum }}|{{ [1, 2] | sum(start=0.5) }}|"
         & "{{ [{'n': 2}, {'n': 3}] | sum(attribute='n', start=10) }}|"
         & "{{ ([{'n': 2}, {'n': 1}] | min(attribute='n')).n }}",
         "6|3.5|15|1",
         "sum and keyed min use their starts and members");
      Same
        ("{{ 'a b/c' | urlencode }}|"
         & "{{ {'a': 'hello world', 'b': '/'} | urlencode }}",
         "a%20b/c|a=hello+world&b=%2F",
         "URL encoding distinguishes text from mappings");
      Same
        ("{{ [1, 2, 3, 4, 5] | batch(2) | list | tojson }}|"
         & "{{ [1, 2, 3] | batch(2, 0) | list | tojson }}|"
         & "{{ [1, 2, 3, 4, 5] | slice(3) | list | tojson }}|"
         & "{{ [1, 2, 3, 4, 5] | slice(3, 0) | list | tojson }}",
         "[[1, 2], [3, 4], [5]]|[[1, 2], [3, 0]]|"
         & "[[1, 2], [3, 4], [5]]|[[1, 2], [3, 4], [5, 0]]",
         "batch and slice keep their order and fill only short groups");
      Same
        ("{% for g in [{'kind': 'b', 'v': 1}, {'kind': 'a', 'v': 2},"
         & " {'kind': 'b', 'v': 3}] | groupby('kind') %}"
         & "{{ g.grouper }}={{ g.list | map(attribute='v') | join(',') }};"
         & "{% endfor %}",
         "a=2;b=1,3;",
         "groupby sorts its keys and preserves each group's members");
      Same ("{% set d = {'a': 1, 'b': 'x', 'c': [1, 2], 'd': {'e': true}} %}"
            & "{{ d }}|{{ d | tojson }}|{{ d.a + 1 }}|{{ d.keys() | join(',') }}"
            & "|{{ d.values() | length }}|{{ d.get('b') }}{{ d.get('z', 'n') }}"
            & "|{% for k, v in d | dictsort %}{{ k }};{% endfor %}"
            & "|{% for k, v in {'z': 1, 'a': 2} | dictsort(by='value',"
            & " reverse=True) %}{{ k }}{% endfor %}"
            & "|{% for a, b in [[1, 2], [3, 4]] %}{{ a + b }}{% endfor %}",
            "{'a': 1, 'b': 'x', 'c': [1, 2], 'd': {'e': True}}|"
            & "{""a"": 1, ""b"": ""x"", ""c"": [1, 2], ""d"": {""e"": true}}"
            & "|2|a,b,c,d|4|xn|a;b;c;d;|az|37",
            "a mapping written out, its methods and pairs unpacked");
      Same ("{% for i in range(5) %}{% if i == 1 %}{% continue %}{% endif %}"
            & "{% if i == 3 %}{% break %}{% endif %}{{ i }}{% endfor %}|"
            & "{% for m in messages %}{{ loop.length }}{{ loop.revindex }}"
            & "{{ loop.revindex0 }}{% endfor %}|"
            & "{% for i in range(2, 9, 3) %}{{ loop.revindex }}{% endfor %}|"
            & "{% filter upper %}ab{{ 'c' }}{% endfilter %}",
            "02|332321310|321|ABC",
            "break, continue, loop.length, loop.revindex and a filter block");
      Same ("{% macro box(t) %}<{{ t }}>{{ caller() }}</{{ t }}>{% endmacro %}"
            & "{% call box('b') %}in {{ 1 + 1 }}{% endcall %}"
            & "{% call box('x') %}{% call box('n') %}deep{% endcall %}"
            & "{% endcall %}", "<b>in 2</b><x><n>deep</n></x>",
            "a call block and caller(), nested");
      Same ("{{ 'a\nb\n\nc' | indent(2) }}|{{ 'ab' | indent(1, first=True) }}"
            & "|{{ 'a|b'.split('|')[1].upper() }}{{ 'Ab'.lower() }}"
            & "|{% set l = ['a', none, true] %}{{ l | reject('none')"
            & " | join(',') }}|{{ True }}{{ None }}",
            "a" & Character'Val (10) & "  b" & Character'Val (10)
            & Character'Val (10) & "  c| ab|Bab|a,True|TrueNone",
            "indent, the case methods, null read out, capitalised words");

      --  The text filters that shape output, with blocks, raw blocks and
      --  do statements that grow a list or a mapping in place -- each
      --  crossed against jinja2 by `tests cross --expressions`.
      Same ("{{ 'ab' | center(5) }}|{{ 'hello world foo' | truncate(9) }}|"
            & "{{ 'Hello world this is a test' | wordwrap(10) }}|"
            & "{{ '%s is %d and %.2f %%' | format('x', 3, 1.5) }}|"
            & "{{ '<b>hi</b> <i>there</i>  x' | striptags }}|{{ 'x' | pprint }}"
            & "|{{ 'abc' | reverse }}{{ [1, 2, 3] | reverse | list | tojson }}"
            & "|{{ [1, 5, 3] | max }}{{ [{'n': 2}, {'n': 5}] | max(attribute='n') }}",
            "  ab |hello...|Hello" & Character'Val (10) & "world this"
            & Character'Val (10) & "is a test|x is 3 and 1.50 %|hi there x"
            & "|'x'|cba[3, 2, 1]|5{'n': 5}",
            "the text filters that shape output");
      Same ("{% with a = 1, b = 'x' %}{{ a }}{{ b }}{% set a = 2 %}{{ a }}"
            & "{% endwith %}[{% if a is defined %}!{% endif %}]"
            & "{% set a = 9 %}{% with a = 1 %}{{ a }}{% endwith %}{{ a }}"
            & "|{% raw %}{{ not rendered }} {% if %}{% endraw %}"
            & "|{% set l = [] %}{% do l.append(1) %}{% do l.extend([2, 3]) %}"
            & "{{ l }}{% set d = {'a': 1} %}{% do d.update({'b': 2}) %}{{ d }}"
            & "{% do 1 + 1 %}|{% set ns = namespace(items=[]) %}"
            & "{% for m in messages %}{% do ns.items.append(m.role) %}"
            & "{% endfor %}{{ ns.items | join(',') }}",
            "1x2[]19|{{ not rendered }} {% if %}|[1, 2, 3]{'a': 1, 'b': 2}"
            & "|user,assistant,tool",
            "with, raw and do");

      --  Lists joined by '+' are one list: how MiniCPM-V 4.6's template
      --  gathers a message's parts before it joins them.
      Same ("{% set ns = namespace(parts=[]) %}"
            & "{% set ns.parts = ns.parts + ['a'] %}"
            & "{% set ns.parts = ns.parts + ['b', 'c'] + [] %}"
            & "{{ ns.parts | join('-') }}|{{ ns.parts | length }}",
            "a-b-c|3",
            "lists joined by plus");

      --  A loop over a name never assigned is refused as the output
      --  refuses it, and a field a turn has not got is nothing.
      Same ("{% for x in nothing %}x{% endfor %}",
            "render: TEMPLATE_UNKNOWN_VARIABLE nothing",
            "a loop over a name never assigned");
      Same ("{{ messages[0].nothing }}[{% if messages[0].nothing is defined %}"
            & "!{% endif %}]", "[]", "a field a turn has not got");

      Model_Runner.Tools.Close (Defs);
   end Values_Render_As_The_Language_Would;

   --  The carried qwen3-coder, minicpm and gemma formats are the same
   --  bytes as the models' own templates, and the engine can say so
   --  itself now that it renders all three: each format and the model's
   --  own file, read from fixtures, rendered on the same conversations
   --  and compared byte for byte. The model's own file is what jinja2
   --  was crossed against, so this is the crossing kept in the suite.
   --  Whether a write's own partial (Partials.Beside) is left beside Path.
   function Partial_Left (Path : String) return Boolean is
      Search : Ada.Directories.Search_Type;
      Found  : Boolean;
   begin
      Ada.Directories.Start_Search
        (Search, Ada.Directories.Containing_Directory (Path),
         Ada.Directories.Simple_Name (Path) & "*.partial");
      Found := Ada.Directories.More_Entries (Search);
      Ada.Directories.End_Search (Search);
      return Found;
   end Partial_Left;

   --  gpt-oss's reasoning effort answered by the thinking choice: low for
   --  --no-think, high for --think, and its own medium where nothing was
   --  said.
   procedure Reasoning_Effort_Follows_The_Thinking_Choice
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Held   : Ada.Streams.Stream_IO.File_Type;
      Item   : Tmpl.Compiled;
      Talk   : Conv.History;
      Status : E.Error_Info;

      function Rendered
        (Choice : Tmpl.Thinking_Choice; Level : Tmpl.Reasoning_Effort := Tmpl.Effort_Unstated) return String
      is
         Room : String (1 .. 16_384);
         Used : Natural;
         St   : E.Error_Info;
      begin
         Tmpl.Render (Item, Talk, "", "", True, Room, Used, St,
                      Thinking => Choice, Effort => Level);
         Assert (E.Is_Ok (St), "gpt-oss's template did not render");
         return Room (1 .. Used);
      end Rendered;

      function Has (Whole, Part : String) return Boolean
      is (Ada.Strings.Fixed.Index (Whole, Part) > 0);
   begin
      Ada.Streams.Stream_IO.Open
        (Held, Ada.Streams.Stream_IO.In_File, "fixtures/gpt-oss-own.jinja");
      declare
         Source : String
           (1 .. Natural (Ada.Streams.Stream_IO.Size (Held)));
      begin
         String'Read (Ada.Streams.Stream_IO.Stream (Held), Source);
         Ada.Streams.Stream_IO.Close (Held);
         Tmpl.Compile (Item, Source, Status => Status);
      end;
      Assert (E.Is_Ok (Status), "gpt-oss's template did not compile");

      Conv.Open (Talk, Status => Status);
      Conv.Append (Talk, Conv.User_Role, "hi", Status);

      Assert (Has (Rendered (Tmpl.Thinking_Unstated), "Reasoning: medium"),
              "a caller who said nothing did not get the model's own effort");
      Assert (Has (Rendered (Tmpl.Thinking_Off), "Reasoning: low"),
              "thinking off did not ask for low effort");
      Assert (Has (Rendered (Tmpl.Thinking_On), "Reasoning: high"),
              "thinking on did not ask for high effort");

      --  A level named is the level given, whatever the thinking choice.
      Assert (Has (Rendered (Tmpl.Thinking_Unstated, Tmpl.Effort_Medium), "Reasoning: medium")
              and then Has (Rendered (Tmpl.Thinking_On, Tmpl.Effort_Low), "Reasoning: low")
              and then Has (Rendered (Tmpl.Thinking_Off, Tmpl.Effort_High), "Reasoning: high"),
              "a reasoning level named was not the one rendered");

      --  What it reads is what it is said to take: a level.
      Assert (Tmpl.Controls_Of (Item).Known and then Tmpl.Controls_Of (Item).Effort,
              "gpt-oss's template was not said to take a reasoning level");

      Conv.Close (Talk);
      Tmpl.Close (Item);

      --  A template that lists its own levels is given them as it spells
      --  them: Swift-1.5-Qwen3.8 takes xhigh, medium and low, and refused
      --  the high it was given -- the run failed before its first word.
      declare
         Listed : Tmpl.Compiled;
         Says   : Conv.History;

         function Level (Choice : Tmpl.Thinking_Choice; Asked : Tmpl.Reasoning_Effort) return String is
            Room : String (1 .. 256);
            Used : Natural;
            St   : E.Error_Info;
         begin
            Tmpl.Render (Listed, Says, "", "", True, Room, Used, St, Thinking => Choice, Effort => Asked);
            return (if E.Is_Ok (St) then Room (1 .. Used) else "refused");
         end Level;
      begin
         Tmpl.Compile
           (Listed, "{%- set e = reasoning_effort|default('xhigh') %}"
                    & "{%- if e not in ('xhigh', 'medium', 'low') %}{{ raise_exception('no') }}{% endif %}"
                    & "{{ e }}",
            Status => Status);
         Assert (E.Is_Ok (Status), "a template listing its levels did not compile");
         Conv.Open (Says, Status => Status);
         Conv.Append (Says, Conv.User_Role, "hi", Status);
         Assert (Level (Tmpl.Thinking_Unstated, Tmpl.Effort_High) = "xhigh"
                 and then Level (Tmpl.Thinking_On, Tmpl.Effort_Unstated) = "xhigh"
                 and then Level (Tmpl.Thinking_Unstated, Tmpl.Effort_Medium) = "medium"
                 and then Level (Tmpl.Thinking_Unstated, Tmpl.Effort_Minimal) = "low"
                 and then Tmpl.Effort_Word (Listed, Tmpl.Effort_High) = "xhigh",
                 "a template listing xhigh, medium and low was given a level it does not take: "
                 & Level (Tmpl.Thinking_Unstated, Tmpl.Effort_High));
         --  And its refusal, a message it works out, is said in its words.
         declare
            Built : Tmpl.Compiled;
            Room  : String (1 .. 256);
            Used  : Natural;
            St    : E.Error_Info;
         begin
            Tmpl.Compile
              (Built, "{%- set e = reasoning_effort|default('xhigh') %}"
                      & "{%- if e not in ('xhigh', 'low') %}"
                      & "{{ raise_exception('Unexpected effort ' ~ e ~ '. Use xhigh or low.') }}{% endif %}{{ e }}",
               Status => Status);
            Assert (E.Is_Ok (Status), "a refusal worked out did not compile: " & E.Error_Code'Image (Status.Code));
            Tmpl.Render (Built, Says, "", "", True, Room, Used, St, Effort => Tmpl.Effort_Medium);
            Assert (E."=" (St.Code, E.Template_Refused)
                    and then E.Text_Of (St, "construct") = "Unexpected effort medium. Use xhigh or low.",
                    "a refusal worked out was not said in its words: " & E.Error_Code'Image (St.Code) & " "
                    & E.Text_Of (St, "construct"));
            Tmpl.Close (Built);
         end;
         Conv.Close (Says);
         Tmpl.Close (Listed);
      end;

      --  A template that reads only whether to think, and one that reads
      --  neither, by what they ask after -- not by a model's name.
      declare
         use type Tmpl.Reasoning_Controls;
         Thinking : Tmpl.Compiled;
         Plain    : Tmpl.Compiled;
         Unmade   : Tmpl.Compiled;
      begin
         Tmpl.Compile
           (Thinking, "{% if enable_thinking is defined and not enable_thinking %}off{% endif %}{{ 'x' }}",
            Status => Status);
         Assert (E.Is_Ok (Status) and then Tmpl.Controls_Of (Thinking) = (Known => True, Thinking => True,
                                                                           Effort => False),
                 "a template reading enable_thinking was not said to take whether to think");
         Tmpl.Compile (Plain, "{{ 'x' }}", Status => Status);
         Assert (E.Is_Ok (Status) and then Tmpl.Controls_Of (Plain) = (Known => True, others => False),
                 "a template reading no control was said to take one");
         Assert (not Tmpl.Controls_Of (Unmade).Known, "a template not compiled was said to be known");
         Tmpl.Close (Thinking);
         Tmpl.Close (Plain);
      end;
   end Reasoning_Effort_Follows_The_Thinking_Choice;

   procedure Carried_Formats_Match_The_Models_Own_Templates
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Defs : aliased Model_Runner.Tools.Definitions;

      --  A file's bytes, every one: what a record of renderings is read
      --  as, where a line break at the end is a byte like any other.
      function Raw_File_Text (Path : String) return String is
         Held : Ada.Streams.Stream_IO.File_Type;
      begin
         Ada.Streams.Stream_IO.Open
           (Held, Ada.Streams.Stream_IO.In_File, Path);
         declare
            Size : constant Natural :=
              Natural (Ada.Streams.Stream_IO.Size (Held));
            Room : String (1 .. Size);
         begin
            String'Read (Ada.Streams.Stream_IO.Stream (Held), Room);
            Ada.Streams.Stream_IO.Close (Held);
            return Room;
         end;
      end Raw_File_Text;

      --  A template file's text, less the line break a file ends with
      --  and a template written as one line does not.
      function File_Text (Path : String) return String is
         Whole : constant String := Raw_File_Text (Path);
      begin
         if Whole'Length > 0 and then Whole (Whole'Last) = Character'Val (10)
         then
            return Whole (Whole'First .. Whole'Last - 1);
         end if;
         return Whole;
      end File_Text;

      --  The published templates with no carried format beside them.
      type File_Name is access constant String;
      Published : constant array (1 .. 2) of File_Name :=
        [new String'("fixtures/gpt-oss-own.jinja"),
         new String'("fixtures/qwen36-own.jinja")];

      --  Every template with jinja2's renderings recorded beside it.
      type Recording is record
         Template    : File_Name;
         Record_File : File_Name;
      end record;
      Recorded : constant array (1 .. 5) of Recording :=
        [(new String'("fixtures/qwen3-coder-own.jinja"),
          new String'("fixtures/qwen3-coder-own.render")),
         (new String'("fixtures/minicpm-own.jinja"),
          new String'("fixtures/minicpm-own.render")),
         (new String'("fixtures/gemma3-own.jinja"),
          new String'("fixtures/gemma3-own.render")),
         (new String'("fixtures/qwen36-own.jinja"),
          new String'("fixtures/qwen36-own.render")),
         (new String'("fixtures/gpt-oss-own.jinja"),
          new String'("fixtures/gpt-oss-own.render"))];

      --  One conversation, built the same way for both templates.
      type Shape is
        (Plain, With_System, Tools_No_System, Tools_With_System,
         Call_With_Text, Call_Without_Text, Two_Calls, Reply_No_Prompt,
         Reasoning, Nested_Arguments, Wrapped_User, Two_Systems, Developer,
         Parts_Content, Reply_Parts, Tool_Parts);

      procedure Build (Talk : in out Conv.History; Which : Shape) is
         Asked  : Model_Runner.Tools.Calls;
         Status : E.Error_Info;
      begin
         Conv.Open (Talk, Status => Status);
         case Which is
            when Plain =>
               Conv.Append (Talk, Conv.User_Role, "hi", Status);
            when With_System =>
               Conv.Set_System (Talk, "Be brief.", Status);
               Conv.Append (Talk, Conv.User_Role, "hi", Status);
            when Tools_With_System =>
               Conv.Set_System (Talk, "Be brief.", Status);
               Conv.Append (Talk, Conv.User_Role, "add", Status);
            when Tools_No_System =>
               Conv.Append (Talk, Conv.User_Role, "add 2 and 3", Status);
            when Call_With_Text | Call_Without_Text =>
               --  The two call turns `tests cross` hands jinja2, to the
               --  byte: one with text before the call and two answers
               --  and a question after it, one with neither.
               Conv.Append (Talk, Conv.User_Role, "add", Status);
               Conv.Append_Asking
                 (Talk, (if Which = Call_With_Text
                         then "  Let me compute.  " else ""), Status);
               Model_Runner.Tools.Read_Calls
                 (Asked,
                  (if Which = Call_With_Text
                   then "<tool_call>{""name"": ""calc"", ""arguments"": "
                        & "{""a"": 2, ""op"": ""+"", ""b"": 3}}</tool_call>"
                   else "<tool_call>{""name"": ""calc"", ""arguments"": "
                        & "{""a"": 2, ""op"": ""*"", ""b"": 3, ""exact"": true}}"
                        & "</tool_call>"),
                  Status);
               Conv.Append_Call
                 (Talk, Model_Runner.Tools.Called (Asked, 1),
                  Model_Runner.Tools.Arguments (Asked, 1), Status);
               Model_Runner.Tools.Close (Asked);
               if Which = Call_With_Text then
                  Conv.Append (Talk, Conv.Tool_Role, "5", Status);
                  Conv.Append (Talk, Conv.Tool_Role, "5 again", Status);
                  Conv.Append (Talk, Conv.User_Role, "thanks", Status);
               else
                  Conv.Append (Talk, Conv.Tool_Role, "6", Status);
               end if;
            when Two_Calls =>
               Conv.Append (Talk, Conv.User_Role, "add", Status);
               Conv.Append_Asking (Talk, "", Status);
               Model_Runner.Tools.Read_Calls
                 (Asked,
                  "<tool_call>{""name"": ""calc"", ""arguments"": "
                  & "{""a"": 1, ""op"": ""+"", ""b"": 1}}</tool_call>"
                  & "<tool_call>{""name"": ""weather"", ""arguments"": "
                  & "{""city"": ""Odense""}}</tool_call>",
                  Status);
               for C in 1 .. 2 loop
                  Conv.Append_Call
                    (Talk, Model_Runner.Tools.Called (Asked, C),
                     Model_Runner.Tools.Arguments (Asked, C), Status);
               end loop;
               Model_Runner.Tools.Close (Asked);
               Conv.Append (Talk, Conv.Tool_Role, "2", Status);
               Conv.Append (Talk, Conv.Tool_Role, "rain", Status);
               Conv.Append (Talk, Conv.Assistant_Role, "done", Status);
            when Reply_No_Prompt =>
               Conv.Append (Talk, Conv.User_Role, "hi", Status);
               Conv.Append (Talk, Conv.Assistant_Role, "yo", Status);
            when Reasoning =>
               Conv.Append (Talk, Conv.User_Role, "q1", Status);
               Conv.Append
                 (Talk, Conv.Assistant_Role,
                  "<think>" & Character'Val (10) & "first"
                  & Character'Val (10) & "</think>" & Character'Val (10)
                  & Character'Val (10) & "A1", Status);
               Conv.Append (Talk, Conv.User_Role, "q2", Status);
               Conv.Append
                 (Talk, Conv.Assistant_Role,
                  "<think>" & Character'Val (10) & "second"
                  & Character'Val (10) & "</think>" & Character'Val (10)
                  & Character'Val (10) & "A2", Status);
            when Nested_Arguments =>
               Conv.Append (Talk, Conv.User_Role, "go", Status);
               Conv.Append_Asking (Talk, "", Status);
               Model_Runner.Tools.Read_Calls
                 (Asked,
                  "<tool_call>{""name"": ""calc"", ""arguments"": "
                  & "{""a"": {""x"": 1, ""y"": [true, null]}, "
                  & """l"": [1, ""two""], ""s"": ""str"", ""n"": 2.5}}"
                  & "</tool_call>",
                  Status);
               Conv.Append_Call
                 (Talk, Model_Runner.Tools.Called (Asked, 1),
                  Model_Runner.Tools.Arguments (Asked, 1), Status);
               Model_Runner.Tools.Close (Asked);
               Conv.Append (Talk, Conv.Tool_Role, "{""ok"": true}", Status);
            when Wrapped_User =>
               Conv.Append
                 (Talk, Conv.User_Role,
                  "<tool_response>" & Character'Val (10) & "from before"
                  & Character'Val (10) & "</tool_response>", Status);
               Conv.Append (Talk, Conv.Assistant_Role, "noted", Status);
               Conv.Append
                 (Talk, Conv.User_Role, "<tool_response>x</tool_response>",
                  Status);
            when Two_Systems =>
               Conv.Set_System (Talk, "First.", Status);
               Conv.Append (Talk, Conv.System_Role, "Second.", Status);
               Conv.Append (Talk, Conv.User_Role, "hi", Status);
            when Developer =>
               Conv.Append
                 (Talk, Conv.Developer_Role, "Answer tersely.", Status);
               Conv.Append (Talk, Conv.User_Role, "hi", Status);
            when Parts_Content =>
               Conv.Append_Parts
                 (Talk, Conv.User_Role,
                  "[{""type"": ""image""}, {""type"": ""text"", ""text"": "
                  & """ what is this ""}, {""type"": ""video""}]", Status);
            when Reply_Parts =>
               Conv.Append (Talk, Conv.User_Role, "hi", Status);
               Conv.Append_Parts
                 (Talk, Conv.Assistant_Role,
                  "[{""type"": ""text"", ""text"": "" a cat ""}, "
                  & "{""type"": ""image""}]", Status);
               Conv.Append (Talk, Conv.User_Role, "sure?", Status);
            when Tool_Parts =>
               Conv.Append (Talk, Conv.User_Role, "weather?", Status);
               Conv.Append_Asking (Talk, "", Status);
               Model_Runner.Tools.Read_Calls
                 (Asked,
                  "<tool_call>{""name"": ""weather"", ""arguments"": "
                  & "{""city"": ""Aarhus""}}</tool_call>",
                  Status);
               Conv.Append_Call
                 (Talk, Model_Runner.Tools.Called (Asked, 1),
                  Model_Runner.Tools.Arguments (Asked, 1), Status);
               Model_Runner.Tools.Close (Asked);
               Conv.Append_Parts
                 (Talk, Conv.Tool_Role,
                  "[{""type"": ""text"", ""text"": ""12 C""}, "
                  & "{""type"": ""image""}]", Status);
         end case;
         Assert (E.Is_Ok (Status), "the conversation would not build");
      end Build;

      --  Choices says whether the caller's thinking choice is tried too,
      --  and Thoughts whether a history carrying <think> blocks is: the
      --  carried qwen3-coder format writes both as Qwen3.5's template
      --  does, which Qwen3-Coder's own says nothing about. Tooled says
      --  whether the conversations with tools are: Gemma's own template
      --  has no tool half, and the carried format's is this build's own.
      procedure Compare
        (Format    : Tmpl.Chat_Format; Own_File : String;
         Choices   : Boolean;
         Thoughts  : Boolean;
         Tooled    : Boolean := True)
      is
         use type Tmpl.Thinking_Choice;
         Carried, Own : Tmpl.Compiled;
         Status       : E.Error_Info;

         --  Cases rendered by both and compared: a format whose own
         --  template refused every case would otherwise assert nothing.
         Compared : Natural := 0;
      begin
         Tmpl.Compile
           (Carried, Tmpl.Built_In (Tmpl.Format_Name (Format)),
            Status => Status);
         Assert (E.Is_Ok (Status), "the carried format did not compile");
         Tmpl.Compile (Own, File_Text (Own_File), Status => Status);
         Assert (E.Is_Ok (Status),
                 "the model's own template did not compile: "
                 & E.Error_Code'Image (Status.Code));

         for Which in Shape loop
            for Choice in Tmpl.Thinking_Choice loop
               if (Choices or else Choice = Tmpl.Thinking_Unstated)
                 and then (Thoughts or else Which /= Reasoning)
                 and then (Tooled
                           or else Which not in Tools_No_System
                                     | Tools_With_System | Call_With_Text
                                     | Call_Without_Text | Two_Calls
                                     | Nested_Arguments)
               then
                  declare
                     Talk       : Conv.History;
                     Tooled     : constant Boolean :=
                       Which in Tools_No_System | Tools_With_System
                                | Call_With_Text | Call_Without_Text
                                | Two_Calls | Nested_Arguments | Tool_Parts;
                     Generation : constant Boolean :=
                       Which not in Two_Calls | Reply_No_Prompt;
                     A, B       : String (1 .. 8192);
                     A_Last, B_Last : Natural;
                     Status_A, Status_B : E.Error_Info;
                  begin
                     Build (Talk, Which);
                     Tmpl.Render
                       (Carried, Talk, "<s>", "</s>", Generation,
                        A, A_Last, Status_A, Thinking => Choice,
                        Tools => (if Tooled then Defs'Access else null));
                     Tmpl.Render
                       (Own, Talk, "<s>", "</s>", Generation,
                        B, B_Last, Status_B, Thinking => Choice,
                        Tools => (if Tooled then Defs'Access else null));
                     Conv.Close (Talk);
                     --  A conversation the model's own template refuses
                     --  in its author's words -- Gemma's insists the
                     --  roles alternate -- or by adding words to a list
                     --  of parts, as Qwen3-Coder's does, is one the
                     --  carried format refuses the same way, unless it is
                     --  a tool turn, which the carried format takes and
                     --  its model never saw.
                     if E."=" (Status_B.Code, E.Template_Refused)
                       or else E."=" (Status_B.Code,
                                      E.Template_Unsupported_Construct)
                     then
                        Assert (E."=" (Status_A.Code, Status_B.Code)
                                or else Tooled,
                                Tmpl.Format_Name (Format) & " rendered "
                                & Shape'Image (Which)
                                & " where the model's own template refuses it");
                        goto Next_Case;
                     end if;
                     Assert (E.Is_Ok (Status_A),
                             Tmpl.Format_Name (Format) & " did not render "
                             & Shape'Image (Which) & ": "
                             & E.Error_Code'Image (Status_A.Code));
                     Assert (E.Is_Ok (Status_B),
                             "the model's own " & Tmpl.Format_Name (Format)
                             & " template did not render "
                             & Shape'Image (Which) & ": "
                             & E.Error_Code'Image (Status_B.Code));
                     Assert (A (1 .. A_Last) = B (1 .. B_Last),
                             "the carried " & Tmpl.Format_Name (Format)
                             & " format and the model's own template differ on "
                             & Shape'Image (Which) & " "
                             & Tmpl.Thinking_Choice'Image (Choice)
                             & ": carried (" & A (1 .. A_Last) & ") own ("
                             & B (1 .. B_Last) & ")");
                     Compared := Compared + 1;
                  end;
               end if;
               <<Next_Case>>
            end loop;
         end loop;

         --  Every shape but the few one template or the other may refuse:
         --  the plain turns at least, with and without a system, and a
         --  reply.
         Assert (Compared >= 6,
                 Tmpl.Format_Name (Format) & " was compared with the model's "
                 & "own template in only" & Natural'Image (Compared)
                 & " cases");
         Tmpl.Close (Carried);
         Tmpl.Close (Own);
      end Compare;

      Status : E.Error_Info;
   begin
      Model_Runner.Tools.Read
        (Defs,
         "[{""type"": ""function"", ""function"": {""name"": ""calc"", "
         & """description"": "" Evaluate a binary arithmetic operation. "", "
         & """parameters"": {""type"": ""object"", ""properties"": {"
         & """a"": {""type"": ""integer"", ""description"": ""left operand""}, "
         & """op"": {""type"": ""string"", ""enum"": [""+"", ""-"", ""*"", ""/""], "
         & """description"": ""the operator""}, ""b"": {""type"": ""integer""}, "
         & """exact"": {""type"": ""boolean"", ""default"": false, ""minimum"": 0}, "
         & """tags"": {""type"": ""array"", ""items"": {""type"": ""string""}}}, "
         & """required"": [""a"", ""op"", ""b""]}, ""return"": {""type"": ""number""}}}, "
         & "{""type"": ""function"", ""function"": {""name"": ""weather"", "
         & """description"": ""Look up the weather."", ""parameters"": {"
         & """type"": ""object"", ""properties"": {""city"": {""type"": ""string"", "
         & """description"": ""which city"", ""enum"": [""Aarhus"", ""Odense""], "
         & """required"": [""city""]}}}}}]",
         Status);
      Assert (E.Is_Ok (Status), "the tool definitions would not read");

      Compare (Tmpl.Format_Qwen3_Coder, "fixtures/qwen3-coder-own.jinja",
               Choices => False, Thoughts => False);
      Compare (Tmpl.Format_MiniCPM, "fixtures/minicpm-own.jinja",
               Choices => True, Thoughts => True);
      Compare (Tmpl.Format_Gemma, "fixtures/gemma3-own.jinja",
               Choices => False, Thoughts => True, Tooled => False);

      --  And two published templates this build carries no format for,
      --  rendered on every shape without a refusal: what `tests cross`
      --  sets beside jinja2, kept where a checkout runs it.
      for Which in Shape loop
         for File of Published loop
            declare
               Own    : Tmpl.Compiled;
               Talk   : Conv.History;
               Room   : String (1 .. 8192);
               Last   : Natural;
               Status : E.Error_Info;
               Tooled : constant Boolean :=
                 Which in Tools_No_System | Tools_With_System
                          | Call_With_Text | Call_Without_Text | Two_Calls
                          | Nested_Arguments | Tool_Parts;
            begin
               Tmpl.Compile (Own, File_Text (File.all), Status => Status);
               Assert (E.Is_Ok (Status),
                       File.all & " did not compile: "
                       & E.Error_Code'Image (Status.Code));
               Build (Talk, Which);
               Tmpl.Render
                 (Own, Talk, "<s>", "</s>",
                  Which not in Two_Calls | Reply_No_Prompt,
                  Room, Last, Status,
                  Tools => (if Tooled then Defs'Access else null));
               Conv.Close (Talk);
               Tmpl.Close (Own);
               --  gpt-oss adds words to the content, so a list of parts
               --  is refused -- as jinja2 refuses it, with a TypeError --
               --  in a user's turn and in a reply alike.
               if Which in Parts_Content | Reply_Parts
                 and then File.all = "fixtures/gpt-oss-own.jinja"
               then
                  Assert (E."=" (Status.Code,
                                 E.Template_Unsupported_Construct),
                          File.all & " took a list of parts as words");
               else
                  Assert (E.Is_Ok (Status),
                          File.all & " refused " & Shape'Image (Which) & ": "
                          & E.Error_Code'Image (Status.Code));
               end if;
            end;
         end loop;
      end loop;

      --  The branches for content that is a list of parts -- an image, a
      --  video, a text -- with literal lists in hand, apart from the turn
      --  given as parts above: Qwen3.6's render_content macro is called
      --  from the end of its own file with such a list, and Gemma 3's
      --  branch is written out with one. Both are set beside jinja2 by
      --  `tests cross --expressions`, the same lists in hand.
      declare
         Own    : Tmpl.Compiled;
         Talk   : Conv.History;
         Room   : String (1 .. 8192);
         Last   : Natural;
         Status : E.Error_Info;
         Tail   : constant String :=
           "|{% set add_vision_id = true %}{{ render_content([{'type': "
           & "'image'}, {'text': ' t '}, {'video': 1}, {'image_url': 'u'}], "
           & "true) }}|{{ image_count.value }}{{ video_count.value }}"
           & "|{{ render_content('plain', false) }}"
           & "|{{ render_content(none, false) }}|";
         Wanted : constant String :=
           "|Picture 1: <|vision_start|><|image_pad|><|vision_end|> t "
           & "Video 1: <|vision_start|><|video_pad|><|vision_end|>"
           & "Picture 2: <|vision_start|><|image_pad|><|vision_end|>|21"
           & "|plain||";
         Gemma_Branch : constant String :=
           "{%- set content = [{'type': 'image'}, {'type': 'text', "
           & "'text': ' hello '}] -%}{%- if content is string -%}"
           & "{{ content | trim }}{%- elif content is iterable -%}"
           & "{%- for item in content -%}{%- if item['type'] == 'image' -%}"
           & "{{ '<start_of_image>' }}{%- elif item['type'] == 'text' -%}"
           & "{{ item['text'] | trim }}{%- endif -%}{%- endfor -%}"
           & "{%- else -%}{{ raise_exception(""Invalid content type"") }}"
           & "{%- endif -%}";
      begin
         Tmpl.Compile
           (Own, File_Text ("fixtures/qwen36-own.jinja") & Tail,
            Status => Status);
         Assert (E.Is_Ok (Status), "the Qwen3.6 template with a tail did "
                 & "not compile: " & E.Error_Code'Image (Status.Code));
         Build (Talk, Plain);
         Tmpl.Render (Own, Talk, "<s>", "</s>", False, Room, Last, Status);
         Conv.Close (Talk);
         Tmpl.Close (Own);
         Assert (E.Is_Ok (Status), "render_content over a list refused: "
                 & E.Error_Code'Image (Status.Code));
         Assert (Last >= Wanted'Length
                 and then Room (Last - Wanted'Length + 1 .. Last) = Wanted,
                 "render_content over a list of parts wrote: "
                 & Room (1 .. Last));

         Tmpl.Compile (Own, Gemma_Branch, Status => Status);
         Assert (E.Is_Ok (Status), "Gemma's parts branch did not compile");
         Build (Talk, Plain);
         Tmpl.Render (Own, Talk, "<s>", "</s>", False, Room, Last, Status);
         Conv.Close (Talk);
         Tmpl.Close (Own);
         Assert (E.Is_Ok (Status) and then Room (1 .. Last)
                   = "<start_of_image>hello",
                 "Gemma's parts branch wrote: " & Room (1 .. Last));
      end;

      --  A model's own template that writes message['content'] -- adding it
      --  to text, as MiniCPM-V's does -- renders a picture's parts inline:
      --  the words and the picture's marker where it stands, when the caller
      --  hands Render the marker. Without a marker the add is refused, as it
      --  was, rather than run together as the parts' spelling.
      declare
         Talk   : Conv.History;
         Status : E.Error_Info;
         Own    : Tmpl.Compiled;
         Room   : String (1 .. 8192);
         Last   : Natural;
         Body_T : constant String :=
           "{% for message in messages %}"
           & "{{ '[' + message['content'] + ']' }}{% endfor %}";
         Parts  : constant String :=
           "[{""type"": ""image""}, {""type"": ""text"", ""text"": ""hi""}]";
      begin
         Conv.Open (Talk, Status => Status);
         Conv.Append_Parts (Talk, Conv.User_Role, Parts, Status);
         Assert (E.Is_Ok (Status), "the parts turn was refused");
         --  A turn of a picture alone, its text none, survives the system
         --  prompt set after it: rebuilt, it was refused as empty, and the
         --  system prompt could not be changed.
         declare
            Alone : Conv.History;
         begin
            Conv.Open (Alone, Status => Status);
            Conv.Append_Parts (Alone, Conv.User_Role, "[{""type"": ""image""}]", Status);
            Assert (E.Is_Ok (Status), "a picture-only turn was refused");
            Conv.Set_System (Alone, "be brief", Status);
            Assert (E.Is_Ok (Status) and then Conv.Length (Alone) = 2,
                    "a system prompt could not be set over a picture-only turn: " & E.Error_Code'Image (Status.Code));
            Conv.Close (Alone);
         end;

         Tmpl.Compile (Own, Body_T, Status => Status);
         Assert (E.Is_Ok (Status), "the content-adding template did not compile");
         Tmpl.Render (Own, Talk, "<s>", "</s>", False, Room, Last, Status,
                      Image_Marker => "<IMG>");
         Assert (E.Is_Ok (Status) and then Room (1 .. Last) = "[<IMG>hi]",
                 "content parts did not render inline: "
                 & (if E.Is_Ok (Status) then Room (1 .. Last)
                    else E.Error_Code'Image (Status.Code)));

         --  With no marker the add of text and a parts list is refused.
         Tmpl.Render (Own, Talk, "<s>", "</s>", False, Room, Last, Status);
         Assert (Status.Code = E.Template_Unsupported_Construct,
                 "adding text to parts without a marker was not refused");
         Tmpl.Close (Own);
         Conv.Close (Talk);
      end;

      --  The same content taken through a text filter renders the parts
      --  inline too. MiniCPM-V 2.5's own template writes its content as
      --  message['content'] | trim, and a filter that read the parts' JSON
      --  rather than their inline shape would trim the picture's marker
      --  away and leave the prompt marking no pictures where one was given.
      declare
         Talk   : Conv.History;
         Status : E.Error_Info;
         Own    : Tmpl.Compiled;
         Room   : String (1 .. 8192);
         Last   : Natural;
         Body_T : constant String :=
           "{% for message in messages %}"
           & "{{ message['content'] | trim }}{% endfor %}";
         Parts  : constant String :=
           "[{""type"": ""image""}, {""type"": ""text"", ""text"": ""hi""}]";
      begin
         Conv.Open (Talk, Status => Status);
         Conv.Append_Parts (Talk, Conv.User_Role, Parts, Status);
         Assert (E.Is_Ok (Status), "the parts turn was refused before the filter");

         Tmpl.Compile (Own, Body_T, Status => Status);
         Assert (E.Is_Ok (Status), "the content-filtering template did not compile");
         Tmpl.Render (Own, Talk, "<s>", "</s>", False, Room, Last, Status,
                      Image_Marker => "<IMG>");
         Assert (E.Is_Ok (Status) and then Room (1 .. Last) = "<IMG>hi",
                 "content parts through a text filter dropped the marker: "
                 & (if E.Is_Ok (Status) then Room (1 .. Last)
                    else E.Error_Code'Image (Status.Code)));
         Tmpl.Close (Own);
         Conv.Close (Talk);
      end;

      --  A string method reads its content as prompt text too, the same way
      --  a filter and a bare mention do, so a template that reaches for
      --  content.strip() or content.replace(...) keeps the picture rather
      --  than dropping the marker with the parts' JSON.
      declare
         Talk   : Conv.History;
         Status : E.Error_Info;
         Own    : Tmpl.Compiled;
         Room   : String (1 .. 8192);
         Last   : Natural;
         Body_T : constant String :=
           "{% for message in messages %}"
           & "{{ message['content'].strip().replace('hi', 'bye') }}"
           & "{% endfor %}";
         Parts  : constant String :=
           "[{""type"": ""image""}, {""type"": ""text"", ""text"": ""hi""}]";
      begin
         Conv.Open (Talk, Status => Status);
         Conv.Append_Parts (Talk, Conv.User_Role, Parts, Status);
         Assert (E.Is_Ok (Status), "the parts turn was refused before the method");

         Tmpl.Compile (Own, Body_T, Status => Status);
         Assert (E.Is_Ok (Status), "the content-method template did not compile");
         Tmpl.Render (Own, Talk, "<s>", "</s>", False, Room, Last, Status,
                      Image_Marker => "<IMG>");
         Assert (E.Is_Ok (Status) and then Room (1 .. Last) = "<IMG>bye",
                 "content parts through a string method dropped the marker: "
                 & (if E.Is_Ok (Status) then Room (1 .. Last)
                    else E.Error_Code'Image (Status.Code)));
         Tmpl.Close (Own);
         Conv.Close (Talk);
      end;

      --  A turn given as parts reads as its words wherever text is wanted,
      --  keeps its list for the template, survives a checkpoint, and is
      --  refused when the list is not one.
      declare
         Talk   : Conv.History;
         Again  : Conv.History;
         Loaded : Boolean := False;
         Status : E.Error_Info;
         Parts  : constant String :=
           "[{""type"": ""image""}, {""type"": ""text"", ""text"": ""what""},"
           & " {""type"": ""text"", ""text"": "" is\nthis""}]";
         File   : constant String := "parts-checkpoint.bin";
      begin
         Assert (Conv.Text_Of_Parts (Parts) = "what is" & ASCII.LF & "this",
                 "the words of the parts read as: "
                 & Conv.Text_Of_Parts (Parts));
         Assert (Conv.Text_Of_Parts ("[{""type"": ""image""}]") = "",
                 "a picture alone has words");
         --  Every escape the language has, and a surrogate pair as the
         --  one character it spells.
         Assert (Conv.Unescaped ("a\""b\\c\/d\be\ff\u00e9\ud83d\ude00")
                   = "a""b\c/d" & ASCII.BS & "e" & ASCII.FF & "f"
                     & Character'Val (16#C3#) & Character'Val (16#A9#)
                     & Character'Val (16#F0#) & Character'Val (16#9F#)
                     & Character'Val (16#98#) & Character'Val (16#80#),
                 "the escapes of a JSON string were undone wrongly: "
                 & Conv.Unescaped ("a\""b\\c\/d\be\ff\u00e9\ud83d\ude00"));
         Assert (Conv.Unescaped ("\u00E9")
                   = Character'Val (16#C3#) & Character'Val (16#A9#),
                 "uppercase hexadecimal digits in a JSON escape were not decoded");
         Assert (Conv.Unescaped ("\ud83d x\u12") = " xu12",
                 "a lone surrogate or a short escape was not dropped: "
                 & Conv.Unescaped ("\ud83d x\u12"));
         --  What a model writes that no JSON string holds is kept: a raw
         --  quote or line end, an escape JSON has not, a closing backslash.
         Assert (Conv.Unescaped ("q""" & ASCII.LF & "\x\") = "q""" & ASCII.LF & "x\",
                 "a raw quote, line end or loose backslash was not kept: "
                 & Conv.Unescaped ("q""" & ASCII.LF & "\x\"));
         Assert (Conv.Text_Of_Parts
                   ("[{""type"": ""text"", ""text"": ""say \""hi\"" \u2014""}]")
                   = "say ""hi"" " & Character'Val (16#E2#)
                     & Character'Val (16#80#) & Character'Val (16#94#),
                 "a part's text with escapes reads wrongly");

         Conv.Open (Talk, Status => Status);
         Assert (Conv.Content_At (Talk, 1) = ""
                 and then Conv.Reasoning_At (Talk, 1) = ""
                 and then Conv.Name_At (Talk, 1) = ""
                 and then Conv.Tool_Call_Id_At (Talk, 1) = ""
                 and then Conv.Call_Id (Talk, 1, 1) = ""
                 and then Conv.Call_Name (Talk, 1, 1) = ""
                 and then Conv.Call_Arguments (Talk, 1, 1) = ""
                 and then Conv.Parts_At (Talk, 1) = "",
                 "an empty conversation exposed out-of-range message storage");
         Conv.Append_Call (Talk, "read_file", "{}", Status);
         Assert (Status.Code = E.Conversation_Empty,
                 "a tool call without an assistant turn was accepted");
         Conv.Identify_Last (Talk, "tool", "call-0", Status);
         Assert (Status.Code = E.Conversation_Empty,
                 "an empty conversation identified a last message");
         Conv.Keep_Reasoning (Talk, "none", Status);
         Assert (Status.Code = E.Conversation_Empty,
                 "an empty conversation retained reasoning");
         Assert (Conv.Prompt_Of_Parts
                   ("[{""type"":""text"",""text"":""a\""b""},"
                    & "{""type"":""video""}]", "<IMG>", "<VID>")
                   = "a""b<VID>",
                 "text escapes or a video marker were lost from prompt parts");
         Conv.Append_Parts (Talk, Conv.User_Role, "what", Status);
         Assert (E."=" (Status.Code, E.Conversation_Empty),
                 "parts that are not a list were taken");
         Conv.Append_Parts (Talk, Conv.User_Role, "[]", Status);
         Assert (E."=" (Status.Code, E.Conversation_Empty),
                 "an empty list of parts was taken");
         Conv.Append_Parts (Talk, Conv.User_Role, Parts, Status);
         Assert (E.Is_Ok (Status), "a list of parts was refused");
         Assert (Conv.Length (Talk) = 1
                 and then Conv.Content_At (Talk, 1)
                   = "what is" & ASCII.LF & "this"
                 and then Conv.Parts_At (Talk, 1) = Parts,
                 "the turn given as parts does not read as both");
         Conv.Append (Talk, Conv.Assistant_Role, "a cat", Status);
         Assert (Conv.Parts_At (Talk, 2) = "",
                 "a turn given as words has parts");

         declare
            Count_Bound : Conv.History;
            Room        : Model_Runner.Limits.Session_Limits :=
              Model_Runner.Limits.Default_Session_Limits;
         begin
            Room.Max_Messages := 1;
            Conv.Open (Count_Bound, Room, Status);
            Conv.Append_Parts
              (Count_Bound, Conv.User_Role,
               "[{""type"":""text"",""text"":""one""}]", Status);
            Conv.Append_Parts
              (Count_Bound, Conv.Assistant_Role,
               "[{""type"":""text"",""text"":""two""}]", Status);
            Assert (Status.Code = E.Conversation_Too_Long
                    and then Conv.Length (Count_Bound) = 1,
                    "the configured conversation message bound was not atomic");
            Conv.Close (Count_Bound);
         end;

         declare
            Byte_Bound : Conv.History;
            Room       : Model_Runner.Limits.Session_Limits :=
              Model_Runner.Limits.Default_Session_Limits;
            Huge       : constant String (1 .. 64) := [others => 'x'];
         begin
            Room.Max_Rendered_Bytes := 16;
            Conv.Open (Byte_Bound, Room, Status);
            Conv.Append_Asking (Byte_Bound, "a", Status);
            Conv.Append_Call (Byte_Bound, Huge, "{}", Status);
            Assert (Status.Code = E.Conversation_Too_Long
                    and then Conv.Call_Count (Byte_Bound, 1) = 0,
                    "an oversized tool call left a partial call");
            Conv.Identify_Last (Byte_Bound, Huge, "id", Status);
            Assert (Status.Code = E.Conversation_Too_Long
                    and then Conv.Name_At (Byte_Bound, 1) = "",
                    "an oversized message identity left a partial name");
            Conv.Keep_Reasoning (Byte_Bound, Huge, Status);
            Assert (Status.Code = E.Conversation_Too_Long
                    and then Conv.Reasoning_At (Byte_Bound, 1) = "",
                    "oversized reasoning was retained partly");
            Conv.Clear (Byte_Bound);
            Conv.Append_Parts
              (Byte_Bound, Conv.User_Role,
               "[{""type"":""text"",""text"":""" & Huge & """}]", Status);
            Assert (Status.Code = E.Conversation_Too_Long
                    and then Conv.Length (Byte_Bound) = 0,
                    "oversized message parts left a partial turn");
            Conv.Close (Byte_Bound);
         end;

         --  A system message set after a turn of parts keeps its parts; one
         --  past the room leaves the history as it was, not emptied.
         declare
            Small : Conv.History;
            Room  : Model_Runner.Limits.Session_Limits := Model_Runner.Limits.Default_Session_Limits;
         begin
            Room.Max_Rendered_Bytes := 4 * Parts'Length;
            Conv.Open (Small, Room, Status);
            Conv.Append_Parts (Small, Conv.User_Role, Parts, Status);
            Conv.Append (Small, Conv.Assistant_Role, "a cat", Status);
            Conv.Set_System (Small, "Be brief.", Status);
            Assert (E.Is_Ok (Status) and then Conv.Length (Small) = 3
                    and then Conv.Parts_At (Small, 2) = Parts
                    and then Conv.Content_At (Small, 3) = "a cat",
                    "a system message set dropped a turn's parts");
            --  Too large by itself, and too large only with the turns.
            Conv.Set_System (Small, [1 .. 5 * Parts'Length => 'x'], Status);
            Assert (Status.Code = E.Conversation_Too_Long
                    and then Conv.Length (Small) = 3
                    and then Conv.Content_At (Small, 1) = "Be brief."
                    and then Conv.Parts_At (Small, 2) = Parts,
                    "a system message past the room by itself emptied the history");
            Conv.Set_System (Small, [1 .. 4 * Parts'Length => 'x'], Status);
            Assert (Status.Code = E.Conversation_Too_Long
                    and then Conv.Length (Small) = 3
                    and then Conv.Content_At (Small, 1) = "Be brief."
                    and then Conv.Parts_At (Small, 2) = Parts
                    and then Conv.Content_At (Small, 3) = "a cat",
                    "a system message past the room left the history otherwise than it was");
            Conv.Close (Small);
         end;

         --  Compacted, the first turn carries the digest and its parts.
         declare
            Long    : Conv.History;
            Dropped : Natural;
         begin
            Conv.Open (Long, Status => Status);
            Conv.Append_Parts (Long, Conv.User_Role, Parts, Status);
            Conv.Append (Long, Conv.Assistant_Role, "a cat", Status);
            Conv.Append (Long, Conv.User_Role, "and this?", Status);
            Conv.Append (Long, Conv.Assistant_Role, "a dog", Status);
            Conv.Keep_Reasoning (Long, "it barks", Status);
            Conv.Append (Long, Conv.User_Role, "and now?", Status);
            Conv.Compact (Long, Keep_Recent => 1, Dropped => Dropped);
            --  Five turns, one kept and the first carrying the digest; the
            --  kept question is pulled back to the answer before it, so the
            --  task is not followed by a second user turn: two go, three are
            --  left.
            Assert (Dropped = 2 and then Conv.Length (Long) = 3
                    and then Conv."=" (Conv.Sender_At (Long, 1), Conv.User_Role)
                    and then Conv.Parts_At (Long, 1) = Parts,
                    "compaction dropped the parts of the turn that carries its digest:" & Dropped'Image);
            Assert (Conv.Content_At (Long, 2) = "a dog" and then Conv.Reasoning_At (Long, 2) = "it barks",
                    "compaction dropped the reasoning kept beside a reply");
            Conv.Close (Long);
         end;

         --  One that cannot be written is said not written.
         Model_Runner.CLI.Checkpoint.Save ("/nonexistent-directory/x.chk", Talk, Status);
         Assert (Status.Code = E.IO_Write_Failed, "a conversation that could not be saved was said saved");
         Model_Runner.CLI.Checkpoint.Save (File, Talk, Status);
         Assert (E.Is_Ok (Status), "a conversation that could be saved was said not saved");
         Conv.Open (Again, Status => Status);
         Model_Runner.CLI.Checkpoint.Load (File, Again, Loaded, Status);
         Assert (Loaded and then E.Is_Ok (Status),
                 "the checkpoint with a turn of parts did not load");
         Assert (Conv.Length (Again) = 2
                 and then Conv.Parts_At (Again, 1) = Parts
                 and then Conv.Content_At (Again, 1)
                   = "what is" & ASCII.LF & "this"
                 and then Conv.Content_At (Again, 2) = "a cat",
                 "the turn of parts did not survive the checkpoint");
         Conv.Close (Again);

         --  Saved beside its name and moved into place, nothing is left
         --  beside it; cut short, it is said not read rather than taken up
         --  for the part that came.
         Assert (not Partial_Left (File), "a save left its partial file");
         declare
            use Ada.Streams.Stream_IO;
            Whole : File_Type;
            Cut   : File_Type;
            Size  : Ada.Streams.Stream_Element_Offset;
         begin
            Open (Whole, In_File, File);
            Size := Ada.Streams.Stream_Element_Offset (Ada.Streams.Stream_IO.Size (Whole));
            declare
               Bytes : Ada.Streams.Stream_Element_Array (1 .. Size);
               Last  : Ada.Streams.Stream_Element_Offset;
            begin
               Read (Whole, Bytes, Last);
               Close (Whole);
               Create (Cut, Out_File, File & ".cut");
               Write (Cut, Bytes (1 .. Ada.Streams."-" (Last, 3)));
               Close (Cut);
            end;
         end;
         Conv.Open (Again, Status => Status);
         Model_Runner.CLI.Checkpoint.Load (File & ".cut", Again, Loaded, Status);
         Assert (Status.Code = E.IO_Read_Failed, "a checkpoint cut short was taken up without a word: "
                 & E.Error_Code'Image (Status.Code));
         Conv.Close (Again);
         Ada.Directories.Delete_File (File & ".cut");
         Conv.Close (Talk);
         Ada.Directories.Delete_File (File);
      end;

      --  And what jinja2 rendered from each of the five, recorded by
      --  `tests cross --record` with these tokens, compared byte for byte
      --  here, where no Python is needed: a record a case, the
      --  conversation's number, the caller's thinking choice, the byte
      --  count -- minus one where jinja2 refused, and then this engine
      --  must refuse too -- and the bytes. A template writing the date
      --  is compared with the day it was recorded read as today.
      for File of Recorded loop
         declare
            Whole   : constant String := Raw_File_Text (File.Record_File.all);
            Own     : Tmpl.Compiled;
            Status  : E.Error_Info;
            Cursor  : Natural := Whole'First;
            Dated   : String (1 .. 10) := [others => ' '];
            Cases   : Natural := 0;

            function Line_End (From : Natural) return Natural is
               At_LF : Natural := From;
            begin
               while At_LF <= Whole'Last
                 and then Whole (At_LF) /= Character'Val (10)
               loop
                  At_LF := At_LF + 1;
               end loop;
               return At_LF;
            end Line_End;

            --  The recording's date replaced by today's, wherever it
            --  stands.
            function Redated (Text : String) return String is
               R : Ada.Strings.Unbounded.Unbounded_String;
               I : Natural := Text'First;
               Now : constant String := Today ("%Y-%m-%d");
            begin
               while I <= Text'Last loop
                  if I + 9 <= Text'Last and then Text (I .. I + 9) = Dated then
                     Ada.Strings.Unbounded.Append (R, Now);
                     I := I + 10;
                  else
                     Ada.Strings.Unbounded.Append (R, Text (I));
                     I := I + 1;
                  end if;
               end loop;
               return Ada.Strings.Unbounded.To_String (R);
            end Redated;
         begin
            Tmpl.Compile (Own, File_Text (File.Template.all), Status => Status);
            Assert (E.Is_Ok (Status), File.Template.all & " did not compile");

            while Cursor <= Whole'Last loop
               declare
                  Stop : constant Natural := Line_End (Cursor);
                  Line : constant String := Whole (Cursor .. Stop - 1);
               begin
                  Cursor := Stop + 1;
                  if Line'Length > 5 and then Line (Line'First .. Line'First + 4)
                                             = "date "
                  then
                     Dated := Line (Line'First + 5 .. Line'First + 14);
                  elsif Line'Length > 5
                    and then Line (Line'First .. Line'First + 4) = "case "
                  then
                     declare
                        Scan : Natural := Line'First + 5;
                        Number, Bytes : Integer;
                        Choice : Tmpl.Thinking_Choice;
                        First, Last : Natural;

                        procedure Word is
                        begin
                           First := Scan;
                           while Scan <= Line'Last and then Line (Scan) /= ' '
                           loop
                              Scan := Scan + 1;
                           end loop;
                           Last := Scan - 1;
                           Scan := Scan + 1;
                        end Word;
                     begin
                        Word;
                        Number := Integer'Value (Line (First .. Last));
                        Word;
                        Choice :=
                          (if Line (First .. Last) = "think"
                           then Tmpl.Thinking_On
                           elsif Line (First .. Last) = "no-think"
                           then Tmpl.Thinking_Off
                           else Tmpl.Thinking_Unstated);
                        Word;
                        Bytes := Integer'Value (Line (First .. Last));

                        declare
                           Which   : constant Shape := Shape'Val (Number - 1);
                           Wanted  : constant String :=
                             (if Bytes < 0 then ""
                              else Whole (Cursor .. Cursor + Bytes - 1));
                           Talk    : Conv.History;
                           Room    : String (1 .. 16384);
                           Filled  : Natural;
                           Tooled  : constant Boolean :=
                             Which in Tools_No_System | Tools_With_System
                                      | Call_With_Text | Call_Without_Text
                                      | Two_Calls | Nested_Arguments
                                      | Tool_Parts;
                        begin
                           Cursor := Cursor + Integer'Max (Bytes, 0) + 1;
                           Cases := Cases + 1;
                           Build (Talk, Which);
                           Tmpl.Render
                             (Own, Talk, "<s>", "</s>",
                              Which not in Two_Calls | Reply_No_Prompt,
                              Room, Filled, Status, Thinking => Choice,
                              Tools => (if Tooled then Defs'Access else null));
                           Conv.Close (Talk);
                           if Bytes < 0 then
                              Assert (E.Is_Error (Status),
                                      File.Template.all & " rendered "
                                      & Shape'Image (Which)
                                      & " where jinja2 refused it");
                           else
                              Assert (E.Is_Ok (Status),
                                      File.Template.all & " refused "
                                      & Shape'Image (Which) & ": "
                                      & E.Error_Code'Image (Status.Code));
                              Assert (Room (1 .. Filled) = Redated (Wanted),
                                      File.Template.all & " on "
                                      & Shape'Image (Which) & " "
                                      & Tmpl.Thinking_Choice'Image (Choice)
                                      & " rendered (" & Room (1 .. Filled)
                                      & ") where jinja2 rendered ("
                                      & Redated (Wanted) & ")");
                           end if;
                        end;
                     end;
                  end if;
               end;
            end loop;
            Tmpl.Close (Own);
            Assert (Cases >= 16, File.Record_File.all & " holds too few cases");
         end;
      end loop;

      Model_Runner.Tools.Close (Defs);
   end Carried_Formats_Match_The_Models_Own_Templates;

   procedure Ordinary_Template_Renders
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Source : constant String :=
        "{% for message in messages %}<|{{ message.role }}|>"
        & "{{ message.content }}{% endfor %}"
        & "{% if add_generation_prompt %}<|assistant|>{% endif %}";

      Item     : Tmpl.Compiled;
      Messages : Conv.History;
      Status   : E.Error_Info;
      Target   : String (1 .. 256);
      Last     : Natural;
   begin
      Tmpl.Compile (Item, Source, Status => Status);
      Assert (E.Is_Ok (Status),
              "an ordinary template did not compile: "
              & E.Error_Code'Image (Status.Code));
      Assert (Tmpl.Is_Compiled (Item), "a compiled template says it is not");

      Conv.Open (Messages, Status => Status);
      Conv.Append (Messages, Conv.User_Role, "hi", Status);
      Conv.Append (Messages, Conv.Assistant_Role, "yo", Status);

      Tmpl.Render
        (Item, Messages, "<s>", "</s>", True, Target, Last, Status);
      Assert (E.Is_Ok (Status),
              "rendering failed: " & E.Error_Code'Image (Status.Code));
      Assert (Target (1 .. Last) = "<|user|>hi<|assistant|>yo<|assistant|>",
              "rendered the wrong text: " & Target (1 .. Last));

      --  The generation prompt is a value the caller supplies, not a constant.
      Tmpl.Render
        (Item, Messages, "<s>", "</s>", False, Target, Last, Status);
      Assert (E.Is_Ok (Status), "rendering without a generation prompt failed");
      Assert (Target (1 .. Last) = "<|user|>hi<|assistant|>yo",
              "add_generation_prompt was ignored: " & Target (1 .. Last));

      --  Close is idempotent, and a closed template renders nothing.
      Tmpl.Close (Item);
      Tmpl.Close (Item);
      Assert (not Tmpl.Is_Compiled (Item),
              "a closed template still says it is compiled");

      Tmpl.Render
        (Item, Messages, "<s>", "</s>", True, Target, Last, Status);
      Assert (Status.Code = E.Template_Missing,
              "a closed template rendered anyway: "
              & E.Error_Code'Image (Status.Code));
      Assert (Last = 0, "a failed render reported bytes written");

      Conv.Close (Messages);
   end Ordinary_Template_Renders;

   --  The shape of the template a current model actually ships.
   --
   --  A Llama-3 file opens with four blocks that ask whether names exist,
   --  give them values when they do not, lift the system message out of the
   --  conversation by slicing it off the front, and describe tool calling in
   --  branches a conversation of plain messages never enters. None of that
   --  is exotic; all of it was outside the subset, and a stock model could
   --  not be chatted with until it was not.
   --
   --  This is written here rather than copied from a model file so that the
   --  test owns what it tests. Every construct below is one that file uses.
   procedure Model_Shaped_Template_Renders
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      LF : constant Character := Character'Val (10);

      Source : constant String :=
        "{{- bos_token }}"
        & "{%- if custom_tools is defined %}"
        & "{%- set tools = custom_tools %}"
        & "{%- endif %}"
        & "{%- if not date_string is defined %}"
        & "{%- if strftime_now is defined %}"
        & "{%- set date_string = strftime_now(""%d %b %Y"") %}"
        & "{%- else %}"
        & "{%- set date_string = ""26 Jul 2024"" %}"
        & "{%- endif %}"
        & "{%- endif %}"
        & "{%- if not tools is defined %}"
        & "{%- set tools = none %}"
        & "{%- endif %}"
        & "{#- lift the system message out so it can be slotted in #}"
        & "{%- if messages[0]['role'] == 'system' %}"
        & "{%- set system_message = messages[0]['content']|trim %}"
        & "{%- set messages = messages[1:] %}"
        & "{%- else %}"
        & "{%- set system_message = """" %}"
        & "{%- endif %}"
        & "{{- ""<|system|>"" }}"
        & "{%- if tools is not none %}"
        & "{{- ""Environment: ipython"" }}"
        & "{%- endif %}"
        & "{{- ""Today: "" + date_string + "" "" }}"
        & "{%- if tools is not none and not tools_in_user_message %}"
        & "{{- raise_exception(""no tools here"") }}"
        & "{%- endif %}"
        & "{{- system_message }}"
        & "{{- ""<|end|>"" }}"
        & "{%- for message in messages %}"
        & "{%- if not (message.role == 'ipython' or message.role == 'tool'"
        & " or 'tool_calls' in message) %}"
        & "{{- '<|' + message['role'] + '|>' + message['content'] | trim"
        & " + '<|end|>' }}"
        & "{%- elif 'tool_calls' in message %}"
        & "{{- message.tool_calls[0] | tojson }}"
        & "{%- endif %}"
        & "{%- endfor %}"
        & "{%- if add_generation_prompt %}"
        & "{{- '<|assistant|>' }}"
        & "{%- endif %}";

      Item     : Tmpl.Compiled;
      Messages : Conv.History;
      Status   : E.Error_Info;
      Target   : String (1 .. 1024);
      Last     : Natural;
   begin
      Tmpl.Compile (Item, Source, Status => Status);
      Assert (E.Is_Ok (Status),
              "a template shaped like a model's own did not compile: "
              & E.Error_Code'Image (Status.Code));

      --  Without a system message. The name messages still means the whole
      --  conversation, date_string is today's date -- strftime_now is
      --  defined, so the template's own fallback is not taken -- and the
      --  tool branches are never entered.
      Conv.Open (Messages, Status => Status);
      Conv.Append (Messages, Conv.User_Role, " Hi ", Status);
      Tmpl.Render (Item, Messages, "<s>", "</s>", True, Target, Last, Status);
      Assert (E.Is_Ok (Status),
              "rendering failed: " & E.Error_Code'Image (Status.Code));
      Assert (Target (1 .. Last)
              = "<s><|system|>Today: " & Today ("%d %b %Y") & " <|end|>"
                & "<|user|>Hi<|end|><|assistant|>",
              "rendered the wrong text: " & Target (1 .. Last));
      Conv.Close (Messages);

      --  With one. The system message is lifted out of the conversation and
      --  placed in the block the model expects it in, and the loop that
      --  follows must not render it a second time -- which is exactly what
      --  the slice is for, and exactly what breaks when it is ignored.
      Conv.Open (Messages, Status => Status);
      Conv.Append (Messages, Conv.System_Role, "  Be brief.  ", Status);
      Conv.Append (Messages, Conv.User_Role, "Hi", Status);
      Conv.Append (Messages, Conv.Assistant_Role, "Yo", Status);
      Tmpl.Render (Item, Messages, "<s>", "</s>", True, Target, Last, Status);
      Assert (E.Is_Ok (Status),
              "rendering with a system message failed: "
              & E.Error_Code'Image (Status.Code));
      Assert (Target (1 .. Last)
              = "<s><|system|>Today: " & Today ("%d %b %Y") & " Be brief.<|end|>"
                & "<|user|>Hi<|end|><|assistant|>Yo<|end|><|assistant|>",
              "rendered the wrong text: " & Target (1 .. Last));
      Conv.Close (Messages);

      Tmpl.Close (Item);
      pragma Unreferenced (LF);
   end Model_Shaped_Template_Renders;

   --  The bounds that came with variables are bounds, and they are reached.
   --
   --  A template that assigns names is a template that can be written to
   --  assign too many of them, or to hold too much text in them. Neither may
   --  end in an exception or in a prompt built from a name whose value was
   --  quietly dropped.
   procedure Variable_Bounds_Hold
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      --  One assignment per name, one more than the table holds.
      function Many_Names (Count : Positive) return String is
         Room : String (1 .. Count * 32);
         Used : Natural := 0;

         procedure Put (Text : String) is
         begin
            Room (Used + 1 .. Used + Text'Length) := Text;
            Used := Used + Text'Length;
         end Put;
      begin
         for Index in 1 .. Count loop
            Put ("{% set n" & Model_Runner.Text.Image
                   (Long_Long_Integer (Index)) & " = 'x' %}");
         end loop;
         return Room (1 .. Used);
      end Many_Names;
   begin
      --  The table holds two names before a template says anything --
      --  messages, which is the conversation, and message, which is whatever
      --  a loop or an assignment has bound -- so two short of the bound
      --  compiles and renders.
      Assert (Render_Status (Many_Names (Tmpl.Max_Variables - 2)) = E.No_Error,
              "a template naming as many as the table holds was refused");

      --  Past it, the assignment is refused rather than silently dropped.
      Assert (Render_Status (Many_Names (Tmpl.Max_Variables + 4))
              = E.Template_Unsupported_Construct,
              "a template naming more than the table holds was accepted");

      --  Text. A name reassigned in a loop costs one iteration's room, not
      --  every iteration's, which is what a template building a message's
      --  text before emitting it does on every turn.
      declare
         Long : constant String (1 .. 4000) := [others => 'y'];
      begin
         Assert (Render_Status
                   ("{% for message in messages %}"
                    & "{% set c = '" & Long & "' %}{% endfor %}",
                    Messages => 40) = E.No_Error,
                 "a name reassigned in a loop ran out of room");
      end;

      --  And when it genuinely does not fit, the error says so, rather than
      --  reporting the rendered prompt as too large -- which would be a true
      --  sentence about the wrong subject.
      declare
         Long : constant String (1 .. 4000) := [others => 'y'];
      begin
         Assert (Render_Status
                   ("{% for message in messages %}"
                    & "{% set a = '" & Long & "' %}"
                    & "{% set b = a + a %}{% set c = b + b %}"
                    & "{% set d = c + c %}{% set e = d + d %}{{ e }}"
                    & "{% endfor %}",
                    Messages => 8)
                 = E.Template_Variables_Too_Large,
                 "a template holding more text than the pool has was "
                 & "accepted, or refused as something else");
      end;

      --  And a long message through a template that holds it in a name, as
      --  most do on its way out: the pool is as long as the output, where
      --  a fixed sixty-four kilobytes refused a prompt of thirty thousand
      --  characters.
      declare
         type Room_Access is access String;
         procedure Free is new Ada.Unchecked_Deallocation (String, Room_Access);

         Long   : constant String (1 .. 100_000) := [others => 'y'];
         Item   : Tmpl.Compiled;
         Status : E.Error_Info;
         Talk   : Conv.History;
         Room   : Room_Access := new String (1 .. 120_000);
         Last   : Natural;
      begin
         Tmpl.Compile
           (Item,
            "{% for message in messages %}"
            & "{% set c = message['content'] %}{{ c }}{% endfor %}",
            Status => Status);
         Assert (E.Is_Ok (Status), "the holding template did not compile");
         Conv.Open (Talk, Status => Status);
         Conv.Append (Talk, Conv.User_Role, Long, Status);
         Assert (E.Is_Ok (Status), "a long message was not taken");
         Tmpl.Render (Item, Talk, "<s>", "</s>", True, Room.all, Last, Status);
         Assert (E.Is_Ok (Status),
                 "a long message held in a name was refused: "
                 & E.Error_Code'Image (Status.Code));
         Assert (Last = Long'Length and then Room (1 .. Last) = Long,
                 "a long message held in a name came out as"
                 & Natural'Image (Last) & " characters");
         Conv.Close (Talk);
         Tmpl.Close (Item);
         Free (Room);
      end;
   end Variable_Bounds_Hold;

   --  Every documented compile-time refusal happens.
   procedure Malformed_Templates_Are_Refused
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Bound : constant Natural :=
        Model_Runner.Limits.Default_Model_Limits.Max_Template_Bytes;
   begin
      --  Size. One byte over the stated limit is over it.
      declare
         Big : constant String (1 .. Bound + 1) := [others => 'x'];
      begin
         Assert (Compile_Status (Big) = E.Template_Too_Large,
                 "a template past the size limit was accepted");
      end;

      --  Instruction count. Each output tag costs an instruction, so a
      --  template well past Max_Instructions cannot compile.
      declare
         Piece : constant String := "{{ bos_token }}";
         Many  : String (1 .. (Tmpl.Max_Instructions + 100) * Piece'Length);
         Used  : Natural := 0;
      begin
         for Index in 1 .. Tmpl.Max_Instructions + 100 loop
            Many (Used + 1 .. Used + Piece'Length) := Piece;
            Used := Used + Piece'Length;
         end loop;
         Assert (Compile_Status (Many (1 .. Used)) = E.Template_Too_Large,
                 "a template past the instruction limit was accepted");
      end;

      --  A branch that has already been closed cannot be closed again. Both
      --  of these reached the code that patches the pending jump with
      --  nothing pending, and indexed instruction zero: a template from a
      --  model file crashing the compiler into an internal invariant
      --  violation, which the property sweep counted as an ordinary refusal
      --  and nobody looked at.
      Assert (Compile_Status
                ("{% if add_generation_prompt %}a{% else %}b{% else %}c"
                 & "{% endif %}") = E.Template_Unbalanced_Block,
              "a second else was accepted");
      Assert (Compile_Status
                ("{% if add_generation_prompt %}a{% else %}b"
                 & "{% elif add_generation_prompt %}c{% endif %}")
                = E.Template_Unbalanced_Block,
              "an elif after an else was accepted");

      --  Nesting. At the limit it compiles; one deeper it does not.
      --  Nothing to compile. A model whose template metadata is present and
      --  empty has said nothing, and rendering from it would produce a
      --  prompt with no conversation in it at all.
      Assert (Compile_Status ("") = E.Template_Missing,
              "an empty template compiled: "
              & E.Error_Code'Image (Compile_Status ("")));

      Assert (Compile_Status (Nested (Tmpl.Max_Depth)) = E.No_Error,
              "nesting at the documented depth was refused");
      Assert (Compile_Status (Nested (Tmpl.Max_Depth + 1))
              = E.Template_Nesting_Too_Deep,
              "nesting past the documented depth was accepted");

      --  Blocks that do not balance.
      Assert (Compile_Status ("{% endfor %}") = E.Template_Unbalanced_Block,
              "a stray endfor was accepted");
      Assert (Compile_Status ("{% endif %}") = E.Template_Unbalanced_Block,
              "a stray endif was accepted");
      Assert (Compile_Status ("{% for message in messages %}")
              = E.Template_Unbalanced_Block,
              "an unclosed for was accepted");
      Assert (Compile_Status ("{% if add_generation_prompt %}")
              = E.Template_Unbalanced_Block,
              "an unclosed if was accepted");
      Assert (Compile_Status ("{% for message in messages %}{% endif %}")
              = E.Template_Unbalanced_Block,
              "a for closed by endif was accepted");

      --  Constructs the engine does not implement are refused rather than
      --  ignored. An ignored tag would silently change the prompt.
      --
      --  Where the refusal happens is the whole design. A statement whose
      --  shape cannot be read is refused at compile time, because nothing
      --  after it can be trusted to mean anything. A value that cannot be
      --  computed is refused when it is asked for, because a template that
      --  never asks for it has asked for nothing wrong -- and every template
      --  shipped with a current model describes tool calling in branches a
      --  conversation of plain messages never enters.
      --  A loop walks whatever its operand is worth -- the conversation,
      --  a count, the tools, one turn's calls, a list or mapping read out
      --  of a schema or written in the template. A name never assigned is
      --  worth nothing, and is refused as it is in the output rather than
      --  walked as an empty list.
      Assert (Render_Status ("{% for item in whatever %}x{% endfor %}")
              = E.Template_Unknown_Variable,
              "iteration over a name never assigned was accepted");
      Assert (Render_Status ("{% for other in message.tool_calls %}x"
                             & "{% endfor %}")
              = E.No_Error,
              "a call loop binding a name that is not tool_call was "
              & "refused");
      --  raise_exception is the template refusing in its author's words,
      --  and the words are the diagnostic.
      Assert (Render_Status ("{{ raise_exception('no') }}")
              = E.Template_Refused,
              "raise_exception did not refuse");
      Assert (Render_Status ("{{ message.content | xmlattr }}")
              = E.Template_Unknown_Filter,
              "an unknown filter rendered");
      Assert (Render_Status ("{% set d = strftime_now('%d') %}{{ d }}")
              = E.No_Error,
              "strftime_now with a directive this engine has was refused");
      Assert (Render_Status ("{% set d = strftime_now('%Q') %}{{ d }}")
              = E.Template_Unsupported_Construct,
              "a function call rendered");
      Assert (Render_Status ("{{ never_assigned }}")
              = E.Template_Unknown_Variable,
              "reading a name the template never assigned rendered");

      --  The same constructs inside a branch the conversation does not enter
      --  cost nothing, which is the point of refusing late.
      Assert (Render_Status
                ("{% if tools %}{{ raise_exception('no') }}"
                 & "{% endif %}ok") = E.No_Error,
              "a refusal in an untaken branch stopped the render");

      --  A template cannot name a file. Nothing embedded in a model may cause
      --  another read, so the construct that would do it has to be refused
      --  rather than attempted.
      Assert (Compile_Status ("{% include 'other.jinja' %}")
              = E.Template_Unsupported_Construct,
              "an include was accepted");
      Assert (Compile_Status ("{% import 'other.jinja' as other %}")
              = E.Template_Unsupported_Construct,
              "an import was accepted");

      --  A filter keeps a diagnostic of its own: a reader can act on "this
      --  template uses a filter I do not have" where "unsupported
      --  expression" leaves them looking for the expression.
      Assert (Render_Status ("{{ bos_token | xmlattr }}")
              = E.Template_Unknown_Filter,
              "a filter was not reported as one");
      Assert (Render_Status ("{{ message.content | trim }}") = E.No_Error,
              "the trim filter was refused");

      --  Names the engine does not know are refused, not rendered empty;
      --  a field a turn has not got is empty, as Jinja prints its
      --  undefined, because that is what every template's "is defined"
      --  and unguarded read of an optional field are written against.
      Assert (Render_Status ("{{ nonsense }}") = E.Template_Unknown_Variable,
              "an unknown variable was accepted");
      Assert (Render_Status ("{{ message.nonsense }}") = E.No_Error,
              "a field a turn has not got was refused");

      --  Syntax that does not close.
      Assert (Compile_Status ("{{ bos_token ") = E.Template_Syntax_Error,
              "an unterminated expression was accepted");
      Assert (Compile_Status ("{% for message in messages ")
              = E.Template_Syntax_Error,
              "an unterminated tag was accepted");
   end Malformed_Templates_Are_Refused;

   --  Rendering is bounded in output and in time.
   --
   --  These two bounds are what stop a model file from turning a prompt into
   --  an unbounded write or an unbounded run.
   procedure Rendering_Is_Bounded
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Item     : Tmpl.Compiled;
      Messages : Conv.History;
      Status   : E.Error_Info;
      Last     : Natural;
   begin
      --  Output. The template writes more than the buffer holds.
      declare
         Target : String (1 .. 8);
      begin
         Tmpl.Compile
           (Item,
            "{% for message in messages %}0123456789{% endfor %}",
            Status => Status);
         Assert (E.Is_Ok (Status), "the output template did not compile");

         Fill (Messages, 4);
         Tmpl.Render
           (Item, Messages, "<s>", "</s>", False, Target, Last, Status);
         Assert (Status.Code = E.Template_Output_Too_Large,
                 "output past the buffer was accepted: "
                 & E.Error_Code'Image (Status.Code));
         Assert (Last = 0, "a refused render reported bytes written");
         Conv.Close (Messages);
         Tmpl.Close (Item);
      end;

      --  Output that fits exactly is not refused: the limit is a limit, not
      --  an off-by-one.
      declare
         Target : String (1 .. 40);
      begin
         Tmpl.Compile
           (Item,
            "{% for message in messages %}0123456789{% endfor %}",
            Status => Status);
         Fill (Messages, 4);
         Tmpl.Render
           (Item, Messages, "<s>", "</s>", False, Target, Last, Status);
         Assert (E.Is_Ok (Status),
                 "output that fits exactly was refused: "
                 & E.Error_Code'Image (Status.Code));
         Assert (Last = 40, "the whole output was not written");
         Conv.Close (Messages);
         Tmpl.Close (Item);
      end;

      --  Time. Nesting the message loop inside itself does not terminate on
      --  its own: with the bound raised to two thousand million, the render
      --  reached that count and was still at the seventh instruction of a
      --  twelve-instruction program. The iteration bound is not a safety
      --  margin here, it is the only thing that ends the render, and a model
      --  file carrying such a template would otherwise hang the program.
      declare
         Target : String (1 .. 1024);
      begin
         Tmpl.Compile (Item, Nested (6), Status => Status);
         Assert (E.Is_Ok (Status), "the nested template did not compile");

         Fill (Messages, 10);
         Tmpl.Render
           (Item, Messages, "<s>", "</s>", False, Target, Last, Status);
         Assert (Status.Code = E.Template_Iteration_Limit,
                 "a template past the iteration limit ran to completion: "
                 & E.Error_Code'Image (Status.Code));
         Assert (Last = 0, "a refused render reported bytes written");
         Conv.Close (Messages);
         Tmpl.Close (Item);
      end;
   end Rendering_Is_Bounded;

   ----------
   -- Name --
   ----------

   overriding function Name (T : Case_Type) return AUnit.Message_String is
      pragma Unreferenced (T);
   begin
      return AUnit.Format ("chat template");
   end Name;

   --  A caller can tighten the step bound, and the render says which bound
   --  stopped it.
   --
   --  Every other limit this program applies is a field a caller sets; this
   --  one was a constant in the engine until now. A caller rendering
   --  templates from files it does not trust may want a tighter bound than
   --  one rendering its own.
   procedure Render_Step_Bound_Is_A_Setting
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      Tight : constant Model_Runner.Limits.Model_Limits :=
        (Model_Runner.Limits.Default_Model_Limits with delta
           Max_Render_Iterations => 32);

      --  Nested loops over a conversation: the shape that runs away.
      Runaway : constant String :=
        "{% for message in messages %}{% for message in messages %}"
        & "{{ message.content }}{% endfor %}{% endfor %}";

      Item     : Tmpl.Compiled;
      Messages : Conv.History;
      Target   : String (1 .. 4_096);
      Last     : Natural;
      Status   : E.Error_Info;
   begin
      Conv.Open (Messages, Status => Status);
      Assert (E.Is_Ok (Status), "the conversation did not open");
      Fill (Messages, 8);

      Tmpl.Compile (Item, Runaway, Bounds => Tight, Status => Status);
      Assert (E.Is_Ok (Status),
              "the template did not compile: "
              & E.Error_Code'Image (Status.Code));

      Tmpl.Render (Item, Messages, "<s>", "</s>", True, Target, Last, Status);
      Assert (Status.Code = E.Template_Iteration_Limit,
              "a render past the tightened bound was allowed: "
              & E.Error_Code'Image (Status.Code));
      Assert (Last = 0, "a refused render reported writing something");

      Tmpl.Close (Item);

      --  And the same template under the default bound gets further: the
      --  setting is what stopped it, not the template being impossible.
      Tmpl.Compile (Item, Runaway, Status => Status);
      Assert (E.Is_Ok (Status), "the template did not compile a second time");

      Tmpl.Render (Item, Messages, "<s>", "</s>", True, Target, Last, Status);
      Assert (E.Is_Ok (Status) or else Status.Code /= E.Template_Iteration_Limit,
              "the default bound stopped a render that fits in it");

      Tmpl.Close (Item);
      Conv.Close (Messages);
   end Render_Step_Bound_Is_A_Setting;

   --  Any template at all is answered, and a failed render writes nothing.
   --
   --  The engine's own bounds are checked by cases chosen to reach them. This
   --  assembles templates from fragments instead -- balanced and unbalanced,
   --  nested and interleaved, with tags a person writing cases would not put
   --  next to each other -- and renders whatever compiles against
   --  conversations of varying shape into buffers of varying size.
   --
   --  Two properties, both of which the rest of the engine relies on. Neither
   --  compiling nor rendering may raise: a template comes out of a model file
   --  and a fault here would be a file taking the process down. And a render
   --  that fails must report writing nothing, because the caller emits Last
   --  bytes and would otherwise emit whatever the buffer held.
   --
   --  This is most of the suite's running time, and the reason is
   --  compilation rather than anything about the templates: each one
   --  allocates a program of four thousand instructions and initialises it,
   --  which is around ten milliseconds and happens two thousand times.
   --  Rendering all of them costs well under a second, measured by removing
   --  it. Of the two thousand, about fifteen hundred compile and eight
   --  hundred and fifty render.
   --
   --  So the seconds are the price of two thousand compilations, not of the
   --  runaway renders. Cutting the case count is the only thing that would
   --  buy them back, and it would buy less coverage with them.
   procedure Any_Template_Is_Answered
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Interfaces.Unsigned_64;

      State : Interfaces.Unsigned_64 := 2_718_281_828_459_045_235;

      function Draw (Bound : Positive) return Natural is
      begin
         State := State xor Interfaces.Shift_Left (State, 13);
         State := State xor Interfaces.Shift_Right (State, 7);
         State := State xor Interfaces.Shift_Left (State, 17);
         return Natural (State mod Interfaces.Unsigned_64 (Bound));
      end Draw;

      --  Fragments of the supported grammar, and of what is nearly it.
      function Body_Fragment (Which : Natural) return String is
      begin
         case Which is
            when 0 => return "{{ message.role }}";
            when 1 => return "{{ message.content }}";
            when 2 => return "{{ bos_token }}";
            when 3 => return "{{ eos_token }}";
            when 4 => return "{{ loop.first }}";
            when 5 => return "{{ loop.index }}";
            when 6 => return "text";
            when 7 => return "{{- bos_token -}}";
            when others => return "{{ message['content'] }}";
         end case;
      end Body_Fragment;

      Answered : Natural := 0;
      Compiled : Natural := 0;
      Rendered : Natural := 0;
      Refused  : Natural := 0;
      Internal : Natural := 0;
   begin
      for Case_Number in 1 .. 2_000 loop
         declare
            Source : String (1 .. 512);
            Filled : Natural := 0;
            Open_Blocks : array (1 .. 8) of Natural := [others => 0];
            Depth  : Natural := 0;

            --  Append a fragment if there is room for it.
            procedure Put (Part : String) is
            begin
               if Filled + Part'Length <= Source'Length then
                  Source (Filled + 1 .. Filled + Part'Length) := Part;
                  Filled := Filled + Part'Length;
               end if;
            end Put;
         begin
            --  Built balanced, so that most of them compile and the render
            --  is what is being examined. A generator that mostly produced
            --  templates the compiler rejects would be testing the compiler
            --  and calling it a test of rendering.
            for Step in 1 .. 4 + Draw (5) loop
               case Draw (10) is
                  when 0 | 1 =>
                     if Depth < Open_Blocks'Length then
                        Depth := Depth + 1;
                        Open_Blocks (Depth) := 0;
                        Put ("{% for message in messages %}");
                     end if;

                  when 2 =>
                     if Depth < Open_Blocks'Length then
                        Depth := Depth + 1;
                        Open_Blocks (Depth) := 1;
                        Put ("{% if add_generation_prompt %}");
                     end if;

                  when 3 =>
                     if Depth > 0 and then Open_Blocks (Depth) = 1 then
                        Put ("{% else %}");
                     end if;

                  when others =>
                     Put (Body_Fragment (Draw (9)));
               end case;
            end loop;

            --  Close what was opened, innermost first.
            while Depth > 0 loop
               Put ((if Open_Blocks (Depth) = 0
                     then "{% endfor %}" else "{% endif %}"));
               Depth := Depth - 1;
            end loop;

            --  One in four is then broken on purpose, so the refusals are
            --  reached by more than accident.
            if Draw (4) = 0 and then Filled > 12 then
               Filled := Filled - Draw (12);
            end if;

            declare
               Item     : Tmpl.Compiled;
               Status   : E.Error_Info;
               Messages : Conv.History;
               Outcome  : E.Error_Info;

               --  Small buffers on purpose: a loop over messages emitting
               --  their content overruns them, which is the failing render
               --  this is here to watch.
               Room     : constant Natural :=
                 (if Draw (2) = 0 then 1 + Draw (24) else 1 + Draw (256));
               Target   : String (1 .. Room) := [others => '?'];
               Last     : Natural;
            begin
               Tmpl.Compile (Item, Source (1 .. Filled), Status => Status);
               Answered := Answered + 1;

               if Status.Code = E.Internal_Invariant_Violated then
                  Internal := Internal + 1;
               end if;

               if E.Is_Ok (Status) then
                  Compiled := Compiled + 1;
                  Fill (Messages, 1 + Draw (4));

                  Tmpl.Render
                    (Item, Messages, "<s>", "</s>",
                     Draw (2) = 0, Target, Last, Outcome);

                  if Outcome.Code = E.Internal_Invariant_Violated then
                     Internal := Internal + 1;
                  end if;

                  if E.Is_Ok (Outcome) then
                     Rendered := Rendered + 1;
                     Assert (Last <= Target'Length,
                             "case" & Natural'Image (Case_Number)
                             & " reported writing more than the buffer holds:"
                             & Natural'Image (Last));
                  else
                     Refused := Refused + 1;
                     --  The caller emits Last bytes. A failed render that
                     --  left a count behind would emit whatever was in the
                     --  buffer, which here is a row of question marks and in
                     --  the engine is the previous turn.
                     Assert (Last = 0,
                             "case" & Natural'Image (Case_Number)
                             & " failed and still reported"
                             & Natural'Image (Last) & " bytes");
                  end if;

                  Conv.Close (Messages);
               end if;

               Tmpl.Close (Item);
            end;
         end;
      end loop;

      --  Both paths must be reached, or this passes by never rendering.
      --  Measured when written: about fifteen hundred of two thousand
      --  compile, of which roughly half render and half overrun their buffer.
      --  No generated template may reach an internal invariant violation.
      --  That code means the engine found a state it believes impossible,
      --  and a file deciding when that happens is the thing this sweep is
      --  for. Twenty-three of two thousand did, counted as refusals.
      Assert (Internal = 0,
              Natural'Image (Internal)
              & " generated templates reached an internal invariant "
              & "violation");

      Assert (Compiled > 500,
              "too few templates compiled to be testing rendering:"
              & Natural'Image (Compiled));
      Assert (Rendered > 100 and then Refused > 100,
              "the render outcomes are too one-sided to hold both:"
              & Natural'Image (Rendered) & " ok," & Natural'Image (Refused)
              & " refused");
      Assert (Answered = 2_000,
              "only" & Natural'Image (Answered)
              & " of two thousand templates were answered");
   end Any_Template_Is_Answered;

   --------------------
   -- Register_Tests --
   --------------------

   --  What the template a current model ships needs beyond what the subset
   --  held, said as the answers rather than as the constructs.
   --
   --  Every string below was rendered by the implementation the template was
   --  written for and copied here, which is the only way a comparison of
   --  this kind means anything: an expected answer worked out from the
   --  engine's own reading of the template agrees with the engine by
   --  construction. What settles the whole template rather than these pieces
   --  is `tests render` against that implementation, which is what
   --  docs/reference-runtime.md is for.
   procedure Modern_Constructs_Render
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      type Expectation is record
         Source : access constant String;
         Answer : access constant String;
      end record;

      --  A holder with named fields, and a field assigned inside a loop
      --  outliving it -- which is the whole reason a template asks for one.
      Space_Source : aliased constant String :=
        "{%- set ns = namespace(seen=false, last=messages|length - 1) %}"
        & "{%- for message in messages %}"
        & "{%- if message.role == 'assistant' %}{%- set ns.seen = true %}"
        & "{%- endif %}{%- endfor %}"
        & "[{{ ns.last }}|{% if ns.seen %}yes{% else %}no{% endif %}]";
      Space_Answer : aliased constant String := "[1|yes]";

      --  Counting rather than walking a list, backwards, which no list can
      --  express and which a template uses to find the last question asked.
      Range_Source : aliased constant String :=
        "{%- for index in range(messages|length - 1, -1, -1) %}"
        & "{%- set message = messages[index] %}"
        & "[{{ message.role }}]{%- endfor %}";
      Range_Answer : aliased constant String := "[assistant][user]";

      --  A position worked out rather than written, and the field named
      --  either way round.
      Indexed_Source : aliased constant String :=
        "{%- for message in messages %}"
        & "{%- if loop.index0 > 0 and messages[loop.index0 - 1].role != 'x' %}"
        & "[{{ messages[0]['role'] }}/{{ messages[1].role }}]"
        & "{%- endif %}{%- endfor %}";
      Indexed_Answer : aliased constant String := "[user/assistant]";

      --  Text inside text, which is the same word as the test that asks
      --  whether a message carries a field and a different question.
      Inside_Source : aliased constant String :=
        "{%- for message in messages %}"
        & "[{% if 'B' in message.content %}y{% else %}n{% endif %}"
        & "{% if 'q' not in message.content %}!{% endif %}]"
        & "{%- endfor %}";
      Inside_Answer : aliased constant String := "[n!][y!]";

      --  Order, and the two words a template writes to tell a flag set to
      --  false from one never set at all. A length is a number and not
      --  text, as the language has it.
      Order_Source : aliased constant String :=
        "{%- set n = messages|length %}"
        & "[{% if n > 1 %}a{% endif %}{% if n >= 2 %}b{% endif %}"
        & "{% if n < 2 %}c{% endif %}{% if n <= 2 %}d{% endif %}"
        & "{% if missing is defined %}e{% endif %}"
        & "{% if n is string %}f{% endif %}{% if n | string is string %}g"
        & "{% endif %}]";
      Order_Answer : aliased constant String := "[abdg]";

      --  A reply that carries its reasoning in a marked block, taken apart
      --  the way the template that writes such replies takes it apart: four
      --  methods in a row, each on what the one before it answered.
      Methods_Source : aliased constant String :=
        "{%- for message in messages %}{%- if message.role == 'assistant' %}"
        & "{%- set body = message.content.split('</think>')[-1].lstrip('|') %}"
        & "{%- set why = message.content.split('</think>')[0]"
        & ".rstrip('|').split('<think>')[-1].lstrip('|') %}"
        & "[{{ why }}][{{ body }}]{%- endif %}{%- endfor %}";
      Methods_Answer : aliased constant String := "[r][Blue.]";

      --  A loop over the conversation whose variable is not called
      --  message, which is how the template a current mixture ships walks
      --  it backwards: the name it binds is unused and it says which
      --  message it means with a set of its own.
      Walk_Source : aliased constant String :=
        "{%- for forward in messages %}"
        & "{%- set message = messages[loop.index0] %}"
        & "[{{ message.role }}]{%- endfor %}";
      Walk_Answer : aliased constant String := "[user][assistant]";

      --  And what such a loop does to the name it does not bind: nothing.
      --  A message bound before it is the message bound after it, which is
      --  what the language says and what a loop binding as it went would
      --  quietly undo.
      Unbound_Source : aliased constant String :=
        "{%- set message = messages[1] %}"
        & "{%- for forward in messages %}{%- endfor %}"
        & "[{{ message.role }}]";
      Unbound_Answer : aliased constant String := "[assistant]";

      --  A sum with brackets round part of it, which is how a template
      --  counts back from the end of a conversation. Brackets after a minus
      --  turn the joins inside them round, because that is what taking a
      --  sum away comes to.
      Group_Source : aliased constant String :=
        "{%- set last = (messages|length - 1) - 0 %}"
        & "[{{ last }}][{{ 10 - (3 - 1) }}]";
      Group_Answer : aliased constant String := "[1][8]";

      --  A choice written on one line, which a template writes where a turn
      --  may not carry the field it is after.
      Choice_Source : aliased constant String :=
        "{%- for message in messages %}"
        & "{%- set who = 'asked' if message.role == 'user' else 'answered' %}"
        & "[{{ who }}]{%- endfor %}";
      Choice_Answer : aliased constant String := "[asked][answered]";

      --  Cuts at a position rather than at a marker, counted from either
      --  end, which is how a template asks whether a turn begins and ends
      --  with the markers a tool's answer is wrapped in.
      Cut_Source : aliased constant String :=
        "[{{ messages[0].content[:2] }}][{{ messages[0].content[2:] }}]"
        & "[{{ messages[0].content[1:3] }}][{{ messages[0].content[-2:] }}]";
      Cut_Answer : aliased constant String := "[he][llo][el][lo]";

      --  Which side of a cut is wanted, said by a filter rather than by a
      --  position. The same question either way round.
      Side_Source : aliased constant String :=
        "{%- for message in messages %}{%- if message.role == 'assistant' %}"
        & "[{{ message.content.split('</think>')|last }}]"
        & "[{{ message.content.split('<think>')|first }}]"
        & "{%- endif %}{%- endfor %}";
      Side_Answer : aliased constant String := "[|Blue.][]";

      Filters_Source : aliased constant String :=
        "[{{ ''|default('x', true) }}][{{ 'a'|default('x') }}]"
        & "[{{ 'abc'|length }}][{{ '12'|int }}]"
        & "[{{ 'a&<>""'|replace('&', 'and') }}]";
      Filters_Answer : aliased constant String :=
        "[x][a][3][12][aand<>""]";

      Tests_Source : aliased constant String :=
        "{% if missing is undefined %}u{% endif %}"
        & "{% if 'x' is string %}s{% endif %}"
        & "{% if 2 is number %}n{% endif %}"
        & "{% if messages is iterable %}i{% endif %}"
        & "{% if true is true %}t{% endif %}"
        & "{% if false is false %}f{% endif %}"
        & "{% if 3 is odd %}o{% endif %}"
        & "{% if 4 is even %}e{% endif %}"
        & "{% if 'abc' is lower %}l{% endif %}"
        & "{% if 'ABC' is upper %}U{% endif %}"
        & "{% if 2 is equalto 2 %}q{% endif %}"
        & "{% if 1 is lt 2 %}a{% endif %}"
        & "{% if 2 is le 2 %}b{% endif %}"
        & "{% if 3 is gt 2 %}c{% endif %}"
        & "{% if 3 is ge 3 %}d{% endif %}";
      Tests_Answer : aliased constant String := "usnitfoelUqabcd";

      Math_Source : aliased constant String :=
        "[{{ 2 ** 3 }}][{{ 8 / 2 }}][{{ 9 // 2 }}][{{ 9 % 4 }}]";
      Math_Answer : aliased constant String := "[8][4.0][4][1]";

      Wanted : constant array (1 .. 15) of Expectation :=
        [(Space_Source'Access, Space_Answer'Access),
         (Range_Source'Access, Range_Answer'Access),
         (Indexed_Source'Access, Indexed_Answer'Access),
         (Inside_Source'Access, Inside_Answer'Access),
         (Order_Source'Access, Order_Answer'Access),
         (Methods_Source'Access, Methods_Answer'Access),
         (Walk_Source'Access, Walk_Answer'Access),
         (Unbound_Source'Access, Unbound_Answer'Access),
         (Group_Source'Access, Group_Answer'Access),
         (Choice_Source'Access, Choice_Answer'Access),
         (Cut_Source'Access, Cut_Answer'Access),
         (Side_Source'Access, Side_Answer'Access),
         (Filters_Source'Access, Filters_Answer'Access),
         (Tests_Source'Access, Tests_Answer'Access),
         (Math_Source'Access, Math_Answer'Access)];

      Item     : Tmpl.Compiled;
      Messages : Conv.History;
      Status   : E.Error_Info;
      Target   : String (1 .. 2048);
      Last     : Natural;
   begin
      for Each of Wanted loop
         Tmpl.Compile (Item, Each.Source.all, Status => Status);
         Assert (E.Is_Ok (Status),
                 "a template the models ship did not compile: "
                 & E.Error_Code'Image (Status.Code) & " -- "
                 & Each.Source.all);

         Conv.Open (Messages, Status => Status);
         Conv.Append (Messages, Conv.User_Role, "hello", Status);
         Conv.Append
           (Messages, Conv.Assistant_Role,
            "<think>|r|</think>|Blue.", Status);

         Tmpl.Render
           (Item, Messages, "<s>", "</s>", False, Target, Last, Status);
         Assert (E.Is_Ok (Status),
                 "it did not render: " & E.Error_Code'Image (Status.Code)
                 & " -- " & Each.Source.all);
         Assert (Target (1 .. Last) = Each.Answer.all,
                 "rendered [" & Target (1 .. Last) & "] where the answer is ["
                 & Each.Answer.all & "] -- " & Each.Source.all);

         Conv.Close (Messages);
         Tmpl.Close (Item);
      end loop;

      --  A name the template never assigned is nothing when a condition asks
      --  about it and an error when the output does. Both matter: a template
      --  writes "if tools" to find out whether it was given any, and a
      --  template that prints a name it never wrote would put the empty
      --  string where it meant text and say nothing about it.
      Assert (Render_Status ("{% if never %}x{% endif %}") = E.No_Error,
              "a condition asking about a name never assigned was refused");
      Assert (Render_Status ("{% if message.tool_calls %}x{% endif %}")
              = E.No_Error,
              "a condition asking about a field a message has not got was "
              & "refused");
      Assert (Render_Status ("{{ never }}") = E.Template_Unknown_Variable,
              "output reading a name never assigned was accepted");

      --  A loop over the conversation may call its variable what it likes
      --  and read a turn's fields through that name, as Jinja does.
      Assert (Render_Status
                ("{% for other in messages %}{{ other.role }}{% endfor %}")
              = E.No_Error,
              "a field read off a loop's own name was refused");

      --  A cut nothing said the side of is a list, printed as Python
      --  prints one.
      Assert (Render_Status ("{{ 'a</think>b'.split('</think>') }}")
              = E.No_Error,
              "a cut with neither end asked for was refused");
      Assert (Render_Status ("{{ 'a</think>b'.split('</think>')|last }}")
              = E.No_Error,
              "a cut whose side a filter names was refused");
   end Modern_Constructs_Render;

   --  What a turn asked for, written as the template writes it.
   --
   --  A model that calls a tool writes the call in the spelling its template
   --  told it to. Kept as text, that spelling is what reaches the model on
   --  the next turn; kept as a call, the template writes it again -- and the
   --  two are not the same bytes, which is the whole reason a template has a
   --  branch for it.
   --
   --  Everything below is what the Qwen3 file uses in that branch, written
   --  here so the test owns what it tests: the question, the loop, the two
   --  fields, the "is string" that tells a value it may print from one it
   --  must encode, and the branch for a call shape this engine does not hold
   --  -- which must not be entered rather than must not exist.
   procedure Tool_Calls_Render_As_Calls
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      LF : constant Character := Character'Val (10);

      Source : constant String :=
        "{%- for message in messages %}"
        & "{%- if message.role == 'user' %}"
        & "<|user|>{{ message.content }}"
        & "{%- elif message.role == 'assistant' %}"
        & "<|assistant|>{{ message.content }}"
        & "{%- if message.tool_calls %}"
        & "{%- for tool_call in message.tool_calls %}"
        & "{%- if (loop.first and message.content) or (not loop.first) %}"
        & "{{- '|' }}"
        & "{%- endif %}"
        & "{%- if tool_call.function %}"
        & "{%- set tool_call = tool_call.function %}"
        & "{%- endif %}"
        & "{{- '<call>{""name"": ""' }}{{- tool_call.name }}"
        & "{{- '"", ""arguments"": ' }}"
        & "{%- if tool_call.arguments is string %}"
        & "{{- tool_call.arguments }}"
        & "{%- else %}"
        & "{{- tool_call.arguments | tojson }}"
        & "{%- endif %}"
        & "{{- '}</call>' }}"
        & "{%- endfor %}"
        & "{%- endif %}"
        & "{%- elif message.role == 'tool' %}"
        & "{%- if loop.first or (messages[loop.index0 - 1].role != 'tool') %}"
        & "<|user|>"
        & "{%- endif %}"
        & "<answer>{{ message.content }}</answer>"
        & "{%- if loop.last or (messages[loop.index0 + 1].role != 'tool') %}"
        & "<|end|>"
        & "{%- endif %}"
        & "{%- endif %}"
        & "{%- endfor %}";

      --  What the model wrote, in the spelling its template asked for.
      Reply : constant String :=
        "Checking." & LF
        & "<tool_call>" & LF
        & "{""name"": ""get_weather"", ""arguments"": {""city"": ""Paris""}}"
        & LF & "</tool_call>";

      Item     : Tmpl.Compiled;
      Messages : Conv.History;
      Status   : E.Error_Info;
      Reading  : E.Error_Info;
      Target   : String (1 .. 1024);
      Last     : Natural;
   begin
      Tmpl.Compile (Item, Source, Status => Status);
      Assert (E.Is_Ok (Status),
              "the tool-call branch did not compile: "
              & E.Error_Code'Image (Status.Code));

      Conv.Open (Messages, Status => Status);
      Conv.Append (Messages, Conv.User_Role, "w?", Status);
      Conv.Append_Reply (Messages, Reply, Status, Reading);
      Assert (E.Is_Ok (Status) and then E.Is_Ok (Reading),
              "a reply carrying a call was not taken into the conversation");

      --  The reply came apart where the model stopped speaking: the text is
      --  the turn's content, the call is beside it, and the newline between
      --  them belongs to neither.
      Assert (Conv.Content_At (Messages, 2) = "Checking.",
              "the spoken part of a reply was kept wrong: "
              & Conv.Content_At (Messages, 2));
      Assert (Conv.Call_Count (Messages, 2) = 1,
              "a reply with one call produced"
              & Natural'Image (Conv.Call_Count (Messages, 2)));
      Assert (Conv.Call_Name (Messages, 2, 1) = "get_weather",
              "the call named " & Conv.Call_Name (Messages, 2, 1));
      Assert (Conv.Call_Arguments (Messages, 2, 1) = "{""city"": ""Paris""}",
              "the call's arguments were kept as "
              & Conv.Call_Arguments (Messages, 2, 1));
      Assert (Conv.Call_Count (Messages, 1) = 0,
              "a turn nobody called from carries calls");

      --  Two answers handed back, which the template folds into one turn.
      --  That fold is written as messages[loop.index0 + 1], and a plus that
      --  ran two numbers together rather than adding them would end the
      --  first answer's turn and open none for the second.
      Conv.Append (Messages, Conv.Tool_Role, "18", Status);
      Conv.Append (Messages, Conv.Tool_Role, "22", Status);
      Assert (E.Is_Ok (Status), "a tool answer was not appended");

      Tmpl.Render (Item, Messages, "<s>", "</s>", False, Target, Last, Status);
      Assert (E.Is_Ok (Status),
              "rendering a conversation with calls failed: "
              & E.Error_Code'Image (Status.Code));
      Assert (Target (1 .. Last)
              = "<|user|>w?<|assistant|>Checking.|"
                & "<call>{""name"": ""get_weather"", ""arguments"": "
                & "{""city"": ""Paris""}}</call>"
                & "<|user|><answer>18</answer><answer>22</answer><|end|>",
              "rendered the wrong text: " & Target (1 .. Last));

      --  A dropped turn takes its calls with it, and the turn appended after
      --  it must not inherit them.
      Conv.Drop_Last (Messages, 3);
      Conv.Append (Messages, Conv.Assistant_Role, "plain", Status);
      Assert (Conv.Call_Count (Messages, 2) = 0,
              "a turn appended after a dropped one inherited its calls");

      Tmpl.Render (Item, Messages, "<s>", "</s>", False, Target, Last, Status);
      Assert (Target (1 .. Last) = "<|user|>w?<|assistant|>plain",
              "a dropped call still rendered: " & Target (1 .. Last));

      Conv.Close (Messages);

      --  A reply that called nothing is the turn it always was, and a reply
      --  that is nothing but a call is a turn with nothing said in it.
      Conv.Open (Messages, Status => Status);
      Conv.Append (Messages, Conv.User_Role, "w?", Status);
      Conv.Append_Reply (Messages, "just talking", Status, Reading);
      Assert (E.Is_Ok (Status) and then Conv.Call_Count (Messages, 2) = 0,
              "a reply with no call in it was taken apart anyway");
      Conv.Append (Messages, Conv.User_Role, "w again?", Status);
      Conv.Append_Reply
        (Messages,
         "<tool_call>{""name"": ""get_weather"", ""arguments"": {}}"
         & "</tool_call>",
         Status, Reading);
      Assert (E.Is_Ok (Status), "a reply of nothing but a call was refused");
      Assert (Conv.Content_At (Messages, 4) = "",
              "a reply of nothing but a call said something: "
              & Conv.Content_At (Messages, 4));

      Tmpl.Render (Item, Messages, "<s>", "</s>", False, Target, Last, Status);
      Assert (Target (1 .. Last)
              = "<|user|>w?<|assistant|>just talking"
                & "<|user|>w again?<|assistant|>"
                & "<call>{""name"": ""get_weather"", ""arguments"": {}}"
                & "</call>",
              "a reply that only called rendered wrong: " & Target (1 .. Last));

      --  And a system message set afterwards, which rebuilds the whole
      --  history: the calls have to survive being rebuilt, or a template
      --  loses them the moment a caller changes the system message.
      Conv.Set_System (Messages, "Be brief.", Status);
      Assert (E.Is_Ok (Status), "setting the system message failed");
      Assert (Conv.Call_Count (Messages, 5) = 1,
              "rebuilding the history lost a turn's calls");
      Assert (Conv.Call_Name (Messages, 5, 1) = "get_weather",
              "rebuilding the history renamed a call");

      Conv.Close (Messages);
      Tmpl.Close (Item);
   end Tool_Calls_Render_As_Calls;

   --  A name given the value of another name keeps it.
   --
   --  The template a reasoning model ships walks its conversation backwards
   --  to find the last question in it, and writes down the loop's counter
   --  when it finds one. That counter is reassigned every time round the
   --  loop; a name that held the counter's own storage rather than a copy of
   --  what it said quietly became the current position -- so the last
   --  question was found at position zero, every reply before it was resent
   --  with its reasoning still in it, and nothing anywhere reported a fault.
   procedure A_Copied_Name_Keeps_What_It_Copied
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Source : constant String :=
        "{%- set ns = namespace(found=true, at=messages|length - 1) %}"
        & "{%- for index in range(ns.at, -1, -1) %}"
        & "{%- set message = messages[index] %}"
        & "{%- if ns.found and message.role == 'user' %}"
        & "{%- set ns.found = false %}"
        & "{%- set ns.at = index %}"
        & "{%- endif %}"
        & "{%- endfor %}"
        & "at={{ ns.at }}";

      Item     : Tmpl.Compiled;
      Messages : Conv.History;
      Status   : E.Error_Info;
      Target   : String (1 .. 256);
      Last     : Natural;
   begin
      Tmpl.Compile (Item, Source, Status => Status);
      Assert (E.Is_Ok (Status),
              "the backwards walk did not compile: "
              & E.Error_Code'Image (Status.Code));

      Conv.Open (Messages, Status => Status);
      Conv.Append (Messages, Conv.User_Role, "one", Status);
      Conv.Append (Messages, Conv.Assistant_Role, "two", Status);
      Conv.Append (Messages, Conv.User_Role, "three", Status);

      Tmpl.Render (Item, Messages, "<s>", "</s>", False, Target, Last, Status);
      Assert (E.Is_Ok (Status),
              "the backwards walk failed: " & E.Error_Code'Image (Status.Code));
      Assert (Target (1 .. Last) = "at=2",
              "the last question was found at the wrong position: "
              & Target (1 .. Last));

      Conv.Close (Messages);
      Tmpl.Close (Item);
   end A_Copied_Name_Keeps_What_It_Copied;

   --  What a caller offers and what the model writes back are read, or
   --  refused by name.
   --
   --  A tool definition arrives as a caller's file and a call arrives as a
   --  model's text, which is to say neither is trusted. Every refusal here
   --  is a promise that a particular wrong input is turned away and said so;
   --  a refusal nothing reaches is a promise nobody has checked.
   procedure Tool_Definitions_Are_Read_Or_Refused
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Tools renames Model_Runner.Tools;

      Offered : Tools.Definitions;
      Asked   : Tools.Calls;
      Status  : E.Error_Info;

      --  A list of Count tools, each named and nothing else.
      function Many (Count : Positive) return String is
         Room : String (1 .. 64 * Count + 2);
         Used : Natural := 0;

         procedure Put (Value : String) is
         begin
            Room (Used + 1 .. Used + Value'Length) := Value;
            Used := Used + Value'Length;
         end Put;
      begin
         Put ("[");
         for Index in 1 .. Count loop
            if Index > 1 then
               Put (",");
            end if;
            Put ("{""name"": ""t""}");
         end loop;
         Put ("]");
         return Room (1 .. Used);
      end Many;
   begin
      --  What is read.
      Tools.Read
        (Offered,
         "[{""type"": ""function"", ""function"": {""name"": ""weather"","
         & " ""parameters"": {""type"": ""object""}}}]",
         Status);
      Assert (E.Is_Ok (Status),
              "a definition a caller would write was refused: "
              & E.Error_Code'Image (Status.Code));
      Assert (Tools.Count (Offered) = 1 and then Tools.Offers (Offered, "weather"),
              "the definition was read under another name");

      --  One object rather than a list of them, which is what a caller with
      --  one tool writes and what refusing would make them wrap.
      Tools.Read (Offered, "{""name"": ""weather""}", Status);
      Assert (E.Is_Ok (Status) and then Tools.Count (Offered) = 1,
              "one tool written on its own was refused");

      --  And what is not.
      Tools.Read (Offered, "", Status);
      Assert (Status.Code = E.Tools_Invalid_JSON,
              "nothing at all was read as a tool: "
              & E.Error_Code'Image (Status.Code));

      Tools.Read (Offered, "[1]", Status);
      Assert (Status.Code = E.Tools_Not_An_Object,
              "a number was read as a tool: "
              & E.Error_Code'Image (Status.Code));

      Tools.Read (Offered, "[{""description"": ""nameless""}]", Status);
      Assert (Status.Code = E.Tools_Missing_Name,
              "a tool nobody can name was offered: "
              & E.Error_Code'Image (Status.Code));

      Tools.Read (Offered, Many (Tools.Max_Definitions + 1), Status);
      Assert (Status.Code = E.Tools_Too_Many,
              "more tools than this build carries were read: "
              & E.Error_Code'Image (Status.Code));

      declare
         --  One definition larger than the room every definition has
         --  together.
         Wide : String (1 .. Tools.Max_Definition_Bytes + 64) :=
           [others => 'x'];
      begin
         Wide (1 .. 20) := "{""name"": ""a"", ""d"": """;
         Wide (Wide'Last - 1 .. Wide'Last) := """}";
         Tools.Read (Offered, Wide, Status);
         Assert (Status.Code = E.Tools_Too_Large,
                 "a definition larger than the pool was read: "
                 & E.Error_Code'Image (Status.Code));
      end;

      declare
         --  Nested deeper than this build reads. A schema nests as deeply as
         --  its author wrote it, and this is where a file that nests without
         --  end stops being read.
         Deep : String (1 .. 200) := [others => '['];
         Used : constant Natural := 40;
      begin
         Deep (Used + 1 .. Used + Used) := [others => ']'];
         Tools.Read
           (Offered,
            "[{""name"": ""a"", ""p"": " & Deep (1 .. 2 * Used) & "}]",
            Status);
         Assert (Status.Code = E.Tools_Nesting_Too_Deep,
                 "a definition nesting without end was read: "
                 & E.Error_Code'Image (Status.Code));
      end;

      Tools.Close (Offered);

      --  The calls read back out of a reply. A reply with no block in it
      --  carries no calls and is not an error: a model asked a question it
      --  can answer itself answers it.
      Tools.Read_Calls (Asked, "just talking", Status);
      Assert (E.Is_Ok (Status) and then Tools.Count (Asked) = 0,
              "a plain reply was read as a call");

      Tools.Read_Calls
        (Asked,
         "<tool_call>{""name"": ""weather"", ""arguments"": "
         & "{""city"": ""Paris""}}</tool_call>",
         Status);
      Assert (E.Is_Ok (Status) and then Tools.Count (Asked) = 1
              and then Tools.Called (Asked, 1) = "weather"
              and then Tools.Arguments (Asked, 1) = "{""city"": ""Paris""}",
              "a call the template asked the model to write was not read");

      --  Arguments written as a string holding JSON, which is how some
      --  models answer: read back out of the string and written the one way,
      --  so that a caller sees the arguments and not the quoting.
      Tools.Read_Calls
        (Asked,
         "<tool_call>{""name"": ""weather"", ""arguments"": "
         & """{\""city\"": \""Paris\""}""}</tool_call>",
         Status);
      Assert (E.Is_Ok (Status)
              and then Tools.Arguments (Asked, 1) = "{""city"": ""Paris""}",
              "quoted arguments were handed on with their quoting: "
              & Tools.Arguments (Asked, 1));

      Tools.Read_Calls (Asked, "<tool_call>{}</tool_call>", Status);
      Assert (Status.Code = E.Tools_Call_Malformed,
              "a call naming no function was read: "
              & E.Error_Code'Image (Status.Code));

      Tools.Read_Calls (Asked, "<tool_call>{""name"": ""a""", Status);
      Assert (Status.Code = E.Tools_Call_Malformed,
              "a reply that stopped in the middle of a call was read as "
              & "no call at all: " & E.Error_Code'Image (Status.Code));

      Tools.Close (Asked);
   end Tool_Definitions_Are_Read_Or_Refused;

   --  Compaction drops the oldest turns and keeps the shape a model reads:
   --  the system message, the task, and a coherent recent tail whose calls
   --  and results still belong together.
   procedure Compaction_Keeps_The_Shape
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Conv.Role;
      Messages : Conv.History;
      Status   : E.Error_Info;
      Dropped  : Natural;
   begin
      Conv.Open (Messages, Status => Status);
      Assert (E.Is_Ok (Status), "the history would not open");

      --  A system message, the task, then five rounds of an assistant call
      --  and a tool answer.
      Conv.Append (Messages, Conv.System_Role, "Be brief.", Status);
      Conv.Append (Messages, Conv.User_Role, "the task", Status);
      for Round in 1 .. 5 loop
         Conv.Append_Asking
           (Messages, "step" & Integer'Image (Round), Status);
         Conv.Append_Call
           (Messages, "calc", "{""n"":" & Integer'Image (Round) & "}",
            Status);
         Conv.Append
           (Messages, Conv.Tool_Role, "result" & Integer'Image (Round),
            Status);
      end loop;
      Assert (Conv.Length (Messages) = 12, "the history is not twelve turns");

      --  Keep a recent tail; the boundary lands on a tool answer and is
      --  pulled back to the assistant turn that produced it, so no orphan
      --  result leads the tail.
      Conv.Compact (Messages, Keep_Recent => 3, Dropped => Dropped);
      --  Twelve turns: the system message, the task, and the last
      --  round-and-a-half pulled back to the call that answers it -- six
      --  dropped, six left.
      Assert (Dropped = 6 and then Conv.Length (Messages) = 6,
              "compaction of twelve turns dropped" & Natural'Image (Dropped)
              & " and left" & Natural'Image (Conv.Length (Messages))
              & ", not six and six");

      Assert (Conv.Sender_At (Messages, 1) = Conv.System_Role
              and then Conv.Content_At (Messages, 1) = "Be brief.",
              "compaction lost the system message");
      declare
         Task_Text : constant String := Conv.Content_At (Messages, 2);

         function Contains (Whole, Part : String) return Boolean is
         begin
            if Part'Length = 0 or else Whole'Length < Part'Length then
               return Part'Length = 0;
            end if;
            for P in Whole'First .. Whole'Last - Part'Length + 1 loop
               if Whole (P .. P + Part'Length - 1) = Part then
                  return True;
               end if;
            end loop;
            return False;
         end Contains;
      begin
         Assert (Conv.Sender_At (Messages, 2) = Conv.User_Role
                 and then Task_Text'Length >= 8
                 and then Task_Text (Task_Text'First .. Task_Text'First + 7)
                   = "the task",
                 "compaction lost the task");
         --  The dropped turns leave a digest folded into the task, so the run
         --  keeps the thread of what it did -- including the calls it made.
         --  The calls as the digest names them, each dropped round's, and
         --  none of the kept ones': "calc" alone matched any leftover word.
         Assert (Contains (Task_Text, "- called calc")
                 and then Contains (Task_Text, "- result: result 1")
                 and then Contains (Task_Text, "- result: result 3")
                 and then not Contains (Task_Text, "- result: result 4"),
                 "compaction folded no digest of the dropped calls into "
                 & "the task: " & Task_Text);
      end;

      declare
         N     : constant Positive := Conv.Length (Messages);
         Found : Boolean := False;
      begin
         Assert (Conv.Sender_At (Messages, N) = Conv.Tool_Role
                 and then Conv.Content_At (Messages, N) = "result 5",
                 "the last tool answer did not survive: "
                 & Conv.Content_At (Messages, N));
         Assert (Conv.Sender_At (Messages, 3) = Conv.Assistant_Role,
                 "the recent tail begins on an orphaned tool answer");
         for I in 1 .. N loop
            if Conv.Sender_At (Messages, I) = Conv.Assistant_Role
              and then Conv.Call_Count (Messages, I) = 1
              and then Conv.Call_Name (Messages, I, 1) = "calc"
            then
               Found := True;
            end if;
         end loop;
         Assert (Found, "no kept assistant turn kept its call");
      end;

      --  A history that already fits the keep window loses nothing.
      Conv.Compact (Messages, Keep_Recent => 100, Dropped => Dropped);
      Assert (Dropped = 0, "compaction dropped from a history that fit");

      Conv.Close (Messages);
   end Compaction_Keeps_The_Shape;

   --  A long tool result a later one repeats word for word is kept as a
   --  line saying so, even among the recent turns compaction keeps whole:
   --  a model that read a large file twice ran out of room with nothing
   --  older to drop. The later copy stays whole, and a short repeat stays.
   procedure Compaction_Folds_A_Repeated_Result
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Conv.Role;
      Messages : Conv.History;
      Status   : E.Error_Info;
      Dropped  : Natural;
      Big      : constant String (1 .. 3_000) := [others => 'x'];
   begin
      Conv.Open (Messages, Status => Status);
      Assert (E.Is_Ok (Status), "the history would not open");
      Conv.Append (Messages, Conv.System_Role, "Be brief.", Status);
      Conv.Append (Messages, Conv.User_Role, "the task", Status);
      for Round in 1 .. 2 loop
         Conv.Append_Asking (Messages, "reading", Status);
         Conv.Append_Call (Messages, "read_file", "{""path"":""a.adb""}", Status);
         Conv.Append (Messages, Conv.Tool_Role, Big, Status);
         Conv.Append_Asking (Messages, "short", Status);
         Conv.Append_Call (Messages, "find", "{}", Status);
         Conv.Append (Messages, Conv.Tool_Role, "found it", Status);
      end loop;

      Conv.Compact (Messages, Keep_Recent => 100, Dropped => Dropped);
      Assert (Dropped = 1, "a repeated long result was not folded:" & Natural'Image (Dropped));
      Assert (Conv.Length (Messages) = 10, "a folded result changed the turns");
      Assert (Conv.Content_At (Messages, 4) /= Big
              and then Conv.Content_At (Messages, 4)'Length < 100
              and then Conv.Content_At (Messages, 8) = Big
              and then Conv.Content_At (Messages, 6) = "found it"
              and then Conv.Content_At (Messages, 10) = "found it",
              "the earlier copy was not the one folded, or a short repeat was");
      Conv.Close (Messages);
   end Compaction_Folds_A_Repeated_Result;

   --  Compaction cuts the turns it folds into the task at whole
   --  characters: a digest line of Danish cut at its hundredth byte, a
   --  synopsis past its cap kept from its end, and the task stays UTF-8.
   --  The tail it keeps leads with no second user turn after the task, and
   --  a developer's turn, like the system message, is never dropped.
   procedure Compaction_Keeps_Whole_Characters
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Conv.Role;
      Messages : Conv.History;
      Status   : E.Error_Info;
      Dropped  : Natural;
      --  "æøå" as its bytes: the source is read as UTF-8, so the literal
      --  would be one byte a letter.
      Letters  : constant String :=
        [Character'Val (16#C3#), Character'Val (16#A6#),
         Character'Val (16#C3#), Character'Val (16#B8#),
         Character'Val (16#C3#), Character'Val (16#A5#)];
      function Repeated (Times : Positive) return String is
        (if Times = 1 then Letters else Letters & Repeated (Times - 1));
      Words    : constant String := "x" & Repeated (40);
   begin
      Conv.Open (Messages, Status => Status);
      Conv.Append (Messages, Conv.System_Role, "Be brief.", Status);
      Conv.Append (Messages, Conv.Developer_Role, "Answer in Danish.", Status);
      Conv.Append (Messages, Conv.User_Role, "the task", Status);
      --  A compaction of twenty rounds, more than the synopsis keeps, and
      --  then five of a few rounds each: each of those keeps the synopsis
      --  from its end, cut somewhere inside its oldest lines.
      for Pass in 1 .. 6 loop
         for Round in 1 .. (if Pass = 1 then 20 else 1 + Pass) loop
            Conv.Append
              (Messages, Conv.Assistant_Role,
               [1 .. Round mod 3 => 'y'] & Words, Status);
            Conv.Append
              (Messages, Conv.User_Role,
               [1 .. Pass mod 4 => 'z'] & Words, Status);
         end loop;
         Assert (E.Is_Ok (Status), "the history would not fill");
         Conv.Compact (Messages, Keep_Recent => 1, Dropped => Dropped);
         Assert (Dropped > 0, "compaction dropped nothing");

         Assert (Model_Runner.UTF8.Is_Valid (Conv.Content_At (Messages, 3)),
                 "compaction cut the task inside a character, pass"
                 & Pass'Image);
         Assert (Conv.Sender_At (Messages, 1) = Conv.System_Role
                 and then Conv.Sender_At (Messages, 2) = Conv.Developer_Role
                 and then Conv.Content_At (Messages, 2) = "Answer in Danish.",
                 "compaction dropped the developer's turn");
         for I in 2 .. Conv.Length (Messages) loop
            Assert (not (Conv.Sender_At (Messages, I) = Conv.User_Role
                         and then Conv.Sender_At (Messages, I - 1)
                                    = Conv.User_Role),
                    "compaction left two user turns side by side at"
                    & I'Image);
         end loop;
      end loop;
      Conv.Close (Messages);
   end Compaction_Keeps_Whole_Characters;

   --  A system message set on a history of megabytes is set: the history
   --  it rebuilds from is copied to the heap, not the stack.
   procedure System_Set_On_A_Long_History
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      type Text_Access is access String;
      procedure Free is new Ada.Unchecked_Deallocation (String, Text_Access);
      Messages : Conv.History;
      Status   : E.Error_Info;
      Long     : Text_Access := new String'(1 .. 12 * 1024 * 1024 => 'a');
   begin
      Conv.Open (Messages, Status => Status);
      Conv.Append (Messages, Conv.User_Role, Long.all, Status);
      Conv.Append (Messages, Conv.Assistant_Role, "read", Status);
      Assert (E.Is_Ok (Status), "a history of twelve megabytes would not fill");
      Conv.Set_System (Messages, "Be brief.", Status);
      Assert (E.Is_Ok (Status)
              and then Conv.Length (Messages) = 3
              and then Conv.Content_At (Messages, 1) = "Be brief."
              and then Conv.Content_At (Messages, 2)'Length = Long'Length
              and then Conv.Content_At (Messages, 3) = "read",
              "a system message set on a long history did not keep it");
      Free (Long);
      Conv.Close (Messages);
   end System_Set_On_A_Long_History;

   --  A reply cut off inside its reasoning is committed with the reasoning
   --  closed, so the next turn's rendering does not read its own words as
   --  still thinking; any other reply is committed as it came.
   procedure Open_Reasoning_Is_Closed
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      LF : constant String := [1 => ASCII.LF];
   begin
      Assert (Conv.Closed_Reasoning ("<think>weighing it")
                = "<think>weighing it" & LF & "</think>",
              "an open reasoning block was committed open");
      Assert (Conv.Closed_Reasoning (LF & "  <think>so")
                = LF & "  <think>so" & LF & "</think>",
              "an open reasoning block after blanks was committed open");
      Assert (Conv.Closed_Reasoning ("<think>a</think>b") = "<think>a</think>b",
              "a closed reasoning block was closed again");
      Assert (Conv.Closed_Reasoning ("an answer <think>") = "an answer <think>",
              "a reply that does not open with reasoning was changed");
      Assert (Conv.Closed_Reasoning ("") = "", "an empty reply was changed");
   end Open_Reasoning_Is_Closed;

   --  A checkpoint says what it is and which form; one without the line, an
   --  older form, still loads; a newer form, a role it does not write,
   --  calls outside an assistant's turn, an answer to no call and words
   --  that are not UTF-8 are each refused rather than read as some other
   --  turn; an assistant's turn of parts keeps its calls.
   procedure Checkpoints_Are_Versioned_And_Checked
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      File   : constant String := "versioned-checkpoint.bin";
      Talk   : Conv.History;
      Status : E.Error_Info;
      Loaded : Boolean;

      procedure Write (Text : String) is
         use Ada.Streams.Stream_IO;
         F : File_Type;
      begin
         Create (F, Out_File, File);
         String'Write (Stream (F), Text);
         Close (F);
      end Write;

      function Read return String is
         use Ada.Streams.Stream_IO;
         F : File_Type;
      begin
         Open (F, In_File, File);
         declare
            S : String (1 .. Natural (Size (F)));
         begin
            String'Read (Stream (F), S);
            Close (F);
            return S;
         end;
      end Read;

      function Loads (Text : String) return E.Error_Code is
         Into : Conv.History;
      begin
         Write (Text);
         Conv.Open (Into, Status => Status);
         Model_Runner.CLI.Checkpoint.Load (File, Into, Loaded, Status);
         Conv.Close (Into);
         return Status.Code;
      end Loads;

      Parts : constant String := "[{""type"": ""image""}, {""type"": ""text"", ""text"": ""hi""}]";
   begin
      Conv.Open (Talk, Status => Status);
      Conv.Append (Talk, Conv.User_Role, "hello", Status);
      --  A reply's kept reasoning goes with it.
      Conv.Append (Talk, Conv.Assistant_Role, "hi", Status);
      Conv.Keep_Reasoning (Talk, "say hi", Status);
      Model_Runner.CLI.Checkpoint.Save (File, Talk, Status);
      Assert (E.Is_Ok (Status), "the conversation would not save");
      declare
         Into : Conv.History;
      begin
         Conv.Open (Into, Status => Status);
         Model_Runner.CLI.Checkpoint.Load (File, Into, Loaded, Status);
         Assert (Loaded and then E.Is_Ok (Status) and then Conv.Length (Into) = 2
                 and then Conv.Reasoning_At (Into, 2) = "say hi" and then Conv.Content_At (Into, 2) = "hi"
                 and then Conv.Reasoning_At (Into, 1) = "",
                 "a reply's reasoning did not survive the checkpoint");
         Conv.Close (Into);
      end;
      declare
         Saved : constant String := Read;
         Line  : constant String := "model_runner-conversation 3" & ASCII.LF;
      begin
         Assert (Saved'Length > Line'Length
                 and then Saved (1 .. Line'Length) = Line,
                 "a checkpoint was written without its version line: " & Saved);
      end;
      Conv.Close (Talk);

      --  Written before there was a version line.
      Assert (Loads ("1 U5 hello1 0") = E.No_Error and then Loaded,
              "a checkpoint of the form before versions did not load");
      Assert (Loads ("model_runner-conversation 0" & ASCII.LF & "1 U5 hello1 0")
                = E.No_Error and then Loaded,
              "a checkpoint of version 0 did not load");
      Assert (Loads ("model_runner-conversation 4" & ASCII.LF & "1 U5 hello1 0")
                = E.IO_Read_Failed,
              "a checkpoint of a newer form was read");
      Assert (Loads ("1 X5 hello1 0") = E.IO_Read_Failed,
              "a checkpoint of a role it does not write was read");
      --  The call's two fields here read as a turn of their own where the
      --  count is not refused.
      Assert (Loads ("1 U5 hello1 11 U2 hi1 0") = E.IO_Read_Failed,
              "a checkpoint with calls on a user's turn was read");
      Assert (Loads ("1 U5 hello1 01 T2 421 0") = E.IO_Read_Failed,
              "a checkpoint with an answer to no call was read");
      Assert (Loads ("1 U5 hello1 01 A3 " & Character'Val (16#C3#) & "ab1 0")
                = E.IO_Invalid_UTF8,
              "a checkpoint with words that are not UTF-8 was read");
      Assert (Loads ("1 U5 hello1 01 A0 1 14 calc2 {}1 T2 421 0") = E.No_Error
                and then Loaded,
              "a checkpoint of a call and its answer did not load");

      --  An assistant's turn of parts that asks.
      Conv.Open (Talk, Status => Status);
      Conv.Append (Talk, Conv.User_Role, "draw", Status);
      Conv.Append_Parts (Talk, Conv.Assistant_Role, Parts, Status);
      Assert (E.Is_Ok (Status), "an assistant's turn of parts would not build");
      Conv.Append_Call (Talk, "calc", "{}", Status);
      Conv.Append (Talk, Conv.Tool_Role, "42", Status);
      Assert (E.Is_Ok (Status), "a turn of parts that asks would not build");
      Model_Runner.CLI.Checkpoint.Save (File, Talk, Status);
      Conv.Close (Talk);
      Conv.Open (Talk, Status => Status);
      Model_Runner.CLI.Checkpoint.Load (File, Talk, Loaded, Status);
      Assert (E.Is_Ok (Status) and then Loaded
              and then Conv.Length (Talk) = 3
              and then Conv.Parts_At (Talk, 2) = Parts
              and then Conv.Call_Count (Talk, 2) = 1
              and then Conv.Call_Name (Talk, 2, 1) = "calc"
              and then Conv.Content_At (Talk, 3) = "42",
              "an assistant's turn of parts lost its call in a checkpoint: "
              & E.Error_Code'Image (Status.Code));
      Conv.Close (Talk);
      Ada.Directories.Delete_File (File);
   end Checkpoints_Are_Versioned_And_Checked;

   --  A compacted conversation carries the harness's record of the work --
   --  what was changed, what still fails, what was refused -- in the task,
   --  and a later compaction carries the record as it then stands in place
   --  of the first, never both.
   procedure Compaction_Carries_The_Work_Record
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Tr renames Model_Runner.Tools.Runner;
      Messages : Conv.History;
      Status   : E.Error_Info;
      Dropped  : Natural;
      Work     : Model_Runner.Agent.Recall.Work_Log;

      function Count (Whole, Part : String) return Natural is
         Found : Natural := 0;
      begin
         for P in Whole'First .. Whole'Last - Part'Length + 1 loop
            if Whole (P .. P + Part'Length - 1) = Part then
               Found := Found + 1;
            end if;
         end loop;
         return Found;
      end Count;

      procedure Rounds (From : Positive) is
      begin
         for Round in From .. From + 4 loop
            Conv.Append_Asking (Messages, "step" & Integer'Image (Round), Status);
            Conv.Append_Call (Messages, "read_file", "{""path"":""a.adb""}", Status);
            Conv.Append (Messages, Conv.Tool_Role, "result" & Integer'Image (Round), Status);
         end loop;
      end Rounds;
   begin
      Work.Note ("write_file", "a.adb", Tr.Changes,
                 (Answer => Tr.Answered, Refusal => Tr.Not_Refused, Changed => True, others => <>));
      Work.Note ("run_checks", "", Tr.Reads,
                 (Answer => Tr.Failed, Refusal => Tr.Not_Refused, Changed => False, others => <>));
      Work.Note ("read_file", "/etc/passwd", Tr.Reads,
                 (Answer => Tr.Refused, Refusal => Tr.Outside_Project, Changed => False, others => <>));
      declare
         Said : constant String := Work.Record_Text;
      begin
         Assert (Count (Said, "changed: write_file a.adb") = 1
                 and then Count (Said, "failed, and not answered since: run_checks") = 1
                 and then Count (Said, "refused: read_file /etc/passwd (outside the project)") = 1,
                 "the record does not say the work: " & Said);
      end;

      Conv.Open (Messages, Status => Status);
      Conv.Append (Messages, Conv.User_Role, "the task", Status);
      Rounds (1);
      Conv.Compact (Messages, 3, Dropped, Work.Record_Text);
      Assert (Dropped = 6 and then Conv.Length (Messages) = 5
              and then Count (Conv.Content_At (Messages, 1), "run_checks") = 1,
              "the task did not carry the record: " & Conv.Content_At (Messages, 1));

      --  The checks pass now: the record as it stands replaces the first.
      Work.Note ("run_checks", "", Tr.Reads, Tr.Done);
      Rounds (6);
      Conv.Compact (Messages, 3, Dropped, Work.Record_Text);
      Assert (Dropped = 10 and then Conv.Length (Messages) = 5,
              "a second compaction dropped" & Natural'Image (Dropped)
              & " and left" & Natural'Image (Conv.Length (Messages))
              & ", not ten and five");
      declare
         Task_Text : constant String := Conv.Content_At (Messages, 1);
      begin
         Assert (Count (Task_Text, "[the work so far, as the harness recorded it:]") = 1,
                 "a second compaction carried two records: " & Task_Text);
         Assert (Count (Task_Text, "failed, and not answered since") = 0
                 and then Count (Task_Text, "run_checks") = 1,
                 "the record carried was not the work as it stands: " & Task_Text);
      end;
      Conv.Close (Messages);
   end Compaction_Carries_The_Work_Record;

   --  The opening of the answer, as a conversation's next turn writes it
   --  otherwise: the bytes at the end of a rendering with the generation
   --  prompt that the rendering without it does not share. None where the
   --  template writes no prompt, and counted for a conversation whose
   --  turns the template holds in names -- a rendering without the prompt
   --  given only the room the one with it took had none for them.
   procedure The_Opening_Is_What_The_Prompt_Adds
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      Chat : constant String :=
        "{% for m in messages %}{% set held = m.content %}"
        & "{% set again = m.content %}<|im_start|>"
        & "{{ m.role }}" & ASCII.LF & "{{ held }}<|im_end|>" & ASCII.LF
        & "{% endfor %}{% if add_generation_prompt %}<|im_start|>assistant"
        & ASCII.LF & "{% endif %}";
      Plain : constant String :=
        "{% for m in messages %}{{ m.content }}{% endfor %}";

      function Opening_Of (Source : String; Words : String) return Integer is
         Item   : Tmpl.Compiled;
         Talk   : Conv.History;
         Status : E.Error_Info;
         Room   : String (1 .. 4 * Words'Length + 4096);
         Last   : Natural;
         Result : Integer := -1;
      begin
         Tmpl.Compile (Item, Source, Status => Status);
         Assert (E.Is_Ok (Status), "the template did not compile");
         Conv.Open (Talk, Status => Status);
         Conv.Append (Talk, Conv.User_Role, Words, Status);
         Tmpl.Render (Item, Talk, "", "", True, Room, Last, Status);
         Assert (E.Is_Ok (Status), "the conversation did not render");
         Result := Tmpl.Opening (Item, Talk, "", "", Room (1 .. Last));
         Conv.Close (Talk);
         Tmpl.Close (Item);
         return Result;
      end Opening_Of;

      Opening : constant String := "<|im_start|>assistant" & ASCII.LF;
   begin
      Assert (Opening_Of (Chat, "Say hi.") = Opening'Length,
              "the opening of a short turn is not the prompt the template "
              & "adds; it said" & Opening_Of (Chat, "Say hi.")'Image);
      Assert (Opening_Of (Chat, [1 .. 20_000 => 'x']) = Opening'Length,
              "the opening of a long turn held in a name is not the prompt "
              & "the template adds; it said"
              & Opening_Of (Chat, [1 .. 20_000 => 'x'])'Image);
      Assert (Opening_Of (Plain, "Say hi.") = 0,
              "a template that adds no prompt was said to open the answer");
   end The_Opening_Is_What_The_Prompt_Adds;

   --  The language's own semantics where a template leans on them, each
   --  set beside what jinja2 3.1 renders for the same text: an assignment
   --  in a loop's body lasts the one pass; none, false and the empty
   --  string are three values, not one; a filter's arguments go where it
   --  says; '~' binds looser than '*'; the generation prompt flag is a
   --  boolean; a template's last line break is dropped as HF drops it;
   --  a string's length, slices, first and last count characters; a loop
   --  over a string walks it; strip() takes every space off.
   procedure Language_Semantics_Match_Jinja
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      function Rendered (Source : String) return String is
         Item   : Tmpl.Compiled;
         Status : E.Error_Info;
         Talk   : Conv.History;
         Room   : String (1 .. 8192);
         Last   : Natural;
      begin
         Tmpl.Compile (Item, Source, Status => Status);
         if E.Is_Error (Status) then
            Tmpl.Close (Item);
            return "compile: " & E.Error_Code'Image (Status.Code);
         end if;
         Conv.Open (Talk, Status => Status);
         Conv.Append (Talk, Conv.User_Role, "hi", Status);
         Tmpl.Render (Item, Talk, "<s>", "</s>", True, Room, Last, Status);
         Conv.Close (Talk);
         Tmpl.Close (Item);
         if E.Is_Error (Status) then
            return "render: " & E.Error_Code'Image (Status.Code);
         end if;
         return Room (1 .. Last);
      end Rendered;

      --  Every difference, said together.
      Missed : Ada.Strings.Unbounded.Unbounded_String;

      procedure Check (Source, Wanted, What : String) is
         Got : constant String := Rendered (Source);
      begin
         if Got /= Wanted then
            Ada.Strings.Unbounded.Append
              (Missed, ASCII.LF & What & ": rendered [" & Got
               & "] where jinja2 renders [" & Wanted & "]");
         end if;
      end Check;

      E_Acute : constant String :=
        Character'Val (16#C3#) & Character'Val (16#A9#);
      NBSP    : constant String :=
        Character'Val (16#C2#) & Character'Val (16#A0#);

      function Many_Items return String is
         Result : String (1 .. 129);
      begin
         Result (1) := '[';
         for Index in 1 .. 64 loop
            Result (2 * Index) := '1';
            Result (2 * Index + 1) := ',';
         end loop;
         Result (Result'Last) := ']';
         return Result;
      end Many_Items;
   begin
      Check ("{% set roles={'user':'U','assistant':'A'} %}"
             & "{% for message in messages %}"
             & "{% set header=namespace(text=roles[message.role]) %}"
             & "{% set rtok=header.text %}"
             & "{% set rendered %}{{ rtok }}{% endset %}{{ rendered }}"
             & "{% endfor %}", "U",
             "an indexed assignment lost a dynamic mapping key");
      Check ("{% set i=-1 %}{% set last=messages[i] %}"
             & "{{ last.role }}:{{ last.content }}"
             & "{% set i=9 %}{% set absent=messages[i] %}"
             & "{{ absent is none }}", "user:hiTrue",
             "an indexed assignment lost negative or missing message positions");
      Check ("{% set values=['a','b'] %}{% set i=-1 %}"
             & "{% set last=values[i] %}{{ last }}", "b",
             "an indexed assignment lost a negative list position");
      Check ("{{ {'b':[2,3], 'a':'x, : y'}|tojson(sort_keys=true, separators=(',', ':')) }}",
             "{""a"":""x, : y"",""b"":[2,3]}",
             "tojson's compact separators changed text or left structural spaces");
      Check ("{% set value={'b':[2,3], 'a':{}} %}"
             & "{{ value|tojson(indent=2, sort_keys=true, separators=(', ', ':')) }}",
             "{" & ASCII.LF & "  ""a"":{}, " & ASCII.LF & "  ""b"":["
             & ASCII.LF & "    2, " & ASCII.LF & "    3" & ASCII.LF & "  ]" & ASCII.LF & "}",
             "tojson did not combine custom separators and indentation");
      Check ("{{ [1,2]|tojson(separators=[';',' = ']) }}", "[1;2]",
             "tojson's explicit separator pair was ignored");
      Check ("{{ ['" & E_Acute & "','a']|tojson(ensure_ascii=true, separators=('" & E_Acute & "', ':')) }}",
             "[""" & '\' & "u00e9""" & E_Acute & """a""]",
             "tojson's ASCII escaping changed an explicit Unicode separator");
      Check ("{{ [1,2]|tojson(separators=(',',)) }}", "render: TEMPLATE_UNKNOWN_FILTER",
             "tojson accepted a separator pair with only one element");
      Check ("{{ [1,2]|tojson(separators=(',', 1)) }}", "render: TEMPLATE_UNKNOWN_FILTER",
             "tojson accepted a non-text separator");
      Check ("{{ " & Many_Items & "|length }}", "64",
             "the separator-budget input did not contain all its items");
      Check ("{{ [[[[" & Many_Items & "]]]]|tojson(indent=65536, separators=(',', ':'))|length }}",
             "render: TEMPLATE_VARIABLES_TOO_LARGE",
             "tojson's formatting expansion exceeded the intermediate-value budget");
      Check ("{% set x=0 %}{% for i in [1,2,3] %}{% set x=x+i %}{{x}}"
             & "{% endfor %}{{x}}", "1230",
             "an assignment in a loop's body carried into the next pass");
      Check ("{% set x=0 %}{% for i in range(3) %}{% set x=x+i %}{{x}}"
             & "{% endfor %}{{x}}", "0120",
             "an assignment in a range loop's body carried into the next pass");
      Check ("{{ '' == none }} {{ false == none }} {{ 0 == false }} "
             & "{{ '' == false }} {{ none == none }} {{ none != '' }}",
             "False False True False True True",
             "none, false and the empty string compared equal");
      Check ("{{ ['a','b']|map('upper')|list }}", "['A', 'B']",
             "map with a filter's name was read as an attribute");
      Check ("{{ [{'n':'x'},{'n':'y'}]|join(', ', attribute='n') }}", "x, y",
             "join's attribute was taken for its separator");
      Check ("{{ [{'a':9,'n':1},{'a':1,'n':3}]|max(attribute='n') }} "
             & "{{ [{'a':1,'n':3},{'a':9,'n':1}]|min(attribute='n') }}",
             "{'a': 1, 'n': 3} {'a': 9, 'n': 1}",
             "max's or min's attribute was not used");
      Check ("{{ {'b':1,'a':[{'d':2,'c':3}]}|tojson(sort_keys=true) }} "
             & "{{ '" & E_Acute & "'|tojson(ensure_ascii=true) }}",
             "{""a"": [{""c"": 3, ""d"": 2}], ""b"": 1} """ & '\' & "u00e9""",
             "tojson's sort_keys or ensure_ascii was dropped");
      Check ("{{ [{'n':'x'},{}]|map(attribute='n', default='-')|list }} "
             & "{{ ['A','a','b']|unique|list }} {{ 'ff'|int(base=16) }}",
             "['x', '-'] ['A', 'b'] 255",
             "map's stand-in, unique's case or int's base was not used");
      Check ("{{ 'hello world foo bar'|truncate(9, leeway=0) }} "
             & "{{ 'hello world'|truncate(9, leeway=0) }} "
             & "{{ 'hello world'|truncate(9) }}",
             "hello... hello... hello world",
             "truncate's leeway was taken for its end or not used");
      Check ("{{ false == 0 }} {{ true == 1 }} {{ 1 == true }}",
             "True True True", "a boolean was not the number it stands for");
      Check ("{{ -1|abs(2) }}", "render: TEMPLATE_UNKNOWN_FILTER",
             "an argument a filter has not got was not refused");
      Check ("{{ 'x'|int(5) }} {{ [{'n':1},{'n':1}]|unique(attribute='n')"
             & "|list }}", "5 [{'n': 1}]",
             "int's default or unique's attribute was dropped");
      Check ("{{ '-' ~ '='*3 }} {{ 'a' ~ 2*3 + 'b' }} {{ '-' ~ '='*3 ~ '-' }} "
             & "{{ 1 ~ 2 * 3 }}", "-=== a6b -===- 16",
             "'~' bound as tightly as '*'");
      Check ("{{ add_generation_prompt is true }} {{ add_generation_prompt }}"
             & " {{ add_generation_prompt is boolean }}", "True True True",
             "the generation prompt flag was not a boolean");
      Check ("a" & ASCII.LF, "a",
             "a template's last line break was kept");
      Check ("a" & ASCII.CR & ASCII.LF & "b", "a" & ASCII.LF & "b",
             "a template's CRLF was not read as a line break");
      Check ("{{ '" & E_Acute & "'|length }} {{ '" & E_Acute & "a'[:1] }} "
             & "{{ '" & E_Acute & "a'|first }} {{ 'a" & E_Acute & "'|last }}",
             "1 " & E_Acute & " " & E_Acute & " " & E_Acute,
             "a string's length, slice, first or last counted bytes");
      Check ("{% for c in 'ab' %}[{{c}}]{% endfor %}", "[a][b]",
             "a loop over a string rendered nothing");
      Check ("{{ '" & ASCII.VT & ASCII.FF & "x" & NBSP & " '.strip()|length }}",
             "1", "strip() left vertical tabs, form feeds or Unicode spaces");
      --  Loops nested past the room for them, through a macro that calls
      --  itself: refused, where the innermost was left out unsaid.
      Check ("{% macro m(n) %}{% for a in [1] %}{% for b in [1] %}"
             & "{% for c in [1] %}{% for d in [1] %}{% if n > 0 %}"
             & "{{ m(n - 1) }}{% endif %}{% endfor %}{% endfor %}{% endfor %}"
             & "{% endfor %}{% endmacro %}{{ m(12) }}",
             "render: TEMPLATE_NESTING_TOO_DEEP",
             "loops past the room for them were left out unsaid");
      Check ("{% macro m(n) %}{% for a in range(1) %}{% for b in range(1) %}"
             & "{% for c in range(1) %}{% for d in range(1) %}{% if n > 0 %}"
             & "{{ m(n - 1) }}{% endif %}{% endfor %}{% endfor %}{% endfor %}"
             & "{% endfor %}{% endmacro %}{{ m(12) }}",
             "render: TEMPLATE_NESTING_TOO_DEEP",
             "range loops past the room for them went on unsaid");
      --  And a filter's positional arguments where its signature puts
      --  them: max and min's second is the attribute, map's after the
      --  filter's name go to that filter, and format takes as many as
      --  its text asks.
      Check ("{{ ([{'a':9,'n':1},{'a':1,'n':3}]|max(false,'n')).a }} "
             & "{{ ([{'a':1,'n':3},{'a':9,'n':1}]|min(false,'n')).a }}",
             "1 9", "max's or min's second argument was not its attribute");
      Check ("{{ '%s-%s-%s-%s-%s'|format(1,2,3,4,5) }}", "1-2-3-4-5",
             "format took no more than three arguments");
      Check ("{{ [['a','b'],['c']]|map('join', ', ')|join('|') }} "
             & "{{ ['abcdef','xy']|map('truncate', 5, true, '..', 0)"
             & "|join(',') }}",
             "a, b|c abc..,xy",
             "map's arguments after a filter's name did not reach the filter");
      Check ("{{ true|int }}|{{ false|float }}|{{ 'x'|float(1.5) }}|{{ 'x'|float }}",
             "1|0.0|1.5|0.0",
             "boolean and fallback numeric conversions changed their numerical kind");
      Check ("{{ {'a':1}|attr('a')|default('x') }}", "x",
             "attr read a mapping item as an attribute");
      Check ("{{ 'abcdef'|wordwrap(3) }}|{{ 'abcdef'|wordwrap(3, false) }}"
             & "|{{ 'a b'|wordwrap(1, true, '|') }}",
             "abc" & ASCII.LF & "def|abcdef|a|b",
             "wordwrap did not distinguish long words and a custom joiner");
      Check ("{{ 'long'|center(2) }}", "long",
             "center cut text already wider than its field");
      Check ("{{ '%s%s%s%s%s%s%s%s'|format(1,2,3,4,5,6,7,8) }}",
             "12345678", "format did not pass its last three supported arguments");
      Check ("{{ ""a'b""|pprint }}|{{ 'a" & ASCII.LF & "b'|pprint }}",
             """a'b""|'a\nb'", "pprint did not choose or escape its quote");
      Check ("{{ []|random|default('x') }}|{{ ['a']|random }}", "x|a",
             "random did not handle empty and singleton lists");
      Check ("{{ {'b':2,'a':1}|list|join }}", "ba",
             "list did not preserve a mapping's key order");
      Check ("{{ 'a" & ASCII.LF & ASCII.LF & "b'|indent(2, false, true) }}",
             "a" & ASCII.LF & "  " & ASCII.LF & "  b",
             "indent did not include a blank line when asked");
      Assert (Ada.Strings.Unbounded.Length (Missed) = 0,
              Ada.Strings.Unbounded.To_String (Missed));
   end Language_Semantics_Match_Jinja;

   --  Official text, effort and tool cases recorded by independent HF/Jinja execution.
   procedure Inkling_Text_Template_Matches_Independent_Recordings
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package J renames Jsonlib.Documents;
      use type Jsonlib.Errors.Error_Code;
      Doc : J.Document;
      Parsed : Jsonlib.Errors.Error_Info;
      Source : constant String :=
        Project_Tools.Files.Read_Raw_File ("fixtures/inkling2/chat_template.jinja");
      Compared : Natural := 0;

      function Optional_Text (Value : J.Node) return String is
         use type J.Value_Kind;
      begin
         return (if J.Is_Present (Value) and then J.Kind (Doc, Value) = J.String_Value
                 then J.As_String (Doc, Value) else "");
      end Optional_Text;
   begin
      Jsonlib.Parsers.Parse
        (Project_Tools.Files.Read_Raw_File ("fixtures/inkling2/chat-template-cases.json"), Doc, Parsed);
      Assert (Parsed.Code = Jsonlib.Errors.No_Error, "invalid independent template recording");
      declare
         Cases : constant J.Node := J.Member (Doc, J.Root (Doc), "cases");
      begin
         Assert (J.Length (Doc, Cases) = 6, "independent template cases missing");
         for Index in 1 .. J.Length (Doc, Cases) loop
            declare
               One : constant J.Node := J.Element (Doc, Cases, Index);
               Inputs : constant J.Node := J.Member (Doc, One, "inputs");
               Level : constant J.Node := J.Member (Doc, Inputs, "reasoning_effort");
               Prompt : constant J.Node := J.Member (Doc, Inputs, "add_generation_prompt");
               Failure : constant J.Node := J.Member (Doc, One, "expected_error");
               Label : constant String := J.As_String (Doc, J.Member (Doc, One, "name"));
               Tooled : constant Boolean := J.Length (Doc, J.Member (Doc, Inputs, "tools")) /= 0;
               --  The public profile accepts medium. Inject the other two
               --  recorded effort strings to test the template's own branches;
               --  this does not qualify profile support for those settings.
               Prefix : constant String :=
                 (if J.Is_Present (Level) and then Label not in "medium-reasoning" | "no-reasoning"
                  then "{% set reasoning_effort="
                    & Jsonlib.Serializers.To_String (Doc, Level) & " %}" else "");
               Item : Tmpl.Compiled;
               Talk : Conv.History;
               Defs : aliased Model_Runner.Tools.Definitions;
               Status : E.Error_Info;
               Room : String (1 .. 16_384);
               Used : Natural;
            begin
               declare
                  Messages : constant J.Node := J.Member (Doc, Inputs, "messages");
               begin
                  Tmpl.Compile (Item, Prefix & Source, Status => Status);
                  Assert (E.Is_Ok (Status), Label & ": official template did not compile");
                  Conv.Open (Talk, Status => Status);
                  if Tooled then
                     Model_Runner.Tools.Read
                       (Defs, Jsonlib.Serializers.To_String (Doc, J.Member (Doc, Inputs, "tools")), Status);
                     Assert (E.Is_Ok (Status), Label & ": tools did not parse");
                  end if;
                  for M in 1 .. J.Length (Doc, Messages) loop
                     declare
                        Message : constant J.Node := J.Element (Doc, Messages, M);
                        Role : constant String := J.As_String (Doc, J.Member (Doc, Message, "role"));
                        Content : constant String := Optional_Text (J.Member (Doc, Message, "content"));
                        Calls : constant J.Node := J.Member (Doc, Message, "tool_calls");
                     begin
                        if Role = "assistant" and then J.Length (Doc, Calls) > 0 then
                           Conv.Append_Asking (Talk, Content, Status);
                           Assert (E.Is_Ok (Status), Label & ": assistant turn failed");
                           for C in 1 .. J.Length (Doc, Calls) loop
                              declare
                                 Call : constant J.Node := J.Element (Doc, Calls, C);
                                 Fn : constant J.Node := J.Member (Doc, Call, "function");
                              begin
                                 Conv.Append_Call
                                   (Talk, J.As_String (Doc, J.Member (Doc, Fn, "name")),
                                    Jsonlib.Serializers.To_String (Doc, J.Member (Doc, Fn, "arguments")), Status,
                                    Id => J.As_String (Doc, J.Member (Doc, Call, "id")));
                                 Assert (E.Is_Ok (Status), Label & ": call append failed");
                              end;
                           end loop;
                        else
                           Conv.Append
                             (Talk, (if Role = "tool" then Conv.Tool_Role else Conv.User_Role), Content, Status);
                           Assert (E.Is_Ok (Status), Label & ": message append failed");
                        end if;
                        Conv.Identify_Last
                          (Talk, Optional_Text (J.Member (Doc, Message, "name")),
                           Optional_Text (J.Member (Doc, Message, "tool_call_id")), Status);
                        Assert (E.Is_Ok (Status), Label & ": message identity failed");
                     end;
                  end loop;
                  Tmpl.Render
                    (Item, Talk, "", "", J.Is_Present (Prompt) and then J.As_Boolean (Doc, Prompt),
                     Room, Used, Status,
                     Effort => (if Label = "medium-reasoning" then Tmpl.Effort_Medium else Tmpl.Effort_Unstated),
                     Thinking => (if Label = "no-reasoning" then Tmpl.Thinking_Off else Tmpl.Thinking_Unstated),
                     Tools => (if Tooled then Defs'Access else null));
                  Conv.Close (Talk);
                  Tmpl.Close (Item);
                  if J.Is_Present (Failure) then
                     Assert (Status.Code = E.Template_Refused and then Used = 0,
                             Label & ": invalid effort did not refuse atomically");
                     Assert (E.Text_Of (Status, "construct") = J.As_String (Doc, Failure),
                             Label & ": refusal differs from the reference");
                  else
                     Assert (E.Is_Ok (Status), Label & ": render failed: " & Status.Code'Image
                             & " " & E.Text_Of (Status, "construct"));
                     Assert (Room (1 .. Used) = J.As_String (Doc, J.Member (Doc, One, "expected")),
                             Label & ": bytes differ from the independent recording: " & Room (1 .. Used));
                  end if;
                  Model_Runner.Tools.Close (Defs);
                  Compared := Compared + 1;
               end;
            end;
         end loop;
      end;
      Assert (Compared = 6, "independent text/effort/tool cases missing");
   end Inkling_Text_Template_Matches_Independent_Recordings;

   procedure Tool_Identity_Survives_History_Lifecycle (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Talk, Restored : Conv.History;
      Status : E.Error_Info;
      Loaded : Boolean;
      Dropped : Natural;
      Path : constant String := "obj/inkling-tool-identity.checkpoint";
      use type Conv.Role;

      procedure Verify (Source : Conv.History) is
         Call_At, Reply_At : Natural := 0;
      begin
         for Index in 1 .. Conv.Length (Source) loop
            if Conv.Call_Count (Source, Index) > 0 then
               Call_At := Index;
            elsif Conv.Sender_At (Source, Index) = Conv.Tool_Role then
               Reply_At := Index;
            end if;
         end loop;
         Assert (Call_At > 0 and then Reply_At > Call_At, "tool roundtrip lost during history rebuild");
         Assert (Conv.Call_Id (Source, Call_At, 1) = "call-identity-1", "assistant call ID lost");
         Assert (Conv.Name_At (Source, Reply_At) = "read_file"
                 and then Conv.Tool_Call_Id_At (Source, Reply_At) = "call-identity-1",
                 "tool result identity lost");
      end Verify;
   begin
      Conv.Open (Talk, Status => Status);
      Conv.Append (Talk, Conv.User_Role, "Task", Status);
      Conv.Append (Talk, Conv.Assistant_Role, "Old response", Status);
      Conv.Append (Talk, Conv.User_Role, "Continue", Status);
      Conv.Append_Asking (Talk, "", Status);
      Conv.Append_Call (Talk, "read_file", "{}", Status, Id => "call-identity-1");
      Conv.Append (Talk, Conv.Tool_Role, "Contents", Status);
      Conv.Identify_Last (Talk, "read_file", "call-identity-1", Status);
      Assert (E.Is_Ok (Status), "identified history could not be constructed");
      Verify (Talk);
      Conv.Set_System (Talk, "Instructions", Status);
      Assert (E.Is_Ok (Status), "identified history could not be rebuilt");
      Verify (Talk);
      Conv.Compact (Talk, Keep_Recent => 2, Dropped => Dropped);
      Verify (Talk);
      Model_Runner.CLI.Checkpoint.Save (Path, Talk, Status);
      Assert (E.Is_Ok (Status), "identified history could not be saved");
      Conv.Open (Restored, Status => Status);
      Model_Runner.CLI.Checkpoint.Load (Path, Restored, Loaded, Status);
      Assert (E.Is_Ok (Status) and then Loaded, "identified history could not be restored");
      Verify (Restored);
      Conv.Close (Talk);
      Conv.Close (Restored);
      Ada.Directories.Delete_File (Path);
   end Tool_Identity_Survives_History_Lifecycle;

   overriding procedure Register_Tests (T : in out Case_Type) is
      use AUnit.Test_Cases.Registration;
   begin
      Register_Routine
        (T, Tool_Identity_Survives_History_Lifecycle'Access,
         "tool names and call IDs survive system replacement, compaction and checkpoints");
      Register_Routine
        (T, Inkling_Text_Template_Matches_Independent_Recordings'Access,
         "Inkling's official template matches six independent text, effort and tool recordings");
      Register_Routine
        (T, Gemma_Renders_Tool_Calls'Access,
         "the gemma format offers tools in the first user turn as Python, "
         & "writes a call as Python in a tool_code block, and folds a "
         & "tool's answer into a user turn");
      Register_Routine
        (T, MiniCPM_Renders_Tool_Calls'Access,
         "the minicpm format offers tools and writes a call as a function "
         & "element with param children");
      Register_Routine
        (T, Qwen3_Coder_Renders_Tool_Calls'Access,
         "the qwen3-coder format offers tools and writes a call in the "
         & "<function=..><parameter=..> form");
      Register_Routine
        (T, Values_Render_As_The_Language_Would'Access,
         "lists, mappings, a schema's members, a call's arguments and the "
         & "conversation are walked, indexed, asked about and written as "
         & "the language does it, and a loop's assignments stay its own");
      Register_Routine
        (T, Language_Semantics_Match_Jinja'Access,
         "loops, comparisons, filters' arguments, '~', the generation flag, "
         & "line breaks and strings render as jinja2 renders them");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Reasoning_Effort_Follows_The_Thinking_Choice'Access,
         "gpt-oss's reasoning effort follows the thinking choice");
      Register_Routine
        (T, Carried_Formats_Match_The_Models_Own_Templates'Access,
         "the carried qwen3-coder, minicpm and gemma formats render the "
         & "same bytes as the models' own templates, conversation for "
         & "conversation, the gpt-oss and Qwen3.6 templates render every "
         & "shape, and all five render the bytes jinja2 recorded");
      Register_Routine
        (T, Templates_Are_Recognised_By_Their_Markers'Access,
         "a template's own text names the carried format it is written in, "
         & "and the call syntax follows from the name");
      Register_Routine
        (T, Built_In_Formats_Render_Their_Turns'Access,
         "each built-in chat format renders the turns its architecture reads");
      Register_Routine
        (T, Modern_Constructs_Render'Access,
         "what a current model's template needs beyond the older subset "
         & "renders what that model was trained to read");
      Register_Routine
        (T, Any_Template_Is_Answered'Access,
         "any template is answered and a failed render writes nothing");
      Register_Routine
        (T, Ordinary_Template_Renders'Access,
         "a template the program would meet compiles and renders");
      Register_Routine
        (T, Expressions_Render_As_The_Language_Would'Access,
         "arithmetic, the text filters, the date and raise_exception "
         & "render as the language writes them");
      Register_Routine
        (T, Model_Shaped_Template_Renders'Access,
         "a template shaped like the one a current model ships renders");
      Register_Routine
        (T, Variable_Bounds_Hold'Access,
         "the bounds on a template's variables are reached and reported");
      Register_Routine
        (T, Malformed_Templates_Are_Refused'Access,
         "every documented compile-time refusal happens");
      Register_Routine
        (T, Render_Step_Bound_Is_A_Setting'Access,
         "a caller can tighten the render step bound");
      Register_Routine
        (T, Rendering_Is_Bounded'Access,
         "rendering is bounded in output and in iterations");
      Register_Routine
        (T, Tool_Calls_Render_As_Calls'Access,
         "a turn's tool calls are kept beside its text and written as the "
         & "template writes them");
      Register_Routine
        (T, Tool_Definitions_Are_Read_Or_Refused'Access,
         "the tools a caller offers and the calls a model writes back are "
         & "read or refused by name");
      Register_Routine
        (T, A_Copied_Name_Keeps_What_It_Copied'Access,
         "a name given another name's value keeps it after the other "
         & "changes");
      Register_Routine
        (T, The_Opening_Is_What_The_Prompt_Adds'Access,
         "the opening of the answer is what the generation prompt adds to "
         & "a conversation");
      Register_Routine
        (T, Compaction_Folds_A_Repeated_Result'Access,
         "compacting folds a long tool result a later one repeats into a line saying so");
      Register_Routine
        (T, Compaction_Keeps_The_Shape'Access,
         "compacting a history drops the oldest turns and keeps the system "
         & "message, the task and a coherent recent tail");
      Register_Routine
        (T, Compaction_Carries_The_Work_Record'Access,
         "a compacted conversation carries the harness's record of the work, "
         & "the record as it stands replacing the last");
      Register_Routine
        (T, Compaction_Keeps_Whole_Characters'Access,
         "compaction cuts at whole characters, keeps the developer's turn "
         & "and leaves no two user turns side by side");
      Register_Routine
        (T, System_Set_On_A_Long_History'Access,
         "a system message set on a history of megabytes is set");
      Register_Routine
        (T, Open_Reasoning_Is_Closed'Access,
         "a reply cut off inside its reasoning is committed closed");
      Register_Routine
        (T, Checkpoints_Are_Versioned_And_Checked'Access,
         "a checkpoint carries its version and refuses records it does not "
         & "write");
   end Register_Tests;

end Tests.Template_Cases;
