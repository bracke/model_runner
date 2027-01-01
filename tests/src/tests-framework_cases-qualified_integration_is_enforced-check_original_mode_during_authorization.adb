separate (Tests.Framework_Cases.Qualified_Integration_Is_Enforced)
procedure Check_Original_Mode_During_Authorization is
   Path : constant String := To_String (Project) & "/src/run.dat";
   Known : Boolean;
   Original : constant Natural := Hostkit.Metadata.File_Permission_Bits (Path, Known);
   Rejected : Boolean;
   Historical : Unbounded_String;
begin
   --  A host without mode bits of its own has no executable mask to change.
   if not Hostkit.Metadata.Mode_Bits_Are_Native then
      return;
   end if;
   Assert (Known and then Original = 8#750#, "authorization mode fixture is unavailable");
   Put_File (Database, "original-mode-drift" & LF);
   QI.Authorize (Store, Claim, Refused, Status);
   Rejected := E.Is_Error (Status);
   Assert (Hostkit.Metadata.Set_Permissions (Path, Original), "authorization mode fixture could not be restored");
   Assert (Rejected, "native authorization accepted original executable-mask drift during authority exchange");
   QI.Check (Store, To_String (Done.Workspace_Id), Refused, Source, Status);
   Assert (E.Is_Error (Status) and then Length (Source) = 0, "changed original source leaked a usable permit");
   QI.Read_Authorization (Store, To_String (Claim.Integration_Operation), Historical, Status);
   Assert (E.Is_Error (Status) and then Length (Historical) = 0,
           "refused source drift retained an authorized decision instead of its original intent only");
end Check_Original_Mode_During_Authorization;
