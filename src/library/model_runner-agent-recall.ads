with Ada.Containers.Indefinite_Hashed_Sets;
with Ada.Containers.Indefinite_Hashed_Maps;
with Ada.Containers.Indefinite_Ordered_Maps;
with Ada.Containers.Vectors;
with Ada.Strings.Hash;
with Ada.Strings.Unbounded;
with Model_Runner.Tools.Runner;

--  What the agent loop remembers of the calls a model has made, so that a
--  call made again is answered from the first rather than run twice -- and
--  so that it is not, once the state the first one read has changed.
--
--  A call is known by its identity: its name and its arguments in a
--  canonical form, so the same object written with its members in another
--  order or other spacing is the same call, and two calls are the same
--  only where their identities are equal -- never because two digests
--  happened to agree. A
--  call that reads is remembered with its answer and how it ended, and the
--  same call again gets that answer. A call that changes state forgets
--  every call before it that read what it changes: what they answered was
--  read from state it may have changed, so the next of them runs again -- a
--  file read after it was written is read, not answered with what it held
--  before. The call that changed is kept, so the same change made twice
--  with nothing between is still not made twice. And an answer read from
--  the tree is kept with a stamp of what it read, and stands only while
--  the stamp does: the tree is not the harness's alone.
--
--  Unbounded: what a run has made is remembered however many calls that
--  is, so the protection does not lapse in a long one.
--
--  Task safety: one task, the loop's.
package Model_Runner.Agent.Recall is
   --  What the agent loop remembers of the calls a model has made, so that a
   --  call made again is answered from the first rather than run twice -- and
   --  so that it is not, once the state the first one read has changed.

   --  Retained tool-call identities and replies for repetition detection.
   type Memory is tagged limited private;

   --  A call's identity: its name, and its arguments with an object's
   --  members in the order of their names and no space between tokens.
   --  Arguments that are not JSON are taken with the space outside their
   --  strings dropped.
   --
   --  @param Named The function called.
   --  @param Arguments Its arguments.
   --  @return The identity.
   function Identity (Named : String; Arguments : String) return String;

   --  Arguments in that canonical form.
   --
   --  @param Arguments The arguments.
   --  @return Them, canonical.
   function Canonical (Arguments : String) return String;

   --  Whether a call is remembered.
   --
   --  @param Self The memory.
   --  @param Key The call's identity.
   --  @return True when it was made and nothing since has forgotten it.
   function Holds (Self : Memory; Key : String) return Boolean;

   --  Whether a remembered call has its answer yet: a call made earlier in
   --  the same turn has none until that turn's calls have run.
   --
   --  @param Self The memory.
   --  @param Key The call's identity.
   --  @return True when it is held and answered.
   function Answered (Self : Memory; Key : String) return Boolean;

   --  A remembered call's answer, or "".
   --
   --  @param Self The memory.
   --  @param Key The call's identity.
   --  @return The text it answered.
   function Answer (Self : Memory; Key : String) return String;

   --  How a remembered call ended; Done for one not held.
   --
   --  @param Self The memory.
   --  @param Key The call's identity.
   --  @return Its outcome.
   function Ended (Self : Memory; Key : String)
     return Model_Runner.Tools.Runner.Call_Outcome;

   --  Remember a call made, not yet answered. A call already held is left.
   --
   --  @param Self The memory.
   --  @param Key The call's identity.
   --  @param Touches What it reads or changes.
   procedure Remember
     (Self    : in out Memory;
      Key     : String;
      Touches : Model_Runner.Tools.Runner.Resource := Model_Runner.Tools.Runner.Anything);

   --  The stamp a remembered call's answer was kept with; "" for none.
   --
   --  @param Self The memory.
   --  @param Key The call's identity.
   --  @return The stamp.
   function Stamp_Of (Self : Memory; Key : String) return String;

   --  Forget one call: what it read has changed under it, though no call
   --  here changed it.
   --
   --  @param Self The memory.
   --  @param Key The call's identity.
   procedure Forget (Self : in out Memory; Key : String);

   --  Keep a held call's answer, the first one given. A call not held, or
   --  answered already, is left.
   --
   --  @param Self The memory.
   --  @param Key The call's identity.
   --  @param Text What it answered.
   --  @param Ended How it ended.
   --  @param Stamp What it read, as it was when it answered (see
   --    Runner.Stamp): the answer stands only while that stamp does.
   procedure Keep
     (Self  : in out Memory;
      Key   : String;
      Text  : String;
      Ended : Model_Runner.Tools.Runner.Call_Outcome;
      Stamp : String := "");

   --  A call that changes state is to run: every call that read what it
   --  changes is forgotten -- all of them, where it may change anything --
   --  and this one remembered. A call that read nothing outside itself is
   --  kept, and so is one that read what this does not change: a note put
   --  in the scratchpad leaves a file read standing.
   --
   --  @param Self The memory.
   --  @param Key The changing call's identity.
   --  @param Touches What it changes.
   procedure Changed
     (Self    : in out Memory;
      Key     : String;
      Touches : Model_Runner.Tools.Runner.Resource := Model_Runner.Tools.Runner.Anything);

   --  The work as the loop saw it happen, call by call: what each call
   --  was about -- a path, where it named one -- what it does to state,
   --  and how it last ended. The loop writes a compacted conversation's
   --  record of the work from this rather than asking the model to
   --  summarize itself.
   type Work_Log is tagged limited private;

   --  A call that ran, and how it ended. The same call about the same
   --  thing is one entry, its ending the latest: a failure a later call
   --  answered is no longer a failure.
   --
   --  @param Self The log.
   --  @param Named The function called.
   --  @param Subject What it was about: its path, or "".
   --  @param Kind What it does to state.
   --  @param Ended How it ended.
   procedure Note
     (Self    : in out Work_Log;
      Named   : String;
      Subject : String;
      Kind    : Model_Runner.Tools.Runner.Call_Kind;
      Ended   : Model_Runner.Tools.Runner.Call_Outcome);

   --  The record: what was changed, what was read, what still fails and
   --  what was refused, a line each, bounded to Record_Most characters.
   --  "" before any call.
   --
   --  @param Self The log.
   --  @return The record.
   function Record_Text (Self : Work_Log) return String;

   --  The longest record written.
   Record_Most : constant := 1_536;

   --  Pairs seen -- a call and what it answered, a path and
   --  what was written to it -- kept across every change, so that an answer
   --  the same as one before a change, or a file put back as an earlier
   --  write left it, is noticed.
   --  The versions of the work's files its checks failed on, and how they
   --  failed: a change that puts the files back as they all stood at a
   --  failure is told what failed there, rather than run again to find
   --  out. A model mending a check went round four versions of one
   --  function, each refused as before, until its steps ran out.
   type Failed_Versions is tagged limited private;

   --  A file changed: it holds this revision now.
   --
   --  @param Self The versions.
   --  @param Path The file.
   --  @param Revision Its revision after the change.
   procedure Now_At (Self : in out Failed_Versions; Path : String; Revision : String);

   --  The checks answered: where they failed, the files as they stand now
   --  are kept as failing so. A failure kept already stays as first said.
   --
   --  @param Self The versions.
   --  @param Report What run_checks answered.
   procedure Checked (Self : in out Failed_Versions; Report : String);

   --  What failed when the files last stood as they stand now; "" where
   --  they never did, or the checks passed there.
   --
   --  @param Self The versions.
   --  @return The failure, said as Failure_Of says it.
   function Failed_Here (Self : Failed_Versions) return String;

   --  A run_checks answer's first failing check, with the first line it
   --  gave and the evidence named: "build failed (VER-000003):
   --  calc.adb:5:48: error: ...". "" where no check failed.
   --
   --  @param Report What run_checks answered.
   --  @return The failure, at most Failure_Most characters.
   function Failure_Of (Report : String) return String;

   --  The longest failure Failure_Of says.
   Failure_Most : constant := 200;

   --  Retained observations of reads and file revisions across runs.
   type Sightings is tagged limited private;

   --  Whether a pair was seen before; it is seen from now on either way.
   --
   --  @param Self The sightings.
   --  @param Of_What The call, or the path.
   --  @param Was What it answered, or what was written.
   --  @return True when the pair was seen before this.
   function Seen_Again
     (Self    : in out Sightings;
      Of_What : String;
      Was     : String) return Boolean;

   --  What the loop holds of its calls, carried from one run of it to the
   --  next on the same conversation: /work runs it again to hand back a
   --  report or send the work back over its checks, and the second run
   --  forgot every call and revision the first had seen.
   --  @field Made Calls and replies retained across runs of this conversation.
   --  @field Work Retained log of work performed.
   --  @field Sighted Reads and revisions already seen.
   --  @field Made_Change Whether a call has changed anything in the carried work.
   type Carried is new Run_Memory with record
      Made        : Memory;
      Work        : Work_Log;
      Sighted     : Sightings;
      Made_Change : Boolean := False;
   end record;

   --  Calls in a row that change nothing before the run is told so, and
   --  told again at every as many more.
   Quiet_Note : constant := 8;

   --  What the harness sees in a call, said after its answer: a read
   --  answering exactly as before the last change, a file put back at a
   --  revision seen earlier in the work, a run of calls changing nothing.
   --  Every answer read and every revision is kept as seen, in Self, so a
   --  later run carrying it sees them too.
   --
   --  @param Self What the loop holds; its Made_Change says whether a call
   --    has changed anything yet, this one included.
   --  @param Key The call's identity.
   --  @param Path The file it is about, or "".
   --  @param Said What it answered.
   --  @param Ran Whether it ran now, not answered from an earlier call.
   --  @param Reads Whether it is a call that reads.
   --  @param Answered Whether it answered, not failed.
   --  @param Changed Whether it changed something.
   --  @param After The file's revision after it, or "".
   --  @param Quiet How many answered calls in a row have changed nothing.
   --  @return The note, a line break first; "" where there is none.
   function Note_For
     (Self     : in out Carried;
      Key      : String;
      Path     : String;
      Said     : String;
      Ran      : Boolean;
      Reads    : Boolean;
      Answered : Boolean;
      Changed  : Boolean;
      After    : String;
      Quiet    : Natural) return String;

private

   type Entry_Row is record
      Named   : Ada.Strings.Unbounded.Unbounded_String;
      Subject : Ada.Strings.Unbounded.Unbounded_String;
      Kind    : Model_Runner.Tools.Runner.Call_Kind;
      Ended   : Model_Runner.Tools.Runner.Call_Outcome;

      --  Whether any call of it changed what it names: a later failure,
      --  or "unchanged", does not take back a change that was made.
      Changed_Ever : Boolean := False;
   end record;

   package Entry_Vectors is new Ada.Containers.Vectors (Positive, Entry_Row);

   type Work_Log is tagged limited record
      Rows : Entry_Vectors.Vector;
   end record;

   --  A pair is held whole -- what it is of, a separator, what it was --
   --  so two pairs are the same only where they are.
   package Pair_Sets is new Ada.Containers.Indefinite_Hashed_Sets
     (String, Ada.Strings.Hash, Equivalent_Elements => "=");

   package Text_Maps is new Ada.Containers.Indefinite_Ordered_Maps (String, String);

   type Failed_Versions is tagged limited record
      --  Each file changed, by its revision now; in path order, so the
      --  files' state is one text however they came to it.
      Current : Text_Maps.Map;
      --  Each state the checks failed at, by what failed there.
      Failed  : Text_Maps.Map;
   end record;

   type Sightings is tagged limited record
      Held : Pair_Sets.Set;
   end record;

   type Remembered is record
      Answer     : Ada.Strings.Unbounded.Unbounded_String;
      Ends       : Model_Runner.Tools.Runner.Call_Outcome;
      Has_Answer : Boolean := False;
      Touches    : Model_Runner.Tools.Runner.Resource := Model_Runner.Tools.Runner.Anything;
      Stamp      : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   package Call_Maps is new Ada.Containers.Indefinite_Hashed_Maps
     (String, Remembered, Ada.Strings.Hash, "=");

   type Memory is tagged limited record
      Held : Call_Maps.Map;
   end record;

end Model_Runner.Agent.Recall;
