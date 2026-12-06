with Ada.Containers.Vectors;
with Ada.Strings.Unbounded;

with Model_Runner.Code_Health.Providers;
with Model_Runner.Errors;

--  Declarative check profiles and their configuration-time validation.
package Model_Runner.Code_Health.Profiles is
   --  Declarative check profiles and their configuration-time validation.

   --  Provider source-scope vocabulary shared by profile definitions.
   subtype Scope_Kind is Model_Runner.Code_Health.Providers.Scope_Kind;
   --  Scope that inspects only the requested changed-file population.
   Changed_Files   : constant Scope_Kind := Model_Runner.Code_Health.Providers.Changed_Files;
   --  Scope that includes established dependencies of the change.
   Dependency_Scope : constant Scope_Kind := Model_Runner.Code_Health.Providers.Dependency_Scope;
   --  Scope that inspects the complete configured project.
   Whole_Project   : constant Scope_Kind := Model_Runner.Code_Health.Providers.Whole_Project;

   --  Permitted reuse policy for a selected check.
   --  @enum No_Cache Execute the check for every assessment.
   --  @enum Exact_Inputs Reuse only evidence bound to identical complete inputs.
   type Cache_Kind is
     (No_Cache,
      Exact_Inputs);

   --  Declarative check identity, source scope, blocking policy and execution limits.
   --  @field Identifier Stable check identity within the profile.
   --  @field Provider Provider identity required to run this check.
   --  @field Level Assessment level at which this check is selected.
   --  @field Required Whether absent or failed execution prevents acceptance.
   --  @field Block_On Least normalized diagnostic severity considered blocking.
   --  @field Scope Required and authorized source extent.
   --  @field Timeout_Seconds Maximum check execution time in seconds.
   --  @field Dependencies Identities of prerequisite checks.
   --  @field Cache Permitted evidence reuse policy.
   --  @field Tool_Requirements Tool identities or capabilities required by the check.
   --  @field Output_Limit Maximum retained check output in bytes.
   type Check_Definition is record
      Identifier        : Ada.Strings.Unbounded.Unbounded_String;
      Provider          : Ada.Strings.Unbounded.Unbounded_String;
      Level             : Check_Level := Fast;
      Required          : Boolean := True;
      Block_On          : Diagnostic_Severity := Error;
      Scope             : Scope_Kind := Changed_Files;
      Timeout_Seconds   : Natural := 10;
      Dependencies      : String_Lists.Vector;
      Cache             : Cache_Kind := Exact_Inputs;
      Tool_Requirements : String_Lists.Vector;
      Output_Limit      : Natural := 8 * 1024;
   end record;

   --  Named check profiles retained for configuration validation and selection.
   type Profile_Set is private;

   --  Add one declarative check to the named profile.
   --  @param To Profile set to update.
   --  @param Profile Profile name.
   --  @param Check Check definition to add.
   procedure Add
     (To      : in out Profile_Set;
      Profile : String;
      Check   : Check_Definition);

   --  Count named profiles in the set.
   --  @param From Profile set.
   --  @return Number of profiles.
   function Profile_Count (From : Profile_Set) return Natural;

   --  Return a profile name by its one-based index.
   --  @param From Profile set.
   --  @param Index One-based profile index.
   --  @return Profile name.
   function Profile_Name
     (From  : Profile_Set;
      Index : Positive) return String;

   --  Count checks in a named profile, returning zero when absent.
   --  @param From Profile set.
   --  @param Profile Profile name.
   --  @return Number of checks, or zero when absent.
   function Check_Count
     (From    : Profile_Set;
      Profile : String) return Natural;

   --  Read one check definition from a named profile.
   --  @param From Profile set.
   --  @param Profile Profile name.
   --  @param Index One-based check index.
   --  @return Check definition.
   function Check_At
     (From    : Profile_Set;
      Profile : String;
      Index   : Positive) return Check_Definition;

   --  Select the checks a provider receives for one assessment level.
   --  A profile containing no check at Level is rejected rather than
   --  silently falling back to provider defaults.
   --  @param From Validated profile set.
   --  @param Profile Profile name.
   --  @param Level Assessment level.
   --  @param Result Selected identifiers and required flags.
   --  @param Status Success or schema violation.
   procedure Select_Checks
     (From    : Profile_Set;
      Profile : String;
      Level   : Check_Level;
      Result  : out Model_Runner.Code_Health.Providers.Requested_Check_Lists.Vector;
      Status  : out Model_Runner.Errors.Error_Info);

   --  Validate identifiers, bounds, mandatory providers, dependencies and
   --  dependency acyclicity.  Optional checks may name an unavailable
   --  provider; they remain explicitly unavailable when selected later.
   --  @param Item Profile set to validate.
   --  @param Providers Available providers.
   --  @param Status Success or schema violation.
   procedure Validate
     (Item      : Profile_Set;
      Providers : Model_Runner.Code_Health.Providers.Registry;
      Status    : out Model_Runner.Errors.Error_Info);

   --  Sixteen hexadecimal digits covering profile policy semantics.  Input
   --  insertion order and dependency-list order do not change the result.
   --  @param Item Profile set.
   --  @return Stable semantic fingerprint.
   function Fingerprint (Item : Profile_Set) return String;

   --  Parse a normalized severity spelling or return a schema violation.
   --  @param Text Severity spelling.
   --  @param Value Parsed severity.
   --  @param Status Success or schema violation.
   procedure Severity_Of
     (Text   : String;
      Value  : out Diagnostic_Severity;
      Status : out Model_Runner.Errors.Error_Info);

private

   package Check_Lists is new Ada.Containers.Vectors
     (Index_Type => Positive, Element_Type => Check_Definition);

   type Named_Profile is record
      Name   : Ada.Strings.Unbounded.Unbounded_String;
      Checks : Check_Lists.Vector;
   end record;

   package Profile_Lists is new Ada.Containers.Vectors
     (Index_Type => Positive, Element_Type => Named_Profile);

   type Profile_Set is record
      Items : Profile_Lists.Vector;
   end record;

end Model_Runner.Code_Health.Profiles;
