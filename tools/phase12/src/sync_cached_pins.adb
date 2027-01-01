with Ada.Environment_Variables;
with Ada.Text_IO;
with Binary_Files; use Binary_Files;
with Driver_Support; use Driver_Support;
with GNAT.Regpat;

--  Run only in the private, offline planning preflight. Alire owns resolution.
--  Publish only a change of revision and cache path, never a new dependency,
--  repository, toolchain, or constraint.
procedure Sync_Cached_Pins is
   use type US.Unbounded_String;
   Root : constant String := Arg (1);
   Manifest : constant String := Root & "/alire.toml";
   Lock : constant String := Root & "/alire/alire.lock";
   Stage : constant String := "/tmp/pin-check";
   Candidate : constant String := Stage & "/alire/alire.lock";
   function Read (Name : String) return Text is
   begin
      Require (Capture ("realpath", [U ("-e"), U (Name)]) = Name
               and then Status ("test", [U ("-f"), U (Name)]) = 0
               and then D.Size (Name) in 1 .. 1_048_576, "invalid input " & Name);
      return Load (Name);
   end Read;

   procedure Check (Before, After : Text) is
      Old_Lines : constant Strings.Vector := Split (Str (Before), ASCII.LF);
      New_Lines : constant Strings.Vector := Split (Str (After), ASCII.LF);
      Changed : Natural := 0;
   begin
      Require (Old_Lines.Last_Index = New_Lines.Last_Index, "dependency structure changed");
      for I in 1 .. New_Lines.Last_Index loop
         if Old_Lines (I) /= New_Lines (I) then
            declare
               Old : constant String := Old_Lines (I);
               New_Line : constant String := New_Lines (I);
               Pattern : constant String := "^commit = ""[a-f0-9]{40}""$";
               Path : constant String := "^path = ""alire/cache/pins/[a-z0-9_]+_[a-f0-9]{8}""$";
            begin
               if GNAT.Regpat.Match (Pattern, Old) and then GNAT.Regpat.Match (Pattern, New_Line) then
                  Require (I + 3 <= New_Lines.Last_Index
                           and then New_Lines (I + 1) = "lockfiled = true"
                           and then GNAT.Regpat.Match (Path, New_Lines (I + 2)), "missing pin context");
                  declare
                     Line : constant String := New_Lines (I + 2);
                     Base : constant String := Root & "/" & Line (9 .. Line'Last - 1);
                     Revision : constant String := New_Line (11 .. New_Line'Last - 1);
                  begin
                     Require (Ends (Base, "_" & Revision (11 .. 18)) and then
                              Read (Base & "/.git/HEAD") = Revision & ASCII.LF, "pin checkout is not detached");
                  end;
                  Changed := Changed + 1;
               else
                  Require (GNAT.Regpat.Match (Path, Old) and then GNAT.Regpat.Match (Path, New_Line)
                           and then Old'Length = New_Line'Length
                           and then Old (1 .. Old'Last - 9) = New_Line (1 .. New_Line'Last - 9)
                           and then I > 2 and then Old_Lines (I - 2) /= New_Lines (I - 2)
                           and then GNAT.Regpat.Match (Pattern, New_Lines (I - 2)),
                           "refusing unrelated solution change");
               end if;
            end;
         end if;
      end loop;
      Require (Changed > 0, "no verified revision change");
   end Check;

   procedure Test is
      Fixture : constant String := "/tmp/pin-fixture";
      Data : constant Text := Read (Lock);
      Stale : Text := Data;
      procedure Replace (Current, Prior : String) is
         Start : constant Natural := US.Index (Stale, Current);
      begin
         Require (Start > 0 and then US.Count (Stale, Current) = 1, "ambiguous test revision");
         US.Replace_Slice (Stale, Start, Start + Current'Length - 1, Prior);
      end Replace;
   begin
      Require (Ada.Environment_Variables.Exists ("PHASE12_SOURCE"), "use phase12-run");
      D.Create_Path (Fixture & "/alire/cache");
      Save (Fixture & "/alire.toml", Read (Manifest));
      Run ("cp", [U ("-a"), U (Root & "/alire/cache/pins"), U (Fixture & "/alire/cache/")]);
      Replace (Arg (3), Arg (4));
      Replace ("_" & Arg (3) (1 .. 8), "_" & Arg (4) (1 .. 8));
      Save (Fixture & "/alire/alire.lock", Stale);
      Run (Helper ("sync_cached_pins"), [U (Fixture)]);
      Require (Read (Fixture & "/alire/alire.lock") = Data, "stale pin not repaired");
      D.Delete_Tree (Stage);
      Run (Helper ("sync_cached_pins"), [U (Fixture)]);
      Require (Read (Fixture & "/alire/alire.lock") = Data, "current lock changed");
      begin
         Check (Stale, Data & "unexpected");
      exception
         when Program_Error =>
            Ada.Text_IO.Put_Line ("PASS stale, current and unrelated lock changes");
            return;
      end;
      raise Program_Error with "accepted unrelated change";
   end Test;
begin
   Require (Root'Length > 1 and then Root (1) = '/' and then D.Current_Directory = "/tmp"
            and then Capture ("stat", Words ("-f -c %T /tmp")) = "tmpfs"
            and then Status ("mountpoint", Words ("-q /tmp")) = 0, "private tmpfs required");
   if Arg (2) = "--test" then
      Test;
      return;
   end if;
   declare
      Input : constant Text := Read (Manifest);
      Original : constant Text := Read (Lock);
      Updated : Text;
   begin
      D.Create_Path (Stage & "/alire/cache");
      Save (Stage & "/alire.toml", Input);
      Save (Candidate, Original);
      Run ("cp", [U ("-a"), U (Root & "/alire/cache/pins"), U (Stage & "/alire/cache/")]);
      D.Set_Directory (Stage);
      Ada.Environment_Variables.Set ("GIT_ALLOW_PROTOCOL", "");
      Run ("alr", Words ("-n update"));
      Updated := Read (Candidate);
      if Updated = Original then
         Ada.Text_IO.Put_Line ("Cached dependency pins current for " & Root);
         return;
      end if;
      Check (Original, Updated);
      declare
         Temp : constant String := Capture ("mktemp", [U (Root & "/alire/.pin-sync.XXXXXXXX")]);
      begin
         Save (Temp, Updated);
         Require (Read (Manifest) = Input and then Read (Lock) = Original, "project changed during pin check");
         Run ("mv", [U ("-T"), U (Temp), U (Lock)]);
         Ada.Text_IO.Put_Line ("Reconciled cached dependency pins for " & Root);
      exception
         when others =>
            if D.Exists (Temp) then D.Delete_File (Temp); end if;
            raise;
      end;
   end;
end Sync_Cached_Pins;
