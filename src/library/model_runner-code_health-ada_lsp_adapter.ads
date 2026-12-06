with Ada.Real_Time;

with Model_Runner.Cancellation;
with Model_Runner.Code_Health.Ada;
with Model_Runner.Errors;

--  Normalizes the existing interactive language-server diagnostics as one
--  optional input to the native Ada provider.
package Model_Runner.Code_Health.Ada_LSP_Adapter is
   --  Normalizes the existing interactive language-server diagnostics as one
   --  optional input to the native Ada provider.

   --  Borrowed callback supplying bounded current language-server diagnostics for one source.
   --  @param Path Project-relative source whose diagnostics are requested.
   --  @param Wait Maximum time available to obtain diagnostics.
   --  @return  Diagnostic text; empty means unavailable and the explicit none marker means no findings.
   type Problem_Source is access function
     (Path : String;
      Wait : Duration) return String;

   --  Optional source analyzer normalizing diagnostics from a caller-owned language server.
   type Instance is limited new Model_Runner.Code_Health.Ada.Source_Analyzer with private;

   --  Replace the diagnostic callback, or disable language-server input with null.
   --  @param Self Adapter receiving the callback.
   --  @param Source CLI-owned diagnostic source, or null to disable it.
   procedure Use_Source
     (Self   : in out Instance;
      Source : Problem_Source);

   --  Return the normalizer version included in language-server analysis provenance.
   --  @param Self Adapter.
   --  @return Adapter version.
   overriding function Version (Self : Instance) return String;

   --  Convert bounded language-server text to findings without treating unavailable output as a pass.
   --  @param Path Project-relative source path.
   --  @param Problems Bounded language-server text.
   --  @param Snapshot Immutable input identifier.
   --  @param Result Normalized optional analysis.
   --  @param Status Success or malformed-data failure.
   procedure Normalize_Problems
     (Path     : String;
      Problems : String;
      Snapshot : String;
      Result   : out Model_Runner.Code_Health.Ada.Source_Analysis;
      Status   : out Model_Runner.Errors.Error_Info);

   --  Obtain and normalize optional diagnostics for changed sources within the assessment deadline.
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

private

   type Instance is limited new Model_Runner.Code_Health.Ada.Source_Analyzer with record
      Source : Problem_Source;
   end record;

end Model_Runner.Code_Health.Ada_LSP_Adapter;
