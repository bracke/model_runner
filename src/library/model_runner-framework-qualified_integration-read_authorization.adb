separate (Model_Runner.Framework.Qualified_Integration)
procedure Read_Authorization
  (Item : Stores.Store; Integration_Operation : String;
   Request : out Unbounded_String; Status : out E.Error_Info)
is
   Intent, Authorized : R.Item;
   Found : Boolean;
   Reply : Authority_Contracts.Decision;
begin
   Request := Null_Unbounded_String;
   if not Stores.Is_Open (Item) or else not Operation_Id (Integration_Operation) then
      Refuse ("historical integration authorization requires an open store and exact operation", Status);
      return;
   end if;
   Find (Item, "intent", Integration_Operation, Intent, Found, Status);
   if E.Is_Error (Status) then
      return;
   elsif not Found then
      Refuse ("original integration intent is not retained", Status);
      return;
   end if;
   Find (Item, "authorized", Integration_Operation, Authorized, Found, Status);
   if E.Is_Error (Status) then
      return;
   elsif not Found or else not Authority_Contracts.Request_Binding_Valid
     (Authority_Contracts.Integration, Authorized, Retained_Authorization => True)
   then
      Refuse ("original integration authorization is not completely retained", Status);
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
         Refuse ("original integration authorization conflicts with its intent or native project", Status);
         return;
      end if;
      Authority_Contracts.Decode_Historical_Decision
        (Authority_Contracts.Integration, Payload, Digest (Authorized), R.Get (Authorized, "issuer"), Reply, Status);
      if E.Is_Ok (Status) then
         Request := To_Unbounded_String (R.Serialize (Authorized));
      end if;
   end;
exception
   when Constraint_Error | Ada.Directories.Name_Error | Ada.Directories.Use_Error =>
      Request := Null_Unbounded_String;
      Refuse ("original integration authorization contains incompatible native evidence", Status);
end Read_Authorization;
