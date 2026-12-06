with AUnit.Assertions; use AUnit.Assertions;
with AUnit.Test_Cases;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Model_Runner.Framework.Bootstrap;

package body Tests.Bootstrap_Format_Cases is

   package Bs renames Model_Runner.Framework.Bootstrap;
   use type Bs.Output;
   use type Bs.Output_Kind;
   LF : constant Character := ASCII.LF;

   overriding function Name (T : Case_Type) return AUnit.Message_String is
      pragma Unreferenced (T);
   begin
      return AUnit.Format ("document import formats and standing");
   end Name;

   function Has (Text, Fragment : String) return Boolean
   is (Ada.Strings.Fixed.Index (Text, Fragment) > 0);

   --  Check one explicitly identified requirement without depending on
   --  incidental specification or explanatory issue counts in the document.
   procedure Check_Item
     (Path, Document, Id, Statement, Standing : String;
      Criteria : String := "")
   is
      Found : constant Bs.Output_List := Bs.Scan (Path, Document);
      Again : constant Bs.Output_List := Bs.Scan (Path, Document);
      Matches : Natural := 0;
   begin
      Assert (Bs.Length (Found) = Bs.Length (Again), "repeated document scan changed its output count");
      for Index in 1 .. Bs.Length (Found) loop
         declare
            Item : constant Bs.Output := Bs.Element (Found, Index);
         begin
            Assert (Item = Bs.Element (Again, Index), "repeated document scan changed a retained identity");
            if To_String (Item.Given_Id) = Id then
               Matches := Matches + 1;
               Assert (Item.Kind = Bs.Imported_Item, "a labelled requirement lost its import kind: " & Path);
               Assert (To_String (Item.Source) = Path and then Has (To_String (Item.Provenance), Path & "#"),
                       "document import lost its exact source or provenance: " & Path);
               Assert (Has (To_String (Item.Text), Statement),
                       "document import lost the statement: " & Path & LF & To_String (Item.Text));
               Assert (To_String (Item.Status) = Standing,
                       "document import changed explicit standing: " & Path & " -> " & To_String (Item.Status));
               Assert (Length (Item.Title) > 0, "document import lost its title: " & Path);
               Assert (Criteria = "" or else Has (To_String (Item.Criteria), Criteria),
                       "document import lost its acceptance criteria: " & Path);
            end if;
         end;
      end loop;
      Assert (Matches = 1, "document did not retain exactly one " & Id & ": " & Path);
   end Check_Item;

   function Has_Output
     (Found    : Bs.Output_List;
      Kind     : Bs.Output_Kind;
      Fragment : String) return Boolean
   is
   begin
      for Index in 1 .. Bs.Length (Found) loop
         declare
            Item : constant Bs.Output := Bs.Element (Found, Index);
         begin
            if Item.Kind = Kind
              and then (Has (To_String (Item.Title), Fragment)
                        or else Has (To_String (Item.Text), Fragment)
                        or else Has (To_String (Item.Criteria), Fragment)
                        or else Has (To_String (Item.Status), Fragment)
                        or else Has (To_String (Item.Provenance), Fragment))
            then
               return True;
            end if;
         end;
      end loop;
      return False;
   end Has_Output;

   function Has_Id (Found : Bs.Output_List; Id : String; Kind : Bs.Output_Kind) return Boolean is
   begin
      for Index in 1 .. Bs.Length (Found) loop
         declare
            Item : constant Bs.Output := Bs.Element (Found, Index);
         begin
            if Item.Kind = Kind and then To_String (Item.Given_Id) = Id then
               return True;
            end if;
         end;
      end loop;
      return False;
   end Has_Id;

   procedure Front_Matter_And_Directives (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
   begin
      Check_Item
        ("docs/requirements.md",
         "---" & LF & "id: REQ-021" & LF & "title: Bounded reader" & LF & "status: approved" & LF & "---" & LF
         & "The parser SHALL reject oversized input." & LF,
         "REQ-021", "reject oversized input", "accepted");
      Check_Item
        ("docs/draft-requirements.md",
         "---" & LF & "id: 'REQ-022'" & LF & "title: 'Draft reader'" & LF & "status: proposed" & LF & "---" & LF
         & "The parser SHALL retain the offset." & LF,
         "REQ-022", "retain the offset", "proposed");
      Check_Item
        ("docs/requirements.rst",
         "Requirements" & LF & "============" & LF & LF
         & ".. req:: REQ-023" & LF & "   :status: accepted" & LF & LF
         & "   The parser SHALL reject a truncated token." & LF & LF,
         "REQ-023", "reject a truncated token", "accepted");
      Check_Item
        ("docs/proposed.rst",
         ".. req:: Retain input" & LF & "   :id: REQ-024" & LF & "   :status: draft" & LF & LF
         & "   Requirement REQ-024: The parser SHALL retain complete input." & LF & LF,
         "REQ-024", "retain complete input", "draft");
      Check_Item
        ("docs/requirements.adoc",
         "= Requirements" & LF & ":status: approved" & LF & LF
         & "== REQ-025 Preserve bytes" & LF & "The parser SHALL preserve bytes." & LF,
         "REQ-025", "preserve bytes", "accepted");
      Check_Item
        ("docs/requirements.asciidoc",
         "= Requirements" & LF & ":status: draft" & LF & LF
         & "== REQ-026 Preserve offsets" & LF & "The parser SHALL preserve offsets." & LF,
         "REQ-026", "preserve offsets", "draft");
   end Front_Matter_And_Directives;

   procedure Tables_Keep_Standing (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Table : constant String :=
        "# Requirements" & LF & LF
        & "| ID | Title | Description | Priority | Status |" & LF
        & "| --- | --- | --- | --- | --- |" & LF
        & "| REQ-031 | Bound | Input remains bounded. | must | accepted |" & LF
        & "| REQ-032 | Offset | The parser SHALL retain offsets. | should | draft |" & LF;
   begin
      Check_Item ("docs/table-requirements.md", Table, "REQ-031", "Input remains bounded", "accepted");
      Check_Item ("docs/table-requirements.md", Table, "REQ-032", "retain offsets", "draft");
      Check_Item
        ("docs/open-table-requirements.md",
         "# Requirements" & LF & LF
         & "| ID | Statement | Status" & LF & "| --- | --- | ---" & LF
         & "| REQ-036 | The parser SHALL retain the final cell. | draft" & LF,
         "REQ-036", "retain the final cell", "draft");
      Check_Item
        ("docs/list-requirements.rst",
         "Requirements" & LF & "============" & LF & LF
         & ".. list-table::" & LF & LF
         & "   * - REQ-033" & LF & "     - The parser SHALL retain input." & LF & "     - accepted" & LF,
         "REQ-033", "retain input", "accepted");
      Check_Item
        ("docs/table-requirements.adoc",
         "= Requirements" & LF & LF & "|===" & LF
         & "|ID |Title |Description |Priority |Status" & LF
         & "|REQ-034 |Bound |Input remains bounded. |must |accepted" & LF & "|===" & LF,
         "REQ-034", "Input remains bounded", "accepted");
      Check_Item
        ("docs/vertical-requirements.adoc",
         "= Requirements" & LF & LF & "|===" & LF
         & "|ID |Title |Description |Priority |Status" & LF
         & "|REQ-035" & LF & "|Bound" & LF & "|Input remains bounded." & LF & "|must" & LF & "|draft" & LF
         & "|===" & LF,
         "REQ-035", "Input remains bounded", "draft");
      Check_Item
        ("docs/reordered-requirements.adoc",
         "= Requirements" & LF & LF & "|===" & LF
         & "|ID |Status |Description |Priority |Title|" & LF
         & "|REQ-037 |draft |Input remains bounded. |must |Bound|" & LF & "|===" & LF,
         "REQ-037", "Input remains bounded", "draft");
   end Tables_Keep_Standing;

   procedure Markdown_Structure_Is_Classified (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Requirements : constant String :=
        "# Requirements" & LF & LF
        & "## REQ-051 Bounded **reader**" & LF
        & "The [parser](design.md) SHALL reject oversized input:" & LF
        & "- with an offset" & LF & "- without mutating the source" & LF & LF
        & "Acceptance:" & LF & "- reports the offset" & LF & "- [ ] preserves the source" & LF & LF
        & "Status: accepted" & LF & LF
        & "```md" & LF & "REQ-IGNORED: The example SHALL not become authority." & LF & "```" & LF;
      Todo : constant Bs.Output_List := Bs.Scan
        ("TODO.md", "# TODO" & LF & "- [ ] The cache MUST stay bounded." & LF
         & "- [x] The obsolete cache MUST be removed." & LF);
      Process : constant Bs.Output_List := Bs.Scan
        ("docs/release.md", "# Release checklist" & LF & "- [ ] Publish the package" & LF
         & "- [x] Tag the revision" & LF);
      Decisions : constant Bs.Output_List := Bs.Scan
        ("docs/decisions.md", "# Decisions" & LF & "## DEC-051 Use records" & LF
         & "We chose records so state stays explicit." & LF & "Status: accepted" & LF & LF
         & "## ADR-052: Retired transport" & LF & "Status: superseded" & LF
         & "The old transport is no longer used." & LF);
      Adr : constant Bs.Output_List := Bs.Scan
        ("docs/adr/0007-storage.md", "# ADR 7 Use files" & LF & LF & "## Status" & LF & "Accepted" & LF & LF
         & "## Decision" & LF & "Store durable state in files." & LF);
      Rst_Done : constant Bs.Output_List := Bs.Scan
        ("docs/complete.rst", "Requirements" & LF & "============" & LF & LF
         & ".. req:: Complete reader" & LF & "   :id: REQ-052" & LF & "   :status: complete" & LF & LF
         & "   The reader SHALL retain its source." & LF);
      Adoc_Boxes : constant Bs.Output_List := Bs.Scan
        ("docs/checklist.adoc", "= Requirements" & LF & LF & "== Work" & LF
         & "* [ ] REQ-053: The reader SHALL retain offsets." & LF
         & "* [x] REQ-054: The reader SHALL reject truncation." & LF);
   begin
      Check_Item ("docs/structured-requirements.md", Requirements, "REQ-051",
                  "reject oversized input", "accepted", "reports the offset");
      declare
         Found : constant Bs.Output_List := Bs.Scan ("docs/structured-requirements.md", Requirements);
      begin
         Assert (not Has_Output (Found, Bs.Imported_Item, "REQ-IGNORED"),
                 "a fenced requirement example became authority");
      end;

      Assert (Has_Output (Todo, Bs.Requirement_Candidate, "cache MUST stay bounded")
              and then Has_Output (Todo, Bs.Issue, "ticked as done"),
              "a to-do list did not distinguish open work from completed work");
      Assert (not Has_Output (Process, Bs.Requirement_Candidate, "Publish")
              and then Has_Output (Process, Bs.Issue, "step, not proposed"),
              "a release checklist became product authority");
      Assert (Has_Id (Decisions, "DEC-051", Bs.Decision_Candidate)
              and then Has_Output (Decisions, Bs.Issue, "superseded"),
              "a decision register lost a live or retired decision");
      Assert (Has_Output (Adr, Bs.Decision_Candidate, "Store durable state")
              and then Has_Output (Adr, Bs.Decision_Candidate, "ADR-7"),
              "a standalone ADR record was not classified as one decision");
      Assert (Has_Id (Rst_Done, "REQ-052", Bs.Imported_Item)
              and then Has_Output (Rst_Done, Bs.Issue, "marked done"),
              "a completed reStructuredText directive was not imported and retired explicitly");
      Assert (Has_Id (Adoc_Boxes, "REQ-053", Bs.Imported_Item)
              and then Has_Id (Adoc_Boxes, "REQ-054", Bs.Imported_Item)
              and then Has_Output (Adoc_Boxes, Bs.Issue, "marked done"),
              "AsciiDoc checkboxes did not preserve open and completed labelled requirements");
   end Markdown_Structure_Is_Classified;

   procedure Alternative_Labels_Stay_Deterministic (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Labelled : constant Bs.Output_List := Bs.Scan
        ("docs/labelled-requirements.md", "# Requirements" & LF
         & "1. REQ-061: The parser SHALL retain numbered input." & LF
         & "> REQ-062: The parser MUST retain quoted input." & LF
         & "| REQ-063 | The parser SHOULD retain a final table cell. | accepted" & LF & LF
         & "Acceptance criteria for REQ-061: reports the source line" & LF
         & "Fact: language = Ada" & LF);
      Completed : constant Bs.Output_List := Bs.Scan
        ("docs/completed.md", "---" & LF & "id: REQ-064" & LF & "status: implemented" & LF & "---" & LF
         & "# Completed reader" & LF & "The parser SHALL retain the final byte." & LF);
      Decision_Table : constant Bs.Output_List := Bs.Scan
        ("docs/decision-register.md", "# Decisions" & LF
         & "| # | Decision | Status |" & LF & "| --- | --- | --- |" & LF
         & "| 1 | Use SQLite for durable state. | Accepted |" & LF
         & "| ADR-065 | Retire the text store. | deprecated |" & LF);
      Decision_Lines : constant Bs.Output_List := Bs.Scan
        ("docs/decisions.md", "# Decisions" & LF
         & "- D2: Keep journal records immutable." & LF
         & "Decision (2026-12): Use one writer." & LF
         & "We will use stable identifiers." & LF);
      Unclosed : constant Bs.Output_List := Bs.Scan
        ("docs/unclosed.md", "---" & LF & "id: REQ-066" & LF & "status: accepted" & LF
         & "The parser SHALL not accept front matter as authority." & LF);
   begin
      Assert (Has_Id (Labelled, "REQ-061", Bs.Imported_Item)
              and then Has_Id (Labelled, "REQ-062", Bs.Imported_Item)
              and then Has_Id (Labelled, "REQ-063", Bs.Imported_Item),
              "numbered, quoted or open-table labels lost their imported identities");
      Assert (Has_Output (Labelled, Bs.Imported_Item, "reports the source line"),
              "criteria named after a requirement were not attached to it");
      Assert (Has_Output (Labelled, Bs.Discovered_Fact, "Ada"),
              "a valid project fact was not discovered");
      Assert (Has_Id (Completed, "REQ-064", Bs.Imported_Item)
              and then Has_Output (Completed, Bs.Issue, "marked done"),
              "implemented front matter was not imported with explicit completed standing");
      Assert (Has_Output (Decision_Table, Bs.Decision_Candidate, "Use SQLite")
              and then Has_Output (Decision_Table, Bs.Issue, "deprecated"),
              "a numeric decision row or a retired ADR row lost its standing");
      Assert (Has_Output (Decision_Lines, Bs.Decision_Candidate, "D2")
              and then Has_Output (Decision_Lines, Bs.Decision_Candidate, "one writer")
              and then Has_Output (Decision_Lines, Bs.Decision_Candidate, "stable identifiers"),
              "alternative decision sentences were not classified consistently");
      Assert (not Has_Id (Unclosed, "REQ-066", Bs.Imported_Item),
              "unclosed front matter granted an imported identity");
   end Alternative_Labels_Stay_Deterministic;

   procedure Retired_And_Nonnormative_Are_Not_Imported (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Found : constant Bs.Output_List := Bs.Scan
        ("docs/requirements.md",
         "# Requirements" & LF & LF & "| ID | Statement | Status |" & LF & "| --- | --- | --- |" & LF
         & "| REQ-041 | The parser SHALL accept unbounded input. | deprecated |" & LF);
      Reported : Boolean := False;
      Prose : constant Bs.Output_List :=
        Bs.Scan ("README.md", "# Reader" & LF & "A demonstration of MUSTARD and SHALLOW words." & LF);
      Broken_Fact : constant Bs.Output_List := Bs.Scan ("docs/facts.md", "Fact: language" & LF);
   begin
      for Index in 1 .. Bs.Length (Found) loop
         declare
            Item : constant Bs.Output := Bs.Element (Found, Index);
         begin
            if Has (To_String (Item.Provenance), "REQ-041") then
               Assert (Item.Kind = Bs.Issue, "a retired table row was proposed as new work");
               Reported := True;
            end if;
         end;
      end loop;
      Assert (Reported, "a retired requirement disappeared without an explanatory issue");
      for Index in 1 .. Bs.Length (Prose) loop
         Assert (Bs.Element (Prose, Index).Kind = Bs.Issue,
                 "descriptive README prose became a normative specification or requirement");
      end loop;
      Assert (Bs.Length (Broken_Fact) = 1 and then Bs.Element (Broken_Fact, 1).Kind = Bs.Issue,
              "a malformed fact became authoritative project knowledge");
   end Retired_And_Nonnormative_Are_Not_Imported;

   procedure Format_Edges_Are_Classified (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Long_Title : constant String :=
        "The reader SHALL retain a deliberately long statement whose headline crosses the safe display boundary "
        & "without losing the authoritative requirement that follows it.";
      Em_Dash : constant String :=
        Character'Val (16#E2#) & Character'Val (16#80#) & Character'Val (16#94#);
      Markdown : constant Bs.Output_List := Bs.Scan
        ("docs/edge-requirements.md",
         "# Requirements" & LF
         & "- **REQ-071__** " & Em_Dash & " The parser SHALL retain dashed labels." & LF
         & "2.5 The reader SHALL retain numbered section statements." & LF
         & "- NFR-072: Dark mode would be useful" & LF
         & "REQ-073: Bounded reader" & LF
         & "The reader MUST reject oversized input." & LF
         & "## DEC-074 Keep durable records" & LF
         & "The project uses journal records." & LF
         & "Status: approved" & LF
         & "## REQ-075 Checked reader" & LF
         & "The reader SHALL preserve bytes." & LF
         & "Acceptance:" & LF
         & "- [X] reports the source offset" & LF
         & Long_Title & LF
         & "The cache SHALL retain [linked input](design.md). The reader MUST report a second obligation." & LF
         & "## REQ-082 Heading only" & LF);
      Decisions : constant Bs.Output_List := Bs.Scan
        ("docs/decision-register.md",
         "# Decisions" & LF
         & "| Reference | Decision | Status |" & LF
         & "| --- | --- | --- |" & LF
         & "| ADR-076 | Keep append-only records | Approved |" & LF
         & "| 77 | Keep stable identifiers | accepted |" & LF);
      Unstated : constant Bs.Output_List := Bs.Scan
        ("docs/notes.md", "# Notes" & LF & "- NFR-072: Dark mode would be useful" & LF);
      Long_Requirement : constant Bs.Output_List := Bs.Scan
        ("docs/long-requirement.md", "# Requirements" & LF & Long_Title & LF);
      Unbroken_Headline : constant Bs.Output_List := Bs.Scan
        ("docs/unbroken-requirement.md", "# Requirements" & LF
         & "Reader SHALL " & String'(1 .. 120 => 'x') & LF);
      Sentences : constant Bs.Output_List := Bs.Scan
        ("docs/sentence-requirements.md", "# Requirements" & LF
         & "The cache SHALL retain [linked input](design.md). The reader MUST report a second obligation." & LF);
      Wrapped_Number : constant Bs.Output_List := Bs.Scan
        ("docs/wrapped-requirements.md", "# Requirements" & LF
         & "1) The reader SHALL retain" & LF & "the final byte and its offset." & LF);
      Rst : constant Bs.Output_List := Bs.Scan
        ("docs/edge-requirements.rst",
         "Requirements" & LF & "============" & LF & LF
         & ".. req:: Bounded stream" & LF
         & "   :id: REQ-077" & LF
         & "   The stream SHALL stay bounded." & LF & LF
         & ".. list-table::" & LF & LF
         & "   * - REQ-078" & LF
         & "     - The stream SHALL retain offsets." & LF & LF
         & ".. req:: Unlabelled stream" & LF
         & ASCII.HT & "The stream MUST keep its final byte." & LF & LF
         & "1) The stream SHOULD report truncation." & LF);
      Asciidoc : constant Bs.Output_List := Bs.Scan
        ("docs/edge-requirements.adoc",
         "= Requirements" & LF & LF
         & ".Reader behavior" & LF
         & "* REQ-079: The reader SHALL retain list items." & LF
         & "* [ ] REQ-080: The reader MUST retain open boxes." & LF
         & "|===" & LF
         & "|ID |Description |Done" & LF & LF
         & "|REQ-083 |The reader SHALL report completed rows. |yes" & LF
         & "|REQ-081" & LF & "|The reader SHALL retain an unfinished final row." & LF
         & "|===" & LF);
      Standalone_Adr : constant Bs.Output_List := Bs.Scan
        ("docs/adr/0082-cache.md", "# 82. Cache choice" & LF & LF
         & "## Status" & LF & "Approved" & LF & LF
         & "## Decision" & LF & "Use an append-only cache." & LF);

      function Has_Title (Found : Bs.Output_List; Fragment : String) return Boolean is
      begin
         for Index in 1 .. Bs.Length (Found) loop
            if Has (To_String (Bs.Element (Found, Index).Title), Fragment) then
               return True;
            end if;
         end loop;
         return False;
      end Has_Title;

      function Has_Bounded_Title (Found : Bs.Output_List) return Boolean is
      begin
         for Index in 1 .. Bs.Length (Found) loop
            declare
               Title : constant String := To_String (Bs.Element (Found, Index).Title);
            begin
               if Has (Title, "safe display") and then Title'Length <= 100 then
                  return True;
               end if;
            end;
         end loop;
         return False;
      end Has_Bounded_Title;
   begin
      Assert (Has_Id (Markdown, "REQ-071", Bs.Imported_Item),
              "a decorated label followed by a Unicode dash lost its identity");
      Assert (Has_Output (Markdown, Bs.Requirement_Candidate, "numbered section statements")
              and then Has_Title (Markdown, "The reader SHALL retain numbered section statements")
              and then not Has_Title (Markdown, "2.5 The reader"),
              "a numbered section was not retained without its section number");
      Assert (Has_Output (Unstated, Bs.Issue, "NFR-072")
              and then Has_Id (Markdown, "REQ-073", Bs.Imported_Item),
              "an unstated labelled item or a title followed by its statement disappeared: issue="
              & Boolean'Image (Has_Output (Unstated, Bs.Issue, "NFR-072"))
              & " imported=" & Boolean'Image (Has_Id (Markdown, "REQ-073", Bs.Imported_Item)));
      Assert (Has_Id (Markdown, "DEC-074", Bs.Decision_Candidate)
              and then Has_Output (Markdown, Bs.Imported_Item, "reports the source offset")
              and then Has_Bounded_Title (Long_Requirement),
              "a decision heading, checked criterion or long safe headline was lost: decision="
              & Boolean'Image (Has_Id (Markdown, "DEC-074", Bs.Decision_Candidate))
              & " criterion=" & Boolean'Image
                  (Has_Output (Markdown, Bs.Imported_Item, "reports the source offset"))
              & " headline=" & Boolean'Image
                  (Has_Bounded_Title (Long_Requirement)));
      Assert (Has_Output (Sentences, Bs.Requirement_Candidate, "linked input")
              and then Has_Output (Sentences, Bs.Requirement_Candidate, "second obligation")
              and then Has_Id (Markdown, "REQ-082", Bs.Imported_Item),
              "multiple normative sentences, a Markdown link or a heading-only import was lost");
      Assert (Has_Output (Wrapped_Number, Bs.Requirement_Candidate,
                          "retain the final byte and its offset"),
              "a wrapped numbered requirement was split or lost");
      Assert (Has_Title (Unbroken_Headline, "Reader SHALL")
              and then not Has_Title (Unbroken_Headline, String'(1 .. 100 => 'x')),
              "a long unbroken headline was not cut at a UTF-8-safe boundary");
      Assert (Has_Output (Decisions, Bs.Decision_Candidate, "ADR-076")
              and then Has_Output (Decisions, Bs.Decision_Candidate, "stable identifiers"),
              "a named or numeric decision-register row was not classified");
      Assert (Has_Id (Rst, "REQ-077", Bs.Imported_Item)
              and then Has_Id (Rst, "REQ-078", Bs.Imported_Item)
              and then Has_Output (Rst, Bs.Requirement_Candidate, "report truncation"),
              "an RST directive, list-table row or numbered item was lost");
      Assert (Has_Id (Asciidoc, "REQ-079", Bs.Imported_Item)
              and then Has_Id (Asciidoc, "REQ-080", Bs.Imported_Item)
              and then Has_Id (Asciidoc, "REQ-081", Bs.Imported_Item)
              and then Has_Id (Asciidoc, "REQ-083", Bs.Imported_Item),
              "an AsciiDoc list, box or final table row was lost: 79="
              & Boolean'Image (Has_Id (Asciidoc, "REQ-079", Bs.Imported_Item))
              & " 80=" & Boolean'Image (Has_Id (Asciidoc, "REQ-080", Bs.Imported_Item))
              & " 81=" & Boolean'Image (Has_Id (Asciidoc, "REQ-081", Bs.Imported_Item))
              & " 83=" & Boolean'Image (Has_Id (Asciidoc, "REQ-083", Bs.Imported_Item)));
      Assert (Has_Output (Rst, Bs.Requirement_Candidate, "keep its final byte")
              and then Has_Output (Standalone_Adr, Bs.Decision_Candidate, "append-only cache"),
              "an unlabelled RST directive or standalone numeric ADR was lost");
   end Format_Edges_Are_Classified;

   overriding procedure Register_Tests (T : in out Case_Type) is
      use AUnit.Test_Cases.Registration;
   begin
      Register_Routine
        (T, Front_Matter_And_Directives'Access, "front matter and directives retain source identities and standing");
      Register_Routine (T, Tables_Keep_Standing'Access, "tables retain labelled statements and explicit standing");
      Register_Routine
        (T, Markdown_Structure_Is_Classified'Access,
         "headings, criteria, fences, checklists and decision records retain their authority boundary");
      Register_Routine
        (T, Alternative_Labels_Stay_Deterministic'Access,
         "front matter, quoted labels, facts and decision registers keep deterministic standing");
      Register_Routine
        (T, Retired_And_Nonnormative_Are_Not_Imported'Access,
         "retired and descriptive text never grants new authority");
      Register_Routine
        (T, Format_Edges_Are_Classified'Access,
         "decorated labels and Markdown, RST and AsciiDoc edges keep deterministic authority");
   end Register_Tests;

end Tests.Bootstrap_Format_Cases;
