with Ada.Strings.Fixed;
with Ada.Environment_Variables;
with Binary_Files; use Binary_Files;
with Driver_Support; use Driver_Support;

--  Render to a new directory only. A reviewer can compare it against the
--  current units without installing anything or interacting with systemd.
procedure Serial_Schedule is
   use type US.Unbounded_String;
   LF : constant Character := ASCII.LF;
   Q : constant String := "quality-manager-";
   Root : constant String := Arg (1);
   Output : constant String := Arg (2);
   Resources : constant String :=
     Arg (3, Ada.Environment_Variables.Value ("PHASE12_SOURCE", "") & "/tools/automatic_integration");
   Stages : Strings.Vector;
   Paths, Contents : Strings.Vector;
   Earlier, Automatic, Settlement : Text;
   Driver : constant String := Q & "automatic.service";
   Retry : constant String := Q & "retry@.timer";
   Lock : constant String := "%t/quality-manager-coordinator.lock ";
   Matches : Natural := 0;
   function Index (S, Pattern : String) return Natural is (Ada.Strings.Fixed.Index (S, Pattern));
   function Rewrite (S, Old, New_Value : String) return String is
      Start : constant Natural := Index (S, Old);
   begin
      return (if Start = 0 then S else S (S'First .. Start - 1) & New_Value & S (Start + Old'Length .. S'Last));
   end Rewrite;
   procedure Add (Name, Data : String) is
   begin
      Paths.Append (Name);
      Contents.Append (Data);
   end Add;
   procedure Dispatch (Input : String) is
      Line : constant String := Rewrite (Input, " --parallel ", " --dispatch ");
   begin
      if Index (Line, "OnSuccess=") = 1 or else
        (Index (Line, "ExecStartPost=") = 1 and then Index (Line, " --drain ") > 0)
      then
         return;
      end if;
      US.Append (Automatic, Line & LF);
      if Index (Line, "ExecStart=/usr/bin/flock ") = 1 and then Index (Line, Lock) > 0
        and then Index (Line, " --dispatch ") > 0
      then
         Matches := Matches + 1;
         Settlement := U (Rewrite (Rewrite (Line, "ExecStart=", "ExecStartPre="), " --dispatch ", " --settle "));
      end if;
   end Dispatch;
begin
   Require (Ada.Environment_Variables.Value ("PHASE12_SOURCE", "") /= "" and then
            Root /= "" and then Index (Output, "/tmp/") = 1 and then not D.Exists (Output),
            "usage inside phase12-run: serial_schedule INPUT NEW_OUTPUT [RESOURCES]");
   for Stage of Split ("prepare automatic") loop
      Stages.Append (Q & Stage);
   end loop;
   Stages.Append ("improve-coverage-candidate");
   Stages.Append ("improve-coverage-verify");
   Stages.Append (Q & "audit-release");
   for Project of Split ("ada_quality ada_quality_summary improve model_runner quality_manager") loop
      Stages.Append (Q & "low-risk-" & Project);
   end loop;
   for Stage of Split ("audit-plan audit-publish audit-execute audit-measure audit-qualify integration " &
                        "repair-publish repair-execute repair-check") loop
      Stages.Append (Q & Stage);
   end loop;
   for Stage of Stages loop
      declare
         Unit : constant String := Stage & ".service";
         Path : constant String := Root & "/" & Unit;
         Config : Text := U ("[Unit]" & LF);
      begin
         Require (D.Exists (Path), "missing " & Unit);
         if Index (Stage, "improve-coverage-") = 1 then
            Add (Unit, Rewrite (Str (Load (Path)), "Before=" & Driver & LF, "After=" & Driver & LF));
         end if;
         if US.Length (Earlier) > 0 then
            US.Append (Config, "After=" & Earlier & LF);
            US.Append (Earlier, ' ');
         end if;
         if Unit /= Driver then
            for Item of Split ("intent.json request.json grant") loop
               US.Append (Config, "ConditionPathExists=!%h/.local/share/quality-manager/state/supervision/"
                          & Item & LF);
            end loop;
         end if;
         Add (Unit & ".d/99-serial.conf", Str (Config));
         US.Append (Earlier, Unit);
      end;
   end loop;
   Add (Q & "prepare.service.d/80-workspace.conf", "[Service]" & LF &
        "ExecStartPre=/usr/bin/flock --shared --timeout 1800 %h/Projekte/Ada/model_runner/tools/phase12-run " &
        "/usr/bin/true" & LF);
   Lines (Root & "/" & Driver, Dispatch'Access);
   Require (Matches = 1, "expected one locked assessment dispatch");
   Add (Driver, Str (Automatic));
   Add (Q & "prepare.service.d/98-settlement.conf",
        "[Service]" & LF & "TimeoutStartSec=6h15min" & LF & Str (Settlement) & LF);
   Add (Driver & ".d/70-repair-handoff.conf", Str (Load (Resources & "/quality-manager-repair-handoff.conf")));
   declare
      Data : constant String := Str (Load (Root & "/" & Retry));
      Target : constant String := "Unit=quality-manager-cycle.service" & LF;
      Units : constant String := Str (Earlier);
   begin
      Require (Index (Data, "Unit=%i.service" & LF) > 0 or else Index (Data, Target) > 0, "unrecognized retry target");
      Add (Retry, Rewrite (Data, "Unit=%i.service" & LF, Target));
      Add (Q & "pass.service", "[Unit]" & LF & "Description=Wait for all ordered quality stages" & LF &
           "Wants=" & Units & LF & "After=" & Units & LF & "[Service]" & LF & "Type=oneshot" & LF &
           "ExecStart=/usr/bin/true" & LF);
      Add (Q & "cycle.service", "[Unit]" & LF & "Description=Run one serial quality cycle" & LF &
           "After=" & Units & LF & "ConditionPathExists=%h/.config/quality-manager/automatic/enabled" & LF & LF &
           "[Service]" & LF & "Type=oneshot" & LF & "TimeoutStartSec=infinity" & LF &
           "ExecStart=/usr/bin/systemctl --user start quality-manager-pass.service" & LF);
      Add (Q & "cycle.timer", "[Unit]" & LF &
           "Description=Schedule the next quality cycle after the preceding cycle finishes" & LF & LF &
           "[Timer]" & LF & "OnActiveSec=15s" & LF & "OnUnitInactiveSec=5min" & LF & "AccuracySec=5s" & LF & LF &
           "[Install]" & LF & "WantedBy=timers.target" & LF);
   end;
   D.Create_Directory (Output, "mode=700");
   for I in 1 .. Paths.Last_Index loop
      declare
         Path : constant String := Output & "/" & Paths.Element (I);
      begin
         D.Create_Path (D.Containing_Directory (Path));
         Save (Path, Contents.Element (I));
      end;
   end loop;
end Serial_Schedule;
