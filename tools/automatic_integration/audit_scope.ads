with Quality_Manager.Protection;
package Audit_Scope is
   package Inventory_Owner renames Quality_Manager.Protection;
   Target_Path : constant String := "docs/phase12/supervised-audit.md";
   Proof_Path : constant String := "docs/phase12/supervised-proof.txt";
   Pending_SHA : constant String := "45fc7ab706e6fb509993b6fcae9d4d423c96f8e840c8f64c1a61f5c817c8a870";
   Audit_SHA : constant String := "fe365fce66e8f0df0fccfe95d179b96d51c3ccc4bb31dd1b86d45cccc869e1ac";
   Proof_SHA : constant String := "3a47507105e3014a398840999e1decedaa6e112a4c0faf8d6b5142ae828cedab";
   Reference : constant String := "programme-audit-v1:TASK-12E-07:" & Proof_SHA & ":" & Audit_SHA;
   function Audit_Only (Before, After : Inventory_Owner.Inventory) return Boolean;
   --  Require complete matching inventories and one exact documentary replacement.
   function Wrong_Output_Only (Before, After : Inventory_Owner.Inventory) return Boolean;
   --  Only the documentary bytes differ. This permits correction, never application.
end Audit_Scope;
