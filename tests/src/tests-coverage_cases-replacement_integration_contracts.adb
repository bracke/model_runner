with Hostkit;
with Hostkit.Process;
with Model_Runner.Framework.Workspaces;

separate (Tests.Coverage_Cases)
procedure Replacement_Integration_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Ws renames F.Workspaces;
   use type F.Name_Lists.Vector;
   Root : constant String := Fresh ("replacement-integration-contracts");
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;
   First, Second : Ws.Workspace;
   One_Id, Two_Id : Unbounded_String;
   Original : constant String := "first" & LF & "baseline" & LF & "last" & LF;
   One : constant String := "first" & LF & "first task" & LF & "last" & LF;
   Two : constant String := "first" & LF & "second task" & LF & "last" & LF;
   Invocations : F.Name_Lists.Vector;

   procedure Open is
   begin
      S.Open (Store, Root, Recovery, Status);
      Must (Status, "open replacement integration fixture");
   end Open;

   procedure Git (Words : F.Name_Lists.Vector) is
      Args : Hostkit.String_Vectors.Vector;
      Code : Integer;
      Program : constant String := Hostkit.Process.Locate ("git");
   begin
      for Word of F.Name_Lists.Vector'(["-C", Root, "-c", "user.name=coverage", "-c", "user.email=test@invalid"])
      loop
         Args.Append (To_Unbounded_String (Word));
      end loop;
      for Word of Words loop
         Args.Append (To_Unbounded_String (Word));
      end loop;
      Assert (Program /= "" and then Hostkit.Process.Run (Program, Args, Code) and then Code = 0,
              "native Git fixture operation did not succeed");
   end Git;

   procedure State_Is (Id, Expected : String) is
   begin
      Open;
      Assert (Tk.State_Of (Store, Id) = Expected, "replacement integration changed " & Id & " unexpectedly");
      S.Close (Store);
   end State_Is;

   procedure Source_Is (Expected : String) is
   begin
      Assert (Read (Root & "/src/shared.txt") = Expected,
              "replacement integration lost independently expected source bytes");
      Assert (Read (Root & "/src/unrelated.txt") = "unrelated owner content" & LF,
              "replacement integration changed unrelated production source");
   end Source_Is;

   procedure Work (Id, Text : String) is
      Output : constant String := Command
        (Root, "/work " & Id,
         "status: done" & LF & "summary: candidate" & LF & "changed_files: src/shared.txt",
         "src/shared.txt", Text);
   begin
      Assert (Ada.Strings.Fixed.Index (Output, "MR-") = 0, "candidate failed: " & Output);
      State_Is (Id, "verification");
      Source_Is (Original);
   end Work;
begin
   Initialize
     (Store, Root,
      "set components = parser" & LF & "map component.parser = roots=src/" & LF
      & "scalar work.isolation = workspace" & LF
      & "set execution.allowed = test" & LF
      & "profile checks = present: test -f tests/ready" & LF
      & "scalar verification.default = checks" & LF
      & "scalar task.profile.implementation = checks" & LF
      & "map permission.project.write_source = roots=src/" & LF);
   S.Close (Store);
   Dirs.Create_Path (Root & "/src");
   Dirs.Create_Path (Root & "/tests");
   Put (Root & "/src/shared.txt", Original);
   Put (Root & "/src/unrelated.txt", "unrelated owner content" & LF);
   Put (Root & "/tests/ready", "independent check fixture" & LF);
   Git (["add", "src", "tests"]);
   Git (["commit", "-q", "-m", "independent integration baseline"]);
   Issue (Root, "/task new First candidate kind=implementation component=parser");
   Issue (Root, "/task new Second candidate kind=implementation component=parser");
   Issue (Root, "/task accept TASK-001");
   Issue (Root, "/task accept TASK-002");
   Work ("TASK-001", One);
   Work ("TASK-002", Two);
   Open;
   One_Id := To_Unbounded_String (Ws.Active_For (Store, "TASK-001"));
   Two_Id := To_Unbounded_String (Ws.Active_For (Store, "TASK-002"));
   Ws.Read (Store, To_String (One_Id), First, Status);
   Must (Status, "read first replacement candidate");
   Ws.Read (Store, To_String (Two_Id), Second, Status);
   Must (Status, "read second replacement candidate");
   Invocations := S.Names (Store, F.Invocations_Area);
   S.Close (Store);
   Assert (One_Id /= Two_Id, "two independent attempts shared a workspace");
   Issue (Root, "/task integrate TASK-001", Expected => "TASK-001");
   State_Is ("TASK-001", "complete");
   Source_Is (One);
   Issue (Root, "/git", Expected => "TASK-001");

   --  The second attempt was made before the first finished, so taking
   --  its unchanged copy over the first is a replacement, not a merge.
   Issue (Root, "/task integrate TASK-002", Refused => True, Expected => "conflict");
   State_Is ("TASK-002", "verification");
   Source_Is (One);
   declare
      Merge : constant String := Dirs.Containing_Directory (To_String (Second.Path)) & "/merge";
   begin
      Dirs.Create_Path (Merge & "/src");
      Put (Merge & "/src/shared.txt", Two);
      Remove (To_String (Second.Path) & "/tests/ready");
      Says (Command (Root, "/task integrate TASK-002 resolved anyway"), "did not pass");
      State_Is ("TASK-002", "verification");
      Source_Is (One);
      Put (To_String (Second.Path) & "/tests/ready", "independent check fixture" & LF);
      Says (Command (Root, "/task integrate TASK-002 resolved"), "resolved anyway");
      State_Is ("TASK-002", "verification");
      Source_Is (One);
      Issue (Root, "/task integrate TASK-002 resolved anyway", Expected => "TASK-002");
   end;
   State_Is ("TASK-002", "complete");
   State_Is ("TASK-001", "complete");
   Source_Is (Two);
   Issue (Root, "/task audit TASK-001", Expected => "replaced");
   Issue (Root, "/task audit TASK-002", Expected => "replaced");
   Issue (Root, "/git", Expected => "TASK-002");

   --  Keep the exact project bytes replaced by the explicit instruction.
   --  A later manual edit must not be attributed wholly to the task.
   Open;
   declare
      Copies : constant F.Name_Lists.Vector := Ws.Kept_Copies (Store);
      Found : Boolean := False;
   begin
      for Copy of Copies loop
         declare
            Path : constant String := S.Root (Store) & "/runtime/" & Copy & "/src/shared.txt";
         begin
            if Dirs.Exists (Path) and then Read (Path) = One then
               Found := True;
            end if;
         end;
      end loop;
      Assert (Found, "explicit replacement retained no exact recovery copy of the first task's bytes");
   end;
   Assert (S.Names (Store, F.Invocations_Area) = Invocations,
           "candidate integration executed another model invocation");
   S.Close (Store);
   Put (Root & "/src/shared.txt", Two & "developer continuation" & LF);
   declare
      Output : constant String := Command (Root, "/git");
   begin
      Assert (Ada.Strings.Fixed.Index (Output, "edited after") > 0
              or else Ada.Strings.Fixed.Index (Output, "changed by no task") > 0,
              "a developer edit was attributed wholly to model work: " & Output);
   end;
   Issue (Root, "/task integrate TASK-002", Refused => True, Expected => "already");
   Assert (Read (Root & "/src/shared.txt") = Two & "developer continuation" & LF,
           "replayed integration replaced a later developer edit");
exception
   when others =>
      S.Close (Store);
      raise;
end Replacement_Integration_Contracts;
