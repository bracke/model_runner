with Ada.Containers;
with Ada.Directories;
with Ada.Exceptions;
with Ada.Streams.Stream_IO;
with Ada.Strings.Fixed;
with Ada.IO_Exceptions;
with GNAT.SHA256;
with Interfaces;

with Hostkit.Durability;
with Hostkit.Directory_Listing;
with Hostkit.Fs;
with Hostkit.Metadata;
with Model_Runner.Framework.Agents;
with Model_Runner.Framework.Configurations;
with Model_Runner.Framework.Files;
with Model_Runner.Framework.Results;
with Model_Runner.Framework.Repository;
with Model_Runner.Framework.Schemas;
with Model_Runner.Framework.Tasks;
with Model_Runner.Framework.Workspaces;
with Model_Runner.Durable_Syncs;
with Model_Runner.Text;
with Model_Runner.UTF8;

package body Model_Runner.Framework.Candidates is
   use Ada.Strings.Unbounded;
   use type Ada.Directories.File_Kind;
   use type Ada.Containers.Count_Type;
   use type Ada.Streams.Stream_Element_Offset;
   use type Ada.Streams.Stream_IO.Count;
   use type Name_Lists.Vector;
   use type Hostkit.Durability.Outcome;
   use type Hostkit.Metadata.Entry_Revision;
   use type Hostkit.Metadata.Entry_Identity;
   use type Interfaces.Unsigned_64;
   use type Results.Result_Kind;

   package E renames Model_Runner.Errors;
   package D renames Ada.Directories;
   package R renames Records;
   package S renames Stores;
   package IO renames Ada.Streams.Stream_IO;

   Schema : constant String := "model_runner.candidate-export";
   Producer : constant String := "model_runner.candidate-export/1/";
   Selection : constant String := "native-repository-default-v1";
   Max_Files : constant := 10_000;
   Max_File_Bytes : constant := 256 * 1024 * 1024;
   Max_Total_Bytes : constant := 1024 * 1024 * 1024;
   Max_Descriptor_Bytes : constant := 4 * 1024 * 1024;

   type Actions is array (Checkpoint) of Checkpoint_Action;
   protected Hooks is
      procedure Arm (Where : Checkpoint; Doing : not null Checkpoint_Action);
      procedure Disarm (Where : Checkpoint);
      procedure Take (Where : Checkpoint; Doing : out Checkpoint_Action);
   private
      Pending : Actions := [others => null];
   end Hooks;

   protected body Hooks is
      procedure Arm (Where : Checkpoint; Doing : not null Checkpoint_Action) is
      begin
         Pending (Where) := Doing;
      end Arm;
      procedure Disarm (Where : Checkpoint) is
      begin
         Pending (Where) := null;
      end Disarm;
      procedure Take (Where : Checkpoint; Doing : out Checkpoint_Action) is
      begin
         Doing := Pending (Where);
         Pending (Where) := null;
      end Take;
   end Hooks;

   procedure Arm_Checkpoint (Where : Checkpoint; Doing : not null Checkpoint_Action) is
   begin
      Hooks.Arm (Where, Doing);
   end Arm_Checkpoint;

   procedure Disarm_Checkpoint (Where : Checkpoint) is
   begin
      Hooks.Disarm (Where);
   end Disarm_Checkpoint;

   procedure Reached (Where : Checkpoint) is
      Doing : Checkpoint_Action;
   begin
      Hooks.Take (Where, Doing);
      if Doing /= null then
         Doing.all;
      end if;
   end Reached;

   function Image (N : Natural) return String
   is (Ada.Strings.Fixed.Trim (Natural'Image (N), Ada.Strings.Both));

   procedure Refuse (Detail : String; Status : out E.Error_Info) is
   begin
      Status := E.Make (E.Framework_Integrity_Failed);
      E.Add_Text (Status, "detail", Detail);
   end Refuse;

   function Is_SHA256 (Text : String) return Boolean
   is (Text'Length = 64 and then (for all C of Text => C in '0' .. '9' | 'a' .. 'f'));

   procedure Check_Native_Record
     (Value : R.Item; Expected_Schema, Expected_Id : String; Status : out E.Error_Info)
   is
   begin
      if R.Schema_Id (Value) /= Expected_Schema or else R.Schema_Version (Value) /= 1 then
         Status := E.Make (E.Framework_Format_Unsupported);
         E.Add_Text (Status, "path", Expected_Schema);
         E.Add_Text (Status, "detail", "candidate evidence uses an unsupported native record contract");
      elsif R.Entity_Id (Value) /= Expected_Id then
         Refuse ("candidate evidence has a mismatched native record identity", Status);
      else
         Status := E.Success;
      end if;
   end Check_Native_Record;

   procedure Frame (Hash : in out GNAT.SHA256.Context; Text : String) is
      Size : Interfaces.Unsigned_64 := Interfaces.Unsigned_64 (Text'Length);
      Header : Ada.Streams.Stream_Element_Array (1 .. 8);
   begin
      for I in reverse Header'Range loop
         Header (I) := Ada.Streams.Stream_Element (Size mod 256);
         Size := Size / 256;
      end loop;
      GNAT.SHA256.Update (Hash, Header);
      GNAT.SHA256.Update (Hash, Text);
   end Frame;

   function Hash_Of (Domain, Text : String) return String is
      Hash : GNAT.SHA256.Context := GNAT.SHA256.Initial_Context;
   begin
      Frame (Hash, Domain);
      Frame (Hash, Text);
      return GNAT.SHA256.Digest (Hash);
   end Hash_Of;

   function Identity (Value : Descriptor) return String
   is (R.Get (Value.Record_Value, "id"));

   function Encoded (Value : Descriptor) return String
   is (if Identity (Value) = "" then "" else R.Serialize (Value.Record_Value));

   function Execution_Of (Value : Descriptor) return Execution is
     (Project_Id    => To_Unbounded_String (R.Get (Value.Record_Value, "project")),
      Task_Id       => To_Unbounded_String (R.Get (Value.Record_Value, "task")),
      Generation    => To_Unbounded_String (R.Get (Value.Record_Value, "generation")),
      Workspace_Id  => To_Unbounded_String (R.Get (Value.Record_Value, "workspace")),
      Invocation_Id => To_Unbounded_String (R.Get (Value.Record_Value, "invocation")));

   function Home (Item : S.Store) return String
   is (Hostkit.Fs.Join (D.Full_Name (S.Root (Item)), "runtime/candidates"));

   function Source_Root (Item : S.Store; Value : Descriptor) return String
   is (if not S.Is_Open (Item) or else not Is_SHA256 (Identity (Value))
         or else R.Get (Value.Record_Value, "project") /= S.Project_Id (Item)
       then ""
       else Hostkit.Fs.Join (Hostkit.Fs.Join (Home (Item), Identity (Value)), "tree"));

   function JSON (Item : S.Store; Value : Descriptor) return String is
      function Q (Text : String) return String renames Model_Runner.Text.JSON_Quoted;
      Text : Unbounded_String := To_Unbounded_String
        ("{""schema_version"":1,""kind"":""candidate-export"",""contract"":""native-candidate-v1"","
         & """source_root"":" & Q (Source_Root (Item, Value)) & ",""metadata"":{");
      First : Boolean := True;
   begin
      if Source_Root (Item, Value) = "" then
         return "null";
      end if;
      for I in 1 .. R.Field_Count (Value.Record_Value) loop
         declare
            Name : constant String := R.Field_Name (Value.Record_Value, I);
         begin
            if Name'Length < 5 or else Name (Name'First .. Name'First + 4) /= "file." then
               Append (Text, (if First then "" else ",") & Q (Name) & ":" & Q (R.Field_Value (Value.Record_Value, I)));
               First := False;
            end if;
         end;
      end loop;
      Append (Text, "},""files"":[");
      for I in 1 .. Natural'Value (R.Get (Value.Record_Value, "file_count")) loop
         declare
            Prefix : constant String := "file." & Image (I) & ".";
         begin
            Append
              (Text, (if I = 1 then "" else ",") & "{""path"":" & Q (R.Get (Value.Record_Value, Prefix & "path"))
               & ",""sha256"":" & Q (R.Get (Value.Record_Value, Prefix & "sha256"))
               & ",""size"":" & R.Get (Value.Record_Value, Prefix & "size")
               & ",""executable"":" & R.Get (Value.Record_Value, Prefix & "executable") & "}");
         end;
      end loop;
      Append (Text, "]}");
      return To_String (Text);
   end JSON;

   --  Refuse links at every path component, including the root and its parents.
   function Safe_Root (Path : String) return Boolean is
   begin
      if Path'Length < 2 or else Path (Path'First) /= '/' then
         return False;
      end if;
      for I in Path'Range loop
         if (I = Path'Last or else Path (I + 1) = '/')
           and then Hostkit.Fs.Is_Link (Path (Path'First .. I))
         then
            return False;
         end if;
      end loop;
      return True;
   end Safe_Root;

   function Safe_Path (Path : String) return Boolean is
   begin
      if Path'Length = 0 or else Path'Length > 4096
        or else Path (Path'First) = '/' or else Path (Path'Last) = '/'
        or else not Model_Runner.UTF8.Is_Valid (Path)
      then
         return False;
      end if;
      for C of Path loop
         if C < ' ' or else C = ASCII.DEL or else C = '\' then
            return False;
         end if;
      end loop;
      return Ada.Strings.Fixed.Index ("/" & Path & "/", "/../") = 0
        and then Ada.Strings.Fixed.Index ("/" & Path & "/", "/./") = 0
        and then Ada.Strings.Fixed.Index (Path, "//") = 0;
   end Safe_Path;

   procedure File_Hash
     (Path : String; Digest : out Unbounded_String; Bytes, Executable : out Natural;
      Status : out E.Error_Info)
   is
      Input : IO.File_Type;
      Buffer : Ada.Streams.Stream_Element_Array (1 .. 32_768);
      Last : Ada.Streams.Stream_Element_Offset;
      Hash : GNAT.SHA256.Context := GNAT.SHA256.Initial_Context;
      Before : constant Hostkit.Metadata.Entry_Revision := Hostkit.Metadata.Entry_Revision_Of (Path);
      Identity_Before : constant Hostkit.Metadata.Entry_Identity := Hostkit.Metadata.Entry_Identity_Of (Path);
   begin
      Digest := Null_Unbounded_String;
      Bytes := 0;
      Executable := 0;
      if not Safe_Root (Path) or else not Before.Available or else not Identity_Before.Available
        or else D.Kind (Path) /= D.Ordinary_File
      then
         Refuse ("candidate file is unreadable, linked or not ordinary: " & Path, Status);
         return;
      end if;
      IO.Open (Input, IO.In_File, Path);
      if IO.Size (Input) > Max_File_Bytes then
         IO.Close (Input);
         Refuse ("candidate file exceeds the bounded export limit: " & Path, Status);
         return;
      end if;
      while not IO.End_Of_File (Input) loop
         IO.Read (Input, Buffer, Last);
         if Bytes > Max_File_Bytes - Natural (Last) then
            IO.Close (Input);
            Refuse ("candidate file grew past the export limit: " & Path, Status);
            return;
         end if;
         Bytes := Bytes + Natural (Last);
         GNAT.SHA256.Update (Hash, Buffer (1 .. Last));
      end loop;
      IO.Close (Input);
      if not Safe_Root (Path)
        or else Before /= Hostkit.Metadata.Entry_Revision_Of (Path)
        or else Identity_Before /= Hostkit.Metadata.Entry_Identity_Of (Path)
      then
         Refuse ("candidate file changed while being hashed: " & Path, Status);
         return;
      end if;
      Executable := Natural (Before.Mode) mod 512;
      Executable := Natural (Interfaces.Unsigned_64 (Executable) and 8#111#);
      Digest := To_Unbounded_String (GNAT.SHA256.Digest (Hash));
      Status := E.Success;
   exception
      when Failure : others =>  --  AQ: audited exception boundary
         --  Every stream/metadata failure closes the handle and returns an
         --  explicit integrity failure; no partial digest can escape.
         if IO.Is_Open (Input) then
            IO.Close (Input);
         end if;
         Refuse ("cannot hash candidate file: " & Path & ": "
                 & Ada.Exceptions.Exception_Name (Failure), Status);
   end File_Hash;

   --  The native default selection includes hidden authored files. Every
   --  selected entry must be ordinary and readable; links are never omitted
   --  silently. Empty directories are not source evidence.
   procedure Inventory (Root : String; Value : out R.Item; Status : out E.Error_Info) is
      Paths : Name_Lists.Vector;
      package Sorting is new Name_Lists.Generic_Sorting;
      Total : Natural := 0;
      Visited : Natural := 0;
      Roots : constant Repository.Roots := Repository.Default_Roots;

      procedure Walk (Relative : String; Depth : Natural) is
         Entries : Hostkit.Directory_Listing.Entry_Vectors.Vector;
         Folder : constant String := (if Relative = "" then Root else Hostkit.Fs.Join (Root, Relative));
      begin
         if Depth > 64 or else not Safe_Root (Folder) then
            Refuse ("candidate tree exceeds bounds or contains a linked directory", Status);
            return;
         end if;
         --  Ada.Directories omits dangling links on some hosts. The native
         --  no-follow listing includes them, so none can disappear from evidence.
         if not Hostkit.Directory_Listing.List (Folder, Entries) then
            Refuse ("candidate directory cannot be listed whole: " & Folder, Status);
            return;
         elsif Entries.Length > Ada.Containers.Count_Type (100_000 - Visited) then
            Refuse ("candidate tree exceeds the directory-entry bound", Status);
            return;
         end if;
         Visited := Visited + Natural (Entries.Length);
         for Entry_Value of Entries loop
            declare
               Name : constant String := Entry_Value.Name;
               Path : constant String := (if Relative = "" then Name else Relative & "/" & Name);
               Full : constant String := Hostkit.Fs.Join (Root, Path);
            begin
               if not Repository.Excluded (Name, Path, Roots) then
                  if not Safe_Path (Path) or else not Safe_Root (Full) then
                     Refuse ("candidate entry has an unsafe or linked path: " & Path, Status);
                  elsif D.Kind (Full) = D.Directory then
                     Walk (Path, Depth + 1);
                  elsif D.Kind (Full) /= D.Ordinary_File or else Paths.Length >= Max_Files then
                     Refuse ("candidate has a special file or too many files: " & Path, Status);
                  else
                     Paths.Append (Path);
                  end if;
               end if;
            end;
            exit when E.Is_Error (Status);
         end loop;
      end Walk;
   begin
      Value := R.Create ("model_runner.candidate-files", 1, "files", 1);
      Status := E.Success;
      Walk ("", 0);
      if E.Is_Error (Status) then
         return;
      end if;
      Sorting.Sort (Paths);
      R.Set (Value, "file_count", Image (Natural (Paths.Length)));
      for I in 1 .. Natural (Paths.Length) loop
         declare
            Digest : Unbounded_String;
            Bytes, Executable : Natural;
            Prefix : constant String := "file." & Image (I) & ".";
         begin
            File_Hash (Hostkit.Fs.Join (Root, Paths (I)), Digest, Bytes, Executable, Status);
            if E.Is_Error (Status) then
               return;
            elsif Total > Max_Total_Bytes - Bytes then
               Refuse ("candidate tree exceeds the total byte limit", Status);
               return;
            end if;
            Total := Total + Bytes;
            R.Set (Value, Prefix & "path", Paths (I));
            R.Set (Value, Prefix & "sha256", To_String (Digest));
            R.Set (Value, Prefix & "size", Image (Bytes));
            R.Set (Value, Prefix & "executable", Image (Executable));
         end;
      end loop;
   exception
      when Failure : others =>  --  AQ: audited exception boundary
         --  A directory walk is evidence only when complete. Normalize any
         --  filesystem exception as failure, never an abbreviated manifest.
         Refuse ("cannot inventory the whole candidate: " & Ada.Exceptions.Exception_Name (Failure), Status);
   end Inventory;

   procedure Inspect_Source (Root : String; Value : out Source_Inventory; Status : out E.Error_Info) is
      Files : R.Item;
      Absolute : constant String :=
        (if Root'Length > 0 and then Root (Root'First) = '/' then Root
         else Hostkit.Fs.Join (D.Current_Directory, Root));
   begin
      Value := (others => <>);
      if Root = "" then
         Refuse ("candidate source directory is absent", Status);
         return;
      end if;
      Inventory (Absolute, Files, Status);
      if E.Is_Ok (Status) then
         Value :=
           (Files => Files,
            Digest => To_Unbounded_String (Hash_Of ("native-candidate-source-inventory-v1", R.Serialize (Files))));
      end if;
   exception
      when Ada.IO_Exceptions.Name_Error | Ada.IO_Exceptions.Use_Error
        | Ada.IO_Exceptions.Device_Error | Ada.IO_Exceptions.Status_Error =>
         Value := (others => <>);
         Refuse ("candidate source could not be inventoried whole", Status);
   end Inspect_Source;

   procedure Source_Digest (Root : String; Digest : out Unbounded_String; Status : out E.Error_Info) is
      Value : Source_Inventory;
   begin
      Inspect_Source (Root, Value, Status);
      Digest := Value.Digest;
   end Source_Digest;

   function Inventory_Of (Value : Descriptor) return Source_Inventory is
      Files : R.Item := R.Create ("model_runner.candidate-files", 1, "files", 1);
      type Suffixes is array (Positive range <>) of Unbounded_String;
   begin
      if Identity (Value) = "" then
         return (others => <>);
      end if;
      R.Set (Files, "file_count", R.Get (Value.Record_Value, "file_count"));
      for I in 1 .. Natural'Value (R.Get (Files, "file_count")) loop
         for Suffix of Suffixes'[To_Unbounded_String ("path"), To_Unbounded_String ("sha256"),
                                To_Unbounded_String ("size"), To_Unbounded_String ("executable")]
         loop
            declare
               Key : constant String := "file." & Image (I) & "." & To_String (Suffix);
            begin
               R.Set (Files, Key, R.Get (Value.Record_Value, Key));
            end;
         end loop;
      end loop;
      return (Files => Files,
              Digest => To_Unbounded_String (Hash_Of ("native-candidate-source-inventory-v1", R.Serialize (Files))));
   end Inventory_Of;

   function Source_Digest (Value : Source_Inventory) return String is (To_String (Value.Digest));

   function File_Count (Value : Source_Inventory) return Natural is
     (if Length (Value.Digest) = 0 then 0 else Natural'Value (R.Get (Value.Files, "file_count")));

   procedure File_At
     (Value : Source_Inventory; Index : Natural; Entry_Value : out Source_File; Status : out E.Error_Info)
   is
      Prefix : constant String := "file." & Image (Index) & ".";
   begin
      Entry_Value := (others => <>);
      if Index = 0 or else Index > File_Count (Value) then
         Refuse ("native source inventory entry is absent or out of range", Status);
         return;
      end if;
      Entry_Value :=
        (Path => To_Unbounded_String (R.Get (Value.Files, Prefix & "path")),
         SHA256 => To_Unbounded_String (R.Get (Value.Files, Prefix & "sha256")),
         Bytes => Natural'Value (R.Get (Value.Files, Prefix & "size")),
         Executable => Natural'Value (R.Get (Value.Files, Prefix & "executable")));
      Status := E.Success;
   end File_At;

   function Is_Current (Root : String; Value : Source_Inventory) return Boolean is
      Current : Source_Inventory;
      Status : E.Error_Info;
   begin
      if Length (Value.Digest) = 0 then
         return False;
      end if;
      Inspect_Source (Root, Current, Status);
      return E.Is_Ok (Status) and then Current.Digest = Value.Digest;
   end Is_Current;

   function Execution_Mismatch
     (Expected : Execution; Held : Workspaces.Workspace; Agent : Agents.Agent;
      Agent_Record, Call : R.Item) return Boolean
   is
     (Held.Task_Id /= Expected.Task_Id or else Held.Generation /= Expected.Generation
      or else To_String (Held.Status) not in "active" | "integrated" | "abandoned" or else Length (Held.Base) = 0
      or else Agent.Task_Id /= Expected.Task_Id or else Agent.Generation /= Expected.Generation
      or else Agent.Workspace /= Expected.Workspace_Id
      or else R.Get (Agent_Record, "invocation") /= To_String (Expected.Invocation_Id)
      or else To_String (Agent.Status) /= "completed"
      or else R.Get (Call, "agent") /= To_String (Held.Agent)
      or else R.Get (Call, "task") /= To_String (Expected.Task_Id)
      or else R.Get (Call, "generation") /= To_String (Expected.Generation)
      or else R.Get (Call, "state") /= "completed"
      or else not S.Is_Name (R.Get (Call, "context_manifest")));

   procedure Native_Binding
     (Item : S.Store; Expected : Execution; Value : out R.Item; Tree : out Unbounded_String;
      Status : out E.Error_Info; For_Export : Boolean := True) is separate;

   function With_Files (Binding, File_List : R.Item) return Descriptor is
      Value : R.Item := R.Create (Schema, 1, "candidate", 1);
   begin
      for I in 1 .. R.Field_Count (Binding) loop
         R.Set (Value, R.Field_Name (Binding, I), R.Field_Value (Binding, I));
      end loop;
      for I in 1 .. R.Field_Count (File_List) loop
         R.Set (Value, R.Field_Name (File_List, I), R.Field_Value (File_List, I));
      end loop;
      R.Set (Value, "binding_sha256", Hash_Of ("native-candidate-binding-v1", R.Serialize (Binding)));
      R.Set (Value, "id", Hash_Of ("native-candidate-export-v1", R.Serialize (Value)));
      return (Record_Value => Value);
   end With_Files;

   procedure Validate_Active (Item : S.Store; Value : Descriptor; Status : out E.Error_Info) is
      Binding, File_List : R.Item;
      Tree : Unbounded_String;
   begin
      Native_Binding (Item, Execution_Of (Value), Binding, Tree, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Inventory (To_String (Tree), File_List, Status);
      if E.Is_Ok (Status) and then Encoded (With_Files (Binding, File_List)) /= Encoded (Value) then
         Refuse ("active native execution differs from the sealed candidate", Status);
      end if;
   end Validate_Active;

   procedure Decode (Text : String; Value : out Descriptor; Status : out E.Error_Info) is separate;

   procedure Journal
     (Item : in out S.Store; Stage : String; Value : Descriptor; Status : out E.Error_Info)
   is
      Change : S.Transaction;
      Receipt : Results.Result :=
        (Kind => Results.Analysis,
         Producer => To_Unbounded_String (Producer & Stage),
         Summary => To_Unbounded_String (Identity (Value)),
         Payload => To_Unbounded_String (Encoded (Value)),
         Provenance => To_Unbounded_String (R.Get (Value.Record_Value, "binding_sha256")),
         others => <>);
   begin
      Results.Add (Item, Change, Receipt, Status);
      if E.Is_Ok (Status) then
         S.Commit (Item, Change, Status);
      end if;
   end Journal;

   function Refers_To (Receipt : Results.Result; Binding, Id : String) return Boolean is
     ((Binding /= "" and then To_String (Receipt.Provenance) = Binding)
      or else (Id /= "" and then To_String (Receipt.Summary) = Id));

   function Receipt_Mismatch (Item : S.Store; Receipt : Results.Result; Value : Descriptor) return Boolean is
     (To_String (Receipt.Summary) /= Identity (Value)
      or else To_String (Receipt.Provenance) /= R.Get (Value.Record_Value, "binding_sha256")
      or else R.Get (Value.Record_Value, "project") /= S.Project_Id (Item));

   procedure Find
     (Item : S.Store; Stage, Binding, Id : String; Value : out Descriptor;
      Found : out Boolean; Status : out E.Error_Info)
   is
      Names : constant Name_Lists.Vector := S.Names (Item, Results_Area);
      Receipt : Results.Result;
   begin
      Value := (others => <>);
      Found := False;
      Status := E.Success;
      if Names.Length > 100_000 then
         Refuse ("candidate receipt inventory exceeds the supported bound", Status);
         return;
      end if;
      for Name of Names loop
         Results.Read (Item, Name, Receipt, Status, With_Payload => False);
         if E.Is_Error (Status) then
            return;
         end if;
         if Refers_To (Receipt, Binding, Id)
           and then Ada.Strings.Fixed.Index (To_String (Receipt.Producer), "model_runner.candidate-export/") = 1
           and then To_String (Receipt.Producer) not in Producer & "intent" | Producer & "outcome"
         then
            Refuse ("candidate receipt uses an unsupported producer contract or stage", Status);
            return;
         end if;
         if To_String (Receipt.Producer) = Producer & Stage
           and then Refers_To (Receipt, Binding, Id)
         then
            if Receipt.Kind /= Results.Analysis then
               Refuse ("candidate receipt has an unsupported result classification", Status);
               return;
            end if;
            if Found then
               Refuse ("candidate has ambiguous immutable receipts", Status);
               return;
            end if;
            Results.Read (Item, Name, Receipt, Status);
            if E.Is_Error (Status) then
               return;
            end if;
            Decode (To_String (Receipt.Payload), Value, Status);
            if E.Is_Error (Status) then
               return;
            elsif Receipt_Mismatch (Item, Receipt, Value) then
               Value := (others => <>);
               Refuse ("candidate receipt does not agree with its retained descriptor", Status);
               return;
            end if;
            Found := True;
         end if;
      end loop;
   end Find;

   procedure Verify_Tree
     (Root : String; Value : Descriptor; Status : out E.Error_Info)
   is
      File_List : R.Item;
   begin
      Inventory (Root, File_List, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      if R.Get (Value.Record_Value, "file_count") /= R.Get (File_List, "file_count") then
         Refuse ("candidate file inventory changed", Status);
         return;
      end if;
      for I in 1 .. R.Field_Count (File_List) loop
         if R.Get (Value.Record_Value, R.Field_Name (File_List, I)) /= R.Field_Value (File_List, I) then
            Refuse ("candidate bytes, executable mode or file inventory changed", Status);
            return;
         end if;
      end loop;
   end Verify_Tree;

   procedure Read
     (Item : S.Store; Id : String; Value : out Descriptor; Status : out E.Error_Info)
   is
      Found : Boolean;
      Intent : Descriptor;
      Intent_Found : Boolean;
      Binding : R.Item;
      Tree : Unbounded_String;
   begin
      Value := (others => <>);
      if not S.Is_Open (Item) or else not Is_SHA256 (Id) then
         Refuse ("candidate read requires an open store and a complete SHA-256 identity", Status);
         return;
      end if;
      Find (Item, "outcome", "", Id, Value, Found, Status);
      if E.Is_Ok (Status) and then not Found then
         Refuse ("candidate has no committed immutable export receipt", Status);
      elsif E.Is_Ok (Status) then
         Find (Item, "intent", R.Get (Value.Record_Value, "binding_sha256"), "", Intent, Intent_Found, Status);
         if E.Is_Ok (Status) then
            if not Intent_Found or else Encoded (Intent) /= Encoded (Value) then
               Refuse ("candidate outcome is missing its exact persisted intent", Status);
            else
               Native_Binding
                 (Item,
                  (Project_Id => To_Unbounded_String (R.Get (Value.Record_Value, "project")),
                   Task_Id => To_Unbounded_String (R.Get (Value.Record_Value, "task")),
                   Generation => To_Unbounded_String (R.Get (Value.Record_Value, "generation")),
                   Workspace_Id => To_Unbounded_String (R.Get (Value.Record_Value, "workspace")),
                   Invocation_Id => To_Unbounded_String (R.Get (Value.Record_Value, "invocation"))),
                  Binding, Tree, Status, For_Export => False);
               if E.Is_Ok (Status) then
                  if Hash_Of ("native-candidate-binding-v1", R.Serialize (Binding))
                    /= R.Get (Value.Record_Value, "binding_sha256")
                  then
                     Refuse ("candidate does not agree with retained native execution evidence", Status);
                  else
                     Verify_Tree (Source_Root (Item, Value), Value, Status);
                  end if;
               end if;
            end if;
         end if;
      end if;
      if E.Is_Error (Status) then
         Value := (others => <>);
      end if;
   end Read;

   procedure Validate_Integrated (Item : S.Store; Value : Descriptor; Status : out E.Error_Info) is
      Retained : Descriptor;
   begin
      Read (Item, Identity (Value), Retained, Status);
      if E.Is_Error (Status) then
         return;
      elsif Encoded (Retained) /= Encoded (Value) then
         Refuse ("integrated source check substitutes the retained candidate descriptor", Status);
         return;
      end if;
      Verify_Tree (D.Full_Name (D.Containing_Directory (S.Root (Item))), Value, Status);
   end Validate_Integrated;

   procedure Validate_Overlay
     (Item : S.Store; Value : Descriptor; Root : String; Paths : Name_Lists.Vector;
      Status : out E.Error_Info) is separate;

   procedure Synchronize_Publication (Item : S.Store; Status : out E.Error_Info) is
   begin
      if not Safe_Root (Home (Item))
        or else Model_Runner.Durable_Syncs.Sync_Directory (Home (Item)) /= Hostkit.Durability.Synced
        or else Model_Runner.Durable_Syncs.Sync_Directory (D.Containing_Directory (Home (Item)))
                  /= Hostkit.Durability.Synced
      then
         Refuse ("candidate publication could not be durably synchronized", Status);
      else
         Status := E.Success;
      end if;
   end Synchronize_Publication;

   procedure Copy_Files
     (Tree, Target_Root : String; Value : Descriptor; Folders : in out Name_Lists.Vector;
      Status : out E.Error_Info)
   is
      Count : constant Natural := Natural'Value (R.Get (Value.Record_Value, "file_count"));
      Parent : Unbounded_String;
   begin
      Status := E.Success;
      for I in 1 .. Count loop
         declare
            Path : constant String := R.Get (Value.Record_Value, "file." & Image (I) & ".path");
            Source : constant String := Hostkit.Fs.Join (Tree, Path);
            Target : constant String := Hostkit.Fs.Join (Target_Root, Path);
         begin
            if not Safe_Root (Source) or else not Safe_Root (Target)
              or else not Files.Make_Directory (D.Containing_Directory (Target))
            then
               Refuse ("candidate copy encountered an unsafe or unavailable path", Status);
               return;
            end if;
            D.Copy_File (Source, Target, Form => "preserve=all_attributes");
            if Model_Runner.Durable_Syncs.Sync_File (Target) /= Hostkit.Durability.Synced then
               Refuse ("candidate file could not be durably synchronized", Status);
               return;
            end if;
            Parent := To_Unbounded_String (D.Containing_Directory (Target));
            while Length (Parent) >= Target_Root'Length loop
               if not Folders.Contains (To_String (Parent)) then
                  Folders.Append (To_String (Parent));
               end if;
               Parent := To_Unbounded_String (D.Containing_Directory (To_String (Parent)));
            end loop;
         end;
      end loop;
   end Copy_Files;

   function Export_Storage_Safe (Item : S.Store; Pending, Final : String) return Boolean is
     (Safe_Root (Home (Item)) and then Safe_Root (Pending) and then Safe_Root (Final));

   procedure Copy_Export
     (Item : S.Store; Tree : String; Value : Descriptor; Status : out E.Error_Info)
   is
      Final : constant String := Hostkit.Fs.Join (Home (Item), Identity (Value));
      Pending : constant String := Final & ".pending";
      Target_Root : constant String := Hostkit.Fs.Join (Pending, "tree");
      Folders : Name_Lists.Vector;
   begin
      if not Export_Storage_Safe (Item, Pending, Final) then
         Refuse ("candidate export storage contains a linked path", Status);
         return;
      elsif D.Exists (Final) then
         Verify_Tree (Source_Root (Item, Value), Value, Status);
         if E.Is_Ok (Status) then
            --  A previous stop may have followed the rename and preceded
            --  synchronization of its parent. Rehashing alone cannot settle it.
            Synchronize_Publication (Item, Status);
         end if;
         return;
      end if;
      Verify_Tree (Tree, Value, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      --  Only this exact intent's unfinished directory is ever removed.
      Files.Remove_Tree (Pending, Status);
      if E.Is_Error (Status) then
         return;
      elsif not Files.Make_Directory (Target_Root) or else not Hostkit.Fs.Make_Private (Pending) then
         Refuse ("candidate export directory cannot be made private", Status);
         return;
      end if;
      Folders.Append (Target_Root);
      Copy_Files (Tree, Target_Root, Value, Folders, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Verify_Tree (Tree, Value, Status);
      if E.Is_Ok (Status) then
         Verify_Tree (Target_Root, Value, Status);
      end if;
      if E.Is_Error (Status) then
         return;
      end if;
      --  Directory entries, deepest first, must precede the receipt commit.
      declare
         package Sorting is new Name_Lists.Generic_Sorting;
      begin
         Sorting.Sort (Folders);
      end;
      Folders.Prepend (Pending);
      for Folder of reverse Folders loop
         if Model_Runner.Durable_Syncs.Sync_Directory (Folder) /= Hostkit.Durability.Synced then
            Refuse ("candidate directory could not be durably synchronized", Status);
            return;
         end if;
      end loop;
      D.Rename (Pending, Final);
      Synchronize_Publication (Item, Status);
   exception
      when Failure : others =>  --  AQ: audited exception boundary
         --  Failed copies keep their persisted intent and return failure.
         --  Only reconciliation may publish a verified complete outcome.
         Refuse ("candidate copy failed: " & Ada.Exceptions.Exception_Name (Failure), Status);
   end Copy_Export;

   procedure Export
     (Item : in out S.Store; Expected : Execution; Value : out Descriptor; Status : out E.Error_Info)
   is
      Binding, File_List : R.Item;
      Tree : Unbounded_String;
      Intent, Outcome : Descriptor;
      Found, Outcome_Found : Boolean;
   begin
      Value := (others => <>);
      Native_Binding (Item, Expected, Binding, Tree, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Find (Item, "intent", Hash_Of ("native-candidate-binding-v1", R.Serialize (Binding)), "",
            Intent, Found, Status);
      if E.Is_Error (Status) then
         return;
      elsif not Found then
         Inventory (To_String (Tree), File_List, Status);
         if E.Is_Error (Status) then
            return;
         end if;
         Intent := With_Files (Binding, File_List);
         if Encoded (Intent)'Length > Max_Descriptor_Bytes then
            Refuse ("candidate descriptor exceeds its contract bound", Status);
            return;
         end if;
         Journal (Item, "intent", Intent, Status);
         if E.Is_Error (Status) then
            return;
         end if;
      end if;
      Find (Item, "outcome", R.Get (Intent.Record_Value, "binding_sha256"), "",
            Outcome, Outcome_Found, Status);
      if E.Is_Error (Status) then
         return;
      elsif Outcome_Found then
         if Encoded (Intent) /= Encoded (Outcome) then
            Refuse ("candidate outcome conflicts with the exact persisted intent", Status);
            return;
         end if;
         Read (Item, Identity (Outcome), Value, Status);
         return;
      end if;
      Reached (Intent_Kept);
      Copy_Export (Item, To_String (Tree), Intent, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Reached (Tree_Kept);
      Journal (Item, "outcome", Intent, Status);
      if E.Is_Ok (Status) then
         Value := Intent;
      end if;
   end Export;
end Model_Runner.Framework.Candidates;
