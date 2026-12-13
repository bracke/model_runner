separate (Model_Runner.Framework.Qualified_Recovery)
procedure Prepare
  (Item : in out Stores.Store; Granted : in out Permit; Status : out E.Error_Info)
is
   Originals : IP.Descriptor;
   Change : Stores.Transaction;
   Found : Boolean;
   Task_Id : constant String := R.Get (Granted.Request, "task");
   Before : Unbounded_String;
   Changed : Name_Lists.Vector;
   Permissions : constant Transitions.Permissions :=
     [Transitions.Ordinary => True, Transitions.Reopen => True, others => False];

   procedure Move_To (Next : String) is
   begin
      Tasks.Move
        (Item, Change, Task_Id, Next,
         "failed independent verification " & R.Get (Granted.Request, "failure_id")
         & "; separately authorized recovery " & R.Get (Granted.Request, "recovery_operation"),
         Granted => Permissions, Status => Status, Actor => Transitions.User);
   end Move_To;

   procedure Invalidate_Completion is
      Core : constant String := Tasks.Counts_As (Item, To_String (Before));
   begin
      if Core = "complete" then
         for Next of Name_Lists.Vector'(["accepted", "blocked", "failed"]) loop
            Move_To (Next);
            if E.Is_Error (Status) then
               return;
            end if;
         end loop;
      elsif Core /= "failed" then
         Move_To ("failed");
      end if;
   end Invalidate_Completion;

   procedure Stage_Preparation is
      Value : R.Item := R.Create
        ("model_runner.qualified-recovery-preparation", 1, R.Get (Granted.Request, "recovery_operation"), 1);
      Receipt : Rs.Result;
   begin
      R.Set (Value, "request", R.Serialize (Granted.Request));
      R.Set (Value, "request_sha256", AC.Request_SHA256 (AC.Recovery, Granted.Request));
      R.Set (Value, "previous_state", To_String (Before));
      R.Set (Value, "state", "failed");
      Receipt :=
        (Kind => Rs.Analysis, Producer => To_Unbounded_String (Prefix & "prepared"),
         Summary => To_Unbounded_String ("native failure retained before separately authorized source recovery"),
         Payload => To_Unbounded_String (R.Serialize (Value)),
         Provenance => To_Unbounded_String (R.Get (Granted.Request, "recovery_operation")),
         References => To_Unbounded_String (Task_Id), others => <>);
      Rs.Add (Item, Change, Receipt, Status);
   end Stage_Preparation;

   procedure Commit_Preparation is
   begin
      Before := To_Unbounded_String (Tasks.State_Of (Item, Task_Id));
      Invalidate_Completion;
      if E.Is_Error (Status) then
         return;
      end if;
      Stage_Preparation;
      if E.Is_Error (Status) then
         return;
      elsif not Deadline_Holds (Granted) then
         Change := Stores.No_Changes;
         Refuse ("recovery authority expired before native preparation could commit", Status);
         return;
      end if;
      Stores.Commit (Item, Change, Status);
   end Commit_Preparation;
begin
   Granted.Prepared := False;
   Check (Item, Granted, Originals, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   Read_Preparation (Item, Granted.Request, Found, Status);
   if E.Is_Error (Status) then
      return;
   elsif Found and then Tasks.Counts_As (Item, Tasks.State_Of (Item, Task_Id)) /= "failed" then
      Refuse ("native recovery preparation no longer has its retained failed task state", Status);
      return;
   elsif not Found then
      Commit_Preparation;
   end if;
   if E.Is_Error (Status) then
      return;
   end if;
   --  This reads committed native task state. No source file has been restored, even if reevaluation fails.
   Verification.Reevaluate_Requirements (Item, Change, Changed, Status);
   if E.Is_Ok (Status) then
      Stores.Commit (Item, Change, Status);
   end if;
   if E.Is_Ok (Status) then
      Granted.Prepared := True;
      Check (Item, Granted, Originals, Status);
      if E.Is_Error (Status) then
         Granted.Prepared := False;
      end if;
   end if;
exception
   when Constraint_Error | Ada.Directories.Name_Error | Ada.Directories.Use_Error =>
      Granted.Prepared := False;
      Refuse ("native recovery preparation or lifecycle evidence is unavailable", Status);
end Prepare;
