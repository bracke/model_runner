with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Text_IO; use Ada.Text_IO;
with GNAT.OS_Lib;

--  Run from /tmp under phase12-run. Only the standalone guard may be exported.
procedure Coverage_Checks is
   package D renames Ada.Directories;
   package OS renames GNAT.OS_Lib;
   Source : constant String := Ada.Environment_Variables.Value ("PHASE12_SOURCE", "");
   Key : constant String (1 .. 64) := [others => '0'];
   Test : constant String := "tests/src/improve_coverage_units_test_suite.adb";
   function Dup2 (Old, New_FD : Integer) return Integer with Import, Convention => C, External_Name => "dup2";

   function Execute (Program, Params : String) return Integer is
      Args : OS.Argument_List_Access := OS.Argument_String_To_List (Params);
      Code : constant Integer := OS.Spawn (Program, Args.all);
   begin
      OS.Free (Args);
      return Code;
   end Execute;

   procedure Verify (Mask : String; Expected : Integer; Id : String := Key; Target : String := Test) is
      Data : File_Type;
      Input : OS.File_Descriptor;
   begin
      Create (Data, Out_File, "input");
      Put_Line (Data, Key);
      Put_Line (Data, "codec");
      Put_Line (Data, Key);
      Put_Line (Data, Id);
      Put_Line (Data, "4");
      Put_Line (Data, "4");
      Put_Line (Data, "3");
      Put_Line (Data, Mask);
      Put_Line (Data, "3");
      Put_Line (Data, "4");
      Close (Data);
      Input := OS.Open_Read ("input", OS.Binary);
      if Dup2 (Integer (Input), 0) /= 0 then
         raise Program_Error with "cannot redirect input";
      end if;
      OS.Close (Input);
      if Execute ("./bin/qm_coverage_groups", "3 " & Target & " " & Key & " 1 3 4") /= Expected then
         raise Program_Error with "unexpected guard result for " & Target & " mask " & Mask;
      end if;
   end Verify;
   Alr : OS.String_Access := OS.Locate_Exec_On_Path ("alr");
   use type OS.String_Access;
   FS : File_Type;
   OK : Boolean;
   Code : Integer;
   Params : OS.Argument_List_Access := OS.Argument_String_To_List ("-f -c %T .");
begin
   if Source = "" or else D.Current_Directory /= "/tmp" or else Alr = null then
      raise Program_Error with "use tools/phase12-run";
   end if;
   D.Create_Directory ("guard", "mode=700");
   D.Set_Directory ("guard");
   OS.Spawn ("/usr/bin/stat", Params.all, "filesystem", OK, Code);
   OS.Free (Params);
   Open (FS, In_File, "filesystem");
   if not OK or else Code /= 0 or else Get_Line (FS) /= "tmpfs" then
      raise Program_Error with "private tmpfs required";
   end if;
   Close (FS);
   D.Copy_File (Source & "/tools/automatic_integration/qm_coverage_groups.adb", "qm_coverage_groups.adb");
   D.Copy_File (Source & "/tools/phase12/offline/alire.toml", "alire.toml");
   D.Create_Directory ("obj");
   D.Create_Directory ("bin");
   if Execute (Alr.all, "-n exec -- gnatmake -q -D obj -o bin/qm_coverage_groups " &
               "-gnat2022 -gnatwa -gnatwe -gnatyM120 qm_coverage_groups.adb") /= 0
   then
      raise Program_Error with "guard build failed";
   end if;
   OS.Free (Alr);
   Verify ("6", 0);
   Verify ("3", 1);
   Verify ("16", 1);
   Verify ("6", 1, "invalid");
   Verify ("6", 1, Target => "src/improve_coverage_units_test_suite.adb");
   Put_Line ("Coverage guard checks passed");
end Coverage_Checks;
