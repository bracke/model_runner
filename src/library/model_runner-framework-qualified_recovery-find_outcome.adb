separate (Model_Runner.Framework.Qualified_Recovery)
procedure Find_Outcome
  (Item : Stores.Store; Operation : String; Value : out R.Item; Found : out Boolean; Status : out E.Error_Info)
is
   Names : Name_Lists.Vector;
   Receipt : Rs.Result;
   Next, Bound : R.Item;
   Historical, Previous : Unbounded_String;

   function Receipt_Valid return Boolean
   is (Receipt.Kind = Rs.Integration_Report and then Length (Receipt.Retired) = 0
       and then Rs.Identifier_Of (Receipt) = To_String (Receipt.Id)
       and then R.Schema_Id (Next) = Outcome_Schema and then R.Schema_Version (Next) = 1
       and then R.Revision (Next) = 1 and then R.Entity_Id (Next) = Operation and then R.Field_Count (Next) = 8
       and then R.Get (Next, "project") = Stores.Project_Id (Item)
       and then R.Get (Next, "task") = To_String (Receipt.References)
       and then (not Found or else To_String (Previous) = R.Serialize (Next)));

   procedure Check_Binding is
      Authorization : R.Item;
      Present : Boolean;
      Decision : AC.Decision;
   begin
      Read_Authorization (Item, Operation, Historical, Status);
      if E.Is_Error (Status) then
         return;
      elsif R.Get (Next, "request") /= To_String (Historical) then
         Refuse ("native recovery outcome substitutes its original retained authorization", Status);
         return;
      end if;
      R.Parse (To_String (Historical), "completed native recovery request", Bound, Status);
      if E.Is_Ok (Status) then
         if R.Get (Next, "request_sha256") /= AC.Request_SHA256 (AC.Recovery, Bound)
           or else R.Get (Next, "task") /= R.Get (Bound, "task") or else not R.Has (Next, "diagnostic")
         then
            Refuse ("native recovery outcome substitutes request identity or native task", Status);
            return;
         end if;
         Find (Item, "authorized", Operation, Authorization, Present, Status);
         if E.Is_Error (Status) then
            return;
         elsif not Present then
            Refuse ("native recovery outcome has no original authority reply", Status);
            return;
         end if;
         AC.Decode_Historical_Decision
           (AC.Recovery, R.Get (Authorization, "authorization_reply"), R.Get (Next, "request_sha256"),
            R.Get (Bound, "issuer"), Decision, Status);
         if E.Is_Ok (Status) then
            Validate_Outcome (Next, Bound, To_String (Decision.Authorization_Id), Status);
         end if;
      end if;
   end Check_Binding;
begin
   Found := False;
   Status := E.Success;
   if not Stores.Is_Open (Item) then
      Refuse ("recovery outcome replay requires an open native store", Status);
      return;
   end if;
   Names := Stores.Names (Item, Results_Area);
   if Natural (Names.Length) > Headless_Operations.Maximum_Operation_Results then
      Refuse ("recovery outcome history exceeds its complete bound", Status);
      return;
   end if;
   for Name of Names loop
      Rs.Read (Item, Name, Receipt, Status);
      if E.Is_Error (Status) then
         return;
      elsif not Producer_Supported (Receipt) then
         Status := E.Make (E.Framework_Format_Unsupported);
         return;
      elsif To_String (Receipt.Producer) = Prefix & "outcome" and then To_String (Receipt.Provenance) = Operation then
         R.Parse (To_String (Receipt.Payload), "immutable native recovery outcome", Next, Status);
         if E.Is_Error (Status) then
            return;
         elsif not Receipt_Valid then
            Refuse ("immutable native recovery outcome is retired, conflicting or incomplete", Status);
            return;
         end if;
         Check_Binding;
         if E.Is_Error (Status) then
            return;
         end if;
         Value := Next;
         Previous := To_Unbounded_String (R.Serialize (Next));
         Found := True;
      end if;
   end loop;
exception
   when Constraint_Error =>
      Found := False;
      Refuse ("immutable native recovery outcome is malformed or incompatible", Status);
end Find_Outcome;
