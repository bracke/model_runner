separate (Model_Runner.Framework.Qualified_Recovery)
procedure Fence_Check (Item : Stores.Store; Bound : R.Item; Status : out E.Error_Info) is
   Names : constant Name_Lists.Vector := Stores.Names (Item, Results_Area);
   Receipt : Rs.Result;
   Held : R.Item;
   Wanted : constant Interfaces.Unsigned_64 := Interfaces.Unsigned_64'Value (R.Get (Bound, "fence"));

   procedure Check_One (Recovery : Boolean) is
      Operation_Key : constant String := (if Recovery then "recovery_operation" else "integration_operation");
      Schema : constant String := "model_runner.qualified-" & (if Recovery then "recovery" else "integration")
        & "-request";
      Generation : Interfaces.Unsigned_64;

      function Header_Valid return Boolean
      is (R.Schema_Id (Held) = Schema and then R.Schema_Version (Held) = 1 and then R.Revision (Held) = 1
          and then R.Field_Count (Held) = (if Recovery then 25 else 22)
          and then R.Entity_Id (Held) = To_String (Receipt.Provenance)
          and then R.Get (Held, Operation_Key) = To_String (Receipt.Provenance));

      function Receipt_Valid return Boolean
      is (Length (Receipt.Retired) = 0 and then Rs.Identifier_Of (Receipt) = To_String (Receipt.Id)
          and then R.Get (Held, "task") = To_String (Receipt.References)
          and then R.Get (Held, "authorization_reply") /= "");

      function Conflicts return Boolean
      is (R.Get (Held, "issuer") = R.Get (Bound, "issuer")
          and then R.Get (Held, "lease_resource") = R.Get (Bound, "lease_resource")
          and then (Generation > Wanted or else
                    (Generation = Wanted and then
                       (not Recovery or else R.Get (Held, Operation_Key) /= R.Get (Bound, "recovery_operation")))));
   begin
      R.Parse (To_String (Receipt.Payload), "native recovery fence history", Held, Status);
      if E.Is_Error (Status) then
         return;
      elsif not Header_Valid or else not Receipt_Valid then
         Refuse ("native recovery fence history is unsupported or incomplete", Status);
         return;
      end if;
      Generation := Interfaces.Unsigned_64'Value (R.Get (Held, "fence"));
      if Generation = 0 or else Image (Generation) /= R.Get (Held, "fence") then
         raise Constraint_Error;
      elsif Conflicts then
         Refuse ("recovery lease fence is stale or already belongs to another operation", Status);
      end if;
   end Check_One;
begin
   Status := E.Success;
   if Natural (Names.Length) > Headless_Operations.Maximum_Operation_Results then
      Refuse ("native recovery fence history exceeds its complete bound", Status);
      return;
   end if;
   for Name of Names loop
      Rs.Read (Item, Name, Receipt, Status);
      if E.Is_Error (Status) then
         return;
      elsif not Producer_Supported (Receipt) then
         Status := E.Make (E.Framework_Format_Unsupported);
         return;
      elsif To_String (Receipt.Producer) = Prefix & "authorized" then
         Check_One (Recovery => True);
      elsif To_String (Receipt.Producer) = "model_runner.qualified-integration/1/authorized" then
         Check_One (Recovery => False);
      end if;
      if E.Is_Error (Status) then
         return;
      end if;
   end loop;
exception
   when Constraint_Error =>
      Refuse ("native recovery fence history is missing or noncanonical", Status);
end Fence_Check;
