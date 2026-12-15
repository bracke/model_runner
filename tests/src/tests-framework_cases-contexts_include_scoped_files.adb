separate (Tests.Framework_Cases)
procedure Contexts_Include_Scoped_Files (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   Store : S.Store;
   Change : S.Transaction;
   Status : E.Error_Info;
   Id : Unbounded_String;
   Given : Tk.Field_Map;
   Made : Cx.Built;
   use type Cx.Priority;
   procedure Check (Leaf, Write_Grant, Read_Grant : String; Included, Spec_Included : Boolean) is
   begin
      Task_Project
        (Store, "context-scoped-" & Leaf,
         "map component.ledger = roots=lib/" & LF
         & "map permission.project.write_source = " & Write_Grant & LF
         & "map permission.project.read_source = " & Read_Grant & LF
         & "map permission.project.read_specs = off" & LF
         & "map permission.project.write_specs = off" & LF);
      Dirs.Create_Path (Fresh_Root (Store) & "/src");
      Dirs.Create_Path (Fresh_Root (Store) & "/lib");
      Put_File (Fresh_Root (Store) & "/src/identity.adb",
                "package body Identity is" & LF
                & "   --  precise_writable_body_marker" & LF
                & "   function Equal return Boolean is (False);" & LF
                & "end Identity;" & LF);
      Put_File (Fresh_Root (Store) & "/src/identity.ads",
                "package Identity is" & LF
                & "   --  precise_writable_spec_marker" & LF
                & "   function Equal return Boolean;" & LF
                & "end Identity;" & LF);
      Put_File (Fresh_Root (Store) & "/src/unrelated.adb", "--  unrelated_scope_marker" & LF);
      Given := Fields ("Repair the evidenced failure", "implementation", "component", "ledger");
      Tk.Create (Store, Change, Given, "user", "", Id, Status);
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "scoped context task was not made: " & Code_Of (Status));
      Cx.Build (Store, To_String (Id), Cx.Profile (Store, ""), Made, Status);
      Assert (E.Is_Ok (Status), "scoped context was not built: " & Code_Of (Status));
      Assert ((Ada.Strings.Fixed.Index (Cx.Rendered (Made), "precise_writable_body_marker") > 0) = Included,
              "context does not retrieve the exact writable file within effective permissions: " & Leaf);
      Assert ((Ada.Strings.Fixed.Index (Cx.Rendered (Made), "precise_writable_spec_marker") > 0) = Spec_Included,
              "scoped body does not retain its readable specification: " & Leaf);
      Assert (Ada.Strings.Fixed.Index (Cx.Rendered (Made), "unrelated_scope_marker") = 0,
              "scoped retrieval expanded an exact file grant into unrelated source");
      if Included then
         declare
            Actual : constant String := Fresh ("context-scoped-actual-tree");
            Found : Boolean := False;
         begin
            for Index in 1 .. Cx.Included_Count (Made) loop
               declare
                  One : constant Cx.Item := Cx.Included_At (Made, Index);
               begin
                  if To_String (One.Id) = "file:src/identity.adb" then
                     Found := One.Rank = Cx.High;
                  end if;
               end;
            end loop;
            Assert (Found, "the exact scoped source is not retrieved before ordinary declarations");
            Dirs.Create_Path (Actual & "/src");
            Put_File (Actual & "/src/identity.adb", "--  scoped_actual_tree_marker" & LF);
            Cx.Build (Store, To_String (Id), Cx.Profile (Store, ""), Made, Status, Tree => Actual);
            Assert (E.Is_Ok (Status), "scoped workspace context was not built: " & Code_Of (Status));
            Assert (Ada.Strings.Fixed.Index (Cx.Rendered (Made), "scoped_actual_tree_marker") > 0
                    and then Ada.Strings.Fixed.Index (Cx.Rendered (Made), "precise_writable_body_marker") = 0,
                    "scoped retrieval substituted the registered project for its actual workspace");
            Put_File (Actual & "/src/identity.adb", "--  scoped_changed_tree_marker" & LF);
            Cx.Build (Store, To_String (Id), Cx.Profile (Store, ""), Made, Status, Tree => Actual);
            Assert (E.Is_Ok (Status), "changed scoped workspace context was not built: " & Code_Of (Status));
            Assert (Ada.Strings.Fixed.Index (Cx.Rendered (Made), "scoped_changed_tree_marker") > 0
                    and then Ada.Strings.Fixed.Index (Cx.Rendered (Made), "scoped_actual_tree_marker") = 0,
                    "scoped retrieval reused stale workspace source");
         end;
      end if;
      S.Close (Store);
   end Check;

   procedure Keep_Task_Evidence is
      package Ob renames Model_Runner.Framework.Observations;
      Draft : Ob.Draft;
      Origin : Ob.Origin;
      Observation : Unbounded_String;
      Fresh_Observation : Boolean;
      Declarations : Unbounded_String := To_Unbounded_String ("package Ledger is" & LF);
      Caller : Unbounded_String;
      Model : Cx.Model_Profile :=
        (Id => To_Unbounded_String ("bounded-evidence"), Context_Limit => 1_000,
         Output_Reserve => 0, Tool_Overhead => 0, others => <>);
   begin
      Task_Project (Store, "context-task-evidence",
                    "map component.ledger = roots=lib/" & LF
                    & "map permission.project.write_source = roots=src/identity.adb" & LF
                    & "map permission.project.write_specs = off" & LF);
      Dirs.Create_Path (Fresh_Root (Store) & "/src");
      Dirs.Create_Path (Fresh_Root (Store) & "/lib");
      Put_File (Fresh_Root (Store) & "/src/identity.adb", "--  bounded_writable_body_marker" & LF);
      for Line in 1 .. 35 loop
         Append (Declarations, "   --  Independent ledger operations retain the exact recorded subject." & LF);
      end loop;
      Append (Declarations, "   function Apply return Integer;" & LF & "end Ledger;" & LF);
      Put_File (Fresh_Root (Store) & "/lib/ledger.ads", To_String (Declarations));
      for Number in 1 .. 8 loop
         declare
            Name : constant String := "Client_" & Ada.Strings.Fixed.Trim (Number'Image, Ada.Strings.Both);
         begin
            Caller := To_Unbounded_String ("with Ledger;" & LF & "function " & Name & " return Integer is" & LF);
            for Line in 1 .. 24 loop
               Append (Caller, "   --  This caller consumes the ledger operation and its exact recorded subject." & LF);
            end loop;
            Append (Caller, "begin" & LF & "   return Ledger.Apply;" & LF & "end " & Name & ";" & LF);
            Put_File (Fresh_Root (Store) & "/lib/client_"
                      & Ada.Strings.Fixed.Trim (Number'Image, Ada.Strings.Both) & ".adb", To_String (Caller));
         end;
      end loop;
      Given := Fields ("Repair Ledger.Apply", "implementation", "component", "ledger");
      Tk.Create (Store, Change, Given, "user", "", Id, Status);
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "bounded evidence task was not made: " & Code_Of (Status));
      Draft.Kind := Ob.Finding;
      Draft.Summary := To_Unbounded_String
        ("Existing Apply check rejects a matching subject: task_failure_diagnostic_marker. "
         & "Independent verification remains required.");
      Draft.Files.Append (String'("src/identity.adb"));
      Origin.Producer := Ob.Harness_Producer;
      Origin.Task_Id := Id;
      Ob.Record_Observation (Store, Change, Draft, Origin, Observation, Fresh_Observation, Status);
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status) and then Fresh_Observation, "actual task finding was not retained");
      for Room in 1 .. 11 loop
         Model.Context_Limit := 800 + Room * 200;
         Cx.Build (Store, To_String (Id), Model, Made, Status);
         Assert (E.Is_Ok (Status), "bounded evidence context failed: " & Code_Of (Status));
         Assert (Cx.Cost (Made) <= Cx.Budget (Made), "task evidence exceeded the unchanged context limit");
         Assert (Ada.Strings.Fixed.Index (Cx.Rendered (Made), "bounded_writable_body_marker") > 0,
                 "optional inferred excerpts displaced the exact writable body");
         Assert (Ada.Strings.Fixed.Index (Cx.Rendered (Made), "task_failure_diagnostic_marker") > 0,
                 "optional inferred excerpts displaced the task's actual failure diagnostic at room"
                   & Model.Context_Limit'Image);
         Assert (Ada.Strings.Fixed.Index (Cx.Rendered (Made), "an observation, not authoritative") > 0,
                 "prioritized task evidence lost its non-authoritative qualification");
      end loop;
      S.Close (Store);
   end Keep_Task_Evidence;
begin
   Check ("exact", "roots=src/identity.adb", "", True, True);
   Check ("spec-denied", "roots=src/identity.adb", "deny=src/identity.ads", True, False);
   Check ("denied", "roots=src/identity.adb, deny=src/identity.adb", "", False, False);
   Check ("unreadable", "roots=src/identity.adb", "roots=lib/", False, False);
   Check ("directory", "roots=src/", "", False, False);
   Check ("absent", "roots=src/not_there.adb", "", False, False);
   Keep_Task_Evidence;
end Contexts_Include_Scoped_Files;
