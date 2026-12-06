with Model_Runner.Framework.Permissions;

separate (Tests.Workflow_Command_Cases)
procedure Task_Grants_Respect_Every_Upper_Bound
  (T : in out AUnit.Test_Cases.Test_Case'Class)
is
   pragma Unreferenced (T);
   package Pm renames Model_Runner.Framework.Permissions;
   Root : constant String := Fresh
     ("task-grant-bounds", Apart => False,
      Policy => "map permission.project.read_source = roots=src/" & LF
      & "map permission.kind.analysis.read_source = roots=src/ deny=src/private/" & LF
      & "map permission.kind.analysis.write_source = off" & LF
      & "map permission.project.run_tests = on" & LF
      & "map permission.kind.analysis.run_tests = on" & LF
      & "map permission.project.create_children = on" & LF
      & "map permission.kind.analysis.create_children = on" & LF
      & "map permission.project.use_network = off" & LF
      & "map permission.kind.analysis.use_network = off" & LF);
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;

   function Definition (Project : String) return R.Item is
      Value : R.Item;
   begin
      S.Open (Store, Project, Recovery, Status);
      Check (Status, "open task permission definition");
      Tk.Definition (Store, "TASK-001", Value, Status);
      Check (Status, "read task permission definition");
      S.Close (Store);
      return Value;
   end Definition;

   function Configuration (Project : String) return String is
      Value : Unbounded_String;
   begin
      S.Open (Store, Project, Recovery, Status);
      Check (Status, "open task permission configuration");
      Value := To_Unbounded_String (R.Serialize (Cf.Required (Store)));
      S.Close (Store);
      return To_String (Value);
   end Configuration;

   function Effective (Project : String) return Pm.Permission_Set is
      Defined : constant R.Item := Definition (Project);
      Value : Pm.Permission_Set;
   begin
      S.Open (Store, Project, Recovery, Status);
      Check (Status, "open effective task permissions");
      Value := Pm.Effective
        (Store, "analysis", "worker", Task_Level => R.Get (Defined, "permissions"), Within_Sandbox => False);
      S.Close (Store);
      return Value;
   end Effective;

   procedure No_Work (Project : String) is
   begin
      Assert (Task_State (Project) = "candidate" and then Calls = 0
              and then Read (Project & "/src/hello.adb") = Before_Body,
              "a permission command approved work, ran an agent or rewrote implementation");
      S.Open (Store, Project, Recovery, Status);
      Check (Status, "open permission provenance");
      Assert (S.Names (Store, F.Invocations_Area).Is_Empty
              and then S.Names (Store, F.Verification_Area).Is_Empty,
              "a permission command fabricated invocation or verification evidence");
      S.Close (Store);
   end No_Work;

   procedure Source_Access (Path : String; Allowed : Boolean) is
   begin
      Assert (Pm.Allows (Effective (Root), Pm.Read_Source, Path) = Allowed,
              "effective source permission differs for " & Path);
   end Source_Access;

   procedure Refused (Project, Line : String; Detail : String := "MR-") is
      Before_Task : constant String := R.Serialize (Definition (Project));
      Before_Config : constant String := Configuration (Project);
   begin
      Say (Project, Line, Detail);
      Assert (R.Serialize (Definition (Project)) = Before_Task and then Configuration (Project) = Before_Config,
              "a refused grant changed task restrictions or an upper permission level: " & Line);
      No_Work (Project);
   end Refused;
begin
   D.Create_Path (Root & "/src/public");
   D.Create_Path (Root & "/src/private");
   D.Create_Path (Root & "/src/other");
   D.Create_Path (Root & "/src-other");
   Say (Root, "/task new Review explicit permissions kind=analysis", "TASK-001");
   Say (Root, "/task edit TASK-001 inference=temperature=0.5 max_tokens=128 top_k=10");
   Assert (Ada.Strings.Fixed.Index (R.Get (Definition (Root), "inference"), "max_tokens=128") > 0
           and then Ada.Strings.Fixed.Index (R.Get (Definition (Root), "inference"), "temperature=0.5") > 0
           and then Ada.Strings.Fixed.Index (R.Get (Definition (Root), "inference"), "top_k=10") > 0,
           "separate inference fields were not retained as one task override");
   Refused (Root, "/task edit TASK-001 permissions=use_network");
   Source_Access ("src/hello.adb", True);
   Source_Access ("src/private/hidden.adb", False);
   Source_Access ("src-other/outside.adb", False);
   Assert (not Pm.Allows (Effective (Root), Pm.Write_Source)
           and then not Pm.Allows (Effective (Root), Pm.Use_Network)
           and then Pm.Allows (Effective (Root), Pm.Run_Tests)
           and then Pm.Allows (Effective (Root), Pm.Create_Children),
           "kind or project restrictions did not reach the pending task");
   Say (Root, "/task withhold TASK-001 run_checks");
   Assert (not Pm.Allows (Effective (Root), Pm.Run_Tests),
           "the run_checks tool alias did not withhold run_tests");
   Say (Root, "/task grant TASK-001 run_tests");
   for Alias of F.Name_Lists.Vector'(["checks", "run_check", "tests"]) loop
      Refused (Root, "/task grant TASK-001 " & Alias, "run_tests");
   end loop;
   Say (Root, "/task withhold TASK-001 delegate");
   Assert (not Pm.Allows (Effective (Root), Pm.Create_Children),
           "the delegate tool alias did not withhold create_children");
   Say (Root, "/task grant TASK-001 create_children");
   for Alias of F.Name_Lists.Vector'(["helpers"]) loop
      Refused (Root, "/task withhold TASK-001 " & Alias, "create_children");
   end loop;
   Assert (Pm.Allows (Effective (Root), Pm.Run_Tests)
           and then Pm.Allows (Effective (Root), Pm.Create_Children),
           "refused capability aliases changed effective task authority");
   declare
      Before_Task : constant String := R.Serialize (Definition (Root));
   begin
      Say (Root, "/task grant TASK-001 run_tests");
      Assert (R.Serialize (Definition (Root)) = Before_Task,
              "repeating a globally granted capability made another task revision");
   end;
   Say (Root, "/task withhold TASK-001 run_tests");
   Say (Root, "/task withhold TASK-001 create_children");
   Say (Root, "/task grant TASK-001 run_tests");
   Assert (Pm.Allows (Effective (Root), Pm.Run_Tests)
           and then not Pm.Allows (Effective (Root), Pm.Create_Children),
           "granting one of two withheld capabilities discarded the other restriction");
   Say (Root, "/task grant TASK-001 create_children");
   declare
      Before_Config : constant String := Configuration (Root);
   begin
      Say (Root, "/task withhold TASK-001 read_source");
      Source_Access ("src/hello.adb", False);
      declare
         Before_Task : constant String := R.Serialize (Definition (Root));
      begin
         Say (Root, "/task withhold TASK-001 read_source");
         Assert (R.Serialize (Definition (Root)) = Before_Task, "repeated withholding made another revision");
      end;
      Say (Root, "/task grant TASK-001 read_source");
      Source_Access ("src/hello.adb", True);
      Source_Access ("src/private/hidden.adb", False);
      declare
         Before_Task : constant String := R.Serialize (Definition (Root));
      begin
         Say (Root, "/task grant TASK-001 read_source");
         Assert (R.Serialize (Definition (Root)) = Before_Task, "repeated inherited grant made another revision");
      end;
      Say (Root, "/task grant TASK-001 read_file roots=./src/public");
      Source_Access ("src/public/item.ads", True);
      Source_Access ("src/hello.adb", False);
      Source_Access ("src/private/hidden.adb", False);
      Assert (Ada.Strings.Fixed.Index (R.Get (Definition (Root), "permissions"), "roots=src/public/") > 0,
              "a capability alias or directory root was not normalized in the persisted task restriction");
      Say (Root, "/task grant TASK-001 read_source roots=src/ deny=src/private");
      Source_Access ("src/hello.adb", True);
      Source_Access ("src/private/hidden.adb", False);
      Say (Root, "/task grant TASK-001 read_source roots=src/missing");
      Assert (Ada.Strings.Fixed.Index (R.Get (Definition (Root), "permissions"), "roots=src/missing") > 0,
              "a missing but explicit task root was not retained for operator repair");
      for Line of F.Name_Lists.Vector'
        (["/task grant TASK-001 read_source roots=src-other",
          "/task grant TASK-001 read_source roots=./src/private",
          "/task grant TASK-001 read_source roots=../outside",
          "/task grant TASK-001 read_source write_source",
          "/task edit TASK-001 permissions+=read_source",
          "/task withhold TASK-001 read_source roots=src/public",
          "/task grant TASK-001 write_file roots=src/public",
          "/task grant TASK-001 network", "/task grant TASK-001 -read_source",
          "/task grant TASK-001", "/task grant TASK-001 read_source nonsense=value"])
      loop
         Refused (Root, Line);
      end loop;
      Say (Root, "/task grant TASK-001 read_source roots=src/other");
      Source_Access ("src/other/item.ads", True);
      Source_Access ("src/public/item.ads", False);
      Source_Access ("src/private/hidden.adb", False);
      Assert (Configuration (Root) = Before_Config,
              "task-level permission edits changed project or kind authority");
      Say (Root, "/task edit TASK-001 permissions=inherit");
      Assert (R.Get (Definition (Root), "permissions") = ""
              and then Pm.Allows (Effective (Root), Pm.Read_Source, "src/hello.adb")
              and then not Pm.Allows (Effective (Root), Pm.Read_Source, "src/private/hidden.adb"),
              "permissions=inherit did not clear only the task-local restriction");
      Say (Root, "/task withhold TASK-001 run_tests");
      Say (Root, "/task edit TASK-001 permissions=-create_children");
      Assert (not Pm.Allows (Effective (Root), Pm.Run_Tests)
              and then not Pm.Allows (Effective (Root), Pm.Create_Children)
              and then Pm.Allows (Effective (Root), Pm.Read_Source, "src/hello.adb"),
              "a second edit-level withhold discarded the first or the inherited source authority");
      Say (Root, "/task edit TASK-001 permissions=inherit");
      No_Work (Root);
   end;
   declare
      Project : constant String := Fresh ("task-edit-kind", Apart => False);
   begin
      Say (Project, "/task new Review task kind change kind=analysis", "TASK-001");
      Say (Project, "/task edit TASK-001 kind=implementation", "implementation");
      Assert (R.Get (Definition (Project), "kind") = "implementation",
              "a valid kind edit was not persisted");
      No_Work (Project);
   end;
   declare
      Project : constant String := Fresh
        ("task-grant-worker-bound", Apart => False,
         Policy => "map permission.project.write_source = roots=src/" & LF
         & "map permission.kind.analysis.write_source = roots=src/" & LF
         & "map permission.role.worker.write_source = off" & LF);
   begin
      Say (Project, "/task new Review worker restriction kind=analysis", "TASK-001");
      Assert (not Pm.Allows (Effective (Project), Pm.Write_Source), "the worker role lost its restriction");
      Refused (Project, "/task grant TASK-001 write_source roots=src/", "role.worker");
   end;
   declare
      Project : constant String := Fresh
        ("task-grant-project-ruling", Apart => False,
         Policy => "map permission.project.use_network = off" & LF
         & "map permission.kind.analysis.use_network = on" & LF);
   begin
      Say (Project, "/task new Review project restriction kind=analysis", "TASK-001");
      Say (Project, "/decision new Keep networking closed text=No outbound fixture work", "DEC-001");
      Say (Project, "/decision govern DEC-001 map.permission.project.use_network off overrides=CONFIG");
      Say (Project, "/decision accept DEC-001");
      Assert (not Pm.Allows (Effective (Project), Pm.Use_Network), "a kind exceeded the project's network bound");
      Refused (Project, "/task grant TASK-001 network", "DEC-001");
      Say (Project, "/req new Keep review bounded text=The review stays inside its declared scope", "REQ-001");
      Say (Project, "/task edit TASK-001 requirements=REQ-001");
      Assert (R.Get (Definition (Project), "requirements") = "REQ-001",
              "the authority fixture did not link its requirement to the task");
      Say (Project, "/req accept REQ-001");
      Say (Project, "/spec new Review contract text=Every review follows the project contract", "SPEC-001");
      Say (Project, "/spec accept SPEC-001");
      declare
         Before_Task   : constant String := R.Serialize (Definition (Project));
         Before_Config : constant String := Configuration (Project);
         Said          : constant String := Issue (Project, "/task show TASK-001");
      begin
         Assert (Ada.Strings.Fixed.Index (Said, "DEC-001") > 0
                 and then Ada.Strings.Fixed.Index (Said, "REQ-001") > 0
                 and then Ada.Strings.Fixed.Index (Said, "SPEC-001") > 0,
                 "the effective task view omitted its decision, requirement or project specification: " & Said);
         Assert (R.Serialize (Definition (Project)) = Before_Task and then Configuration (Project) = Before_Config,
                 "showing effective task authority changed the task or configuration");
      end;
      S.Open (Store, Project, Recovery, Status);
      Check (Status, "reopen governing decision");
      Assert (Nt.State_Of (Store, Nt.Decision, "DEC-001") = "accepted", "a refused grant revoked its ruling");
      S.Close (Store);
   end;
   declare
      Project : constant String := Fresh ("task-withhold-last-bound", Apart => False);
   begin
      Say (Project, "/task new Keep one capability kind=analysis", "TASK-001");
      Say (Project, "/task edit TASK-001 permissions=read_source");
      Refused (Project, "/task withhold TASK-001 read_source", "could do nothing");
      Say (Project, "/task edit TASK-001 ""permissions=read_source; write_source""");
      declare
         Before_Task : constant String := R.Serialize (Definition (Project));
      begin
         Say (Project, "/task withhold TASK-001 run_tests", "already");
         Assert (R.Serialize (Definition (Project)) = Before_Task,
                 "withholding an absent explicit capability made another task revision");
      end;
      No_Work (Project);
   end;
exception
   when others =>
      S.Close (Store);
      raise;
end Task_Grants_Respect_Every_Upper_Bound;
