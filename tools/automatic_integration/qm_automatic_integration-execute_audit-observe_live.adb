with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with Jsonlib.Serializers;
with Quality_Manager.Integrations.Processes;
with Quality_Manager.Health.Heartbeats;

separate (QM_Automatic_Integration.Execute_Audit)
procedure Observe_Live (For_Dispatch : Boolean) is
   package P renames Quality_Manager.Integrations.Processes;
   subtype U is Unbounded_String;
   function T (V : U) return String renames To_String;
   function B (V : String) return U renames To_Unbounded_String;
   function Hash (Value : String) return String is (GNAT.SHA256.Digest (Value));
   function Hex (Value : String) return Boolean is (Quality_Manager.Production.Hex (Value));
   function Trim (V : String) return String is (Ada.Strings.Fixed.Trim (V, Ada.Strings.Both));
   function Clock return Seconds is (Seconds (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock)));
   procedure Need (OK : Boolean; Reason : String) is
   begin
      if not OK then raise Blocked with Reason; end if;
   end Need;
   Peak : Seconds := 0;
   Refresh_Health : exception;
   CPU_Waited : Boolean := False;
   procedure Load (Bytes : String; Doc : out D.Document) is
      Error : Jsonlib.Errors.Error_Info;
   begin
      Jsonlib.Parsers.Parse
        (Bytes, Doc, Error, (Max_Depth => 12, Max_Length => 4_194_304,
                             Duplicates => Jsonlib.Parsers.Refuse_Duplicates));
      Need (not Jsonlib.Errors.Failed (Error), "invalid JSON");
   end Load;
   function Parse (Bytes : String) return D.Document is
   begin
      return Doc : D.Document do
         Load (Bytes, Doc);
      end return;
   end Parse;
   function Get (Doc : D.Document; Name : String) return String is
     (Doc.As_String (Doc.Member (Doc.Root, Name)));
   function Num (Doc : D.Document; Name : String) return Seconds is
     (Seconds (Doc.As_Integer (Doc.Member (Doc.Root, Name))));
   function Line (Data : String) return String is
     (if Data'Length > 0 and then Data (Data'Last) = ASCII.LF then Data (Data'First .. Data'Last - 1) else Data);
   Profile : D.Document;
   function Setting (Name : String) return String is (Get (Profile, Name));
   function Home return String is (Setting ("home"));
   function State return String is (Home & "/.local/share/quality-manager/state");
   function Active_Config return String is (Setting ("release") & "/config/production.json");
   function Manager return String is (Setting ("release") & "/bin/quality-manager");
   function Tool (Name : String) return String is (Setting ("tools") & "/" & Name);
   function Observer return String is
     (Home & "/.local/lib/quality-manager/automatic/repair-monitor-" & Setting ("repair_monitor_sha") (1 .. 12));
   function Project_Root (N : Positive) return String is (Setting ("root" & Trim (N'Image)));
   --  Probe the executable selected by the enrolled repair configuration.
   --  Local builds may replace the development binary between cycles.
   function Runner return String is
     (T (Settings.Model_Runner_Executable));
   type Args is array (Positive range <>) of U;
   function Run (Exe : String; Params : Args; Timeout : Positive := 60;
                 Capacity_Until : Seconds := 0) return String is
      Input : P.Request;
      Output : P.Execution_Result;
      use type Observations.Outcome;
      Measuring : constant Boolean := Exe = Project_Root (4) & "/tools/phase12/bin/phase12_run";
      function Remaining return Natural is
        (Probe_Seconds (Clock, Job.Expires, Natural (Settings.Production.Resource_Sampling_Seconds)));
      Sample : Observations.Observation;
   begin
      Input.Executable := B (Exe);
      Input.Working_Directory := B (Project_Root (4));
      Input.Timeout_Seconds := Timeout;
      Input.Environment.Append (B ("HOME=" & Home));
      Input.Environment.Append (B ("PATH=" & Setting ("path")));
      Input.Environment.Append (B ("LANG=C.UTF-8"));
      if Exe = Observer then
         Input.Environment.Append (B ("XDG_RUNTIME_DIR=" & Ada.Environment_Variables.Value ("XDG_RUNTIME_DIR")));
      end if;
      for Param of Params loop Input.Arguments.Append (Param); end loop;
      loop
         if Measuring then
            Input.Timeout_Seconds := Remaining;
            Need (Input.Timeout_Seconds > 0, "no model probe time before the required capacity sample");
            Log ("Model probe budget seconds" & Input.Timeout_Seconds'Image & " grant expires" & Job.Expires'Image);
         end if;
         P.Execute (Input, Output);
         Sample := Observations.Inspect (Output, Measuring);
         while Capacity_Until /= 0 and then CPU_Deferred (Output) loop
            --  Wait for real capacity before repeating an expensive probe.
            --  A late success cannot refresh the earlier health evidence.
            if not CPU_Waited then Log ("CPU utilization high, waiting within the current grant"); end if;
            CPU_Waited := True;
            Need (Clock + Seconds (Settings.Production.Resource_Sampling_Seconds) < Capacity_Until,
                  "CPU utilization still high at grant deadline");
            Need (Eligible (Selected_Work), "execution delegation expired during capacity wait");
            P.Execute (Input, Output);
            Sample := Observations.Inspect (Output, Measuring);
         end loop;
         exit when not Measuring or else Sample.Kind /= Observations.Workspace_Busy;
         --  The launcher refused before starting the probe. Wait on its lock
         --  without holding it across exec, then let the launcher acquire it.
         declare
            Waiter : P.Request;
            Result : P.Execution_Result;
         begin
            Waiter.Timeout_Seconds := Remaining;
            Need (Waiter.Timeout_Seconds > 1, "probe grant expiring while workspace busy");
            Waiter.Executable := B ("/usr/bin/flock");
            Waiter.Working_Directory := Input.Working_Directory;
            Waiter.Arguments := [B ("-w"), B (Trim (Natural'Image (Waiter.Timeout_Seconds - 1))),
                                 B (Exe), B ("/usr/bin/true")];
            Log ("Waiting for Phase 12 workspace before model probe");
            P.Execute (Waiter, Result);
            Need (Observations.Inspect (Result, False).Kind = Observations.Completed
                  and then Remaining > 0 and then Eligible (Selected_Work),
                  "probe workspace unavailable within current authorization");
         end;
      end loop;
      if Sample.Kind /= Observations.Completed then
         raise Blocked with Observations.Diagnostic (Output, Sample) & " " & Exe;
      end if;
      if Measuring then Peak := Sample.Peak_KiB; end if;
      return T (Output.Standard_Output);
   end Run;
   procedure Pin (Path, Expected : String) is
      Digest : constant String := Run ("/usr/bin/sha256sum", [B ("--"), B (Path)]);
   begin
      Need (Hex (Expected) and then Digest'Length >= 64 and then Digest (1 .. 64) = Expected,
            "changed deployment file " & Path);
   end Pin;
   function Live_Reading (Subject : String) return String is
   begin
      declare
         Runtime : constant String := Ada.Environment_Variables.Value ("XDG_RUNTIME_DIR");
         Invocation : constant String := Ada.Environment_Variables.Value ("INVOCATION_ID");
         Unit : constant String :=
           (if not Ordinary then "quality-manager-audit-execute"
            elsif Grant = Runtime & "/quality-manager-repair-execute/grant" then "quality-manager-repair-execute"
            else "quality-manager-low-risk-" & Ada.Directories.Simple_Name (Arg (4)));
         Directory : constant String := Runtime & "/" & Unit;
         Binding : constant String := Hash (Arg (7) & Subject);
         Result : Operation_Result;
      begin
         Need (Grant = Directory & "/grant", "unexpected repair runtime");
         --  The repair coordinator is the live process. Only the external
         --  observer may determine its PID, invocation and responsiveness.
         Quality_Manager.Health.Heartbeats.Publish
           (Directory, Invocation, T (Job.Deployment_Id), Arg (3), Binding, Result);
         Need (Result.Kind = Success, "cannot publish repair checkpoint");
         return Line (Run (Observer, [B (Config), Job.Deployment_Id, B (Arg (3)), B (Binding),
                                      Job.Config_SHA256, B ("--repair"), B (Unit)]));
      end;
   end Live_Reading;
   function Observe (N : Positive; Subject : String) return String is
      Doc : D.Document;
      procedure Text (Name, Value : String) is
      begin
         Doc.Set_Member (Doc.Root, Name, Doc.New_String (Value));
      end Text;
      procedure Number (Name : String; Value : Seconds) is
      begin
         Doc.Set_Member (Doc.Root, Name, Doc.New_Integer (Long_Long_Integer (Value)));
      end Number;
      procedure Record_Check (Name, Data : String; Digest : String := "") is
      begin
         Text (Name, (if Digest = "" then Hash (Data) else Digest));
         Text (Name & "_state", "available");
      end Record_Check;
      function Inbox (Name : String) return String is
         Data : constant String := Run
           (Manager, [B ("notifications"), B ("list"), B ("--database"), B (State & "/" & Name & ".db")]);
         Reply : constant D.Document := Parse (Data);
      begin
         Need (Reply.Length (Reply.Member (Reply.Root, "notifications")) = 0, "pending notifications");
         return Data;
      end Inbox;
      Sample, Model, Report, Inboxes, Cap : U;
      Oldest : Seconds := 0;
      Backup : constant String := Setting ("backup");
      Digest : constant String := Setting ("manifest");
   begin
      Doc.Set_Root (Doc.New_Object);
      Text ("kind", "live-agent-observations");
      Number ("schema_version", 1);
      Text ("root", Project_Root (N));
      Text ("job", Subject);
      begin
         Model := B (Run (Project_Root (4) & "/tools/phase12/bin/phase12_run",
                         [B ("/usr/bin/time"), B ("-f"), B ("audit-peak-kib=%M"),
                          B (Runner), B ("run"), B (Setting ("model")),
                          B ("--backend"), B ("cpu"), B ("--threads"), B ("6"), B ("--raw"),
                          B ("--prompt"), B ("1 + 1 ="), B ("--temperature"), B ("0"),
                          B ("--max-tokens"), B ("2")]));
         Oldest := Clock;
         Need (Trim (Line (T (Model))) = "2", "model probe failed");
         Cap := B (Run (Setting ("quality"), [B ("assessment-operation"), B ("capabilities")]));
         declare
            Reply : constant D.Document := Parse (T (Cap));
         begin
            Need (Reply.As_Boolean (Reply.Member (Reply.Root, "registered_source")), "assessment unavailable");
         end;
         Need (Hash (Read (Backup & "/manifest.v1")) = Digest
               and then Ada.Strings.Fixed.Index
                 (Read (State & "/backup-schedule.v1"), "COMMITTED11: " & Setting ("backup_id") & "64:" & Digest) > 0,
               "backup evidence differs");
         Report := B (Run (Manager, [B ("--config"), B (Active_Config), B ("status"), B ("--format"), B ("json")]));
         Need (Get (Parse (T (Report)), "database_identity") = Setting ("coordinator"), "wrong coordinator");
         Inboxes := B (Inbox ("coordinator") & " " & Inbox ("supervisor"));
      end;
      --  Host utilization must reflect the machine after the model probe
      --  exits. Keep the oldest health reading independent of this sample.
      declare
         Deadline : constant Seconds := Seconds'Min
           (Job.Expires, Oldest + Seconds (Settings.Production.Unresponsive_Seconds));
         Interval : constant Seconds := Seconds (Settings.Production.Resource_Sampling_Seconds);
         Budget : constant Seconds := (Seconds (Settings.Production.Agent_Memory_MiB)
                                        + Seconds (Settings.Production.Minimum_Memory_MiB)) * 1_048_576;
         Available : Seconds;
      begin
         Need (Peak <= (Seconds'Last - Budget) / 1024, "unrepresentable model memory");
         loop
            Sample := B (Run (Tool ("capacity"), [B (Active_Config), B ("local-observe"), B (Project_Root (N)),
                                                  B ("6442450944"), B ("1")], Capacity_Until => Job.Expires));
            Available := Num (Parse (T (Sample)), "memory");
            --  The probe checks assessment resources. Dispatch also charges
            --  model peak and agent memory. Leave the final decision to the
            --  supervisor with the last sample, including a sustained deficit.
            exit when not For_Dispatch or else Available >= Budget + Peak * 1024
              or else Clock + 2 * Interval >= Deadline;
            Log ("Sampling dispatch memory again, shortfall bytes" & Seconds'Image (Budget + Peak * 1024 - Available));
         end loop;
      end;
      declare
         Capacity : constant D.Document := Parse (T (Sample));
         Monitor : constant String := Live_Reading (Subject);
         Blank : constant Natural := Ada.Strings.Fixed.Index (Monitor, " ", Ada.Strings.Backward);
         Stamp : constant Seconds := Seconds'Value (Monitor (12 .. Blank - 1));
         Identity : constant String := Monitor (Blank + 1 .. Monitor'Last);
         procedure Copy (Name : String) is
         begin
            Number (Name, Num (Capacity, Name));
         end Copy;
      begin
         Need (Monitor (1 .. 11) = "RESPONSIVE " and then Hex (Identity) and then Stamp <= Clock,
               "heartbeat unverified");
         Need (Get (Capacity, "root") = Arg (4) and then Num (Capacity, "workers") = 1
               and then Get (Capacity, "result") = "SUCCESS"
               and then Get (Capacity, "config_sha256") = Hash (Read (Active_Config))
               and then Num (Capacity, "observed") <= Clock, "invalid capacity measurement");
         Oldest := Seconds'Min (Oldest, Seconds'Min (Stamp, Num (Capacity, "observed")));
         --  Leave one sampling interval for signing and opening the coordinator.
         --  All seven components share this timestamp, including state integrity.
         if Health_Handoff_Due
           (Clock, Oldest, Seconds (Settings.Production.Unresponsive_Seconds),
            Seconds'Min (Seconds (Settings.Production.Resource_Sampling_Seconds),
                         Seconds (Settings.Production.Unresponsive_Seconds) / 2))
         then
            raise Refresh_Health;
         end if;
         Copy ("workers"); Copy ("scratch"); Copy ("memory"); Copy ("disk"); Copy ("processors"); Copy ("cpu");
         Number ("observed", Oldest);
         Number ("capacity_observed", Num (Capacity, "observed"));
         Need (Clock < Num (Capacity, "observed") + Seconds (Settings.Production.Resource_Sampling_Seconds),
               "capacity evidence too old");
         Record_Check ("COORDINATOR", Monitor, Identity);
         Record_Check ("CAPACITY", T (Sample));
      end;
      Record_Check ("BACKUP", Backup & " " & Digest, Digest);
      Record_Check ("LOCAL_INBOX", T (Inboxes));
      Number ("model_bytes", Peak * 1024);
      Record_Check ("MODEL", T (Job.Model_Id) & Peak'Image & T (Model));
      Record_Check ("STATE_INTEGRITY", T (Report));
      Record_Check ("ASSESSMENT", T (Cap));
      Need (Clock < Oldest + Seconds (Settings.Production.Unresponsive_Seconds), "health evidence too old");
      return Jsonlib.Serializers.To_String (Doc) & ASCII.LF;
   end Observe;

   Project : constant Positive := Repair_Authority.Project_Number (Arg (4));
   Raw : constant String := Read (Arg (10));
   Signed : Operation_Result;
begin
   --  Both modes inspect the same production policy. The enrolled build
   --  binds this single profile through preserve_enrollment --executor.
   Need (Hash (Raw) = "1ac1ea555a2054c7db609a9a24a9e3e35a995c77292099543ee8342ab9e94107", "profile differs");
   Load (Raw, Profile);
   Need (Project_Root (Project) = Arg (4) and then Setting ("native" & Trim (Project'Image)) = Arg (5)
         and then Setting ("coordinator") = Arg (3) and then Setting ("operator") = Operator_SHA
         and then Hash (Hash (Read (Active_Config)) & Hash (Read (Setting ("evidence")))
                        & Hash (Read (Setting ("policy")))) = Setting ("binding"), "health deployment differs");
   Pin (Manager, Setting ("manager_sha"));
   Pin (Tool ("capacity"), Setting ("capacity_sha"));
   Pin (Observer, Setting ("repair_monitor_sha"));
   Pin (Setting ("quality"), Setting ("quality_sha"));
   declare
      Bytes : constant String := Read (Evidence);
      Release : constant D.Document := Parse (Bytes);
   begin
      Need (Hash (Bytes) = Evidence_SHA, "runner evidence changed");
      Pin (Runner, Release.As_String
        (Release.Member (Release.Member (Release.Root, "executables"), "model_runner")));
   end;
   Pin (Project_Root (4) & "/tools/phase12/bin/phase12_run", Setting ("launcher_sha"));
   declare
      Model_Id : constant String := Hash (Setting ("model") & ASCII.LF & T (Job.Native_Id) & ASCII.LF & T (Job.Source));
   begin
      if For_Dispatch then
         Need (Job.Toolchain = Setting ("toolchain") and then Job.Model_Id = Model_Id
               and then Job.Issued <= Clock and then Clock < Job.Expires, "dispatch grant stale or changed");
         A.Verify_Exact (Grant, T (Public_Path), T (Key), Hash (M.Document (Job)), Signed);
         Need (Signed.Kind = Success, "dispatch grant differs");
      else
         Job.Toolchain := B (Setting ("toolchain"));
         Job.Model_Id := B (Model_Id);
         Job.Issued := Clock;
         Job.Expires := Job.Issued + 600;
      end if;
   end;
   Need (M.Document (Job) /= "", "incomplete supervised job");
   loop
      Need (Eligible (Selected_Work), "execution delegation expired");
      CPU_Waited := False;
      Peak := 0;
      begin
         declare
            Data : constant String := Observe (Project, Hash (M.Document (Job)));
         begin
            Need (Clock in Job.Issued .. Job.Expires - 1 and then Eligible (Selected_Work),
                  "execution delegation expired during observations");
            A.Write_Signed ((if For_Dispatch then Dispatch_Path else Observation_Path), Arg (8), Operator_SHA,
                            Data, Signed);
            Need (Signed.Kind = Success, "cannot sign health observations");
            exit;
         end;
      exception
         when Refresh_Health =>
            Log ("Insufficient health lifetime for dispatch, collecting fresh observations under the same grant");
      end;
   end loop;
end Observe_Live;
