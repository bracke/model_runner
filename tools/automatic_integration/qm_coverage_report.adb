with Ada.Command_Line;
with Ada.Directories;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada.Text_IO;
with Ada_Quality.Checks;
with Ada_Quality.Coverage;
with Improve_Coverage_Units;
with Project_Tools.Gcov;
with Project_Tools.Processes;

--  Run under the instrumented build's Alire environment. Only the complete
--  report goes to stdout. The caller checks both identities before publication.
procedure QM_Coverage_Report is
   package A renames Ada.Command_Line;
   package C renames Ada_Quality.Coverage;
   package G renames Project_Tools.Gcov;
   package P renames Project_Tools.Processes;
   function T (Value : Unbounded_String) return String renames To_String;
   function Image (N : Natural) return String is (Ada.Strings.Fixed.Trim (N'Image, Ada.Strings.Both));
   Root : constant String := A.Argument (1);
   Source : constant String := Ada_Quality.Checks.Source_Fingerprint (Root);
   Toolchain : constant String := Ada_Quality.Checks.Current_Toolchain_Fingerprint ("/tmp/improve");
   function Inventory return C.Production_Unit_Vectors.Vector is
      View : constant String := "/tmp/linux-inventory";
      procedure Bind_Path (Path : in out Unbounded_String) is
      begin
         if Length (Path) = 0 then return; end if;
         if Index (Path, View & "/src/") /= 1 then raise Program_Error with "unexpected inventory path"; end if;
         Replace_Slice (Path, 1, View'Length, Root);
      end Bind_Path;
   begin
      if Root /= "/tmp/model_runner" then return C.Production_Units (Root); end if;
      --  Match gcov's absolute build paths. Source fingerprints always cover
      --  the full checkout, including the other platform implementations.
      return Result : C.Production_Unit_Vectors.Vector := C.Production_Units (View) do
         for Unit of Result loop
            Bind_Path (Unit.Body_Path);
            Bind_Path (Unit.Spec_Path);
            for Path of Unit.Subunit_Paths loop Bind_Path (Path); end loop;
         end loop;
      end return;
   end Inventory;
   Units : constant C.Production_Unit_Vectors.Vector := Inventory;
   Details : Unbounded_String;
   Covered, Total : Natural := 0;

   function Object_Path (Stem : String) return String is
      Path : Unbounded_String;
   begin
      for I in 4 .. A.Argument_Count loop
         declare
            File : constant String := A.Argument (I) & "/" & Stem & ".gcno";
         begin
            if Ada.Directories.Exists (File) then
               if Length (Path) > 0 then raise Program_Error with "ambiguous notes for " & Stem; end if;
               Path := To_Unbounded_String (File);
            end if;
         end;
      end loop;
      if Length (Path) = 0 then raise Program_Error with "missing coverage object " & Stem; end if;
      return T (Path);
   end Object_Path;

   procedure Measure (Unit : C.Production_Unit) is
      Object : constant String := Object_Path (Improve_Coverage_Units.Compilation_Stem (Unit, Units));
      Run : constant P.Captured_Process := P.Capture
        ("gcov", Root, P.Locate_Command ("gcov"), P.Arguments ([P.Argument ("-n"), P.Argument (Object)]),
         Quiet => True);
      Notes : constant P.Captured_Process := P.Capture
        ("gcov-dump", Root, P.Locate_Command ("gcov-dump"), P.Arguments ([P.Argument (Object)]), Quiet => True);
      Raw : constant String := T (Run.Output);
      Last : constant Natural := Ada.Strings.Fixed.Index (Raw, ASCII.LF & "Lines executed:", Ada.Strings.Backward);
      Output : constant String := (if Last = 0 then Raw else Raw (Raw'First .. Last - 1));
      Hits, Lines : Natural := 0;
      procedure Include (Path : Unbounded_String) is
         Summary : G.Coverage_Summary;
      begin
         if Length (Path) > 0 and then C.Has_Source_Record (Output, T (Path)) then
            Summary := G.Parse_Lines_Executed_Output (Output, T (Path));
            Hits := Hits + G.Covered_Lines (Summary);
            Lines := Lines + G.Total_Lines (Summary);
         end if;
      end Include;
   begin
      if Run.Status /= 0 or else Notes.Status /= 0 or else
        not C.Has_Complete_Source_Records (Output, T (Notes.Output), Unit)
      then raise Program_Error with "incomplete coverage for " & T (Unit.Stem); end if;
      Include (Unit.Body_Path);
      Include (Unit.Spec_Path);
      for Path of Unit.Subunit_Paths loop Include (Path); end loop;
      Covered := Covered + Hits;
      Total := Total + Lines;
      Append (Details, "file_" & T (Unit.Stem) & "_covered=" & Image (Hits) & ASCII.LF &
              "file_" & T (Unit.Stem) & "_total=" & Image (Lines) & ASCII.LF);
   end Measure;
begin
   if Source /= A.Argument (2) or else Toolchain /= A.Argument (3) or else Source = "" or else Toolchain = "" then
      raise Program_Error with "coverage inputs differ: " & Source & " " & Toolchain;
   end if;
   for Unit of Units loop Measure (Unit); end loop;
   if Total = 0 or else Covered > Total or else Ada_Quality.Checks.Source_Fingerprint (Root) /= Source then
      raise Program_Error with "invalid counts or source changed";
   end if;
   Ada.Text_IO.Put_Line ("covered=" & Image (Covered));
   Ada.Text_IO.Put_Line ("total=" & Image (Total));
   Ada.Text_IO.Put_Line ("complete=true");
   Ada.Text_IO.Put_Line ("inventory=gcov-production-lines-v3");
   Ada.Text_IO.Put_Line ("source_fingerprint=" & Source);
   Ada.Text_IO.Put_Line ("toolchain_fingerprint=" & Toolchain);
   Ada.Text_IO.Put (T (Details));
end QM_Coverage_Report;
