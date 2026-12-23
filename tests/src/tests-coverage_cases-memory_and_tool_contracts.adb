with System;
with Model_Runner.Bytes;
with Model_Runner.Byte_Sources.Memory;
with Model_Runner.Conversation;
with Model_Runner.Templates;
with Model_Runner.Tools;

separate (Tests.Coverage_Cases)
procedure Memory_And_Tool_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package B renames Model_Runner.Bytes;
   package M renames Model_Runner.Byte_Sources.Memory;
   package Cv renames Model_Runner.Conversation;
   package Tp renames Model_Runner.Templates;
   package Tools renames Model_Runner.Tools;
   use type System.Address;
   use type B.Byte_Array;
   use type E.Error_Code;
   Data : aliased B.Byte_Array := [5 => 1, 6 => 2, 7 => 3, 8 => 4];
   Empty : aliased B.Byte_Array := [1 .. 0 => 0];
   Source : M.Buffer_Source (Data'Access);
   Empty_Source : M.Buffer_Source (Empty'Access);
   Missing : M.Buffer_Source (null);
   Status : E.Error_Info;
   Talk : Cv.History;
   Offered : aliased Tools.Definitions;
   Template : Tp.Compiled;
   Room : String (1 .. 16_384);
   Last : Natural := 0;

   procedure No_Bytes (Offset : B.Byte_Count) is
      Target : B.Byte_Array (11 .. 12) := [others => 99];
   begin
      M.Read (Source, Offset, Target, Status);
      Assert (Status.Code = E.GGUF_Truncated and then Target = [0, 0],
              "out-of-bounds memory input retained stale destination bytes");
   end No_Bytes;
begin
   --  Absolute offsets count from zero, independently of the caller's
   --  array bounds. Failure zeros the destination and carries a real error.
   declare
      Target : B.Byte_Array (11 .. 12);
      Whole : B.Byte_Array (21 .. 24);
      None : B.Byte_Array (1 .. 0);
   begin
      M.Read (Source, 1, Target, Status);
      Must (Status, "read a bounded middle slice from non-one-based memory");
      Assert (Target = [2, 3], "memory source treated an absolute offset as an Ada array index");
      M.Read (Source, 0, Whole, Status);
      Must (Status, "read the exact memory boundary");
      Assert (Whole = [1, 2, 3, 4], "exact-boundary memory read changed the source bytes");
      No_Bytes (3);
      No_Bytes (4);
      No_Bytes (B.Byte_Count'Last);
      M.Read (Missing, 0, Target, Status);
      Assert (Status.Code = E.GGUF_Truncated and then Target = [0, 0],
              "absent memory was treated as successful input");
      M.Read (Empty_Source, 0, None, Status);
      Must (Status, "read an empty slice of a present empty buffer");
      M.Read (Empty_Source, 0, Target, Status);
      Assert (Status.Code = E.GGUF_Truncated and then Target = [0, 0],
              "empty memory filled a nonempty destination");
   end;
   Assert (M.Base (Source) = Data'Address and then M.Base (Empty_Source) = System.Null_Address
           and then M.Base (Missing) = System.Null_Address, "memory mapping identity changed at an empty boundary");
   Assert (not M.Is_Mapped (Source) and then not M.Changed (Source) and then M.Name (Source) = "<memory>",
           "a caller-owned buffer was reported as a mapped or changed external file");

   --  Tool schema values remain typed when Qwen writes them: nested lists
   --  and mappings use Python representations; the schema mapping itself
   --  keeps its JSON spelling. Nothing below invokes the offered function.
   Tools.Read
     (Offered,
      "{""type"":""function"",""function"":{""name"":""owned"","
      & """description"":""  line\n\tquote\""\\tail\r  "","
      & """parameters"":{""type"":""object"",""properties"":{"
      & """p"":{""type"":[""string"",""null""],""description"":""  field text  "","
      & """enum"":[""x"",1,true,false,null,[""a"",{""z"":[2]}]],"
      & """default"":[{""text"":""v"",""flag"":true},[""a"",""b""],false,null],"
      & """metadata"":{""quote"":""a\""b"",""array"":[1,2]},"
      & """required"":[""x"",3],""empty"":[],""absent"":null},""q"":false},""required"":[]},"
      & """return"":[true,false,null,{""r"":[""z"",2]}]}}",
      Status);
   Must (Status, "read independently authored nested tool schema");
   Cv.Open (Talk, Status => Status);
   Must (Status, "open tool rendering history");
   Cv.Append (Talk, Cv.User_Role, "render the offered schema", Status);
   Must (Status, "append schema rendering input");
   Tp.Compile (Template, "{{ tools[0]|qwen_tool }}", Status => Status);
   Must (Status, "compile Qwen schema rendering");
   Tp.Render (Template, Talk, "", "", False, Room, Last, Status, Tools => Offered'Access);
   Must (Status, "render deeply typed Qwen schema");
   declare
      Output : constant String := Room (1 .. Last);
   begin
      Says (Output, "<name>owned</name>");
      Says (Output, "line" & LF & ASCII.HT & "quote""\tail");
      Says (Output, "<description>field text</description>");
      Says (Output, "<type>['string', 'null']</type>");
      Says (Output, "<enum>[`x`, 1, True, False, None, ['a', {'z': [2]}]]</enum>");
      Says (Output, "<default>[{'text': 'v', 'flag': True}, ['a', 'b'], False, None]</default>");
      Says (Output, "<required>[`x`, 3]</required>");
      Says (Output, "<empty>[]</empty>");
      Says (Output, "<absent>None</absent>");
      Says (Output, "<return>[True, False, None, {'r': ['z', 2]}]</return>");
      Says (Output, "<metadata>{");
      Assert (Ada.Strings.Fixed.Index (Output, "<required>[]") = 0,
              "an empty required list was presented as a nonempty constraint");
      Assert (Output (Output'Last - 10 .. Output'Last) = "</function>",
              "a nested schema left the function frame unclosed");
   end;
   Tools.Read (Offered, "[{""name"":""a""},{""name"":""b"",""d"":"""
     & String'(1 .. Tools.Max_Definition_Bytes - 36 => 'x')
     & """}]", Status);
   Assert (Status.Code = E.Tools_Too_Large, "oversized second definition is refused");
   Assert (Tools.Count (Offered) = 0, "no definitions are kept after a failed read");
   Tools.Read (Offered, "[{""name"":""a""}]", Status);
   Assert (E.Is_Ok (Status), "reuse reads a small valid definition");
   Assert (Tools.Count (Offered) = 1, "one definition is offered after reuse");
   Tp.Close (Template);
   Tools.Close (Offered);
   Cv.Close (Talk);
exception
   when others =>
      Tp.Close (Template);
      Tools.Close (Offered);
      Cv.Close (Talk);
      raise;
end Memory_And_Tool_Contracts;
