with Ada.Text_IO;
with Ada.Strings.Unbounded;
with Ada_Quality.Types;
with Improve.Model;
with Quality_Manager.Policies;
with Repair_Projects;
with Repair_Scope;
procedure QM_Repair_Tests is
   LF : constant Character := ASCII.LF;
   function OK (S : String) return Boolean is (Repair_Scope.Comments_Only ("X" & LF, S));
begin
   declare
      use Ada_Quality.Types;
      use Ada.Strings.Unbounded;
      Finding : Improve.Model.Finding_Reference :=
        (Project_Id => 3, Run_Id => 1, Indicator => SRC_01, others => <>);
   begin
      for Indicator in Indicator_Id loop
         Finding.Indicator := Indicator;
         Finding.Relative_Path := To_Unbounded_String ("src/improve-cli_outputs.adb");
         if Repair_Scope.Eligible (Finding) /= (Indicator in SRC_01 | SRC_03 | SRC_04 | SRC_06) then
            raise Program_Error with "body scope " & Indicator'Image;
         end if;
         Finding.Relative_Path := To_Unbounded_String ("src/improve-harness_states-persistence.ads");
         if Repair_Scope.Eligible (Finding) /= (Indicator in DOC_01 | DOC_02) then
            raise Program_Error with "documentation scope " & Indicator'Image;
         end if;
      end loop;
      Finding.Project_Id := 1;
      for Indicator in Indicator_Id loop
         Finding.Indicator := Indicator;
         Finding.Relative_Path := To_Unbounded_String ("src/ada_quality-artifact_signing-add_trusted_key.adb");
         if Repair_Scope.Eligible (Finding) /= (Indicator in SRC_01 .. SRC_06) then
            raise Program_Error with "Ada Quality implementation " & Indicator'Image;
         end if;
         Finding.Relative_Path := To_Unbounded_String ("src/ada_quality-archive_json.ads");
         if Repair_Scope.Eligible (Finding) /= (Indicator in DOC_01 | DOC_02) then
            raise Program_Error with "Ada Quality documentation " & Indicator'Image;
         end if;
      end loop;
      Finding.Indicator := DOC_02;
      Finding.Indicator_Level := True;
      if Repair_Scope.Eligible (Finding) then raise Program_Error with "unscoped diagnostic"; end if;
      Finding.Indicator_Level := False;
      Finding.Kind := Improve.Model.Diagnostic_Candidate;
      if Repair_Scope.Eligible (Finding) then raise Program_Error with "diagnostic candidate"; end if;
      Finding.Kind := Improve.Model.Remediation_Candidate;
      Finding.Project_Id := 2;
      Finding.Relative_Path := To_Unbounded_String ("src/ada_quality_summary-text.ads");
      declare
         use Quality_Manager.Policies;
      begin
         for Action in Action_Kind loop
            if Repair_Scope.Reviewable (Finding, Action) /=
              (Action in Review_Unknown_Change | Modify_Public_API | Modify_Quality_Infrastructure)
            then raise Program_Error with "review scope " & Action'Image; end if;
         end loop;
         Finding.Indicator := SRC_03;
         Finding.Relative_Path := To_Unbounded_String ("src/ada_quality_summary-criteria.adb");
         if Repair_Scope.Reviewable (Finding, Modify_Public_API)
           or else not Repair_Scope.Reviewable (Finding, Modify_Quality_Infrastructure)
         then raise Program_Error with "body review scope"; end if;
         Finding.Project_Id := 4;
         if Repair_Scope.Reviewable (Finding, Modify_Quality_Infrastructure) then raise Program_Error; end if;
      end;
   end;
   for Project in 1 .. 5 loop
      for Documentation in Boolean loop
         declare
            Paths : constant String := Repair_Projects.Paths (Project, Documentation);
            First : Positive := Paths'First;
         begin
            for Last in Paths'First .. Paths'Last + 1 loop
               if Last > Paths'Last or else Paths (Last) = '|' then
                  for Other in 0 .. 6 loop
                     if Repair_Scope.Allowed (Other, Paths (First .. Last - 1), Documentation) /= (Other = Project)
                       or else Repair_Scope.Allowed (Other, Paths (First .. Last - 1), not Documentation)
                     then
                        raise Program_Error with "repair path assigned to wrong scope";
                     end if;
                  end loop;
                  First := Last + 1;
               end if;
            end loop;
         end;
      end loop;
   end loop;
   if not OK ("-- Doc" & LF & "X" & LF) or else OK ("X" & LF) or else OK ("Y" & LF)
     or else Repair_Scope.Same_Exemptions ("X", "X -- AQ: audited exception boundary")
     or else Repair_Scope.Same_Exemptions ("X", "-- aq-WAIVER: SRC-03" & LF & "X")
     or else not Repair_Scope.Same_Exemptions ("-- AQ-WAIVER: old", "Y" & LF & "-- AQ-WAIVER: old")
     or else OK ("-- Doc" & LF & "X;" & LF) or else OK ("-- Doc" & LF)
     or else OK ("-- Bad" & ASCII.CR & LF & "X" & LF)
     or else Repair_Scope.Allowed (1, "src/ada_quality-../evil.adb", False)
     or else Repair_Scope.Allowed (1, "src/ada_quality-admin.ads|src/ada_quality.adb", False)
     or else Repair_Scope.Allowed (1, "src/ada_quality_posix_shim.c", False)
     or else Repair_Scope.Allowed (1, "tests/src/ada_quality_suite.adb", False)
     or else Repair_Scope.Allowed (1, "src/ada_quality-other.ads", False)
     or else Repair_Scope.Allowed (1, "src/ada_quality_summary-criteria.adb", False)
     or else Repair_Scope.Allowed (3, Repair_Projects.Paths (3, False), False)
     or else Repair_Scope.Allowed (3, "../src/improve-cli_outputs.adb", False)
     or else Repair_Scope.Allowed (5, "src/improve-cli_outputs.adb", False)
     or else Repair_Scope.Allowed (5, "src/quality_manager-config-production.ads", False)
     or else Repair_Scope.Allowed (3, "alire.toml", False)
     or else Repair_Scope.Allowed (3, "src/improve-cli_outputs.adb", True)
     or else not Repair_Scope.Allowed (3, "src/improve-cli_outputs.adb", False)
   then raise Program_Error with "repair scope test failed"; end if;
   Ada.Text_IO.Put_Line ("Repair scope tests passed");
end QM_Repair_Tests;
