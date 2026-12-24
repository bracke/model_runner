with Improve.Model;
with Quality_Manager.Protection;
with Quality_Manager.Policies;

package Repair_Scope is
   function Documentary (Finding : Improve.Model.Finding_Reference) return Boolean;
   function Allowed (Project : Natural; Path : String; Documentation : Boolean) return Boolean;
   function Eligible (Finding : Improve.Model.Finding_Reference) return Boolean;
   function Reviewable
     (Finding : Improve.Model.Finding_Reference; Action : Quality_Manager.Policies.Action_Kind) return Boolean;
   function Selected (Plan : Improve.Model.Plan_Revision) return Boolean;
   function Comments_Only (Before, After : String) return Boolean;
   function Same_Exemptions (Before, After : String) return Boolean;
   function Matches
     (Plan : Improve.Model.Plan_Revision; Baseline, Proposed : Quality_Manager.Protection.Inventory;
      Root, Export : String) return Boolean;
end Repair_Scope;
