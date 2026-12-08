separate (Tests.Framework_Cases)
procedure Inspection_Commands_Preserve_State (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   use type Nt.Entity;
   Store : S.Store;
   Change : S.Transaction;
   Status : E.Error_Info;
   Recovery : S.Recovery_Report;
   Root, Req, Id, Decision, Instruction : Unbounded_String;
   Given : Tk.Field_Map;
   Original_Requirement : Nt.Entity;
   Original_Task, Original_Config : Unbounded_String;

   procedure Open is
   begin
      S.Open (Store, To_String (Root), Recovery, Status);
      Assert (E.Is_Ok (Status), "inspection fixture could not reopen: " & Code_Of (Status));
   end Open;

   procedure Unchanged is
      Definition : R.Item;
      Requirement : Nt.Entity;
   begin
      Open;
      Tk.Definition (Store, To_String (Id), Definition, Status);
      Assert (E.Is_Ok (Status) and then R.Serialize (Definition) = To_String (Original_Task),
              "inspection changed the task definition");
      Assert (R.Serialize (Cf.Required (Store)) = To_String (Original_Config),
              "inspection changed the effective configuration");
      Nt.Read (Store, Nt.Requirement, To_String (Req), Requirement, Status);
      Assert (E.Is_Ok (Status) and then Requirement = Original_Requirement,
              "inspection revised or approved the requirement");
      Assert (Tk.State_Of (Store, To_String (Id)) = "accepted", "inspection changed task approval");
      S.Close (Store);
      Assert (Read_Whole (To_String (Root) & "/src/parser.ads")
                = "package Parser is" & LF & "   --  Advance one token." & LF
                  & "   procedure Next;" & LF & "end Parser;" & LF,
              "inspection edited its source");
   end Unchanged;

   procedure Issue (Line : String; Contains : String := "") is
      Said : constant String := Command_Output (To_String (Root), [Line]);
   begin
      Assert (Said'Length > 0 and then Ada.Strings.Fixed.Index (Said, "MR-") = 0,
              "inspection did not answer the valid command: " & Line & LF & Said);
      Assert (Contains = "" or else Ada.Strings.Fixed.Index (Said, Contains) > 0,
              "inspection lost the named subject: " & Line & LF & Said);
      Unchanged;
   end Issue;

   procedure Refused (Line : String; Contains : String) is
      Said : constant String := Command_Output (To_String (Root), [Line]);
   begin
      Assert (Ada.Strings.Fixed.Index (Said, "MR-") > 0
              and then Ada.Strings.Fixed.Index (Said, Contains) > 0,
              "inspection did not report the invalid command: " & Line & LF & Said);
      Unchanged;
   end Refused;
begin
   Task_Project
     (Store, "inspection-command-contracts",
      "set components = parser" & LF & "map component.parser = roots=src/" & LF
      & "task_kind test = notes?" & LF
      & "set execution.allowed = test" & LF
      & "profile checks = Oracle: test -f tests/parser_tests.adb" & LF
      & "scalar verification.default = checks" & LF
      & "scalar work.lease = 90" & LF
      & "scalar agents.max_children = 8" & LF
      & "scalar agents.max_depth = 8" & LF
      & "map permission.project.write_source = roots=src/" & LF
      & "map permission.project.use_network = off" & LF
      & "map permission.project.create_children = max_depth=1, max_children=1" & LF
      & "map permission.kind.analysis.read_source = inherit" & LF
      & "map permission.kind.implementation.write_source = roots=src/parser/" & LF
      & "map permission.kind.implementation.use_network = on" & LF
      & "map permission.kind.test = none" & LF);
   Root := To_Unbounded_String (Fresh_Root (Store));
   Dirs.Create_Path (To_String (Root) & "/src");
   Dirs.Create_Path (To_String (Root) & "/tests");
   Put_File (To_String (Root) & "/src/parser.ads",
             "package Parser is" & LF & "   --  Advance one token." & LF
             & "   procedure Next;" & LF & "end Parser;" & LF);
   Put_File (To_String (Root) & "/src/parser.adb",
             "package body Parser is" & LF & "   procedure Next is null;" & LF & "end Parser;" & LF);
   Put_File (To_String (Root) & "/src/main.adb",
             "with Parser;" & LF & "procedure Main is" & LF & "begin" & LF
             & "   Parser.Next;" & LF & "end Main;" & LF);
   Put_File (To_String (Root) & "/tests/parser_tests.adb",
             "with Parser;" & LF & "procedure Parser_Tests is" & LF & "begin" & LF
             & "   Parser.Next;" & LF & "end Parser_Tests;" & LF);
   Dirs.Create_Path (To_String (Root) & "/src/lexer");
   Dirs.Create_Path (To_String (Root) & "/src/native");
   Dirs.Create_Path (To_String (Root) & "/src/scripts");
   Dirs.Create_Path (To_String (Root) & "/src/web");
   Put_File (To_String (Root) & "/src/lexer/lexer.ads",
             "package Lexer is" & LF & "   function Peek return Character;" & LF
             & "   procedure Advance;" & LF & "end Lexer;" & LF);
   Put_File (To_String (Root) & "/src/lexer/lexer.adb",
             "package body Lexer is" & LF & "   function Peek return Character is ('x');" & LF
             & "   procedure Advance is null;" & LF & "end Lexer;" & LF);
   Put_File (To_String (Root) & "/src/pipeline.adb",
             "with Parser; with Lexer;" & LF & "procedure Pipeline is" & LF & "begin" & LF
             & "   Lexer.Advance;" & LF & "   Parser.Next;" & LF & "end Pipeline;" & LF);
   Put_File (To_String (Root) & "/src/native/math.h",
             "int add_values(int left, int right);" & LF);
   Put_File (To_String (Root) & "/src/native/math.c",
             "#include ""math.h""" & LF
             & "int add_values(int left, int right) { return left + right; }" & LF);
   Put_File (To_String (Root) & "/src/scripts/helper.py",
             "def normalize_token(value):" & LF & "    return value.strip().lower()" & LF);
   Put_File (To_String (Root) & "/src/web/client.ts",
             "export function renderToken(value: string): string { return value; }" & LF);
   Nt.Propose (Store, Change, Nt.Requirement, "PARSER", "Advance safely", "Advance one token.",
               "The parser test must pass.", "user", "", "parser", Req, Status);
   Assert (E.Is_Ok (Status), "inspection requirement could not be proposed");
   Nt.Move (Store, Change, Nt.Requirement, To_String (Req), "accepted", Tr.Ordinary_Only, Status);
   Assert (E.Is_Ok (Status), "inspection requirement could not be accepted");
   Nt.Link (Store, Change, Nt.Requirement, To_String (Req), Nt.Implementation, "src/parser.adb", Status);
   Nt.Link (Store, Change, Nt.Requirement, To_String (Req), Nt.Test, "tests/parser_tests.adb", Status);
   S.Commit (Store, Change, Status);
   Assert (E.Is_Ok (Status), "inspection requirement links could not be committed");
   Nt.Propose (Store, Change, Nt.Decision, "LEASE", "Bound work leases",
               "Work leases remain bounded.", "", "user", "", "project", Decision, Status);
   Nt.Govern (Store, Change, Nt.Decision, To_String (Decision),
              "scalar.work.lease", "120", "CONFIG", Status);
   Nt.Move (Store, Change, Nt.Decision, To_String (Decision), "accepted",
            Tr.Ordinary_Only, Status);
   S.Commit (Store, Change, Status);
   Assert (E.Is_Ok (Status), "inspection decision could not be committed");
   Au.Instruct (Store, Change, "scalar.work.lease", "90", To_String (Decision),
                "user", Instruction, Status);
   S.Commit (Store, Change, Status);
   Assert (E.Is_Ok (Status), "inspection instruction could not be committed");
   Au.Instruct (Store, Change, "scalar.agents.max_steps", "12", "",
                "user", Instruction, Status);
   S.Commit (Store, Change, Status);
   Assert (E.Is_Ok (Status), "second inspection instruction could not be committed");
   Given := Fields ("Inspect Parser.Next", "implementation", "component", "parser");
   Given.Include ("requirements", To_String (Req));
   Given.Include ("notes", "Keep input bounded.");
   Tk.Create (Store, Change, Given, "user", "", Id, Status);
   S.Commit (Store, Change, Status);
   Assert (E.Is_Ok (Status), "inspection task could not be committed");
   Tk.Move (Store, Change, To_String (Id), "accepted", "", Status => Status);
   S.Commit (Store, Change, Status);
   Assert (E.Is_Ok (Status), "inspection task could not be accepted");
   Original_Task := To_Unbounded_String (R.Serialize (Definition_Of (Store, To_String (Id))));
   Original_Config := To_Unbounded_String (R.Serialize (Cf.Required (Store)));
   Nt.Read (Store, Nt.Requirement, To_String (Req), Original_Requirement, Status);
   Assert (E.Is_Ok (Status), "inspection requirement baseline was not read");
   S.Close (Store);

   Issue ("/state", To_String (Id));
   Issue ("/config", "component.parser");
   Issue ("/config work", "work");
   Issue ("/config permission", "permission");
   Issue ("/config task_kind.implementation", "implementation");
   Issue ("/config verification", "checks");
   Issue ("/config work.lease", "INSTR-");
   Issue ("/config agents.max_steps", "INSTR-");
   Issue ("/config agents.max_children", "project's create_children");
   Issue ("/config permission.kind.analysis.read_source");
   Issue ("/config permission.kind.implementation.use_network");
   Issue ("/config permission.kind.implementation.write_source");
   Issue ("/config permission.kind.implementation.nonesuch", "no capability");
   Issue ("/config permission.kind.analysis.use_network");
   Issue ("/config permission.kind.analysis.read_source");
   Issue ("/config permission.kind.analysis.write_source");
   Issue ("/config permission.kind.test.read_source", "withheld");
   Issue ("/config run_tests");
   Issue ("/config task.max_seconds.unknown", "no kind");
   Issue ("/config task.profile");
   Issue ("/config task.profile.implementation");
   Issue ("/config task.coordination.implementation");
   Issue ("/config map.model.default", "built in");
   Issue ("/config write_specs");
   Issue ("/config diff 0 0");
   Refused ("/config diff 999", "revision 999");
   Refused ("/config diff 1 999", "revision 999");
   Issue ("/config diff 1 1");
   Issue ("/task show " & To_String (Id), "Keep input bounded.");
   Issue ("/task audit " & To_String (Id), To_String (Id));
   Issue ("/task plan " & To_String (Id), To_String (Id));
   Issue ("/task context " & To_String (Id) & " --verbose", "Advance one token.");
   Issue ("/task list state=ready", To_String (Id));
   Issue ("/tree", "src");
   Issue ("/scan --verbose", "TypeScript");
   Issue ("/tree .", "src");
   Issue ("/tree src/", "parser");
   Issue ("/tree src/lexer", "lexer.ads");
   Issue ("/tree src/native/math.c", "math.c");
   Issue ("/tree tests/", "parser_tests.adb");
   Issue ("/sym Parser.Next", "src/parser.ads");
   Issue ("/sym Parser", "src/parser.ads");
   Issue ("/sym parser", "src/parser.ads");
   Issue ("/sym *Next*", "src/parser.ads");
   Issue ("/sym Lexer.Peek", "src/lexer/lexer.ads");
   Issue ("/sym Lexer.Advance", "src/lexer/lexer.ads");
   Issue ("/sym Pipeline", "src/pipeline.adb");
   Issue ("/sym add_values", "src/native/math.c");
   Issue ("/sym normalize_token", "src/scripts/helper.py");
   Issue ("/refs Parser.Next", "src/main.adb");
   Issue ("/refs Lexer.Advance", "src/pipeline.adb");
   Issue ("/refs add_values");
   Issue ("/refs src/parser.ads", "src/parser.ads");
   Issue ("/deps Main", "Parser");
   Issue ("/deps Pipeline", "Lexer");
   Issue ("/deps src/pipeline.adb", "Parser");
   Issue ("/users Parser", "Main");
   Issue ("/users Lexer", "Pipeline");
   Issue ("/users src/lexer/lexer.ads", "Pipeline");
   Issue ("/search Advance", "parser.ads");
   Issue ("/search Advance --verbose", "parser.ads");
   Issue ("/search normalize token --verbose", "helper.py");
   Issue ("/search add values", "math.c");
   Issue ("/search Keep input bounded", To_String (Id));
   Issue ("/search Work leases remain bounded", To_String (Decision));
   Issue ("/impact src/parser.ads", "parser_tests.adb");
   Issue ("/impact ./src/parser.adb", To_String (Req));
   Issue ("/impact src/lexer/lexer.ads", "pipeline.adb");
   Issue ("/impact Lexer", "Pipeline");
   Issue ("/trace " & To_String (Req), "tests/parser_tests.adb");
   Issue ("/trace " & To_String (Id), To_String (Req));
   Issue ("/trace src/parser.adb", To_String (Req));
   Issue ("/trace " & To_String (Decision), "project");
   Issue ("/trace src/lexer/lexer.ads");
   Issue ("/trace Pipeline");
   Issue ("/trace src/native/math.c");
   Issue ("/req show " & To_String (Req), "Advance safely");
exception
   when others =>
      S.Close (Store);
      raise;
end Inspection_Commands_Preserve_State;
