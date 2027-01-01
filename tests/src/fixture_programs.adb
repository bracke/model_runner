with Ada.Strings.Unbounded;
with Hostkit.Fs;
with Hostkit.Process;
with Ada.Command_Line;
with Ada.Directories;
with Ada.Streams.Stream_IO;
with Ada.Strings.Fixed;
with Ada.Text_IO;
with GNAT.OS_Lib;

package body Fixture_Programs is
   package CLI renames Ada.Command_Line;
   package D renames Ada.Directories;
   package IO renames Ada.Text_IO;
   package OS renames GNAT.OS_Lib;
   package Files renames Ada.Streams.Stream_IO;
   use type Files.Count;
   use type OS.String_Access;

   function Self return String is
      Name : OS.String_Access := OS.Locate_Exec_On_Path (CLI.Command_Name);
   begin
      if Name = null then
         raise IO.Name_Error with CLI.Command_Name;
      end if;
      return Path : constant String := Name.all do
         OS.Free (Name);
      end return;
   end Self;

   function Installed (Path : String) return String is (Path & Hostkit.Fs.Executable_Suffix);

   --  Keep each copy self-contained when the test moves a workspace.
   --  Append a fixed action number and inert data after the executable.
   procedure Install (Path : String; Job : Action; Data : String := "") is
      Target : constant String := Installed (Path);
      Source : constant String := D.Containing_Directory (Self) & "/test_fixture" & Hostkit.Fs.Executable_Suffix;
      File : Files.File_Type;
   begin
      D.Copy_File (Source, Target);
      Files.Open (File, Files.Append_File, Target);
      String'Write (Files.Stream (File), Data);
      Integer'Write (Files.Stream (File), Data'Length);
      Action'Write (Files.Stream (File), Job);
      String'Write (Files.Stream (File), "MRFX");
      Files.Close (File);
      OS.Set_Executable (Target);
   end Install;

   function First_Line (Path : String) return String is
      File : IO.File_Type;
   begin
      IO.Open (File, IO.In_File, Path);
      return Line : constant String := (if IO.End_Of_File (File) then "" else IO.Get_Line (File)) do
         IO.Close (File);
      end return;
   end First_Line;

   function Has_Null return Boolean is
      File : IO.File_Type;
      Found : Boolean := False;
   begin
      if not D.Exists ("src/hello.adb") then
         return False;
      end if;
      IO.Open (File, IO.In_File, "src/hello.adb");
      while not IO.End_Of_File (File) loop
         Found := Ada.Strings.Fixed.Index (IO.Get_Line (File), "null;") /= 0;
         exit when Found;
      end loop;
      IO.Close (File);
      return Found;
   end Has_Null;

   procedure Compile_And_Run is
      Compiler : OS.String_Access := OS.Locate_Exec_On_Path ("gnatmake");
      Args : OS.Argument_List := [new String'("-q"), new String'("-gnat2022"), new String'("main.adb")];
      Empty : OS.Argument_List (1 .. 0);
      OK : Boolean := False;
   begin
      D.Set_Directory ("src");
      if Compiler /= null then
         OS.Spawn (Compiler.all, Args, OK);
         OS.Free (Compiler);
         if OK then
            OS.Spawn ("./main", Empty, OK);
         end if;
      end if;
      for Arg of Args loop
         OS.Free (Arg);
      end loop;
      if not OK then
         CLI.Set_Exit_Status (CLI.Failure);
      end if;
   end Compile_And_Run;

   procedure Check_Headers (Expected : String) is
      function U (S : String) return Ada.Strings.Unbounded.Unbounded_String
        renames Ada.Strings.Unbounded.To_Unbounded_String;
      Dir : constant String := Hostkit.Fs.Create_Temporary_Directory ("check-header");
      File : Files.File_Type;
      Result : Hostkit.Process.Process_Outcome;
   begin
      Result := Hostkit.Process.Run_Captured
        ("git", [U ("diff"), U ("--name-only"), U ("-z"), U ("trial-start"), U ("--"), U ("src")],
         Stdout_Path => Dir & "/names");
      if not Result.Started or else Result.Exit_Status /= 0 then
         raise IO.Data_Error with "git diff failed";
      end if;
      Files.Open (File, Files.In_File, Dir & "/names");
      declare
         Paths : String (1 .. Natural (Files.Size (File)));
         Start : Positive := 1;
      begin
         String'Read (Files.Stream (File), Paths);
         Files.Close (File);
         for I in Paths'Range loop
            if Paths (I) = ASCII.NUL then
               declare
                  Path : constant String := Paths (Start .. I - 1);
               begin
                  if not D.Exists (Path) or else First_Line (Path) /= Expected then
                     IO.Put_Line (Path & ":1:1: error: a file the work changes must begin with the line '"
                                  & Expected & "'");
                     CLI.Set_Exit_Status (CLI.Failure);
                     exit;
                  end if;
               end;
               Start := I + 1;
            end if;
         end loop;
      end;
      D.Delete_Tree (Dir);
   exception
      when others =>
         D.Delete_Tree (Dir);
         raise;
   end Check_Headers;

   procedure Execute (Job : Action; Data : String) is
      File : IO.File_Type;
      Text : constant String := "picture";
   begin
      case Job is
         when Clipboard =>
            if OS.Write (OS.Standout, Text'Address, Text'Length) /= Text'Length then
               CLI.Set_Exit_Status (CLI.Failure);
            end if;
         when Error_Output =>
            IO.Put_Line (IO.Standard_Error, "it would not start");
            CLI.Set_Exit_Status (3);
         when Both_Streams =>
            IO.Put_Line ("out");
            IO.Put_Line (IO.Standard_Error, "err");
         when Headers =>
            Check_Headers (Data);
         when Say =>
            IO.Put_Line (Data);
         when Diagnostic =>
            IO.Put_Line ("src/parser.adb:3:4: error: ""Next"" is undefined");
            CLI.Set_Exit_Status (CLI.Failure);
         when Checkout =>
            --  As bytes: the line ends the same on every host.
            declare
               Told : Files.File_Type;
            begin
               Files.Create (Told, Files.Out_File, "hook-ran");
               String'Write
                 (Files.Stream (Told),
                  CLI.Argument (1) & " " & CLI.Argument (2) & " " & CLI.Argument (3) & ASCII.LF);
               Files.Close (Told);
            end;
         when Quiet =>
            if CLI.Argument_Count > 0 and then CLI.Argument (1) = "--version" then
               CLI.Set_Exit_Status (CLI.Failure);
            end if;
         when Version_File =>
            IO.Put_Line (First_Line (Data));
         when Exit_File =>
            CLI.Set_Exit_Status (CLI.Exit_Status'Value (First_Line (Data)));
         when Pass =>
            null;
         when Check_Source | Numbered =>
            if not Has_Null then
               if Job = Numbered then
                  IO.Put_Line ("hello.adb:1:1: failed in process" & OS.Pid_To_Integer (OS.Current_Process_Id)'Image);
               elsif Data /= "" then
                  IO.Put_Line ("hello.adb:1:1: " & Data);
               end if;
               CLI.Set_Exit_Status (CLI.Failure);
            end if;
         when Append_Source =>
            IO.Open (File, IO.Append_File, "src/hello.adb");
            IO.Put_Line (File, Data);
            IO.Close (File);
         when Make_Report =>
            IO.Create (File, IO.Out_File, "MADE.md");
            IO.Put_Line (File, "made");
            IO.Close (File);
         when Workspace =>
            if D.Exists (".model_runner") then
               CLI.Set_Exit_Status (CLI.Failure);
            end if;
         when Verbose =>
            IO.Put_Line ("begin");
            IO.Put_Line ("Error: the generated source is invalid");
            for I in 1 .. 7 loop
               IO.Put_Line ("detail-" & Ada.Strings.Fixed.Trim (I'Image, Ada.Strings.Left));
            end loop;
            CLI.Set_Exit_Status (3);
         when Acceptance =>
            Compile_And_Run;
      end case;
   end Execute;

   procedure Run is
      File : Files.File_Type;
      Magic : String (1 .. 4);
      Job : Action;
      Length : Natural;
      Footer : constant Files.Count := Integer'Stream_Size / 8 + Action'Stream_Size / 8 + 4;
   begin
      Files.Open (File, Files.In_File, Self);
      Files.Set_Index (File, Files.Size (File) - Footer + 1);
      Integer'Read (Files.Stream (File), Length);
      Action'Read (Files.Stream (File), Job);
      String'Read (Files.Stream (File), Magic);
      if Magic /= "MRFX" or else Length > 65_536 or else not Job'Valid then
         raise IO.Data_Error with "missing test fixture configuration";
      end if;
      declare
         Data : String (1 .. Length);
      begin
         Files.Set_Index (File, Files.Size (File) - Footer - Files.Count (Length) + 1);
         String'Read (Files.Stream (File), Data);
         Files.Close (File);
         Execute (Job, Data);
      end;
   end Run;
end Fixture_Programs;
