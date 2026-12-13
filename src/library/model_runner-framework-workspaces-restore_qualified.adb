separate (Model_Runner.Framework.Workspaces)
procedure Restore_Qualified
  (Item : in out Stores.Store; Authority : Qualified_Recovery.Permit;
   Restored : out Name_Lists.Vector; Status : out E.Error_Info)
is
   Value : Recovery_Context;
   Bound : Records.Item;
   Originals : Integration_Preimages.Descriptor;
   Progress, Wanted, Absent : Name_Lists.Vector;

   procedure Begin_Recovery is
      Operation : constant String := Records.Get (Bound, "recovery_operation");
   begin
      Load_Recovery (Item, Operation, Value, Status);
      if E.Is_Error (Status) then
         return;
      elsif Records.Serialize (Value.Binding) /= Qualified_Recovery.Authorized_Request (Authority) then
         Recovery_Refused ("opaque recovery permit binds a different retained request", Status);
         return;
      end if;
      Prepare_Recovery_Plan (Item, Authority, Value, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      for Index in 1 .. Natural'Value (Records.Get (Value.Originals, "file_count")) loop
         Wanted.Append (Records.Get (Value.Originals, Recovery_Key (Index, "path")));
      end loop;
      Begin_Journal
        (Item, "recovery-" & Operation, Records.Get (Bound, "task"), Wanted, Absent, Status,
         Binding => Authority_Contracts.Request_SHA256 (Authority_Contracts.Recovery, Bound)
           & ASCII.HT & GNAT.SHA256.Digest (Records.Serialize (Value.Plan)));
   end Begin_Recovery;

   procedure Sync_Move (From, Target : String) is
   begin
      Recovery_Sync (Dirs.Containing_Directory (From), Status);
      if E.Is_Ok (Status) then
         Recovery_Sync (Dirs.Containing_Directory (Target), Status);
      end if;
   end Sync_Move;

   procedure Return_Captured (Path, Live, Target : String) is
      Returned : Boolean;
   begin
      if not Linked_Path (Records.Get (Bound, "project_directory"), Path)
        and then Hostkit.Fs.Entry_Is_Absent (Target)
      then
         Returned := Hostkit.Fs.Move_No_Replace (Live, Target);
         if Returned then
            declare
               Synced : E.Error_Info;
            begin
               Recovery_Sync (Dirs.Containing_Directory (Target), Synced);
            end;
         end if;
      end if;
   end Return_Captured;

   procedure Capture_Target (Index : Positive; Path, Target, Live : String) is
      Expected : constant String := Records.Get (Value.Plan, Recovery_Key (Index, "before_identity"));
   begin
      if Linked_Path (Records.Get (Bound, "project_directory"), Path)
        or else not Recovery_Matches (Value, Index, Target, Before => True)
        or else (Expected /= "" and then Recovery_Identity (Target) /= Expected)
      then
         Recovery_Refused ("developer source changed before recovery capture: " & Path, Status);
         return;
      elsif Expected = "" then
         return;
      end if;
      if not Files.Make_Directory (Dirs.Containing_Directory (Live))
        or else not Hostkit.Fs.Move_No_Replace (Target, Live)
      then
         Recovery_Refused
           ("native recovery could not capture the current entry without replacing data: " & Path, Status);
         return;
      end if;
      Sync_Move (Target, Live);
      if E.Is_Error (Status) then
         return;
      elsif Recovery_Identity (Live) /= Expected or else not Recovery_Matches (Value, Index, Live, Before => True) then
         Return_Captured (Path, Live, Target);
         Recovery_Refused ("developer changed the captured entry; restoration was refused: " & Path, Status);
      end if;
   end Capture_Target;

   procedure Publish_Original (Index : Positive; Path, Target : String) is
      Next : constant String := Recovery_Path (Value, "next", Path);
   begin
      if not Qualified_Recovery.Deadline_Holds (Authority)
        or else Linked_Path (Records.Get (Bound, "project_directory"), Path)
        or else not Hostkit.Fs.Entry_Is_Absent (Target)
      then
         Recovery_Refused ("recovery expired or a developer entry appeared before publication: " & Path, Status);
         return;
      end if;
      if Records.Get (Value.Originals, Recovery_Key (Index, "present")) = "true" then
         if Recovery_Identity (Next) /= Records.Get (Value.Plan, Recovery_Key (Index, "after_identity"))
           or else not Recovery_Matches (Value, Index, Next, Before => False)
           or else not Hostkit.Fs.Move_No_Replace (Next, Target)
         then
            Recovery_Refused ("native recovery publication refused to overwrite an entry or accept changed data: "
                              & Path, Status);
            return;
         end if;
         Sync_Move (Next, Target);
      end if;
   end Publish_Original;

   procedure Restore_Entry (Index : Positive) is
      Path : constant String := Wanted (Index);
      Target : constant String := Hostkit.Fs.Join (Records.Get (Bound, "project_directory"), Path);
      Live : constant String := Recovery_Path (Value, "live", Path);
   begin
      Qualified_Recovery.Check_Progress (Item, Authority, Progress, Originals, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Model_Runner.Race_Points.Here (Model_Runner.Race_Points.Large_Copy_Renames);
      Capture_Target (Index, Path, Target, Live);
      if E.Is_Error (Status) then
         return;
      end if;
      Model_Runner.Race_Points.Here (Model_Runner.Race_Points.Recovery_Target_Captured);
      Publish_Original (Index, Path, Target);
      if E.Is_Ok (Status) then
         Model_Runner.Race_Points.Here (Model_Runner.Race_Points.Recovery_Source_Published);
         Progress.Append (Path);
      end if;
   end Restore_Entry;

   procedure Check_Captures is
   begin
      for Index in 1 .. Natural (Wanted.Length) loop
         if Records.Get (Value.Plan, Recovery_Key (Index, "before_identity")) /= ""
           and then not Recovery_Matches (Value, Index, Recovery_Path (Value, "live", Wanted (Index)), Before => True)
         then
            Recovery_Refused ("a developer changed a captured entry during restoration: " & Wanted (Index), Status);
            return;
         end if;
      end loop;
   end Check_Captures;
begin
   Restored.Clear;
   if not Qualified_Recovery.Is_Prepared (Authority) then
      Recovery_Refused ("source restoration requires independently authorized native failure preparation", Status);
      return;
   end if;
   Qualified_Recovery.Check (Item, Authority, Originals, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   Records.Parse (Qualified_Recovery.Authorized_Request (Authority), "prepared native recovery", Bound, Status);
   if E.Is_Ok (Status) then
      Begin_Recovery;
   end if;
   if E.Is_Error (Status) then
      return;
   end if;
   for Index in 1 .. Natural (Wanted.Length) loop
      Restore_Entry (Index);
      if E.Is_Error (Status) then
         return;
      end if;
   end loop;
   Check_Captures;
   if E.Is_Ok (Status) then
      Qualified_Recovery.Check_Progress (Item, Authority, Progress, Originals, Status);
   end if;
   if E.Is_Ok (Status) then
      Restored := Progress;
   end if;
exception
   when Constraint_Error | Dirs.Name_Error | Dirs.Use_Error =>
      Restored.Clear;
      Recovery_Refused
        ("native recovery publication was interrupted; its journal and captured entries are retained", Status);
end Restore_Qualified;
