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

with Model_Runner.Framework.Events;
with Verified_Replans;
with Working_Replan;
procedure QM_Retire_Verified is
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
   package V renames Verified_Replans;
   package Events renames F.Events;
   use type Events.Event_Kind;
   use type C.Execution;
   Inspect : constant Boolean := Ada.Command_Line.Argument_Count = 2 and then Arg (1) = "--inspect";
   package W renames Working_Replan;
   Working : constant Boolean := (if Inspect then Arg (2) = "replacement" else Arg (1) = W.Candidate);
   Audit : constant Boolean := Working or else (if Inspect then Arg (2) = "audit" else Arg (1) = V.Audit_Id);
   Root : constant String := "/home/bent/Projekte/Ada/" & V.Project (Audit);
   Base : constant String := Root & "/.model_runner/";
   Space : constant String := (if Working then W.Space else V.Workspace (Audit));
   Task_Id : constant String := (if Working then W.Task_Id else V.Task_Id (Audit));
   Subject : constant String := (if Working then W.Candidate else V.Candidate (Audit));
   Digest : constant String := (if Working then W.Archive else V.Archive (Audit));
   Path : constant String := "/home/bent/.local/share/quality-manager/archives/" &
     V.Project (Audit) & "-" & Task_Id & "-" & Space & ".zip";
   Reason : constant String := "Stale assessment. Archived " & Space & " SHA256 " & Digest;
   Store : S.Store;
   Tx : S.Transaction;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;
   State : R.Item;
   Sealed : C.Descriptor;
   procedure Require (OK : Boolean; Why : String) is
   begin
      if not OK then raise Program_Error with Why; end if;
   end Require;
   procedure Check is
   begin
      if E.Is_Error (Status) then
         raise Program_Error with E.Diagnostic_Code (Status.Code) & " " & E.Text_Of (Status, "detail");
      end if;
   end Check;
   procedure Match (Name, Expected : String) is
   begin
      Require (GNAT.OS_Lib.Normalize_Pathname (Name) = Name and then File_Hash (Name) = Expected,
               "changed evidence " & Name);
   end Match;
   procedure Inputs is
   begin
      if Working then
         declare
            List : Ada.Text_IO.File_Type;
         begin
            Match (Path, Digest);
            Match (Path & ".sha256", W.Inputs);
            Ada.Text_IO.Open (List, Ada.Text_IO.In_File, Path & ".sha256");
            while not Ada.Text_IO.End_Of_File (List) loop
               declare
                  Line : constant String := Ada.Text_IO.Get_Line (List);
               begin
                  Require (Line'Length > 66 and then Line (65 .. 66) = "  ", "invalid archive manifest");
                  Match (Base & Line (67 .. Line'Last), Line (1 .. 64));
               end;
            end loop;
            Ada.Text_IO.Close (List);
            Match (Path & ".sha256", W.Inputs);
            Match (Root & "/docs/phase12/supervised-audit.md",
                   "45fc7ab706e6fb509993b6fcae9d4d423c96f8e840c8f64c1a61f5c817c8a870");
            Match (Root & "/docs/phase12/supervised-proof.txt",
                   "3a47507105e3014a398840999e1decedaa6e112a4c0faf8d6b5142ae828cedab");
         end;
      elsif Audit then
         Match (Base & "tasks/TASK-198.rec",
                "472478eb71d41aadca3d5254757973652223e37c26b306fca865671d77742894");
         Match (Base & "tasks/TASK-198.state.rec",
                "0c99fb38a798267cb679f8963f4311eaba091c696871bf639c05e4ecde5d2f81");
         Match (Base & "workspaces/WS-000010.rec",
                "c82da0acd76a0678aa1b686958c1a1ce3edc483e7aa360eae300d628343589db");
         Match (Base & "workspaces/WS-000010/base/docs/phase12/supervised-audit.md",
                "45fc7ab706e6fb509993b6fcae9d4d423c96f8e840c8f64c1a61f5c817c8a870");
         Match (Base & "workspaces/WS-000010/tree/docs/phase12/supervised-audit.md",
                "fe365fce66e8f0df0fccfe95d179b96d51c3ccc4bb31dd1b86d45cccc869e1ac");
         Match (Base & "verification/VER-000210.rec",
                "16acdab0dee33ef7b23fdf414e6fa568fac690088f159435c34c3dbe54803bc3");
         Match (Base & "verification/VER-000211.rec",
                "70eb0c15ab40ff095e7459b4f2ce3e2409b0282377b1528de02cdcb803e9af95");
         Match (Base & "results/RES-001403E633F4CFF4.rec",
                "e6f871a2babf4fec66664c846d910815983c10da421890b90ffeceb5fe1a1f6f");
         Match (Base & "results/RES-E17517777D20E601.rec",
                "6bc26d4ea5b50030c3c41aca81ae388526c741f629415950cd201dd3074da816");
         Match (Base & "workspaces/WS-000010/tree/docs/phase12/supervised-proof.txt",
                "3a47507105e3014a398840999e1decedaa6e112a4c0faf8d6b5142ae828cedab");
         Match (Root & "/docs/phase12/supervised-audit.md",
                "45fc7ab706e6fb509993b6fcae9d4d423c96f8e840c8f64c1a61f5c817c8a870");
      else
         Match (Base & "tasks/TASK-002.rec",
                "1bf87ddcb02aea3cda5f44ebe3018b3125c177df7726100c597fb51d247f2379");
         Match (Base & "tasks/TASK-002.state.rec",
                "1bae4be90b69632d75356a17a19b9fd4be275412aa095a5f1aedb24a18655069");
         Match (Base & "workspaces/WS-000023.rec",
                "2ba3808367b1587449e1f48de2374a6ad2d5cd162ffdca730b4350141daedc4d");
         Match (Base & "workspaces/WS-000023/base/src/ada_quality_summary-criteria.adb",
                "b6b6671d50e81485b00211981b02e73d58327d88315cc76b70206003324181ad");
         Match (Base & "workspaces/WS-000023/tree/src/ada_quality_summary-criteria.adb",
                "1d24d960a6daea5abb4c3704fc901149d51692b53a257f8a0da18ad4c547a145");
         Match (Base & "verification/VER-000024.rec",
                "becb55fc4ba43d50204d71ebdbd9936348745fbe9fbb3a5afc48f87e0af6bfa6");
         Match (Base & "verification/VER-000025.rec",
                "eb98bbc66993176873298b3507b4bf326119c342f76a77cbb21568a48510ec95");
         Match (Base & "verification/VER-000026.rec",
                "05ea7c47c54878490f120561ce3f57af2c9f38cc177fb469bd61d679e49e3fe9");
         Match (Base & "results/RES-F979C2775ACF1132.rec",
                "3646637cbf4d8e9ad72d511720b8768e71db1ef8ec805c0790ba5cbd4c6f35ae");
         Match (Base & "results/RES-2E3828735DCB12F9.rec",
                "1226578836b1b264b0775bea84599caa5eefef184e795c162d4d4218dc3da1e4");
         Match (Base & "results/RES-27D654BE9914E7C6.rec",
                "d7552b53c5793933c56af7036f28787c948d9dfd28aa83c4d0b99c85bad66428");
         Match (Root & "/src/ada_quality_summary-criteria.adb",
                "b6b6671d50e81485b00211981b02e73d58327d88315cc76b70206003324181ad");
      end if;
      Require (F.Workspaces.Active_For (Store, Task_Id) = Space and then
               F.Workspaces.Every_Active (Store, Task_Id).Last_Index = 1, "ambiguous workspace");
   end Inputs;
   function Recorded return Boolean is
      History : constant Events.Event_List := Events.Latest (Store, 1024);
   begin
      for I in reverse 1 .. Events.Length (History) loop
         declare
            Event : constant Events.Event := Events.Element (History, I);
         begin
            if Event.Subject = Task_Id and then Event.Known and then Event.Kind = Events.Task_Cancelled then
               return Event.Detail = "verification -> cancelled by quality-manager: " & Reason;
            end if;
         end;
      end loop;
      return False;
   end Recorded;
begin
   if Inspect then
      Require (Arg (2) in "summary" | "audit" | "replacement", "unknown archive");
      S.Open_To_Read (Store, Root, Status);
      Check;
   else
      Require (Ada.Command_Line.Argument_Count = 3 and then Arg (1) = Subject
               and then Seconds'Value (Arg (3)) > Clock, "invalid retirement request");
      Match (Path, Digest);
      S.Open (Store, Root, Recovery, Status);
      Check;
      Require (Recovery.Rolled_Forward = 0 and then Recovery.Rolled_Back = 0
               and then Recovery.Partials_Removed = 0 and then not Recovery.Index_Rebuilt
               and then Length (Recovery.Index_Unread) = 0, "native recovery changed store");
   end if;
   Require (S.Project_Id (Store) = V.Native (Audit), "wrong project");
   S.Read (Store, F.Tasks_Area, Task_Id & ".state", State, Status);
   Check;
   Require (R.Get (State, "generation") = "1" and then R.Get (State, "current_workspace") = Space
            and then R.Get (State, "current_verification") = (if Working then W.Proof else V.Proof (Audit)),
            "different subject");
   C.Read (Store, Subject, Sealed, Status);
   Check;
   declare
      Binding : constant C.Execution := C.Execution_Of (Sealed);
   begin
      Require (Binding = C.Execution'(To_Unbounded_String (V.Native (Audit)), To_Unbounded_String (Task_Id),
               To_Unbounded_String ("1"), To_Unbounded_String (Space), Binding.Invocation_Id)
               and then Length (Binding.Invocation_Id) > 0 and then (Inspect or else Binding.Invocation_Id = Arg (2)),
               "different execution");
   end;
   if Inspect then
      Inputs;
      Require (R.Get (State, "state") = "verification" and then
               C.Is_Current (Base & "workspaces/" & Space & "/tree", C.Inventory_Of (Sealed)), "different inventory");
      S.Close (Store);
      Ada.Text_IO.Put_Line ("verified " & Task_Id);
      return;
   end if;
   if R.Get (State, "state") = "verification" then
      C.Validate_Active (Store, Sealed, Status);
      Check;
      Inputs;
      Match (Path, Digest);
      Require (Seconds'Value (Arg (3)) > Clock + 30, "insufficient lease");
      F.Tasks.Move (Store, Tx, Task_Id, "cancelled", Reason, Status => Status, Actor => "quality-manager");
      Check;
      S.Commit (Store, Tx, Status);
      Check;
      S.Read (Store, F.Tasks_Area, Task_Id & ".state", State, Status);
      Check;
   end if;
   Require (R.Get (State, "state") = "cancelled" and then F.Workspaces.Active_For (Store, Task_Id) = ""
            and then Recorded, "missing retirement event");
   S.Close (Store);
   Ada.Text_IO.Put_Line ("archived " & Digest);
exception
   when others =>
      if S.Is_Open (Store) then S.Close (Store); end if;
      raise;
end QM_Retire_Verified;
