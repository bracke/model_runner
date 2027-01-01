with Ada.Environment_Variables;
with Ada.Streams.Stream_IO;
with Model_Runner.Bytes;
with Model_Runner.CLI.Headless_Work;
with Model_Runner.Framework.Repository;
with Model_Runner.Processes;
with Tiny_Model;

separate (Tests.Workflow_Command_Cases)
procedure Native_Headless_Work_Keeps_Evidence (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Hw renames Model_Runner.CLI.Headless_Work;
   package Repo renames Model_Runner.Framework.Repository;
   package Process renames Model_Runner.Processes;
   Model : constant String := Slashed (D.Full_Name ("obj/native-work-contract.gguf"));
   --  The name the linker gives the program, which differs by host.
   Binary : constant String :=
     D.Full_Name
       (if D.Exists ("../bin/model_runner") then "../bin/model_runner" else "../bin/model_runner.exe");
   Reply : constant String := "status: done" & LF & "summary: Reviewed the fixture." & LF & "changed_files:";
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;

   type Binding is record
      Project, Source, Task_Revision, Policy : Unbounded_String;
   end record;

   function Invoke (Line : String) return Process.Result is
      Asked : Process.Request;
      First : Positive := Line'First;
   begin
      Asked.Program := To_Unbounded_String (Binary);
      Asked.Limit := 15.0;
      while First <= Line'Last loop
         declare
            Space : constant Natural := Ada.Strings.Fixed.Index (Line, " ", First);
            Last  : constant Positive := (if Space = 0 then Line'Last else Space - 1);
         begin
            Asked.Arguments.Append (To_Unbounded_String (Line (First .. Last)));
            exit when Space = 0;
            First := Space + 1;
         end;
      end loop;
      return Process.Run (Asked);
   end Invoke;

   procedure Verify_CLI (Line : String; Expected : Integer; Marker : String) is
      Result : constant Process.Result := Invoke (Line);
   begin
      Assert
        (Result.Started and then not Result.Stopped and then Result.Exit_Status = Expected
         and then Ada.Strings.Fixed.Index (To_String (Result.Output), Marker) > 0,
         "headless CLI contract mismatch for '" & Line & "': " & To_String (Result.Output)
         & LF & To_String (Result.Errors));
   end Verify_CLI;

   function Bound (Root : String) return Binding is
      Definition : R.Item;
      Value : Binding;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open native dispatch binding");
      Tk.Definition (Store, "TASK-001", Definition, Status);
      Check (Status, "read native dispatch definition");
      Value.Project := To_Unbounded_String (S.Project_Id (Store));
      Value.Source := To_Unbounded_String (Repo.Graph_Fingerprint (Repo.Now (Store)));
      Value.Task_Revision := To_Unbounded_String (R.Fingerprint_Of (Definition));
      Value.Policy := To_Unbounded_String (R.Fingerprint_Of (Cf.Required (Store)));
      S.Close (Store);
      return Value;
   end Bound;

   function Execute (Root, Operation : String; Identity : Binding; Timeout : String := "60") return Process.Result is
      Asked : Process.Request;
      procedure Add (Text : String) is
      begin
         Asked.Arguments.Append (To_Unbounded_String (Text));
      end Add;
   begin
      Asked.Program := To_Unbounded_String (Binary);
      Asked.Directory := To_Unbounded_String (Root);
      Asked.Limit := 90.0;
      Add ("work");
      Add ("execute");
      Add ("--project");
      Add (Root);
      Add ("--task");
      Add ("TASK-001");
      Add ("--operation-id");
      Add (Operation);
      Add ("--expected-task-revision");
      Add (To_String (Identity.Task_Revision));
      Add ("--expected-project-identity");
      Add (To_String (Identity.Project));
      Add ("--expected-source-fingerprint");
      Add (To_String (Identity.Source));
      Add ("--execution-policy");
      Add (To_String (Identity.Policy));
      Add ("--timeout-seconds");
      Add (Timeout);
      Add ("--noninteractive");
      Add ("--format");
      Add ("json");
      return Process.Run (Asked);
   end Execute;

   function Count (Area : F.Area; Prefix, Root : String) return Natural is
      Total : Natural := 0;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "read native result inventory");
      for Name of S.Names (Store, Area) loop
         if Ada.Strings.Fixed.Index (Name, Prefix) = Name'First then
            Total := Total + 1;
         end if;
      end loop;
      S.Close (Store);
      return Total;
   end Count;

   function Verification_Passed (Root, Id : String) return String is
      Value : R.Item;
      Passed : Unbounded_String;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open native verification evidence");
      S.Read (Store, F.Verification_Area, Id, Value, Status);
      Check (Status, "read native verification evidence");
      Passed := To_Unbounded_String (R.Get (Value, "passed"));
      S.Close (Store);
      return To_String (Passed);
   end Verification_Passed;
begin
   Verify_CLI ("work", 2, "MR-CLI-0001");
   Verify_CLI ("work capabilities", 2, "MR-CLI-0023");
   Verify_CLI ("work capabilities --format json", 0, "work-capabilities");
   Verify_CLI ("work capabilities --format xml", 2, "MR-CLI-0006");
   Verify_CLI ("work capabilities --format", 2, "MR-CLI-0004");
   Verify_CLI ("work capabilities --format json --bogus", 2, "MR-CLI-0003");
   Verify_CLI ("work inspect --format json", 2, "--project");
   Verify_CLI ("work inspect --format json --project /tmp", 2, "--task");
   Verify_CLI ("work status --format json --project /tmp", 2, "MR-CLI-0023");
   Verify_CLI ("work status --format json --project /tmp --operation-id bad/id", 2, "MR-CLI-0006");
   Verify_CLI ("work status --format json --project /tmp --operation-id phase12-status", 2, "MR-FRAMEWORK-0001");
   Verify_CLI ("work cancel --format json --project /tmp --operation-id phase12-cancel", 2, "MR-FRAMEWORK-0001");
   Verify_CLI ("work integrate --format json --project /tmp --operation-id phase12-integrate", 2,
               "MR-FRAMEWORK-0032");
   Verify_CLI ("work recover --format json --project /tmp", 2, "MR-FRAMEWORK-0001");
   Verify_CLI ("work recover --format json", 2, "--project");
   Verify_CLI ("work nonsense --format json", 2, "MR-CLI-0002");
   Verify_CLI
     ("work execute --format json --project /tmp --task TASK-001 --operation-id phase12-execute "
      & "--expected-task-revision revision --expected-project-identity project "
      & "--expected-source-fingerprint source --execution-policy policy --timeout-seconds 1 --noninteractive",
      2, "MR-FRAMEWORK-0001");
   Verify_CLI
     ("work execute --format json --project /tmp --task TASK-001 --operation-id phase12-execute "
      & "--expected-task-revision revision --expected-project-identity project "
      & "--expected-source-fingerprint source --execution-policy policy --timeout-seconds nope --noninteractive",
      2, "MR-CLI-0006");
   Verify_CLI
     ("work execute --format json --project /tmp --task TASK-001 --operation-id phase12-execute "
      & "--expected-task-revision revision --expected-project-identity project "
      & "--expected-source-fingerprint source --execution-policy policy --timeout-seconds 1 "
      & "--noninteractive --noninteractive",
      2, "MR-CLI-0008");

   declare
      Data : Model_Runner.Bytes.Byte_Array_Access;
      File : Ada.Streams.Stream_IO.File_Type;
   begin
      Tiny_Model.Build
        (Data, Room => 32_768, Forced_Output => Reply, End_After_Output => True,
         Template => Read ("fixtures/qwen3-coder-own.jinja"));
      Ada.Streams.Stream_IO.Create (File, Ada.Streams.Stream_IO.Out_File, Model);
      declare
         Block : Ada.Streams.Stream_Element_Array (1 .. Ada.Streams.Stream_Element_Offset (Data.all'Length))
           with Import, Address => Data.all'Address;
      begin
         Ada.Streams.Stream_IO.Write (File, Block);
      end;
      Ada.Streams.Stream_IO.Close (File);
      Model_Runner.Bytes.Free (Data);
   end;
   declare
      Root : constant String := Fresh
        ("native-headless-evidence", Apart => False,
         Policy => "scalar work.model = " & Model & LF & "map model.default = context=32768,reserve=1024" & LF);
      Settings : constant String := Root & "/model-runner.conf";
      Original, Repaired : Binding;
   begin
      Put (Settings, "backend = cpu" & LF & "threads = 1" & LF & "no-think = true" & LF
           & "temperature = 0" & LF & "seed = 1" & LF & "max-tokens = 3" & LF & "no-cache = true" & LF);
      Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Settings);
      Say (Root, "/task new Review checked fixture kind=analysis");
      Say (Root, "/task accept TASK-001");
      Original := Bound (Root);
      declare
         Inspected : constant String := Hw.Inspect_Task (Root, "TASK-001", Status);
      begin
         Check (Status, "inspect native ready task");
         Assert (Ada.Strings.Fixed.Index (Inspected, """ready"":true") > 0,
                 "native inspection did not bind a ready task");
      end;
      declare
         Failed : constant Process.Result := Execute (Root, "native-oracle-fails", Original);
      begin
         Assert (Failed.Started and then not Failed.Stopped and then Failed.Exit_Status /= 0,
                 "a native done answer bypassed the independent failing oracle: " & To_String (Failed.Output)
                 & LF & To_String (Failed.Errors));
         Assert (Task_State (Root) = "failed" and then Verification_Passed (Root, "VER-000001") = "false",
                 "native headless work omitted its independent failed verification: " & To_String (Failed.Output));
         Assert (Read (Root & "/src/hello.adb") = Before_Body and then Calls = 0,
                 "native dispatch used the controlled agent or rewrote the reviewed fixture");
         Assert (Count (F.Invocations_Area, "INV-", Root) = 1,
                 "native dispatch did not retain exactly one genuine inference invocation");
         Assert (Ada.Strings.Fixed.Index (Read (Root & "/.model_runner/runtime/harness.log"), "--compact") > 0,
                 "headless model work did not enable conversation compaction within its existing budgets");
      end;
      Put (Root & "/src/hello.adb", Fixed_Body);
      Say (Root, "/task accept TASK-001");
      Repaired := Bound (Root);
      declare
         Passed : constant Process.Result := Execute (Root, "native-oracle-passes", Repaired);
         Replayed : constant Process.Result := Execute (Root, "native-oracle-passes", Repaired);
         Conflicting : constant Process.Result := Execute (Root, "native-oracle-passes", Repaired, "59");
      begin
         Assert (Process.Succeeded (Passed) and then Task_State (Root) = "complete",
                 "native model-backed review did not complete after the independent repair: "
                 & To_String (Passed.Output) & LF & To_String (Passed.Errors));
         Assert (Process.Succeeded (Replayed) and then Replayed.Output = Passed.Output,
                 "native retry did not replay its byte-identical persisted outcome");
         Assert (Conflicting.Started and then not Conflicting.Stopped and then Conflicting.Exit_Status /= 0
                 and then Ada.Strings.Fixed.Index (To_String (Conflicting.Output), "MR-FRAMEWORK-0012") > 0,
                 "a conflicting operation identity started another native model call");
         Assert (Verification_Passed (Root, "VER-000001") = "false"
                 and then Verification_Passed (Root, "VER-000002") = "true",
                 "native completion replaced failed evidence or omitted current independent evidence");
         Assert (Count (F.Invocations_Area, "INV-", Root) = 2 and then Calls = 0
                 and then Read (Root & "/src/hello.adb") = Fixed_Body,
                 "native replay duplicated inference, used the controlled agent or changed protected review input");
      end;
   end;
   --  A controlled malformed reply after an edit reproduces native's
   --  kept-work lifecycle without claiming another genuine model outcome.
   --  The real model-backed dispatch and replay cases above remain separate.
   declare
      Root : constant String := Fresh ("native-headless-kept-failure", Apart => True);
      Said : Unbounded_String;
      Active : Unbounded_String;
   begin
      Say (Root, "/task new Repair checked fixture kind=implementation component=core");
      Say (Root, "/task accept TASK-001");
      Said := To_Unbounded_String
        (Issue (Root, "/work TASK-001", Report => "incomplete reply after the edit", Content => Fixed_Body));
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "read retained incomplete workspace");
      Active := To_Unbounded_String (Ws.Active_For (Store, "TASK-001"));
      S.Close (Store);
      Assert (Task_State (Root) = "verification" and then Length (Active) > 0,
              "fixture did not retain the incomplete agent's edits for review: " & To_String (Said));
      Assert (Read (Root & "/src/hello.adb") = Before_Body and then Calls = 1,
              "the controlled failure altered registered source or did not run exactly once");
      declare
         Inspected : constant String := Hw.Inspect_Task (Root, "TASK-001", Status);
      begin
         Check (Status, "inspect incomplete native work with retained edits");
         Assert (Ada.Strings.Fixed.Index (Inspected, """execution_state"":""failed""") > 0,
                 "live inspection confused retained edits with a completed invocation: " & Inspected);
      end;
   end;
exception
   when others =>
      S.Close (Store);
      raise;
end Native_Headless_Work_Keeps_Evidence;
