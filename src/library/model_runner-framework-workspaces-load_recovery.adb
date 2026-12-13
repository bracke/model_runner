separate (Model_Runner.Framework.Workspaces)
procedure Load_Recovery
  (Item : Stores.Store; Operation : String; Value : out Recovery_Context; Status : out E.Error_Info)
is
   Raw : Unbounded_String;
   Candidate : Model_Runner.Framework.Candidates.Descriptor;
   Originals : Integration_Preimages.Descriptor;
begin
   Value := (others => <>);
   Qualified_Recovery.Read_Recovery_Evidence (Item, Operation, Raw, Candidate, Originals, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   Records.Parse (To_String (Raw), "actual native recovery request", Value.Binding, Status);
   if E.Is_Ok (Status) then
      Records.Parse (Integration_Preimages.Encoded (Originals), "actual native originals", Value.Originals, Status);
   end if;
   if E.Is_Ok (Status) then
      Records.Parse
        (Model_Runner.Framework.Candidates.Encoded (Candidate), "actual native candidate", Value.Candidate, Status);
   end if;
   if E.Is_Error (Status) then
      return;
   end if;
   Value.Home := To_Unbounded_String (Journal_Of (Item, "recovery-" & Operation) & ".control");
   Value.Candidate_Descriptor := Candidate;
   Value.Original_Root := To_Unbounded_String (Integration_Preimages.Source_Root (Item, Originals));
   for Index in 1 .. Natural'Value (Records.Get (Value.Candidate, "file_count")) loop
      declare
         Prefix : constant String := "file." & Image (Index) & ".";
      begin
         Value.Candidate_Index.Insert (Records.Get (Value.Candidate, Prefix & "path"), Prefix);
      end;
   end loop;
   for Index in 1 .. Natural'Value (Records.Get (Value.Originals, "file_count")) loop
      declare
         Path : constant String := Records.Get (Value.Originals, Recovery_Key (Index, "path"));
         Present : constant Boolean := Records.Get (Value.Originals, Recovery_Key (Index, "applied_mode")) /= "absent";
      begin
         if Present /= Value.Candidate_Index.Contains (Path) then
            Recovery_Refused ("retained applied permissions disagree with the actual candidate inventory", Status);
            return;
         end if;
      end;
   end loop;
exception
   when Constraint_Error | Dirs.Name_Error | Dirs.Use_Error =>
      Recovery_Refused ("native recovery retention cannot be resolved completely", Status);
end Load_Recovery;
