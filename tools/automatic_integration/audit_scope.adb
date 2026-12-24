with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Interfaces;
with Quality_Manager.Model;
package body Audit_Scope is
   package P renames Inventory_Owner;
   use type Interfaces.Unsigned_64;
   function Obsolete
     (Work : Quality_Manager.Storage.Schema.Work_Item; Project : Quality_Manager.Identities.Project_Key;
      Latest_Run : Positive; Baseline, Current : String) return Boolean
   is
      use Quality_Manager.Model;
   begin
      return Work.Origin = Maintenance and then Work.State in Awaiting_Approval | Publishable
        and then Work.Finding_Identities = Reference and then Quality_Manager.Identities.Equal (Work.Project, Project)
        and then Work.Baseline_Assessment_Run > 0 and then Work.Baseline_Assessment_Run <= Latest_Run
        and then Length (Work.Planned_Source_Fingerprint) > 0 and then Baseline /= "" and then Current /= ""
        and then (Work.Baseline_Assessment_Run < Latest_Run
                  or else (Work.Planned_Source_Fingerprint = Baseline and then Current /= Baseline));
   end Obsolete;

   function Check (Before, After : P.Inventory; Wrong : Boolean) return Boolean is
      use type P.File_Entry;
      use type P.File_Kind;
      Seen, Proof : Boolean := False;
   begin
      if Before.Version /= 2 or else After.Version /= 2
        or else Before.Files.Last_Index /= After.Files.Last_Index
      then return False; end if;
      for N in 1 .. Before.Files.Last_Index loop
         declare
            A : P.File_Entry renames Before.Files (N);
            B : P.File_Entry renames After.Files (N);
         begin
            if A.Path /= B.Path or else A.Kind /= P.Regular_File or else B.Kind /= P.Regular_File then
               return False;
            elsif A.Path = Target_Path then
               if Seen or else A.SHA256 /= Pending_SHA or else A.Size /= 8
                 or else (B.SHA256 = Audit_SHA and then B.Size = 571) = Wrong
                 or else A.Executable or else B.Executable or else A.Executable_Bits /= 0 or else B.Executable_Bits /= 0
               then return False; end if;
               Seen := True;
            elsif A /= B then
               return False;
            elsif A.Path = Proof_Path then
               if Proof or else A.SHA256 /= Proof_SHA or else A.Size /= 868 then return False; end if;
               Proof := True;
            end if;
         end;
      end loop;
      return Seen and Proof;
   end Check;

   function Audit_Only (Before, After : P.Inventory) return Boolean is (Check (Before, After, False));
   function Wrong_Output_Only (Before, After : P.Inventory) return Boolean is (Check (Before, After, True));

end Audit_Scope;
