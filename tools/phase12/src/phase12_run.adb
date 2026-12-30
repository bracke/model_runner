with Ada.Exceptions;
with Ada.Command_Line;
with Ada.Environment_Variables;
with Ada.Text_IO;
with Driver_Support; use Driver_Support;
with GNAT.OS_Lib;
with GNAT.Regpat;

with Pipelines;
procedure Phase12_Run is
   package CLI renames Ada.Command_Line;
   package Env renames Ada.Environment_Variables;
   package OS renames GNAT.OS_Lib;
   Home : constant String := Env.Value ("HOME");
   Data : constant String := Env.Value ("XDG_DATA_HOME", Home & "/.local/share") & "/alire";
   Settings : constant String := Env.Value ("ALIRE_SETTINGS_DIR",
                                           Env.Value ("XDG_CONFIG_HOME", Home & "/.config") & "/alire");
   Render : constant String := Env.Value ("PHASE12_RENDER_DEVICE", "");
   Root : constant String := D.Current_Directory;
   Lock_File : constant String :=
     (if D.Exists (Root & "/tools/phase12-run") then Root & "/tools/phase12-run"
      else Root & "/tools/phase12/bin/phase12_run");
   function Flock (FD, Operation : Integer) return Integer with Import, Convention => C, External_Name => "flock";
   Guest : constant Boolean := Arg (1) = "--offline-guest";
   Lock : OS.File_Descriptor;
   Available : Boolean := False;
   procedure Memory (Line : String) is
   begin
      if GNAT.Regpat.Match ("^MemAvailable:", Line) then
         Available := Long_Long_Integer'Value (Split (Line).Element (2)) >= 12 * 1024 * 1024;
      end if;
   end Memory;

   function Command (First : Positive) return Args is
   begin
      Require (First <= CLI.Argument_Count, "expected a command");
      return Result : Args (1 .. CLI.Argument_Count - First + 1) do
         for I in Result'Range loop
            Result (I) := U (Arg (First + I - 1));
         end loop;
      end return;
   end Command;

   procedure Start (Name : String; Params : Args) is
      Code : constant Integer := Status (Name, Params);
   begin
      CLI.Set_Exit_Status (if Code in 0 .. 255 then CLI.Exit_Status (Code) else CLI.Failure);
   end Start;

   procedure Inside is
      Local : constant String := "/tmp/alire-settings";
   begin
      Require (Root = "/tmp" and then Capture ("stat", Words ("-f -c %T /tmp")) = "tmpfs" and then
               Status ("mountpoint", Words ("-q /tmp")) = 0 and then Env.Value ("PHASE12_SOURCE", "") /= ""
               and then Status ("test", [U ("!"), U ("-w"), U (Env.Value ("PHASE12_SOURCE"))]) = 0,
               "requires private tmpfs and read-only checkout");
      Env.Set ("XDG_RUNTIME_DIR", "/tmp/runtime");
      Env.Set ("XDG_CACHE_HOME", "/tmp/phase12-cache");
      D.Create_Directory ("/tmp/runtime", "mode=700");
      D.Create_Directory ("/tmp/phase12-cache", "mode=700");
      if D.Exists (Settings & "/settings.toml") then
         Env.Set ("ALIRE_SETTINGS_DIR", Local);
         D.Create_Path (Local);
         Run ("chmod", Words ("700 " & Local));
         D.Copy_File (Settings & "/settings.toml", Local & "/settings.toml");
         Run ("ln", [U ("-s"), U (Settings & "/indexes"), U (Local & "/indexes")]);
      end if;
      Require (CLI.Argument_Count >= 2, "missing command");
      Start (Arg (2), [for I in 3 .. CLI.Argument_Count => U (Arg (I))]);
   end Inside;
begin
   if Arg (1) = "--private-child" then
      Inside;
      return;
   end if;
   Require (CLI.Argument_Count > 0, "usage: phase12_run COMMAND [ARG ...]");
   if Guest then
      Require (Render = "" and then Status ("test", Words ("-c /dev/kvm")) = 0 and then
               not OS.Is_Symbolic_Link ("/dev/kvm") and then Status ("test", Words ("-w /dev/kvm")) = 0,
               "offline guest requires KVM and no render device");
      Require (CLI.Argument_Count = 2 and then OS.Is_Directory (Arg (2)), "expected one receipt directory");
   end if;
   Require (D.Exists (Root & "/model_runner.gpr") and then D.Exists (Lock_File),
            "launch at the Model Runner checkout root");
   Lock := OS.Open_Read (Lock_File, OS.Binary);
   Require (Integer (Lock) >= 0 and then Flock (Integer (Lock), 6) = 0, "Another Phase 12 run is active");
   Lines ("/proc/meminfo", Memory'Access);
   Require (Available, "Phase 12 requires at least 12 GiB available memory");
   if Render /= "" then
      Require (GNAT.Regpat.Match ("^/dev/dri/renderD[0-9][0-9][0-9]$", Render)
               and then Status ("test", [U ("-c"), U (Render)]) = 0
               and then Status ("test", [U ("!"), U ("-L"), U (Render)]) = 0, "invalid render device");
   end if;
   declare
      Prefix : constant Args := Words ("--die-with-parent --unshare-pid --ro-bind / / --proc /proc --dev /dev") &
        (if Guest then Words ("--unshare-net --size 5368709120") else Words ("--size 6442450944")) &
        Words ("--tmpfs /tmp");
      Device : constant Args := (if Render = "" then [] else [U ("--dev-bind"), U (Render), U (Render)]);
      Params : constant Args := Prefix & Device & U ("--ro-bind-try") & U (Data) &
        Words ("/tmp/alire-settings/cache --setenv TMPDIR /tmp --setenv TMP /tmp --setenv TEMP /tmp " &
               "--setenv PHASE12_SOURCE") & U (Root) & Words ("--chdir /tmp --") &
        U (Locate (CLI.Command_Name)) & U ("--private-child") &
        (if Guest then Args'[U (Root & "/tools/phase12/bin/summary_image"),
                             U (Capture ("realpath", [U ("-e"), U (Arg (2))]))]
         else Command (1));
   begin
      if Guest then
         declare
            Kernel : constant String := "/boot/vmlinuz-" & Capture ("uname", [U ("-r")]);
            Vm : constant Args := Words ("--die-with-parent --unshare-pid --unshare-net --new-session " &
              "--ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/lib /lib --symlink usr/lib64 /lib64 " &
              "--ro-bind") & U (Kernel) & Words ("/kernel --ro-bind") & U (Root & "/tools/phase12/bin/summary_vm") &
              Words ("/vm --proc /proc --dev /dev --dev-bind /dev/kvm /dev/kvm --size 1073741824 --tmpfs /tmp " &
                     "--chdir /tmp --clearenv --setenv PATH /usr/bin -- /vm");
         begin
            Pipelines.Pipe ("/usr/bin/bwrap", Params, "/usr/bin/bwrap", Vm);
         end;
      else
         Start ("/usr/bin/bwrap", Params);
      end if;
   end;
   OS.Close (Lock);
exception
   when E : others =>
      Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, Ada.Exceptions.Exception_Message (E));
      CLI.Set_Exit_Status (CLI.Failure);
end Phase12_Run;
