with Model_Runner.Framework.Repository;

separate (Tests.Workflow_Command_Cases)
procedure Repository_Views_Refresh_Without_Authority
  (T : in out AUnit.Test_Cases.Test_Case'Class)
is
   pragma Unreferenced (T);
   package Repo renames Model_Runner.Framework.Repository;
   Root : constant String := Fresh ("repository-command-refresh", Apart => False);
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;
   Before : Unbounded_String;
   First_Fingerprint : Unbounded_String;
   Replacement : constant String :=
     "package body Hello is" & LF & "   function Answer return Integer is (0);" & LF & "end Hello;" & LF;

   function Authority return String is
      Text : Unbounded_String;
      Value : R.Item;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open repository-view authority");
      for Area in F.Area loop
         if Area in F.Config_Area | F.Specs_Area | F.Requirements_Area | F.Decisions_Area
                    | F.Tasks_Area | F.Verification_Area | F.Invocations_Area
         then
            for Name of S.Names (Store, Area) loop
               S.Read (Store, Area, Name, Value, Status);
               Check (Status, "read repository-view authority " & Name);
               Append (Text, F.Area'Image (Area) & LF & Name & LF & R.Serialize (Value) & LF);
            end loop;
         end if;
      end loop;
      S.Close (Store);
      return To_String (Text);
   end Authority;

   procedure View (Line, Contains : String := "") is
   begin
      Say (Root, Line, Contains);
      Assert (Authority = To_String (Before), "a repository view changed authored history: " & Line);
      Assert (Calls = 0 and then Task_State (Root) = "candidate",
              "a repository view invoked a model or approved pending work");
   end View;
begin
   Put (Root & "/src/use_hello.adb",
        "with Hello;" & LF & "procedure Use_Hello is" & LF
        & "   Result : constant Integer := Hello.Value;" & LF
        & "begin" & LF & "   if Result /= 0 then raise Program_Error; end if;" & LF & "end Use_Hello;" & LF);
   Say (Root, "/task new Review refreshed source kind=analysis", "TASK-001");
   Before := To_Unbounded_String (Authority);
   for Line of F.Name_Lists.Vector'
     (["/scan", "/tree", "/tree src", "/sym Value", "/refs Hello.Value", "/deps Use_Hello",
       "/users Hello", "/trace src/hello.adb", "/impact src/hello.adb", "/trace TASK-001",
       "/sym src/hello.adb", "/refs src/hello.adb", "/sym TASK-001",
       "/deps Missing_Unit", "/users Missing_Unit", "/impact src/missing.adb"])
   loop
      View (Line);
   end loop;
   S.Open (Store, Root, Recovery, Status);
   Check (Status, "open first repository graph");
   declare
      Graph : constant Repo.Graph := Repo.Now (Store);
   begin
      Assert (not Repo.Find_Symbols (Graph, "Value").Is_Empty
              and then Repo.Find_Symbols (Graph, "Answer").Is_Empty,
              "initial repository views lost the actual source declarations");
      First_Fingerprint := To_Unbounded_String (Repo.Graph_Fingerprint (Graph));
   end;
   S.Close (Store);
   Assert (Read (Root & "/src/hello.adb") = Before_Body, "repository views edited the inspected source");

   --  These are explicit fixture edits, between views. The next queries
   --  must read the new source, without carrying forward a stale graph.
   Put (Root & "/src/hello.ads",
        "package Hello is" & LF & "   function Answer return Integer;" & LF & "end Hello;" & LF);
   Put (Root & "/src/hello.adb", Replacement);
   Put (Root & "/src/use_hello.adb",
        "with Hello;" & LF & "procedure Use_Hello is" & LF
        & "   Result : constant Integer := Hello.Answer;" & LF
        & "begin" & LF & "   if Result /= 0 then raise Program_Error; end if;" & LF & "end Use_Hello;" & LF);
   View ("/sym Answer", "src/hello");
   View ("/refs Hello.Answer");
   View ("/users Hello");
   View ("/trace TASK-001");
   S.Open (Store, Root, Recovery, Status);
   Check (Status, "reopen refreshed repository graph");
   declare
      Graph : constant Repo.Graph := Repo.Now (Store);
   begin
      Assert (Repo.Find_Symbols (Graph, "Value").Is_Empty
              and then not Repo.Find_Symbols (Graph, "Answer").Is_Empty
              and then Repo.Graph_Fingerprint (Graph) /= To_String (First_Fingerprint),
              "a source edit reused stale declarations or their source fingerprint");
   end;
   S.Close (Store);
   D.Delete_File (Root & "/src/use_hello.adb");
   View ("/scan");
   View ("/users Hello");
   View ("/impact src/use_hello.adb");
   S.Open (Store, Root, Recovery, Status);
   Check (Status, "reopen graph after removing a caller");
   Assert (Repo.Dependents_Of (Repo.Now (Store), "hello").Is_Empty,
           "removing the only caller retained its dependency edge");
   S.Close (Store);
   Assert (Read (Root & "/src/hello.adb") = Replacement and then Authority = To_String (Before),
           "querying a refreshed graph rewrote implementation or authored authority");
exception
   when others =>
      S.Close (Store);
      raise;
end Repository_Views_Refresh_Without_Authority;
