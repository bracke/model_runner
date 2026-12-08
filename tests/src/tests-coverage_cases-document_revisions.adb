with GNAT.OS_Lib;

separate (Tests.Coverage_Cases)
procedure Document_Revisions (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   Root : constant String := Fresh ("document-revisions");
   Path : constant String := Root & "/docs/spec.md";
   Store : S.Store;
   Change : S.Transaction;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;
   Imported : Bs.Report;
   First, Other : Nt.Entity;
   Original : constant String := "# Input contracts" & LF
     & "## REQ-701 Read input" & LF & "The parser SHALL read one token." & LF
     & "Acceptance: The first token is returned." & LF
     & "## REQ-702 Preserve input" & LF & "The lexer SHALL retain every input byte." & LF;
   Revised : constant String := "# Input contracts" & LF
     & "## REQ-701 Read bounded input" & LF & "The parser SHALL read at most thirty tokens." & LF
     & "Acceptance: The thirty-first token is refused." & LF
     & "## REQ-702 Preserve input" & LF & "The lexer SHALL retain every input byte." & LF;

   procedure Open is
   begin
      S.Open (Store, Root, Recovery, Status);
      Must (Status, "open document fixture");
   end Open;

   function Entity (Id : String) return Nt.Entity is
      Value : Nt.Entity;
   begin
      Open;
      Nt.Read (Store, Nt.Requirement, Id, Value, Status);
      Must (Status, "read " & Id);
      S.Close (Store);
      return Value;
   end Entity;

   procedure Refuse (Id, Line, Detail : String) is
      Before : constant Nt.Entity := Entity (Id);
   begin
      Issue (Root, Line, Refused => True, Expected => Detail);
      Assert (Entity (Id) = Before, "refused document revision changed its authoritative entry");
   end Refuse;

   procedure Unrelated is
   begin
      Assert (Entity ("REQ-702") = Other, "revising one document item revised a neighboring requirement");
      Assert (Read (Root & "/authored.txt") = "owned source" & LF,
              "document revision altered unrelated authored bytes");
   end Unrelated;
begin
   Initialize
     (Store, Root,
      "set components = parser" & LF & "set components = lexer" & LF
      & "map component.parser = roots=src/parser/" & LF
      & "map component.lexer = roots=src/lexer/" & LF);
   Dirs.Create_Path (Root & "/docs");
   Dirs.Create_Path (Root & "/src/parser");
   Dirs.Create_Path (Root & "/src/lexer");
   Put (Root & "/authored.txt", "owned source" & LF);
   Put (Path, Original);
   Bs.Apply (Store, Change, Bs.Scan ("docs/spec.md", Original), Imported, Status);
   Must (Status, "import numbered document requirements");
   S.Commit (Store, Change, Status);
   Must (Status, "commit numbered document requirements");
   Nt.Read (Store, Nt.Requirement, "REQ-701", First, Status);
   Must (Status, "read first imported requirement");
   Nt.Read (Store, Nt.Requirement, "REQ-702", Other, Status);
   Must (Status, "read second imported requirement");
   Assert (To_String (First.Source) = "docs/spec.md" and then Length (First.Provenance) > 0,
           "the import lost its document provenance");
   S.Close (Store);
   Issue (Root, "/req show REQ-701", Expected => "REQ-701");
   Assert (Entity ("REQ-701") = First, "reading the imported requirement revised it");
   Issue (Root, "/req revise REQ-701 from-document", Expected => "nothing was revised");
   Assert (Entity ("REQ-701") = First, "unchanged document allocated another requirement revision");
   Unrelated;

   --  The source's stable identifier survives a changed heading, text and
   --  acceptance. Reading explains the discrepancy without accepting it.
   Put (Path, Revised);
   Issue (Root, "/req show REQ-701", Expected => "document");
   Assert (Entity ("REQ-701") = First, "show silently imported a document change");
   Issue (Root, "/req revise REQ-701 from-document", Expected => "REQ-701");
   declare
      After : constant Nt.Entity := Entity ("REQ-701");
   begin
      Assert (After.Revision > First.Revision and then After.Provenance = First.Provenance
              and then After.Source = First.Source,
              "document revision changed identity or source provenance");
      Says (To_String (After.Text), "thirty");
      First := After;
   end;
   Unrelated;
   Issue (Root, "/req revise REQ-701 from-document", Expected => "nothing was revised");
   Assert (Entity ("REQ-701") = First, "replayed document import made a duplicate revision");

   --  No matching statement, a missing document and a directory occupying
   --  its old path are three distinct refusals, all preserving the item.
   Put (Path, "# Only the neighboring statement remains" & LF
        & "## REQ-702 Preserve input" & LF & "The lexer SHALL retain every input byte." & LF);
   Issue (Root, "/req show REQ-701", Expected => "no longer says");
   Refuse ("REQ-701", "/req revise REQ-701 from-document", "no longer says");
   Unrelated;
   Dirs.Delete_File (Path);
   Refuse ("REQ-701", "/req revise REQ-701 from-document", "gone");
   Dirs.Create_Directory (Path);
   Refuse ("REQ-701", "/req revise REQ-701 from-document", "not a file");
   Dirs.Delete_Directory (Path);
   Put (Path, Revised);
   GNAT.OS_Lib.Set_Non_Readable (Path);
   if not GNAT.OS_Lib.Is_Readable_File (Path) then
      Refuse ("REQ-701", "/req revise REQ-701 from-document", "could not be read");
   end if;
   GNAT.OS_Lib.Set_Readable (Path);
   Issue (Root, "/req revise REQ-701 from-document", Expected => "nothing was revised");
   Unrelated;

   --  A hand-authored title remains authored when its body changes; a
   --  title taken from the body tracks a new UTF-8-safe headline instead.
   Issue (Root, "/req new Human heading text=The service SHALL distinguish empty input criteria=An empty result");
   Issue (Root, "/req new The service SHALL return bytes text=The service SHALL return bytes");
   Open;
   declare
      Items : constant F.Name_Lists.Vector := Nt.List (Store, Nt.Requirement);
      Human, Headline : Unbounded_String;
      Held : Nt.Entity;
   begin
      for Id of Items loop
         Nt.Read (Store, Nt.Requirement, Id, Held, Status);
         Must (Status, "find hand-authored requirement");
         if To_String (Held.Title) = "Human heading" then
            Human := To_Unbounded_String (Id);
         elsif To_String (Held.Title) = "The service SHALL return bytes" then
            Headline := To_Unbounded_String (Id);
         end if;
      end loop;
      S.Close (Store);
      Assert (Length (Human) > 0 and then Length (Headline) > 0, "hand-authored fixtures were not retained");
      Issue (Root, "/req revise " & To_String (Human) & " text=The service SHALL distinguish invalid input");
      Assert (To_String (Entity (To_String (Human)).Title) = "Human heading",
              "revising a body overwrote a human-authored title");
      Issue (Root, "/req revise " & To_String (Headline)
             & " text=The service SHALL return every input byte in exactly the original order,"
             & " retaining the complete statement even when its display headline needs to be bounded");
      declare
         Changed : constant Nt.Entity := Entity (To_String (Headline));
      begin
         Assert (Length (Changed.Title) <= 100 and then Length (Changed.Text) > 100,
                 "a long revision lost its full statement or produced an unbounded headline");
      end;
      Refuse (To_String (Human), "/req revise " & To_String (Human) & " from-document", "made by hand");
      Issue (Root, "/req accept " & To_String (Human));
      Issue (Root, "/req obsolete " & To_String (Human));
      Refuse (To_String (Human), "/req revise " & To_String (Human) & " text=Do not revive", "retired");
   end;

   --  Explicit numbered retirement is displayed, never silently applied
   --  while showing an entry or borrowing its old document provenance.
   Put (Path, "# Retired contract" & LF & "- [obsolete] REQ-701: Read bounded input." & LF
        & "## REQ-702 Preserve input" & LF & "The lexer SHALL retain every input byte." & LF);
   declare
      Before : constant Nt.Entity := Entity ("REQ-701");
      Text : constant String := Command (Root, "/req show REQ-701");
   begin
      Says (Text, "document");
      Assert (Entity ("REQ-701") = Before, "presenting retirement changed requirement standing");
   end;
   Unrelated;
   --  Source and test references are retained with guidance when the file
   --  or symbol has not been authored yet; showing that guidance is read-only.
   for Relation of F.Name_Lists.Vector'
     (["implementation src/parser/not_yet_written.adb", "test tests/not_yet_written.adb"])
   loop
      Refuse ("REQ-701", "/req link REQ-701 " & Relation, "not_yet_written");
      Issue (Root, "/req show REQ-701", Expected => "REQ-701");
      Unrelated;
   end loop;
   Unrelated;
   declare
      Before : constant Nt.Entity := Entity ("REQ-701");
   begin
      Issue (Root, "/req revise REQ-701 from-document", Refused => True, Expected => "document");
      Assert (Entity ("REQ-701") = Before, "unmatched retired provenance revised its record");
   end;
   Issue (Root, "/req show REQ-702", Expected => "REQ-702");
   Unrelated;
   Open;
   Assert (S.Names (Store, F.Invocations_Area).Is_Empty,
           "document commands invoked a coding agent");
   S.Close (Store);
exception
   when others =>
      if Dirs.Exists (Path) and then Dirs."=" (Dirs.Kind (Path), Dirs.Ordinary_File) then
         GNAT.OS_Lib.Set_Readable (Path);
      end if;
      S.Close (Store);
      raise;
end Document_Revisions;
