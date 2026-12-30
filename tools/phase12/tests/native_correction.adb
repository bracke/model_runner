with Ada.Environment_Variables;
with Ada.Text_IO;
with GNAT.SHA256;
with Binary_Files; use Binary_Files;
with Driver_Support; use Driver_Support;

procedure Native_Correction is
   Fixture : constant String := "/tmp/quality_manager/tools/bin/qm_owner_native_fixture";
   Correct : constant String := "/tmp/model_runner/tools/automatic_integration/bin/qm_native_correct";
   Reason : constant String := Arg (1, "MISSED_TARGET");
   Detail : constant String :=
     (if Reason = "COMPILATION" then "hello.adb:23:25 undefined Sort_Scope_Image. Declare before use."
      else "Baseline 79 to candidate 110. Original target unmet. DOC-01 baseline 0 candidate 978.");
   Hello : constant String := "procedure Hello is begin null; end Hello;";
   Base : constant String := Temp;
   Root : constant String := Base & "/owner";
   First : constant String := Base & "/first";
   Second : constant String := Base & "/second";
   Result : constant String := Base & "/result";
   procedure Reject (Params : Args) is
   begin
      Require (Status (Correct, Params) > 0, "unexpected correction accepted");
   end Reject;
begin
   Require (Ada.Environment_Variables.Value ("PHASE12_SOURCE", "") /= "" and then
            Capture ("stat", Words ("-f -c %T /tmp")) = "tmpfs" and then
            Status ("mountpoint", Words ("-q /tmp")) = 0, "run with staged tools under phase12-run");
   D.Create_Path (Root & "/src");
   Save (Root & "/src/hello.adb", Hello & ASCII.LF);
   Save (First, Hello & " -- unresolved" & ASCII.LF);
   Save (Second, Hello & " -- corrected" & ASCII.LF);
   Run (Fixture, [U ("initialize"), U (Root)]);
   declare
      Id : constant String := Capture (Fixture, [U ("create-task"), U (Root)]);
      State : constant String := Root & "/.model_runner/tasks/" & Id & ".state.rec";
   begin
      Run (Fixture, [U ("execute"), U (Root), U (Id), U (First)], Result);
      declare
         Data : constant String := Capture ("jq", [U ("-er"), U ("[.candidate_id,.native_project,.native_task," &
           ".native_generation,.native_workspace,.native_invocation] | join("" "")"), U (Result)]);
         Fields : constant Args := Words (Data);
         Previous : constant String := Capture ("grep", [U ("-A1"), U ("^last_result "), U (State)]);
         File : constant String := Root & "/.model_runner/results/" & Split (Previous, ASCII.LF).Element (2) & ".rec";
         Saved : constant String := Capture ("sha256sum", [U (File)]);
         Key : constant Text := U (GNAT.SHA256.Digest (Data));
         Deadline : constant Text := U (Img (Integer'Value (Capture ("date", [U ("+%s")])) + 300));
         Params : constant Args := U (Root) & Fields & U (Reason) & Key;
         Full : constant Args := Params & Deadline & U (Detail);
      begin
         Require (Fields'Length = 6, "invalid candidate");
         Reject (Params & Deadline);
         Reject (Params & Deadline & U ("bad" & ASCII.LF & "line"));
         Reject (Params & U ("0") & U (Detail));
         Run (Correct, Full);
         Run (Correct, Full);
         Run ("grep", [U ("-Fq"), U (Detail), U (State)]);
         Require (Status ("grep", [U ("-Eq"), U ("^(last_result|current_verification) "), U (State)]) = 1,
                  "stale result");
         Require (Capture ("sha256sum", [U (File)]) = Saved, "changed result");
         Reject (Params & Deadline & U ("changed"));
         Reject (U (Root) & Fields & U ("INTRODUCED_REGRESSION") & Key & Deadline & U (Detail));
         Run (Fixture, [U ("retry"), U (Root), U (Id), U (Second)], Result);
         Reject (Full);
         Run ("jq", [U ("-e"), U ("--arg"), U ("initial"), Fields (1),
              U (".native_generation==""2"" and .candidate_id!=$initial"), U (Result)]);
         Run ("grep", [U ("-Fx"), U (Hello), U (Root & "/src/hello.adb")]);
      end;
   end;
   Ada.Text_IO.Put_Line ("NATIVE_CORRECTION_TEST_OK");
end Native_Correction;
