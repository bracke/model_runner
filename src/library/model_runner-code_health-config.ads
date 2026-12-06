with Ada.Strings.Unbounded;

with Model_Runner.Code_Health.Profiles;
with Model_Runner.Code_Health.Providers;
with Model_Runner.Errors;

--  Validated interactive Code Health settings.  Project-task policy is
--  resolved by the framework and may only strengthen these preferences.
package Model_Runner.Code_Health.Config is
   --  Validated interactive Code Health settings.  Project-task policy is
   --  resolved by the framework and may only strengthen these preferences.

   --  Interactive assessment configuration and bounded remediation preferences.
   --  @field Enabled Whether interactive Code Health assessment is enabled.
   --  @field On_Edit Whether file edits trigger assessment.
   --  @field Fast_Profile Profile selected for fast checks.
   --  @field Focused_Profile Profile selected for focused checks.
   --  @field Focused_Test Optional focused test selection.
   --  @field Maximum_Stagnant Maximum consecutive repair attempts without progress.
   --  @field Maximum_Assessments Maximum assessments within one remediation controller.
   --  @field Feedback_Limit Maximum feedback bytes returned to the model.
   --  @field Fast_Deadline Fast assessment time budget in seconds.
   --  @field Focused_Deadline Focused assessment time budget in seconds.
   type Settings is record
      Enabled          : Boolean := False;
      On_Edit          : Boolean := True;
      Fast_Profile     : Ada.Strings.Unbounded.Unbounded_String;
      Focused_Profile  : Ada.Strings.Unbounded.Unbounded_String;
      Focused_Test     : Ada.Strings.Unbounded.Unbounded_String;
      Maximum_Stagnant : Natural := 3;
      Maximum_Assessments : Natural := 12;
      Feedback_Limit   : Natural := 8 * 1024;
      Fast_Deadline    : Natural := 10;
      Focused_Deadline : Natural := 120;
   end record;

   --  Disabled-by-default assessment settings with bounded deadlines and repair limits.
   Defaults : constant Settings;

   --  Apply one key from the global settings file.  Unknown code-health
   --  keys are refused, as are malformed booleans and numeric values.
   --  @param Item Settings to update.
   --  @param Name Full code-health key.
   --  @param Value Text value.
   --  @param Status Success or schema violation.
   procedure Set
     (Item   : in out Settings;
      Name   : String;
      Value  : String;
      Status : out Model_Runner.Errors.Error_Info);

   --  Validate scalar configuration bounds independently of provider registration.
   --  @param Item Settings whose scalar bounds are checked.
   --  @param Status Success or schema violation.
   procedure Validate
     (Item   : Settings;
      Status : out Model_Runner.Errors.Error_Info);

   --  Validate settings together with the selected profiles and available providers.
   --  @param Item Settings to validate.
   --  @param Defined Available profiles.
   --  @param Providers Registered providers.
   --  @param Status Success or schema violation.
   procedure Validate
     (Item      : Settings;
      Defined   : Model_Runner.Code_Health.Profiles.Profile_Set;
      Providers : Model_Runner.Code_Health.Providers.Registry;
      Status    : out Model_Runner.Errors.Error_Info);

   --  Sixteen hexadecimal digits covering settings and profile semantics.
   --  @param Item Validated settings.
   --  @param Defined Profile definitions whose semantics are included.
   --  @return Stable policy fingerprint.
   function Fingerprint
     (Item     : Settings;
      Defined  : Model_Runner.Code_Health.Profiles.Profile_Set) return String;

private

   Defaults : constant Settings :=
     (Enabled             => False,
      On_Edit             => True,
      Fast_Profile        => Ada.Strings.Unbounded.To_Unbounded_String ("ada-fast"),
      Focused_Profile     => Ada.Strings.Unbounded.To_Unbounded_String ("ada-focused"),
      Focused_Test        => Ada.Strings.Unbounded.Null_Unbounded_String,
      Maximum_Stagnant    => 3,
      Maximum_Assessments => 12,
      Feedback_Limit      => 8 * 1024,
      Fast_Deadline       => 10,
      Focused_Deadline    => 120);

end Model_Runner.Code_Health.Config;
