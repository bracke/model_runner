with Ada.Strings.Unbounded;
with Model_Runner.Errors;
with Model_Runner.Framework.Stores;

--  The immutable native headless operation journal, shared by dispatch and
--  integration authorization; it does not execute work or infer a latest run.
package Model_Runner.Framework.Headless_Operations is
   --  The immutable native headless operation journal.
   Producer_Prefix : constant String := "model_runner.headless-work/1/";
   --  The existing version-one journal namespace.
   Maximum_Operation_Results : constant := 100_000;
   --  An exhausted journal inventory is refused, never truncated.

   --  One exact operation's retained intent and outcome.
   --  @field Has_Intent Whether the exact original request exists.
   --  @field Has_Invoking Whether invocation intent was retained.
   --  @field Has_Outcome Whether the immutable outcome exists.
   --  @field Intent_Id Exact intent result identity.
   --  @field Outcome_Id Exact outcome result identity.
   --  @field Request_Text Original length-framed version-one request.
   --  @field Task_Id Exact native task named by the intent.
   --  @field Outcome Original immutable response bytes.
   type Operation_View is record
      Has_Intent, Has_Invoking, Has_Outcome : Boolean := False;
      Intent_Id, Outcome_Id, Request_Text, Task_Id, Outcome : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   --  Read the exact operation, refusing conflicting identities or outcomes.
   --  @param Store Open native project store.
   --  @param Operation Exact operation identifier.
   --  @param Value Original retained references; no latest execution is selected.
   --  @param Status Missing, corrupt or exhausted journal evidence.
   procedure Read
     (Store : Stores.Store; Operation : String; Value : out Operation_View;
      Status : out Model_Runner.Errors.Error_Info);

   --  Exact bindings extracted from the existing canonical request contract.
   --  @field Operation_Id Native execution operation, not a new integration operation.
   --  @field Project_Directory Original canonical project path.
   --  @field Task_Id Exact native task.
   --  @field Task_Revision Original inspected task definition identity.
   --  @field Project_Identity Qualified native project identity.
   --  @field Source_Fingerprint Original native repository source identity.
   --  @field Execution_Policy Original native configuration identity.
   --  @field Timeout_Seconds Original requested execution deadline.
   --  @field Noninteractive Original noninteractive authority declaration.
   type Request_Binding is record
      Operation_Id, Project_Directory, Task_Id, Task_Revision, Project_Identity,
        Source_Fingerprint, Execution_Policy : Ada.Strings.Unbounded.Unbounded_String;
      Timeout_Seconds : Natural := 0;
      Noninteractive : Boolean := False;
   end record;

   --  Decode every length-framed field without accepting a partial request,
   --  duplicates, trailing bytes, unknown versions or noncanonical lengths.
   --  @param Payload Original retained request bytes.
   --  @param Value Complete original binding, empty on failure.
   --  @param Status Contract or integrity failure; decoding grants no authority.
   procedure Decode_Request
     (Payload : String; Value : out Request_Binding; Status : out Model_Runner.Errors.Error_Info);
end Model_Runner.Framework.Headless_Operations;
