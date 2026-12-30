with Ada.Real_Time;
with Repair_Scope; use Repair_Scope;
with Ada.Text_IO;
with Ada.Environment_Variables;
with Binary_Files; use Binary_Files;
with Driver_Support; use Driver_Support;
with Repair_Staging;

procedure Check_Repair is
   Root : constant String := Temp;
   Project : constant String := Root & "/portfolio/app";
   Work : constant String := Project & "/.model_runner/workspaces/WS-01/tree";
   Dep : constant String := Root & "/portfolio/dep";
   Other : constant String := Root & "/portfolio/next";
   function Pin (Path : String) return String is
     ("[[pins]]" & ASCII.LF & "dep = { path = """ & Path & """ }" & ASCII.LF);
   procedure Check (Id, Path : String; Valid : Boolean; Change : Boolean := False) is
      Dest : constant String := Root & "/" & Id;
      Success : Boolean := False;
   begin
      D.Create_Directory (Dest);
      Save (Project & "/alire.toml", Pin (Path));
      Save (Work & "/alire.toml", Pin (if Change then "../different" else Path));
      begin
         Repair_Staging.Stage (Project, Work, Dest);
         Success := True;
      exception
         when Program_Error =>
            if Valid then
               raise;
            end if;
      end;
      Require (Success = Valid, "wrong decision " & Id);
      if Valid then
         Require (Str (Load (Dest & "/app/main.adb")) = "repaired" and then
                  not D.Exists (Dest & "/app/.git") and then D.Exists (Dest & "/next/alire.toml"), "copy failed");
      end if;
   end Check;
   LF : constant Character := ASCII.LF;
   procedure Graphs is
      Changes : Sets.Set;
      Failed : Boolean := False;
      procedure Make (Name, Dep_Name : String) is
         Obj : constant String := Root & "/" & Name & "/obj";
      begin
         D.Create_Path (Obj);
         for Main of Split ("one two other") loop
            Save (Obj & "/b__" & Main & ".ads", "--  " & Main & "%b" & LF &
                  (if Main = Dep_Name then "--  mid%b" & LF else "") & "--  END ELABORATION ORDER" & LF);
         end loop;
         Save (Obj & "/mid.ali", "D mid.adb 123 abc" & LF & "D base.ads 123 abc" & LF);
      end Make;
      function Report return String is (Impact (Root & "/before", Root & "/after", Changes));
   begin
      Make ("before", "one");
      Make ("after", "two");
      Changes.Insert ("src/base.ads");
      Require (Report = "observe units=4 mains=one,two", "old and new consumers");
      Changes.Insert ("app.gpr");
      Require (Report = "full", "unmapped change");
      Changes.Delete ("app.gpr");
      D.Create_Directory (Root & "/after/obj/conflict");
      Save (Root & "/after/obj/conflict/mid.ali", "D mid.adb 123 abc" & LF);
      begin
         Ada.Text_IO.Put_Line (Report);
      exception
         when Program_Error => Failed := True;
      end;
      Require (Failed, "conflicting ALI records");
      D.Delete_Tree (Root & "/after/obj/conflict");
      Save (Root & "/after/obj/b__one.ads", "-- one%b" & LF);
      Failed := False;
      begin
         Ada.Text_IO.Put_Line (Report);
      exception
         when Program_Error => Failed := True;
      end;
      Require (Failed, "incomplete binder");
      Save (Project & "/alire.toml", Pin ("../dep"));
      D.Create_Path (Root & "/portfolio/client/tools");
      Save (Root & "/portfolio/client/alire.toml", "name = ""client""");
      Save (Root & "/portfolio/client/tools/check.gpr", "with ""app"";" & LF);
      Require (Consumers (Dep, "client app") = "app,client", "reverse dependency closure");
   end Graphs;

   procedure Compile is
      Target : constant String := Root & "/probe";
      Source : constant String := Target & "/src/library";
      Changed_Files : Sets.Set;
      Alr : constant String := Locate ("alr");
      Baseline : constant String := Root & "/baseline/probe";
   begin
      D.Create_Path (Source);
      D.Set_Directory (Target);
      Save ("alire.toml", "name = ""probe""" & LF & "version = ""0.1.0""" & LF &
            "description = ""Private compiler probe""" & LF & "licenses = ""MIT""" & LF &
            "executables = [""main""]" & LF & "[[depends-on]]" & LF & "gnat_native = ""=15.2.1""" & LF);
      Save ("probe.gpr", "project Probe is" & LF & "for Source_Dirs use (""src"", ""src/library"");" & LF &
            "for Object_Dir use ""obj"";" & LF & "for Exec_Dir use ""bin"";" & LF &
            "for Main use (""main.adb""); end Probe;" & LF);
      Save ("src/main.adb", "with First; with Second; procedure Main is begin First; Second; end Main;" & LF);
      Save ("src/library/first.adb", "procedure First is begin null; end First;" & LF);
      Save ("src/library/second.adb", "procedure Second is begin Missing_Call; end Second;" & LF);
      Changed_Files.Include ("src/library/first.adb");
      Changed_Files.Include ("src/library/second.adb");
      Run (Alr, Words ("-n update"));
      D.Create_Directory (Root & "/baseline");
      Run ("cp", [U ("-r"), U (Target), U (Baseline)]);
      Save (Baseline & "/src/library/first.adb", "procedure First is begin null; null; end First;" & LF);
      Save (Baseline & "/src/library/second.adb", "procedure Second is begin null; null; end Second;" & LF);
      Require (Assess (Alr, Baseline, "gnat", Ada.Real_Time.Clock) in 1 | 4 and then
               not D.Exists ("obj/main.o"), "invalid repair reached the full build");
      Require (Preflight (Alr, Target, Changed_Files) in 1 | 4 and then not D.Exists ("obj/main.o"),
               "compiler did not stop on an invalid body");
      Save ("src/library/second.adb", "procedure Second is begin null; end Second;" & LF);
      Require (Preflight (Alr, Target, Changed_Files) = 0 and then not D.Exists ("bin/main"), "unexpected link");
      Require (Assess (Alr, Baseline, "gnat", Ada.Real_Time.Clock) = 0, "valid repair failed");
      Run ("./bin/main", []);
      Save ("src/second.adb", "");
      Require (Preflight (Alr, Target, Changed_Files) = -1, "duplicate accepted");
      D.Set_Directory (Root);
   end Compile;
begin
   Require (Ada.Environment_Variables.Value ("PHASE12_SOURCE", "") /= "", "use phase12-run");
   D.Create_Path (Work);
   D.Create_Path (Dep);
   D.Create_Path (Other);
   Save (Dep & "/alire.toml", Pin ("../next"));
   Save (Other & "/alire.toml", Pin ("../dep"));
   Save (Work & "/main.adb", "repaired");
   Save (Work & "/.git", "private");
   Save (Project & "/main.adb", "original");
   Save (Root & "/alire.toml", "name = ""outside""");
   Run ("ln", [U ("-s"), U (Dep), U (Root & "/portfolio/redirect")]);
   Check ("normal", "../dep", True);
   Check ("changed", "../dep", False, True);
   Check ("outside", "../..", False);
   Check ("redirect", "../redirect", False);
   Graphs;
   Run (Helper ("repair_build"), [U ("--version")], Root & "/version");
   Require (US.Length (Load (Root & "/version")) > 0, "Alire forwarding failed");
   D.Create_Path (Root & "/old/src");
   D.Create_Path (Root & "/new/src");
   Save (Root & "/old/src/p.adb", "before");
   Save (Root & "/new/src/p.adb", "before");
   Require (Changed (Root & "/old", Root & "/new").Is_Empty, "identical source changed");
   Save (Root & "/new/src/p.adb", "edited");
   Require (Changed (Root & "/old", Root & "/new").Contains ("src/p.adb"), "missed edit");
   D.Delete_File (Root & "/new/src/p.adb");
   Require (Changed (Root & "/old", Root & "/new").Contains ("src/p.adb"), "missed deletion");
   Compile;
   Ada.Text_IO.Put_Line ("Private staging, compiler graph, probe and build passed");
end Check_Repair;
