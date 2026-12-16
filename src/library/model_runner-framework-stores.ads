private with Ada.Containers.Indefinite_Ordered_Maps;
private with Ada.Containers.Vectors;
private with Ada.Finalization;
private with Hostkit.Locks;

with Ada.Strings.Unbounded;

with Model_Runner.Errors;
with Model_Runner.Framework.Records;

--  A project's state directory, opened, and changed only by transactions.
--
--  Every record lives in one area of the directory, under a name, as
--  <area>/<name>.rec. A caller reads a record directly and changes one only
--  by staging the change in a transaction and committing it. Committing
--  checks every record against its schema and against the revision it was
--  made from, writes the whole change to a journal, and then marks the
--  journal committed with a single rename. That rename is the moment the
--  change happens: before it, nothing has; after it, all of it has, and
--  applying it to the areas is work that can be done again from the
--  journal as often as it takes to finish.
--
--  Opening the directory finishes what was interrupted. A journal marked
--  committed is applied; one that was not is thrown away, and so is any
--  file a write left half made. The derived index of entities is rebuilt
--  when it is missing or unreadable. What was done is reported, so the
--  caller can say so.
--
--  One session holds a state directory at a time, by an exclusive lock
--  on a file in its runtime area. A second session asking for it is told
--  it is held rather than made to wait.
package Model_Runner.Framework.Stores is
   --  A project's state directory, opened, and changed only by transactions.

   --  An open state directory.
   type Store is limited private;

   --  What opening a state directory had to put right.
   type Recovery_Report is record
      --  Committed changes an interruption had left unapplied.
      Rolled_Forward   : Natural := 0;

      --  Changes interrupted before they were committed, thrown away.
      Rolled_Back      : Natural := 0;

      --  Files a write had left half made, removed.
      Partials_Removed : Natural := 0;

      --  Whether the entity index had to be built again.
      Index_Rebuilt    : Boolean := False;

      --  What the index built again could not hold, a record that would
      --  not read: said, and the project opened with the rest, rather than
      --  refused once and opened without it the next time unsaid.
      Index_Unread     : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   --  A change to the state, staged and not yet committed.
   type Transaction is private;

   --  A transaction with nothing in it.
   No_Changes : constant Transaction;

   --  Whether a string can name a record in an area: letters, digits and
   --  the characters _ . -, starting with a letter or digit.
   --
   --  @param Name The candidate.
   --  @return True when Name can name a record.
   function Is_Name (Name : String) return Boolean;

   --  The state directory of a project.
   --
   --  @param Project_Directory The project.
   --  @return Where its state is kept.
   function State_Root (Project_Directory : String) return String;

   --  Whether a project has state.
   --
   --  @param Project_Directory The project.
   --  @return True when its state directory has been made whole.
   function Is_Initialized (Project_Directory : String) return Boolean;

   --  Make a project's state directory and open it.
   --
   --  The state root's own record is written last, so a directory whose
   --  creation was interrupted is one that has not been made, and making
   --  it again finishes the work. What else the state starts with is
   --  committed in the same transaction as the project's identity, so it
   --  is there exactly when the project is.
   --
   --  @param Item The store, open when Status is a success.
   --  @param Project_Directory The project.
   --  @param Project_Name What the project is called.
   --  @param Status Framework_Already_Initialized when the project has
   --    state, Framework_Locked when another session holds it, and a write
   --    or schema failure otherwise.
   --  @param Initial What else the state starts with. A creation that is
   --    finishing an interrupted one keeps what that one committed and
   --    passes this over.
   procedure Create
     (Item              : in out Store;
      Project_Directory : String;
      Project_Name      : String;
      Status            : out Model_Runner.Errors.Error_Info;
      Initial           : Transaction := No_Changes);

   --  Open a project's state directory, finishing what was interrupted.
   --
   --  @param Item The store, open when Status is a success.
   --  @param Project_Directory The project.
   --  @param Report What had to be put right.
   --  @param Status Framework_Not_Initialized when the project has no
   --    state, Framework_Format_Unsupported when a later build wrote it,
   --    Framework_Locked when another session holds it, and
   --    Framework_Recovery_Required when an interrupted change can be
   --    neither finished nor undone.
   procedure Open
     (Item              : in out Store;
      Project_Directory : String;
      Report            : out Recovery_Report;
      Status            : out Model_Runner.Errors.Error_Info);

   --  Open a project's state to look at while another session holds it --
   --  a run in progress -- without its lock, without putting anything
   --  right, and without writing: a commit to it is refused.
   --
   --  @param Item The store.
   --  @param Project_Directory The project.
   --  @param Status Framework_Not_Initialized, or another failure to read.
   procedure Open_To_Read
     (Item              : in out Store;
      Project_Directory : String;
      Status            : out Model_Runner.Errors.Error_Info);

   --  Whether a store was opened only to be read.
   --
   --  @param Item The store.
   --  @return True after Open_To_Read.
   function Is_Read_Only (Item : Store) return Boolean;

   --  Let the state directory go. Harmless on a store that is not open.
   --
   --  @param Item The store.
   procedure Close (Item : in out Store);

   --  Whether a store is open.
   --
   --  @param Item The store.
   --  @return True between a successful Open or Create and Close.
   function Is_Open (Item : Store) return Boolean;

   --  Whether this open writable session committed a new project identity.
   --  Opening or recovering an existing identity does not claim its creation.
   --
   --  @param Item The store.
   --  @return True only after a successful fresh Create and before Close.
   function Created_Here (Item : Store) return Boolean;

   --  The state directory a store has open.
   --
   --  @param Item The store.
   --  @return Its path.
   function Root (Item : Store) return String;

   --  The identifier the project was given when its state was made.
   --
   --  @param Item The store.
   --  @return The project's identifier.
   function Project_Id (Item : Store) return String;

   --  What the project is called.
   --
   --  @param Item The store.
   --  @return Its name.
   function Project_Name (Item : Store) return String;

   --  Read a record and check it against its schema.
   --
   --  @param Item The store.
   --  @param Where Its area.
   --  @param Name Its name.
   --  @param Value The record, when Status is a success.
   --  @param Status Framework_Not_Found when there is no such record, and
   --    a read, format or schema failure otherwise.
   procedure Read
     (Item   : Store;
      Where  : Area;
      Name   : String;
      Value  : out Records.Item;
      Status : out Model_Runner.Errors.Error_Info);

   --  Each field of a record, given to Process as its text has it, the
   --  record neither made nor checked against its schema: for a large
   --  derived record read for a few of its fields.
   --
   --  @param Item The store.
   --  @param Where Its area.
   --  @param Name Its name.
   --  @param Process Given each field's name and value.
   --  @param Status Framework_Not_Found when there is no such record, and
   --    a read or format failure otherwise.
   procedure Read_Fields
     (Item    : Store;
      Where   : Area;
      Name    : String;
      Process : not null access procedure (Field, Value : String);
      Status  : out Model_Runner.Errors.Error_Info);

   --  Whether a record is there.
   --
   --  @param Item The store.
   --  @param Where Its area.
   --  @param Name Its name.
   --  @return True when it is.
   function Exists (Item : Store; Where : Area; Name : String) return Boolean;

   --  The records in an area.
   --
   --  @param Item The store.
   --  @param Where The area.
   --  @return Their names, sorted.
   function Names (Item : Store; Where : Area) return Name_Lists.Vector;

   --  The revision a record is at.
   --
   --  @param Item The store.
   --  @param Where Its area.
   --  @param Name Its name.
   --  @return Its revision, or zero when it is not there or cannot be read.
   function Current_Revision
     (Item  : Store;
      Where : Area;
      Name  : String) return Natural;

   --  Stage a record to be written. Its revision must be one past the
   --  revision of the record it replaces, or 1 when it replaces nothing;
   --  that is checked when the transaction commits.
   --
   --  @param Change The transaction.
   --  @param Where Its area.
   --  @param Name Its name.
   --  @param Value The record.
   procedure Put
     (Change : in out Transaction;
      Where  : Area;
      Name   : String;
      Value  : Records.Item);

   --  As Put, Value handed on rather than copied, and left empty: a large
   --  record staged as it is made, without a copy of its fields.
   --
   --  @param Change The transaction.
   --  @param Where Its area.
   --  @param Name Its name.
   --  @param Value The record, emptied.
   procedure Put_Taken
     (Change : in out Transaction;
      Where  : Area;
      Name   : String;
      Value  : in out Records.Item);

   --  Stage a record to be removed.
   --
   --  @param Change The transaction.
   --  @param Where Its area.
   --  @param Name Its name.
   --  @param Seen The revision it was read at, when the removal rests on
   --    what it said: changed since, the commit is refused, as a Put over
   --    a newer revision is. Zero holds it to nothing.
   procedure Remove
     (Change : in out Transaction;
      Where  : Area;
      Name   : String;
      Seen   : Natural := 0);

   --  The record a transaction will write in place of a name, if it
   --  stages one: what a second change to the same record in the same
   --  transaction starts from.
   --
   --  @param Change The transaction.
   --  @param Where Its area.
   --  @param Name Its name.
   --  @param Value The staged record, when Found.
   --  @param Found Whether the transaction writes it.
   procedure Pending
     (Change : Transaction;
      Where  : Area;
      Name   : String;
      Value  : out Records.Item;
      Found  : out Boolean);

   --  The names a transaction writes records under in an area, in the
   --  order it stages them.
   --
   --  @param Change The transaction.
   --  @param Where Its area.
   --  @return The names.
   function Pending_Names (Change : Transaction; Where : Area) return Name_Lists.Vector;

   --  How many changes a transaction holds.
   --
   --  @param Change The transaction.
   --  @return The count.
   function Change_Count (Change : Transaction) return Natural;

   --  Hand out the next number of a namespace and key, counting it in the
   --  transaction, so that it is taken exactly when the change that uses
   --  it is committed.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Namespace The kind of entity, as EVT.
   --  @param Key What it belongs to; empty for none.
   --  @param Number The number, from 1.
   --  @param Status Framework_Identifier_Invalid when the namespace and key
   --    do not make an identifier.
   procedure Allocate_Number
     (Item      : Store;
      Change    : in out Transaction;
      Namespace : String;
      Key       : String;
      Number    : out Natural;
      Status    : out Model_Runner.Errors.Error_Info);

   --  The last number a namespace handed out, without handing out another:
   --  nought where it has handed out none.
   --
   --  @param Item The store.
   --  @param Namespace The namespace, as EVT.
   --  @return The number.
   function Last_Number (Item : Store; Namespace : String) return Natural;

   --  The identifier of a transaction: TXN- and nine digits, handed out
   --  the first time it is asked for and the same afterwards, until the
   --  transaction is committed. What its events name as their transaction.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Id Its identifier.
   --  @param Status A failure to read the counters.
   procedure Identify
     (Item   : Store;
      Change : in out Transaction;
      Id     : out Ada.Strings.Unbounded.Unbounded_String;
      Status : out Model_Runner.Errors.Error_Info);

   --  Hand out the next identifier of a namespace and key, counting it in
   --  the transaction, so that it is taken exactly when the change that
   --  uses it is committed.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Namespace The kind of entity, as REQ.
   --  @param Key What it belongs to, as PARSER; empty for none.
   --  @param Id The identifier.
   --  @param Status Framework_Identifier_Invalid when the namespace and key
   --    do not make an identifier.
   procedure Allocate_Identifier
     (Item      : Store;
      Change    : in out Transaction;
      Namespace : String;
      Key       : String;
      Id        : out Ada.Strings.Unbounded.Unbounded_String;
      Status    : out Model_Runner.Errors.Error_Info);

   --  Write a transaction's changes to the journal, without committing it.
   --
   --  Every record is checked here, against its schema and its revision,
   --  and nothing is written when one fails. What is written is thrown
   --  away if the store is opened again before Mark.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Status A schema, revision or name failure, or a write one.
   procedure Stage
     (Item   : in out Store;
      Change : Transaction;
      Status : out Model_Runner.Errors.Error_Info);

   --  Commit what Stage wrote: after this the change has happened, even if
   --  nothing applies it before the store is opened again.
   --
   --  @param Item The store.
   --  @param Status Framework_Transaction_Failed when there is nothing
   --    staged or the mark could not be made.
   procedure Mark
     (Item   : in out Store;
      Status : out Model_Runner.Errors.Error_Info);

   --  Apply a committed journal to the areas and the index, and remove it.
   --  Harmless when there is none, and safe to repeat after an
   --  interruption.
   --
   --  @param Item The store.
   --  @param Status Framework_Recovery_Required when the journal cannot be
   --    read or a change in it has been lost.
   procedure Finish
     (Item   : in out Store;
      Status : out Model_Runner.Errors.Error_Info);

   --  Where a commit can be stopped short, for a test of what the store
   --  makes of it when it is next opened: after the journal is written and
   --  before it is marked committed; after it is marked and before any of
   --  it is applied; and with some of it applied and the rest not. Opening
   --  the store finishes or forgets what it finds, as it does after a real
   --  crash, and a test asserts the state holds together after either.
   --  Mid_Integration stops a workspace's taking in with some of its files
   --  written and the rest not, its records not committed: the opening
   --  after puts the files back. Fail_After_Mark is not a crash: the commit
   --  returns a failure once its change is marked, as a device that fails
   --  while the change is applied would have it -- which the next opening
   --  finishes.
   --  @enum No_Crash Do not inject an interruption.
   --  @enum After_Journal Interrupt after journal persistence and before the committed marker.
   --  @enum After_Mark Interrupt after the committed marker and before applying changes.
   --  @enum Mid_Apply Interrupt with only part of the committed changes applied.
   --  @enum Mid_Integration Interrupt workspace integration before its records commit.
   --  @enum Fail_After_Mark Return a commit failure after its durable marker, leaving recovery to finish it.
   type Crash_Point is
     (No_Crash, After_Journal, After_Mark, Mid_Apply, Mid_Integration, Fail_After_Mark);

   --  Raised where a commit is stopped short at a Crash_Point.
   Simulated_Crash : exception;

   --  Stop the next commit short at a point: once, and then not again.
   --  For tests; a store nobody asks this of is never stopped.
   --
   --  @param Point Where.
   procedure Crash_At (Point : Crash_Point);

   --  Stop here, where Crash_At armed this point: for what writes beside
   --  the store -- a workspace's taking in -- to be stopped as a commit is.
   --
   --  @param Point This place.
   procedure Crash_Here (Point : Crash_Point);

   --  Mark a transaction as one that must not be committed: something that
   --  was to be part of it could not be staged -- a record it updates would
   --  not read -- and the rest of it without that is a state nobody meant.
   --  The first reason given is kept.
   --
   --  @param Change The transaction.
   --  @param Why What could not be staged.
   procedure Spoil (Change : in out Transaction; Why : Model_Runner.Errors.Error_Info);

   --  Stage, mark and finish a transaction, and empty it; a spoiled one is
   --  refused with its reason, and emptied, nothing of it applied.
   --
   --  @param Item The store.
   --  @param Change The transaction, empty afterwards when Status is a
   --    success.
   --  @param Status What went wrong, if anything.
   procedure Commit
     (Item   : in out Store;
      Change : in out Transaction;
      Status : out Model_Runner.Errors.Error_Info);

   --  Commit, saying as well whether the change was marked: past that
   --  point it is the state's, whatever fails after -- the next opening
   --  finishes it -- so what was done outside the store for it, files put
   --  in the project, is to stay. A failure before the mark leaves nothing.
   --
   --  @param Item The store.
   --  @param Change The transaction.
   --  @param Status As Commit.
   --  @param Marked Whether the change will stand, now or once the store
   --    is next opened.
   procedure Commit
     (Item   : in out Store;
      Change : in out Transaction;
      Status : out Model_Runner.Errors.Error_Info;
      Marked : out Boolean);

   --  Whether a change was left in the journal: staged and never marked,
   --  or marked and never finished. An open store has recovered what it
   --  found, so this is a change made since, or one that could not be
   --  recovered.
   --
   --  @param Item The store.
   --  @return True when the journal holds anything.
   function Journal_Pending (Item : Store) return Boolean;

   --  Build the entity index again from the records.
   --
   --  @param Item The store.
   --  @param Status A read or format failure of a record, when one cannot
   --    be read; the others are indexed.
   procedure Rebuild_Index
     (Item   : in out Store;
      Status : out Model_Runner.Errors.Error_Info);

   --  Where an entity's record is.
   --
   --  @param Item The store.
   --  @param Entity_Id The entity.
   --  @param Where Its area, when Found.
   --  @param Name Its name, when Found.
   --  @param Found Whether the index knows it.
   procedure Lookup
     (Item      : in out Store;
      Entity_Id : String;
      Where     : out Area;
      Name      : out Ada.Strings.Unbounded.Unbounded_String;
      Found     : out Boolean);

   --  The project's state as its files were at a moment: every file under
   --  the state root but the scratch a run is given, the process slots,
   --  the lock, and the workspaces' trees, with what it held.
   --  Hold a path of the harness's own under the state -- a taking in's
   --  journal, begun -- as its own to settle: Restore_State leaves what
   --  starts with it, where it would take one an agent wrote for its own.
   --
   --  @param Item The store.
   --  @param Prefix The start of the path, under the state's root.
   procedure Hold_Own (Item : Store; Prefix : String);

   --  End what Hold_Own began.
   --
   --  @param Item The store.
   --  @param Prefix As held.
   procedure Release_Own (Item : Store; Prefix : String);

   --  Caller-held copy of state used to detect and restore external modifications.
   type State_Snapshot is private;

   --  Take the state as it is: into a snapshot the caller holds, since a
   --  large state's texts are not to be copied again on the way out.
   --
   --  @param Item The store.
   --  @param Into The snapshot.
   procedure Snapshot_State (Item : Store; Into : out State_Snapshot);

   --  Put back what something outside the harness changed in the state:
   --  a file it wrote is written back as it was, one it removed is made
   --  again, and one it added is removed.
   --
   --  @param Item The store.
   --  @param From The state as it was before.
   --  @param Changed The files, relative to the state root, that had
   --    changed; none when it was left alone.
   --  @param Left Those of them that could not be put back, each as
   --    "NAME: why": the state is still as something else left it there.
   procedure Restore_State
     (Item    : Store;
      From    : State_Snapshot;
      Changed : out Name_Lists.Vector;
      Left    : out Name_Lists.Vector);

private

   use Ada.Strings.Unbounded;

   --  Each text held as an unbounded string, which is shared rather than
   --  copied as a snapshot is built and compared: a state's indexes are
   --  megabytes.
   package Text_Maps is new Ada.Containers.Indefinite_Ordered_Maps
     (Key_Type => String, Element_Type => Unbounded_String);

   type State_Snapshot is record
      Files : Text_Maps.Map;

      --  How many records commits had written when it was taken: what is
      --  written after is the harness's. Only the session holding the lock
      --  commits, so it is kept in this process -- not in a file inside the
      --  state, which what is checked could write to itself.
      Logged : Natural := 0;
   end record;

   type Operation_Kind is (Put_Operation, Remove_Operation);

   type Operation is record
      Kind  : Operation_Kind := Put_Operation;
      Where : Area := Project_Area;
      Name  : Unbounded_String;
      Value : Records.Item;
   end record;

   package Operation_Vectors is new Ada.Containers.Vectors
     (Index_Type => Positive, Element_Type => Operation);

   type Transaction is record
      Operations : Operation_Vectors.Vector;
      Id         : Unbounded_String;

      --  Why it must not be committed, where something staging into it
      --  failed: Commit then refuses it whole.
      Spoiled    : Model_Runner.Errors.Error_Info := Model_Runner.Errors.Success;
   end record;

   No_Changes : constant Transaction :=
     (Operations => Operation_Vectors.Empty_Vector,
      Id         => Null_Unbounded_String,
      Spoiled    => Model_Runner.Errors.Success);

   type Store is new Ada.Finalization.Limited_Controlled with record
      Root         : Unbounded_String;
      Lock         : Hostkit.Locks.Lock;
      Opened       : Boolean := False;
      Read_Only    : Boolean := False;
      Created_New  : Boolean := False;
      Project_Id   : Unbounded_String;
      Project_Name : Unbounded_String;
   end record;

   --  Close the store and release its held project lock during finalization.
   --  @param Item Store being finalized.
   overriding procedure Finalize (Item : in out Store);

end Model_Runner.Framework.Stores;
