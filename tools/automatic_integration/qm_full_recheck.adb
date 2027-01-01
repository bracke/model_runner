with Model_Runner.Framework.Candidates;
with Model_Runner.Framework.Configurations;
with Model_Runner.Framework.Workspaces;
with Model_Runner.Framework.Verification;
with Ada.Command_Line;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada.Text_IO;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Records;
with Model_Runner.Errors;
with Repair_Projects;

procedure QM_Full_Recheck is
   package CLI renames Ada.Command_Line;
   function Arg (N : Positive) return String renames CLI.Argument;
   function T (Value : Unbounded_String) return String renames To_String;
   procedure Require (OK : Boolean; Reason : String) is
   begin
      if not OK then raise Program_Error with Reason; end if;
   end Require;

   procedure Complete_Checks is
      package F renames Model_Runner.Framework;
      package V renames F.Verification;
      package Records renames F.Records;
      package Errors renames Model_Runner.Errors;
      Native : F.Stores.Store;
      Recovery : F.Stores.Recovery_Report;
      Change : F.Stores.Transaction;
      Err : Errors.Error_Info;
      Proof, Runtime : Records.Item;
      Sealed : F.Candidates.Descriptor;
      Space : F.Workspaces.Workspace;
      Task_Id : constant String := Arg (3);
      Profile : constant String := "phase12_source_repair";
      Evidence : Unbounded_String;
      Passed : Boolean;
      procedure Checked is
      begin
         if Errors.Is_Error (Err) then
            raise Program_Error with "native log refresh " & Errors.Diagnostic_Code (Err.Code)
              & " " & Errors.Text_Of (Err, "detail");
         end if;
      end Checked;
      procedure Check_Complete_Receipt (Id : String) is
         Result : Records.Item;
         Prefix : constant String := "bwrap: No permissions to create a new namespace";
      begin
         if Records.Get (Proof, "passed") = "true" then return; end if;
         F.Stores.Read (Native, F.Results_Area, Records.Get (Proof, "full_log.0001"), Result, Err);
         Checked;
         declare
            Payload : constant String := Records.Get (Result, "payload");
         begin
            if Payload'Length >= Prefix'Length and then Payload (1 .. Prefix'Length) = Prefix then
               raise Program_Error with "native build blocked before compilation, namespace unavailable " & Id;
            end if;
         end;
         raise Program_Error with "native build failed, retained full log " & Id;
      end Check_Complete_Receipt;
   begin
      F.Stores.Open (Native, Arg (1), Recovery, Err);
      Checked;
      Require (F.Stores.Project_Id (Native) = Arg (5) and then Recovery.Rolled_Forward = 0
               and then Recovery.Rolled_Back = 0 and then Recovery.Partials_Removed = 0
               and then not Recovery.Index_Rebuilt and then Length (Recovery.Index_Unread) = 0,
               "native recovery or project change");
      F.Stores.Read (Native, F.Tasks_Area, Task_Id & ".state", Runtime, Err);
      Checked;
      F.Stores.Read (Native, F.Verification_Area, Records.Get (Runtime, "current_verification"), Proof, Err);
      Checked;
      if Records.Get (Proof, "profile") = Profile and then Records.Has (Proof, "full_log.0001") then
         Check_Complete_Receipt (Records.Get (Runtime, "current_verification"));
         F.Stores.Close (Native);
         return;
      end if;
      if Records.Get (Proof, "profile") /= Profile
        or else Records.Get (F.Configurations.Required (Native), "profile." & Profile)
          /= Repair_Projects.Summary_Check
      then
         F.Stores.Close (Native);
         return;
      end if;
      F.Candidates.Read (Native, Arg (2), Sealed, Err);
      Checked;
      F.Candidates.Validate_Active (Native, Sealed, Err);
      Checked;
      declare
         Binding : constant F.Candidates.Execution := F.Candidates.Execution_Of (Sealed);
      begin
         Require (Binding.Task_Id = Task_Id and then Binding.Generation = Arg (4)
                  and then V.Profile_Of (Native, Task_Id) = Profile
                  and then Records.Get (Proof, "generation") = T (Binding.Generation)
                  and then Records.Get (Proof, "task") = Task_Id and then Records.Get (Proof, "passed") = "true",
                  "native recheck subject differs");
         F.Workspaces.Read (Native, T (Binding.Workspace_Id), Space, Err);
         Checked;
      end;
      Require (Space.Path = Records.Get (Proof, "workspace"), "native recheck workspace differs");
      Ada.Text_IO.Put_Line ("Rechecking sealed repair with complete build output");
      V.Run_Profile (Native, Change, Profile, Task_Id, Evidence, Passed, Err,
                     Workspace => T (Space.Path), Complete_Logs => True);
      Checked;
      F.Candidates.Validate_Active (Native, Sealed, Err);
      Checked;
      F.Stores.Commit (Native, Change, Err);
      Checked;
      if not Passed then
         F.Stores.Read (Native, F.Verification_Area, T (Evidence), Proof, Err);
         Checked;
         Check_Complete_Receipt (T (Evidence));
      end if;
      F.Stores.Close (Native);
      Require (Passed, "fresh native build failed " & T (Evidence));
      Ada.Text_IO.Put_Line ("Retained complete native verification " & T (Evidence));
   exception
      when others =>
         if F.Stores.Is_Open (Native) then F.Stores.Close (Native); end if;
         raise;
   end Complete_Checks;

begin
   --  Audit receipt checks require the separately confined worker.
   Require (CLI.Argument_Count = 5 and then Repair_Projects.Project_Number (Arg (1)) > 0
            and then Repair_Projects.Native_Id (Arg (1)) = Arg (5), "invalid enrolled project");
   Complete_Checks;
end QM_Full_Recheck;
