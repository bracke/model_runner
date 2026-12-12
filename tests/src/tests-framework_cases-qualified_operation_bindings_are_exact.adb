with Model_Runner.Framework.Headless_Operations;

separate (Tests.Framework_Cases)
procedure Qualified_Operation_Bindings_Are_Exact
  (T : in out AUnit.Test_Cases.Test_Case'Class)
is
   pragma Unreferenced (T);
   package Operations renames Model_Runner.Framework.Headless_Operations;
   Original : constant String :=
     "schema_version=1:1" & LF
     & "operation_id=4:op-1" & LF
     & "project=8:/project" & LF
     & "task_id=8:TASK-001" & LF
     & "expected_task_revision=10:revision-1" & LF
     & "expected_project_identity=9:PROJECT-1" & LF
     & "expected_source_fingerprint=8:baseline" & LF
     & "execution_policy=6:policy" & LF
     & "timeout_seconds=2:60" & LF
     & "noninteractive=4:true" & LF;
   Value : Operations.Request_Binding;
   Status : E.Error_Info;

   function Replaced (Before, After : String) return String is
      Cut : constant Natural := Ada.Strings.Fixed.Index (Original, Before);
   begin
      Assert (Cut > 0, "the malformed fixture changes an actual request field");
      return Original (Original'First .. Cut - 1) & After & Original (Cut + Before'Length .. Original'Last);
   end Replaced;

   procedure Refused (Payload : String) is
   begin
      Operations.Decode_Request (Payload, Value, Status);
      Assert (E.Is_Error (Status) and then Length (Value.Operation_Id) = 0,
              "malformed execution provenance must never become partial accepted authority");
   end Refused;
begin
   Operations.Decode_Request (Original, Value, Status);
   Assert (E.Is_Ok (Status), "the frozen version-one execution request is supported: " & Code_Of (Status));
   Assert (To_String (Value.Operation_Id) = "op-1" and then To_String (Value.Project_Directory) = "/project"
             and then To_String (Value.Task_Id) = "TASK-001" and then To_String (Value.Task_Revision) = "revision-1",
           "execution operation, canonical project and exact task revision stay independently bound");
   Assert (To_String (Value.Project_Identity) = "PROJECT-1"
             and then To_String (Value.Source_Fingerprint) = "baseline"
             and then To_String (Value.Execution_Policy) = "policy"
             and then Value.Timeout_Seconds = 60 and then Value.Noninteractive,
           "native project, original source, policy and execution controls are retained exactly");
   Refused ("");
   Refused (Original (Original'First .. Original'Last - 1));
   Refused (Original & "unknown=1:x" & LF);
   Refused (Original & "operation_id=4:op-1" & LF);
   Refused (Replaced ("schema_version=1:1", "schema_version=1:2"));
   Refused (Replaced ("operation_id=4:op-1", "operation_id=04:op-1"));
   Refused (Replaced ("operation_id=4:op-1", "operation_id=3:op-1"));
   Refused (Replaced ("operation_id=4:op-1", "operation_id=0:"));
   Refused (Replaced ("operation_id=4:op-1", "operation_id=3:   "));
   Refused (Replaced ("operation_id=4:op-1", "operation_id=999999999999999999999999999:op-1"));
   Refused (Replaced ("project=8:/project", "project=8:/pro" & LF & "ect"));
   Refused (Replaced ("task_id=8:TASK-001", "another=8:TASK-001"));
   Refused (Replaced ("timeout_seconds=2:60", "timeout_seconds=3:060"));
   Refused (Replaced ("noninteractive=4:true", "noninteractive=3:yes"));
   Refused ([1 .. 16_385 => 'x']);
end Qualified_Operation_Bindings_Are_Exact;
