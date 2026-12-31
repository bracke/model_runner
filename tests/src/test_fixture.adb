with Ada.Command_Line;
with Ada.Directories;
with Ada.Strings.Unbounded;
with Ada.Text_IO;
with Fixture_Programs;
with Hostkit.Fs;
with Hostkit.Process;

procedure Test_Fixture is
   procedure Self_Test is
      package IO renames Ada.Text_IO;
      function U (S : String) return Ada.Strings.Unbounded.Unbounded_String
        renames Ada.Strings.Unbounded.To_Unbounded_String;
      Root : constant String := Hostkit.Fs.Create_Temporary_Directory ("fixture-check");
      Header : constant String := "--  SPDX-License-Identifier: MIT";

      procedure Run (Tool : String; Args : Hostkit.String_Vectors.Vector; Expected : Natural := 0) is
         Result : constant Hostkit.Process.Process_Outcome :=
           Hostkit.Process.Run_Captured (Tool, Args, Working_Directory => Root,
                                         Stdout_Path => Root & "/output", Stderr_Path => Root & "/errors");
      begin
         if not Result.Started or else Result.Exit_Status /= Expected then
            raise Program_Error with Tool & " returned" & Result.Exit_Status'Image;
         end if;
      end Run;

      procedure Write_Main (First : String) is
         File : IO.File_Type;
      begin
         IO.Create (File, IO.Out_File, Root & "/src/main.adb");
         IO.Put_Line (File, First);
         IO.Put_Line (File, "procedure Main is begin null; end Main;");
         IO.Close (File);
      end Write_Main;
   begin
      Ada.Directories.Create_Directory (Root & "/src");
      Fixture_Programs.Install (Root & "/check-header", Fixture_Programs.Headers, Header);
      Fixture_Programs.Install (Root & "/compile", Fixture_Programs.Acceptance);
      Run ("git", [U ("init"), U ("-q"), U ("--template=")]);
      Write_Main ("-- initial");
      Run ("git", [U ("add"), U ("src/main.adb")]);
      Run ("git", [U ("-c"), U ("user.name=Fixture"), U ("-c"), U ("user.email=fixture@example.invalid"),
                   U ("-c"), U ("core.hooksPath=/dev/null"), U ("commit"), U ("--no-gpg-sign"),
                   U ("-qm"), U ("base")]);
      Run ("git", [U ("tag"), U ("trial-start")]);
      Run (Root & "/check-header", []);
      Write_Main ("-- missing header");
      Run (Root & "/check-header", [], 1);
      Write_Main (Header);
      Run (Root & "/check-header", []);
      Run (Root & "/compile", []);
      Ada.Directories.Delete_Tree (Root);
      IO.Put_Line ("Header and Ada compiler fixtures passed");
   exception
      when others =>
         Ada.Directories.Delete_Tree (Root);
         raise;
   end Self_Test;
begin
   if Ada.Command_Line.Argument_Count = 1 and then Ada.Command_Line.Argument (1) = "--self-test"
     and then Ada.Directories.Simple_Name (Ada.Command_Line.Command_Name) = "test_fixture"
   then
      Self_Test;
   else
      Fixture_Programs.Run;
   end if;
end Test_Fixture;
