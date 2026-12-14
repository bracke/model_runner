separate (Model_Runner.Framework.Qualified_Integration)
procedure Fence_Check (Item : Stores.Store; Bound : R.Item; Status : out E.Error_Info) is
   Names : constant Name_Lists.Vector := Stores.Names (Item, Results_Area);
   Receipt : Rs.Result;
   Held : R.Item;
   Wanted : constant Interfaces.Unsigned_64 := Interfaces.Unsigned_64'Value (R.Get (Bound, "fence"));

   function Receipt_Valid return Boolean is
     (Authority_Contracts.Request_Binding_Valid
        (Authority_Contracts.Integration, Held, Retained_Authorization => True)
      and then Length (Receipt.Retired) = 0 and then Rs.Identifier_Of (Receipt) = To_String (Receipt.Id)
      and then R.Entity_Id (Held) = To_String (Receipt.Provenance)
      and then R.Get (Held, "integration_operation") = To_String (Receipt.Provenance)
      and then R.Get (Held, "task") = To_String (Receipt.References)
      and then R.Get (Held, "authorization_reply") /= "");

   function Conflicts (Generation : Interfaces.Unsigned_64) return Boolean is
     (R.Get (Held, "issuer") = R.Get (Bound, "issuer")
      and then R.Get (Held, "lease_resource") = R.Get (Bound, "lease_resource")
      and then (Generation > Wanted
                or else (Generation = Wanted
                         and then R.Get (Held, "integration_operation") /= R.Get (Bound, "integration_operation"))));
begin
   Status := E.Success;
   if Natural (Names.Length) > Ops.Maximum_Operation_Results then
      Refuse ("qualified integration fence history is not completely available", Status);
      return;
   end if;
   for Name of Names loop
      Rs.Read (Item, Name, Receipt, Status);
      if E.Is_Error (Status) then
         return;
      elsif not Journal_Producer_Supported (Receipt) then
         Status := E.Make (E.Framework_Format_Unsupported);
         E.Add_Text (Status, "detail", "unsupported qualified integration fence journal producer");
         return;
      elsif To_String (Receipt.Producer) = Prefix & "authorized" then
         R.Parse (To_String (Receipt.Payload), "qualified integration fence", Held, Status);
         if E.Is_Error (Status) then
            return;
         elsif not Receipt_Valid then
            Refuse ("qualified integration fence evidence is unsupported or incomplete", Status);
            return;
         end if;
         declare
            Generation : constant Interfaces.Unsigned_64 := Interfaces.Unsigned_64'Value (R.Get (Held, "fence"));
         begin
            if Generation = 0 or else Image (Generation) /= R.Get (Held, "fence") then
               raise Constraint_Error;
            elsif Conflicts (Generation) then
               Refuse ("qualified integration lease fence is stale or already belongs to another operation", Status);
               return;
            end if;
         end;
      end if;
   end loop;
exception
   when Constraint_Error =>
      Refuse ("qualified integration fence is missing or noncanonical", Status);
end Fence_Check;
