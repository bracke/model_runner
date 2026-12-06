with Ada.Real_Time;

with Model_Runner.Cancellation;
with Model_Runner.Code_Health.Ada;
with Model_Runner.Errors;

--  Change-scoped bridge to ada_quality's authoritative native indicators.
package Model_Runner.Code_Health.Ada_Quality_Adapter is
   --  Change-scoped bridge to ada_quality's authoritative native indicators.

   --  Native source analyzer delegating authoritative measurements and rule semantics to Ada Quality.
   type Instance is limited new Model_Runner.Code_Health.Ada.Source_Analyzer with null record;

   --  Return the upstream Ada Quality version bound to source-analysis results.
   --  @param Self Native Ada Quality adapter.
   --  @return  Version reported by the upstream measurement engine.
   overriding function Version (Self : Instance) return String;

   --  Analyze changed sources through the authoritative Ada Quality engine with explicit interruption outcomes.
   --  @param Self Configured source-analysis adapter.
   --  @param Project_Root Canonical root containing the changed sources.
   --  @param Changed Project-relative changed sources selected for inspection.
   --  @param Configuration Assessment configuration identity supplied by the owning provider.
   --  @param Snapshot Immutable source identity to bind to findings.
   --  @param Deadline Owning assessment deadline; expired work is not a successful check.
   --  @param Cancel Owning cooperative cancellation token.
   --  @param Result Normalized findings, check state, inspected files and analyzer provenance.
   --  @param Status Success or adapter failure; unavailable and interrupted checks remain explicit in Result.
   overriding procedure Analyze_Changed_Sources
     (Self          : in out Instance;
      Project_Root  : String;
      Changed       : String_Lists.Vector;
      Configuration : String;
      Snapshot      : String;
      Deadline      : Standard.Ada.Real_Time.Time;
      Cancel        : Model_Runner.Cancellation.Token_Reference;
      Result        : out Model_Runner.Code_Health.Ada.Source_Analysis;
      Status        : out Model_Runner.Errors.Error_Info);

end Model_Runner.Code_Health.Ada_Quality_Adapter;
