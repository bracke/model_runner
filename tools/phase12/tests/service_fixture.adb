with Ada.Text_IO; use Ada.Text_IO;
with Ada.Command_Line;
with Driver_Support; use Driver_Support;

procedure Service_Fixture is
   Name : constant String := D.Simple_Name (Ada.Command_Line.Command_Name);
begin
   if Name = "journalctl" then
      Put_Line ("unit: first");
      Put_Line ("systemd[4]: Started test");
      Put_Line ("unit: second");
      Put_Line ("unit: Consumed time");
   elsif Arg (2) = "list-jobs" then
      Put_Line ("1 quality-manager-automatic.service start running");
      Put_Line ("2 improve-coverage-verify.service start waiting");
      Put_Line ("3 unrelated.service start waiting");
   elsif Arg (2) = "list-timers" then
      Put_Line ("quality-manager-cycle.timer");
   else
      Put_Line ("ActiveState=active");
      Put_Line ("Result=success");
   end if;
end Service_Fixture;
