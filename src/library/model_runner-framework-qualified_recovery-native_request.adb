separate (Model_Runner.Framework.Qualified_Recovery)
procedure Native_Request
  (Item : Stores.Store; Value : Recovery_Claims.Claim; Bound : out R.Item;
   Candidate : out Candidates.Descriptor; Originals : out IP.Descriptor; Status : out E.Error_Info;
   Restored : Name_Lists.Vector := Name_Lists.Empty_Vector)
is
   Original, Preimage, Outcome, Config, Definition, Effective : R.Item;
   Historical, Active, Integrated_Source : Unbounded_String;
   Execution : Candidates.Execution;
   Workspace : Workspaces.Workspace;
   Empty_Candidate : Candidates.Descriptor;
   Empty_Originals : IP.Descriptor;

   function Task_Unchanged return Boolean
   is (R.Get (Original, "task_revision") = R.Fingerprint_Of (Definition)
       and then R.Get (Effective, "runtime.generation") = To_String (Execution.Generation)
       and then Tasks.Counts_As (Item, Tasks.State_Of (Item, To_String (Execution.Task_Id))) in
         "complete" | "failed" | "blocked" | "verification");

   procedure Read_Originals is
   begin
      Qualified_Integration.Read_Authorization
        (Item, To_String (Value.Integration_Operation), Historical, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      R.Parse (To_String (Historical), "original qualified authorization", Original, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      IP.Read (Item, To_String (Value.Integration_Operation), Originals, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      R.Parse (IP.Encoded (Originals), "original qualified preimages", Preimage, Status);
      if E.Is_Ok (Status) then
         if IP.Identity (Originals) /= To_String (Value.Preimage_SHA256)
           or else R.Get (Preimage, "request") /= To_String (Historical)
           or else R.Get (Preimage, "request_sha256") /= AC.Request_SHA256 (AC.Integration, Original)
           or else R.Get (Original, "execution_operation") /= To_String (Value.Execution_Operation)
         then
            Refuse ("recovery originals do not bind the actual original integration authorization", Status);
         end if;
      end if;
   end Read_Originals;

   procedure Check_Execution is
   begin
      Candidates.Read (Item, R.Get (Original, "candidate"), Candidate, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Execution := Candidates.Execution_Of (Candidate);
      Workspaces.Read (Item, To_String (Execution.Workspace_Id), Workspace, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Workspaces.Active_Workspace (Item, To_String (Execution.Task_Id), Active, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Tasks.Definition (Item, To_String (Execution.Task_Id), Definition, Status);
      if E.Is_Ok (Status) then
         Tasks.Effective (Item, To_String (Execution.Task_Id), Effective, Status);
      end if;
      if E.Is_Error (Status) then
         return;
      elsif Length (Active) /= 0 or else To_String (Workspace.Status) /= "integrated"
        or else R.Get (Original, "project") /= To_String (Execution.Project_Id)
        or else R.Get (Original, "task") /= To_String (Execution.Task_Id)
        or else R.Get (Original, "generation") /= To_String (Execution.Generation)
        or else R.Get (Original, "workspace") /= To_String (Execution.Workspace_Id)
        or else R.Get (Original, "invocation") /= To_String (Execution.Invocation_Id)
        or else not Task_Unchanged
      then
         Refuse ("recovery requires the exact ended integration and unchanged task execution generation", Status);
         return;
      end if;
      Candidates.Validate_Overlay (Item, Candidate, IP.Source_Root (Item, Originals), Restored, Status);
   end Check_Execution;

   procedure Check_Applied_Modes is
      Count : constant Natural := Natural'Value (R.Get (Preimage, "file_count"));
      Seen : Natural := 0;
   begin
      for Index in 1 .. Count loop
         declare
            Key : constant String := "file." & Image (Interfaces.Unsigned_64 (Index)) & ".";
            Done : constant Boolean := Restored.Contains (R.Get (Preimage, Key & "path"));
            Expected : constant String :=
              (if not Done then R.Get (Preimage, Key & "applied_mode")
               elsif R.Get (Preimage, Key & "present") = "true" then R.Get (Preimage, Key & "mode") else "absent");
            Path : constant String := Hostkit.Fs.Join (R.Get (Original, "project_directory"),
                                                      R.Get (Preimage, Key & "path"));
            Known : Boolean;
            Mode : Natural;
         begin
            if Done then
               Seen := Seen + 1;
            end if;
            if Expected = "absent" then
               if Ada.Directories.Exists (Path) or else Hostkit.Fs.Is_Link (Path) then
                  Refuse ("a candidate removal was replaced after integration", Status);
                  return;
               end if;
            else
               Mode := Hostkit.Metadata.File_Permission_Bits (Path, Known);
               if not Known or else Image (Interfaces.Unsigned_64 (Mode)) /= Expected then
                  Refuse ("an integrated file's permissions changed after application", Status);
                  return;
               end if;
            end if;
         end;
      end loop;
      if Seen /= Natural (Restored.Length) then
         Refuse ("restoration progress contains a path outside the exact original native journal", Status);
      end if;
   end Check_Applied_Modes;

   procedure Read_Policy is
   begin
      Configuration_Records.Read (Item, Config, Status);
      if E.Is_Ok (Status) then
         if R.Schema_Id (Config) /= Schemas.Qualified_Configuration_Schema
           or else R.Get (Config, "scalar.work.integrate") /= "qualified"
           or else R.Get (Config, "scalar.work.isolation") /= "workspace"
           or else R.Get (Config, "scalar.execution.confine_writes") /= "true"
         then
            Refuse ("recovery requires the current explicit confined qualified policy", Status);
         end if;
      end if;
   end Read_Policy;

   procedure Bind_Fields is
   begin
      Bound := R.Create ("model_runner.qualified-recovery-request", 1, To_String (Value.Recovery_Operation), 1);
      R.Set (Bound, "integration_request", To_String (Historical));
      R.Set (Bound, "integration_request_sha256", AC.Request_SHA256 (AC.Integration, Original));
      R.Set (Bound, "integration_outcome_sha256", GNAT.SHA256.Digest (R.Get (Outcome, "outcome")));
      R.Set (Bound, "preimage_sha256", IP.Identity (Originals));
      R.Set (Bound, "integrated_source", To_String (Integrated_Source));
      R.Set (Bound, "failure_id", To_String (Value.Failure_Id));
      R.Set (Bound, "failure_sha256", To_String (Value.Failure_SHA256));
      R.Set (Bound, "recovery_operation", To_String (Value.Recovery_Operation));
      R.Set (Bound, "coordinator_policy", To_String (Value.Coordinator_Policy));
      R.Set (Bound, "lease_resource", To_String (Value.Lease_Resource));
      R.Set (Bound, "lease_owner", To_String (Value.Lease_Owner));
      R.Set (Bound, "fence", Image (Value.Fence));
      for Key of Name_Lists.Vector'(["project", "project_directory", "task", "task_revision", "generation",
                                    "workspace", "invocation", "execution_operation", "integration_operation"])
      loop
         R.Set (Bound, Key, R.Get (Original, Key));
      end loop;
      R.Set (Bound, "issuer", R.Get (Config, "scalar.work.qualification_issuer"));
      R.Set (Bound, "verifier_sha256", R.Get (Config, "scalar.work.qualification_program_sha256"));
      R.Set (Bound, "configuration", R.Fingerprint_Of (Config));
   end Bind_Fields;
begin
   Candidate := Empty_Candidate;
   Originals := Empty_Originals;
   if not Stores.Is_Open (Item) or else Stores.Is_Read_Only (Item) or else not Recovery_Claims.Valid (Value) then
      Refuse ("recovery requires complete explicit references and an exclusive native store", Status);
      return;
   end if;
   Read_Policy;
   if E.Is_Ok (Status) then
      Read_Originals;
   end if;
   if E.Is_Ok (Status) then
      Read_Integration_Outcome (Item, Original, Outcome, Integrated_Source, Status);
   end if;
   if E.Is_Ok (Status) then
      Check_Execution;
   end if;
   if E.Is_Ok (Status) then
      Check_Applied_Modes;
   end if;
   if E.Is_Ok (Status) then
      Bind_Fields;
   else
      Candidate := Empty_Candidate;
      Originals := Empty_Originals;
   end if;
exception
   when Constraint_Error | Ada.Directories.Name_Error | Ada.Directories.Use_Error =>
      Candidate := Empty_Candidate;
      Originals := Empty_Originals;
      Refuse ("recovery native evidence is unavailable or incompatible", Status);
end Native_Request;
