with GNAT.SHA256;
with Hostkit.Directory_Listing;
with Model_Runner.Framework.Headless_Operations;
with Model_Runner.Framework.Integration_Preimages;
with Model_Runner.Framework.Qualified_Integration;
with Model_Runner.Framework.Qualified_Recovery;
with Model_Runner.Framework.Recovery_Claims;
with Model_Runner.Framework.Results;
with Model_Runner.Race_Points;
with Model_Runner.Text;

separate (Tests.Framework_Cases)
procedure Qualified_Integration_Is_Enforced (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package QI renames Model_Runner.Framework.Qualified_Integration;
   package Cn renames Model_Runner.Framework.Candidates;
   package Rs renames Model_Runner.Framework.Results;
   package Ip renames Model_Runner.Framework.Integration_Preimages;
   Store : aliased S.Store;
   Change : S.Transaction;
   Status : E.Error_Info;
   Id : Unbounded_String;
   Done, Taken_In : Wk.Report;
   Native_Execution : Cn.Execution;
   Candidate : Cn.Descriptor;
   Claim, Wrong : QI.Claim;
   Permit, Replayed, Refused : QI.Permit;
   Project, Tree, Baseline, Revision, Policy : Unbounded_String;
   Defined : R.Item;
   Source : Unbounded_String;
   Taken : F.Name_Lists.Vector;
   Authority : constant String := Dirs.Full_Name (Fresh ("qualified-authority"));
   Database : constant String := Authority & "/authority.db";
   Probe : constant String := Dirs.Full_Name ("bin/qualification_authority_probe" & Hostkit.Fs.Executable_Suffix);
   Required : Boolean;
   Old_Changed : constant String := "package Changed is pragma Pure; end Changed;" & LF;
   Old_Removed : constant String := "package Removed is end Removed;" & LF;
   Old_Data : constant String := "original mode fixture" & LF;

   function Q (Text : String) return String renames Model_Runner.Text.JSON_Quoted;
   function Frame (Name, Text : String) return String is
     (Name & "=" & Ada.Strings.Fixed.Trim (Text'Length'Image, Ada.Strings.Both) & ":" & Text & LF);

   function State_Snapshot return String is
      Text : Unbounded_String;
      Value : R.Item;
      Read : E.Error_Info;
   begin
      for Area in F.Area loop
         for Name of S.Names (Store, Area) loop
            S.Read (Store, Area, Name, Value, Read);
            Assert (E.Is_Ok (Read), "qualified fixture could not read its complete native state");
            Append (Text, Area'Image & LF & Name & LF & R.Serialize (Value));
         end loop;
      end loop;
      return To_String (Text);
   end State_Snapshot;

   procedure Journal (Stage, Payload : String) is
      Value : Rs.Result :=
        (Kind => Rs.Diagnostic,
         Producer => To_Unbounded_String (Model_Runner.Framework.Headless_Operations.Producer_Prefix & Stage),
         Summary => To_Unbounded_String ("explicitly simulated headless execution " & Stage),
         Payload => To_Unbounded_String (Payload), Provenance => Claim.Execution_Operation,
         References => Id, others => <>);
   begin
      Rs.Add (Store, Change, Value, Status);
      if E.Is_Ok (Status) then
         S.Commit (Store, Change, Status);
      end if;
      Assert (E.Is_Ok (Status), "simulated native execution receipt could not be retained");
   end Journal;

   procedure Mutate_Workspace is
   begin
      Put_File (To_String (Tree) & "/src/hello.adb", "substituted after native journal intent");
   end Mutate_Workspace;

   procedure Check_Preimage_Publication is separate;
   procedure Check_Original_Mode is separate;
   procedure Check_Original_Mode_During_Authorization is separate;

   procedure Read_Only_Attempt is
      Reader : S.Store;
      Uncommitted : S.Transaction;
      Original : Ip.Descriptor;
      Refused : E.Error_Info;

      function Publication_Snapshot (Path : String) return String is
         Entries : Hostkit.Directory_Listing.Entry_Vectors.Vector;
         Parts : F.Name_Lists.Vector;
         Text : Unbounded_String;
         Known : Boolean;
         Mode : Natural;
         package Sorting is new F.Name_Lists.Generic_Sorting;
      begin
         if not Dirs.Exists (Path) then
            return "absent";
         end if;
         Mode := Hostkit.Metadata.File_Permission_Bits (Path, Known);
         Assert (Known and then Hostkit.Directory_Listing.List (Path, Entries),
                 "cannot inspect complete retained preimage publication");
         Append (Text, Mode'Image & LF);
         for Listed of Entries loop
            declare
               Name : constant String := Path & "/" & Listed.Name;
               Bits : constant Natural := Hostkit.Metadata.File_Permission_Bits (Name, Known);
            begin
               Assert (Known and then not Hostkit.Fs.Is_Link (Name), "unexpected linked or unreadable preimage");
               Parts.Append
                 (String'
                    (Listed.Name & LF & Bits'Image & LF
                     & (if Dirs."=" (Dirs.Kind (Name), Dirs.Directory) then Publication_Snapshot (Name)
                        else GNAT.SHA256.Digest (Read_Whole (Name)))));
            end;
         end loop;
         Sorting.Sort (Parts);
         for Part of Parts loop
            Append (Text, Part & LF);
         end loop;
         return To_String (Text);
      end Publication_Snapshot;
   begin
      S.Open_To_Read (Reader, To_String (Project), Refused);
      Assert (E.Is_Ok (Refused), "cannot inspect active native integration without taking its writer lock");
      declare
         Home : constant String := S.Root (Reader) & "/runtime/qualified-preimages";
         Before : constant String := Publication_Snapshot (Home);
      begin
         Ip.Capture (Reader, Uncommitted, Permit, Original, Refused);
         Assert (E.Is_Error (Refused) and then Ip.Encoded (Original) = ""
                 and then Publication_Snapshot (Home) = Before,
                 "read-only native handle changed original-byte evidence during another writer's integration");
      end;
      S.Close (Reader);
   end Read_Only_Attempt;

   procedure Reject_Authority (Mode : String) is
   begin
      Put_File (Database, Mode & LF);
      QI.Authorize (Store, Claim, Refused, Status);
      Assert (E.Is_Error (Status), "native guard accepted the independent authority's " & Mode & " response");
      QI.Check (Store, To_String (Native_Execution.Workspace_Id), Refused, Source, Status);
      Assert (E.Is_Error (Status) and then Length (Source) = 0, "failed authorization leaked a usable native permit");
      Assert (not Dirs.Exists (To_String (Project) & "/src/hello.adb"), "refused authorization integrated source");
   end Reject_Authority;

   procedure Refuse_Policy (Key, Text : String) is
      Updates : Cf.Value_Maps.Map;
      Plan : Cf.Change_Plan;
      Before : constant String := R.Serialize (Cf.Required (Store));
   begin
      Updates.Include (Key, Text);
      Cf.Plan_Change (Store, Updates, Plan, Status);
      Assert (E.Is_Error (Status) and then R.Serialize (Cf.Required (Store)) = Before,
              "qualified configuration accepted an unsafe change or changed its effective policy: " & Key);
   end Refuse_Policy;

   function Native_Program return String
   is (Dirs.Full_Name
         (if Dirs.Exists ("../bin/model_runner.exe") then "../bin/model_runner.exe" else "../bin/model_runner"));

   function CLI (Path : String; Operation : String := "simulated-execution-1"; Format : Boolean := True)
                 return Model_Runner.Processes.Result is
      Asked : Model_Runner.Processes.Request;
      procedure Add (Text : String) is
      begin
         Asked.Arguments.Append (To_Unbounded_String (Text));
      end Add;
   begin
      Asked.Program := To_Unbounded_String (Native_Program);
      Asked.Limit := 10.0;
      Add ("work");
      Add ("integrate-qualified");
      Add ("--project");
      Add (To_String (Project));
      if Operation /= "" then
         Add ("--operation-id");
         Add (Operation);
      end if;
      if Path /= "" then
         Add ("--integration-request");
         Add (Path);
      end if;
      if Format then
         Add ("--format");
         Add ("json");
      end if;
      return Model_Runner.Processes.Run (Asked);
   end CLI;

   type Recovery_Case is (Native_Blocked, Native_Complete, Reopen_Forbidden);
   procedure Check_Completed_Recovery (Forbidden : Boolean) is separate;
   procedure Check_Preimages is separate;
   procedure Check_Recovery (Integration_Outcome : String) is separate;

   type Limited_Agent is new Wk.Agent_Runner with null record;
   overriding procedure Run
     (Self : Limited_Agent; Prompt_Path, Project : String;
      Answer : out Unbounded_String; Status : out E.Error_Info)
   is
      pragma Unreferenced (Self, Prompt_Path, Project);
   begin
      Answer := Null_Unbounded_String;
      Status := E.Make (E.Framework_Limit_Exceeded);
      E.Add_Text (Status, "name", "the agent's steps");
   end Run;

   --  A path as a template writes it: a backslash starts an escape there, and
   --  Windows paths hold them ("\tests" is a tab and "ests").
   function Written (Path : String) return String is
      Text : Unbounded_String;
   begin
      for C of Path loop
         Append (Text, (if C = '\' then "\\" else [1 => C]));
      end loop;
      return To_String (Text);
   end Written;

   Guard : constant String :=
     "scalar work.integrate = qualified" & LF
     & "scalar work.isolation = workspace" & LF & "scalar work.backend = copy" & LF
     & "scalar execution.confine_writes = true" & LF
     & "scalar work.qualification_program = " & Written (Probe) & LF
     & "scalar work.qualification_program_sha256 = " & GNAT.SHA256.Digest (Read_Whole (Probe)) & LF
     & "scalar work.qualification_database = " & Written (Database) & LF
     & "scalar work.qualification_issuer = test-authority" & LF;
begin
   Put_File (Database, "authorize" & LF);
   Task_Project (Store, "qualified-step-limit", Guard & "scalar work.qualification_timeout = 1" & LF);
   Tk.Create (Store, Change, Fields ("Inspect source", "analysis"), "user", "", Id, Status);
   S.Commit (Store, Change, Status);
   Tk.Move (Store, Change, To_String (Id), "accepted", "", Status => Status);
   S.Commit (Store, Change, Status);
   Wk.Execute (Store, To_String (Id), Limited_Agent'(null record), Cx.Profile (Store, ""), Done, Status);
   Assert (E.Is_Ok (Status) and then Done.Final_State = "failed" and then Done.Changed_Files.Is_Empty
           and then Index (Done.Reason, "exhausted its steps") > 0,
           "empty qualified step stop was not retryable: " & Code_Of (Status) & " " & To_String (Done.Reason));
   S.Close (Store);
   for Case_Kind in Recovery_Case loop
      --  The other cases run a check held to its workspace, which takes
      --  bwrap: a host without one refuses them, as its own test says.
      exit when Case_Kind /= Native_Blocked
        and then Hostkit.Host."/=" (Hostkit.Host.Current, Hostkit.Host.Linux)
        and then Hostkit.Process.Locate ("bwrap") = "";
      Put_File (Database, "authorize" & LF);
      Task_Project
        (Store, "qualified-integration",
         Guard
         & "scalar task.isolation.analysis = project" & LF
         & "scalar work.qualification_timeout = 1" & LF
         & (if Case_Kind not in Native_Complete | Reopen_Forbidden then "" else
              "profile checks = present: test -f src/hello.adb" & LF
              & "set execution.allowed = test" & LF
              & "scalar task.profile.analysis = checks" & LF
              & "scalar verification.default = checks" & LF)
         & (if Case_Kind = Reopen_Forbidden then "set task.forbidden = complete -> accepted" & LF else ""));
      Project := To_Unbounded_String (Dirs.Full_Name (Fresh_Root (Store)));
      Dirs.Create_Path (To_String (Project) & "/src");
      Put_File (To_String (Project) & "/src/shared.ads", "package Shared is end Shared;" & LF);
      Put_File (To_String (Project) & "/src/changed.ads", Old_Changed);
      Put_File (To_String (Project) & "/src/removed.ads", Old_Removed);
      Put_File (To_String (Project) & "/src/run.dat", Old_Data);
      Assert (Hostkit.Metadata.Set_Permissions (To_String (Project) & "/src/run.dat", 8#750#),
              "qualified preimage fixture could not retain its original executable permissions");
      Rp.Keep (Store, Change, Rp.Scan (To_String (Project)), Status);
      S.Commit (Store, Change, Status);
      Tk.Create (Store, Change, Fields ("Inspect src/shared.ads", "analysis"), "user", "", Id, Status);
      S.Commit (Store, Change, Status);
      Tk.Move (Store, Change, To_String (Id), "accepted", "", Status => Status);
      S.Commit (Store, Change, Status);
      declare
         Before : constant String := State_Snapshot;
         Updates : Cf.Value_Maps.Map;
         Plan : Cf.Change_Plan;
         New_Revision : Natural;
      begin
         Wk.Execute
           (Store, To_String (Id),
            Scripted_Agent'(File => To_Unbounded_String ("src/hello.adb"),
                            Answer => To_Unbounded_String ("status: done" & LF & "summary: candidate"),
                            Broken => False),
            Cx.Profile (Store, ""), Done, Status);
         Assert (Status.Code = E.Framework_Integration_Refused and then State_Snapshot = Before,
                 "task-kind isolation override bypassed qualified policy or consumed an execution generation");
         Updates.Include ("scalar.task.isolation.analysis", "workspace");
         Cf.Plan_Change (Store, Updates, Plan, Status);
         if E.Is_Ok (Status) then
            Cf.Reconfigure (Store, Plan, New_Revision, Status);
         end if;
         Assert (E.Is_Ok (Status) and then New_Revision > 1,
                 "qualified fixture could not repair its unsafe task-kind isolation override");
      end;
      Refuse_Policy ("scalar.work.integrate", "manual");
      Refuse_Policy ("scalar.work.isolation", "project");
      Refuse_Policy ("scalar.execution.confine_writes", "false");
      Refuse_Policy ("scalar.work.qualification_program", "relative-verifier");
      Refuse_Policy ("scalar.work.qualification_database", "relative-authority");
      Refuse_Policy ("scalar.work.qualification_program_sha256", "bad-digest");
      Refuse_Policy ("scalar.work.qualification_issuer", "   ");
      Refuse_Policy ("scalar.work.qualification_timeout", "0");
      Refuse_Policy ("scalar.work.qualification_timeout", "01");
      Tk.Definition (Store, To_String (Id), Defined, Status);
      Revision := To_Unbounded_String (R.Fingerprint_Of (Defined));
      Baseline := To_Unbounded_String (Rp.Graph_Fingerprint (Rp.Now (Store)));
      Policy := To_Unbounded_String (R.Fingerprint_Of (Cf.Required (Store)));
      QI.Requirement (Store, Required, Status);
      Assert (E.Is_Ok (Status) and then Required,
              "qualified configuration did not retain the native guard requirement");
      Assert (not QI.Deadline_Holds (QI.No_Permit), "empty permit satisfied an integration deadline");
      Wk.Execute
        (Store, To_String (Id),
         Scripted_Agent'(File => To_Unbounded_String ("src/hello.adb"),
                         Answer => To_Unbounded_String ("status: done" & LF & "summary: candidate"), Broken => False),
         Cx.Profile (Store, ""), Done, Status);
      Assert (E.Is_Ok (Status) and then To_String (Done.Final_State) = "verification",
              "qualified scripted execution did not wait for independent integration: " & Code_Of (Status)
              & " " & To_String (Done.Final_State) & " " & To_String (Done.Reason));
      Tk.Effective (Store, To_String (Id), Defined, Status);
      Native_Execution :=
        (Project_Id => To_Unbounded_String (S.Project_Id (Store)), Task_Id => Id,
         Generation => To_Unbounded_String (R.Get (Defined, "runtime.generation")),
         Workspace_Id => Done.Workspace_Id, Invocation_Id => Done.Invocation_Id);
      declare
         Workspace : Ws.Workspace;
      begin
         Ws.Read (Store, To_String (Done.Workspace_Id), Workspace, Status);
         Tree := Workspace.Path;
      end;
      Put_File (To_String (Tree) & "/src/changed.ads", "package Changed is type Id is new Integer; end Changed;" & LF);
      Dirs.Delete_File (To_String (Tree) & "/src/removed.ads");
      Put_File (To_String (Tree) & "/src/run.dat", "modified mode fixture" & LF);
      --  The project's file has another mode than the workspace's copy, as all have on Windows: it stays.
      Assert (Hostkit.Metadata.Set_Permissions (To_String (Project) & "/src/changed.ads", 8#640#),
              "cannot give a project's file its own mode");
      Assert (Hostkit.Metadata.Set_Permissions (To_String (Tree) & "/src/run.dat", 8#700#),
              "qualified preimage fixture could not change its candidate executable permissions");
      Cn.Export (Store, Native_Execution, Candidate, Status);
      Assert (E.Is_Ok (Status), "qualified fixture could not seal its native candidate: "
              & E.Text_Of (Status, "detail"));
      Claim :=
        (Execution_Operation => To_Unbounded_String ("simulated-execution-1"),
         Integration_Operation => To_Unbounded_String ("qualified-integration-1"),
         Candidate_Id => To_Unbounded_String (Cn.Identity (Candidate)),
         Qualification_Id => To_Unbounded_String ("explicitly-simulated-qualification"),
         Qualification_SHA256 => To_Unbounded_String (String'[1 .. 64 => 'a']),
         Coordinator_Policy => To_Unbounded_String (String'[1 .. 64 => 'b']),
         Lease_Resource => To_Unbounded_String ("test-project-integration"),
         Lease_Owner => To_Unbounded_String ("test-independent-coordinator"), Fence => 1);
      declare
         Before : constant String := State_Snapshot;
         Original : Ip.Descriptor;
      begin
         Ip.Capture (Store, Change, QI.No_Permit, Original, Status);
         Assert (E.Is_Error (Status) and then Ip.Encoded (Original) = "" and then State_Snapshot = Before,
                 "caller data without opaque authority could create native preimage evidence");
         Ip.Read (Store, To_String (Claim.Integration_Operation), Original, Status);
         Assert (Status.Code = E.Framework_Not_Found and then Ip.Encoded (Original) = "",
                 "unapplied integration invented original-byte recovery evidence");
         Ws.Integrate (Store, Change, To_String (Done.Workspace_Id), True, Taken, Status);
         Assert (E.Is_Error (Status) and then Taken.Is_Empty and then State_Snapshot = Before,
                 "boolean native permission bypassed qualified integration or changed unrelated state");
         Wk.Take_In (Store, To_String (Id), Taken_In, Status);
         Assert (E.Is_Error (Status) and then State_Snapshot = Before,
                 "shared native Work entry bypassed qualified integration or changed unrelated state");
         QI.Authorize (Store, Claim, Refused, Status);
         Assert (E.Is_Error (Status) and then State_Snapshot = Before,
                 "candidate without original headless execution evidence obtained authority");
      end;

      --  This is explicit owner boundary simulation, not a real model run or
      --  evidence that any coordinator qualification predicate has passed.
      Journal
        ("intent", Frame ("schema_version", "1") & Frame ("operation_id", To_String (Claim.Execution_Operation))
         & Frame ("project", To_String (Project)) & Frame ("task_id", To_String (Id))
         & Frame ("expected_task_revision", To_String (Revision))
         & Frame ("expected_project_identity", S.Project_Id (Store))
         & Frame ("expected_source_fingerprint", To_String (Baseline)) & Frame ("execution_policy", To_String (Policy))
         & Frame ("timeout_seconds", "30") & Frame ("noninteractive", "true"));
      Journal ("invoking", "explicitly simulated invocation intent");
      Journal
        ("outcome", "{""schema_version"":1,""kind"":""work-operation"",""operation_id"":"
         & Q (To_String (Claim.Execution_Operation)) & ",""project_identity"":" & Q (S.Project_Id (Store))
         & ",""task_id"":" & Q (To_String (Id)) & ",""task_revision"":" & Q (To_String (Revision))
         & ",""source_fingerprint"":" & Q (To_String (Baseline)) & ",""execution_policy"":" & Q (To_String (Policy))
         & ",""execution_generation"":" & Q (To_String (Native_Execution.Generation))
         & ",""workspace_id"":" & Q (To_String (Native_Execution.Workspace_Id))
         & ",""audit_reference"":" & Q (To_String (Native_Execution.Invocation_Id))
         & ",""execution_state"":""awaiting_integration"",""result"":""success""}");
      Check_Original_Mode_During_Authorization;
      Reject_Authority ("refuse");
      Reject_Authority ("malformed");
      Reject_Authority ("expired");
      Reject_Authority ("timeout");
      Put_File (Database, "authorize" & LF);
      QI.Authorize (Store, Claim, Permit, Status);
      Assert (E.Is_Ok (Status), "independent simulated authority could not issue a native permit: "
              & Code_Of (Status) & " " & E.Text_Of (Status, "detail"));
      QI.Check (Store, To_String (Done.Workspace_Id), Permit, Source, Status);
      Assert (E.Is_Ok (Status) and then To_String (Source) = Cn.Source_Root (Store, Candidate),
              "valid native permit did not select the sealed candidate source");
      Check_Original_Mode;
      Put_File (Database, "refuse" & LF);
      QI.Check (Store, To_String (Done.Workspace_Id), Permit, Source, Status);
      Assert (E.Is_Error (Status), "retained native permit overrode a revoked independent authority decision");
      Put_File (Database, "authorize" & LF);
      QI.Authorize (Store, Claim, Replayed, Status);
      Assert (E.Is_Ok (Status), "exact authorized request did not reconcile its immutable independent decision");
      Wrong := Claim;
      Wrong.Qualification_Id := To_Unbounded_String ("substituted-evidence");
      QI.Authorize (Store, Wrong, Refused, Status);
      Assert (E.Is_Error (Status), "integration operation accepted substituted qualification evidence");
      Wrong := Claim;
      Wrong.Integration_Operation := To_Unbounded_String ("another-integration-same-fence");
      QI.Authorize (Store, Wrong, Refused, Status);
      Assert (E.Is_Error (Status), "another integration operation reused an already-bound fence");
      QI.Check (Store, "WS-WRONG", Permit, Source, Status);
      Assert (E.Is_Error (Status) and then Length (Source) = 0, "permit authorized another workspace");
      Wk.Take_In (Store, To_String (Id), Taken_In, Status, Semantic_Accepted => True, Authority => Permit);
      Assert (E.Is_Error (Status), "qualified integration overrode independent semantic conflict policy");
      declare
         Saved : constant String := Read_Whole (To_String (Tree) & "/src/hello.adb");
      begin
         Mutate_Workspace;
         QI.Check (Store, To_String (Done.Workspace_Id), Permit, Source, Status);
         Assert (E.Is_Error (Status), "permit accepted workspace byte substitution after authorization");
         Put_File (To_String (Tree) & "/src/hello.adb", Saved);
         Model_Runner.Race_Points.Arm
           (Model_Runner.Race_Points.Take_In_Writes, Check_Preimage_Publication'Unrestricted_Access);
         Wk.Take_In (Store, To_String (Id), Taken_In, Status, Authority => Permit);
         Assert (E.Is_Error (Status) and then not Dirs.Exists (To_String (Project) & "/src/hello.adb"),
                 "pre-write candidate substitution escaped the final guard or rollback");
         Put_File (To_String (Tree) & "/src/hello.adb", Saved);
         Model_Runner.Race_Points.Arm (Model_Runner.Race_Points.Take_In_Writes, Read_Only_Attempt'Unrestricted_Access);
         S.Close (Store);
         declare
            First : constant String := Model_Runner.CLI.Headless_Work.Integrate_Qualified
              (To_String (Project), Claim, Status);
            Again : Unbounded_String;
            Claim_Path : constant String := Authority & "/claim.json";
            Bad_Path : constant String := Authority & "/bad-claim.json";

            procedure Refuse_CLI (Path : String; Operation : String := "simulated-execution-1";
                                  Format : Boolean := True) is
               Ran : constant Model_Runner.Processes.Result := CLI (Path, Operation, Format);
            begin
               Assert (Ran.Started and then not Ran.Stopped and then not Ran.Truncated and then Ran.Exit_Status /= 0,
                       "invalid qualified CLI request was accepted or not bounded: " & To_String (Ran.Output));
               Assert (Read_Whole (To_String (Project) & "/src/hello.adb") = "later developer change",
                       "rejected qualified CLI request overwrote a later developer change");
            end Refuse_CLI;
         begin
            Assert (E.Is_Ok (Status) and then Read_Whole (To_String (Project) & "/src/hello.adb") = Saved,
                    "qualified headless native candidate did not integrate its exact sealed bytes: "
                    & Code_Of (Status) & " " & E.Text_Of (Status, "detail") & " " & First);
            Assert (Ada.Strings.Fixed.Index (First, """kind"":""qualified-integration-outcome-v1""") /= 0
                    and then Ada.Strings.Fixed.Index
                      (First, """verification_state"":"
                       & Q (if Case_Kind = Native_Blocked then "unavailable" else "succeeded")) /= 0,
                    "unexpected qualified verification for " & Case_Kind'Image & ": " & First);
            Check_Preimages;
            if Case_Kind = Native_Blocked then
               Check_Recovery (First);
            else
               Check_Completed_Recovery (Case_Kind = Reopen_Forbidden);
            end if;
            Put_File (To_String (Project) & "/src/hello.adb", "later developer change");
            Put_File (Database, "refuse" & LF);
            declare
               Recovery : S.Recovery_Report;
            begin
               S.Open (Store, To_String (Project), Recovery, Status);
               Assert (E.Is_Ok (Status), "qualified replay fixture could not hold an unrelated native writer lock");
               Again := To_Unbounded_String (Model_Runner.CLI.Headless_Work.Integrate_Qualified
                 (To_String (Project), Claim, Status));
               S.Close (Store);
            end;
            Assert (E.Is_Ok (Status) and then To_String (Again) = First
                    and then Read_Whole (To_String (Project) & "/src/hello.adb") = "later developer change",
                    "completed integration replay recomputed its outcome or reapplied over a later developer change");
            Put_File (Claim_Path, QI.Claim_JSON (Claim));
            declare
               Ran : constant Model_Runner.Processes.Result := CLI (Claim_Path);
            begin
               Assert (Ran.Started and then not Ran.Stopped and then not Ran.Truncated and then Ran.Exit_Status = 0
                       and then To_String (Ran.Output) in First & LF | First & ASCII.CR & LF,
                       "qualified CLI did not return the exact original native outcome: " & To_String (Ran.Output));
            end;
            Refuse_CLI (Claim_Path, "different-execution");
            Refuse_CLI (Claim_Path, "");
            Refuse_CLI (Claim_Path, Format => False);
            Refuse_CLI ("");
            Refuse_CLI (Bad_Path);
            Refuse_CLI (Authority);
            Put_File (Bad_Path, "{}");
            Refuse_CLI (Bad_Path);
            Put_File (Bad_Path, String'[1 .. 65_537 => ' ']);
            Refuse_CLI (Bad_Path);
            Wrong := Claim;
            Wrong.Qualification_Id := To_Unbounded_String ("different-cached-qualification");
            Again := To_Unbounded_String (Model_Runner.CLI.Headless_Work.Integrate_Qualified
              (To_String (Project), Wrong, Status));
            Assert (E.Is_Error (Status),
                    "completed native integration replay accepted different qualification evidence");
         end;
      end;
      Assert (Read_Whole (To_String (Project) & "/src/shared.ads") = "package Shared is end Shared;" & LF,
              "qualified native integration changed unrelated project source");
      S.Close (Store);
   end loop;
end Qualified_Integration_Is_Enforced;
