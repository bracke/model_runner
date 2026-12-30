with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded;
with Ada.Text_IO; use Ada.Text_IO;
with GNAT.Expect; use GNAT.Expect;
with GNAT.Expect.TTY;
with GNAT.OS_Lib;

procedure Terminal_Checks is
   package D renames Ada.Directories;
   package OS renames GNAT.OS_Lib;
   package Env renames Ada.Environment_Variables;
   package US renames Ada.Strings.Unbounded;
   package TTY renames GNAT.Expect.TTY;
   use type D.File_Size;
   Root : constant String := D.Current_Directory;
   Old_Home : constant String := Env.Value ("HOME");
   Old_Cache : constant String := Env.Value ("XDG_CACHE_HOME", "");
   Old_Lang : constant String := Env.Value ("LANG", "C");
   PID : constant Integer := OS.Pid_To_Integer (OS.Current_Process_Id);
   Id : constant String := Ada.Strings.Fixed.Trim (PID'Image, Ada.Strings.Both);
   Home : constant String := "/tmp/terminal-" & Id;
   Project : constant String := Home & "/sample";
   Counters : constant String := "/tmp/counters-terminal-" & Id;
   Child : TTY.TTY_Process_Descriptor;
   Running : Boolean := False;
   Timeout : Positive := 12_000;
   Prompt : constant String := ASCII.ESC & "[>1u";
   Init : constant String := "/init generic project_name=sample check_command=true";

   procedure Start (Program : String; Args : OS.Argument_List; Rows, Columns : Natural) is
      Params : OS.Argument_List := Args;
   begin
      Non_Blocking_Spawn (Child, Program, Params, Buffer_Size => 65_536, Err_To_Out => True);
      Running := True;
      TTY.Set_Size (Child, Rows, Columns);
      for Arg of Params loop
         OS.Free (Arg);
      end loop;
   end Start;

   procedure Wait_For (Pattern : String) is
      Result : Expect_Match;
   begin
      Child.Expect (Result, Pattern, Timeout);
      if Result /= 1 then
         raise Program_Error with "timeout waiting for " & Pattern;
      end if;
   exception
      when Process_Died =>
         if Pattern /= "unexpected-terminal-sentinel" then
            Put_Line (Standard_Error, "closed while waiting for " & Pattern);
         end if;
         raise;
   end Wait_For;

   procedure See (S : String) is
      Pattern : US.Unbounded_String;
   begin
      for C of S loop
         if C in '\' | '.' | '[' | ']' | '(' | ')' | '+' | '*' | '?' | '|' | '^' | '$' | '{' | '}' then
            US.Append (Pattern, '\');
         end if;
         US.Append (Pattern, C);
      end loop;
      Wait_For (US.To_String (Pattern));
   end See;

   procedure Finish is
      Status : Integer;
   begin
      begin
         Wait_For ("unexpected-terminal-sentinel");
         raise Program_Error with "unexpected terminal output";
      exception
         when Process_Died => null;
      end;
      Child.Close (Status);
      Running := False;
      if Status /= 0 then
         raise Program_Error with "session failed" & Status'Image;
      end if;
   end Finish;

   procedure Keys (S : String) is
   begin
      Child.Send (S, Add_LF => False);
   end Keys;

   procedure Send_Line (S : String) is
   begin
      Keys (S & ASCII.CR);
   end Send_Line;
   F : File_Type;
begin
   if Env.Value ("PHASE12_SOURCE", "") = "" or else Ada.Strings.Fixed.Index (Root, "/tmp/") /= 1 then
      raise Program_Error with "run from staged tests under tools/phase12-run";
   end if;
   D.Create_Directory (Counters, "mode=700");
   D.Create_Directory (Home, "mode=700");
   D.Create_Directory (Project);
   Env.Set ("GCOV_PREFIX", Counters);
   Env.Set ("HOME", Home);
   Env.Set ("TERM", "xterm");
   Env.Set ("LANG", "C");
   Env.Set ("XDG_CACHE_HOME", Home & "/cache");
   D.Set_Directory (Project);
   Create (F, Out_File, "README.md");
   Put_Line (F, "owner text");
   Close (F);
   Start (Root & "/../bin/model_runner",
          [new String'(Root & "/fixtures/tiny-model.gguf"), new String'("--backend"), new String'("cpu"),
           new String'("--max-tokens"), new String'("1"), new String'("--threads"), new String'("1")], 34, 112);
   See ("Interactive mode");
   See (Prompt);
   Send_Line (Init);
   See ("Initialize the project as planned?");
   See ("Esc cancel");
   Keys ("" & ASCII.ESC & "");
   See ("nothing was initialized");
   See (Prompt);
   if D.Exists (".model_runner") then
      raise Program_Error with "cancelled initialization left state";
   end if;
   Send_Line (Init);
   See ("Initialize the project as planned?");
   See ("Esc cancel");
   Send_Line ("" & ASCII.ESC & "[B");
   See ("Change which input?");
   See ("Esc cancel");
   Send_Line ("" & ASCII.ESC & "[B");
   See ("Project name (what the project is called) [sample]");
   Send_Line ("retitled");
   See ("(project_name) = retitled");
   See ("Esc cancel");
   Send_Line ("" & ASCII.ESC & "[B");
   See ("Change which input?");
   See ("Esc cancel");
   Send_Line ("" & ASCII.ESC & "[B" & ASCII.ESC & "[B");
   See ("workspace");
   See ("Esc cancel");
   Send_Line ("" & ASCII.ESC & "[B");
   See ("(project_name) = retitled");
   See ("(work_isolation) = workspace");
   See ("Esc cancel");
   Send_Line ("");
   See ("initialized retitled");
   See (Prompt);
   Send_Line ("/state");
   See ("template: generic");
   See ("configuration revision: 1");
   See (Prompt);
   Send_Line ("/instruct documentation = Document interfaces");
   See ("created INSTR-001");
   See (Prompt);
   Send_Line ("/instruct documentation = Document interfaces");
   See ("INSTR-001 says that already");
   See (Prompt);
   Send_Line ("/instruct documentation = Test interfaces");
   See ("created INSTR-002");
   See (Prompt);
   Send_Line ("/req new Sample text=The service SHALL retain text");
   See ("created REQ-001");
   See (Prompt);
   Send_Line ("/task new Inspect kind=analysis");
   See ("created TASK-001");
   See (Prompt);
   Send_Line ("/accept 1");
   See ("several candidates have that number");
   See ("TASK-001, REQ-001");
   See (Prompt);
   Send_Line ("/accept all");
   See ("REQ-001 is accepted");
   See ("derived TASK-002");
   See ("TASK-001 is ready");
   See ("TASK-002 is ready");
   See (Prompt);
   Send_Line ("/task cancel TASK-002");
   See ("yes/no");
   Send_Line ("no");
   See ("TASK-002 was left as it was");
   See (Prompt);
   Send_Line ("/task cancel TASK-002");
   See ("yes/no");
   Send_Line ("yes");
   See ("cancelled");
   See (Prompt);
   Send_Line ("/state");
   See ("cancelled tasks: 1");
   See ("REQ-001");
   See ("TASK-002");
   See (Prompt);
   Send_Line ("/task new First review kind=analysis");
   See ("created TASK-003");
   See (Prompt);
   Send_Line ("/task new Second review kind=analysis");
   See ("created TASK-004");
   See (Prompt);
   Send_Line ("/task reject all");
   See ("TASK-003 (First review)");
   See ("TASK-004 (Second review)");
   See ("yes/no");
   Send_Line ("no");
   See ("nothing is rejected");
   See (Prompt);
   Send_Line ("/task accept all");
   See ("TASK-003 is ready");
   See ("TASK-004 is ready");
   See (Prompt);
   Send_Line ("/decision new Review text=Limit the review steps");
   See ("created DEC-001");
   See (Prompt);
   Send_Line ("/decision accept DEC-001");
   See ("DEC-001 is accepted");
   See (Prompt);
   Send_Line ("/decision govern DEC-001 agents.max_steps 4 overrides=CONFIG");
   See ("yes/no");
   Send_Line ("no");
   See ("the configuration keeps what it says");
   See (Prompt);
   Send_Line ("/instruct documentation = Document interfaces overriding DEC-001");
   See ("created INSTR-003");
   See (Prompt);
   Send_Line ("/instruct");
   See ("INSTR-002");
   See ("INSTR-003");
   See (Prompt);
   Send_Line ("/task new Draft kind=analysis");
   See ("created TASK-005");
   See (Prompt);
   Send_Line ("/req new Export text=The service SHALL export bytes");
   See ("created REQ-002");
   See (Prompt);
   Send_Line ("/reject all");
   See ("TASK-005 (Draft)");
   See ("REQ-002 (Export)");
   See ("yes/no");
   Send_Line ("no");
   See ("nothing is rejected");
   See (Prompt);
   Send_Line ("/reject all");
   See ("TASK-005 (Draft)");
   See ("REQ-002 (Export)");
   See ("yes/no");
   Send_Line ("yes");
   See ("REQ-002 is rejected");
   See ("TASK-005 is rejected");
   See (Prompt);
   Send_Line ("/accept REQ-002");
   See ("MR-FRAMEWORK-0019");
   See ("/req reconsider REQ-002");
   See (Prompt);
   Send_Line ("/accept TASK-005");
   See ("MR-FRAMEWORK-0019");
   See ("/task reconsider TASK-005");
   See (Prompt);
   Send_Line ("/task reconsider TASK-005");
   See ("TASK-005 is a candidate");
   See (Prompt);
   Send_Line ("/accept TASK-005");
   See ("TASK-005 is ready");
   See (Prompt);
   Send_Line ("/reject TASK-005");
   See ("MR-FRAMEWORK-0019");
   See ("/task cancel TASK-005");
   See (Prompt);
   Send_Line ("/task new ""a=b is broken"" kind=analysis");
   See ("created TASK-006");
   See ("a=b is broken");
   See (Prompt);
   Send_Line ("/task edit TASK-006 title=Inspect assignments");
   See ("TASK-006 is revised");
   See (Prompt);
   Send_Line ("/task edit TASK-006 title=Inspect assignments");
   See ("nothing is revised");
   See (Prompt);
   Send_Line ("/task note TASK-006");
   See ("what to note");
   See (Prompt);
   Send_Line ("/task note TASK-006 Preserve spaces");
   See ("TASK-006 is revised");
   See (Prompt);
   Send_Line ("/task note TASK-006 Preserve equals");
   See ("TASK-006 is revised");
   See (Prompt);
   Send_Line ("/task show TASK-006");
   See ("Inspect assignments");
   See ("Preserve spaces -- Preserve equals");
   See (Prompt);
   Send_Line ("/task depend TASK-006 TASK-003");
   See ("TASK-006 waits for TASK-003");
   See (Prompt);
   Send_Line ("/task depend TASK-006 TASK-003 TASK-004");
   See ("depend takes one other task");
   See (Prompt);
   Send_Line ("/task depend TASK-006 TASK-003");
   See ("waiting for TASK-003 already");
   See (Prompt);
   Send_Line ("/task depend TASK-006 TASK-003 remove");
   See ("TASK-006 no longer waits for TASK-003");
   See (Prompt);
   Send_Line ("/task depend TASK-006 TASK-003 remove");
   See ("TASK-006 does not wait for TASK-003");
   See (Prompt);
   Send_Line ("/task depend TASK-006 TASK-002");
   See ("TASK-002 is cancelled");
   See ("/task reopen TASK-002");
   See (Prompt);
   Send_Line ("/task split TASK-006 Parser; parser");
   See ("one part is the task itself");
   See (Prompt);
   Send_Line ("/task split TASK-006 Read inputs; Check output");
   See ("created TASK-007");
   See ("Read inputs");
   See ("created TASK-008");
   See ("Check output");
   See (Prompt);
   Send_Line ("/task split TASK-006 Read inputs; Check output");
   See ("has parts already");
   See ("is a part already: TASK-007");
   See ("is a part already: TASK-008");
   See (Prompt);
   Send_Line ("/task list parent=TASK-006");
   See ("TASK-007");
   See ("TASK-008");
   See (Prompt);
   Send_Line ("/spec new Format text=Preserve spaces");
   See ("created SPEC-001");
   See (Prompt);
   Send_Line ("/state");
   See ("specifications waiting to be accepted");
   See (Prompt);
   Send_Line ("/spec accept SPEC-001");
   See ("SPEC-001 is accepted");
   See (Prompt);
   Send_Line ("/state");
   See ("decisions in force");
   See ("specifications in force");
   See (Prompt);
   Send_Line ("/decision govern DEC-001 agents.max_steps 4 overrides=CONFIG");
   See ("DEC-001 governs scalar.agents.max_steps = 4");
   See ("nothing changed");
   See (Prompt);
   Send_Line ("/reconfigure scalar.task.max_steps.analysis=5");
   See ("DEC-001 rules agents.max_steps = 4");
   See ("/decision obsolete DEC-001");
   See (Prompt);
   Send_Line ("/state");
   See ("configuration revision: 1");
   See (Prompt);
   Send_Line ("/exit");
   Finish;
   Open (F, In_File, "README.md");
   if D.Size ("README.md") /= 11 or else Get_Line (F) /= "owner text" or else not End_Of_File (F) then
      raise Program_Error with "modified project content";
   end if;
   Close (F);
   D.Set_Directory (Root);
   Env.Set ("HOME", Old_Home);
   Env.Set ("LANG", Old_Lang);
   Env.Set ("XDG_CACHE_HOME", Old_Cache);
   Env.Set ("MODEL_RUNNER_TEST_INTERACTIVE_WORK", "1");
   Timeout := 20_000;
   Start ("bin/tests", [new String'("test"), new String'("--only"),
                        new String'("the project state : bare /work on a terminal")], 35, 122);
   See ("Esc cancel");
   Keys ("" & ASCII.ESC);
   See ("Esc cancel");
   Keys ("" & ASCII.CR);
   See ("Esc cancel");
   Send_Line (ASCII.ESC & "[B");
   See ("yes/no");
   Send_Line ("no");
   See ("yes/no");
   Send_Line ("yes");
   Wait_For ("Successful Tests:\s+1\s");
   Finish;
   Create (F, Out_File, Counters & "/passed");
   Close (F);
   Put_Line ("Interactive setup and work selection passed");
exception
   when others =>
      if Running then
         Child.Close;
      end if;
      raise;
end Terminal_Checks;
