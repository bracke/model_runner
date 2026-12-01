separate (Model_Runner.Framework.Work)
procedure Open_Child
  (Host     : in out Child_Host;
   Role     : String;
   Need     : String;
   Brief    : String;
   Retry_Of : String;
   Child_Id : out Ada.Strings.Unbounded.Unbounded_String;
   Context  : out Ada.Strings.Unbounded.Unbounded_String;
   Budget   : out Natural;
   Status   : out Model_Runner.Errors.Error_Info;
   Left     : Natural := Natural'Last;
   Documents_Only : Boolean := False;
   Inputs   : Name_Lists.Vector := Name_Lists.Empty_Vector)
is
   Change  : Stores.Transaction;
   Parent  : constant String := Current (Host);
   Owner   : Agents.Agent;
   Read    : E.Error_Info := E.Success;
   Named   : constant String :=
     (if Trim (Role) = "" then "helper" else Ada.Characters.Handling.To_Lower (Trim (Role)));
   Obliged : constant Agents.Obligation :=
     (if Need = "optional" then Agents.Optional
      elsif Need = "advisory" then Agents.Advisory
      else Agents.Required);
begin
   Child_Id := Null_Unbounded_String;
   Context := Null_Unbounded_String;
   Budget := 0;

   --  Half of what its parent has left: a child that could spend all of
   --  it would leave its parent nothing to finish with.
   Agents.Read (Host.Item.all, Parent, Owner, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   --  And of what its run has left now: what the parent generated is
   --  charged to its record only when it ends.
   Budget := (if Owner.Used >= Owner.Budget then 0
              else Natural'Min (Owner.Budget - Owner.Used, Left) / 2);
   if Budget = 0 then
      Status := E.Make (E.Framework_Limit_Exceeded);
      E.Add_Text (Status, "name", Parent);
      E.Add_Text (Status, "detail", "it has no tokens left to give a child");
      return;
   end if;

   --  As the project allows its work now, not only as it did when the
   --  parent started: a /reconfigure that took create_children away stops
   --  helpers at once, as it stops writes and checks (May, Holds_Now).
   if not May (Host, Permissions.Create_Children) then
      Status := E.Make (E.Framework_Permission_Denied);
      E.Add_Text (Status, "name", Parent);
      E.Add_Text (Status, "detail", "it may not make helpers");
      Budget := 0;
      return;
   end if;

   Agents.Spawn_Child
     (Host.Item.all, Change, Parent, Named, Obliged, Permissions.Unrestricted, Budget,
      Child_Id, Status, Retry_Of => Retry_Of,
      Run_Limits => (if Host.Limits_Frozen then Host.Limits'Access else null));
   if E.Is_Ok (Status) then
      Stores.Commit (Host.Item.all, Change, Status);
   end if;
   if E.Is_Error (Status) then
      Child_Id := Null_Unbounded_String;
      Budget := 0;
      return;
   end if;
   Host.Open.Append (To_String (Child_Id));
   --  Its time, as its tokens: half of what its parent has left. With all
   --  of it, an Inkling helper asked for an optional review wandered 280
   --  to 550 s, and its parent ran out of time, its edit made but its
   --  report not.
   declare
      use type Ada.Calendar.Time;
   begin
      Host.Ends.Append
        (if Host.Bounded then Ada.Calendar.Clock + Time_Left (Host) / 2 else Host.Deadline);
   end;
   Host.Opened.Append (Ada.Calendar.Clock);
   --  Its calls set by its role's profile, where the project maps one, by
   --  the documents profile where it writes documents alone, and by its
   --  parent's otherwise; recovery where it is run for one that failed --
   --  set as its parent then, thinking being what a retry may need --
   --  analysis where it may write nothing: by what its role is granted,
   --  not by the words a model named it with.
   Host.Policies.Append
     (Inference_Policy.For_Child
        (Host.Item.all, Selection_Now (Host), Named, Documents_Only => Documents_Only and then Retry_Of = ""));
   declare
      Held   : Agents.Agent;
      Got    : E.Error_Info;
      Writes : Boolean := True;
   begin
      Agents.Read (Host.Item.all, To_String (Child_Id), Held, Got);
      if E.Is_Ok (Got) then
         Writes := Holds_Now (Host, Held, Permissions.Write_Source)
                   or else Holds_Now (Host, Held, Permissions.Write_Specs);
      end if;
      Host.Doing.Append
        (if Retry_Of /= "" then Inference_Policy.Failure_Recovery
         elsif Writes then Inference_Policy.Task_Work
         else Inference_Policy.Verification_Analysis);
   end;

   --  A context of its own -- the task it helps with and what it is
   --  asked, nothing of the conversation it was asked from -- with its
   --  manifest kept and its invocation recorded before it is made.
   declare
      Made   : Framework.Context.Built;
      Called : Unbounded_String;

      --  Whether it may change files: one that may not is told to read and
      --  answer, as a root that may write nothing is.
      function Child_Writes return Boolean is
         Held : Agents.Agent;
         Got  : E.Error_Info;
      begin
         Agents.Read (Host.Item.all, To_String (Child_Id), Held, Got);
         return E.Is_Error (Got)
           or else Holds_Now (Host, Held, Permissions.Write_Source)
           or else Holds_Now (Host, Held, Permissions.Write_Specs);
      end Child_Writes;

      --  What it may do, told it as the root agent is told: where it
      --  may write, whether it may make helpers or propose work.
      function Child_Allowed return String is
         Held : Agents.Agent;
         Got  : E.Error_Info;
         Said : Unbounded_String;

         --  Its tools as its calls are judged: checks by the profile the
         --  run resolved and the authority held now (May_Check), as the
         --  host that runs it decides them, not as the configuration says
         --  them since.
         Offered : Model_Runner.Tools.Registry.Capabilities :=
           Tools_Of (Host.Item.all, To_String (Child_Id), To_String (Host.Task_Id));
      begin
         Offered (Model_Runner.Tools.Registry.Project_Checks) :=
           Offered (Model_Runner.Tools.Registry.Project_Checks)
           and then May_Check (Host, Task_Profile (Host));
         Agents.Read (Host.Item.all, To_String (Child_Id), Held, Got);
         if E.Is_Error (Got) then
            return "";
         end if;
         --  Only what a tool of its own uses: a permission it has no
         --  tool for -- the network, proposing work -- is no use told.
         for Line of Lines_Of (Permissions.Image (Held.Allowed)) loop
            declare
               Word : constant String := Trim (Line);
            begin
               if Word /= ""
                 and then (Ada.Strings.Fixed.Index (Word, "read_") = Word'First
                           or else Ada.Strings.Fixed.Index (Word, "write_") = Word'First
                           or else Ada.Strings.Fixed.Index (Word, "run_") = Word'First
                           or else Ada.Strings.Fixed.Index (Word, "create_children") = Word'First)
               then
                  Append (Said, (if Said = Null_Unbounded_String then "" else ", ")
                          & Permissions.In_Words (Word));
               end if;
            end;
         end loop;
         begin
            return ASCII.LF & "## What you may do" & ASCII.LF
              & "Your tools -- these and no others: "
              & Model_Runner.Tools.Registry.Offered_Names (Offered)
              & "." & ASCII.LF
              & "You may " & (if Said = Null_Unbounded_String then "only read what you are given"
                              else To_String (Said))
              & "." & ASCII.LF
              & (if Permissions.Allows (Held.Allowed, Permissions.Write_Source)
                   or else Permissions.Allows (Held.Allowed, Permissions.Write_Specs)
                 then "Change only the files you may write."
                 else "Change no file: read, and report.")
              & (if Permissions.Allows (Held.Allowed, Permissions.Create_Children) then ""
                 else " You may not make helpers of your own.")
              & " Work you find beyond your part goes in your findings, for the agent that"
              & " asked to propose."
              & ASCII.LF;
         end;
      end Child_Allowed;
   begin
      Framework.Context.Build_Brief
        (Host.Item.all, To_String (Host.Task_Id), Host.Model,
         Child_Opening (Named),
         Brief, Made, Read,
         Instructions => Child_Instructions
                           (May_Write => Child_Writes, May_Check => May_Check (Host, Task_Profile (Host)))
                         & Child_Allowed,
         Inputs => Inputs, Tree => (if Host.Apart then To_String (Host.Tree) else ""));
      if E.Is_Ok (Read) then
         Framework.Context.Keep (Host.Item.all, Change, Made, Read);
      end if;
      if E.Is_Ok (Read) then
         Invocations.Start
           (Host.Item.all, Change, To_String (Child_Id), To_String (Host.Task_Id),
            Generation_Of (Host.Item.all, To_String (Host.Task_Id)),
            To_String (Host.Model.Id), Framework.Context.Manifest_Id (Made),
            Tool_Policy (Host.Item.all, To_String (Child_Id), Host.Max_Calls,
                         To_String (Host.Task_Id)),
            Child_Claim, Called, Read,
            Resource_Class => To_String (Host.Model.Resource_Class),
            --  The run that asked for it, and the call it asked by: the
            --  latest that run recorded.
            Parent         => (if Host.Calls.Is_Empty then "" else Host.Calls.Last_Element),
            Parent_Call    =>
              (if Host.Calls.Is_Empty then 0
               else Invocations.Calls_Made (Host.Item.all, Host.Calls.Last_Element)),
            Resolved       => Inference_Policy.Selection_Lines (Selection_Now (Host)));
         if E.Is_Ok (Read) then
            Agents.Record_Holding
              (Host.Item.all, Change, To_String (Child_Id), "", To_String (Called), Read);
         end if;
      end if;
      if E.Is_Ok (Read) then
         Stores.Commit (Host.Item.all, Change, Read);
      end if;

      --  Not made after all: the child ends failed, and is no longer the
      --  one working -- its parent goes on as itself, charged and held
      --  as itself, with nothing left open in its name.
      if E.Is_Error (Read) then
         --  Cancelled, not failed: it never worked, and a helper the
         --  model was told was not made holds nothing up.
         --  Its budget given back to its parent as a cancellation gives it,
         --  so a helper never made costs nothing; and not kept, that is
         --  the work's record not kept, and said so at its end.
         declare
            Ended   : E.Error_Info;
            Close   : Stores.Transaction;
            Stopped : Name_Lists.Vector;
         begin
            Agents.Cancel (Host.Item.all, Close, To_String (Child_Id), Stopped, Ended,
                           Why => "it could not be started: " & Why_Of (Read));
            if E.Is_Ok (Ended) then
               Stores.Commit (Host.Item.all, Close, Ended);
            end if;
            Keep_Unkept (Host, Ended);
         end;
         Host.Open.Delete_Last;
         Host.Opened.Delete_Last;
         Host.Ends.Delete_Last;
         Drop_Policy (Host);
         Child_Id := Null_Unbounded_String;
         Budget := 0;
         Status := Read;
         return;
      end if;
      Host.Calls.Append (To_String (Called));
      Context := To_Unbounded_String (Framework.Context.Rendered (Made));
   end;
end Open_Child;
