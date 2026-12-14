with GNAT.SHA256;
with Jsonlib.Documents;
with Jsonlib.Errors;
with Jsonlib.Parsers;
with Model_Runner.Framework.Candidate_Verification;

separate (Tests.Framework_Cases)
procedure Candidate_Verification_Is_Independent (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Cn renames Model_Runner.Framework.Candidates;
   package Cv renames Model_Runner.Framework.Candidate_Verification;
   package Vf renames Model_Runner.Framework.Verification;
   package Rs renames Model_Runner.Framework.Results;
   package Sort_Names is new F.Name_Lists.Generic_Sorting;
   Store : aliased S.Store;
   Change : S.Transaction;
   Status : E.Error_Info;
   Recovery : S.Recovery_Report;
   Task_Id : Unbounded_String;
   Done : Wk.Report;
   Expected : Cn.Execution;
   Candidate, Empty_Candidate : Cn.Descriptor;
   Report, Replay, Empty_Report : Cv.Report;
   Effective, Proof : R.Item;
   Project, Tree, Sealed_Tree, Original_Source, Checked_Source : Unbounded_String;
   Reasons : F.Name_Lists.Vector;

   function Snapshot return String is
      Hash : GNAT.SHA256.Context := GNAT.SHA256.Initial_Context;
      Row : R.Item;
      Read : E.Error_Info;
   begin
      for Area in F.Area loop
         declare
            Names : F.Name_Lists.Vector := S.Names (Store, Area);
         begin
            Sort_Names.Sort (Names);
            for Name of Names loop
               S.Read (Store, Area, Name, Row, Read);
               Assert (E.Is_Ok (Read), "candidate-verification snapshot could not read native fixture state");
               GNAT.SHA256.Update (Hash, Area'Image & ASCII.NUL & Name & ASCII.NUL & R.Serialize (Row));
            end loop;
         end;
      end loop;
      return GNAT.SHA256.Digest (Hash);
   end Snapshot;

   procedure Refuses (Evidence, Why : String; Descriptor : Cn.Descriptor) is
      Before : constant String := Snapshot;
      Bad : Cv.Report;
   begin
      Cv.Inspect (Store, Descriptor, Evidence, Bad, Status);
      Assert (E.Is_Error (Status) and then Cv.Identity (Bad) = "" and then Cv.Encoded (Bad) = "", Why);
      Assert (Snapshot = Before, "candidate-verification refusal changed native records: " & Why);
   end Refuses;

   procedure Save_Proof (Value : R.Item) is
   begin
      --  This disposable corruption fixture replaces a receipt at its original revision after removal.
      --  Inspect itself never writes it, and restoration retains the original serialized proof bytes.
      Change := S.No_Changes;
      S.Remove (Change, F.Verification_Area, To_String (Done.Evidence_Id));
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "disposable candidate proof could not be removed for its fault injection");
      S.Put (Change, F.Verification_Area, To_String (Done.Evidence_Id), Value);
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "disposable candidate-verification fault fixture could not commit: "
              & Code_Of (Status) & " " & E.Text_Of (Status, "detail"));
   end Save_Proof;

   procedure Fault (Field, Text : String) is
      Altered : R.Item := Proof;
   begin
      --  Corrupt only this owner's disposable component fixture, retaining and restoring the exact native proof.
      --  These injected records never count as real model or qualification evidence.
      R.Set (Altered, Field, Text);
      Save_Proof (Altered);
      Refuses (To_String (Done.Evidence_Id), "candidate verification accepted altered " & Field, Candidate);
      Save_Proof (Proof);
   end Fault;

   procedure Check_Fault (Column : Positive; Text : String) is
      Row : constant String := R.Get (Proof, "check.0001");
      First : Positive := Row'First;
      Last : Natural;
   begin
      for Index in 1 .. Column - 1 loop
         Last := Ada.Strings.Fixed.Index (Row, [1 => ASCII.HT], From => First);
         Assert (Last > 0, "candidate check fault fixture has no requested column");
         First := Last + 1;
      end loop;
      Last := Ada.Strings.Fixed.Index (Row, [1 => ASCII.HT], From => First);
      if Last = 0 then
         Last := Row'Last + 1;
      end if;
      Fault ("check.0001", Row (Row'First .. First - 1) & Text & Row (Last .. Row'Last));
   end Check_Fault;

   procedure Log_Fault (Wrong_Producer : Boolean) is
      Row : constant String := R.Get (Proof, "check.0001");
      First : Positive := Row'First;
      Last : Natural;
      Copy : Rs.Result;
   begin
      for Index in 1 .. 6 loop
         Last := Ada.Strings.Fixed.Index (Row, [1 => ASCII.HT], From => First);
         Assert (Last > 0, "candidate check fixture has no complete log reference");
         First := Last + 1;
      end loop;
      Last := Ada.Strings.Fixed.Index (Row, [1 => ASCII.HT], From => First);
      Assert (Last > First, "candidate check fixture has no log identity");
      Rs.Read (Store, Row (First .. Last - 1), Copy, Status);
      Assert (E.Is_Ok (Status), "candidate check fixture could not read its original log");
      Copy.Id := Null_Unbounded_String;
      Append (Copy.Payload, " disposable log fault");
      if Wrong_Producer then
         Copy.Producer := To_Unbounded_String ("coding-model");
      else
         Copy.Retired := Null_Unbounded_String;
      end if;
      Rs.Add (Store, Change, Copy, Status);
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "candidate check fixture could not retain its deliberate log fault");
      if not Wrong_Producer then
         declare
            Retired : R.Item;
         begin
            S.Read (Store, F.Results_Area, To_String (Copy.Id), Retired, Status);
            Assert (E.Is_Ok (Status), "disposable log retirement fixture lost its new result");
            R.Set (Retired, "retired", "component fixture: complete output is unavailable");
            R.Set_Revision (Retired, R.Revision (Retired) + 1);
            S.Put (Change, F.Results_Area, To_String (Copy.Id), Retired);
            S.Commit (Store, Change, Status);
            Assert (E.Is_Ok (Status), "disposable log retirement fixture could not retain its fault");
         end;
      end if;
      Check_Fault (7, To_String (Copy.Id));
      Change := S.No_Changes;
      S.Remove (Change, F.Results_Area, To_String (Copy.Id));
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "candidate check fixture could not remove only its deliberate log fault");
   end Log_Fault;

   procedure Check_Reuse_Binding is
      Given : F.Name_Lists.Vector;
      Reused, Fresh : R.Item;
      Evidence : Unbounded_String;
      Passed : Boolean;
      Legacy : R.Item := Proof;

      procedure Run is
      begin
         Vf.Run_Profile
           (Store, Change, R.Get (Proof, "profile"), To_String (Task_Id), Evidence, Passed, Status,
            Given => Given, Stands_For => R.Get (Proof, "stands_for"), Workspace => To_String (Tree));
         Assert (E.Is_Ok (Status) and then Passed, "independent native workspace profile did not pass");
         S.Commit (Store, Change, Status);
         Assert (E.Is_Ok (Status), "independent native workspace verification was not retained");
         declare Current_Report : Cv.Report; begin
            Cv.Inspect (Store, Candidate, To_String (Evidence), Current_Report, Status);
            Assert
              (E.Is_Ok (Status) and then Cv.Identity (Current_Report)'Length = 64,
               "a real workspace recheck did not become the exact current candidate verification receipt");
         end;
         Refuses (To_String (Done.Evidence_Id),
                  "candidate verification fell back to the older receipt after a real recheck", Candidate);
      end Run;
   begin
      for Index in 1 .. R.Field_Count (Proof) loop
         declare
            Name : constant String := R.Field_Name (Proof, Index);
         begin
            if Name'Length > 6 and then Name (Name'First .. Name'First + 5) = "given." then
               Given.Append (String'(Name (Name'First + 6 .. Name'Last) & "=" & R.Get (Proof, Name)));
            end if;
         end;
      end loop;
      Run;
      S.Read (Store, F.Verification_Area, To_String (Evidence), Reused, Status);
      Assert (E.Is_Ok (Status) and then R.Get (Reused, "reused_from") = To_String (Done.Evidence_Id)
              and then R.Get (Reused, "workspace_source_before_sha256") = To_String (Checked_Source)
              and then R.Get (Reused, "workspace_source_sha256") = To_String (Checked_Source),
              "native workspace reuse did not retain the complete before/after source inventory binding");
      --  Simulate only the missing fields of an older owner receipt; a fresh actual check must replace reuse.
      R.Set (Legacy, "workspace_source_before_sha256", "");
      R.Set (Legacy, "workspace_source_sha256", "");
      Save_Proof (Legacy);
      Run;
      S.Read (Store, F.Verification_Area, To_String (Evidence), Fresh, Status);
      Assert (E.Is_Ok (Status) and then R.Get (Fresh, "reused_from") = ""
              and then R.Get (Fresh, "workspace_source_before_sha256") = To_String (Checked_Source)
              and then R.Get (Fresh, "workspace_source_sha256") = To_String (Checked_Source),
              "legacy workspace evidence was upgraded to SHA-256 without running its independent checks");
      Save_Proof (Proof);
      declare
         Last_Passing : constant String := To_String (Evidence);
         Current : R.Item;
         Other : Unbounded_String;
      begin
         --  A check against registered source cannot supersede the active workspace.
         Vf.Run_Profile
           (Store, Change, R.Get (Proof, "profile"), To_String (Task_Id), Other, Passed, Status,
            Given => Given);
         Assert (E.Is_Ok (Status) and then not Passed,
                 "registered source unexpectedly contained the unintegrated candidate file");
         S.Commit (Store, Change, Status);
         Assert (E.Is_Ok (Status), "registered-source check was not retained");
         S.Read (Store, F.Tasks_Area, To_String (Task_Id) & ".state", Current, Status);
         Assert (E.Is_Ok (Status) and then R.Get (Current, "current_verification") = Last_Passing,
                 "a registered-source check replaced the active workspace receipt");
         --  Run an actual failing check, then restore the exact candidate bytes.
         Dirs.Delete_File (To_String (Tree) & "/src/hello.adb");
         Vf.Run_Profile
           (Store, Change, R.Get (Proof, "profile"), To_String (Task_Id), Evidence, Passed, Status,
            Given => Given, Workspace => To_String (Tree));
         Assert (E.Is_Ok (Status) and then not Passed, "missing workspace source did not fail its real check");
         S.Commit (Store, Change, Status);
         Assert (E.Is_Ok (Status), "failed workspace recheck was not retained");
         Put_File (To_String (Tree) & "/src/hello.adb", To_String (Original_Source));
         S.Read (Store, F.Tasks_Area, To_String (Task_Id) & ".state", Current, Status);
         Assert (E.Is_Ok (Status) and then R.Get (Current, "current_verification") = To_String (Evidence),
                 "a failed real recheck did not become the exact current receipt");
         Refuses (Last_Passing, "failed recheck allowed fallback to an older passing receipt", Candidate);
         Refuses (To_String (Evidence), "failed recheck was accepted after source restoration", Candidate);
         Run;
      end;
   end Check_Reuse_Binding;
begin
   Assert (Cv.Identity (Empty_Report) = "" and then Cv.Encoded (Empty_Report) = "",
           "default candidate-verification report is not empty");
   Task_Project
     (Store, "candidate-verification",
      "set execution.allowed = test" & LF
      & "profile checks = exists: test -f src/hello.adb" & LF
      & "scalar verification.default = checks" & LF
      & "scalar work.isolation = workspace" & LF
      & "scalar work.backend = copy" & LF);
   Project := To_Unbounded_String (Fresh_Root (Store));
   Dirs.Create_Path (To_String (Project) & "/src");
   Put_File (To_String (Project) & "/src/registered.adb", "procedure Registered is begin null; end Registered;");
   Rp.Keep (Store, Change, Rp.Scan (To_String (Project)), Status);
   S.Commit (Store, Change, Status);
   Assert (E.Is_Ok (Status), "candidate-verification fixture could not retain its registered graph");
   Tk.Create (Store, Change, Fields ("Inspect src/hello.adb", "analysis"), "user", "", Task_Id, Status);
   S.Commit (Store, Change, Status);
   Tk.Move (Store, Change, To_String (Task_Id), "accepted", "", Status => Status);
   S.Commit (Store, Change, Status);
   --  Simulated coding agent; the configured check is an actual independent process through the native harness.
   Wk.Execute
     (Store, To_String (Task_Id),
      Scripted_Agent'(File => To_Unbounded_String ("src/hello.adb"),
                      Answer => To_Unbounded_String ("status: done" & LF & "summary: candidate for checks"),
                      Broken => False), Cx.Profile (Store, ""), Done, Status);
   Assert (E.Is_Ok (Status) and then To_String (Done.Final_State) = "verification"
           and then Length (Done.Evidence_Id) > 0, "candidate-verification fixture has no independent workspace check");
   Tk.Effective (Store, To_String (Task_Id), Effective, Status);
   Expected :=
     (Project_Id => To_Unbounded_String (S.Project_Id (Store)), Task_Id => Task_Id,
      Generation => To_Unbounded_String (R.Get (Effective, "runtime.generation")),
      Workspace_Id => Done.Workspace_Id, Invocation_Id => Done.Invocation_Id);
   declare
      Space : Ws.Workspace;
   begin
      Ws.Read (Store, To_String (Done.Workspace_Id), Space, Status);
      Tree := Space.Path;
   end;
   Cn.Export (Store, Expected, Candidate, Status);
   Assert (E.Is_Ok (Status), "candidate-verification fixture could not export its exact candidate");
   Sealed_Tree := To_Unbounded_String (Cn.Source_Root (Store, Candidate));
   Cn.Source_Digest (To_String (Tree), Checked_Source, Status);
   Assert (E.Is_Ok (Status) and then Length (Checked_Source) = 64,
           "candidate-verification fixture has no complete SHA-256 workspace inventory: "
           & Code_Of (Status) & " " & E.Text_Of (Status, "detail") & " root=" & To_String (Tree));
   declare
      Sealed_Source : Unbounded_String;
      Declared : constant Cn.Source_Inventory := Cn.Inventory_Of (Candidate);
      Absent : constant Cn.Source_Inventory := Cn.Inventory_Of (Empty_Candidate);
      Entry_Value : Cn.Source_File;
      Digest : Unbounded_String;
      Bytes, Executable : Natural;
   begin
      Assert (Cn.Source_Digest (Absent) = "" and then Cn.File_Count (Absent) = 0,
              "empty candidate descriptor exposed an authenticated inventory");
      Assert (Cn.Source_Digest (Declared) = To_String (Checked_Source) and then Cn.File_Count (Declared) > 0,
              "candidate manifest and actual complete workspace inventory differ");
      for Index in 1 .. Cn.File_Count (Declared) loop
         Cn.File_At (Declared, Index, Entry_Value, Status);
         Assert (E.Is_Ok (Status), "validated candidate manifest omitted a declared entry");
         Cn.File_Hash (Cn.Source_Root (Store, Candidate) & "/" & To_String (Entry_Value.Path),
                       Digest, Bytes, Executable, Status);
         Assert (E.Is_Ok (Status) and then Digest = Entry_Value.SHA256 and then Bytes = Entry_Value.Bytes
                 and then Executable = Entry_Value.Executable,
                 "typed candidate manifest changed owner-validated file bytes or permissions");
      end loop;
      Cn.Source_Digest (To_String (Sealed_Tree), Sealed_Source, Status);
      Assert (E.Is_Ok (Status) and then Sealed_Source = Checked_Source,
              "sealed candidate and independently checked workspace have different complete inventories");
      Cn.Source_Digest (To_String (Project) & "/no-such-source", Sealed_Source, Status);
      Assert (E.Is_Error (Status) and then Length (Sealed_Source) = 0,
              "an absent source directory returned a candidate inventory digest");
      Cn.Source_Digest ("", Sealed_Source, Status);
      Assert (E.Is_Error (Status) and then Length (Sealed_Source) = 0,
              "an empty source path implicitly hashed the current directory");
      declare
         Link : constant String := To_String (Project) & "/source-digest-link";
      begin
         Assert (Hostkit.Fs.Create_Link (Dirs.Full_Name (To_String (Tree)), Link),
                 "candidate source link fixture could not be created");
         Cn.Source_Digest (Link, Sealed_Source, Status);
         Assert (E.Is_Error (Status) and then Length (Sealed_Source) = 0,
                 "candidate source digest resolved and accepted a symbolic-link root");
         Assert (Hostkit.Fs.Delete_Link (Link), "candidate source link fixture could not be removed");
      end;
   end;
   Original_Source := To_Unbounded_String (Read_Whole (To_String (Tree) & "/src/hello.adb"));
   S.Read (Store, F.Verification_Area, To_String (Done.Evidence_Id), Proof, Status);
   Assert (E.Is_Ok (Status), "candidate-verification fixture lost its actual native proof");
   declare
      Before : constant String := Snapshot;
      Document : Jsonlib.Documents.Document;
      Error : Jsonlib.Errors.Error_Info;
   begin
      Cv.Inspect (Store, Candidate, To_String (Done.Evidence_Id), Report, Status);
      Assert (E.Is_Ok (Status) and then Cv.Identity (Report)'Length = 64,
              "independently checked candidate produced no owner receipt: " & E.Text_Of (Status, "detail"));
      Jsonlib.Parsers.Parse (Cv.Encoded (Report), Document, Error);
      Assert (not Jsonlib.Errors.Failed (Error), "candidate-verification receipt is not JSON");
      Assert (Jsonlib.Documents.As_String (Document, Document.Member (Document.Root, "scope")) = "workspace",
              "candidate-verification receipt does not retain its separate workspace scope");
      Assert (Jsonlib.Documents.As_String (Document, Document.Member (Document.Root, "checked_source_sha256"))
                = To_String (Checked_Source), "candidate receipt has no complete checked-source SHA-256 binding");
      Cv.Inspect (Store, Candidate, To_String (Done.Evidence_Id), Replay, Status);
      Assert (E.Is_Ok (Status) and then Cv.Encoded (Replay) = Cv.Encoded (Report)
              and then Cv.Identity (Replay) = Cv.Identity (Report),
              "candidate-verification replay changed its receipt");
      Assert (Snapshot = Before, "candidate-verification inspection changed native records");
   end;
   Assert (not Vf.Is_Current (Store, To_String (Done.Evidence_Id), Reasons),
           "candidate inspection promoted workspace checks into registered-source verification");
   Assert (not Dirs.Exists (To_String (Project) & "/src/hello.adb"),
           "candidate inspection integrated the workspace into registered source");
   Refuses ("", "candidate verification inferred an absent evidence identity", Candidate);
   Refuses ("VER-999999", "candidate verification selected another or earlier verification", Candidate);
   Refuses (To_String (Done.Evidence_Id), "candidate verification accepted an empty candidate", Empty_Candidate);
   Fault ("task", "TASK-999999");
   Fault ("generation", "999");
   Fault ("workspace", To_String (Project));
   Fault ("workspace_revision", "another-source");
   Fault ("workspace_source_before_sha256", "");
   Fault ("workspace_source_sha256", "");
   Fault ("workspace_source_before_sha256", [1 .. 64 => '0']);
   Fault ("workspace_source_sha256", [1 .. 64 => '0']);
   Fault ("passed", "false");
   Fault ("ended_at", "");
   Fault ("changed_during", "src/hello.adb");
   Fault ("state_changed", "runtime");
   Fault ("scope_files", "only-one-file");
   Fault ("profile", "missing-profile");
   Fault ("definition_fingerprint", "changed-definition");
   Fault ("checks_fingerprint", "changed-checks");
   Fault ("check.0001", "missing fields");
   Fault ("check.0002", "unaccounted check");
   Check_Fault (1, "another-label");
   Check_Fault (2, "another-command");
   Check_Fault (3, "not-an-integer");
   Check_Fault (3, "1");
   Check_Fault (4, "not-seconds");
   Check_Fault (4, "-1.0");
   Check_Fault (5, "unknown");
   Check_Fault (6, "optional");
   Check_Fault (7, "");
   Check_Fault (7, "RES-MISSING");
   Check_Fault (8, "warning");
   Check_Fault (9, "0");
   Check_Fault (9, "2");
   Check_Fault (9, "01");
   Log_Fault (Wrong_Producer => True);
   Log_Fault (Wrong_Producer => False);
   declare
      package Env renames Ada.Environment_Variables;
      Had_Path : constant Boolean := Env.Exists ("PATH");
      Path : constant String := (if Had_Path then Env.Value ("PATH") else "");

      procedure Put_Back is
      begin
         if Had_Path then
            Env.Set ("PATH", Path);
         else
            Env.Clear ("PATH");
         end if;
      end Put_Back;
   begin
      Env.Set ("PATH", "/candidate-verification-environment-changed");
      begin
         Refuses (To_String (Done.Evidence_Id), "candidate verification ignored changed check environment", Candidate);
      exception
         when others =>
            Put_Back;
            raise;
      end;
      Put_Back;
   end;
   declare
      Row : constant String := R.Get (Proof, "check.0001");
      At_It : constant Natural := Ada.Strings.Fixed.Index (Row, "passed");
   begin
      Assert (At_It > 0, "candidate-verification fault fixture has no passed check");
      Fault ("check.0001", Row (Row'First .. At_It - 1) & "failed" & Row (At_It + 6 .. Row'Last));
   end;
   Put_File (To_String (Tree) & "/src/hello.adb", "changed active workspace");
   Refuses (To_String (Done.Evidence_Id), "candidate verification accepted changed workspace bytes", Candidate);
   Put_File (To_String (Tree) & "/src/hello.adb", To_String (Original_Source));
   Put_File (To_String (Sealed_Tree) & "/src/hello.adb", "changed sealed candidate");
   Refuses (To_String (Done.Evidence_Id), "candidate verification accepted changed sealed bytes", Candidate);
   Put_File (To_String (Sealed_Tree) & "/src/hello.adb", To_String (Original_Source));
   S.Close (Store);
   S.Open_To_Read (Store, To_String (Project), Status);
   Assert (E.Is_Ok (Status), "candidate-verification fixture could not open read-only");
   Refuses (To_String (Done.Evidence_Id), "candidate inspection did not require exclusive native ownership", Candidate);
   S.Close (Store);
   S.Open (Store, To_String (Project), Recovery, Status);
   Assert (E.Is_Ok (Status), "candidate-verification fixture could not reopen exclusively");
   Cv.Inspect (Store, Candidate, To_String (Done.Evidence_Id), Replay, Status);
   Assert (E.Is_Ok (Status) and then Cv.Identity (Replay) = Cv.Identity (Report),
           "candidate-verification refusals damaged the original passing receipt");
   Check_Reuse_Binding;
   S.Close (Store);
end Candidate_Verification_Is_Independent;
