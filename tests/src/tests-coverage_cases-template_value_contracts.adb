with Model_Runner.Conversation;
with Model_Runner.Templates;
with Model_Runner.Tools;

separate (Tests.Coverage_Cases)
procedure Template_Value_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Cv renames Model_Runner.Conversation;
   package Tp renames Model_Runner.Templates;
   package Tools renames Model_Runner.Tools;
   Talk : Cv.History;
   Offered : aliased Tools.Definitions;
   Status : E.Error_Info;
   Missed : Unbounded_String;
   Tests_Run : Natural := 0;

   procedure Check (Source, Expected : String; Code : E.Error_Code := E.No_Error) is
      Item : Tp.Compiled;
      Room : String (1 .. 16_384);
      Last : Natural := 0;
      Local : E.Error_Info;
   begin
      Tests_Run := Tests_Run + 1;
      Tp.Compile (Item, Source, Status => Local);
      if E.Is_Ok (Local) then
         Tp.Render (Item, Talk, "<s>", "</s>", True, Room, Last, Local, Tools => Offered'Access);
      end if;
      if not E."=" (Local.Code, Code) or else (E.Is_Ok (Local) and then Room (1 .. Last) /= Expected) then
         Append (Missed, LF & Source & LF & "wanted [" & Expected & "] " & Code'Image
                 & "; got [" & Room (1 .. Last) & "] " & Local.Code'Image);
      end if;
      Tp.Close (Item);
   end Check;
begin
   Cv.Open (Talk, Status => Status);
   Must (Status, "open template value history");
   Cv.Append (Talk, Cv.User_Role, "hello", Status);
   Must (Status, "append template user message");
   Cv.Append (Talk, Cv.Assistant_Role, "checking", Status);
   Must (Status, "append template assistant message");
   Cv.Append_Call (Talk, "inspect", "{""a"": 1}", Status, Id => "call-7");
   Must (Status, "append identified template tool call");
   Cv.Keep_Reasoning (Talk, "bounded reasoning", Status);
   Must (Status, "keep template reasoning");
   Cv.Append (Talk, Cv.Tool_Role, "ok", Status);
   Must (Status, "append template tool result");
   Cv.Identify_Last (Talk, Named => "inspect", Tool_Call_Id => "call-7", Status => Status);
   Must (Status, "identify template tool result");
   Tools.Read (Offered, "[{""name"":""inspect"",""parameters"":{}}]", Status);
   Must (Status, "read independently authored tool definitions");

   --  Objects retain their type through assignments, indexing and JSON
   --  conversion. A serialized message must preserve call identities.
   Check ("{{ messages[0]|tojson }}", "{""role"": ""user"", ""content"": ""hello""}");
   Check ("{{ messages[2]|tojson }}",
          "{""role"": ""tool"", ""content"": ""ok"", ""name"": ""inspect"", ""tool_call_id"": ""call-7""}");
   Check ("{{ messages[1].tool_calls[0]|tojson }}",
          "{""type"": ""function"", ""function"": {""name"": ""inspect"", ""arguments"": {""a"": 1}}}");
   Check ("{% set m=messages[0] %}{{ m|tojson }}", "{""role"": ""user"", ""content"": ""hello""}");
   Check ("{% set m=messages[0] %}{% set copied=m %}{{ copied.role }}:{{ copied.content }}", "user:hello");
   Check ("{% set m=messages[:] %}{% set copied=m %}{{ copied|length }}", "3");
   Check ("{{ tools|tojson }}", "[{""name"": ""inspect"", ""parameters"": {}}]");
   Check ("{{ tools[0]|length }}", "2");
   Check ("{{ tools[0].name }}", "inspect");
   Check ("{{ tools[7] is undefined }}", "True");
   Check ("{% set tool=tools[0] %}{% set copied=tool %}{{ copied.name }}", "inspect");
   Check ("{% set tool=tools[0] %}{{ tool }}", "", E.Template_Unsupported_Construct);
   Check ("{% set tool=tools %}{{ tool }}", "", E.Template_Unsupported_Construct);
   Check ("{% if tools %}defined{% endif %}", "defined");
   Check ("{% set tool=tools[0] %}{% if tool %}defined{% endif %}", "defined");
   Check ("{% set m=messages[0] %}{{ m }}", "", E.Template_Unsupported_Construct);

   --  Methods whose marker is absent must preserve the whole text where
   --  the language returns one piece, and refuse an unselected list.
   Check ("{{ 'whole'.split(':',1)[-1] }}", "whole");
   Check ("{{ 'whole'.split(':',1)[1] }}", "");
   Check ("{{ 'whole'.rsplit(':',1)[0] }}", "whole");
   Check ("{{ 'whole'.split(':')[0] }}", "whole");
   Check ("{{ 'whole'.split(':')[-1] }}", "whole");
   Check ("{{ 'whole'.split(':') }}", "['whole']");
   Check ("{{ 'ab'.replace('a', 'X') }}", "Xb");
   Check ("{{ 'ab'|replace('', 'X') }}", "ab");
   Check ("{{ 'ab'|replace('a', 'X', 0) }}", "ab");
   Check ("{{ '\\path\n'|tojson }}", """\\path\n""");
   Check ("{{ '<'|safe + ""'>&"" }}", "<&#39;&gt;&amp;");

   --  Numeric and type predicates use values, not the spelling of an
   --  unquoted rendered string. Both sides of each boundary are covered.
   Check ("{{ 'abc' is lower }} {{ 'ABC' is upper }} {{ '123' is lower }}", "True True False");
   Check ("{{ 'A' is lower }} {{ 'a' is upper }}", "False False");
   Check ("{{ 1 is lt(2) }} {{ 1 is le(1) }} {{ 2 is gt(1) }} {{ 2 is ge(2) }}",
          "True True True True");
   Check ("{{ true is true }} {{ false is false }} {{ true is not false }} {{ false is not true }}",
          "True True True True");
   Check ("{{ 'x' is string }} {{ [1] is sequence }} {{ {'x':1} is mapping }}", "True True True");
   Check ("{{ none is defined }} {{ absent is undefined }}", "True True");
   Check ("{{ false is boolean }} {{ true is boolean }} {{ 3 is number }}", "True True True");
   Check ("{{ 2**3 }} {{ 2**-1 }}", "8 0.5");
   Check ("{{ 1 / 0 }}", "", E.Template_Unsupported_Construct);
   Check ("{{ '-0xA'|int(base=16) }}", "-10");
   Check ("{{ '0o17'|int(base=8) }} {{ '0b101'|int(base=2) }}", "15 5");
   Check ("{{ '1_024'|int }}", "1024");
   Check ("{{ true|int }} {{ false|int }}", "1 0");
   Check ("{{ 'abc'|length }} {{ '7'|int }} {{ ''|default('fallback',true) }}", "3 7 fallback");
   Check ("{{ 'abc'|default('fallback') }}", "abc");

   --  Lists of messages can be copied, grouped and projected without
   --  turning message objects into their printed representation.
   Check ("{% set pairs=messages|groupby('role') %}"
          & "{% for group, rows in pairs %}{{ group }}={{ rows|length }};{% endfor %}",
          "assistant=1;tool=1;user=1;");
   Check ("{% set selected=messages|selectattr('role','equalto','user')|list %}"
          & "{% for message in selected %}{{ message.role }}:{{ message.content }}{% endfor %}",
          "", E.Template_Unsupported_Construct);
   Check ("{% set selected=messages|selectattr('role','equalto','assistant')|list %}"
          & "{% for message in selected %}{% for tool_call in message.tool_calls %}"
          & "{{ tool_call.name }}={{ tool_call.arguments }}{% endfor %}{% endfor %}",
          "", E.Template_Unsupported_Construct);
   Check ("{% set m=messages|map(attribute='role')|list %}{{ m|join(',') }}", "user,assistant,tool");
   Check ("{% set m=messages[0] %}{{ m is mapping }}", "True");
   Check ("{% set m=messages|list %}{{ m|tojson|length > 20 }}", "True");
   Check ("{{ []|tojson }} {{ {}|tojson }}", "[] {}");
   Check ("{% set names=['a','b'] %}{% set copied=names %}{{ copied|join(':') }}", "a:b");
   Check ("{% set values=[1,2,3] %}{{ values[-1] }}:{{ values[0] }}", "3:1");
   Check ("{% for k,v in {'a':'x','b':'y'}.items() %}{{ k }}={{ v }};{% endfor %}", "a=x;b=y;");
   Check ("{{ {'x':'a'}.get('absent','fallback') }}", "fallback");
   Check ("{{ {'x':'a'}.keys()|join(',') }}", "x");
   Check ("{{ {'x':'a'}.values()|join(',') }}", "a");

   --  Unicode escapes are decoded before being measured, while JSON's
   --  ASCII mode emits surrogate pairs for code points above the BMP.
   declare
      Face : constant String := Character'Val (16#F0#) & Character'Val (16#9F#)
        & Character'Val (16#98#) & Character'Val (16#80#);
   begin
      Check ("{{ '" & Face & "'|tojson(ensure_ascii=true) }}", """\ud83d\ude00""");
      Check ("{{ '" & Face & "'|length }}", "1");
   end;
   Check ("{{ strftime_now('%S')|length }}", "2");
   Check ("{% macro value() %}x{% endmacro %}{{ value }}", "", E.Template_Unsupported_Construct);
   Check ("{% set value=true %}{% if value %}yes{% endif %}", "yes");
   Check ("{% set value=false %}{% if value %}no{% else %}yes{% endif %}", "yes");
   Check ("{% set value=none %}{% if value %}no{% else %}yes{% endif %}", "yes");
   Check ("{% set value=3 %}{{ value }}", "3");
   Check ("{% set value='abc' %}{{ value }}", "abc");
   Check ("{% set value={'a':true} %}{{ value }}", "{'a': True}");
   Check ("{% set x=namespace(value='kept') %}{{ x.value }}", "kept");
   Check ("{{ [1,2,3]|sum }}", "6");
   Check ("{{ [1,2,3]|sum(start=4) }}", "10");
   Check ("{{ ['<','>']|join('&') }}", "<&>");
   Check ("{{ '<'|safe + ('>' ~ '&') }}", "<&gt;&amp;");
   Check ("{{ -1.5|round }}", "-2.0");
   Check ("{{ 'x' is ne('y') }} {{ 2 is divisibleby(2) }}", "True True");
   Check ("{% if messages[9].role == '' %}absent{% endif %}", "absent");
   Check ("{% set x=messages[9] %}{{ x is none }}", "True");
   Check ("{% for message in messages %}{% if message.tool_calls %}called{% endif %}{% endfor %}", "called");
   Check ("{% for message in messages %}{{ loop.revindex0 }}{{ loop.revindex }}{% endfor %}", "231201");
   Check ("{{ bos_token }}{{ eos_token }}{{ add_generation_prompt }}", "<s></s>True");
   Check ("{% if false %}{{ absent }}{% endif %}kept", "kept");
   Check ("{{ 'abc'[-10:10] }}", "", E.Template_Unsupported_Construct);
   Check ("{{ 'abc'[3:1] }}", "");
   Check ("{{ 'abc'[::-1] }}", "cba");
   Check ("{{ 'abc'|upper|lower|length }}", "3");
   Check ("{{ 'ab cd'|title }}", "Ab Cd");
   Check ("{{ 'AbC'|capitalize }}", "Abc");
   Check ("{{ 'abc'.startswith('ab') }} {{ 'abc'.endswith('bc') }}", "True True");
   Check ("{{ 'abc'.startswith('z') }} {{ 'abc'.endswith('z') }}", "False False");
   Check ("{{ ' x '.strip() }}", "x");
   Check ("{{ 'xxax'.lstrip('x') }} {{ 'xaxx'.rstrip('x') }}", "ax xa");
   Check ("{% for i in range(5,2,-1) %}{{ i }}{% endfor %}", "543");
   Check ("{% for i in range(2,2) %}{{ i }}{% endfor %}", "");
   Check ("{% if 1 < 2 <= 3 %}chain{% endif %}", "chain");
   Check ("{% if 3 >= 2 > 1 %}chain{% endif %}", "chain");
   Check ("{{ 2 in [1,2,3] }} {{ 4 not in [1,2,3] }}", "True True");
   Check ("{{ 'a' in {'a':1} }} {{ 'z' not in {'a':1} }}", "True True");
   Check ("{{ true and 'kept' }} {{ false or 'fallback' }}", "kept fallback");
   Check ("{{ 'yes' if true else 'no' }} {{ 'yes' if false else 'no' }}", "yes no");
   Check ("{{ (1 + 2) * 3 }}", "9");
   Check ("{{ 'x' * 3 }} {{ 2 * 'y' }}", "xxx yy");
   Check ("{{ [1,2] + [3] |join(',') }}", "", E.Template_Unsupported_Construct);
   Check ("{{ {'x':1}|tojson(sort_keys=true) }}", "{""x"": 1}");
   Check ("{{ 'é'|length }}", "1");
   Check ("{{ 'é'|tojson(ensure_ascii=true) }}", """\u00e9""");
   Check ("{% set x=namespace(value=1) %}{% for i in [2,3] %}{% set x.value=x.value+i %}"
          & "{% endfor %}{{ x.value }}", "6");
   Check ("{% for i in [] %}no{% else %}empty{% endfor %}", "", E.Template_Unbalanced_Block);
   Check ("{{ messages|length }}", "3");
   Check ("{{ messages[1].reasoning_content }}", "bounded reasoning");
   Check ("{{ messages[2].name }}:{{ messages[2].tool_call_id }}", "inspect:call-7");
   Check ("{{ messages[1].tool_calls|length }}", "1");
   Check ("{{ messages[0].tool_calls|length }}", "0");
   Check ("{{ messages[1].tool_calls[0].function.name }}", "inspect");
   --  Invalid declarations must fail even when their bodies are never called.
   Check ("{# unfinished", "", E.Template_Syntax_Error);
   Check ("{%   %}", "", E.Template_Syntax_Error);
   Check ("{% macro () %}{% endmacro %}", "", E.Template_Unsupported_Construct);
   Check ("{% macro f %}{% endmacro %}", "", E.Template_Unsupported_Construct);
   Check ("{% macro f(x) trailing %}{% endmacro %}", "", E.Template_Unsupported_Construct);
   Check ("{% macro f(x y) %}{% endmacro %}", "", E.Template_Unsupported_Construct);
   Check ("{% macro f(x=) %}{% endmacro %}", "", E.Template_Unsupported_Construct);
   Check ("{% macro f(x,,y) %}{% endmacro %}", "", E.Template_Unsupported_Construct);
   Check ("{% macro f(a,b,c,d,e,f,g,h,i) %}{% endmacro %}", "", E.Template_Unsupported_Construct);
   Check ("{% call 42 %}unreachable{% endcall %}", "", E.Template_Unsupported_Construct);
   Check ("{% macro pick(a,b,c,d,e,f,g,h) %}{{ h }}{% endmacro %}{{ pick(1,2,3,4,5,6,7,8) }}", "8");
   --  A malformed filter must not silently render its input unchanged.
   Check ("{{ 'secret'| }}", "", E.Template_Unknown_Filter);
   Check ("{{ 'secret'|replace }}", "", E.Template_Unknown_Filter);
   Check ("{{ 'secret'|replace('secret') }}", "", E.Template_Unknown_Filter);
   Check ("{{ 'secret'|replace('s' 'x') }}", "", E.Template_Unknown_Filter);
   Check ("{{ 'secret'|replace('s','x',1,2) }}", "", E.Template_Unknown_Filter);
   Check ("{{ 'secret'|replace(bogus='s',new='x') }}", "", E.Template_Unknown_Filter);
   Check ("{{ 'secret'|replace('s','x',1) }}", "xecret");
   --  Unmatched closing tags must fail at compile time. Strip one CRLF at a block or file boundary.
   Check ("{% endfilter %}", "", E.Template_Unbalanced_Block);
   Check ("{% endwith %}", "", E.Template_Unbalanced_Block);
   Check ("{% endset %}", "", E.Template_Unbalanced_Block);
   Check ("{% elif true %}", "", E.Template_Unbalanced_Block);
   Check ("{% raw %}unfinished", "", E.Template_Unbalanced_Block);
   Check ("{% if true %}" & ASCII.CR & ASCII.LF & "text{% endif %}", "text");
   Check ("text" & ASCII.CR & ASCII.LF, "text");
   Assert (Tests_Run >= 93, "the template boundary matrix was not fully traversed");
   Cv.Close (Talk);
   Tools.Close (Offered);
   Assert (Length (Missed) = 0, "template boundary mismatches:" & To_String (Missed));
exception
   when others =>
      Cv.Close (Talk);
      Tools.Close (Offered);
      raise;
end Template_Value_Contracts;
