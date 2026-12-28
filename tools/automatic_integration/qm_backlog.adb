with Ada.Command_Line;
with Ada.Directories;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada.Text_IO;
with Ada_Quality.Types;
with Ada_Quality.Assessment_Operations;
with Improve.Source.Candidates;
with Quality_Manager.Candidates;
with Audit_Scope;
with GNAT.OS_Lib;
with GNAT.SHA256;
with Improve.Config;
with Improve.Findings;
with Improve.Model;
with Improve.Operations;
with Improve.Source;
with Improve.Programme_Audits;
with Quality_Manager.Backlog;
with Quality_Manager.Config;
with Quality_Manager.Model;
with Quality_Manager.Release_Policy;
with Quality_Manager.Results;
with Quality_Manager.Storage.Decoding;
with Quality_Manager.Storage.Schema;
with Repair_Projects;
with Repair_Scope;

procedure QM_Backlog is
   package C renames Ada.Command_Line;
   package B renames Quality_Manager.Backlog;
   package S renames Quality_Manager.Storage;
   package M renames Quality_Manager.Model;
   package R renames Quality_Manager.Results;
   package AQ renames Ada_Quality.Types;
   package OS renames GNAT.OS_Lib;
   use type R.Result_Kind, M.Workflow_Kind, OS.File_Descriptor, AQ.Execution_Status, AQ.Indicator_Id;
   use type AQ.Compliance_Status;
   function T (Value : Unbounded_String) return String renames To_String;
   function Hash (Path : String) return String is
     (GNAT.SHA256.Digest (Quality_Manager.Release_Policy.Read_Regular_File (Path)));
   procedure Check (Condition : Boolean; Detail : String) is
   begin
      if not Condition then raise Program_Error with Detail; end if;
   end Check;
   procedure Save (Item : B.Snapshot) is
      Data : constant String := B.Encode (Item);
      Temp : constant String := B.Path & ".new";
      File : OS.File_Descriptor;
      OK : Boolean;
   begin
      Check (Data'Length <= 4 * 1024 * 1024, "backlog exceeds storage limit");
      if Ada.Directories.Exists (Temp) then Ada.Directories.Delete_File (Temp); end if;
      File := OS.Create_New_File (Temp, OS.Binary);
      Check (File /= OS.Invalid_FD, "cannot create backlog");
      OK := OS.Write (File, Data'Address, Data'Length) = Data'Length;
      OS.Close (File);
      Check (OK, "short backlog write");
      OS.Rename_File (Temp, B.Path, OK);
      Check (OK, "cannot publish backlog");
   end Save;

   procedure Capture (Config : Quality_Manager.Config.Settings; Preview : Boolean) is
      Settings : constant Improve.Config.Settings := Improve.Config.Load (T (Config.Improve_Config));
      Quality : Improve.Source.Repository;
      DB : S.Store;
      Rows : S.Entity_Vectors.Vector;
      Work : S.Schema.Work_Item;
      Status : R.Operation_Result;
      Prior, Next : B.Snapshot;
      Current, Unavailable, Coverage, Repairable : B.Keys.Set;
      Rebase, Verify, Fix, Measure : B.Flags := [others => False];
      package AO renames Ada_Quality.Assessment_Operations;
      package Candidates renames Quality_Manager.Candidates;
      Integrated : array (B.Project) of Candidates.Evidence;
      Baselines, Policies : array (B.Project) of Unbounded_String;
      procedure Read_Proof (Id : B.Project; Project : Improve.Model.Project_Reference) is
         Subject : Candidates.Evidence renames Integrated (Id);
         Manifest : AO.Manifest_Digest;
      begin
         if Subject.Assessment_Run = 0 or else not AO.Parse_Manifest_Digest (T (Subject.Manifest_Digest), Manifest)
           or else Length (Subject.Candidate_Source) /= 16 or else Length (Baselines (Id)) /= 16
         then return; end if;
         declare
            Measured : constant Improve.Source.Candidates.Candidate_Selection :=
              Improve.Source.Candidates.Read (Quality, Project, Subject.Assessment_Run, T (Subject.Candidate_Id),
                                              Manifest, Settings.Maximum_Assessment_Bytes);
            Marker : constant String := " documentation-only-v1 " & T (Baselines (Id)) & " ";
         begin
            if Subject.Request_Digest /= AO.Image (Measured.Digest)
              or else Measured.Current.Baseline.Source_Id /= Subject.Candidate_Source
              or else Measured.Current.Baseline.Policy_Id /= Policies (Id)
            then return; end if;
            for Result of Measured.Current.Assessment.Results loop
               if Result.Indicator = AQ.TST_03 and then Result.Execution = AQ.Succeeded then
                  declare
                     Data : constant String := T (Result.Evidence);
                     Pos : constant Natural := Ada.Strings.Fixed.Index (Data, Marker);
                  begin
                     if Pos > 0 and then Pos + Marker'Length + 63 = Data'Last then
                        Next.Documentation (Id) :=
                          (T (Baselines (Id)), T (Subject.Candidate_Source), Data (Data'Last - 63 .. Data'Last));
                     end if;
                  end;
               end if;
            end loop;
         end;
      end Read_Proof;
      procedure Require_OK is
      begin
         Check (Status.Kind = R.Success, R.Message (Status));
      end Require_OK;
   begin
      if Ada.Directories.Exists (B.Path) then Prior := B.Load; end if;
      S.Open (DB, T (Config.Coordinator_Database), False, Status, Require_Existing => True);
      Require_OK;
      Check (S.Identity (DB) = "a6a3cc32-de5e-4dc7-ab31-0839379645c5", "wrong coordinator");
      S.List (DB, S.Work_Item_Record, Rows, 100_000, Status);
      Require_OK;
      Check (Natural (Rows.Length) < 100_000, "incomplete backlog scan");
      for Row of Rows loop
         if not Row.Terminal then
            S.Decoding.Decode_Work (Row, Work, Status);
            Require_OK;
            if Work.Project.Quality_Project_Id in B.Project then
               declare
                  Id : constant B.Project := Work.Project.Quality_Project_Id;
               begin
                  Check (Repair_Projects.Project_Number (T (Work.Project.Canonical_Path)) = Id, "wrong work project");
                  --  Historic portfolio proposals have no execution of their own.
                  --  The registered findings below determine which still need a fix.
                  if Work.State in M.Awaiting_Assessment | M.Verifying and then
                    (Work.Origin = M.Campaign or else (Id = 5 and then Work.Origin = M.Maintenance))
                  then
                     declare
                        Candidate : Candidates.Evidence;
                     begin
                        S.Decoding.Read_Work (DB, T (Row.Entity_Key), Work, Status);
                        Require_OK;
                        if Work.Origin = M.Campaign or else Work.Finding_Identities = Audit_Scope.Reference then
                           Verify (Id) := True;
                           Next.Active (Id) := True;
                           S.Read_Candidate (DB, T (Work.Work_Id), Candidate, Status);
                           if Status.Kind /= R.Not_Found then
                              Require_OK;
                              if Candidates.Validate (Candidate, Work.State).Kind = R.Success then
                                 Integrated (Id) := Candidate;
                                 Baselines (Id) := Work.Planned_Source_Fingerprint;
                                 Policies (Id) := Work.Effective_Policy_Digest;
                              end if;
                           end if;
                        end if;
                     end;
                  elsif Work.Origin = M.Campaign then
                     Next.Active (Id) := True;
                     --  Reconcile_Repair binds one source or documentation task.
                     --  Its sealed candidate has a separate measurement service.
                     case Work.State is
                        when M.Awaiting_Approval | M.Publishable | M.Published | M.Queued =>
                           Rebase (Id) := True;
                        when others => null;
                     end case;
                     Ada.Text_IO.Put_Line ("Campaign project" & Id'Image & " " & Work.State'Image);
                  elsif Work.Origin = M.Maintenance and then Id = 5
                    and then Work.State in M.Awaiting_Approval | M.Publishable | M.Queued
                  then
                     S.Decoding.Read_Work (DB, T (Row.Entity_Key), Work, Status);
                     Require_OK;
                     if Work.Finding_Identities = Audit_Scope.Reference
                       and then Improve.Programme_Audits.Pending (T (Work.Project.Canonical_Path))
                     then
                        Next.Audit := True;
                        Next.Active (Id) := True;
                        Rebase (Id) := True;
                        Ada.Text_IO.Put_Line ("Enrolled audit " & Work.State'Image);
                     end if;
                  end if;
               end;
            end if;
         end if;
      end loop;
      S.Close (DB, Status);
      Require_OK;
      Improve.Source.Open (Quality, T (Config.Quality_Database), Improve.Operations.Quality_Load_Limits (Settings),
                           Settings.Maximum_Quality_Database_Bytes, Report_Busy => True);
      Check (Improve.Source.Durable_Identity (Quality) = "1ecaec9d-6f6d-4322-908e-d5440cc4dda4", "wrong quality store");
      for Id in B.Project loop
         declare
            Project : constant Improve.Model.Project_Reference :=
              Improve.Source.Resolve_Project (Quality, Ada.Strings.Fixed.Trim (Id'Image, Ada.Strings.Both));
            Selected : constant Improve.Source.Selection :=
              Improve.Source.Select_Assessment (Quality, Project, 0, Settings.Maximum_Assessment_Bytes);
         begin
            Check (Project.Id = Id and then Repair_Projects.Project_Number (T (Project.Path)) = Id,
                   "wrong assessment project");
            Next.Latest (Id) := Selected.Baseline.Run_Id;
            Next.Assessed (Id) := T (Selected.Baseline.Source_Id);
            if Verify (Id) then Read_Proof (Id, Project); end if;
            Check (Next.Latest (Id) >= Prior.Latest (Id), "registered assessment went backwards");
            for Row of Selected.Assessment.Results loop
               if Row.Execution not in AQ.Succeeded | AQ.Not_Applicable
                 or else Row.Compliance = AQ.Unknown
               then
                  Unavailable.Include (Character'Val (48 + Id) & AQ.Image (Row.Indicator));
               end if;
            end loop;
            for Finding of Improve.Findings.Normalize
              (Selected, AQ.Low, True, Settings.Maximum_Assessment_Findings, Settings.Maximum_Normalized_Finding_Bytes)
            loop
               declare
                  Key : constant String := B.Key_Of
                    (Id, AQ.Image (Finding.Indicator),
                     (if Finding.Indicator_Level then T (Finding.Rule) else Improve.Model.Finding_Key (Finding)));
               begin
                  Current.Include (Key);
                  if Repair_Scope.Eligible (Finding) then Repairable.Include (Key); end if;
                  if Finding.Indicator = AQ.TST_03 then Coverage.Include (Key); end if;
               end;
            end loop;
         end;
      end loop;
      Improve.Source.Close (Quality);
      Next.Findings := B.Retain (Prior.Findings, Current, Unavailable, B.Pending_Work (Next));
      for Key of Next.Findings loop
         declare
            Id : constant B.Project := Character'Pos (Key (Key'First)) - 48;
         begin
            Next.Pending (Id) := True;
            if Repairable.Contains (Key) then Fix (Id) := True; end if;
            if Key (Key'First + 1 .. Key'First + 6) = "TST-03" then Measure (Id) := True; end if;
         end;
      end loop;
      Next.Coverage := not B.Pending_Work (Next) and then not Coverage.Is_Empty
        and then B.Keys.Is_Subset (Coverage, Next.Findings);
      Ada.Text_IO.Put_Line ("Backlog remaining" & Next.Findings.Length'Image &
                            " current findings" & Current.Length'Image & " active work " & B.Pending_Work (Next)'Image);
      for Id in B.Project loop
         Next.Required (Id) :=
           (if Verify (Id) then B.Full
            elsif Rebase (Id) then B.Source_Only
            elsif B.Pending_Work (Next) then B.Hold
            elsif Next.Findings.Is_Empty then B.Full
            elsif Fix (Id) then B.Source_Only
            elsif Measure (Id) then B.Full
            else B.Hold);
         Ada.Text_IO.Put_Line ("Project" & Id'Image & " assessment" & Next.Latest (Id)'Image
                               & " allowed " & B.May_Inspect (Next, Id)'Image
                               & " evidence=" & Next.Required (Id)'Image);
      end loop;
      if not Preview then Save (Next); end if;
   exception
      when others =>
         if S.Is_Open (DB) then S.Close (DB, Status); end if;
         Improve.Source.Close (Quality);
         raise;
   end Capture;
   Config : Quality_Manager.Config.Settings;
   Result : R.Operation_Result;
begin
   Check (C.Argument_Count = 2 and then C.Argument (1) in "--capture" | "--preview" | "--coverage",
          "expected backlog action and pinned configuration");
   Check (Hash (C.Argument (2)) = "b045182da9cccbd62c20af933d31d9a18f8732aa31433b62765eb5fd3849d91b",
          "wrong backlog deployment");
   Quality_Manager.Config.Load_Production (C.Argument (2), "local-observe", Config, Result);
   Check (Result.Kind = R.Success, R.Message (Result));
   Check (Hash (T (Config.Improve_Config)) = "8851b754f456588ed0af7f8bb96b34c44ad519f190bee7128aa4b5bd400d9ba4",
          "wrong planning policy");
   if C.Argument (1) = "--coverage" then
      if not B.Load.Coverage then
         Ada.Text_IO.Put_Line ("Coverage discovery deferred for outstanding work");
         C.Set_Exit_Status (75);
      end if;
   else
      Capture (Config, C.Argument (1) = "--preview");
   end if;
end QM_Backlog;
