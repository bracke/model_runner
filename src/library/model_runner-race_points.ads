--  Places where something else may change a file between two steps that
--  must see it alike -- a look and the write that rests on it -- named so a
--  test can make that happen there, deterministically, where in use it
--  happens only now and then. Nothing is done at a point nobody armed.
--
--  Task safety: arming and passing are for one test at a time.
package Model_Runner.Race_Points is

   --  The places: a workspace's taking in, after its conflicts were judged
   --  and before its files are written or removed; read_file, after the
   --  file was read and before its revision stamp is given; a large file's
   --  copy, made and not yet renamed into its place; the files a routine
   --  stage changed, before they are committed as the task's; an indexing
   --  pass's claim on a file, noted as the pass's and not yet taken; the
   --  index of a project's words, a file read and what it holds not yet
   --  installed; an install, the file's old words let go and its new not
   --  yet in; a file's failure to be indexed, being noted; and a task's
   --  context, built and not yet checked against its tree.
   --  @enum Take_In_Writes Workspace conflicts were checked and integration writes have not begun.
   --  @enum Read_File_Stamps File bytes were read and their revision stamp has not been returned.
   --  @enum Large_Copy_Renames Large-file temporary copy is complete and has not been renamed into place.
   --  @enum Stage_Files_Kept Staged changed files have not been committed as task work.
   --  @enum Index_Claims Index pass recorded its claim and has not taken the file.
   --  @enum Index_Installs File content was read and its new index content has not been installed.
   --  @enum Index_Midway Old indexed content was removed and replacement content has not been installed.
   --  @enum Index_Failure_Noted A file-indexing failure is being recorded.
   --  @enum Context_Built Task context was built and its source tree has not been rechecked.
   --  @enum Recovery_Target_Captured Qualified recovery captured the current entry and has not published originals.
   --  @enum Recovery_Source_Published Qualified recovery published one entry and has not checked the complete progress.
   --  @enum CPU_Worker_Pre_Sleep CPU worker is at its idle-to-sleep boundary.
   --  @enum CPU_Shutdown_Published CPU shutdown has been published to the workers.
   --  @enum Device_Wait_Begins Device completion wait is about to begin.
   --  @enum Program_Stamp_Claimed Executable-stamp computation has been claimed.
   --  @enum Verification_Snapshot_Captured Final verification source snapshot has been captured.
   type Point is
     (Take_In_Writes,
      Read_File_Stamps,
      Large_Copy_Renames,
      Stage_Files_Kept,
      Index_Claims,
      Index_Installs,
      Index_Midway,
      Index_Failure_Noted,
      Context_Built,
      CPU_Worker_Pre_Sleep,
      CPU_Shutdown_Published,
      Device_Wait_Begins,
      Program_Stamp_Claimed,
      Verification_Snapshot_Captured,
      Recovery_Target_Captured,
      Recovery_Source_Published);

   --  What a test does at a point.
   type Action is access procedure;

   --  Do Then_Do the next time Here is passed: once, and then not again.
   --
   --  @param Where The place.
   --  @param Then_Do What is done there.
   procedure Arm (Where : Point; Then_Do : not null Action);

   --  Remove an action that has not yet been taken. Exception cleanup in a
   --  test uses this before a nested callback's lifetime ends.
   --
   --  @param Where The place to disarm.
   procedure Disarm (Where : Point);

   --  The code's own mark of a place: what was armed for it is done.
   --
   --  @param Where This place.
   procedure Here (Where : Point);
   --  This mark sits at a worker's idle boundary.  Leaving the empty case
   --  out of line cost the panel prompt 14--17 per cent; keep its null check
   --  in the caller while retaining the deterministic race point for tests.
   pragma Inline_Always (Here);

end Model_Runner.Race_Points;
