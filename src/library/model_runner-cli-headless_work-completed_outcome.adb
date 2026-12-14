separate (Model_Runner.CLI.Headless_Work)
function Completed_Outcome
  (Store : S.Store; Operation : String; Value : Operation_View) return Boolean
is
   Doc : J.Document;
   Problem : Jsonlib.Errors.Error_Info;
   function Text (Name : String) return String is
      Node : constant J.Node := J.Member (Doc, J.Root (Doc), Name);
   begin
      if not J.Is_Present (Node) or else J.Kind (Doc, Node) /= J.String_Value then
         raise Constraint_Error;
      end if;
      return J.As_String (Doc, Node);
   end Text;
   Version : J.Node;
begin
   Jsonlib.Parsers.Parse
     (To_String (Value.Outcome), Doc, Problem,
      (Max_Depth => 4, Max_Length => 1_048_576, Duplicates => Jsonlib.Parsers.Refuse_Duplicates));
   if Jsonlib.Errors.Failed (Problem) or else J.Kind (Doc, J.Root (Doc)) /= J.Object_Value then
      return False;
   end if;
   Version := J.Member (Doc, J.Root (Doc), "schema_version");
   return J.Is_Present (Version) and then J.Kind (Doc, Version) = J.Integer_Value
     and then J.As_Integer (Doc, Version) = 1 and then J.Length (Doc, J.Root (Doc)) = 20
     and then Text ("kind") = "work-operation" and then Text ("operation_id") = Operation
     and then Text ("project_identity") = S.Project_Id (Store)
     and then Text ("task_id") = To_String (Value.Task_Id) and then Text ("result") = "success"
     and then Completed_Invocation
       (Store, Text ("task_id"), Text ("audit_reference"), Text ("execution_generation"), Text ("workspace_id"));
exception
   when Constraint_Error => return False;
end Completed_Outcome;
