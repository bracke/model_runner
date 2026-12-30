with Ada.Command_Line;
with Ada.Environment_Variables;
with Ada.Real_Time;
with Ada.Strings.Fixed;
with Ada.Text_IO;
with GNAT.Regpat;
with Driver_Support; use Driver_Support;
with Repair_Staging;
with Repair_Scope;

procedure Repair_Build is
   package Env renames Ada.Environment_Variables;
   package CLI renames Ada.Command_Line;
   Workspace : constant String := D.Current_Directory;
   Marker : constant String := "/.model_runner/workspaces/";
   Index : constant Natural := Ada.Strings.Fixed.Index (Workspace, Marker);
   Self : constant String := Capture ("realpath", [U (Locate (CLI.Command_Name))]);
   Path : Text;
   Code : Integer;
begin
   for Dir of Split (Env.Value ("PATH"), ':') loop
      if Dir /= "" and then Dir (1) = '/' and then D.Exists (Dir)
        and then Capture ("realpath", [U (Dir)]) /= D.Containing_Directory (Self)
      then
         if US.Length (Path) > 0 then
            US.Append (Path, ':');
         end if;
         US.Append (Path, Dir);
      end if;
   end loop;
   Env.Set ("PATH", Str (Path));
   Require (Locate ("alr") /= "" and then Capture ("realpath", [U (Locate ("alr"))]) /= Self, "Alire unavailable");
   if CLI.Argument_Count /= 2 or else Arg (1) /= "-n" or else Arg (2) /= "build" or else Index < 2 or else
     not GNAT.Regpat.Match ("^WS-[0-9]+/tree$", Workspace (Index + Marker'Length .. Workspace'Last))
   then
      Code := Status ("alr", [for I in 1 .. CLI.Argument_Count => U (Arg (I))]);
   else
      declare
         Project : constant String := Workspace (1 .. Index - 1);
         Start : constant Ada.Real_Time.Time := Ada.Real_Time.Clock;
      begin
         Require (Status ("mountpoint", Words ("-q /tmp")) = 0 and then
                  Capture ("stat", Words ("-f -c %T /tmp")) = "tmpfs" and then
                  GNAT.Regpat.Match ("(^|,)ro(,|$)", Capture ("findmnt", [U ("-nro"), U ("OPTIONS"),
                                      U ("-T"), U (Project)])), "confined repair required");
         Env.Set ("TMPDIR", "/tmp");
         declare
            Scratch : constant String := Temp;
            Home : constant String := Split (Capture ("getent", [U ("passwd"),
                         U (Capture ("id", [U ("-u")]))]), ':').Element (6);
            Compiler : constant String := Repair_Staging.Configure (Home, Scratch);
         begin
            Repair_Staging.Stage (Project, Workspace, Scratch);
            D.Set_Directory (Scratch & "/" & D.Simple_Name (Project));
            Ada.Text_IO.Put_Line ("Confined repair build " & D.Simple_Name (Project) & " with " & Compiler);
            Code := Repair_Scope.Assess (Locate ("alr"), Project, Compiler, Start);
         end;
      end;
   end if;
   CLI.Set_Exit_Status (if Code in 0 .. 255 then CLI.Exit_Status (Code) else CLI.Failure);
end Repair_Build;
