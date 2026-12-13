separate (Model_Runner.Framework.Workspaces)
procedure Read_Recovery_Plan
  (Item : Stores.Store; Value : in out Recovery_Context; Status : out E.Error_Info)
is
   Names : constant Name_Lists.Vector := Stores.Names (Item, Results_Area);
   Receipt : Results.Result;
   Found : Boolean := False;
   Count : constant Natural := Natural'Value (Records.Get (Value.Originals, "file_count"));
   Operation : constant String := Records.Get (Value.Binding, "recovery_operation");
   use type Results.Result_Kind;

   function Receipt_Valid return Boolean
   is (Receipt.Kind = Results.Analysis and then Length (Receipt.Retired) = 0
       and then Results.Identifier_Of (Receipt) = To_String (Receipt.Id)
       and then To_String (Receipt.References) = Records.Get (Value.Binding, "task"));

   function Header_Valid return Boolean
   is (Records.Schema_Id (Value.Plan) = "model_runner.qualified-recovery-journal"
       and then Records.Schema_Version (Value.Plan) = 1 and then Records.Revision (Value.Plan) = 1
       and then Records.Entity_Id (Value.Plan) = Operation and then Records.Field_Count (Value.Plan) = 5 + 2 * Count
       and then Records.Get (Value.Plan, "file_count") = Image (Count)
       and then Records.Get (Value.Plan, "preimage_sha256") = Records.Get (Value.Binding, "preimage_sha256")
       and then Records.Get (Value.Plan, "request_sha256") =
         Authority_Contracts.Request_SHA256 (Authority_Contracts.Recovery, Value.Binding));

   procedure Check_Identities is
   begin
      if Recovery_Identity (Records.Get (Value.Binding, "project_directory")) = ""
        or else Recovery_Identity (Records.Get (Value.Binding, "project_directory")) /=
          Records.Get (Value.Plan, "root_identity")
        or else Recovery_Identity (To_String (Value.Home)) = ""
        or else Recovery_Identity (To_String (Value.Home)) /= Records.Get (Value.Plan, "control_identity")
      then
         Recovery_Refused ("native recovery project or private control directory identity changed", Status);
         return;
      end if;
      for Index in 1 .. Count loop
         declare
            Path : constant String := Records.Get (Value.Originals, Recovery_Key (Index, "path"));
            Expected : constant String := Records.Get (Value.Plan, Recovery_Key (Index, "after_identity"));
            Before : constant String := Records.Get (Value.Plan, Recovery_Key (Index, "before_identity"));
            Present : constant Boolean :=
              Records.Get (Value.Originals, Recovery_Key (Index, "applied_mode")) /= "absent";
         begin
            if Present /= (Before /= "") then
               Recovery_Refused ("native recovery before-entry ownership evidence is incomplete", Status);
               return;
            end if;
            if Records.Get (Value.Originals, Recovery_Key (Index, "present")) = "true"
              and then (Expected = "" or else Recovery_Identity (Recovery_Path (Value, "witness", Path)) /= Expected)
            then
               Recovery_Refused ("native recovery publication ownership evidence is missing or substituted", Status);
               return;
            end if;
         end;
      end loop;
   end Check_Identities;
begin
   Status := E.Success;
   if Natural (Names.Length) > 100_000 then
      Recovery_Refused ("native recovery journal inventory exceeds its complete bound", Status);
      return;
   end if;
   for Name of Names loop
      Results.Read (Item, Name, Receipt, Status);
      if E.Is_Error (Status) then
         return;
      elsif To_String (Receipt.Producer) = Recovery_Producer and then To_String (Receipt.Provenance) = Operation then
         if Found or else not Receipt_Valid then
            Recovery_Refused ("native recovery physical journal is retired, conflicting or mismatched", Status);
            return;
         end if;
         Records.Parse (To_String (Receipt.Payload), "native recovery physical ownership", Value.Plan, Status);
         if E.Is_Error (Status) then
            return;
         elsif not Header_Valid then
            Recovery_Refused ("native recovery physical journal does not bind the exact retained request", Status);
            return;
         end if;
         Found := True;
      end if;
   end loop;
   if not Found then
      Recovery_Refused ("native recovery has no committed physical ownership plan", Status);
   else
      Check_Identities;
   end if;
end Read_Recovery_Plan;
