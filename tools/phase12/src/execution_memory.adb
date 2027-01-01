with Ada.Command_Line;
with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with Ada.Text_IO;
with Binary_Files; use Binary_Files;
with Driver_Support; use Driver_Support;
with Execution_Policy; use Execution_Policy;
with GNAT.Regpat;
with GNAT.SHA256;

procedure Execution_Memory is
   package Env renames Ada.Environment_Variables;
   package CLI renames Ada.Command_Line;
   use type US.Unbounded_String;
   Home : constant String := Env.Value ("HOME");
   Config : constant String := Home & "/.config/quality-manager";
   Root : constant String := Config & "/repair-" & Enrollment (1 .. 12);
   Units : constant String := Home & "/.config/systemd/user/";
   Runners : constant String := Capture ("realpath", [U ("-m"), U (Helper ("../../../bin/runner-1798292600"))]);
   Audit : constant String := "quality-manager-audit-execute.service";
   Install : constant Boolean := Arg (1) = "--install" or else Arg (2) = "--install";
   Expected : constant String := Arg (if Arg (1) = "--install" then 2 else 1);
   Worker : Text;
   Runner : Text;
   Names_To_Change, Original, Updated : Strings.Vector;

   procedure Canonical (Path : String) is
   begin
      Require (Capture ("realpath", [U ("-e"), U (Path)]) = Path, "unexpected link in " & Path);
   end Canonical;

   function Digest (Path : String) return String is
   begin
      Canonical (Path);
      return File_Hash (Path);
   end Digest;

   procedure Validate is
      Production : constant String := Root & "/production.json";
      Evidence : constant String := Root & "/evidence.json";
      function Json (File, Key : String) return String is
        (Capture ("jq", [U ("-er"), U (Key), U (File)]));
      Data : Text;
      function Has_Profile (Start : Positive; Part : Positive) return Boolean is
         Pos : Natural;
         Offset : constant Natural := (Part - 1) * 8;
         Next : Positive := Start;
      begin
         loop
            exit when Next > US.Length (Data);
            Pos := US.Index (Data, Profile (Offset + 1 .. Offset + 8), Next);
            exit when Pos = 0 or else (Part > 1 and then Pos > Start + 32);
            if Part = 8 or else Has_Profile (Pos + 8, Part + 1) then
               return True;
            end if;
            Next := Pos + 1;
         end loop;
         return False;
      end Has_Profile;
   begin
      Require (GNAT.SHA256.Digest (Digest (Production) & Digest (Root & "/request.json") &
               Digest (Evidence) & Digest (Root & "/policy.json")) = Enrollment, "execution enrollment changed");
      Require (Json (Production, ".resources.minimum_memory_mib == 0 and .resources.agent_memory_mib == 15360")
               = "true", "unexpected memory policy");
      Runner := U (Json (Production, ".runtime.model_runner"));
      Require (Digest (Str (Runner)) = Json (Evidence, ".executables.model_runner"),
               "runner identity changed");
      Require (Digest (Config & "/automatic/profile-" & Profile (1 .. 12) & ".json") = Profile,
               "repair health profile changed");
      declare
         Monitor : constant String :=
           Json (Config & "/automatic/profile-" & Profile (1 .. 12) & ".json", ".repair_monitor_sha");
      begin
         Require (GNAT.Regpat.Match ("^[0-9a-f]{64}$", Monitor) and then
                  Digest (Home & "/.local/lib/quality-manager/automatic/repair-monitor-" & Monitor (1 .. 12))
                  = Monitor, "repair monitor differs");
      end;
      Require (Digest (Str (Worker)) = Expected, "executor changed");
      Data := Load (Str (Worker));
      Require (Has_Profile (1, 1), "repair profile missing");
      for Tag of Split (Enrollment & " --memory-ready --execute-approved") loop
         Require (US.Index (Data, Tag) > 0, "executor lacks " & Tag);
      end loop;
   end Validate;

   function Show (Unit, Fields : String) return String is
     (Capture ("systemctl", [U ("--user"), U ("show"), U (Unit), U ("--value")] & Words (Fields)));

   procedure Inactive (Unit : String) is
   begin
      Require (Show (Unit, "-pActiveState") in "inactive" | "failed", "active " & Unit);
   end Inactive;

   procedure Check_Catalog is
      package D renames Ada.Directories;
      Prefix : constant String := D.Containing_Directory (D.Containing_Directory (Str (Runner)));
      Source : constant String := D.Containing_Directory (D.Containing_Directory (Runners)) &
        "/resources/messages/catalog.txt";
      Dir : constant String := Prefix & "/share/model_runner/messages";
      Target : constant String := Dir & "/catalog.txt";
      Expected_Hash : constant String := Digest (Source);
   begin
      if not D.Exists (Target) and then Install then
         Inactive ("quality-manager-cycle.service");
         Inactive (Audit);
         Inactive ("quality-manager-repair-execute.service");
         for Name of Split ("ada_quality ada_quality_summary improve model_runner quality_manager") loop
            Inactive ("quality-manager-low-risk-" & Name & ".service");
         end loop;
         Require (Capture ("realpath", [U ("-m"), U (Dir)]) = Dir, "catalog path redirected");
         D.Create_Path (Dir);
         Canonical (Dir);
         declare
            Temp_File : constant String := Capture ("mktemp", [U (Dir & "/.catalog-XXXXXXXX")]);
         begin
            Run ("install", [U ("-m"), U ("444"), U (Source), U (Temp_File)]);
            Require (Digest (Temp_File) = Expected_Hash, "catalog changed during staging");
            Run ("ln", [U ("-T"), U (Temp_File), U (Target)]);
            D.Delete_File (Temp_File);
         exception
            when others =>
               if D.Exists (Temp_File) then D.Delete_File (Temp_File); end if;
               raise;
         end;
      end if;
      Require (D.Exists (Target) and then Digest (Target) = Expected_Hash,
               "missing or different runner message catalog " & Target);
      Ada.Text_IO.Put_Line ("Verified runner message catalog " & Expected_Hash);
   end Check_Catalog;

   procedure Verify (Unit : String) is
      Data : constant String := Show (Unit, "-pExecStart -pExecCondition");
      Mode : constant String := (if Unit = Audit then " --execute-live " else " --execute-approved ");
      Pos : constant Natural := Ada.Strings.Fixed.Index (Data, Mode);
   begin
      Require (Pos > 0, "missing execution command in " & Unit);
      declare
         Tail : constant String := Data (Pos + Mode'Length .. Data'Last);
         Stop : constant Natural := Ada.Strings.Fixed.Index (Tail, " ; ");
         Params : constant Text := U (Tail (Tail'First .. (if Stop > 0 then Stop - 1 else Tail'Last)));
      begin
         Require (US.Index (Params, Root) > 0 and then US.Index (Params, Enrollment) > 0, "wrong binding " & Unit);
         Require (US.Index (Params, Config & "/automatic/profile-" & Profile (1 .. 12) & ".json") > 0,
                  "wrong monitor profile " & Unit);
      end;
      if Unit /= Audit then
         Require (Ends (Data (1 .. Pos - 1), Str (Worker)), "wrong executor " & Unit);
         if Ada.Strings.Fixed.Index (Unit, "low-risk-") > 0 then
            Require (Ada.Strings.Fixed.Index (Data, Str (Worker) & " --memory-ready ") > 0 and then
                     Ada.Strings.Fixed.Index (Data, Root & "/production.json") > 0, "wrong memory hint " & Unit);
         end if;
      end if;
      Ada.Text_IO.Put_Line (Unit & " agent 15360 MiB, reserve 0 MiB");
   end Verify;

   procedure Plan (Kind : String; Manual : Boolean) is
      Unit : constant String := "quality-manager-" & Kind & ".service";
      Path : constant String := Units & Unit;
   begin
      Canonical (Path);
      declare
         Data : constant String := Str (Load (Path));
         Result : constant String := Render (Data, Str (Worker), Config, Runners, Manual);
      begin
         if Data = Result then
            Verify (Unit);
         else
            Names_To_Change.Append (Unit);
            Original.Append (Data);
            Updated.Append (Result);
         end if;
      end;
   end Plan;

   procedure Publish (Path, Before, After : String) is
      File : constant String := Capture ("mktemp", [U (Units & ".memory-XXXXXXXX")]);
   begin
      Save (File, After);
      Canonical (Path);
      Require (Load (Path) = U (Before), "unit changed " & Path);
      Run ("chmod", [U ("--reference=" & Path), U (File)]);
      Run ("mv", [U ("-fT"), U (File), U (Path)]);
   exception
      when others =>
         if D.Exists (File) then
            D.Delete_File (File);
         end if;
         raise;
   end Publish;

   procedure Apply_Changes is
      Applied : Natural := 0;
      Reload : constant Args := Words ("--user daemon-reload");
   begin
      Inactive ("quality-manager-cycle.service");
      for Unit of Names_To_Change loop
         Inactive (Unit);
      end loop;
      begin
         for I in 1 .. Names_To_Change.Last_Index loop
            Publish (Units & Names_To_Change.Element (I), Original.Element (I), Updated.Element (I));
            Applied := I;
         end loop;
         Run ("systemctl", Reload);
         Run ("systemd-analyze", Words ("--user verify --man=no") &
              Args'[for I in 1 .. Applied => U (Names_To_Change.Element (I))]);
         for Unit of Names_To_Change loop
            Verify (Unit);
         end loop;
      exception
         when others =>
            for I in reverse 1 .. Applied loop
               begin
                  Publish (Units & Names_To_Change.Element (I), Updated.Element (I), Original.Element (I));
               exception
                  when others =>
                     Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error,
                                           "rollback failed " & Names_To_Change.Element (I));
               end;
            end loop;
            Run ("systemctl", Reload);
            raise;
      end;
   end Apply_Changes;
begin
   Require (CLI.Argument_Count = 1 + Boolean'Pos (Install) and then
            GNAT.Regpat.Match ("^[0-9a-f]{64}$", Expected), "usage: execution_memory EXECUTOR_SHA256 [--install]");
   Worker := U (Runners & "/qm_automatic_integration-" & Expected (1 .. 12));
   Validate;
   Verify (Audit);
   Plan ("repair-execute", True);
   for Name of Split ("ada_quality ada_quality_summary improve model_runner quality_manager") loop
      Plan ("low-risk-" & Name, False);
   end loop;
   Check_Catalog;
   if not Names_To_Change.Is_Empty then
      Require (Install, "memory policy pending for " & Join (Names_To_Change, Names_To_Change.Last_Index));
      Apply_Changes;
   end if;
end Execution_Memory;
