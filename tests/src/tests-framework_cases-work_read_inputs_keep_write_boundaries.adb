separate (Tests.Framework_Cases)
procedure Work_Read_Inputs_Keep_Write_Boundaries (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Pm renames Model_Runner.Framework.Permissions;
   Store : S.Store;
   Change : S.Transaction;
   Status : E.Error_Info;
   Before : Unbounded_String;

   procedure Check (Title, Notes : String; Able : Boolean) is
      Definition : Tk.Field_Map := Fields (Title, "implementation", "component", "audit");
      Id : Unbounded_String;
   begin
      Definition.Include ("notes", Notes);
      Tk.Create (Store, Change, Definition, "user", "", Id, Status);
      Assert (E.Is_Ok (Status), "read-input task was not created: " & Code_Of (Status));
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "read-input task was not committed: " & Code_Of (Status));
      Tk.Move (Store, Change, To_String (Id), "accepted", "", Status => Status);
      Assert (E.Is_Ok (Status), "read-input task was not accepted: " & Code_Of (Status));
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "read-input acceptance was not committed: " & Code_Of (Status));
      declare
         Why : constant String := Wk.Unable_Reason (Store, To_String (Id));
      begin
         Assert ((Why = "") = Able,
                 "read-only task input requested write authority or a denied write was admitted: "
                 & Title & " / " & Notes & " / " & Why);
         Assert (Tk.Ready (Store, To_String (Id)).Ready = Able,
                 "native readiness disagrees with the task's read and write authority");
      end;
      Assert (Pm.Image (Pm.Effective (Store, "implementation", "worker")) = To_String (Before),
              "readiness changed the task's permissions");
   end Check;
begin
   Task_Project
     (Store, "work-read-inputs",
      "set task.gates.implementation = implementation_present" & LF
      & "map permission.project.read_source = roots=docs/proof.json" & LF
      & "map permission.project.read_specs = off" & LF
      & "map permission.project.write_source = roots=docs/audit.md" & LF
      & "map permission.project.write_specs = off" & LF);
   Dirs.Create_Path (Fresh_Root (Store) & "/docs");
   Put_File (Fresh_Root (Store) & "/docs/proof.json", "immutable producer proof" & LF);
   Put_File (Fresh_Root (Store) & "/docs/forbidden.json", "ungranted input" & LF);
   Put_File (Fresh_Root (Store) & "/docs/audit.md", "prior audit" & LF);
   Before := To_Unbounded_String (Pm.Image (Pm.Effective (Store, "implementation", "worker")));
   Assert (Pm.Allows (Pm.Effective (Store, "implementation", "worker"), Pm.Read_Source, "docs/proof.json")
           and then not Pm.Allows
             (Pm.Effective (Store, "implementation", "worker"), Pm.Write_Source, "docs/proof.json"),
           "the proof must be readable and remain unwritable");
   Check ("Publish audit", "Read docs/proof.json. Write docs/audit.md.", True);
   Check ("READ `docs/proof.json`", "Write docs/audit.md.", True);
   Check ("Publish audit", "Read ""docs/proof.json""; write docs/audit.md.", True);
   Check ("Read docs/proof.json", "Edit docs/audit.md.", True);
   Check ("Publish audit", "Read" & LF & "docs/proof.json. Write docs/audit.md.", True);
   Check ("Publish audit", "Read" & ASCII.HT & "docs/proof.json. Write docs/audit.md.", True);
   Check ("Publish audit", "Read docs/proof.json; edit docs/proof.json.", False);
   Check ("Write docs/proof.json", "Keep all boundaries.", False);
   Check ("Publish audit", "Read docs/forbidden.json. Write docs/audit.md.", False);
   Check ("Publish audit", "Read docs/proof.json. Modify docs/forbidden.json.", False);
   Assert (Read_Whole (Fresh_Root (Store) & "/docs/proof.json") = "immutable producer proof" & LF,
           "readiness changed the immutable proof");
   Assert (Read_Whole (Fresh_Root (Store) & "/docs/audit.md") = "prior audit" & LF,
           "readiness changed the existing audit");
   S.Close (Store);
end Work_Read_Inputs_Keep_Write_Boundaries;
