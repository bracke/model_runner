with Quality_Manager.Health;
with Quality_Manager.Maintenance.Supervised;
with Quality_Manager.Deployment.Evidence;
with Quality_Manager.Resources.Estimates;
with Quality_Manager.Storage.Inbox;

separate (QM_Automatic_Integration)
procedure Execute_Audit is
   package D renames Jsonlib.Documents;
   package H renames Quality_Manager.Health;
   package M renames Quality_Manager.Maintenance.Supervised;
   package O renames Quality_Manager.Project_Onboarding;
   package R renames Quality_Manager.Resources;
   package A renames Quality_Manager.Release_Artifacts;
   subtype Seconds is Interfaces.Unsigned_64;
   use type D.Value_Kind;
   use type Quality_Manager.Model.Work_State;
   function Read (Path : String) return String renames Quality_Manager.Release_Policy.Read_Regular_File;
   Root : constant String := Arg (6) & "/";
   Folder : constant String := Root & "execution/";
   Ordinary : constant Boolean := Arg (1) = "--execute-approved";
   Live : constant Boolean := Ordinary or else Arg (1) = "--execute-live";
   Enrolled : constant Boolean := Live or else Arg (1) = "--execute-enrolled";
   Grant : constant String := (if Enrolled then Arg (9) else Folder & "grant");
   Observation_Path : constant String := (if Live then Grant & ".observations" else Folder & "observations.json");
   Dispatch_Path : constant String := Observation_Path & ".dispatch";
   Config : constant String := Root & "production.json";
   Evidence : constant String := Root & "evidence.json";
   Evidence_SHA : String (1 .. 64);
   Policy : constant String := Root & "policy.json";
   Public_Path, Key : Unbounded_String;
   Settings : Quality_Manager.Config.Settings;
   DB, Alerts : S.Store;
   Status : Operation_Result;
   Job : M.Request;
   Observation : H.Snapshot;
   Demand : S.Capacity_Request;
   Dispatch_Memory, Required_Memory : Seconds := 0;
   Doc : D.Document;
   Selected_Work : S.Schema.Work_Item;
   Held_Until : Seconds := 0;

   procedure Require (Ok : Boolean) is
   begin
      if not Ok then raise Blocked with "execution request or owner evidence differs"; end if;
   end Require;
   procedure Check is
   begin
      if Status.Kind /= Success then
         Log ("Execution blocked project=" & Arg (4) & " work=" & Text (Job.Work_Id)
              & " task=" & Text (Selected_Work.Improve_Task_Id) & " result=" & Status.Kind'Image
              & " code=" & Diagnostic_Strings.To_String (Status.Upstream_Code));
         if Diagnostic_Strings.To_String (Status.Upstream_Code) = "qm.capacity.reserved" then
            Log (Message (Status));
            --  Preserve the exact signal used by the installed recovery watcher.
            raise Blocked with "defer for outstanding reservations";
         end if;
         raise Blocked with Message (Status);
      end if;
   end Check;
   function Value (Name : String) return String is
      Field : constant D.Node := Doc.Member (Doc.Root, Name);
   begin
      Require (D.Is_Present (Field) and then Doc.Kind (Field) = D.String_Value);
      return Doc.As_String (Field);
   end Value;
   function Number (Name : String) return Seconds is
      Field : constant D.Node := Doc.Member (Doc.Root, Name);
   begin
      Require (D.Is_Present (Field) and then Doc.Kind (Field) = D.Integer_Value
               and then Doc.As_Integer (Field) >= 0);
      return Seconds (Doc.As_Integer (Field));
   end Number;
   procedure Parse (Data, Kind : String; Count : Positive) is
      Error : Jsonlib.Errors.Error_Info;
   begin
      Jsonlib.Parsers.Parse
        (Data, Doc, Error, (Max_Depth => 5, Max_Length => 65_536, Duplicates => Jsonlib.Parsers.Refuse_Duplicates));
      Require (not Jsonlib.Errors.Failed (Error) and then Doc.Kind (Doc.Root) = D.Object_Value
               and then Doc.Length (Doc.Root) = Count and then Number ("schema_version") = 1
               and then Value ("kind") = Kind);
   end Parse;
   function Prior_Source (Root, Current : String) return String is
      package F renames Model_Runner.Framework;
      Store : F.Stores.Store;
      Error : Model_Runner.Errors.Error_Info;
   begin
      if not Ordinary or else Root /= Arg (4) then return ""; end if;
      F.Stores.Open_To_Read (Store, Root, Error);
      if Model_Runner.Errors.Is_Error (Error) then return ""; end if;
      return Prior : constant String := F.Repository.Prior_Revision (F.Repository.Now (Store), Current) do
         F.Stores.Close (Store);
      end return;
   end Prior_Source;
   function Eligible (Item : S.Schema.Work_Item) return Boolean is
     (if Ordinary then Repair_Authority.Allows
        (Arg (11), Text (Public_Path), Item, Settings.Remediation_Attempts, Job.Expires)
      else Item.Finding_Identities = Reference);
   procedure Observe_Live (For_Dispatch : Boolean) is separate;
   procedure Discover is
      Rows : S.Entity_Vectors.Vector;
      Work : S.Schema.Work_Item;
   begin
      S.Open (DB, Arg (2), False, Status, Require_Existing => True);
      Check;
      Require (S.Identity (DB) = Arg (3));
      S.List (DB, S.Work_Item_Record, Rows, 100_000, Status);
      Check;
      Require (Natural (Rows.Length) < 100_000);
      for Row of Rows loop
         if not Row.Terminal and then Row.State = "QUEUED" then
            S.Decoding.Read_Work (DB, Text (Row.Entity_Key), Work, Status);
            Check;
            if Work.Project.Canonical_Path = Arg (4) and then Eligible (Work) then
               Require (Length (Job.Work_Id) = 0);
               Job.Work_Id := Work.Work_Id;
            end if;
         end if;
      end loop;
      S.Close (DB, Status);
      Check;
   end Discover;

   procedure Bind_Work is
      Work : S.Schema.Work_Item;
      Row : S.Stored_Entity;
      Prefs : O.Snapshot;
      Binding : Quality_Manager.Source_Bindings.Binding;
   begin
      S.Open (DB, Arg (2), False, Status, Require_Existing => True);
      Check;
      Require (S.Identity (DB) = Arg (3));
      S.Read (DB, Text (Job.Work_Id), Row, Status);
      Check;
      S.Decoding.Read_Work (DB, Text (Job.Work_Id), Work, Status);
      Check;
      Require (Work.Work_Id = Job.Work_Id and then Work.Project.Canonical_Path = Arg (4)
               and then Eligible (Work) and then Work.State = Quality_Manager.Model.Queued
               and then not Row.Terminal);
      Quality_Manager.Source_Bindings.Decode (Text (Work.Owner_Source_Binding), Binding, Status);
      Check;
      O.Read (DB, Work.Project, Prefs, Status);
      Check;
      Require (O.Ready (Prefs) and then O.Native_Identity (Prefs) = Arg (5) and then Binding.Native_Project = Arg (5));
      if Ordinary then
         Job.Attempt_Base := Repair_Authority.Ceiling
           (Arg (11), Text (Public_Path), Work, Settings.Remediation_Attempts, Job.Expires)
           - Settings.Remediation_Attempts;
      end if;
      Selected_Work := Work;
      Job.Project := Work.Project;
      Job.Coordinator := To_Unbounded_String (Arg (3));
      Job.Native_Id := Binding.Native_Project;
      Job.Work_Generation := Row.Generation;
      Job.Source := Work.Planned_Source_Fingerprint;
      Job.Policy := Work.Effective_Policy_Digest;
      Job.Revision := O.Revision (Prefs);
      Job.Policy_SHA256 := O.Effective
        (Prefs, Settings.Production.Global_Mode, Quality_Manager.Policies.Initial_Maximum).Digest;
      if Live then
         declare
            package Id renames Quality_Manager.Identities;
            use type S.Record_Kind;
            Resource : constant String := "lease:project-execution:" & Id.Canonical_Digest
              ([Id.Text_Value (Text (Work.Project.Quality_Database_Id)),
                Id.Number_Value (Seconds (Work.Project.Quality_Project_Id)),
                Id.Text_Value (Text (Work.Project.Canonical_Path))]);
         begin
            S.Read (DB, Resource, Row, Status);
            if Status.Kind /= Not_Found then
               Check;
               Require (Row.Kind = S.Lease_Record and then not Row.Terminal);
               Held_Until := Seconds'Value (Text (Row.Payload));
            end if;
         end;
      end if;
      S.Close (DB, Status);
      Check;
   end Bind_Work;

   function Pending_Alerts (Name, Path : String) return Boolean is
      Ids : S.Inbox.Identifiers.Vector;
   begin
      S.Open (DB, Path, False, Status, Require_Existing => True);
      Check;
      S.Inbox.Pending (DB, Ids, 1_000, Status);
      Check;
      S.Close (DB, Status);
      Check;
      if Ids.Is_Empty then return False; end if;
      Log ("Repair paused before deployment inspection, pending " & Name & " notifications" &
           Ids.Length'Image & " first=" & Ids.First_Element);
      return True;
   end Pending_Alerts;

   procedure Read_Checks
     (File : String; Checks : out H.Snapshot; Cost : out S.Capacity_Request; Result : out Operation_Result) is
      Data : constant String := Read (File);
      function Measure (Name : String) return R.Measurement is ((True, Number (Name)));
   begin
      A.Verify_Exact (File, Text (Public_Path), Text (Key), GNAT.SHA256.Digest (Data), Result);
      if Result.Kind /= Success then return; end if;
      Parse (Data, (if Live then "live-agent-observations" else "supervised-agent-observations"),
             (if Live then 27 else 26));
      Require (Value ("job") = GNAT.SHA256.Digest (M.Document (Job)) and then Value ("root") = Arg (4));
      Checks.Version := 1;
      Checks.Deployment := Job.Deployment_Id;
      Checks.Store_Id := Job.Coordinator;
      for Part in H.Component loop
         Require (Value (Part'Image & "_state") = "available"
                  and then Quality_Manager.Production.Hex (Value (Part'Image)));
         Checks.Checks (Part) := (H.Available, Number ("observed"), To_Unbounded_String (Value (Part'Image)));
      end loop;
      Cost.Root := Job.Project.Canonical_Path;
      Cost.Work := R.Estimates.Agent;
      Cost.Model_Id := Job.Model_Id;
      Cost.Workers := Positive (Number ("workers"));
      Cost.Scratch := Measure ("scratch");
      Require (Number ("model_bytes") > 0 and then Cost.Workers = 1);
      if Live then
         Require (Number ("capacity_observed") >= Number ("observed"));
      end if;
      Cost.Observation := (Version => 1, Root => Cost.Root, Model_Id => Job.Model_Id,
                           Observed => Number (if Live then "capacity_observed" else "observed"),
                           Memory => Measure ("memory"),
                           Disk => Measure ("disk"), Processors => Measure ("processors"),
                           CPU_Percent => Measure ("cpu"), Model_Bytes => Measure ("model_bytes"));
      S.Open (Alerts, Text (Settings.Production.State_Directory) & "/supervisor.db", True, Result,
              Require_Existing => True);
   end Read_Checks;

   procedure Collect (Checks : out H.Snapshot; Cost : out S.Capacity_Request; Result : out Operation_Result) is
   begin
      --  Deployment reinspection can outlast the first sample's health window.
      if Live then Observe_Live (For_Dispatch => True); end if;
      Read_Checks ((if Live then Dispatch_Path else Observation_Path), Checks, Cost, Result);
      if Live and then Result.Kind = Success then
         Dispatch_Memory := Cost.Observation.Memory.Value;
         Required_Memory := Cost.Observation.Model_Bytes.Value +
           (Seconds (Settings.Production.Agent_Memory_MiB) +
            Seconds (Settings.Production.Minimum_Memory_MiB)) * 1_048_576;
         Repair_Memory.Remember (Config, Arg (10), Required_Memory, Dispatch_Memory);
      end if;
   end Collect;
begin
   if Enrolled then
      Require (Arg (7) = Approved and then Enrolled_Project);
   end if;
   declare
      Policy_Data : constant String := Read (Policy);
      SHA : constant String := GNAT.SHA256.Digest (Read (Config));
   begin
      Evidence_SHA := GNAT.SHA256.Digest (Read (Evidence));
      Require (GNAT.SHA256.Digest (SHA & GNAT.SHA256.Digest (Read (Root & "request.json"))
               & Evidence_SHA & GNAT.SHA256.Digest (Policy_Data)) = Arg (7));
      Parse (Policy_Data, "deployment-installation-policy", 10);
      Require (Value ("coordinator_identity") = Arg (3) and then Value ("evidence_sha256") = Evidence_SHA
               and then not Doc.As_Boolean (Doc.Member (Doc.Root, "activation")));
      Public_Path := To_Unbounded_String (Value ("operator_public_key"));
      Key := To_Unbounded_String (Value ("operator_public_key_sha256"));
      Job.Deployment_Id := To_Unbounded_String (Value ("deployment_identity"));
      Job.Config_SHA256 := To_Unbounded_String (SHA);
      Job.Operation := M.Execute_Approved;
      declare
         Lifetime : constant Seconds := Number ("maximum_grant_seconds");
      begin
         if Live then
            Require (Lifetime >= 600);
         else
            Parse (Read (Folder & "request.json"), "supervised-audit-execution", 8);
            Job.Issued := Number ("issued");
            Job.Expires := Number ("expires");
            Require (Job.Expires > Job.Issued and then Job.Expires - Job.Issued <= Lifetime);
         end if;
      end;
   end;
   if Ordinary then
      Quality_Manager.Config.Load_Production (Config, Text (Job.Deployment_Id), Settings, Status);
      Check;
   end if;
   if Live then
      Discover;
      if Length (Job.Work_Id) = 0 then Log ("No eligible queued task"); return; end if;
      --  A prior refusal may defer this tick only. Admission still needs
      --  fresh supervised measurements once host capacity recovers.
      if Repair_Memory.Waiting (Arg (4), Config, Arg (10)) then
         Log ("Waiting for available memory before inspection work=" & Text (Job.Work_Id));
         return;
      end if;
   else
      Job.Work_Id := To_Unbounded_String (Value ("work"));
      Job.Model_Id := To_Unbounded_String (Value ("model"));
      Job.Inspection := To_Unbounded_String (Value ("inspection"));
      Job.Toolchain := To_Unbounded_String (Value ("toolchain"));
   end if;
   Require (Quality_Manager.Production.Hex (Text (Job.Work_Id)));
   Quality_Manager.Config.Load_Production (Config, Text (Job.Deployment_Id), Settings, Status);
   Check;
   Require (Settings.Coordinator_Database = Arg (2));
   Bind_Work;
   if Live and then Held_Until > Seconds (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock)) then
      Log ("Project lease active until epoch" & Held_Until'Image &
           ", keeping queued before inspection work=" & Text (Job.Work_Id));
      return;
   end if;
   Require (Live or else M.Document (Job) /= "");
   if Arg (1) = "--inspect-execution" then
      Ada.Text_IO.Put (M.Document (Job));
      return;
   end if;
   if Enrolled then
      declare
         package Deployment renames Quality_Manager.Deployment;
         Observed : Deployment.Observation;
         function Clock return Seconds is (Seconds (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock)));
      begin
         Require (Key = Operator_SHA and then (Live or else Clock in Job.Issued .. Job.Expires - 1));
         --  Both live paths bind a single queued project. Keep the same
         --  status scope when supervision rechecks the signed fingerprint.
         --  Previously issued, non-live requests retain their original scope.
         if Live then
            Require (Job.Project.Quality_Project_Id = Repair_Authority.Project_Number (Arg (4)));
            --  Keep recovery ahead of this check. Observe_Live checks again
            --  after inspection, before signing any health evidence.
            if Pending_Alerts ("supervisor", Text (Settings.Production.State_Directory) & "/supervisor.db")
              or else Pending_Alerts ("coordinator", Arg (2))
            then
               return;
            end if;
            Log ("Inspecting Improve status for project" & Job.Project.Quality_Project_Id'Image);
         end if;
         Deployment.Evidence.Inspect
           (Settings, Evidence, Observed, Status,
            Status_Project => (if Live then Job.Project.Quality_Project_Id else 0));
         Check;
         Require (Deployment.Accepted (Observed));
         if Live then
            Job.Inspection := To_Unbounded_String (Deployment.Fingerprint (Observed));
            Observe_Live (For_Dispatch => False);
         end if;
         Require (Job.Inspection = Deployment.Fingerprint (Observed));
         Read_Checks (Observation_Path, Observation, Demand, Status);
         Check;
         S.Close (Alerts, Status);
         Check;
         Require (H.Evaluate (Settings.Production, Arg (3), Clock, Observation).Mutation
                  and then Clock in Job.Issued .. Job.Expires - 1);
         Require (Eligible (Selected_Work));
         Require (not Ordinary or else Repair_Authority.Ceiling
                    (Arg (11), Text (Public_Path), Selected_Work, Settings.Remediation_Attempts, Job.Expires)
                  = Job.Attempt_Base + Settings.Remediation_Attempts);
         A.Write_Signed (Grant, Arg (8), Operator_SHA, M.Document (Job), Status);
         Check;
      end;
   end if;
   M.Run (Job, Config, Evidence, Grant, Text (Public_Path), Text (Key),
          Quality_Manager.Policies.Initial_Maximum, Observation, Demand, Alerts, Status, Collect'Access,
          Prior_Source'Access, Project_Status => Live);
   if Live and then Status.Kind = Not_Ready
     and then Diagnostic_Strings.To_String (Status.Upstream_Code) = "qm.dispatch.lease-owned"
   then
      if S.Is_Open (Alerts) then
         S.Close (Alerts, Status);
         Check;
      end if;
      Log ("Project lease acquired during inspection, keeping queued work=" & Text (Job.Work_Id));
      return;
   end if;
   if Live and then Status.Kind = Resource_Limit and then Required_Memory > Dispatch_Memory then
      Log ("Dispatch memory bytes required" & Required_Memory'Image & " available" & Dispatch_Memory'Image
           & " shortfall" & Seconds'Image (Required_Memory - Dispatch_Memory)
           & " agent_MiB" & Settings.Production.Agent_Memory_MiB'Image
           & " reserve_MiB" & Settings.Production.Minimum_Memory_MiB'Image);
      if Message (Status) = "defer for available memory" then
         if S.Is_Open (Alerts) then
            S.Close (Alerts, Status);
            Check;
         end if;
         Log ("Memory unavailable at dispatch, keeping queued work=" & Text (Job.Work_Id));
         return;
      end if;
   end if;
   Check;
   S.Close (Alerts, Status);
   Check;
   Log ("Supervised execution reconciled for " & Text (Job.Work_Id));
exception
   when others =>
      if S.Is_Open (DB) then S.Close (DB, Status); end if;
      if S.Is_Open (Alerts) then S.Close (Alerts, Status); end if;
      raise;
end Execute_Audit;
