separate (Model_Runner.Framework.Qualified_Integration)
procedure Ask
  (Item : Stores.Store; Bound : R.Item; Candidate : Candidates.Descriptor;
   Payload : out Unbounded_String; Status : out E.Error_Info)
is
   Roots : Name_Lists.Vector;
begin
   Roots.Append (Candidates.Source_Root (Item, Candidate));
   Roots.Append (R.Get (Bound, "workspace_directory"));
   Authority_Exchange.Run (Item, Authority_Contracts.Integration, Bound, Roots, Payload, Status);
end Ask;
