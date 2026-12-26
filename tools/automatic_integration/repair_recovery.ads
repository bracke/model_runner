with Improve.Model;
with Improve.Storage;
with Interfaces;
with Model_Runner.Framework.Records;
with Quality_Manager.Storage.Schema;

package Repair_Recovery is
   package S renames Quality_Manager.Storage;
   function Needs_Inspection (Work : S.Schema.Work_Item; Current : String) return Boolean;
   --  Pending verification can outlive its assessment source.
   function Obsolete
     (Work : S.Schema.Work_Item; Latest : Improve.Model.Assessment_Baseline; Current : String) return Boolean;
   function Bound (Work : S.Schema.Work_Item; Plan : Improve.Model.Plan_Revision) return Boolean;
   function Unstarted (Runtime : Model_Runner.Framework.Records.Item) return Boolean;
   function Empty_Failure
     (Runtime, Workspace, Invocation : Model_Runner.Framework.Records.Item;
      Task_Id, Generation : String) return Boolean;
   --  Require positive records of a failed generation and discarded, unchanged workspace.
   function Rejected_Before_Start
     (Runtime : Model_Runner.Framework.Records.Item; Outcome, Operation, Project, Source,
      Task_Id, Revision, Effective, Policy : String) return Boolean;
   --  Match only the immutable generation-zero preflight failure.
   --  Retire only the coordinator objective. Improve owns native publication and reuse.
   procedure Supersede
     (DB : in out S.Store; Work : S.Schema.Work_Item; Plan : Improve.Model.Plan_Revision;
      Latest : Improve.Model.Assessment_Baseline; Path : String; Limits : Improve.Storage.Persistence_Limits;
      Owner : String; Fence : Interfaces.Unsigned_64);
end Repair_Recovery;
