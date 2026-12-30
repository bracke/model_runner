with Ada.Environment_Variables;
with Ada.Containers.Indefinite_Ordered_Sets;
with Ada.Strings.Fixed;
with GNAT.Regpat;
with Binary_Files; use Binary_Files;
with Driver_Support; use Driver_Support;
with Tomllib.Documents; use Tomllib.Documents;
with Tomllib.Parsers;
with Tomllib.Errors;

package body Repair_Staging is
   package Sets is new Ada.Containers.Indefinite_Ordered_Sets (String);
   use type US.Unbounded_String;
   function Canonical (Path : String) return String is (Capture ("realpath", [U ("-e"), U (Path)]));
   procedure Valid (Path : String) is
   begin
      Require (Canonical (Path) = Path, "linked input " & Path);
   end Valid;

   function Exclusions return Args is
     (Words (".* alire obj bin lib dist gnatprove coverage cov-bin cov-obj *.gcda *.gcno " &
             "*.ali *.o *.stderr *.stdout artifacts /cldr/upstream /cldr/raw /cldr/data /cldr/import"));

   procedure Dependencies (Crate : String; Visit : access procedure (Path : String)) is
      procedure Inspect (File : String; Locked : Boolean) is
         Doc : Document;
         Error : Tomllib.Errors.Error_Info;
         Group : Node;
         procedure Pin (Spec : Node) is
         begin
            if Is_Present (Spec) and then Doc.Kind (Spec) = Table_Value and then Doc.Has (Spec, "path") then
               declare
                  Path : constant String := Doc.As_String (Doc.Value (Spec, "path"));
               begin
                  if Path /= "" and then Ada.Strings.Fixed.Index (Path, "alire/cache/pins/") /= 1 then
                     Require (Path (1) /= '/', "absolute pin");
                     Visit (Capture ("realpath", [U ("-ms"), U (Crate & "/" & Path)]));
                  end if;
               end;
            end if;
         end Pin;
      begin
         Valid (File);
         Tomllib.Parsers.Parse (Str (Load (File)), Doc, Error);
         Require (not Tomllib.Errors.Failed (Error), "invalid manifest");
         if Locked then
            Group := Doc.Value (Doc.Value (Doc.Root, "solution"), "state");
            Require (Is_Present (Group), "missing lock state");
         else
            Group := Doc.Value (Doc.Root, "pins");
         end if;
         if Is_Present (Group) then
            for I in 1 .. Doc.Length (Group) loop
               declare
                  Block : constant Node := Doc.Element (Group, I);
               begin
                  if Locked then
                     Pin (Doc.Value (Block, "link"));
                  else
                     for J in 1 .. Doc.Length (Block) loop
                        Pin (Doc.Element (Block, J));
                     end loop;
                  end if;
               end;
            end loop;
         end if;
      end Inspect;
   begin
      Inspect (Crate & "/alire.toml", False);
      if D.Exists (Crate & "/alire/alire.lock") then
         Inspect (Crate & "/alire/alire.lock", True);
      end if;
   end Dependencies;

   function Configure (Home, Scratch : String) return String is
      package Env renames Ada.Environment_Variables;
      Settings : constant String := Home & "/.config/alire";
      Cache : constant String := Home & "/.local/share/alire";
      Local : constant String := Scratch & "/.settings";
      Doc : Document;
      Error : Tomllib.Errors.Error_Info;
      Selection : Node;
   begin
      D.Create_Directory (Local, "mode=700");
      D.Copy_File (Settings & "/settings.toml", Local & "/settings.toml");
      Run ("ln", [U ("-s"), U (Settings & "/indexes"), U (Local & "/indexes")]);
      Run ("ln", [U ("-s"), U (Cache), U (Local & "/cache")]);
      Tomllib.Parsers.Parse (Str (Load (Local & "/settings.toml")), Doc, Error);
      Require (not Tomllib.Errors.Failed (Error), "invalid settings");
      Selection := Doc.Value (Doc.Value (Doc.Root, "toolchain"), "use");
      for Name of Split ("gnat gprbuild") loop
         declare
            Parts : constant Strings.Vector := Split (Doc.As_String (Doc.Value (Selection, Name)), '=');
         begin
            Require (Parts.Last_Index = 2 and then
                     Capture ("find", [U (Cache & "/toolchains"), U ("-maxdepth"), U ("1"), U ("-name"),
                              U (Parts.Element (1) & "_" & Parts.Element (2) & "_*")]) /= "", "missing " & Name);
         end;
      end loop;
      Env.Set ("HOME", Scratch);
      Env.Set ("ALIRE_SETTINGS_DIR", Local);
      Env.Set ("TMPDIR", "/tmp");
      return Doc.As_String (Doc.Value (Selection, "gnat"));
   end Configure;

   procedure Copy (Source, Target : String) is
      Rules : Args := Exclusions;
   begin
      Valid (Source);
      Require (not D.Exists (Target), "duplicate destination");
      D.Create_Path (Target);
      Valid (Target);
      for Rule of Rules loop
         Rule := U ("--exclude=" & Str (Rule));
      end loop;
      Run ("rsync", [U ("-rltp")] & Rules & [U ("--"), U (Source & "/"), U (Target & "/")]);
      if D.Exists (Source & "/cldr") and then Canonical (Source & "/cldr") = Source & "/cldr" then
         Valid (Target & "/cldr");
         for Name of Split ("upstream raw data import") loop
            if Status ("test", [U ("-d"), U (Source & "/cldr/" & Name)]) = 0 then
               Run ("ln", [U ("-s"), U (Source & "/cldr/" & Name), U (Target & "/cldr/" & Name)]);
            end if;
         end loop;
      end if;
   end Copy;

   procedure Stage (Project, Workspace, Scratch : String) is
      Parent : constant String := D.Containing_Directory (Project);
      Target : constant String := Scratch & "/" & D.Simple_Name (Project);
      Metadata : constant String := Target & "/alire";
      Lock : constant String := Project & "/alire/alire.lock";
      Pending, Visited : Sets.Set;

      procedure Inspect (Crate, File : String; Locked : Boolean := False) is
         Doc : Document;
         Error : Tomllib.Errors.Error_Info;
         Group : Node;
         procedure Pin (Spec : Node) is
         begin
            if not Is_Present (Spec) or else Doc.Kind (Spec) /= Table_Value then
               return;
            end if;
            if Doc.Has (Spec, "path") then
               declare
                  Path : constant String := Doc.As_String (Doc.Value (Spec, "path"));
               begin
                  if Path /= "" and then
                    not GNAT.Regpat.Match ("^alire/cache/pins/[a-z0-9_]+_[a-f0-9]{8}$", Path)
                  then
                     Require (Path (1) /= '/', "absolute local pin");
                     declare
                        Raw : constant String := Crate & "/" & Path;
                        Dir : constant String := Capture ("realpath", [U ("-ms"), U (Raw)]);
                     begin
                        Require (Ada.Strings.Fixed.Index (Dir, Parent & "/") = 1 and then Canonical (Raw) = Dir,
                                 "unsafe local pin");
                        Valid (Dir & "/alire.toml");
                        declare
                           Relative : constant String := Dir (Parent'Length + 2 .. Dir'Last);
                           Top : constant String := Split (Relative, '/').First_Element;
                        begin
                           Require (GNAT.Regpat.Match ("^[a-zA-Z0-9_-]+(/[a-zA-Z0-9_-]+)*$", Relative),
                                    "invalid local pin");
                           if not D.Exists (Scratch & "/" & Top) then
                              Copy (Parent & "/" & Top, Scratch & "/" & Top);
                           end if;
                           Pending.Include (Dir);
                        end;
                     end;
                  end if;
               end;
            end if;
            if Crate = Project and then Doc.Has (Spec, "commit") then
               declare
                  Id : constant String := Doc.As_String (Doc.Value (Spec, "commit"));
                  Cache : constant String := Project & "/alire/cache/pins";
                  procedure Visit (Item : D.Directory_Entry_Type) is
                     Dest : constant String := Metadata & "/cache/pins/" & D.Simple_Name (Item);
                  begin
                     Valid (D.Full_Name (Item));
                     if not D.Exists (Dest) then
                        Copy (D.Full_Name (Item), Dest);
                     end if;
                  end Visit;
               begin
                  Require (GNAT.Regpat.Match ("^[a-f0-9]{40}$", Id), "invalid cached revision");
                  if D.Exists (Cache) then
                     D.Search (Cache, "*_" & Id (1 .. 8), [D.Directory => True, others => False], Visit'Access);
                  end if;
               end;
            end if;
         end Pin;
      begin
         Valid (File);
         Tomllib.Parsers.Parse (Str (Load (File)), Doc, Error);
         Require (not Tomllib.Errors.Failed (Error), "invalid manifest");
         if Locked then
            Group := Doc.Value (Doc.Value (Doc.Root, "solution"), "state");
            Require (Is_Present (Group), "missing lock state");
         else
            Group := Doc.Value (Doc.Root, "pins");
         end if;
         if Is_Present (Group) then
            for I in 1 .. Doc.Length (Group) loop
               declare
                  Block : constant Node := Doc.Element (Group, I);
               begin
                  if Locked then
                     Pin (Doc.Value (Block, "link"));
                  else
                     for J in 1 .. Doc.Length (Block) loop
                        Pin (Doc.Element (Block, J));
                     end loop;
                  end if;
               end;
            end loop;
         end if;
      end Inspect;
   begin
      Valid (Project & "/alire.toml");
      Valid (Workspace & "/alire.toml");
      Valid (Scratch);
      Require (Load (Workspace & "/alire.toml") = Load (Project & "/alire.toml"), "candidate manifest differs");
      Copy (Workspace, Target);
      D.Create_Directory (Metadata);
      if D.Exists (Lock) then
         Inspect (Project, Lock, True);
         D.Copy_File (Lock, Metadata & "/alire.lock");
      end if;
      Pending.Include (Project);
      while not Pending.Is_Empty loop
         declare
            Dir : constant String := Pending.First_Element;
         begin
            Pending.Delete_First;
            if not Visited.Contains (Dir) then
               Visited.Insert (Dir);
               Inspect (Dir, Dir & "/alire.toml");
            end if;
         end;
      end loop;
   end Stage;
end Repair_Staging;
