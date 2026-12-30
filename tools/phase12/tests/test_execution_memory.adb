with Ada.Text_IO;
with Ada.Strings.Fixed;
with Execution_Policy; use Execution_Policy;
with Driver_Support; use Driver_Support;

procedure Test_Execution_Memory is
   LF : constant Character := ASCII.LF;
   Config : constant String := "/home/fixture/.config/quality-manager";
   Runners : constant String := "/opt/build";
   Worker : constant String := "/opt/quality/executor";
   Root : constant String := Config & "/repair-" & Enrollment (1 .. 12);
   Previous : constant String := Runners & "/qm_automatic_integration-920b30498304";
   Old_Root : constant String := Config & "/repair-d47846926b38";
   Publish : constant String :=
     "ExecStart=" & Previous & " --publish-approved """ & Old_Root & "/production.json""" & LF;
   Data : constant String := Publish & "ExecCondition=" & Previous & " --memory-ready ""/project"" """ &
     Old_Root & "/production.json"" ""profile""" & LF & "ExecStart=lock " & Previous & " --execute-approved \" & LF &
     " ""/project"" """ & Old_Root & """ """ & Prior & """" & LF;
   function Manual (Name, Pin : String) return String is
     ("ExecStart=lock " & Name & " --execute-approved \" & LF &
      " """ & Config & "/audit-49673e7c6ee9"" """ & Pin & """" & LF);
   Input : constant String := Manual (Manual_Worker, Manual_Pin);
   Auto : constant String := Render (Data, Worker, Config, Runners, False);
   Direct : constant String := Render (Input, Worker, Config, Runners, True);
   procedure Refuse (Value : String) is
   begin
      declare
         Unexpected : constant String := Render (Value, Worker, Config, Runners, True);
      begin
         Ada.Text_IO.Put_Line (Unexpected);
      end;
      raise Constraint_Error with "accepted invalid unit";
   exception
      when Program_Error => null;
   end Refuse;
   use Ada.Strings.Fixed;
begin
   Require (Index (Auto, Publish) = 1 and Count (Auto, Root) = 2 and Count (Auto, Worker) = 2
            and Index (Auto, Enrollment) > 0, "wrong dispatch or hint");
   Require (Index (Direct, Enrollment) > 0 and Index (Direct, Root) > 0 and Index (Direct, Manual_Pin) = 0,
            "wrong approved repair");
   Require (Render (Auto, Worker, Config, Runners, False) = Auto and then
            Render (Direct, Worker, Config, Runners, True) = Direct, "repeated rendering changed a unit");
   Refuse ("");
   Refuse (Input & Input);
   Refuse (Manual ("other", Manual_Pin));
   Refuse (Manual (Manual_Worker, "unknown"));
   Ada.Text_IO.Put_Line ("Execution policy checks passed");
end Test_Execution_Memory;
