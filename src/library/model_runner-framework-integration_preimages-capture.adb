with Ada.IO_Exceptions;

separate (Model_Runner.Framework.Integration_Preimages)
procedure Capture
  (Item : Stores.Store; Change : in out Stores.Transaction;
   Granted : Qualified_Integration.Permit; Value : out Descriptor; Status : out E.Error_Info;
   Base : String := "")
is
   use type E.Error_Code;
   use type D.File_Size;
   Request : R.Item;
   Prepared, Existing : Descriptor;
   Source, Journal : Unbounded_String;
   Count, Total : Natural := 0;
   Folders : Name_Lists.Vector;
   Receipt : Results.Result;
   Request_Text : constant String := Qualified_Integration.Authorized_Request (Granted);
   Request_Digest : constant String := Qualified_Integration.Request_SHA256 (Granted);

   function Workspace return String is (R.Get (Request, "workspace"));
   function Journal_Path return String
   is (Hostkit.Fs.Join (D.Full_Name (Stores.Root (Item)), "runtime/integrating-" & Workspace));
   function Pending return String is (Root (Item, Prepared) & ".pending");

   function Has_Writable_Request return Boolean
   is (Stores.Is_Open (Item) and then not Stores.Is_Read_Only (Item)
       and then Request_Text /= "" and then SHA256 (Request_Digest));

   function Fields (Line : String) return Name_Lists.Vector is
      First : Positive := Line'First;
      Output : Name_Lists.Vector;
   begin
      for Index in Line'First .. Line'Last + 1 loop
         if Index > Line'Last or else Line (Index) = ASCII.HT then
            Output.Append (Line (First .. Index - 1));
            First := Index + 1;
         end if;
      end loop;
      return Output;
   end Fields;

   function Entry_Valid (Parts : Name_Lists.Vector) return Boolean
   is (Parts.Length in 2 .. 3 and then Count < Maximum_Files
       and then Candidates.Safe_Path (Parts (1))
       and then (Count = 0 or else R.Get (Prepared.Data, "file." & Image (Count) & ".path") < Parts (1)));

   procedure Capture_Absent (Prefix, Original, Backup : String) is
   begin
      if D.Exists (Original) or else D.Exists (Backup) then
         Refuse ("original integration absence changed before preimage retention", Status);
         return;
      end if;
      R.Set (Prepared.Data, Prefix & "present", "false");
      R.Set (Prepared.Data, Prefix & "sha256", "");
      R.Set (Prepared.Data, Prefix & "size", "0");
      R.Set (Prepared.Data, Prefix & "mode", "");
      Status := E.Success;
   end Capture_Absent;

   procedure Capture_Present (Prefix, Original, Backup, Expected_Mode : String) is
      Digest, Backup_Digest : Unbounded_String;
      Size, Bits, Backup_Size, Backup_Bits : Natural;
      Known : Boolean;
      Mode : Natural;
   begin
      Candidates.File_Hash (Original, Digest, Size, Bits, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Candidates.File_Hash (Backup, Backup_Digest, Backup_Size, Backup_Bits, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Mode := Hostkit.Metadata.File_Permission_Bits (Original, Known);
      if not Known or else Expected_Mode /= Image (Mode) or else Backup_Digest /= Digest
        or else Backup_Size /= Size or else Size > Maximum_Bytes - Total
      then
         Refuse ("integration originals or their complete journal backups changed", Status);
         return;
      end if;
      Total := Total + Size;
      R.Set (Prepared.Data, Prefix & "present", "true");
      R.Set (Prepared.Data, Prefix & "sha256", To_String (Digest));
      R.Set (Prepared.Data, Prefix & "size", Image (Size));
      R.Set (Prepared.Data, Prefix & "mode", Image (Mode));
   end Capture_Present;

   --  The mode Path has once it is taken in: the work's where the file is new or the work changed its mode, else
   --  the one the project's file has, which taking in leaves (Workspaces.Integrate). The two differ where a
   --  workspace's files have other permissions than the project's, as a private folder's have on Windows.
   procedure Capture_Applied_Mode (Prefix, Path : String) is
      Applied : constant String := Hostkit.Fs.Join (To_String (Source), Path);
      Known : Boolean;
      Mode : Natural;
   begin
      if not Safe_Absolute (Applied) then
         Refuse ("qualified integration's applied file is linked or unsafe", Status);
         return;
      elsif not D.Exists (Applied) then
         R.Set (Prepared.Data, Prefix & "applied_mode", "absent");
         return;
      elsif D.Kind (Applied) /= D.Ordinary_File then
         Refuse ("qualified integration's applied entry is not an ordinary file", Status);
         return;
      end if;
      Mode := Hostkit.Metadata.File_Permission_Bits (Applied, Known);
      if not Known or else Mode >= 8#10000# then
         Refuse ("qualified integration's applied permissions are unavailable", Status);
         return;
      end if;
      if Base /= "" and then R.Get (Prepared.Data, Prefix & "present") = "true" then
         declare
            Base_Known : Boolean;
            Base_Mode : constant Natural :=
              Hostkit.Metadata.File_Permission_Bits (Hostkit.Fs.Join (Base, Path), Base_Known);
         begin
            if not Base_Known or else Base_Mode = Mode then
               R.Set (Prepared.Data, Prefix & "applied_mode", R.Get (Prepared.Data, Prefix & "mode"));
               return;
            end if;
         end;
      end if;
      R.Set (Prepared.Data, Prefix & "applied_mode", Image (Mode));
   end Capture_Applied_Mode;

   procedure Add_File (Line : String) is
      Parts : constant Name_Lists.Vector := Fields (Line);
      Prefix : constant String := "file." & Image (Count + 1) & ".";
   begin
      if not Entry_Valid (Parts) then
         Refuse ("integration journal has an incomplete, unsafe or unbounded file inventory", Status);
         return;
      end if;
      R.Set (Prepared.Data, Prefix & "path", Parts (1));
      declare
         Original : constant String := Hostkit.Fs.Join
           (D.Full_Name (D.Containing_Directory (Stores.Root (Item))), Parts (1));
         Backup : constant String := Hostkit.Fs.Join (Journal_Path & ".before", Parts (1));
      begin
         if not Safe_Absolute (Original) or else not Safe_Absolute (Backup) then
            Refuse ("integration preimage encountered linked original storage", Status);
            return;
         end if;
         if Parts (2) = "absent" and then Parts.Length = 2 then
            Capture_Absent (Prefix, Original, Backup);
         elsif Parts (2) = "present" and then Parts.Length = 3 then
            Capture_Present (Prefix, Original, Backup, Parts (3));
         else
            Refuse ("integration journal uses unsupported original-file metadata", Status);
            return;
         end if;
      end;
      if E.Is_Error (Status) then
         return;
      end if;
      Capture_Applied_Mode (Prefix, Parts (1));
      if E.Is_Error (Status) then
         return;
      end if;
      Count := Count + 1;
      Status := E.Success;
   end Add_File;

   procedure Read_Journal is
      First : Positive;
      Header : Boolean := True;
   begin
      if not Safe_Absolute (Journal_Path) or else not D.Exists (Journal_Path)
        or else D.Kind (Journal_Path) /= D.Ordinary_File or else D.Size (Journal_Path) > Maximum_Record
      then
         Refuse ("qualified integration lacks a complete original native journal", Status);
         return;
      end if;
      Files.Read_Text (Journal_Path, Journal, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      declare
         Text : constant String := To_String (Journal);
      begin
         if Text'Length = 0 or else Text (Text'Last) /= ASCII.LF then
            Refuse ("original integration journal is incomplete", Status);
            return;
         end if;
         First := Text'First;
         for Index in Text'Range loop
            if Text (Index) = ASCII.LF then
               if Header then
                  if Text (First .. Index - 1) /= "task" & ASCII.HT & R.Get (Request, "task") then
                     Refuse ("integration journal belongs to another native task", Status);
                     return;
                  end if;
                  Header := False;
               else
                  Add_File (Text (First .. Index - 1));
                  if E.Is_Error (Status) then
                     return;
                  end if;
               end if;
               First := Index + 1;
            end if;
         end loop;
      end;
      R.Set (Prepared.Data, "file_count", Image (Count));
      R.Set (Prepared.Data, "journal_sha256", GNAT.SHA256.Digest (To_String (Journal)));
   end Read_Journal;

   procedure Prepare_Pending is
      Marker : Unbounded_String;
      Marker_Path : constant String := Pending & "-request";
   begin
      if not Safe_Absolute (Marker_Path) or else not Files.Make_Directory (Home (Item))
        or else not Hostkit.Private_Paths.Ensure_Directory (Home (Item))
      then
         Refuse ("integration preimage ownership marker path is unavailable", Status);
         return;
      end if;
      --  Ownership is durable before the pending directory can exist, so a stop cannot leave an unowned copy.
      if D.Exists (Marker_Path) then
         Files.Read_Text (Marker_Path, Marker, Status);
         if E.Is_Error (Status) then
            return;
         end if;
         if To_String (Marker) /= Request_Text then
            Refuse ("preimage ownership marker belongs to another request", Status);
            return;
         end if;
      else
         Files.Write_Whole (Marker_Path, Request_Text, Status);
         if E.Is_Error (Status) then
            return;
         end if;
      end if;
      if D.Exists (Pending) then
         Files.Remove_Tree (Pending, Status);
         if E.Is_Error (Status) then
            return;
         end if;
      end if;
      if not Files.Make_Directory (Pending & "/files") or else not Hostkit.Private_Paths.Ensure_Directory (Pending) then
         Refuse ("integration preimage storage could not be created", Status);
         return;
      end if;
   end Prepare_Pending;

   procedure Copy_One (Index : Positive) is
      Prefix : constant String := "file." & Image (Index) & ".";
      Path : constant String := R.Get (Prepared.Data, Prefix & "path");
      Target : constant String := Hostkit.Fs.Join (Pending & "/files", Path);
      Parent : Unbounded_String;
   begin
      if R.Get (Prepared.Data, Prefix & "present") /= "true" then
         return;
      end if;
      if not Safe_Absolute (Target) or else not Files.Make_Directory (D.Containing_Directory (Target)) then
         Refuse ("integration preimage file path is unsafe or unavailable", Status);
         return;
      end if;
      D.Copy_File (Hostkit.Fs.Join (Journal_Path & ".before", Path), Target, Form => "preserve=all_attributes");
      if not Hostkit.Metadata.Set_Permissions (Target, Natural'Value (R.Get (Prepared.Data, Prefix & "mode")))
        or else Model_Runner.Durable_Syncs.Sync_File (Target) /= Hostkit.Durability.Synced
      then
         Refuse ("integration preimage bytes or permissions could not be synchronized", Status);
         return;
      end if;
      Parent := To_Unbounded_String (D.Containing_Directory (Target));
      while Length (Parent) >= Pending'Length loop
         if not Folders.Contains (To_String (Parent)) then
            Folders.Append (To_String (Parent));
         end if;
         Parent := To_Unbounded_String (D.Containing_Directory (To_String (Parent)));
      end loop;
   end Copy_One;

   procedure Synchronize_Pending is
      package Sorting is new Name_Lists.Generic_Sorting;
   begin
      if not Folders.Contains (Pending & "/files") then
         Folders.Append (Pending & "/files");
      end if;
      if not Folders.Contains (Pending) then
         Folders.Append (Pending);
      end if;
      Sorting.Sort (Folders);
      for Folder of reverse Folders loop
         if Model_Runner.Durable_Syncs.Sync_Directory (Folder) = Hostkit.Durability.Failed then
            Refuse ("integration preimage directory could not be synchronized", Status);
            return;
         end if;
      end loop;
   end Synchronize_Pending;

   procedure Copy_Originals is
   begin
      if not Safe_Absolute (Home (Item)) or else not Safe_Absolute (Root (Item, Prepared))
        or else not Safe_Absolute (Pending)
      then
         Refuse ("integration preimage publication path is unsafe", Status);
         return;
      end if;
      if D.Exists (Root (Item, Prepared)) then
         if not Hostkit.Private_Paths.Ensure_Directory (Home (Item))
           or else not Hostkit.Private_Paths.Ensure_Directory (Root (Item, Prepared))
         then
            Refuse ("integration originals could not be kept private", Status);
            return;
         end if;
         Verify (Item, Prepared, Status);
         if E.Is_Ok (Status) then
            --  A previous stop may have followed rename and preceded synchronization of its parent.
            Synchronize_Publication (Item, Status);
         end if;
         return;
      end if;
      Prepare_Pending;
      if E.Is_Error (Status) then
         return;
      end if;
      for Index in 1 .. Count loop
         Copy_One (Index);
         if E.Is_Error (Status) then
            return;
         end if;
      end loop;
      Synchronize_Pending;
      if E.Is_Error (Status) then
         return;
      end if;
      D.Rename (Pending, Root (Item, Prepared));
      Synchronize_Publication (Item, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Verify (Item, Prepared, Status);
   end Copy_Originals;
begin
   Value := (others => <>);
   if not Has_Writable_Request then
      Status := E.Make (E.Framework_Integration_Refused);
      return;
   end if;
   R.Parse (Request_Text, "authorized integration request", Request, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   Qualified_Integration.Check (Item, Workspace, Granted, Source, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   Prepared.Data := R.Create (Schema, 1, R.Get (Request, "integration_operation"), 1);
   R.Set (Prepared.Data, "request", Request_Text);
   R.Set (Prepared.Data, "request_sha256", Request_Digest);
   R.Set (Prepared.Data, "workspace", Workspace);
   Read_Journal;
   if E.Is_Error (Status) then
      return;
   end if;
   if Encoded (Prepared)'Length > Maximum_Record then
      Refuse ("integration preimage manifest exceeds its complete-evidence bound", Status);
      return;
   end if;
   Read (Item, R.Get (Request, "integration_operation"), Existing, Status);
   if E.Is_Ok (Status) then
      if Encoded (Existing) /= Encoded (Prepared) then
         Refuse ("integration operation already has different immutable preimages", Status);
         return;
      end if;
      Value := Existing;
      return;
   elsif Status.Code /= E.Framework_Not_Found then
      return;
   end if;
   Copy_Originals;
   if E.Is_Error (Status) then
      return;
   end if;
   Qualified_Integration.Check (Item, Workspace, Granted, Source, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   Receipt := (Kind => Results.Analysis, Producer => To_Unbounded_String (Producer),
               Summary => To_Unbounded_String (R.Get (Request, "integration_operation")),
               Payload => To_Unbounded_String (Encoded (Prepared)),
               Provenance => To_Unbounded_String (Identity (Prepared)),
               others => <>);
   Results.Add (Item, Change, Receipt, Status);
   if E.Is_Ok (Status) then
      Value := Prepared;
   end if;
exception
   when Constraint_Error | D.Name_Error | D.Use_Error | Ada.IO_Exceptions.Device_Error =>
      Value := (others => <>);
      Refuse ("integration original bytes could not be retained completely", Status);
end Capture;
