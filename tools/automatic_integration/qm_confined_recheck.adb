with Ada.Command_Line;
with Ada.Calendar.Conversions;
with Ada.Environment_Variables;
with Interfaces;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada.Text_IO;
with Model_Runner.Errors;
with Model_Runner.Framework.Candidates;
with Model_Runner.Framework.Configurations;
with Model_Runner.Framework.Execution;
with Model_Runner.Framework.Records;
with Model_Runner.Framework.Results;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Verification;
with Repair_Projects;

--  Keyless recheck of a sealed execution. The caller owns the coordinator
--  lease. The native store owns the identity and the failed receipt.
procedure QM_Confined_Recheck is
   package CLI renames Ada.Command_Line;
   package F renames Model_Runner.Framework;
   package R renames F.Records;
   package E renames Model_Runner.Errors;
   function Arg (N : Positive) return String renames CLI.Argument;
   function T (Value : Unbounded_String) return String renames To_String;
   Inspect : constant Boolean := CLI.Argument_Count = 3 and then Arg (1) = "--inspect";
   Root : constant String := (if Inspect then Arg (2) elsif CLI.Argument_Count = 8 then Arg (1) else "");
   Audit : constant Boolean := Repair_Projects.Project_Number (Root) = 5;
   subtype Seconds is Interfaces.Unsigned_64;
   use type Seconds;
   function Clock return Seconds is (Seconds (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock)));
   Home : constant String := "/home/bent";
   Base : constant String := Root & "/.model_runner/";
   Candidate : constant String := (if Inspect then Arg (3) elsif CLI.Argument_Count = 8 then Arg (2) else "");
   Profile : constant String := (if Audit then "phase12_supervised_audit" else "phase12_source_repair");
   Checker : constant String := Root & "/tools/bin/check_supervised";
   Tools : constant String := Home & "/.local/lib/quality-manager/automatic/repair-tools-c36c2fa16e48163d";
   Store : F.Stores.Store;
   Recovery : F.Stores.Recovery_Report;
   Tx : F.Stores.Transaction;
   Status : E.Error_Info;
   Sealed : F.Candidates.Descriptor;
   Runtime, Proof : R.Item;
   Output : F.Results.Result;
   use type F.Results.Result_Kind;
   Previous : Unbounded_String;
   Evidence : Unbounded_String;
   Passed : Boolean;

   procedure Require (Ok : Boolean; Reason : String) is
   begin
      if not Ok then raise Program_Error with Reason; end if;
   end Require;

   procedure Checked is
   begin
      if E.Is_Error (Status) then
         raise Program_Error with E.Diagnostic_Code (Status.Code) & " " & E.Text_Of (Status, "detail");
      end if;
   end Checked;

   procedure Pin (Path, Expected : String) is
      Digest : Unbounded_String;
      Bytes, Mode : Natural;
   begin
      F.Candidates.File_Hash (Path, Digest, Bytes, Mode, Status);
      Checked;
      Require (Digest = Expected and then Mode /= 0, "checker digest or mode changed");
   end Pin;

   function Binding return F.Candidates.Execution is (F.Candidates.Execution_Of (Sealed));
   function Task_Id return String is (T (Binding.Task_Id));
   function Tree return String is (Base & "workspaces/" & T (Binding.Workspace_Id) & "/tree");

   --  The GNAT line number can change between builds. Match only a
   --  single unset-variable exception from the pinned receipt checker.
   function Missing_Home (Payload : String; Has_Home : Boolean) return Boolean is
      Prefix : constant String := ASCII.LF & "raised CONSTRAINT_ERROR : a-envvar.adb:";
      Suffix : constant String := " explicit raise" & ASCII.LF;
      First : constant Positive := Payload'First + Prefix'Length;
      Last : constant Integer := Payload'Last - Suffix'Length;
   begin
      return not Has_Home and then Last - First in 0 .. 8
        and then Payload (Payload'First .. First - 1) = Prefix
        and then Payload (Last + 1 .. Payload'Last) = Suffix
        and then (for all C of Payload (First .. Last) => C in '0' .. '9');
   end Missing_Home;

   function Namespace_Error (Payload : String) return Boolean is
     (Ada.Strings.Fixed.Index (Payload, "bwrap: No permissions to create a new namespace,") = Payload'First
      and then Ada.Strings.Fixed.Count (Payload, "" & ASCII.LF) = 1
      and then Payload (Payload'Last) = ASCII.LF);

   procedure Self_Test is
      Missing : constant String := ASCII.LF & "raised CONSTRAINT_ERROR : a-envvar.adb:321 explicit raise" & ASCII.LF;
      Namespace : constant String := "bwrap: No permissions to create a new namespace, denied." & ASCII.LF;
   begin
      Require (Missing_Home (Missing, False) and then not Missing_Home (Missing, True)
               and then not Missing_Home (Missing & "other failure", False)
               and then not Missing_Home ("", False) and then not Missing_Home (Namespace, False)
               and then not Missing_Home
                 (ASCII.LF & "raised CONSTRAINT_ERROR : a-envvar.adb:x explicit raise" & ASCII.LF, False),
               "audit failure classification");
      Require (Namespace_Error (Namespace) and then not Namespace_Error (Missing)
               and then not Namespace_Error (Namespace & Namespace)
               and then not Namespace_Error (""), "build failure classification");
      Ada.Text_IO.Put_Line ("Receipt failure tests passed");
   end Self_Test;

   procedure Validate_Failure is
      Command : constant String := (if Audit then Checker else "alr -n build");
      Line : constant String := R.Get (Proof, "check.0001");
      Prefix : constant String := (if Audit then "receipts" else "build") & ASCII.HT & Command
        & ASCII.HT & " 1" & ASCII.HT & "0" & ASCII.HT & "failed" & ASCII.HT & "required" & ASCII.HT;
      Suffix : constant String := ASCII.HT & "error" & ASCII.HT & "1";
      Source : constant String := F.Candidates.Source_Digest (F.Candidates.Inventory_Of (Sealed));
   begin
      Require (R.Get (Proof, "passed") = "false" and then R.Get (Proof, "task") = Task_Id
               and then R.Get (Proof, "generation") = T (Binding.Generation)
               and then R.Get (Proof, "workspace") = Tree and then R.Get (Proof, "profile") = Profile
               and then Source'Length = 64 and then R.Get (Proof, "workspace_source_sha256") = Source
               and then R.Get (Proof, "workspace_source_before_sha256") = Source
               and then R.Get (Proof, "changed_during") = "", "different audit verification subject");
      Require (Line'Length = Prefix'Length + 20 + Suffix'Length
               and then Line (1 .. Prefix'Length) = Prefix
               and then Line (Line'Last - Suffix'Length + 1 .. Line'Last) = Suffix
               and then not R.Has (Proof, "check.0002"), "native audit failed");
      declare
         Id : constant String (1 .. 20) := Line (Prefix'Length + 1 .. Line'Last - Suffix'Length);
      begin
         Require (Id (Id'First .. Id'First + 3) = "RES-" and then
                  (for all C of Id (Id'First + 4 .. Id'Last) => C in '0' .. '9' | 'A' .. 'F')
                  and then (not R.Has (Proof, "full_log.0001") or else R.Get (Proof, "full_log.0001") = Id),
                  "invalid verification output");
         F.Results.Read (Store, Id, Output, Status);
         Checked;
      end;
      Require (Output.Producer = "execution" and then Output.Kind = F.Results.Verification
               and then Output.Retired = "" and then Output.Provenance = ": " & Command,
               "foreign verification output");
      declare
         Payload : constant String := T (Output.Payload);
      begin
         if R.Has (Proof, "full_log.0001") and then Namespace_Error (Payload) then
            --  Neither the checker nor the build reached its entry point.
            --  Retry only through the independently confined owner.
            null;
         elsif Audit then
            Require (Missing_Home (Payload, R.Has (Proof, "environment.HOME")),
                     "unrecognized audit failure");
         else
            raise Program_Error with "unrecognized build failure";
         end if;
      end;
   end Validate_Failure;

   --  Exercise mismatched evidence in memory only. Never edit the store.
   procedure Check_Refusal (Field, Value : String) is
      Original : constant R.Item := Proof;
   begin
      R.Set (Proof, Field, Value);
      begin
         Validate_Failure;
      exception
         when Program_Error =>
            Proof := Original;
            return;
      end;
      raise Program_Error with "accepted changed proof field " & Field;
   end Check_Refusal;

   procedure Validate is
      Settings : constant R.Item := F.Configurations.Required (Store);
   begin
      if Inspect then
         Require (F.Stores.Is_Read_Only (Store) and then
                  F.Candidates.Is_Current (Tree, F.Candidates.Inventory_Of (Sealed)), "sealed tree differs");
      else
         Require (Seconds'Value (Arg (8)) > Clock and then Binding.Invocation_Id = Arg (7)
                  and then Binding.Task_Id = Arg (3) and then Binding.Generation = Arg (4)
                  and then Binding.Workspace_Id = Arg (6),
                  "expired lease or changed invocation");
         F.Candidates.Validate_Active (Store, Sealed, Status);
         Checked;
      end if;
      Require (F.Stores.Project_Id (Store) = Repair_Projects.Native_Id (Root)
               and then Binding.Project_Id = F.Stores.Project_Id (Store)
               and then F.Candidates.Identity (Sealed) = Candidate
               and then R.Get (Runtime, "current_workspace") = T (Binding.Workspace_Id)
               and then R.Get (Runtime, "generation") = T (Binding.Generation)
               and then R.Get (Runtime, "state") = "verification"
               and then R.Get (Settings, "scalar.execution.confine_writes") = "true"
               and then R.Get (Settings, "scalar.work.integrate") = "qualified"
               and then F.Verification.Profile_Of (Store, Task_Id) = Profile
               and then R.Get (Settings, "profile." & Profile) =
                 (if Audit then "receipts[timeout=60, keep=whole]: " & Checker else Repair_Projects.Summary_Check),
               "verification binding changed");
      if Audit then
         Require (Inspect or else Ada.Environment_Variables.Value ("HOME", "") = Home, "incorrect audit home");
         Pin (Checker, "0d8673e8b487973952dcbbccc77eaa485df169eb8110e08373a22c9bcafaa463");
      else
         declare
            Path : constant String := Ada.Environment_Variables.Value ("PATH", "");
         begin
            Require (Inspect or else (Path'Length > Tools'Length and then
                     Path (1 .. Tools'Length + 1) = Tools & ":"), "unbound build adapter");
         end;
         Pin (Tools & "/alr", "c36c2fa16e48163d2d71f25ff8a5653c4d31c16f3477aafbad8b2d4d67f08ef6");
      end if;
   end Validate;
begin
   pragma Compile_Time_Error (not F.Execution.Confined_Recheck_Build, "requires confined execution");
   if CLI.Argument_Count = 1 and then Arg (1) = "--self-test" then
      Self_Test;
      return;
   end if;
   Require (Repair_Projects.Project_Number (Root) in 2 | 5 and then Candidate'Length = 64,
            "invalid enrolled project");
   if Inspect then
      F.Stores.Open_To_Read (Store, Root, Status);
      Checked;
   else
      Require (Arg (5) = Repair_Projects.Native_Id (Root) and then
               Seconds'Value (Arg (8)) in Clock + 1 .. Clock + (if Audit then 300 else 2_100),
               "expected enrolled owner request");
      if Audit then
         Require (Ada.Environment_Variables.Value ("HOME", Home) = Home, "incorrect audit home");
         Ada.Environment_Variables.Set ("HOME", Home);
      end if;
      F.Stores.Open (Store, Root, Recovery, Status);
      Checked;
      Require (Recovery.Rolled_Forward = 0 and then Recovery.Rolled_Back = 0 and then Recovery.Partials_Removed = 0
               and then not Recovery.Index_Rebuilt and then Length (Recovery.Index_Unread) = 0, "store changed");
   end if;
   F.Candidates.Read (Store, Candidate, Sealed, Status);
   Checked;
   F.Stores.Read (Store, F.Tasks_Area, Task_Id & ".state", Runtime, Status);
   Checked;
   Previous := To_Unbounded_String (R.Get (Runtime, "current_verification"));
   F.Stores.Read (Store, F.Verification_Area, T (Previous), Proof, Status);
   Checked;
   Validate;
   Validate_Failure;
   Ada.Text_IO.Put_Line (Task_Id & " verified sealed inventory for " & T (Previous));
   if Inspect then
      Check_Refusal ("task", Task_Id & "-other");
      Check_Refusal ("generation", "0");
      Check_Refusal ("workspace", Tree & "/other");
      Check_Refusal ("workspace_source_sha256", "different");
      Check_Refusal ("passed", "true");
      Check_Refusal ("check.0002", "additional failure");
      if Audit and then not Namespace_Error (T (Output.Payload)) then
         Check_Refusal ("environment.HOME", "present");
      end if;
      Check_Refusal ("full_log.0001", "different");
   else
      F.Verification.Run_Profile (Store, Tx, Profile, Task_Id, Evidence, Passed, Status,
                                  Workspace => Tree, Complete_Logs => True);
      Checked;
      Validate;
      Require (Length (Evidence) > 0 and then Evidence /= Previous, "fresh verification missing");
      F.Stores.Commit (Store, Tx, Status);
      Checked;
      Ada.Text_IO.Put_Line (Task_Id & " retained " & T (Previous) & " new " & To_String (Evidence));
      Require (Passed, "independent check failed");
   end if;
   F.Stores.Close (Store);
exception
   when others =>
      if F.Stores.Is_Open (Store) then F.Stores.Close (Store); end if;
      raise;
end QM_Confined_Recheck;
