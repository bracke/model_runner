with Ada.Finalization;
private with Ada.Strings.Unbounded;
private with Hostkit.Locks;
private with Model_Runner.Framework.Stores;

--  Owner-held quiescence over existing native execution state.
package Model_Runner.Framework.State_Snapshots is
   --  Version of the native state-snapshot contract.
   Contract_Version : constant Positive := 1;

   --  Existing state, identity, schema, process exclusion or quiescence could not be established.
   Refused : exception;

   --  Noncopyable read-only hold over the same process lock used by native writers.
   type Guard is new Ada.Finalization.Limited_Controlled with private;

   --  Hold complete mandatory state without initialization, journal recovery, index rebuilding or execution.
   --  @param Project_Directory Existing native project directory.
   --  @param Expected_Identity Exact previously discovered native project identifier; empty is refused.
   --  @return Guard excluding native writable sessions until release or finalization.
   --  @exception Refused Unknown identity/schema, unresolved execution, pending journal or unavailable lock.
   function Hold (Project_Directory, Expected_Identity : String) return Guard;

   --  Inspect the validated lifetime of the owner hold.
   --  @param Item Owner guard.
   --  @return True only while its validated hold remains live.
   function Ready (Item : Guard) return Boolean;

   --  Inspect the authoritative native project identifier.
   --  @param Item Owner guard.
   --  @return Persistent identifier while ready, otherwise empty.
   function Identity (Item : Guard) return String;

   --  Inspect the validated native state format version.
   --  @param Item Owner guard.
   --  @return Native state version while ready, otherwise zero.
   function Schema_Version (Item : Guard) return Natural;

   --  Inspect the native event revision observed under the retained hold.
   --  @param Item Owner guard.
   --  @return Event revision while ready, otherwise zero.
   function Generation (Item : Guard) return Natural;

   --  Inspect the opaque native owner identity and event revision; this is not a content digest.
   --  @param Item Owner guard.
   --  @return Owner snapshot identity while ready, otherwise empty.
   function Snapshot_Identity (Item : Guard) return String;

   --  Inspect the absolute native project location bound to the hold.
   --  @param Item Owner guard.
   --  @return Absolute project location while ready, otherwise empty.
   function Location (Item : Guard) return String;

   --  Release idempotently without changing native records, sources or journal evidence.
   --  @param Item Owner guard to release.
   procedure Release (Item : in out Guard);

private
   type Guard is new Ada.Finalization.Limited_Controlled with record
      Holder : Stores.Store;
      Lock : Hostkit.Locks.Lock;
      Path : Ada.Strings.Unbounded.Unbounded_String;
      Revision : Natural := 0;
      Valid : Boolean := False;
   end record;
   --  Release the native process hold on scope exit and acquisition unwinding.
   --  @param Item Guard being finalized.
   overriding procedure Finalize (Item : in out Guard);
end Model_Runner.Framework.State_Snapshots;
