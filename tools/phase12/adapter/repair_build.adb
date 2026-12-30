with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with GNAT.Regpat;
with Driver_Support; use Driver_Support;
with Repair_Staging;

--  Review-only full-build path. Never invoke the live repair adapter here.
procedure Repair_Build is
   package Env renames Ada.Environment_Variables;
   Workspace : constant String := D.Current_Directory;
   Marker : constant String := "/.model_runner/workspaces/";
   Index : constant Natural := Ada.Strings.Fixed.Index (Workspace, Marker);
   Alr : constant String := Locate ("alr");
begin
   Require (Index > 1 and then
            GNAT.Regpat.Match ("^WS-[0-9]+/tree$", Workspace (Index + Marker'Length .. Workspace'Last))
            and then Env.Value ("PHASE12_SOURCE", "") /= "" and then Env.Value ("TMPDIR", "") = "/tmp"
            and then Capture ("stat", Words ("-f -c %T /tmp")) = "tmpfs" and then
            Status ("mountpoint", Words ("-q /tmp")) = 0, "confined workspace required");
   declare
      Project : constant String := Workspace (1 .. Index - 1);
      Scratch : constant String := Temp;
      Settings : constant String := Scratch & "/.settings";
      Existing : constant String := Env.Value ("ALIRE_SETTINGS_DIR");
   begin
      Require (Status ("test", [U ("!"), U ("-w"), U (Project)]) = 0, "read-only project required");
      Require (Existing = "/tmp/alire-settings" and then Alr /= "", "expected private Alire settings");
      Repair_Staging.Stage (Project, Workspace, Scratch);
      D.Create_Directory (Settings, "mode=700");
      D.Copy_File (Existing & "/settings.toml", Settings & "/settings.toml");
      for Name of Split ("indexes cache") loop
         Run ("ln", [U ("-s"), U (Existing & "/" & Name), U (Settings & "/" & Name)]);
      end loop;
      Env.Set ("HOME", Scratch);
      Env.Set ("ALIRE_SETTINGS_DIR", Settings);
      D.Set_Directory (Scratch & "/" & D.Simple_Name (Project));
      Run (Alr, Words ("-n build"));
   end;
end Repair_Build;
