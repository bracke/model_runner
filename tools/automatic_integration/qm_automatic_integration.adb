with Ada.Calendar.Conversions;
with Ada.Command_Line;
with Ada.Exceptions;
with Ada.Streams.Stream_IO;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada.Text_IO;
with GNAT.OS_Lib;
with GNAT.SHA256;
with Interfaces;
with Quality_Manager.Candidates;
with Quality_Manager.Dispatch;
with Quality_Manager.Integration_Contexts;
with Quality_Manager.Integration_Contracts;
with Quality_Manager.Integrations.Runner;
with Quality_Manager.Model;
with Quality_Manager.Production;
with Quality_Manager.Results; use Quality_Manager.Results;
with Quality_Manager.Storage;
with Quality_Manager.Storage.Decoding;
with Quality_Manager.Storage.Schema;

--  One immutable candidate per enrollment. Only the coordinator can supply
--  the independent qualification, integration grant and fenced context.
procedure QM_Automatic_Integration is
   package CLI renames Ada.Command_Line;
   package S renames Quality_Manager.Storage;
   package C renames Quality_Manager.Integration_Contracts;
   package IC renames Quality_Manager.Integration_Contexts;
   package Native renames Quality_Manager.Integrations.Runner;
   package IO renames Ada.Streams.Stream_IO;
   use type Interfaces.Unsigned_64;
   use type Ada.Streams.Stream_Element_Offset;
   function Arg (N : Positive) return String renames CLI.Argument;
   function Text (U : Unbounded_String) return String renames To_String;
   procedure Log (Line : String) renames Ada.Text_IO.Put_Line;
   Blocked : exception;

   function Matches
     (Target : C.Binding; Project, Directory, Task_Id, Candidate, Issuer : String) return Boolean is
     (Target (C.Project) = Project and then Target (C.Project_Directory) = Directory
      and then Target (C.Task_Id) = Task_Id and then Target (C.Candidate) = Candidate
      and then Target (C.Issuer) = Issuer and then Target (C.Lease_Owner) = "coordinator:" & Issuer);

   procedure Self_Test is
      Binding : C.Binding;
      function Match return Boolean is (Matches (Binding, "p", "/project", "t", "c", "i"));
   begin
      if Match then raise Program_Error; end if;
      Binding (C.Project) := To_Unbounded_String ("p");
      Binding (C.Project_Directory) := To_Unbounded_String ("/project");
      Binding (C.Task_Id) := To_Unbounded_String ("t");
      Binding (C.Candidate) := To_Unbounded_String ("c");
      Binding (C.Issuer) := To_Unbounded_String ("i");
      Binding (C.Lease_Owner) := To_Unbounded_String ("coordinator:i");
      if not Match then raise Program_Error; end if;
      for Field in C.Binding_Field loop
         if Field in C.Project | C.Project_Directory | C.Task_Id | C.Candidate | C.Issuer | C.Lease_Owner then
            declare
               Saved : constant C.Text := Binding (Field);
            begin
               Binding (Field) := To_Unbounded_String ("substitute");
               if Match then raise Program_Error; end if;
               Binding (Field) := Saved;
            end;
         end if;
      end loop;
      Log ("Enrollment binding checks passed");
   end Self_Test;

   function Digest (Path : String) return String is
      File : IO.File_Type;
      Data : Ada.Streams.Stream_Element_Array (1 .. 65_536);
      Last : Ada.Streams.Stream_Element_Offset;
      Hash : GNAT.SHA256.Context := GNAT.SHA256.Initial_Context;
   begin
      IO.Open (File, IO.In_File, Path);
      while not IO.End_Of_File (File) loop
         IO.Read (File, Data, Last);
         if Last < Data'First then raise Program_Error with "short read"; end if;
         GNAT.SHA256.Update (Hash, Data (1 .. Last));
      end loop;
      IO.Close (File);
      return GNAT.SHA256.Digest (Hash);
   end Digest;

   procedure Poll (Apply : Boolean) is
      Database : constant String := Arg (2);
      Issuer : constant String := Arg (3);
      Directory : constant String := Arg (4);
      Project : constant String := Arg (5);
      Task_Id : constant String := Arg (6);
      Candidate : constant String := Arg (7);
      Runner : constant String := Arg (8);
      Runner_SHA : constant String := Arg (9);
      DB : S.Store;
      Status : Operation_Result;
      Work : Unbounded_String;
      Context : IC.Context;
      Adapter : Native.Adapter;
      Snapshot : Native.Task_Snapshot;

      procedure Require_Success is
      begin
         if Status.Kind /= Success then
            raise Program_Error with Status.Kind'Image & " " & Message (Status);
         end if;
      end Require_Success;

      procedure Open (Writable : Boolean) is
      begin
         S.Open (DB, Database, Writable, Status, Require_Existing => True);
         Require_Success;
         if S.Identity (DB) /= Issuer then raise Program_Error with "wrong coordinator"; end if;
      end Open;

      procedure Close is
      begin
         S.Close (DB, Status);
         Require_Success;
      end Close;

      function Discover return Boolean is
         use type Quality_Manager.Model.Work_State;
         Prefix : constant String := "active-dispatch:";
         Rows : S.Entity_Vectors.Vector;
         Mapping : S.Schema.Dispatch;
         Item : S.Schema.Work_Item;
         Evidence : Quality_Manager.Candidates.Evidence;
         Found : Unbounded_String;
      begin
         S.List (DB, S.Dispatch_Record, Rows, 100_000, Status);
         Require_Success;
         if Natural (Rows.Length) >= 100_000 then
            raise Blocked with "dispatch scan limit reached";
         end if;
         for Row of Rows loop
            if not Row.Terminal and then Index (Row.Entity_Key, Prefix) = 1 then
               S.Decoding.Decode_Active_Dispatch
                 (Row, Slice (Row.Entity_Key, Prefix'Length + 1, Length (Row.Entity_Key)), Mapping, Status);
               Require_Success;
               if Mapping.Native_Task_Id = Task_Id then
                  S.Decoding.Read_Work (DB, Text (Mapping.Work_Id), Item, Status);
                  Require_Success;
                  if Item.Project.Canonical_Path = Directory then
                     if Mapping.Work_Id /= Item.Work_Id or else Mapping.Logical_Remediation /= Item.Global_Remediation
                       or else Mapping.Improve_Task.Plan_Id /= Item.Improve_Plan_Id
                       or else Mapping.Improve_Task.Revision /= Item.Improve_Revision
                       or else Mapping.Improve_Task.Task_Id /= Item.Improve_Task_Id
                       or else Length (Mapping.Authorization_Id) = 0
                     then
                        raise Blocked with Task_Id & " inconsistent Improve dispatch";
                     end if;
                     if Length (Found) > 0 then raise Blocked with Task_Id & " ambiguous dispatch"; end if;
                     Found := Item.Work_Id;
                  end if;
               end if;
            end if;
         end loop;
         if Length (Found) = 0 then
            raise Blocked with Task_Id & " has no active Improve dispatch for this project. "
              & "Direct native runs cannot be adopted. Start with coordinator publication and execution.";
         end if;
         if Length (Work) > 0 and then Found /= Work then
            raise Blocked with Task_Id & " dispatch changed during poll";
         end if;
         Work := Found;
         S.Read_Candidate (DB, Text (Work), Evidence, Status);
         if Status.Kind = Not_Found then
            raise Blocked with Task_Id & " has no coordinator candidate evidence";
         end if;
         Require_Success;
         if Evidence.Work_Id /= Work or else Evidence.Candidate_Id /= Candidate
           or else Evidence.Native.Project_Id /= Project or else Evidence.Native.Task_Id /= Task_Id
         then
            raise Blocked with Task_Id & " coordinator candidate differs from enrollment";
         end if;
         if Length (Evidence.Integration_Operation) > 0 then
            Log (Task_Id & " integration already recorded for " & Candidate);
            return False;
         end if;
         S.Decoding.Read_Work (DB, Text (Work), Item, Status);
         Require_Success;
         if Item.State /= Quality_Manager.Model.Awaiting_Integration then
            Log (Task_Id & " coordinator state " & Item.State'Image);
            return False;
         end if;
         return True;
      end Discover;

      function Prepared return Boolean is
         Payload : Unbounded_String;
      begin
         S.Read_Work_Integration_Context (DB, Text (Work), Payload, Status);
         if Status.Kind in Not_Found | Not_Ready then
            Log ("Waiting for independent qualification and a prepared integration context");
            return False;
         end if;
         Require_Success;
         IC.Decode (Text (Payload), Context, Status);
         Require_Success;
         if Context.Work_Id /= Work
           or else not Matches (Context.Native, Project, Directory, Task_Id, Candidate, Issuer)
           or else Length (Context.Integration_Approval) = 0
         then
            raise Program_Error with "unbound integration request";
         end if;
         return True;
      end Prepared;
   begin
      if not Quality_Manager.Production.Hex (Candidate) or else not Quality_Manager.Production.Hex (Runner_SHA)
        or else Database (Database'First) /= '/' or else Directory (Directory'First) /= '/'
        or else Runner (Runner'First) /= '/' or else GNAT.OS_Lib.Is_Symbolic_Link (Runner)
        or else GNAT.OS_Lib.Is_Symbolic_Link (Database) or else Digest (Runner) /= Runner_SHA
      then
         raise Program_Error with "invalid enrollment or changed runner";
      end if;
      Open (False);
      if Discover and then Prepared then
         if Apply then
            --  Never promote a read-only observation. Reopen, rebind, then
            --  dispatch through the normal approval and replay journal.
            Close;
            Open (True);
            if Discover and then Prepared then
               Native.Initialize (Adapter, Runner, Directory);
               declare
                  Now : constant Interfaces.Unsigned_64 :=
                    Interfaces.Unsigned_64 (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock));
               begin
                  Quality_Manager.Dispatch.Integrate_Persisted
                    (DB, Adapter, Text (Work), "coordinator:" & Issuer, Now, Now + 3_600, Snapshot, Status);
                  Require_Success;
                  Log (Task_Id & " qualified operation reconciled for " & Candidate);
               end;
            end if;
         else
            Log (Task_Id & " prepared context found. Dispatch still requires live authorization.");
         end if;
      end if;
      Close;
   exception
      when others =>
         if S.Is_Open (DB) then S.Close (DB, Status); end if;
         raise;
   end Poll;
begin
   if CLI.Argument_Count = 1 and then Arg (1) = "--self-test" then
      Self_Test;
   elsif CLI.Argument_Count = 9 and then Arg (1) in "--inspect" | "--poll" then
      Poll (Arg (1) = "--poll");
   else
      raise Constraint_Error with "--inspect|--poll DB ISSUER ROOT PROJECT TASK CANDIDATE RUNNER RUNNER_SHA256";
   end if;
exception
   when Error : Blocked =>
      Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, "Blocked: " & Ada.Exceptions.Exception_Message (Error));
      CLI.Set_Exit_Status (3);
   when Error : others =>
      Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, Ada.Exceptions.Exception_Message (Error));
      CLI.Set_Exit_Status (CLI.Failure);
end QM_Automatic_Integration;
