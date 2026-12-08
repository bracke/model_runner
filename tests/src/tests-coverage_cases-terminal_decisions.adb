with Ada.Real_Time;
with Ada.Environment_Variables;
with Ada.Streams;
with Child_Guards;
with Hostkit;
with Hostkit.Descriptors;
with Hostkit.Pty;
with Hostkit.Spawn;

separate (Tests.Coverage_Cases)
procedure Terminal_Decisions (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Pty renames Hostkit.Pty;
   package Ds renames Hostkit.Descriptors;
   package Sp renames Hostkit.Spawn;
   use type Ada.Real_Time.Time;
   use type Ada.Streams.Stream_Element_Offset;
   use type Ds.Transfer_Outcome;
   use type Sp.Spawn_Outcome;
   use type Sp.Wait_State;
   Root : constant String := Fresh ("terminal-decisions");
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;

   function State (Kind : Nt.Intent_Kind; Id : String) return String is
   begin
      S.Open (Store, Root, Recovery, Status);
      Must (Status, "open terminal decision state");
      declare
         Value : constant String := Nt.State_Of (Store, Kind, Id);
      begin
         S.Close (Store);
         return Value;
      end;
   end State;

   procedure Terminal (Line, Question, Answer, Expected : String) is
      Pair : Pty.Pair;
      Options : Sp.Options;
      Child : Sp.Process_Handle;
      Guard : Child_Guards.Guard;
      Result : Sp.Status;
      Args : Hostkit.String_Vectors.Vector;
      Output : Unbounded_String;
      Finished : Boolean := False;

      procedure Collect (Wait : Integer) is
         Buffer : Ada.Streams.Stream_Element_Array (1 .. 4096);
         Last : Ada.Streams.Stream_Element_Offset;
      begin
         if Ds.Wait_Readable (Pair.From_Child, Wait)
           and then Ds.Read (Pair.From_Child, Buffer, Last) = Ds.Transfer_Ok
         then
            for Byte of Buffer (Buffer'First .. Last) loop
               Append (Output, Character'Val (Byte));
            end loop;
            Assert (Length (Output) <= 256 * 1024, "terminal decision exceeded its bounded transcript");
         end if;
      end Collect;

      procedure Await (Text : String) is
         Deadline : constant Ada.Real_Time.Time := Ada.Real_Time.Clock + Ada.Real_Time.Seconds (10);
      begin
         loop
            exit when Ada.Strings.Fixed.Index (To_String (Output), Text) > 0;
            Assert (Ada.Real_Time.Clock < Deadline,
                    "terminal did not ask " & Text & LF & To_String (Output));
            Collect (50);
         end loop;
      end Await;

      procedure Send (Text : String) is
         Keys : Ada.Streams.Stream_Element_Array (1 .. Ada.Streams.Stream_Element_Offset (Text'Length));
         Last : Ada.Streams.Stream_Element_Offset;
         Outcome : Ds.Transfer_Outcome;
      begin
         for Index in Text'Range loop
            Keys (Ada.Streams.Stream_Element_Offset (Index - Text'First + 1)) := Character'Pos (Text (Index));
         end loop;
         Outcome := Ds.Write (Pair.To_Child, Keys, Last);
         Assert (Outcome = Ds.Transfer_Ok and then Last = Keys'Last, "terminal answer was not written whole");
      end Send;
   begin
      Assert (Pty.Open (Pair), "open terminal decision pseudo-terminal");
      Options.Working_Directory := To_Unbounded_String (Root);
      Options.Replace_Environment := True;
      Options.Environment.Append (To_Unbounded_String ("PATH=" & Ada.Environment_Variables.Value ("PATH")));
      Options.Environment.Append (To_Unbounded_String ("TERM=xterm"));
      Options.Environment.Append
        (To_Unbounded_String ("MODEL_RUNNER_TEST_CATALOG=" & Dirs.Full_Name ("../resources/messages/catalog.txt")));
      if Ada.Environment_Variables.Exists ("GCOV_PREFIX") then
         Options.Environment.Append
           (To_Unbounded_String ("GCOV_PREFIX=" & Ada.Environment_Variables.Value ("GCOV_PREFIX")));
      end if;
      Assert (Pty.Set_Size (Pair, (Rows => 24, Columns => 100)) and then Pty.Attach (Pair, Options),
              "attach terminal decision pseudo-terminal");
      Args.Append (To_Unbounded_String ("session-command"));
      Args.Append (To_Unbounded_String (Line));
      Assert (Sp.Start (Hostkit.Fs.Own_Executable, Args, Options, Child) = Sp.Spawn_Ok,
              "start native terminal decision command");
      Child_Guards.Watch (Guard, Child);
      Pty.Close_Device (Pair);
      Await (Question);
      Send (Answer & ASCII.CR);
      for Turn in 1 .. 300 loop
         Collect (50);
         if Child_Guards.Wait (Guard, 0.01, Result) then
            Finished := True;
            exit;
         end if;
      end loop;
      Collect (0);
      Assert (Finished and then Result.State = Sp.Wait_Exited and then Result.Exit_Code = 0,
              "terminal command failed or did not finish: " & To_String (Output));
      Says (To_String (Output), Expected);
      Pty.Close (Pair);
   exception
      when others =>
         Pty.Close (Pair);
         raise;
   end Terminal;
begin
   Assert (Pty.Is_Supported, "terminal coverage requires Linux pseudo-terminals");
   Initialize
     (Store, Root,
      "set components = parser" & LF & "set components = lexer" & LF
      & "map component.parser = roots=src/parser/" & LF
      & "map component.lexer = roots=src/lexer/" & LF);
   S.Close (Store);
   Dirs.Create_Path (Root & "/src/parser");
   Dirs.Create_Path (Root & "/src/lexer");
   Put (Root & "/source.txt", "developer-owned source" & LF);

   Issue (Root, "/req new First text=The parser SHALL retain bytes");
   Issue (Root, "/req revise REQ-001 scope=parser");
   Issue (Root, "/req accept REQ-001");
   Issue (Root, "/req new Replacement text=The lexer SHALL retain every byte");
   Issue (Root, "/req revise REQ-002 scope=lexer");
   Terminal ("/req supersede REQ-001 REQ-002", "Enter is no", "", "left as it was");
   Assert (State (Nt.Requirement, "REQ-001") = "accepted"
           and then State (Nt.Requirement, "REQ-002") = "candidate",
           "default terminal reply superseded or accepted an intent");
   Terminal ("/req supersede REQ-001 REQ-002", "Enter is no", "yes", "superseded");
   Assert (State (Nt.Requirement, "REQ-001") = "obsolete"
           and then State (Nt.Requirement, "REQ-002") = "accepted",
           "explicit terminal replacement lost the accepted authority");
   Terminal ("/req obsolete REQ-002", "Enter is no", "no", "left as it was");
   Assert (State (Nt.Requirement, "REQ-002") = "accepted", "declined retirement changed accepted intent");
   Terminal ("/req obsolete REQ-002", "Enter is no", "yes", "obsolete");
   Assert (State (Nt.Requirement, "REQ-002") = "obsolete", "confirmed retirement was not persisted");

   --  Bulk rejection names every register's candidate. Default refusal
   --  must leave all four independently inspectable definitions intact.
   Issue (Root, "/task new Waiting review kind=analysis");
   Issue (Root, "/req new Waiting requirement text=The parser SHALL stop at the bound");
   Issue (Root, "/decision new Waiting decision text=The bound is configured");
   Issue (Root, "/spec new Waiting specification text=The protocol describes the bound");
   Terminal ("/reject all", "yes/no", "no", "nothing is rejected");
   Assert (State (Nt.Requirement, "REQ-003") = "candidate"
           and then State (Nt.Decision, "DEC-001") = "candidate"
           and then State (Nt.Specification, "SPEC-001") = "candidate",
           "declined bulk rejection changed a register");
   Terminal ("/reject all", "yes/no", "yes", "rejected");
   Assert (State (Nt.Requirement, "REQ-003") = "rejected"
           and then State (Nt.Decision, "DEC-001") = "rejected"
           and then State (Nt.Specification, "SPEC-001") = "rejected",
           "confirmed bulk rejection did not settle every register");

   --  A replacement that already has work keeps the old task attached to
   --  its old requirement: work is not silently combined by supersession.
   Issue (Root, "/req new Old active text=The parser SHALL read input");
   Issue (Root, "/req revise REQ-004 scope=parser");
   Issue (Root, "/req accept REQ-004");
   Issue (Root, "/req new New active text=The lexer SHALL classify input");
   Issue (Root, "/req revise REQ-005 scope=lexer");
   Issue (Root, "/req accept REQ-005");
   Terminal ("/req supersede REQ-004 REQ-005", "Enter is no", "yes", "superseded");
   Issue (Root, "/req show REQ-004", Expected => "REQ-005");
   Issue (Root, "/req show REQ-005", Expected => "accepted");
   Assert (Read (Root & "/source.txt") = "developer-owned source" & LF,
           "terminal intent decisions altered project source");
   S.Open (Store, Root, Recovery, Status);
   Must (Status, "inspect terminal decision invocations");
   Assert (S.Names (Store, F.Invocations_Area).Is_Empty,
           "an intent approval executed model work without explicit authorization");
   declare
      Old_Work, New_Work : Natural := 0;
      Definition : R.Item;
      Serves : F.Name_Lists.Vector;
   begin
      for Id of Tk.List (Store) loop
         Tk.Definition (Store, Id, Definition, Status);
         Must (Status, "read task ownership after terminal supersession");
         Serves := F.Lines_Of (R.Get (Definition, "requirements"));
         if Serves.Contains ("REQ-004") then
            Old_Work := Old_Work + 1;
            Assert (not Serves.Contains ("REQ-005"), "supersession combined independent serving tasks");
         elsif Serves.Contains ("REQ-005") then
            New_Work := New_Work + 1;
         end if;
      end loop;
      Assert (Old_Work = 1 and then New_Work = 1, "supersession lost or duplicated independently owned work");
   end;
   S.Close (Store);
exception
   when others =>
      S.Close (Store);
      raise;
end Terminal_Decisions;
