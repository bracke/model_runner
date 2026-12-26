with Model_Runner.Race_Points;

separate (Model_Runner.Framework.Work)
procedure Execute_Work
  (Item     : aliased in out Stores.Store;
   Task_Id  : String;
   Runner   : Agent_Runner'Class;
   Model    : Context.Model_Profile;
   Result   : out Report;
   Status   : out Model_Runner.Errors.Error_Info;
   Starting : access procedure (Agent_Id, Manifest_Id, Invocation_Id : String) := null)
is
   Change  : Stores.Transaction;
   Project : constant String :=
     Ada.Directories.Containing_Directory (Stores.Root (Item));
   Built   : Context.Built;
   Answer  : Unbounded_String;
   Ran     : E.Error_Info;
   Said    : Invocations.Claims;
   Held    : E.Error_Info;

   --  The state files an agent run as a process of its own changed, put
   --  back as they were: the project's state is the harness's to change.
   Tampered : Name_Lists.Vector;

   --  What of it could not be put back, each with why.
   Tamper_Left : Name_Lists.Vector;

   --  What it wrote that it may not, put back as it was; and what could
   --  not be, each with why.
   Put_Back_Files : Name_Lists.Vector;
   Not_Put_Back   : Name_Lists.Vector;

   --  Parts it asked for, made proposals of their own as its agent may
   --  not make children.
   Parts_Proposed : Name_Lists.Vector;

   --  The result its answer was kept as, which its end names.
   Last_Result : Unbounded_String;

   --  The parts its answer split the task into, as candidate children,
   --  how many it may have, and why not more.
   Split_Into  : Name_Lists.Vector;
   Split_Room  : Natural := Natural'Last;
   Split_Why   : Unbounded_String;

   --  What an earlier attempt left changed in the project, which this
   --  one may say it changed though it did not touch it again.
   function Changed_Before return Name_Lists.Vector is
      Held : Records.Item;
      Read : E.Error_Info;
   begin
      Stores.Read (Item, Tasks_Area, Task_Id & ".state", Held, Read);
      --  None where a restore undid it: put back out of the project, it was
      --  taken for this attempt's work again, and its holder named anew.
      return (if E.Is_Ok (Read) and then Records.Get (Held, "undone_by") = ""
              then Lines_Of (Records.Get (Held, "changed_files"))
              else Name_Lists.Empty_Vector);
   end Changed_Before;

   Earlier_Changed : constant Name_Lists.Vector := Changed_Before;

   --  What the task's record holds of how an earlier attempt's files were
   --  taken in, for those this attempt did not write again: written from
   --  this attempt's alone, the earlier ones were no longer known as the
   --  task's by their content.
   function Earlier_Prints (Now_Changed : Name_Lists.Vector) return String is
      Held   : Records.Item;
      Got    : E.Error_Info;
      Prints : Unbounded_String;
   begin
      Stores.Read (Item, Tasks_Area, Task_Id & ".state", Held, Got);
      if E.Is_Error (Got) then
         return "";
      end if;
      for Line of Lines_Of (Records.Get (Held, "taken_in")) loop
         declare
            Tab : constant Natural := Ada.Strings.Fixed.Index (Line, [1 => ASCII.HT]);
         begin
            if Tab > Line'First and then Earlier_Changed.Contains (Line (Line'First .. Tab - 1))
              and then not Now_Changed.Contains (Line (Line'First .. Tab - 1))
            then
               Append (Prints, Line & ASCII.LF);
            end if;
         end;
      end loop;
      return To_String (Prints);
   end Earlier_Prints;

   --  What it changed that its permissions do not let it write.
   function Beyond_Permissions return String is
      Held_Agent : Agents.Agent;
      Read       : E.Error_Info;
      Named      : Unbounded_String;
   begin
      Agents.Read (Item, To_String (Result.Agent_Id), Held_Agent, Read);
      for Path of Result.Changed_Files loop
         if not Allows_Now (Item, Task_Id, Held_Agent, Permissions.Write_Source, Path)
           and then not Allows_Now (Item, Task_Id, Held_Agent, Permissions.Write_Specs, Path)
         then
            Append (Named, (if Named = Null_Unbounded_String then "" else ", ") & Path);
         end if;
      end loop;
      return To_String (Named);
   end Beyond_Permissions;

   type Permission_Pair is array (1 .. 2) of Permissions.Capability;

   --  What it was allowed to write, which the files were not within.
   function Rule_Said return String is
      Held_Agent : Agents.Agent;
      Read       : E.Error_Info;
      Said       : Unbounded_String;
   begin
      Agents.Read (Item, To_String (Result.Agent_Id), Held_Agent, Read);
      if E.Is_Error (Read) then
         return "";
      end if;
      for One of Permission_Pair'(Permissions.Write_Source, Permissions.Write_Specs) loop
         Append (Said, (if Said = Null_Unbounded_String then "" else "; ")
                 & Permissions.Word (One) & " "
                 & (if not Held_Agent.Allowed (One).Granted then "not granted"
                    elsif Held_Agent.Allowed (One).Roots.Is_Empty
                    then (if Permissions."=" (One, Permissions.Write_Specs)
                          then "in docs/, doc/, specs/, spec/ and Markdown files" else "anywhere")
                    else "in " & Comma_Separated (Held_Agent.Allowed (One).Roots)));
      end loop;
      return " (its agent may write: " & To_String (Said) & ")";
   end Rule_Said;

   --  Said after the files refused: whether the session's sandbox,
   --  not the project, refused them.
   function Sandbox_Said (Paths : String) return String is
   begin
      for Path of Split_On (Paths, ',') loop
         if Permissions.Sandbox_Refuses (Trim (Path), Writing => True) then
            return " -- " & Permissions.Sandbox_Source & " refused them, not the project's"
              & " permissions";
         end if;
      end loop;
      return "";
   end Sandbox_Said;

   --  What its agent is told after its context, from what it holds.
   function Instructions_Here return String is
      Held_Agent : Agents.Agent;
      Read       : E.Error_Info;
   begin
      Agents.Read (Item, To_String (Result.Agent_Id), Held_Agent, Read);
      return (if E.Is_Error (Read) then Instructions_Of (Item, Task_Id)
              else Instructions_With
                     (Item, Task_Id, Held_Agent.Allowed,
                      (if Tasks.Kind_Policy (Item, Kind_Of (Item, Task_Id), "isolation") /= ""
                       then Tasks.Kind_Policy (Item, Kind_Of (Item, Task_Id), "isolation")
                       else Work_Setting (Item, "isolation")) = "workspace",
                      Helpers => Runner in Parenting_Runner'Class));
   end Instructions_Here;

   --  Whether it went over its token budget.
   Over_Budget : Boolean := False;

   --  The limit a run's failure names, or "".
   function Limit_Named (Ran : E.Error_Info) return String is
      Found : Boolean;
      Given : E.Parameter;
   begin
      E.Find_Parameter (Ran, "name", Found, Given);
      return (if Found then Model_Runner.Text.To_String (Given.Text_Value) else "");
   end Limit_Named;

   --  The first record of the work the state could not keep, if any.
   Not_Kept : E.Error_Info := E.Success;

   --  What the call used, as the agent reports it.
   Used    : Invocations.Usage;

   --  Where the agent writes: the project, or its workspace, as its
   --  kind says, else the project.
   Kind     : constant String := Kind_Of (Item, Task_Id);
   use type Intent.Intent_Kind;
   Isolated : constant Boolean :=
     (if Tasks.Kind_Policy (Item, Kind, "isolation") /= ""
      then Tasks.Kind_Policy (Item, Kind, "isolation")
      else Work_Setting (Item, "isolation")) = "workspace";

   --  What the task's work is, for its checks to be traced from: this
   --  attempt's files, and in the project itself an earlier attempt's
   --  still left there -- traced from this one's alone, a narrower profile
   --  passed and the checks that failed on the earlier never ran again.
   function Work_Changed return Name_Lists.Vector is
      All_Of : Name_Lists.Vector := Result.Changed_Files;
   begin
      if not Isolated then
         for Path of Earlier_Changed loop
            if not All_Of.Contains (Path) then
               All_Of.Append (Path);
            end if;
         end loop;
      end if;
      return All_Of;
   end Work_Changed;

   --  What the run is governed by, resolved once as it starts and read from
   --  here to its end: a /reconfigure from another terminal while it runs
   --  changes the next run, not this one. Recorded on its invocation as
   --  what it resolved to, with the configuration's revision, so a run
   --  read back later says what governed it and not only a name that may
   --  since mean something else.
   type Settings is record
      Config_Revision  : Natural := 0;
      Max_Seconds      : Natural := 0;
      Paced            : Boolean := False;
      Max_Steps        : Natural := 24;
      Max_Tool_Calls   : Natural := 0;
      Token_Budget     : Natural := 0;
      On_Child_Failure : Unbounded_String;
      Seconds_From     : Unbounded_String;

      --  The profile its checks run, and what running that takes.
      Verification_Profile : Unbounded_String;
      Verification_Text    : Unbounded_String;
      Check_Need           : Permissions.Capability := Permissions.Run_Build;

      --  How its work is taken in, how often a failed helper is run
      --  again, the stages run after it and how far helpers reach.
      Integrate        : Unbounded_String;
      Child_Retries    : Natural := 1;
      Generate_Stage   : Unbounded_String;
      Format_Stage     : Unbounded_String;
      Limits           : Agents.Limits;

      --  What its model calls are set by.
      Inference        : Inference_Policy.Selection;
   end record;

   function Resolve return Settings is
      Config : Records.Item;
      Read   : E.Error_Info;
      Result : Settings;
      function Policy (Name, Scalar_Name : String) return String is
        (if Tasks.Kind_Policy (Item, Kind, Name) /= "" then Tasks.Kind_Policy (Item, Kind, Name)
         else Scalar (Item, Scalar_Name));
   begin
      Configurations.Read (Item, Config, Read);
      Result.Config_Revision := (if E.Is_Ok (Read) then Records.Revision (Config) else 0);
      Result.Max_Seconds := Time_Allowed (Item, Task_Id);
      --  Paced where the session's own model runs it, whose speed the runs
      --  measure: a model run as a process of its own is held to the lease.
      Result.Paced := Paced (Item, Task_Id) and then Runner in Parenting_Runner'Class;
      Result.Max_Steps := Number_Of (Policy ("max_steps", "agents.max_steps"), 24);
      Result.Max_Tool_Calls := Number_Of (Policy ("max_tool_calls", "agents.max_tool_calls"), 0);
      Result.Token_Budget := Number_Of (Tasks.Kind_Policy (Item, Kind, "token_budget"), 0);
      Result.On_Child_Failure := To_Unbounded_String (Scalar (Item, "agents.on_child_failure"));
      Result.Seconds_From := To_Unbounded_String
        (if Tasks.Kind_Policy (Item, Kind, "max_seconds") /= "" then "task.max_seconds." & Kind
         elsif Scalar (Item, "agents.max_seconds") /= "" then "agents.max_seconds"
         else "work.lease");
      Result.Verification_Profile :=
        To_Unbounded_String (Verification.Profile_Of (Item, Task_Id));
      Result.Verification_Text :=
        To_Unbounded_String
          (Records.Get (Config, "profile." & To_String (Result.Verification_Profile)));
      Result.Check_Need :=
        Check_Capability (Item, To_String (Result.Verification_Profile));
      Result.Integrate := To_Unbounded_String (Work_Setting (Item, "integrate"));
      Result.Child_Retries := Retries_Allowed (Item);
      Result.Inference := Inference_Policy.Select_For (Item, Task_Id);
      Result.Generate_Stage := To_Unbounded_String (Scalar (Item, "stage.generate"));
      Result.Format_Stage := To_Unbounded_String (Scalar (Item, "stage.format"));
      Result.Limits := Agents.Limits_Of (Item);
      return Result;
   end Resolve;

   Frozen : constant Settings := Resolve;

   --  Its call recorded as made -- failed, with what it spent -- in a
   --  change of its own, where the run's own change is not kept.
   procedure Finish_Apart (Why : String) is
      Alone : Stores.Transaction;
      Ended : E.Error_Info;
   begin
      Change := Stores.No_Changes;
      Invocations.Finish
        (Item, Alone, To_String (Result.Invocation_Id), Invocations.Failed, Used, "", Why, Ended);
      if E.Is_Ok (Ended) then
         Stores.Commit (Item, Alone, Ended);
      end if;
   end Finish_Apart;

   --  The files the work is judged by as it starts: not its to change.
   Judged : constant Name_Lists.Vector :=
     Judged_Files (Item, Task_Id, To_String (Frozen.Verification_Text));

   function Image (Value : Natural) return String is
      Raw : constant String := Natural'Image (Value);
   begin
      return Raw (Raw'First + 1 .. Raw'Last);
   end Image;

   --  The checks of the run's own profile as they were when it started,
   --  for that profile; "" for another, which is read as it is.
   function Frozen_Definition (Profile : String) return String
   is (if Profile = To_String (Frozen.Verification_Profile)
       then To_String (Frozen.Verification_Text) else "");

   --  Those, as the lines an invocation keeps them in.
   function Resolved_Lines return String is
     ("config_revision=" & Image (Frozen.Config_Revision) & ASCII.LF
      & "max_seconds=" & Image (Frozen.Max_Seconds) & ASCII.LF
      --  Held to the model's pace within that: said, where it was.
      & (if Frozen.Paced then "paced=" & Image (Pace_Tokens) & " tokens" & ASCII.LF else "")
      & "max_steps=" & Image (Frozen.Max_Steps) & ASCII.LF
      & "max_tool_calls=" & Image (Frozen.Max_Tool_Calls) & ASCII.LF
      & "token_budget=" & Image (Frozen.Token_Budget) & ASCII.LF
      & "on_child_failure=" & To_String (Frozen.On_Child_Failure) & ASCII.LF
      & "verification_profile=" & To_String (Frozen.Verification_Profile) & ASCII.LF
      & "integrate=" & To_String (Frozen.Integrate) & ASCII.LF
      & "child_retries=" & Image (Frozen.Child_Retries) & ASCII.LF
      --  What its calls are set by; each call's settings are kept on it
      --  as it is made.
      & Inference_Policy.Selection_Lines (Frozen.Inference));
   Place    : Unbounded_String := To_Unbounded_String (Project);

   --  End the work with the task moved and the agent recorded.
   --  Files it changed that its answer did not name, where it named
   --  some: said, as what a person looks at before trusting its report.
   --  A path as a report writes it, read as the path: spaces, tabs and
   --  no-break spaces about it, a mark of code or emphasis round it, a
   --  note after it -- `src/a.adb`, **src/a.adb**, src/a.adb (new) -- and
   --  ./ before it taken off; the words for none read as none, however
   --  written. A note is only cut where the whole is no file changed or
   --  there: docs/Notes (draft).md is a name, not docs/Notes and a note.
   function Claimed_Path (Line : String) return String is
     (Path_Claimed (Line, Result.Changed_Files, To_String (Place)));

   function Unreported_Note return String is
      Said_Changed : constant Name_Lists.Vector :=
        Lines_Of (Replaced (Invocations.Claim (Said, "changed_files")));
      Unreported   : Name_Lists.Vector;
   begin
      for Path of Result.Changed_Files loop
         if not (for some Line of Said_Changed => Claimed_Path (Line) = Path) then
            Unreported.Append (Path);
         end if;
      end loop;
      return (if Unreported.Is_Empty or else Said_Changed.Is_Empty then ""
              else "it also changed files it did not report: " & Comma_Separated (Unreported));
   end Unreported_Note;

   --  What it said it changed and did not: rewritten as it was, or not
   --  touched at all.
   function Overclaimed_Note return String is
      Said_Changed : constant Name_Lists.Vector :=
        Lines_Of (Replaced (Invocations.Claim (Said, "changed_files")));
      Not_Changed  : Name_Lists.Vector;
   begin
      for Line of Said_Changed loop
         declare
            Path : constant String := Claimed_Path (Line);
         begin
            --  "none" is no file: a report that changed nothing says so in
            --  words, and was told it named a file it did not change.
            if Path /= "" and then not Result.Changed_Files.Contains (Path) then
               Not_Changed.Append (Path);
            end if;
         end;
      end loop;
      return (if Not_Changed.Is_Empty then ""
              else "it reported files it did not change: " & Comma_Separated (Not_Changed));
   end Overclaimed_Note;

   --  What an answer that is not taken proposed is not lost with it:
   --  kept as an issue, to be seen and made by hand.
   procedure Keep_Proposals_Aside is
      Lost : Unbounded_String;
      Held : E.Error_Info;
   begin
      for Line of Lines_Of (Invocations.Claim (Said, "proposed_tasks")) loop
         if Trim (Line) not in "" | "-" then
            Append (Lost, ASCII.LF & "not proposed: " & Trim (Line));
            Result.Kept_Back.Append (Trim (Line) & ": its answer was not taken");
         end if;
      end loop;
      for Line of Lines_Of (Invocations.Claim (Said, "parts")) loop
         if Trim (Line) not in "" | "-" then
            Append (Lost, ASCII.LF & "part not made: " & Trim (Line));
            Result.Kept_Back.Append (Trim (Line) & ": its answer was not taken");
         end if;
      end loop;
      if Lost /= Null_Unbounded_String
        or else Trim (Invocations.Claim (Said, "issues")) /= ""
      then
         declare
            Issue : Results.Result :=
              (Kind       => Results.Diagnostic,
               Producer   => Result.Agent_Id,
               Summary    => To_Unbounded_String ("issues found working on " & Task_Id),
               Payload    => To_Unbounded_String
                               (Invocations.Claim (Said, "issues") & To_String (Lost)),
               Provenance => Result.Invocation_Id,
               others     => <>);
         begin
            Results.Add (Item, Change, Issue, Held);
            if E.Is_Ok (Held) then
               Result.Issue_Id := Issue.Id;
               Annotate (Item, Change, Task_Id, "issues", To_String (Issue.Id));
            end if;
         end;
      end if;
   end Keep_Proposals_Aside;

   procedure Conclude (Next, Given_Reason, Agent_End : String) is
      --  Not done, where it worked in the project itself: what it
      --  changed is still there, and said so.
      function Left_Behind return String is
         Named : Unbounded_String;
      begin
         if Isolated or else Next not in "failed" | "blocked" | "cancelled"
           or else Result.Changed_Files.Is_Empty
         then
            return "";
         end if;
         for Path of Result.Changed_Files loop
            Append (Named, (if Named = Null_Unbounded_String then "" else ", ") & Path);
         end loop;
         return Left_Words (Item, To_String (Named), Task_Id, Cancelled => Next = Tasks.Cancelled);
      end Left_Behind;

      --  Not done, where it worked apart: its workspace is given up --
      --  a retry starts afresh -- and said.
      function Given_Up return String is
         Held : E.Error_Info;
         Only : Unbounded_String;
      begin
         if not Isolated or else Next not in "failed" | "blocked"
           or else Result.Workspace_Id = Null_Unbounded_String
         then
            return "";
         end if;
         Workspaces.Active_Workspace (Item, Task_Id, Only, Held);
         if E.Is_Error (Held) or else Only /= Result.Workspace_Id then
            return "";
         end if;
         Workspaces.Abandon (Item, Change, To_String (Result.Workspace_Id), Held);
         return (if E.Is_Ok (Held)
                 then "; its workspace " & To_String (Result.Workspace_Id) & " is given up"
                      & (if Result.Changed_Files.Is_Empty then ""
                         else ", what it changed there kept in "
                              & Ada.Directories.Simple_Name
                                  (Workspaces.Kept_Copy (Item, To_String (Result.Workspace_Id)))
                              & " (/task kept lists it): "
                              & Comma_Separated (Result.Changed_Files))
                 else "");
      end Given_Up;

      Reason : constant String := Given_Reason & Left_Behind & Given_Up;
   begin
      if Next /= "" then
         Tasks.Move (Item, Change, Task_Id, Next, Reason, Status => Status);
         if E.Is_Error (Status) then
            return;
         end if;
      end if;
      Result.Final_State := To_Unbounded_String (Tasks.State_Of (Item, Task_Id));
      Result.Reason := To_Unbounded_String (Reason);
      --  Its end, as any agent's: with the result it gave and an event
      --  saying so -- cancelled is only a state.
      declare
         Ended : E.Error_Info := E.Make (E.Framework_Transition_Invalid);
      begin
         if Agent_End in "completed" | "failed" then
            --  Its summary its own words, where it gave them; the
            --  reason the task stands where it does otherwise.
            Agents.Finish
              (Item, Change, To_String (Result.Agent_Id), Agent_End = "completed",
               To_String (Last_Result),
               (if Reason = "" then To_String (Result.Summary)
                elsif Result.Summary = Null_Unbounded_String then Reason
                else To_String (Result.Summary) & " -- " & Reason),
               Ended);
         end if;
         if E.Is_Error (Ended) then
            Agent_State (Item, Change, To_String (Result.Agent_Id), Agent_End, Reason);
         end if;
      end;
      --  What its attempt came to, beside how its agent ended: the state
      --  it left the task in.
      declare
         Held   : Records.Item;
         Staged : Boolean;
      begin
         Stores.Pending (Change, Runtime_Area, "agent." & To_String (Result.Agent_Id), Held, Staged);
         if Staged then
            --  The state it moves to here, not yet committed.
            Records.Set (Held, "outcome",
                         (if Next /= "" then Next else Tasks.State_Of (Item, Task_Id)));
            --  Why, where its ending did not say: a cancel, an interrupt.
            if Records.Get (Held, "summary") = "" and then Reason /= "" then
               Records.Set (Held, "summary", Reason);
            end if;
            Stores.Put (Change, Runtime_Area, "agent." & To_String (Result.Agent_Id), Held);
         end if;
      end;
      --  A move lets go of what the task held; staying in verification,
      --  its work waiting to be taken in, it is let go of here.
      if Next = "" then
         Leases.Release
           (Item, Change, Lease_Of (Task_Id), To_String (Result.Agent_Id), Status);
         if E.Is_Ok (Status) and then not Isolated and then Component_Of (Item, Task_Id) /= ""
         then
            Leases.Release
              (Item, Change, Tasks.Component_Lease (Component_Of (Item, Task_Id)),
               To_String (Result.Agent_Id), Status);
         end if;
         if E.Is_Ok (Status) and then not Isolated then
            Leases.Release
              (Item, Change, Tasks.Project_Lease, To_String (Result.Agent_Id), Status);
         end if;
      end if;
      if E.Is_Ok (Status) then
         Stores.Commit (Item, Change, Status);
      end if;
      Result.Final_State := To_Unbounded_String (Tasks.State_Of (Item, Task_Id));
   end Conclude;

   --  Work that did not end as it should -- an answer that broke the
   --  contract, an agent that crashed -- and changed files: kept for a
   --  person. Apart, it waits in its workspace to be taken in as any
   --  finished work does; in the project, the task is set aside with
   --  the files where they are.
   procedure Keep_Work (Why : String) is
   begin
      if Isolated and then Result.Workspace_Id /= Null_Unbounded_String
        and then not Result.Changed_Files.Is_Empty
      then
         Conclude ("verification",
                   Why & "; what it changed is kept in its workspace "
                   & To_String (Result.Workspace_Id) & ": " & Comma_Separated (Result.Changed_Files)
                   & " -- /task integrate " & Task_Id & " checks it and takes it in, /task integrate "
                   & Task_Id & " discard gives it up and does the task afresh",
                   "failed");
      --  What it left in the project, and /task complete for it, are
      --  said once, with the files, where the run's end is said.
      else
         Conclude ("blocked", Why, "failed");
      end if;
   end Keep_Work;

   --  Hold the task -- and, writing in the project itself, its component
   --  and the project -- for so long; taken again by the same agent, a
   --  hold is renewed. Long enough for the work it is allowed, so a live
   --  task is not taken back from it; a process that dies lets go at once.
   procedure Hold (Seconds : Positive) is
   begin
      Leases.Acquire
        (Item, Change, Lease_Of (Task_Id), To_String (Result.Agent_Id), Seconds, Status);

      --  Writing in the project itself, it holds its component too, so
      --  no other agent writes the same component meanwhile.
      if E.Is_Ok (Status) and then not Isolated and then Component_Of (Item, Task_Id) /= ""
      then
         Leases.Acquire
           (Item, Change, Tasks.Component_Lease (Component_Of (Item, Task_Id)),
            To_String (Result.Agent_Id), Seconds, Status);
      end if;

      --  And the project, so that no other agent writes in it meanwhile.
      if E.Is_Ok (Status) and then not Isolated then
         Leases.Acquire
           (Item, Change, Tasks.Project_Lease, To_String (Result.Agent_Id), Seconds, Status);
      end if;
   end Hold;

   procedure Check_Governed_Policy is
      Required : Boolean;
   begin
      Qualified_Integration.Requirement (Item, Required, Status);
      if E.Is_Ok (Status) and then Required
        and then (not Isolated or else To_String (Frozen.Integrate) /= "qualified")
      then
         Status := E.Make (E.Framework_Integration_Refused);
         E.Add_Text (Status, "detail", "task-kind policy cannot bypass qualified workspace isolation or integration");
      end if;
   end Check_Governed_Policy;

   function Must_Wait_For_Integration return Boolean is
     (To_String (Frozen.Integrate) = "qualified"
      or else (To_String (Frozen.Integrate) /= "automatic"
               and then not (Ada.Strings.Fixed.Index (May_Do (Item, Task_Id), "write") = 0
                             and then Workspaces.Changes (Item, To_String (Result.Workspace_Id)).Is_Empty)));
begin
   Result := (Task_Id => To_Unbounded_String (Task_Id), others => <>);
   Check_Governed_Policy;
   if E.Is_Error (Status) then
      return;
   end if;
   declare
      Now : constant Tasks.Readiness := Tasks.Ready (Item, Task_Id);
   begin
      --  Its permissions leaving its agent unable are not a reason not to
      --  start here: what it is refused is found as it works, and said.
      if not Now.Ready
        and then not (Natural (Now.Reasons.Length) = 1
                      and then Now.Reasons.First_Element = Unable_Reason (Item, Task_Id))
      then
         Status := E.Make (E.Framework_Task_Not_Ready);
         E.Add_Text (Status, "name", Task_Id);
         declare
            Why : constant String := (if Now.Reasons.Is_Empty then "" else Now.Reasons.First_Element);
            At_Children : constant Natural :=
              Ada.Strings.Fixed.Index (Why, "it is blocked: waiting for its children");
         begin
            --  Its parts, as every list says them, not its children.
            E.Add_Text
              (Status, "detail",
               (if At_Children = Why'First
                then "it is waiting for its parts" & Why (Why'First + 39 .. Why'Last)
                else Why));
         end;
         return;
      end if;
   end;

   --  A runner that cannot start is a setup to put right: said, and the
   --  task left ready, no attempt spent on it.
   Status := E.Success;
   Runner.Check_Start (Item, Status);
   if E.Is_Error (Status) then
      return;
   end if;

   --  So is a setting the task or the project named that its model takes
   --  no control for, or that makes no sampling: refused before the task
   --  is moved, not found at its first call.
   Inference_Policy.Check_Every_Call (Item, Frozen.Inference, Model.Controls, Status);
   if E.Is_Error (Status) then
      return;
   end if;

   --  An agent of its own, holding the task, in a new generation, with
   --  what its task's kind and its role allow.
   declare
      Defined : Records.Item;
   begin
      Tasks.Definition (Item, Task_Id, Defined, Status);
      Agents.Start_Root
        (Item, Change, Task_Id, "worker", Records.Get (Defined, "kind"),
         Result.Agent_Id, Status,
         Restriction => Records.Get (Defined, "permissions"),
         Budget      => Frozen.Token_Budget);
   end;
   if E.Is_Error (Status) then
      return;
   end if;
   Hold (Lease_Seconds (Item) + Frozen.Max_Seconds);
   if E.Is_Ok (Status) then
      Tasks.Move (Item, Change, Task_Id, "running", "", Status => Status);
   end if;

   --  The agent works in the generation the move to running began, not
   --  the one before it.
   if E.Is_Ok (Status) then
      declare
         Task_State, Agent : Records.Item;
         Staged, Held      : Boolean;
      begin
         Stores.Pending (Change, Tasks_Area, Task_Id & ".state", Task_State, Staged);
         Stores.Pending (Change, Runtime_Area, "agent." & To_String (Result.Agent_Id),
                         Agent, Held);
         if Staged and then Held then
            Records.Set (Agent, "generation", Records.Get (Task_State, "generation"));
            Stores.Put (Change, Runtime_Area, "agent." & To_String (Result.Agent_Id), Agent);
         end if;
      end;
   end if;
   if E.Is_Ok (Status) then
      Annotate (Item, Change, Task_Id, "admission", Admission (Item, Task_Id, Isolated));
      declare
         Named : Unbounded_String;
      begin
         Runner.Describe (Named);
         Annotate (Item, Change, Task_Id, "runner", To_String (Named));
      end;
      Annotate (Item, Change, Task_Id, "active_agent", To_String (Result.Agent_Id));
      Stores.Commit (Item, Change, Status);
   end if;
   if E.Is_Error (Status) then
      return;
   end if;

   --  Its own copy to write in, when the project isolates work -- made
   --  before its context, which is built from it: what the agent is told
   --  is the tree it edits, not the project as it was a moment before
   --  another session took work in.
   if Isolated then
      declare
         Made  : Workspaces.Workspace;
         Only  : Unbounded_String;
      begin
         Workspaces.Active_Workspace (Item, Task_Id, Only, Held);
         if E.Is_Error (Held) then
            Change := Stores.No_Changes;
            Conclude ("blocked",
                      (if E.Is_Error (Held) and then E."=" (Held.Code, E.Framework_Integrity_Failed)
                         and then E.Text_Of (Held, "detail") /= ""
                       then E.Text_Of (Held, "detail")
                       else "its workspaces cannot be told apart: " & Why_Of (Held))
                      & "; /check consistency", "failed");
            return;
         end if;
         declare
            Stale : constant String := To_String (Only);
         begin
            --  A workspace an earlier attempt left -- set aside, not taken in
            --  -- is that attempt's: this generation starts from the project
            --  as it is, and the task has one workspace, not two.
            if Stale /= "" then
               Workspaces.Abandon (Item, Change, Stale, Held);
               --  Kept at once: its tree is gone already, and the slot it
               --  held is what the new workspace is counted against.
               if E.Is_Ok (Held) then
                  Stores.Commit (Item, Change, Held);
               end if;
               if E.Is_Error (Held) then
                  Change := Stores.No_Changes;
                  Conclude ("blocked", "its earlier workspace cannot be set aside", "failed");
                  return;
               end if;
            end if;
         end;

         Workspaces.Create
           (Item, Change, Task_Id, To_String (Result.Agent_Id),
            Generation_Of (Item, Task_Id), Work_Setting (Item, "backend") /= "copy",
            Made, Held);
         if E.Is_Ok (Held) then
            Agents.Record_Holding
              (Item, Change, To_String (Result.Agent_Id), To_String (Made.Id), "", Held);
            --  Made, its record not to be kept: it goes with it.
            if E.Is_Error (Held) then
               declare
                  Gone : E.Error_Info;
               begin
                  Workspaces.Discard_Unrecorded (Item, Made, Gone);
               end;
            end if;
         end if;
         if E.Is_Error (Held) then
            Change := Stores.No_Changes;
            Conclude ("blocked",
                      (if E."=" (Held.Code, E.Framework_Limit_Exceeded)
                       then "no workspace slot is free"
                       else "its workspace cannot be made"),
                      "failed");
            return;
         end if;
         Result.Workspace_Id := Made.Id;
         Place := Made.Path;
         Annotate (Item, Change, Task_Id, "current_workspace", To_String (Made.Id));
         Stores.Commit (Item, Change, Status);
         if E.Is_Error (Status) then
            --  Its record never kept, the tree made for it is nobody's:
            --  removed now, or marked for the next opening to remove.
            declare
               Gone : E.Error_Info;
            begin
               Workspaces.Discard_Unrecorded (Item, Made, Gone);
            end;
            return;
         end if;
      end;
   end if;

   --  What it is told, and the call, recorded before it is made.
   Context.Build
     (Item, Task_Id, Model, Built, Held,
      Instructions => Instructions_Here,
      Tree         => (if Isolated then To_String (Place) else ""));
   if E.Is_Error (Held) then
      Conclude ("blocked", "its context cannot be built: "
                & Why_Of (Held), "failed");
      return;
   end if;
   Result.Manifest_Id := To_Unbounded_String (Context.Manifest_Id (Built));
   Context.Keep (Item, Change, Built, Status);
   if E.Is_Ok (Status) then
      Invocations.Start
        (Item, Change, To_String (Result.Agent_Id), Task_Id,
         Generation_Of (Item, Task_Id),
         To_String (Model.Id),
         To_String (Result.Manifest_Id),
         Tool_Policy
           (Item, To_String (Result.Agent_Id),
            Frozen.Max_Tool_Calls,
            Task_Id, Hosted => Runner in Parenting_Runner'Class),
         Invocations.Work_Claim,
         Result.Invocation_Id, Status, Resource_Class => To_String (Model.Resource_Class),
         Resolved => Resolved_Lines);
      if E.Is_Ok (Status) then
         Agents.Record_Holding
           (Item, Change, To_String (Result.Agent_Id), "", To_String (Result.Invocation_Id),
            Status);
      end if;
   end if;
   if E."=" (Status.Code, E.Framework_Limit_Exceeded) then
      --  Out of calls: blocked, deterministically, not run past its bound.
      Change := Stores.No_Changes;
      Conclude ("blocked", "no model call is left to it: " & Why_Of (Status),
                "failed");
      return;
   end if;
   if E.Is_Ok (Status) then
      Stores.Commit (Item, Change, Status);
   end if;
   if E.Is_Error (Status) then
      return;
   end if;

   declare
      Scratch : constant String :=
        Hostkit.Fs.Join (Hostkit.Fs.Join (Stores.Root (Item), "runtime"), "exec");
      Prompt  : constant String :=
        Hostkit.Fs.Join (Scratch, "prompt-" & To_String (Result.Agent_Id) & ".txt");
      Before  : constant Configurations.Value_Maps.Map := Snapshot (To_String (Place), Repository.Roots_Of (Item));
      By_Checks : Name_Lists.Vector;
      --  And what the work itself wrote, as the harness saw it.
      By_Work : Name_Lists.Vector;
   begin
      --  Written in the project itself: what the files were, kept for an
      --  opening after a kill to compare with.
      if not Isolated then
         declare
            use type Hostkit.Durability.Outcome;
            Lines : Unbounded_String;
            Kept  : E.Error_Info;
         begin
            for Position in Before.Iterate loop
               Append (Lines, Configurations.Value_Maps.Key (Position) & ASCII.HT
                       & Configurations.Value_Maps.Element (Position) & ASCII.LF);
            end loop;
            --  Whole and on the device before the agent touches a file: a
            --  kill is what it is kept for, and one that comes first would
            --  leave nothing, or half, to compare with.
            Files.Write_Whole (Before_File (Item, Task_Id), To_String (Lines), Kept);
            if E.Is_Ok (Kept)
              and then (Hostkit.Durability.Sync_File (Before_File (Item, Task_Id)) = Hostkit.Durability.Failed
                        or else Hostkit.Durability.Sync_Directory
                                  (Ada.Directories.Containing_Directory (Before_File (Item, Task_Id)))
                                = Hostkit.Durability.Failed)
            then
               Files.Write_Failed (Before_File (Item, Task_Id), Kept);
            end if;
            if E.Is_Error (Kept) then
               Conclude ("blocked",
                         "what the files were before it started cannot be kept, so what it changed"
                         & " could not be told after a kill: " & E.Text_Of (Kept, "path"),
                         "failed");
               return;
            end if;
         end;
      end if;
      if Files.Make_Directory (Scratch) then
         Files.Write_Text
           (Prompt, Context.Rendered (Built), Status);

         --  What the agent may do, for a runner that starts it as a
         --  process of its own to hold it to.
         if E.Is_Ok (Status) then
            declare
               Root_Agent : Agents.Agent;
               Read       : E.Error_Info;
            begin
               Agents.Read (Item, To_String (Result.Agent_Id), Root_Agent, Read);
               --  Held, as a process of its own, from the checks it is
               --  judged by, as the session's own tools hold it.
               declare
                  Held_From : Permissions.Permission_Set := Root_Agent.Allowed;
               begin
                  for Path of Judged loop
                     Held_From (Permissions.Write_Source).Deny.Append (Path);
                     Held_From (Permissions.Write_Specs).Deny.Append (Path);
                  end loop;
                  Files.Write_Text
                    (Permissions.Permissions_Beside (Prompt),
                     (if E.Is_Ok (Read) then Permissions.Image (Held_From) else ""),
                     Status);
                  --  And what its first call is to be set by, for a runner
                  --  that runs it as a process of its own to fit to its model.
                  if E.Is_Ok (Status) then
                     declare
                        Asked : Inference_Policy.Request;
                     begin
                        --  Its family's measured default too: the runner apart
                        --  fits what is written, and knows no family.
                        Inference_Policy.Merge
                          (Item, Inference_Policy.Measured_For (Frozen.Inference, To_String (Model.Family)),
                           Inference_Policy.Task_Work, Asked, Status);
                        if E.Is_Ok (Status) then
                           Files.Write_Text
                             (Inference_Policy.Policy_Beside (Prompt), Inference_Policy.Image_Of (Asked), Status);
                        end if;
                     end;
                  end if;
                  --  Kept, as anything it may not write is, to be put back.
                  --  Only where what it may do was written: a failure there is
                  --  the work's, not to be cleared by the copies' success.
                  if E.Is_Ok (Status) and then E.Is_Ok (Read) and then not Isolated then
                     Keep_Originals (Item, To_String (Result.Agent_Id), To_String (Place), Before,
                                     Held_From, Status);
                  end if;
               end;
            end;
         end if;
      else
         Files.Write_Failed (Scratch, Status);
      end if;
      --  What was written beside the prompt goes with it however the work
      --  ends: the task's whole context, what it may do and its policy were
      --  left in runtime/exec, where nothing swept them.
      if E.Is_Error (Status) then
         Files.Discard (Prompt);
         Files.Discard (Permissions.Permissions_Beside (Prompt));
         Files.Discard (Inference_Policy.Policy_Beside (Prompt));
         return;
      end if;

      declare
         Host : Child_Host (Item'Access);
      begin
         Host.Task_Id := To_Unbounded_String (Task_Id);
         Host.Apart := Isolated;
         Host.Tree := (if Isolated then Place else Null_Unbounded_String);
         Host.Model := Model;
         declare
            use type Ada.Calendar.Time;
            Seconds : constant Natural := Frozen.Max_Seconds;
         begin
            Host.Bounded := Seconds > 0;
            Host.Paced := Frozen.Paced;
            Host.Deadline := Ada.Calendar.Clock + Duration (Seconds);
         end;
         Host.Max_Calls := Frozen.Max_Tool_Calls;
         Host.Max_Steps := Frozen.Max_Steps;
         Host.Profile := Frozen.Verification_Profile;
         Host.Profile_Text := Frozen.Verification_Text;
         Host.Profile_Need := Frozen.Check_Need;
         Host.Profile_Frozen := True;
         Host.Child_Retries := Frozen.Child_Retries;
         Host.Limits := Frozen.Limits;
         Host.Limits_Frozen := True;
         Host.Open.Append (To_String (Result.Agent_Id));
         Host.Calls.Append (To_String (Result.Invocation_Id));
         Host.Opened.Append (Ada.Calendar.Clock);
         Host.Ends.Append (Host.Deadline);
         Host.Policies.Append (Frozen.Inference);
         Host.Doing.Append (Inference_Policy.Task_Work);

         --  Ended elsewhere meanwhile -- cancelled from another process
         --  -- what runs for it is stopped.
         Execution.Watch_Lease
           (Item'Unchecked_Access, Lease_Of (Task_Id), To_String (Result.Agent_Id));
         if Runner in Parenting_Runner'Class then
            Parenting_Runner'Class (Runner).Run_Parenting
              (Prompt, To_String (Place), Host, Answer, Ran);
         else
            declare
               State : Stores.State_Snapshot;
            begin
               Stores.Snapshot_State (Item, State);
               if Starting /= null then
                  Starting (To_String (Result.Agent_Id), To_String (Result.Manifest_Id),
                            To_String (Result.Invocation_Id));
               end if;
               begin
                  Runner.Run (Prompt, To_String (Place), Answer, Ran);
               exception
                  --  Stopped by a fault, what it wrote in the state is put
                  --  back all the same, before the fault goes on.
                  when others =>
                     Stores.Restore_State (Item, State, Tampered, Tamper_Left);
                     Files.Discard (Prompt);
                     Files.Discard (Permissions.Permissions_Beside (Prompt));
                     Files.Discard (Inference_Policy.Policy_Beside (Prompt));
                     raise;
               end;
               Stores.Restore_State (Item, State, Tampered, Tamper_Left);
            end;

            --  What an agent run apart used, as its runner reports it:
            --  charged, and its calls recorded, as the harness's own are.
            if Ada.Directories.Exists (Usage_Beside (Prompt)) then
               declare
                  Text   : Unbounded_String;
                  Read   : E.Error_Info;
                  Spent  : Natural := 0;
                  Seen   : Natural := 0;
                  Prompt_Read : Natural := 0;
                  Prompt_Reused : Natural := 0;
                  Prompt_Milliseconds : Natural := 0;
                  First_Cache_Event : Model_Runner.Generation.Prefix_Cache_Event :=
                    Model_Runner.Generation.No_Cache_Event;
                  Last_Cache_Event : Model_Runner.Generation.Prefix_Cache_Event :=
                    Model_Runner.Generation.No_Cache_Event;

                  function Cache_Event_Of
                    (Text : String) return Model_Runner.Generation.Prefix_Cache_Event
                  is
                  begin
                     return Model_Runner.Generation.Prefix_Cache_Event'Value
                       (Trim (Text));
                  exception
                     when Constraint_Error =>
                        return Model_Runner.Generation.No_Cache_Event;
                  end Cache_Event_Of;
               begin
                  Files.Read_Text (Usage_Beside (Prompt), Text, Read);
                  --  What it spent, not read, is not taken for nothing: the
                  --  work's record is not kept, and it ends saying so.
                  Keep_Unkept (Host, Read);
                  for Line of Lines_Of (To_String (Text)) loop
                     if Ada.Strings.Fixed.Index (Line, "output_tokens ") = Line'First then
                        Spent := Number_Of (Trim (Line (Line'First + 14 .. Line'Last)), 0);
                     elsif Ada.Strings.Fixed.Index (Line, "prompt_tokens ") = Line'First then
                        Seen := Number_Of (Trim (Line (Line'First + 14 .. Line'Last)), 0);
                     elsif Ada.Strings.Fixed.Index (Line, "prompt_read_tokens ") = Line'First then
                        Prompt_Read := Number_Of (Trim (Line (Line'First + 19 .. Line'Last)), 0);
                     elsif Ada.Strings.Fixed.Index (Line, "prompt_reused_tokens ") = Line'First then
                        Prompt_Reused := Number_Of (Trim (Line (Line'First + 21 .. Line'Last)), 0);
                     elsif Ada.Strings.Fixed.Index (Line, "prompt_milliseconds ") = Line'First then
                        Prompt_Milliseconds := Number_Of (Trim (Line (Line'First + 20 .. Line'Last)), 0);
                     elsif Ada.Strings.Fixed.Index (Line, "prompt_first_cache_event ") = Line'First then
                        First_Cache_Event := Cache_Event_Of (Line (Line'First + 25 .. Line'Last));
                     elsif Ada.Strings.Fixed.Index (Line, "prompt_last_cache_event ") = Line'First then
                        Last_Cache_Event := Cache_Event_Of (Line (Line'First + 24 .. Line'Last));
                     elsif Ada.Strings.Fixed.Index (Line, "settings ") = Line'First then
                        --  What it fitted its calls to, kept as the session's
                        --  own are, on its invocation.
                        declare
                           Change : Stores.Transaction;
                           Kept   : E.Error_Info;
                        begin
                           Invocations.Note_Settings
                             (Item, Change, To_String (Result.Invocation_Id), Line (Line'First + 9 .. Line'Last),
                              Kept);
                           if E.Is_Ok (Kept) then
                              Stores.Commit (Item, Change, Kept);
                           end if;
                           Keep_Unkept (Host, Kept);
                        end;
                     elsif Ada.Strings.Fixed.Index (Line, "call ") = Line'First then
                        declare
                           Rest : constant String := Line (Line'First + 5 .. Line'Last);
                           Tab  : constant Natural :=
                             Ada.Strings.Fixed.Index (Rest, [1 => ASCII.HT]);

                           --  The arguments as the call gave them: written on
                           --  one line, their line ends as \n and \r.
                           function Lines_Back (Text : String) return String is
                              Result : Unbounded_String;
                              Index  : Natural := Text'First;
                           begin
                              while Index <= Text'Last loop
                                 if Text (Index) = '\' and then Index < Text'Last then
                                    Append (Result, (case Text (Index + 1) is
                                                        when 'n' => [1 => ASCII.LF],
                                                        when 'r' => [1 => ASCII.CR],
                                                        when others => [1 => Text (Index + 1)]));
                                    Index := Index + 2;
                                 else
                                    Append (Result, Text (Index));
                                    Index := Index + 1;
                                 end if;
                              end loop;
                              return To_String (Result);
                           end Lines_Back;
                        begin
                           Note_Call
                             (Host, (if Tab = 0 then Rest else Rest (Rest'First .. Tab - 1)),
                              (if Tab = 0 then "" else Lines_Back (Rest (Tab + 1 .. Rest'Last))), "");
                        end;
                     end if;
                  end loop;
                  Spend
                    (Host, Spent, Seen,
                     Prompt_Read_Tokens => Prompt_Read,
                     Prompt_Reused_Tokens => Prompt_Reused,
                     Prompt_Milliseconds => Prompt_Milliseconds,
                     First_Cache_Event => First_Cache_Event,
                     Last_Cache_Event => Last_Cache_Event);
                  Files.Discard (Usage_Beside (Prompt));
               end;
            end if;
         end if;
         Execution.Watch_Lease (null);
         Abandon (Host);
         By_Checks := Host.Written;
         By_Work := Host.Edited;
         Over_Budget := Host.Root_Over;
         Not_Kept := Unkept (Host);
         Used :=
           (Prompt_Tokens =>
              (if Host.Root_Prompt > 0 then Host.Root_Prompt else Context.Cost (Built)),
            Prompt_Read_Tokens => Host.Root_Prompt_Read,
            Prompt_Reused_Tokens => Host.Root_Prompt_Reused,
            Prompt_Milliseconds => Host.Root_Prompt_Milliseconds,
            First_Cache_Event => Host.Root_First_Cache_Event,
            Last_Cache_Event => Host.Root_Last_Cache_Event,
            Output_Tokens => Host.Root_Out,
            Seconds       =>
              Natural (Duration'Max
                (0.0, Ada.Calendar."-" (Ada.Calendar.Clock, Host.Opened.First_Element))));
      end;
      for Line of Lines_Of (Agents.Child_Results (Item, To_String (Result.Agent_Id))) loop
         Result.Children.Append (Line);
      end loop;
      Files.Discard (Prompt);
      Files.Discard (Permissions.Permissions_Beside (Prompt));
      Files.Discard (Inference_Policy.Policy_Beside (Prompt));

      --  What changed is what the files say, not what the answer says.
      declare
         After : constant Configurations.Value_Maps.Map := Snapshot (To_String (Place), Repository.Roots_Of (Item));
      begin
         for Position in After.Iterate loop
            declare
               Path : constant String := Configurations.Value_Maps.Key (Position);
            begin
               if (not Before.Contains (Path)
                   or else Before (Path) /= Configurations.Value_Maps.Element (Position))
                 --  Left as a check left it, and never written by the work
                 --  itself: a file the work edited and a formatter then
                 --  rewrote is the work's still.
                 and then not (By_Checks.Contains
                                 (Path & ASCII.HT & Configurations.Value_Maps.Element (Position))
                               and then not By_Work.Contains (Path))
               then
                  Result.Changed_Files.Append (Path);
               end if;
            end;
         end loop;
         for Position in Before.Iterate loop
            if not After.Contains (Configurations.Value_Maps.Key (Position)) then
               Result.Changed_Files.Append (Configurations.Value_Maps.Key (Position));
            end if;
         end loop;
      end;

      --  What it wrote that it may not is put back as it was, where it
      --  can be: the project is not left holding it.
      if not Isolated then
         declare
            Root_Agent : Agents.Agent;
            Read       : E.Error_Info;
            Kept       : Name_Lists.Vector;
         begin
            Agents.Read (Item, To_String (Result.Agent_Id), Root_Agent, Read);
            for Path of Result.Changed_Files loop
               if E.Is_Ok (Read)
                 and then (Judged.Contains (Permissions.Normal (Path))
                           or else (not Allows_Now (Item, Task_Id, Root_Agent, Permissions.Write_Source, Path)
                                    and then not Allows_Now (Item, Task_Id, Root_Agent,
                                                             Permissions.Write_Specs, Path)))
               then
                  declare
                     Back : E.Error_Info;
                     Said : Boolean;
                     Why  : E.Parameter;
                  begin
                     Put_Back (Item, To_String (Result.Agent_Id), To_String (Place), Path,
                               Before.Contains (Path), Back);
                     if E.Is_Ok (Back) then
                        Put_Back_Files.Append (Path);
                     else
                        --  Still there, and why, for what the run says.
                        E.Find_Parameter (Back, "detail", Said, Why);
                        Not_Put_Back.Append
                          (Path & " (" & (if Said then Model_Runner.Text.To_String (Why.Text_Value)
                                          else E.Error_Code'Image (Back.Code)) & ")");
                        Kept.Append (Path);
                     end if;
                  end;
               else
                  Kept.Append (Path);
               end if;
            end loop;
            Result.Changed_Files := Kept;
         end;
         Files.Discard_Tree (Kept_Directory (Item, To_String (Result.Agent_Id)));
      end if;
   end;

   --  The answer, kept, and the call ended.
   declare
      Kept : Results.Result :=
        (Kind       => (if Kind_Of_Task (Item, Task_Id) = "analysis" then Results.Analysis
                        else Results.Implementation),
         Producer   => Result.Agent_Id,
         Summary    => To_Unbounded_String ("answer to " & To_String (Result.Invocation_Id)),
         Payload    => Answer,
         Provenance => Result.Invocation_Id,
         others     => <>);
      Files_Text : Unbounded_String;
   begin
      Results.Add (Item, Change, Kept, Status);
      --  Not kept, the answer is not named as kept: the run ends on it --
      --  its call recorded as made, with what it spent, apart.
      if E.Is_Error (Status) then
         Finish_Apart ("its answer could not be kept: " & Why_Of (Status));
         return;
      end if;
      Last_Result := Kept.Id;
      Invocations.Finish
        (Item, Change, To_String (Result.Invocation_Id),
         (if E.Is_Ok (Ran) then Invocations.Completed
          elsif Interrupted (Ran) then Invocations.Cancelled
          else Invocations.Failed),
         Used,
         To_String (Kept.Id),
         (if E.Is_Ok (Ran) then "" else Why_Of (Ran)), Status);
      if E.Is_Error (Status) then
         Finish_Apart ("its call could not be recorded with the rest: " & Why_Of (Status));
         return;
      end if;
      Annotate (Item, Change, Task_Id, "last_result", To_String (Kept.Id));
      for Path of Result.Changed_Files loop
         Append (Files_Text, (if Files_Text = Null_Unbounded_String then "" else ASCII.LF & "")
                             & Path);
      end loop;

      --  In the project itself, what an earlier attempt left changed is
      --  still this task's work: counted with this one's.
      if not Isolated then
         for Path of Earlier_Changed loop
            if not Result.Changed_Files.Contains (Path) then
               Append (Files_Text, (if Files_Text = Null_Unbounded_String then ""
                                    else ASCII.LF & "") & Path);
            end if;
         end loop;
      end if;
      Annotate (Item, Change, Task_Id, "changed_files", To_String (Files_Text));
      Annotate (Item, Change, Task_Id, "undone_by", "");
      --  Written in the project itself: what it wrote, file by file, as
      --  what a workspace's taking in keeps -- an edit after is not its.
      if not Isolated then
         declare
            Project : constant String := Ada.Directories.Containing_Directory (Stores.Root (Item));
            Prints  : Unbounded_String := To_Unbounded_String (Earlier_Prints (Result.Changed_Files));
         begin
            for Path of Result.Changed_Files loop
               Append (Prints, Path & ASCII.HT & File_Print (Hostkit.Fs.Join (Project, Path)) & ASCII.LF);
            end loop;
            Annotate (Item, Change, Task_Id, "taken_in", To_String (Prints));
            Annotate (Item, Change, Task_Id, "joined_files", "");
         end;
      end if;
      if not Result.Changed_Files.Is_Empty and then not Isolated then
         declare
            Event : Unbounded_String;
         begin
            Events.Emit (Item, Change, Events.Source_Changed, Task_Id,
                         To_String (Files_Text), Event, Status);
         end;
      end if;
   end;
   if E.Is_Error (Status) then
      return;
   end if;

   --  Ended elsewhere while it ran: what that did stands, and nothing of
   --  this run is added to a task that is no longer its.
   --  By the lease's record, run out or not: this run has held the project
   --  throughout, so nobody else can have taken the task, and a lease
   --  whose time ran out under it -- a long check, a short work.lease --
   --  is still its own.
   if Tasks.State_Of (Item, Task_Id) /= "running"
     or else Leases.Owner_Of (Item, Lease_Of (Task_Id)) /= To_String (Result.Agent_Id)
   then
      --  Its model call was made, and is recorded as made -- cancelled,
      --  with what it spent -- apart from the rest of this run, which is
      --  not kept.
      Change := Stores.No_Changes;
      declare
         Alone : Stores.Transaction;
         Ended : E.Error_Info;
      begin
         Invocations.Finish
           (Item, Alone, To_String (Result.Invocation_Id), Invocations.Cancelled, Used, "",
            "the task was ended elsewhere while it ran", Ended);
         --  Its agent and helpers ended with it: not left at work, holding
         --  a slot the plan counts.
         if E.Is_Ok (Ended) then
            Stop_Children (Item, Alone, To_String (Result.Agent_Id), "the task was ended elsewhere");
            Agent_State (Item, Alone, To_String (Result.Agent_Id), "cancelled",
                         "the task was ended elsewhere while it ran");
            Stores.Commit (Item, Alone, Ended);
         end if;
      end;
      Result.Final_State := To_Unbounded_String (Tasks.State_Of (Item, Task_Id));
      Result.Reason := To_Unbounded_String
        (if Tasks.State_Of (Item, Task_Id) = "running"
         then "its hold on the task was taken over elsewhere while it ran -- its lease ran out first;"
              & " nothing of this run is kept, and /work " & Task_Id & " runs it again"
         else "it was " & Tasks.State_Of (Item, Task_Id) & " elsewhere while it ran; nothing of this"
              & " run is kept");
      return;
   end if;

   --  What the work did the state could not keep -- its spending, a
   --  call's answer, a helper ended: set aside, saying so, whatever the
   --  agent said; what budgets and recovery read is not what happened.
   if E.Is_Error (Not_Kept) then
      Stop_Children (Item, Change, To_String (Result.Agent_Id), "the state could not keep the work's record");
      Conclude ("blocked", "the project's state could not keep the record of its work: " & Why_Of (Not_Kept),
                "failed");
      return;
   end if;

   --  Stopped by whoever started it: the agent and what it made are
   --  cancelled, and the task is put aside, not failed -- nothing is
   --  known against it -- until it is accepted again.
   if Interrupted (Ran) and then Execution.Cancel_Asked_From_Outside then
      --  Cancelled from another terminal: cancelled, as asked.
      Stop_Children (Item, Change, To_String (Result.Agent_Id), "the task was cancelled");
      Conclude ("cancelled", "it was cancelled from another terminal", "cancelled");
      return;
   elsif Interrupted (Ran) then
      Stop_Children (Item, Change, To_String (Result.Agent_Id), "the work was interrupted");
      --  Said by what stopped it: the session told to end is not a
      --  person at the keyboard.
      Conclude ("blocked",
                "you stopped its work ("
                & (if Model_Runner.Platform.Signals.Ending_Asked
                   then "SIGTERM or SIGHUP" else "Ctrl-C")
                & ") before it finished",
                "cancelled");
      return;
   elsif Out_Of_Time (Ran) then
      --  Out of time is not wrong work: the task is set aside, not
      --  failed, with what its agents made stopped.
      Stop_Children (Item, Change, To_String (Result.Agent_Id), "the work ran out of time");
      --  Which limit it was, as the run resolved it when it started, and
      --  how it is raised: a retry alone runs out the same way.
      Conclude ("blocked",
                (if Frozen.Paced
                 then "its work ran out of time: what" & Natural'Image (Pace_Tokens)
                      & " tokens take at the speed its model generated at, as " & To_String (Frozen.Seconds_From)
                      & "=model allows, and the lease at most; /reconfigure " & To_String (Frozen.Seconds_From)
                      & "=N gives it a time of its own"
                 else "its work ran out of time:" & Natural'Image (Frozen.Max_Seconds)
                      & " s, as " & To_String (Frozen.Seconds_From) & " allows; /reconfigure "
                      & To_String (Frozen.Seconds_From) & "=N gives it longer"),
                "failed");
      return;
   elsif Ran.Code = E.Framework_Limit_Exceeded and then Limit_Named (Ran) = "the agent's steps"
     and then Isolated and then Frozen.Integrate = "qualified" and then Result.Changed_Files.Is_Empty
     and then Runner not in Parenting_Runner'Class
   then
      --  An empty qualified attempt can be retried by the coordinator
      --  under its existing grant. No workspace or partial edit is reused.
      Stop_Children (Item, Change, To_String (Result.Agent_Id), "no steps left for a report");
      Conclude ("failed", "the agent exhausted its steps without a change or final report", "failed");
      return;
   elsif E.Is_Error (Ran) and then Ran.Code = E.Framework_Limit_Exceeded
     and then Limit_Named (Ran) in "the agent's steps" | "the agent's token budget" | "the reply's length"
   then
      --  Its steps or its tokens spent are a limit as its time is: the
      --  task set aside, not failed -- the session says it waits, and the
      --  task said failed.
      Stop_Children (Item, Change, To_String (Result.Agent_Id), "the work reached a limit");
      Conclude ("blocked", Why_Of (Ran), "failed");
      return;
   elsif E.Is_Error (Ran) and then Ran.Code = E.Framework_Agent_Failed then
      --  A crash is not wrong work: what it changed is kept to be
      --  looked at, and the task set aside.
      Keep_Work (Why_Of (Ran));
      return;
   elsif E.Is_Error (Ran) then
      --  A required helper that failed is why the work could not go
      --  on, whatever the agent did after: the task set aside as the
      --  policy says, the helper's failure named first.
      declare
         Child_Why : Unbounded_String;
      begin
         --  Gone round itself after: that is why it ended, said first --
         --  it went on working past the helper, and then got nowhere; the
         --  task fails for it, the helper's failure named after.
         if not Agents.May_Complete (Item, To_String (Result.Agent_Id), Child_Why) and then Went_Round (Ran) then
            Conclude ("failed", Why_Of (Ran) & "; before that, " & To_String (Child_Why), "failed");
            return;
         elsif not Agents.May_Complete (Item, To_String (Result.Agent_Id), Child_Why) then
            Conclude ((if To_String (Frozen.On_Child_Failure) = "fail" then "failed" else "blocked"),
                      Child_Failure (To_String (Child_Why), Why_Of (Ran),
                                     To_String (Frozen.On_Child_Failure)), "failed");
            return;
         end if;
      end;
      Conclude ("failed", Why_Of (Ran), "failed");
      return;
   end if;

   --  What it used is bounded as its children's is: past its budget the
   --  work is set aside, whatever it says it did.
   if Over_Budget then
      Conclude ("blocked", "it went over its token budget", "failed");
      return;
   end if;

   --  Its state is not the agent's to write, whatever it may; and what
   --  it wrote outside its permissions is named with that, every one.
   if not Tampered.Is_Empty then
      declare
         Named    : Unbounded_String;
         Read_Out : E.Error_Info;
      begin
         Invocations.Hold (Invocations.Work_Claim, To_String (Answer), Said, Read_Out);
         Keep_Proposals_Aside;
         for Path of Tampered loop
            Append (Named, (if Named = Null_Unbounded_String then "" else ", ")
                    & State_Directory & "/" & Path);
         end loop;
         Conclude ("failed", "it changed the project's state, which was put back: "
                   & To_String (Named)
                   & (if Tamper_Left.Is_Empty then ""
                      else "; but not all of it could be: " & Comma_Separated (Tamper_Left))
                   & (if Beyond_Permissions = "" then ""
                      else "; and it changed files it may not write, which are still there:"
                           & " " & Beyond_Permissions & " -- take them out before /task complete"
                           & Sandbox_Said (Beyond_Permissions))
                   & (if Put_Back_Files.Is_Empty then ""
                      else "; and it changed files it may not write, which were put back as"
                           & " they were: " & Comma_Separated (Put_Back_Files)
                           & Sandbox_Said (Comma_Separated (Put_Back_Files))),
                   "failed");
      end;
      return;
   end if;

   --  What it changed must be what it may write, whatever it says.
   declare
      Held_Agent : Agents.Agent;
      Denied     : Unbounded_String;
   begin
      Agents.Read (Item, To_String (Result.Agent_Id), Held_Agent, Held);
      for Path of Result.Changed_Files loop
         --  Nor a check it is judged by, however it was reached.
         if Judged.Contains (Permissions.Normal (Path))
           or else (not Allows_Now (Item, Task_Id, Held_Agent, Permissions.Write_Source, Path)
                    and then not Allows_Now (Item, Task_Id, Held_Agent, Permissions.Write_Specs, Path))
         then
            Append (Denied, (if Denied = Null_Unbounded_String then "" else ", ") & Path);
         end if;
      end loop;
      if Denied /= Null_Unbounded_String or else not Put_Back_Files.Is_Empty then
         declare
            Read_Out : E.Error_Info;
         begin
            Invocations.Hold (Invocations.Work_Claim, To_String (Answer), Said, Read_Out);
            Keep_Proposals_Aside;
         end;
         if Isolated then
            Workspaces.Abandon (Item, Change, To_String (Result.Workspace_Id), Held);
         end if;
         --  Refused by the session's sandbox alone, the work is not
         --  wrong: set aside until the sandbox lets it.
         Conclude ((if Sandbox_Said (Comma_Separated (Put_Back_Files)
                                     & (if Denied = Null_Unbounded_String then ""
                                        else "," & To_String (Denied))) /= ""
                    then "blocked" else "failed"),
                   "it changed files it may not write: "
                   & (if Put_Back_Files.Is_Empty then ""
                      else Comma_Separated (Put_Back_Files) & ", which were put back as they"
                           & " were" & (if Denied = Null_Unbounded_String then "" else "; "))
                   & (if Denied = Null_Unbounded_String then ""
                      else To_String (Denied)
                           & (if Isolated then ""
                              else ", which are still in the project -- take them out before"
                                   & " /task complete"))
                   & (if Not_Put_Back.Is_Empty then ""
                      else "; putting back failed for " & Comma_Separated (Not_Put_Back))
                   & Sandbox_Said (Comma_Separated (Put_Back_Files)
                                   & (if Denied = Null_Unbounded_String then ""
                                      else "," & To_String (Denied)))
                   & Rule_Said,
                   "failed");
         return;
      end if;
   end;

   Invocations.Hold (Invocations.Work_Claim, To_String (Answer), Said, Held);
   if E.Is_Error (Held) then
      Keep_Proposals_Aside;
      declare
         Why : constant String :=
           --  In words: the field the answer lacked, not the record's name.
           (if E.Text_Of (Held, "name") = "work_claim.status"
            then "its answer did not end with the status: line that says how the work stands"
            else "its answer did not say what the harness needs: "
                 & (if Ada.Strings.Fixed.Index (E.Text_Of (Held, "name"), "work_claim.") = 1
                    then E.Text_Of (Held, "name") (E.Text_Of (Held, "name")'First + 11
                                                   .. E.Text_Of (Held, "name")'Last)
                    else E.Text_Of (Held, "name"))
                 & ": " & E.Text_Of (Held, "detail"))
           --  A call written out as text is no call: said, since the
           --  model meant one and nothing ran.
           & (if Index (Answer, """name""") > 0 and then Index (Answer, """arguments""") > 0
              then "; the answer looks like a tool call written as text, which runs"
                   & " nothing -- a model that writes its calls so needs the model's own"
                   & " call format, or a larger model"
              else "")
           & "; the answer is kept as "
           & To_String (Last_Result);
      begin
         --  Files it did change are work, whatever it said of them: kept
         --  to be looked at, not thrown away with the answer.
         if not Result.Changed_Files.Is_Empty then
            Keep_Work (Why);
         else
            Conclude ("failed", Why, "failed");
         end if;
      end;
      return;
   end if;
   Result.Claimed := To_Unbounded_String (Invocations.Claim (Said, "status"));
   Result.Summary := To_Unbounded_String (Own_Words (Invocations.Claim (Said, "summary")));

   --  A change it says it made and did not is a claim the files refute:
   --  whatever else it did, its answer cannot be taken.
   if To_String (Result.Claimed) = "done" then
      declare
         Missing       : Unbounded_String;
         Missing_Count : Natural := 0;
      begin
         for Line of Lines_Of (Replaced (Invocations.Claim (Said, "changed_files"))) loop
            declare
               Path  : constant String := Claimed_Path (Line);
            begin
               --  A file there, written as it was, is no false claim:
               --  only one that is not there at all is. A name no file can
               --  have -- a control character in it -- is not one there.
               if Path /= "" and then not Result.Changed_Files.Contains (Path)
                 and then not (not Isolated and then Earlier_Changed.Contains (Path))
                 and then ((for some C of Path => C < ' ')
                           or else not Ada.Directories.Exists (Hostkit.Fs.Join (To_String (Place), Path)))
               then
                  Missing_Count := Missing_Count + 1;
                  if Missing_Count <= 10 then
                     Append (Missing, (if Missing = Null_Unbounded_String then "" else ", ") & Path);
                  end if;
               end if;
            end;
         end loop;
         if Missing_Count > 10 then
            Append (Missing, " and" & Natural'Image (Missing_Count - 10) & " more");
         end if;
         if Missing /= Null_Unbounded_String then
            Keep_Proposals_Aside;
            --  Kept as an issue, as what an attempt reports is: found
            --  again by /result beside the rest.
            declare
               Claimed : Results.Result :=
                 (Kind       => Results.Diagnostic,
                  Producer   => Result.Agent_Id,
                  Summary    => To_Unbounded_String
                                  (Task_Id & " failed: its answer says it changed " & To_String (Missing)
                                   & ", which is not there"),
                  Payload    => To_Unbounded_String (Invocations.Claim (Said, "changed_files")),
                  Provenance => Result.Invocation_Id,
                  others     => <>);
               Held : E.Error_Info;
            begin
               Results.Add (Item, Change, Claimed, Held);
            end;
            Conclude ("failed", "it says it changed " & To_String (Missing)
                      & ", which is not there", "failed");
            return;
         end if;
      end;
   end if;

   --  An agent does not enlarge its task. Work it found beyond it
   --  becomes candidate tasks, one a line, where it may propose them --
   --  a person still accepts them -- and is kept as an issue where it may
   --  not; issues are kept either way.
   declare
      Proposed  : constant Name_Lists.Vector :=
        Lines_Of (Invocations.Claim (Said, "proposed_tasks"));
      Parts     : constant Name_Lists.Vector :=
        Lines_Of (Invocations.Claim (Said, "parts"));
      Held_Root : Agents.Agent;
      Defined   : Records.Item;
      May_Propose : Boolean;
      Kept_Back : Unbounded_String;

      --  Whether the parts it asks for are children: only where its agent
      --  may create them; otherwise they are proposals of their own.
      Parts_Are_Children : Boolean := True;

      --  What this answer has made so far, by title in lower case, and
      --  as what.
      Made_Titles : Name_Lists.Vector;
      Made_Ids    : Name_Lists.Vector;

      --  A task of that title there already: this one, or one not
      --  ended. What is proposed twice is made once.
      --  A task of that title there already, which this answer's line
      --  is: one made from this same answer; for a proposal, one not
      --  ended; for a part, one of this task's own parts, done or not.
      --  Never this task itself.
      --  A task named as what it is: a part says whose.
      function Described (Other : String) return String is
         Its  : Records.Item;
         Read : E.Error_Info;
      begin
         Tasks.Definition (Item, Other, Its, Read);
         return Other
           & (if E.Is_Ok (Read) and then Records.Get (Its, "parent") /= ""
              then " (a part of " & Records.Get (Its, "parent") & ")" else "");
      end Described;

      function Same_Title (Title : String; Part : Boolean := False) return String is
         Lower : constant String := Ada.Characters.Handling.To_Lower (Title);
      begin
         for Made in 1 .. Natural (Made_Titles.Length) loop
            if Made_Titles (Made) = Lower then
               return Made_Ids (Made);
            end if;
         end loop;
         --  A proposal of this very task is this task.
         if not Part then
            declare
               Its  : Records.Item;
               Read : E.Error_Info;
            begin
               Tasks.Definition (Item, Task_Id, Its, Read);
               if E.Is_Ok (Read)
                 and then Ada.Characters.Handling.To_Lower (Records.Get (Its, "title")) = Lower
               then
                  return Task_Id;
               end if;
            end;
         end if;
         --  For a proposal, a task of any state: one a person rejected
         --  or cancelled is not proposed again.
         for Other of Tasks.List (Item) loop
            if Other /= Task_Id then
               declare
                  Its  : Records.Item;
                  Read : E.Error_Info;
               begin
                  Tasks.Definition (Item, Other, Its, Read);
                  if E.Is_Ok (Read)
                    and then Ada.Characters.Handling.To_Lower (Records.Get (Its, "title")) = Lower
                    and then (not Part or else Records.Get (Its, "parent") = Task_Id)
                    and then (not Part
                              or else Tasks.State_Of (Item, Other) not in "cancelled" | "rejected")
                  then
                     return Other;
                  end if;
               end;
            end if;
         end loop;
         return "";
      end Same_Title;

   begin
      Agents.Read (Item, To_String (Result.Agent_Id), Held_Root, Held);
      May_Propose := E.Is_Ok (Held)
        and then Allows_Now (Item, Task_Id, Held_Root, Permissions.Propose_Tasks);
      Tasks.Definition (Item, Task_Id, Defined, Held);
      for Line of Proposed loop
         declare
            --  TITLE, then as it may say, ; kind=K ; component=C ;
            --  depends_on=TASK -- a candidate's own, not assumed from this
            --  task; it is proposal data until a person accepts it.
            Parts_Of : constant Name_Lists.Vector := Split_On (Line, ';');
            Title  : constant String :=
              (if Parts_Of.Is_Empty then "" else Trim (Parts_Of.First_Element));
            Fields : Tasks.Field_Map;
            Made   : Unbounded_String;

            function Said_Of (Name, Default : String) return String is
            begin
               for Part of Parts_Of loop
                  declare
                     Bare  : constant String := Trim (Part);
                     Equal : constant Natural := Ada.Strings.Fixed.Index (Bare, "=");
                  begin
                     if Equal > Bare'First and then Trim (Bare (Bare'First .. Equal - 1)) = Name
                     then
                        return Trim (Bare (Equal + 1 .. Bare'Last));
                     end if;
                  end;
               end loop;
               return Default;
            end Said_Of;
         begin
            if Title = "" or else Title = "-" then
               null;
            elsif May_Propose and then Made_Titles.Contains
                                         (Ada.Characters.Handling.To_Lower (Title))
            then
               --  Said twice in this answer: made once, and said so.
               if not Result.Twice.Contains (Title) then
                  Result.Twice.Append (Title);
               end if;
            elsif May_Propose and then Same_Title (Title) /= "" then
               declare
                  Other : constant String := Same_Title (Title);
                  State : constant String := Tasks.State_Of (Item, Other);
                  Said  : constant String :=
                    Title & ": "
                    & (if Other = Task_Id then "it is this task"
                       elsif State in "rejected" | "cancelled"
                       then "it is " & Other & ", which was " & State
                       else "it is " & Described (Other) & " already");
               begin
                  --  Said once, however often the answer says it.
                  if not Result.Kept_Back.Contains (Said) then
                     Result.Kept_Back.Append (Said);
                  end if;
               end;
            elsif May_Propose then
               Fields.Include ("title", Title);
               Fields.Include ("kind", Said_Of ("kind", Records.Get (Defined, "kind")));
               if Said_Of ("component", Records.Get (Defined, "component")) /= "" then
                  Fields.Include
                    ("component", Said_Of ("component", Records.Get (Defined, "component")));
               end if;
               if Said_Of ("depends_on", "") /= "" then
                  Fields.Include ("depends_on", Said_Of ("depends_on", ""));
               end if;
               Fields.Include ("notes", "proposed working on " & Task_Id);
               --  Made by an agent, from the task it was working on.
               Tasks.Create
                 (Item, Change, Fields, "agent " & To_String (Result.Agent_Id), Task_Id,
                  Made, Held);
               if E.Is_Ok (Held) then
                  Result.Proposed.Append (To_String (Made));
                  Made_Titles.Append (Ada.Characters.Handling.To_Lower (Title));
                  Made_Ids.Append (To_String (Made));
               else
                  Append (Kept_Back, ASCII.LF & "asked for: " & Trim (Line));
                  Result.Kept_Back.Append (Title & ": " & Why_Of (Held));
               end if;
            --  Kept as the answer said it, kind and component with it, so
            --  that it can be made by hand as it was meant; said once.
            elsif not Result.Kept_Back.Contains
                        (Trim (Line) & ": this task's agent may not propose tasks")
            then
               Append (Kept_Back, ASCII.LF & "asked for: " & Trim (Line));
               Result.Kept_Back.Append (Trim (Line) & ": this task's agent may not propose tasks");
            end if;
         end;
      end loop;

      --  The parts it would split its task into: proposal data, not a
      --  split -- candidate children, which a person accepts or not, and
      --  the task itself is left as the answer leaves it.
      --  A split is held to the limits children are: no more parts than
      --  create_children's max_children, and none below its max_depth.
      declare
         --  Parts are proposals, which propose_tasks allows; how many,
         --  and how deep, create_children bounds -- the agent's, or where
         --  it has none, the project's.
         --  As the project allows it now: a grant taken away since the run
         --  began bounds nothing.
         function Live_Grant return Permissions.Grant is
            Given : Permissions.Grant := Held_Root.Allowed (Permissions.Create_Children);
         begin
            if not Allows_Now (Item, Task_Id, Held_Root, Permissions.Create_Children) then
               Given.Granted := False;
            end if;
            return Given;
         end Live_Grant;

         Own   : constant Permissions.Grant := Live_Grant;
         Limit : constant Permissions.Grant :=
           (if Own.Granted then Own
            else Permissions.Effective (Item, "", "", Within_Sandbox => False)
                   (Permissions.Create_Children));
         Depth : Natural := 0;
         Up    : Unbounded_String := To_Unbounded_String (Task_Id);
      begin
         loop
            declare
               Defined_Up : Records.Item;
               Read_Up    : E.Error_Info;
            begin
               Tasks.Definition (Item, To_String (Up), Defined_Up, Read_Up);
               --  A parent that will not read may be deep: taken as at the
               --  bound, so no part goes past it unseen.
               if E.Is_Error (Read_Up) then
                  Depth := Natural'Max (Depth, 65);
               end if;
               exit when E.Is_Error (Read_Up) or else Records.Get (Defined_Up, "parent") = ""
                 or else Depth > 64;
               Up := To_Unbounded_String (Records.Get (Defined_Up, "parent"));
               Depth := Depth + 1;
            end;
         end loop;
         Parts_Are_Children := Own.Granted;
         --  Bounded as helpers are too: the project's agents.max_depth
         --  and agents.max_children hold for parts as for children.
         declare
            Bounds   : constant Agents.Limits := Frozen.Limits;
            Deepest  : constant Natural := Natural'Min (Limit.Max_Depth, Bounds.Max_Depth);
            Most     : constant Natural := Natural'Min (Limit.Max_Children, Bounds.Max_Children);
         begin
            Split_Room := (if not Limit.Granted then 0
                           elsif Depth + 1 > Deepest then 0
                           else Most);
            Split_Why := To_Unbounded_String
              (if not Limit.Granted
               then "the project grants no create_children, which bounds parts"
               elsif Depth + 1 > Deepest
               then "a part here would be" & Natural'Image (Depth + 1) & " below the task it came"
                    & " from, past "
                    & (if Bounds.Max_Depth < Limit.Max_Depth then "agents.max_depth"
                       else "create_children's max_depth")
                    & Natural'Image (Deepest)
               else "past " & (if Bounds.Max_Children < Limit.Max_Children then "agents.max_children"
                               else "create_children's max_children")
                    & Natural'Image (Most));
         end;
      end;
      for Line of Parts loop
         declare
            Title  : constant String := Trim (Line);
            Fields : Tasks.Field_Map;
            Made   : Unbounded_String;
         begin
            if Title = "" or else Title = "-" then
               null;

            --  Its agent may not make children: the part is a proposal
            --  of its own, with no parent to wait for it.
            elsif May_Propose and then not Parts_Are_Children then
               if Made_Titles.Contains (Ada.Characters.Handling.To_Lower (Title)) then
                  null;
               elsif Same_Title (Title) /= "" then
                  Result.Kept_Back.Append (Title & ": it is " & Described (Same_Title (Title))
                                           & " already");
               else
                  Fields.Include ("title", Title);
                  Fields.Include ("kind", Records.Get (Defined, "kind"));
                  if Records.Get (Defined, "component") /= "" then
                     Fields.Include ("component", Records.Get (Defined, "component"));
                  end if;
                  Fields.Include ("notes", "proposed as a part of " & Task_Id
                                  & ", whose agent may not make children");
                  Tasks.Create
                    (Item, Change, Fields, "agent " & To_String (Result.Agent_Id), Task_Id,
                     Made, Held);
                  if E.Is_Ok (Held) then
                     Result.Proposed.Append (To_String (Made));
                     Parts_Proposed.Append (To_String (Made));
                     Made_Titles.Append (Ada.Characters.Handling.To_Lower (Title));
                     Made_Ids.Append (To_String (Made));
                  else
                     Append (Kept_Back, ASCII.LF & "part asked for: " & Title);
                     Result.Kept_Back.Append (Title & ": " & Why_Of (Held));
                  end if;
               end if;
            elsif May_Propose and then Same_Title (Title, Part => True) = ""
              and then Natural (Split_Into.Length) >= Split_Room
            then
               Append (Kept_Back, ASCII.LF & "part asked for: " & Title);
               Result.Kept_Back.Append (Title & ": " & To_String (Split_Why));

            --  A part there already -- from an earlier split, or twice in
            --  this answer -- is that part, not another.
            elsif May_Propose and then Same_Title (Title, Part => True) /= "" then
               if not Split_Into.Contains (Same_Title (Title, Part => True)) then
                  Split_Into.Append (Same_Title (Title, Part => True));
               end if;
            elsif May_Propose then
               Fields.Include ("title", Title);
               Fields.Include ("kind", Records.Get (Defined, "kind"));
               Fields.Include ("parent", Task_Id);
               if Records.Get (Defined, "component") /= "" then
                  Fields.Include ("component", Records.Get (Defined, "component"));
               end if;
               Tasks.Create
                 (Item, Change, Fields, "agent " & To_String (Result.Agent_Id), Task_Id,
                  Made, Held);
               if E.Is_Ok (Held) then
                  Result.Proposed.Append (To_String (Made));
                  Split_Into.Append (To_String (Made));
                  Made_Titles.Append (Ada.Characters.Handling.To_Lower (Title));
                  Made_Ids.Append (To_String (Made));
               else
                  Append (Kept_Back, ASCII.LF & "part asked for: " & Title);
                  Result.Kept_Back.Append (Title & ": " & Why_Of (Held));
               end if;
            else
               if not Result.Kept_Back.Contains
                        (Title & ": this task's agent may not propose tasks or parts")
               then
                  Append (Kept_Back, ASCII.LF & "part asked for: " & Title);
                  Result.Kept_Back.Append (Title & ": this task's agent may not propose tasks or"
                                           & " parts");
               end if;
            end if;
         end;
      end loop;

      --  Decisions and specifications it proposes: entries in their
      --  registers, proposed or candidate, that govern nothing until a
      --  person accepts them.
      for Register in Intent.Specification .. Intent.Decision loop
         if Register /= Intent.Requirement then
            for Line of Lines_Of
              (Invocations.Claim
                 (Said, (if Register = Intent.Decision then "decisions" else "specifications")))
            loop
               declare
                  Text  : constant String := Trim (Line);
                  Stop  : constant Natural := Ada.Strings.Fixed.Index (Text, ". ");
                  Title : constant String :=
                    (if Stop in Text'First .. Text'First + 70 then Text (Text'First .. Stop)
                     elsif Text'Length > 70 then Text (Text'First .. Text'First + 69)
                     else Text);
                  Made  : Unbounded_String;
               begin
                  if Text = "" or else Text = "-" then
                     null;
                  elsif May_Propose then
                     Intent.Propose
                       (Item, Change, Register, "", Title, Text, "",
                        To_String (Result.Agent_Id), "", "project", Made, Held);
                     if E.Is_Ok (Held) then
                        Result.Proposed.Append (To_String (Made));
                     else
                        Append (Kept_Back, ASCII.LF & "asked for: " & Text);
                     end if;
                  else
                     Append (Kept_Back, ASCII.LF & "asked for: " & Text);
                  end if;
               end;
            end loop;
         end if;
      end loop;

      --  Tasks it says this one should wait for: said, and kept, never
      --  asserted -- a person makes the dependency with task depend.
      for Line of Lines_Of (Invocations.Claim (Said, "waits_for")) loop
         if Trim (Line) not in "" | "-" then
            Append (Kept_Back, ASCII.LF & "waits for: " & Trim (Line));
            Result.Waits_For.Append (Trim (Line));
         end if;
      end loop;

      declare
         function Not_Proposed return String is
            Why : Unbounded_String;
         begin
            for Line of Result.Kept_Back loop
               Append (Why, ASCII.LF & "not proposed: " & Line);
            end loop;
            return To_String (Why);
         end Not_Proposed;

         Found : constant String :=
           Invocations.Claim (Said, "issues") & To_String (Kept_Back) & Not_Proposed;
         --  An issue, not a proposal: what it may not propose is
         --  returned to be seen, not kept as work to be accepted.
         Issue : Results.Result :=
           (Kind       => Results.Diagnostic,
            Producer   => Result.Agent_Id,
            Summary    => To_Unbounded_String ("issues found working on " & Task_Id),
            Payload    => To_Unbounded_String (Found),
            Provenance => Result.Invocation_Id,
            others     => <>);
      begin
         if Trim (Found) /= "" then
            Results.Add (Item, Change, Issue, Status);
            if E.Is_Ok (Status) then
               --  Found again by its identifier: in the report, and in
               --  the task's audit.
               Result.Issue_Id := Issue.Id;
               Annotate (Item, Change, Task_Id, "issues", To_String (Issue.Id));
            end if;
         end if;
      end;
      if E.Is_Ok (Status) then
         Stores.Commit (Item, Change, Status);
      end if;
      if E.Is_Error (Status) then
         return;
      end if;
   end;

   --  Not done, it says, but asks for its work to be checked: the
   --  evidence is taken and kept, and the task still goes where the
   --  answer says.
   if To_String (Result.Claimed) /= "done"
     and then Invocations.Claim (Said, "verify") = "yes"
   then
      declare
         Chosen : constant Verification.Choice :=
           Verification.Choose (Item, Task_Id, Work_Changed,
                               Own_Profile => To_String (Frozen.Verification_Profile));
         Passed : Boolean;
      begin
         if To_String (Chosen.Profile) /= "" then
            --  In the tree the work was written in: run in the project, a
            --  workspace's work was judged by code it never touched.
            Verification.Run_Profile
              (Item, Change, To_String (Chosen.Profile), Task_Id, Result.Evidence_Id, Passed,
               Held, Given => Chosen.Given, Stands_For => To_String (Chosen.Stands_For),
               Workspace => (if Isolated then To_String (Place) else ""),
               Definition => Frozen_Definition (To_String (Chosen.Profile)),
               Selection => To_String (Chosen.Selection), Derived => Chosen.Derived);
            if E.Is_Ok (Held) then
               Stores.Commit (Item, Change, Status);
            else
               Change := Stores.No_Changes;
               Result.Evidence_Id := Null_Unbounded_String;
            end if;
         end if;
      end;
   end if;

   --  Blocked, it says, with nothing split off and files changed: where
   --  the task's own checks pass on them, and check something, the work is
   --  taken as done, what it said kept beside it. Steelman-14B made the
   --  change a task asked for and said it was blocked, needing the harness
   --  to run the checks -- which the harness then ran, and they passed.
   if To_String (Result.Claimed) = "blocked" and then Split_Into.Is_Empty
     and then not Result.Changed_Files.Is_Empty
   then
      declare
         Chosen   : constant Verification.Choice :=
           Verification.Choose (Item, Task_Id, Work_Changed,
                               Own_Profile => To_String (Frozen.Verification_Profile));
         Passed   : Boolean := False;
         Evidence : Unbounded_String;
         Ran      : E.Error_Info;

         --  Whether a check the evidence records ran more than the command
         --  true, which /init writes where no check was named.
         function Checks_Something return Boolean is
            Value : Records.Item;
            Read  : E.Error_Info;
            Mark  : constant String := "command=true,";
         begin
            Stores.Read (Item, Verification_Area, To_String (Evidence), Value, Read);
            if E.Is_Error (Read) then
               return False;
            end if;
            for Index in 1 .. Records.Field_Count (Value) loop
               declare
                  Field : constant String := Records.Field_Name (Value, Index);
                  Said  : constant String := Records.Get (Value, Field);
               begin
                  if Field'Length > 11 and then Field (Field'First .. Field'First + 10) = "parameters."
                    and then not (Said'Length >= Mark'Length
                                  and then Said (Said'First .. Said'First + Mark'Length - 1) = Mark)
                  then
                     return True;
                  end if;
               end;
            end loop;
            return False;
         end Checks_Something;
      begin
         if To_String (Chosen.Profile) /= "" then
            Verification.Run_Profile
              (Item, Change, To_String (Chosen.Profile), Task_Id, Evidence, Passed,
               Ran, Given => Chosen.Given, Stands_For => To_String (Chosen.Stands_For),
               Workspace => (if Isolated then To_String (Place) else ""),
               Definition => Frozen_Definition (To_String (Chosen.Profile)),
               Selection => To_String (Chosen.Selection), Derived => Chosen.Derived);
            if E.Is_Ok (Ran) then
               Stores.Commit (Item, Change, Status);
               if E.Is_Error (Status) then
                  return;
               end if;
               if Passed and then Checks_Something then
                  Result.Summary := To_Unbounded_String
                    ("its agent said blocked -- " & To_String (Result.Summary)
                     & " -- and the task's checks pass on what it changed, so it is taken as done");
                  Result.Claimed := To_Unbounded_String ("done");
               end if;
            else
               Change := Stores.No_Changes;
            end if;
         end if;
      end;
   end if;

   if To_String (Result.Claimed) in "blocked" | "issue" and then not Split_Into.Is_Empty
     and then (for all Part of Split_Into => Tasks.State_Of (Item, Part) = "complete")
   then
      --  Split again into parts all done: nothing is left to wait for,
      --  and waiting would only bring it back here.
      Conclude ("blocked", "its parts " & Comma_Separated (Split_Into) & " are complete and it"
                & " asked for them again; /task complete " & Task_Id & " takes it as done",
                "completed");
      return;
   elsif To_String (Result.Claimed) in "blocked" | "issue" then
      --  Split into parts, it waits for them: once they are accepted and
      --  done it goes back to work on its own, and not before.
      Conclude ("blocked",
                (if Split_Into.Is_Empty then To_String (Result.Summary)
                 else Tasks.Waiting_For (Split_Into) & " (" & To_String (Result.Summary) & ")")
                & (if Parts_Proposed.Is_Empty then ""
                   else "; its agent may not make children, so the parts it asked for are"
                        & " proposals of their own (" & Comma_Separated (Parts_Proposed)
                        & "): /task split " & Task_Id & " makes parts of it by hand"),
                "completed");
      return;
   elsif To_String (Result.Claimed) = "failed" then
      Conclude ("failed", To_String (Result.Summary), "completed");
      return;
   end if;

   --  Done, it says -- but not while a child it needed is going or
   --  failed.
   --  Where the policy lets a parent go on another way, it may -- once
   --  it has said how, which is kept beside the failure it went past.
   declare
      Why     : Unbounded_String;
      Still   : Unbounded_String;
      Instead : constant String := Trim (Invocations.Claim (Said, "instead"));
      Going_On : constant Boolean :=
        To_String (Frozen.On_Child_Failure) = "continue" and then Instead not in "" | "-";
   begin
      if not Agents.May_Complete (Item, To_String (Result.Agent_Id), Why) then
         if not Going_On
           or else not Agents.May_Complete
                         (Item, To_String (Result.Agent_Id), Still, Past_Failures => True)
         then
            if Going_On then
               Why := Still;
            elsif To_String (Frozen.On_Child_Failure) = "continue" then
               --  continue set, and no instead: said why it did not go on.
               Append (Why, " (agents.on_child_failure is continue, which goes on only when the agent says"
                            & " instead: how it did the failed part; it said nothing of it)");
            end if;
            Conclude ((if To_String (Frozen.On_Child_Failure) = "fail" then "failed"
                       else "blocked"),
                      To_String (Why), "completed");
            return;
         end if;
         declare
            Kept : Results.Result :=
              (Kind       => Results.Diagnostic,
               Producer   => Result.Agent_Id,
               Summary    => To_Unbounded_String
                               ("went on past a failed required child: " & To_String (Why)),
               Payload    => To_Unbounded_String (Instead),
               Provenance => Result.Invocation_Id,
               others     => <>);
         begin
            Results.Add (Item, Change, Kept, Status);
            if E.Is_Ok (Status) then
               Stores.Commit (Item, Change, Status);
            end if;
            if E.Is_Error (Status) then
               return;
            end if;
         end;
      end if;
   end;

   --  The routine the project gives the harness, not the model: its
   --  generators, then its formatter, each a profile named by scalar
   --  stage.generate and stage.format, run where the work was written.
   --  What they change is the task's change; one that does not pass
   --  sets the task aside with its evidence.
   for Stage of Name_Lists.Vector'(["generate", "format"]) loop
      declare
         Profile  : constant String :=
           To_String (if Stage = "generate" then Frozen.Generate_Stage else Frozen.Format_Stage);
         Evidence : Unbounded_String;
         Passed   : Boolean;
         Ran      : E.Error_Info;
      begin
         if Profile /= "" then
            declare
               Before : constant Configurations.Value_Maps.Map :=
                 Snapshot (To_String (Place), Repository.Roots_Of (Item));
            begin
               Verification.Run_Profile
                 (Item, Change, Profile, Task_Id, Evidence, Passed, Ran,
                  Workspace => (if Isolated then To_String (Place) else ""));
               if E.Is_Ok (Ran) then
                  Stores.Commit (Item, Change, Ran);
               end if;
               --  Not run, or not kept: nothing of it is committed with the
               --  conclusion, and no evidence that is not there is named.
               if E.Is_Error (Ran) then
                  Change := Stores.No_Changes;
                  Evidence := Null_Unbounded_String;
               end if;
               if E.Is_Error (Ran) or else not Passed then
                  Conclude ("blocked",
                            "its " & Stage & " stage did not pass"
                            & (if Evidence = Null_Unbounded_String then ": " & Why_Of (Ran)
                               else " (" & To_String (Evidence) & ")"),
                            "completed");
                  return;
               end if;
               declare
                  After : constant Configurations.Value_Maps.Map :=
                    Snapshot (To_String (Place), Repository.Roots_Of (Item));
               begin
                  for Position in After.Iterate loop
                     declare
                        Path : constant String := Configurations.Value_Maps.Key (Position);
                     begin
                        if (not Before.Contains (Path)
                            or else Before (Path) /= Configurations.Value_Maps.Element (Position))
                          and then not Result.Changed_Files.Contains (Path)
                        then
                           Result.Changed_Files.Append (Path);
                        end if;
                     end;
                  end loop;
                  declare
                     Files_Text : Unbounded_String;
                     Prints     : Unbounded_String;
                     Project    : constant String := Ada.Directories.Containing_Directory (Stores.Root (Item));
                  begin
                     for Path of Result.Changed_Files loop
                        Append (Files_Text, (if Files_Text = Null_Unbounded_String then ""
                                             else [1 => ASCII.LF]) & Path);
                     end loop;
                     --  In the project itself, as before the stage: an earlier
                     --  attempt's files still this task's, and each file's
                     --  print as the stage left it -- the print of before
                     --  read a formatted file as no task's work.
                     if not Isolated then
                        for Path of Earlier_Changed loop
                           if not Result.Changed_Files.Contains (Path) then
                              Append (Files_Text, (if Files_Text = Null_Unbounded_String then ""
                                                   else [1 => ASCII.LF]) & Path);
                           end if;
                        end loop;
                        Append (Prints, Earlier_Prints (Result.Changed_Files));
                        for Path of Result.Changed_Files loop
                           Append (Prints, Path & ASCII.HT & File_Print (Hostkit.Fs.Join (Project, Path)) & ASCII.LF);
                        end loop;
                        Annotate (Item, Change, Task_Id, "taken_in", To_String (Prints));
                     end if;
                     Annotate (Item, Change, Task_Id, "changed_files", To_String (Files_Text));
                     Model_Runner.Race_Points.Here (Model_Runner.Race_Points.Stage_Files_Kept);
                     Stores.Commit (Item, Change, Status);
                     --  Not kept, the task goes no further: verified and
                     --  completed, its state lacked the files the stage
                     --  changed.
                     if E.Is_Error (Status) then
                        return;
                     end if;
                  end;
               end;
            end;
         end if;
      end;
   end loop;

   --  Done, it says. The harness decides -- held again for as long as
   --  that may take.
   Hold (Lease_Seconds (Item));
   if E.Is_Ok (Status) then
      Tasks.Move (Item, Change, Task_Id, "verification", "", Status => Status);
   end if;
   if E.Is_Ok (Status) then
      Stores.Commit (Item, Change, Status);
   end if;
   if E.Is_Error (Status) then
      return;
   end if;

   --  What it was told changed its meaning while it worked: its work is
   --  for words it never saw, and is not credited on the new ones -- set
   --  aside, kept, and said; accepted again, it runs on what they say now.
   declare
      Changed : constant String := Authority_Changed (Item, To_String (Result.Manifest_Id));
   begin
      if Changed /= "" then
         Conclude ("blocked", Changed & " changed its meaning while this attempt ran, so its work answers"
                   & " words it was not told of; /task accept " & Task_Id & " runs it again on what they"
                   & " say now", "completed");
         return;
      end if;
   end;

   --  Work written apart is taken in before it is verified: by the
   --  harness when the configuration says so, otherwise left waiting for
   --  whoever has the right.
   if Isolated then
      --  Nothing changed where its kind must change something: there is
      --  nothing to take in, and it is blocked now, as it is where work
      --  is written in the project itself -- not after an integration.
      if Result.Changed_Files.Is_Empty
        and then Tasks.Gate_Names (Item, Kind_Of_Task (Item, Task_Id))
                   .Contains ("implementation_present")
      then
         declare
            Given_Up : E.Error_Info;
         begin
            Workspaces.Abandon (Item, Change, To_String (Result.Workspace_Id), Given_Up);
            Conclude ("blocked", "its work changed no file, so there is nothing in "
                      & To_String (Result.Workspace_Id) & " to take in", "completed");
         end;
         return;
      end if;
      --  Checked where it was written, before anyone takes it in: the
      --  evidence says how it stands, and only work that passed is taken
      --  in on its own.
      declare
         Chosen : constant Verification.Choice :=
           Verification.Choose (Item, Task_Id, Work_Changed,
                               Own_Profile => To_String (Frozen.Verification_Profile));
         Space  : Workspaces.Workspace;
         --  Passed only where checks ran and passed: with no profile to
         --  run, work was taken in on its own unchecked, and the task was
         --  blocked for having none only after. Work that changed nothing has
         --  nothing to check, and goes on.
         Passed : Boolean := Workspaces.Changes (Item, To_String (Result.Workspace_Id)).Is_Empty;
         Said   : Unbounded_String;
      begin
         Workspaces.Read (Item, To_String (Result.Workspace_Id), Space, Held);
         if E.Is_Ok (Held) and then To_String (Chosen.Profile) /= "" then
            Verification.Run_Profile
              (Item, Change, To_String (Chosen.Profile), Task_Id, Result.Evidence_Id, Passed,
               Held, Given => Chosen.Given, Stands_For => To_String (Chosen.Stands_For),
               Workspace => To_String (Space.Path),
               Definition => Frozen_Definition (To_String (Chosen.Profile)),
               Selection => To_String (Chosen.Selection), Derived => Chosen.Derived);
            if E.Is_Ok (Held) then
               --  Its evidence, as the task's audit reads it.
               Annotate (Item, Change, Task_Id, "current_verification",
                         To_String (Result.Evidence_Id));
               Stores.Commit (Item, Change, Held);
            end if;
            --  Not run, cancelled, or not kept: no evidence is named that
            --  is not there, and the run ends saying which.
            if E.Is_Error (Held) then
               Change := Stores.No_Changes;
               Result.Evidence_Id := Null_Unbounded_String;
               Conclude ("blocked",
                         (if Interrupted (Held) then "its check in " & To_String (Result.Workspace_Id)
                                                    & " was cancelled"
                          else "its check in " & To_String (Result.Workspace_Id) & " could not run: "
                               & Why_Of (Held)),
                         "completed");
               return;
            end if;
            Said := To_Unbounded_String
              ("; checked in it: " & (if Passed then "passed" else "did not pass")
               & (if Result.Evidence_Id = Null_Unbounded_String then ""
                  else " (" & To_String (Result.Evidence_Id) & ")"));
         end if;
         --  Work that does not pass where it was written is not taken in
         --  -- and not thrown away either: what nearly does is what is
         --  put right. It waits in its workspace, with what failed.
         if not Passed and then Result.Evidence_Id /= Null_Unbounded_String then
            declare
               Evidence : constant String := To_String (Result.Evidence_Id);
               Space_Id : constant String := To_String (Result.Workspace_Id);
            begin
               Conclude ("", Evidence & " did not pass in " & Space_Id
                         & ", so nothing was taken in"
                         & First_Diagnostics (Item, Evidence)
                         & "; the work is kept there -- put it right in " & Space_Id
                         & " and /task integrate " & Task_Id & " checks it again, or /task integrate "
                         & Task_Id & " discard gives it up and does the task afresh", "completed");
            end;
            return;
         --  Nothing written, nothing to take in: it goes on at once, as
         --  an analysis's answer is all its work.
         elsif Must_Wait_For_Integration then
            --  What it did not report is kept, for the taking in to say.
            if Unreported_Note /= "" then
               Annotate (Item, Change, Task_Id, "unreported_files",
                         Unreported_Note (Unreported_Note'First + 41 .. Unreported_Note'Last));
            end if;
            Conclude ("", To_String (Result.Workspace_Id) & " waits to be taken in"
                      & To_String (Said)
                      & (if Unreported_Note = "" then "" else "; " & Unreported_Note),
                      "completed");
            return;
         elsif not Passed then
            Conclude ("", To_String (Result.Workspace_Id) & " waits to be taken in"
                      & To_String (Said) & ", so it is not taken in on its own", "completed");
            return;
         end if;
      end;

      --  The harness takes it in for the agent only when the agent may
      --  ask for that.
      declare
         Held_Root : Agents.Agent;
      begin
         Agents.Read (Item, To_String (Result.Agent_Id), Held_Root, Held);
         if (E.Is_Error (Held)
             or else not Allows_Now (Item, Task_Id, Held_Root, Permissions.Request_Integration))
           and then not (Ada.Strings.Fixed.Index (May_Do (Item, Task_Id), "write") = 0
                         and then Workspaces.Changes (Item, To_String (Result.Workspace_Id)).Is_Empty)
         then
            Conclude ("", To_String (Result.Workspace_Id) & " waits to be taken in: its"
                      & " agent may not request integration", "completed");
            return;
         end if;
      end;
      declare
         Taken : Name_Lists.Vector;
      begin
         Workspaces.Integrate
           (Item, Change, To_String (Result.Workspace_Id), True, Taken, Held);
         if E.Is_Error (Held) then
            Change := Stores.No_Changes;
            Conclude ("blocked", "its workspace cannot be taken in: "
                      & Why_Of (Held), "completed");
            return;
         end if;
         Report_Integration
           (Item, Change, To_String (Result.Workspace_Id), Task_Id, Taken, Status);
         --  The files taken in kept with their records, or put back: kept
         --  once the change is marked, whatever fails after it.
         declare
            Settled : E.Error_Info;
            Marked  : Boolean := False;
         begin
            if E.Is_Ok (Status) then
               Stores.Commit (Item, Change, Status, Marked);
            end if;
            Workspaces.Settle_Integration
              (Item, To_String (Result.Workspace_Id), Kept => Marked, Status => Settled);
            if E.Is_Ok (Status) then
               Status := Settled;
            end if;
         end;
         if E.Is_Error (Status) then
            return;
         end if;
         declare
            Left : E.Error_Info;
         begin
            Workspaces.Release (Item, To_String (Result.Workspace_Id), Left);
            if E.Is_Error (Left) then
               Result.Tree_Left := To_Unbounded_String (Why_Of (Left));
            end if;
         end;
         --  Taken in, its work is the project's: what a failure there
         --  keeps of its files is read from the project, not from the tree
         --  just let go -- read there, it kept nothing.
         Place := To_Unbounded_String (Project);
      end;
   end if;

   --  Verified as widely as what it changed reaches, by the project's
   --  policy: a model has no say in it.
   declare
      Chosen  : constant Verification.Choice :=
        Verification.Choose (Item, Task_Id, Work_Changed,
                               Own_Profile => To_String (Frozen.Verification_Profile));
      Profile : constant String := To_String (Chosen.Profile);
      Passed  : Boolean := False;
      Health_Evidence : Unbounded_String;
   begin
      Result.Scope := Chosen.Scope;
      Result.Scope_Reason := Chosen.Reason;
      if Profile = "" then
         Conclude ("blocked", "no verification profile applies to it", "completed");
         return;
      end if;
      Verification.Run_Profile
        (Item, Change, Profile, Task_Id, Result.Evidence_Id, Passed, Status,
         Given => Chosen.Given, Stands_For => To_String (Chosen.Stands_For),
         Definition => Frozen_Definition (Profile),
         Selection => To_String (Chosen.Selection), Derived => Chosen.Derived);
      if E.Is_Ok (Status) then
         Model_Runner.Code_Health.Lifecycle.Record_Full_Verification
           (Item, Change, Task_Id, To_String (Result.Agent_Id),
            To_String (Result.Invocation_Id), To_String (Result.Evidence_Id),
            Passed, Health_Evidence, Status);
      end if;
      if E.Is_Error (Status) then
         Held := Status;
         Status := E.Success;
         Result.Evidence_Id := Null_Unbounded_String;
         Change := Stores.No_Changes;
         Conclude ("blocked", (if Interrupted (Held) then "its verification was cancelled"
                               else "its verification could not run: " & Why_Of (Held)),
                   "completed");
         return;
      end if;
      Annotate (Item, Change, Task_Id, "current_verification",
                To_String (Result.Evidence_Id));
      if Health_Evidence /= Null_Unbounded_String then
         Annotate
           (Item, Change, Task_Id, "current_code_health",
            To_String (Health_Evidence));
      end if;
      Stores.Commit (Item, Change, Status);
      if E.Is_Error (Status) then
         return;
      end if;

      if not Passed then
         --  Failing again as it failed before is a pattern the next attempt
         --  is told; kept apart, so what cannot be kept of it costs nothing
         --  of the conclusion.
         declare
            Pattern : Unbounded_String;
            Kept    : E.Error_Info;
         begin
            Observations.Observe_Failure
              (Item, Change, Task_Id, To_String (Result.Evidence_Id),
               (Producer   => Observations.Harness_Producer,
                Task_Id    => To_Unbounded_String (Task_Id),
                Generation => To_Unbounded_String (Generation_Of (Item, Task_Id)),
                others     => <>),
               Pattern, Kept);
            if E.Is_Ok (Kept) and then Stores.Change_Count (Change) > 0 then
               Stores.Commit (Item, Change, Kept);
            end if;
            if E.Is_Error (Kept) then
               Change := Stores.No_Changes;
            end if;
         end;
         --  And what the files it changed hold, kept for the attempt after
         --  to be told what changed between this failing and that passing.
         if not Result.Changed_Files.Is_Empty then
            declare
               Held : Stores.Transaction;
               Kept : E.Error_Info;
               Left : Results.Result :=
                 (Kind       => Results.Implementation,
                  Producer   => To_Unbounded_String ("harness"),
                  Summary    => To_Unbounded_String
                                  ("the files of " & Task_Id & " as " & To_String (Result.Evidence_Id)
                                   & " found them"),
                  Payload    => To_Unbounded_String
                                  (Observations.Files_Said (To_String (Place), Result.Changed_Files)),
                  Provenance => Result.Evidence_Id,
                  others     => <>);
            begin
               Results.Add (Item, Held, Left, Kept);
               if E.Is_Ok (Kept) then
                  Annotate (Item, Held, Task_Id, "failed_files", To_String (Left.Id));
                  Stores.Commit (Item, Held, Kept);
               end if;
            end;
         end if;
         Conclude ("failed", To_String (Result.Evidence_Id) & " did not pass"
                   & First_Diagnostics (Item, To_String (Result.Evidence_Id)),
                   "completed");
         return;
      end if;

      --  Passing where the attempt before failed: what was wrong and what
      --  changed, kept for later work, apart from the conclusion.
      declare
         Fixed : Stores.Transaction;
         Id    : Unbounded_String;
         Kept  : E.Error_Info;
      begin
         Observations.Observe_Fix
           (Item, Fixed, Task_Id, To_String (Result.Evidence_Id), Work_Changed,
            (Producer   => Observations.Harness_Producer,
             Task_Id    => To_Unbounded_String (Task_Id),
             Generation => To_Unbounded_String (Generation_Of (Item, Task_Id)),
             others     => <>),
            Id, Kept, Since_Failed_Attempt (Item, Task_Id, To_String (Place)));
         if E.Is_Ok (Kept) and then Stores.Change_Count (Fixed) > 0 then
            Stores.Commit (Item, Fixed, Kept);
         end if;
      end;

      Verification.Complete_Task (Item, Change, Task_Id, Held, Profile => To_String (Frozen.Verification_Profile));
      if E.Is_Error (Held) then
         Change := Stores.No_Changes;
         declare
            Failing : Unbounded_String;
            Judged  : constant Verification.Gate_List := Verification.Gates (Item, Task_Id);
         begin
            for Index in 1 .. Verification.Length (Judged) loop
               declare
                  Next : constant Verification.Gate := Verification.Element (Judged, Index);
               begin
                  if not Next.Passed then
                     Append (Failing, (if Failing = Null_Unbounded_String then "" else "; ")
                                      & To_String (Next.Name) & ": "
                                      & To_String (Next.Reason));
                  end if;
               end;
            end loop;
            Conclude ("blocked", "its gates did not pass: " & To_String (Failing),
                      "completed");
         end;
         return;
      end if;
      --  Committed before the requirements are judged: a requirement is
      --  judged by its tasks as the store holds them, and until then this
      --  one is still in verification.
      Stores.Commit (Item, Change, Status);
      --  Complete: where its work was done, for later work on those files
      --  to start from -- kept apart, as the rest of what was learned.
      if E.Is_Ok (Status) then
         declare
            Done : Stores.Transaction;
            Id   : Unbounded_String;
            Kept : E.Error_Info;
         begin
            Observations.Observe_Done
              (Item, Done, Task_Id, To_String (Result.Evidence_Id), Work_Changed,
               (Producer   => Observations.Harness_Producer,
                Task_Id    => To_Unbounded_String (Task_Id),
                Generation => To_Unbounded_String (Generation_Of (Item, Task_Id)),
                others     => <>),
               Id, Kept);
            if E.Is_Ok (Kept) and then Stores.Change_Count (Done) > 0 then
               Stores.Commit (Item, Done, Kept);
            end if;
         end;
      end if;
      if E.Is_Ok (Status) then
         declare
            Judged : E.Error_Info;
            Unjudged_Note : Unbounded_String;
         begin
            Verification.Reevaluate_Requirements (Item, Change, Result.Requirements, Judged);
            --  Complete all the same -- that is committed -- and ended as
            --  such, its agent and what it held let go; the requirements
            --  not judged again are said, as what is still to be done.
            if E.Is_Error (Judged) then
               Change := Stores.No_Changes;
               Result.Requirements.Clear;
               Unjudged_Note := To_Unbounded_String
                 ("the requirements it serves could not be judged again: " & Why_Of (Judged));
            end if;
            --  Done, and with files changed it did not say it changed, or
            --  files it said it changed and did not: said, as what a person
            --  looks at before trusting its report.
            Conclude ("", Unreported_Note
                      & (if Unreported_Note /= "" and then Overclaimed_Note /= "" then "; " else "")
                      & Overclaimed_Note
                      & (if Unjudged_Note /= Null_Unbounded_String
                           and then Unreported_Note & Overclaimed_Note /= "" then "; " else "")
                      & To_String (Unjudged_Note), "completed");
         end;
      end if;
   end;
end Execute_Work;
