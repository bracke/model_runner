with Ada.Strings.Fixed;
with Ada.Environment_Variables;
with Binary_Files; use Binary_Files;
with Driver_Support; use Driver_Support;

with GNAT.OS_Lib;
with GNAT.Regpat;
with Ada.Command_Line;
procedure Serial_Schedule is
   use type US.Unbounded_String;
   LF : constant Character := ASCII.LF;
   Q : constant String := "quality-manager-";
   Adapters_Only : constant Boolean := Arg (2) = "--adapters-only";
   Install : constant Boolean := Adapters_Only or else Arg (2) in "" | "--install";
   Home : constant String := Ada.Environment_Variables.Value ("HOME");
   Root : constant String := D.Full_Name (Arg (1));
   Live : constant Boolean := Root = Home & "/.config/systemd/user";
   Output : constant String := Arg (2);
   Resources : constant String :=
     Arg (3, Ada.Environment_Variables.Value ("PHASE12_SOURCE", D.Current_Directory) & "/tools/automatic_integration");
   Adapter : constant String := Arg (4, Helper ("../adapter/bin/repair_build"));
   Store : constant String := Home & "/.local/lib/quality-manager/automatic";
   Launcher : constant String :=
     (if D.Exists (Resources & "/../phase12-run") then "phase12-run" else "phase12/bin/phase12_run");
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
   procedure Safe (Path : String) is
   begin
      Require (not GNAT.OS_Lib.Is_Symbolic_Link (Path) and then
               Capture ("realpath", [U ("-m"), U (Path)]) = Path, "unexpected link at " & Path);
   end Safe;

   procedure Install_Adapter is
      Hash : constant String := Capture ("sha256sum", [U (Adapter)]) (1 .. 16);
      Name : constant String := "repair-tools-" & Hash;
      Dir : constant String := Store & "/" & Name;
      Exe : constant String := Dir & "/alr";
      Prefix : constant String := "/usr/bin/env ""PATH=%h/.local/lib/quality-manager/automatic/repair-tools-";
      Suffix : constant String := ":${PATH}"" ";
      Wrapper : constant String := Prefix & Hash & Suffix;
      Data : Text;
      Count, Wrapped : Natural;
      procedure Transform (Line : String) is
         Pos : constant Natural := Index (Line, Lock);
      begin
         if Index (Line, "ExecStart=") = 1 and then Index (Line, " --execute-approved ") > 0 then
            Require (Pos > 0, "missing coordinator lock");
            Count := Count + 1;
            declare
               First : constant Positive := Pos + Lock'Length;
               Start : Positive := First;
            begin
               if Index (Line, Prefix) = First then
                  Start := First + Prefix'Length + 16 + Suffix'Length;
                  Require (GNAT.Regpat.Match ("^[0-9a-f]{16}$",
                           Line (First + Prefix'Length .. First + Prefix'Length + 15)) and then
                           Line (Start - Suffix'Length .. Start - 1) = Suffix, "invalid previous adapter");
               end if;
               US.Append (Data, Line (Line'First .. First - 1) & Wrapper & Line (Start .. Line'Last) & LF);
            end;
         elsif Index (Line, Prefix) > 0 then
            --  The measurement and qualification steps already have scoped PATH entries.
            declare
               First : constant Positive := Index (Line, Prefix);
               Start : constant Positive := First + Prefix'Length;
               Tail : constant Positive := Start + 16 + Suffix'Length;
            begin
               Require (Tail <= Line'Last and then
                        GNAT.Regpat.Match ("^[0-9a-f]{16}$", Line (Start .. Start + 15)) and then
                        Line (Start + 16 .. Tail - 1) = Suffix and then
                        Index (Line (Tail .. Line'Last), Prefix) = 0, "invalid qualification adapter");
               US.Append (Data, Line (Line'First .. First - 1) & Wrapper & Line (Tail .. Line'Last) & LF);
               Wrapped := Wrapped + 1;
            end;
         else
            US.Append (Data, Line & LF);
         end if;
      end Transform;
   begin
      for Stage of Stages loop
         if Index (Stage, Q & "low-risk-") = 1 then
            for Measure in Boolean loop
               declare
                  Unit : constant String := Stage & (if Measure then "-measure.service" else ".service");
                  Path : constant String := Root & "/" & Unit;
               begin
                  if not Measure or else Adapters_Only or else D.Exists (Path) then
                     Safe (Path);
                     Count := 0;
                     Wrapped := 0;
                     Data := US.Null_Unbounded_String;
                     Lines (Path, Transform'Access);
                     Require (Count = Boolean'Pos (not Measure), "unexpected executor count in " & Unit);
                     Require (not Adapters_Only or else Wrapped = (if Measure then 1 else 2),
                              "unexpected qualifier count in " & Unit);
                     Add (Unit, Str (Data));
                  end if;
               end;
            end loop;
         end if;
      end loop;
      Safe (Dir);
      Safe (Exe);
      D.Create_Path (Dir, "mode=700");
      if not D.Exists (Exe) then
         Run ("install", [U ("-m500"), U (Adapter), U (Exe)]);
      end if;
      Require (Status ("cmp", [U ("-s"), U (Adapter), U (Exe)]) = 0 and then
               GNAT.OS_Lib.Is_Executable_File (Exe) and then
               Capture ("find", [U (Dir), U ("-mindepth"), U ("1")]) = Exe, "unexpected adapter installation");
   end Install_Adapter;

   procedure Publish (Path, Value : String) is
      Parent : constant String := D.Containing_Directory (Path);
   begin
      if D.Exists (Path) and then Str (Load (Path)) = Value then
         return;
      end if;
      D.Create_Path (Parent);
      declare
         File : constant String := Capture ("mktemp", [U (Parent & "/.schedule-XXXXXXXX")]);
      begin
         Save (File, Value);
         Run ("mv", [U ("-fT"), U (File), U (Path)]);
      exception
         when others =>
            if D.Exists (File) then
               D.Delete_File (File);
            end if;
            raise;
      end;
   end Publish;
begin
   Require (Ada.Command_Line.Argument_Count in 1 .. 4 and then Arg (1) /= "", "expected unit directory");
   if not Install then
      Require (Ada.Environment_Variables.Value ("PHASE12_SOURCE", "") /= "" and then
            Root /= "" and then Index (Output, "/tmp/") = 1 and then not D.Exists (Output),
            "usage inside phase12-run: serial_schedule INPUT NEW_OUTPUT [RESOURCES]");
   end if;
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
   if Adapters_Only then
      Require (Live and then Ada.Command_Line.Argument_Count = 2, "expected the user unit directory");
      Safe (Root);
      Install_Adapter;
      for I in 1 .. Paths.Last_Index loop
         Publish (Root & "/" & Paths.Element (I), Contents.Element (I));
      end loop;
      return;
   end if;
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
        "ExecStartPre=/usr/bin/flock --shared --timeout 1800 %h/Projekte/Ada/model_runner/tools/" & Launcher & " " &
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
   if Install then
      Safe (Root);
      for Path of Paths loop
         Safe (Root & "/" & Path);
      end loop;
      if Live then
         Install_Adapter;
      end if;
      for Path of Paths loop
         Safe (Root & "/" & Path);
      end loop;
      for I in 1 .. Paths.Last_Index loop
         Publish (Root & "/" & Paths.Element (I), Contents.Element (I));
      end loop;
      return;
   end if;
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
