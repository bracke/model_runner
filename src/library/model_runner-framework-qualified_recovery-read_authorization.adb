separate (Model_Runner.Framework.Qualified_Recovery)
procedure Read_Authorization
  (Item : Stores.Store; Recovery_Operation : String; Request : out Unbounded_String; Status : out E.Error_Info)
is
   Intent, Authorized : R.Item;
   Found : Boolean;
   Reply : AC.Decision;
begin
   Request := Null_Unbounded_String;
   if not Stores.Is_Open (Item) or else Recovery_Operation'Length not in 1 .. 128
     or else (for some Byte of Recovery_Operation => Byte not in 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '-' | '_' | '.')
   then
      Refuse ("historical recovery authorization requires an open store and exact operation", Status);
      return;
   end if;
   Find (Item, "intent", Recovery_Operation, Intent, Found, Status);
   if E.Is_Error (Status) then
      return;
   elsif not Found then
      Refuse ("original recovery intent is not retained", Status);
      return;
   end if;
   Find (Item, "authorized", Recovery_Operation, Authorized, Found, Status);
   if E.Is_Error (Status) then
      return;
   elsif not Found then
      Refuse ("original recovery authorization is not completely retained", Status);
      return;
   end if;
   declare
      Payload : constant String := R.Get (Authorized, "authorization_reply");
   begin
      R.Remove (Authorized, "authorization_reply");
      if R.Serialize (Intent) /= R.Serialize (Authorized)
        or else R.Get (Authorized, "project") /= Stores.Project_Id (Item)
        or else R.Get (Authorized, "project_directory") /=
          Ada.Directories.Full_Name (Ada.Directories.Containing_Directory (Stores.Root (Item)))
      then
         Refuse ("original recovery authorization conflicts with its intent or native project", Status);
         return;
      end if;
      AC.Decode_Historical_Decision
        (AC.Recovery, Payload, AC.Request_SHA256 (AC.Recovery, Authorized),
         R.Get (Authorized, "issuer"), Reply, Status);
      if E.Is_Ok (Status) then
         Request := To_Unbounded_String (R.Serialize (Authorized));
      end if;
   end;
exception
   when Constraint_Error | Ada.Directories.Name_Error | Ada.Directories.Use_Error =>
      Request := Null_Unbounded_String;
      Refuse ("original recovery authorization contains incompatible native evidence", Status);
end Read_Authorization;
