with Model_Runner.Errors;
with Model_Runner.Framework.Candidates;
with Model_Runner.Framework.Qualified_Integration;
with Model_Runner.Framework.Recovery_Claims;

--  Versioned noninteractive adapter over the native Framework.Work engine.
package Model_Runner.CLI.Headless_Work is
   --  Versioned noninteractive adapter over the native Framework.Work engine.

   --  Describe the supported schema and operations.
   --
   --  @return Schema-versioned JSON capabilities.
   function Capabilities return String;

   --  Inspect one native task and the exact identities required for dispatch.
   --
   --  @param Project_Directory Initialized model_runner project.
   --  @param Task_Id Exact native task identity.
   --  @param Status Read or compatibility failure.
   --  @return Schema-versioned JSON task snapshot or error.
   function Inspect_Task
     (Project_Directory : String;
      Task_Id           : String;
      Status            : out Model_Runner.Errors.Error_Info) return String;

   --  Execute one exact task through the native work engine.
   --
   --  The operation identity is durable. Repeating the exact request returns
   --  its recorded outcome without starting another agent.
   --  @param Project_Directory Initialized model_runner project.
   --  @param Task_Id Exact native task identity.
   --  @param Operation_Id Durable idempotency identity for this request.
   --  @param Expected_Task_Revision Exact inspected task revision.
   --  @param Expected_Project_Identity Exact inspected project identity.
   --  @param Expected_Source_Fingerprint Exact inspected source fingerprint.
   --  @param Execution_Policy Serialized execution policy for the request.
   --  @param Timeout_Seconds Maximum native execution time.
   --  @param Status Execution or compatibility diagnostic.
   --  @return Schema-versioned JSON execution outcome or error.
   function Execute_Task
     (Project_Directory          : String;
      Task_Id                    : String;
      Operation_Id               : String;
      Expected_Task_Revision     : String;
      Expected_Project_Identity  : String;
      Expected_Source_Fingerprint : String;
      Execution_Policy           : String;
      Timeout_Seconds            : Natural;
      Status                     : out Model_Runner.Errors.Error_Info) return String;

   --  Read one durable operation without changing native work.
   --  @param Project_Directory Initialized model_runner project.
   --  @param Operation_Id Durable operation identity to look up.
   --  @param Status Read or compatibility diagnostic.
   --  @return Schema-versioned JSON operation snapshot or error.
   function Operation_Status
     (Project_Directory : String;
      Operation_Id      : String;
      Status            : out Model_Runner.Errors.Error_Info) return String;

   --  Export one exact native workspace execution, without integrating it.
   --  @param Project_Directory Initialized native project.
   --  @param Expected Complete native execution identity, never inferred from current work.
   --  @param Status Missing, incompatible or changed evidence is an error.
   --  @return native-candidate-v1 JSON or the existing versioned error envelope.
   function Export_Candidate
     (Project_Directory : String;
      Expected          : Model_Runner.Framework.Candidates.Execution;
      Status            : out Model_Runner.Errors.Error_Info) return String;

   --  Verify and read one committed immutable candidate without opening for writes.
   --  @param Project_Directory Initialized native project.
   --  @param Candidate_Id Full candidate SHA-256 identity.
   --  @param Status Missing, incompatible or changed evidence is an error.
   --  @return native-candidate-v1 JSON or the existing versioned error envelope.
   function Candidate_Status
     (Project_Directory : String;
      Candidate_Id      : String;
      Status            : out Model_Runner.Errors.Error_Info) return String;

   --  Apply independently authorized sealed work through the native Work engine.
   --  Completed retries return the exact retained outcome without applying files.
   --  @param Project_Directory Initialized native project.
   --  @param Value Complete caller claim; the pinned authority must validate it.
   --  @param Status Native authorization, application, verification or persistence result.
   --  @return qualified-integration-outcome-v1 or the versioned error envelope.
   function Integrate_Qualified
     (Project_Directory : String;
      Value : Model_Runner.Framework.Qualified_Integration.Claim;
      Status : out Model_Runner.Errors.Error_Info) return String;

   --  Recover failed applied work through the native separately authorized journal and immutable outcome.
   --  Completed retries use read-only native history and preserve later developer source.
   --  @param Project_Directory Initialized native project.
   --  @param Value Complete caller references; actual failure and rollback authority are independently checked.
   --  @param Status Native authorization, source recovery, reconciliation or persistence result.
   --  @return qualified-recovery-outcome-v1 or the existing versioned error envelope.
   function Recover_Qualified
     (Project_Directory : String; Value : Model_Runner.Framework.Recovery_Claims.Claim;
      Status : out Model_Runner.Errors.Error_Info) return String;

   --  Handle a top-level `model_runner work` command from Ada.Command_Line.
   --
   --  @param Status Process exit status.
   procedure Run_Process (Status : out Natural);

end Model_Runner.CLI.Headless_Work;
