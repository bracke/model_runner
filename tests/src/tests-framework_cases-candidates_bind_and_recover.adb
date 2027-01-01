with GNAT.SHA256;
with Jsonlib.Documents;
with Jsonlib.Errors;
with Jsonlib.Parsers;
with Model_Runner.Durable_Syncs;

separate (Tests.Framework_Cases)
procedure Candidates_Bind_And_Recover
  (T : in out AUnit.Test_Cases.Test_Case'Class)
is
   pragma Unreferenced (T);
   package Cn renames Model_Runner.Framework.Candidates;
   package Rs renames Model_Runner.Framework.Results;
   Store : aliased S.Store;
   Change : S.Transaction;
   Status : E.Error_Info;
   Recovery : S.Recovery_Report;
   Id : Unbounded_String;
   Done : Wk.Report;
   Expected, Wrong : Cn.Execution;
   Value, Again : Cn.Descriptor;
   Project, Tree, Candidate_Id, Candidate_Text : Unbounded_String;
   Manifest : R.Item;
   Shared_Before, Hidden_Before : Unbounded_String;
   Linked : Boolean;
   Crashed : Boolean := False;
   Root : Unbounded_String;

   function Image (N : Natural) return String
   is (Ada.Strings.Fixed.Trim (Natural'Image (N), Ada.Strings.Both));

   procedure Mutate_Workspace is
   begin
      Put_File (To_String (Tree) & "/src/shared.adb", "changed after intent");
   end Mutate_Workspace;

   procedure Interrupt_Receipt is
   begin
      S.Crash_At (S.After_Mark);
   end Interrupt_Receipt;

   procedure Fail_File_Sync is
   begin
      Model_Runner.Durable_Syncs.Fail_Next (Model_Runner.Durable_Syncs.File);
   end Fail_File_Sync;

   procedure Fail_Folder_Sync is
   begin
      Model_Runner.Durable_Syncs.Fail_Next (Model_Runner.Durable_Syncs.Folder);
   end Fail_Folder_Sync;

   procedure Fail_Publication_Sync is
   begin
      --  This fixture has pending/, tree/ and tree/src/. Fail the parent
      --  synchronization after the completed tree was renamed into place.
      Model_Runner.Durable_Syncs.Fail_Next (Model_Runner.Durable_Syncs.Folder, Passing => 3);
   end Fail_Publication_Sync;

   procedure Check_JSON (Text : String) is
      Document : Jsonlib.Documents.Document;
      Error : Jsonlib.Errors.Error_Info;
   begin
      Jsonlib.Parsers.Parse (Text, Document, Error);
      Assert (not Jsonlib.Errors.Failed (Error), "candidate JSON is not valid UTF-8 JSON");
      Assert (Jsonlib.Documents.As_String (Document, Document.Member (Document.Root, "contract"))
                = "native-candidate-v1",
              "candidate CLI omitted its versioned export contract: " & Text);
   end Check_JSON;

   procedure Reject (Given : Cn.Execution; Why : String) is
   begin
      Cn.Export (Store, Given, Value, Status);
      Assert (E.Is_Error (Status) and then Cn.Identity (Value) = "", Why & ": " & Code_Of (Status));
   end Reject;

   procedure Reopen is
   begin
      S.Close (Store);
      S.Open (Store, To_String (Project), Recovery, Status);
      Assert (E.Is_Ok (Status), "candidate store did not recover: " & Code_Of (Status));
   end Reopen;

   procedure Check_Clean_Publication is
      Clean_Id : Unbounded_String;
      Clean_Done : Wk.Report;
      Clean_View : R.Item;
      Clean_Expected : Cn.Execution;
      Clean_Value, Clean_Read : Cn.Descriptor;
   begin
      Tk.Create (Store, Change, Fields ("Clean candidate publication", "analysis"), "user", "", Clean_Id, Status);
      S.Commit (Store, Change, Status);
      Tk.Move (Store, Change, To_String (Clean_Id), "accepted", "", Status => Status);
      S.Commit (Store, Change, Status);
      Wk.Execute
        (Store, To_String (Clean_Id),
         Scripted_Agent'(File => To_Unbounded_String ("src/hello.adb"),
                         Answer => To_Unbounded_String ("status: done" & LF & "summary: clean candidate"),
                         Broken => False),
         Cx.Profile (Store, ""), Clean_Done, Status);
      Assert (E.Is_Ok (Status) and then To_String (Clean_Done.Final_State) = "verification",
              "clean candidate fixture did not finish its native execution");
      Tk.Effective (Store, To_String (Clean_Id), Clean_View, Status);
      Clean_Expected :=
        (Project_Id => To_Unbounded_String (S.Project_Id (Store)), Task_Id => Clean_Id,
         Generation => To_Unbounded_String (R.Get (Clean_View, "runtime.generation")),
         Workspace_Id => Clean_Done.Workspace_Id, Invocation_Id => Clean_Done.Invocation_Id);
      Cn.Export (Store, Clean_Expected, Clean_Value, Status);
      Assert (E.Is_Ok (Status) and then Cn.Identity (Clean_Value)'Length = 64,
              "uninterrupted candidate publication returned no committed descriptor");
      Cn.Read (Store, Cn.Identity (Clean_Value), Clean_Read, Status);
      Assert (E.Is_Ok (Status) and then Cn.Encoded (Clean_Read) = Cn.Encoded (Clean_Value),
              "uninterrupted publication did not retain both matching receipts");
   end Check_Clean_Publication;

   procedure Check_Receipt_Integrity is
      Outcome, Intent, Fault : Rs.Result;
      Outcome_Record, Intent_Record, Parsed : R.Item;

      procedure Restore (Name : String; Record_Value : R.Item) is
      begin
         Change := S.No_Changes;
         S.Put (Change, F.Results_Area, Name, Record_Value);
         S.Commit (Store, Change, Status);
         Assert (E.Is_Ok (Status), "candidate receipt fixture could not restore its original record");
      end Restore;

      procedure Refuse_Fault (Why : String) is
      begin
         Change := S.No_Changes;
         S.Remove (Change, F.Results_Area, To_String (Outcome.Id));
         Rs.Add (Store, Change, Fault, Status);
         Assert (E.Is_Ok (Status), "candidate receipt fault could not be staged");
         S.Commit (Store, Change, Status);
         Assert (E.Is_Ok (Status), "candidate receipt fault could not be committed");
         Cn.Read (Store, To_String (Candidate_Id), Again, Status);
         Assert (E.Is_Error (Status) and then Cn.Identity (Again) = "", Why);
         Change := S.No_Changes;
         S.Remove (Change, F.Results_Area, To_String (Fault.Id));
         S.Commit (Store, Change, Status);
         Restore (To_String (Outcome.Id), Outcome_Record);
         Cn.Read (Store, To_String (Candidate_Id), Again, Status);
         Assert (E.Is_Ok (Status) and then Cn.Encoded (Again) = To_String (Candidate_Text),
                 "candidate receipt fault damaged unrelated retained evidence");
      end Refuse_Fault;

      procedure Refuse_Field (Name, Text : String) is
      begin
         R.Parse (To_String (Candidate_Text), "candidate fault descriptor", Parsed, Status);
         Assert (E.Is_Ok (Status), "candidate fault fixture lost its canonical descriptor");
         R.Set (Parsed, Name, Text);
         Fault := Outcome;
         Fault.Payload := To_Unbounded_String (R.Serialize (Parsed));
         Refuse_Fault ("candidate accepted an invalid descriptor field: " & Name);
      end Refuse_Field;
   begin
      --  Corrupt only this disposable fixture through the public store and
      --  result APIs. Retain and restore the exact original native records.
      for Name of S.Names (Store, F.Results_Area) loop
         Rs.Read (Store, Name, Fault, Status);
         Assert (E.Is_Ok (Status), "candidate receipt fixture has an unreadable result");
         if To_String (Fault.Summary) /= To_String (Candidate_Id) then
            null;
         elsif To_String (Fault.Producer) = "model_runner.candidate-export/1/outcome" then
            Outcome := Fault;
         elsif To_String (Fault.Producer) = "model_runner.candidate-export/1/intent" then
            Intent := Fault;
         end if;
      end loop;
      Assert (Length (Outcome.Id) > 0 and then Length (Intent.Id) > 0,
              "candidate receipt fixture lacks its intent or outcome");
      S.Read (Store, F.Results_Area, To_String (Outcome.Id), Outcome_Record, Status);
      Assert (E.Is_Ok (Status), "candidate receipt fixture lost its original outcome record");
      S.Read (Store, F.Results_Area, To_String (Intent.Id), Intent_Record, Status);
      Assert (E.Is_Ok (Status), "candidate receipt fixture lost its original intent record");

      Fault := Outcome;
      Fault.Producer := To_Unbounded_String ("model_runner.candidate-export/2/outcome");
      Refuse_Fault ("candidate accepted an unsupported receipt contract");
      Fault := Outcome;
      Fault.Producer := To_Unbounded_String ("model_runner.candidate-export/1/unknown");
      Refuse_Fault ("candidate accepted an unknown receipt stage");
      Fault := Outcome;
      Fault.Kind := Rs.Derived_Artifact;
      Refuse_Fault ("candidate accepted an unrecognized receipt classification");
      Fault := Outcome;
      Fault.Provenance := To_Unbounded_String ("wrong binding");
      Refuse_Fault ("candidate accepted a receipt with another provenance binding");
      Fault := Outcome;
      Fault.Payload := To_Unbounded_String ("invalid native record");
      Refuse_Fault ("candidate accepted an undecodable descriptor");
      Fault := Outcome;
      Fault.Payload := To_Unbounded_String
        (R.Serialize (R.Create ("model_runner.candidate-export", 2, "candidate", 1)));
      Refuse_Fault ("candidate accepted an unsupported descriptor schema");
      Refuse_Field ("file_count", "-1");
      Refuse_Field ("file_count", "01");
      Refuse_Field ("file_count", "10001");
      Refuse_Field ("task", "");
      Refuse_Field ("file.1.path", "../outside");
      Refuse_Field ("file.1.size", "not a number");
      Refuse_Field ("file.1.executable", "2");
      Refuse_Field ("unknown_field", "unrecognized contract data");

      --  Two individually valid receipts for the same candidate are
      --  ambiguous even when their descriptors agree byte for byte.
      Fault := Outcome;
      Fault.References := Intent.Id;
      Change := S.No_Changes;
      Rs.Add (Store, Change, Fault, Status);
      Assert (E.Is_Ok (Status), "candidate duplicate receipt could not be staged");
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "candidate duplicate receipt could not be committed");
      Cn.Read (Store, To_String (Candidate_Id), Again, Status);
      Assert (E.Is_Error (Status) and then Cn.Identity (Again) = "",
              "candidate accepted ambiguous committed receipts");
      Change := S.No_Changes;
      S.Remove (Change, F.Results_Area, To_String (Fault.Id));
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "candidate fixture could not remove its duplicate receipt");

      Change := S.No_Changes;
      S.Remove (Change, F.Results_Area, To_String (Intent.Id));
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "candidate fixture could not remove its intent");
      Cn.Read (Store, To_String (Candidate_Id), Again, Status);
      Assert (E.Is_Error (Status) and then Cn.Identity (Again) = "",
              "candidate accepted an outcome without its original persisted intent");
      Restore (To_String (Intent.Id), Intent_Record);
      Cn.Read (Store, To_String (Candidate_Id), Again, Status);
      Assert (E.Is_Ok (Status) and then Cn.Encoded (Again) = To_String (Candidate_Text),
              "candidate did not recover its restored original intent");
   end Check_Receipt_Integrity;
begin
   Task_Project
     (Store, "candidate-export",
      "set execution.allowed = test" & LF
      & "profile checks = exists: test -f src/hello.adb" & LF
      & "scalar verification.default = checks" & LF
      & "scalar work.isolation = workspace" & LF
      & "scalar work.backend = copy" & LF);
   Project := To_Unbounded_String (Fresh_Root (Store));
   Dirs.Create_Path (To_String (Project) & "/src");
   Put_File (To_String (Project) & "/src/shared.ads", "package Shared is procedure Check; end Shared;");
   Put_File (To_String (Project) & "/src/shared.adb",
             "package body Shared is procedure Check is begin null; end Check; end Shared;");
   Put_File (To_String (Project) & "/src/caller.adb",
             "with Shared; procedure Caller is begin Shared.Check; end Caller;");
   Put_File (To_String (Project) & "/.candidate-config", "hidden authored configuration");
   Put_File (To_String (Project) & "/src/fixture.bin", "ab" & ASCII.NUL & "cd");
   Shared_Before := To_Unbounded_String (Read_Whole (To_String (Project) & "/src/shared.adb"));
   Hidden_Before := To_Unbounded_String (Read_Whole (To_String (Project) & "/.candidate-config"));
   Rp.Keep (Store, Change, Rp.Scan (To_String (Project)), Status);
   S.Commit (Store, Change, Status);
   Assert (E.Is_Ok (Status), "candidate fixture could not retain its native source graph");
   Tk.Create (Store, Change, Fields ("Candidate src/shared.adb", "analysis"), "user", "", Id, Status);
   S.Commit (Store, Change, Status);
   Tk.Move (Store, Change, To_String (Id), "accepted", "", Status => Status);
   S.Commit (Store, Change, Status);
   Wk.Execute
     (Store, To_String (Id),
      Scripted_Agent'(File => To_Unbounded_String ("src/hello.adb"),
                      Answer => To_Unbounded_String ("status: done" & LF & "summary: wrote candidate"),
                      Broken => False),
      Cx.Profile (Store, ""), Done, Status);
   Assert (E.Is_Ok (Status) and then To_String (Done.Final_State) = "verification",
           "candidate fixture did not produce native isolated work: " & Code_Of (Status));
   Expected :=
     (Project_Id => To_Unbounded_String (S.Project_Id (Store)), Task_Id => Id,
      Workspace_Id => Done.Workspace_Id, Invocation_Id => Done.Invocation_Id,
      Generation => Null_Unbounded_String);
   Tk.Effective (Store, To_String (Id), Manifest, Status);
   Expected.Generation := To_Unbounded_String (R.Get (Manifest, "runtime.generation"));
   declare
      Held : Ws.Workspace;
   begin
      Ws.Read (Store, To_String (Done.Workspace_Id), Held, Status);
      Tree := Held.Path;
   end;
   Check_Clean_Publication;

   Wrong := Expected;
   Wrong.Project_Id := To_Unbounded_String ("PROJECT-WRONG");
   Reject (Wrong, "candidate accepted another project");
   Wrong := Expected;
   Wrong.Task_Id := To_Unbounded_String ("TASK-999999");
   Reject (Wrong, "candidate accepted a missing task");
   Wrong := Expected;
   Wrong.Generation := To_Unbounded_String ("wrong-generation");
   Reject (Wrong, "candidate accepted another generation");
   Wrong := Expected;
   Wrong.Workspace_Id := To_Unbounded_String ("WS-999999");
   Reject (Wrong, "candidate selected an inferred workspace");
   Wrong := Expected;
   Wrong.Invocation_Id := To_Unbounded_String ("INV-999999");
   Reject (Wrong, "candidate accepted missing invocation evidence");

   Linked := Hostkit.Fs.Create_Link
     (To_String (Project) & "/src/shared.adb", To_String (Tree) & "/src/linked.adb");
   Assert (Linked, "candidate link fixture could not be made");
   Reject (Expected, "candidate followed a selected symbolic link");
   Assert (Hostkit.Fs.Delete_Link (To_String (Tree) & "/src/linked.adb"), "candidate fixture link stayed");
   --  Windows gives no file such a name.
   if Hostkit.Host."/=" (Hostkit.Host.Current, Hostkit.Host.Windows) then
      Put_File (To_String (Tree) & "/src/unsafe" & ASCII.LF & ".adb", "unsafe name");
      Reject (Expected, "candidate accepted a control-character path");
      Dirs.Delete_File (To_String (Tree) & "/src/unsafe" & ASCII.LF & ".adb");
   end if;
   --  Only a Linux volume keeps a name that is no text.
   if Hostkit.Host."=" (Hostkit.Host.Current, Hostkit.Host.Linux) then
      Put_File (To_String (Tree) & "/src/invalid-" & Character'Val (255), "invalid UTF-8 name");
      Reject (Expected, "candidate accepted an invalid UTF-8 path");
      Dirs.Delete_File (To_String (Tree) & "/src/invalid-" & Character'Val (255));
   end if;
   declare
      File : Ada.Streams.Stream_IO.File_Type;
      Path : constant String := To_String (Tree) & "/src/oversize.bin";
   begin
      Ada.Streams.Stream_IO.Create (File, Ada.Streams.Stream_IO.Out_File, Path);
      Ada.Streams.Stream_IO.Set_Index (File, 268_435_457);
      Ada.Streams.Stream_IO.Write (File, [1 => 0]);
      Ada.Streams.Stream_IO.Close (File);
      Reject (Expected, "candidate accepted a file above its byte limit");
      Dirs.Delete_File (Path);
   end;
   --  A tree this deep is past the longest path Windows takes.
   if Hostkit.Host."/=" (Hostkit.Host.Current, Hostkit.Host.Windows) then
      declare
         Deep : Unbounded_String := Tree;
      begin
         for I in 1 .. 65 loop
            Append (Deep, "/deep");
         end loop;
         Dirs.Create_Path (To_String (Deep));
         Reject (Expected, "candidate accepted a tree beyond its depth limit");
         Remove_Tree (To_String (Tree) & "/deep");
      end;
   end if;
   Dirs.Create_Path (S.Root (Store) & "/runtime/candidates/unrelated");
   Put_File (S.Root (Store) & "/runtime/candidates/unrelated/sentinel", "keep unrelated state");

   --  A real store interruption after marking the intent. Opening recovers
   --  it; a changed source must not cause that intent to name different bytes.
   S.Crash_At (S.After_Mark);
   begin
      Cn.Export (Store, Expected, Value, Status);
   exception
      when S.Simulated_Crash =>
         Crashed := True;
   end;
   Assert (Crashed, "candidate intent was not committed before copying: " & Code_Of (Status)
           & " " & E.Text_Of (Status, "detail"));
   Reopen;
   Cn.Arm_Checkpoint (Cn.Intent_Kept, Mutate_Workspace'Unrestricted_Access);
   Reject (Expected, "candidate replaced persisted intent after source mutation");
   Put_File (To_String (Tree) & "/src/shared.adb", To_String (Shared_Before));
   Cn.Arm_Checkpoint (Cn.Intent_Kept, Fail_File_Sync'Unrestricted_Access);
   Reject (Expected, "candidate accepted an unsynchronized file");
   Cn.Arm_Checkpoint (Cn.Intent_Kept, Fail_Folder_Sync'Unrestricted_Access);
   Reject (Expected, "candidate accepted unsynchronized directory entries");
   Cn.Arm_Checkpoint (Cn.Intent_Kept, Fail_Publication_Sync'Unrestricted_Access);
   Reject (Expected, "candidate accepted an unsynchronized publication rename");
   Cn.Arm_Checkpoint (Cn.Intent_Kept, Fail_Folder_Sync'Unrestricted_Access);
   Reject (Expected, "candidate retry omitted synchronization of the published tree's parent");
   Assert (Ada.Strings.Fixed.Index (E.Text_Of (Status, "detail"), "candidate publication") > 0,
           "candidate retry reached the outcome commit before settling publication durability");

   --  The copied tree survives an interrupted outcome commit. No second
   --  candidate or workspace is allocated on retry.
   Cn.Arm_Checkpoint (Cn.Tree_Kept, Interrupt_Receipt'Unrestricted_Access);
   Crashed := False;
   begin
      Cn.Export (Store, Expected, Value, Status);
   exception
      when S.Simulated_Crash =>
         Crashed := True;
   end;
   Assert (Crashed, "candidate receipt was not committed after the durable tree");
   Reopen;
   Cn.Export (Store, Expected, Value, Status);
   Assert (E.Is_Ok (Status) and then Cn.Identity (Value)'Length = 64,
           "candidate could not reconcile its native evidence: " & Code_Of (Status));
   Candidate_Id := To_Unbounded_String (Cn.Identity (Value));
   Candidate_Text := To_Unbounded_String (Cn.Encoded (Value));
   Root := To_Unbounded_String (Cn.Source_Root (Store, Value));
   declare
      Bound : constant Cn.Execution := Cn.Execution_Of (Value);
      Saved : constant String := Read_Whole (To_String (Tree) & "/src/hello.adb");
      Empty : Cn.Descriptor;
   begin
      Assert (Bound.Project_Id = Expected.Project_Id and then Bound.Task_Id = Expected.Task_Id
              and then Bound.Generation = Expected.Generation and then Bound.Workspace_Id = Expected.Workspace_Id
              and then Bound.Invocation_Id = Expected.Invocation_Id,
              "candidate execution accessor substituted a native identity");
      Cn.Validate_Active (Store, Value, Status);
      Assert (E.Is_Ok (Status), "sealed candidate did not match its active execution");
      Put_File (To_String (Tree) & "/src/hello.adb", Saved & ASCII.LF);
      Cn.Validate_Active (Store, Value, Status);
      Assert (E.Is_Error (Status), "active candidate validation accepted substituted workspace bytes");
      Put_File (To_String (Tree) & "/src/hello.adb", Saved);
      Cn.Validate_Active (Store, Value, Status);
      Assert (E.Is_Ok (Status), "restored active execution no longer matched its sealed descriptor");
      Cn.Validate_Active (Store, Empty, Status);
      Assert (E.Is_Error (Status), "active validation accepted an empty candidate");
   end;
   Check_JSON (Cn.JSON (Store, Value));
   Assert (Dirs.Exists (Cn.Source_Root (Store, Value) & "/src/hello.adb")
           and then Read_Whole (Cn.Source_Root (Store, Value) & "/.candidate-config") = To_String (Hidden_Before)
           and then Read_Whole (Cn.Source_Root (Store, Value) & "/src/fixture.bin")
                      = Read_Whole (To_String (Tree) & "/src/fixture.bin"),
           "candidate export lost authored hidden files or binary bytes");
   R.Parse (Cn.Encoded (Value), "candidate test", Manifest, Status);
   declare
      Found_Binary : Boolean := False;
   begin
      for I in 1 .. Natural'Value (R.Get (Manifest, "file_count")) loop
         if R.Get (Manifest, "file." & Image (I) & ".path") = "src/fixture.bin" then
            Found_Binary := R.Get (Manifest, "file." & Image (I) & ".sha256")
              = GNAT.SHA256.Digest (Read_Whole (To_String (Tree) & "/src/fixture.bin"));
         end if;
      end loop;
      Assert (Found_Binary, "candidate descriptor does not bind exact binary SHA-256");
   end;
   Cn.Export (Store, Expected, Again, Status);
   Assert (E.Is_Ok (Status) and then Cn.Encoded (Again) = To_String (Candidate_Text),
           "candidate replay allocated or changed its immutable descriptor");
   Check_Receipt_Integrity;
   declare
      Said : F.Name_Lists.Vector;
   begin
      Wk.Recover_On_Opening (Store, (others => <>), Said, Status);
      Assert (E.Is_Ok (Status), "native maintenance failed in the candidate receipt fixture");
      Cn.Read (Store, To_String (Candidate_Id), Again, Status);
      Assert (E.Is_Ok (Status) and then Cn.Encoded (Again) = To_String (Candidate_Text),
              "native maintenance discarded the immutable candidate intent or outcome");
   end;
   Put_File (To_String (Root) & "/src/extra.adb", "unexpected selected file");
   Cn.Read (Store, To_String (Candidate_Id), Again, Status);
   Assert (E.Is_Error (Status) and then Cn.Identity (Again) = "",
           "candidate accepted an additional selected file outside its manifest");
   Dirs.Delete_File (To_String (Root) & "/src/extra.adb");
   declare
      Other : S.Store;
   begin
      Task_Project (Other, "candidate-other-project");
      Assert (Cn.Source_Root (Other, Value) = "" and then Cn.JSON (Other, Value) = "null",
              "candidate descriptor was rebound to another native project");
      S.Close (Other);
   end;
   S.Close (Store);
   Assert (Cn.Source_Root (Store, Value) = "" and then Cn.JSON (Store, Value) = "null",
           "candidate descriptor manufactured a source root from a closed store");
   Check_JSON (Model_Runner.CLI.Headless_Work.Export_Candidate (To_String (Project), Expected, Status));
   Assert (E.Is_Ok (Status), "headless export did not reconcile the same native candidate");
   Check_JSON (Model_Runner.CLI.Headless_Work.Candidate_Status
                 (To_String (Project), To_String (Candidate_Id), Status));
   Assert (E.Is_Ok (Status), "headless candidate status did not verify exported evidence");
   S.Open (Store, To_String (Project), Recovery, Status);
   Put_File (To_String (Tree) & "/src/shared.adb", "workspace edited later");
   Cn.Export (Store, Expected, Again, Status);
   Assert (E.Is_Ok (Status) and then Cn.Encoded (Again) = To_String (Candidate_Text)
           and then Read_Whole (Cn.Source_Root (Store, Again) & "/src/shared.adb") = To_String (Shared_Before),
           "candidate replay depended on mutable workspace bytes");
   Assert (Read_Whole (To_String (Project) & "/src/shared.adb") = To_String (Shared_Before)
           and then not Dirs.Exists (To_String (Project) & "/src/hello.adb")
           and then Read_Whole (To_String (Project) & "/.candidate-config") = To_String (Hidden_Before)
           and then Tk.State_Of (Store, To_String (Id)) = "verification",
           "candidate export modified registered source or granted task completion");
   S.Close (Store);
   S.Open_To_Read (Store, To_String (Project), Status);
   Cn.Read (Store, To_String (Candidate_Id), Again, Status);
   Assert (E.Is_Ok (Status) and then Cn.Encoded (Again) = To_String (Candidate_Text),
           "candidate cannot be verified through a read-only reopened store");
   Cn.Export (Store, Expected, Value, Status);
   Assert (E.Is_Error (Status) and then Cn.Identity (Value) = "", "read-only store exported a new candidate");
   Put_File (Cn.Source_Root (Store, Again) & "/src/shared.adb", "tampered export");
   Cn.Read (Store, To_String (Candidate_Id), Value, Status);
   Assert (E.Is_Error (Status) and then Cn.Identity (Value) = "", "candidate read accepted changed exported bytes");
   Reopen;
   Reject (Expected, "candidate retry silently replaced a tampered immutable export");
   Assert (Read_Whole (To_String (Project) & "/src/shared.adb") = To_String (Shared_Before),
           "candidate failure changed unrelated registered source");
   Assert (Read_Whole (S.Root (Store) & "/runtime/candidates/unrelated/sentinel") = "keep unrelated state",
           "candidate recovery removed unrelated runtime state");
   Put_File (To_String (Root) & "/src/shared.adb", To_String (Shared_Before));
   Ws.Abandon (Store, Change, To_String (Expected.Workspace_Id), Status);
   Assert (E.Is_Ok (Status), "candidate fixture could not abandon its original workspace");
   S.Commit (Store, Change, Status);
   Cn.Read (Store, To_String (Candidate_Id), Value, Status);
   Assert (E.Is_Ok (Status) and then Cn.Encoded (Value) = To_String (Candidate_Text),
           "candidate evidence depended on retaining the active workspace tree: " & E.Text_Of (Status, "detail"));
   Cn.Validate_Active (Store, Value, Status);
   Assert (E.Is_Error (Status), "active candidate validation accepted an abandoned native execution");
   declare
      Call, Context, Wrong_Call : R.Item;
   begin
      S.Read (Store, F.Invocations_Area, To_String (Expected.Invocation_Id), Call, Status);
      Assert (E.Is_Ok (Status), "candidate fault fixture lost its original invocation");
      S.Read (Store, F.Invocations_Area, "manifest." & R.Get (Call, "context_manifest"), Context, Status);
      Assert (E.Is_Ok (Status), "candidate fault fixture lost its original context");
      S.Remove (Change, F.Invocations_Area, To_String (Expected.Invocation_Id));
      S.Commit (Store, Change, Status);
      Cn.Read (Store, To_String (Candidate_Id), Value, Status);
      Assert (E.Is_Error (Status) and then Cn.Identity (Value) = "",
              "candidate read accepted missing original native invocation evidence");

      --  The generic store validates a record's schema, not its area or
      --  filename identity. Inject these faults through its public API in
      --  this throwaway fixture; candidate evidence must validate both.
      Wrong_Call := R.Create (R.Schema_Id (Call), 1, "INV-999999", 1);
      for I in 1 .. R.Field_Count (Call) loop
         R.Set (Wrong_Call, R.Field_Name (Call, I), R.Field_Value (Call, I));
      end loop;
      S.Put (Change, F.Invocations_Area, To_String (Expected.Invocation_Id), Wrong_Call);
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "candidate identity fault was not staged through the public store API");
      Cn.Read (Store, To_String (Candidate_Id), Value, Status);
      Assert (Status.Code = E.Framework_Integrity_Failed and then Cn.Identity (Value) = ""
              and then Ada.Strings.Fixed.Index (E.Text_Of (Status, "detail"), "record identity") > 0,
              "candidate read accepted a native record filed under another identity");
      S.Remove (Change, F.Invocations_Area, To_String (Expected.Invocation_Id));
      S.Commit (Store, Change, Status);
      S.Put (Change, F.Invocations_Area, To_String (Expected.Invocation_Id), Context);
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "candidate schema fault was not staged through the public store API");
      Cn.Read (Store, To_String (Candidate_Id), Value, Status);
      Assert (Status.Code = E.Framework_Format_Unsupported and then Cn.Identity (Value) = "",
              "candidate read accepted a context record as an invocation contract");
   end;
   S.Close (Store);
   Cn.Disarm_Checkpoint (Cn.Intent_Kept);
   Cn.Disarm_Checkpoint (Cn.Tree_Kept);
exception
   when others =>
      if Length (Tree) > 0 and then Hostkit.Fs.Is_Link (To_String (Tree) & "/src/linked.adb") then
         Linked := Hostkit.Fs.Delete_Link (To_String (Tree) & "/src/linked.adb");
      end if;
      Cn.Disarm_Checkpoint (Cn.Intent_Kept);
      Cn.Disarm_Checkpoint (Cn.Tree_Kept);
      S.Crash_At (S.No_Crash);
      S.Close (Store);
      raise;
end Candidates_Bind_And_Recover;
