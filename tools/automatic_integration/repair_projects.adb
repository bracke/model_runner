with Ada.Strings.Fixed;
with GNAT.SHA256;
package body Repair_Projects is
   function Project_Number (Root : String) return Natural is
      Digest : constant String := GNAT.SHA256.Digest (Root);
   begin
      if Digest = "cce6c37e908e3dd7521972e9f9c1fc55f62f719ddfca695a98426c8383126633" then return 1;
      elsif Digest = "f45f9bb380ecd062300285baf88ee387d718b04a4a4592be0ea953fe0079567c" then return 2;
      elsif Digest = "6d7e61d51d1271e442fab3286362ad2cd9fa5cd3c171978b767dd4897b9f6eac" then return 3;
      elsif Digest = "5969704e92b9fa032b201ca532838bd7370ad252c830fb51d6c65e39f81a22c1" then return 4;
      elsif Digest = "f27015a5c06fb252cfc805ae7bf2816b9181ede16eeaf85840ec9934c150c6f8" then return 5;
      else return 0;
      end if;
   end Project_Number;

   function Native_Id (Root : String) return String is
     (case Project_Number (Root) is
         when 1 => "PROJECT-B3CF502BE979A52A",
         when 2 => "PROJECT-FF3877DFA1A68D6C",
         when 3 => "PROJECT-A8C8AACDCB028A67",
         when 4 => "PROJECT-0B622E2F3E39934D",
         when 5 => "PROJECT-DDC29E274AA8596A",
         when others => "");

   --  Only flat Ada Quality units, never manifests, test fixtures or foreign sources.
   function Quality_Source (Path : String; Documentation : Boolean) return Boolean is
      Prefix : constant String := "src/ada_quality";
      Start : constant Positive := Path'First + Prefix'Length;
   begin
      return (not Documentation and then Path = "src/ada_quality_cli.adb")
        or else (Path'Length >= Prefix'Length + 4
        and then Path (Path'First .. Start - 1) = Prefix
        and then Path (Path'Last - 3 .. Path'Last) = (if Documentation then ".ads" else ".adb")
        and then (Start = Path'Last - 3 or else
                    (Start < Path'Last - 4 and then Path (Start) = '-'
                     and then Path (Path'Last - 4) in 'a' .. 'z' | '0' .. '9'))
        and then (for all Ch of Path (Start .. Path'Last - 4) => Ch in 'a' .. 'z' | '0' .. '9' | '_' | '-'));
   end Quality_Source;

   function Includes_Unit (Roots, Path : String) return Boolean is
     (Roots'Length > 6 and then Roots (Roots'First .. Roots'First + 5) = "roots="
      and then (Quality_Source (Path, True) or else Quality_Source (Path, False))
      and then Ada.Strings.Fixed.Index ("|" & Roots (Roots'First + 6 .. Roots'Last) & "|", "|" & Path & "|") > 0);

   function Quality_Subset (Roots, Available : String) return Boolean is
      Start : Positive := Roots'First + 6;
   begin
      if Roots'Length <= 6 or else Roots'Length > Available'Length
        or else Roots (Roots'First .. Start - 1) /= "roots="
      then return False; end if;
      for I in Start .. Roots'Last loop
         if Roots (I) = '|' then
            if not Includes_Unit (Available, Roots (Start .. I - 1)) then return False; end if;
            Start := I + 1;
         end if;
      end loop;
      return Includes_Unit (Available, Roots (Start .. Roots'Last));
   end Quality_Subset;

   --  Project 1 retains its original list only for migration of existing enrollments.
   function Paths (Project : Natural; Documentation : Boolean) return String is
     (case Project is
         when 1 => (if Documentation then "src/ada_quality-json_reports.ads"
                    else "src/ada_quality-cli-print_findings.adb"),
         when 2 => (if Documentation then "src/ada_quality_summary-text.ads"
                    else "src/ada_quality_summary-criteria.adb"),
         when 3 => (if Documentation then "src/improve-harness_states-persistence.ads"
                    else "src/improve-cli-doctor_output.adb|src/improve-cli_outputs.adb|" &
                      "src/improve-cli_metadata.adb|src/improve-cli_audit_output.adb|src/improve-plan_diffs.adb"),
         when 4 => (if Documentation then "src/library/model_runner-cli-choosers.ads"
                    else "src/library/model_runner-cli-choosers.adb"),
         when 5 => (if Documentation then
                      "src/quality_manager-config-production.ads|src/quality_manager-storage-corrections.ads"
                    else "src/quality_manager-production-metrics.adb"),
         when others => "");

   function Write_Roots (Project : Positive) return String is
     (if Project in 1 .. 5 then "roots=" & Paths (Project, True) & "|" & Paths (Project, False)
      else raise Constraint_Error with "unknown repair project");
end Repair_Projects;
