with Ada.Command_Line;
with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded;
with Ada.Text_IO; use Ada.Text_IO;
with GNAT.OS_Lib;
with Hostkit.Fs;
with Project_Tools.Processes; use Project_Tools.Processes;

procedure Compile_Shaders is
   package D renames Ada.Directories;
   package OS renames GNAT.OS_Lib;
   package US renames Ada.Strings.Unbounded;
   function U (S : String) return Unbounded_String renames Argument;
   function Str (S : Unbounded_String) return String renames US.To_String;
   function Index (S, Pattern : String) return Natural is (Ada.Strings.Fixed.Index (S, Pattern));
   Root : constant String := D.Current_Directory;
   --  tests.exe on Windows.
   Tests : constant String := Root & "/tests/bin/tests" & Hostkit.Fs.Executable_Suffix;
   Check : constant Boolean := Has_Argument ("--check");
   Dot : constant String := Locate_Command (Ada.Environment_Variables.Value ("DOT_GLSLANG", "glslangValidator"));
   PID : constant Integer := OS.Pid_To_Integer (OS.Current_Process_Id);
   Temp : constant String := Ada.Environment_Variables.Value ("TMPDIR", "/tmp") & "/shaders-" &
     Ada.Strings.Fixed.Trim (PID'Image, Ada.Strings.Both);
   Pairs : Argument_Vectors.Vector := Arguments ([U ("shader")]);
   Count : Natural := 0;
   Created : Boolean := False;

   function Available return Boolean is
      Output : Unbounded_String;
   begin
      if Dot = "" or else Locate_Command ("glslangValidator") = "" or else Locate_Command ("spirv-as") = ""
        or else Locate_Command ("spirv-val") = "" or else Locate_Command ("spirv-dis") = ""
        or else Run_Status ("version", Root, Dot, Arguments ([U ("--version")]), Output, True) /= 0
      then
         return False;
      end if;
      declare
         S : constant String := Str (Output);
         Start : constant Natural := Index (S, "Glslang Version: ");
      begin
         if Start = 0 then
            return False;
         end if;
         declare
            First : constant Positive := Index (S (Start + 17 .. S'Last), ":") + 1;
            Last : constant Natural := Index (S (First .. S'Last), ".");
         begin
            return Last > First and then Natural'Value (S (First .. Last - 1)) >= 16;
         end;
      end;
   exception
      when Constraint_Error => return False;
   end Available;

   procedure Invoke (Program : String; Params : Argument_Vectors.Vector) is
      Output : Unbounded_String;
   begin
      if Run_Status (Program, Root, Program, Params, Output, True) /= 0 then
         Put_Line (Standard_Error, Str (Output));
         raise Program_Error with Program & " failed";
      end if;
      if not Check then
         Put (Str (Output));
      end if;
   end Invoke;

   procedure Control_Modes (Path : String) is
      Assembly : constant String := Temp & "/controlled.asm";
      Modified : constant String := Temp & "/controlled-modes.asm";
      Input, Dest : File_Type;
      Point : Unbounded_String;
      Modes : constant Argument_Items := [U ("DenormPreserve"), U ("SignedZeroInfNanPreserve"), U ("RoundingModeRTE")];
      Marker : constant String := "OpEntryPoint GLCompute ";
   begin
      Invoke (Locate_Command ("spirv-dis"), Arguments ([U (Path), U ("-o"), U (Assembly)]));
      Open (Input, In_File, Assembly);
      Create (Dest, Out_File, Modified);
      while not End_Of_File (Input) loop
         declare
            Line : constant String := Get_Line (Input);
            Pos : constant Natural := Index (Line, Marker);
         begin
            if Pos > 0 then
               declare
                  First : constant Positive := Pos + Marker'Length;
               begin
                  Point := U (Line (First .. Index (Line (First .. Line'Last), " ") - 1));
               end;
            elsif Index (Line, "OpExtInstImport") > 0 then
               Put_Line (Dest, "OpExtension ""SPV_KHR_float_controls""");
            end if;
            Put_Line (Dest, Line);
            if Index (Line, "OpCapability Shader") > 0 then
               for Mode of Modes loop
                  Put_Line (Dest, "OpCapability " & Str (Mode));
               end loop;
            elsif Index (Line, "OpExecutionMode ") > 0 and then Index (Line, " LocalSize") > 0 then
               for Mode of Modes loop
                  Put_Line (Dest, "OpExecutionMode " & Str (Point) & " " & Str (Mode) & " 32");
                  Put_Line (Dest, "OpExecutionMode " & Str (Point) & " " & Str (Mode) & " 64");
               end loop;
            end if;
         end;
      end loop;
      Close (Input);
      Close (Dest);
      Invoke (Locate_Command ("spirv-as"),
              Arguments ([U ("--target-env"), U ("vulkan1.1"), U (Modified), U ("-o"), U (Path)]));
      Invoke (Locate_Command ("spirv-val"), Arguments ([U ("--target-env"), U ("vulkan1.1"), U (Path)]));
   end Control_Modes;

   procedure Compile (Line : String) is
      Pos : Positive := Line'First;
      function Next return String is
         Start : Positive;
      begin
         while Pos <= Line'Last and then Line (Pos) = ' ' loop
            Pos := Pos + 1;
         end loop;
         Start := Pos;
         while Pos <= Line'Last and then Line (Pos) /= ' ' loop
            Pos := Pos + 1;
         end loop;
         return Line (Start .. Pos - 1);
      end Next;
      Kind : constant String := Next;
      Name : constant String := Next;
      Source : constant String := Next;
      Target : constant String := Next;
      Path : constant String := Temp & "/" & Name & ".spv";
      Params : Argument_Vectors.Vector := Arguments ([U ("--target-env"), U (Target)]);
   begin
      if Kind not in "standard" | "dot" | "controlled" or else Name = "" or else Source = "" or else Target = ""
        or else D.Simple_Name (Name) /= Name or else D.Simple_Name (Source) /= Source
      then
         raise Constraint_Error with Line;
      end if;
      while Pos < Line'Last loop
         Params.Append (U ("-D" & Next));
      end loop;
      Params.Append (U (Root & "/src/shaders/" & Source));
      Params.Append (U ("-o"));
      Params.Append (U (Path));
      Invoke ((if Kind = "dot" then Dot else Locate_Command ("glslangValidator")), Params);
      if Kind = "controlled" then
         Control_Modes (Path);
      end if;
      Pairs.Append (U ("../src/shaders/" & Source));
      Pairs.Append (U (Path));
   end Compile;

   procedure Compare (Item : D.Directory_Entry_Type) is
      Name : constant String := "src/library/" & D.Simple_Name (Item);
   begin
      Count := Count + 1;
      if Run_Status ("compare", Root, Locate_Command ("cmp"),
                     Arguments ([U ("-s"), U (D.Full_Name (Item)), U (Name)]), True) /= 0
      then
         Put_Line (Standard_Error, Name & " differs. Run tests/bin/compile_shaders");
         Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
      end if;
   end Compare;
   Manifest : File_Type;
begin
   if not Available then
      Put_Line (Standard_Error, "Need glslang 16 or later (DOT_GLSLANG) and SPIR-V tools");
      Ada.Command_Line.Set_Exit_Status (3);
      return;
   end if;
   if not OS.Is_Executable_File (Tests) then
      raise Program_Error with "Build tests first";
   end if;
   D.Create_Directory (Temp, "mode=700");
   Created := True;
   Open (Manifest, In_File, "tests/shaders.txt");
   while not End_Of_File (Manifest) loop
      declare
         Line : constant String := Get_Line (Manifest);
      begin
         if Line /= "" and then Line (1) /= '#' then
            Compile (Line);
         end if;
      end;
   end loop;
   Close (Manifest);
   if Check then
      D.Create_Path (Temp & "/root/src/library");
      Pairs.Append (U (Temp & "/root"));
   end if;
   Run ("shader packages", Root & "/tests", Tests, Pairs, True);
   if Check then
      D.Search (Temp & "/root/src/library", "*.ads", [D.Ordinary_File => True, others => False], Compare'Access);
      if Count = 0 then
         raise Program_Error with "no generated packages";
      end if;
   end if;
   D.Delete_Tree (Temp);
exception
   when others =>
      if Created then
         D.Delete_Tree (Temp);
      end if;
      raise;
end Compile_Shaders;
