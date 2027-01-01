separate (Model_Runner.Framework.Workspaces)
procedure Prepare_Recovery_Plan
  (Item : in out Stores.Store; Authority : Qualified_Recovery.Permit;
   Value : in out Recovery_Context; Status : out E.Error_Info)
is
   Count : constant Natural := Natural'Value (Records.Get (Value.Originals, "file_count"));
   Operation : constant String := Records.Get (Value.Binding, "recovery_operation");
   Home : constant String := To_String (Value.Home);
   Project : constant String := Records.Get (Value.Binding, "project_directory");
   Originals : Integration_Preimages.Descriptor;

   procedure Begin_Plan is
   begin
      if not Hostkit.Fs.Entry_Is_Absent (Home) or else not Files.Make_Directory (Home)
        or else not Hostkit.Private_Paths.Ensure_Directory (Home)
      then
         Recovery_Refused ("a native recovery control directory already exists or cannot be made private", Status);
         return;
      end if;
      Files.Write_Whole (Hostkit.Fs.Join (Home, "request"), Records.Serialize (Value.Binding), Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Value.Plan := Records.Create ("model_runner.qualified-recovery-journal", 1, Operation, 1);
      Records.Set (Value.Plan, "request_sha256",
                   Authority_Contracts.Request_SHA256 (Authority_Contracts.Recovery, Value.Binding));
      Records.Set (Value.Plan, "preimage_sha256", Records.Get (Value.Binding, "preimage_sha256"));
      Records.Set (Value.Plan, "file_count", Image (Count));
      Records.Set (Value.Plan, "root_identity", Recovery_Identity (Project));
      Records.Set (Value.Plan, "control_identity", Recovery_Identity (Home));
      if Records.Get (Value.Plan, "root_identity") = "" or else Records.Get (Value.Plan, "control_identity") = "" then
         Recovery_Refused ("native recovery requires available project and private-directory identities", Status);
      end if;
   end Begin_Plan;

   procedure Prepare_Original (Index : Positive; Path : String) is
      Next : constant String := Recovery_Path (Value, "next", Path);
      Witness : constant String := Recovery_Path (Value, "witness", Path);
      Mode : constant String := Records.Get (Value.Originals, Recovery_Key (Index, "mode"));
      Bits : Natural;
      Known : Boolean;
      use type Hostkit.Durability.Outcome;

      procedure Refuse (Why : String) is
      begin
         Recovery_Refused
           ("native recovery original copy or durable physical ownership evidence is unavailable: "
            & Path & ": " & Why, Status);
      end Refuse;
   begin
      if not Files.Make_Directory (Dirs.Containing_Directory (Next))
        or else not Files.Make_Directory (Dirs.Containing_Directory (Witness))
      then
         Recovery_Refused ("native recovery cannot prepare private publication directories", Status);
         return;
      end if;
      Dirs.Copy_File (Hostkit.Fs.Join (To_String (Value.Original_Root), Path), Next, Form => "preserve=all_attributes");
      --  A copy has its contents and its dates; its permissions are the
      --  folder's it is made in where the host inherits them (Windows).
      Bits := Hostkit.Metadata.File_Permission_Bits (Next, Known);
      if Mode /= "" and then (not Known or else Image (Bits) /= Mode)
        and then not Hostkit.Metadata.Set_Permissions (Next, Natural'Value (Mode))
      then
         Refuse ("its permissions cannot be set");
      elsif not Recovery_Matches (Value, Index, Next, Before => False) then
         Bits := Hostkit.Metadata.File_Permission_Bits (Next, Known);
         Refuse ("the copy is not what was recorded, its mode" & Bits'Image & " for " & Mode);
      elsif not Hostkit.Fs.Create_Hard_Link (Next, Witness) then
         Refuse ("the copy cannot be given a second name");
      elsif Recovery_Identity (Next) = "" or else Recovery_Identity (Next) /= Recovery_Identity (Witness) then
         Refuse ("the copy's two names are not seen to be one file");
      elsif Model_Runner.Durable_Syncs.Sync_File (Next) /= Hostkit.Durability.Synced then
         Refuse ("the copy cannot be synced");
      end if;
      if E.Is_Error (Status) then
         return;
      end if;
      Recovery_Sync (Dirs.Containing_Directory (Next), Status);
      if E.Is_Ok (Status) then
         Recovery_Sync (Dirs.Containing_Directory (Witness), Status);
      end if;
      if E.Is_Ok (Status) then
         Records.Set (Value.Plan, Recovery_Key (Index, "after_identity"), Recovery_Identity (Witness));
      end if;
   end Prepare_Original;

   procedure Prepare_Entry (Index : Positive) is
      Path : constant String := Records.Get (Value.Originals, Recovery_Key (Index, "path"));
      Target : constant String := Hostkit.Fs.Join (Project, Path);
      Present : constant Boolean := Records.Get (Value.Originals, Recovery_Key (Index, "applied_mode")) /= "absent";
      Identity : constant String := (if Present then Recovery_Identity (Target) else "");
   begin
      if Linked_Path (Project, Path) or else not Recovery_Matches (Value, Index, Target, Before => True)
        or else (Present and then Identity = "")
      then
         Recovery_Refused ("project source changed before native recovery publication was prepared: " & Path, Status);
         return;
      end if;
      Records.Set (Value.Plan, Recovery_Key (Index, "before_identity"), Identity);
      Records.Set (Value.Plan, Recovery_Key (Index, "after_identity"), "");
      if Records.Get (Value.Originals, Recovery_Key (Index, "present")) = "true" then
         Prepare_Original (Index, Path);
      end if;
   end Prepare_Entry;

   procedure Keep_Plan is
      Change : Stores.Transaction;
      Receipt : Results.Result :=
        (Kind => Results.Analysis, Producer => To_Unbounded_String (Recovery_Producer),
         Summary => To_Unbounded_String ("native physical ownership plan before qualified recovery writes"),
         Payload => To_Unbounded_String (Records.Serialize (Value.Plan)), Provenance => To_Unbounded_String (Operation),
         References => To_Unbounded_String (Records.Get (Value.Binding, "task")), others => <>);
   begin
      Qualified_Recovery.Check (Item, Authority, Originals, Status);
      if E.Is_Ok (Status) then
         Results.Add (Item, Change, Receipt, Status);
      end if;
      if E.Is_Ok (Status) then
         Stores.Commit (Item, Change, Status);
      end if;
   end Keep_Plan;
begin
   Begin_Plan;
   if E.Is_Error (Status) then
      return;
   end if;
   for Index in 1 .. Count loop
      Prepare_Entry (Index);
      if E.Is_Error (Status) then
         return;
      end if;
   end loop;
   Recovery_Sync (Home, Status);
   if E.Is_Ok (Status) then
      Recovery_Sync (Dirs.Containing_Directory (Home), Status);
   end if;
   if E.Is_Ok (Status) then
      Keep_Plan;
   end if;
exception
   when Constraint_Error | Dirs.Name_Error | Dirs.Use_Error =>
      Recovery_Refused ("native recovery physical publication could not be prepared", Status);
end Prepare_Recovery_Plan;
