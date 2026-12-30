with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with Ada.Text_IO; use Ada.Text_IO;
with GNAT.Regpat;
with Driver_Support; use Driver_Support;
with Binary_Files; use Binary_Files;
with Pipelines; use Pipelines;
with Private_Build; use Private_Build;

procedure Summary_Image is
   package Env renames Ada.Environment_Variables;
   LF : constant Character := ASCII.LF;
   Owner : constant String := Source & "/../ada_quality_summary";
   Revision : constant String := "faf0a6da3eaab1876500ba93d22e33a74802e29d";
   Target : constant String := "src/ada_quality_summary-criteria.adb";
   Base : constant String := "b6b6671d50e81485b00211981b02e73d58327d88315cc76b70206003324181ad";
   Candidate : constant String := "b5f9214264e0d2db8ab219b50866e06b157d8e6c70ffca84dbbfab1a132c70be";
   Patch : constant String := "7cfe5a205e7a966a143badaef115e81d3b0b7713bbc500fdbed5e8ad9183469d";
   Image : constant String := "/tmp/image";
   Home : constant String := "work/subject/obj/home";
   Cache : constant String := Home & "/.local/share/alire/toolchains";
   TC : constant String := "/tmp/alire-settings/cache/toolchains/";
   GN : constant String := "gnat_native_15.2.1_4640d4b3";
   GP : constant String := "gprbuild_25.0.1_9a2e6cfb";
   Lib : constant String := "/usr/lib/x86_64-linux-gnu";
   function Dup (Fd : Integer) return Integer with Import, Convention => C, External_Name => "dup";
   Output : constant Integer := Dup (1);
   function Protect (Fd, Cmd, Flag : Integer) return Integer
     with Import, Convention => C, External_Name => "fcntl";
   procedure Check (Path, Expected : String) is
   begin
      Require (Capture ("sha256sum", [U (Path)]) (1 .. 64) = Expected, "digest mismatch " & Path);
   end Check;

   procedure Driver is
      procedure Link (Name : String) is
      begin
         Require (GNAT.Regpat.Match ("^[a-zA-Z0-9_-]+$", Name), "invalid project name");
         if not D.Exists ("/tmp/" & Name) then
            Run ("ln", [U ("-s"), U (Source & "/../" & Name), U ("/tmp/" & Name)]);
            Env.Set ("GPR_PROJECT_PATH", "/tmp/" & Name & ":" & Env.Value ("GPR_PROJECT_PATH", ""));
         end if;
      end Link;
      procedure Pin (Line : String) is
         Pos : constant Natural := Ada.Strings.Fixed.Index (Line, "path = ""../");
      begin
         if Pos > 0 then
            Link (Split (Split (Line (Pos + 11 .. Line'Last), '"').First_Element, '/').First_Element);
         end if;
      end Pin;
   begin
      D.Create_Directory ("model_runner");
      D.Set_Directory ("model_runner");
      Pipe ("tar", [U ("-C"), U (Source)] & Words ("--exclude=obj --exclude=bin -cf - src config build alire " &
            "alire.toml model_runner.adc model_runner.gpr tools/src/verify_candidate.adb tools/phase12_verifier.gpr"),
            "tar", Words ("-xf -"));
      Lines ("alire.toml", Pin'Access);
      for Name of Split ("difflib i18n tomllib representation") loop
         Link (Name);
      end loop;
      Quiet ("alr", Words ("-n exec -- gprbuild -P tools/phase12_verifier.gpr -p -q -j8 " &
             "--relocate-build-tree=/tmp/qout --root-dir=/ -cargs:Ada -g0 -O1"));
      D.Set_Directory ("/tmp");
      declare
         Path : constant String := Capture
           ("find", Words ("/tmp -path */tools/bin/verify_candidate -type f -executable"));
      begin
         Run ("strip", [U (Path)]);
         Copy (Path, Image & "/usr/bin/");
      end;
   end Driver;

   procedure Subjects is
   begin
      Pipe ("git", [U ("-C"), U (Owner), U ("archive"), U (Revision)], "tar", Words ("-xf - -C work/subject"));
      D.Set_Directory ("work/subject");
      Check (Target, Base);
      Run ("patch", Words ("--silent -p1 -i /tmp/candidate.patch"));
      Check (Target, Candidate);
      Run (Image & "/usr/bin/verify_candidate", [U (Owner)]);
      D.Set_Directory (Image);
      D.Create_Path (Home & "/.config/alire");
      D.Create_Path (Cache);
      D.Create_Path ("work/subject/obj/pins");
      for Name of Split ("ada_quality database project_tools terminal_styles messages jsonlib humanize " &
                         "hostkit cryptolib i18n regexp") loop
         declare
            Repo : constant String := Source & "/../" & Name;
            Dest : constant String := "subject/obj/pins/" & Name;
            Rev : constant String := Capture ("git", [U ("-C"), U (Repo)] & Words ("rev-parse HEAD"));
         begin
            Put_Line (Standard_Error, Name & " " & Rev);
            D.Create_Directory ("work/" & Dest);
            Pipe ("git", [U ("-C"), U (Repo), U ("archive"), U (Rev)], "tar",
                  Words ("-xf - -C work/" & Dest & " --exclude=tests --exclude=docs --exclude=coverage " &
                         "--exclude=.model_runner --exclude=cldr --exclude=share"));
            Run ("ln", Words ("-s " & Dest & " work/" & Name));
         end;
      end loop;
      Copy (Source & "/../regexp/src", "work/regexp/");
      D.Create_Path ("work/i18n/cldr/regen_tool");
      for Ext of Split ("gpr adb") loop
         Copy (Source & "/../i18n/cldr/regen_tool/regenerate." & Ext, "work/i18n/cldr/regen_tool/");
      end loop;
      Run ("cp", [U ("-a"), U (Source & "/../i18n/share"), U ("work/i18n/")]);
      Pipe ("tar", Words ("-C work --sort=name --mtime=@0 --owner=0 --group=0 -cf - " &
            "regexp/src i18n/share i18n/cldr/regen_tool"), "sha256sum", []);
   end Subjects;

   procedure Runtime is
      procedure Collect (Folder, Pattern, Dest : String; Parents : Boolean := False) is
         procedure Add (Entry_Info : D.Directory_Entry_Type) is
         begin
            Run ("cp", [U (if Parents then "-aL" else "-a")] &
                 (if Parents then Args'[U ("--parents")] else Args'[]) &
                 [U (D.Full_Name (Entry_Info)), U (Dest)]);
         end Add;
      begin
         D.Search (Folder, Pattern, [others => True], Add'Access);
      end Collect;
      procedure Dependencies (Folder : String) is
         procedure Read_Line (Line : String) is
            Pos : constant Natural := Ada.Strings.Fixed.Index (Line, "=> /");
         begin
            if Pos > 0 then
               declare
                  Path : constant String := Split (Line (Pos + 3 .. Line'Last)).First_Element;
               begin
                  Require (GNAT.Regpat.Match ("^/(usr/)?lib", Path), "unexpected library");
                  Run ("cp", [U ("-L"), U ("--parents"), U (Path), U (".")]);
               end;
            end if;
         end Read_Line;
         Files : constant Strings.Vector := Names (Folder, "*");
         Code : constant Integer := Status ("ldd", [for I in 1 .. Files.Last_Index => U (Files (I))],
                                            "/tmp/libs", True);
      begin
         Require (Code >= 0, "ldd failed");
         Lines ("/tmp/libs", Read_Line'Access);
      end Dependencies;
      Dest : constant String := Cache & "/" & GN;
      Front : constant String := "/libexec/gcc/x86_64-pc-linux-gnu/15.2.0";
   begin
      for Name of Split ("busybox bwrap setpriv env sha256sum git find true test head tail grep base64") loop
         Run ("cp", Words ("-L /usr/bin/" & Name & " usr/bin/"));
      end loop;
      Run ("cp", [U ("-L"), U (Locate ("alr")), U ("usr/bin/alr")]);
      for Cmd of Split ("sh mount mkdir chown chmod cat ls poweroff id pwd uname nproc sleep sed wc cut awk " &
                        "sort tr dirname basename") loop
         Run ("ln", Words ("-s busybox usr/bin/" & Cmd));
      end loop;
      Run ("cp", Words ("-L /etc/os-release etc/os-release"));
      Save ("etc/passwd", "root:x:0:0::/root:/bin/sh" & LF & "test:x:1000:1000::/" & Home & ":/bin/sh" & LF);
      Save ("etc/group", "root:x:0:" & LF & "test:x:1000:" & LF);
      for Pattern of Split ("*.h linux asm-generic x86_64-linux-gnu") loop
         Collect ("/usr/include", Pattern, ".", True);
      end loop;
      D.Create_Path (Dest & Front);
      for Sub of Split ("bin lib lib64 share") loop
         D.Create_Path (Dest & "/" & Sub);
      end loop;
      for Name of Split ("alire alire.toml lib/gcc") loop
         Run ("cp", [U ("-a"), U (TC & GN & "/" & Name), U (Dest & "/" & Name)]);
      end loop;
      for Pattern of Split ("gcc* gnat* ar ranlib ld ld.bfd as nm strip objdump objcopy readelf strings " &
                            "x86_64-pc-linux-gnu-gcc*") loop
         Collect (TC & GN & "/bin", Pattern, Dest & "/bin");
      end loop;
      for Name of Split ("gnat1 cc1 collect2 liblto_plugin.so lto-wrapper") loop
         Collect (TC & GN & Front, Name, Dest & Front);
      end loop;
      Collect (TC & GN & "/lib64", "libgcc_s*", Dest & "/lib64");
      Collect (TC & GN & "/share", "gcc*", Dest & "/share");
      Run ("cp", [U ("-a"), U (TC & GP), U (Cache)]);
      for Pattern of Split ("*crt*.o libc.so* libc_nonshared.a libm.so* libpthread.a libdl.a librt.a " &
                            "libgcc_s.so.1 libmvec.so.1 libz.so* libutil.a libm.a libm-*.a libmvec.a") loop
         Collect (Lib, Pattern, ".", True);
      end loop;
      Dependencies ("usr/bin");
      Dependencies (Dest & "/bin");
      Dependencies (Dest & Front);
      Dependencies (TC & GP & "/bin");
      Dependencies (TC & GP & "/libexec/gprbuild");
      Run ("cp", Words ("-L /lib64/ld-linux-x86-64.so.2 usr/lib64/"));
      Pipe ("tar", [U ("-C"), U (Env.Value ("HOME") & "/.config/alire")] &
            Words ("--exclude=.git -cf - indexes/community"), "tar", Words ("-xf - -C " & Home & "/.config/alire"));
      Save (Home & "/.config/alire/settings.toml",
            "[index]" & LF & "auto_update = 0" & LF & "auto_update_asked = true" & LF &
            "[toolchain]" & LF & "assistant = false" & LF & "[toolchain.external]" & LF &
            "gnat = false" & LF & "gprbuild = false" & LF & "[toolchain.use]" & LF &
            "gnat = ""gnat_native=15.2.1""" & LF & "gprbuild = ""gprbuild=25.0.1""" & LF &
            "[update]" & LF & "manually_only = false" & LF);
   end Runtime;
begin
   Require (Output > 2 and then Protect (Output, 2, 1) = 0, "cannot protect image stream");
   Redirect_Output (2);
   Prepare;
   Require (not D.Exists ("/dev/kvm") and then Arg (1) /= "" and then
            Capture ("git", [U ("-C"), U (Owner)] & Words ("rev-parse HEAD")) = Revision, "wrong Summary revision");
   Copy (Arg (1) & "/candidate.patch", "/tmp/candidate.patch");
   Check ("/tmp/candidate.patch", Patch);
   for Name of Split ("usr/bin usr/lib/x86_64-linux-gnu usr/lib64 dev sys proc tmp etc run work/subject") loop
      D.Create_Path (Image & "/" & Name);
   end loop;
   Driver;
   D.Set_Directory (Image);
   for Name of Split ("bin lib lib64") loop
      Run ("ln", Words ("-s usr/" & Name & " " & Name));
   end loop;
   Subjects;
   Copy (Helper ("summary_guest"), "init");
   Copy (Helper ("summary_guest"), "usr/bin/verify");
   Runtime;
   Run ("find", Words (". -print0"), "/tmp/paths");
   Input ("/tmp/paths");
   Redirect_Output (Output);
   Pipe ("cpio", Words ("--quiet -o -0 -H newc"), "gzip", [U ("-1")]);
end Summary_Image;
