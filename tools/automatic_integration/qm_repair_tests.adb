with Ada.Text_IO;
with Repair_Projects;
with Repair_Scope;
procedure QM_Repair_Tests is
   LF : constant Character := ASCII.LF;
   function OK (S : String) return Boolean is (Repair_Scope.Comments_Only ("X" & LF, S));
begin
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
     or else OK ("-- Doc" & LF & "X;" & LF) or else OK ("-- Doc" & LF)
     or else OK ("-- Bad" & ASCII.CR & LF & "X" & LF)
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
