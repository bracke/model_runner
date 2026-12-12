separate (Model_Runner.CLI.Headless_Work)
function Integrate_Qualified_File (Item : Request; Status : out E.Error_Info) return String is
   use type Hostkit.Fs.Read_Beneath_Outcome;
   Payload : Unbounded_String;
   Claim : QI.Claim;
   Path : constant String := To_String (Item.Integration_Request);
   Read : Hostkit.Fs.Read_Beneath_Outcome;
begin
   Status := E.Success;
   Hostkit.Fs.Read_Beneath
     (Ada.Directories.Containing_Directory (Ada.Directories.Full_Name (Path)),
      Ada.Directories.Simple_Name (Path), 65_536, Payload, Read);
   if Read /= Hostkit.Fs.Read_Done then
      Status := E.Make (E.Framework_Input_Invalid);
      E.Add_Text (Status, "detail", "qualified integration requires a bounded caller claim file");
   else
      QI.Decode_Claim (To_String (Payload), Claim, Status);
   end if;
   if E.Is_Ok (Status) and then Claim.Execution_Operation /= Item.Operation then
      Status := E.Make (E.Framework_Integrity_Failed);
      E.Add_Text (Status, "detail", "caller claim names a different original execution operation");
   end if;
   if E.Is_Ok (Status) then
      return Integrate_Qualified (To_String (Item.Project), Claim, Status);
   else
      return Error_JSON (Status);
   end if;
exception
   when Ada.Directories.Name_Error | Ada.Directories.Use_Error =>
      Status := E.Make (E.Framework_Input_Invalid);
      E.Add_Text (Status, "detail", "qualified integration claim file cannot be read");
      return Error_JSON (Status);
end Integrate_Qualified_File;
