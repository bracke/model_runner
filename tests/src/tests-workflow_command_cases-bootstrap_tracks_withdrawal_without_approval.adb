with Model_Runner.CLI.Project_Requests;
with Model_Runner.CLI.Tasks;
with Model_Runner.Text;

separate (Tests.Workflow_Command_Cases)
procedure Bootstrap_Tracks_Withdrawal_Without_Approval
  (T : in out AUnit.Test_Cases.Test_Case'Class)
is
   pragma Unreferenced (T);
   Root : constant String := Fresh
     ("bootstrap-document-lifecycle", Apart => False, Policy => "scalar bootstrap.import = candidate" & LF);
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;
   Config : Unbounded_String;

   function Document (Id, Words : String) return String is
     ("---" & LF & "id: " & Id & LF & "title: Bounded reader " & Id & LF
      & "status: approved" & LF & "---" & LF & "The reader SHALL " & Words & "." & LF);

   function Forms (Done : Boolean) return String is
     ("# Requirements" & LF & LF
      & "- FR-001: Framed rows -- The reader MUST preserve row frames." & LF
      & "- **REQ-044**: Bounded key -- The reader SHALL reject oversized keys." & LF
      & "- [" & (if Done then "x" else " ")
      & "] REQ-045: The reader SHALL retain completed document work." & LF
      & "- NOTE-1: Consider another parser implementation." & LF & LF
      & "# Decisions" & LF & LF
      & "- DEC-022: Use bounded map storage." & LF
      & "Decision (2026-12): Keep parser keys normalized." & LF & LF
      & "# Release process" & LF & LF
      & "- Operators MUST verify every parser release." & LF & LF
      & "Fact: language = Ada" & LF);

   function Direct_Bulk_Accept return String is
      Catalog     : aliased Model_Runner.Localization.Catalog;
      Screen      : Model_Runner.Presentation.Console;
      Item        : Model_Runner.CLI.Project_Requests.Request;
      Exit_Status : Natural;
      Output      : Ada.Text_IO.File_Type;
      Output_Path : constant String := Root & "-ticked-accept-said.txt";
   begin
      Model_Runner.Localization.Open (Catalog, Model_Runner.Platform.Catalog_Path, "en");
      Model_Runner.Presentation.Open
        (Screen, Catalog'Unchecked_Access, Model_Runner.CLI.Options.Color_Never,
         (Output_Is_Terminal => False, Error_Is_Terminal => False,
          Input_Is_Terminal => False, Colour_Suppressed => True), Model_Runner.CLI.Options.Normal);
      Item.Project_Directory := Model_Runner.Text.To_Bounded (Root);
      Item.Action := Model_Runner.Text.To_Bounded ("accept");
      Item.Action_Argument := Model_Runner.Text.To_Bounded ("TASK-003 TASK-004");
      Ada.Text_IO.Create (Output, Ada.Text_IO.Out_File, Output_Path);
      Ada.Text_IO.Set_Output (Output);
      Ada.Text_IO.Set_Error (Output);
      Model_Runner.CLI.Tasks.Run (Item, Screen, Exit_Status);
      Ada.Text_IO.Set_Output (Ada.Text_IO.Standard_Output);
      Ada.Text_IO.Set_Error (Ada.Text_IO.Standard_Error);
      Ada.Text_IO.Close (Output);
      Assert (Exit_Status = 0, "direct bulk task acceptance failed");
      return Read (Output_Path);
   exception
      when others =>
         Ada.Text_IO.Set_Output (Ada.Text_IO.Standard_Output);
         Ada.Text_IO.Set_Error (Ada.Text_IO.Standard_Error);
         if Ada.Text_IO.Is_Open (Output) then
            Ada.Text_IO.Close (Output);
         end if;
         raise;
   end Direct_Bulk_Accept;

   procedure Open is
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open document lifecycle");
   end Open;

   function Requirement (Id : String) return Nt.Entity is
      Held : Nt.Entity;
   begin
      Open;
      Nt.Read (Store, Nt.Requirement, Id, Held, Status);
      Check (Status, "read document lifecycle requirement " & Id);
      S.Close (Store);
      return Held;
   end Requirement;

   procedure No_Authority_Expansion is
   begin
      Open;
      Assert (Natural (Nt.List (Store, Nt.Requirement).Length) = 9,
              "document lifecycle duplicated a requirement identity");
      Assert (R.Serialize (Cf.Required (Store)) = To_String (Config),
              "document discovery altered configuration or execution permissions");
      for Task_Id of Tk.List (Store) loop
         Assert (Tk.State_Of (Store, Task_Id) = "candidate",
                 "document discovery approved or completed derived work");
      end loop;
      Assert (S.Names (Store, F.Invocations_Area).Is_Empty
              and then S.Names (Store, F.Verification_Area).Is_Empty,
              "document discovery fabricated model or verification evidence");
      S.Close (Store);
      Assert (Calls = 0 and then Read (Root & "/src/hello.adb") = Before_Body,
              "document discovery ran a model or rewrote implementation");
   end No_Authority_Expansion;

   procedure Decisions_Are_Candidates is
   begin
      Open;
      declare
         Decisions : constant F.Name_Lists.Vector := Nt.List (Store, Nt.Decision);
      begin
         Assert (Natural (Decisions.Length) = 6,
                 "ADR discovery did not distinguish active records from a superseded one");
         for Id of Decisions loop
            Assert (Nt.State_Of (Store, Nt.Decision, Id) = "candidate",
                    "an ADR status bypassed the project's candidate import policy");
         end loop;
      end;
      S.Close (Store);
   end Decisions_Are_Candidates;
begin
   D.Create_Path (Root & "/docs");
   D.Create_Path (Root & "/docs/decisions");
   D.Create_Path (Root & "/packages/alpha");
   D.Create_Path (Root & "/packages/beta");
   Put (Root & "/packages/alpha/README.md", "# Alpha notes" & LF & "No contract is declared here." & LF);
   Put (Root & "/packages/beta/README.md", "# Beta notes" & LF & "No contract is declared here." & LF);
   Put (Root & "/docs/first.md", Document ("REQ-041", "reject oversized input"));
   Put (Root & "/docs/second.md", Document ("REQ-042", "retain original offsets"));
   Put
     (Root & "/docs/adopted.md",
      "## REQ-001: Preserve frame origin" & LF
      & "The reader SHALL preserve the frame origin." & LF);
   Put
     (Root & "/docs/adr-0007-cache-policy.md",
      "# Cache policy" & LF & LF
      & "## Status" & LF & "Accepted" & LF & LF
      & "## Decision" & LF & "Use a bounded cache for parsed rows." & LF
      & "Supersedes: ADR-0003" & LF);
   Put
     (Root & "/docs/decisions/0008-parser.md",
      "# 8. Parser choice" & LF & LF
      & "| Status | Date |" & LF & "| --- | --- |" & LF
      & "| Accepted | 2026-12-05 |" & LF & LF
      & "## Decision" & LF & "Use the bounded parser." & LF);
   Put
     (Root & "/docs/decisions/0009-old-policy.md",
      "# ADR-0009: Old parser policy" & LF & LF
      & "Status: Superseded by 10. Replacement parser policy" & LF & LF
      & "## Decision" & LF & "Use the unbounded parser." & LF);
   Put
     (Root & "/docs/sectioned.md",
      "# Project contracts" & LF & LF
      & "## ADR-001: Frame input rows" & LF
      & "Keep one frame for each input row." & LF & LF
      & "## DEC-021: Preserve offsets" & LF
      & "Preserve the original byte offsets." & LF & LF
      & "### REQ-043: Report framed offsets" & LF
      & "The reader SHALL report every framed byte offset." & LF & LF
      & "Acceptance criteria for REQ-043:" & LF
      & "- [ ] Reports the exact original offset" & LF
      & "- [x] Refuses an offset outside the input" & LF);
   Put (Root & "/docs/forms.md", Forms (False));
   Open;
   Config := To_Unbounded_String (R.Serialize (Cf.Required (Store)));
   S.Close (Store);
   Say (Root, "/req new Preserve frame origin text=The reader SHALL preserve the frame origin", "REQ-001");
   Say (Root, "/bootstrap packages/*/README.md");
   Say (Root, "/bootstrap");
   Assert (Requirement ("REQ-041").State = "candidate" and then Requirement ("REQ-042").State = "candidate",
           "a document's approved label bypassed candidate import policy");
   Assert (Requirement ("REQ-043").State = "candidate"
           and then Ada.Strings.Fixed.Index (To_String (Requirement ("REQ-043").Criteria), "exact original") > 0,
           "a sectioned requirement lost its identifier, standing or checklist criteria");
   Assert (Requirement ("REQ-001").Source = "docs/adopted.md"
           and then Ada.Strings.Fixed.Index (To_String (Requirement ("REQ-001").Provenance), "docs/adopted.md") = 1,
           "a matching explicit document identity duplicated rather than adopting the manual requirement");
   Decisions_Are_Candidates;
   No_Authority_Expansion;
   declare
      Before : constant Nt.Entity := Requirement ("REQ-042");
   begin
      Put (Root & "/docs/second.md", Document ("REQ-042", "retain exact byte offsets"));
      Say (Root, "/bootstrap");
      declare
         After : constant Nt.Entity := Requirement ("REQ-042");
      begin
         Assert (After.State = "candidate" and then After.Revision > Before.Revision
                 and then After.Provenance = Before.Provenance and then After.Meaning /= Before.Meaning
                 and then Ada.Strings.Fixed.Index (To_String (After.Text), "exact byte offsets") > 0,
                 "a candidate document revision lost its identity, meaning or pending standing");
      end;
   end;
   Put (Root & "/docs/second.md", "# Reader notes" & LF & "This section is empty." & LF);
   Say (Root, "/bootstrap");
   Assert (Requirement ("REQ-042").State = "rejected",
           "a withdrawn unapproved document requirement stayed actionable");
   Put (Root & "/docs/second.md", Document ("REQ-042", "retain exact byte offsets"));
   Say (Root, "/bootstrap");
   Assert (Requirement ("REQ-042").State = "candidate",
           "reintroducing a bootstrap-withdrawn requirement approved it or lost its pending identity");
   Say (Root, "/req reject REQ-042");
   Say (Root, "/bootstrap");
   Assert (Requirement ("REQ-042").State = "rejected",
           "a repeated document import overrode a person's explicit rejection");
   No_Authority_Expansion;
   Say (Root, "/req accept REQ-041");
   declare
      Before : constant Nt.Entity := Requirement ("REQ-041");
   begin
      D.Rename (Root & "/docs/first.md", Root & "/docs/renamed.md");
      Say (Root, "/bootstrap");
      declare
         After : constant Nt.Entity := Requirement ("REQ-041");
      begin
         Assert (After.State = "accepted" and then After.Text = Before.Text
                 and then After.Criteria = Before.Criteria and then After.Meaning = Before.Meaning
                 and then After.Source = "docs/renamed.md"
                 and then Ada.Strings.Fixed.Index (To_String (After.Provenance), "docs/renamed.md") = 1,
                 "moving a document lost approved meaning or its actual source binding");
      end;
   end;
   D.Delete_File (Root & "/docs/renamed.md");
   Say (Root, "/bootstrap");
   Assert (Requirement ("REQ-041").State = "accepted",
           "a missing document silently retired a human-accepted requirement");
   Open;
   Assert (not Model_Runner.CLI.Project_Commands.Open_Issues (Store).Is_Empty,
           "a missing approved document left no actionable retained issue");
   S.Close (Store);
   No_Authority_Expansion;

   --  Issue retirement follows the exact document entry: live entries stay
   --  visible, while a removed file or criteria that moved below a
   --  requirement retire only their own diagnostic. Malformed evidence is
   --  retained instead of being silently treated as resolved.
   declare
      type Issue_Array is array (Positive range <>) of Rs.Result;
      Issues : Issue_Array (1 .. 8);
      Change : S.Transaction;
      Opened : F.Name_Lists.Vector;

      procedure Add_Issue
        (Index : Positive; Summary, Payload, Provenance : String)
      is
      begin
         Issues (Index) :=
           (Kind       => Rs.Diagnostic,
            Producer   => To_Unbounded_String ("bootstrap"),
            Summary    => To_Unbounded_String (Summary),
            Payload    => To_Unbounded_String (Payload),
            Provenance => To_Unbounded_String (Provenance),
            others     => <>);
         Rs.Add (Store, Change, Issues (Index), Status);
         Check (Status, "stage document-retirement issue");
      end Add_Issue;
   begin
      Put
        (Root & "/docs/live-issues.md",
         "REQ-LIVE: retained document entry" & LF
         & "free statement without a requirement keyword" & LF);
      Put
        (Root & "/docs/before-issues.md",
         "REQ-FIRST: establishes the first requirement" & LF
         & "orphan criterion after the requirement" & LF);
      Open;
      Add_Issue (1, "REQ-LIVE still says retained words", "", "docs/live-issues.md#REQ-LIVE");
      Add_Issue (2, "REQ-MISSING still says removed words", "", "docs/missing-issues.md#REQ-MISSING");
      Add_Issue
        (3, "source line states no SHALL, MUST or SHOULD",
         "free statement without a requirement keyword", "docs/live-issues.md#free");
      Add_Issue
        (4, "acceptance criteria before any requirement",
         "orphan criterion after the requirement", "docs/before-issues.md#criteria");
      Add_Issue
        (5, "REQ-LIVE is marked done in docs/live-issues.md", "",
         "docs/live-issues.md#REQ-LIVE#done");
      Add_Issue
        (6, "empty line states no SHALL, MUST or SHOULD", "",
         "docs/live-issues.md#empty");
      Add_Issue (7, "REQ-DIR still says unreadable words", "", "docs#REQ-DIR");
      Add_Issue
        (8, "REQ-LIVE, which the project already has", "",
         "docs/live-issues.md#REQ-LIVE");
      S.Commit (Store, Change, Status);
      Check (Status, "commit document-retirement issues");
      Opened := Model_Runner.CLI.Project_Commands.Open_Issues (Store);
      for Index in Issues'Range loop
         Assert
           (Opened.Contains (To_String (Issues (Index).Id))
              = (Index not in 2 | 4),
            "document-retirement issue received the wrong standing:"
            & Positive'Image (Index));
      end loop;
      S.Close (Store);
   exception
      when others =>
         S.Close (Store);
         raise;
   end;

   --  Once a document explicitly ticks accepted work as done, accepting its
   --  linked task points to completion through real gates, not another agent
   --  run.  A second task makes the bulk-accept path report that distinction.
   Say (Root, "/req accept REQ-045");
   Say (Root, "/task new Completed document work kind=analysis requirements=REQ-045", "TASK-003");
   Say (Root, "/task new Independent review kind=analysis", "TASK-004");
   Put (Root & "/docs/forms.md", Forms (True));
   Say (Root, "/bootstrap", "marked done");
   declare
      Said : constant String := Direct_Bulk_Accept;
   begin
      Assert (Task_State (Root, "TASK-003") = "accepted"
              and then Task_State (Root, "TASK-004") = "accepted"
              and then Ada.Strings.Fixed.Index (Said, "/task complete TASK-003") > 0
              and then Ada.Strings.Fixed.Index (Said, "/work TASK-003") = 0,
              "document-completed work was offered to an agent instead of its completion gate: " & Said);
   end;

   Say
     (Root,
      "/reconfigure add set.execution.allowed echo "
      & "profile.phase12=""verify: echo requirement {requirement} tests {tests}"" "
      & "scalar.profile_capability.phase12=run_tests "
      & "scalar.verification.requirements=phase12 confirm=yes");
   Say
     (Root,
      "/req new Verification target "
      & "text=The focused verification SHALL pass its named source",
      "REQ-007");
   Say (Root, "/req link REQ-007 test src/hello.adb");
   Say (Root, "/req accept REQ-007");
   Put (Root & "/src/hello.adb", Fixed_Body);
   Say (Root, "/req verify REQ-007", "passed");
exception
   when others =>
      S.Close (Store);
      raise;
end Bootstrap_Tracks_Withdrawal_Without_Approval;
