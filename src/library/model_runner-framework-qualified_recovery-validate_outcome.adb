separate (Model_Runner.Framework.Qualified_Recovery)
procedure Validate_Outcome
  (Value, Bound : R.Item; Authorization_Id : String; Status : out E.Error_Info)
is
   Doc : J.Document;
   Error : Jsonlib.Errors.Error_Info;
   Original : R.Item;
   Claim : Recovery_Claims.Claim;
   Code : constant E.Error_Code := E.Error_Code'Value (R.Get (Value, "error_code"));

   function Text (Name : String) return String is
      Node : constant J.Node := J.Member (Doc, J.Root (Doc), Name);
   begin
      if not J.Is_Present (Node) or else J.Kind (Doc, Node) /= J.String_Value then
         raise Constraint_Error;
      end if;
      return J.As_String (Doc, Node);
   end Text;

   procedure Check_Header is
      Version : constant J.Node := J.Member (Doc, J.Root (Doc), "schema_version");
   begin
      if not J.Is_Present (Version) or else J.Kind (Doc, Version) /= J.Integer_Value then
         raise Constraint_Error;
      elsif J.As_Integer (Doc, Version) /= 1 or else Text ("kind") /= "qualified-recovery-outcome-v1" then
         Status := E.Make (E.Framework_Format_Unsupported);
      end if;
   end Check_Header;

   procedure Check_Bindings is
   begin
      for Key of Name_Lists.Vector'
        (["recovery_operation", "integration_operation", "execution_operation", "preimage_sha256",
          "integration_outcome_sha256", "integrated_source", "failure_id", "failure_sha256",
          "coordinator_policy", "lease_resource", "lease_owner", "fence"])
      loop
         if Text (Key) /= R.Get (Bound, Key) then
            raise Constraint_Error;
         end if;
      end loop;
      if Text ("candidate_id") /= R.Get (Original, "candidate")
        or else Text ("project_identity") /= R.Get (Bound, "project")
        or else Text ("task_id") /= R.Get (Bound, "task")
        or else Text ("execution_generation") /= R.Get (Bound, "generation")
        or else Text ("workspace_id") /= R.Get (Bound, "workspace")
        or else Text ("invocation_id") /= R.Get (Bound, "invocation")
        or else Text ("authorization_id") /= Authorization_Id
        or else Text ("native_preparation_state") /= "failed"
        or else Text ("remediation_verification_state") /= "failed"
      then
         raise Constraint_Error;
      end if;
   end Check_Bindings;

   procedure Check_Result is
      State : constant String := Text ("restoration_state");
   begin
      if State = "restored" then
         if E.Is_Error (E.Make (Code)) or else Text ("resulting_source") /= R.Get (Original, "baseline") then
            raise Constraint_Error;
         end if;
      elsif State in "aborted" | "intervention_required" then
         if not E.Is_Error (E.Make (Code)) or else Text ("resulting_source")'Length > 4_096 then
            raise Constraint_Error;
         end if;
      else
         Status := E.Make (E.Framework_Format_Unsupported);
      end if;
   end Check_Result;
begin
   Status := E.Success;
   Recovery_Claims.Decode (R.Get (Value, "claim"), Claim, Status);
   if E.Is_Error (Status) then
      return;
   elsif not Claim_Matches_Request (Claim, Bound) or else Recovery_Claims.JSON (Claim) /= R.Get (Value, "claim")
     or else Code'Image /= R.Get (Value, "error_code")
   then
      raise Constraint_Error;
   end if;
   R.Parse (R.Get (Bound, "integration_request"), "outcome original integration binding", Original, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   Jsonlib.Parsers.Parse
     (R.Get (Value, "outcome"), Doc, Error,
      (Max_Depth => 2, Max_Length => 65_536, Duplicates => Jsonlib.Parsers.Refuse_Duplicates));
   if Jsonlib.Errors.Failed (Error) or else J.Kind (Doc, J.Root (Doc)) /= J.Object_Value
     or else J.Length (Doc, J.Root (Doc)) /= 25
   then
      raise Constraint_Error;
   end if;
   Check_Header;
   if E.Is_Ok (Status) then
      Check_Bindings;
      Check_Result;
   end if;
exception
   when Constraint_Error =>
      Refuse ("native recovery outcome contains incomplete or substituted evidence", Status);
end Validate_Outcome;
