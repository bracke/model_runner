with Ada.Environment_Variables;
with Ada.Text_IO; use Ada.Text_IO;
with Ada.Exceptions;
with GNAT.OS_Lib;
with Binary_Files; use Binary_Files;
with Driver_Support; use Driver_Support;

procedure Summary_Guest is
   package Env renames Ada.Environment_Variables;
   Target : constant String := "src/ada_quality_summary-criteria.adb";
   Candidate : constant String := "b5f9214264e0d2db8ab219b50866e06b157d8e6c70ffca84dbbfab1a132c70be";
   Record_Path : constant String := ".model_runner/verification/VER-000001.rec";
   procedure Verify is
   begin
      Require (D.Current_Directory = "/work/subject" and then Capture ("id", [U ("-u")]) = "1000",
               "unprivileged guest required");
      Run ("bwrap", Words ("--unshare-all --ro-bind / / -- /usr/bin/true"));
      Put_Line ("Guest confinement probe passed");
      Run ("alr", Words ("-n update"), "/dev/null");
      Run ("alr", Words ("-n exec -- gnatls --version"));
      Save ("/tmp/probe.c", "int main(void) {return 0;}" & ASCII.LF);
      Run ("alr", Words ("-n exec -- gcc /tmp/probe.c -o /tmp/probe -static-libgcc -lrt -lpthread -ldl -lm"));
      Run ("/tmp/probe", []);
      if Status ("verify_candidate", []) /= 0 then
         Run ("find", Words (".model_runner/results -name *.rec -exec tail -c 6000 {} ;"));
         raise Program_Error with "verification failed";
      end if;
      Require (GNAT.OS_Lib.Is_Executable_File ("bin/ada-quality-summary") and then
               Capture ("sha256sum", [U (Target)]) (1 .. 64) = Candidate, "wrong target");
      Run ("sha256sum", [U (Record_Path)]);
      Put_Line ("BEGIN_NATIVE_RECEIPT");
      Flush;
      Run ("base64", [U (Record_Path)]);
      Put_Line ("END_NATIVE_RECEIPT");
   end Verify;
begin
   if GNAT.OS_Lib.Pid_To_Integer (GNAT.OS_Lib.Current_Process_Id) /= 1 then
      Verify;
      return;
   end if;
   Require (D.Exists ("/usr/bin/verify") and D.Exists ("/work/subject"), "guest image required");
   Env.Set ("PATH", "/usr/bin:/bin");
   begin
      Run ("mount", Words ("-t proc proc /proc"));
      Run ("mount", Words ("-t sysfs sysfs /sys"));
      Run ("mount", Words ("-t devtmpfs devtmpfs /dev"));
      D.Create_Path ("/dev/pts");
      Run ("mount", Words ("-t devpts devpts /dev/pts"));
      Run ("mount", Words ("-t tmpfs -o size=256M tmpfs /tmp"));
      Run ("chmod", Words ("1777 /tmp"));
      Run ("chown", Words ("-R 1000:1000 /work"));
      D.Set_Directory ("/work/subject");
      Env.Set ("HOME", "/work/subject/obj/home");
      Run ("setpriv", Words ("--reuid=1000 --regid=1000 --clear-groups /usr/bin/verify"));
      Put_Line ("PHASE12_NATIVE_BUILD_PASSED");
   exception
      when E : others => Put_Line (Ada.Exceptions.Exception_Message (E));
   end;
   Flush;
   Run ("poweroff", [U ("-f")]);
end Summary_Guest;
