separate (Model_Runner.Framework.Qualified_Recovery)
procedure Read_Preparation
  (Item : Stores.Store; Request : R.Item; Found : out Boolean; Status : out E.Error_Info)
is
   Names : constant Name_Lists.Vector := Stores.Names (Item, Results_Area);
   Receipt : Rs.Result;
   Next : R.Item;
   Previous : Unbounded_String;
   Operation : constant String := R.Get (Request, "recovery_operation");

   function Receipt_Valid return Boolean
   is (Receipt.Kind = Rs.Analysis and then Length (Receipt.Retired) = 0
       and then Rs.Identifier_Of (Receipt) = To_String (Receipt.Id)
       and then To_String (Receipt.References) = R.Get (Request, "task")
       and then (not Found or else To_String (Previous) = R.Serialize (Next)));

   function Binding_Valid return Boolean
   is (R.Schema_Id (Next) = "model_runner.qualified-recovery-preparation" and then R.Schema_Version (Next) = 1
       and then R.Revision (Next) = 1 and then R.Entity_Id (Next) = Operation and then R.Field_Count (Next) = 4
       and then R.Get (Next, "request") = R.Serialize (Request)
       and then R.Get (Next, "request_sha256") = AC.Request_SHA256 (AC.Recovery, Request)
       and then R.Get (Next, "previous_state") /= "" and then R.Get (Next, "state") = "failed");
begin
   Found := False;
   Status := E.Success;
   if Natural (Names.Length) > Headless_Operations.Maximum_Operation_Results then
      Refuse ("native recovery preparation history exceeds its complete bound", Status);
      return;
   end if;
   for Name of Names loop
      Rs.Read (Item, Name, Receipt, Status);
      if E.Is_Error (Status) then
         return;
      elsif not Producer_Supported (Receipt) then
         Status := E.Make (E.Framework_Format_Unsupported);
         return;
      elsif To_String (Receipt.Producer) = Prefix & "prepared" and then To_String (Receipt.Provenance) = Operation then
         R.Parse (To_String (Receipt.Payload), "native recovery preparation", Next, Status);
         if E.Is_Error (Status) then
            return;
         elsif not Receipt_Valid or else not Binding_Valid then
            Refuse ("native recovery preparation is conflicting, retired or incomplete", Status);
            return;
         end if;
         Previous := To_Unbounded_String (R.Serialize (Next));
         Found := True;
      end if;
   end loop;
end Read_Preparation;
