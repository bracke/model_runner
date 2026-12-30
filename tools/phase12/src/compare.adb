with Ada.Command_Line;
with Ada.Containers.Indefinite_Ordered_Maps;
with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with Ada.Text_IO; use Ada.Text_IO;
with Ada.Real_Time; use Ada.Real_Time;
with GNAT.SHA256;
with Binary_Files; use Binary_Files;
with Driver_Support; use Driver_Support;
with Private_Build; use Private_Build;

procedure Compare is
   package Env renames Ada.Environment_Variables;
   package Maps is new Ada.Containers.Indefinite_Ordered_Maps (String, String);
   use type Maps.Map;
   use type D.File_Size;
   use type D.File_Kind;
   Crate : constant String := "aunit_26.0.0_b882e96a";
   Cache : constant String := "/tmp/alire-settings/cache";
   Release : constant String := Cache & "/releases/" & Crate;
   Builds : constant String := Cache & "/builds/" & Crate;
   Local : constant String := "/tmp/aunit";
   Obj : constant String := "/lib/aunit-obj/native-full";
   Lib : constant String := "/lib/aunit/native-full";
   Project : constant String := Local & "/lib/gnat/aunit.gpr";
   Options : constant Args := Words ("-q -p -j2 -P");
   Input_Pin : constant String := "d691a3723fdaa7b4e1b0aa2a4ef4e20438b6b1b1683ae1576a88671b9b01ce6f";
   Output_Pin : constant String := "6c7ebdd299f7d2a5b51c80ab15ae6c7346a6b00e9931e8c8922aca3ccb6770b7";
   Original, Expected : Maps.Map;
   Chosen : Text := U (Release);
   Started : constant Time := Clock;
   function Elapsed (Since : Time) return String is (Decimal (Long_Float (To_Duration (Clock - Since))));
   function Hash (Path : String) return String is
     (if D.Size (Path) < 4_194_304 then File_Hash (Path) else Capture ("sha256sum", [U (Path)]) (1 .. 64));
   function Real (Path : String) return String is (Capture ("realpath", [U ("-e"), U (Path)]));
   function Regular (Path : String) return Boolean is (D.Kind (Path) = D.Ordinary_File and then Real (Path) = Path);
   function Quote (Value : String) return String is
   begin
      -- Unsupported names or environment values force a clean build.
      for C of Value loop
         Require (C in ' ' .. '~' and C not in '"' | '\', "noncanonical cache input");
      end loop;
      return '"' & Value & '"';
   end Quote;
   function Json (Items : Maps.Map) return String is
      Result : Text := U ("{");
   begin
      for I in Items.Iterate loop
         if US.Length (Result) > 1 then
            US.Append (Result, ", ");
         end if;
         US.Append (Result, Quote (Maps.Key (I)) & ": " & Maps.Element (I));
      end loop;
      return Str (Result) & "}";
   end Json;

   function Sources (Root : String) return Maps.Map is
      Result : Maps.Map;
   begin
      for Folder of Split ("include lib/gnat") loop
         declare
            Base : constant String := Root & "/" & Folder;
         begin
            Require (Real (Base) = Base, "linked source root");
            for Path of Split (Capture ("find", [U (Base), U ("!"), U ("-type"), U ("d")]), ASCII.LF) loop
               Require (Regular (Path), "linked or special input");
               Result.Insert (Path (Root'Length + 2 .. Path'Last), Quote (Hash (Path)));
            end loop;
         end;
      end loop;
      return Result;
   end Sources;

   procedure Profile (Name, Value : String) is
      pragma Unreferenced (Value);
   begin
      Require (Ada.Strings.Fixed.Index (Name, "AUNIT_") /= 1, "nondefault profile");
   end Profile;

   function Key return String is
      Inputs, Tools, Runtime, Vars, Stamps : Maps.Map;
      GCC : constant String := Real (Locate ("gcc"));
      GPR : constant String := Real (Locate ("gprbuild"));
      RTS : constant String := Capture (GCC, [U ("-print-file-name=adainclude")]);
      procedure Add (Name, Value : String) is
      begin
         for Prefix of Split ("AUNIT_ GPR_ GNAT ADA_ GCC_") loop
            if Ada.Strings.Fixed.Index (Name, Prefix) = 1 then
               Vars.Insert (Name, Quote (Value));
            end if;
         end loop;
      end Add;
      procedure Tool (Name : String) is
      begin
         Tools.Include (Name, Quote (Hash (Name)));
      end Tool;
   begin
      Tool (GCC);
      Tool (Real (Capture (GCC, [U ("-print-prog-name=gnat1")])));
      Tool (GPR);
      Tool (Real (Locate ("as")));
      Tool (Real (Locate ("ar")));
      Tool (D.Containing_Directory (D.Containing_Directory (GPR)) & "/libexec/gprbuild/gprlib");
      Require (RTS (1) = '/', "missing runtime");
      for Line of Split (Capture ("find", [U (RTS), U ("-maxdepth"), U ("1"), U ("-name"), U ("*.ad[bs]"),
                           U ("-exec"), U ("sha256sum"), U ("{}"), U ("+")]), ASCII.LF) loop
         Runtime.Insert (Line (67 .. Line'Last), Quote (Line (1 .. 64)));
      end loop;
      Require (not Runtime.Is_Empty, "empty runtime");
      Env.Iterate (Add'Access);
      for Line of Split (Capture ("find", [U (Local & "/include"), U ("-name"), U ("*.ad[bs]"),
                         U ("-printf"), U ("%T@ %P\n")]), ASCII.LF) loop
         declare
            Point : constant Positive := Ada.Strings.Fixed.Index (Line, ".");
            Space : constant Positive := Ada.Strings.Fixed.Index (Line, " ");
         begin
            Stamps.Insert ("include/" & Line (Space + 1 .. Line'Last),
                           Line (1 .. Point - 1) & Line (Point + 1 .. Point + 9));
         end;
      end loop;
      Inputs.Insert ("schema", "1");
      Inputs.Insert ("crate", Quote (Crate));
      Inputs.Insert ("path", Quote (Local));
      Inputs.Insert ("mode", Quote (Env.Value ("AUNIT_BUILD_MODE", "Install")));
      Inputs.Insert ("target", Quote (Capture (GCC, [U ("-dumpmachine")])));
      Inputs.Insert ("command", "[""gprbuild"", ""-q"", ""-p"", ""-j2"", ""-P"", " & Quote (Project) & "]");
      Inputs.Insert ("tools", Json (Tools));
      Inputs.Insert ("environment", Json (Vars));
      Inputs.Insert ("runtime", Json (Runtime));
      Inputs.Insert ("sources", Json (Sources (Local)));
      Inputs.Insert ("timestamps", Json (Stamps));
      return GNAT.SHA256.Digest (Json (Inputs));
   end Key;

   function Member (Path : String) return String is
   begin
      Require (Regular (Path) and then D.Size (Path) <= 4_194_304, "unsafe member");
      return "[" & Img (Natural (D.Size (Path))) & ", " & Quote (Hash (Path)) & "]";
   end Member;
   function Manifest (Root : String) return Maps.Map is
      Result : Maps.Map;
      Files : constant Strings.Vector := Names (Root & Obj, "*.o");
   begin
      Require (Files.Last_Index = 23 and then Names (Root & Lib, "*.ali").Last_Index = 23, "incomplete build");
      for File of Files loop
         declare
            Name : constant String := D.Base_Name (File);
         begin
            Result.Insert (Obj (2 .. Obj'Last) & "/" & Name & ".o", Member (File));
            Result.Insert (Lib (2 .. Lib'Last) & "/" & Name & ".ali", Member (Root & Lib & "/" & Name & ".ali"));
         end;
      end loop;
      return Result;
   end Manifest;

   function Restore (Root, Requested, Reference, Dest : String; Interrupt : Boolean := False) return Boolean is
      Stage : constant String := Dest & ".partial";
      Objects : Strings.Vector;
   begin
      if Requested /= Reference or else D.Exists (Dest) or else D.Exists (Stage) then
         return False;
      end if;
      D.Create_Directory (Stage);
      begin
         for I in Expected.Iterate loop
            declare
               Name : constant String := Maps.Key (I);
               Path : constant String := Root & "/" & Name;
               Target : constant String := Stage & "/" & D.Simple_Name (Name);
            begin
               Require (Regular (Path) and then D.Size (Path) <= 4_194_304, "bad member");
               D.Copy_File (Path, Target);
               Require (Member (Target) = Maps.Element (I), "member mismatch");
               if Ends (Name, ".o") then
                  Objects.Append (Target);
               end if;
            end;
         end loop;
         if Dest /= Local & Obj then
            Run ("ar", [U ("rcsD"), U (Stage & "/libaunit.a")] &
                 Args'[for I in 1 .. Objects.Last_Index => U (Objects (I))]);
            for Path of Objects loop
               D.Delete_File (Path);
            end loop;
            for Path of Names (Stage, "*") loop
               Run ("chmod", [U ("444"), U (Path)]);
            end loop;
         end if;
         Require (not Interrupt, "injected interruption");
         D.Rename (Stage, Dest);
         return True;
      exception
         when others =>
            D.Delete_Tree (Stage);
            return False;
      end;
   end Restore;

   procedure Timestamp (Root : String) is
   begin
      for I in Original.Iterate loop
         Run ("touch", [U ("-r"), U (Root & "/" & Maps.Key (I)), U (Local & "/" & Maps.Key (I))]);
      end loop;
   end Timestamp;

   function Select_Cache (Summary : Boolean) return Boolean is
   begin
      if Arg (1) = "cache-miss" or else not D.Exists (Builds) then
         return False;
      end if;
      for Folder of reverse Split (Capture ("find", [U (Builds), U ("-mindepth"), U ("1"),
                                 U ("-maxdepth"), U ("1"), U ("-type"), U ("d")]), ASCII.LF) loop
         begin
            if Sources (Folder) = Original then
               if not Summary then
                  Chosen := U (Folder);
                  return True;
               end if;
               Expected := Manifest (Folder);
               if GNAT.SHA256.Digest (Json (Expected)) = Output_Pin then
                  Timestamp (Folder);
                  if Restore (Folder, Key, Input_Pin, Local & Obj) then
                     return True;
                  end if;
               end if;
            end if;
         exception
            when others => null;
         end;
      end loop;
      return False;
   end Select_Cache;

   function Consumer return String is
      Data : constant Text := Load (Project);
      Decl : constant String := "project AUnit is";
      At_Pos : constant Positive := US.Index (Data, Decl) + Decl'Length;
   begin
      for Name of Split ("obj bin") loop
         if D.Exists (Name) then
            D.Delete_Tree (Name);
         end if;
      end loop;
      Require (US.Count (Data, Decl) = 1, "unknown project");
      Save (Project, US.Insert (Data, At_Pos, ASCII.LF & "   for Externally_Built use ""true"";"));
      begin
         Run ("gprbuild", Options & U ("check.gpr"));
      exception
         when others =>
            Save (Project, Data);
            raise;
      end;
      Save (Project, Data);
      Run ("./bin/check", [], "result");
      Require (Str (Load ("result")) = "INCOMPLETE 5" & ASCII.LF, "consumer failed");
      return Hash ("bin/check");
   end Consumer;

   procedure Probe is
      Reference, Baseline, Source_Times : Text;
      Found : Boolean;
      Rejected : constant String := "/tmp/probe/rejected";
      Dep : constant String := "/include/aunit/framework/aunit-memory.ads";
      Start : Time;
      procedure Fixture (Root : String) is
      begin
         for I in Expected.Iterate loop
            D.Create_Path (D.Containing_Directory (Root & "/" & Maps.Key (I)));
            D.Copy_File (Str (Chosen) & "/" & Maps.Key (I), Root & "/" & Maps.Key (I));
         end loop;
      end Fixture;
      procedure Clean is
      begin
         D.Delete_Tree (Local & Lib);
         D.Delete_Tree (Local & Obj);
      end Clean;
      procedure Refuse (Name : String; Interrupt : Boolean := False) is
      begin
         Require (not Restore (Str (Chosen), Key, Str (Reference), Rejected, Interrupt)
                  and then not D.Exists (Rejected) and then not D.Exists (Rejected & ".partial"), Name & " accepted");
      end Refuse;
   begin
      Require (D.Current_Directory = "/tmp/probe", "wrong probe directory");
      Env.Set ("GPR_PROJECT_PATH", D.Containing_Directory (Project));
      for Item of Split ("check.adb check.gpr") loop
         Copy (Source & "/tools/automatic_integration/aunit_check/" & Item, ".");
      end loop;
      for Item of Split ("ada_quality_summary.ads ada_quality_summary-rules.ads " &
                         "ada_quality_summary-rules-counting.ads ada_quality_summary-rules-counting.adb") loop
         Copy (Source & "/../ada_quality_summary/src/" & Item, ".");
      end loop;
      Found := Select_Cache (False);
      Source_Times := Chosen;
      D.Create_Directory (Local);
      for I in Original.Iterate loop
         D.Create_Path (D.Containing_Directory (Local & "/" & Maps.Key (I)));
         D.Copy_File (Release & "/" & Maps.Key (I), Local & "/" & Maps.Key (I));
      end loop;
      Timestamp (Str (Source_Times));
      Require (Sources (Local) = Original, "staging changed release");
      Reference := U (Key);
      Start := Clock;
      Run ("gprbuild", Options & U (Project));
      Expected := Manifest (Local);
      Baseline := U (Consumer);
      Put_Line ("AUnit clean build " & Elapsed (Start) & "s");
      Clean;
      Start := Clock;
      if not Found or else not Restore (Str (Chosen), Key, Str (Reference), Local & Lib) then
         Run ("gprbuild", Options & U (Project));
         Require (Consumer = Str (Baseline), "clean fallback differs");
         Chosen := U (Local);
         Fixture ("/tmp/probe/fixture");
         Chosen := U ("/tmp/probe/fixture");
         Clean;
         Require (Restore (Str (Chosen), Key, Str (Reference), Local & Lib), "fixture restore failed");
         Put_Line ("Cache miss, clean rebuild passed");
      end if;
      Require (Consumer = Str (Baseline) and then Key = Str (Reference), "consumer or inputs changed");
      Put_Line ("46 verified members, identical consumer, elapsed " & Elapsed (Start) & "s");
      Env.Set ("AUNIT_BUILD_MODE", "Devel");
      Refuse ("changed profile");
      Env.Clear ("AUNIT_BUILD_MODE");
      Save (Local & Dep, Str (Load (Local & Dep)) & ASCII.LF);
      Timestamp (Str (Source_Times));
      Refuse ("changed dependency");
      D.Copy_File (Release & Dep, Local & Dep);
      Timestamp (Str (Source_Times));
      Require (Key = Str (Reference), "dependency restoration failed");
      Refuse ("interrupted publication", True);
      Fixture ("/tmp/probe/damaged");
      declare
         Good : constant String := Str (Chosen) & "/" & Expected.Last_Key;
         Bad : constant String := "/tmp/probe/damaged/" & Expected.Last_Key;
      begin
         Chosen := U ("/tmp/probe/damaged");
         Save (Bad, String'(1 .. Natural (D.Size (Bad)) => ASCII.NUL));
         Refuse ("corruption");
         D.Delete_File (Bad);
         Refuse ("missing member");
         Run ("ln", [U ("-s"), U (Good), U (Bad)]);
         Refuse ("linked member");
         D.Delete_File (Bad);
      end;
      D.Delete_Tree (Local & Lib);
      Require (not Restore (Str (Chosen), Key, Str (Reference), Local & Lib), "damaged restore");
      Run ("gprbuild", Options & U (Project));
      Require (Consumer = Str (Baseline), "fallback differs");
      Clean;
      Run ("gprbuild", Options & U (Project) & Words ("-cargs:Ada -O1"));
      Chosen := U (Local);
      Require (Manifest (Local) /= Expected, "unchanged optimization");
      Refuse ("different optimization");
      Baseline := U (Consumer);
      Put_Line ("Profile, source, interruption, corruption, missing, link and optimization checks passed");
   end Probe;
begin
   Require (Source /= "" and then Status ("mountpoint", Words ("-q /tmp")) = 0 and then
            Status ("test", [U ("!"), U ("-w"), U (Source)]) = 0 and then
            Status ("test", [U ("!"), U ("-w"), U (Cache)]) = 0, "private session required");
   Env.Iterate (Profile'Access);
   Original := Sources (Release);
   if Arg (1) = "summary" then
      Require (D.Current_Directory = "/tmp/ada_quality_summary" and then not D.Exists (Local & Lib)
               and then not D.Exists (Local & Obj) and then Sources (Local) = Original, "unexpected profile");
      D.Create_Path (D.Containing_Directory (Local & Obj));
      if Select_Cache (True) then
         Put_Line ("AUnit summary verified lookup=" & Elapsed (Started) & "s");
      else
         Put_Line ("AUnit summary miss lookup=" & Elapsed (Started) & "s");
         Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
      end if;
   else
      Probe;
   end if;
end Compare;
