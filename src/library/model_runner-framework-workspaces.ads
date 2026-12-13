with Ada.Strings.Unbounded;

with Model_Runner.Errors;
with Model_Runner.Framework.Configurations;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Qualified_Integration;
with Model_Runner.Framework.Qualified_Recovery;

--  Where an agent writes, apart from the project until its work is taken in.
--
--  A workspace is a copy of the project for one agent on one task in one
--  execution generation: a Git worktree when the project is a Git
--  repository and Git is there, a copy of its files otherwise. Its files as
--  they were made are its baseline, kept with the record. What the agent
--  changed is what differs from the baseline; a conflict is a file it
--  changed that the project has changed too since the baseline was taken.
--
--  Taking the work in is the harness's: it needs its own permission --
--  having written is not having the right to integrate -- and it is refused,
--  naming the files, when there is a conflict. A semantic conflict -- no
--  file on both sides, but a unit changed on both, or a unit the agent
--  changed depending on one the project changed or depended on by it -- is
--  escalated the same way, for a person to take in anyway or not; text
--  alone would have merged it. Integration copies the
--  changed files into the project and removes the ones the agent removed;
--  what is verified afterwards is the project as it now is, not the
--  workspace.
package Model_Runner.Framework.Workspaces is
   --  Where an agent writes, apart from the project until its work is taken in.

   --  How a workspace is kept.
   --  @enum Git_Worktree Workspace maintained as a separate Git worktree.
   --  @enum File_Copy Workspace maintained as an independent file copy.
   type Backend is (Git_Worktree, File_Copy);

   --  One workspace, as recorded.
   --  @field Id Persisted workspace identifier.
   --  @field Kind Workspace storage backend.
   --  @field Path Workspace root path.
   --  @field Base Base revision or source identity from which work began.
   --  @field Agent Agent owning the workspace.
   --  @field Task_Id Task served by the workspace.
   --  @field Generation Execution generation binding the workspace to that run.
   --  @field Status Recorded workspace lifecycle status.
   type Workspace is record
      Id         : Ada.Strings.Unbounded.Unbounded_String;
      Kind       : Backend := File_Copy;
      Path       : Ada.Strings.Unbounded.Unbounded_String;
      Base       : Ada.Strings.Unbounded.Unbounded_String;
      Agent      : Ada.Strings.Unbounded.Unbounded_String;
      Task_Id    : Ada.Strings.Unbounded.Unbounded_String;
      Generation : Ada.Strings.Unbounded.Unbounded_String;
      Status     : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   --  Make a workspace for an agent's work on a task.
   --
   --  @param Item The store.
   --  @param Change The transaction its record is staged in.
   --  @param Task_Id The task.
   --  @param Agent The agent that owns it.
   --  @param Generation The task's execution generation.
   --  @param Prefer_Git Whether to use a Git worktree when the project is a
   --    Git repository.
   --  @param Result The workspace.
   --  @param Status Framework_Workspace_Failed when it cannot be made.
   procedure Create
     (Item       : Stores.Store;
      Change     : in out Stores.Transaction;
      Task_Id    : String;
      Agent      : String;
      Generation : String;
      Prefer_Git : Boolean;
      Result     : out Workspace;
      Status     : out Model_Runner.Errors.Error_Info);

   --  Read a workspace's record.
   --
   --  @param Item The store.
   --  @param Id The workspace.
   --  @param Result The workspace.
   --  @param Status Framework_Not_Found when there is none.
   procedure Read
     (Item   : Stores.Store;
      Id     : String;
      Result : out Workspace;
      Status : out Model_Runner.Errors.Error_Info);

   --  The workspace a task's work is in, if one is active: for saying so
   --  and for asking whether there is one. Where the state is broken and
   --  a task has more than one, this names one of them, which is enough
   --  to say a workspace is there and never enough to act on: what acts
   --  on a task's workspace asks Active_Workspace, which refuses.
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @return Its identifier, or the empty string.
   function Active_For (Item : Stores.Store; Task_Id : String) return String;

   --  Every active workspace of a task: one, or none, unless the state is
   --  broken.
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @return Their identifiers, in the store's order.
   function Every_Active (Item : Stores.Store; Task_Id : String) return Name_Lists.Vector;

   --  The workspace records that cannot be read: any of them may be a
   --  task's active workspace, as far as anyone can tell.
   --
   --  @param Item The store.
   --  @return Their identifiers.
   function Unreadable_Records (Item : Stores.Store) return Name_Lists.Vector;

   --  The one workspace a task's work is in, for what acts on it.
   --
   --  @param Item The store.
   --  @param Task_Id The task.
   --  @param Id Its identifier, or the empty string where there is none.
   --  @param Status Framework_Integrity_Failed where the task has more than
   --    one active workspace -- a state /check consistency names, which no
   --    operation may settle by picking one -- and Id the empty string.
   procedure Active_Workspace
     (Item    : Stores.Store;
      Task_Id : String;
      Id      : out Ada.Strings.Unbounded.Unbounded_String;
      Status  : out Model_Runner.Errors.Error_Info);

   --  The files a workspace's tree held when it was made, each with its
   --  print, held to the count and fingerprint its record keeps of them.
   --
   --  @param Item The store.
   --  @param Id The workspace.
   --  @param Baseline Path to print; empty on failure.
   --  @param Status Framework_Integrity_Failed when the record's baseline
   --    is short, out of order, malformed or not what its fingerprint says.
   procedure Read_Baseline
     (Item     : Stores.Store;
      Id       : String;
      Baseline : out Configurations.Value_Maps.Map;
      Status   : out Model_Runner.Errors.Error_Info);

   --  The files an agent changed in its workspace, against the baseline.
   --
   --  @param Item The store.
   --  @param Id The workspace.
   --  @return Their paths within the project, sorted.
   function Changes (Item : Stores.Store; Id : String) return Name_Lists.Vector;

   --  The files changed in the workspace that the project has changed too
   --  since the baseline.
   --
   --  @param Item The store.
   --  @param Id The workspace.
   --  @return Their paths, sorted.
   function Conflicts (Item : Stores.Store; Id : String) return Name_Lists.Vector;

   --  The workspace's changes that the project's own changes since the
   --  baseline reach through the code, with no file in both: a unit
   --  changed on both sides, a unit changed here depending on one changed
   --  there, or one changed there depending on one changed here. Found by
   --  the repository graphs, so as sure as they are.
   --
   --  @param Item The store.
   --  @param Id The workspace.
   --  @return Each as the workspace's file, the project's and why.
   function Semantic_Conflicts (Item : Stores.Store; Id : String) return Name_Lists.Vector;

   --  The files a workspace was last found in conflict over, as the last
   --  integration that was refused for it found them.
   --
   --  @param Item The store.
   --  @param Id The workspace.
   --  @param Unsettled_Only Only those whose workspace copy has not
   --    changed since: not settled yet.
   --  @param Project_Unchanged_Only Only those the project still holds as
   --    it did then: one edited since was not what was settled.
   --  @return Their paths.
   function Conflict_Files
     (Item           : Stores.Store;
      Id             : String;
      Unsettled_Only : Boolean := False;
      Project_Unchanged_Only : Boolean := False) return Name_Lists.Vector;

   --  Settle an integration once the change it staged is committed, or is
   --  not: the files taken in stay and its journal goes, or they are put
   --  back as they were. Integrate changes the project's files before its
   --  records are committed, and writes a journal first -- what each file
   --  was, and what it is to be -- so that the two never say different
   --  things for longer than a commit takes.
   --
   --  @param Item The store.
   --  @param Id The workspace.
   --  @param Kept Whether the integration's change was committed.
   --  @param Status A file that could not be put back; the journal is then
   --    kept, for the next opening to put it back.
   procedure Settle_Integration
     (Item   : Stores.Store;
      Id     : String;
      Kept   : Boolean;
      Status : out Model_Runner.Errors.Error_Info);

   --  Stage exact original bytes through the native journal after independent recovery preparation.
   --  A successful call leaves its journal pending the owning recovery outcome transaction.
   --  @param Item Exclusively opened writable native store.
   --  @param Authority Exact independently authorized, prepared, unexpired recovery permit.
   --  @param Restored Complete restored inventory on success; empty on failure, which retains recovery evidence.
   --  @param Status Missing authority, changed source, unavailable filesystem evidence or interrupted publication.
   procedure Restore_Qualified
     (Item : in out Stores.Store; Authority : Qualified_Recovery.Permit;
      Restored : out Name_Lists.Vector; Status : out Model_Runner.Errors.Error_Info);

   --  Compensate an uncommitted qualified recovery, preserving observed developer entries and captured data.
   --  @param Item Exclusively opened writable native store.
   --  @param Recovery_Operation Exact existing native recovery journal, never a caller-provided source path.
   --  @param Status Missing or uncertain ownership retains the journal and refuses to overwrite developer data.
   procedure Cancel_Qualified_Recovery
     (Item : Stores.Store; Recovery_Operation : String; Status : out Model_Runner.Errors.Error_Info);

   --  Reconcile the exact committed outcome before deciding whether a recovery's source stays or is compensated.
   --  @param Item Exclusively opened writable native store.
   --  @param Recovery_Operation Exact existing recovery journal.
   --  @param Status Committed restoration never reapplies source; uncertain evidence retains the journal.
   procedure Settle_Qualified_Recovery
     (Item : Stores.Store; Recovery_Operation : String; Status : out Model_Runner.Errors.Error_Info);

   --  Settle putting a kept copy back once whose work it is has been
   --  recorded, or has not: kept, its journal goes; not, the files are put
   --  back as they were and the copy is not marked put back.
   --
   --  @param Item The store.
   --  @param Name The kept copy.
   --  @param Kept Whether what is said of the tasks was kept.
   --  @param Status A file that could not be put back.
   procedure Settle_Restore
     (Item   : Stores.Store;
      Name   : String;
      Kept   : Boolean;
      Status : out Model_Runner.Errors.Error_Info);

   --  At opening: every integration a stop left between its files and its
   --  commit settled -- kept where the state says its workspace was taken
   --  in, put back where it does not.
   --
   --  @param Item The store.
   --  @param Put_Back The workspaces whose taking in was put back.
   --  @param Status A file that could not be put back.
   procedure Recover_Integrations
     (Item     : Stores.Store;
      Put_Back : out Name_Lists.Vector;
      Status   : out Model_Runner.Errors.Error_Info);

   --  Remove an integrated workspace's tree, once its integration is
   --  kept: until then the work is still there to take in again.
   --
   --  @param Item The store.
   --  @param Id The workspace.
   --  @param Status A tree that could not be removed. The work is the
   --    project's all the same; what is left is room, which the next
   --    opening tries again to give back (Release_Leftovers).
   procedure Release
     (Item   : Stores.Store;
      Id     : String;
      Status : out Model_Runner.Errors.Error_Info);

   --  Give back every integrated workspace's tree still there: a release
   --  that failed, tried again where the project is opened.
   --
   --  @param Item The store.
   --  @param Released The workspaces whose trees went now.
   --  @param Left The workspaces whose trees still would not go.
   procedure Release_Leftovers
     (Item     : Stores.Store;
      Released : out Name_Lists.Vector;
      Left     : out Name_Lists.Vector);

   --  Undo a workspace made whose record was never kept: its tree, and
   --  git's worktree with it, removed now. Where that fails a mark says
   --  it was such a workspace, and the next opening removes it
   --  (Discard_Aborted) rather than leaving an unrecorded directory for
   --  someone to guess about.
   --
   --  @param Item The store.
   --  @param Made The workspace Create made.
   --  @param Status A tree that could not be removed; it is marked.
   procedure Discard_Unrecorded
     (Item   : Stores.Store;
      Made   : Workspace;
      Status : out Model_Runner.Errors.Error_Info);

   --  Remove what Discard_Unrecorded marked and could not remove then.
   --
   --  @param Item The store.
   --  @param Removed The workspaces removed now.
   procedure Discard_Aborted
     (Item    : Stores.Store;
      Removed : out Name_Lists.Vector);

   --  Whether a workspace's directory was marked by Discard_Unrecorded.
   --
   --  @param Item The store.
   --  @param Id The workspace.
   --  @return True where it was made, never recorded, and is to go.
   function Aborted (Item : Stores.Store; Id : String) return Boolean;

   --  Take a workspace's changes into the project.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Id The workspace.
   --  @param Permitted Whether whoever asks has the right to integrate.
   --  @param Taken The files integrated.
   --  @param Status Framework_Integration_Refused without the right,
   --    Framework_Integration_Conflict naming the files in conflict, or
   --    the semantic conflicts when they are not accepted,
   --    Framework_Transition_Invalid when it is not active.
   --  @param Semantic_Accepted Whether a person has seen the semantic
   --    conflicts and takes the work in anyway.
   --  @param Text_Resolved Whether a person has settled the conflicts of
   --    text in the workspace's files, which are then taken over the
   --    project's.
   --  @param Authority Opaque independent permit required by a qualified project.
   procedure Integrate
     (Item      : Stores.Store;
      Change    : in out Stores.Transaction;
      Id        : String;
      Permitted : Boolean;
      Taken     : out Name_Lists.Vector;
      Status    : out Model_Runner.Errors.Error_Info;
      Semantic_Accepted : Boolean := False;
      Text_Resolved     : Boolean := False;
      Authority : Qualified_Integration.Permit := Qualified_Integration.No_Permit);

   --  The files the last Integrate joined with the project's own change
   --  -- both changed them, on different lines -- rather than copied over.
   --
   --  @return Their paths.
   function Last_Joined return Name_Lists.Vector;

   --  The copy kept of an earlier attempt that the last Abandon removed,
   --  as its own copy holds the same files, the same; said once, so asked
   --  again it is "".
   --
   --  @return Its name; "" where none was.
   function Last_Replaced_Copy return String;

   --  Whether a file the workspace and the project both changed since it
   --  was made would join, as taking the work in joins it: they change
   --  different lines.
   --
   --  @param Item The store.
   --  @param Id The workspace.
   --  @param Path The file, as the project names it.
   --  @return True where it joins without a conflict.
   function Joins_Cleanly (Item : Stores.Store; Id, Path : String) return Boolean;

   --  Where a workspace's work is kept once it is given up: under the
   --  project's runtime, named by its task and itself, so a later give-up
   --  of the same task keeps its own.
   --
   --  @param Item The store.
   --  @param Id The workspace.
   --  @return The directory; there only where the work changed something.
   function Kept_Copy (Item : Stores.Store; Id : String) return String;

   --  The copies kept of work given up or overwritten, by name: each a
   --  directory under the project's runtime -- given-up-*, overwritten-*,
   --  replaced-*, before-restore-* -- newest first.
   --
   --  A listing that fails part way is a failure, never the part it had.
   --
   --  @param Item The store.
   --  @param Result Their names.
   --  @param Status IO_Read_Failed naming the runtime directory, where it
   --    could not be listed whole.
   procedure Kept_Copies
     (Item   : Stores.Store;
      Result : out Name_Lists.Vector;
      Status : out Model_Runner.Errors.Error_Info);

   --  The same, raising Ada.IO_Exceptions.Use_Error where the listing
   --  failed part way, rather than answering with part of it.
   --
   --  @param Item The store.
   --  @return Their names.
   function Kept_Copies (Item : Stores.Store) return Name_Lists.Vector;

   --  The files a kept copy holds, as paths within the project -- all of
   --  them, or a failure: a copy put back from part of its list would be
   --  put back in part.
   --
   --  @param Item The store.
   --  @param Name The copy, as Kept_Copies names it.
   --  @param Result The paths, sorted; none when there is no such copy.
   --  @param Status IO_Read_Failed naming the directory that could not be
   --    listed, where the copy could not be read whole.
   procedure Kept_Files
     (Item   : Stores.Store;
      Name   : String;
      Result : out Name_Lists.Vector;
      Status : out Model_Runner.Errors.Error_Info);

   --  The same, raising Ada.IO_Exceptions.Use_Error where the copy could
   --  not be read whole, rather than answering with part of it.
   --
   --  @param Item The store.
   --  @param Name The copy, as Kept_Copies names it.
   --  @return The paths, sorted; none when there is no such copy.
   function Kept_Files (Item : Stores.Store; Name : String) return Name_Lists.Vector;

   --  The files of a kept copy the project holds otherwise now: what
   --  putting the copy back would overwrite.
   --
   --  @param Item The store.
   --  @param Name The copy.
   --  @return The paths, sorted; none when nothing differs.
   function Changed_Since_Kept (Item : Stores.Store; Name : String) return Name_Lists.Vector;

   --  The copy Restore_Kept keeps what the project held of a copy's files,
   --  where they differed: before-restore-NAME, or the copy it swaps back
   --  to while the project still holds what that put there, else a
   --  numbered one.
   --
   --  @param Item The store.
   --  @param Name The copy put back.
   --  @return Its name.
   function Replaced_Copy (Item : Stores.Store; Name : String) return String;

   --  Put a kept copy's files back in the project, each over what is there;
   --  a file the project holds otherwise is kept first, as Replaced_Copy.
   --
   --  @param Item The store.
   --  @param Name The copy.
   --  @param Status Framework_Not_Found when there is no such copy; Framework_Integration_Refused for an explicitly
   --    qualified project, which requires independently authorized exact-source recovery.
   procedure Restore_Kept
     (Item   : Stores.Store;
      Name   : String;
      Status : out Model_Runner.Errors.Error_Info);

   --  Whether a kept copy was put back in the project.
   --
   --  @param Item The store.
   --  @param Name The copy.
   --  @return True once Restore_Kept put it back.
   function Was_Restored (Item : Stores.Store; Name : String) return Boolean;

   --  What marks this restore of a kept copy from any other of it: kept
   --  with the records of whose work (Work.Note_Kept_Restore), so a restore
   --  stopped part way is kept where its records were committed and put
   --  back where they were not -- as it would have been had it not stopped.
   --
   --  @param Item The store.
   --  @param Name The copy.
   --  @return The copy's name and its restore's token; "" where it was not
   --    put back.
   function Restore_Token (Item : Stores.Store; Name : String) return String;

   --  Take out of a kept copy each file the project holds just so still:
   --  it keeps nothing the project has not -- a write that failed left the
   --  file as it was -- and a copy left empty goes.
   --
   --  @param Item The store.
   --  @param Name The copy.
   --  @param Status A failure part of the way, which leaves a copy that
   --    still holds every file it had that the project has otherwise.
   procedure Prune_Kept
     (Item   : Stores.Store;
      Name   : String;
      Status : out Model_Runner.Errors.Error_Info);

   --  Remove a kept copy.
   --
   --  @param Item The store.
   --  @param Name The copy.
   --  @param Status Framework_Not_Found when there is no such copy.
   procedure Drop_Kept
     (Item   : Stores.Store;
      Name   : String;
      Status : out Model_Runner.Errors.Error_Info);

   --  Give a workspace up: what it changed copied to Kept_Copy, its files
   --  removed and its record marked abandoned.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Id The workspace.
   --  @param Status Framework_Not_Found when there is none.
   procedure Abandon
     (Item   : Stores.Store;
      Change : in out Stores.Transaction;
      Id     : String;
      Status : out Model_Runner.Errors.Error_Info);

end Model_Runner.Framework.Workspaces;
