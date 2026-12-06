with Ada.Containers.Indefinite_Vectors;

--  Continuous, deterministic assessment of source changes made by agents.
--
--  This root package contains the vocabulary shared by the change capture,
--  provider, evidence and remediation layers.  It deliberately contains no
--  model-facing or presentation operations: the harness owns completion
--  decisions and providers only report observations.
package Model_Runner.Code_Health is
   --  Continuous, deterministic assessment of source changes made by agents.

   --  Extent and cost of the requested assessment.
   --  @enum Fast Immediate checks suitable after a local change.
   --  @enum Focused Checks selected for the changed code and affected tests.
   --  @enum Full Complete configured assessment before completion.
   type Check_Level is (Fast, Focused, Full);

   --  Harness boundary that requested an assessment.
   --  @enum After_File_Change An authoritative tool outcome reports a file mutation.
   --  @enum After_Command Reconcile the tree after an external command.
   --  @enum After_Delegation Reconcile changes returned by a helper agent.
   --  @enum Before_Agent_Answer Assess the current tree before accepting an agent's answer.
   --  @enum Before_Task_Completion Assess the current tree at the task completion boundary.
   --  @enum Explicit_Request An explicit caller requested assessment.
   type Trigger_Kind is
     (After_File_Change,
      After_Command,
      After_Delegation,
      Before_Agent_Answer,
      Before_Task_Completion,
      Explicit_Request);

   --  Observed assessment state; unavailable and stale evidence cannot establish a pass.
   --  @enum Not_Started No assessment has run.
   --  @enum Checking Assessment is in progress.
   --  @enum Passed The required checks establish a passing assessment.
   --  @enum Findings_Present Assessment retained findings for policy evaluation.
   --  @enum Blocked Required conditions prevent a passing assessment.
   --  @enum Unavailable Required analysis could not be obtained.
   --  @enum Stale Evidence does not match the current assessment inputs.
   --  @enum Cancelled Cooperative cancellation interrupted assessment.
   type Health_State is
     (Not_Started,
      Checking,
      Passed,
      Findings_Present,
      Blocked,
      Unavailable,
      Stale,
      Cancelled);

   --  Harness decision at an answer or completion boundary.
   --  @enum Allow_Completion The current assessment permits completion under its policy.
   --  @enum Require_Remediation Return findings for a bounded repair and recheck.
   --  @enum Refuse_Completion Stop without certifying completion.
   type Gate_Decision is
     (Allow_Completion,
      Require_Remediation,
      Refuse_Completion);

   --  Ordered severity used to apply configured blocking thresholds.
   --  @enum Information Informational finding.
   --  @enum Warning Warning requiring review under the selected policy.
   --  @enum Error Error that blocks policies whose threshold is Error or lower.
   --  @enum Critical Highest severity of normalized finding.
   type Diagnostic_Severity is
     (Information,
      Warning,
      Error,
      Critical);

   --  Strings used in provider requests and profile definitions.  Their
   --  order is part of a request unless the owning contract says otherwise.
   package String_Lists is new Ada.Containers.Indefinite_Vectors
     (Index_Type => Positive, Element_Type => String);

end Model_Runner.Code_Health;
