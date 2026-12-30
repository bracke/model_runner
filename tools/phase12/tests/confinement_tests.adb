with Ada.Command_Line;
with Ada.Environment_Variables;
with Ada.Text_IO;
with Ada.Strings.Fixed;
with Binary_Files; use Binary_Files;
with Driver_Support; use Driver_Support;
with GNAT.OS_Lib;
with GNAT.Regpat;

procedure Confinement_Tests is
   package OS renames GNAT.OS_Lib;
   use type D.File_Size;
   Base : constant String := D.Current_Directory;
   Tools : constant String := D.Containing_Directory (D.Full_Name (Ada.Command_Line.Command_Name));
   Guest : constant String := Temp;
   Root : constant String := Guest & "/root";
   Kernel : constant String := "/boot/vmlinuz-" & Capture ("uname", [U ("-r")]);
   Lib : constant String := "/usr/lib/x86_64-linux-gnu";
   GCC : constant String := "/usr/lib/gcc/x86_64-linux-gnu/13";
   Front : constant String := "/usr/libexec/gcc/x86_64-linux-gnu/13";
   Coverage : constant Boolean := Arg (1) = "--coverage";
   function Dup2 (Old, New_FD : Integer) return Integer with Import, Convention => C, External_Name => "dup2";
   procedure Input (Name : String) is
      FD : constant OS.File_Descriptor := OS.Open_Read (Name, OS.Binary);
   begin
      Require (Dup2 (Integer (FD), 0) = 0, "redirect input");
      OS.Close (FD);
   end Input;

   procedure Install (Name : String) is
   begin
      Run ("cp", [U ("-aL"), U ("--parents"), U (Name), U (Root)]);
   end Install;

   procedure Dependencies (Name : String) is
      procedure Scan (Line : String) is
         Pos : constant Natural := Ada.Strings.Fixed.Index (Line, "=> /");
      begin
         if Pos > 0 then
            Install (Split (Line (Pos + 3 .. Line'Last)).First_Element);
         end if;
      end Scan;
   begin
      if Status ("ldd", [U (Name)], Guest & "/libraries", True) = 0 then
         Lines (Guest & "/libraries", Scan'Access);
      end if;
   end Dependencies;

   procedure Image is
   begin
      for Path of Split ("usr/bin usr/lib/x86_64-linux-gnu usr/lib64 usr/share/git-core dev sys proc tmp etc run " &
                         "work/tests/bin work/tests/obj work/bin home/test") loop
         D.Create_Path (Root & "/" & Path);
      end loop;
      D.Set_Directory (Root);
      for Name of Split ("bin lib lib64") loop
         Run ("ln", Words ("-s usr/" & Name & " " & Name));
      end loop;
      for Name of Split ("tests qualification_authority_probe") loop
         Run ("cp", [U (Base & "/bin/" & Name), U ("work/tests/bin/")]);
      end loop;
      Run ("cp", [U (Base & "/../bin/model_runner"), U ("work/bin/")]);
      Run ("cp", [U ("-r"), U (Base & "/../resources/."), U ("work/resources/")]);
      Run ("cp", Words ("/usr/bin/busybox bin/"));
      for Name of Split ("sh mount mkdir chown chmod grep cat tail head ls poweroff id rm sleep pwd env") loop
         Run ("ln", Words ("-s busybox bin/" & Name));
      end loop;
      for Name of Split ("test true touch echo git bwrap setpriv as ld") loop
         Run ("cp", Words ("-L /usr/bin/" & Name & " bin/"));
      end loop;
      Run ("ln", Words ("-s git bin/git-upload-pack"));
      Run ("cp", Words ("-r /usr/share/git-core/templates usr/share/git-core/"));
      for Name of Split ("gcc gnatmake gnatbind gnatlink") loop
         Run ("cp", Words ("-L /usr/bin/" & Name & "-13 bin/" & Name));
         Run ("ln", Words ("-s " & Name & " bin/x86_64-linux-gnu-" & Name & "-13"));
         Run ("ln", Words ("-s " & Name & " bin/" & Name & "-13"));
      end loop;
      for Name of Split ("gnat1 collect2 liblto_plugin.so") loop
         Install (Front & "/" & Name);
         Dependencies (Front & "/" & Name);
      end loop;
      for Pattern of Split ("ada* crt*.o libgcc*") loop
         declare
            procedure Include (Item : D.Directory_Entry_Type) is
            begin
               Install (D.Full_Name (Item));
            end Include;
         begin
            D.Search (GCC, Pattern, [others => True], Include'Access);
         end;
      end loop;
      for Name of Names (Lib, "*crt*.o") loop
         Install (Name);
      end loop;
      for Name of Split ("libc.so libc_nonshared.a libm.so libpthread.a libdl.a librt.a libgnat-13.so libgcc_s.so.1 " &
                         "ld-linux-x86-64.so.2 libmvec.so.1 libm.so.6") loop
         Install (Lib & "/" & Name);
      end loop;
      Run ("cp", Words ("-L /lib64/ld-linux-x86-64.so.2 lib64/"));
      Run ("cp", [U (Tools & "/guest_init"), U ("init")]);
      Run ("cp", [U (Tools & "/guest_cases"), U ("cases")]);
      for Path of Names ("usr/bin", "*") loop
         Dependencies (Path);
      end loop;
      for Path of Split ("init cases work/tests/bin/tests work/tests/bin/qualification_authority_probe " &
                         "work/bin/model_runner") loop
         Dependencies ("./" & Path);
      end loop;
      Save ("etc/passwd", "root:x:0:0::/:/bin/sh" & ASCII.LF & "test:x:1000:1000::/home/test:/bin/sh" & ASCII.LF);
      Save ("etc/group", "root:x:0:" & ASCII.LF & "test:x:1000:" & ASCII.LF);
      Save ("phase12-confinement-image", "");
      if Coverage then
         Save ("export-coverage", "");
      end if;
      Run ("find", Words (". -print0"), Guest & "/paths");
      Input (Guest & "/paths");
      Run ("cpio", Words ("--quiet -o -0 -H newc"), Guest & "/initramfs");
      Input ("/dev/null");
      D.Set_Directory (Guest);
   end Image;

   procedure Import_Counters (Encoded : Text) is
      Members : Strings.Vector;
      Total : Natural := 0;
      procedure Inspect (Line : String) is
         Fields : constant Strings.Vector := Split (Line);
      begin
         Require (Line (Line'First) = '-' and then Fields.Last_Index = 6 and then
                  GNAT.Regpat.Match ("^model_runner[-_a-zA-Z0-9.]*[.]gcda$", Fields.Last_Element) and then
                  not Members.Contains (Fields.Last_Element), "unexpected guest member");
         Require (Natural'Value (Fields.Element (3)) > 0, "empty counter");
         Total := Total + Natural'Value (Fields.Element (3));
         Require (Total <= 32 * 1024 * 1024, "guest counters exceed limit");
         Members.Append (Fields.Last_Element);
      end Inspect;
   begin
      Save ("encoded", Encoded);
      Run ("base64", Words ("-d encoded"), "counters.gz");
      Run ("prlimit", Words ("--fsize=37748736 -- gzip -dc counters.gz"), "counters.tar");
      Run ("tar", Words ("-tvf counters.tar"), "counter-list");
      Lines ("counter-list", Inspect'Access);
      Require (not Members.Is_Empty, "no counters");
      D.Create_Directory ("verified");
      for Name of Members loop
         Run ("tar", [U ("-xOf"), U ("counters.tar"), U ("--"), U (Name)], "verified/" & Name);
         Require (D.Size ("verified/" & Name) > 0, "empty counter");
      end loop;
      D.Rename ("verified", Guest & "-counters");
      Ada.Text_IO.Put_Line (Guest & "-counters");
   end Import_Counters;
   procedure Check_Import is
      Name : constant String := "model_runner-test.gcda";
      procedure Refuse (Params : Args) is
         Failed : Boolean := False;
      begin
         Run ("tar", Words ("-czf sample.tar.gz") & Params);
         Run ("base64", [U ("sample.tar.gz")], "sample");
         begin
            Import_Counters (Load ("sample"));
         exception
            when Program_Error => Failed := True;
         end;
         Require (Failed and then not D.Exists (Guest & "-counters"), "invalid guest counter accepted");
      end Refuse;
   begin
      D.Set_Directory (Guest);
      Save (Name, "test");
      Save ("other", "unexpected");
      Save ("model_runner-empty.gcda", "");
      Run ("ln", [U ("-s"), U (Name), U ("model_runner-link.gcda")]);
      Refuse ([U ("other")]);
      Refuse ([U ("model_runner-link.gcda")]);
      Refuse ([U ("model_runner-empty.gcda")]);
      Refuse ([U (Name), U (Name)]);
      Run ("tar", Words ("-czf sample.tar.gz") & U (Name));
      Run ("base64", [U ("sample.tar.gz")], "sample");
      Import_Counters (Load ("sample"));
      Require (Str (Load (Guest & "-counters/" & Name)) = "test", "guest counter changed");
      Ada.Text_IO.Put_Line ("Guest counter checks passed");
   end Check_Import;
   Encoding, Passed, Received : Boolean := False;
   Encoded : Text;
   procedure Parse (Line : String) is
      S : constant String := (if Ends (Line, "" & ASCII.CR) then Line (Line'First .. Line'Last - 1) else Line);
   begin
      if S = "BEGIN_COUNTERS" then
         Require (Coverage and then not Received and then not Passed, "unexpected counter stream");
         Received := True;
         Encoding := True;
      elsif S = "END_COUNTERS" then
         Require (Encoding, "unexpected counter terminator");
         Encoding := False;
      elsif Encoding then
         US.Append (Encoded, S);
      elsif S = "PHASE12_CONFINEMENT_PASSED" then
         Require (not Passed and then Received = Coverage, "unexpected success marker");
         Passed := True;
      end if;
   end Parse;
begin
   Require (Ada.Environment_Variables.Value ("PHASE12_SOURCE", "") /= "" and then
            Ada.Strings.Fixed.Index (Base, "/tmp/") = 1 and then Capture ("stat", Words ("-f -c %T /tmp")) = "tmpfs"
            and then Ada.Command_Line.Argument_Count = Boolean'Pos (Coverage or Arg (1) = "--check-import"),
            "expected staged tests");
   if Arg (1) = "--check-import" then
      Check_Import;
      return;
   end if;
   Image;
   Run ("prlimit", Words ("--fsize=4194304 -- timeout -k 5 1200 qemu-system-x86_64 -no-reboot -nodefaults " &
        "-display none -nic none -serial stdio -accel tcg -cpu max -m 2200 -smp 2 -kernel") & U (Kernel) &
        Words ("-initrd initramfs -append") & U ("console=ttyS0 quiet panic=-1 rdinit=/init"), "report");
   Lines ("report", Parse'Access);
   Require (Passed and not Encoding, "confinement test failed");
   if Coverage then
      Import_Counters (Encoded);
   end if;
   Ada.Text_IO.Put_Line ("PHASE12_CONFINEMENT_PASSED");
end Confinement_Tests;
