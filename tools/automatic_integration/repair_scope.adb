with Ada.Strings.Fixed;
with Repair_Projects;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada_Quality.Types;
with GNAT.SHA256;
with Quality_Manager.Release_Policy;

package body Repair_Scope is
   package P renames Quality_Manager.Protection;
   package M renames Improve.Model;
   use type M.Candidate_Kind, P.File_Entry, P.File_Kind;
   function T (V : Unbounded_String) return String renames To_String;

   --  Closed list of documentary and presentation work. The native write
   --  permission is an upper bound. Each delegation selects one path.
   function Allowed (Project : Natural; Path : String; Documentation : Boolean) return Boolean is
     (Path /= "" and then (for all Ch of Path => Ch /= '|')
      and then Ada.Strings.Fixed.Index
        ("|" & Repair_Projects.Paths (Project, Documentation) & "|", "|" & Path & "|") > 0);

   function Documentary (Finding : M.Finding_Reference) return Boolean is
     (Finding.Indicator in Ada_Quality.Types.DOC_01 | Ada_Quality.Types.DOC_02);

   function Eligible (Finding : M.Finding_Reference) return Boolean is
     (Finding.Kind = M.Remediation_Candidate and then not Finding.Indicator_Level
      and then (Documentary (Finding) or else Finding.Indicator in
                  Ada_Quality.Types.SRC_01 | Ada_Quality.Types.SRC_03 |
                  Ada_Quality.Types.SRC_04 | Ada_Quality.Types.SRC_06)
      and then Allowed (Finding.Project_Id, T (Finding.Relative_Path), Documentary (Finding)));

   function Reviewable
     (Finding : M.Finding_Reference; Action : Quality_Manager.Policies.Action_Kind) return Boolean
   is
      use Quality_Manager.Policies;
   begin
      --  Qualification separately verifies actual inventory, comment-only edits and all evidence gates.
      return Eligible (Finding) and then
        (case Action is
            when Review_Unknown_Change => True,
            when Modify_Public_API => Documentary (Finding),
            when Modify_Quality_Infrastructure => Finding.Project_Id in 1 | 2 | 5,
            when others => False);
   end Reviewable;

   function Selected (Plan : M.Plan_Revision) return Boolean is
   begin
      if Natural (Plan.Findings.Length) /= 1 or else Natural (Plan.Tasks.Length) /= 1 then return False; end if;
      declare
         Job : M.Task_Specification renames Plan.Tasks.First_Element;
         F : M.Finding_Reference renames Plan.Findings.First_Element;
      begin
         return Eligible (F) and then F.Project_Id = Plan.Project.Id and then F.Run_Id = Plan.Baseline.Run_Id
           and then Job.Kind = M.Remediation_Candidate and then Job.Requires_Review
           and then Job.Dependencies.Is_Empty and then Natural (Job.Finding_Keys.Length) = 1
           and then Job.Finding_Keys.First_Element = M.Finding_Key (F)
           and then Natural (Job.Relevant_Files.Length) = 1 and then Job.Relevant_Files.First_Element = F.Relative_Path
           and then Job.Category = (if Documentary (F) then "documentation-repair" else "source-refactoring");
      end;
   end Selected;

   function Comments_Only (Before, After : String) return Boolean is
      --  Permit only inserted standalone Ada documentation comments.
      I : Positive := Before'First;
      J : Positive := After'First;
      Added : Boolean := False;
   begin
      while J <= After'Last loop
         declare
            Stop : Natural := J;
            First : Positive := J;
         begin
            while Stop <= After'Last and then After (Stop) /= ASCII.LF loop Stop := Stop + 1; end loop;
            if Stop > After'Last then return Added and then Before (I .. Before'Last) = After (J .. After'Last); end if;
            if I + Stop - J <= Before'Last and then Before (I .. I + Stop - J) = After (J .. Stop) then
               I := I + Stop - J + 1;
            else
               while First < Stop and then After (First) = ' ' loop First := First + 1; end loop;
               if First + 3 >= Stop or else After (First .. First + 2) /= "-- "
                 or else (for some C of After (First .. Stop - 1) => C not in ' ' .. '~')
               then return False; end if;
               Added := True;
            end if;
            J := Stop + 1;
         end;
      end loop;
      return Added and then I > Before'Last;
   end Comments_Only;

   function Matches (Plan : M.Plan_Revision; Baseline, Proposed : P.Inventory; Root, Export : String) return Boolean is
      Changed : Boolean := False;
      function Read (Path : String) return String renames Quality_Manager.Release_Policy.Read_Regular_File;
   begin
      if not Selected (Plan) or else Baseline.Version /= 2 or else Proposed.Version /= 2
        or else Baseline.Files.Last_Index /= Proposed.Files.Last_Index then return False; end if;
      for K in 1 .. Baseline.Files.Last_Index loop
         declare
            A : P.File_Entry renames Baseline.Files (K);
            B : P.File_Entry renames Proposed.Files (K);
         begin
            if A /= B then
               if Changed or else A.Path /= B.Path or else A.Path /= Plan.Findings.First_Element.Relative_Path
                 or else A.Kind /= P.Regular_File or else B.Kind /= P.Regular_File
                 or else A.Executable or else B.Executable or else A.Executable_Bits /= 0 or else B.Executable_Bits /= 0
               then return False; end if;
               declare
                  Old : constant String := Read (Root & "/" & T (A.Path));
                  New_Text : constant String := Read (Export & "/" & T (A.Path));
               begin
                  if A.SHA256 /= GNAT.SHA256.Digest (Old) or else B.SHA256 /= GNAT.SHA256.Digest (New_Text)
                    or else Old = New_Text or else New_Text = ""
                    or else (Documentary (Plan.Findings.First_Element)
                             and then not Comments_Only (Old, New_Text))
                  then return False; end if;
               end;
               Changed := True;
            end if;
         end;
      end loop;
      return Changed;
   end Matches;
end Repair_Scope;
