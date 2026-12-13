separate (Model_Runner.CLI.Headless_Work)
function Recover_Qualified
  (Project_Directory : String; Value : RC.Claim; Status : out E.Error_Info) return String
is
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Payload : Unbounded_String;
   Found : Boolean;
   function Close_With (Answer : String) return String is
   begin
      S.Close (Store);
      return Answer;
   end Close_With;
begin
   if not RC.Valid (Value) then
      Status := E.Make (E.Framework_Input_Invalid);
      E.Add_Text (Status, "detail", "qualified recovery requires complete exact caller references");
      return Error_JSON (Status);
   end if;
   S.Open_To_Read (Store, Project_Directory, Status);
   if E.Is_Error (Status) then
      return Close_With (Error_JSON (Status));
   end if;
   QR.Read_Outcome (Store, Value, Payload, Found, Status);
   if Found then
      return Close_With (To_String (Payload));
   elsif E.Is_Error (Status) then
      return Close_With (Error_JSON (Status));
   end if;
   S.Close (Store);
   S.Open (Store, Project_Directory, Recovery, Status);
   if E.Is_Error (Status) then
      return Close_With (Error_JSON (Status));
   end if;
   --  Native record-journal roll-forward above resolves any ambiguous prior outcome commit before new source work.
   QR.Recover (Store, Value, Payload, Status);
   if Length (Payload) = 0 then
      return Close_With (Error_JSON (Status));
   end if;
   return Close_With (To_String (Payload));
exception
   when Constraint_Error | Ada.Directories.Name_Error | Ada.Directories.Use_Error =>
      S.Close (Store);
      Status := E.Make (E.Framework_Recovery_Required);
      E.Add_Text (Status, "detail", "qualified recovery requires native journal reconciliation");
      return Error_JSON (Status);
end Recover_Qualified;
