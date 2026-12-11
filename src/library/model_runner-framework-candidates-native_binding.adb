separate (Model_Runner.Framework.Candidates)
procedure Native_Binding
  (Item : S.Store; Expected : Execution; Value : out R.Item; Tree : out Unbounded_String;
   Status : out E.Error_Info; For_Export : Boolean := True)
is
   Held : Workspaces.Workspace;
   Agent : Agents.Agent;
   Call, Manifest, Agent_Record, Workspace_Record : R.Item;
   Answer : Results.Result;

   function Request_Allowed return Boolean is
     (S.Is_Open (Item) and then (not For_Export or else not S.Is_Read_Only (Item))
      and then To_String (Expected.Project_Id) = S.Project_Id (Item)
      and then S.Is_Name (To_String (Expected.Task_Id))
      and then S.Is_Name (To_String (Expected.Generation))
      and then S.Is_Name (To_String (Expected.Workspace_Id))
      and then S.Is_Name (To_String (Expected.Invocation_Id)));

   procedure Check_Active_Execution is
      Effective : R.Item;
      Active : Unbounded_String;
   begin
      Tasks.Effective (Item, To_String (Expected.Task_Id), Effective, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      if R.Get (Effective, "runtime.generation") /= To_String (Expected.Generation)
        or else Tasks.State_Of (Item, To_String (Expected.Task_Id)) /= "verification"
      then
         Refuse ("candidate execution is not the exact generation awaiting integration", Status);
         return;
      end if;
      Workspaces.Active_Workspace (Item, To_String (Expected.Task_Id), Active, Status);
      if E.Is_Error (Status) then
         return;
      elsif Active /= Expected.Workspace_Id then
         Refuse ("candidate workspace does not match the unique active workspace", Status);
      end if;
   end Check_Active_Execution;

   procedure Read_Workspace is
   begin
      Workspaces.Read (Item, To_String (Expected.Workspace_Id), Held, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      S.Read (Item, Workspaces_Area, To_String (Held.Id), Workspace_Record, Status);
      if E.Is_Ok (Status) then
         Check_Native_Record (Workspace_Record, Schemas.Workspace_Schema, To_String (Expected.Workspace_Id), Status);
      end if;
   end Read_Workspace;

   procedure Read_Execution is
   begin
      Agents.Read (Item, To_String (Held.Agent), Agent, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      --  The typed live-call accessor becomes empty when the agent ends.
      --  Its native record retains the completed invocation identity.
      S.Read (Item, Runtime_Area, "agent." & To_String (Held.Agent), Agent_Record, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Check_Native_Record (Agent_Record, Schemas.Agent_Schema, To_String (Held.Agent), Status);
      if E.Is_Error (Status) then
         return;
      end if;
      S.Read (Item, Invocations_Area, To_String (Expected.Invocation_Id), Call, Status);
      if E.Is_Ok (Status) then
         Check_Native_Record (Call, Schemas.Invocation_Schema, To_String (Expected.Invocation_Id), Status);
      end if;
   end Read_Execution;

   procedure Read_Context is
   begin
      S.Read (Item, Invocations_Area, "manifest." & R.Get (Call, "context_manifest"), Manifest, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Check_Native_Record (Manifest, Schemas.Manifest_Record_Schema, R.Get (Call, "context_manifest"), Status);
      if E.Is_Error (Status) then
         return;
      end if;
      if R.Get (Manifest, "task") /= To_String (Expected.Task_Id)
        or else R.Get (Manifest, "generation") /= To_String (Expected.Generation)
        or else R.Get (Manifest, "source_tree") /= R.Get (Workspace_Record, "path")
        or else R.Get (Manifest, "source_fingerprint") = ""
        or else R.Get (Manifest, "configuration_fingerprint") = ""
        or else R.Get (Manifest, "model_profile") = ""
        or else R.Get (Manifest, "model_profile") /= R.Get (Call, "model_profile")
      then
         Refuse ("candidate context does not bind this workspace execution", Status);
      end if;
   end Read_Context;

   procedure Read_Artifacts is
      Rendered : Results.Result;
   begin
      Results.Read (Item, R.Get (Call, "result"), Answer, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Results.Read (Item, R.Get (Manifest, "rendered"), Rendered, Status);
      if E.Is_Error (Status) then
         return;
      elsif Length (Answer.Retired) > 0 or else Length (Rendered.Retired) > 0
        or else To_String (Answer.Id) /= R.Get (Call, "result")
        or else To_String (Rendered.Id) /= R.Get (Manifest, "rendered")
        or else Answer.Producer /= Held.Agent or else Answer.Provenance /= Expected.Invocation_Id
        or else Answer.Kind not in Results.Analysis | Results.Implementation
        or else Rendered.Kind /= Results.Context_Report
        or else To_String (Rendered.Provenance) /= R.Get (Call, "context_manifest")
        or else To_String (Rendered.Producer) /= "context-engine"
      then
         Refuse ("candidate invocation answer or rendered context is missing or mismatched", Status);
      end if;
   end Read_Artifacts;

   procedure Bind_Fields is
   begin
      R.Set (Value, "project", S.Project_Id (Item));
      R.Set (Value, "task", To_String (Expected.Task_Id));
      R.Set (Value, "generation", To_String (Expected.Generation));
      R.Set (Value, "workspace", To_String (Expected.Workspace_Id));
      R.Set (Value, "invocation", To_String (Expected.Invocation_Id));
      R.Set (Value, "invocation_sha256", Hash_Of ("native-invocation-v1", R.Serialize (Call)));
      R.Set (Value, "answer_sha256", Hash_Of ("native-invocation-answer-v1", To_String (Answer.Payload)));
      R.Set (Value, "agent", To_String (Held.Agent));
      R.Set (Value, "base", To_String (Held.Base));
      R.Set (Value, "context", R.Get (Call, "context_manifest"));
      R.Set (Value, "context_sha256", Hash_Of ("native-context-v1", R.Serialize (Manifest)));
      R.Set (Value, "source_fingerprint", R.Get (Manifest, "source_fingerprint"));
      R.Set (Value, "configuration_fingerprint", R.Get (Manifest, "configuration_fingerprint"));
      R.Set (Value, "selection", Selection);
      if not Model_Runner.UTF8.Is_Valid (R.Serialize (Value))
        or else not Model_Runner.UTF8.Is_Valid (D.Full_Name (S.Root (Item)))
      then
         Refuse ("candidate provenance or source root is not valid UTF-8", Status);
         return;
      end if;
      Tree := To_Unbounded_String (D.Full_Name (To_String (Held.Path)));
      Status := E.Success;
   end Bind_Fields;
begin
   Tree := Null_Unbounded_String;
   Value := R.Create ("model_runner.candidate-binding", 1, "execution", 1);
   if not Request_Allowed then
      Refuse ("candidate export requires an exclusive store and all exact native identities", Status);
      return;
   end if;
   if For_Export then
      Check_Active_Execution;
      if E.Is_Error (Status) then
         return;
      end if;
   end if;
   Read_Workspace;
   if E.Is_Error (Status) then
      return;
   end if;
   Read_Execution;
   if E.Is_Error (Status) then
      return;
   end if;
   if Execution_Mismatch (Expected, Held, Agent, Agent_Record, Call) then
      Refuse ("candidate agent, invocation or workspace evidence does not agree", Status);
      return;
   end if;
   Read_Context;
   if E.Is_Error (Status) then
      return;
   end if;
   Read_Artifacts;
   if E.Is_Error (Status) then
      return;
   end if;
   Bind_Fields;
end Native_Binding;
