with GNAT.SHA256;
with Model_Runner.Framework.Candidate_Verification;

separate (Tests.Framework_Cases)
procedure Candidate_Verification_Requires_Independent_Check
  (T : in out AUnit.Test_Cases.Test_Case'Class)
is
   pragma Unreferenced (T);
   package Cn renames Model_Runner.Framework.Candidates;
   package Cv renames Model_Runner.Framework.Candidate_Verification;
   package Vf renames Model_Runner.Framework.Verification;
   package Sort_Names is new F.Name_Lists.Generic_Sorting;
   Store : aliased S.Store;
   Change : S.Transaction;
   Status : E.Error_Info;
   Task_Id : Unbounded_String;
   Done : Wk.Report;
   Effective, Proof : R.Item;
   Candidate : Cn.Descriptor;
   Space : Ws.Workspace;
   Report : Cv.Report;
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
               Assert (E.Is_Ok (Read), "independent-check fixture could not snapshot a native record");
               GNAT.SHA256.Update (Hash, Area'Image & ASCII.NUL & Name & ASCII.NUL & R.Serialize (Row));
            end loop;
         end;
      end loop;
      return GNAT.SHA256.Digest (Hash);
   end Snapshot;

   procedure Check (Name, Definition, Expected_Outcome : String) is
      Project, Workspace_Before, Sealed_Before, After : Unbounded_String;
   begin
      Task_Project
        (Store, "candidate-required-" & Name,
         "set execution.allowed = test" & LF
         & "profile checks = " & Definition & LF
         & "scalar verification.default = checks" & LF
         & "scalar work.isolation = workspace" & LF
         & "scalar work.backend = copy" & LF);
      Project := To_Unbounded_String (Fresh_Root (Store));
      Dirs.Create_Path (To_String (Project) & "/src");
      Put_File (To_String (Project) & "/src/registered.adb", "procedure Registered is begin null; end Registered;");
      Rp.Keep (Store, Change, Rp.Scan (To_String (Project)), Status);
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "independent-check fixture could not retain its registered source graph");
      Tk.Create (Store, Change, Fields ("Inspect src/hello.adb", "analysis"), "user", "", Task_Id, Status);
      S.Commit (Store, Change, Status);
      Tk.Move (Store, Change, To_String (Task_Id), "accepted", "", Status => Status);
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "independent-check fixture could not accept its task");
      --  The coding agent is simulated; the independent profile runs a real native test process.
      Wk.Execute
        (Store, To_String (Task_Id),
         Scripted_Agent'(File => To_Unbounded_String ("src/hello.adb"),
                         Answer => To_Unbounded_String ("status: done" & LF & "summary: candidate for checks"),
                         Broken => False), Cx.Profile (Store, ""), Done, Status);
      Assert (E.Is_Ok (Status) and then To_String (Done.Final_State) = "verification"
              and then Length (Done.Evidence_Id) > 0,
              "optional or warning profile did not retain ordinary workspace verification: " & Name);
      S.Read (Store, F.Verification_Area, To_String (Done.Evidence_Id), Proof, Status);
      Assert (E.Is_Ok (Status) and then R.Get (Proof, "passed") = "true"
              and then Ada.Strings.Fixed.Index (R.Get (Proof, "check.0001"), Expected_Outcome) > 0,
              "fixture did not execute its exact optional or warning check: " & Name);
      Tk.Effective (Store, To_String (Task_Id), Effective, Status);
      Assert (E.Is_Ok (Status), "independent-check fixture could not read the active execution");
      Cn.Export
        (Store,
         (Project_Id => To_Unbounded_String (S.Project_Id (Store)), Task_Id => Task_Id,
          Generation => To_Unbounded_String (R.Get (Effective, "runtime.generation")),
          Workspace_Id => Done.Workspace_Id, Invocation_Id => Done.Invocation_Id), Candidate, Status);
      Assert (E.Is_Ok (Status), "independent-check fixture could not export its exact candidate");
      Ws.Read (Store, To_String (Done.Workspace_Id), Space, Status);
      Assert (E.Is_Ok (Status), "independent-check fixture lost its active workspace");
      Cn.Source_Digest (To_String (Space.Path), Workspace_Before, Status);
      Assert (E.Is_Ok (Status), "independent-check fixture could not bind workspace bytes");
      Cn.Source_Digest (Cn.Source_Root (Store, Candidate), Sealed_Before, Status);
      Assert (E.Is_Ok (Status), "independent-check fixture could not bind sealed candidate bytes");
      declare
         Before : constant String := Snapshot;
      begin
         Cv.Inspect (Store, Candidate, To_String (Done.Evidence_Id), Report, Status);
         Assert (E.Is_Error (Status)
                 and then Ada.Strings.Fixed.Index
                   (E.Text_Of (Status, "detail"),
                    (if Name = "summary" then "required independent candidate check"
                     else "no required independent check")) > 0
                 and then Cv.Identity (Report) = "" and then Cv.Encoded (Report) = "",
                 "a profile without a required independent check produced a candidate receipt: " & Name);
         Assert (Snapshot = Before, "independent-check refusal changed native records: " & Name);
      end;
      Cn.Source_Digest (To_String (Space.Path), After, Status);
      Assert (E.Is_Ok (Status) and then After = Workspace_Before,
              "independent-check refusal changed the active workspace: " & Name);
      Cn.Source_Digest (Cn.Source_Root (Store, Candidate), After, Status);
      Assert (E.Is_Ok (Status) and then After = Sealed_Before,
              "independent-check refusal changed sealed candidate bytes: " & Name);
      Assert (not Dirs.Exists (To_String (Project) & "/src/hello.adb")
              and then not Vf.Is_Current (Store, To_String (Done.Evidence_Id), Reasons),
              "independent-check refusal integrated or verified registered source: " & Name);
      if Name = "summary" then
         declare
            Fresh : Unbounded_String;
            Passed : Boolean;
         begin
            Vf.Run_Profile (Store, Change, "checks", To_String (Task_Id), Fresh, Passed, Status,
                            Workspace => To_String (Space.Path), Complete_Logs => True);
            Assert (E.Is_Ok (Status) and then Passed and then Fresh /= Done.Evidence_Id,
                    "summary reused instead of running a fresh check");
            S.Commit (Store, Change, Status);
            Assert (E.Is_Ok (Status), "complete check was not retained");
            Cv.Inspect (Store, Candidate, To_String (Fresh), Report, Status);
            Assert (E.Is_Ok (Status) and then Cv.Identity (Report) /= "",
                    "complete recheck refused " & E.Text_Of (Status, "detail"));
         end;
      end if;
      S.Close (Store);
   end Check;
begin
   Check ("summary", "exists[keep=summary]: test -f src/hello.adb", "passed" & ASCII.HT & "required");
   Check ("optional", "exists?: test -f src/hello.adb", "passed" & ASCII.HT & "optional");
   Check ("warning", "diagnostic[severity=warning]: test -f src/no-such-file", "failed" & ASCII.HT & "required");
end Candidate_Verification_Requires_Independent_Check;
