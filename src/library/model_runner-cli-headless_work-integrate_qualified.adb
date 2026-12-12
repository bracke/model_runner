separate (Model_Runner.CLI.Headless_Work)
function Integrate_Qualified
  (Project_Directory : String; Value : QI.Claim; Status : out E.Error_Info) return String
is
   use type E.Error_Code;
   Producer : constant String := "model_runner.headless-qualified-integration/1/outcome";
   Schema : constant String := "model_runner.headless-qualified-integration-outcome";
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Checked : QI.Claim;
   Granted : QI.Permit;
   Candidate : Cn.Descriptor;
   Native_Execution : Cn.Execution;
   Workspace : Ws.Workspace;
   Report : W.Report;
   Found, Applied : Boolean := False;
   Previous, Outcome : Rec.Item;
   Original : Operation_View;
   Observed, Kept : E.Error_Info;

   function Close_With (Answer : String) return String is
   begin
      S.Close (Store);
      return Answer;
   end Close_With;

   function Cache_Matches (Receipt : Res.Result) return Boolean is
     (Length (Receipt.Retired) = 0 and then Res.Identifier_Of (Receipt) = To_String (Receipt.Id)
      and then Rec.Entity_Id (Outcome) = To_String (Value.Integration_Operation)
      and then Rec.Revision (Outcome) = 1 and then Rec.Field_Count (Outcome) = 6
      and then Rec.Get (Outcome, "project") = S.Project_Id (Store)
      and then Rec.Get (Outcome, "claim") = QI.Claim_JSON (Value)
      and then Rec.Get (Outcome, "task") = To_String (Receipt.References)
      and then Rec.Get (Outcome, "outcome") /= "" and then Rec.Has (Outcome, "diagnostic")
      and then (not Found or else Rec.Serialize (Previous) = Rec.Serialize (Outcome)));

   function Cache_Producer_Supported (Receipt : Res.Result) return Boolean is
     (Ada.Strings.Fixed.Index (To_String (Receipt.Producer), "model_runner.headless-qualified-integration/") /= 1
      or else To_String (Receipt.Producer) = Producer);

   procedure Find_Outcome is
      Names : constant Model_Runner.Framework.Name_Lists.Vector :=
        S.Names (Store, Model_Runner.Framework.Results_Area);
      Receipt : Res.Result;
   begin
      if Natural (Names.Length) > Operations.Maximum_Operation_Results then
         Status := E.Make (E.Framework_Limit_Exceeded);
         return;
      end if;
      for Name of Names loop
         Res.Read (Store, Name, Receipt, Status);
         if E.Is_Error (Status) then
            return;
         elsif not Cache_Producer_Supported (Receipt) then
            Status := E.Make (E.Framework_Format_Unsupported);
            return;
         elsif To_String (Receipt.Producer) = Producer
           and then Receipt.Provenance = Value.Integration_Operation
         then
            Rec.Parse (To_String (Receipt.Payload), "qualified headless outcome", Outcome, Status);
            if E.Is_Error (Status) then
               return;
            elsif Rec.Schema_Id (Outcome) /= Schema or else Rec.Schema_Version (Outcome) /= 1 then
               Status := E.Make (E.Framework_Format_Unsupported);
               return;
            elsif not Cache_Matches (Receipt)
            then
               Status := E.Make (E.Framework_Integrity_Failed);
               E.Add_Text (Status, "detail", "qualified integration outcome conflicts with its exact caller claim");
               return;
            end if;
            Previous := Outcome;
            Found := True;
         end if;
      end loop;
   end Find_Outcome;

   procedure Keep_Outcome (Answer : String; Native_Status : E.Error_Info) is
      Change : S.Transaction;
      Receipt : Res.Result;
   begin
      if Answer'Length > 65_536 then
         Status := E.Make (E.Framework_Limit_Exceeded);
         Kept := Status;
         return;
      end if;
      Outcome := Rec.Create (Schema, 1, To_String (Value.Integration_Operation), 1);
      Rec.Set (Outcome, "project", S.Project_Id (Store));
      Rec.Set (Outcome, "task", To_String (Native_Execution.Task_Id));
      Rec.Set (Outcome, "claim", QI.Claim_JSON (Value));
      Rec.Set (Outcome, "outcome", Answer);
      Rec.Set (Outcome, "error_code", Native_Status.Code'Image);
      Rec.Set (Outcome, "diagnostic", E.Text_Of (Native_Status, "detail"));
      Receipt :=
        (Kind => Res.Integration_Report, Producer => To_Unbounded_String (Producer),
         Summary => To_Unbounded_String ("qualified native integration outcome"),
         Payload => To_Unbounded_String (Rec.Serialize (Outcome)), Provenance => Value.Integration_Operation,
         References => Native_Execution.Task_Id, others => <>);
      Res.Add (Store, Change, Receipt, Kept);
      if E.Is_Ok (Kept) then
         S.Commit (Store, Change, Kept);
      end if;
      Status := (if E.Is_Error (Kept) then Kept else Native_Status);
   end Keep_Outcome;

   function Replay_Outcome return String is
      Code : constant E.Error_Code := E.Error_Code'Value (Rec.Get (Previous, "error_code"));
   begin
      if Code'Image /= Rec.Get (Previous, "error_code") then
         Status := E.Make (E.Framework_Integrity_Failed);
         return Error_JSON (Status);
      end if;
      Status := (if Code = E.No_Error then E.Success else E.Make (Code));
      if E.Is_Error (Status) then
         E.Add_Text (Status, "detail", Rec.Get (Previous, "diagnostic"));
      end if;
      return Rec.Get (Previous, "outcome");
   end Replay_Outcome;

   procedure Prepare_Integration is
   begin
      Cn.Read (Store, To_String (Value.Candidate_Id), Candidate, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Native_Execution := Cn.Execution_Of (Candidate);
      Ws.Read (Store, To_String (Native_Execution.Workspace_Id), Workspace, Status);
      if E.Is_Error (Status) then
         return;
      elsif To_String (Workspace.Status) /= "active" then
         Status := E.Make (E.Framework_Recovery_Required);
         E.Add_Text (Status, "detail", "qualified integration has no retained outcome for this ended workspace");
         return;
      end if;
      QI.Authorize (Store, Checked, Granted, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Read_Operation (Store, To_String (Value.Execution_Operation), Original, Status);
      if E.Is_Error (Status) then
         return;
      end if;
   end Prepare_Integration;

   procedure Apply_Integration is
   begin
      W.Take_In (Store, To_String (Native_Execution.Task_Id), Report, Status, Authority => Granted);
      Ws.Read (Store, To_String (Native_Execution.Workspace_Id), Workspace, Observed);
      if E.Is_Error (Observed) then
         Status := Observed;
         return;
      elsif To_String (Workspace.Status) /= "integrated" then
         if E.Is_Ok (Status) then
            Status := E.Make (E.Framework_Recovery_Required);
            E.Add_Text (Status, "detail", "native integration returned without a committed integration state");
         end if;
         return;
      end if;
      Applied := True;
   end Apply_Integration;

   function Verification_State return String is
      Core : constant String := Tk.Counts_As (Store, Tk.State_Of (Store, To_String (Native_Execution.Task_Id)));
   begin
      if E.Is_Ok (Status) and then Core = Tk.Image (Tk.Complete) and then Length (Report.Evidence_Id) /= 0 then
         return "succeeded";
      elsif Core = Tk.Image (Tk.Failed) or else Core = Tk.Image (Tk.Rejected) then
         return "failed";
      elsif Core in "complete" | "blocked" | "accepted" | "running" | "verification" | "candidate" | "cancelled" then
         return "unavailable";
      else
         return "unsupported";
      end if;
   end Verification_State;

   procedure Open_And_Find_Outcome is
   begin
      --  Immutable completed receipts remain readable during unrelated work.
      S.Open_To_Read (Store, Project_Directory, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Find_Outcome;
      if E.Is_Error (Status) or else Found then
         return;
      end if;
      S.Close (Store);
      --  The write path does no broad opening maintenance for unrelated tasks.
      S.Open (Store, Project_Directory, Recovery, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Find_Outcome;
   end Open_And_Find_Outcome;

begin
   --  Validate typed callers too, before opening or recovering native state.
   QI.Decode_Claim (QI.Claim_JSON (Value), Checked, Status);
   if E.Is_Error (Status) then
      return Error_JSON (Status);
   end if;
   Open_And_Find_Outcome;
   if E.Is_Error (Status) then
      return Close_With (Error_JSON (Status));
   elsif Found then
      return Close_With (Replay_Outcome);
   end if;
   Prepare_Integration;
   if E.Is_Error (Status) then
      return Close_With (Error_JSON (Status));
   end if;
   Apply_Integration;
   if not Applied then
      return Close_With (Error_JSON (Status));
   end if;
   declare
      Native_Status : E.Error_Info := Status;
      Verification : constant String := Verification_State;
      Answer : constant String :=
        "{""schema_version"":1,""kind"":""qualified-integration-outcome-v1"",""integration_operation"":"
        & Q (To_String (Value.Integration_Operation))
        & ",""execution_operation"":" & Q (To_String (Value.Execution_Operation))
        & ",""candidate_id"":" & Q (To_String (Value.Candidate_Id))
        & ",""project_identity"":" & Q (To_String (Native_Execution.Project_Id))
        & ",""task_id"":" & Q (To_String (Native_Execution.Task_Id))
        & ",""execution_generation"":" & Q (To_String (Native_Execution.Generation))
        & ",""workspace_id"":" & Q (To_String (Native_Execution.Workspace_Id))
        & ",""workspace_state"":""integrated"",""invocation_id"":" & Q (To_String (Native_Execution.Invocation_Id))
        & ",""qualification_id"":" & Q (To_String (Value.Qualification_Id))
        & ",""qualification_sha256"":" & Q (To_String (Value.Qualification_SHA256))
        & ",""coordinator_policy"":" & Q (To_String (Value.Coordinator_Policy))
        & ",""lease_resource"":" & Q (To_String (Value.Lease_Resource))
        & ",""lease_owner"":" & Q (To_String (Value.Lease_Owner))
        & ",""fence"":" & Q (Ada.Strings.Fixed.Trim (Value.Fence'Image, Ada.Strings.Both))
        & ",""verification_state"":" & Q (Verification)
        & ",""verification_id"":" & Q (To_String (Report.Evidence_Id))
        & ",""native"":" & Snapshot_JSON
          (Store, To_String (Native_Execution.Task_Id), To_String (Value.Execution_Operation), "integrated",
           To_String (Original.Outcome_Id)) & "}";
   begin
      if Verification = "unsupported" then
         Native_Status := E.Make (E.Framework_Format_Unsupported);
      end if;
      Keep_Outcome (Answer, Native_Status);
      if E.Is_Error (Kept) then
         return Close_With (Error_JSON (Status));
      end if;
      return Close_With (Answer);
   end;
exception
   when Constraint_Error =>
      S.Close (Store);
      Status := E.Make (E.Framework_Format_Unsupported);
      E.Add_Text (Status, "detail", "qualified integration contains an unsupported native outcome contract");
      return Error_JSON (Status);
end Integrate_Qualified;
