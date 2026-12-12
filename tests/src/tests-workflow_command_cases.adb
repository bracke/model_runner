with AUnit.Assertions; use AUnit.Assertions;
with AUnit.Test_Cases;
with Ada.Directories;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada.Text_IO;
with Hostkit.Host;
with Model_Runner.CLI.Options;
with Model_Runner.CLI.Completion;
with Model_Runner.CLI.Project_Commands;
with Model_Runner.Errors;
with Model_Runner.Framework;
with Model_Runner.Framework.Configurations;
with Model_Runner.Framework.Consistency;
with Model_Runner.Framework.Intent;
with Model_Runner.Framework.Records;
with Model_Runner.Framework.Results;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Tasks;
with Model_Runner.Framework.Templates;
with Model_Runner.Framework.Transitions;
with Model_Runner.Framework.Work;
with Model_Runner.Framework.Workspaces;
with Model_Runner.Localization;
with Model_Runner.Platform;
with Model_Runner.Presentation;
with Version.Init;
with Version.Config;
with Version.Repository;
with Version.Stage;
with Version.Write;

package body Tests.Workflow_Command_Cases is
   package D renames Ada.Directories;
   package E renames Model_Runner.Errors;
   package F renames Model_Runner.Framework;
   package Cf renames Model_Runner.Framework.Configurations;
   package Nt renames Model_Runner.Framework.Intent;
   package R renames Model_Runner.Framework.Records;
   package Rs renames Model_Runner.Framework.Results;
   package S renames Model_Runner.Framework.Stores;
   package Tk renames Model_Runner.Framework.Tasks;
   package Tp renames Model_Runner.Framework.Templates;
   package Tr renames Model_Runner.Framework.Transitions;
   package Ws renames Model_Runner.Framework.Workspaces;
   LF : constant Character := ASCII.LF;
   Calls : Natural := 0;
   Catalog : aliased Model_Runner.Localization.Catalog;
   Catalog_Opened : Boolean := False;
   Before_Body : constant String :=
     "package body Hello is" & LF
     & "   function Value return Integer is (0); -- original" & LF & "end Hello;" & LF;
   Fixed_Body : constant String :=
     "package body Hello is" & LF
     & "   function Value return Integer is (1); -- fixed" & LF & "end Hello;" & LF;

   procedure Check (Status : E.Error_Info; Context : String) is
   begin
      Assert (E.Is_Ok (Status), Context & ": " & E.Diagnostic_Code (Status.Code)
              & " " & E.Text_Of (Status, "detail"));
   end Check;

   procedure Put (Path, Text : String) is
      File : Ada.Text_IO.File_Type;
   begin
      Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Path);
      Ada.Text_IO.Put (File, Text);
      Ada.Text_IO.Close (File);
   end Put;

   function Read (Path : String) return String is
      File : Ada.Text_IO.File_Type;
      Text : Unbounded_String;
   begin
      Ada.Text_IO.Open (File, Ada.Text_IO.In_File, Path);
      while not Ada.Text_IO.End_Of_File (File) loop
         Append (Text, Ada.Text_IO.Get_Line (File) & LF);
      end loop;
      Ada.Text_IO.Close (File);
      return To_String (Text);
   end Read;

   type Controlled_Agent is new Model_Runner.Framework.Work.Agent_Runner with record
      Write_Body : Boolean := True;
      Report : Unbounded_String;
      Content : Unbounded_String;
   end record;
   overriding procedure Run
     (Self : Controlled_Agent; Prompt_Path, Project : String;
      Answer : out Unbounded_String; Status : out E.Error_Info);
   overriding procedure Run
     (Self : Controlled_Agent; Prompt_Path, Project : String;
      Answer : out Unbounded_String; Status : out E.Error_Info)
   is
      pragma Unreferenced (Prompt_Path);
   begin
      Calls := Calls + 1;
      if Self.Write_Body then
         Put (Project & "/src/hello.adb", To_String (Self.Content));
      end if;
      Answer := Self.Report;
      Status := E.Success;
   end Run;

   function Fresh
     (Leaf        : String;
      Apart       : Boolean := True;
      Policy      : String := "";
      Integration : String := "manual";
      Repository  : Boolean := True) return String
   is
      Root : constant String := D.Full_Name
        ("obj/workflow-command-fixtures/" & Leaf & "-"
         & Ada.Strings.Fixed.Trim (Integer'Image (Hostkit.Host.Own_Process_Id), Ada.Strings.Both));
      Store : S.Store;
      Status : E.Error_Info;
      Registry : Tp.Registry;
      Template : Tp.Template;
      Composed : Tp.Composition;
      Given : Cf.Value_Maps.Map;
      Planned : Cf.Plan;
      Done : Cf.Outcome;
   begin
      Calls := 0;
      if D.Exists (Root) then
         D.Delete_Tree (Root);
      end if;
      D.Create_Path (Root & "/src");
      Put (Root & "/src/hello.ads",
           "package Hello is" & LF & "   function Value return Integer;" & LF & "end Hello;" & LF);
      Put (Root & "/src/hello.adb", Before_Body);
      if Repository then
         Version.Init.Init (Root);
      end if;
      Tp.Parse
        ("template = workflow-contract" & LF & "name = Workflow contract" & LF
         & "description = Independent native command checks" & LF & "version = 1" & LF
         & "task_kind implementation = component, notes?" & LF & "task_kind analysis = notes?" & LF
         & "set components = core" & LF & "map component.core = roots=src/" & LF
         & "scalar task.profile.implementation = checks" & LF & "scalar verification.default = checks" & LF
         & "set execution.allowed = grep" & LF & "profile checks = Oracle: grep -F fixed src/hello.adb" & LF
         & "scalar work.isolation = " & (if Apart then "workspace" else "project") & LF
         & "scalar work.backend = copy" & LF & "scalar work.integrate = " & Integration & LF & Policy,
         "memory", Template, Status);
      Check (Status, "parse workflow fixture");
      Tp.Add (Registry, Template);
      Tp.Compose (Registry, "workflow-contract", Composed, Status);
      Check (Status, "compose workflow fixture");
      Cf.Prepare (Composed, Root, Given, Planned, Status);
      Check (Status, "prepare workflow fixture");
      Cf.Initialize (Store, Root, Planned, Done, Status);
      Check (Status, "initialize workflow fixture");
      declare
         Findings : constant Model_Runner.Framework.Consistency.Finding_List :=
           Model_Runner.Framework.Consistency.Check (Store);
      begin
         Assert (Model_Runner.Framework.Consistency.Length (Findings) = 0,
                 "fresh workflow fixture is inconsistent");
      end;
      S.Close (Store);
      return Root;
   exception
      when others =>
         S.Close (Store);
         raise;
   end Fresh;

   function Issue
     (Root, Line : String; Write_Body : Boolean := True;
      Report : String := "status: done" & LF & "summary: Changed the fixture value." & LF
                         & "changed_files: src/hello.adb";
      Content : String := Fixed_Body) return String
   is
      Screen : Model_Runner.Presentation.Console;
      Agent : constant Controlled_Agent :=
        (Write_Body, To_Unbounded_String (Report), To_Unbounded_String (Content));
      Previous : constant String := D.Current_Directory;
      Output : Ada.Text_IO.File_Type;
   begin
      if not Catalog_Opened then
         Model_Runner.Localization.Open (Catalog, Model_Runner.Platform.Catalog_Path, "en");
         Catalog_Opened := True;
      end if;
      Model_Runner.Presentation.Open
        (Screen, Catalog'Unchecked_Access, Model_Runner.CLI.Options.Color_Never,
         (Output_Is_Terminal => False, Error_Is_Terminal => False,
          Input_Is_Terminal => False, Colour_Suppressed => True), Model_Runner.CLI.Options.Normal);
      D.Set_Directory (Root);
      Ada.Text_IO.Create (Output, Ada.Text_IO.Out_File, Root & "-said.txt");
      Ada.Text_IO.Set_Output (Output);
      Ada.Text_IO.Set_Error (Output);
      Model_Runner.CLI.Project_Commands.Run (Line, Screen, Agent);
      Ada.Text_IO.Set_Output (Ada.Text_IO.Standard_Output);
      Ada.Text_IO.Set_Error (Ada.Text_IO.Standard_Error);
      Ada.Text_IO.Close (Output);
      D.Set_Directory (Previous);
      return Read (Root & "-said.txt");
   exception
      when others =>
         Ada.Text_IO.Set_Output (Ada.Text_IO.Standard_Output);
         Ada.Text_IO.Set_Error (Ada.Text_IO.Standard_Error);
         if Ada.Text_IO.Is_Open (Output) then
            Ada.Text_IO.Close (Output);
         end if;
         D.Set_Directory (Previous);
         raise;
   end Issue;

   procedure Say (Root, Line, Contains : String := "") is
      Said : constant String := Issue (Root, Line);
   begin
      Assert (Ada.Strings.Fixed.Index (Said, "MR-INTERNAL-") = 0,
              "command raised an internal diagnostic: " & Line & LF & Said);
      Assert (Contains = "" or else Ada.Strings.Fixed.Index (Said, Contains) > 0,
              "command lost its result: " & Line & LF & Said);
   end Say;

   function Task_State (Root : String; Id : String := "TASK-001") return String is
      Store : S.Store;
      Recovery : S.Recovery_Report;
      Status : E.Error_Info;
      State : Unbounded_String;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "reopen workflow task");
      State := To_Unbounded_String (Tk.State_Of (Store, Id));
      S.Close (Store);
      return To_String (State);
   end Task_State;

   function Workspace_Path (Root : String) return String is
      Store : S.Store;
      Recovery : S.Recovery_Report;
      Status : E.Error_Info;
      Place : Ws.Workspace;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "reopen workflow workspace");
      Ws.Read (Store, Ws.Active_For (Store, "TASK-001"), Place, Status);
      S.Close (Store);
      Check (Status, "read workflow workspace");
      return To_String (Place.Path);
   end Workspace_Path;

   procedure Manual_Integration (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Root : constant String := Fresh ("manual-integration");
   begin
      Say (Root, "/task new Change return kind=implementation component=core", "TASK-001");
      Say (Root, "/work TASK-001", "TASK-001");
      Assert (Calls = 0 and then Task_State (Root) = "candidate",
              "a work command implicitly approved a candidate");
      Say (Root, "/task accept TASK-001");
      Say (Root, "/work TASK-001", "TASK-001");
      Assert (Calls = 1 and then Task_State (Root) = "verification",
              "manual work did not wait for integration");
      Assert (Read (Root & "/src/hello.adb") = Before_Body,
              "workspace work changed the project before integration");
      Assert (Read (Workspace_Path (Root) & "/src/hello.adb") = Fixed_Body,
              "the workspace lost the agent's exact change");
      for Line of F.Name_Lists.Vector'
        (["/task show TASK-001", "/task audit TASK-001", "/task diff TASK-001", "/state"])
      loop
         Say (Root, Line);
         Assert (Read (Root & "/src/hello.adb") = Before_Body and then Calls = 1,
                 "displaying pending work integrated it or invoked another agent");
      end loop;
      Say (Root, "/task verify TASK-001");
      Assert (Read (Root & "/src/hello.adb") = Before_Body
              and then Read (Workspace_Path (Root) & "/src/hello.adb") = Fixed_Body
              and then Task_State (Root) = "verification",
              "explicit workspace verification installed work or changed its standing");
      Say (Root, "/task integrate TASK-001 unexpected", "MR-");
      Assert (Read (Root & "/src/hello.adb") = Before_Body and then Task_State (Root) = "verification",
              "an invalid integration request changed the project or task");
      for Line of F.Name_Lists.Vector'
        (["/task accept TASK-001", "/task complete TASK-001", "/task cancel TASK-001", "/task reopen TASK-001",
          "/task move TASK-001 failed rejected-by-operator"])
      loop
         Say (Root, Line, "MR-");
         Assert (Read (Root & "/src/hello.adb") = Before_Body
                 and then Read (Workspace_Path (Root) & "/src/hello.adb") = Fixed_Body
                 and then Task_State (Root) = "verification",
                 "a refused transition discarded or installed pending checked work: " & Line);
      end loop;
      Say (Root, "/task integrate", "/task integrate TASK-001");
      Say (Root, "/task integrate TASK-001 anyway", "TASK-001");
      Assert (Task_State (Root) = "complete" and then Read (Root & "/src/hello.adb") = Fixed_Body,
              "explicit conflict-free integration did not install checked work");
      Say (Root, "/task integrate TASK-001");
      Say (Root, "/task verify TASK-001");
      Say (Root, "/task complete TASK-001", "already");
      Assert (Calls = 1 and then Read (Root & "/src/hello.adb") = Fixed_Body,
              "repeating integration or completion invoked work or changed its result");
      declare
         Waiting_Root : constant String := Fresh ("multiple-waiting-integrations");
         Said         : Unbounded_String;
      begin
         Say (Waiting_Root, "/task new First return kind=implementation component=core", "TASK-001");
         Say (Waiting_Root, "/task new Second return kind=implementation component=core", "TASK-002");
         for Id of F.Name_Lists.Vector'(["TASK-001", "TASK-002"]) loop
            Say (Waiting_Root, "/task accept " & Id);
            Say (Waiting_Root, "/work " & Id, Id);
         end loop;
         Said := To_Unbounded_String (Issue (Waiting_Root, "/task integrate"));
         Assert (Ada.Strings.Fixed.Index (To_String (Said), "TASK-001") > 0
                 and then Ada.Strings.Fixed.Index (To_String (Said), "TASK-002") > 0
                 and then Ada.Strings.Fixed.Index (To_String (Said), "/task integrate all") > 0,
                 "an ambiguous integration request did not name both waiting tasks and the bulk action");
         Assert (Task_State (Waiting_Root, "TASK-001") = "verification"
                 and then Task_State (Waiting_Root, "TASK-002") = "verification"
                 and then Read (Waiting_Root & "/src/hello.adb") = Before_Body,
                 "an ambiguous integration request changed waiting work or the project");
      end;
      declare
         Cancel_Root : constant String := Fresh ("cancel-waiting-integration");
      begin
         Say (Cancel_Root, "/task new Cancel pending return kind=implementation component=core", "TASK-001");
         Say (Cancel_Root, "/task accept TASK-001");
         Say (Cancel_Root, "/work TASK-001");
         Say (Cancel_Root, "/task cancel TASK-001 anyway", "given-up-TASK-001");
         Assert (Task_State (Cancel_Root) = "cancelled"
                 and then Read (Cancel_Root & "/src/hello.adb") = Before_Body,
                 "explicit cancellation installed pending workspace work or lost its final state");
      end;
      declare
         Failed_Root : constant String := Fresh ("fail-waiting-integration");
      begin
         Say (Failed_Root, "/task new Fail pending return kind=implementation component=core", "TASK-001");
         Say (Failed_Root, "/task accept TASK-001");
         Say (Failed_Root, "/work TASK-001");
         Say (Failed_Root, "/task move TASK-001 failed anyway", "given-up-TASK-001");
         Assert (Task_State (Failed_Root) = "failed"
                 and then Read (Failed_Root & "/src/hello.adb") = Before_Body,
                 "explicit failure installed pending workspace work or lost its final state");
      end;
      declare
         No_Change_Root : constant String := Fresh ("no-change-integration");
         Said           : Unbounded_String;
      begin
         Say (No_Change_Root, "/task new Confirm no change kind=implementation component=core", "TASK-001");
         Say (No_Change_Root, "/task accept TASK-001");
         Said := To_Unbounded_String
           (Issue
              (No_Change_Root, "/work TASK-001", Write_Body => False,
               Report => "status: done" & LF & "summary: No source change was needed." & LF & "changed_files:"));
         Assert (Task_State (No_Change_Root) = "verification"
                 and then Read (No_Change_Root & "/src/hello.adb") = Before_Body,
                 "a no-change worker completed or changed the project before integration: " & To_String (Said));
         Said := To_Unbounded_String (Issue (No_Change_Root, "/task integrate TASK-001"));
         Assert (Task_State (No_Change_Root) = "failed"
                 and then Read (No_Change_Root & "/src/hello.adb") = Before_Body
                 and then Ada.Strings.Fixed.Index (To_String (Said), "took in nothing") > 0
                 and then Ada.Strings.Fixed.Index (To_String (Said), "did not pass") > 0,
                 "no-change integration lost its failed recheck or project boundary: " & To_String (Said));
         Said := To_Unbounded_String (Issue (No_Change_Root, "/task complete TASK-001"));
         Assert (Task_State (No_Change_Root) = "failed"
                 and then Read (No_Change_Root & "/src/hello.adb") = Before_Body
                 and then Ada.Strings.Fixed.Index (To_String (Said), "stays failed") > 0,
                 "manual completion bypassed the failed no-change recheck: " & To_String (Said));
      end;
   end Manual_Integration;

   procedure Conflicts_Preserve_Project (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Root : constant String := Fresh ("integration-conflict");
      Project_Edit : constant String :=
        "package body Hello is" & LF
        & "   function Value return Integer is (2); -- person's edit" & LF & "end Hello;" & LF;
      Resolved : constant String :=
        "package body Hello is" & LF
        & "   function Value return Integer is (3); -- fixed with person's edit" & LF & "end Hello;" & LF;
   begin
      Say (Root, "/task new Join return kind=implementation component=core", "TASK-001");
      Say (Root, "/task accept TASK-001");
      Say (Root, "/work TASK-001");
      Assert (Task_State (Root) = "verification", "conflict fixture did not wait for integration");
      Put (Root & "/src/hello.adb", Project_Edit);
      declare
         Space : constant String := Workspace_Path (Root);
      begin
         Say (Root, "/task integrate TASK-001", "MR-");
         Say (Root, "/task complete TASK-001", "MR-");
         Assert (Read (Root & "/src/hello.adb") = Project_Edit
                 and then Read (Space & "/src/hello.adb") = Fixed_Body,
                 "a conflict overwrote the project or discarded the workspace");
         Say (Root, "/task diff TASK-001", "hello.adb");
         Say (Root, "/task integrate TASK-001 resolved", "MR-");
         Assert (Read (Root & "/src/hello.adb") = Project_Edit,
                 "an unresolved file was accepted merely because resolved was typed");
         Put
           (Space & "/src/hello.adb",
            "<<<<<<< workspace" & LF & Fixed_Body & "=======" & LF & Project_Edit & ">>>>>>> project" & LF);
         Say (Root, "/task integrate TASK-001 resolved", "MR-");
         Assert (Read (Root & "/src/hello.adb") = Project_Edit
                 and then Task_State (Root) = "verification",
                 "a file retaining conflict markers was integrated or lost its waiting state");
         Put (Space & "/src/hello.adb", Resolved);
         Say (Root, "/task integrate TASK-001 resolved", "TASK-001");
         Assert (Read (Root & "/src/hello.adb") = Resolved and then Task_State (Root) = "complete",
                 "explicitly settled checked work was not integrated");
         Assert (Calls = 1, "integration resolution silently reran the agent");
      end;
      declare
         Merged_Root : constant String := Fresh ("integration-clean-merge");
         Project_Tail : constant String := Before_Body & "-- person's trailing note" & LF;
      begin
         Say (Merged_Root, "/task new Merge independent edits kind=implementation component=core", "TASK-001");
         Say (Merged_Root, "/task accept TASK-001");
         Say (Merged_Root, "/work TASK-001");
         Put (Merged_Root & "/src/hello.adb", Project_Tail);
         Say (Merged_Root, "/task integrate TASK-001", "TASK-001");
         Assert (Task_State (Merged_Root) = "complete"
                 and then Ada.Strings.Fixed.Index (Read (Merged_Root & "/src/hello.adb"), "fixed") > 0
                 and then Ada.Strings.Fixed.Index
                   (Read (Merged_Root & "/src/hello.adb"), "person's trailing note") > 0,
                 "a clean three-way merge lost the workspace or project-side edit");
      end;
      declare
         Forced_Root : constant String := Fresh ("integration-conflict-anyway");
         Store       : S.Store;
         Recovery    : S.Recovery_Report;
         Status      : E.Error_Info;
      begin
         Say (Forced_Root, "/task new Force checked return kind=implementation component=core", "TASK-001");
         Say (Forced_Root, "/task accept TASK-001");
         Say (Forced_Root, "/work TASK-001");
         Put (Forced_Root & "/src/hello.adb", Project_Edit);
         Say (Forced_Root, "/task integrate TASK-001", "MR-");
         Say (Forced_Root, "/task integrate TASK-001 resolved anyway", "replaced-TASK-001");
         Assert (Task_State (Forced_Root) = "complete"
                 and then Read (Forced_Root & "/src/hello.adb") = Fixed_Body
                 and then Calls = 1,
                 "forced integration did not install checked work exactly once");
         S.Open (Store, Forced_Root, Recovery, Status);
         Check (Status, "open forced-integration copies");
         Assert ((for some Name of Ws.Kept_Copies (Store) =>
                    Ada.Strings.Fixed.Index (Name, "replaced-TASK-001-") = Name'First),
                 "forced integration did not retain the displaced project edit");
         S.Close (Store);
      exception
         when others =>
            S.Close (Store);
            raise;
      end;
   end Conflicts_Preserve_Project;

   procedure Issue_Triage_Preserves_Evidence (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      use type Rs.Result;
      Root : constant String := Fresh ("issue-triage", Apart => False);
      Store : S.Store;
      Change : S.Transaction;
      Recovery : S.Recovery_Report;
      Status : E.Error_Info;
      Items : array (1 .. 3) of Rs.Result;
      Original_Config : Unbounded_String;

      procedure Open is
      begin
         S.Open (Store, Root, Recovery, Status);
         Check (Status, "reopen issue triage");
      end Open;

      procedure Lists (First_Open, Second_Open : Boolean) is
         Opened, Dismissed : F.Name_Lists.Vector;
         Back : Rs.Result;
      begin
         Open;
         Opened := Model_Runner.CLI.Project_Commands.Open_Issues (Store);
         Dismissed := Model_Runner.CLI.Project_Commands.Dismissed_Issues (Store);
         Assert (Opened.Contains (To_String (Items (1).Id)) = First_Open
                 and then Opened.Contains (To_String (Items (2).Id)) = Second_Open,
                 "triage changed the wrong open issue");
         Assert (Dismissed.Contains (To_String (Items (1).Id)) = not First_Open
                 and then Dismissed.Contains (To_String (Items (2).Id)) = not Second_Open,
                 "triage lost the explicit dismissed state");
         for Item of Items loop
            Rs.Read (Store, To_String (Item.Id), Back, Status);
            Check (Status, "read retained triage evidence");
            Assert (Back = Item, "triage rewrote retained result content or provenance");
         end loop;
         Assert (Tk.List (Store).Is_Empty and then Calls = 0,
                 "triage implicitly created or invoked work");
         Assert (R.Serialize (Cf.Required (Store)) = To_String (Original_Config),
                 "triage changed configuration or authority");
         S.Close (Store);
      end Lists;
   begin
      Open;
      Original_Config := To_Unbounded_String (R.Serialize (Cf.Required (Store)));
      for Index in Items'Range loop
         Items (Index) :=
           (Kind => (if Index < 3 then Rs.Diagnostic else Rs.Analysis),
            Producer => To_Unbounded_String ("independent-fixture"),
            Summary => To_Unbounded_String ("Issue " & Integer'Image (Index)),
            Payload => To_Unbounded_String ("Retained evidence " & Integer'Image (Index)),
            Provenance => To_Unbounded_String ("fixture-source-" & Integer'Image (Index)), others => <>);
         if Index = 3 then
            Items (Index).References := Items (1).Id & LF & Items (2).Id;
            Items (Index).Provenance := To_Unbounded_String ("fixture-source-3#retained-output");
            --  A check log can be much larger than its summary. Retain the
            --  actual bytes while the operator's view folds repeated lines.
            Append (Items (Index).Payload, LF);
            for Line in 1 .. 7_000 loop
               Append (Items (Index).Payload, "Repeated retained output." & LF);
               if Line = 3_500 then
                  Append (Items (Index).Payload, "A distinct retained boundary." & LF);
               end if;
            end loop;
         end if;
         Rs.Add (Store, Change, Items (Index), Status);
         Check (Status, "stage triage evidence");
      end loop;
      S.Commit (Store, Change, Status);
      Check (Status, "commit triage evidence");
      S.Close (Store);
      Lists (True, True);
      declare
         Short : constant String := Issue (Root, "/result " & To_String (Items (3).Id));
         Whole : constant String := Issue (Root, "/result " & To_String (Items (3).Id) & " full");
      begin
         Assert (Ada.Strings.Fixed.Index (Short, "bytes;") > 0
                 and then Ada.Strings.Fixed.Index (Short, "A distinct retained boundary.") = 0,
                 "the default result view eagerly exposed a large retained payload");
         Assert (Ada.Strings.Fixed.Index (Whole, "A distinct retained boundary.") > 0
                 and then Whole'Length < 16_384,
                 "the full result view lost unique output or did not fold repeated lines");
         Assert (Ada.Strings.Fixed.Index (Whole, To_String (Items (1).Id)) > 0
                 and then Ada.Strings.Fixed.Index (Whole, To_String (Items (2).Id)) > 0
                 and then Ada.Strings.Fixed.Index (Whole, "#retained-output") = 0,
                 "the result view lost evidence references or exposed a document's internal fragment");
         Lists (True, True);
      end;
      Say (Root, "/result", To_String (Items (1).Id));
      Say (Root, "/result dismiss " & To_String (Items (3).Id));
      Lists (True, True);
      Say (Root, "/result dismiss " & To_String (Items (1).Id), To_String (Items (1).Id));
      Lists (False, True);
      Say (Root, "/result dismissed", To_String (Items (1).Id));
      Say (Root, "/result dismiss " & To_String (Items (1).Id));
      Lists (False, True);
      Say (Root, "/result restore " & To_String (Items (1).Id) & " RES-NO-SUCH-ISSUE", "MR-");
      Lists (False, True);
      Say (Root, "/result restore " & To_String (Items (1).Id), To_String (Items (1).Id));
      Lists (True, True);
      Say (Root, "/result dismiss all");
      Lists (False, False);
      Say (Root, "/result restore all");
      Lists (True, True);
      Say (Root, "/result restore");
      Say (Root, "/result dismiss");
      Lists (True, True);

      Say (Root, "/result RES", "MR-");
      Lists (True, True);
      Say (Root, "/result dismiss " & To_String (Items (1).Id) & " " & To_String (Items (2).Id)
           & " " & To_String (Items (3).Id));
      Lists (False, False);
      Say (Root, "/result dismiss all");
      Lists (False, False);
      Say (Root, "/result restore RES", "MR-");
      Lists (False, False);
      Say (Root, "/result restore " & To_String (Items (3).Id), "not an issue");
      Lists (False, False);
      Say (Root, "/result restore " & To_String (Items (1).Id) & " " & To_String (Items (2).Id));
      Lists (True, True);
      Say (Root, "/result restore all");
      Lists (True, True);
      Say (Root, "/result dismiss all reason=ignored", "MR-");
      Lists (True, True);
      Say (Root, "/result dismiss " & To_String (Items (1).Id) & " " & To_String (Items (1).Id));
      Lists (False, True);
      Say (Root, "/result restore " & To_String (Items (1).Id));
      Lists (True, True);
   exception
      when others =>
         S.Close (Store);
         raise;
   end Issue_Triage_Preserves_Evidence;

   procedure Completion_Preserves_Authority (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package C renames Model_Runner.CLI.Completion;
      Root : constant String := Fresh ("completion-authority", Apart => False);
      Previous : constant String := D.Current_Directory;
      Store : S.Store;
      Recovery : S.Recovery_Report;
      Status : E.Error_Info;
      Original_Config, Original_Task : Unbounded_String;
      Defined : R.Item;

      procedure Offer (Before, Expected : String) is
         Candidates : constant F.Name_Lists.Vector := C.Candidates (Before);
         Listed : Unbounded_String;
      begin
         for Item of Candidates loop
            Append (Listed, Item & LF);
         end loop;
         Assert (Candidates.Contains (Expected),
                 "completion lost " & Expected & " for " & Before & LF & To_String (Listed));
         for Index in 2 .. Natural (Candidates.Length) loop
            Assert (Candidates (Index - 1) < Candidates (Index),
                    "completion is not sorted and unique: " & Before);
         end loop;
      end Offer;
   begin
      Say (Root, "/task new Preserve sources kind=implementation component=core", "TASK-001");
      Put (Root & "/src/space file.txt", "quoted path fixture" & LF);
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "read completion fixture");
      Original_Config := To_Unbounded_String (R.Serialize (Cf.Required (Store)));
      Tk.Definition (Store, "TASK-001", Defined, Status);
      Check (Status, "read completion task");
      Original_Task := To_Unbounded_String (R.Serialize (Defined));
      S.Close (Store);
      D.Set_Directory (Root);
      Offer ("/task show ", "TASK-001");
      Offer ("/task show 1", "TASK-001");
      Offer ("/task new title kind=", "kind=implementation");
      Offer ("/task edit TASK-001 component=", "component=core");
      Offer ("/task grant TASK-001 ", "write_source");
      Offer ("/task withhold TASK-001 ", "read_source");
      Offer ("/reconfigure scalar.verification.default=", "scalar.verification.default=checks");
      Offer ("/reconfigure remove set.components ", "core");
      Assert (not C.Candidates ("/reconfigure add set.components ").Contains ("core"),
              "completion offered an existing set member to add again");
      Offer ("/load src/space", """src/space file.txt""");
      Offer ("/load ""src/space", """src/space file.txt""");
      Offer ("/load" & ASCII.HT & "src/space", """src/space file.txt""");
      Assert (Ada.Strings.Fixed.Index (C.Described ("TASK-001"), "Preserve sources") > 0,
              "completion omitted the candidate's title");
      Assert (C.Described ("TASK-999") = "", "completion invented a task description");
      D.Set_Directory (Previous);
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "reopen completion fixture");
      Assert (R.Serialize (Cf.Required (Store)) = To_String (Original_Config),
              "completion changed permissions or configuration");
      Tk.Definition (Store, "TASK-001", Defined, Status);
      Check (Status, "reread completion task");
      Assert (R.Serialize (Defined) = To_String (Original_Task)
              and then Tk.State_Of (Store, "TASK-001") = "candidate" and then Calls = 0,
              "completion approved, edited or invoked work");
      S.Close (Store);
      Assert (Read (Root & "/src/hello.adb") = Before_Body,
              "completion changed its source fixture");
   exception
      when others =>
         S.Close (Store);
         D.Set_Directory (Previous);
         raise;
   end Completion_Preserves_Authority;

   procedure Verification_Failure_Requires_Repair (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Root : constant String := Fresh ("verification-repair", Apart => False);
      Wrong_Body : constant String :=
        "package body Hello is" & LF
        & "   function Value return Integer is (5); -- not yet verified" & LF & "end Hello;" & LF;
      Store : S.Store;
      Recovery : S.Recovery_Report;
      Status : E.Error_Info;

      function Field (Area : F.Area; Id, Key : String) return String is
         Value : R.Item;
         Text : Unbounded_String;
      begin
         S.Open (Store, Root, Recovery, Status);
         Check (Status, "open verification history");
         S.Read (Store, Area, Id, Value, Status);
         Check (Status, "read verification history " & Id);
         Text := To_Unbounded_String (R.Get (Value, Key));
         S.Close (Store);
         return To_String (Text);
      end Field;

      function Evidence_Count return Natural is
         Count : Natural;
      begin
         S.Open (Store, Root, Recovery, Status);
         Check (Status, "open verification count");
         Count := Natural (S.Names (Store, F.Verification_Area).Length);
         S.Close (Store);
         return Count;
      end Evidence_Count;
   begin
      Say (Root, "/task new Repair checked return kind=implementation component=core", "TASK-001");
      Say (Root, "/task accept TASK-001");
      declare
         Said : constant String := Issue (Root, "/work TASK-001", Content => Wrong_Body);
      begin
         Assert (Ada.Strings.Fixed.Index (Said, "MR-INTERNAL-") = 0,
                 "failed verification raised an internal diagnostic: " & Said);
      end;
      Assert (Calls = 1 and then Task_State (Root) = "failed",
              "the agent's done claim bypassed independent failing checks");
      Assert (Field (F.Verification_Area, "VER-000001", "passed") = "false",
              "the independent verifier did not retain the actual failed outcome");
      Assert (Read (Root & "/src/hello.adb") = Wrong_Body,
              "failed verification changed the project's actual source behind its record");
      for Line of F.Name_Lists.Vector'
        (["/task show TASK-001", "/task audit TASK-001", "/result VER-000001", "/work TASK-001"])
      loop
         Say (Root, Line);
         Assert (Calls = 1 and then Task_State (Root) = "failed",
                 "inspection or ineligible work silently retried a failed check");
      end loop;
      Say (Root, "/task verify TASK-001", "MR-");
      Assert (Calls = 1 and then Task_State (Root) = "failed"
              and then Evidence_Count = 1,
              "an ineligible verify command altered failed work or invented new evidence");
      Say (Root, "/task accept TASK-001");
      Assert (Task_State (Root) = "accepted" and then Calls = 1,
              "explicit reopening did not preserve the accepted work and its invocation count");
      Say (Root, "/work TASK-001", "TASK-001");
      Assert (Calls = 2 and then Task_State (Root) = "complete"
              and then Read (Root & "/src/hello.adb") = Fixed_Body,
              "explicit repair did not complete only after independently passing");
      Assert (Field (F.Verification_Area, "VER-000001", "passed") = "false"
              and then Field (F.Verification_Area, "VER-000002", "passed") = "true"
              and then Evidence_Count = 2,
              "repair rewrote failed verification history or lost the passing evidence");
      Assert (Field (F.Invocations_Area, "INV-000001", "task") = "TASK-001"
              and then Field (F.Invocations_Area, "INV-000002", "task") = "TASK-001",
              "repair lost the separate native invocation histories");
   exception
      when others =>
         S.Close (Store);
         raise;
   end Verification_Failure_Requires_Repair;

   procedure Batch_Work_Continues_After_Failure (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Root : constant String := Fresh ("batch-work", Apart => False);
      Wrong_Body : constant String :=
        "package body Hello is" & LF
        & "   function Value return Integer is (9); -- independently rejected" & LF & "end Hello;" & LF;
   begin
      Say (Root, "/task new First repair kind=implementation component=core", "TASK-001");
      Say (Root, "/task new Second repair kind=implementation component=core", "TASK-002");
      Say (Root, "/task accept TASK-001");
      Say (Root, "/task accept TASK-002");
      declare
         Said : constant String := Issue (Root, "/work all", Content => Wrong_Body);
      begin
         Assert (Ada.Strings.Fixed.Index (Said, "MR-INTERNAL-") = 0,
                 "a failing batch raised an internal diagnostic: " & Said);
         Assert (Calls = 2, "one failed task stopped the remaining accepted batch");
      end;
      Assert (Task_State (Root, "TASK-001") = "failed"
              and then Task_State (Root, "TASK-002") = "failed",
              "a failing batch lost one task's independent outcome");

      Say (Root, "/task accept TASK-001");
      Say (Root, "/task accept TASK-002");
      declare
         Said : constant String := Issue (Root, "/work all");
      begin
         Assert (Ada.Strings.Fixed.Index (Said, "MR-INTERNAL-") = 0,
                 "a repaired batch raised an internal diagnostic: " & Said);
         Assert (Calls = 4, "the repaired batch did not run each explicitly reopened task once");
      end;
      Assert (Task_State (Root, "TASK-001") = "complete"
              and then Task_State (Root, "TASK-002") = "complete"
              and then Read (Root & "/src/hello.adb") = Fixed_Body,
              "the repaired batch did not retain both passing outcomes");
      Say (Root, "/work all", "no task is ready");
      Assert (Calls = 4, "an empty batch invoked an agent");
   end Batch_Work_Continues_After_Failure;

   procedure Work_Refusals_Name_The_Way_On (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Root : constant String := Fresh ("work-refusals", Apart => False);

      procedure Refused (Line, Expected : String) is
         Said : constant String := Issue (Root, Line);
      begin
         Assert (Ada.Strings.Fixed.Index (Said, "MR-INTERNAL-") = 0,
                 "a work refusal raised an internal diagnostic: " & Line & LF & Said);
         Assert (Ada.Strings.Fixed.Index (Said, Expected) > 0,
                 "a work refusal did not name its way on: " & Line & LF & Said);
         Assert (Calls = 0, "a refused work request invoked an agent: " & Line);
      end Refused;
   begin
      Say (Root, "/task new Waiting task kind=implementation component=core", "TASK-001");
      Refused ("/work TASK-001", "/task accept TASK-001");
      Refused ("/work all", "candidate tasks waiting to be accepted");
      Say (Root, "/task accept TASK-001");

      Say (Root, "/task new Prerequisite kind=analysis", "TASK-002");
      Say (Root, "/task depend TASK-001 TASK-002");
      Refused ("/work TASK-001", "/task accept TASK-002");
      Say (Root, "/task reject TASK-002");
      Refused ("/work TASK-001", "reconsider");

      Say (Root, "/task new Cancelled task kind=analysis", "TASK-003");
      Say (Root, "/task accept TASK-003");
      Say (Root, "/task cancel TASK-003");
      Refused ("/work TASK-003", "/task reopen TASK-003");

      Say (Root, "/task new Rejected task kind=analysis", "TASK-004");
      Say (Root, "/task reject TASK-004");
      Refused ("/work TASK-004", "/task reconsider TASK-004");
   end Work_Refusals_Name_The_Way_On;

   procedure Task_Creation_Explains_Permission_Boundaries
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Root : constant String := Fresh
        ("task-creation-boundaries", Apart => False,
         Policy => "map permission.project.write_source = roots=src/" & LF
                   & "map permission.kind.implementation.write_source = roots=src/" & LF
                   & "map permission.kind.implementation.use_network =" & LF);

      function Task_Count return Natural is
         Store    : S.Store;
         Recovery : S.Recovery_Report;
         Status   : E.Error_Info;
         Count    : Natural;
      begin
         S.Open (Store, Root, Recovery, Status);
         Check (Status, "open task-creation boundary fixture");
         Count := Natural (Tk.List (Store).Length);
         S.Close (Store);
         return Count;
      exception
         when others =>
            S.Close (Store);
            raise;
      end Task_Count;

      procedure Refused (Line, Expected : String) is
         Before : constant Natural := Task_Count;
         Said   : constant String := Issue (Root, Line);
      begin
         Assert (Ada.Strings.Fixed.Index (Said, "MR-INTERNAL-") = 0,
                 "task creation raised an internal diagnostic: " & Line & LF & Said);
         Assert (Ada.Strings.Fixed.Index (Said, Expected) > 0,
                 "task creation did not explain its boundary: " & Line & LF & Said);
         Assert (Task_Count = Before, "a refused task-creation request reserved an identity: " & Line);
      end Refused;
   begin
      Refused ("/task new Prefix kind=implem", "implementation");
      Refused ("/task new Wrong component=cor kind=implementation", "core");
      Say (Root, "/task new Inherited kind=implementation component=core permissions=inherit", "TASK-001");

      declare
         Said : constant String := Issue
           (Root,
            "/task new Missing kind=implementation component=core "
            & """permissions=write_source: roots=src/missing/""");
      begin
         Assert (Ada.Strings.Fixed.Index (Said, "names a place the project has not") > 0
                 and then Ada.Strings.Fixed.Index (Said, "TASK-002") > 0,
                 "a missing permission root was neither explained nor retained as explicit intent: " & Said);
      end;

      declare
         Said : constant String := Issue
           (Root,
            "/task new Inherited kind=implementation component=core "
            & """permissions=write_source: roots=src/; use_network""");
      begin
         Assert (Ada.Strings.Fixed.Index (Said, "TASK-003") > 0
                 and then Ada.Strings.Fixed.Index (Said, "asks for more than") > 0
                 and then Ada.Strings.Fixed.Index (Said, "same title as TASK-001") > 0,
                 "a partially clipped task did not retain its usable authority or report its duplicate title: "
                 & Said);
      end;

      Refused
        ("/task new Outside kind=implementation component=core "
         & """permissions=write_source: roots=docs/""",
         "outside what its kind");
      Refused
        ("/task new Malformed kind=implementation component=core permissions=fly", "permissions");
      Refused
        ("/task new Empty kind=implementation component=core permissions=use_network",
         "leave it nothing");
      Refused ("/task grant TASK-001 write_sourc", "write_source");
      Refused ("/task withhold TASK-001 run_tes", "run_tests");
      Assert (Task_Count = 3, "task-creation refusals changed the successful identity sequence");
   end Task_Creation_Explains_Permission_Boundaries;

   procedure Automatic_Integration_Is_Still_Independent (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Root : constant String := Fresh
        ("automatic-integration",
         Policy      => "map permission.project.request_integration = on" & LF,
         Integration => "automatic");
      Store : S.Store;
      Recovery : S.Recovery_Report;
      Status : E.Error_Info;
   begin
      Say (Root, "/task new Integrate checked work kind=implementation component=core", "TASK-001");
      Say (Root, "/task accept TASK-001");
      Say (Root, "/work TASK-001", "TASK-001");
      Assert (Calls = 1 and then Task_State (Root) = "complete"
              and then Read (Root & "/src/hello.adb") = Fixed_Body,
              "automatic integration completed before independent checks or failed to install checked work");
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open automatic integration result");
      Assert (Ws.Active_For (Store, "TASK-001") = ""
              and then not S.Names (Store, F.Verification_Area).Is_Empty,
              "automatic integration left an active workspace or omitted independent evidence");
      S.Close (Store);
      Say (Root, "/task integrate TASK-001");
      Assert (Calls = 1 and then Read (Root & "/src/hello.adb") = Fixed_Body,
              "repeating integration reran completed work or changed its source");
   exception
      when others =>
         S.Close (Store);
         raise;
   end Automatic_Integration_Is_Still_Independent;

   procedure Bootstrap_Preserves_Human_Standing (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      use type Nt.Entity;
      Root : constant String := Fresh
        ("bootstrap-standing", Apart => False, Policy => "scalar bootstrap.import = candidate" & LF);
      Store : S.Store;
      Recovery : S.Recovery_Report;
      Status : E.Error_Info;
      First, Second, Accepted, Revised : Nt.Entity;
      Original_Config : Unbounded_String;

      function Document (Words : String) return String is
        ("---" & LF & "id: REQ-041" & LF & "title: Bounded reader" & LF
         & "status: approved" & LF & "---" & LF & "The reader SHALL " & Words & "." & LF);

      procedure Open is
      begin
         S.Open (Store, Root, Recovery, Status);
         Check (Status, "open document standing fixture");
      end Open;

      function Requirement (Id : String) return Nt.Entity is
         Value : Nt.Entity;
      begin
         Nt.Read (Store, Nt.Requirement, Id, Value, Status);
         Check (Status, "read document requirement " & Id);
         return Value;
      end Requirement;

      procedure Counted is
      begin
         Assert (Natural (Nt.List (Store, Nt.Requirement).Length) = 2,
                 "document selection duplicated a requirement or imported hidden/generated input");
         Assert (Tk.List (Store).Is_Empty and then Calls = 0,
                 "candidate document import approved or invoked work");
         Assert (R.Serialize (Cf.Required (Store)) = To_String (Original_Config),
                 "document import altered effective configuration or its authority");
      end Counted;
   begin
      D.Create_Path (Root & "/docs/nested");
      D.Create_Path (Root & "/docs/.hidden");
      D.Create_Path (Root & "/obj");
      D.Create_Path (Root & "/bin");
      Put (Root & "/docs/requirements.md", Document ("reject oversized input"));
      Put (Root & "/docs/nested/proposed.rst",
           ".. req:: REQ-042" & LF & "   :status: draft" & LF & LF
           & "   The reader SHALL retain input offsets." & LF);
      Put (Root & "/docs/.hidden/ignored.md",
           "# REQ-043 Hidden" & LF & "The reader SHALL import hidden files." & LF);
      Put (Root & "/obj/generated.md",
           "# REQ-044 Generated" & LF & "The reader SHALL import object files." & LF);
      Put (Root & "/bin/generated.md",
           "# REQ-045 Generated" & LF & "The reader SHALL import executable output." & LF);
      Open;
      Original_Config := To_Unbounded_String (R.Serialize (Cf.Required (Store)));
      S.Close (Store);
      Say (Root, "/bootstrap . docs/requirements.md docs/**/*.rst");
      Open;
      First := Requirement ("REQ-041");
      Second := Requirement ("REQ-042");
      Assert (To_String (First.State) = "candidate" and then To_String (Second.State) = "candidate",
              "document wording bypassed the project's candidate import policy");
      Assert (To_String (First.Title) = "Bounded reader"
              and then Ada.Strings.Fixed.Index (To_String (First.Provenance), "docs/requirements.md") > 0,
              "document import lost its explicit identity or exact source binding");
      Counted;
      S.Close (Store);
      Say (Root, "/bootstrap docs/requirements.md docs");
      Open;
      Assert (Requirement ("REQ-041") = First and then Requirement ("REQ-042") = Second,
              "repeated unchanged import revised or reapproved the source's requirements");
      Counted;
      S.Close (Store);
      Say (Root, "/req accept REQ-041", "REQ-041");
      Open;
      Accepted := Requirement ("REQ-041");
      Assert (To_String (Accepted.State) = "accepted", "explicit human acceptance did not persist");
      S.Close (Store);
      Put (Root & "/docs/requirements.md", Document ("allow oversized input"));
      Say (Root, "/bootstrap docs/requirements.md");
      Open;
      Assert (Requirement ("REQ-041") = Accepted,
              "a changed document silently replaced a human-accepted requirement");
      Assert (not Model_Runner.CLI.Project_Commands.Open_Issues (Store).Is_Empty,
              "a changed accepted requirement was ignored without actionable retained evidence");
      Assert (R.Serialize (Cf.Required (Store)) = To_String (Original_Config) and then Calls = 0,
              "changed document input altered authority or invoked a model");
      S.Close (Store);

      --  The explicit human handoff takes the changed words from the exact
      --  imported source. Repeating it is idempotent, and losing the source
      --  cannot rewrite the last accepted revision.
      Say (Root, "/req revise REQ-041 from-document", "REQ-041");
      Open;
      Revised := Requirement ("REQ-041");
      Assert (Revised.Revision > Accepted.Revision
              and then Ada.Strings.Fixed.Index (To_String (Revised.Text), "allow oversized input") > 0,
              "explicit document revision did not take the changed imported words");
      S.Close (Store);
      Say (Root, "/req revise REQ-041 from-document");
      Open;
      Assert (Requirement ("REQ-041") = Revised,
              "repeating an unchanged document revision appended another revision");
      S.Close (Store);
      D.Delete_File (Root & "/docs/requirements.md");
      Say (Root, "/req revise REQ-041 from-document", "MR-");
      Open;
      Assert (Requirement ("REQ-041") = Revised,
              "a missing imported document changed the retained requirement");
      S.Close (Store);
   exception
      when others =>
         S.Close (Store);
         raise;
   end Bootstrap_Preserves_Human_Standing;

   procedure Kept_Work_Retains_Approval (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Root : constant String := Fresh ("kept-work-approval");
      Store : S.Store;
      Recovery : S.Recovery_Report;
      Status : E.Error_Info;
      Copy_Name : Unbounded_String;

      procedure Open is
      begin
         S.Open (Store, Root, Recovery, Status);
         Check (Status, "open kept work");
      end Open;
   begin
      Say (Root, "/task new Keep checked return kind=implementation component=core", "TASK-001");
      Say (Root, "/task accept TASK-001");
      Say (Root, "/work TASK-001");
      Assert (Calls = 1 and then Task_State (Root) = "verification",
              "kept-work fixture did not wait for integration");
      Say (Root, "/task integrate", "/task integrate TASK-001");
      Say (Root, "/task integrate TASK-001 discard", "TASK-001");
      Assert (Task_State (Root) = "accepted" and then Calls = 1
              and then Read (Root & "/src/hello.adb") = Before_Body,
              "discarding pending workspace work altered the project or completed the task");
      Open;
      declare
         Copies : constant F.Name_Lists.Vector := Ws.Kept_Copies (Store);
      begin
         Assert (Natural (Copies.Length) = 1, "discarded work did not retain exactly one named copy");
         Copy_Name := To_Unbounded_String (Copies.First_Element);
         Assert (Ws.Kept_Files (Store, To_String (Copy_Name)).Contains ("src/hello.adb"),
                 "the retained copy lost its changed file");
      end;
      S.Close (Store);
      Say (Root, "/task integrate TASK-001 discard", "nothing to discard");
      Say (Root, "/task kept", To_String (Copy_Name));
      Say (Root, "/task kept list", To_String (Copy_Name));
      Say (Root, "/task kept diff", "one of");
      Say (Root, "/task kept diff " & To_String (Copy_Name), "hello.adb");
      Say (Root, "/task kept diff 1", "hello.adb");
      Assert (Read (Root & "/src/hello.adb") = Before_Body and then Task_State (Root) = "accepted",
              "listing a retained copy restored or approved it");
      Say (Root, "/task kept restore " & To_String (Copy_Name), "hello.adb");
      Assert (Read (Root & "/src/hello.adb") = Fixed_Body
              and then Task_State (Root) = "accepted" and then Calls = 1,
              "explicit restoration changed approval or invoked an agent");
      Open;
      Assert (Ws.Was_Restored (Store, To_String (Copy_Name)),
              "restoration did not retain its native provenance");
      S.Close (Store);
      Say (Root, "/task kept restore " & To_String (Copy_Name));
      Assert (Read (Root & "/src/hello.adb") = Fixed_Body and then Calls = 1,
              "repeated restoration changed the retained work");

      --  A later discarded attempt leaves a second copy for the same task.
      --  Task aliases must then refuse an ambiguous diff or restore, while
      --  an explicit task-wide drop names and removes both copies.
      Put (Root & "/src/hello.adb", Before_Body);
      Say (Root, "/work TASK-001");
      Assert (Calls = 2 and then Task_State (Root) = "verification",
              "the repeated kept-work fixture did not wait for integration");
      Say (Root, "/task integrate TASK-001 discard", "TASK-001");
      Open;
      Assert (Natural (Ws.Kept_Copies (Store).Length) = 2,
              "two discarded attempts did not retain two independently named copies");
      S.Close (Store);
      Say (Root, "/task kept list", "TASK-001");
      Say (Root, "/task kept diff TASK-001", "several kept copies");
      Say (Root, "/task kept restore TASK-001", "several kept copies");
      Say (Root, "/task kept drop TASK-001");
      Open;
      Assert (Ws.Kept_Copies (Store).Is_Empty,
              "explicit task-wide drop left one of its retained copies available");
      S.Close (Store);
      Say (Root, "/task kept drop all");
      Assert (Read (Root & "/src/hello.adb") = Before_Body and then Task_State (Root) = "accepted",
              "dropping a retained copy deleted project source or certified its task");

      --  A later copy can also be discarded through the explicit project-wide
      --  form, without changing the project or the task's approval.
      Say (Root, "/work TASK-001");
      Assert (Calls = 3 and then Task_State (Root) = "verification",
              "the project-wide kept-work fixture did not wait for integration");
      Say (Root, "/task integrate TASK-001 discard", "TASK-001");
      Say (Root, "/task kept drop all");
      Open;
      Assert (Ws.Kept_Copies (Store).Is_Empty,
              "explicit project-wide drop left retained work available");
      S.Close (Store);
      Say (Root, "/task kept restore no-such-copy", "MR-");
      Assert (Read (Root & "/src/hello.adb") = Before_Body and then Calls = 3,
              "unknown retained work changed the project or invoked an agent");
   exception
      when others =>
         S.Close (Store);
         raise;
   end Kept_Work_Retains_Approval;

   procedure Manual_Completion_Requires_Evidence (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Root : constant String := Fresh ("manual-completion-evidence", Apart => False);
      Store : S.Store;
      Recovery : S.Recovery_Report;
      Status : E.Error_Info;

      function Passed (Id : String) return String is
         Value : R.Item;
         Result : Unbounded_String;
      begin
         S.Open (Store, Root, Recovery, Status);
         Check (Status, "open manual-completion evidence");
         S.Read (Store, F.Verification_Area, Id, Value, Status);
         Check (Status, "read manual-completion evidence");
         Result := To_Unbounded_String (R.Get (Value, "passed"));
         S.Close (Store);
         return To_String (Result);
      end Passed;
   begin
      Say (Root, "/task new Complete by hand kind=implementation component=core", "TASK-001");
      Say (Root, "/task accept TASK-001");
      Say (Root, "/task complete TASK-001");
      Assert (Task_State (Root) /= "complete" and then Passed ("VER-000001") = "false",
              "manual completion bypassed an independently failing check");
      Assert (Calls = 0 and then Read (Root & "/src/hello.adb") = Before_Body,
              "manual completion invoked an agent or rewrote source");
      Put (Root & "/src/hello.adb", Fixed_Body);
      Say (Root, "/task complete TASK-001", "TASK-001");
      Assert (Task_State (Root) = "complete" and then Calls = 0,
              "explicit completion of independently checked human work did not persist");
      Assert (Passed ("VER-000001") = "false" and then Passed ("VER-000002") = "true",
              "manual repair lost the failed evidence or omitted current passing evidence");
      Say (Root, "/task audit TASK-001", "VER-000002");
      Say (Root, "/task show TASK-001", "TASK-001");
      Say (Root, "/work TASK-001");
      Assert (Task_State (Root) = "complete" and then Calls = 0
              and then Read (Root & "/src/hello.adb") = Fixed_Body,
              "completed human work was invoked again or changed by inspection");
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "read manual invocation history");
      for Name of S.Names (Store, F.Invocations_Area) loop
         Assert (Ada.Strings.Fixed.Index (Name, "INV-") /= Name'First,
                 "manual completion fabricated a model invocation");
      end loop;
      S.Close (Store);
      --  An operator's finding becomes a completed answer only after the
      --  configured independent check passes for that analysis as well.
      Say (Root, "/task new Inspect the manual repair kind=analysis "
           & "notes=""found: Independently checked manual repair.""", "TASK-002");
      Say (Root, "/task complete TASK-002", "TASK-002");
      Assert (Task_State (Root, "TASK-002") = "complete" and then Passed ("VER-000003") = "true"
              and then Calls = 0 and then Read (Root & "/src/hello.adb") = Fixed_Body,
              "manual analysis completed without independent evidence or changed the implementation");
      Say (Root, "/result TASK-002", "Independently checked manual repair.");
      Say (Root, "/result 2", "Independently checked manual repair.");
      Assert (Passed ("VER-000001") = "false" and then Passed ("VER-000002") = "true",
              "showing the completed manual analysis rewrote earlier verification outcomes");
   exception
      when others =>
         S.Close (Store);
         raise;
   end Manual_Completion_Requires_Evidence;

   procedure Git_Status_Reports_Project_State
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Root : constant String :=
        Fresh ("git-status", Apart => False, Repository => False);
      Before : constant String := Read (Root & "/src/hello.adb");
      Previous : constant String := D.Current_Directory;
   begin
      Say (Root, "/git");
      Version.Init.Init (Root, Initial_Branch => "phase12");
      D.Set_Directory (Root);
      declare
         Repo : constant Version.Repository.Repository_Handle := Version.Repository.Open;
      begin
         Version.Config.Set_Key (Repo, "user.name", "Phase 12 Test");
         Version.Config.Set_Key (Repo, "user.email", "phase12@example.invalid");
         Version.Stage.Stage_Path ("src/hello.ads");
         Version.Stage.Stage_Path ("src/hello.adb");
         Version.Write.Save ("initial fixture", Run_Hooks => False,
                             Sign => Version.Write.Sign_Disable);
      end;
      D.Set_Directory (Previous);
      Say (Root, "/git", "phase12");
      Assert (Read (Root & "/src/hello.adb") = Before and then Calls = 0,
              "git status changed source or invoked an agent");

      Put (Root & "/src/hello.adb", Fixed_Body);
      D.Delete_File (Root & "/src/hello.ads");
      Put (Root & "/new.txt", "new project file" & LF);
      Put (Root & "/.model_runner/status-note", "changed project state" & LF);
      D.Create_Path (Root & "/nested/.model_runner");
      Put (Root & "/nested/.model_runner/state", "nested project state" & LF);
      declare
         Said : constant String := Issue (Root, "/git");
      begin
         Assert (Ada.Strings.Fixed.Index (Said, "modified") > 0
                 and then Ada.Strings.Fixed.Index (Said, "deleted") > 0
                 and then Ada.Strings.Fixed.Index (Said, "new") > 0
                 and then Ada.Strings.Fixed.Index (Said, "state") > 0,
                 "git status did not classify working-tree and project-state changes:" & LF & Said);
      end;
      Say (Root, "/git unexpected", "MR-");
      Assert (Read (Root & "/src/hello.adb") = Fixed_Body and then Calls = 0,
              "a refused git status changed source or invoked an agent");
   exception
      when others =>
         D.Set_Directory (Previous);
         raise;
   end Git_Status_Reports_Project_State;

   procedure Native_Headless_Work_Keeps_Evidence
     (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;

   procedure Bulk_Completion_Keeps_Dependency_Order
     (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;

   procedure Bulk_Approval_Respects_Registers
     (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;

   procedure Guided_Task_Entry_Preserves_Approval
     (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;

   procedure Guided_Work_Preserves_Approval
     (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;

   procedure Stale_Work_Requires_Fresh_Checks
     (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;

   procedure Intent_Revisions_Keep_Links_And_Authority
     (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;

   procedure Reconfiguration_Keeps_Atomic_Authority
     (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;

   procedure Task_Refusals_Preserve_Persisted_Authority
     (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;

   procedure Bootstrap_Tracks_Withdrawal_Without_Approval
     (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;

   procedure Repository_Views_Refresh_Without_Authority
     (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;

   procedure Initialization_Requires_Valid_Confirmed_Inputs
     (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;

   procedure Task_Grants_Respect_Every_Upper_Bound
     (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;

   procedure Rehoming_Preserves_Task_Ownership
     (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;

   procedure Inspection_Preserves_Task_Standing_And_Evidence
     (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;

   procedure Refused_Proposals_Preserve_Approval
     (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;

   procedure Task_Derivation_Is_Idempotent_And_Explicit
     (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;

   overriding function Name (T : Case_Type) return AUnit.Message_String is
      pragma Unreferenced (T);
   begin
      return AUnit.Format ("native workflow commands");
   end Name;

   overriding procedure Register_Tests (T : in out Case_Type) is
      use AUnit.Test_Cases.Registration;
   begin
      Register_Routine (T, Manual_Integration'Access,
                        "manual integration preserves approval and the project until checked work is taken in");
      Register_Routine (T, Conflicts_Preserve_Project'Access,
                        "conflicts retain both edits and require an actual checked resolution");
      Register_Routine (T, Issue_Triage_Preserves_Evidence'Access,
                        "issue triage preserves evidence and refuses partial batch restoration");
      Register_Routine (T, Completion_Preserves_Authority'Access,
                        "completion reflects real project values without changing approvals or permissions");
      Register_Routine (T, Verification_Failure_Requires_Repair'Access,
                        "a done claim cannot bypass failed verification and explicit repair retains both outcomes");
      Register_Routine (T, Batch_Work_Continues_After_Failure'Access,
                        "batch work records each failure, continues, and reruns only explicitly reopened tasks");
      Register_Routine (T, Work_Refusals_Name_The_Way_On'Access,
                        "work refusals name the exact acceptance, dependency, reopen or reconsider step");
      Register_Routine (T, Task_Creation_Explains_Permission_Boundaries'Access,
                        "task creation explains names and permission roots without reserving refused identities");
      Register_Routine (T, Automatic_Integration_Is_Still_Independent'Access,
                        "automatic integration installs only independently checked workspace work once");
      Register_Routine (T, Bootstrap_Preserves_Human_Standing'Access,
                        "document selection is idempotent and changed text cannot override human standing");
      Register_Routine (T, Kept_Work_Retains_Approval'Access,
                        "discarded work remains recoverable and restoration never certifies completion");
      Register_Routine (T, Manual_Completion_Requires_Evidence'Access,
                        "manual completion requires current independent checks and cannot invent model provenance");
      Register_Routine (T, Git_Status_Reports_Project_State'Access,
                        "git status reports absence and untracked project state without changing authority");
      Register_Routine (T, Native_Headless_Work_Keeps_Evidence'Access,
                        "native headless model work retains independent failed checks, repairs and exact replay");
      Register_Routine (T, Bulk_Completion_Keeps_Dependency_Order'Access,
                        "bulk manual completion orders dependencies, preserves candidates and stops on failed checks");
      Register_Routine (T, Bulk_Approval_Respects_Registers'Access,
                        "bulk approval keeps register scopes, rejected standing and explicit reconsideration distinct");
      Register_Routine (T, Guided_Task_Entry_Preserves_Approval'Access,
                        "guided entry preserves approval, refuses commands as field values and cancels without state");
      Register_Routine (T, Guided_Work_Preserves_Approval'Access,
                        "guided work preserves explicit selection and independent verification authority");
      Register_Routine (T, Stale_Work_Requires_Fresh_Checks'Access,
                        "changed source requires new checks and retains earlier passing and failing evidence");
      Register_Routine (T, Intent_Revisions_Keep_Links_And_Authority'Access,
                        "intent revisions preserve links, explicit authority and refused-command history");
      Register_Routine (T, Reconfiguration_Keeps_Atomic_Authority'Access,
                        "configuration changes are atomic, idempotent and fenced by explicit accepted rulings");
      Register_Routine (T, Task_Refusals_Preserve_Persisted_Authority'Access,
                        "task refusals preserve stored authority and explicit lifecycle transitions");
      Register_Routine (T, Bootstrap_Tracks_Withdrawal_Without_Approval'Access,
                        "document withdrawal, revival and relocation retain human approval and exact identities");
      Register_Routine (T, Repository_Views_Refresh_Without_Authority'Access,
                        "repository views refresh changed and removed source without changing authored authority");
      Register_Routine (T, Initialization_Requires_Valid_Confirmed_Inputs'Access,
                        "initialization requires valid confirmed inputs and preserves existing code");
      Register_Routine (T, Task_Grants_Respect_Every_Upper_Bound'Access,
                        "task grants respect project, kind and worker bounds and replace explicit path scopes");
      Register_Routine (T, Rehoming_Preserves_Task_Ownership'Access,
                        "component rehoming preserves task ownership, approval and active work");
      Register_Routine (T, Inspection_Preserves_Task_Standing_And_Evidence'Access,
                        "task inspection preserves explicit standing and current, stale and failed evidence");
      Register_Routine (T, Refused_Proposals_Preserve_Approval'Access,
                        "refused agent proposals preserve approval and explain explicit operator actions");
      Register_Routine (T, Task_Derivation_Is_Idempotent_And_Explicit'Access,
                        "task derivation is idempotent and names how to revive ended derived work");
   end Register_Tests;
end Tests.Workflow_Command_Cases;
