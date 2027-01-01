separate (Tests.Framework_Cases.Qualified_Integration_Is_Enforced)
procedure Check_Original_Mode is
   Path : constant String := To_String (Project) & "/src/run.dat";
   Known : Boolean;
   Original : constant Natural := Hostkit.Metadata.File_Permission_Bits (Path, Known);
   Before : constant String := State_Snapshot;
   Refused_Mode : Boolean;
begin
   --  A host without mode bits of its own has no executable mask to change.
   if not Hostkit.Metadata.Mode_Bits_Are_Native then
      return;
   end if;
   Assert (Known and then Original = 8#750#, "original mode fixture is unavailable");
   Assert (Hostkit.Metadata.Set_Permissions (Path, 8#751#), "cannot change the original executable mask");
   QI.Check (Store, To_String (Done.Workspace_Id), Permit, Source, Status);
   Refused_Mode := E.Is_Error (Status) and then Length (Source) = 0;
   Assert (Hostkit.Metadata.Set_Permissions (Path, Original), "cannot restore the original executable mask");
   Assert (State_Snapshot = Before, "original mode inspection changed native records");
   Assert (Refused_Mode, "native permit accepted original executable-mask drift after authorization");
end Check_Original_Mode;
