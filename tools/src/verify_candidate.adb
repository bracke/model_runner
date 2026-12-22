with Ada.Command_Line;
with Ada.Directories;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada.Text_IO;
with Model_Runner.Errors;
with Model_Runner.Framework.Configuration_Records;
with Model_Runner.Framework.Records;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Verification;

--  Fresh project verification of a retained candidate. No task or integration authority.
procedure Verify_Candidate is
   package F renames Model_Runner.Framework;
   package S renames F.Stores;
   package R renames F.Records;
   package E renames Model_Runner.Errors;
   Store : S.Store;
   Change : S.Transaction;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;
   Config, Value : R.Item;
   Id : Unbounded_String;
   Passed : Boolean;
   Root : constant String := Ada.Directories.Current_Directory;

   procedure Check is
   begin
      if not E.Is_Ok (Status) then
         raise Program_Error with Status.Code'Image & " " & E.Text_Of (Status, "detail");
      end if;
   end Check;

   procedure Require_Profile is
   begin
      S.Read (Store, F.Config_Area, "resolved", Config, Status);
      Check;
      if R.Get (Config, "scalar.execution.confine_writes") /= "true"
        or else R.Get (Config, "profile.checks") /= "check: alr build"
        or else R.Get (Config, "scalar.work.integrate") /= "qualified"
      then
         raise Program_Error with "wrong verification policy";
      end if;
   end Require_Profile;
begin
   if Ada.Command_Line.Argument_Count = 1 and then Root = "/tmp/image/work/subject" then
      S.Open_To_Read (Store, Ada.Command_Line.Argument (1), Status);
      Check;
      Require_Profile;
      S.Close (Store);
      R.Set_Revision (Config, 1);
      R.Set (Config, "configuration_fingerprint", F.Configuration_Records.Fingerprint (Config));
      S.Put (Change, F.Config_Area, "resolved", Config);
      S.Create (Store, Root, "Retained candidate verification", Status, Change);
      Check;
   elsif Ada.Command_Line.Argument_Count = 0 and then Root = "/work/subject" then
      S.Open (Store, Root, Recovery, Status);
      Check;
      Require_Profile;
      F.Verification.Run_Profile (Store, Change, "checks", "", Id, Passed, Status);
      Check;
      S.Commit (Store, Change, Status);
      Check;
      S.Close (Store);
      S.Open (Store, Root, Recovery, Status);
      Check;
      S.Read (Store, F.Verification_Area, To_String (Id), Value, Status);
      Check;
      Ada.Text_IO.Put_Line (S.Project_Id (Store) & " " & To_String (Id) & " " & R.Get (Value, "check.0001"));
      if not Passed or else R.Get (Value, "passed") /= "true" or else R.Get (Value, "changed_during") /= "" then
         raise Program_Error with "confined check failed";
      end if;
   else
      raise Program_Error with "invalid staging or verification directory";
   end if;
   S.Close (Store);
end Verify_Candidate;
