with Ada.Containers.Vectors;
with Ada.Strings.Unbounded;

with Model_Runner.Errors;

--  Provider-independent findings.  Providers retain their native identity
--  here; presentation and blocking policy are applied later by the harness.
package Model_Runner.Code_Health.Diagnostics is
   --  Provider-independent findings.  Providers retain their native identity
   --  here; presentation and blocking policy are applied later by the harness.

   --  Provider-independent source path and optional line/column location.
   --  @field Path Normalized source path when available.
   --  @field Line Source line number, or zero when absent.
   --  @field Column Source column number, or zero when absent.
   type Source_Location is record
      Path   : Ada.Strings.Unbounded.Unbounded_String;
      Line   : Natural := 0;
      Column : Natural := 0;
   end record;

   --  Ordered related source locations for a normalized finding.
   package Location_Lists is new Ada.Containers.Vectors
     (Index_Type => Positive, Element_Type => Source_Location);

   --  Normalized provider finding with a stable identity and exact source evidence binding.
   --  @field Provider Stable identifier of the provider that produced the finding.
   --  @field Check_Id Configured check responsible for the finding.
   --  @field Rule_Id Provider rule identifying the reported condition.
   --  @field Severity Normalized severity used by blocking and presentation policies.
   --  @field Path Normalized project-relative source path, when the finding has one.
   --  @field Line Source line number, or zero when no line location is available.
   --  @field Column Source column number, or zero when no column location is available.
   --  @field Symbol Affected symbol identity, when supplied by the provider.
   --  @field Message Bounded human-readable description of the finding.
   --  @field Explanation Additional technical context explaining the condition.
   --  @field Remediation Provider guidance on how to address the finding.
   --  @field Fingerprint Harness-computed stable identity of the normalized finding.
   --  @field Evidence_Id Immutable evidence record retaining the provider outcome.
   --  @field Native_Code Provider's original diagnostic code.
   --  @field Snapshot Exact source snapshot to which the finding applies.
   --  @field Related Additional source locations associated with the finding.
   --  @field Provenance Ordered provenance references supporting interpretation of the finding.
   type Diagnostic is record
      Provider        : Ada.Strings.Unbounded.Unbounded_String;
      Check_Id        : Ada.Strings.Unbounded.Unbounded_String;
      Rule_Id         : Ada.Strings.Unbounded.Unbounded_String;
      Severity        : Diagnostic_Severity := Information;
      Path            : Ada.Strings.Unbounded.Unbounded_String;
      Line            : Natural := 0;
      Column          : Natural := 0;
      Symbol          : Ada.Strings.Unbounded.Unbounded_String;
      Message         : Ada.Strings.Unbounded.Unbounded_String;
      Explanation     : Ada.Strings.Unbounded.Unbounded_String;
      Remediation     : Ada.Strings.Unbounded.Unbounded_String;
      Fingerprint     : Ada.Strings.Unbounded.Unbounded_String;
      Evidence_Id     : Ada.Strings.Unbounded.Unbounded_String;
      Native_Code     : Ada.Strings.Unbounded.Unbounded_String;
      Snapshot        : Ada.Strings.Unbounded.Unbounded_String;
      Related         : Location_Lists.Vector;
      Provenance      : String_Lists.Vector;
   end record;

   --  Owned ordered collection of normalized provider findings.
   type Diagnostic_List is private;

   --  Validate provider data, normalize its path and compute the harness's
   --  stable fingerprint. Invalid data never enters evidence or feedback.
   --  @param Item Diagnostic to prepare.
   --  @param Status Success or structural violation.
   --  @param Project_Root Optional path-confinement root.
   procedure Prepare
     (Item         : in out Diagnostic;
      Status       : out Model_Runner.Errors.Error_Info;
      Project_Root : String := "");

   --  Validate and normalize a provider finding before appending it to the list.
   --  @param To Diagnostic list to update.
   --  @param Item Provider diagnostic.
   --  @param Status Success or structural violation.
   --  @param Project_Root Optional path-confinement root.
   procedure Append_Validated
     (To           : in out Diagnostic_List;
      Item         : Diagnostic;
      Status       : out Model_Runner.Errors.Error_Info;
      Project_Root : String := "");

   --  Return the number of normalized findings in the diagnostic list.
   --  @param From Diagnostic list.
   --  @return Number of findings.
   function Length (From : Diagnostic_List) return Natural;

   --  Return the normalized finding at the supplied one-based list position.
   --  @param From Diagnostic list.
   --  @param Index One-based index.
   --  @return Diagnostic.
   function Element
     (From  : Diagnostic_List;
      Index : Positive) return Diagnostic;

   --  Return the stable semantic identity of the prepared diagnostic.
   --  @param Item Diagnostic.
   --  @return Stable semantic fingerprint.
   function Fingerprint_Of (Item : Diagnostic) return String;

   --  Return whether policy blocks on it.
   --  @param Item Diagnostic.
   --  @param Threshold Least blocking severity.
   --  @return Whether policy blocks on it.
   function Blocks
     (Item      : Diagnostic;
      Threshold : Diagnostic_Severity) return Boolean;

   --  Return the number of retained findings at the requested severity.
   --  @param From Diagnostic list.
   --  @param Severity Severity to count.
   --  @return Matching count.
   function Count
     (From     : Diagnostic_List;
      Severity : Diagnostic_Severity) return Natural;

   --  Order retained findings deterministically for evidence and presentation.
   --  @param Item Diagnostic list to sort deterministically.
   procedure Sort (Item : in out Diagnostic_List);

   --  Merge only matching semantic identities and retain every contributor.
   --  @param Item Diagnostic list to consolidate.
   procedure Deduplicate (Item : in out Diagnostic_List);

   --  A diagnostic in the framework's canonical, length-framed record
   --  format.  This is the representation embedded in immutable Code
   --  Health baseline and assessment evidence.
   --  @param Item Diagnostic.
   --  @return Canonical serialized record.
   function Serialize (Item : Diagnostic) return String;

   --  Read a canonical diagnostic record and reject malformed fields.
   --  @param Text Canonical serialized record.
   --  @param Item Parsed diagnostic.
   --  @param Status Success or structural violation.
   procedure Parse
     (Text   : String;
      Item   : out Diagnostic;
      Status : out Model_Runner.Errors.Error_Info);

private

   package Diagnostic_Vectors is new Ada.Containers.Vectors
     (Index_Type => Positive, Element_Type => Diagnostic);

   type Diagnostic_List is record
      Items : Diagnostic_Vectors.Vector;
   end record;

end Model_Runner.Code_Health.Diagnostics;
