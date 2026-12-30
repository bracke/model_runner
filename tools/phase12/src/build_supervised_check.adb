with Ada.Environment_Variables;
with Binary_Files; use Binary_Files;
with Driver_Support; use Driver_Support;
with Private_Build; use Private_Build;
with Receipt_Protocol;

procedure Build_Supervised_Check is
   Pin : constant String := "b11a2739e4831ac8c4bf438cc7f86a9ee6d85ce6bb2a57ec5021d173fa0a922f";
   Lookup : constant String := "Ada.Environment_Variables.Value (""HOME"")";
begin
   Prepare;
   declare
      Account : constant String := Capture ("getent", [U ("passwd"), U (Capture ("id", [U ("-u")]))]);
      Home : constant String := Split (Account, ':').Element (6);
      Owner : constant String := Capture ("realpath", [U ("-e"), U (Source & "/../quality_manager")]);
      Unit : constant String := Owner & "/tools/src/check_supervised.adb";
      Code, Escaped : Text;
   begin
      Require (Home = Ada.Environment_Variables.Value ("HOME") and then
               Capture ("realpath", [U ("-e"), U (Home)]) = Home and then
               US.Index (U (Owner), Home & "/") = 1, "different installation owner");
      Require (File_Hash (Unit) = Pin, "review changed checker");
      Code := Load (Unit);
      Require (US.Count (Code, Lookup) = 1, "unexpected evidence root");
      for C of Home loop
         if C = '"' then
            US.Append (Escaped, C);
         end if;
         US.Append (Escaped, C);
      end loop;
      US.Insert (Code, US.Index (Code, Lookup) + Lookup'Length - 1, ", """ & Str (Escaped) & """");
      Save ("check_supervised.adb", Code);
      --  Reproduce the enrolled executable with the original host build flags.
      Run ("gnatmake", Words ("-q -gnat2022 -gnata check_supervised.adb"));
      Require (File_Hash ("check_supervised") = Receipt_Protocol.Checker_Hash, "checker build identity changed");
   end;
end Build_Supervised_Check;
