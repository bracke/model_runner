separate (Model_Runner.Framework.Qualified_Integration)
procedure Native_Request
  (Item : Stores.Store; Value : Claim; Bound : out R.Item; Candidate : out Candidates.Descriptor;
   Status : out E.Error_Info)
is
   Operation : Ops.Operation_View;
   Original : Ops.Request_Binding;
   Config, Definition : R.Item;
   Execution : Candidates.Execution;
   Doc : J.Document;
   Error : Jsonlib.Errors.Error_Info;
   Empty : Candidates.Descriptor;
   Workspace : Workspaces.Workspace;
   Original_Source : Candidates.Source_Inventory;

   function Same (Key, Expected : String) return Boolean is
      Node : constant J.Node := J.Member (Doc, J.Root (Doc), Key);
   begin
      return J.Is_Present (Node) and then J.Kind (Doc, Node) = J.String_Value
        and then J.As_String (Doc, Node) = Expected;
   end Same;

   procedure Check_Receipt (Id, Stage : String) is
      Receipt : Rs.Result;
   begin
      Rs.Read (Item, Id, Receipt, Status);
      if E.Is_Error (Status) then
         return;
      elsif Length (Receipt.Retired) /= 0 or else Rs.Identifier_Of (Receipt) /= Id
        or else To_String (Receipt.Producer) /= Ops.Producer_Prefix & Stage
        or else Receipt.Provenance /= Value.Execution_Operation or else Receipt.References /= Execution.Task_Id
      then
         Refuse ("original headless execution evidence is retired or mismatched", Status);
      end if;
   end Check_Receipt;
   function Outcome_Matches return Boolean is
     (Same ("operation_id", To_String (Value.Execution_Operation))
     and then Same ("project_identity", To_String (Execution.Project_Id))
     and then Same ("task_id", To_String (Execution.Task_Id))
     and then Same ("task_revision", To_String (Original.Task_Revision))
     and then Same ("source_fingerprint", To_String (Original.Source_Fingerprint))
     and then Same ("execution_policy", To_String (Original.Execution_Policy))
     and then Same ("execution_generation", To_String (Execution.Generation))
     and then Same ("workspace_id", To_String (Execution.Workspace_Id))
     and then Same ("audit_reference", To_String (Execution.Invocation_Id))
     and then Same ("execution_state", "awaiting_integration") and then Same ("result", "success"));

   procedure Read_Configuration is
   begin
      Cfg.Read (Item, Config, Status);
      if E.Is_Error (Status) then
         return;
      elsif R.Schema_Id (Config) /= Schemas.Qualified_Configuration_Schema
        or else R.Get (Config, "scalar.work.integrate") /= "qualified"
        or else R.Get (Config, "scalar.work.isolation") /= "workspace"
        or else R.Get (Config, "scalar.execution.confine_writes") /= "true"
      then
         Refuse ("qualified integration requires the explicit confined native policy", Status);
         return;
      end if;
   end Read_Configuration;

   procedure Read_Candidate is
   begin
      Candidates.Read (Item, To_String (Value.Candidate_Id), Candidate, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Candidates.Validate_Active (Item, Candidate, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Execution := Candidates.Execution_Of (Candidate);
      Workspaces.Read (Item, To_String (Execution.Workspace_Id), Workspace, Status);
      if E.Is_Error (Status) then
         return;
      end if;
   end Read_Candidate;

   procedure Read_Original_Journal is
   begin
      Ops.Read (Item, To_String (Value.Execution_Operation), Operation, Status);
      if E.Is_Error (Status) then
         return;
      elsif not Operation.Has_Intent or else not Operation.Has_Invoking or else not Operation.Has_Outcome then
         Refuse ("qualified integration requires the complete original headless execution journal", Status);
         return;
      end if;
      Ops.Decode_Request (To_String (Operation.Request_Text), Original, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Check_Receipt (To_String (Operation.Intent_Id), "intent");
      if E.Is_Ok (Status) then
         Check_Receipt (To_String (Operation.Outcome_Id), "outcome");
      end if;
      if E.Is_Error (Status) then
         return;
      end if;
   end Read_Original_Journal;

   procedure Check_Original_Bindings is
   begin
      Tasks.Definition (Item, To_String (Execution.Task_Id), Definition, Status);
      if E.Is_Error (Status) then
         return;
      elsif Original.Operation_Id /= Value.Execution_Operation or else not Original.Noninteractive
        or else Original.Task_Id /= Execution.Task_Id or else Operation.Task_Id /= Execution.Task_Id
        or else Original.Project_Identity /= Execution.Project_Id
        or else To_String (Original.Project_Directory) /=
          Ada.Directories.Full_Name (Ada.Directories.Containing_Directory (Stores.Root (Item)))
        or else To_String (Original.Task_Revision) /= R.Fingerprint_Of (Definition)
        or else To_String (Original.Execution_Policy) /= R.Fingerprint_Of (Config)
        or else Original.Source_Fingerprint = ""
        or else (To_String (Original.Source_Fingerprint) /= Repository.Graph_Fingerprint (Repository.Now (Item))
                 and then To_String (Original.Source_Fingerprint) /=
                   Repository.Legacy_Revision (Item, To_String (Execution.Workspace_Id), Registered => True))
      then
         Refuse ("original native baseline, task revision or execution policy no longer matches", Status);
         return;
      end if;
   end Check_Original_Bindings;

   procedure Check_Original_Outcome is
   begin
      Jsonlib.Parsers.Parse
        (To_String (Operation.Outcome), Doc, Error,
         (Max_Depth => 8, Max_Length => 65_536, Duplicates => Jsonlib.Parsers.Refuse_Duplicates));
      if Jsonlib.Errors.Failed (Error) or else J.Kind (Doc, J.Root (Doc)) /= J.Object_Value then
         Refuse ("original native execution outcome is not complete versioned JSON", Status);
         return;
      end if;
      declare
         Version : constant J.Node := J.Member (Doc, J.Root (Doc), "schema_version");
      begin
         if not J.Is_Present (Version) or else J.Kind (Doc, Version) /= J.Integer_Value
           or else J.As_Integer (Doc, Version) /= 1 or else not Same ("kind", "work-operation")
         then
            Status := E.Make (E.Framework_Format_Unsupported);
            return;
         end if;
      end;
      if not Outcome_Matches
      then
         Refuse ("candidate does not bind the exact successful isolated execution outcome", Status);
         return;
      end if;
   end Check_Original_Outcome;

begin
   Bound := R.Create ("model_runner.qualified-integration-request", 2, To_String (Value.Integration_Operation), 1);
   Candidate := Empty;
   if not Stores.Is_Open (Item) or else Stores.Is_Read_Only (Item) or else not Claim_Valid (Value) then
      Refuse ("qualified integration requires complete explicit evidence and an exclusive native store", Status);
      return;
   end if;
   Read_Configuration;
   if E.Is_Error (Status) then
      return;
   end if;
   Read_Candidate;
   if E.Is_Error (Status) then
      return;
   end if;
   Read_Original_Journal;
   if E.Is_Error (Status) then
      return;
   end if;
   Check_Original_Bindings;
   if E.Is_Error (Status) then
      return;
   end if;
   Check_Original_Outcome;
   if E.Is_Error (Status) then
      return;
   end if;
   Candidates.Inspect_Source
     (Ada.Directories.Containing_Directory (Stores.Root (Item)), Original_Source, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   R.Set (Bound, "project", To_String (Execution.Project_Id));
   R.Set (Bound, "project_directory", To_String (Original.Project_Directory));
   R.Set (Bound, "task", To_String (Execution.Task_Id));
   R.Set (Bound, "task_revision", To_String (Original.Task_Revision));
   R.Set (Bound, "baseline", To_String (Original.Source_Fingerprint));
   R.Set (Bound, "original_source_sha256", Candidates.Source_Digest (Original_Source));
   R.Set (Bound, "execution_policy", To_String (Original.Execution_Policy));
   R.Set (Bound, "generation", To_String (Execution.Generation));
   R.Set (Bound, "workspace", To_String (Execution.Workspace_Id));
   R.Set (Bound, "workspace_directory", Ada.Directories.Full_Name (To_String (Workspace.Path)));
   R.Set (Bound, "invocation", To_String (Execution.Invocation_Id));
   R.Set (Bound, "execution_operation", To_String (Value.Execution_Operation));
   R.Set (Bound, "integration_operation", To_String (Value.Integration_Operation));
   R.Set (Bound, "candidate", To_String (Value.Candidate_Id));
   R.Set (Bound, "qualification", To_String (Value.Qualification_Id));
   R.Set (Bound, "qualification_sha256", To_String (Value.Qualification_SHA256));
   R.Set (Bound, "coordinator_policy", To_String (Value.Coordinator_Policy));
   R.Set (Bound, "lease_resource", To_String (Value.Lease_Resource));
   R.Set (Bound, "lease_owner", To_String (Value.Lease_Owner));
   R.Set (Bound, "fence", Image (Value.Fence));
   R.Set (Bound, "issuer", R.Get (Config, "scalar.work.qualification_issuer"));
   R.Set (Bound, "verifier_sha256", R.Get (Config, "scalar.work.qualification_program_sha256"));
   Status := E.Success;
end Native_Request;
