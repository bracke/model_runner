with Ada.Real_Time;

with Model_Runner.Cancellation;
with Model_Runner.Code_Health.Diagnostics;
with Model_Runner.Code_Health.Providers;
with Model_Runner.Errors;

--  Native Ada analysis. External programs are reached only through the
--  provider request's policy-bound runner; shared source measurements are
--  supplied by an adapter owned by ada_quality.
package Model_Runner.Code_Health.Ada is
   --  Native Ada analysis. External programs are reached only through the
   --  provider request's policy-bound runner; shared source measurements are
   --  supplied by an adapter owned by ada_quality.

   package P renames Model_Runner.Code_Health.Providers;
   package D renames Model_Runner.Code_Health.Diagnostics;

   --  Normalized source-check result with findings and exact input/toolchain provenance.
   --  @field Check Status and evidence of the source check, including unavailable and interrupted outcomes.
   --  @field Diagnostics Normalized findings retained from inspected sources.
   --  @field Files_Analyzed Project-relative sources actually inspected, rather than merely requested.
   --  @field Toolchain_Fingerprint Analyzer versions and tool identities bound to this result.
   type Source_Analysis is record
      Check                 : P.Check_Result;
      Diagnostics           : D.Diagnostic_List;
      Files_Analyzed        : String_Lists.Vector;
      Toolchain_Fingerprint : String_Lists.Vector;
   end record;

   --  Caller-supplied native source-analysis capability with deadline and cancellation bounds.
   type Source_Analyzer is limited interface;
   --  Borrowed analyzer reference; the caller retains ownership during provider use.
   type Source_Analyzer_Reference is access all Source_Analyzer'Class;

   --  Return the analyzer version used in assessment provenance.
   --  @param Self Source analyzer.
   --  @return Semantic analyzer version.
   function Version (Self : Source_Analyzer) return String is abstract;

   --  Analyze changed sources against the supplied immutable snapshot within the owning deadline.
   --  @param Self Source analyzer.
   --  @param Project_Root Canonical project root.
   --  @param Changed Project-relative changed sources.
   --  @param Configuration Configuration fingerprint.
   --  @param Snapshot Immutable input identifier.
   --  @param Deadline Owning assessment deadline.
   --  @param Cancel Owning cancellation token.
   --  @param Result Normalized source analysis.
   --  @param Status Success or analysis failure.
   procedure Analyze_Changed_Sources
     (Self          : in out Source_Analyzer;
      Project_Root  : String;
      Changed       : String_Lists.Vector;
      Configuration : String;
      Snapshot      : String;
      Deadline      : Standard.Ada.Real_Time.Time;
      Cancel        : Model_Runner.Cancellation.Token_Reference;
      Result        : out Source_Analysis;
      Status        : out Model_Runner.Errors.Error_Info) is abstract;

   --  Ada provider combining configured source analysis, optional editor findings and authorized checks.
   type Instance is limited new P.Provider and P.Cache_Aware_Provider with private;

   --  Bind the optional native source and language-server analyzers to an Ada provider.
   --  @param Self Ada provider to initialize.
   --  @param Source_Checker Optional shared source-quality adapter.
   --  @param Language_Checker Optional editor-diagnostic adapter.
   procedure Initialize
     (Self           : in out Instance;
      Source_Checker : Source_Analyzer_Reference := null;
      Language_Checker : Source_Analyzer_Reference := null);

   --  Return the stable native Ada provider identifier.
   --  @param Self Ada provider.
   --  @return Provider identifier.
   overriding function Identifier (Self : Instance) return String;

   --  Return the native Ada provider version for cache and evidence binding.
   --  @param Self Ada provider.
   --  @return Provider version.
   overriding function Version (Self : Instance) return String;

   --  Report whether the path is eligible for native Ada checks at the requested level.
   --  @param Self Ada provider to query.
   --  @param Path Candidate project-relative source, project or manifest path.
   --  @param Level Requested assessment depth.
   --  @return  Whether the provider recognizes the path for this assessment level.
   overriding function Supports
     (Self  : Instance;
      Path  : String;
      Level : Check_Level) return Boolean;

   --  Run the requested Ada checks through the bound analyzers and policy-restricted command runner.
   --  @param Self Configured Ada provider.
   --  @param Request Source-bound check selection, execution authority and resource limits.
   --  @param Result Normalized check outcomes, diagnostics and provenance.
   --  @param Status Success or assessment failure; missing evidence remains explicit in Result.
   overriding procedure Analyze
     (Self    : in out Instance;
      Request : P.Analysis_Request;
      Result  : out P.Analysis_Result;
      Status  : out Model_Runner.Errors.Error_Info);

   --  Determine whether assessment inputs and tool identities permit reuse without running checks.
   --  @param Self Configured Ada provider.
   --  @param Request Current source-bound assessment request.
   --  @param Result Reuse eligibility and configuration, environment and toolchain fingerprints.
   --  @param Status Success or failure determining cache identity.
   overriding procedure Probe_Cache
     (Self    : in out Instance;
      Request : P.Analysis_Request;
      Result  : out P.Cache_Probe;
      Status  : out Model_Runner.Errors.Error_Info);

private

   type Instance is limited new P.Provider and P.Cache_Aware_Provider with record
      Source_Checker   : Source_Analyzer_Reference := null;
      Language_Checker : Source_Analyzer_Reference := null;
   end record;

end Model_Runner.Code_Health.Ada;
