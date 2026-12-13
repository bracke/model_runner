separate (Model_Runner.Framework.Qualified_Recovery)
procedure Read_Integration_Outcome
  (Item : Stores.Store; Original : R.Item; Value : out R.Item;
   Integrated_Source : out Unbounded_String; Status : out E.Error_Info)
is
   Names : constant Name_Lists.Vector := Stores.Names (Item, Results_Area);
   Producer : constant String := "model_runner.headless-qualified-integration/1/outcome";
   Receipt : Rs.Result;
   Next : R.Item;
   Found : Boolean := False;
   Doc : J.Document;
   Error : Jsonlib.Errors.Error_Info;
   Claim : Qualified_Integration.Claim;

   function Same (Key, Expected : String) return Boolean is
      Node : constant J.Node := J.Member (Doc, J.Root (Doc), Key);
   begin
      return J.Is_Present (Node) and then J.Kind (Doc, Node) = J.String_Value
        and then J.As_String (Doc, Node) = Expected;
   end Same;

   function Header_Valid return Boolean
   is (Length (Receipt.Retired) = 0 and then Rs.Identifier_Of (Receipt) = To_String (Receipt.Id)
       and then R.Schema_Id (Next) = "model_runner.headless-qualified-integration-outcome"
       and then R.Schema_Version (Next) = 1 and then R.Revision (Next) = 1
       and then R.Field_Count (Next) = 6 and then R.Entity_Id (Next) = R.Get (Original, "integration_operation")
       and then R.Get (Next, "project") = R.Get (Original, "project")
       and then R.Get (Next, "task") = R.Get (Original, "task")
       and then R.Get (Next, "task") = To_String (Receipt.References)
       and then R.Has (Next, "diagnostic") and then R.Has (Next, "error_code")
       and then (not Found or else R.Serialize (Next) = R.Serialize (Value)));

   function Claim_Matches return Boolean
   is (To_String (Claim.Execution_Operation) = R.Get (Original, "execution_operation")
       and then To_String (Claim.Integration_Operation) = R.Get (Original, "integration_operation")
       and then To_String (Claim.Candidate_Id) = R.Get (Original, "candidate")
       and then To_String (Claim.Qualification_Id) = R.Get (Original, "qualification")
       and then To_String (Claim.Qualification_SHA256) = R.Get (Original, "qualification_sha256")
       and then To_String (Claim.Coordinator_Policy) = R.Get (Original, "coordinator_policy")
       and then To_String (Claim.Lease_Resource) = R.Get (Original, "lease_resource")
       and then To_String (Claim.Lease_Owner) = R.Get (Original, "lease_owner")
       and then Image (Claim.Fence) = R.Get (Original, "fence"));

   function Version_Valid return Boolean is
      Node : constant J.Node := J.Member (Doc, J.Root (Doc), "schema_version");
   begin
      return J.Is_Present (Node) and then J.Kind (Doc, Node) = J.Integer_Value
        and then J.As_Integer (Doc, Node) = 1 and then Same ("kind", "qualified-integration-outcome-v1");
   end Version_Valid;

   function Execution_Matches return Boolean
   is (Same ("candidate_id", R.Get (Original, "candidate"))
       and then Same ("project_identity", R.Get (Original, "project"))
       and then Same ("task_id", R.Get (Original, "task"))
       and then Same ("execution_generation", R.Get (Original, "generation"))
       and then Same ("workspace_id", R.Get (Original, "workspace"))
       and then Same ("invocation_id", R.Get (Original, "invocation"))
       and then Same ("qualification_id", R.Get (Original, "qualification"))
       and then Same ("workspace_state", "integrated"));

   procedure Check_Snapshot is
      Native : constant J.Node := J.Member (Doc, J.Root (Doc), "native");
      Operation : Headless_Operations.Operation_View;
      Receipt : Rs.Result;
      function Field (Name : String; Kind : J.Value_Kind) return J.Node is
         Node : constant J.Node := J.Member (Doc, Native, Name);
      begin
         if not J.Is_Present (Node) or else J.Kind (Doc, Node) /= Kind then
            raise Constraint_Error;
         end if;
         return Node;
      end Field;
      function Text (Name : String) return String
      is (J.As_String (Doc, Field (Name, J.String_Value)));

      function Identity_Matches return Boolean
      is (Text ("operation_id") = R.Get (Original, "execution_operation")
          and then Text ("project_identity") = R.Get (Original, "project")
          and then Text ("task_id") = R.Get (Original, "task")
          and then Text ("task_revision") = R.Get (Original, "task_revision")
          and then Text ("execution_generation") = R.Get (Original, "generation")
          and then Text ("execution_policy") = R.Get (Original, "execution_policy")
          and then Text ("result") = "integrated");

      function Workspace_Matches return Boolean
      is ((Text ("workspace_id") = R.Get (Original, "workspace") and then Text ("workspace_state") = "integrated")
          or else (Text ("workspace_id") = "" and then Text ("workspace_state") =
                     (if Text ("core_state") = "complete" then "integrated" else "none")));

      function Lifecycle_Matches return Boolean is
         Core : constant String := Text ("core_state");
         State : constant String := Text ("execution_state");
      begin
         return (Core = "complete" and then State = "completed")
           or else (Core = "blocked" and then State = "blocked")
           or else (Core = "failed" and then State = "failed")
           or else (Core = "verification" and then State = "verifying");
      end Lifecycle_Matches;

      procedure Check_Audit is
      begin
         Headless_Operations.Read (Item, R.Get (Original, "execution_operation"), Operation, Status);
         if E.Is_Error (Status) then
            return;
         elsif not Operation.Has_Intent or else not Operation.Has_Invoking or else not Operation.Has_Outcome
           or else To_String (Operation.Task_Id) /= R.Get (Original, "task")
           or else Text ("audit_reference") /= To_String (Operation.Outcome_Id)
         then
            Refuse ("original integration snapshot has no exact retained execution audit", Status);
            return;
         end if;
         Rs.Read (Item, To_String (Operation.Outcome_Id), Receipt, Status);
         if E.Is_Ok (Status) then
            if Length (Receipt.Retired) /= 0 or else Rs.Identifier_Of (Receipt) /= To_String (Operation.Outcome_Id)
              or else To_String (Receipt.Producer) /= Headless_Operations.Producer_Prefix & "outcome"
              or else To_String (Receipt.Provenance) /= R.Get (Original, "execution_operation")
              or else To_String (Receipt.References) /= R.Get (Original, "task")
            then
               Refuse ("original integration snapshot audit is retired or mismatched", Status);
            end if;
         end if;
      end Check_Audit;
   begin
      if J.Length (Doc, Native) /= 20 or else J.As_Integer (Doc, Field ("schema_version", J.Integer_Value)) /= 1
        or else Text ("kind") /= "work-operation" or else not Identity_Matches or else not Workspace_Matches
      then
         Refuse ("original integration snapshot contains incompatible native facts", Status);
         return;
      end if;
      declare
         Ready : constant J.Node := Field ("ready", J.Boolean_Value);
         Reasons : constant J.Node := Field ("readiness_reasons", J.Array_Value);
         Diagnostics : constant J.Node := Field ("diagnostics", J.Array_Value);
         pragma Unreferenced (Ready, Reasons, Diagnostics);
         Source : constant String := Text ("source_fingerprint");
      begin
         if Source'Length not in 1 .. 4_096 or else Ada.Strings.Fixed.Trim (Source, Ada.Strings.Both) = ""
           or else Text ("effective_task_revision") = "" or else Text ("native_task_state") = ""
           or else not Lifecycle_Matches
         then
            Refuse ("original integration snapshot has incomplete source or lifecycle facts", Status);
            return;
         end if;
         Check_Audit;
         if E.Is_Ok (Status) then
            Integrated_Source := To_Unbounded_String (Source);
         end if;
      end;
   end Check_Snapshot;

   procedure Check_Verification is
      Native, Verification, Verification_Id : J.Node;
      Code : constant E.Error_Code := E.Error_Code'Value (R.Get (Next, "error_code"));
   begin
      Native := J.Member (Doc, J.Root (Doc), "native");
      Verification := J.Member (Doc, J.Root (Doc), "verification_state");
      Verification_Id := J.Member (Doc, J.Root (Doc), "verification_id");
      if Code'Image /= R.Get (Next, "error_code")
        or else not J.Is_Present (Native) or else J.Kind (Doc, Native) /= J.Object_Value
        or else not J.Is_Present (Verification) or else J.Kind (Doc, Verification) /= J.String_Value
        or else J.As_String (Doc, Verification) not in "succeeded" | "failed" | "unavailable" | "unsupported"
        or else not J.Is_Present (Verification_Id) or else J.Kind (Doc, Verification_Id) /= J.String_Value
      then
         Refuse ("original integration verification facts are incomplete", Status);
      end if;
   end Check_Verification;

   procedure Check_Payload is
   begin
      Qualified_Integration.Decode_Claim (R.Get (Next, "claim"), Claim, Status);
      if E.Is_Error (Status) then
         return;
      elsif not Claim_Matches or else Qualified_Integration.Claim_JSON (Claim) /= R.Get (Next, "claim") then
         Refuse ("original integration outcome substitutes its native authorization", Status);
         return;
      end if;
      Jsonlib.Parsers.Parse
        (R.Get (Next, "outcome"), Doc, Error,
         (Max_Depth => 8, Max_Length => 65_536, Duplicates => Jsonlib.Parsers.Refuse_Duplicates));
      if Jsonlib.Errors.Failed (Error) or else J.Kind (Doc, J.Root (Doc)) /= J.Object_Value
        or else J.Length (Doc, J.Root (Doc)) /= 20 or else not Version_Valid
      then
         Refuse ("original integration outcome is not complete version-one evidence", Status);
         return;
      end if;
      for Key of Name_Lists.Vector'(["integration_operation", "execution_operation", "qualification_sha256",
                                    "coordinator_policy", "lease_resource", "lease_owner", "fence"])
      loop
         if not Same (Key, R.Get (Original, Key)) then
            Refuse ("original integration outcome contains mismatched authority bindings", Status);
            return;
         end if;
      end loop;
      if not Execution_Matches then
         Refuse ("original integration outcome contains mismatched native execution bindings", Status);
         return;
      end if;
      Check_Verification;
      if E.Is_Ok (Status) then
         Check_Snapshot;
      end if;
   end Check_Payload;
begin
   Integrated_Source := Null_Unbounded_String;
   Status := E.Success;
   if Natural (Names.Length) > Headless_Operations.Maximum_Operation_Results then
      Refuse ("original integration outcome inventory exceeds its complete bound", Status);
      return;
   end if;
   for Name of Names loop
      Rs.Read (Item, Name, Receipt, Status);
      if E.Is_Error (Status) then
         return;
      elsif Ada.Strings.Fixed.Index (To_String (Receipt.Producer), "model_runner.headless-qualified-integration/") = 1
        and then To_String (Receipt.Producer) /= Producer
      then
         Status := E.Make (E.Framework_Format_Unsupported);
         return;
      elsif To_String (Receipt.Producer) = Producer
        and then To_String (Receipt.Provenance) = R.Get (Original, "integration_operation")
      then
         R.Parse (To_String (Receipt.Payload), "original integration outcome", Next, Status);
         if E.Is_Error (Status) then
            return;
         elsif not Header_Valid then
            Refuse ("original integration outcome is retired, incomplete or conflicting", Status);
            return;
         end if;
         Check_Payload;
         if E.Is_Error (Status) then
            return;
         end if;
         Value := Next;
         Found := True;
      end if;
   end loop;
   if not Found then
      Status := E.Make (E.Framework_Recovery_Required);
      E.Add_Text (Status, "detail", "integration has no immutable outcome; recovery requires native reconciliation");
   end if;
end Read_Integration_Outcome;
