with Driver_Support; use Driver_Support;
with Ada.Containers.Indefinite_Ordered_Maps;
with Ada.Environment_Variables;
with Ada.Real_Time; use Ada.Real_Time;
with Ada.Strings.Fixed;
with Ada.Strings.Maps;
with Ada.Text_IO; use Ada.Text_IO;
with Ada.Characters.Handling;
with GNAT.OS_Lib;
with GNAT.Regpat;
with GNAT.SHA256;
with Binary_Files; use Binary_Files;
with Repair_Staging;

package body Repair_Scope is
   use type Sets.Set;
   use type D.File_Size;
   package Maps is new Ada.Containers.Indefinite_Ordered_Maps (String, Sets.Set);
   package Env renames Ada.Environment_Variables;
   function Index (Value, Pattern : String) return Natural is (Ada.Strings.Fixed.Index (Value, Pattern));
   function Lower (S : String) return String renames Ada.Characters.Handling.To_Lower;
   function Match (Pattern, Value : String) return Boolean is (GNAT.Regpat.Match (Pattern, Value));
   function Join (Items : Sets.Set) return String is
      Result : Text;
   begin
      for Name of Items loop
         if US.Length (Result) > 0 then
            US.Append (Result, ',');
         end if;
         US.Append (Result, Name);
      end loop;
      return Str (Result);
   end Join;

   procedure Connect (Edges : in out Maps.Map; Name, Client : String) is
   begin
      if not Edges.Contains (Name) then
         Edges.Insert (Name, Sets.Empty_Set);
      end if;
      Edges (Name).Include (Client);
   end Connect;

   function Reach (Roots : Sets.Set; Old, Newer : Maps.Map) return Sets.Set is
      Pending : Sets.Set := Roots;
      Seen : Sets.Set;
   begin
      while not Pending.Is_Empty loop
         declare
            Name : constant String := Pending.First_Element;
         begin
            Pending.Delete_First;
            if not Seen.Contains (Name) then
               Seen.Insert (Name);
               if Old.Contains (Name) then
                  Pending.Union (Old (Name));
               end if;
               if Newer.Contains (Name) then
                  Pending.Union (Newer (Name));
               end if;
            end if;
         end;
      end loop;
      return Seen;
   end Reach;

   function Consumers (Project, Projects : String) return String is
      Base : constant String := D.Containing_Directory (Project) & "/";
      Edges : Maps.Map;
      Pending, Seen, Enrolled, Start : Sets.Set;
      procedure Check (Folder : String) is
      begin
         Require (Index (Folder, Base) = 1 and then D.Exists (Folder) and then
                  Capture ("realpath", [U ("-e"), U (Folder)]) = Folder,
                  "external or linked dependency");
      end Check;
      function Owner (Path : String) return String is
      begin
         Require (Index (Path, Base) = 1, "external project");
         return Split (Path (Base'Length + 1 .. Path'Last), '/').First_Element;
      end Owner;
      procedure Imports (Folder, Client : String) is
      begin
         if not D.Exists (Folder) then
            return;
         end if;
         for File of Names (Folder, "*.gpr") loop
            Check (File);
            Require (D.Size (File) <= 1_048_576, "oversize GPR");
            declare
               Data : Text;
               procedure Read_Line (S : String) is
                  Stop : constant Natural := Index (S, "--");
               begin
                  US.Append (Data, (if Stop = 0 then S else S (S'First .. Stop - 1)) & " ");
               end Read_Line;
            begin
               Lines (File, Read_Line'Access);
               for Statement of Split (Str (Data), ';') loop
                  if Match ("^\s*(limited\s+)?with\s+", Lower (Statement)) then
                     declare
                        Parts : constant Strings.Vector := Split (Statement, '"');
                     begin
                        for I in 1 .. Parts.Last_Index / 2 loop
                           declare
                              Ref : constant String := Parts.Element (2 * I);
                              Unit : constant String :=
                                (if Index (Ref, "/") = 0 then Lower (D.Base_Name (Ref))
                                 else Owner (Capture ("realpath", [U ("-ms"), U (Folder & "/" & Ref)])));
                           begin
                              Require (Ref (1) /= '/', "absolute import");
                              for Name of Split (Projects) loop
                                 if Unit = Name or else Index (Unit, Name & "_") = 1 then
                                    Connect (Edges, Name, Client);
                                 end if;
                              end loop;
                           end;
                        end loop;
                     end;
                  end if;
               end loop;
            end;
         end loop;
      end Imports;
   begin
      for Name of Split (Projects) loop
         Enrolled.Include (Name);
         Pending.Include (Base & Name);
         Imports (Base & Name, Name);
         for Sub of Split ("tools tests tools/automatic_integration") loop
            Imports (Base & Name & "/" & Sub, Name);
            if D.Exists (Base & Name & "/" & Sub & "/alire.toml") then
               Pending.Include (Base & Name & "/" & Sub);
            end if;
         end loop;
      end loop;
      while not Pending.Is_Empty loop
         declare
            Path : constant String := Pending.First_Element;
            procedure Include_Pin (Dep : String) is
            begin
               Connect (Edges, Owner (Dep), Owner (Path));
               Pending.Include (Dep);
            end Include_Pin;
         begin
            Pending.Delete_First;
            if not Seen.Contains (Path) then
               Check (Path);
               Seen.Insert (Path);
               Require (Natural (Seen.Length) <= 1024, "ambiguous graph");
               Repair_Staging.Dependencies (Path, Include_Pin'Access);
            end if;
         end;
      end loop;
      Start.Include (D.Simple_Name (Project));
      return Join (Reach (Start, Edges, Maps.Empty_Map) and Enrolled);
   end Consumers;

   type Graph is record
      Edges : Maps.Map;
      Mains : Sets.Set;
   end record;
   function Read_Graph (Root : String) return Graph is
      Result : Graph;
      Records : Maps.Map;
   begin
      Require (D.Exists (Root & "/obj"), "missing compiler graph");
      for File of Split (Capture ("find", [U (Root & "/obj"), U ("-name"), U ("*.ali"),
                         U ("-o"), U ("-name"), U ("b__*.ads")]), ASCII.LF) loop
         Require (File /= "" and then Capture ("realpath", [U ("-e"), U (File)]) = File
                  and then D.Size (File) <= 16_777_216, "unsafe compiler records");
         declare
            Name : constant String := D.Base_Name (File);
            Ali : constant Boolean := Ends (File, ".ali");
            Complete : Boolean := False;
            Deps : Sets.Set;
            procedure Parse (Line : String) is
               Fields : constant Strings.Vector := Split (Line);
            begin
               if Ali and then Fields.Last_Index >= 3 and then Fields.Element (1) = "D" and then
                 Match ("^[^/ ]+[.]ad[bs]$", Fields.Element (2))
               then
                  Deps.Include (Fields.Element (2));
               elsif not Ali then
                  if Index (Line, "END ELABORATION ORDER") > 0 then
                     Complete := True;
                  elsif Fields.Last_Index = 2 and then Fields.Element (1) = "--"
                    and then Match ("^[a-z0-9_.]+%[bs]$", Fields.Element (2))
                  then
                     declare
                        Unit : String := Fields.Element (2);
                     begin
                        for C of Unit loop
                           if C = '.' then
                              C := '-';
                           end if;
                        end loop;
                        Deps.Include (Unit (1 .. Unit'Last - 2));
                     end;
                  end if;
               end if;
            end Parse;
         begin
            Lines (File, Parse'Access);
            if Ali then
               Require (not Records.Contains (Name) or else Records (Name) = Deps, "conflicting compiler graphs");
               Require (Deps.Contains (Name & ".adb") or Deps.Contains (Name & ".ads"), "invalid ALI");
               Records.Include (Name, Deps);
               for Dep of Deps loop
                  Connect (Result.Edges, D.Base_Name (Dep), Name);
               end loop;
            else
               declare
                  Main : constant String := Name (4 .. Name'Last);
               begin
                  Require (Complete and then Deps.Contains (Main), "incomplete binder");
                  Result.Mains.Insert (Main);
                  for Dep of Deps loop
                     Connect (Result.Edges, Dep, Main);
                  end loop;
               end;
            end if;
         end;
      end loop;
      Require (not Result.Mains.Is_Empty, "missing graph");
      return Result;
   end Read_Graph;

   function Impact (Old, Newer : Graph; Changes : Sets.Set) return String is
      Roots, Seen, Affected : Sets.Set;
   begin
      if Old.Mains /= Newer.Mains then
         return "full";
      end if;
      for Path of Changes loop
         declare
            Unit : constant String := D.Base_Name (Path);
         begin
            if not Match ("^src/.*[.]ad[bs]$", Path) or else not Old.Edges.Contains (Unit)
              or else not Newer.Edges.Contains (Unit)
            then
               return "full";
            end if;
            Roots.Include (Unit);
         end;
      end loop;
      Seen := Reach (Roots, Old.Edges, Newer.Edges);
      Affected := Seen and Old.Mains;
      return (if Affected.Is_Empty then "full" else
              "observe units=" & Img (Natural (Seen.Length)) & " mains=" & Join (Affected));
   end Impact;

   function Impact (Before, After : String; Changes : Sets.Set) return String is
     (Impact (Read_Graph (Before), Read_Graph (After), Changes));

   function Changed (Project, Target : String) return Sets.Set is
      Result : Sets.Set;
      Flags : Args := Repair_Staging.Exclusions;
   begin
      for Item of Flags loop
         Item := U ("--exclude=" & Str (Item));
      end loop;
      for Path of Split (Capture ("rsync", Words ("-rlncp --delete --out-format=%n") & Flags &
                      [U (Project & "/"), U (Target & "/")]), ASCII.LF) loop
         if Path /= "" then
            if Index (Path, "deleting ") = 1 then
               Result.Include (Ada.Strings.Fixed.Trim (Path (10 .. Path'Last), Ada.Strings.Both));
            else
               Result.Include (Path);
            end if;
         end if;
      end loop;
      return Result;
   end Changed;

   function Preflight (Alr, Target : String; Changes : Sets.Set) return Integer is
      File : constant String := D.Simple_Name (Target) & ".gpr";
      Units, Labels : Sets.Set;
      Size : Natural := 0;
      Rejected : Boolean := False;
      Code : Integer;
      Start : constant Time := Clock;
      procedure Diagnostic (Line : String) is
      begin
         Put_Line (Line);
         if Match ("^[^:]+:[0-9]+:[0-9]+: error:", Line) and then
           Labels.Contains (Split (Line, ':').First_Element)
         then
            Rejected := True;
         end if;
      end Diagnostic;
   begin
      if Changes.Is_Empty or else not D.Exists (File) or else GNAT.OS_Lib.Is_Symbolic_Link (File) then
         return -1;
      end if;
      for Change of Changes loop
         declare
            Name : constant String := D.Simple_Name (Change);
         begin
            if not Match ("^src/([a-z][a-z0-9_]*/)*[a-z][a-z0-9_-]*[.]adb$", Change)
              or else not GNAT.OS_Lib.Is_Regular_File (Change) or else Units.Contains (Name)
              or else Capture ("realpath", [U (Change)]) /= Target & "/" & Change
              or else Capture ("find", [U ("src"), U ("-name"), U (Name)]) /= Change
              or else Status ("grep", [U ("-Eiq"), U ("^[[:space:]]*separate[[:space:]]*[(]"), U (Change)]) /= 1
            then
               return -1;
            end if;
            Size := Size + Name'Length + 1;
            Units.Insert (Name);
            Labels.Include (Name);
            Labels.Include (Change);
            Labels.Include (Target & "/" & Change);
         end;
      end loop;
      if Size > 65_536 or else Status (Alr, Words ("-n build --stop-after=generation")) /= 0 then
         Put_Line ("Repair scope v1 decision=full reason=generation-unavailable");
         return -1;
      end if;
      Code := Status (Alr, Words ("-n exec -- gprbuild -q -p -P " & File & " -c -u") &
                      Words (Ada.Strings.Fixed.Translate (Join (Units), Ada.Strings.Maps.To_Mapping (",", " "))),
                      "../preflight.log", True);
      Lines ("../preflight.log", Diagnostic'Access);
      Put_Line ("Repair scope v1 unit=" & Join (Units) & " status=" & Img (Code) &
                " wall_ms=" & Img (Integer (To_Duration (Clock - Start) * 1000)));
      if Code /= 0 and then (not Rejected or else Code not in 1 | 4) then
         Put_Line ("Repair scope v1 decision=full reason=inconclusive-compiler");
         return -1;
      end if;
      return Code;
   exception
      when others => return -1;
   end Preflight;

   function Assess (Alr, Project, Compiler : String; Start : Time) return Integer is
      Target : constant String := D.Current_Directory;
      Name : constant String := D.Simple_Name (Target);
      All_Projects : constant String := "ada_quality ada_quality_summary improve model_runner quality_manager";
      Affected : Text;
      Old : Graph;
      Changes : Sets.Set;
      Code : Integer;
      Reason : Text := U ("preflight-failed");
      Ctx : GNAT.SHA256.Context;
      Size : Long_Long_Integer := 0;
      function Ms return String is (Img (Integer (To_Duration (Clock - Start) * 1000)));
      type Times_Record is record
         User, System, Children_User, Children_System : Long_Integer;
      end record with Convention => C;
      function Times (Value : out Times_Record) return Long_Integer
        with Import, Convention => C, External_Name => "times";
      function CPU return Long_Integer is
         T : Times_Record;
         Result : constant Long_Integer := Times (T);
      begin
         Require (Result /= -1, "cannot read CPU time");
         return T.Children_User + T.Children_System;
      end CPU;
      Initial : constant Long_Integer := CPU;
      Ticks : constant Long_Integer := Long_Integer'Value (Capture ("getconf", [U ("CLK_TCK")]));
      procedure Field (S : String) is
      begin
         GNAT.SHA256.Update (Ctx, Ada.Strings.Fixed.Trim (S'Length'Image, Ada.Strings.Both) & ":" & S);
      end Field;
      procedure Inventory is
         Items : Sets.Set;
      begin
         Field ("repair-build-v1");
         Field (Name);
         Field (Compiler);
         Field (Capture ("uname", [U ("-m")]));
         Field (Capture ("uname", [U ("-r")]));
         for Item of Split (Capture ("find", Words (".. -mindepth 1 ! -type d -printf") &
                                    U ("%p\t%m\t%y\t%l\n")), ASCII.LF) loop
            Items.Insert (Item);
         end loop;
         for Item of Items loop
            declare
               Parts : constant Strings.Vector := Split (Item, ASCII.HT);
               File : constant String := Parts.Element (1);
            begin
               Field (Item);
               if Parts.Element (3) = "f" then
                  Size := Size + Long_Long_Integer (D.Size (File));
                  Field (File_Hash (File));
               else
                  Require (Parts.Element (3) = "l", "special input");
               end if;
            end;
         end loop;
      end Inventory;
   begin
      if Env.Value ("PHASE12_PRODUCTION_MODE", "observe-v1") /= "observe-v1" then
         Put_Line ("Repair scope v1 decision=full reason=policy");
         return Status (Alr, Words ("-n build"));
      end if;
      begin
         Inventory;
         Changes := Changed (Project, Target);
      exception
         when others =>
            Put_Line ("Repair scope v1 decision=full reason=inventory");
            return Status (Alr, Words ("-n build"));
      end;
      begin
         Old := Read_Graph (Project);
      exception
         when others => null;
      end;
      begin
         Affected := U (Consumers (Project, All_Projects));
      exception
         when others => Affected := U ("ada_quality,ada_quality_summary,improve,model_runner,quality_manager");
      end;
      Put_Line ("Repair scope v1 project=" & Name & " inputs=" & GNAT.SHA256.Digest (Ctx) &
                " staged_bytes=" & Ada.Strings.Fixed.Trim (Size'Image, Ada.Strings.Both) &
                " consumers=" & Str (Affected) & " changed=" & Img (Natural (Changes.Length)) & " staging_ms=" & Ms);
      Code := Preflight (Alr, Target, Changes);
      if Code <= 0 then
         Code := Status (Alr, Words ("-n build"));
         Reason := U (if Code = 0 then "full" else "build-failed");
         if Code = 0 and not Old.Mains.Is_Empty then
            begin
               Reason := U (Impact (Old, Read_Graph (Target), Changes));
            exception
               when others => Reason := U ("full-missing-graph");
            end;
         end if;
      end if;
      Put_Line ("Repair scope v1 project=" & Name & " status=" & Img (Code) & " decision=" & Str (Reason) &
                " wall_ms=" & Ms & " cpu_ms=" & Img (Integer ((CPU - Initial) * 1000 / Ticks)));
      return Code;
   end Assess;
end Repair_Scope;
