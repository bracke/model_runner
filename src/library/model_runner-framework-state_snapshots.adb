with Ada.Directories;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Hostkit.Directory_Listing;
with Hostkit.Fs;
with Model_Runner.Errors;
with Model_Runner.Framework.Events;
with Model_Runner.Framework.Files;
with Model_Runner.Framework.Leases;
with Model_Runner.Framework.Records;
with Model_Runner.Framework.Schemas;

package body Model_Runner.Framework.State_Snapshots is
   package E renames Model_Runner.Errors;
   use type Ada.Directories.File_Kind;
   use type Hostkit.Locks.Lock_Outcome;

   procedure Validate_Format (Root : String) is
      Text : Unbounded_String;
      Value : Records.Item;
      Status : E.Error_Info;
   begin
      Files.Read_Text (Root & "/format.rec", Text, Status);
      if E.Is_Error (Status) then
         raise Refused with "native format cannot be read";
      end if;
      Records.Parse (To_String (Text), Root & "/format.rec", Value, Status);
      if E.Is_Error (Status) then
         raise Refused with "native format cannot be decoded";
      end if;
      Schemas.Validate (Value, Root & "/format.rec", Status);
      if E.Is_Error (Status) or else Records.Schema_Id (Value) /= Schemas.Root_Schema
        or else Records.Get (Value, "format") /= Format_Name
        or else Records.Get (Value, "state_version") /= "1"
      then
         raise Refused with "native format is unsupported";
      end if;
   end Validate_Format;

   procedure Require_Directory (Path : String) is
   begin
      if not Ada.Directories.Exists (Path)
        or else Ada.Directories.Kind (Path) /= Ada.Directories.Directory
        or else Hostkit.Fs.Is_Link (Path)
      then
         raise Refused with "mandatory native evidence carrier is missing or unsupported";
      end if;
   end Require_Directory;

   procedure Validate_Carriers (Root : String) is
   begin
      for Where in Area loop
         if Class_Of (Where) in Authored_State | Runtime_State | Historical_State then
            Require_Directory (Root & "/" & Directory_Name (Where));
         end if;
      end loop;
      Require_Directory (Root & "/runtime/journal");
   end Validate_Carriers;

   procedure Validate_Records (Store : Stores.Store) is
      Value : Records.Item;
      Status : E.Error_Info;
   begin
      for Where in Area loop
         for Name of Stores.Names (Store, Where) loop
            Stores.Read (Store, Where, Name, Value, Status);
            if E.Is_Error (Status) then
               raise Refused with "native record cannot be validated";
            end if;
            declare
               Schema : constant String := Records.Schema_Id (Value);
               State : constant String := Records.Get (Value, "state");
            begin
               if (Schema = Schemas.Invocation_Schema and then State not in "completed" | "failed" | "cancelled")
                 or else (Schema = Schemas.Agent_Schema and then State not in "completed" | "failed" | "cancelled")
                 or else (Schema = Schemas.Task_Runtime_Schema and then State = "running")
               then
                  raise Refused with "native execution has not reached a terminal state";
               end if;
               if Schema = Schemas.Lease_Schema
                 and then Leases.Holder (Store, Records.Get (Value, "resource")) /= ""
               then
                  raise Refused with "native execution lease remains held or uncertain";
               end if;
            end;
         end loop;
      end loop;
   end Validate_Records;

   procedure Validate_External_State (Root : String) is
      Entries : Hostkit.Directory_Listing.Entry_Vectors.Vector;
   begin
      if not Hostkit.Directory_Listing.List (Root & "/runtime", Entries) then
         raise Refused with "native runtime cannot be inspected";
      end if;
      for Entry_Value of Entries loop
         if Ada.Strings.Fixed.Index (Entry_Value.Name, "integrating-") = 1 then
            raise Refused with "native integration or recovery has an unresolved journal";
         end if;
      end loop;
      if Ada.Directories.Exists (Root & "/runtime/slots") then
         if not Hostkit.Directory_Listing.List (Root & "/runtime/slots", Entries) or else not Entries.Is_Empty then
            raise Refused with "native external process slots remain unresolved";
         end if;
      end if;
   end Validate_External_State;

   function Hold (Project_Directory, Expected_Identity : String) return Guard is
   begin
      if Project_Directory = "" or else Expected_Identity = "" then
         raise Refused with "native snapshot requires an existing project and exact identity";
      end if;
      return Item : Guard do
         declare
            Path : constant String := Ada.Directories.Full_Name (Project_Directory);
            Root : constant String := Stores.State_Root (Path);
            Lock_Path : constant String := Root & "/runtime/lock";
            Status : E.Error_Info;
         begin
            if not Stores.Is_Initialized (Path) or else not Ada.Directories.Exists (Lock_Path)
              or else Ada.Directories.Kind (Lock_Path) /= Ada.Directories.Ordinary_File
              or else Hostkit.Fs.Is_Link (Root) or else Hostkit.Fs.Is_Link (Lock_Path)
            then
               raise Refused with "existing native state and process lock are required";
            end if;
            if Hostkit.Locks.Acquire (Lock_Path, Hostkit.Locks.Lock_Shared, False, Item.Lock)
              /= Hostkit.Locks.Lock_Ok
            then
               raise Refused with "native writer exclusion cannot be established";
            end if;
            Validate_Format (Root);
            Validate_Carriers (Root);
            Stores.Open_To_Read (Item.Holder, Path, Status);
            if E.Is_Error (Status) or else Stores.Project_Id (Item.Holder) /= Expected_Identity then
               raise Refused with "native project identity does not match";
            end if;
            if Stores.Journal_Pending (Item.Holder) then
               raise Refused with "native journal requires recovery";
            end if;
            Validate_External_State (Root);
            Validate_Records (Item.Holder);
            Item.Revision := Events.Revision (Item.Holder);
            Item.Path := To_Unbounded_String (Path);
            Item.Valid := True;
         end;
      end return;
   end Hold;

   function Ready (Item : Guard) return Boolean is
     (Item.Valid and then Hostkit.Locks.Is_Held (Item.Lock) and then Stores.Is_Open (Item.Holder));
   function Identity (Item : Guard) return String is
     (if Ready (Item) then Stores.Project_Id (Item.Holder) else "");
   function Schema_Version (Item : Guard) return Natural is (if Ready (Item) then State_Version else 0);
   function Generation (Item : Guard) return Natural is (if Ready (Item) then Item.Revision else 0);
   function Snapshot_Identity (Item : Guard) return String is
     (if Ready (Item) then "model-runner-state-v1:" & Identity (Item) & ":"
      & Ada.Strings.Fixed.Trim (Natural'Image (Item.Revision), Ada.Strings.Both) else "");
   function Location (Item : Guard) return String is (if Ready (Item) then To_String (Item.Path) else "");

   procedure Release (Item : in out Guard) is
   begin
      Item.Valid := False;
      Item.Revision := 0;
      Item.Path := Null_Unbounded_String;
      Stores.Close (Item.Holder);
      Hostkit.Locks.Release (Item.Lock);
   end Release;

   overriding procedure Finalize (Item : in out Guard) is
   begin
      Release (Item);
   end Finalize;
end Model_Runner.Framework.State_Snapshots;
