with Quality_Manager.Protection;
with Quality_Manager.Storage.Schema;
with Quality_Manager.Identities;
package Audit_Scope is
   package Inventory_Owner renames Quality_Manager.Protection;
   Target_Path : constant String := "docs/phase12/supervised-audit.md";
   Proof_Path : constant String := "docs/phase12/supervised-proof.txt";
   Pending_SHA : constant String := "45fc7ab706e6fb509993b6fcae9d4d423c96f8e840c8f64c1a61f5c817c8a870";
   Audit_SHA : constant String := "fe365fce66e8f0df0fccfe95d179b96d51c3ccc4bb31dd1b86d45cccc869e1ac";
   Proof_SHA : constant String := "3a47507105e3014a398840999e1decedaa6e112a4c0faf8d6b5142ae828cedab";
   Reference : constant String := "programme-audit-v1:TASK-12E-07:" & Proof_SHA & ":" & Audit_SHA;
   function Verifying_Audit (Work : Quality_Manager.Storage.Schema.Work_Item) return Boolean;
   function Archive_Receipt (Cause, Owner : String) return Boolean;
   function Working_Drift
     (Work : Quality_Manager.Storage.Schema.Work_Item; Planned, Current : String) return Boolean;
   --  A changed Improve working tree can invalidate a candidate even when
   --  the AQ fingerprint is unchanged. This grants no retirement authority.
   --  A current source assessment may be needed even without an approved archive.
   function Archive_Subject (Work : Quality_Manager.Storage.Schema.Work_Item) return Boolean;
   Archived_Candidate : constant String := "f36870b7308bfcef247c5532bff4dafd68d1ce52a784ec1fbc25a0b58a0ade17";
   Verified_Candidate : constant String := "fa0f82a60b1e406c610df8036200d5663fff024efbe558a9a08fede1758e5c6a";
   function Verified_Audit (Work : Quality_Manager.Storage.Schema.Work_Item) return Boolean;
   function Awaiting_Archive
     (Work : Quality_Manager.Storage.Schema.Work_Item; Candidate_Id, Current : String;
      Epoch : Quality_Manager.Storage.Candidate_Fence; Lease : Quality_Manager.Storage.Stored_Entity) return Boolean;
   --  Only the planner can retire stale audit work after another reservation was released.
   function Obsolete
     (Work : Quality_Manager.Storage.Schema.Work_Item; Project : Quality_Manager.Identities.Project_Key;
      Latest_Run : Positive; Baseline, Current : String) return Boolean;
   --  Only unpublished documentary work can be retired by the audit planner.
   function Audit_Only (Before, After : Inventory_Owner.Inventory) return Boolean;
   --  Require complete matching inventories and one exact documentary replacement.
   function Wrong_Output_Only (Before, After : Inventory_Owner.Inventory) return Boolean;
   --  Only the documentary bytes differ. This permits correction, never application.
end Audit_Scope;
