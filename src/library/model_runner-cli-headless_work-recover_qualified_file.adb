separate (Model_Runner.CLI.Headless_Work)
function Recover_Qualified_File (Item : Request; Status : out E.Error_Info) return String is
   use type Hostkit.Fs.Read_Beneath_Outcome;
   Payload : Unbounded_String;
   Claim : RC.Claim;
   Path : constant String := To_String (Item.Recovery_Request);
   Read : Hostkit.Fs.Read_Beneath_Outcome;
begin
   Hostkit.Fs.Read_Beneath
     (Ada.Directories.Containing_Directory (Ada.Directories.Full_Name (Path)),
      Ada.Directories.Simple_Name (Path), 65_536, Payload, Read);
   if Read /= Hostkit.Fs.Read_Done then
      Status := E.Make (E.Framework_Input_Invalid);
      E.Add_Text (Status, "detail", "qualified recovery requires a bounded caller claim file");
   else
      RC.Decode (To_String (Payload), Claim, Status);
   end if;
   if E.Is_Ok (Status) and then Claim.Execution_Operation /= Item.Operation then
      Status := E.Make (E.Framework_Integrity_Failed);
      E.Add_Text (Status, "detail", "recovery caller claim names a different original execution operation");
   end if;
   if E.Is_Ok (Status) then
      return Recover_Qualified (To_String (Item.Project), Claim, Status);
   end if;
   return Error_JSON (Status);
exception
   when Ada.Directories.Name_Error | Ada.Directories.Use_Error =>
      Status := E.Make (E.Framework_Input_Invalid);
      E.Add_Text (Status, "detail", "qualified recovery claim file cannot be read");
      return Error_JSON (Status);
end Recover_Qualified_File;
