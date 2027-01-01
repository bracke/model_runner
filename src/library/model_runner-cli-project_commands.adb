with Hostkit.Path_Text;
with Ada.Text_IO;
with Ada.Characters.Handling;
with Ada.Containers.Ordered_Maps;
with Ada.Containers.Vectors;
with Ada.Exceptions;
with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with Ada.Strings.Maps;
with Interfaces;

with Hostkit.Descriptors;
with Hostkit.Fs;
with Hostkit.Terminal_Control;

with Model_Runner.Agent.Recall;
with Model_Runner.Agent_Runtime;
with Model_Runner.Backend;
with Model_Runner.CLI.Choosers;
with Model_Runner.Platform.Signals;
with Model_Runner.CLI.Init;
with Model_Runner.CLI.Kept_Prompts;
with Model_Runner.CLI.Execute;
with Model_Runner.CLI.Intents;
with Model_Runner.CLI.Language_Server;
with Model_Runner.CLI.Project_Requests;
with Model_Runner.CLI.Repo;
with Model_Runner.CLI.Tasks;
with Model_Runner.CLI.Work;
with Model_Runner.CLI.Run_Settings;
with Model_Runner.Trajectories;
with Model_Runner.Clocks;
with Model_Runner.Code_Health.Ada_Profiles;
with Model_Runner.Code_Health.Engine;
with Model_Runner.Code_Health.Hooks;
with Model_Runner.Code_Health.Profiles;
with Model_Runner.Code_Health.Providers;
with Model_Runner.Code_Health.Remediation;
with Model_Runner.Conversation;
with Model_Runner.Entropy;
with Model_Runner.Framework.Agents;
with Model_Runner.Framework.Authority;
with Model_Runner.Framework.Bootstrap;
with Model_Runner.Framework.Code_Queries;
with Model_Runner.Framework.Configurations;
with Model_Runner.Framework.Events;
with Model_Runner.Framework.Consistency;
with Model_Runner.Framework.Execution;
with Model_Runner.CLI.Held_Output;
with Model_Runner.Framework.Git;
with Model_Runner.Framework.Inference_Policy;
with Model_Runner.Framework.Intent;
with Model_Runner.Framework.Invocations;
with Model_Runner.Framework.Orchestration;
with Model_Runner.Framework.Permissions;
with Model_Runner.Framework.Records;
with Model_Runner.Framework.Repository;
with Model_Runner.Framework.Retrieval;
with Model_Runner.Framework.Results;
with Model_Runner.Framework.Tasks;
with Model_Runner.Framework.Transitions;
with Model_Runner.Framework.Verification;
with Model_Runner.Framework.Views;
with Model_Runner.Framework.Workspaces;
with Model_Runner.Generation;
with Model_Runner.Localization;
with Model_Runner.Limits;
with Model_Runner.Platform;
with Model_Runner.Templates;
with Model_Runner.Text;
with Model_Runner.Tools;
with Model_Runner.Tools.Builtin;
with Model_Runner.Tools.Registry;
with Model_Runner.Tools.Editing;
with Model_Runner.Tools.Runner;
with Model_Runner.Tools.Schemas;

package body Model_Runner.CLI.Project_Commands is

   --  Where the session was started below the project's top; "" at it.
   --  The process's, not a session's: Recover_Here moves the process's
   --  working directory up to that top, and this is where it moved from,
   --  which every session in the process shares as it shares the
   --  directory.
   Below_Top_Kept : Ada.Strings.Unbounded.Unbounded_String;

   --  The top Recover_Here moved the process to. Below_Top_Kept says
   --  something only while the process is still there: once the working
   --  directory is put somewhere else -- a later session, a caller that
   --  put back the directory it had -- a relative path from that top
   --  would be read against the wrong place. A test suite that ran one
   --  session below a top and then a command in another project had /init
   --  made in a "sub/dir" of that other project.
   Moved_To : Ada.Strings.Unbounded.Unbounded_String;

   --  Below_Top_Kept, while the process is still at the top it names.
   --  @return The relative start below the top, or empty.
   function Below_Top return Ada.Strings.Unbounded.Unbounded_String is
     (if Ada.Strings.Unbounded.Length (Below_Top_Kept) > 0
        and then Ada.Strings.Unbounded.To_String (Moved_To) = Ada.Directories.Current_Directory
      then Below_Top_Kept
      else Ada.Strings.Unbounded.Null_Unbounded_String);

   use Ada.Strings.Unbounded;
   use type Model_Runner.Agent.Stop_Reason;
   use type Model_Runner.Conversation.Role;

   package E renames Model_Runner.Errors;
   package Conv renames Model_Runner.Conversation;
   package Loc renames Model_Runner.Localization;
   package Opt renames Model_Runner.CLI.Options;
   package Pres renames Model_Runner.Presentation;
   package R renames Model_Runner.Framework.Records;
   package S renames Model_Runner.Framework.Stores;
   package T renames Model_Runner.Text;
   package Tk renames Model_Runner.Framework.Tasks;
   use type Tk.Core_State;
   package Nt renames Model_Runner.Framework.Intent;
   package Vf renames Model_Runner.Framework.Verification;
   package L renames Model_Runner.Llama;
   use type L.Session_Access;
   use type L.Session_State;
   package Names renames Model_Runner.Framework.Name_Lists;

   --  The project is where the session was started.
   Here : constant String := ".";

   type Word_Access is access constant String;

   --  Which handler of Run's a command goes to: commands that share their
   --  handling share a route -- /accept and /reject, the repository's
   --  questions, the three kinds of intent.
   type Command_Route is
     (No_Route,
      Init_Route,
      Tasks_Route,
      Verdicts_Route,
      Cancel_Route,
      Work_Route,
      Repository_Route,
      State_Route,
      Config_Route,
      Intents_Route,
      Results_Route,
      Checks_Route,
      Bootstrapping_Route,
      Git_Route,
      Instructions_Route,
      Sandbox_Route,
      Reconfiguring_Route,
      Why_Route,
      History_Route,
      Brief_Route,
      Knowledge_Route);

   --  Every project command, once: its word and the catalog key of its
   --  help line, in the order help lists them, and the handler it goes to. Whether a word is a project
   --  command and what help says of each are both read from here, so a
   --  command added here is one both know -- they were two lists kept by
   --  hand, and two such lists drift.
   --  Mid_Message says whether it may run while a message is being typed,
   --  the message kept: what looks or sets a record straight may; what
   --  starts a model's run or remakes the project's set-up waits for the
   --  message to be sent, and until then is its text.
   --  Needs says where it applies: in a project, or where there is none
   --  yet, or either -- what /help lists here, and nothing else, unless
   --  asked for all.
   type Availability is (In_Project, Without_Project, Anywhere);

   type Command_Descriptor is record
      Name        : Word_Access;
      Help_Key    : Word_Access;
      Route       : Command_Route;
      Mid_Message : Boolean := True;
      Needs       : Availability := In_Project;
   end record;

   Commands : constant array (Positive range <>) of Command_Descriptor :=
     [(new String'("/init"),        new String'("cli.interactive.help.init"), Init_Route, False, Without_Project),
      (new String'("/bootstrap"),
       new String'("cli.interactive.help.bootstrap"), Bootstrapping_Route, False, In_Project),
      (new String'("/state"),       new String'("cli.interactive.help.state"), State_Route, True, In_Project),
      (new String'("/config"),      new String'("cli.interactive.help.config"), Config_Route, True, In_Project),
      (new String'("/git"),         new String'("cli.interactive.help.git"), Git_Route, True, In_Project),
      (new String'("/sandbox"),     new String'("cli.interactive.help.sandbox"), Sandbox_Route, True, Anywhere),
      (new String'("/instruct"),    new String'("cli.interactive.help.instruct"), Instructions_Route, True, In_Project),
      (new String'("/reconfigure"),
       new String'("cli.interactive.help.reconfigure"), Reconfiguring_Route, False, In_Project),
      (new String'("/task"),        new String'("cli.interactive.help.task"), Tasks_Route, True, In_Project),
      (new String'("/accept"),      new String'("cli.interactive.help.accept"), Verdicts_Route, True, In_Project),
      (new String'("/reject"),      new String'("cli.interactive.help.reject"), Verdicts_Route, True, In_Project),
      (new String'("/work"),        new String'("cli.interactive.help.work"), Work_Route, False, In_Project),
      (new String'("/cancel"),      new String'("cli.interactive.help.cancel"), Cancel_Route, True, In_Project),
      (new String'("/check"),       new String'("cli.interactive.help.check"), Checks_Route, True, In_Project),
      (new String'("/req"),         new String'("cli.interactive.help.req"), Intents_Route, True, In_Project),
      (new String'("/decision"),    new String'("cli.interactive.help.decision"), Intents_Route, True, In_Project),
      (new String'("/spec"),        new String'("cli.interactive.help.spec"), Intents_Route, True, In_Project),
      (new String'("/result"),      new String'("cli.interactive.help.result"), Results_Route, True, In_Project),
      (new String'("/scan"),        new String'("cli.interactive.help.scan"), Repository_Route, True, In_Project),
      (new String'("/tree"),        new String'("cli.interactive.help.tree"), Repository_Route, True, In_Project),
      (new String'("/sym"),         new String'("cli.interactive.help.sym"), Repository_Route, True, In_Project),
      (new String'("/search"),      new String'("cli.interactive.help.search"), Repository_Route, True, In_Project),
      (new String'("/refs"),        new String'("cli.interactive.help.refs"), Repository_Route, True, In_Project),
      (new String'("/deps"),        new String'("cli.interactive.help.deps"), Repository_Route, True, In_Project),
      (new String'("/users"),       new String'("cli.interactive.help.users"), Repository_Route, True, In_Project),
      (new String'("/impact"),      new String'("cli.interactive.help.impact"), Repository_Route, True, In_Project),
      (new String'("/trace"),       new String'("cli.interactive.help.trace"), Repository_Route, True, In_Project),
      (new String'("/why"),         new String'("cli.interactive.help.why"), Why_Route, True, In_Project),
      (new String'("/history"),     new String'("cli.interactive.help.history"), History_Route, True, In_Project),
      (new String'("/brief"),       new String'("cli.interactive.help.brief"), Brief_Route, True, In_Project),
      (new String'("/obs"),         new String'("cli.interactive.help.obs"), Knowledge_Route, True, In_Project)];

   --  The tools that take a path in the tree, those of them that write,
   --  and those that ask the project's repository graph.
   --  What a tool does with a path, and whether it asks the graph: the
   --  registry's, which describes each tool once.
   function File_Tool (Named : String) return Boolean is
     (Model_Runner.Tools.Registry."/=" (Model_Runner.Tools.Registry.Path_Of (Named),
                                         Model_Runner.Tools.Registry.No_Path));
   function Writes (Named : String) return Boolean is
     (Model_Runner.Tools.Registry."=" (Model_Runner.Tools.Registry.Path_Of (Named),
                                        Model_Runner.Tools.Registry.Writes_Path));
   function Graph_Tool (Named : String) return Boolean is
     (Model_Runner.Tools.Registry.Asks_Graph (Named));

   function Image (Value : Natural) return String
   is (T.Image (Long_Long_Integer (Value)));

   --  A whole file, and whether it was read: a file not there and one
   --  that would not read are errors, IO_Open_Failed and IO_Read_Failed,
   --  and never the same as a file that is empty -- a specification that
   --  could not be read is not one that says nothing. Read within the
   --  bound every tool reads a text by, so a path to a large log or a model
   --  file is refused as too large, IO_File_Too_Large, not allocated whole.
   procedure Read_Whole
     (Path   : String;
      Text   : out Unbounded_String;
      Status : out E.Error_Info;
      Base   : String := "") renames Model_Runner.Tools.Editing.Read_Text;

   package Wk renames Model_Runner.Framework.Work;
   package Pm renames Model_Runner.Framework.Permissions;

   type Host_Access is access all Wk.Child_Host'Class;

   --  What the agent does, shown as it does it and recorded on its
   --  invocation: its text through a sink that holds back what may be a
   --  call (Held_Output).
   subtype Watching_Sink is Model_Runner.CLI.Held_Output.Watching_Sink;
   procedure Drop_Held (Self : in out Watching_Sink'Class)
     renames Model_Runner.CLI.Held_Output.Drop_Held;
   procedure Release_Held (Self : in out Watching_Sink'Class)
     renames Model_Runner.CLI.Held_Output.Release_Held;

   --  The entries the state holds for calls that may change it, noted as
   --  started before they ran, by the call's number in the run.
   package Started_Maps is new Ada.Containers.Ordered_Maps (Positive, Natural);

   type Watch
     (Screen : not null access Pres.Console;
      Host   : Host_Access)
   is limited new Model_Runner.Agent.Observer with record
      --  Where the reply is written: told of each call, so the call's own
      --  text is not shown beside it.
      Output : access Watching_Sink := null;

      --  Whether a file was written in this run: a run that then only
      --  repeats itself has done its work and is asked for its report.
      Wrote  : Boolean := False;

      --  What its calls were refused, first one of each: said with how
      --  the work ended, as what likely kept it from going on -- and
      --  whether one was a path outside the project.
      Refused : Names.Vector;
      Refused_Outside : Boolean := False;
      --  The last call that failed, and what it answered: a run going round
      --  on one is said by it.
      Last_Error : Unbounded_String;
      --  The first that failed, and how many: the root of a run gone round
      --  is its first error, not the "already made" its repeats got after.
      First_Error  : Unbounded_String;
      Errors_Count : Natural := 0;

      --  The run's own stop, asked for when its work is ended elsewhere.
      Stop  : Model_Runner.Cancellation.Token_Reference := null;

      --  The entries the state holds for calls that may change it, noted
      --  as started before they ran, by the call's number in the run: each
      --  answer fills its own in. A turn holds up to Conversation.Max_Calls,
      --  and an array by place in the turn held the first 64.
      Started : Started_Maps.Map;

      --  The call shown last, which the approver is asked about next, and
      --  whether it may change state.
      Pending         : Natural := 0;
      Pending_Changes : Boolean := False;

      --  Why a call that may change state was not let run: its start could
      --  not be put in the state, so a run stopped in it would leave
      --  nothing to say it may have taken effect.
      Unrecorded : E.Error_Info := E.Success;

      --  The agent the run started with, and the last answer shown: a
      --  helper's lines are marked with its identifier, and an answer the
      --  same as the one before is not written out again.
      Root  : Unbounded_String;
      Shown : Unbounded_String;

   end record;

   --  Every other tool refused, and said so; and a call that may change
   --  state let run only once its start is in the state.
   type Fence (Screen : not null access Pres.Console) is
     limited new Model_Runner.Agent.Approver with record
      --  What the agent may call: its capabilities, as the registry reads
      --  them -- the same that chose what it was offered.
      Can : Model_Runner.Tools.Registry.Capabilities := Model_Runner.Tools.Registry.Nothing;

      --  The run's watcher, which knows the call asked about, and its host.
      Watcher : access Watch := null;
   end record;

   overriding function Consider
     (Self : in out Fence; Named : String; Arguments : String)
      return Model_Runner.Agent.Verdict;

   overriding procedure On_Generation
     (Self : in out Watch; Session_Identity : String; Continued : Boolean; Prompt : String;
      Generated : Model_Runner.Generation.Result);

   overriding procedure On_Turn
     (Self  : in out Watch;
      Step  : Positive;
      Calls : Positive);

   overriding procedure On_Cut_Off (Self : in out Watch);

   overriding procedure On_Call
     (Self      : in out Watch;
      Call      : Model_Runner.Agent.Invocation;
      Named     : String;
      Arguments : String);

   overriding procedure On_Result
     (Self      : in out Watch;
      Call      : Model_Runner.Agent.Invocation;
      Named     : String;
      Arguments : String;
      Result    : String;
      Ended     : Model_Runner.Tools.Runner.Call_Outcome);

   --  A call's place in its turn as it is shown, where its turn asked for
   --  several: " #2". Nothing for the first, as its call was shown.
   function Place (Call : Model_Runner.Agent.Invocation) return String
   is (if Call.Of_Turn > 1 and then Call.In_Turn > 1
       then " #" & Ada.Strings.Fixed.Trim (Positive'Image (Call.In_Turn), Ada.Strings.Both)
       else "");

   --  Whose line it is: nothing for the agent the run started with, the
   --  helper's identifier for a helper's.
   function Whose (Self : in out Watch) return String is
   begin
      if Self.Host = null then
         return "";
      end if;
      declare
         Now : constant String := Wk.Current (Self.Host.all);
      begin
         if Self.Root = Null_Unbounded_String then
            Self.Root := To_Unbounded_String (Now);
         end if;
         return (if Now = To_String (Self.Root) or else Now = "" then "" else Now & " ");
      end;
   end Whose;

   overriding procedure On_Generation
     (Self : in out Watch; Session_Identity : String; Continued : Boolean; Prompt : String;
      Generated : Model_Runner.Generation.Result)
   is
      pragma Unreferenced (Self);
   begin
      Model_Runner.CLI.Run_Settings.Report_Generation (Session_Identity, Continued, Prompt, Generated);
   end On_Generation;

   --  Several asked at once: said so before the first is shown, as their
   --  answers come after them all, in the order asked.
   overriding procedure On_Turn
     (Self  : in out Watch;
      Step  : Positive;
      Calls : Positive)
   is
      pragma Unreferenced (Step);
   begin
      if Calls > 1 then
         Pres.Put_Note (Self.Screen.all, "cli.agent.calls_at_once");
      end if;
   end On_Turn;

   --  Cut off before it called or answered: said, so what the screen
   --  shows of a call begun is not taken for one the harness dropped.
   overriding procedure On_Cut_Off (Self : in out Watch) is
   begin
      Pres.Put_Note (Self.Screen.all, "cli.agent.cut_off");
   end On_Cut_Off;

   overriding procedure On_Call
     (Self      : in out Watch;
      Call      : Model_Runner.Agent.Invocation;
      Named     : String;
      Arguments : String) is
      use type Model_Runner.Cancellation.Token_Reference;
   begin
      --  Its task ended elsewhere -- cancelled from another process -- the
      --  work stops rather than write on for a task that is not its.
      if Self.Stop /= null and then Model_Runner.Framework.Execution.Work_Withdrawn then
         Self.Stop.Request;
      end if;
      if Self.Output /= null then
         Drop_Held (Self.Output.all);
      end if;
      --  Each of several asked at once is numbered, as its answer is.
      Pres.Put_Tool_Call (Self.Screen.all, Whose (Self) & Named & Place (Call), Arguments);
      --  A call that may change state is in the record before it runs, so
      --  a run that stops in it leaves it said.
      --  Which call the approver is asked about next: its start is put in
      --  the state there, where a failure can keep it from running.
      Self.Pending := Call.Id;
      Self.Pending_Changes := Call.Changes;
   end On_Call;

   overriding function Consider
     (Self : in out Fence; Named : String; Arguments : String)
      return Model_Runner.Agent.Verdict
   is
   begin
      if not Model_Runner.Tools.Registry.Allows (Self.Can, Named) then
         Pres.Put_Note (Self.Screen.all, "cli.agent.denied", [Loc.Named ("name", Named)]);
         return Model_Runner.Agent.Deny;
      end if;
      --  A call that may change state is in the record before it runs, so
      --  a run that stops in it leaves it said; where it cannot be put
      --  there, it does not run, and the run stops saying why.
      --  Nor after the state failed to keep the work's record: what it
      --  would change could not be accounted for either.
      if Self.Watcher /= null and then Self.Watcher.Host /= null and then Self.Watcher.Pending_Changes
        and then E.Is_Error (Wk.Unkept (Self.Watcher.Host.all))
      then
         Self.Watcher.Unrecorded := Wk.Unkept (Self.Watcher.Host.all);
         return Model_Runner.Agent.Halt;
      end if;
      if Self.Watcher /= null and then Self.Watcher.Host /= null and then Self.Watcher.Pending_Changes
        and then Self.Watcher.Pending > 0
      then
         declare
            Number : Natural;
            Status : E.Error_Info;
         begin
            Self.Watcher.Host.Note_Start (Named, Arguments, Number, Status);
            if E.Is_Error (Status) then
               Self.Watcher.Unrecorded := Status;
               return Model_Runner.Agent.Halt;
            end if;
            Self.Watcher.Started.Include (Self.Watcher.Pending, Number);
         end;
      end if;
      return Model_Runner.Agent.Allow;
   end Consider;

   overriding procedure On_Result
     (Self      : in out Watch;
      Call      : Model_Runner.Agent.Invocation;
      Named     : String;
      Arguments : String;
      Result    : String;
      Ended     : Model_Runner.Tools.Runner.Call_Outcome)
   is
      package Tr renames Model_Runner.Tools.Runner;
      use type Tr.Answer_Kind;
      use type Tr.Refusal_Kind;

      --  What it answered past the "error: " its failures are written with.
      function Detail return String
      is (if Result'Length > 7 and then Result (Result'First .. Result'First + 6) = "error: "
          then Result (Result'First + 7 .. Result'Last) else Result);
      Owner : constant String := Whose (Self);
      --  Every answer named by its call; of several asked at once, by its
      --  number among them too.
      Label : constant String := Owner & Named & Place (Call) & ": ";
   begin
      if Ended.Answer /= Tr.Answered then
         Self.Last_Error := To_Unbounded_String (Named & ": " & Detail);
         Self.Errors_Count := Self.Errors_Count + 1;
         if Self.First_Error = Null_Unbounded_String then
            Self.First_Error := Self.Last_Error;
         end if;
      end if;
      --  The same answer as the one just shown, whatever its call's number.
      if Result = To_String (Self.Shown) then
         Pres.Put_Tool_Result (Self.Screen.all, Label & Pres.Message_Value (Self.Screen.all, "cli.agent.same_again"));
      else
         Pres.Put_Tool_Result (Self.Screen.all, Label & Result);
      end if;
      Self.Shown := To_Unbounded_String (Result);
      --  A write that changed a file: one of what the file already held is
      --  no work done.
      if Named in "write_file" | "edit_file" and then Ended.Answer = Tr.Answered and then Ended.Changed then
         Self.Wrote := True;
      end if;
      --  Refused by a permission, a sandbox, the execution policy or the
      --  project's edge: what likely kept the work from going on.
      if Ended.Answer = Tr.Refused then
         Self.Refused_Outside := Self.Refused_Outside or else Ended.Refusal = Tr.Outside_Project;
         if Natural (Self.Refused.Length) < 3 and then not Self.Refused.Contains (Detail) then
            Self.Refused.Append (Detail);
         end if;
      end if;
      if Self.Host /= null then
         Self.Host.Note_Call
           (Named, Arguments, Result,
            Number => (if Self.Started.Contains (Call.Id) then Self.Started (Call.Id) else 0),
            --  How it ended, kept with it, for /why and /result to say.
            Ended  =>
              (case Ended.Answer is
                 when Tr.Answered => (if Ended.Changed then "answered, changed" else "answered"),
                 when Tr.Failed    => "failed",
                 when Tr.Timed_Out => "failed: timed out",
                 when Tr.Cancelled => "failed: cancelled",
                 when Tr.Refused   =>
                   (case Ended.Refusal is
                      when Tr.Outside_Project => "refused: outside the project",
                      when Tr.Harness_Owned   => "refused: the harness's own",
                      when Tr.Policy          => "refused: by the execution policy",
                      when Tr.Not_Permitted | Tr.Not_Refused => "refused: not permitted")));
      end if;
   end On_Result;

   --  Whether a path is one an agent's file tools may reach: inside the
   --  tree the work is done in -- the project, or a workspace's -- once
   --  every link is followed, and not its state.
   function Within_Project (Root, Path : String) return Boolean
   is (Pm.Path_Refusal (Root, Path, Writing => False) = "");

   --  One tool as a model reads it.
   --  The roles the project gives permissions to -- map.permission.role.R
   --  -- as the helper's role is offered: one of them, or anything, where
   --  the project names none.
   function Configured_Roles return Names.Vector is
      Store  : S.Store;
      Status : E.Error_Info;
      Config : R.Item;
      Roles  : Names.Vector;
   begin
      if S.Is_Initialized (".") then
         S.Open_To_Read (Store, ".", Status);
         if E.Is_Ok (Status) then
            Model_Runner.Framework.Configurations.Read (Store, Config, Status);
         end if;
         S.Close (Store);
      end if;
      if E.Is_Ok (Status) then
         for Index in 1 .. R.Field_Count (Config) loop
            declare
               Field : constant String := R.Field_Name (Config, Index);
               Rest  : constant String :=
                 (if Field'Length > 20 and then Field (Field'First .. Field'First + 19)
                                               = "map.permission.role."
                  then Field (Field'First + 20 .. Field'Last) else "");
               Dot   : constant Natural := Ada.Strings.Fixed.Index (Rest, ".");
               Role  : constant String := (if Dot = 0 then Rest else Rest (Rest'First .. Dot - 1));
            begin
               if Role /= "" and then not Roles.Contains (Role) then
                  Roles.Append (Role);
               end if;
            end;
         end loop;
      end if;
      return Roles;
   end Configured_Roles;

   --  Whether a delegate call asks for a review: its role a reviewer's
   --  (review, reviewer, code-review, ...), in any case.
   function Asks_Review (Arguments : String) return Boolean is
      Found : Boolean;
      Role  : constant String :=
        Ada.Characters.Handling.To_Lower
          (Model_Runner.Tools.Builtin.Text_Argument (Arguments, "role", Found));
   begin
      return Found and then Ada.Strings.Fixed.Index (Role, "review") > 0;
   end Asks_Review;

   --  The role a helper may be given: one of those, or any where the
   --  project names none.
   function Role_Choices return Model_Runner.Tools.Schemas.Choice_Lists.Vector is
      Choices : Model_Runner.Tools.Schemas.Choice_Lists.Vector;
   begin
      for Role of Configured_Roles loop
         Choices.Append (Role);
      end loop;
      return Choices;
   end Role_Choices;

   --  What the agent now working can do, from its permissions: read the
   --  tree always; write where it may; ask the project's graph and run its
   --  checks where there is a project and it may; hand work to a helper
   --  where it may make children. What it is offered and what its calls
   --  are let through are both read from this, in the registry.
   function Work_Capabilities (Host : Host_Access) return Model_Runner.Tools.Registry.Capabilities is
      package Rg renames Model_Runner.Tools.Registry;
   begin
      return
        [Rg.Read_Files     => True,
         Rg.Write_Files    => Host = null or else Host.May (Pm.Write_Source) or else Host.May (Pm.Write_Specs),
         Rg.Project_Graph  => Host /= null,
         Rg.Project_Checks => Host /= null and then Host.May_Check (Host.Task_Profile),
         Rg.Delegation     => Host /= null and then Host.May (Pm.Create_Children),
         Rg.Project_Knowledge => Host /= null,
         others            => False];
   end Work_Capabilities;

   --  The tools an agent is offered: those its capabilities allow.
   function Offered_Text (Host : Host_Access) return String is
     (Model_Runner.Tools.Registry.Offered (Work_Capabilities (Host), Role_Choices));

   --  The file tools, fenced by the permissions of the agent now working,
   --  and delegate, which makes a child through the harness and runs it.
   type Work_Tools
     (Agent : not null access constant Session_Agent;
      Host  : Host_Access;
      Live  : not null L.Session_Access)
   is new Model_Runner.Tools.Builtin.Instance with record
      --  The calls this agent has made, against its tool budget.
      Made : Natural := 0;

      --  How the work went, for the record: calls before its first
      --  change -- finding its way -- whole reads, reads of part, searches,
      --  questions to the graph, and checks run more than once.
      Before_Change : Natural := 0;
      Changed_Yet   : Boolean := False;
      --  Whether a file has been written yet, and a review asked for
      --  before one put off: a reviewer with nothing written to review
      --  read the project over and over (Inkling convention, 280 s of a
      --  900 s run that then ran out of time). Put off once only: a task
      --  that is a review may ask again.
      Written_Yet    : Boolean := False;
      Review_Put_Off : Boolean := False;
      Whole_Reads   : Natural := 0;
      Part_Reads    : Natural := 0;
      Searches      : Natural := 0;
      Graph_Asks    : Natural := 0;
      Check_Runs    : Natural := 0;

      --  What it found and kept for later work (record_observation).
      Observed      : Natural := 0;

      --  Replies whose thought reached its budget and was closed for them.
      Thoughts_Closed : Natural := 0;
      Thoughts_Looped : Natural := 0;

      --  The tokens the work generated, its helpers' among them, and the
      --  most its conversation came to hold: what it cost the model.
      Generated     : Natural := 0;
      Root_Generated : Natural := 0;
      Delegated_Generated : Natural := 0;
      Compactions : Natural := 0;
      Context_Most  : Natural := 0;

      --  Where the time went, from when its loop began: the model reading
      --  its prompts (Read of their tokens, Reused held already) and
      --  writing its replies, the checks, the helpers -- each a delegate
      --  call as a whole, its own model's time in it -- and the other tools.
      --  What is left of the whole is the harness's own.
      Began         : Model_Runner.Clocks.Nanoseconds := 0;
      Prompt_Ns     : Model_Runner.Clocks.Nanoseconds := 0;
      Reply_Ns      : Model_Runner.Clocks.Nanoseconds := 0;
      Read          : Natural := 0;
      Reused        : Natural := 0;
      First_Cache_Event : Model_Runner.Generation.Prefix_Cache_Event :=
        Model_Runner.Generation.No_Cache_Event;
      Last_Cache_Event  : Model_Runner.Generation.Prefix_Cache_Event :=
        Model_Runner.Generation.No_Cache_Event;
      Check_Ns      : Model_Runner.Clocks.Nanoseconds := 0;
      Helper_Ns     : Model_Runner.Clocks.Nanoseconds := 0;
      Tool_Ns       : Model_Runner.Clocks.Nanoseconds := 0;

      --  The files' versions its checks failed on: a change back to one
      --  is told what failed there.
      Tried         : Model_Runner.Agent.Recall.Failed_Versions;

      --  Native post-change checks share the same runner for the root and
      --  each delegated boundary in this agent loop.
      Health_Engine : aliased Model_Runner.Code_Health.Engine.Instance;
      Health        : Model_Runner.Code_Health.Hooks.Context;
      Health_Gate   : aliased Model_Runner.Code_Health.Remediation.Completion_Gate;
      Health_Gate_Ready : Boolean := False;
   end record;

   --  Keep how fast the model read Tokens in Spent_Ns, for the next
   --  brief's planning (Profile).
   procedure Keep_Rate (Self : Session_Agent; Tokens : Natural; Spent_Ns : Model_Runner.Clocks.Nanoseconds);

   --  Those, in a line; Now is when the line is written.
   function Figures (Self : Work_Tools'Class; Now : Model_Runner.Clocks.Nanoseconds) return String;

   overriding procedure Run
     (Self      : in out Work_Tools;
      Named     : String;
      Arguments : String;
      Result    : out String;
      Last      : out Natural;
      Outcome   : out Model_Runner.Tools.Runner.Call_Outcome;
      Status    : out Model_Runner.Errors.Error_Info);

   --  The call itself, which Run times.
   procedure Run_Call
     (Self      : in out Work_Tools'Class;
      Named     : String;
      Arguments : String;
      Result    : out String;
      Last      : out Natural;
      Outcome   : out Model_Runner.Tools.Runner.Call_Outcome;
      Status    : out Model_Runner.Errors.Error_Info);

   --  One agent's loop, on the session: the root working on its task, or a
   --  child on what it was asked. A root that answers without calling a tool
   --  has changed nothing, whatever its answer says; it is told so and goes
   --  on, twice at most, before its answer is taken as it stands.
   procedure Run_Loop
     (Self   : Session_Agent;
      Prompt : String;
      Host   : Host_Access;
      Budget : Natural;
      Root   : Boolean;
      Answer : out Unbounded_String;
      Tokens : out Natural;
      Status : out Model_Runner.Errors.Error_Info;
      Prompt_Tokens : out Natural;
      Prompt_Read_Tokens : out Natural;
      Prompt_Reused_Tokens : out Natural;
      Prompt_Milliseconds : out Natural;
      First_Cache_Event : out Model_Runner.Generation.Prefix_Cache_Event;
      Last_Cache_Event : out Model_Runner.Generation.Prefix_Cache_Event;
      Tree   : String;
      Spent_All : out Natural;
      Live   : L.Session_Access := null;
      Draft_Live : L.Session_Access := null)
   is
      Using    : constant L.Session_Access :=
        (if Live = null then Self.Session else Live);
      Local_Draft : aliased L.Session;
      Using_Draft : constant L.Session_Access :=
        (if Draft_Live = null then Local_Draft'Unchecked_Access else Draft_Live);
      Bounds : Model_Runner.Limits.Session_Limits := Model_Runner.Limits.Default_Session_Limits;
      Messages : Conv.History;
      Offered  : Model_Runner.Tools.Definitions;
      Runner   : Work_Tools (Self'Unchecked_Access, Host, Using);
      Guard    : aliased Fence (Self.Screen);
      Watcher  : aliased Watch (Self.Screen, Host);
      Sink     : aliased Watching_Sink :=
        (Pres.Standard_Output_Sink with Styled => Pres.Styles_Answers (Self.Screen.all),
         Screen => Self.Screen.all'Unchecked_Access, others => <>);
      use type Model_Runner.Clocks.Nanoseconds;
      Clock    : aliased Model_Runner.Clocks.System_Clock;
      Seeds    : aliased Model_Runner.Entropy.Host_Source;

      Request  : Model_Runner.Generation.Request;
      Policy   : Model_Runner.Framework.Inference_Policy.Effective;

      --  The prefill cache's files, for this session when it starts empty:
      --  unless the run opts out of the cache, names its sessions by hand,
      --  or takes scripted replies.
      Kept_Prompts : aliased Model_Runner.CLI.Kept_Prompts.Disk_Store :=
        (Base   => To_Unbounded_String
                     (if Model_Runner.Agent."=" (Self.Script, null) and then not Self.Item.No_Cache
                        and then T.Is_Empty (Self.Item.Load_Session)
                        and then T.Is_Empty (Self.Item.Save_Session)
                      then Model_Runner.CLI.Execute.Prefill_Base (Self.Item.all)
                      else ""),
         Loaded => Null_Unbounded_String);

      function Capture_For_Call return Model_Runner.Trajectories.Options is
         Invocation : Model_Runner.Framework.Records.Item;
         Read : E.Error_Info;
         Settings : constant Model_Runner.Trajectories.Options := Model_Runner.Trajectories.Configured;
      begin
         if Length (Settings.Directory) = 0 then
            return Settings;
         end if;
         if Host = null then
            return Model_Runner.CLI.Run_Settings.Capture
              (Self.Item.all, Self.Prepared.all, Using.all, Request, Policy.Thinking, Policy.Effort);
         end if;
         Model_Runner.Framework.Stores.Read
           (Wk.Store_Of (Host.all).all, Model_Runner.Framework.Invocations_Area,
            Wk.Invocation_Of (Host.all), Invocation, Read);
         return Model_Runner.CLI.Run_Settings.Capture
           (Self.Item.all, Self.Prepared.all, Using.all, Request, Policy.Thinking, Policy.Effort,
            Invocation => Wk.Invocation_Of (Host.all), Task_Id => Wk.Task_Id_Of (Host.all),
            Project_Revision => Model_Runner.Framework.Records.Get (Invocation, "project_revision"),
            Parent_Invocation => Model_Runner.Framework.Records.Get (Invocation, "parent"));
      end Capture_For_Call;
      Outcome  : Model_Runner.Agent.Outcome;
      Calls    : Natural := 0;

      --  The steps the run may take over all its rounds, and those taken.
      Step_Limit  : constant Positive :=
        (if Root and then Host /= null then Host.Steps elsif Root then 24 else 16);
      Steps_Taken : Natural := 0;

      --  The tokens its rounds generated, its helpers' too: what the
      --  budget is held to.
      All_Spent : Natural := 0;
      Asked_To_Report : Boolean := False;
      --  The messages whose replies the invocation has: those after are
      --  the round's own.
      Replied : Natural := 0;
      --  Whether the brief, the first user turn, has gone by: kept apart in
      --  the context's manifest, it is not told.NNNN.
      Brief_Passed : Boolean := False;
      --  Whether the round's first reply must be calls: the first round's,
      --  and one sent back to act -- not one asked for its report. Left
      --  free, Steelman-14B's helpers answered with a report of a file
      --  they never wrote, word for word again when told they had not.
      Must_Call : Boolean := True;
      Asked_To_Fix    : Boolean := False;
      --  What the loop holds of its calls, carried from round to round.
      Rounds_Memory   : aliased Model_Runner.Agent.Recall.Carried;
      --  And its pace where there is no task to keep it.
      Rounds_Pace     : aliased Model_Runner.Agent.Pace_State;
      Asked_To_Mend   : Boolean := False;
      Asked_To_Go_On  : Boolean := False;
      --  The work as the harness saw it happen, the last round's.
      Recorded : Unbounded_String;

      --  What the next round's call is for, as the last round ended: the
      --  work, a mending after checks failed, or the report alone.
      Doing    : Model_Runner.Framework.Inference_Policy.Activity :=
        Model_Runner.Framework.Inference_Policy.Task_Work;
      --  And what it is set to: the session's own where there is no task.

      --  The template's own shape of call, and where that is the JSON
      --  envelope, the bare or fenced object too: models asked for a call
      --  often write it without the envelope, the 14B ones as well.
      Written  : constant Model_Runner.Tools.Call_Syntax :=
        Model_Runner.Templates.Syntax_Of (L.Template_Format (Self.Prepared.all));
      Syntax   : constant Model_Runner.Tools.Call_Syntax :=
        (if Model_Runner.Tools."=" (Written, Model_Runner.Tools.Tool_Call_JSON)
         then Model_Runner.Tools.Open_JSON else Written);

      --  The session's stops, and where the calls are the JSON envelope the
      --  tool answers' own opener: a reply that writes one is writing the
      --  answer it was to wait for -- a Steelman-14B helper wrote each of
      --  its calls' errors back as <tool_response> blocks, and went on.
      Work_Stops : Model_Runner.Stops.Set;

      function Milliseconds_Of
        (Span : Model_Runner.Clocks.Nanoseconds) return Natural
      is
         Milliseconds : constant Model_Runner.Clocks.Nanoseconds := Span / 1_000_000;
      begin
         return
           (if Milliseconds > Model_Runner.Clocks.Nanoseconds (Natural'Last)
            then Natural'Last else Natural (Milliseconds));
      end Milliseconds_Of;

      procedure Open_Code_Health is
         Settings : Model_Runner.Framework.Records.Item;
         Threshold : Model_Runner.Code_Health.Diagnostic_Severity := Model_Runner.Code_Health.Error;
         Limit     : Positive := 8 * 1024;
         Seconds   : Positive := 10;
         Stagnant  : Positive := 3;
         Assessments : Positive := 12;
         Said      : Unbounded_String;
         Fast_Checks : Model_Runner.Code_Health.Providers.Requested_Check_Lists.Vector;
         Focused_Checks : Model_Runner.Code_Health.Providers.Requested_Check_Lists.Vector;
      begin
         if Host = null then
            return;
         end if;
         Settings := Model_Runner.Framework.Configurations.Required (Wk.Store_Of (Host.all).all);
         if R.Get (Settings, "scalar.code_health.enabled") /= "true" then
            return;
         end if;
         if R.Get (Settings, "scalar.code_health.block_on") /= "" then
            Model_Runner.Code_Health.Profiles.Severity_Of
              (R.Get (Settings, "scalar.code_health.block_on"), Threshold, Status);
            if E.Is_Error (Status) then
               return;
            end if;
         end if;
         Said := To_Unbounded_String (R.Get (Settings, "scalar.code_health.feedback_limit"));
         if Length (Said) > 0 then
            Limit := Positive'Value (To_String (Said));
         end if;
         if R.Get (Settings, "scalar.code_health.max_stagnant") /= "" then
            Stagnant := Positive'Value (R.Get (Settings, "scalar.code_health.max_stagnant"));
         end if;
         if R.Get (Settings, "scalar.code_health.max_assessments") /= "" then
            Assessments := Positive'Value (R.Get (Settings, "scalar.code_health.max_assessments"));
         end if;
         if Wk.Checks_Time (Host.all) > 0 then
            Seconds := Positive'Min (10, Positive (Wk.Checks_Time (Host.all)));
         end if;
         Model_Runner.Code_Health.Ada_Profiles.Resolve
           (R.Get (Settings, "set.code_health.fast_checks"), Model_Runner.Code_Health.Fast,
            Fast_Checks, Status);
         if E.Is_Error (Status) then
            return;
         end if;
         Model_Runner.Code_Health.Ada_Profiles.Resolve
           (R.Get (Settings, "set.code_health.focused_checks"), Model_Runner.Code_Health.Focused,
            Focused_Checks, Status);
         if E.Is_Error (Status) then
            return;
         end if;
         Model_Runner.Code_Health.Engine.Initialize
           (Runner.Health_Engine, Tree, Status,
            Store          => Wk.Store_Of (Host.all),
            Cancel         => Self.Cancel,
            Agent_Id       => Wk.Current (Host.all),
            Invocation_Id  => Wk.Invocation_Of (Host.all),
            Profile        => "ada-fast",
            Focused_Profile => "ada-focused",
            Configuration  => Model_Runner.Framework.Configurations.Code_Health_Fingerprint (Settings),
            Block_On       => Threshold,
            Deadline       => Seconds,
            Focused_Deadline =>
              (if Wk.Checks_Time (Host.all) > 0
               then Positive (Wk.Checks_Time (Host.all)) else 120),
            Feedback_Limit => Limit);
         if E.Is_Error (Status) then
            return;
         end if;
         Model_Runner.Code_Health.Engine.Use_Checks
           (Runner.Health_Engine, Model_Runner.Code_Health.Fast, Fast_Checks);
         Model_Runner.Code_Health.Engine.Use_Checks
           (Runner.Health_Engine, Model_Runner.Code_Health.Focused, Focused_Checks);
         declare
            Full   : constant String := R.Get (Settings, "profile.code_health.full");
            Checks : constant Model_Runner.Framework.Verification.Check_List :=
              Model_Runner.Framework.Verification.Parse_Profile
                (R.Get (Settings, "profile." & Full));
         begin
            for Index in 1 .. Model_Runner.Framework.Verification.Length (Checks) loop
               declare
                  Check : constant Model_Runner.Framework.Verification.Check :=
                    Model_Runner.Framework.Verification.Element (Checks, Index);
               begin
                  Model_Runner.Code_Health.Engine.Add_Focused_Test
                    (Runner.Health_Engine, To_String (Check.Command), To_String (Check.Directory));
               end;
            end loop;
         end;
         if Model_Runner.CLI.Language_Server.Configured then
            Model_Runner.Code_Health.Engine.Use_Language_Server
              (Runner.Health_Engine, Model_Runner.CLI.Language_Server.Problems_In'Access);
         end if;
         Model_Runner.Code_Health.Engine.Capture_Baseline
           (Runner.Health_Engine, Status,
            Task_Id    => Wk.Task_Id_Of (Host.all),
            Generation => Wk.Generation_Of (Host.all),
            Workspace  => Wk.Workspace_Of (Host.all));
         if E.Is_Error (Status) then
            return;
         end if;
         Model_Runner.Code_Health.Hooks.Initialize
           (Runner.Health, Tree, Runner.Health_Engine'Unchecked_Access, Status,
            Workspace  => Wk.Workspace_Of (Host.all),
            Task_Id    => Wk.Task_Id_Of (Host.all),
            Generation => Wk.Generation_Of (Host.all));
         if E.Is_Ok (Status) then
            Model_Runner.Code_Health.Remediation.Initialize
              (Runner.Health_Gate, Runner.Health_Engine'Unchecked_Access,
               (Max_Stagnant    => Stagnant,
                Max_Assessments => Assessments,
                Threshold       => Threshold,
                Feedback_Limit  => Limit));
            Runner.Health_Gate_Ready := True;
         end if;
      exception
         when Failure : others =>
            Status := E.Unexpected (Failure, "enabling Code Health for task work");
      end Open_Code_Health;
   begin
      Model_Runner.Stops.Copy (Self.Stop_Set.all, Work_Stops);
      if Model_Runner.Tools."=" (Written, Model_Runner.Tools.Tool_Call_JSON) then
         declare
            Ignored : Model_Runner.Errors.Error_Info;
         begin
            Model_Runner.Stops.Add_String (Work_Stops, "<tool_response>", Ignored);
         end;
      end if;
      Runner.Began := Model_Runner.Clocks.Read (Clock'Unchecked_Access);
      --  The tools work in the tree the work is done in, named, not in
      --  whatever directory the process is in.
      Runner.Set_Base (Tree);
      Answer := Null_Unbounded_String;
      Tokens := 0;
      Spent_All := 0;
      Prompt_Tokens := 0;
      Prompt_Read_Tokens := 0;
      Prompt_Reused_Tokens := 0;
      Prompt_Milliseconds := 0;
      First_Cache_Event := Model_Runner.Generation.No_Cache_Event;
      Last_Cache_Event := Model_Runner.Generation.No_Cache_Event;
      Open_Code_Health;
      if E.Is_Error (Status) then
         return;
      end if;
      --  The files its context showed it, as seen at the revisions shown: a
      --  write over one changed since -- an editor, a build, another
      --  session -- is refused until it is read again, not made from a
      --  stale excerpt.
      if Host /= null then
         for Shown of Wk.Shown_Revisions (Host.all) loop
            declare
               Tab : constant Natural := Ada.Strings.Fixed.Index (Shown, [1 => ASCII.HT]);
            begin
               Runner.Note_Seen (Shown (Shown'First .. Tab - 1), Shown (Tab + 1 .. Shown'Last));
            end;
         end loop;
      end if;
      Guard.Can := Work_Capabilities (Host);
      Guard.Watcher := Watcher'Unchecked_Access;
      Answer := Null_Unbounded_String;
      Tokens := 0;
      Spent_All := 0;
      Prompt_Tokens := 0;
      Prompt_Read_Tokens := 0;
      Prompt_Reused_Tokens := 0;
      Prompt_Milliseconds := 0;
      First_Cache_Event := Model_Runner.Generation.No_Cache_Event;
      Last_Cache_Event := Model_Runner.Generation.No_Cache_Event;
      Watcher.Stop := Self.Cancel;
      Sink.Stop := Self.Cancel;
      Watcher.Output := Sink'Unchecked_Access;
      Sink.Quiet := not Root;

      Conv.Open (Messages, Status => Status);
      if E.Is_Ok (Status) then
         Conv.Append (Messages, Conv.User_Role, Prompt, Status);
      end if;
      if E.Is_Ok (Status) then
         Model_Runner.Tools.Read (Offered, Offered_Text (Host), Status);
      end if;
      if E.Is_Error (Status) then
         Conv.Close (Messages);
         return;
      end if;

      --  Room for a reply, as every turn of a conversation is given it; see
      --  Opt.Reply_Tokens. A model that answers sooner stops sooner; the
      --  run's budget bounds the whole.
      Request.Max_Tokens :=
        Opt.Reply_Tokens (Self.Item.all, L.Capacity (Using.all));
      Request.Sampling := Opt.Sampling_For (Self.Item.all, Self.Prepared.all);
      Request.Seed := Self.Item.Seed;
      Request.Has_Seed := Self.Item.Has_Seed;
      Request.Batch_Size :=
        (if L.Capability (Self.Prepared.all).Supports_Batched
         then Self.Item.Batch_Size else 1);
      Request.Add_Beginning := False;
      Request.Retain_Text := True;

      --  A helper gets a second round too: one that wrote its file and then
      --  went round repeating ended with no report, and was failed for
      --  that, where asked once it reports.
      for Round in 1 .. (if Root then 3 else 2) loop
         --  The rounds share the run's steps and tokens: a round after the
         --  first has what the earlier left -- and, asked to mend its report
         --  or fix what failed, two steps at least to do it, bounded by the
         --  rounds; no tokens left, there is none.
         --  Stopped so, it stopped at its budget: the push-back it was given
         --  is the last turn, and read as its answer, nothing was -- the
         --  task told it broke its report, not that its budget was spent.
         if Round > 1 and then Budget > 0 and then All_Spent >= Budget then
            Outcome.Reason := Model_Runner.Agent.Token_Limit;
            exit;
         end if;
         --  Set before its generation, by what it is for -- never during
         --  one -- and kept on its invocation: a task's work by its policy,
         --  within what the session was started with.
         if Host /= null then
            Wk.Policy_For_Call
              (Host.all, Doing,
               (Base         => Opt.Sampling_For (Self.Item.all, Self.Prepared.all),
                Given        => Self.Item.Sampling_Given,
                Thinking     => Self.Item.Thinking,
                Effort       => Self.Item.Effort,
                Output_Room  => Positive'Max (1, Opt.Reply_Tokens (Self.Item.all, L.Capacity (Using.all))),
                Output_Given => Self.Item.Max_Tokens_Set,
                Family       => To_Unbounded_String (L.Architecture_Name (L.Config (Self.Prepared.all).Kind))),
               Model_Runner.Templates.Controls_Of (L.Template (Self.Prepared.all).all),
               Policy, Status);
            exit when E.Is_Error (Status);
            Request.Sampling := Policy.Sampling;
            Request.Max_Tokens := Policy.Output_Limit;
         else
            Policy.Thinking := Self.Item.Thinking;
            Policy.Effort := Self.Item.Effort;
         end if;
         Model_Runner.CLI.Run_Settings.Set_Drafting
           (Self.Item.all, Self.Prepared.all, Using.all, Request,
            Draft_Ready => Self.Draft /= null, Auto_Drafted => Self.Auto_Drafted,
            Feature_Draft => Self.Draft /= null and then L."=" (L.Config (Self.Draft.all).Kind, L.DFlash));
         Bounds.Max_Session_Bytes := Self.Item.Memory_Limit;
         if Bounds.Max_Session_Bytes = 0 and then Model_Runner.Platform.Physical_Memory > 0 then
            Bounds.Max_Session_Bytes := Model_Runner.Platform.Physical_Memory / 2;
         end if;
         --  One memory of the calls across the rounds: a second round
         --  knows what the first answered and which revisions it saw.
         if Ada.Environment_Variables.Value ("MODEL_RUNNER_REPORT_SETTINGS", "") = "1" then
            Pres.Put_Line
              (Self.Screen.all, ASCII.LF & Model_Runner.CLI.Run_Settings.Marker & Model_Runner.CLI.Run_Settings.Describe
                 (Self.Item.all, Self.Prepared.all, Using.all, Request, Policy.Thinking, Policy.Effort,
                  Role => (if Root then "root" else "helper"), Round => Round,
                  Policy => Model_Runner.Framework.Inference_Policy.Line_Of (Policy),
                  Steps => Positive'Max ((if Round = 1 then 1 else 2),
                                         Step_Limit - Natural'Min (Steps_Taken, Step_Limit)),
                  Tokens => (if Budget = 0 then 0 else Natural'Max (1, Budget - Natural'Min (All_Spent, Budget))),
                  Seconds => (if Host = null then 0.0 else Host.Time_Left)));
         end if;
         Model_Runner.Agent.Run
           (Source      => Self.Prepared.all,
            Session     => Using.all,
            Messages    => Messages,
            Offered     => Offered,
            Executor    => Runner,
            Generation  => Request,
            Draft       => Self.Draft,
            Draft_Session => Using_Draft,
            Store       => (if Length (Kept_Prompts.Base) = 0 then null
                            else Kept_Prompts'Unchecked_Access),
            Bounds      => Bounds,
            Stop_Set    => Work_Stops,
            Capture     => Capture_For_Call,
            Sink        => Sink'Unchecked_Access,
            Time        => Clock'Unchecked_Access,
            Seeds       => Seeds'Unchecked_Access,
            Max_Steps   => Positive'Max ((if Round = 1 then 1 else 2),
                                         Step_Limit - Natural'Min (Steps_Taken, Step_Limit)),
            Max_Total_Tokens => (if Budget = 0 then 0 else Natural'Max (1, Budget - Natural'Min (All_Spent, Budget))),
            Max_Seconds => (if Host = null then 0.0 else Host.Time_Left),
            Cancel      => Self.Cancel,
            Tool_Syntax => Syntax,
            Thinking    => Policy.Thinking,
            Effort      => Policy.Effort,
            Hide_Reasoning => Self.Item.Hide_Reasoning,
            Approve     => Guard'Unchecked_Access,
            Watch       => Watcher'Unchecked_Access,
            --  Out of context, the oldest turns go and the record of the
            --  work stands in for them, as run's agent has it: a model that
            --  reasoned at length filled the context and the task failed.
            Compact     => True,
            Carry       => Rounds_Memory'Unchecked_Access,
            --  Part of the reply to think in, by the level its policy set --
            --  half where none is: past that the thought is closed for it,
            --  and the reply's whole room is there again to act in.
            --  qwen3-8b thought for minutes a call and ran out of the work's
            --  time after seven.
            Think_Budget => (if Host /= null then Policy.Think_Limit else Request.Max_Tokens / 2),
            Script      => Self.Script,
            --  Where the task's time is its model's: so many tokens at the
            --  speed this session generates at.
            Pace_Tokens => (if Host /= null and then Wk.Is_Paced (Host.all) then Wk.Pace_Tokens else 0),
            --  The task's, its root's and its helpers' together.
            Pace        => (if Host /= null then Wk.Pace_Of (Host.all) else Rounds_Pace'Unchecked_Access),
            Call_First  => Must_Call,
            Gate        =>
              (if Runner.Health_Gate_Ready
               then Runner.Health_Gate'Unchecked_Access else null),
            Result      => Outcome);
         Model_Runner.CLI.Run_Settings.Report_Capture (Self.Screen.all, Outcome);
         if Ada.Environment_Variables.Value ("MODEL_RUNNER_REPORT_SETTINGS", "") = "1" then
            Pres.Put_Line (Self.Screen.all,
              "MODEL_RUNNER_AGENT_METRICS {""session"":"
              & Model_Runner.Trajectories.Quote (Using.all'Address'Image)
              & ",""role"":" & Model_Runner.Trajectories.Quote (if Root then "root" else "helper")
              & ",""round"":" & Model_Runner.Trajectories.Number (Long_Long_Integer (Round))
              & ",""calls"":" & Model_Runner.Trajectories.Number (Long_Long_Integer (Outcome.Calls))
              & ",""drafted_tokens"":"
                & Model_Runner.Trajectories.Number (Long_Long_Integer (Outcome.Drafted_Tokens))
              & ",""accepted_drafts"":"
                & Model_Runner.Trajectories.Number (Long_Long_Integer (Outcome.Accepted_Drafts)) & "}");
         end if;
         --  Held back and never a call: the reply's own text, written --
         --  and its last line ended, which the record said beside it ran
         --  into: "changed_files: docs/calc.mdthe work as the harness...".
         --  A call begun when the work's time ran out is shown as written,
         --  and said to be none, as a reply cut at its length is.
         --  And a call written with the run's last step, which no step was
         --  left to run: shown as written with nothing said, a person read
         --  it as run (Mellum's last write_file, at its step limit).
         declare
            Cut_In_Call : constant Boolean :=
              Model_Runner.Agent."=" (Outcome.Reason, Model_Runner.Agent.Timed_Out) and then Sink.Holding;
            Left_In_Call : constant Boolean :=
              Model_Runner.Agent."=" (Outcome.Reason, Model_Runner.Agent.Step_Limit) and then Sink.Holding;
         begin
            Release_Held (Sink);
            Pres.End_Line (Pres.Standard_Output_Sink (Sink));
            if Cut_In_Call then
               Pres.Put_Note (Self.Screen.all, "cli.agent.timed_out_in_call");
            elsif Left_In_Call then
               Pres.Put_Note (Self.Screen.all, "cli.agent.steps_out_in_call");
            end if;
         end;
         --  The round's replies, whole, on its invocation: a helper that
         --  said done with no call was known only by its summary line. And
         --  what the harness told the model between them: whether a note
         --  added to a failed check reached it could not be read anywhere.
         if Host /= null then
            Replied := Natural'Min (Replied, Conv.Length (Messages));
            for Index in Replied + 1 .. Conv.Length (Messages) loop
               if Conv.Sender_At (Messages, Index) = Conv.Assistant_Role then
                  Host.Note_Reply (Conv.Content_At (Messages, Index));
               elsif Conv.Sender_At (Messages, Index) = Conv.User_Role then
                  if Brief_Passed then
                     Host.Note_Told (Conv.Content_At (Messages, Index));
                  end if;
                  Brief_Passed := True;
               end if;
            end loop;
            Replied := Conv.Length (Messages);
         end if;
         Calls := Calls + Outcome.Calls;
         Steps_Taken := Steps_Taken + Outcome.Steps;
         All_Spent := All_Spent + Outcome.Generated_Tokens + Outcome.Delegated_Tokens;
         Spent_All := All_Spent;
         Runner.Thoughts_Closed := Runner.Thoughts_Closed + Outcome.Thoughts_Closed;
         Runner.Thoughts_Looped := Runner.Thoughts_Looped + Outcome.Thoughts_Looped;
         Tokens := Tokens + Outcome.Generated_Tokens;
         if Length (Outcome.Work_Record) > 0 then
            Recorded := Outcome.Work_Record;
         end if;
         Prompt_Tokens := Natural'Max (Prompt_Tokens, Outcome.Prompt_Tokens);
         Runner.Generated := All_Spent;
         Runner.Root_Generated := Tokens;
         Runner.Delegated_Generated := All_Spent - Tokens;
         Runner.Compactions := Runner.Compactions + Outcome.Compactions;
         Runner.Context_Most := Prompt_Tokens;
         Runner.Prompt_Ns := Runner.Prompt_Ns + Outcome.Prompt_Ns;
         Runner.Reply_Ns := Runner.Reply_Ns + Outcome.Reply_Ns;
         Runner.Read := Runner.Read + Outcome.Read_Tokens;
         Runner.Reused := Runner.Reused + Outcome.Reused_Tokens;
         if Model_Runner.Generation."="
              (Runner.First_Cache_Event,
               Model_Runner.Generation.No_Cache_Event)
         then
            Runner.First_Cache_Event := Outcome.First_Cache_Event;
         end if;
         Runner.Last_Cache_Event := Outcome.Last_Cache_Event;
         --  What comes of the round, decided from how it ended (Wk.Next_Step).
         declare
            Last_Own : constant Boolean :=
              Conv.Length (Messages) > 0
              and then Conv.Sender_At (Messages, Conv.Length (Messages)) = Conv.Assistant_Role;
            State : constant Wk.Round_State :=
              (Root            => Root,
               Answered        => Outcome.Reason = Model_Runner.Agent.Answered,
               Repeating       => Outcome.Reason = Model_Runner.Agent.Repeating,
               Round           => Round,
               Asked_To_Fix    => Asked_To_Fix,
               Asked_To_Mend   => Asked_To_Mend,
               Asked_To_Report => Asked_To_Report,
               Asked_To_Go_On  => Asked_To_Go_On,
               Hosted          => Host /= null,
               Checks_Failing  => Host /= null and then Host.Checks_Failing,
               May_Check       => Host /= null and then Host.May_Check (Host.Task_Profile),
               --  Time_Left gives a second at least while bounded: whether
               --  the time is up, or the pace spent, is asked.
               Time_Left       => Host /= null and then not Wk.Time_Is_Up (Host.all)
                                  and then not Wk.Pace_Spent
                                                 (Host.all, Model_Runner.Clocks.Read (Clock'Unchecked_Access)),
               Check_Runs      => Runner.Check_Runs,
               Calls           => Calls,
               Wrote           => Watcher.Wrote,
               Answer          =>
                 (if Last_Own
                  then To_Unbounded_String
                         (Model_Runner.Agent.Answer_Of (Conv.Content_At (Messages, Conv.Length (Messages))))
                  else Null_Unbounded_String));
         begin
            case Wk.Next_Step (State) is
               when Wk.Ask_To_Fix =>
                  Must_Call := True;
                  Asked_To_Fix := True;
                  Doing := Model_Runner.Framework.Inference_Policy.Failure_Recovery;
                  Conv.Append
                    (Messages, Conv.User_Role,
                     (if State.Repeating
                      then "That call was made already, and repeating it changes nothing: what it wrote is"
                           & " in the file, and your last run_checks failed on it. "
                      else "")
                     & "Your last run_checks failed, so the work is not done. Fix what it reported -- the"
                     & " error is in its answer above, with the line it names"
                     & (if State.Repeating then " and how Ada writes it; give old_text as the file holds it now"
                        else "")
                     & " -- run the checks again, and report status: done only when they pass.", Status);
               when Wk.Check_For_It =>
                  Must_Call := True;
                  declare
                     Report : Unbounded_String;
                     Ran    : E.Error_Info;
                  begin
                     Runner.Check_Runs := Runner.Check_Runs + 1;
                     Host.Run_Checks (Host.Task_Profile, Report, Ran);
                     exit when E.Is_Error (Ran) or else not Host.Checks_Failing;
                     Asked_To_Fix := True;
                     Doing := Model_Runner.Framework.Inference_Policy.Failure_Recovery;
                     Conv.Append
                       (Messages, Conv.User_Role,
                        "You reported status: done without running the checks. They were run for you, and"
                        & " they failed:" & ASCII.LF & To_String (Report) & ASCII.LF
                        & "Fix what they report, run run_checks yourself, and report status: done only when"
                        & " they pass.", Status);
                  end;
               when Wk.Ask_To_Go_On =>
                  Must_Call := False;
                  Asked_To_Go_On := True;
                  Doing := Model_Runner.Framework.Inference_Policy.Task_Work;
                  Conv.Append
                    (Messages, Conv.User_Role,
                     "Your reply was empty. Go on with the task: make the calls it needs, or, where it is"
                     & " done, finish with the report lines -- status:, summary: and changed_files:, each"
                     & " on a line of its own.", Status);
               when Wk.Ask_To_Mend =>
                  Must_Call := False;
                  Asked_To_Mend := True;
                  Doing := Model_Runner.Framework.Inference_Policy.Result_Reporting;
                  Conv.Append
                    (Messages, Conv.User_Role,
                     "Your report could not be taken: " & Wk.Report_Refusal (Root, To_String (State.Answer))
                     & ". Finish again with the report lines as you were told -- status:, summary: and"
                     & " changed_files:, each on a line of its own.", Status);
               when Wk.Ask_To_Report =>
                  Must_Call := False;
                  Asked_To_Report := True;
                  Doing := Model_Runner.Framework.Inference_Policy.Result_Reporting;
                  Conv.Append
                    (Messages, Conv.User_Role,
                     "That call was made already and its file is written; repeating it changes nothing."
                     & (if State.Checks_Failing
                        then " Your last run_checks failed, so the work is not done: change what it names, or"
                             & " finish with the report lines: status: failed, summary: what still fails,"
                             & " changed_files:."
                        else " If the task is done, finish now with the report lines: status: done, summary:,"
                             & " changed_files:."), Status);
               when Wk.Ask_To_Call =>
                  Must_Call := True;
                  --  Not told which tool: told write_file, a root whose
                  --  task said not to write the file itself said blocked.
                  Doing := Model_Runner.Framework.Inference_Policy.Task_Work;
                  Conv.Append
                    (Messages, Conv.User_Role,
                     "You have not called a tool, so nothing has changed. If the task"
                     & " needs a change, make it now with the calls it needs -- the task"
                     & " says what they are -- then report again.", Status);
               when Wk.Finish =>
                  --  Finished for want of time where a round was owed: the
                  --  work ran out of time, as it would have at that round's
                  --  first step -- not an answer taken as it stands.
                  if State.Hosted and then not State.Time_Left
                    and then Wk."/=" (Wk.Next_Step ((State with delta Time_Left => True)), Wk.Finish)
                  then
                     Outcome.Reason := Model_Runner.Agent.Timed_Out;
                  end if;
                  exit;
            end case;
            exit when E.Is_Error (Status);
         end;
      end loop;

      if Conv.Length (Messages) > 0
        and then Conv.Sender_At (Messages, Conv.Length (Messages)) = Conv.Assistant_Role
      then
         Answer := To_Unbounded_String
           (Model_Runner.Agent.Answer_Of (Conv.Content_At (Messages, Conv.Length (Messages))));
      end if;
      --  What it was refused on the way, for the outcome to say.
      --  The root's work as the harness recorded it, said when it ends: what
      --  it changed, what still fails, what it was refused.
      --  And set against its plan: the calls it made of the calls it had.
      if Root and then Length (Recorded) > 0 then
         Pres.Put_Aside
           (Self.Screen.all, "cli.agent.work_record",
            [Loc.Named ("detail",
                        To_String (Recorded)
                        & (if Host = null or else Host.Tool_Budget = 0 then ""
                           else "calls:" & Natural'Image (Calls) & " of"
                                & Natural'Image (Host.Tool_Budget) & " planned" & ASCII.LF)
                        & Figures (Runner, Model_Runner.Clocks.Read (Clock'Unchecked_Access)) & ASCII.LF)]);
      end if;
      if Root then
         Self.Notes.Refused := Null_Unbounded_String;
         Self.Notes.Outside := Watcher.Refused_Outside;
         for One of Watcher.Refused loop
            Append (Self.Notes.Refused, (if Self.Notes.Refused = Null_Unbounded_String then "" else "; ") & One);
         end loop;
      end if;
      Conv.Close (Messages);
      Model_Runner.Tools.Close (Offered);
      Prompt_Read_Tokens := Runner.Read;
      Prompt_Reused_Tokens := Runner.Reused;
      Prompt_Milliseconds := Milliseconds_Of (Runner.Prompt_Ns);
      Keep_Rate (Self, Runner.Read, Runner.Prompt_Ns);
      First_Cache_Event := Runner.First_Cache_Event;
      Last_Cache_Event := Runner.Last_Cache_Event;

      --  What the stop asks decides what the task is told: a person's stop
      --  is a cancellation, a budget spent or a run going round is a limit
      --  -- the task waits, blocked, for more or for another way -- and the
      --  rest is the failure it was. The words are each reason's own.
      declare
         Traits : constant Model_Runner.Agent.Stop_Traits := Model_Runner.Agent.Traits_Of (Outcome.Reason);

         --  What was refused and what failed on the way, said after why.
         function On_The_Way return String is
            Met : Unbounded_String;
         begin
            for One of Watcher.Refused loop
               Append (Met, (if Met = Null_Unbounded_String then "" else "; ") & One);
            end loop;
            return (if Met = Null_Unbounded_String then ""
                    else " -- on the way it was refused: " & To_String (Met))
              & (if Watcher.First_Error = Null_Unbounded_String then ""
                 elsif Watcher.Errors_Count = 1
                 then " -- one call failed on the way: " & To_String (Watcher.First_Error)
                 else " -- calls failed on the way," & Natural'Image (Watcher.Errors_Count)
                      & " in all, the first: " & To_String (Watcher.First_Error));
         end On_The_Way;
      begin
         if Traits.Finished then
            null;
         elsif Outcome.Reason = Model_Runner.Agent.Cancelled then
            --  Stopped for work ended elsewhere, not by the person: the
            --  session's own stop is not left asked for.
            if Model_Runner.Framework.Execution.Work_Withdrawn
              and then Model_Runner.Cancellation."/=" (Self.Cancel, null)
            then
               Self.Cancel.Reset;
            end if;
            Status := E.Make (E.Generation_Cancelled);
         elsif Traits.Exhausted then
            --  A budget spent: the limit named, with what raises it.
            Status := E.Make (E.Framework_Limit_Exceeded);
            case Outcome.Reason is
               when Model_Runner.Agent.Timed_Out =>
                  E.Add_Text (Status, "name", "time");
                  E.Add_Text (Status, "detail", "the work ran out of the time it was given");
               when Model_Runner.Agent.Token_Limit =>
                  --  Its replies cut at their length, every time, with the
                  --  budget not spent: the reply's length was the limit, and
                  --  the budget's advice was not the way out.
                  if Budget = 0 or else All_Spent < Budget then
                     E.Add_Text (Status, "name", "the reply's length");
                     E.Add_Text (Status, "detail", "the model's replies reached their length limit, again and"
                                 & " again, before a call or an answer -- a model thinking at length: --max-tokens"
                                 & " gives a reply more room, --no-think asks it not to think");
                  else
                     E.Add_Text (Status, "name", "the agent's token budget");
                     E.Add_Text (Status, "detail", "the model used all its tokens -- /config token_budget says which"
                                 & " setting holds for this task (its kind's task.token_budget.KIND, else"
                                 & " agents.token_budget, and a decision's ruling over either), and /reconfigure"
                                 & " of that one gives it more");
                  end if;
               when others =>
                  E.Add_Text (Status, "name", "the agent's steps");
                  E.Add_Text (Status, "detail", "the model used all its steps with a call still open -- /config"
                              & " max_steps says which setting holds for this task (its kind's task.max_steps.KIND,"
                              & " else agents.max_steps, and a decision's ruling over either), and /reconfigure"
                              & " of that one gives it more");
            end case;
         elsif Outcome.Reason = Model_Runner.Agent.Declined and then E.Is_Error (Watcher.Unrecorded) then
            --  A call that may change state, kept from running because its
            --  start could not be put in the state: that failure is why.
            Status := Watcher.Unrecorded;
         elsif Outcome.Reason = Model_Runner.Agent.Completion_Blocked then
            --  A harness gate rejected the model's completion claim. This
            --  is an incomplete task, never a model-generation failure.
            if E.Is_Error (Outcome.Error) then
               Status := Outcome.Error;
            else
               Status := E.Make (E.Framework_Task_Not_Ready);
               E.Add_Text (Status, "name", "code health");
               E.Add_Text
                 (Status, "detail",
                  (if Outcome.Completion_Feedback = Null_Unbounded_String
                   then "mandatory completion checks remain unresolved"
                   else To_String (Outcome.Completion_Feedback)));
            end if;
         elsif Outcome.Reason = Model_Runner.Agent.Repeating then
            --  Going round wants another way, not a request that was wrong.
            Status := E.Make (E.Framework_Limit_Exceeded);
            E.Add_Text (Status, "name", "the model");
            E.Add_Text (Status, "detail", "it kept repeating calls it had already made, and got no further"
                        & On_The_Way);
         elsif E.Is_Error (Outcome.Error) then
            Status := Outcome.Error;
         else
            --  Why the model stopped without answering, in words.
            Status := E.Make (E.Generation_Invalid_Request);
            E.Add_Text
              (Status, "field",
               (case Outcome.Reason is
                  when Model_Runner.Agent.Render_Failed =>
                     "the conversation would not render in the model's template",
                  when Model_Runner.Agent.Grammar_Failed =>
                     "the tool grammar would not compile",
                  when Model_Runner.Agent.History_Failed =>
                     "a turn would not fit the context (a larger --context-size helps)",
                  when Model_Runner.Agent.Declined =>
                     "a call was declined before it ran",
                  when others =>
                     "the model stopped without answering"));
         end if;
      end;
   end Run_Loop;

   --  What a refusal says, for the model to read.
   function Refusal (Status : E.Error_Info) return String is
      Found : Boolean;
      Given : E.Parameter;
   begin
      E.Find_Parameter (Status, "detail", Found, Given);
      return (if Found then T.To_String (Given.Text_Value)
              else E.Error_Code'Image (Status.Code));
   end Refusal;

   -----------------
   -- Open_Beside --
   -----------------

   --  Open another KV state over the same prepared weights and with the
   --  same geometry as Parent. The model is shared; only the mutable session
   --  state is separate.
   procedure Open_Beside
     (Self   : Session_Agent;
      Parent : L.Session;
      Item   : in out L.Session;
      Status : out E.Error_Info)
   is
      use type Interfaces.Unsigned_64;
      Bounds : Model_Runner.Limits.Session_Limits :=
        Model_Runner.Limits.Default_Session_Limits;
   begin
      if Self.Item.Memory_Limit /= 0 then
         Bounds.Max_Session_Bytes := Self.Item.Memory_Limit;
      elsif Model_Runner.Platform.Physical_Memory > 0 then
         Bounds.Max_Session_Bytes := Model_Runner.Platform.Physical_Memory / 2;
      end if;
      L.Open
        (Item, Self.Prepared.all,
         Context => L.Capacity (Parent),
         Session_Bounds => Bounds,
         Workers => L.Workers (Parent),
         Cache   => L.Precision (Parent),
         Values  => Self.Item.Values,
         Paged   =>
           (if Self.Item.Paged_Named then Self.Item.Paged
            else Model_Runner.Backend."="
                   (Self.Item.Backend, Model_Runner.Backend.Backend_Device)),
         Status  => Status);
   end Open_Beside;

   --  A child asked for, made by the harness, run on the session and
   --  answered for; run again when the harness says so.
   function Delegate
     (Self      : Work_Tools;
      Arguments : String;
      Ended     : out Model_Runner.Tools.Runner.Call_Outcome) return String
   is
      package Tr renames Model_Runner.Tools.Runner;

      --  The tokens its helpers' runs generated.
      Spent : Natural := 0;

      --  The call failed, in the words given.
      function Fails (Text : String) return String is
      begin
         Ended := (Answer => Tr.Failed, Refusal => Tr.Not_Refused, Tokens => Spent, others => <>);
         return Text;
      end Fails;

      --  The call refused: no helper may be made here.
      function Refuses (Text : String) return String is
      begin
         Ended := (Answer => Tr.Refused, Refusal => Tr.Not_Permitted, Tokens => Spent, others => <>);
         return Text;
      end Refuses;

      package Rt renames Model_Runner.Agent_Runtime;
      Found    : Boolean;

      --  The contract beside the task, as every delegate reads it: what the
      --  helper starts from, what it must write, and when it is done --
      --  each said in the brief as what it is, and the outputs checked by
      --  the harness after, not taken from the helper's word.
      Contract : constant Rt.Contract := Rt.Contract_Of (Arguments, Found);
      Asked    : constant String := To_String (Contract.Task_Text);
      Brief    : constant String := Rt.Brief (Contract);
      Named_Outputs : constant Rt.Paths.Vector := Contract.Outputs;
      --  The files it starts from, as its context quotes them.
      function Inputs_Of return Model_Runner.Framework.Name_Lists.Vector is
      begin
         return Listed : Model_Runner.Framework.Name_Lists.Vector do
            for Path of Contract.Inputs loop
               Listed.Append (Path);
            end loop;
         end return;
      end Inputs_Of;
      Inputs_Named : constant Model_Runner.Framework.Name_Lists.Vector := Inputs_Of;

      --  What each output held before the helper ran.
      --  Read in the tree the helper writes in: a workspace's, where the
      --  work is apart, not the process's directory -- read there, a helper
      --  that wrote its output was said not to have.
      Before   : constant Rt.Paths.Vector := Rt.Prints (Named_Outputs, Self.Base);
      Role     : constant String := To_String (Contract.Role);
      Need     : constant String := To_String (Contract.Need);
      Retry_Of : Unbounded_String;
      Told     : Unbounded_String;
      Before_Retry, Failed_Run : Unbounded_String;
   begin
      Ended := Tr.Done;
      if not Found or else Asked = "" then
         return Fails ("error: delegate needs a task string");
      elsif Length (Contract.Refusal) > 0 then
         return Fails ("error: delegate's " & To_String (Contract.Refusal));
      --  A role is one the project names, where it names any; a tool's
      --  name is never one.
      elsif Model_Runner.Tools.Registry.Known (Role) then
         return Fails ("error: " & Role & " is a tool, not a role: a role says what the helper is for, as reviewer");
      elsif Role /= "" and then not Configured_Roles.Is_Empty and then not Configured_Roles.Contains (Role) then
         declare
            Listed : Unbounded_String;
         begin
            for One of Configured_Roles loop
               Append (Listed, (if Listed = Null_Unbounded_String then "" else ", ") & One);
            end loop;
            return Fails ("error: " & Role & " is no role here; the roles are " & To_String (Listed));
         end;
      elsif Self.Host = null then
         return Refuses ("error: no helper can be made here; do the work with the other tools");
      end if;
      --  Nothing more is started for work already cancelled.
      if Model_Runner.Framework.Execution.Work_Withdrawn then
         return Fails ("error: the work was cancelled; no helper is made");
      end if;
      Spent := 0;
      loop
         declare
            Id      : Unbounded_String;
            Context : Unbounded_String;
            Budget  : Natural;
            Status  : E.Error_Info;
            Answer  : Unbounded_String;
            Tokens  : Natural;
            --  What its run spent with its own helpers': theirs are the
            --  parent's to count too -- of its own alone, a parent's run
            --  went past the task's budget with every run inside its cap.
            All_Of  : Natural;
            Prompt  : Natural;
            Prompt_Read : Natural;
            Prompt_Reused : Natural;
            Prompt_Milliseconds : Natural;
            First_Cache_Event : Model_Runner.Generation.Prefix_Cache_Event;
            Last_Cache_Event : Model_Runner.Generation.Prefix_Cache_Event;
            Ran     : E.Error_Info;
            Now     : Unbounded_String;
            Retry   : Boolean;
            Child   : aliased L.Session;
            Child_Status : E.Error_Info;
            Child_Live   : constant L.Session_Access :=
              (if Self.Agent.Helper_Session = null or else Self.Agent.Helper_Session = Self.Live
               then Child'Unchecked_Access else Self.Agent.Helper_Session);
            Child_Draft : aliased L.Session;
            Child_Draft_Live : constant L.Session_Access :=
              (if Child_Live = Self.Agent.Helper_Session and then Self.Agent.Helper_Draft_Session /= null
               then Self.Agent.Helper_Draft_Session else Child_Draft'Unchecked_Access);
         begin
            Self.Host.Open_Child
              (Role, Need, Brief, To_String (Retry_Of), Id, Context, Budget, Status,
               --  Less what this call's helpers spent already: set once a
              --  step, before its calls, the same left was halved for a
              --  retry as for the first, and together they went past it.
              Left => (if Tr.Context_Of (Self).Tokens_Left = Natural'Last then Natural'Last
                       else Tr.Context_Of (Self).Tokens_Left - Natural'Min (Tr.Context_Of (Self).Tokens_Left, Spent)),
               --  A helper that writes documents alone may be set apart from
               --  one that writes code (inference.helpers).
               Documents_Only => not Named_Outputs.Is_Empty
                                 and then (for all Path of Named_Outputs =>
                                             Model_Runner.Framework.Inference_Policy.Is_Document (Path)),
               Inputs => Inputs_Named);
            --  Run once more and not made: the helper that ran failed, and
            --  that is the call's ending -- a refusal, it read as one no
            --  helper may be made for, after "failed, and was run once more".
            --  Said as it is: the run that failed, and why, and that it
            --  could not be run once more -- not that it was.
            if E.Is_Error (Status) and then Retry_Of /= Null_Unbounded_String then
               return Fails
                 ((if Before_Retry = Null_Unbounded_String then "" else To_String (Before_Retry) & ASCII.LF)
                  & To_String (Failed_Run) & ASCII.LF & "error: it could not be run once more: " & Refusal (Status));
            elsif E.Is_Error (Status) then
               return Refuses
                 ((if Told = Null_Unbounded_String then ""
                   else To_String (Told) & ASCII.LF)
                  & "error: no helper was made: " & Refusal (Status));
            end if;

            --  Helpers are serial, so one retained cache serves them all.
            --  Exact prefix verification reuses only an agreeing beginning.
            --  Never run on Self.Live: a failed allocation must not turn
            --  isolation into eviction of the parent's committed prefix.
            if L.State (Child_Live.all) /= L.Closed
              and then L.State (Child_Live.all) /= L.Ready
            then
               L.Close (Child_Live.all);
            end if;
            if L.State (Child_Live.all) = L.Closed then
               Open_Beside (Self.Agent.all, Self.Live.all,
                            Child_Live.all, Child_Status);
            else
               Child_Status := E.Success;
            end if;
            --  Where a helper's lines begin and end, said: what it does is
            --  shown as it does it, and told apart from its parent's.
            Pres.Put_Aside (Self.Agent.Screen.all, "cli.agent.helper_starts",
                            [Loc.Named ("name", To_String (Id)),
                             Loc.Named ("value", (if Role = "" then "helper" else Role)),
                             Loc.Named ("detail", (if Brief'Length > 80
                                                   then Brief (Brief'First .. Brief'First + 76) & "..."
                                                   else Brief))]);
            if E.Is_Error (Child_Status) then
               Answer := Null_Unbounded_String;
               Tokens := 0;
               Prompt := 0;
               Prompt_Read := 0;
               Prompt_Reused := 0;
               Prompt_Milliseconds := 0;
               First_Cache_Event := Model_Runner.Generation.No_Cache_Event;
               Last_Cache_Event := Model_Runner.Generation.No_Cache_Event;
               All_Of := 0;
               Ran := Child_Status;
            else
               Run_Loop (Self.Agent.all, To_String (Context), Self.Host, Budget,
                         Root => False, Answer => Answer, Tokens => Tokens, Status => Ran,
                         Prompt_Tokens => Prompt,
                         Prompt_Read_Tokens => Prompt_Read,
                         Prompt_Reused_Tokens => Prompt_Reused,
                         Prompt_Milliseconds => Prompt_Milliseconds,
                         First_Cache_Event => First_Cache_Event,
                         Last_Cache_Event => Last_Cache_Event,
                         Tree => Self.Base, Spent_All => All_Of,
                         Live => Child_Live, Draft_Live => Child_Draft_Live);
            end if;

            --  The work cancelled while the helper ran: it is cancelled
            --  with it, however it came to stop.
            if Model_Runner.Framework.Execution.Work_Withdrawn
              or else Model_Runner.Framework.Execution.Cancel_Requested
            then
               Ran := E.Make (E.Generation_Cancelled);
            end if;
            Self.Host.Close_Child (To_String (Answer), Tokens, Ran, Now, Retry,
                                   Prompt_Tokens => Prompt,
                                   Prompt_Read_Tokens => Prompt_Read,
                                   Prompt_Reused_Tokens => Prompt_Reused,
                                   Prompt_Milliseconds => Prompt_Milliseconds,
                                   First_Cache_Event => First_Cache_Event,
                                   Last_Cache_Event => Last_Cache_Event);
            Spent := Spent + All_Of;
            --  A run that failed and is run again is said now, before the
            --  next starts; the answer then names it, and says the last.
            if Retry then
               Pres.Put_Tool_Result (Self.Agent.Screen.all, To_String (Now));
               --  As it was before this line, and the run that failed, for
               --  where the next cannot be made.
               Before_Retry := Told;
               --  Without its last line, which says it is run once more.
               declare
                  Said : constant String := To_String (Now);
                  Once : constant Natural := Ada.Strings.Fixed.Index (Said, "It is run once more.");
               begin
                  Failed_Run := To_Unbounded_String
                    (if Once = 0 then Said
                     elsif Once > Said'First and then Said (Once - 1) = ASCII.LF then Said (Said'First .. Once - 2)
                     else Said (Said'First .. Once - 1));
               end;
               Told := (if Told = Null_Unbounded_String then Null_Unbounded_String else Told & ASCII.LF)
                 & To_Unbounded_String (To_String (Id) & " failed, and was run once more");
            else
               Told := (if Told = Null_Unbounded_String then Now else Told & ASCII.LF & Now);
            end if;
            --  The helper's last run is the call's ending: failed where it
            --  failed, however its answer reads.
            if not Retry and then E.Is_Error (Ran) then
               Ended := (Answer => Tr.Failed, Refusal => Tr.Not_Refused, Tokens => Spent, others => <>);
            end if;
            exit when not Retry;
            Retry_Of := Id;
         end;
      end loop;
      --  What the helpers spent, every run of them: counted against the
      --  parent's budget as it goes, not only after.
      Ended.Tokens := Spent;

      --  None named, nothing was checked: said so, with what the task's
      --  words name that is not there, for the parent to act on -- a
      --  parent asked for docs/calc.md with no outputs, its helper said it
      --  had written it having called nothing, and the task failed for it
      --  at the end. Not a failure: outputs are what delegate lists.
      if Named_Outputs.Is_Empty then
         declare
            Absent : constant String := Rt.Named_But_Absent (Asked, Self.Base);
         begin
            if Absent /= "" then
               Append (Told, ASCII.LF & "(no outputs were named, so the harness checked nothing"
                             & " the helper wrote; the task names " & Absent
                             & ", which is not there)");
            end if;
         end;
      end if;

      --  The outputs it was to write, checked: written where their content
      --  is not what it was, and the call failed where one is not.
      if not Named_Outputs.Is_Empty then
         declare
            Missing_Said : constant String := Rt.Unwritten (Named_Outputs, Before, Self.Base);
            Written, Missing : Unbounded_String;
         begin
            Missing := To_Unbounded_String (Missing_Said);
            for Path of Named_Outputs loop
               if Ada.Strings.Fixed.Index (", " & Missing_Said & ",", ", " & Path & ",") = 0 then
                  Append (Written, (if Written = Null_Unbounded_String then "" else ", ") & Path);
               end if;
            end loop;
            Append (Told, ASCII.LF & "(the harness checked the outputs:"
                          & (if Written = Null_Unbounded_String then ""
                             else " written: " & To_String (Written) & ";")
                          & (if Missing = Null_Unbounded_String then ""
                             else " not written: " & To_String (Missing) & ";")
                          & ")");
            if Missing /= Null_Unbounded_String then
               Ended := (Answer => Tr.Failed, Refusal => Tr.Not_Refused, Tokens => Spent, others => <>);
               --  The harness's finding first, where a small model reads: it
               --  went by a helper's "done" on the first line, and claimed
               --  the file the helper never wrote.
               Told := "the helper's part is not done, whatever it says: it did not write "
                 & Missing & ASCII.LF & Told;
            end if;
         end;
      end if;
      return To_String (Told);
   end Delegate;

   --  Seconds to a tenth, from nanoseconds.
   function Seconds_Of (Span : Model_Runner.Clocks.Nanoseconds) return String is
      use type Model_Runner.Clocks.Nanoseconds;
      Tenths : constant Model_Runner.Clocks.Nanoseconds := (Span + 50_000_000) / 100_000_000;
      Whole  : constant String := Model_Runner.Clocks.Nanoseconds'Image (Tenths / 10);
   begin
      return Whole (Whole'First + 1 .. Whole'Last) & "." & Character'Val (Character'Pos ('0') + Natural (Tenths mod 10))
        & " s";
   end Seconds_Of;

   --  Where the loop's time went, the harness's own the rest of it.
   function Time_Split (Self : Work_Tools'Class; Now : Model_Runner.Clocks.Nanoseconds) return String is
      use type Model_Runner.Clocks.Nanoseconds;
      Whole  : constant Model_Runner.Clocks.Nanoseconds := Model_Runner.Clocks.Elapsed (Self.Began, Now);
      Spent  : constant Model_Runner.Clocks.Nanoseconds :=
        Self.Prompt_Ns + Self.Reply_Ns + Self.Check_Ns + Self.Helper_Ns + Self.Tool_Ns;
   begin
      return "time: " & Seconds_Of (Whole)
        & " -- prompts read " & Seconds_Of (Self.Prompt_Ns)
        & " (" & Natural'Image (Self.Read) (2 .. Natural'Image (Self.Read)'Last) & " tokens,"
        & Natural'Image (Self.Reused) & " held)"
        & ", replies " & Seconds_Of (Self.Reply_Ns)
        & ", checks " & Seconds_Of (Self.Check_Ns)
        & (if Self.Helper_Ns = 0 then "" else ", helpers " & Seconds_Of (Self.Helper_Ns))
        & ", other tools " & Seconds_Of (Self.Tool_Ns)
        & ", the harness " & Seconds_Of (Model_Runner.Clocks.Elapsed (Spent, Whole));
   end Time_Split;

   function Figures (Self : Work_Tools'Class; Now : Model_Runner.Clocks.Nanoseconds) return String is
     ("calls before the first change:" & Natural'Image (Self.Before_Change)
      & (if Self.Changed_Yet then "" else " (none made)")
      & "; whole reads:" & Natural'Image (Self.Whole_Reads)
      & ", reads of part:" & Natural'Image (Self.Part_Reads)
      & ", searches:" & Natural'Image (Self.Searches)
      & ", graph questions:" & Natural'Image (Self.Graph_Asks)
      & ", checks run:" & Natural'Image (Self.Check_Runs)
      & (if Self.Observed = 0 then "" else ", observations kept:" & Natural'Image (Self.Observed))
      & (if Self.Thoughts_Closed = 0 then ""
         else ", thoughts closed at their budget:" & Natural'Image (Self.Thoughts_Closed))
      & (if Self.Thoughts_Looped = 0 then ""
         else ", thoughts closed going round:" & Natural'Image (Self.Thoughts_Looped))
      & "; tokens generated:" & Natural'Image (Self.Generated)
      & ", context at most:" & Natural'Image (Self.Context_Most)
      & "; root calls run:" & Natural'Image (Self.Made)
      & "; root tokens generated:" & Natural'Image (Self.Root_Generated)
      & "; delegated tokens:" & Natural'Image (Self.Delegated_Generated)
      & "; compactions:" & Natural'Image (Self.Compactions)
      & "; " & Time_Split (Self, Now));

   overriding procedure Run
     (Self      : in out Work_Tools;
      Named     : String;
      Arguments : String;
      Result    : out String;
      Last      : out Natural;
      Outcome   : out Model_Runner.Tools.Runner.Call_Outcome;
      Status    : out Model_Runner.Errors.Error_Info)
   is
      use type Model_Runner.Clocks.Nanoseconds;
      use type Model_Runner.Tools.Runner.Answer_Kind;
      Clock : aliased Model_Runner.Clocks.System_Clock;
      From  : constant Model_Runner.Clocks.Nanoseconds := Model_Runner.Clocks.Read (Clock'Unchecked_Access);

      procedure Count is
         Took : constant Model_Runner.Clocks.Nanoseconds :=
           Model_Runner.Clocks.Elapsed (From, Model_Runner.Clocks.Read (Clock'Unchecked_Access));
      begin
         if Named = "run_checks" then
            Self.Check_Ns := Self.Check_Ns + Took;
         elsif Named = "delegate" then
            Self.Helper_Ns := Self.Helper_Ns + Took;
         else
            Self.Tool_Ns := Self.Tool_Ns + Took;
         end if;
      end Count;

      --  Where the files stand as the checks last failed on them: said
      --  after the tool's answer, with what failed there, and Then_Said.
      procedure Tell_Failed (Then_Said : String) is
         Failure : constant String := Self.Tried.Failed_Here;
         Said    : constant String :=
           (if Failure = "" then ""
            else ASCII.LF & "The files are now as they were when run_checks failed on them: " & Failure & Then_Said);
      begin
         if Said /= "" and then Last + Said'Length <= Result'Last then
            Result (Last + 1 .. Last + Said'Length) := Said;
            Last := Last + Said'Length;
         end if;
      end Tell_Failed;

      procedure Run_Code_Health is
         package Ch renames Model_Runner.Code_Health;
         package Reg renames Model_Runner.Tools.Registry;
         Said    : Unbounded_String;
         Checked : E.Error_Info;
         Trigger : constant Ch.Trigger_Kind :=
           (if Reg.Known (Named) and then Reg."=" (Reg.Needs (Named), Reg.Write_Files)
            then Ch.After_File_Change
            elsif Reg.Known (Named) and then Reg."=" (Reg.Needs (Named), Reg.Delegation)
            then Ch.After_Delegation
            else Ch.After_Command);

         procedure Add (Text : String) is
            First : constant Natural := (if Last < Result'First then Result'First else Last + 1);
            Room  : constant Natural :=
              (if First > Result'Last then 0 else Result'Last - First + 1);
            Kept  : constant Natural := Natural'Min (Room, Text'Length);
         begin
            if Kept > 0 then
               Result (First .. First + Kept - 1) := Text (Text'First .. Text'First + Kept - 1);
               Last := First + Kept - 1;
            end if;
         end Add;
      begin
         Model_Runner.Code_Health.Hooks.After_Call
           (Self.Health, Named,
            Model_Runner.Tools.Builtin.Kind (Model_Runner.Tools.Builtin.Instance (Self), Named),
            Model_Runner.Tools.Builtin.Touches (Model_Runner.Tools.Builtin.Instance (Self), Named),
            Outcome, Trigger, Said, Checked);
         if E.Is_Error (Checked) then
            Add (ASCII.LF & "[trusted Code Health metadata: assessment unavailable]");
         elsif Length (Said) > 0 then
            Add (ASCII.LF & "[trusted Code Health metadata:" & ASCII.LF & To_String (Said) & "]");
         end if;
      end Run_Code_Health;
   begin
      Run_Call (Self, Named, Arguments, Result, Last, Outcome, Status);
      if E.Is_Ok (Status) then
         Run_Code_Health;
      end if;
      Count;
      if Named = "run_checks" and then Outcome.Answer = Model_Runner.Tools.Runner.Answered then
         Self.Tried.Checked (Result (Result'First .. Last));
      elsif Outcome.Changed and then Outcome.After_Revision /= Model_Runner.Tools.Runner.No_Revision then
         declare
            Named_Path : Boolean;
            Path       : constant String :=
              Model_Runner.Tools.Builtin.Text_Argument (Arguments, "path", Named_Path);
         begin
            Self.Tried.Now_At (Path, String (Outcome.After_Revision));
            --  Said as the tool's answer: the files are back where the
            --  checks refused them, and how.
            Tell_Failed (" -- this version was tried and fails so; make a different change.");
         end;
      elsif Named in "edit_file" | "write_file" and then Outcome.Answer = Model_Runner.Tools.Runner.Answered
        and then not Outcome.Changed and then Last >= Result'First + 9
        and then Result (Result'First .. Result'First + 9) = "unchanged:"
      then
         --  A change already made, made again: what it wrote is in the
         --  file, and is what fails. Told only that it changed nothing, a
         --  model took edit_file for broken and made it four times more.
         Tell_Failed (" -- what you wrote is in the file already, and that is what fails: change it to something"
                      & " else.");
      end if;
   exception
      when others =>
         Count;
         raise;
   end Run;

   procedure Run_Call
     (Self      : in out Work_Tools'Class;
      Named     : String;
      Arguments : String;
      Result    : out String;
      Last      : out Natural;
      Outcome   : out Model_Runner.Tools.Runner.Call_Outcome;
      Status    : out Model_Runner.Errors.Error_Info)
   is
      package Tr renames Model_Runner.Tools.Runner;

      --  The call refused, by what.
      procedure Refuse (By : Tr.Refusal_Kind) is
      begin
         Outcome := (Answer => Tr.Refused, Refusal => By, others => <>);
      end Refuse;

      procedure Put (Text : String) is
      begin
         Last := 0;
         Status := E.Success;
         if Text'Length > Result'Length then
            Status := E.Make (E.Tools_Too_Large);
            return;
         end if;
         Result (Result'First .. Result'First + Text'Length - 1) := Text;
         Last := Result'First + Text'Length - 1;
      end Put;

      Given_Path : Boolean;
      Given : constant String :=
        Model_Runner.Tools.Builtin.Text_Argument (Arguments, "path", Given_Path);
      --  search_code with no folder searches the whole tree.
      Path  : constant String :=
        (if Given_Path then Given elsif Named in "search_code" | "find" then "." else "");
      Budget : constant Natural :=
        (if Self.Host = null then 0 else Self.Host.Tool_Budget);

      --  The tree the work is done in, as the tools were given it.
      Root : constant String := (if Self.Base = "" then "." else Self.Base);

      function Within_Project (Path : String) return Boolean
      is (Project_Commands.Within_Project (Root, Path));

      --  What the agent now working may do: nothing held back where there
      --  is no host to ask.
      Grants : constant Pm.Permission_Set :=
        (if Self.Host = null then Pm.Unrestricted else Wk.Grants_Now (Self.Host.all));

      function Exists (Path : String) return Boolean
      is (Ada.Directories.Exists (Model_Runner.Tools.Editing.On_Disk (Self.Base, Path)));

      --  Whether the agent now working may read or write there: inside the
      --  project, and within its source or specification grants.
      function May (Reading : Boolean) return Boolean
      is (Within_Project (Path)
          and then (Self.Host = null
                    or else Self.Host.May
                              ((if Reading then Pm.Read_Source else Pm.Write_Source), Path)
                    or else Self.Host.May
                              ((if Reading then Pm.Read_Specs else Pm.Write_Specs), Path)));
      --  A path written from the root -- /src/main.py -- that names a file
      --  or directory of the project once the root is taken off: the one
      --  meant, as a small model writes it.
      function Inside return String is
         Bare : Natural := Path'First;
      begin
         --  / alone, where the host's root is never the project: its top.
         if Path = "/" then
            return ".";
         elsif Path'Length < 2 or else Path (Path'First) /= '/' or else Within_Project (Path) then
            return "";
         end if;
         while Bare <= Path'Last and then Path (Bare) = '/' loop
            Bare := Bare + 1;
         end loop;
         --  Rooted where nothing on the host is: meant from the project's
         --  top, as the model was told paths are -- the longest end of it the
         --  project holds: /home/user/src/x.adb is src/x.adb where src/ is
         --  the project's, and never a home/user/ tree made inside it.
         if Exists (Path) then
            return "";
         end if;
         --  Under the project's own name -- /demo/a.txt in the project demo
         --  -- it is the project: a.txt, and /demo its top. So for every
         --  file tool alike, as the agent run apart has it.
         declare
            --  The project's own name, from a workspace's tree too, where
            --  the work is done in .model_runner/workspaces/WS/tree.
            Here    : constant String := Ada.Directories.Full_Name (Root);
            State   : constant Natural := Ada.Strings.Fixed.Index (Here, "/.model_runner/");
            Project : constant String :=
              Ada.Directories.Simple_Name (if State > Here'First then Here (Here'First .. State - 1) else Here);
            Rest    : constant String := Path (Bare .. Path'Last);
         begin
            if Rest = Project or else Rest = Project & "/" then
               return ".";
            elsif Rest'Length > Project'Length + 1
              and then Rest (Rest'First .. Rest'First + Project'Length) = Project & "/"
            then
               declare
                  Tail   : constant String := Rest (Rest'First + Project'Length + 1 .. Rest'Last);
                  Slash  : constant Natural := Ada.Strings.Fixed.Index (Tail, "/", Ada.Strings.Backward);
               begin
                  if Within_Project (Tail)
                    and then (Exists (Tail)
                              or else (Writes (Named)
                                       and then (Slash = 0
                                                 or else Exists (Tail (Tail'First .. Slash - 1)))))
                  then
                     return Tail;
                  end if;
               end;
            end if;
         exception
            when others =>
               null;
         end;
         --  A write goes where the path says from the project's top, and
         --  nowhere a shorter end of it happens to match: a made-up
         --  /path/to/hi.py does not overwrite the project's hi.py.
         if Writes (Named) then
            declare
               Whole  : constant String := Path (Bare .. Path'Last);
               Slash  : constant Natural := Ada.Strings.Fixed.Index (Whole, "/", Ada.Strings.Backward);
            begin
               return (if Whole /= "" and then Within_Project (Whole)
                         and then (Slash = 0 or else Exists (Whole (Whole'First .. Slash - 1)))
                       then Whole else "");
            end;
         end if;
         declare
            Start : Natural := Bare;
         begin
            loop
               declare
                  Tail   : constant String := Path (Start .. Path'Last);
                  Slash  : constant Natural := Ada.Strings.Fixed.Index (Tail, "/", Ada.Strings.Backward);
                  Folder : constant String := (if Slash = 0 then "." else Tail (Tail'First .. Slash - 1));
               begin
                  if Tail /= "" and then Within_Project (Tail)
                    and then (Exists (Tail)
                              or else (Writes (Named) and then Exists (Folder)
                                       and then (Folder /= "." or else Start = Bare)))
                  then
                     return Tail;
                  end if;
                  Start := Ada.Strings.Fixed.Index (Tail, "/");
                  exit when Start = 0;
                  Start := Start + 1;
               end;
            end loop;
            --  Nothing of it is the project's: a new file under a new
            --  directory, as written from the top.
            return (if Writes (Named) and then Within_Project (Path (Bare .. Path'Last))
                      and then Ada.Strings.Fixed.Count (Path (Bare .. Path'Last), "/") <= 1
                    then Path (Bare .. Path'Last) else "");
         exception
            when others =>
               return "";
         end;
      end Inside;
      Found_Scope : Boolean;
   begin
      Outcome := Tr.Done;
      --  Calls before the first change: the agent finding its way.
      if not Self.Changed_Yet then
         Self.Before_Change := Self.Before_Change + 1;
      end if;
      if Writes (Named) then
         Self.Written_Yet := True;
      end if;
      if Writes (Named) or else Named = "delegate" then
         Self.Changed_Yet := True;
      end if;
      --  Past the work's time, nothing more is done: the call is refused,
      --  and the run ends as out of time.
      --  Timed out, not failed and not refused: the call was not wrong,
      --  and the project does not forbid it -- said as a refusal, it was
      --  kept as something the project does not allow and told to later
      --  work.
      if Self.Host /= null and then Wk.Time_Is_Up (Self.Host.all) then
         Outcome.Answer := Tr.Timed_Out;
         Put ("error: the work's time is up; no further call is run");
         return;
      end if;
      if Given_Path and then File_Tool (Named) and then Inside /= "" then
         declare
            Taken : constant String := Inside;
            --  Its path given anew, and only its path: a content that
            --  happens to spell it stays as it is.
            Moved : constant String := Model_Runner.Tools.Builtin.With_Text_Argument (Arguments, "path", Taken);
         begin
            if Moved /= "" then
               declare
               begin
                  Run (Self, Named, Moved, Result, Last, Outcome, Status);
                  --  Read from a shorter end of the path it gave: said, so
                  --  the agent knows which file it was.
                  if not Writes (Named) and then Taken /= "." and then Last >= Result'First
                    and then Ada.Strings.Fixed.Index (Path, "/" & Taken) /= Path'First
                  then
                     declare
                        Was : constant String := Result (Result'First .. Last);
                     begin
                        Put ("(" & Path & " is taken as the project's " & Taken & ")" & ASCII.LF & Was);
                     end;
                  end if;
               end;
               return;
            end if;
         end;
      end if;
      Self.Made := Self.Made + 1;
      if Budget > 0 and then Self.Made > Budget then
         Outcome.Answer := Tr.Failed;
         Put ("error: the budget of" & Natural'Image (Budget)
              & (if Budget = 1 then " tool call" else " tool calls") & " is spent; give your answer now");
      elsif Named = "delegate" and then not Self.Written_Yet and then not Self.Review_Put_Off
        and then Asks_Review (Arguments)
      then
         Self.Review_Put_Off := True;
         Outcome.Answer := Tr.Failed;
         Put ("error: nothing is written yet, so a reviewer has nothing to review; make the change and "
              & "run the checks first, and ask for a review then if one is still needed");
      elsif Named = "delegate" then
         Put (Delegate (Work_Tools (Self), Arguments, Outcome));
         --  What is left of the run, for the turn's next helper: set once
         --  a step, before its calls, each delegate call's helpers were
         --  given half of the same.
         declare
            Now_Left : Tr.Tool_Context := Tr.Context_Of (Self);
         begin
            if Now_Left.Tokens_Left /= Natural'Last then
               Now_Left.Tokens_Left := Now_Left.Tokens_Left - Natural'Min (Now_Left.Tokens_Left, Outcome.Tokens);
               Tr.Set_Context (Self, Now_Left);
            end if;
         end;
         --  A helper that answered may have changed anything its
         --  permissions let it.
         Outcome.Changed := Tr."=" (Outcome.Answer, Tr.Answered);
      elsif Named = "find"
        and then Model_Runner.Tools.Registry.Graph_Finding
                   (Model_Runner.Tools.Builtin.Text_Argument (Arguments, "kind", Found_Scope))
      then
         Self.Graph_Asks := Self.Graph_Asks + 1;
         if Self.Host = null then
            Outcome.Answer := Tr.Failed;
            Put ("error: there is no project graph to ask here");
         else
            declare
               Kind : constant String := Model_Runner.Tools.Builtin.Text_Argument (Arguments, "kind", Found_Scope);
               Asked_Failed : Boolean;
            begin
               if Kind in "search" | "declaration" then
                  --  Found in the tree the work is done in, and shown only
                  --  where the agent may read: a file it may not is not
                  --  named, and records only to one that may read specs.
                  Model_Runner.Tools.Builtin.Hold_Reads (Root, Grants);
                  declare
                     Said : constant String :=
                       Model_Runner.Framework.Code_Queries.Retrieve
                         (Self.Host.Store_Of.all, Kind,
                          Model_Runner.Tools.Builtin.Text_Argument (Arguments, "query", Found_Scope),
                          (if Self.Base = "" then "" else Self.Base),
                          Records => Grants (Pm.Read_Specs).Granted,
                          Failed  => Asked_Failed);
                  begin
                     Model_Runner.Tools.Builtin.Let_Reads_Go;
                     if Asked_Failed then
                        Outcome.Answer := Tr.Failed;
                     end if;
                     Put (Said);
                  end;
               else
                  declare
                     Said : constant String :=
                       Model_Runner.Framework.Code_Queries.Find
                         (Self.Host.Store_Of.all, Kind,
                          Model_Runner.Tools.Builtin.Text_Argument (Arguments, "query", Found_Scope),
                          Asked_Failed, Root => Self.Base);
                  begin
                     if Asked_Failed then
                        Outcome.Answer := Tr.Failed;
                     end if;
                     Put (Said);
                  end;
               end if;
            exception
               when others =>
                  Model_Runner.Tools.Builtin.Let_Reads_Go;
                  raise;
            end;
         end if;
      elsif Graph_Tool (Named) then
         Self.Graph_Asks := Self.Graph_Asks + 1;
         if Self.Host = null then
            Outcome.Answer := Tr.Failed;
            Put ("error: there is no project graph to ask here");
         else
            declare
               Asked_Failed : Boolean;
               Said : constant String :=
                 Model_Runner.Framework.Code_Queries.Answer
                   (Self.Host.Store_Of.all, Named, Arguments, Asked_Failed, Root => Self.Base);
            begin
               if Asked_Failed then
                  Outcome.Answer := Tr.Failed;
               end if;
               Put (Said);
            end;
         end if;
      elsif Named = "record_observation" then
         if Self.Host = null then
            Outcome.Answer := Tr.Failed;
            Put ("error: there is no project to keep it in here");
         else
            declare
               Report : Unbounded_String;
               Kept   : E.Error_Info;
            begin
               Self.Host.Record_Observation (Arguments, Report, Kept);
               if E.Is_Error (Kept) then
                  Outcome.Answer := Tr.Failed;
               else
                  Self.Observed := Self.Observed + 1;
               end if;
               Put (To_String (Report));
            end;
         end if;
      elsif Named = "run_checks" then
         if Self.Host = null then
            Outcome.Answer := Tr.Failed;
            Put ("error: no checks can be run here");
         else
            declare
               Report : Unbounded_String;
               Ran    : E.Error_Info;
            begin
               Self.Check_Runs := Self.Check_Runs + 1;
               Self.Host.Run_Checks
                 (Self.Host.Task_Profile, Report, Ran,
                  Affected => Model_Runner.Tools.Builtin.Text_Argument (Arguments, "scope", Found_Scope)
                              = "affected");
               if E.Is_Error (Ran) then
                  if E."=" (Ran.Code, E.Framework_Execution_Refused) then
                     Refuse (Tr.Policy);
                  else
                     Outcome.Answer := Tr.Failed;
                  end if;
               end if;
               Put (if E.Is_Ok (Ran) then To_String (Report)
                    else "error: the checks were not run: " & Refusal (Ran));
            end;
         end if;
      elsif File_Tool (Named)
        and then Pm.Path_Refusal (Root, Path, Writing => Writes (Named), Allowed => Grants) /= ""
      then
         --  Judged where it lands, against what the agent may: a link in
         --  a place it may write leads nowhere it may not.
         Refuse
           (case Pm.Path_Refused_As (Root, Path, Writing => Writes (Named), Allowed => Grants) is
              when Pm.Path_Outside       => Tr.Outside_Project,
              when Pm.Path_Harness_Owned => Tr.Harness_Owned,
              when others                => Tr.Not_Permitted);
         Put ("error: " & Pm.Path_Refusal (Root, Path, Writing => Writes (Named), Allowed => Grants));
      elsif File_Tool (Named) and then Self.Host /= null and then not Wk.Authority_Readable (Self.Host.all) then
         --  Not denied: not known. Said as that, nothing done.
         Refuse (Tr.Not_Permitted);
         Put ("error: what this project allows its work cannot be established now -- its task's record will"
              & " not read -- so nothing was done; finish with status: blocked and say so");
      elsif File_Tool (Named) and then not Writes (Named) and then not May (Reading => True) then
         Refuse (if Within_Project (Path) then Tr.Not_Permitted else Tr.Outside_Project);
         Put ("error: you may not read " & Path
              & (if Pm.Sandbox_Refuses (Path, False) then " (" & Pm.Sandbox_Source & " confines it)" else ""));
      elsif Writes (Named) and then Self.Host /= null and then Self.Host.Judged_By (Path) then
         --  The checks the work is judged by are not its to change: where
         --  one is wrong, it says so, and a person decides.
         Refuse (Tr.Not_Permitted);
         Put ("error: " & Path & " is one of the checks this task is judged by, and its work may not"
              & " change it. If the check is wrong, do not work around it: finish with status: blocked"
              & " and say in the summary what is wrong with it, for a person to decide.");
      elsif Writes (Named) and then not May (Reading => False) then
         Refuse (if Within_Project (Path) then Tr.Not_Permitted else Tr.Outside_Project);
         Put ("error: you may not write " & Path
              & (if Pm.Sandbox_Refuses (Path, True) then " (" & Pm.Sandbox_Source & " confines it)" else "")
              & (if Self.Host = null then "" else "; you may write " & Wk.Where_Writes (Self.Host.all)));
      else
         --  What it overwrites in the project is kept as it was first; a
         --  file whose copy could not be made is not written over.
         declare
            Kept : E.Error_Info := E.Success;
         begin
            if Writes (Named) and then Self.Host /= null then
               Wk.Keep_Before_Write (Self.Host.all, Path, Kept);
            end if;
            if E.Is_Error (Kept) then
               Outcome.Answer := Tr.Failed;
               Put ("error: " & Path & " was not written: a copy of it as it was could not be"
                    & " kept first, so the write could not be undone");
            else
               --  What a search shows held to what the agent may read,
               --  file by file, as each lands.
               if Self.Host /= null then
                  Model_Runner.Tools.Builtin.Hold_Reads (Root, Grants);
               end if;
               begin
                  Model_Runner.Tools.Builtin.Run
                    (Model_Runner.Tools.Builtin.Instance (Self), Named, Arguments, Result, Last,
                     Outcome, Status);
               exception
                  when others =>
                     Model_Runner.Tools.Builtin.Let_Reads_Go;
                     raise;
               end;
               Model_Runner.Tools.Builtin.Let_Reads_Go;
               --  How the work went, counted as it goes.
               if Named = "read_file"
                 and then Ada.Strings.Fixed.Index (Arguments, """first_line""") = 0
               then
                  Self.Whole_Reads := Self.Whole_Reads + 1;
               elsif Named in "read_range" | "read_file" then
                  Self.Part_Reads := Self.Part_Reads + 1;
               elsif Named in "search_file" | "search_code" | "find" then
                  Self.Searches := Self.Searches + 1;
               end if;
               --  A change said with what uses what was changed, so the
               --  agent knows what else to look at without asking.
               if Outcome.Changed and then Self.Host /= null and then E.Is_Ok (Status)
                 and then Last >= Result'First
               then
                  declare
                     Users : constant String :=
                       Model_Runner.Framework.Code_Queries.Users_Of_File
                         (Self.Host.Store_Of.all, Path, Root => Self.Base);
                     Was   : constant String := Result (Result'First .. Last);
                  begin
                     if Users /= "" then
                        Put (Was & ASCII.LF & "used by: " & Users);
                     end if;
                  end;
                  --  What the checks a decision holds every change to say
                  --  of it, with it: Mellum, told such a rule, still wrote
                  --  first and heard of it from run_checks a call later.
                  declare
                     Lessons : Unbounded_String;
                  begin
                     Wk.Lesson_Checks (Self.Host.all, Lessons);
                     if Length (Lessons) > 0 then
                        declare
                           --  The write's own answer whole, and as much of
                           --  what the checks said as the room leaves: the
                           --  end of their logs goes first.
                           Answer : constant String :=
                             (if Last >= Result'First then Result (Result'First .. Last) & ASCII.LF else "");
                           Said   : constant String := To_String (Lessons);
                           Room   : constant Natural := Result'Length - Natural'Min (Result'Length, Answer'Length);
                        begin
                           Put (Answer & Said (Said'First .. Said'First + Natural'Min (Said'Length, Room) - 1));
                        end;
                     end if;
                  end;
               end if;
            end if;
         end;
      end if;
   end Run_Call;

   --  The root's run, with children through Host or without them.
   procedure Work_On
     (Self        : Session_Agent;
      Prompt_Path : String;
      Project     : String;
      Host        : Host_Access;
      Answer      : out Ada.Strings.Unbounded.Unbounded_String;
      Status      : out Model_Runner.Errors.Error_Info)
   is
      Prompt : Unbounded_String;
      Tokens : Natural;
      Read   : Natural;
      Prompt_Read : Natural;
      Prompt_Reused : Natural;
      Prompt_Milliseconds : Natural;
      First_Cache_Event : Model_Runner.Generation.Prefix_Cache_Event;
      Last_Cache_Event : Model_Runner.Generation.Prefix_Cache_Event;
      --  The root's run, with its helpers': its record holds them apart.
      Whole  : Natural;
      Live   : L.Session_Access := Self.Session;
      Isolated_Session : Boolean := False;
      Opened : E.Error_Info;
   begin
      --  The task's context, read: a context that would not read is the
      --  work failing, not an agent sent off with nothing to go on.
      Read_Whole (Prompt_Path, Prompt, Status);
      if E.Is_Error (Status) then
         Answer := Null_Unbounded_String;
         return;
      end if;
      --  A work session is separate from the screen's conversation and is
      --  retained: exact prefix verification in Generation decides how much
      --  of an earlier task is still valid. It is opened only on first use.
      --  Failure to open it is reported: silently borrowing the screen's
      --  session would replace that conversation's committed prefix.
      if Self.Work_Session /= null then
         if L.State (Self.Work_Session.all) /= L.Closed
           and then L.State (Self.Work_Session.all) /= L.Ready
         then
            L.Close (Self.Work_Session.all);
         end if;
         if L.State (Self.Work_Session.all) = L.Closed then
            Open_Beside (Self, Self.Session.all, Self.Work_Session.all, Opened);
         else
            Opened := E.Success;
         end if;
         if E.Is_Ok (Opened) then
            Live := Self.Work_Session;
            Isolated_Session := True;
         else
            Answer := Null_Unbounded_String;
            Status := Opened;
            return;
         end if;
      end if;
      if not Isolated_Session then
         L.Reset (Self.Session.all);
      end if;
      Run_Loop (Self, To_String (Prompt), Host, (if Host = null then 0 else Host.Token_Budget), True,
                Answer, Tokens, Status, Read,
                Prompt_Read_Tokens => Prompt_Read,
                Prompt_Reused_Tokens => Prompt_Reused,
                Prompt_Milliseconds => Prompt_Milliseconds,
                First_Cache_Event => First_Cache_Event,
                Last_Cache_Event => Last_Cache_Event,
                Tree => Ada.Directories.Full_Name (Project), Spent_All => Whole,
                Live => Live,
                Draft_Live => (if Isolated_Session then Self.Work_Draft_Session else Self.Draft_Session));
      --  Stopped at Ctrl-C, however the model's run then ended -- a closed
      --  backend among them: interrupted, and the task set aside.
      if E.Is_Error (Status)
        and then (Model_Runner.Framework.Execution.Cancel_Requested
                  or else Model_Runner.Framework.Execution.Work_Withdrawn)
      then
         Status := E.Make (E.Generation_Cancelled);
      end if;
      if not Isolated_Session then
         L.Reset (Self.Session.all);
      end if;
      if Host /= null then
         Host.Spend
           (Tokens, Prompt_Tokens => Read,
            Prompt_Read_Tokens => Prompt_Read,
            Prompt_Reused_Tokens => Prompt_Reused,
            Prompt_Milliseconds => Prompt_Milliseconds,
            First_Cache_Event => First_Cache_Event,
            Last_Cache_Event => Last_Cache_Event);
      end if;
   exception
      when Failure : others =>
         if Isolated_Session then
            L.Close (Live.all);
         else
            L.Reset (Self.Session.all);
         end if;
         Answer := Null_Unbounded_String;
         Status := E.Unexpected (Failure, "work");
   end Work_On;

   -------------
   -- Profile --
   -------------

   --  How fast this session's model reads a prompt, as /work last
   --  measured it: kept beside the prompt cache, keyed by the model and the
   --  backend -- not the build, a rebuild reads no faster -- in tokens a
   --  second; 0 where none was measured.
   --  Named apart from the kept prompts beside it, which end in .kv.
   function Rate_File (Self : Session_Agent) return String is
      Kept : constant String :=
        Model_Runner.Platform.Cache_File
          ("prompt-rate|" & T.To_String (Self.Item.Model_Path) & "|"
           & Model_Runner.Backend.Backend_Kind'Image (Self.Item.Backend));
   begin
      return (if Kept'Length > 3 and then Kept (Kept'Last - 2 .. Kept'Last) = ".kv"
              then Kept (Kept'First .. Kept'Last - 3) & ".rate" else Kept);
   end Rate_File;

   function Read_Rate (Self : Session_Agent) return Natural is
      Path : constant String := Rate_File (Self);
   begin
      if Path = "" or else not Ada.Directories.Exists (Path) then
         return 0;
      end if;
      declare
         F : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Open (F, Ada.Text_IO.In_File, Path, Form => "shared=no");
         declare
            Text : constant String := Ada.Strings.Fixed.Trim (Ada.Text_IO.Get_Line (F), Ada.Strings.Both);
         begin
            Ada.Text_IO.Close (F);
            return (if Text'Length in 1 .. 9 and then (for all C of Text => C in '0' .. '9')
                    then Natural'Value (Text) else 0);
         end;
      end;
   exception
      when others =>
         return 0;
   end Read_Rate;

   procedure Keep_Rate (Self : Session_Agent; Tokens : Natural; Spent_Ns : Model_Runner.Clocks.Nanoseconds) is
      use type Model_Runner.Clocks.Nanoseconds;
      Path : constant String := Rate_File (Self);
   begin
      --  Enough read to say: a warm run's few short reads are mostly each
      --  batch's fixed cost (Inkling: 22 tok/s over 913, 28 over 6,948).
      if Path = "" or else Tokens < 1024 or else Spent_Ns = 0 then
         return;
      end if;
      declare
         Rate : constant Natural :=
           Natural (Long_Long_Integer (Tokens) * 1_000_000_000 / Long_Long_Integer (Spent_Ns));
         F : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (F, Ada.Text_IO.Out_File, Path, Form => "shared=no");
         Ada.Text_IO.Put (F, Ada.Strings.Fixed.Trim (Rate'Image, Ada.Strings.Both));
         Ada.Text_IO.Close (F);
      end;
   exception
      when others =>
         null;
   end Keep_Rate;

   --  The longest a brief may take to read -- a quarter of /work's 900
   --  seconds unasked -- and the pace assumed before one was measured.
   Brief_Seconds : constant := 225;
   Unmeasured_Rate : constant := 50;

   overriding function Profile
     (Self : Session_Agent) return Model_Runner.Framework.Context.Model_Profile
   is
      Path : constant String := T.To_String (Self.Item.Model_Path);
      --  The room a brief is planned in: the session's, but no more than
      --  the model reads in Brief_Seconds besides its answer and tools,
      --  at the pace its last work read at (Keep_Rate).
      --  Planned with Inkling's 1,048,576, a brief of 41,067 tokens took
      --  920 s to read, and the work's 900 s ran out before a word.
      Reserve  : constant Natural := Opt.Reply_Tokens (Self.Item.all, L.Capacity (Self.Session.all));
      Overhead : constant Natural := Model_Runner.Framework.Context.Estimate (Offered_Text (null)) + 64;
      Measured : constant Natural := Read_Rate (Self);
      Readable : constant Natural :=
        (if Measured > 0 then Measured else Unmeasured_Rate) * Brief_Seconds;
   begin
      return
        (Id             => To_Unbounded_String
                             (if Path = "" then "session"
                              else Ada.Directories.Simple_Name (Path)),
         Provider       => To_Unbounded_String ("model_runner"),
         Context_Limit  =>
           Positive'Max (1, Natural'Min (L.Capacity (Self.Session.all), Reserve + Overhead + Readable)),
         Output_Reserve => Opt.Reply_Tokens (Self.Item.all, L.Capacity (Self.Session.all)),
         Tool_Overhead  =>
           Model_Runner.Framework.Context.Estimate (Offered_Text (null)) + 64,
         Tools          => True,
         Structured     => True,
         Reasoning      => Model_Runner.Templates."=" (Self.Item.Thinking,
                                                   Model_Runner.Templates.Thinking_On),
         Streaming      => True,
         Parallel_Calls => False,
         Resource_Class => To_Unbounded_String ("local"),
         Profile_Reserve => 0,
         --  This session's model runs the work: its answer's room is kept.
         Session_Reserve => Opt.Reply_Tokens (Self.Item.all, L.Capacity (Self.Session.all)),
         Controls        => Model_Runner.Templates.Controls_Of (L.Template (Self.Prepared.all).all),
         Family          => To_Unbounded_String (L.Architecture_Name (L.Config (Self.Prepared.all).Kind)));
   end Profile;

   package Rs renames Model_Runner.Framework.Results;

   --  An issue's text with its own identifier where it says ID: it cannot
   --  hold that itself, as it is named by what it says.
   function With_Id (Id, Summary : String) return String is
      Said : constant String := "/result dismiss ";
      Mark : constant Natural := Ada.Strings.Fixed.Index (Summary, Said & "ID");
   begin
      return (if Mark = 0 then Summary
              else Summary (Summary'First .. Mark + Said'Length - 1) & Id
                   & With_Id (Id, Summary (Mark + Said'Length + 2 .. Summary'Last)));
   end With_Id;

   --  The requirements a task serves, one a line.
   function Task_Requirements (Store : S.Store; Task_Id : String) return Names.Vector is
      Defined : R.Item;
      Read    : E.Error_Info;
   begin
      Tk.Definition (Store, Task_Id, Defined, Read);
      return (if E.Is_Error (Read) then Names.Empty_Vector
              else Model_Runner.Framework.Lines_Of (R.Get (Defined, "requirements")));
   end Task_Requirements;

   --  An issue as it reads now: one that a document marks an entry done
   --  names the entry made of it and the task to complete, as they stand.
   function Issue_Said (Store : S.Store; Id, Summary : String) return String is
      Generic_Step : constant String :=
        "once it is accepted, /task complete takes the task derived for it as done";
      At_Step : constant Natural := Ada.Strings.Fixed.Index (Summary, Generic_Step);
   begin
      if At_Step = 0 then
         return With_Id (Id, Summary);
      end if;
      declare
         Issue : Model_Runner.Framework.Results.Result;
         Got   : E.Error_Info;
      begin
         Model_Runner.Framework.Results.Read (Store, Id, Issue, Got, With_Payload => False);
         if E.Is_Error (Got) or else Length (Issue.Provenance) < 6
           or else Slice (Issue.Provenance, Length (Issue.Provenance) - 4, Length (Issue.Provenance)) /= "#done"
         then
            return With_Id (Id, Summary);
         end if;
         declare
            Where : constant String := Slice (Issue.Provenance, 1, Length (Issue.Provenance) - 5);
            Hash  : constant Natural := Ada.Strings.Fixed.Index (Where, "#", Ada.Strings.Backward);
            --  Made from its place; or, made under its own identifier --
            --  accepted at once -- by that identifier.
            Req  : constant String :=
              (if Nt.Find_By_Provenance (Store, Nt.Requirement, Where) /= ""
               then Nt.Find_By_Provenance (Store, Nt.Requirement, Where)
               elsif Hash > 0 and then Hash < Where'Last
                 and then Nt.State_Of (Store, Nt.Requirement, Where (Hash + 1 .. Where'Last)) /= ""
               then Where (Hash + 1 .. Where'Last)
               else "");
            Open : Unbounded_String;
         begin
            if Req = "" then
               return With_Id (Id, Summary);
            end if;
            for Task_Id of Tk.List (Store) loop
               if Open = Null_Unbounded_String and then Task_Requirements (Store, Task_Id).Contains (Req)
                 and then Tk.State_Of (Store, Task_Id) not in "complete" | "cancelled" | "rejected"
               then
                  Open := To_Unbounded_String (Task_Id);
               end if;
            end loop;
            declare
               --  Named by its own identifier already: not said again.
               Is_Said : constant String :=
                 (if Ada.Strings.Fixed.Index (Summary, Req & " is marked") > 0 then ""
                  else "it is " & Req);
            begin
               return With_Id
                 (Id, Summary (Summary'First .. At_Step - 1)
                      & (if Open /= Null_Unbounded_String
                         then (if Is_Said = "" then "" else Is_Said & ", and ")
                              & "/task complete " & To_String (Open) & " takes it as done"
                         elsif Nt.State_Of (Store, Nt.Requirement, Req) = Nt.First_State (Nt.Requirement)
                         then (if Is_Said = "" then "" else Is_Said & ": ")
                              & "once /req accept " & Req & " derives its task, /task complete takes that as done"
                         else (if Is_Said = "" then "" else Is_Said & ", and ")
                              & "/task complete takes the task derived for it as done")
                      & Summary (At_Step + Generic_Step'Length .. Summary'Last));
            end;
         end;
      end;
   end Issue_Said;

   --  What a person dismissed: result dismiss ID.

   function Dismissed_List (Store : S.Store) return Names.Vector is
      Kept : constant String :=
        Hostkit.Fs.Join (Hostkit.Fs.Join (S.Root (Store), "runtime"), "dismissed");
      Result : Names.Vector;
      File   : Ada.Text_IO.File_Type;
   begin
      if Ada.Directories.Exists (Kept) then
         Ada.Text_IO.Open (File, Ada.Text_IO.In_File, Kept, Form => "shared=no");
         while not Ada.Text_IO.End_Of_File (File) loop
            Result.Append (Ada.Text_IO.Get_Line (File));
         end loop;
         Ada.Text_IO.Close (File);
      end if;
      return Result;
   end Dismissed_List;

   --  The task an issue came from: named in it, or the task of the
   --  invocation it names.
   function Task_Of_Issue
     (Store : S.Store;
      One   : Model_Runner.Framework.Results.Result) return String
   is
      Text : constant String := To_String (One.Summary) & " " & To_String (One.Provenance);
      At_Task : constant Natural := Ada.Strings.Fixed.Index (Text, "TASK-");
      At_Inv  : constant Natural := Ada.Strings.Fixed.Index (Text, "INV-");
   begin
      if At_Task > 0 then
         declare
            Stop : Natural := At_Task + 5;
         begin
            while Stop <= Text'Last and then Text (Stop) in 'A' .. 'Z' | '0' .. '9' | '-' | '_' loop
               Stop := Stop + 1;
            end loop;
            return Text (At_Task .. Stop - 1);
         end;
      elsif At_Inv > 0 and then At_Inv + 9 <= Text'Last then
         declare
            Held : R.Item;
            Got  : E.Error_Info;
         begin
            S.Read (Store, Model_Runner.Framework.Invocations_Area, Text (At_Inv .. At_Inv + 9), Held, Got);
            if E.Is_Ok (Got) and then R.Get (Held, "task") /= "" then
               return R.Get (Held, "task");
            end if;
         end;
      end if;
      --  Else the task of the agent that made it.
      if Ada.Strings.Fixed.Index (To_String (One.Producer), "AG-") = 1 then
         declare
            Held : R.Item;
            Got  : E.Error_Info;
         begin
            S.Read (Store, Model_Runner.Framework.Runtime_Area, "agent." & To_String (One.Producer), Held, Got);
            return (if E.Is_Ok (Got) then R.Get (Held, "task") else "");
         end;
      end if;
      return "";
   end Task_Of_Issue;

   --  Whether an issue has been acted on, or no longer holds: not listed.
   function Acted_On (Store : S.Store; Issue_Id, Summary : String) return Boolean is
      Colon : constant Natural := Ada.Strings.Fixed.Index (Summary, ": ");
      Named : constant String :=
        (if Colon > Summary'First then Summary (Summary'First .. Colon - 1) else "");
      Kind  : constant Nt.Intent_Kind :=
        (if Ada.Strings.Fixed.Index (Named, "DEC-") = Named'First then Nt.Decision
         elsif Ada.Strings.Fixed.Index (Named, "SPEC-") = Named'First then Nt.Specification
         else Nt.Requirement);
      --  An issue bootstrap raised about a line of a document
      --  -- an entry it still names, criteria before any
      --  requirement -- which the document no longer holds.
      function Document_Dropped return Boolean is
         Issue : Rs.Result;
         Got   : E.Error_Info;
      begin
         Rs.Read (Store, Issue_Id, Issue, Got);
         if E.Is_Error (Got) or else To_String (Issue.Producer) /= "bootstrap"
           or else Ada.Strings.Unbounded.Index (Issue.Provenance, "#") = 0
           or else (Ada.Strings.Fixed.Index (Summary, " still says ") = 0
                    and then Ada.Strings.Fixed.Index (Summary, ", which the project already has") = 0
                    --  A line that stated nothing, reworded or gone since.
                    and then Ada.Strings.Fixed.Index (Summary, "states no SHALL, MUST or SHOULD") = 0
                    and then Ada.Strings.Fixed.Index (Summary, " is marked done in ") = 0
                    and then Summary /= "acceptance criteria before any requirement")
         then
            return False;
         end if;
         declare
            Mark   : constant Natural := Ada.Strings.Unbounded.Index (Issue.Provenance, "#");
            Path   : constant String := Slice (Issue.Provenance, 1, Mark - 1);
            --  What it says: its identifier, or its words' first line --
            --  a SHALL line has no identifier of its own.
            Words  : constant Names.Vector :=
              Model_Runner.Framework.Lines_Of (To_String (Issue.Payload));
            Said   : constant String :=
              (if Words.Is_Empty then ""
               else Ada.Strings.Fixed.Trim (Words.First_Element, Ada.Strings.Both));
            --  A done mark kept under the document's own label: that label,
            --  which its line keeps however a table sets it out.
            Done_Label : constant String :=
              (if Ada.Strings.Fixed.Index (Summary, " is marked done in ") > 0
                 and then Length (Issue.Provenance) > Mark + 5
                 and then Slice (Issue.Provenance, Length (Issue.Provenance) - 4, Length (Issue.Provenance)) = "#done"
               then Slice (Issue.Provenance, Mark + 1, Length (Issue.Provenance) - 5) else "");
            Needle : constant String :=
              (if Ada.Strings.Fixed.Index (Summary, " still says ") > 0
                  or else Ada.Strings.Fixed.Index (Summary, ", which the project already has") > 0
               then Slice (Issue.Provenance, Mark + 1, Length (Issue.Provenance))
               elsif Done_Label /= "" and then Ada.Strings.Fixed.Index (Done_Label, "-") > 0
               then Done_Label
               else Said);
            By_Id  : constant Boolean :=
              (for some Prefix of Names.Vector'(["REQ-", "DEC-", "SPEC-"]) =>
                 Ada.Strings.Fixed.Index (Needle, Prefix) = Needle'First);
            Whole  : constant String :=
              Hostkit.Fs.Join (Ada.Directories.Containing_Directory (S.Root (Store)), Path);
            File   : Ada.Text_IO.File_Type;
            Found  : Boolean := False;
            --  Criteria after a requirement are its own now.
            Stated : Boolean := False;
            Before : constant Boolean :=
              Summary = "acceptance criteria before any requirement";
         begin
            if Needle = "" then
               return False;
            elsif not Ada.Directories.Exists (Whole) then
               return True;
            end if;
            Ada.Text_IO.Open (File, Ada.Text_IO.In_File, Whole, Form => "shared=no");
            while not Found and then not Ada.Text_IO.End_Of_File (File) loop
               declare
                  Line : constant String := Ada.Text_IO.Get_Line (File);
               begin
                  --  An entry the document names by its identifier is said
                  --  while the identifier is; one it gives by a line alone,
                  --  while that line is.
                  Found := (Ada.Strings.Fixed.Index (Line, Needle) > 0
                            or else (not Before and then Said /= "" and then not By_Id
                                     and then Ada.Strings.Fixed.Index (Line, Said) > 0))
                    and then not (Before and then Stated);
                  Stated := Stated or else Ada.Strings.Fixed.Index (Line, "REQ-") > 0;
               end;
            end loop;
            Ada.Text_IO.Close (File);
            return not Found;
         exception
            when others =>
               if Ada.Text_IO.Is_Open (File) then
                  Ada.Text_IO.Close (File);
               end if;
               return False;
         end;
      end Document_Dropped;
      --  An issue whose own next step retires entries -- /req obsolete
      --  REQ-001 REQ-003, /decision supersede DEC-001 DEC-002 -- once each
      --  it names is retired: done as it said.
      function Step_Taken return Boolean is
         Any : Boolean := False;
      begin
         for Register in Nt.Intent_Kind loop
            for Verb of Names.Vector'(["obsolete", "supersede", "reject"]) loop
               declare
                  Word  : constant String :=
                    (case Register is
                       when Nt.Requirement   => "/req ",
                       when Nt.Specification => "/spec ",
                       when Nt.Decision      => "/decision ") & Verb & " ";
                  At_Step : constant Natural := Ada.Strings.Fixed.Index (Summary, Word);
               begin
                  if At_Step > 0 then
                     declare
                        Start : Natural := At_Step + Word'Length;
                        Stop  : Natural;
                     begin
                        loop
                           Stop := Start;
                           while Stop <= Summary'Last and then Summary (Stop) in 'A' .. 'Z' | '0' .. '9' | '-' | '_'
                           loop
                              Stop := Stop + 1;
                           end loop;
                           exit when Stop = Start
                             or else Ada.Strings.Fixed.Index (Summary (Start .. Stop - 1), "-") = 0;
                           --  supersede OLD NEW: only the old is retired.
                           if Verb /= "supersede" or else not Any then
                              if Nt.State_Of (Store, Register, Summary (Start .. Stop - 1))
                                 not in "obsolete" | "superseded" | "rejected"
                              then
                                 return False;
                              end if;
                              Any := True;
                           end if;
                           exit when Verb = "supersede" or else Stop > Summary'Last or else Summary (Stop) /= ' ';
                           Start := Stop + 1;
                        end loop;
                     end;
                  end if;
               end;
            end loop;
         end loop;
         return Any;
      end Step_Taken;
      --  An entry its document marks done, once the tasks serving it are
      --  complete: taken as done, as the issue said.
      function Done_Taken return Boolean is
         Issue : Rs.Result;
         Got   : E.Error_Info;
      begin
         if Ada.Strings.Fixed.Index (Summary, " is marked done in ") = 0
           and then Ada.Strings.Fixed.Index (Summary, " is ticked as done in ") = 0
           and then Ada.Strings.Fixed.Index (Summary, " is marked ") = 0
         then
            return False;
         end if;
         Rs.Read (Store, Issue_Id, Issue, Got, With_Payload => False);
         if E.Is_Error (Got) or else Length (Issue.Provenance) < 6
           or else Slice (Issue.Provenance, Length (Issue.Provenance) - 4, Length (Issue.Provenance)) /= "#done"
         then
            return False;
         end if;
         declare
            Entry_Of : constant String := Slice (Issue.Provenance, 1, Length (Issue.Provenance) - 5);
            Req      : constant String := Nt.Find_By_Provenance (Store, Nt.Requirement, Entry_Of);
            Serving  : Natural := 0;
         begin
            if Req = "" then
               return False;
            end if;
            for Task_Id of Tk.List (Store) loop
               if Task_Requirements (Store, Task_Id).Contains (Req) then
                  if Tk.State_Of (Store, Task_Id) /= Tk.Complete then
                     return False;
                  end if;
                  Serving := Serving + 1;
               end if;
            end loop;
            return Serving > 0;
         end;
      end Done_Taken;
   begin
      if Ada.Strings.Fixed.Index (Summary, "output of ") = Summary'First then
         return True;
      elsif Step_Taken or else Done_Taken then
         return True;
      end if;
      --  A record bootstrap did not propose, for what it says of itself:
      --  done with once the record is gone, or an entry made of it says it.
      if Ada.Strings.Fixed.Index (Summary, ", so it is not proposed: ") > 0 then
         declare
            Issue : Rs.Result;
            Got   : E.Error_Info;
         begin
            Rs.Read (Store, Issue_Id, Issue, Got);
            if E.Is_Ok (Got) and then Ada.Strings.Unbounded.Index (Issue.Provenance, "#") > 0 then
               declare
                  Whole : constant String := To_String (Issue.Provenance);
                  Mark  : constant Natural := Ada.Strings.Fixed.Index (Whole, "#");
                  Path  : constant String := Whole (Whole'First .. Mark - 1);
                  Entry_Of : constant String :=
                    (if Whole'Length > 8 and then Whole (Whole'Last - 7 .. Whole'Last) = "#retired"
                     then Whole (Whole'First .. Whole'Last - 8) else Whole);
               begin
                  if not Ada.Directories.Exists
                           (Hostkit.Fs.Join (Ada.Directories.Containing_Directory (S.Root (Store)), Path))
                    or else (for some Kind in Nt.Requirement .. Nt.Decision =>
                               Nt.Find_By_Provenance (Store, Kind, Entry_Of) /= "")
                  then
                     return True;
                  end if;
               end;
            end if;
         end;
      end if;
      --  A call's failure, or what an agent reported, on work since done:
      --  the work that followed dealt with it -- and one of an attempt a
      --  later attempt of the same task came after: that one says it now.
      declare
         Space : constant Natural := Ada.Strings.Fixed.Index (Summary, " ");
         Call  : constant String :=
           (if Space > Summary'First then Summary (Summary'First .. Space - 1) else "");
         Held  : R.Item;
         Got   : E.Error_Info;
      begin
         if Ada.Strings.Fixed.Index (Call, "INV-") = Call'First
           and then Ada.Strings.Fixed.Index (Summary, " failed: ") = Space
         then
            S.Read (Store, Model_Runner.Framework.Invocations_Area, Call, Held, Got);
            if E.Is_Ok (Got) and then R.Get (Held, "task") /= ""
              and then Tk.State_Of (Store, R.Get (Held, "task")) = "complete"
            then
               return True;
            end if;
            if E.Is_Ok (Got) and then R.Get (Held, "task") /= "" then
               for Other of S.Names (Store, Model_Runner.Framework.Invocations_Area) loop
                  declare
                     Later : R.Item;
                     Read  : E.Error_Info;
                  begin
                     if Other > Call then
                        S.Read (Store, Model_Runner.Framework.Invocations_Area, Other, Later, Read);
                        if E.Is_Ok (Read) and then R.Get (Later, "task") = R.Get (Held, "task")
                          and then R.Get (Later, "parent") = ""
                        then
                           return True;
                        end if;
                     end if;
                  end;
               end loop;
            end if;
         end if;
      end;
      if Document_Dropped then
         return True;
      end if;
      --  A labelled line that stated nothing, made an entry since: what it
      --  said is a requirement now.
      declare
         Issue : Rs.Result;
         Got   : E.Error_Info;
      begin
         Rs.Read (Store, Issue_Id, Issue, Got, With_Payload => False);
         if E.Is_Ok (Got) and then Length (Issue.Provenance) > 9
           and then Slice (Issue.Provenance, Length (Issue.Provenance) - 8, Length (Issue.Provenance)) = "#unstated"
           and then Nt.Find_By_Provenance
                      (Store, Nt.Requirement, Slice (Issue.Provenance, 1, Length (Issue.Provenance) - 9)) /= ""
         then
            return True;
         end if;
      end;
      --  A document's words a register did not hold, which it
      --  now does.
      declare
         Mark : constant Natural := Ada.Strings.Fixed.Index (Summary, " now says what ");
      begin
         if Mark > 0 then
            declare
               Rest  : constant String := Summary (Mark + 15 .. Summary'Last);
               Space : constant Natural := Ada.Strings.Fixed.Index (Rest, " ");
               Entry_Id : constant String :=
                 (if Space = 0 then Rest else Rest (Rest'First .. Space - 1));
               Of_Kind : constant Nt.Intent_Kind :=
                 (if Ada.Strings.Fixed.Index (Entry_Id, "DEC-") = Entry_Id'First then Nt.Decision
                  elsif Ada.Strings.Fixed.Index (Entry_Id, "SPEC-") = Entry_Id'First
                  then Nt.Specification
                  else Nt.Requirement);
               Held   : Nt.Entity;
               Got    : E.Error_Info;
               Issue  : Rs.Result;

               --  A later issue says what the document says now:
               --  this one is behind it.
               function Overtaken return Boolean is
               begin
                  for Other_Name of S.Names (Store, Model_Runner.Framework.Results_Area)
                  loop
                     declare
                        Other_Id : constant String :=
                          (if Other_Name'Length > 4
                             and then Other_Name (Other_Name'Last - 3 .. Other_Name'Last)
                                      = ".rec"
                           then Other_Name (Other_Name'First .. Other_Name'Last - 4)
                           else Other_Name);
                        Other : Rs.Result;
                        Read  : E.Error_Info;
                     begin
                        if Other_Id /= Issue_Id then
                           Rs.Read (Store, Other_Id, Other, Read, With_Payload => False);
                           if E.Is_Ok (Read)
                             and then Ada.Strings.Fixed.Index
                                        (To_String (Other.Summary),
                                         " now says what " & Entry_Id & " ") > 0
                             and then Other.Created_At > Issue.Created_At
                           then
                              return True;
                           end if;
                        end if;
                     end;
                  end loop;
                  return False;
               end Overtaken;
            begin
               Nt.Read (Store, Of_Kind, Entry_Id, Held, Got);
               Rs.Read (Store, Issue_Id, Issue, Got);
               if E.Is_Ok (Got) and then Overtaken then
                  return True;
               end if;
               return E.Is_Ok (Got)
                 and then (To_String (Held.State) in "obsolete" | "superseded" | "rejected"
                           or else Names."="
                                     (Model_Runner.Framework.Lines_Of (To_String (Held.Text)),
                                      Model_Runner.Framework.Lines_Of
                                        (To_String (Issue.Payload))));
            end;
         end if;
      end;
      return Named /= "" and then Ada.Strings.Fixed.Index (Named, " ") = 0
        and then Nt.State_Of (Store, Kind, Named)
                   in "rejected" | "obsolete" | "superseded";
   end Acted_On;

   --  Words as said, whatever their case and closing stop: two
   --  instructions that differ only so say the same.
   function Plain_Words (Text : String) return String is
      Lower : constant String := Ada.Characters.Handling.To_Lower (Ada.Strings.Fixed.Trim (Text, Ada.Strings.Both));
      Stop  : Natural := Lower'Last;
   begin
      while Stop >= Lower'First and then Lower (Stop) in '.' | '!' | ';' | ' ' loop
         Stop := Stop - 1;
      end loop;
      return Lower (Lower'First .. Stop);
   end Plain_Words;

   -------------------
   -- Started_Below --
   -------------------

   function Started_Below return String is (To_String (Below_Top));

   --  The directory the session was started in, as it was before any move.
   Started_In : Unbounded_String;

   --  A home directory named as a shell names it: ~ and ~/x are under
   --  HOME, not a directory called ~.
   function Home_Expanded (Given : String) return String is
   begin
      if Given'Length >= 1 and then Given (Given'First) = '~'
        and then (Given'Length = 1 or else Given (Given'First + 1) = '/')
        and then Ada.Environment_Variables.Exists ("HOME")
      then
         return Ada.Environment_Variables.Value ("HOME") & Given (Given'First + 1 .. Given'Last);
      end if;
      return Given;
   end Home_Expanded;

   function From_Session_Start (Path : String) return String is
   begin
      if Path /= "" and then Path (Path'First) = '~' then
         return Home_Expanded (Path);
      elsif Path = "" or else Hostkit.Path_Text.Root_Length (Path) > 0 or else Started_In = Null_Unbounded_String
        or else To_String (Started_In) = Ada.Directories.Current_Directory
      then
         return Path;
      end if;
      declare
         From_Start : constant String := Hostkit.Fs.Join (To_String (Started_In), Path);
      begin
         --  A path Tab offered from the project's top -- what is not below
         --  where the session started -- is read from there, as offered.
         if not Ada.Directories.Exists (From_Start) and then Ada.Directories.Exists (Path) then
            return Path;
         end if;
         return From_Start;
      end;
   exception
      when others =>
         return Path;
   end From_Session_Start;

   -----------------
   -- Open_Issues --
   -----------------

   function Open_Issues (Store : S.Store) return Names.Vector is
      package Rs renames Model_Runner.Framework.Results;
      package Tk renames Model_Runner.Framework.Tasks;
      Dismissed : constant Names.Vector := Dismissed_List (Store);
      Result    : Names.Vector;
   begin
      for Name of S.Names (Store, Model_Runner.Framework.Results_Area) loop
         declare
            Result_Id : constant String :=
              (if Name'Length > 4 and then Name (Name'Last - 3 .. Name'Last) = ".rec"
               then Name (Name'First .. Name'Last - 4) else Name);
            One       : Rs.Result;
            Got       : E.Error_Info;
         begin
            Rs.Read (Store, Result_Id, One, Got);
            if E.Is_Ok (Got) and then Rs."=" (One.Kind, Rs.Diagnostic)
              and then not Dismissed.Contains (Result_Id)
              and then not Acted_On (Store, Result_Id, To_String (One.Summary))
              and then not (Task_Of_Issue (Store, One) /= ""
                            and then Tk.State_Of (Store, Task_Of_Issue (Store, One))
                                       in "accepted" | "running" | "verification" | "complete"
                                        | "cancelled" | "rejected")
            then
               Result.Append (Result_Id);
            end if;
         end;
      end loop;
      return Result;
   end Open_Issues;

   ----------------------
   -- Dismissed_Issues --
   ----------------------

   function Dismissed_Issues (Store : S.Store) return Names.Vector is (Dismissed_List (Store));

   ---------
   -- Run --
   ---------

   overriding procedure Run
     (Self        : Session_Agent;
      Prompt_Path : String;
      Project     : String;
      Answer      : out Ada.Strings.Unbounded.Unbounded_String;
      Status      : out Model_Runner.Errors.Error_Info) is
   begin
      Work_On (Self, Prompt_Path, Project, null, Answer, Status);
   end Run;

   -------------------
   -- Run_Parenting --
   -------------------

   overriding procedure Run_Parenting
     (Self        : Session_Agent;
      Prompt_Path : String;
      Project     : String;
      Children    : in out Model_Runner.Framework.Work.Child_Host'Class;
      Answer      : out Ada.Strings.Unbounded.Unbounded_String;
      Status      : out Model_Runner.Errors.Error_Info) is
   begin
      Work_On (Self, Prompt_Path, Project, Children'Unchecked_Access, Answer, Status);
   end Run_Parenting;

   ------------------
   -- Recover_Here --
   ------------------

   procedure Recover_Here
     (Screen        : in out Model_Runner.Presentation.Console;
      Session_Start : Boolean := False)
   is
      Store  : S.Store;
      Report : S.Recovery_Report;
      Status : E.Error_Info;
      Said   : Names.Vector;
   begin
      if Session_Start or else Started_In = Null_Unbounded_String then
         Started_In := To_Unbounded_String (Ada.Directories.Current_Directory);
      end if;
      --  Started below a project's top, as git is: the project above is the
      --  one worked on, and the session moves there -- not a second one
      --  started inside it.
      if not S.Is_Initialized (Here) then
         --  Started where no project is: whatever an earlier start below a
         --  top left is not where this one was started.
         Below_Top_Kept := Null_Unbounded_String;
         declare
            Above : Unbounded_String :=
              To_Unbounded_String (Ada.Directories.Current_Directory);
            --  No higher than MODEL_RUNNER_CEILING, where it names a folder,
            --  as git goes no higher than GIT_CEILING_DIRECTORIES: the test
            --  suite runs in a checkout whose top may be a project, and its
            --  sessions moved there and lost their own files.
            Ceiling_Named : constant String :=
              Ada.Environment_Variables.Value ("MODEL_RUNNER_CEILING", "");
            Ceiling : constant String :=
              (if Ceiling_Named = "" then "" else Ada.Directories.Full_Name (Ceiling_Named));
         begin
            loop
               exit when Ceiling /= "" and then To_String (Above) = Ceiling;
               declare
                  Parent : constant String :=
                    Ada.Directories.Containing_Directory (To_String (Above));
               begin
                  exit when Parent = To_String (Above) or else Parent = "";
                  Above := To_Unbounded_String (Parent);
                  if S.Is_Initialized (Parent) then
                     declare
                        Started : constant String := Ada.Directories.Current_Directory;
                     begin
                        --  Its separator skipped, where the top has none
                        --  at its end -- / has.
                        declare
                           Skip : constant Natural :=
                             (if Hostkit.Path_Text.Is_Separator_In (Parent, Parent (Parent'Last)) then 0 else 1);
                        begin
                           if Started'Length > Parent'Length + Skip then
                              Below_Top_Kept := To_Unbounded_String
                                (Started (Started'First + Parent'Length + Skip .. Started'Last));
                           end if;
                        end;
                     end;
                     Ada.Directories.Set_Directory (Parent);
                     Moved_To := To_Unbounded_String (Ada.Directories.Current_Directory);
                     Pres.Put_Note (Screen, "cli.project.found_above", [Loc.Named ("path", Parent)]);
                     exit;
                  end if;
               end;
            end loop;
         exception
            when others =>
               null;
         end;
      end if;
      if not S.Is_Initialized (Here) then
         return;
      end if;
      S.Open (Store, Here, Report, Status);
      if E.Is_Ok (Status) then
         Model_Runner.Framework.Work.Recover_On_Opening (Store, Report, Said, Status);
      elsif E."=" (Status.Code, E.Framework_Locked) then
         --  Another run holds it: nothing of this session stops, and what
         --  only looks reads it meanwhile.
         S.Open_To_Read (Store, Here, Status);
         if E.Is_Ok (Status) then
            Pres.Put_Note (Screen, "cli.project.held_at_open");
         end if;
      end if;
      if E.Is_Error (Status) then
         Pres.Report (Screen, Status);
      end if;
      for Line of Said loop
         Pres.Put_Note (Screen, "cli.project.recovered", [Loc.Named ("detail", Line)]);
      end loop;

      --  The project worked on, in a line: what is ready and what waits.
      if E.Is_Ok (Status) then
         declare
            Ready_Count : Natural := 0;
         begin
            for Id of Tk.List (Store, "accepted") loop
               if Tk.Ready (Store, Id).Ready then
                  Ready_Count := Ready_Count + 1;
               end if;
            end loop;
            Pres.Put_Note (Screen, "cli.project.opening_line",
                           [Loc.Named ("name", S.Project_Name (Store)),
                            Loc.Named ("count", Image (Ready_Count)),
                            Loc.Named ("total", Image (Natural (Tk.List (Store, "candidate").Length)
                                                       + Natural (Model_Runner.CLI.Intents.Pending (Store).Length)))]);
         end;
      end if;

      --  Work finished and waiting on a person to be taken in: said as the
      --  session opens, not left for /state to find.
      if E.Is_Ok (Status) then
         declare
            Waiting : Unbounded_String;
            Count   : Natural := 0;
         begin
            for Id of Tk.List (Store, "verification") loop
               if Model_Runner.Framework.Workspaces.Active_For (Store, Id) /= "" then
                  Count := Count + 1;
                  Append (Waiting, (if Waiting = Null_Unbounded_String then "" else ", ")
                                   & "/task integrate " & Id);
               end if;
            end loop;
            if Count > 0 then
               Pres.Put_Note (Screen, "cli.project.opening_waiting",
                              [Loc.Named ("count", Image (Count)),
                               Loc.Named ("detail", To_String (Waiting))]);
            end if;
         end;
         --  Tasks set aside, and why in a word each: said as the session
         --  opens, with where the rest is.
         declare
            Stuck : Unbounded_String;
            Count : Natural := 0;

            procedure Take (State_Name : String) is
            begin
               for Id of Tk.List (Store, State_Name) loop
                  --  A parent waiting for its parts is not set aside: it
                  --  goes on once they are done.
                  if State_Name = "blocked"
                    and then (for some Part of Tk.Children (Store, Id) =>
                                Tk.State_Of (Store, Part) not in "complete" | "cancelled" | "rejected")
                  then
                     goto Next_Task;
                  end if;
                  Count := Count + 1;
                  if Count <= 5 then
                     Append (Stuck, (if Stuck = Null_Unbounded_String then "" else ", ")
                                    & Id & " " & State_Name);
                  end if;
                  <<Next_Task>>
               end loop;
            end Take;
         begin
            Take ("blocked");
            Take ("failed");
            if Count > 0 then
               Pres.Put_Note (Screen, "cli.project.opening_stuck",
                              [Loc.Named ("count", Image (Count)),
                               Loc.Named ("detail", To_String (Stuck) & (if Count > 5 then ", ..." else ""))]);
            end if;
         end;
      end if;
      S.Close (Store);
      --  Its graph read meanwhile, for the first question that needs it.
      Model_Runner.Framework.Repository.Warm_Up
        (Here, Model_Runner.Framework.Retrieval.Warm_Index'Access);
   end Recover_Here;

   ------------------------
   -- Is_Project_Command --
   ------------------------

   function Is_Project_Command (Word : String) return Boolean
   is (for some Known of Commands => Known.Name.all = Word);

   function Command_Names return String is
      Result : Unbounded_String := To_Unbounded_String (" ");
   begin
      for Known of Commands loop
         Append (Result, Known.Name.all & " ");
      end loop;
      return To_String (Result);
   end Command_Names;

   function Runs_Model (Word : String) return Boolean
   is (for some Known of Commands => Known.Name.all = Word and then Known.Route = Work_Route);

   function Runs_Mid_Message (Word : String) return Boolean
   is (for some Known of Commands => Known.Name.all = Word and then Known.Mid_Message);

   ----------------------
   -- Project_Revision --
   ----------------------

   --  The project a caller's revision belongs to. Project_Revision starts
   --  a new observation at the current directory; Changes_Since reads the
   --  revision without changing that association. Keeping the two apart
   --  matters when a process has visited another project earlier.
   Seen_In : Unbounded_String;

   function Current_Project_Revision return Natural is
      Store  : S.Store;
      Opened : E.Error_Info;
   begin
      if not Ada.Directories.Exists (Here & "/.model_runner") then
         return 0;
      end if;
      S.Open_To_Read (Store, Here, Opened);
      if E.Is_Error (Opened) then
         return 0;
      end if;
      return Revision : constant Natural := Model_Runner.Framework.Events.Revision (Store) do
         S.Close (Store);
      end return;
   exception
      when others =>
         return 0;
   end Current_Project_Revision;

   function Project_Revision return Natural is
   begin
      Seen_In := To_Unbounded_String (Ada.Directories.Current_Directory);
      return Current_Project_Revision;
   end Project_Revision;

   -------------------
   -- Changes_Since --
   -------------------

   function Changes_Since (Seen : in out Natural) return String is
      package Ev renames Model_Runner.Framework.Events;
      Now    : constant Natural := Current_Project_Revision;
      Store  : S.Store;
      Opened : E.Error_Info;
      Said   : Unbounded_String;
      Shown  : Natural := 0;
      Most   : constant := 8;
      Told_To : Natural := 0;
   begin
      --  Another project than the one seen -- the session moved to it --
      --  is told of from now on, not from the other's revision.
      if Seen_In = Null_Unbounded_String then
         Seen_In := To_Unbounded_String (Ada.Directories.Current_Directory);
      elsif Seen_In /= To_Unbounded_String (Ada.Directories.Current_Directory) then
         Seen_In := To_Unbounded_String (Ada.Directories.Current_Directory);
         Seen := Now;
         return "";
      end if;
      --  Behind what was seen: what it has is from now on.
      if Now <= Seen then
         Seen := Now;
         return "";
      end if;
      S.Open_To_Read (Store, Here, Opened);
      if E.Is_Ok (Opened) then
         declare
            Since : constant Ev.Event_List := Ev.Since (Store, Seen);
            Count : constant Natural := Ev.Length (Since);
         begin
            for Index in Natural'Max (1, Count - Most + 1) .. Count loop
               declare
                  One : constant Ev.Event := Ev.Element (Since, Index);
               begin
                  Append (Said, "- " & To_String (One.Kind_Word) & " " & To_String (One.Subject)
                          & (if Length (One.Detail) = 0 then "" else ": " & To_String (One.Detail))
                          & ASCII.LF);
                  Shown := Shown + 1;
                  --  Told up to the last event told, read after Now was:
                  --  not told again next turn.
                  Told_To := Natural'Max (Told_To, One.Sequence);
               end;
            end loop;
            if Count > Shown then
               Said := To_Unbounded_String ("- (" & Image (Count - Shown) & " earlier)" & ASCII.LF) & Said;
            end if;
         end;
         S.Close (Store);
      end if;
      Seen := Natural'Max (Now, Told_To);
      return (if Said = Null_Unbounded_String then ""
              else "(note from the harness, not the user: the project's state changed since your last"
                   & " turn -- what was said before about it may be out of date; the project is"
                   & " authoritative, /state shows it)" & ASCII.LF & To_String (Said) & ASCII.LF);
   exception
      when others =>
         Seen := Now;
         return "";
   end Changes_Since;

   --  A command's route, or No_Route for a word that is none.
   function Route_Of (Word : String) return Command_Route is
   begin
      for Known of Commands loop
         if Known.Name.all = Word then
            return Known.Route;
         end if;
      end loop;
      return No_Route;
   end Route_Of;

   ----------
   -- Help --
   ----------

   procedure Help (Screen : in out Model_Runner.Presentation.Console; All_Of_Them : Boolean := False) is
      --  Where this session stands: in a project or not.
      Here_Is : constant Availability :=
        (if Ada.Directories.Exists (Here & "/.model_runner") then In_Project else Without_Project);
      Left    : Natural := 0;
   begin
      for Command of Commands loop
         if All_Of_Them or else Command.Needs in Here_Is | Anywhere then
            Pres.Put_Help_Line (Screen, Command.Help_Key.all);
         else
            Left := Left + 1;
         end if;
      end loop;
      if Left > 0 then
         Pres.Put_Note (Screen, "cli.interactive.help_more", [Loc.Named ("count", Image (Left))]);
      end if;
   end Help;

   --  Whether a setting's value is words, which a bare value runs on
   --  into: what a person writes rather than names.
   function Is_Wordy (Name : String) return Boolean;

   --  Whether the latest NAME=VALUE among words is one whose value is words.
   function Latest_Setting_Is_Wordy (Words : Names.Vector) return Boolean is
   begin
      for Index in reverse 1 .. Natural (Words.Length) loop
         declare
            Word  : constant String := Words (Index);
            Equal : constant Natural := Ada.Strings.Fixed.Index (Word, "=");
         begin
            if Equal > Word'First and then Word (Word'First) /= '-' then
               return Is_Wordy (Ada.Characters.Handling.To_Lower (Word (Word'First .. Equal - 1)));
            end if;
         end;
      end loop;
      return False;
   end Latest_Setting_Is_Wordy;

   --  Whether a line leaves a quote open: the rest of it taken as quoted.
   Left_Open : Boolean := False;

   --  Of the words the latest Split gave, each that began with a quote:
   --  "a=b is broken" is a title's words, not a setting a=b.
   package Flag_Lists is new Ada.Containers.Vectors (Positive, Boolean);
   Began_Quoted : Flag_Lists.Vector;

   --  Whether a word at a place began with a quote.
   function Began_Quoted_At (Flags : Flag_Lists.Vector; Index : Positive) return Boolean is
     (Index <= Natural (Flags.Length) and then Flags (Index));

   --  Whether a word at a place is text for its quotes, never NAME=VALUE:
   --  the title new is given -- its first word not a setting, as in
   --  /task new "a=b is broken" or /task new kind=bugfix "a=b is broken"
   --  -- is its words. A setting quoted whole anywhere else, as a shell
   --  passes one with spaces, "component=parser core" or "model=/My
   --  Models/x.gguf", is the setting still, and so is "title=...".
   --  Whether a word is NAME=VALUE or an option, --verbose.
   function Setting_Or_Option (Word : String) return Boolean is
     (Ada.Strings.Fixed.Index (Word, "=") > Word'First or else Ada.Strings.Fixed.Head (Word, 2) = "--");

   function Quoted_At
     (Flags : Flag_Lists.Vector; Words : Names.Vector; Index : Positive) return Boolean
   is
      Word  : constant String := Words (Index);
      Equal : constant Natural := Ada.Strings.Fixed.Index (Word, "=");
   begin
      return Began_Quoted_At (Flags, Index)
        and then Index >= 3
        and then Ada.Characters.Handling.To_Lower (Words (2)) = "new"
        and then (for all Before in 3 .. Index - 1 => Setting_Or_Option (Words (Before)))
        and then not (Equal > Word'First
                      and then Is_Wordy (Ada.Characters.Handling.To_Lower (Word (Word'First .. Equal - 1))));
   end Quoted_At;

   --  Of the words the latest Split gave, each whose value after NAME=
   --  was quoted: reason="needs input" ends at its quote, and a word after
   --  it is an operand -- /req block reason="needs input" 1.
   Value_Quoted : Flag_Lists.Vector;

   --  The words of a line, with a quoted stretch kept whole.
   function Split (Line : String) return Names.Vector is
      Result  : Names.Vector;
      Current : Unbounded_String;
      Quoted  : Boolean := False;
      Started : Boolean := False;
      Escape  : Boolean := False;

      --  Within single quotes, which open a word or a value after =, as a
      --  shell has them: every character is itself, double quotes too. An
      --  apostrophe inside a word is only an apostrophe, and so is one
      --  inside the quotes that a letter follows: the program's name.
      Single  : Boolean := False;

      --  Whether the quotes of the word being read are kept: words of a
      --  value, not the quoting of a whole one.
      Kept_Quote : Boolean := False;

      --  Whether the word being read began with a quote.
      Opened : Boolean := False;

      --  Whether the word being read has a value quoted after its =.
      Value_Opened : Boolean := False;

      function After_Equal return Boolean is
        (Length (Current) > 0 and then Element (Current, Length (Current)) = '=');
   begin
      Began_Quoted.Clear;
      Value_Quoted.Clear;
      for Index in Line'Range loop
         declare
            Char : constant Character := Line (Index);
         begin
            if Single then
               --  Closed before a space, a comma or a semicolon, or the end:
               --  title='Fix parser', notes=x took the rest of the line.
               if Char = ''' and then (Index = Line'Last or else Line (Index + 1) in ' ' | ASCII.HT | ',' | ';') then
                  Single := False;
                  --  Quoted words inside a field's value are its words,
                  --  quotes and all: returns 'Hello' keeps them.
                  if Kept_Quote then
                     Append (Current, Char);
                     Kept_Quote := False;
                  end if;
               else
                  Append (Current, Char);
               end if;
               Started := True;
            elsif Char = ''' and then not Quoted and then not Escape
              and then (not Started
                        or else (Length (Current) > 0 and then Element (Current, Length (Current)) = '='))
            then
               Single := True;
               --  A word of a value after NAME= went before: its quotes kept.
               --  The latest NAME= being one whose value is words: after
               --  kind=code, 'Fix parser' is a title, its quotes not kept.
               Kept_Quote := not Started and then Latest_Setting_Is_Wordy (Result);
               Opened := Opened or else not Started;
               Value_Opened := Value_Opened or else After_Equal;
               if Kept_Quote then
                  Append (Current, Char);
               end if;
               Started := True;

            --  A quote or a backslash after a backslash is itself.
            elsif Escape then
               --  A space after a backslash too: my\ notes.md is one name.
               if Char not in '"' | '\' | ''' | ' ' then
                  Append (Current, '\');
               end if;
               Append (Current, Char);
               Started := True;
               Escape := False;
            elsif Char = '\' then
               Escape := True;
            elsif Char = '"' then
               Opened := Opened or else not Started;
               Value_Opened := Value_Opened or else (not Quoted and then After_Equal);
               Quoted := not Quoted;
               Started := True;
            elsif Char in ' ' | ASCII.HT and then not Quoted then
               if Started then
                  Result.Append (To_String (Current));
                  Began_Quoted.Append (Opened);
                  Value_Quoted.Append (Value_Opened);
                  Current := Null_Unbounded_String;
                  Started := False;
                  Opened := False;
                  Value_Opened := False;
               end if;
            else
               Append (Current, Char);
               Started := True;
            end if;
         end;
      end loop;
      if Escape then
         Append (Current, '\');
         Started := True;
      end if;
      if Started then
         Result.Append (To_String (Current));
         Began_Quoted.Append (Opened);
         Value_Quoted.Append (Value_Opened);
      end if;
      Left_Open := Quoted or else Single;
      return Result;
   end Split;

   --  Whether a word is an identifier as the project keeps one: TASK-8,
   --  REQ-001, REQ-CALC-3 -- its prefix, a dash, and a number last.
   function Looks_Like_Id (Word : String) return Boolean is
      Upper : constant String := Ada.Characters.Handling.To_Upper (Word);
      Dash  : constant Natural := Ada.Strings.Fixed.Index (Upper, "-", Ada.Strings.Backward);
   begin
      return Dash > Upper'First and then Dash < Upper'Last
        and then (for some Prefix of Names.Vector'(["TASK-", "REQ-", "SPEC-", "DEC-", "INSTR-"]) =>
                    Ada.Strings.Fixed.Head (Upper, Prefix'Length) = Prefix)
        and then (for all C of Upper (Dash + 1 .. Upper'Last) => C in '0' .. '9')
        and then (for all C of Upper => C in 'A' .. 'Z' | '0' .. '9' | '-' | '_');
   end Looks_Like_Id;

   --  Whether a word is numbers or identifiers a comma apart: 8,9 or 8,
   --  or TASK-1,9.
   function Numbers_Or_Ids (Word : String) return Boolean is
      Start : Positive := Word'First;
   begin
      for At_Index in Word'First .. Word'Last + 1 loop
         if At_Index > Word'Last or else Word (At_Index) = ',' then
            declare
               One : constant String := Word (Start .. At_Index - 1);
            begin
               if not (One = "" or else (for all C of One => C in '0' .. '9') or else Looks_Like_Id (One)) then
                  return False;
               end if;
            end;
            Start := At_Index + 1;
         end if;
      end loop;
      return True;
   end Numbers_Or_Ids;

   --  Whether a word gives an input or a field, as NAME=VALUE.
   function Is_Setting (Word : String) return Boolean is
      Equal : constant Natural := Ada.Strings.Fixed.Index (Word, "=");
   begin
      return Equal > Word'First
        and then (for all C of Word (Word'First .. Equal - 1) =>
                    C in 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '.' | '+' | '-');
   end Is_Setting;

   --  The words of a line with each identifier as the project keeps it:
   --  task-8, TASK-8 and -- where a task is what is named -- 8 alone are
   --  TASK-008; req-1 is REQ-001; REQ-CALC-3 is REQ-CALC-003.
   --  A yes or no read from the person: anything else asked again, a
   --  command typed in its place said and not run, and no answer a no.
   function Answered_Yes (Screen : in out Pres.Console) return Boolean is
   begin
      return Model_Runner.CLI.Choosers.Answered_Yes (Screen);
   end Answered_Yes;

   --  A number typed that names two entries -- REQ-001 and a document's
   --  own REQ-1 -- found while the words were read: said, not guessed.
   Number_Ambiguity : Unbounded_String;

   function Identifiers_As_Kept (Words : Names.Vector) return Names.Vector is
      Result : Names.Vector;

      function Padded (Number : String) return String
      is (if Number'Length >= 3 then Number else [1 .. 3 - Number'Length => '0'] & Number);

      function All_Digits (Text : String) return Boolean
      is (Text'Length in 1 .. 6 and then (for all C of Text => C in '0' .. '9'));

      --  The project's state directory, here or above; "" outside one.
      function State_Directory return String is
         Here : Unbounded_String := To_Unbounded_String (Ada.Directories.Current_Directory);
      begin
         for Ignored in 1 .. 64 loop
            if Ada.Directories.Exists (To_String (Here) & "/.model_runner") then
               return To_String (Here) & "/.model_runner";
            end if;
            declare
               Up : constant String := Ada.Directories.Containing_Directory (To_String (Here));
            begin
               exit when Up = To_String (Here);
               Here := To_Unbounded_String (Up);
            end;
         end loop;
         return "";
      exception
         when others =>
            return "";
      end State_Directory;

      State : constant String := State_Directory;

      --  Whether the project holds an item under this identifier as written.
      function Held_As (Id : String) return Boolean is
         Area : constant String :=
           (if Id'Length > 4 and then Id (Id'First .. Id'First + 3) = "REQ-" then "requirements"
            elsif Id'Length > 4 and then Id (Id'First .. Id'First + 3) = "DEC-" then "decisions"
            elsif Id'Length > 5 and then Id (Id'First .. Id'First + 4) = "SPEC-" then "specs"
            elsif Id'Length > 5 and then Id (Id'First .. Id'First + 4) = "TASK-" then "tasks"
            else "");
      begin
         return State /= "" and then Area /= ""
           and then not Hostkit.Fs.Entry_Is_Absent (State & "/" & Area & "/" & Id & ".rec");
      end Held_As;

      --  The entry a document's own label was read into: a requirement or
      --  a decision whose provenance ends #LABEL; "" for none.
      function Labelled (Label : String) return String is
         Mark   : constant String := "#" & Label;
         Search : Ada.Directories.Search_Type;
         Found  : Ada.Directories.Directory_Entry_Type;
      begin
         if State = "" then
            return "";
         end if;
         for Area of Names.Vector'(["requirements", "decisions"]) loop
            if Ada.Directories.Exists (State & "/" & Area) then
               Ada.Directories.Start_Search
                 (Search, State & "/" & Area, "*.rec", [Ada.Directories.Ordinary_File => True, others => False]);
               while Ada.Directories.More_Entries (Search) loop
                  Ada.Directories.Get_Next_Entry (Search, Found);
                  declare
                     File : Ada.Text_IO.File_Type;
                     Name : constant String := Ada.Directories.Simple_Name (Found);
                  begin
                     Ada.Text_IO.Open
                       (File, Ada.Text_IO.In_File, Ada.Directories.Full_Name (Found), Form => "shared=no");
                     while not Ada.Text_IO.End_Of_File (File) loop
                        declare
                           Line : constant String := Ada.Text_IO.Get_Line (File);
                        begin
                           if Line'Length > Mark'Length
                             and then Line (Line'Last - Mark'Length + 1 .. Line'Last) = Mark
                           then
                              Ada.Text_IO.Close (File);
                              Ada.Directories.End_Search (Search);
                              --  A kept revision's record is its entry's: the
                              --  label names the entry, as it now is.
                              declare
                                 Base : constant String := Name (Name'First .. Name'Last - 4);
                                 Rev  : constant Natural := Ada.Strings.Fixed.Index (Base, ".rev-");
                              begin
                                 return (if Rev > 0 then Base (Base'First .. Rev - 1) else Base);
                              end;
                           end if;
                        end;
                     end loop;
                     Ada.Text_IO.Close (File);
                  exception
                     when others =>
                        if Ada.Text_IO.Is_Open (File) then
                           Ada.Text_IO.Close (File);
                        end if;
                  end;
               end loop;
               Ada.Directories.End_Search (Search);
            end if;
         end loop;
         return "";
      --  A folder that cannot be read names no label: raised here, it
      --  left Run_Line before its own handler was in force.
      exception
         when others =>
            return "";
      end Labelled;

      --  A number that names both the padded entry and a document's own
      --  unpadded one: the two kept, to be said.
      procedure Check_Both (Prefix, Number : String) is
         Bare : constant String := Ada.Strings.Fixed.Trim (Number, Ada.Strings.Maps.To_Set ("0"),
                                                           Ada.Strings.Maps.Null_Set);
      begin
         if Bare /= "" and then Padded (Number) /= Bare
           and then Held_As (Prefix & Padded (Number)) and then Held_As (Prefix & Bare)
         then
            Number_Ambiguity := To_Unbounded_String (Prefix & Padded (Number) & " and " & Prefix & Bare);
         end if;
      end Check_Both;

      --  A number as the register numbers it: REQ-1 where it holds that
      --  and no REQ-001, else padded.
      function As_Kept_Number (Prefix, Number : String) return String is
         Bare : constant String := Ada.Strings.Fixed.Trim (Number, Ada.Strings.Maps.To_Set ("0"),
                                                           Ada.Strings.Maps.Null_Set);
      begin
         if Bare /= "" and then not Held_As (Prefix & Padded (Number)) and then Held_As (Prefix & Bare) then
            return Prefix & Bare;
         end if;
         return Prefix & Padded (Number);
      end As_Kept_Number;

      --  Whether a NAME=VALUE has come: the words after it are its value's.
      After_Setting : Boolean := False;

      function Kept (Word : String) return String is
         Upper : constant String := Ada.Characters.Handling.To_Upper (Word);
         Dash  : constant Natural := Ada.Strings.Fixed.Index (Upper, "-", Ada.Strings.Backward);
      begin
         --  Kept as a document numbered it -- REQ-1 -- it is that one.
         if Held_As (Upper) then
            return Upper;
         end if;
         --  A document's own label -- FR-001 -- is the entry read from it.
         if Dash > Upper'First and then Ada.Strings.Fixed.Index (Upper, "REQ-") /= Upper'First
           and then Ada.Strings.Fixed.Index (Upper, "TASK-") /= Upper'First
           and then Labelled (Upper) /= ""
         then
            return Labelled (Upper);
         end if;
         if Dash > Upper'First
           and then (Ada.Strings.Fixed.Index (Upper, "TASK-") = Upper'First
                     or else Ada.Strings.Fixed.Index (Upper, "REQ-") = Upper'First
                     or else Ada.Strings.Fixed.Index (Upper, "DEC-") = Upper'First
                     or else Ada.Strings.Fixed.Index (Upper, "SPEC-") = Upper'First)
           and then All_Digits (Upper (Dash + 1 .. Upper'Last))
           and then (for all C of Upper => C in 'A' .. 'Z' | '0' .. '9' | '-' | '_')
         then
            Check_Both (Upper (Upper'First .. Dash), Upper (Dash + 1 .. Upper'Last));
            declare
               Bare : constant String :=
                 Ada.Strings.Fixed.Trim (Upper (Dash + 1 .. Upper'Last), Ada.Strings.Maps.To_Set ("0"),
                                         Ada.Strings.Maps.Null_Set);
            begin
               if Bare /= ""
                 and then not Held_As (Upper (Upper'First .. Dash) & Padded (Upper (Dash + 1 .. Upper'Last)))
                 and then Held_As (Upper (Upper'First .. Dash) & Bare)
               then
                  return Upper (Upper'First .. Dash) & Bare;
               end if;
            end;
            --  Held neither way: as typed, so what is not there is said
            --  by the name it was asked by.
            return (if Held_As (Upper (Upper'First .. Dash) & Padded (Upper (Dash + 1 .. Upper'Last)))
                    then Upper (Upper'First .. Dash) & Padded (Upper (Dash + 1 .. Upper'Last))
                    else Upper);
         end if;
         return Word;
      end Kept;

      --  Whether a word is identifiers a comma apart, each a number or
      --  one as the project names it: 3,4 -- task-3,task-4 -- 3, alone.
      function Id_List (Word : String) return Boolean is
         Start : Positive := Word'First;
      begin
         for At_Index in Word'First .. Word'Last + 1 loop
            if At_Index > Word'Last or else Word (At_Index) = ',' then
               declare
                  One : constant String := Word (Start .. At_Index - 1);
               begin
                  if not (One = "" or else All_Digits (One) or else Looks_Like_Id (One)) then
                     return False;
                  end if;
               end;
               Start := At_Index + 1;
            end if;
         end loop;
         return True;
      end Id_List;

      Command : constant String := (if Words.Is_Empty then "" else Words.First_Element);

      --  What a number alone at a place stands for: TASK- where a task is
      --  named, REQ-, SPEC- or DEC- where the register's entry is.
      function Number_Kind (Index : Positive) return String;

      --  Whether /work's words name tasks -- numbers or identifiers, with
      --  its settings and options -- rather than words matched to a title.
      function Work_Names_Tasks return Boolean is
      begin
         for Index in 2 .. Natural (Words.Length) loop
            declare
               One : constant String := Words (Index);
            begin
               if not (Ada.Strings.Fixed.Index (One, "=") > 0
                       or else Ada.Strings.Fixed.Head (One, 2) = "--"
                       or else Id_List (One))
               then
                  return False;
               end if;
            end;
         end loop;
         return True;
      end Work_Names_Tasks;

      function Number_Kind (Index : Positive) return String is
         Act : constant String :=
           (if Natural (Words.Length) >= 2 then Ada.Characters.Handling.To_Lower (Words (2)) else "");
      begin
         if Command = "/cancel" and then Index >= 2 then
            return "TASK-";
         --  /work 3 4 names tasks; /work fix issue 42 is words a title is
         --  matched by, its 42 a word of them.
         elsif Command = "/work" and then Index >= 2 then
            return (if Work_Names_Tasks then "TASK-" else "");
         elsif Command = "/task" and then Index >= 3
           and then Act in "show" | "audit" | "accept" | "reject" | "cancel" | "complete" | "verify"
                         | "integrate" | "diff" | "depend" | "reopen" | "reconsider"
                         | "context" | "plan"
         then
            return "TASK-";
         --  The task alone: a note's words, a capability, a reason, a part's
         --  title or a field's value are not identifiers for being numbers
         --  -- move 5 blocked waiting 2 days kept "waiting TASK-002 days".
         elsif Command = "/task" and then Index = 3
           and then Act in "note" | "grant" | "withhold" | "move" | "split" | "edit" | "revise"
         then
            return "TASK-";
         elsif Command = "/task" and then Act = "link" then
            return (if Index = 3 then "TASK-" elsif Index >= 4 then "REQ-" else "");
         elsif Command in "/req" | "/spec" | "/decision" and then Index = 3 and then Act = "move" then
            return (if Command = "/req" then "REQ-" elsif Command = "/spec" then "SPEC-" else "DEC-");
         elsif Command = "/instruct" and then Index = 3 and then Act = "withdraw" then
            return "INSTR-";
         elsif Command in "/req" | "/spec" | "/decision"
           and then ((Index >= 3
                      and then Act in "show" | "accept" | "reject" | "reconsider" | "obsolete" | "block"
                                    | "unblock" | "verify" | "trace")
                     --  The entry alone: a ruling, a text or a target is not
                     --  an identifier for being a number.
                     or else (Index = 3 and then Act in "link" | "unlink" | "govern" | "revise")
                     or else (Index in 3 .. 4 and then Act = "supersede"))
         then
            return (if Command = "/req" then "REQ-" elsif Command = "/spec" then "SPEC-" else "DEC-");
         --  A link's target by its relation: a task is TASK-, a dependency
         --  of the command's own register.
         elsif Command in "/req" | "/spec" | "/decision" and then Index = 5 and then Act in "link" | "unlink"
           and then Natural (Words.Length) >= 4
         then
            declare
               Relation : constant String := Ada.Characters.Handling.To_Lower (Words (4));
            begin
               return (if Relation in "task" | "served_by" | "tasks" then "TASK-"
                       elsif Relation in "dependency" | "depends_on" | "depends"
                       then (if Command = "/req" then "REQ-" elsif Command = "/spec" then "SPEC-" else "DEC-")
                       else "");
            end;
         elsif Command in "/check" | "/trace" and then Index >= 2 then
            return "REQ-";
         end if;
         return "";
      end Number_Kind;
   begin
      --  What the code is asked about is a name in the code, as typed: a
      --  document's label is not an entry there.
      if Command in "/refs" | "/sym" | "/deps" | "/users" | "/impact" | "/tree" | "/scan" | "/search" then
         return Words;
      end if;
      for Index in 1 .. Natural (Words.Length) loop
         declare
            Word : constant String := Words (Index);
         begin
            if Index > 2 then
               declare
                  Before : constant String := Words (Index - 1);
               begin
                  --  Only a value that runs on: after kind=x, 4 is a task;
                  --  after reason=waiting, a number of the reason's.
                  if Ada.Strings.Fixed.Index (Before, "=") > Before'First and then Before (Before'First) /= '-'
                  then
                     --  Not past a value closed in quotes: reason="needs
                     --  input" 1 -- the 1 is the entry.
                     After_Setting :=
                       not (Began_Quoted_At (Value_Quoted, Index - 1)
                            or else Began_Quoted_At (Began_Quoted, Index - 1))
                       and then (Command in "/reconfigure" | "/init" | "/obs"
                                 or else Is_Wordy (Ada.Characters.Handling.To_Lower
                                           (Before (Before'First .. Ada.Strings.Fixed.Index (Before, "=") - 1))));
                  end if;
               end;
            end if;
            --  A number alone where an identifier is named: a task's, or
            --  the register's the command is about.
            --  Not past a NAME=VALUE: what follows it is its value's words
            --  -- reason=waiting 2 weeks -- not identifiers for being numbers.
            if All_Digits (Word) and then Number_Kind (Index) /= "" and then not After_Setting then
               Check_Both (Number_Kind (Index), Word);
               Result.Append (As_Kept_Number (Number_Kind (Index), Word));

            --  3,4 or task-3,task-4 where identifiers are named -- or 3, 4,
            --  its first word 3, -- each a task's, or the register's: the
            --  list is split later, each made as the project keeps it.
            elsif (Number_Kind (Index) /= "" or else (Command in "/accept" | "/reject" and then Index >= 2))
              and then not After_Setting
              and then not Began_Quoted_At (Began_Quoted, Index)
              and then Ada.Strings.Fixed.Index (Word, ",") > 0
              and then Ada.Strings.Fixed.Index (Word, "=") = 0
              and then Word (Word'First) /= ','
              and then Ada.Strings.Fixed.Index (Word, ",,") = 0
              and then Id_List (Word)
            then
               declare
                  Out_W : Unbounded_String;
                  Start : Positive := Word'First;
               begin
                  for At_Index in Word'First .. Word'Last + 1 loop
                     if At_Index > Word'Last or else Word (At_Index) = ',' then
                        declare
                           One : constant String := Word (Start .. At_Index - 1);
                        begin
                           Append (Out_W, (if One = "" then ""
                                           elsif All_Digits (One)
                                           then (if Number_Kind (Index) = "" then One
                                                 else As_Kept_Number (Number_Kind (Index), One))
                                           else Kept (One))
                                          & (if At_Index > Word'Last then "" else ","));
                        end;
                        Start := At_Index + 1;
                     end if;
                  end loop;
                  Result.Append (To_String (Out_W));
               end;

            --  parent=2, depends_on=1,3, requirements=4: the identifiers a
            --  task's fields hold, each as typed.
            elsif Command = "/task" and then Ada.Strings.Fixed.Index (Word, "=") > 1 then
               declare
                  Equal : constant Natural := Ada.Strings.Fixed.Index (Word, "=");
                  Name  : constant String := Ada.Characters.Handling.To_Lower (Word (Word'First .. Equal - 1));
                  Kind  : constant String :=
                    (if Name in "parent" | "depends_on" then "TASK-"
                     elsif Name = "requirements" then "REQ-" else "");
                  Value : constant String := Word (Equal + 1 .. Word'Last);
                  Out_V : Unbounded_String;
                  Start : Natural := Value'First;
               begin
                  if Kind = "" or else Value = "" then
                     Result.Append (Word);
                  else
                     for At_Index in Value'First .. Value'Last + 1 loop
                        if At_Index > Value'Last or else Value (At_Index) = ',' then
                           declare
                              One : constant String := Value (Start .. At_Index - 1);
                           begin
                              Append (Out_V, (if All_Digits (One) then As_Kept_Number (Kind, One)
                                              elsif One = "" then "" else Kept (One))
                                             & (if At_Index > Value'Last then "" else ","));
                           end;
                           Start := At_Index + 1;
                        end if;
                     end loop;
                     Result.Append (Word (Word'First .. Equal) & To_String (Out_V));
                  end if;
               end;
            elsif Index > 1 and then Ada.Strings.Fixed.Index (Word, "=") = 0 then
               Result.Append (Kept (Word));
            else
               Result.Append (Word);
            end if;
         end;
      end loop;
      return Result;
   end Identifiers_As_Kept;

   ---------
   -- Run --
   ---------

   --  The exit status the last command's own part set, beside what the
   --  console counted of the errors it reported.
   Last_Status : Natural := 0;

   --  Whether a task's finished work waits in a workspace to be taken in.
   function Waiting_In_Workspace (Task_Id : String) return Boolean is
      Store  : S.Store;
      Read   : E.Error_Info;
      Result : Boolean := False;
   begin
      if S.Is_Initialized (Ada.Directories.Current_Directory) then
         S.Open_To_Read (Store, Ada.Directories.Current_Directory, Read);
         if E.Is_Ok (Read) then
            Result := Tk.State_Of (Store, Task_Id) = Tk.Verification
              and then Model_Runner.Framework.Workspaces.Active_For (Store, Task_Id) /= "";
            S.Close (Store);
         end if;
      end if;
      return Result;
   exception
      when others =>
         return False;
   end Waiting_In_Workspace;

   --  Whether a /work just ended with echo held off: a line typed during
   --  it was not shown, and is shown as it is taken up.
   Typed_Ahead : Boolean := False;

   function Last_Refusals
     (Agent : Model_Runner.Framework.Work.Agent_Runner'Class) return String
   is (if Agent in Session_Agent'Class
       then To_String (Session_Agent'Class (Agent).Notes.Refused) else "");

   function Refused_Outside
     (Agent : Model_Runner.Framework.Work.Agent_Runner'Class) return Boolean
   is (Agent in Session_Agent'Class and then Session_Agent'Class (Agent).Notes.Outside);

   function Typed_During_Work return Boolean is
      Was : constant Boolean := Typed_Ahead;
   begin
      Typed_Ahead := False;
      return Was;
   end Typed_During_Work;

   --  Of a fault's account, what was raised and the first place in the
   --  source it passed: enough to find it, not the whole stack.
   function Where_Raised (Information : String) return String is
      Result : Unbounded_String;
      Placed : Boolean := False;
   begin
      for Line of Model_Runner.Framework.Lines_Of (Information) loop
         if Result = Null_Unbounded_String then
            Result := To_Unbounded_String (Ada.Strings.Fixed.Trim (Line, Ada.Strings.Both));
         elsif not Placed and then Ada.Strings.Fixed.Index (Line, ".adb:") > 0 then
            declare
               Gap : constant Natural :=
                 (if Line'Length > 3 then Ada.Strings.Fixed.Index (Line, " ", Line'First + 3) else 0);
            begin
               Append (Result, ", in " & Ada.Strings.Fixed.Trim
                                            (Line ((if Gap = 0 then Line'First else Gap) .. Line'Last),
                                             Ada.Strings.Both));
            end;
            Placed := True;
         end if;
      end loop;
      return To_String (Result);
   end Where_Raised;

   ----------------
   -- Request_Of --
   ----------------

   function Is_Wordy (Name : String) return Boolean
   is (Name in "title" | "notes" | "note" | "reason" | "summary" | "text" | "detail" | "criteria"
             | "acceptance" | "meaning" | "ruling" | "scope" | "claim" | "evidence" | "statement"
             | "description" | "rationale" | "subject");

   --  Whether a word is the name of a template /init could start from.
   function Names_A_Template (Word : String) return Boolean is
   begin
      return Word /= ""
        and then (for all C of Word => C in 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '-')
        and then (for some Folder of Names.Vector'([Model_Runner.Platform.Installed_Templates_Directory,
                                                    Model_Runner.Platform.User_Templates_Directory]) =>
                    Folder /= "" and then Ada.Directories.Exists (Hostkit.Fs.Join (Folder, Word & ".template")));
   exception
      when others =>
         return False;
   end Names_A_Template;

   function Request_Of (Line : String) return Model_Runner.CLI.Command_Lines.Request is
      All_Words : constant Names.Vector := Identifiers_As_Kept (Split (Line));
      Quoted    : constant Flag_Lists.Vector := Began_Quoted;
      Valued    : constant Flag_Lists.Vector := Value_Quoted;
      --  The command's action, the word after it: new, edit, show.
      Action    : constant String := (if Natural (All_Words.Length) >= 2 then All_Words (2) else "");
      Result    : Model_Runner.CLI.Command_Lines.Request;
      Continues : Boolean := False;
      Is_Note   : Boolean;

      --  Whether the latest word was a value of words closed in quotes.
      Closed_Words : Boolean := False;
   begin
      if All_Words.Is_Empty then
         return Result;
      end if;
      Result.Word := To_Unbounded_String (All_Words.First_Element);
      Is_Note := Natural (All_Words.Length) >= 4
        and then ((All_Words.First_Element = "/task" and then All_Words (2) = "note")
                  --  What a person says was found, and why one is dismissed.
                  or else (All_Words.First_Element = "/obs" and then All_Words (2) in "record" | "dismiss"));
      --  A note is free text: kept as it was typed -- its quotes, its
      --  NAME=VALUE words -- not taken apart into settings.
      if Is_Note then
         declare
            Cursor : Natural := Line'First;
         begin
            for Skipped in 1 .. 3 loop
               while Cursor <= Line'Last and then Line (Cursor) in ' ' | ASCII.HT loop
                  Cursor := Cursor + 1;
               end loop;
               while Cursor <= Line'Last and then Line (Cursor) not in ' ' | ASCII.HT loop
                  Cursor := Cursor + 1;
               end loop;
            end loop;
            Result.Positional.Append (All_Words (2));
            Result.Positional.Append (All_Words (3));
            Result.Positional.Append (Ada.Strings.Fixed.Trim (Line (Cursor .. Line'Last), Ada.Strings.Both));
            Result.Free_Last := True;
         end;
         return Result;
      end if;
      for Index in 2 .. Natural (All_Words.Length) loop
         declare
            Part : constant String := All_Words (Index);
         begin
            --  --set before NAME=VALUE, as the shell spells it, is the
            --  same as NAME=VALUE alone.
            if Part = "--set" then
               null;
            elsif Is_Setting (Part) and then Ada.Strings.Fixed.Head (Part, 2) /= "--"
              and then not Quoted_At (Quoted, All_Words, Index)
            then
               Result.Settings.Append (Part);
               --  A value written in quotes ends at its closing quote; one
               --  written bare runs on. Run on past the quotes, the words
               --  after it were taken into it: add set.execution.allowed
               --  gnatmake became part of a check's command.
               --
               --  Only a value of words runs on -- a title, notes, a reason,
               --  anything /reconfigure sets, a template's input to /init, a
               --  fact /obs promotes -- not a value that names: /work
               --  profile=fast TASK-3 asked for a profile "fast TASK-3", and
               --  /task new kind=code Fix parser had no title.
               declare
                  Name      : constant String := Part (Part'First .. Ada.Strings.Fixed.Index (Part, "=") - 1);
                  Wordy     : constant Boolean :=
                    All_Words.First_Element in "/reconfigure" | "/init" | "/obs" or else Is_Wordy (Name);
                  In_Quotes : constant Boolean :=
                    Began_Quoted_At (Valued, Index) or else Began_Quoted_At (Quoted, Index);
               begin
                  Continues := Wordy and then not In_Quotes;
                  --  /reconfigure's words after a quoted value are what it
                  --  does next -- add set.execution.allowed echo -- and
                  --  /init's its template: a field's alone ended there.
                  --  Only where what is named comes before its fields --
                  --  /task edit ID, revise ID, new TITLE -- is a word after
                  --  them nothing the command takes: elsewhere it is an
                  --  operand, /req block reason="needs input" 1.
                  Closed_Words := In_Quotes and then Is_Wordy (Ada.Characters.Handling.To_Lower (Name))
                    and then Natural (All_Words.Length) >= 2
                    --  Its title or entry given already: /task new
                    --  notes="see" Fix lexer has its title after.
                    and then Natural (Result.Positional.Length) >= 2
                    and then Ada.Characters.Handling.To_Lower (All_Words (2)) in "edit" | "revise" | "new"
                    and then All_Words.First_Element in "/task" | "/req" | "/spec" | "/decision";
               end;
            elsif Continues and then Ada.Strings.Fixed.Head (Part, 2) /= "--"
              --  /init's template typed after an input is the template.
              and then not (All_Words.First_Element = "/init" and then Names_A_Template (Part))
            then
               --  A value runs on to the next NAME=, as /reconfigure takes
               --  one: notes=for users is one value, not a word dropped.
               Result.Settings.Replace_Element
                 (Result.Settings.Last_Index, Result.Settings.Last_Element & " " & Part);
            else
               Continues := False;
               --  A word after notes="see": its words ended at the quote.
               if Closed_Words and then Ada.Strings.Fixed.Head (Part, 2) /= "--"
                 and then Result.Stray = Null_Unbounded_String
                 and then not (All_Words.First_Element = "/init" and then Names_A_Template (Part))
               then
                  Result.Stray := To_Unbounded_String (Part);
               end if;
               Closed_Words := False;
               --  IDs a comma apart, as a list is written: TASK-008, TASK-009,
               --  or TASK-008,TASK-009 -- each its own.
               if Ada.Strings.Fixed.Index (Part, ",") > 0
                 --  Not a title in quotes: "TASK-1, then cleanup".
                 and then not Began_Quoted_At (Quoted, Index)
                 --  Nor a title's or a reason's words: /task new Fix
                 --  TASK-1,TASK-2 overlap, /task move 5 blocked waiting for
                 --  TASK-3,TASK-4.
                 and then Ada.Characters.Handling.To_Lower (Action)
                            not in "new" | "edit" | "revise" | "split" | "move" | "note"
                 --  Not a number a comma groups -- 1,000 -- which a list of
                 --  bare numbers is not: those were made IDs already.
                 and then ((for some Prefix of Names.Vector'(["TASK-", "REQ-", "SPEC-", "DEC-"]) =>
                              Ada.Strings.Fixed.Head (Part, Prefix'Length) = Prefix)
                           --  /accept 1,2 and /reject 8, -- tasks by number,
                           --  each its own as /reject 8 6 takes them.
                           or else (All_Words.First_Element in "/accept" | "/reject"
                                    and then Numbers_Or_Ids (Part)))
               then
                  declare
                     From : Natural := Part'First;
                  begin
                     for At_Comma in Part'Range loop
                        if Part (At_Comma) = ',' or else At_Comma = Part'Last then
                           declare
                              Piece : constant String :=
                                Part (From .. (if Part (At_Comma) = ',' then At_Comma - 1 else At_Comma));
                           begin
                              if Piece /= "" then
                                 Result.Positional.Append (Piece);
                              end if;
                           end;
                           From := At_Comma + 1;
                        end if;
                     end loop;
                  end;
               else
                  Result.Positional.Append (Part);
               end if;
            end if;
         end;
      end loop;
      return Result;
   end Request_Of;

   --  A command line, carried out: Run_Line, a subunit of its own, as each
   --  of its handlers is.
   procedure Run_Line
     (Line   : String;
      Screen : in out Model_Runner.Presentation.Console;
      Agent  : Model_Runner.Framework.Work.Agent_Runner'Class)
     is separate;

   procedure Run
     (Line   : String;
      Screen : in out Model_Runner.Presentation.Console;
      Agent  : Model_Runner.Framework.Work.Agent_Runner'Class)
   is
   begin
      Run_Line (Line, Screen, Agent);
   end Run;

   --  The agent a command from the shell has: none. Work is the work
   --  command's, which names its agent.
   type No_Agent is new Model_Runner.Framework.Work.Agent_Runner with null record;

   overriding procedure Run
     (Self        : No_Agent;
      Prompt_Path : String;
      Project     : String;
      Answer      : out Ada.Strings.Unbounded.Unbounded_String;
      Status      : out E.Error_Info);

   overriding procedure Check_Start
     (Self   : No_Agent;
      Item   : Model_Runner.Framework.Stores.Store;
      Status : in out E.Error_Info);

   overriding procedure Run
     (Self        : No_Agent;
      Prompt_Path : String;
      Project     : String;
      Answer      : out Ada.Strings.Unbounded.Unbounded_String;
      Status      : out E.Error_Info)
   is
      pragma Unreferenced (Self, Prompt_Path, Project);
   begin
      Answer := Ada.Strings.Unbounded.Null_Unbounded_String;
      Status := E.Make (E.Framework_Input_Missing);
      E.Add_Text (Status, "name", "model");
   end Run;

   overriding procedure Check_Start
     (Self   : No_Agent;
      Item   : Model_Runner.Framework.Stores.Store;
      Status : in out E.Error_Info)
   is
      pragma Unreferenced (Self, Item);
   begin
      Status := E.Make (E.Framework_Input_Missing);
      E.Add_Text (Status, "name", "model");
   end Check_Start;

   -----------------------
   -- Run_Without_Model --
   -----------------------

   procedure Run_Without_Model
     (Line   : String;
      Screen : in out Model_Runner.Presentation.Console;
      Status : out Natural)
   is
      Ignored : constant Natural := Pres.First_Failure (Screen);
      pragma Unreferenced (Ignored);
   begin
      Last_Status := 0;
      Run (Line, Screen, No_Agent'(null record));
      Status := Natural'Max (Pres.First_Failure (Screen), Last_Status);
   end Run_Without_Model;

   --------------------
   -- Run_With_Agent --
   --------------------

   procedure Run_With_Agent
     (Line   : String;
      Screen : in out Model_Runner.Presentation.Console;
      Agent  : Model_Runner.Framework.Work.Agent_Runner'Class;
      Status : out Natural)
   is
      Ignored : constant Natural := Pres.First_Failure (Screen);
      pragma Unreferenced (Ignored);
   begin
      Last_Status := 0;
      Run (Line, Screen, Agent);
      Status := Natural'Max (Pres.First_Failure (Screen), Last_Status);
   end Run_With_Agent;

end Model_Runner.CLI.Project_Commands;
