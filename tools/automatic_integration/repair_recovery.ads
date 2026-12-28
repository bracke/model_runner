with Improve.Model;
with Improve.Storage;
with Interfaces;
with Model_Runner.Framework.Records;
with Quality_Manager.Backlog;
with Quality_Manager.Storage.Schema;

package Repair_Recovery is
   package S renames Quality_Manager.Storage;
   function Stale_Assessment
     (Known : Quality_Manager.Backlog.Snapshot; Id : Quality_Manager.Backlog.Project; Current : String)
      return Boolean;
   --  An older backlog may defer discovery, never authorize execution.
   function Needs_Inspection (Work : S.Schema.Work_Item; Current : String) return Boolean;
   --  Pending verification can outlive its assessment source.
   function Obsolete
     (Work : S.Schema.Work_Item; Latest : Improve.Model.Assessment_Baseline; Current : String) return Boolean;
   function Bound (Work : S.Schema.Work_Item; Plan : Improve.Model.Plan_Revision) return Boolean;
   function Unstarted (Runtime : Model_Runner.Framework.Records.Item) return Boolean;
   function Accepted_Unstarted (Runtime : Model_Runner.Framework.Records.Item; Task_Id : String) return Boolean;
   function Retry_In_Batch (Previous, Ceiling : Natural; Batch : Positive) return Boolean;
   --  Require a previous failure and room for one more attempt in this grant.
   function Empty_Failure
     (Runtime, Workspace, Invocation : Model_Runner.Framework.Records.Item;
      Task_Id, Generation : String) return Boolean;
   --  Require positive records of a failed generation and discarded, unchanged workspace.
   function Rejected_Before_Start
     (Runtime : Model_Runner.Framework.Records.Item; Outcome, Operation, Project, Source,
      Task_Id, Revision, Effective, Policy : String) return Boolean;
   --  Match only the immutable generation-zero preflight failure.
   --  Retire obsolete coordinator work, or re-admit an empty failure
   --  against the unchanged baseline under an exact signed retry grant.
   procedure Reconcile
     (DB : in out S.Store; Work : S.Schema.Work_Item; Plan : Improve.Model.Plan_Revision;
      Latest : Improve.Model.Assessment_Baseline; Path : String; Limits : Improve.Storage.Persistence_Limits;
      Owner : String; Fence : Interfaces.Unsigned_64;
      Grant, Public_Key : String := ""; Batch : Positive := 1);
end Repair_Recovery;
