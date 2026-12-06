separate (Tests.Workflow_Command_Cases)
procedure Intent_Revisions_Keep_Links_And_Authority
  (T : in out AUnit.Test_Cases.Test_Case'Class)
is
   pragma Unreferenced (T);
   use type Nt.Entity;
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;

   procedure Open (Root : String) is
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "reopen intent history");
   end Open;

   function Read_Intent (Root : String; Kind : Nt.Intent_Kind; Id : String) return Nt.Entity is
      Held : Nt.Entity;
   begin
      Open (Root);
      Nt.Read (Store, Kind, Id, Held, Status);
      Check (Status, "read persisted intent " & Id);
      S.Close (Store);
      return Held;
   end Read_Intent;

   function Snapshot (Root : String) return String is
      Text : Unbounded_String;
      Value : R.Item;
   begin
      Open (Root);
      for Area in F.Area loop
         if Area in F.Config_Area | F.Specs_Area | F.Requirements_Area | F.Decisions_Area
                    | F.Tasks_Area | F.Verification_Area | F.Invocations_Area
         then
            for Name of S.Names (Store, Area) loop
               S.Read (Store, Area, Name, Value, Status);
               Check (Status, "read immutable command snapshot " & Name);
               Append (Text, F.Area'Image (Area) & LF & Name & LF & R.Serialize (Value) & LF);
            end loop;
         end if;
      end loop;
      S.Close (Store);
      return To_String (Text);
   end Snapshot;

   procedure Has_Link
     (Root : String; Kind : Nt.Intent_Kind; Id : String;
      Relation : Nt.Link_Kind; Target : String; Expected : Boolean := True)
   is
      Found : Boolean;
   begin
      Open (Root);
      Found := Nt.Links (Store, Kind, Id, Relation).Contains (Target);
      S.Close (Store);
      Assert (Found = Expected, "persisted link differs: " & Id & " -> " & Target);
   end Has_Link;
begin
   for Kind in Nt.Intent_Kind loop
      declare
         Prefix : constant String := Nt.Namespace (Kind);
         Command : constant String :=
           (case Kind is when Nt.Requirement => "/req",
                         when Nt.Specification => "/spec", when Nt.Decision => "/decision");
         Root : constant String := Fresh ("intent-history-" & Prefix, Apart => False);
         First : constant String := Prefix & "-001";
         Second : constant String := Prefix & "-002";
         Third : constant String := Prefix & "-003";
         Renamed : constant String := Prefix & "-041";
         Config : Unbounded_String;
      begin
         Open (Root);
         Config := To_Unbounded_String (R.Serialize (Cf.Required (Store)));
         S.Close (Store);
         Say (Root, "/task new Independent review kind=analysis", "TASK-001");
         Say (Root, Command & " new Missing statement", "MR-");
         Say (Root, Command & " new Invalid scope text=Keep scope explicit scope=REQ-404", "MR-");
         Say (Root, Command & " new Original title text=Original meaning criteria=Independent oracle", First);
         Say (Root, Command & " new Replacement title text=Replacement meaning criteria=Second oracle", Second);
         Say (Root, Command & " accept " & First);
         Assert (Read_Intent (Root, Kind, First).State = "accepted", "explicit approval was not retained");
         Say (Root, Command & " accept " & First & " unknown=not-accepted-here", "MR-");
         Say (Root, Command & " reject " & First, "MR-");
         Assert (Read_Intent (Root, Kind, First).State = "accepted",
                 "a refused field or backward transition changed accepted standing");
         declare
            Before : constant Nt.Entity := Read_Intent (Root, Kind, First);
         begin
            Say (Root, Command & " revise " & First & " title=Clearer title");
            declare
               After : constant Nt.Entity := Read_Intent (Root, Kind, First);
            begin
               Assert (After.Title = "Clearer title" and then After.Text = Before.Text
                       and then After.Criteria = Before.Criteria and then After.Meaning = Before.Meaning
                       and then After.Revision > Before.Revision and then After.State = Before.State,
                       "a title revision changed meaning or approval, or rewrote its revision");
            end;
         end;
         declare
            Before : constant Nt.Entity := Read_Intent (Root, Kind, First);
         begin
            Say (Root, Command & " revise " & First & " title=Clearer title");
            Assert (Read_Intent (Root, Kind, First) = Before,
                    "an identical revision appended authored history");
         end;
         Say (Root, Command & " new Clearer title text=Another meaning", Third);
         Say (Root, Command & " accept " & Third);
         Say (Root, Command & " obsolete " & Third);
         Say (Root, Command & " accept " & Third, "MR-");
         Assert (Read_Intent (Root, Kind, Third).State = "obsolete",
                 "a retired entry without a replacement was reapproved");
         Say (Root, Command & " link " & First & " implemented_by ./src/hello.adb:2");
         Has_Link (Root, Kind, First, Nt.Implementation, "src/hello.adb");
         Say (Root, Command & " link " & First & " tested_by src/hello.ads");
         Has_Link (Root, Kind, First, Nt.Test, "src/hello.ads");
         Say (Root, Command & " link " & First & " served_by TASK-001");
         Has_Link (Root, Kind, First, Nt.Task_Link, "TASK-001");
         Say (Root, Command & " link " & First & " component core");
         Has_Link (Root, Kind, First, Nt.Component, "core");
         Say (Root, Command & " link " & First & " depends_on " & Second);
         Has_Link (Root, Kind, First, Nt.Dependency, Second);
         declare
            Before : constant String := Snapshot (Root);
         begin
            for Line of F.Name_Lists.Vector'
              ([Command & " link " & First & " implementation src/missing.adb",
                Command & " link " & First & " test src",
                Command & " unlink " & First & " imaginary target",
                Command & " revise " & First & " from-document",
                Command & " revise " & First & " scope=missing",
                Command & " move " & First & " imaginary",
                Command & " renumber " & First & " " & Second,
                Command & " supersede " & First & " " & First,
                Command & " supersede " & First & " " & Prefix & "-999"])
            loop
               Say (Root, Line, "MR-");
               Assert (Snapshot (Root) = Before, "a refused intent command changed persistent authority: " & Line);
            end loop;
            for View of F.Name_Lists.Vector'
              ([Command & " list", Command & " show " & First, "/trace " & First, "/impact " & First])
            loop
               Say (Root, View);
               Assert (Snapshot (Root) = Before, "an intent view changed authored history: " & View);
            end loop;
         end;
         Say (Root, Command & " renumber " & Second & " " & Renamed, Renamed);
         Has_Link (Root, Kind, First, Nt.Dependency, Renamed);
         Has_Link (Root, Kind, First, Nt.Dependency, Second, Expected => False);
         Assert (Read_Intent (Root, Kind, Renamed).Text = "Replacement meaning",
                 "renumbering lost the replacement's exact statement");
         Say (Root, Command & " unlink " & First & " dependency " & Renamed);
         Has_Link (Root, Kind, First, Nt.Dependency, Renamed, Expected => False);
         Say (Root, Command & " supersede " & First & " " & Renamed);
         declare
            Old : constant Nt.Entity := Read_Intent (Root, Kind, First);
            Replacement : constant Nt.Entity := Read_Intent (Root, Kind, Renamed);
         begin
            Assert (Old.State = (case Kind is when Nt.Requirement => "obsolete", when others => "superseded")
                    and then Old.Superseded_By = Renamed
                    and then Replacement.State = "accepted" and then Replacement.Supersedes = First,
                    "explicit replacement lost retirement, approval or reciprocal provenance");
         end;
         declare
            Before : constant String := Snapshot (Root);
         begin
            Say (Root, Command & " revise " & First & " text=Discarded rewrite", "MR-");
            Say (Root, Command & " accept " & First, "MR-");
            Assert (Snapshot (Root) = Before, "a retired intent was silently rewritten or reapproved");
         end;
         Open (Root);
         Assert (R.Serialize (Cf.Required (Store)) = To_String (Config),
                 "intent commands changed configuration or execution permissions");
         Assert (S.Names (Store, F.Invocations_Area).Is_Empty
                 and then S.Names (Store, F.Verification_Area).Is_Empty,
                 "intent edits invented execution or verification evidence");
         S.Close (Store);
         Assert (Calls = 0 and then Read (Root & "/src/hello.adb") = Before_Body,
                 "intent edits ran an agent or rewrote implementation");
      end;
   end loop;
exception
   when others =>
      S.Close (Store);
      raise;
end Intent_Revisions_Keep_Links_And_Authority;
