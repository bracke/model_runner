with Model_Runner.Framework.Transitions;

separate (Tests.Coverage_Cases)
procedure Work_Readiness_Advice (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Tr renames F.Transitions;
   Root : constant String := Fresh ("work-readiness-advice");
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Change : S.Transaction;
   Status : E.Error_Info;
   First, Waiting, Parent, Child : Unbounded_String;

   procedure Open is
   begin
      S.Open (Store, Root, Recovery, Status);
      Must (Status, "open advice fixture");
   end Open;

   function New_Task (Title : String; Depends_On : String := ""; Parent : String := "") return Unbounded_String is
      Fields : Tk.Field_Map;
      Id : Unbounded_String;
   begin
      Open;
      Fields.Insert ("title", Title);
      Fields.Insert ("kind", "analysis");
      if Depends_On /= "" then
         Fields.Insert ("depends_on", Depends_On);
      end if;
      if Parent /= "" then
         Fields.Insert ("parent", Parent);
      end if;
      Change := S.No_Changes;
      Tk.Create (Store, Change, Fields, Tr.User, "", Id, Status);
      Must (Status, "create advice task");
      S.Commit (Store, Change, Status);
      Must (Status, "commit advice task");
      S.Close (Store);
      return Id;
   end New_Task;

   procedure Move (Id : Unbounded_String; Next : String; Reason : String := "") is
   begin
      Open;
      Change := S.No_Changes;
      Tk.Move (Store, Change, To_String (Id), Next, Reason, Status => Status, Actor => Tr.User);
      Must (Status, "move advice task to " & Next);
      S.Commit (Store, Change, Status);
      Must (Status, "commit advice move");
      S.Close (Store);
   end Move;

   --  Advice must be descriptive: inspecting a blocked task must neither
   --  start its provider nor widen its grants nor silently accept a task.
   --  The complete definition and runtime record are checked independently
   --  of the words printed for every inspected task.
   procedure Advice (Line, Expected : String; Id : Unbounded_String := Null_Unbounded_String) is
      Defined_Before, Held_Before : R.Item;
      Config_Before : Unbounded_String;
      Calls_Before : F.Name_Lists.Vector;
      use type F.Name_Lists.Vector;
   begin
      Open;
      Config_Before := To_Unbounded_String (R.Serialize (Cf.Required (Store)));
      Calls_Before := S.Names (Store, F.Invocations_Area);
      if Id /= Null_Unbounded_String then
         Tk.Definition (Store, To_String (Id), Defined_Before, Status);
         Must (Status, "read task before advice");
         S.Read (Store, F.Tasks_Area, To_String (Id) & ".state", Held_Before, Status);
         Must (Status, "read task state before advice");
      end if;
      S.Close (Store);
      Says (Command (Root, Line), Expected);
      Open;
      Assert (R.Serialize (Cf.Required (Store)) = To_String (Config_Before), "advice changed configured authority");
      Assert (S.Names (Store, F.Invocations_Area) = Calls_Before, "advice unexpectedly invoked the provider");
      if Id /= Null_Unbounded_String then
         declare
            Defined_After, Held_After : R.Item;
         begin
            Tk.Definition (Store, To_String (Id), Defined_After, Status);
            Must (Status, "read task after advice");
            S.Read (Store, F.Tasks_Area, To_String (Id) & ".state", Held_After, Status);
            Must (Status, "read task state after advice");
            Assert (R.Serialize (Defined_After) = R.Serialize (Defined_Before), "advice redefined the task");
            Assert (R.Serialize (Held_After) = R.Serialize (Held_Before), "advice moved the task");
         end;
      end if;
      S.Close (Store);
   end Advice;

   procedure Fail_Work (Id : Unbounded_String) is
   begin
      Says (Command (Root, "/work " & To_String (Id),
                     Reply => "status: failed" & LF & "summary: independent fixture failure"), "failed");
      Open;
      Assert (Tk.State_Of (Store, To_String (Id)) = "failed", "failed provider did not produce failed native work");
      S.Close (Store);
   end Fail_Work;

   procedure Candidate_And_Retired is
   begin
      Advice ("/work all", "/task new");
      First := New_Task ("Inspect input boundaries");
      Advice ("/work " & To_String (First), "/task accept " & To_String (First), First);
      Advice ("/work all", "candidate tasks waiting to be accepted", First);
      Move (First, "rejected");
      Advice ("/work " & To_String (First), "/task reconsider " & To_String (First), First);
      Issue (Root, "/task reconsider " & To_String (First));
      Move (First, "accepted");
      Move (First, "cancelled", "operator ended the fixture");
      Advice ("/work " & To_String (First), "/task reopen " & To_String (First), First);
      Issue (Root, "/task accept " & To_String (First), Refused => True, Expected => "reopen");
      Issue (Root, "/task reopen " & To_String (First));
      Move (First, "blocked", "waiting for operator evidence");
      Advice ("/work " & To_String (First), "/task accept " & To_String (First), First);
      Advice ("/work all", To_String (First), First);
   end Candidate_And_Retired;

   procedure Dependencies is
   begin
      Waiting := New_Task ("Inspect dependency advice", Depends_On => To_String (First));
      Move (Waiting, "accepted");
      Advice ("/work " & To_String (Waiting), To_String (First), Waiting);
      Advice ("/work all", To_String (First), Waiting);
      Move (First, "accepted");
      Fail_Work (First);
      Advice ("/work " & To_String (Waiting), To_String (First), Waiting);
      Advice ("/work all", To_String (First), Waiting);
      --  An ended dependency remains a dependency. Advice may suggest
      --  reopening it; it cannot treat cancellation as successful work.
      Move (First, "accepted");
      Move (First, "cancelled", "operator ended prerequisite");
      Advice ("/work " & To_String (Waiting), "reopen", Waiting);
      Advice ("/work all", To_String (First), Waiting);
      Move (Waiting, "cancelled", "end dependency fixture");
   end Dependencies;

   procedure Parts is
   begin
      Parent := New_Task ("Inspect parent advice");
      Child := New_Task ("Inspect child advice", Parent => To_String (Parent));
      Move (Parent, "accepted");
      Advice ("/work " & To_String (Parent), "/task accept " & To_String (Child), Parent);
      Move (Child, "accepted");
      Move (Child, "blocked", "waiting for child evidence");
      Advice ("/work " & To_String (Parent), To_String (Child), Parent);
      Move (Child, "accepted");
      Fail_Work (Child);
      Advice ("/work " & To_String (Parent), To_String (Child), Parent);
      Move (Child, "accepted");
      Move (Child, "cancelled", "end child fixture");
      Move (Parent, "cancelled", "end parent fixture");
   end Parts;

   procedure Invalid_Options is
   begin
      Advice ("/work all steps=3", "steps= without model=");
      Advice ("/work all unsupported=yes", "work takes");
      Advice ("/work all profile=missing", "there is no map.model.missing");
      Advice ("/work all model=missing steps=0", "at least 1");
      Advice ("/work all model=missing steps=abc", "at least 1");
      Advice ("/work all model=missing steps=1000000", "at least 1");
   end Invalid_Options;
begin
   Initialize
     (Store, Root,
      "set execution.allowed = test" & LF
      & "profile checks = present: test -f tests/ready" & LF
      & "scalar task.profile.analysis = checks" & LF
      & "scalar verification.default = checks" & LF
      & "map permission.project.write_source = off" & LF);
   Dirs.Create_Path (Root & "/tests");
   Put (Root & "/tests/ready", "independent acceptance input" & LF);
   S.Close (Store);
   Candidate_And_Retired;
   Dependencies;
   Parts;
   Invalid_Options;
exception
   when others =>
      S.Close (Store);
      raise;
end Work_Readiness_Advice;
