separate (Model_Runner.Framework.Qualified_Recovery)
function Outcome_JSON
  (Bound : R.Item; Authorization_Id, Resulting_Source, State : String) return String
is
   Original : R.Item;
   Status : E.Error_Info;
   Output : Unbounded_String := To_Unbounded_String
     ("{""schema_version"":1,""kind"":""qualified-recovery-outcome-v1""");
   procedure Put (Name, Text : String) is
   begin
      Append (Output, ',' & Model_Runner.Text.JSON_Quoted (Name) & ':' & Model_Runner.Text.JSON_Quoted (Text));
   end Put;
begin
   R.Parse (R.Get (Bound, "integration_request"), "recovery outcome original request", Original, Status);
   if E.Is_Error (Status) then
      raise Constraint_Error;
   end if;
   for Key of Name_Lists.Vector'
     (["recovery_operation", "integration_operation", "execution_operation", "preimage_sha256",
       "integration_outcome_sha256", "integrated_source", "failure_id", "failure_sha256",
       "coordinator_policy", "lease_resource", "lease_owner", "fence"])
   loop
      Put (Key, R.Get (Bound, Key));
   end loop;
   Put ("candidate_id", R.Get (Original, "candidate"));
   Put ("project_identity", R.Get (Bound, "project"));
   Put ("task_id", R.Get (Bound, "task"));
   Put ("execution_generation", R.Get (Bound, "generation"));
   Put ("workspace_id", R.Get (Bound, "workspace"));
   Put ("invocation_id", R.Get (Bound, "invocation"));
   Put ("authorization_id", Authorization_Id);
   Put ("resulting_source", Resulting_Source);
   Put ("restoration_state", State);
   Put ("native_preparation_state", "failed");
   Put ("remediation_verification_state", "failed");
   Append (Output, '}');
   if Length (Output) > 65_536 then
      raise Constraint_Error;
   end if;
   return To_String (Output);
end Outcome_JSON;
