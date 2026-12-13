separate (Model_Runner.Framework.Workspaces)
procedure Settle_Qualified_Recovery
  (Item : Stores.Store; Recovery_Operation : String; Status : out E.Error_Info)
is
   Value : Recovery_Context;
   Found, Restored : Boolean;
   Marker : constant String := Journal_Of (Item, "recovery-" & Recovery_Operation);
begin
   if not Stores.Is_Open (Item) or else Stores.Is_Read_Only (Item) then
      Recovery_Refused ("settling qualified recovery requires an exclusive writable native store", Status);
      return;
   elsif Hostkit.Fs.Entry_Is_Absent (Marker) then
      Status := E.Success;
      return;
   end if;
   Load_Recovery (Item, Recovery_Operation, Value, Status);
   if E.Is_Ok (Status) then
      Read_Recovery_Plan (Item, Value, Status);
   end if;
   if E.Is_Ok (Status) then
      Check_Recovery_Marker (Value, Marker, Status);
   end if;
   if E.Is_Error (Status) then
      return;
   end if;
   Qualified_Recovery.Outcome_Commitment
     (Item, Recovery_Operation, Records.Get (Value.Plan, "request_sha256"), Restored, Found, Status);
   if E.Is_Error (Status) then
      return;
   elsif not Found then
      Cancel_Qualified_Recovery (Item, Recovery_Operation, Status);
   elsif not Restored then
      Recovery_Refused ("native recovery requires intervention; its captured entries and journal are retained", Status);
   elsif not Files.Delete_If_Present (Marker) then
      Recovery_Refused ("committed recovery journal could not be retired", Status);
   else
      --  No source access after commitment: later developer edits must remain exactly as observed.
      --  Captured entries and physical witnesses remain retained under the native private runtime.
      Recovery_Sync (Dirs.Containing_Directory (Marker), Status);
      Stores.Release_Own (Item, "runtime/integrating-recovery-" & Recovery_Operation);
   end if;
exception
   when Constraint_Error | Dirs.Name_Error | Dirs.Use_Error =>
      Recovery_Refused ("native qualified recovery settlement is incomplete; evidence is retained", Status);
end Settle_Qualified_Recovery;
