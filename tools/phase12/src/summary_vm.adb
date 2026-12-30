with Ada.Text_IO;
with Driver_Support; use Driver_Support;
with Pipelines;

procedure Summary_VM is
   use type D.File_Size;
   Count : Natural := 0;
   procedure Report (Line : String) is
      Clean : constant String := (if Ends (Line, "" & ASCII.CR) then Line (Line'First .. Line'Last - 1) else Line);
   begin
      Ada.Text_IO.Put_Line (Clean);
      if Clean = "PHASE12_NATIVE_BUILD_PASSED" then
         Count := Count + 1;
      end if;
   end Report;
begin
   Require (D.Current_Directory = "/tmp" and then D.Exists ("/kernel") and then D.Exists ("/dev/kvm")
            and then Capture ("stat", Words ("-f -c %T /tmp")) = "tmpfs", "isolated VM launcher required");
   Run ("head", Words ("-c 1006632961"), "initrd");
   Require (D.Size ("initrd") in 1 .. 1_006_632_960, "invalid image size");
   Pipelines.Input ("/dev/null");
   Run ("prlimit", Words ("--fsize=65536 -- timeout -k 5 1800 qemu-system-x86_64 -no-reboot -nodefaults " &
        "-display none -nic none -serial stdio -accel kvm -cpu host -m 4096 -smp 4 -kernel /kernel " &
        "-initrd initrd -append") & U ("console=ttyS0 quiet rootfstype=ramfs panic=-1 rdinit=/init"), "report");
   Require (D.Size ("report") < 65_536, "oversize serial report");
   Lines ("report", Report'Access);
   Require (Count = 1, "expected exactly one native pass");
end Summary_VM;
