with Ada.Directories;

with Model_Runner.Byte_Sources.Files;
with Model_Runner.Bytes;
with Model_Runner.CLI.Execute;
with Model_Runner.CLI.Prefill_Slots;
with Model_Runner.Errors;
with Model_Runner.Platform;

package body Model_Runner.CLI.Kept_Prompts is

   use Ada.Strings.Unbounded;
   use type Model_Runner.Bytes.Byte_Array_Access;

   package Files renames Model_Runner.Byte_Sources.Files;
   package Slots renames Model_Runner.CLI.Prefill_Slots;
   package E renames Model_Runner.Errors;
   package L renames Model_Runner.Llama;

   function Asked (Prompt : String) return String is
     (Slots.Asking (System => "", Has_System => False, Prompt => Prompt));

   overriding procedure Restore
     (Self    : in out Disk_Store;
      Source  : Model_Runner.Llama.Model'Class;
      Session : in out Model_Runner.Llama.Session;
      Prompt  : String)
   is
      Path : constant String :=
        (if Length (Self.Base) = 0 then ""
         else Slots.Nearest (To_String (Self.Base), Asked (Prompt)));
      Kept      : Files.File_Source;
      Condition : E.Error_Info;
   begin
      Self.Loaded := Null_Unbounded_String;
      if Path = "" then
         return;
      end if;
      Files.Open (Kept, Path, Status => Condition);
      if E.Is_Error (Condition) then
         return;
      end if;
      Model_Runner.Platform.Mark_Used (Path);
      --  Read where it is mapped, as run reads its own: the file is only
      --  ever replaced by a rename, so the pages under the map stay whole.
      if Files.Is_Mapped (Kept)
        and then Model_Runner.Bytes.">" (Files.Size (Kept), 0)
      then
         declare
            use type Model_Runner.Bytes.Byte_Count;
            Mapped : constant Model_Runner.Bytes.Byte_Array
                       (0 .. Files.Size (Kept) - 1)
              with Import, Address => Files.Base (Kept);
         begin
            L.Adopt (Session, Source, Mapped, Condition);
         end;
      else
         declare
            Room : Model_Runner.Bytes.Byte_Array_Access;
         begin
            Model_Runner.Bytes.Allocate (Files.Size (Kept), Room);
            if Room /= null then
               Files.Read (Kept, 0, Room.all, Condition);
               if E.Is_Ok (Condition) then
                  L.Adopt (Session, Source, Room.all, Condition);
               end if;
               Model_Runner.Bytes.Free (Room);
            else
               Condition := E.Make (E.Memory_Allocation_Failed);
            end if;
         end;
      end if;
      Files.Close (Kept);
      --  A stale or unreadable file is no failure: Adopt left the session
      --  empty and the prompt is read in full.
      if E.Is_Ok (Condition) then
         Self.Loaded := To_Unbounded_String (Path);
      end if;
   exception
      when others =>
         Files.Close (Kept);
         L.Reset (Session);
         Self.Loaded := Null_Unbounded_String;
   end Restore;

   overriding procedure Keep
     (Self    : in out Disk_Store;
      Source  : Model_Runner.Llama.Model'Class;
      Session : in out Model_Runner.Llama.Session;
      Prompt  : String)
   is
      Asking    : constant String := Asked (Prompt);
      Room      : Model_Runner.Bytes.Byte_Array_Access;
      Condition : E.Error_Info;
   begin
      if Length (Self.Base) = 0 then
         return;
      end if;
      declare
         Base : constant String := To_String (Self.Base);
         Save : constant String := Slots.Slot_Path (Base, Asking);
         Read : constant String := To_String (Self.Loaded);
      begin
         L.Snapshot (Session, Source, Room, Condition);
         if E.Is_Error (Condition) or else Room = null then
            return;
         end if;
         Model_Runner.Platform.Ensure_Parent_Directory (Save);
         Model_Runner.CLI.Execute.Write_File
           (Save, Room.all, Condition, Durable => False);
         Model_Runner.Bytes.Free (Room);
         if E.Is_Error (Condition) then
            return;
         end if;
         Slots.Record_Asked (Save, Asking);
         --  The file adopted gone where this one holds all of it.
         if Read /= "" and then Read /= Save and then Slots.Covered (Read, Asking)
         then
            Slots.Forget (Read);
         end if;
         --  The cache kept to its bound: the directory Base is in, which
         --  for a run is Platform.Cache_Directory.
         Model_Runner.Platform.Trim_Directory
           (Ada.Directories.Containing_Directory (Save), "*.kv",
            Model_Runner.Platform.Prefill_Cache_Most, Keep => Save);
         Slots.Drop_Orphans (Ada.Directories.Containing_Directory (Save));
      end;
   exception
      when others =>
         --  A cache that cannot be written costs the next session its
         --  prompt, not this one its turn.
         Model_Runner.Bytes.Free (Room);
   end Keep;

end Model_Runner.CLI.Kept_Prompts;
