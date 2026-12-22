with Ada.Text_IO;
with Repair_Scope;
procedure QM_Repair_Tests is
   LF : constant Character := ASCII.LF;
   function OK (S : String) return Boolean is (Repair_Scope.Comments_Only ("X" & LF, S));
begin
   if not OK ("-- Doc" & LF & "X" & LF) or else OK ("X" & LF) or else OK ("Y" & LF)
     or else OK ("-- Doc" & LF & "X;" & LF) or else OK ("-- Doc" & LF)
     or else OK ("-- Bad" & ASCII.CR & LF & "X" & LF)
     or else Repair_Scope.Allowed (3, "../src/improve-cli_outputs.adb", False)
     or else Repair_Scope.Allowed (5, "src/improve-cli_outputs.adb", False)
     or else Repair_Scope.Allowed (5, "src/quality_manager-config-production.ads", False)
     or else Repair_Scope.Allowed (3, "alire.toml", False)
     or else Repair_Scope.Allowed (3, "src/improve-cli_outputs.adb", True)
     or else not Repair_Scope.Allowed (3, "src/improve-cli_outputs.adb", False)
   then raise Program_Error with "repair scope test failed"; end if;
   Ada.Text_IO.Put_Line ("Repair scope tests passed");
end QM_Repair_Tests;
