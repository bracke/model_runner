with Ada.Text_IO;
with Ada.Environment_Variables;
with Binary_Files; use Binary_Files;
with Driver_Support; use Driver_Support;
with Repair_Staging;

procedure Check_Repair is
   Root : constant String := Temp;
   Project : constant String := Root & "/portfolio/app";
   Work : constant String := Project & "/.model_runner/workspaces/WS-01/tree";
   Dep : constant String := Root & "/portfolio/dep";
   Other : constant String := Root & "/portfolio/next";
   function Pin (Path : String) return String is
     ("[[pins]]" & ASCII.LF & "dep = { path = """ & Path & """ }" & ASCII.LF);
   procedure Check (Id, Path : String; Valid : Boolean; Change : Boolean := False) is
      Dest : constant String := Root & "/" & Id;
      Success : Boolean := False;
   begin
      D.Create_Directory (Dest);
      Save (Project & "/alire.toml", Pin (Path));
      Save (Work & "/alire.toml", Pin (if Change then "../different" else Path));
      begin
         Repair_Staging.Stage (Project, Work, Dest);
         Success := True;
      exception
         when Program_Error =>
            if Valid then
               raise;
            end if;
      end;
      Require (Success = Valid, "wrong decision " & Id);
      if Valid then
         Require (Str (Load (Dest & "/app/main.adb")) = "repaired" and then
                  not D.Exists (Dest & "/app/.git") and then D.Exists (Dest & "/next/alire.toml"), "copy failed");
      end if;
   end Check;
begin
   Require (Ada.Environment_Variables.Value ("PHASE12_SOURCE", "") /= "", "use phase12-run");
   D.Create_Path (Work);
   D.Create_Path (Dep);
   D.Create_Path (Other);
   Save (Dep & "/alire.toml", Pin ("../next"));
   Save (Other & "/alire.toml", Pin ("../dep"));
   Save (Work & "/main.adb", "repaired");
   Save (Work & "/.git", "private");
   Save (Project & "/main.adb", "original");
   Save (Root & "/alire.toml", "name = ""outside""");
   Run ("ln", [U ("-s"), U (Dep), U (Root & "/portfolio/redirect")]);
   Check ("normal", "../dep", True);
   Check ("changed", "../dep", False, True);
   Check ("outside", "../..", False);
   Check ("redirect", "../redirect", False);
   Ada.Text_IO.Put_Line ("Private repair staging checks passed");
end Check_Repair;
