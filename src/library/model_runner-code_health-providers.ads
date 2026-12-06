with Ada.Containers.Vectors;
with Ada.Real_Time;
with Ada.Strings.Unbounded;

with Model_Runner.Cancellation;
with Model_Runner.Code_Health.Diagnostics;
with Model_Runner.Errors;
with Model_Runner.Framework.Execution;

--  Deterministic adapters between Code Health and language-specific tools.
--  Providers receive bounded authority in an Analysis_Request; they do not
--  prompt a model, approve tool calls, or decide that a task is complete.
package Model_Runner.Code_Health.Providers is
   --  Deterministic adapters between Code Health and language-specific tools.
   --  Providers receive bounded authority in an Analysis_Request; they do not
   --  prompt a model, approve tool calls, or decide that a task is complete.

   --  The only process capability visible to a provider. Framework-backed
   --  runners enforce Rules and bind execution to the owning transaction;
   --  tests can supply a deterministic implementation without a process.
   type Command_Runner is limited interface;
   --  Reference to a caller-authorized provider process capability.
   type Command_Runner_Reference is access all Command_Runner'Class;

   --  Execute a provider command within the supplied authority, deadline and cancellation policy.
   --  @param Self Authorized runner.
   --  @param Rules Requested policy, intersected with its authority.
   --  @param Command Program and arguments.
   --  @param Directory Confined working directory.
   --  @param Deadline Execution deadline.
   --  @param Cancel Owning cancellation token.
   --  @param Result Process outcome.
   --  @param Status Success or operational failure.
   procedure Run
     (Self      : in out Command_Runner;
      Rules     : Model_Runner.Framework.Execution.Policy;
      Command   : String;
      Directory : String;
      Deadline  : Ada.Real_Time.Time;
      Cancel    : Model_Runner.Cancellation.Token_Reference;
      Result    : out Model_Runner.Framework.Execution.Outcome;
      Status    : out Model_Runner.Errors.Error_Info) is abstract;

   --  Observed outcome of one selected provider check.
   --  @enum Check_Not_Run The selected check has not executed.
   --  @enum Check_Passed The check completed without findings or failure.
   --  @enum Check_Findings The check completed and reported findings.
   --  @enum Check_Unavailable The provider or required tool could not supply the check.
   --  @enum Check_Timed_Out The check exhausted its execution deadline.
   --  @enum Check_Cancelled Cooperative cancellation interrupted the check.
   --  @enum Check_Failed The check failed operationally.
   --  @enum Check_Stale The result does not match current inputs.
   type Check_Status is
     (Check_Not_Run,
      Check_Passed,
      Check_Findings,
      Check_Unavailable,
      Check_Timed_Out,
      Check_Cancelled,
      Check_Failed,
      Check_Stale);

   --  Authorized source extent that the provider must inspect or explicitly report unavailable.
   --  @enum Changed_Files Inspect the explicit changed-file population only.
   --  @enum Dependency_Scope Inspect the established dependency scope of the change.
   --  @enum Whole_Project Inspect the complete configured project source population.
   --  The source extent a selected check is authorized and required to
   --  inspect.  Providers must not silently widen Changed_Files, and must
   --  report when a dependency scope cannot be established reliably.
   type Scope_Kind is
     (Changed_Files,
      Dependency_Scope,
      Whole_Project);

   --  Validated check selection with explicit provider, policy, source scope and resource limits.
   --  @field Identifier Stable identity of the selected check.
   --  @field Provider Identity of the provider authorized to execute it.
   --  @field Required Whether a missing or non-passing check prevents acceptance.
   --  @field Block_On Least diagnostic severity considered blocking.
   --  @field Scope Authorized and required source extent.
   --  @field Timeout_Seconds Per-check execution time limit in seconds.
   --  @field Dependencies Identities of prerequisite checks.
   --  @field Cacheable Whether exact-input reuse is permitted.
   --  @field Tool_Requirements Required tool identities or capabilities.
   --  @field Output_Limit Maximum retained check output in bytes.
   --  One check selected by the validated profile.  Providers may omit a
   --  selected check only when it is inapplicable to every requested input.
   type Requested_Check is record
      Identifier        : Ada.Strings.Unbounded.Unbounded_String;
      Provider          : Ada.Strings.Unbounded.Unbounded_String;
      Required          : Boolean := True;
      Block_On          : Diagnostic_Severity := Error;
      Scope             : Scope_Kind := Changed_Files;
      Timeout_Seconds   : Natural := 10;
      Dependencies      : String_Lists.Vector;
      Cacheable         : Boolean := True;
      Tool_Requirements : String_Lists.Vector;
      Output_Limit      : Natural := 8 * 1024;
   end record;

   --  Ordered selected checks passed to a provider.
   package Requested_Check_Lists is new Ada.Containers.Vectors
     (Index_Type => Positive, Element_Type => Requested_Check);

   --  Bounded provider inputs and execution authority for one immutable source analysis.
   --  @field Project_Root Qualified owning project root used for path and authority checks.
   --  @field Analysis_Root Confined source root that the provider is authorized to inspect.
   --  @field Change_Id Exact change identity used to bind analysis results.
   --  @field Changed_Files Existing changed paths included in the requested analysis scope.
   --  @field Project_Files Complete project source inventory made available for scope resolution.
   --  @field Dependencies Known dependencies relevant to the selected checks.
   --  @field Affected_Tests Tests selected by source and dependency analysis.
   --  @field Affected_Test_Directories Directories containing the selected test population.
   --  @field Fallback_Test Configured whole-project test command used when narrower selection is unavailable.
   --  @field Level Requested analysis depth.
   --  @field Checks Validated checks that the provider must execute or explicitly classify.
   --  @field Configuration Exact check-configuration identity used by the analysis.
   --  @field Started Monotonic analysis start time.
   --  @field Deadline Absolute cooperative deadline for all provider work.
   --  @field Cancel Owning cooperative cancellation token, or null.
   --  @field Execution_Policy Requested command authority, intersected with the runner's actual permissions.
   --  @field Runner Only process-execution capability made available to the provider.
   --  @field Baseline_Id Independent baseline evidence used for comparison.
   --  @field Task_Id Owning native task identity.
   --  @field Generation Execution generation fencing the analysis to one task attempt.
   --  @field Environment Environment identity to which the provider result must be bound.
   type Analysis_Request is record
      Project_Root       : Ada.Strings.Unbounded.Unbounded_String;
      Analysis_Root      : Ada.Strings.Unbounded.Unbounded_String;
      Change_Id          : Ada.Strings.Unbounded.Unbounded_String;
      Changed_Files      : String_Lists.Vector;
      --  Relevant paths removed by this change.  They remain provider inputs
      --  for applicability and dependency/test selection, but must not be
      --  handed to source analyzers as readable current files.
      Removed_Files      : String_Lists.Vector;
      Project_Files      : String_Lists.Vector;
      Dependencies       : String_Lists.Vector;
      Affected_Tests     : String_Lists.Vector;
      Affected_Test_Directories : String_Lists.Vector;
      Fallback_Test      : Ada.Strings.Unbounded.Unbounded_String;
      Level              : Check_Level := Fast;
      Checks             : Requested_Check_Lists.Vector;
      Configuration      : Ada.Strings.Unbounded.Unbounded_String;
      Started            : Ada.Real_Time.Time := Ada.Real_Time.Time_First;
      Deadline           : Ada.Real_Time.Time := Ada.Real_Time.Time_Last;
      Cancel             : Model_Runner.Cancellation.Token_Reference := null;
      Execution_Policy   : Model_Runner.Framework.Execution.Policy;
      Runner             : Command_Runner_Reference := null;
      Baseline_Id        : Ada.Strings.Unbounded.Unbounded_String;
      Task_Id            : Ada.Strings.Unbounded.Unbounded_String;
      Generation         : Natural := 0;
      Environment        : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   --  Outcome and retained evidence for one selected check.
   --  @field Identifier Identity of the selected check.
   --  @field Status Observed execution outcome.
   --  @field Required Whether the profile required this check.
   --  @field Detail Bounded operational explanation of the outcome.
   --  @field Evidence Immutable references to supporting output and artifacts.
   type Check_Result is record
      Identifier : Ada.Strings.Unbounded.Unbounded_String;
      Status     : Check_Status := Check_Not_Run;
      Required   : Boolean := True;
      Detail     : Ada.Strings.Unbounded.Unbounded_String;
      Evidence   : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   --  Ordered normalized results returned by selected checks.
   package Check_Result_Lists is new Ada.Containers.Vectors
     (Index_Type => Positive, Element_Type => Check_Result);

   --  Provider outcome with source, configuration, toolchain and environment provenance.
   --  @field Provider_Id Stable identity of the producing provider.
   --  @field Provider_Version Version of the provider contract used for analysis.
   --  @field Checks Outcome of each selected check, including unavailable and interrupted work.
   --  @field Diagnostics Normalized findings retained from the provider.
   --  @field Files_Analyzed Exact file population actually inspected.
   --  @field Input_Fingerprint Fingerprint of the exact analyzed source inputs.
   --  @field Configuration_Fingerprint Fingerprint of the effective check configuration.
   --  @field Toolchain_Fingerprint Fingerprint of the tools that produced this result.
   --  @field Environment_Fingerprint Fingerprint of the execution environment.
   --  @field Timed_Out Whether the provider exhausted its deadline.
   --  @field Cancelled Whether cooperative cancellation interrupted analysis.
   --  @field Exit_Status Provider process exit status, when applicable.
   --  @field Evidence Immutable references to retained provider output and supporting artifacts.
   --  @field Duration Elapsed provider execution time in seconds.
   --  @field Resource_Summary Provider-reported resource usage for operational inspection.
   type Analysis_Result is record
      Provider_Id              : Ada.Strings.Unbounded.Unbounded_String;
      Provider_Version         : Ada.Strings.Unbounded.Unbounded_String;
      Checks                   : Check_Result_Lists.Vector;
      Diagnostics              : Model_Runner.Code_Health.Diagnostics.Diagnostic_List;
      Files_Analyzed           : String_Lists.Vector;
      Input_Fingerprint        : Ada.Strings.Unbounded.Unbounded_String;
      Configuration_Fingerprint : Ada.Strings.Unbounded.Unbounded_String;
      Toolchain_Fingerprint    : Ada.Strings.Unbounded.Unbounded_String;
      Environment_Fingerprint  : Ada.Strings.Unbounded.Unbounded_String;
      Timed_Out                : Boolean := False;
      Cancelled                : Boolean := False;
      Exit_Status              : Integer := 0;
      Evidence                 : String_Lists.Vector;
      Duration                 : Standard.Duration := 0.0;
      Resource_Summary         : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   --  Language-specific analyzer receiving bounded inputs and returning normalized observations.
   type Provider is limited interface;
   --  Reference to a registered language-specific analyzer.
   type Provider_Reference is access all Provider'Class;

   --  Optional provider capability for proving that persisted results still
   --  have exactly the same configuration, toolchain and environment.
   --  Providers without this interface are always executed.
   type Cache_Aware_Provider is limited interface;

   --  Current prerequisite fingerprints used to validate exact-input reuse.
   --  @field Reusable Whether the provider can establish complete reuse prerequisites.
   --  @field Configuration_Fingerprint Current effective check configuration fingerprint.
   --  @field Toolchain_Fingerprint Current analysis toolchain fingerprint.
   --  @field Environment_Fingerprint Current analysis environment fingerprint.
   --  @field Detail Explanation when reuse prerequisites cannot be established.
   type Cache_Probe is record
      Reusable                  : Boolean := False;
      Configuration_Fingerprint : Ada.Strings.Unbounded.Unbounded_String;
      Toolchain_Fingerprint     : Ada.Strings.Unbounded.Unbounded_String;
      Environment_Fingerprint   : Ada.Strings.Unbounded.Unbounded_String;
      Detail                    : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   --  Probe only the prerequisites needed to validate a cache key.  It may
   --  inspect authorized tool versions but must not perform the analysis.
   --  @param Self Cache-aware provider.
   --  @param Request Immutable bounded request.
   --  @param Result Reuse decision and current fingerprints.
   --  @param Status Success or operational failure.
   procedure Probe_Cache
     (Self    : in out Cache_Aware_Provider;
      Request : Analysis_Request;
      Result  : out Cache_Probe;
      Status  : out Model_Runner.Errors.Error_Info) is abstract;

   --  Contain exceptions and reject incomplete reusable fingerprints.
   --  @param Self Cache-aware provider.
   --  @param Request Immutable bounded request.
   --  @param Result Validated reuse decision and current fingerprints.
   --  @param Status Success or contained provider failure.
   procedure Probe_Cache_Safely
     (Self    : in out Cache_Aware_Provider'Class;
      Request : Analysis_Request;
      Result  : out Cache_Probe;
      Status  : out Model_Runner.Errors.Error_Info);

   --  Return the provider's stable identifier.
   --  @param Self Provider.
   --  @return Stable provider identifier.
   function Identifier (Self : Provider) return String is abstract;

   --  Return the provider's semantic contract version.
   --  @param Self Provider.
   --  @return Stable semantic version.
   function Version (Self : Provider) return String is abstract;

   --  Check whether this provider analyzes the requested path and assessment level.
   --  @param Self Provider.
   --  @param Path Project-relative path.
   --  @param Level Requested analysis level.
   --  @return Whether this provider applies.
   function Supports
     (Self  : Provider;
      Path  : String;
      Level : Check_Level) return Boolean is abstract;

   --  Run the selected checks against the request's immutable source and bounded authority.
   --  @param Self Provider.
   --  @param Request Immutable bounded request.
   --  @param Result Normalized result.
   --  @param Status Success or operational failure.
   procedure Analyze
     (Self    : in out Provider;
      Request : Analysis_Request;
      Result  : out Analysis_Result;
      Status  : out Model_Runner.Errors.Error_Info) is abstract;

   --  Validate the complete result at the trust boundary before it can be
   --  rendered or persisted.  Expected values are optional for callers
   --  validating stored data; the live dispatcher supplies all of them.
   --  @param Item Result to validate.
   --  @param Status Success or structural violation.
   --  @param Expected_Provider Required provider identity, when known.
   --  @param Expected_Version Required provider version, when known.
   --  @param Expected_Snapshot Required snapshot, when known.
   --  @param Project_Root Root used to confine diagnostic paths.
   procedure Validate_Result
     (Item             : Analysis_Result;
      Status           : out Model_Runner.Errors.Error_Info;
      Expected_Provider : String := "";
      Expected_Version : String := "";
      Expected_Snapshot : String := "";
      Project_Root     : String := "");

   --  Invoke a provider without allowing an exception or malformed result
   --  to escape into the owning agent session.  Operational provider errors
   --  remain errors; Result is replaced with a non-passing synthetic check.
   --  @param Self Provider to invoke.
   --  @param Request Immutable bounded request.
   --  @param Result Validated or synthetic non-passing result.
   --  @param Status Success or contained provider failure.
   procedure Analyze_Safely
     (Self    : in out Provider'Class;
      Request : Analysis_Request;
      Result  : out Analysis_Result;
      Status  : out Model_Runner.Errors.Error_Info);

   --  A registry is explicit state so tests and concurrent harnesses do not
   --  depend on elaboration order or mutate one process-wide singleton.
   type Registry is tagged private;
   --  Ordered selection of provider references from an explicit registry.
   type Provider_List is private;

   --  Register a provider after rejecting invalid or duplicate identities.
   --  @param Into Registry to update.
   --  @param Item Provider to register.
   --  @param Status Success or duplicate/invalid provider failure.
   procedure Register
     (Into   : in out Registry;
      Item   : not null Provider_Reference;
      Status : out Model_Runner.Errors.Error_Info);

   --  Count the providers registered in this registry.
   --  @param From Registry.
   --  @return Number of providers.
   function Length (From : Registry) return Natural;

   --  Count provider references in an explicit selection.
   --  @param From Provider list.
   --  @return Number of providers.
   function Length (From : Provider_List) return Natural;

   --  Return one provider reference by its one-based selection index.
   --  @param From Provider list.
   --  @param Index One-based index.
   --  @return Provider reference.
   function Element
     (From  : Provider_List;
      Index : Positive) return Provider_Reference;

   --  Test whether the registry contains the requested provider identity.
   --  @param Within Registry.
   --  @param Identifier Provider identifier.
   --  @return Whether it is registered.
   function Contains
     (Within     : Registry;
      Identifier : String) return Boolean;

   --  Look up a provider by identity, returning null when absent.
   --  @param Within Registry.
   --  @param Identifier Provider identifier.
   --  @return Provider reference, or null.
   function Find
     (Within     : Registry;
      Identifier : String) return Provider_Reference;

   --  Every applicable provider, sorted by identifier regardless of the
   --  order in which providers were registered.
   --  @param From Registry.
   --  @param Path Project-relative path.
   --  @param Level Requested level.
   --  @return Deterministically ordered applicable providers.
   function Select_Providers
     (From  : Registry;
      Path  : String;
      Level : Check_Level) return Provider_List;

   --  Validate a stable provider or check identifier spelling.
   --  @param Value Candidate identifier.
   --  @return Whether it is valid.
   function Valid_Identifier (Value : String) return Boolean;

   --  Validate a provider's semantic version spelling.
   --  @param Value Candidate version.
   --  @return Whether it is valid.
   function Valid_Version (Value : String) return Boolean;

private

   package Provider_Vectors is new Ada.Containers.Vectors
     (Index_Type => Positive, Element_Type => Provider_Reference);

   type Registry is tagged record
      Items : Provider_Vectors.Vector;
   end record;

   type Provider_List is record
      Items : Provider_Vectors.Vector;
   end record;

end Model_Runner.Code_Health.Providers;
