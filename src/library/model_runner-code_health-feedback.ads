with Ada.Strings.Unbounded;

with Model_Runner.Code_Health.Diagnostics;

--  Bounded, deterministic rendering of trusted assessment state and
--  explicitly untrusted provider diagnostic data.
package Model_Runner.Code_Health.Feedback is
   --  Bounded, deterministic rendering of trusted assessment state and
   --  explicitly untrusted provider diagnostic data.

   --  Bounded total byte allowance for rendered feedback.
   subtype Feedback_Bytes is Positive range 256 .. 1024 * 1024;

   --  Independent count and byte limits for diagnostic feedback.
   --  @field Diagnostics_Shown Maximum findings included in feedback.
   --  @field Total_Bytes Maximum total rendered feedback bytes.
   --  @field Message_Bytes Maximum rendered bytes for one diagnostic message.
   --  @field Remediation_Bytes Maximum rendered bytes for one remediation description.
   type Render_Limits is record
      Diagnostics_Shown : Natural := 20;
      Total_Bytes       : Feedback_Bytes := 8 * 1024;
      Message_Bytes     : Positive := 1024;
      Remediation_Bytes : Positive := 1024;
   end record;

   --  Default bounded feedback limits.
   Default_Limits : constant Render_Limits :=
     (Diagnostics_Shown => 20,
      Total_Bytes       => 8 * 1024,
      Message_Bytes     => 1024,
      Remediation_Bytes => 1024);

   --  Source-bound health assessment and independently derived completion decision.
   --  @field Identifier Immutable identity of the assessment evidence.
   --  @field Level Depth of analysis represented by the assessment.
   --  @field State Normalized health or evidence-availability state.
   --  @field Snapshot Exact source snapshot assessed.
   --  @field Files_Analyzed Number of source files actually inspected.
   --  @field Checks_Passed Number of selected checks with complete passing results.
   --  @field Checks_Failed Number of selected checks with failing results.
   --  @field New_Errors New error-severity findings relative to the bound baseline.
   --  @field New_Warnings New warning-severity findings relative to the bound baseline.
   --  @field Existing Findings also present in the independent baseline.
   --  @field Resolved Baseline findings absent from the current complete assessment.
   --  @field Unknown Findings whose comparison cannot be established from available evidence.
   --  @field Findings Normalized findings retained with the assessment.
   --  @field Completion Completion gate decision derived from checks, evidence and policy.
   --  @field Next_Action Bounded operational guidance for continuing after this assessment.
   type Assessment is record
      Identifier    : Ada.Strings.Unbounded.Unbounded_String;
      Level         : Check_Level := Fast;
      State         : Health_State := Not_Started;
      Snapshot      : Ada.Strings.Unbounded.Unbounded_String;
      Files_Analyzed : Natural := 0;
      Checks_Passed : Natural := 0;
      Checks_Failed : Natural := 0;
      New_Errors    : Natural := 0;
      New_Warnings  : Natural := 0;
      Existing      : Natural := 0;
      Resolved      : Natural := 0;
      Unknown       : Natural := 0;
      Findings      : Diagnostics.Diagnostic_List;
      Completion    : Gate_Decision := Allow_Completion;
      Next_Action   : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   --  Render the bounded assessment in the versioned code-health/1 JSON format.
   --  @param Item Assessment to render.
   --  @param Limits Validated output bounds.
   --  @return Structured code-health/1 JSON.
   function Render_JSON
     (Item   : Assessment;
      Limits : Render_Limits := Default_Limits) return String;

   --  Render a compact, bounded assessment summary for model feedback.
   --  @param Item Assessment to render.
   --  @param Limits Validated output bounds.
   --  @return Compact trusted model-facing text.
   function Render_Model
     (Item   : Assessment;
      Limits : Render_Limits := Default_Limits) return String;

end Model_Runner.Code_Health.Feedback;
