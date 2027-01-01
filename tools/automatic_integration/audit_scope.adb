with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Interfaces;
with Quality_Manager.Model;
package body Audit_Scope is
   package P renames Inventory_Owner;
   use type Interfaces.Unsigned_64;
   function Verifying_Audit (Work : Quality_Manager.Storage.Schema.Work_Item) return Boolean is
      use Quality_Manager.Model;
   begin
      return Work.Origin = Maintenance and then Work.Project.Quality_Project_Id = 5
        and then Work.State = Candidate_Verifying and then Work.Baseline_Assessment_Run > 0
        and then Work.Finding_Identities = Reference;
   end Verifying_Audit;
   function Archive_Receipt (Cause, Owner : String) return Boolean is
      Prefix : constant String := "archived-stale-v1:";
   begin
      return Cause = Owner and then Cause'Length = Prefix'Length + 64
        and then Cause (Cause'First .. Cause'First + Prefix'Length - 1) = Prefix
        and then (for all C of Cause (Cause'First + Prefix'Length .. Cause'Last) => C in 'a' .. 'f' | '0' .. '9');
   end Archive_Receipt;
   function Working_Drift
     (Work : Quality_Manager.Storage.Schema.Work_Item; Planned, Current : String) return Boolean
   is
      Prefix : constant String := "working-sha256-v5:";
      function Valid (Id : String) return Boolean is
        (Id'Length = Prefix'Length + 64 and then Id (Id'First .. Id'First + Prefix'Length - 1) = Prefix
         and then (for all C of Id (Id'First + Prefix'Length .. Id'Last) => C in 'a' .. 'f' | '0' .. '9'));
   begin
      return Verifying_Audit (Work) and then Valid (Planned) and then Valid (Current) and then Planned /= Current;
   end Working_Drift;
   function Verified_Audit (Work : Quality_Manager.Storage.Schema.Work_Item) return Boolean is
      use Quality_Manager.Model;
   begin
      return Work.Origin = Maintenance and then Work.Project.Quality_Project_Id = 5
        and then Work.State in Candidate_Verifying | Blocked and then Work.Baseline_Assessment_Run = 141
        and then Work.Planned_Source_Fingerprint = "35c361a794b0eda0"
        and then Work.Finding_Identities = Reference;
   end Verified_Audit;
   function Archive_Subject (Work : Quality_Manager.Storage.Schema.Work_Item) return Boolean is
      use Quality_Manager.Model;
   begin
      return Verified_Audit (Work) or else (Work.Origin = Maintenance and then Work.Project.Quality_Project_Id = 5
        and then Work.State in Candidate_Verifying | Blocked and then Work.Baseline_Assessment_Run = 130
        and then Work.Finding_Identities = Reference);
   end Archive_Subject;
   function Awaiting_Archive
     (Work : Quality_Manager.Storage.Schema.Work_Item; Candidate_Id, Current : String;
      Epoch : Quality_Manager.Storage.Candidate_Fence; Lease : Quality_Manager.Storage.Stored_Entity) return Boolean
   is
      use type Quality_Manager.Storage.Record_Kind, Quality_Manager.Model.Work_State;
   begin
      return Archive_Subject (Work) and then Work.State = Quality_Manager.Model.Candidate_Verifying
        and then Candidate_Id = (if Verified_Audit (Work) then Verified_Candidate else Archived_Candidate)
        and then Current'Length = 16 and then (for all C of Current => C in '0' .. '9' | 'a' .. 'f')
        and then Length (Work.Planned_Source_Fingerprint) = 16 and then Work.Planned_Source_Fingerprint /= Current
        and then Lease.Kind = Quality_Manager.Storage.Lease_Record and then Epoch.Generation > 0
        and then Lease.Generation > Epoch.Generation and then Length (Lease.State) > 0
        and then Length (Epoch.Owner) > 0 and then Lease.State /= Epoch.Owner
        and then Interfaces.Unsigned_64'Value (To_String (Lease.Payload)) = 0;
   end Awaiting_Archive;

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
