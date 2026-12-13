with Ada.Containers;
with Ada.Strings.Unbounded;
with Ada.Directories;
with Ada.Strings.Fixed;
with GNAT.SHA256;
with Hostkit.Fs;
with Hostkit.Metadata;
with Hostkit.Durability;
with Model_Runner.Durable_Syncs;
with Model_Runner.Framework.Candidates;
with Model_Runner.Framework.Files;
with Model_Runner.Framework.Results;

package body Model_Runner.Framework.Integration_Preimages is
   use Ada.Strings.Unbounded;
   use type Ada.Directories.File_Kind;
   use type Ada.Containers.Count_Type;
   use type Results.Result_Kind;
   use type Hostkit.Durability.Outcome;
   package E renames Model_Runner.Errors;
   package R renames Records;
   package D renames Ada.Directories;
   Schema : constant String := "model_runner.integration-preimage";
   Producer : constant String := "model_runner.qualified-recovery/1/preimage";
   Maximum_Files : constant := 10_000;
   Maximum_Bytes : constant := 1024 * 1024 * 1024;
   Maximum_Record : constant := 4 * 1024 * 1024;

   procedure Refuse (Detail : String; Status : out E.Error_Info) is
   begin
      Status := E.Make (E.Framework_Integrity_Failed);
      E.Add_Text (Status, "detail", Detail);
   end Refuse;

   function Image (Value : Natural) return String
   is (Ada.Strings.Fixed.Trim (Value'Image, Ada.Strings.Both));

   function SHA256 (Text : String) return Boolean
   is (Text'Length = 64 and then (for all Byte of Text => Byte in '0' .. '9' | 'a' .. 'f'));

   function Safe_Absolute (Path : String) return Boolean is
   begin
      if Path'Length < 2 or else Path (Path'First) /= '/' or else D.Full_Name (Path) /= Path then
         return False;
      end if;
      for Index in Path'Range loop
         if (Index = Path'Last or else Path (Index + 1) = '/')
           and then Hostkit.Fs.Is_Link (Path (Path'First .. Index))
         then
            return False;
         end if;
      end loop;
      return True;
   end Safe_Absolute;

   function Encoded (Value : Descriptor) return String
   is (if R.Schema_Id (Value.Data) = "" then "" else R.Serialize (Value.Data));

   function Identity (Value : Descriptor) return String
   is (if Encoded (Value) = "" then "" else GNAT.SHA256.Digest (Encoded (Value)));

   function Home (Item : Stores.Store) return String
   is (Hostkit.Fs.Join (D.Full_Name (Stores.Root (Item)), "runtime/qualified-preimages"));

   function Root (Item : Stores.Store; Value : Descriptor) return String
   is (Hostkit.Fs.Join (Home (Item), R.Get (Value.Data, "request_sha256")));

   function Source_Root (Item : Stores.Store; Value : Descriptor) return String is
      Request : R.Item;
      Status : E.Error_Info;
   begin
      if not Stores.Is_Open (Item) or else Identity (Value) = "" then
         return "";
      end if;
      R.Parse (R.Get (Value.Data, "request"), "original qualified request", Request, Status);
      if E.Is_Error (Status) or else R.Get (Request, "project") /= Stores.Project_Id (Item)
        or else R.Get (Request, "project_directory") /= D.Full_Name (D.Containing_Directory (Stores.Root (Item)))
      then
         return "";
      end if;
      return Hostkit.Fs.Join (Root (Item, Value), "files");
   end Source_Root;

   procedure Synchronize_Publication (Item : Stores.Store; Status : out E.Error_Info) is
   begin
      if not Safe_Absolute (Home (Item))
        or else Model_Runner.Durable_Syncs.Sync_Directory (Home (Item)) /= Hostkit.Durability.Synced
        or else Model_Runner.Durable_Syncs.Sync_Directory (D.Containing_Directory (Home (Item)))
                  /= Hostkit.Durability.Synced
      then
         Refuse ("integration preimage publication could not be durably synchronized", Status);
      else
         Status := E.Success;
      end if;
   end Synchronize_Publication;

   function Headers_Valid (Value : R.Item; Operation : String; Count : Natural) return Boolean
   is (R.Entity_Id (Value) = Operation and then R.Revision (Value) = 1
       and then Count <= Maximum_Files and then R.Get (Value, "file_count") = Image (Count)
       and then R.Field_Count (Value) = 5 + 6 * Count
       and then SHA256 (R.Get (Value, "request_sha256")) and then SHA256 (R.Get (Value, "journal_sha256")));

   function Binding_Matches (Item : Stores.Store; Request, Snapshot : R.Item; Operation : String) return Boolean
   is (R.Schema_Id (Request) = "model_runner.qualified-integration-request"
       and then R.Schema_Version (Request) = 1 and then R.Revision (Request) = 1
       and then R.Field_Count (Request) = 21 and then R.Entity_Id (Request) = Operation
       and then R.Get (Request, "integration_operation") = Operation
       and then R.Get (Request, "project") = Stores.Project_Id (Item)
       and then R.Get (Request, "project_directory") = D.Full_Name (D.Containing_Directory (Stores.Root (Item)))
       and then R.Get (Request, "workspace") = R.Get (Snapshot, "workspace")
       and then Candidates.Safe_Path (R.Get (Snapshot, "workspace")));

   procedure Decode
     (Item : Stores.Store; Payload, Operation : String; Value : out Descriptor; Status : out E.Error_Info)
   is
      Request : R.Item;
      Count : Natural;
      Parsed : Descriptor;
   begin
      Value := (others => <>);
      if Payload'Length not in 1 .. Maximum_Record then
         Refuse ("integration preimage descriptor exceeds its complete-evidence bound", Status);
         return;
      end if;
      R.Parse (Payload, "qualified integration preimage", Parsed.Data, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      if R.Schema_Id (Parsed.Data) /= Schema or else R.Schema_Version (Parsed.Data) /= 1 then
         Status := E.Make (E.Framework_Format_Unsupported);
         return;
      end if;
      Count := Natural'Value (R.Get (Parsed.Data, "file_count"));
      if not Headers_Valid (Parsed.Data, Operation, Count) then
         Refuse ("integration preimage headers are incomplete or inconsistent", Status);
         return;
      end if;
      R.Parse (R.Get (Parsed.Data, "request"), "original qualified request", Request, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      if not Binding_Matches (Item, Request, Parsed.Data, Operation) then
         Refuse ("integration preimage substitutes its original native binding", Status);
         return;
      end if;
      Value := Parsed;
      Status := E.Success;
   exception
      when Constraint_Error =>
         Refuse ("integration preimage fields are malformed", Status);
   end Decode;

   function Storage_Valid (Item : Stores.Store; Value : Descriptor) return Boolean
   is (Safe_Absolute (Root (Item, Value)) and then D.Exists (Root (Item, Value))
       and then D.Kind (Root (Item, Value)) = D.Directory
       and then D.Exists (Root (Item, Value) & "/files")
       and then D.Kind (Root (Item, Value) & "/files") = D.Directory);

   function Absence_Valid (Data : R.Item; Prefix, Saved : String) return Boolean
   is (R.Get (Data, Prefix & "sha256") = "" and then R.Get (Data, Prefix & "size") = "0"
       and then R.Get (Data, Prefix & "mode") = "" and then not D.Exists (Saved));

   function Applied_Mode_Valid (Raw : String) return Boolean is
      Mode : Natural;
   begin
      if Raw = "absent" then
         return True;
      end if;
      Mode := Natural'Value (Raw);
      return Mode < 8#10000# and then Image (Mode) = Raw;
   exception
      when Constraint_Error =>
         return False;
   end Applied_Mode_Valid;

   procedure Check_Stored_File
     (Data : R.Item; Prefix, Saved : String; Total : in out Natural; Status : out E.Error_Info)
   is
      Digest : Unbounded_String;
      Size, Executable, Mode : Natural;
      Known : Boolean;
   begin
      Candidates.File_Hash (Saved, Digest, Size, Executable, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Mode := Hostkit.Metadata.File_Permission_Bits (Saved, Known);
      if not Known or else To_String (Digest) /= R.Get (Data, Prefix & "sha256")
        or else Image (Size) /= R.Get (Data, Prefix & "size")
        or else Image (Mode) /= R.Get (Data, Prefix & "mode") or else Size > Maximum_Bytes - Total
      then
         Refuse ("integration preimage bytes, permissions or complete size differ", Status);
         return;
      end if;
      Total := Total + Size;
   end Check_Stored_File;

   procedure Verify (Item : Stores.Store; Value : Descriptor; Status : out E.Error_Info) is
      Count : constant Natural := Natural'Value (R.Get (Value.Data, "file_count"));
      Request : R.Item;
      Previous : Unbounded_String;
      Total : Natural := 0;
      Journal : Unbounded_String;
   begin
      R.Parse (R.Get (Value.Data, "request"), "original qualified request", Request, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Journal := To_Unbounded_String ("task" & ASCII.HT & R.Get (Request, "task") & ASCII.LF);
      if not Storage_Valid (Item, Value) then
         Refuse ("integration preimage storage is linked or unsafe", Status);
         return;
      end if;
      for Index in 1 .. Count loop
         declare
            Prefix : constant String := "file." & Image (Index) & ".";
            Path : constant String := R.Get (Value.Data, Prefix & "path");
            Saved : constant String := Hostkit.Fs.Join (Root (Item, Value) & "/files", Path);
            Present : constant String := R.Get (Value.Data, Prefix & "present");
         begin
            if not Candidates.Safe_Path (Path) or else (Length (Previous) > 0 and then To_String (Previous) >= Path)
              or else Present not in "true" | "false" or else not Safe_Absolute (Saved)
              or else not Applied_Mode_Valid (R.Get (Value.Data, Prefix & "applied_mode"))
            then
               Refuse ("integration preimage has an invalid or incomplete file inventory", Status);
               return;
            end if;
            Previous := To_Unbounded_String (Path);
            if Present = "false" then
               if not Absence_Valid (Value.Data, Prefix, Saved) then
                  Refuse ("integration preimage substitutes an original absence", Status);
                  return;
               end if;
               Append (Journal, Path & ASCII.HT & "absent" & ASCII.LF);
            else
               Check_Stored_File (Value.Data, Prefix, Saved, Total, Status);
               if E.Is_Error (Status) then
                  return;
               end if;
               Append (Journal, Path & ASCII.HT & "present" & ASCII.HT
                       & R.Get (Value.Data, Prefix & "mode") & ASCII.LF);
            end if;
         end;
      end loop;
      if GNAT.SHA256.Digest (To_String (Journal)) /= R.Get (Value.Data, "journal_sha256") then
         Refuse ("integration preimage omits or changes an original journal member", Status);
      else
         Status := E.Success;
      end if;
   exception
      when Constraint_Error | D.Name_Error | D.Use_Error =>
         Refuse ("integration preimage cannot be verified completely", Status);
   end Verify;

   procedure Read
     (Item : Stores.Store; Integration_Operation : String; Value : out Descriptor; Status : out E.Error_Info)
   is
      Names : Name_Lists.Vector;
      Receipt : Results.Result;
      Parsed : Descriptor;
      Found : Boolean := False;
   begin
      Value := (others => <>);
      if not Stores.Is_Open (Item) then
         Status := E.Make (E.Framework_Not_Initialized);
         return;
      end if;
      Names := Stores.Names (Item, Results_Area);
      if Names.Length > 100_000 then
         Refuse ("integration preimage receipt inventory exceeds its bound", Status);
         return;
      end if;
      for Name of Names loop
         Results.Read (Item, Name, Receipt, Status, With_Payload => False);
         if E.Is_Error (Status) then
            return;
         end if;
         if To_String (Receipt.Summary) = Integration_Operation
           and then Ada.Strings.Fixed.Index (To_String (Receipt.Producer), "model_runner.qualified-recovery/") = 1
         then
            if To_String (Receipt.Producer) /= Producer or else Receipt.Kind /= Results.Analysis or else Found then
               Refuse ("integration preimage receipt is unsupported or ambiguous", Status);
               return;
            end if;
            Results.Read (Item, Name, Receipt, Status);
            if E.Is_Error (Status) then
               return;
            end if;
            Decode (Item, To_String (Receipt.Payload), Integration_Operation, Parsed, Status);
            if E.Is_Error (Status) then
               return;
            end if;
            if To_String (Receipt.Provenance) /= Identity (Parsed) then
               Refuse ("integration preimage receipt does not bind its complete descriptor", Status);
               return;
            end if;
            Found := True;
         end if;
      end loop;
      if not Found then
         Status := E.Make (E.Framework_Not_Found);
         return;
      end if;
      Verify (Item, Parsed, Status);
      if E.Is_Ok (Status) then
         Value := Parsed;
      end if;
   end Read;

   procedure Capture
     (Item : Stores.Store; Change : in out Stores.Transaction;
      Granted : Qualified_Integration.Permit; Value : out Descriptor; Status : out E.Error_Info) is separate;
end Model_Runner.Framework.Integration_Preimages;
