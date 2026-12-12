with Model_Runner.CLI.Project_Requests;
with Model_Runner.CLI.Tasks;
with Model_Runner.Framework.Verification;
with Model_Runner.Text;

separate (Tests.Workflow_Command_Cases)
procedure Inspection_Preserves_Task_Standing_And_Evidence
  (T : in out AUnit.Test_Cases.Test_Case'Class)
is
   pragma Unreferenced (T);
   package Vf renames Model_Runner.Framework.Verification;
   use type Vf.Applicability;
   Root : constant String := Fresh
     ("task-inspection-standing", Policy => "map model.default = context=6000,reserve=200" & LF
      & "map model.small = context=2400,reserve=100" & LF);
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;

   function Snapshot (Allow_Context : Boolean := False) return String is
      Text : Unbounded_String;
      Value : R.Item;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open inspection authority snapshot");
      for Area in F.Area loop
         if Area in F.Config_Area | F.Specs_Area | F.Requirements_Area | F.Decisions_Area
                    | F.Tasks_Area | F.Verification_Area | F.Invocations_Area | F.Workspaces_Area
         then
            for Name of S.Names (Store, Area) loop
               --  Context planning may retain its manifest and report; it may
               --  not create an agent invocation or change existing authority.
               if not Allow_Context or else Ada.Strings.Fixed.Index (Name, "manifest.") /= Name'First then
                  S.Read (Store, Area, Name, Value, Status);
                  Check (Status, "read inspected authority record " & Name);
                  Append (Text, F.Area'Image (Area) & LF & Name & LF & R.Serialize (Value) & LF);
               end if;
            end loop;
         end if;
      end loop;
      S.Close (Store);
      return To_String (Text);
   end Snapshot;

   procedure Observe (Line : String; Contains : String := "") is
      Before : constant String := Snapshot;
      Source : constant String := Read (Root & "/src/hello.adb");
      Invocations : constant Natural := Calls;
   begin
      Say (Root, Line, Contains);
      Assert (Snapshot = Before and then Read (Root & "/src/hello.adb") = Source and then Calls = Invocations,
              "inspection changed task standing, evidence, work or implementation: " & Line);
   end Observe;

   procedure Inspect (Id : String) is
   begin
      Observe ("/task show " & Id, Id);
      Observe ("/task audit " & Id, "task definition revision:");
      Observe ("/task diff " & Id);
      Observe ("/task list");
      Observe ("/task plan");
      Observe ("/state");
      Observe ("/result " & Id);
      Observe ("/result " & Id (Id'First + 5 .. Id'Last));
      --  Read the native receipts through the same public view an operator
      --  uses. A claim, a run and a check each keep their own standing.
      declare
         Receipts : F.Name_Lists.Vector;
      begin
         S.Open (Store, Root, Recovery, Status);
         Check (Status, "open result inspection identities");
         for Area in F.Area loop
            if Area in F.Results_Area | F.Invocations_Area | F.Verification_Area then
               for Name of S.Names (Store, Area) loop
                  if Name'Length > 4 and then Name (Name'Last - 3 .. Name'Last) = ".rec" then
                     Receipts.Append (Name (Name'First .. Name'Last - 4));
                  end if;
               end loop;
            end if;
         end loop;
         S.Close (Store);
         for Receipt of Receipts loop
            Observe ("/result " & Receipt);
         end loop;
      end;
   end Inspect;

   procedure Context (Id : String) is
      Before : constant String := Snapshot (Allow_Context => True);
      Source : constant String := Read (Root & "/src/hello.adb");
      Invocations : constant Natural := Calls;

      --  Library callers may supply the legacy positional spelling directly,
      --  without the command parser moving NAME=VALUE into Inputs.  An empty
      --  profile must be refused in that form too.
      procedure Refuse_Direct_Empty_Profile is
         Catalog : aliased Model_Runner.Localization.Catalog;
         Screen  : Model_Runner.Presentation.Console;
         Item    : Model_Runner.CLI.Project_Requests.Request;
         Exit_Status : Natural;
      begin
         Model_Runner.Localization.Open
           (Catalog, Model_Runner.Platform.Catalog_Path, "en");
         Model_Runner.Presentation.Open
           (Screen, Catalog'Unchecked_Access, Model_Runner.CLI.Options.Color_Never,
            (Output_Is_Terminal => False, Error_Is_Terminal => False,
             Input_Is_Terminal => False, Colour_Suppressed => True),
            Model_Runner.CLI.Options.Quiet);
         Item.Project_Directory := Model_Runner.Text.To_Bounded (Root);
         Item.Action := Model_Runner.Text.To_Bounded ("context");
         Item.Action_Argument := Model_Runner.Text.To_Bounded (Id & " profile=");
         Model_Runner.CLI.Tasks.Run (Item, Screen, Exit_Status);
         Assert (Exit_Status /= 0, "a direct empty context profile was accepted");
      end Refuse_Direct_Empty_Profile;
   begin
      Say (Root, "/task context " & Id, Id);
      declare
         Said : constant String := Issue (Root, "/task context " & Id & " profile=small --verbose");
      begin
         Assert (Ada.Strings.Fixed.Index (Said, "MR-") = 0
                 and then Ada.Strings.Fixed.Index (Said, "of 2300") > 0,
                 "the explicitly named context profile did not control its token budget: " & Said);
      end;
      Assert (Snapshot (Allow_Context => True) = Before and then Calls = Invocations
              and then Read (Root & "/src/hello.adb") = Source,
              "context planning approved work, created verification or executed an agent");
      declare
         Kept : constant String := Snapshot;
      begin
         Say (Root, "/task context " & Id & " profile=absent", "MR-");
         Say (Root, "/task context " & Id & " profile=", "MR-");
         Say (Root, "/task context " & Id & " unknown=value", "MR-");
         Say (Root, "/task context " & Id & " unexpected", "MR-");
         Refuse_Direct_Empty_Profile;
         Assert (Snapshot = Kept, "refused context options persisted a manifest or changed authority");
      end;
   end Context;

   function Latest return String is
      Id : Unbounded_String;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open inspected verification identity");
      Id := To_Unbounded_String (Vf.Latest (Store, "TASK-001", "checks"));
      S.Close (Store);
      return To_String (Id);
   end Latest;

   function Verification (Id : String) return R.Item is
      Value : R.Item;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open retained inspection evidence");
      S.Read (Store, F.Verification_Area, Id, Value, Status);
      Check (Status, "read retained inspection evidence");
      S.Close (Store);
      return Value;
   end Verification;

   function Applicability (Id : String) return Vf.Applicability is
      Value : Vf.Applicability_Report;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open inspected evidence applicability");
      Value := Vf.Applicable (Store, Id);
      S.Close (Store);
      return Value.Kind;
   end Applicability;
begin
   Say (Root, "/task new Change the fixture value kind=implementation component=core", "TASK-001");
   Say (Root, "/task new Explicit independent review kind=analysis", "TASK-002");
   Inspect ("TASK-001");
   Context ("TASK-001");
   Observe ("/task kept list");
   Assert (Task_State (Root) = "candidate" and then Calls = 0, "inspection approved a candidate");
   Say (Root, "/task depend TASK-001 TASK-002");
   Say (Root, "/task accept TASK-001");
   Inspect ("TASK-001");
   Context ("TASK-001");
   Assert (Task_State (Root) = "accepted" and then Calls = 0, "inspection ran work waiting on approval");
   Say (Root, "/task depend TASK-001 TASK-002 remove");
   Say (Root, "/task move TASK-001 blocked Waiting for the owner's review");
   Inspect ("TASK-001");
   Context ("TASK-001");
   Assert (Task_State (Root) = "blocked", "inspection released an explicit operator block");
   Say (Root, "/task accept TASK-001");
   Say (Root, "/work TASK-001");
   Assert (Calls = 1 and then Task_State (Root) = "verification"
           and then Read (Root & "/src/hello.adb") = Before_Body,
           "the inspection fixture did not retain checked work apart from the project");
   Inspect ("TASK-001");
   Context ("TASK-001");
   Say (Root, "/task integrate TASK-001");
   Assert (Task_State (Root) = "complete" and then Read (Root & "/src/hello.adb") = Fixed_Body,
           "explicit integration did not install the independently checked fixture");
   declare
      Evidence : constant String := Latest;
      Original : constant String := R.Serialize (Verification (Evidence));
   begin
      Assert (Evidence /= "" and then Applicability (Evidence) = Vf.Current
              and then R.Get (Verification (Evidence), "passed") = "true",
              "completed work has no applicable independent verification");
      Inspect ("TASK-001");
      Context ("TASK-001");
      Assert (Applicability (Evidence) = Vf.Current and then R.Serialize (Verification (Evidence)) = Original,
              "inspection invalidated or rewrote otherwise current verification");
      Put (Root & "/src/hello.adb", Before_Body);
      Assert (Applicability (Evidence) /= Vf.Current, "changed source inherited passing evidence");
      Inspect ("TASK-001");
      Context ("TASK-001");
      Assert (R.Serialize (Verification (Evidence)) = Original and then Task_State (Root) = "complete",
              "inspecting stale evidence rewrote its receipt or reopened the operator's task");
      Say (Root, "/task verify TASK-001", "failed");
      declare
         Failed : constant String := Latest;
      begin
         Assert (Failed /= Evidence and then R.Get (Verification (Failed), "passed") = "false"
                 and then R.Serialize (Verification (Evidence)) = Original,
                 "explicit failed verification reused or overwrote the earlier passing receipt");
         Inspect ("TASK-001");
         Context ("TASK-001");
         Assert (R.Get (Verification (Failed), "passed") = "false",
                 "inspection promoted failed verification to success");
      end;
      Put (Root & "/src/hello.adb", Fixed_Body);
      Say (Root, "/task reopen TASK-001");
      Inspect ("TASK-001");
      Context ("TASK-001");
      Assert (Task_State (Root) = "accepted" and then Calls = 1
              and then R.Serialize (Verification (Evidence)) = Original,
              "inspection reran reopened work or rewrote its retained evidence");
      --  An accepted task begins its next generation when work starts.
      --  Reopening alone keeps historical facts and invokes no agent.
      Say (Root, "/work TASK-001");
      Assert (Calls = 2 and then Applicability (Evidence) = Vf.Stale_Generation,
              "the explicitly started next attempt reused earlier-generation verification");
      Inspect ("TASK-001");
      Context ("TASK-001");
   end;
   Say (Root, "/task reject TASK-002 reason=Review declined");
   Inspect ("TASK-002");
   Context ("TASK-002");
   Say (Root, "/task reconsider TASK-002");
   Say (Root, "/task accept TASK-002");
   Say (Root, "/task cancel TASK-002");
   Inspect ("TASK-002");
   Context ("TASK-002");
   Assert (Task_State (Root, "TASK-002") = "cancelled", "inspection reopened cancelled work");
   Say (Root, "/task new Review named parts kind=analysis", "TASK-003");
   Say (Root, "/task split TASK-003 First check; Second check", "TASK-004");
   Inspect ("TASK-003");
   Say (Root, "/task accept all");
   Inspect ("TASK-003");
   Context ("TASK-003");
   --  Cancelling the parent retains each child's explicit approval;
   --  ending a child requires its own operator action.
   Say (Root, "/task cancel TASK-003");
   Inspect ("TASK-003");
   Assert (Task_State (Root, "TASK-003") = "cancelled" and then Task_State (Root, "TASK-004") = "accepted"
           and then Task_State (Root, "TASK-005") = "accepted" and then Calls = 2
           and then Read (Root & "/src/hello.adb") = Fixed_Body,
           "inspection/cancellation standing: " & Task_State (Root, "TASK-003") & ", "
           & Task_State (Root, "TASK-004") & ", " & Task_State (Root, "TASK-005")
           & "; calls" & Natural'Image (Calls) & "; source intact "
           & Boolean'Image (Read (Root & "/src/hello.adb") = Fixed_Body));
   Say (Root, "/task new Analyze the completed fixture kind=analysis", "TASK-006");
   Say (Root, "/task accept TASK-006");
   declare
      Said : constant String := Issue
        (Root, "/work TASK-006", Write_Body => False,
         Report => "status: done" & LF & "summary: Reviewed the completed fixture." & LF
                   & "findings: The value is independently checked." & LF
                   & "A second retained finding." & LF & "changed_files: none");
   begin
      Assert (Ada.Strings.Fixed.Index (Said, "MR-INTERNAL-") = 0,
              "analysis work raised an internal diagnostic: " & Said);
   end;
   Say (Root, "/task integrate TASK-006");
   declare
      Before : constant String := Snapshot;
      Said   : constant String := Issue (Root, "/task show TASK-006");
   begin
      Assert (Ada.Strings.Fixed.Index (Said, "Reviewed the completed fixture.") > 0
              and then Ada.Strings.Fixed.Index (Said, "The value is independently checked.") > 0
              and then Ada.Strings.Fixed.Index (Said, "A second retained finding.") > 0
              and then Snapshot = Before,
              "completed analysis did not show its retained summary and findings: " & Said);
   end;
   Inspect ("TASK-006");
   Assert (Calls = 3 and then Task_State (Root, "TASK-006") = "complete"
           and then Read (Root & "/src/hello.adb") = Fixed_Body,
           "analysis inspection changed the implementation or reran work");
exception
   when others => S.Close (Store); raise;
end Inspection_Preserves_Task_Standing_And_Evidence;
