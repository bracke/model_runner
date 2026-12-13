separate (Model_Runner.Framework.Workspaces)
procedure Cancel_Qualified_Recovery
  (Item : Stores.Store; Recovery_Operation : String; Status : out E.Error_Info)
is
   Value : Recovery_Context;
   Marker : Unbounded_String;
   Overall : E.Error_Info := E.Success;
   Committed, Found : Boolean;

   procedure Move_Back (From, Target : String) is
   begin
      if not Hostkit.Fs.Move_No_Replace (From, Target) then
         Recovery_Refused
           ("native recovery compensation preserved an entry that appeared concurrently: " & Target, Status);
         return;
      end if;
      Recovery_Sync (Dirs.Containing_Directory (From), Status);
      if E.Is_Ok (Status) then
         Recovery_Sync (Dirs.Containing_Directory (Target), Status);
      end if;
   end Move_Back;

   procedure Remove_Own_Publication (Index : Positive; Target, Witness, Reverted : String) is
      Expected : constant String := Records.Get (Value.Plan, Recovery_Key (Index, "after_identity"));
   begin
      if Expected = "" or else Recovery_Identity (Target) /= Expected or else Recovery_Identity (Witness) /= Expected
        or else not Recovery_Matches (Value, Index, Target, Before => False)
        or else not Files.Make_Directory (Dirs.Containing_Directory (Reverted))
      then
         Recovery_Refused ("developer changed a published recovery entry; it is preserved: " & Target, Status);
         return;
      end if;
      Move_Back (Target, Reverted);
      if E.Is_Error (Status) then
         return;
      elsif Recovery_Identity (Reverted) /= Expected
        or else not Recovery_Matches (Value, Index, Reverted, Before => False)
      then
         declare
            Returned : constant Boolean := Hostkit.Fs.Move_No_Replace (Reverted, Target);
            pragma Unreferenced (Returned);
         begin
            Recovery_Refused ("developer entry was captured during compensation; all versions are retained", Status);
         end;
      end if;
   end Remove_Own_Publication;

   procedure Restore_Captured (Index : Positive; Path, Target, Live : String) is
      Before : constant String := Records.Get (Value.Plan, Recovery_Key (Index, "before_identity"));
      After : constant String := Records.Get (Value.Plan, Recovery_Key (Index, "after_identity"));
      Next : constant String := Recovery_Path (Value, "next", Path);
      Witness : constant String := Recovery_Path (Value, "witness", Path);
      Reverted : constant String := Recovery_Path (Value, "reverted", Path);
   begin
      if Before /= "" and then Recovery_Identity (Live) /= Before then
         Recovery_Refused ("captured source ownership is missing or changed; no developer entry is replaced: " & Path,
                           Status);
         return;
      end if;
      if not Hostkit.Fs.Entry_Is_Absent (Target) then
         Remove_Own_Publication (Index, Target, Witness, Reverted);
         if E.Is_Error (Status) then
            return;
         end if;
      elsif After /= "" and then Hostkit.Fs.Entry_Is_Absent (Next)
        and then Hostkit.Fs.Entry_Is_Absent (Reverted)
      then
         Recovery_Refused ("a developer removed a published recovery entry; its absence is preserved: " & Path, Status);
         return;
      end if;
      if Before /= "" then
         Move_Back (Live, Target);
      end if;
   end Restore_Captured;

   procedure Cancel_Entry (Index : Positive) is
      Path : constant String := Records.Get (Value.Originals, Recovery_Key (Index, "path"));
      Target : constant String := Hostkit.Fs.Join (Records.Get (Value.Binding, "project_directory"), Path);
      Live : constant String := Recovery_Path (Value, "live", Path);
      Before : constant String := Records.Get (Value.Plan, Recovery_Key (Index, "before_identity"));
   begin
      Status := E.Success;
      if Linked_Path (Records.Get (Value.Binding, "project_directory"), Path) then
         Recovery_Refused ("developer changed a recovery path to a link; it is preserved: " & Path, Status);
      elsif Before /= "" and then Hostkit.Fs.Entry_Is_Absent (Live) then
         if Recovery_Identity (Target) /= Before then
            Recovery_Refused ("developer replaced an uncaptured recovery entry; it is preserved: " & Path, Status);
         end if;
      elsif Before = "" and then Hostkit.Fs.Entry_Is_Absent (Target) then
         null;
      else
         Restore_Captured (Index, Path, Target, Live);
      end if;
   end Cancel_Entry;
begin
   if not Stores.Is_Open (Item) or else Stores.Is_Read_Only (Item) then
      Recovery_Refused ("recovery compensation requires an exclusive writable native store", Status);
      return;
   end if;
   Load_Recovery (Item, Recovery_Operation, Value, Status);
   if E.Is_Ok (Status) then
      Read_Recovery_Plan (Item, Value, Status);
   end if;
   if E.Is_Error (Status) then
      return;
   end if;
   Qualified_Recovery.Outcome_Commitment
     (Item, Recovery_Operation, Records.Get (Value.Plan, "request_sha256"), Committed, Found, Status);
   if E.Is_Error (Status) then
      return;
   elsif Found then
      Recovery_Refused ("a terminal native recovery outcome forbids new source compensation", Status);
      return;
   end if;
   Marker := To_Unbounded_String (Journal_Of (Item, "recovery-" & Recovery_Operation));
   Check_Recovery_Marker (Value, To_String (Marker), Status);
   if E.Is_Error (Status) then
      return;
   end if;
   for Index in reverse 1 .. Natural'Value (Records.Get (Value.Originals, "file_count")) loop
      Cancel_Entry (Index);
      if E.Is_Error (Status) and then E.Is_Ok (Overall) then
         Overall := Status;
      end if;
   end loop;
   Status := Overall;
   if E.Is_Ok (Status) then
      Model_Runner.Framework.Candidates.Validate_Integrated (Item, Value.Candidate_Descriptor, Status);
   end if;
   if E.Is_Ok (Status) then
      if not Files.Delete_If_Present (To_String (Marker)) then
         Recovery_Refused ("compensated recovery journal could not be retired", Status);
      else
         Recovery_Sync (Dirs.Containing_Directory (To_String (Marker)), Status);
         Stores.Release_Own (Item, "runtime/integrating-recovery-" & Recovery_Operation);
      end if;
   end if;
exception
   when Constraint_Error | Dirs.Name_Error | Dirs.Use_Error =>
      Recovery_Refused
        ("native recovery compensation is incomplete; journal and captured entries are retained", Status);
end Cancel_Qualified_Recovery;
