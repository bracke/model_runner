with Ada.Containers.Vectors;
with Ada.Strings.Unbounded;

with Model_Runner.Agent;
with Model_Runner.Code_Health.Diagnostics;
with Model_Runner.Code_Health.Providers;
with Model_Runner.Errors;

--  Bounded, deterministic repair and recheck orchestration. This package
--  never edits source; it decides whether the harness accepts an answer,
--  returns findings for another model turn, or stops incomplete.
package Model_Runner.Code_Health.Remediation is
   --  Bounded, deterministic repair and recheck orchestration. This package
   --  never edits source; it decides whether the harness accepts an answer,
   --  returns findings for another model turn, or stops incomplete.

   --  Bounds on repair stagnation, assessment count, blocking severity and returned feedback.
   --  @field Max_Stagnant Maximum consecutive repair attempts without progress.
   --  @field Max_Assessments Maximum assessments before stopping incomplete.
   --  @field Threshold Least diagnostic severity considered blocking.
   --  @field Feedback_Limit Maximum feedback bytes returned to the model.
   type Limits is record
      Max_Stagnant   : Positive := 3;
      Max_Assessments : Positive := 12;
      Threshold      : Diagnostic_Severity := Error;
      Feedback_Limit : Positive := 8 * 1_024;
   end record;

   --  Trusted current check state supplied to the bounded remediation controller.
   --  @field State Observed health state.
   --  @field Snapshot Exact source snapshot identity analyzed by the checks.
   --  @field Policy_Fingerprint Effective assessment policy identity.
   --  @field Diagnostics Normalized findings retained from current analysis.
   --  @field Checks Observed outcomes of selected provider checks.
   --  @field Permissions_Valid Whether execution still retains required authority.
   type Assessment is record
      State              : Health_State := Not_Started;
      Snapshot           : Ada.Strings.Unbounded.Unbounded_String;
      Policy_Fingerprint : Ada.Strings.Unbounded.Unbounded_String;
      Diagnostics        : Model_Runner.Code_Health.Diagnostics.Diagnostic_List;
      Checks             : Model_Runner.Code_Health.Providers.Check_Result_Lists.Vector;
      Permissions_Valid  : Boolean := True;
   end record;

   --  Progress counters and exact previous inputs used to bound repair attempts.
   --  @field Assessments Number of assessments observed by this controller.
   --  @field Repair_Attempts Number of requested repair and recheck rounds.
   --  @field Stagnant_Attempts Consecutive repair rounds that have not improved the findings.
   --  @field Best_Blockers Smallest observed blocking-finding count; Natural'Last before observation.
   --  @field Last_Snapshot Most recently observed exact source snapshot identity.
   --  @field Last_Findings Most recently observed normalized finding signature.
   type Remediation_State is record
      Assessments       : Natural := 0;
      Repair_Attempts   : Natural := 0;
      Stagnant_Attempts : Natural := 0;
      Best_Blockers     : Natural := Natural'Last;
      Last_Snapshot     : Ada.Strings.Unbounded.Unbounded_String;
      Last_Findings     : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   --  Next bounded action selected by the harness remediation controller.
   --  @enum Proceed Current evidence permits accepting the answer.
   --  @enum Repair_And_Recheck Request another bounded repair followed by assessment.
   --  @enum Stop_Incomplete Stop without accepting the answer as complete.
   type Action is (Proceed, Repair_And_Recheck, Stop_Incomplete);

   --  Reason the controller stopped further repair attempts.
   --  @enum No_Stop No terminal stop condition has been reached.
   --  @enum Stagnation_Limit Repair attempts exhausted the no-progress bound.
   --  @enum Oscillation_Detected Assessment history repeats a prior failure pattern.
   --  @enum Assessment_Limit The configured assessment count was exhausted.
   --  @enum Analysis_Cancelled Cooperative cancellation interrupted analysis.
   --  @enum Permission_Lost Required execution authority is no longer present.
   --  @enum Policy_Changed Assessment policy changed during the repair sequence.
   type Stop_Cause is
     (No_Stop,
      Stagnation_Limit,
      Oscillation_Detected,
      Assessment_Limit,
      Analysis_Cancelled,
      Permission_Lost,
      Policy_Changed);

   --  Explicit state for deterministic bounded repair and recheck decisions.
   type Controller is private;

   --  Reset remediation history and bind the configured repair limits.
   --  @param Self Controller to initialize.
   --  @param Rules Bounded repair policy.
   procedure Initialize (Self : out Controller; Rules : Limits := (others => <>));

   --  Evaluate current evidence against policy, progress and prior failure patterns.
   --  @param Self Controller retaining history.
   --  @param Result Current assessment.
   --  @param Decision Next harness action.
   --  @param Cause Stop cause, when any.
   procedure Observe
     (Self     : in out Controller;
      Result   : Assessment;
      Decision : out Action;
      Cause    : out Stop_Cause);

   --  Return current bounded remediation progress counters.
   --  @param Self Controller.
   --  @return Current progress counters.
   function State_Of (Self : Controller) return Remediation_State;
   --  Return the terminal controller stop cause, or No_Stop.
   --  @param Self Controller.
   --  @return Terminal stop cause, or No_Stop.
   function Last_Stop (Self : Controller) return Stop_Cause;
   --  Render a controller stop cause as an operational explanation.
   --  @param Cause Stop cause.
   --  @return Human-readable cause.
   function Stop_Words (Cause : Stop_Cause) return String;

   --  The boundary assessor runs the configured current checks and returns
   --  trusted, bounded model feedback. Tests use a scripted implementation;
   --  production dispatchers adapt the provider/evidence engine.
   type Assessment_Source is limited interface;
   --  Reference to a harness-owned boundary assessor.
   type Assessment_Source_Reference is access all Assessment_Source'Class;

   --  Run current configured checks and return trusted assessment state and bounded feedback.
   --  @param Self Boundary assessment source.
   --  @param Trigger Lifecycle boundary.
   --  @param Answer Candidate model answer.
   --  @param Result Current structured assessment.
   --  @param Feedback Bounded trusted feedback.
   --  @param Status Success or assessment failure.
   procedure Assess
     (Self     : in out Assessment_Source;
      Trigger  : Trigger_Kind;
      Answer   : String;
      Result   : out Assessment;
      Feedback : out Ada.Strings.Unbounded.Unbounded_String;
      Status   : out Model_Runner.Errors.Error_Info) is abstract;

   --  Agent answer gate backed by current assessment and a bounded remediation controller.
   type Completion_Gate is limited new Model_Runner.Agent.Answer_Gate with private;

   --  Bind an answer gate to its assessment source and reset its remediation controller.
   --  @param Self Gate to initialize.
   --  @param Source Current assessment source.
   --  @param Rules Bounded repair policy.
   procedure Initialize
     (Self   : out Completion_Gate;
      Source : not null Assessment_Source_Reference;
      Rules  : Limits := (others => <>));

   --  Assess an agent's proposed answer and choose acceptance, repair or an incomplete stop.
   --  @param Self Gate retaining the bounded assessment and repair history.
   --  @param Answer Candidate answer being considered for acceptance.
   --  @param Decision Harness acceptance, repair or stop decision.
   --  @param Feedback Bounded trusted findings or operational guidance returned to the agent.
   --  @param Status Success or assessment failure.
   overriding procedure Evaluate
     (Self     : in out Completion_Gate;
      Answer   : String;
      Decision : out Model_Runner.Agent.Answer_Decision;
      Feedback : out Ada.Strings.Unbounded.Unbounded_String;
      Status   : out Model_Runner.Errors.Error_Info);

   --  Return remediation progress counters retained by the answer gate.
   --  @param Self Completion gate.
   --  @return Current progress counters.
   function Progress_Of (Self : Completion_Gate) return Remediation_State;
   --  Return the answer gate's terminal stop cause, or No_Stop.
   --  @param Self Completion gate.
   --  @return Terminal stop cause, or No_Stop.
   function Stop_Of (Self : Completion_Gate) return Stop_Cause;

private

   type Assessment_Summary is record
      Signature       : Ada.Strings.Unbounded.Unbounded_String;
      Blockers        : Natural := 0;
      Required_Failed : Natural := 0;
      Highest         : Diagnostic_Severity := Information;
      Available       : Boolean := False;
   end record;

   package Summary_Lists is new Ada.Containers.Vectors
     (Index_Type => Positive, Element_Type => Assessment_Summary);

   type Controller is record
      Rules           : Limits;
      Progress        : Remediation_State;
      Active_Policy   : Ada.Strings.Unbounded.Unbounded_String;
      History         : Summary_Lists.Vector;
      Previous        : Assessment_Summary;
      Has_Previous    : Boolean := False;
      Awaiting_Repair : Boolean := False;
      Stopped         : Stop_Cause := No_Stop;
   end record;

   type Completion_Gate is limited new Model_Runner.Agent.Answer_Gate with record
      Source     : Assessment_Source_Reference;
      Controller : Remediation.Controller;
   end record;

end Model_Runner.Code_Health.Remediation;
