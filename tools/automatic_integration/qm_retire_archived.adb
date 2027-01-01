with Ada.Calendar.Conversions;
with Ada.Command_Line;
with Ada.Streams.Stream_IO;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada.Text_IO;
with GNAT.OS_Lib;
with GNAT.SHA256;
with Interfaces;
with Model_Runner.Errors;
with Model_Runner.Framework.Candidates;
with Model_Runner.Framework.Records;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Tasks;
with Model_Runner.Framework.Workspaces;

--  Only the two explicitly approved archives are eligible.
procedure QM_Retire_Archived is
   subtype Seconds is Interfaces.Unsigned_64;
   use type Seconds;
   package IO renames Ada.Streams.Stream_IO;
   use type Ada.Streams.Stream_Element_Offset;
   function Clock return Seconds is (Seconds (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock)));
   function File_Hash (Path : String) return String is
      File : IO.File_Type;
      Data : Ada.Streams.Stream_Element_Array (1 .. 65_536);
      Last : Ada.Streams.Stream_Element_Offset;
      Hasher : GNAT.SHA256.Context := GNAT.SHA256.Initial_Context;
   begin
      IO.Open (File, IO.In_File, Path);
      while not IO.End_Of_File (File) loop
         IO.Read (File, Data, Last);
         if Last < Data'First then raise Program_Error with "short read"; end if;
         GNAT.SHA256.Update (Hasher, Data (1 .. Last));
      end loop;
      IO.Close (File);
      return GNAT.SHA256.Digest (Hasher);
   end File_Hash;

   package F renames Model_Runner.Framework;
   package R renames F.Records;
   package S renames F.Stores;
   package C renames F.Candidates;
   package E renames Model_Runner.Errors;
   function Arg (N : Positive) return String renames Ada.Command_Line.Argument;
   function B (V : String) return Unbounded_String renames To_Unbounded_String;
   Audit : constant Boolean := Ada.Command_Line.Argument_Count = 3 and then
     Arg (1) = "f36870b7308bfcef247c5532bff4dafd68d1ce52a784ec1fbc25a0b58a0ade17";
   Name : constant String := (if Audit then "quality_manager" else "ada_quality_summary");
   Root : constant String := "/home/bent/Projekte/Ada/" & Name;
   Storage : constant String := Root & "/.model_runner/";
   Project : constant String := (if Audit then "PROJECT-DDC29E274AA8596A" else "PROJECT-FF3877DFA1A68D6C");
   Task_Id : constant String := (if Audit then "TASK-197" else "TASK-001");
   Generation : constant String := (if Audit then "2" else "22");
   Space : constant String := (if Audit then "WS-000009" else "WS-000022");
   Dir : constant String := Storage & "workspaces/" & Space;
   Unit_Name : constant String :=
     (if Audit then "/docs/phase12/supervised-audit.md" else "/src/ada_quality_summary-criteria.adb");
   Archive : constant String :=
     "/home/bent/.local/share/quality-manager/archives/" & Name & "-" & Task_Id & "-" & Space & ".zip";
   Digest : constant String :=
     (if Audit then "d7101ec7a3dae1d70395853cd035485e5b4303b54183876ae4cf9cb52feaa3f0"
      else "487ee9adc92f89711241f2b70dbd9ca13454ec315bb73602821029ab3fa4b758");
   Reason : constant String := "Stale assessment. Archived " & Space & " SHA256 " & Digest;
   Store : S.Store;
   Tx : S.Transaction;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;
   State : R.Item;
   Sealed : C.Descriptor;
   use type C.Execution;
   procedure Require (OK : Boolean) is
   begin
      if not OK then raise Program_Error with "archived repair binding differs"; end if;
   end Require;
   procedure Check is
   begin
      if E.Is_Error (Status) then raise Program_Error with E.Diagnostic_Code (Status.Code); end if;
   end Check;
   procedure Match (Name, Expected : String) is
   begin
      Require (not GNAT.OS_Lib.Is_Symbolic_Link (Name) and then File_Hash (Name) = Expected);
   end Match;
begin
   Require (Ada.Command_Line.Argument_Count = 3 and then
            (Audit or else Arg (1) = "401f005aa01018310fac88f990ac74ccc493c5c153e13461034c00774e3dbba7")
            and then Seconds'Value (Arg (3)) > Clock);
   Match (Archive, Digest);
   S.Open (Store, Root, Recovery, Status);
   Check;
   Require (S.Project_Id (Store) = Project);
   C.Read (Store, Arg (1), Sealed, Status);
   Check;
   Require (C.Execution_Of (Sealed) =
            C.Execution'(B (S.Project_Id (Store)), B (Task_Id), B (Generation), B (Space), B (Arg (2))));
   S.Read (Store, F.Tasks_Area, Task_Id & ".state", State, Status);
   Check;
   Require (R.Get (State, "generation") = Generation and then R.Get (State, "current_workspace") = Space);
   if Audit then
      Require (R.Get (State, "current_verification") = "VER-000209");
      Match (Storage & "verification/VER-000206.rec",
             "67e51f9f6afec7212310dab9c663b0875725b0d57bbe7cbee2016d033a37d96e");
      Match (Storage & "verification/VER-000207.rec",
             "4c4859f964d15b80c35c0b29242d3aff805cad5f20d0b93a3711566ba69d6177");
      Match (Storage & "verification/VER-000208.rec",
             "247547b6407e8a414bb44ee5a5d13d108895414e0ea33f1d32b91f3781b33468");
      Match (Storage & "verification/VER-000209.rec",
             "9951c066b57304644a06189e1f3f3f9c933361076d28f8bd5a334482169c4b41");
      Match (Storage & "results/RES-001403E633F4CFF4.rec",
             "e6f871a2babf4fec66664c846d910815983c10da421890b90ffeceb5fe1a1f6f");
      Match (Storage & "results/RES-C9FF38AEDB5704A1.rec",
             "6dcf2417d66f362ec094a7875395d997d5b36eb1541f9fe9c117590531daf847");
      Match (Storage & "results/RES-E17517777D20E601.rec",
             "6bc26d4ea5b50030c3c41aca81ae388526c741f629415950cd201dd3074da816");
      Match (Storage & "tasks/TASK-197.rec",
             "b6173e783f86c6107c9fc2914ece725081bfc01932ce03c307c96808bf916ef7");
      Match (Root & "/alire.toml", "61f4b19076f989db5f28452a7a4808c5996426b964d9c16014555b4f9d759dd6");
   else
      Match (Storage & "verification/VER-000023.rec",
             "1301351f100ac0398cbce0d6d2fa9115748fea65aa15805bdd5cbe637f887ff6");
      Match (Storage & "results/RES-2E3828735DCB12F9.rec",
             "1226578836b1b264b0775bea84599caa5eefef184e795c162d4d4218dc3da1e4");
   end if;
   if R.Get (State, "state") = "verification" then
      C.Validate_Active (Store, Sealed, Status);
      Check;
      if Audit then
         Match (Storage & "tasks/TASK-197.state.rec",
                "9a1a6d2a9f4ee22c3ccb67c92c3e5f0ca874c0d69b426b3ebc545c0d066ade27");
         Match (Storage & "workspaces/WS-000009.rec",
                "e688260fe03ad27868cbc9fe29aa0872f5d62735267a64b7bcfdab7298654475");
         Match (Dir & "/base" & Unit_Name, "45fc7ab706e6fb509993b6fcae9d4d423c96f8e840c8f64c1a61f5c817c8a870");
         Match (Dir & "/tree" & Unit_Name, "fe365fce66e8f0df0fccfe95d179b96d51c3ccc4bb31dd1b86d45cccc869e1ac");
         Match (Root & Unit_Name, "45fc7ab706e6fb509993b6fcae9d4d423c96f8e840c8f64c1a61f5c817c8a870");
      else
         Match (Storage & "tasks/TASK-001.state.rec",
                "d70f3f62182058d588dabfd8a75a1ce1942fc95759c9c79107e0fc42c9fb6dbe");
         Match (Dir & "/base" & Unit_Name, "b6b6671d50e81485b00211981b02e73d58327d88315cc76b70206003324181ad");
         Match (Dir & "/tree" & Unit_Name, "e7705143583db8bceba8658911d960e74fbe5b17ea2b097a2a2fc85fc94f3c7d");
         Match (Root & Unit_Name, "b6b6671d50e81485b00211981b02e73d58327d88315cc76b70206003324181ad");
      end if;
      Require (F.Workspaces.Active_For (Store, Task_Id) = Space);
      F.Tasks.Move (Store, Tx, Task_Id, "failed", Reason, Status => Status, Actor => "quality-manager");
      Check;
      Match (Archive, Digest);
      Require (Seconds'Value (Arg (3)) > Clock);
      S.Commit (Store, Tx, Status);
      Check;
      S.Read (Store, F.Tasks_Area, Task_Id & ".state", State, Status);
      Check;
   end if;
   Require (R.Get (State, "state") = "failed" and then R.Get (State, "current_failure") = Reason
            and then F.Workspaces.Active_For (Store, Task_Id) = "");
   S.Close (Store);
   Ada.Text_IO.Put_Line ("archived " & Digest);
exception
   when others =>
      if S.Is_Open (Store) then S.Close (Store); end if;
      raise;
end QM_Retire_Archived;
