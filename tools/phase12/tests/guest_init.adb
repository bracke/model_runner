with Ada.Environment_Variables;
with Ada.Text_IO;
with Driver_Support; use Driver_Support;
with GNAT.OS_Lib;

--  PID 1 in the disposable test image only. No host filesystems are shared.
procedure Guest_Init is
   package Env renames Ada.Environment_Variables;
begin
   Require (GNAT.OS_Lib.Pid_To_Integer (GNAT.OS_Lib.Current_Process_Id) = 1
            and then D.Exists ("/phase12-confinement-image") and then D.Exists ("/cases"),
            "requires the disposable guest");
   Env.Set ("PATH", "/usr/bin:/bin");
   begin
      Run ("mount", Words ("-t proc proc /proc"));
      Run ("mount", Words ("-t sysfs sysfs /sys"));
      Run ("mount", Words ("-t devtmpfs devtmpfs /dev"));
      D.Create_Path ("/dev/pts");
      Run ("mount", Words ("-t devpts devpts /dev/pts"));
      Run ("mount", Words ("-t tmpfs -o size=700M tmpfs /tmp"));
      Run ("chmod", Words ("1777 /tmp"));
      Run ("chown", Words ("-R 1000:1000 /work /home/test"));
      Env.Set ("HOME", "/home/test");
      Env.Set ("TMPDIR", "/tmp");
      Env.Set ("XDG_CACHE_HOME", "/home/test/cache");
      Env.Set ("GCOV_PREFIX", "/tmp/guest");
      Env.Set ("GCOV_PREFIX_STRIP", "5");
      D.Set_Directory ("/work/tests");
      Run ("/usr/bin/setpriv", Words ("--reuid=1000 --regid=1000 --clear-groups /cases"));
      if D.Exists ("/export-coverage") then
         D.Set_Directory ("/tmp/guest");
         declare
            Items : constant Strings.Vector := Names (".", "model_runner*.gcda");
         begin
            Require (not Items.Is_Empty, "no guest counters");
            Run ("busybox", Words ("tar -czf /tmp/counters.tar.gz") &
                 Args'[for I in 1 .. Items.Last_Index => U (D.Simple_Name (Items (I)))]);
            Ada.Text_IO.Put_Line ("BEGIN_COUNTERS");
            Ada.Text_IO.Flush;
            Run ("busybox", Words ("base64 /tmp/counters.tar.gz"));
            Ada.Text_IO.Put_Line ("END_COUNTERS");
         end;
      end if;
      Ada.Text_IO.Put_Line ("PHASE12_CONFINEMENT_PASSED");
   exception
      when others => Ada.Text_IO.Put_Line ("PHASE12_CONFINEMENT_FAILED");
   end;
   Ada.Text_IO.Flush;
   Run ("poweroff", [U ("-f")]);
end Guest_Init;
