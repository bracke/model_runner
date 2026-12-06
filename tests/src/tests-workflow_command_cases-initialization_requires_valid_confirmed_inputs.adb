with Ada.Environment_Variables;

separate (Tests.Workflow_Command_Cases)
procedure Initialization_Requires_Valid_Confirmed_Inputs
  (T : in out AUnit.Test_Cases.Test_Case'Class)
is
   pragma Unreferenced (T);
   Base : constant String := D.Full_Name
     ("obj/init-command-fixtures/guarded-"
      & Ada.Strings.Fixed.Trim (Integer'Image (Hostkit.Host.Own_Process_Id), Ada.Strings.Both));
   Root : constant String := Base & "/project";
   Empty_Project : constant String := Base & "/empty";
   Had_Config : constant Boolean := Ada.Environment_Variables.Exists ("MODEL_RUNNER_CONFIG");
   Old_Config : constant String :=
     (if Had_Config then Ada.Environment_Variables.Value ("MODEL_RUNNER_CONFIG") else "");
   Kept : constant String := "procedure Kept is begin null; end Kept;" & LF;
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;

   procedure Restore is
   begin
      if Had_Config then
         Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Old_Config);
      else
         Ada.Environment_Variables.Clear ("MODEL_RUNNER_CONFIG");
      end if;
   end Restore;

   procedure Unchanged (Line : String) is
   begin
      Say (Root, Line, "MR-");
      Assert (not S.Is_Initialized (Root) and then not D.Exists (Root & "/.model_runner")
              and then not D.Exists (Root & "/src/generated.ads")
              and then Read (Root & "/src/kept.adb") = Kept and then Calls = 0,
              "an incomplete initialization wrote state, generated source or changed existing files: " & Line);
   end Unchanged;
begin
   Calls := 0;
   if D.Exists (Base) then
      D.Delete_Tree (Base);
   end if;
   D.Create_Path (Root & "/src");
   D.Create_Path (Base & "/templates");
   Put (Root & "/src/kept.adb", Kept);
   Put (Base & "/settings.toml", "");
   Put (Base & "/templates/guarded-init.template",
        "template = guarded-init" & LF & "name = Guarded initialization" & LF
        & "description = Explicit initialization input contract" & LF & "version = 1" & LF
        & "category = any" & LF & "input project_name" & LF & "  type = identifier" & LF
        & "  label = Project identifier" & LF & "  required = true" & LF
        & "scalar init.confirm = required" & LF & "task_kind analysis = notes?" & LF
        & "set execution.allowed = grep" & LF & "profile checks = Oracle: grep -F Kept src/kept.adb" & LF
        & "scalar verification.default = checks" & LF & "directory src" & LF
        & "file src/generated.ads = -- from ${project_name}\npackage Generated is\nend Generated;" & LF
        & "file src/kept.adb = procedure Kept is begin raise Program_Error; end Kept;" & LF);
   Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Base & "/settings.toml");
   Unchanged ("/init");
   Unchanged ("/init missing-fixture-template");
   Unchanged ("/init guarded-init confirm=yes");
   Unchanged ("/init guarded-init project_name=bad/name confirm=yes");
   Unchanged ("/init guarded-init project_name=guarded");
   Say (Root, "/init guarded-init project_name=guarded confirm=yes");
   Assert (S.Is_Initialized (Root), "valid explicitly confirmed initialization created no native project");
   Assert (Read (Root & "/src/kept.adb") = Kept and then not D.Exists (Root & "/src/generated.ads"),
           "initialization replaced the existing project's code or source layout");
   S.Open (Store, Root, Recovery, Status);
   Check (Status, "open initialized native project");
   declare
      Config : constant String := R.Serialize (Cf.Required (Store));
   begin
      Assert (Tk.List (Store).Is_Empty and then S.Names (Store, F.Invocations_Area).Is_Empty
              and then S.Names (Store, F.Verification_Area).Is_Empty and then S.Project_Name (Store) = "guarded",
              "initialization approved work or fabricated execution evidence");
      S.Close (Store);
      Say (Root, "/init guarded-init project_name=replacement confirm=yes", "MR-");
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "reopen initialized native project");
      Assert (R.Serialize (Cf.Required (Store)) = Config
              and then Read (Root & "/src/kept.adb") = Kept
              and then not D.Exists (Root & "/src/generated.ads") and then S.Project_Name (Store) = "guarded",
              "reinitialization replaced configuration, existing code or the original input binding");
      S.Close (Store);
   end;
   --  An empty project takes the template's source layout and validated
   --  substitution, while the existing project above keeps its own.
   D.Create_Path (Empty_Project);
   Say (Empty_Project, "/init guarded-init project_name=clean confirm=yes");
   Assert (S.Is_Initialized (Empty_Project) and then D.Exists (Empty_Project & "/src/generated.ads"),
           "confirmed initialization of an empty directory omitted its declared source file");
   Assert (Ada.Strings.Fixed.Index (Read (Empty_Project & "/src/generated.ads"), "from clean") > 0,
           "new project source lost the validated template input");
   S.Open (Store, Empty_Project, Recovery, Status);
   Check (Status, "open newly generated native project");
   Assert (S.Project_Name (Store) = "clean" and then Tk.List (Store).Is_Empty
           and then S.Names (Store, F.Invocations_Area).Is_Empty
           and then S.Names (Store, F.Verification_Area).Is_Empty,
           "new project initialization lost its identity or fabricated work evidence");
   S.Close (Store);
   Assert (Calls = 0, "initialization silently invoked an agent");
   Restore;
exception
   when others =>
      S.Close (Store);
      Restore;
      raise;
end Initialization_Requires_Valid_Confirmed_Inputs;
