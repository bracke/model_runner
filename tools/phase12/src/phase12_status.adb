with GNAT.Regpat;
with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with Ada.Text_IO; use Ada.Text_IO;
with Driver_Support; use Driver_Support;

procedure Phase12_Status is
   Projects : constant String := "ada_quality ada_quality_summary improve model_runner quality_manager";
   Base : constant String := Arg (1, Ada.Environment_Variables.Value ("HOME") & "/Projekte/Ada");
   Waiting : Natural := 0;
   function Has (S, Pattern : String) return Boolean is (Ada.Strings.Fixed.Index (S, Pattern) > 0);
   function Flat (S : String) return String is
     (Join (Split (S, ASCII.LF), Split (S, ASCII.LF).Last_Index, ' '));
   procedure Report (Scope, Unit : String) is
      Options : constant Args := Words ("--" & Scope & " --no-pager");
      Name : constant Text := U (Unit & ".service");
      Previous, Last : Text;
   begin
      New_Line;
      Put_Line (Unit & "  " & Flat (Capture ("systemctl", Options & U ("show") & Name &
                Words ("-p ActiveState -p SubState -p Result -p ExecMainExitTimestamp"))));
      for Line of Split (Capture ("journalctl", Options & Words ("-q -u") & Name & Words ("-n 40 -o short-iso")),
                         ASCII.LF)
      loop
         if Line /= "" and then
           not GNAT.Regpat.Match ("systemd\[[0-9]+\]: (Start|Finish|Failed|Condition|Stopped|Stopping|Skip)" &
                                  "|: (Consumed |Main process exited|Failed with result|Deactivated successfully)",
                                  Line)
         then
            Previous := Last;
            Last := U (Line (1 .. Natural'Min (300, Line'Length)));
         end if;
      end loop;
      if US.Length (Previous) > 0 then
         Put_Line (Str (Previous));
      end if;
      Put_Line (Str (Last));
   end Report;

   procedure Recent (Unit, Pattern : String) is
      Work : constant String := Temp;
      Command : constant Args := Words ("--user --no-pager -q -u") & U (Unit) &
        Words ("-n 10 -o short-iso") & U ("--grep=" & Pattern);
   begin
      if Status ("journalctl", Command, Work & "/recent.log") = 0 then
         declare
            procedure Show (Line : String) is
            begin
               Put_Line (Line (Line'First .. Integer'Min (Line'Last, Line'First + 499)));
            end Show;
         begin
            Lines (Work & "/recent.log", Show'Access);
         end;
      end if;
      D.Delete_Tree (Work);
   end Recent;
begin
   Ada.Environment_Variables.Set ("LC_ALL", "C");
   Run ("date", [U ("+Phase 12  %F %T %Z")]);
   for Job of Split (Capture ("systemctl", Words ("--user list-jobs --no-legend --no-pager")), ASCII.LF) loop
      if Has (Job, "quality-manager-") or Has (Job, "improve-coverage-") then
         declare
            Parts : constant Strings.Vector := Split (Job);
         begin
            if Parts.Last_Index >= 4 and then Parts (4) = "running" then
               Put_Line ("running " & Parts (2));
            elsif Parts.Last_Index >= 4 and then Parts (4) = "waiting" then
               Waiting := Waiting + 1;
            end if;
         end;
      end if;
   end loop;
   Put_Line ("waiting in sequence " & Img (Waiting));
   Run ("systemctl", Words ("--user list-timers quality-manager-cycle.timer --no-legend --no-pager"));
   for Project of Split (Projects) loop
      declare
         Path : constant String := Base & "/" & Project & "/coverage/gcov-summary.txt";
         F : File_Type;
      begin
         if D.Exists (Path) then
            Open (F, In_File, Path);
            Put ("Last recorded coverage " & Project & "  ");
            for I in 1 .. 6 loop
               exit when End_Of_File (F);
               declare
                  Line : constant String := Get_Line (F);
               begin
                  if Split (Line, '=').First_Element in "covered" | "total" | "complete" | "source_fingerprint" then
                     Put (Line & " ");
                  end if;
               end;
            end loop;
            New_Line;
            Close (F);
         end if;
      end;
   end loop;
   Report ("system", "quality-manager-assessment");
   Report ("user", "quality-manager-prepare");
   Report ("user", "quality-manager-automatic");
   for Measure in Boolean loop
      for Project of Split (Projects) loop
         Report ("user", "quality-manager-low-risk-" & Project & (if Measure then "-measure" else ""));
      end loop;
   end loop;
   for Stage of Split ("repair-check audit-plan audit-publish audit-execute audit-measure audit-qualify " &
                        "integration pass monitor hourly-diagnostic") loop
      Report ("user", "quality-manager-" & Stage);
   end loop;
   Report ("user", "improve-coverage-candidate");
   Report ("user", "improve-coverage-verify");
   Recent ("improve-coverage-verify.service", "^Coverage (scope|timing|comparison|rollback|resolution) ");
   Recent ("quality-manager-low-risk-*.service", "^Repair scope v1 ");
end Phase12_Status;
