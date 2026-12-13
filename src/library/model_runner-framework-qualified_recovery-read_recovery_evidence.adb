separate (Model_Runner.Framework.Qualified_Recovery)
procedure Read_Recovery_Evidence
  (Item : Stores.Store; Recovery_Operation : String;
   Request : out Unbounded_String; Candidate : out Candidates.Descriptor;
   Originals : out IP.Descriptor; Status : out E.Error_Info)
is
   Historical, Original_Authorization, Source : Unbounded_String;
   Bound, Original, Preimage, Outcome : R.Item;
   Next_Candidate, Empty_Candidate : Candidates.Descriptor;
   Next_Originals, Empty_Originals : IP.Descriptor;
   Execution : Candidates.Execution;

   procedure Read_Original is
   begin
      R.Parse (R.Get (Bound, "integration_request"), "retained original native request", Original, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Qualified_Integration.Read_Authorization
        (Item, R.Get (Bound, "integration_operation"), Original_Authorization, Status);
      if E.Is_Ok (Status) then
         if To_String (Original_Authorization) /= R.Serialize (Original)
           or else AC.Request_SHA256 (AC.Integration, Original) /= R.Get (Bound, "integration_request_sha256")
         then
            Refuse ("retained recovery does not bind the actual original integration authorization", Status);
         end if;
      end if;
   end Read_Original;

   procedure Read_Original_Bytes is
   begin
      IP.Read (Item, R.Get (Bound, "integration_operation"), Next_Originals, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      R.Parse (IP.Encoded (Next_Originals), "retained native recovery originals", Preimage, Status);
      if E.Is_Ok (Status) then
         if IP.Identity (Next_Originals) /= R.Get (Bound, "preimage_sha256")
           or else R.Get (Preimage, "request") /= To_String (Original_Authorization)
           or else R.Get (Preimage, "request_sha256") /= R.Get (Bound, "integration_request_sha256")
         then
            Refuse ("retained native original bytes bind different recovery evidence", Status);
         end if;
      end if;
   end Read_Original_Bytes;

   procedure Read_Candidate is
   begin
      Candidates.Read (Item, R.Get (Original, "candidate"), Next_Candidate, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Execution := Candidates.Execution_Of (Next_Candidate);
      if To_String (Execution.Project_Id) /= R.Get (Bound, "project")
        or else To_String (Execution.Task_Id) /= R.Get (Bound, "task")
        or else To_String (Execution.Generation) /= R.Get (Bound, "generation")
        or else To_String (Execution.Workspace_Id) /= R.Get (Bound, "workspace")
        or else To_String (Execution.Invocation_Id) /= R.Get (Bound, "invocation")
      then
         Refuse ("retained recovery candidate binds a different native execution", Status);
      end if;
   end Read_Candidate;

   procedure Read_Outcome is
   begin
      Read_Integration_Outcome (Item, Original, Outcome, Source, Status);
      if E.Is_Ok (Status) then
         if GNAT.SHA256.Digest (R.Get (Outcome, "outcome")) /= R.Get (Bound, "integration_outcome_sha256")
           or else To_String (Source) /= R.Get (Bound, "integrated_source")
         then
            Refuse ("retained recovery refers to a different actual integration outcome", Status);
         end if;
      end if;
   end Read_Outcome;
begin
   Request := Null_Unbounded_String;
   Candidate := Empty_Candidate;
   Originals := Empty_Originals;
   Read_Authorization (Item, Recovery_Operation, Historical, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   R.Parse (To_String (Historical), "retained native recovery authorization", Bound, Status);
   if E.Is_Ok (Status) then
      Read_Original;
   end if;
   if E.Is_Ok (Status) then
      Read_Original_Bytes;
   end if;
   if E.Is_Ok (Status) then
      Read_Candidate;
   end if;
   if E.Is_Ok (Status) then
      Read_Outcome;
   end if;
   if E.Is_Ok (Status) then
      Request := Historical;
      Candidate := Next_Candidate;
      Originals := Next_Originals;
   end if;
exception
   when Constraint_Error | Ada.Directories.Name_Error | Ada.Directories.Use_Error =>
      Request := Null_Unbounded_String;
      Candidate := Empty_Candidate;
      Originals := Empty_Originals;
      Refuse ("retained native recovery evidence is unavailable or incompatible", Status);
end Read_Recovery_Evidence;
