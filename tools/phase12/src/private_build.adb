with GNAT.OS_Lib;
with Ada.Environment_Variables;
with Ada.Text_IO;
with GNAT.Regpat;
package body Private_Build is
   package Env renames Ada.Environment_Variables;
   function Source return String is (Env.Value ("PHASE12_SOURCE", ""));

   procedure Prepare is
   begin
      Require (Source /= "" and then D.Current_Directory = "/tmp" and then
               Capture ("stat", Words ("-f -c %T /tmp")) = "tmpfs" and then
               Status ("mountpoint", Words ("-q /tmp")) = 0 and then
               Status ("test", [U ("!"), U ("-w"), U (Source)]) = 0, "use phase12-run");
      Run ("prlimit", [U ("--pid"), U (Img (GNAT.OS_Lib.Pid_To_Integer (GNAT.OS_Lib.Current_Process_Id))),
                      U ("--stack=67108864:")]);
   end Prepare;

   procedure Quiet (Program : String; Params : Args := []) is
   begin
      if Status (Program, Params, "/tmp/last-build.log", True) /= 0 then
         Run ("tail", Words ("-10 /tmp/last-build.log"));
         raise Program_Error with Program & " failed";
      end if;
   end Quiet;

   procedure Expect (Program : String; Params : Args; Pattern : String; Reject : Boolean := False) is
      Found : Boolean := False;
      procedure Inspect (Line : String) is
      begin
         if GNAT.Regpat.Match (Pattern, Line) then
            Found := True;
            Ada.Text_IO.Put_Line (Line);
         end if;
      end Inspect;
      Code : constant Integer := Status (Program, Params, "/tmp/check.log", True);
   begin
      Require ((if Reject then Code > 0 else Code = 0), Program & " exit" & Code'Image);
      Lines ("/tmp/check.log", Inspect'Access);
      Require (Found, "missing " & Pattern);
   end Expect;

   procedure Copy (Name, Target : String) is
   begin
      Run ("cp", [U ("-r"), U (Name), U (Target)]);
   end Copy;

   procedure Stage (Project : Positive) is
      Projects : Text := U ("tomllib ada_quality database jsonlib messages terminal_styles project_tools " &
                            "hostkit cryptolib i18n regexp");
      procedure Crate (Name : String) is
         Options : Text := U (".git cldr .model_runner bin obj dist lib var gnatprove coverage .ada-quality.db* " &
                              "*.ali *.o *.gcda *.gcno *.cswi *.stderr *.stdout alire/cache alire/tmp");
         File : constant String := "/tmp/staging.tar";
      begin
         if Name /= "model_runner" then
            US.Append (Options, " artifacts");
         end if;
         if Name = "messages" then
            US.Append (Options, " tests");
         elsif Name = "ada_quality_summary" then
            US.Append (Options, " cov-obj cov-bin");
         end if;
         if Name not in "quality_manager" | "improve" then
            US.Append (Options, " *.gcov");
         end if;
         D.Create_Path (Name);
         declare
            Flags : Args := Words (Str (Options));
         begin
            for Flag of Flags loop
               Flag := U ("--exclude=" & Str (Flag));
            end loop;
            Run ("tar", Flags & [U ("-C"), U (Source & "/../" & Name), U ("-cf"), U (File), U (".")]);
            Run ("tar", [U ("-xf"), U (File), U ("-C"), U (Name)]);
            D.Delete_File (File);
         end;
      end Crate;
   begin
      Require (Project in 1 .. 5, "invalid project");
      if Project in 2 | 5 then
         US.Append (Projects, " ada_quality_summary humanize");
      end if;
      if Project >= 3 then
         US.Append (Projects, " improve config representation difflib model_runner httpclient ssllib truststores " &
                    "zlib jpeglib versionlib sshlib awklib tarlib");
      end if;
      if Project = 5 then
         US.Append (Projects, " quality_manager");
      end if;
      for Name of Split (Str (Projects)) loop
         if Name = "model_runner" and Project /= 4 then
            D.Create_Directory (Name);
            for Item of Split ("src config build alire.toml model_runner.gpr model_runner.adc") loop
               Copy (Source & "/" & Item, Name);
            end loop;
            Crate ("model_runner/framework");
            Crate ("model_runner/core");
         elsif not D.Exists (Name) then
            Crate (Name);
         end if;
      end loop;
      Copy ("/tmp/alire-settings/cache/releases/aunit_26.0.0_b882e96a", "/tmp/aunit");
      Env.Set ("GPR_PROJECT_PATH", "/tmp/config:/tmp/representation:/tmp/tomllib:/tmp/aunit/lib/gnat:" &
               "/tmp/model_runner:/tmp/humanize:/tmp/difflib");
   end Stage;

   procedure Build (Params : String) is
   begin
      Quiet ("alr", Words ("-n exec -- gprbuild -q -p -j5 -P " & Params));
   end Build;
end Private_Build;
