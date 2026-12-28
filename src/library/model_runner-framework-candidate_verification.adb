with Ada.Containers;
with Ada.Strings.Fixed;

with GNAT.SHA256;

with Model_Runner.Framework.Configurations;
with Model_Runner.Framework.Records;
with Model_Runner.Framework.Repository;
with Model_Runner.Framework.Results;
with Model_Runner.Framework.Schemas;
with Model_Runner.Framework.Verification;
with Model_Runner.Framework.Workspaces;
with Model_Runner.Text;

package body Model_Runner.Framework.Candidate_Verification is
   use Ada.Strings.Unbounded;
   use type Ada.Containers.Count_Type;
   use type Verification.Applicability;
   use type Results.Result_Kind;

   package E renames Model_Runner.Errors;
   package R renames Records;
   function Q (Text : String) return String renames Model_Runner.Text.JSON_Quoted;

   Maximum_Checks : constant := 256;

   procedure Refuse (Detail : String; Status : out E.Error_Info) is
   begin
      Status := E.Make (E.Framework_Integrity_Failed);
      E.Add_Text (Status, "detail", Detail);
   end Refuse;

   function Field (Line : String; Position : Positive) return String is
      First : Positive := Line'First;
      Index : Positive := 1;
   begin
      for Last in Line'Range loop
         if Line (Last) = ASCII.HT then
            if Index = Position then
               return Line (First .. Last - 1);
            end if;
            First := Last + 1;
            Index := Index + 1;
         end if;
      end loop;
      return (if Index = Position then Line (First .. Line'Last) else "");
   end Field;

   function Number_Of (Index : Positive) return String is
      Image : constant String := Ada.Strings.Fixed.Trim (Index'Image, Ada.Strings.Both);
   begin
      return [1 .. 4 - Image'Length => '0'] & Image;
   end Number_Of;

   function Valid_Numbers (Row : String; Retries : Natural) return Boolean is
      Attempts : Positive;
      Seconds : Duration;
      Exit_Status : Integer;
   begin
      Attempts := Positive'Value (Field (Row, 9));
      Seconds := Duration'Value (Field (Row, 4));
      Exit_Status := Integer'Value (Field (Row, 3));
      return Seconds >= 0.0
        and then Long_Long_Integer (Attempts) <= Long_Long_Integer (Retries) + 1
        and then Ada.Strings.Fixed.Trim (Field (Row, 9), Ada.Strings.Both)
          = Ada.Strings.Fixed.Trim (Attempts'Image, Ada.Strings.Both)
        and then Field (Row, 5) in "passed" | "failed" | "timed out"
        and then (Field (Row, 5) /= "passed" or else Exit_Status = 0);
   exception
      when Constraint_Error =>
         return False;
   end Valid_Numbers;

   function Encoded (Value : Report) return String is (To_String (Value.JSON));

   function Identity (Value : Report) return String is
     (if Length (Value.JSON) = 0 then ""
      else GNAT.SHA256.Digest ("native-candidate-verification-v1" & ASCII.NUL & Encoded (Value)));

   procedure Inspect
     (Item : Stores.Store;
      Candidate : Candidates.Descriptor;
      Evidence : String;
      Value : out Report;
      Status : out E.Error_Info)
   is
      Execution : constant Candidates.Execution := Candidates.Execution_Of (Candidate);
      Current, Proof, Repeated : R.Item;
      Space : Workspaces.Workspace;
      Sealed : Candidates.Descriptor;
      Logs, Checked_Source : Unbounded_String;
      Required : Natural := 0;

      function Same_Current_Verification return Boolean is
        (R.Get (Current, "current_verification") = Evidence
         and then R.Get (Current, "generation") = To_String (Execution.Generation));

      procedure Read_Current is
      begin
         Stores.Read (Item, Tasks_Area, To_String (Execution.Task_Id) & ".state", Current, Status);
         if E.Is_Ok (Status) and then not Same_Current_Verification then
            Refuse ("candidate verification is not the exact current task generation's evidence", Status);
         end if;
      end Read_Current;

      function Matches_Execution return Boolean is
        (R.Schema_Id (Proof) = Schemas.Evidence_Schema and then R.Schema_Version (Proof) = 1
         and then R.Entity_Id (Proof) = Evidence and then R.Revision (Proof) > 0
         and then R.Get (Proof, "task") = To_String (Execution.Task_Id)
         and then R.Get (Proof, "generation") = To_String (Execution.Generation)
         and then R.Get (Proof, "workspace") = To_String (Space.Path));

      procedure Validate_Subject is
         Files : constant Repository.Graph := Repository.Scan
           (To_String (Space.Path), Repository.Roots_Of (Item));
      begin
         Candidates.Source_Digest (To_String (Space.Path), Checked_Source, Status);
         if E.Is_Error (Status) then
            return;
         end if;
         if not Matches_Execution
           or else R.Get (Proof, "workspace_revision") /= Repository.Graph_Fingerprint (Files)
           or else R.Get (Proof, "workspace_source_before_sha256") /= To_String (Checked_Source)
           or else R.Get (Proof, "workspace_source_sha256") /= To_String (Checked_Source)
           or else Repository.Unread_Count (Files) /= 0
           or else R.Get (Proof, "passed") /= "true" or else R.Get (Proof, "ended_at") = ""
           or else R.Get (Proof, "changed_during") /= "" or else R.Get (Proof, "state_changed") /= ""
           or else R.Get (Proof, "scope_files") /= ""
         then
            Refuse ("candidate verification does not bind complete, unchanged and passing workspace checks", Status);
            return;
         end if;
      end Validate_Subject;

      function Matches_Check (Check : Verification.Check; Row : String) return Boolean is
         Tabs : Natural := 0;
      begin
         for Character of Row loop
            if Character = ASCII.HT then
               Tabs := Tabs + 1;
            end if;
         end loop;
         return Tabs = 8 and then Field (Row, 1) = To_String (Check.Label)
           and then Field (Row, 2) = To_String (Check.Command)
           and then Field (Row, 6) = (if Check.Required then "required" else "optional")
           and then Field (Row, 8) = (if Check.Warning then "warning" else "error")
           and then Field (Row, 7) /= "" and then Valid_Numbers (Row, Check.Retries);
      end Matches_Check;

      procedure Validate_Check (Check : Verification.Check; Row, Full_Log : String) is
         Log : Results.Result;
      begin
         if not Matches_Check (Check, Row) then
            Refuse ("candidate verification check does not match its exact owner profile", Status);
            return;
         end if;
         if Check.Required and then not Check.Warning then
            Required := Required + 1;
            if (not Check.Keep_Whole and then Full_Log /= Field (Row, 7)) or else Field (Row, 5) /= "passed"
              or else Ada.Strings.Fixed.Trim (Field (Row, 3), Ada.Strings.Both) /= "0"
            then
               Refuse ("a required independent candidate check did not pass", Status);
               return;
            end if;
         end if;
         Results.Read (Item, Field (Row, 7), Log, Status);
         if E.Is_Error (Status) then
            return;
         elsif Log.Kind /= Results.Verification or else To_String (Log.Producer) /= "execution"
           or else Length (Log.Retired) /= 0
         then
            Refuse ("independent candidate check output is unavailable or has the wrong producer", Status);
            return;
         end if;
         Append (Logs, (if Length (Logs) = 0 then "" else ",")
                 & "{""id"":" & Q (To_String (Log.Id)) & ",""sha256"":"
                 & Q (GNAT.SHA256.Digest (To_String (Log.Provenance) & ASCII.NUL
                                         & To_String (Log.Payload))) & "}");
      end Validate_Check;

      function Matches_Profile
        (Profile, Definition : String; Checks : Verification.Check_List; Settings : R.Item) return Boolean
      is
        (Profile /= "" and then Definition /= "" and then Verification.Length (Checks) in 1 .. Maximum_Checks
         and then (Profile = Verification.Profile_Of (Item, To_String (Execution.Task_Id))
                   or else R.Get (Proof, "stands_for")
                     = Verification.Profile_Of (Item, To_String (Execution.Task_Id)))
         and then R.Get (Proof, "definition_fingerprint") = Fingerprint (Definition)
         and then R.Get (Proof, "checks_fingerprint") = Configurations.Verification_Fingerprint (Settings));

      procedure Validate_Proof is
         Settings : constant R.Item := Configurations.Required (Item);
         Profile : constant String := R.Get (Proof, "profile");
         Definition : constant String := R.Get (Settings, "profile." & Profile);
         Checks : constant Verification.Check_List := Verification.Parse_Profile (Definition);
         Applies : constant Verification.Applicability_Report := Verification.Applicable (Item, Evidence);
         Count : Natural := 0;
      begin
         Validate_Subject;
         if E.Is_Error (Status) then
            return;
         end if;
         if not Matches_Profile (Profile, Definition, Checks, Settings) then
            Refuse ("candidate verification has no complete applicable bounded task profile", Status);
            return;
         end if;
         --  Workspace_Only is the required scope here. Any other reason remains a refusal.
         --  Registered-source Is_Current and its callers keep their existing meaning.
         if Applies.Kind /= Verification.Workspace_Only or else Applies.Reasons.Length /= 1 then
            Refuse ("candidate verification is stale or does not exclusively describe workspace evidence", Status);
            return;
         end if;
         for Index in 1 .. R.Field_Count (Proof) loop
            declare
               Name : constant String := R.Field_Name (Proof, Index);
            begin
               if Name'Length >= 6 and then Name (Name'First .. Name'First + 5) = "check." then
                  Count := Count + 1;
               end if;
            end;
         end loop;
         if Count /= Verification.Length (Checks) then
            Refuse ("candidate verification is missing a check or retains unaccounted checks", Status);
            return;
         end if;
         for Index in 1 .. Verification.Length (Checks) loop
            Validate_Check (Verification.Element (Checks, Index), R.Get (Proof, "check." & Number_Of (Index)),
                            R.Get (Proof, "full_log." & Number_Of (Index)));
            if E.Is_Error (Status) then
               return;
            end if;
         end loop;
         if Required = 0 then
            Refuse ("candidate verification has no required independent check", Status);
         end if;
      end Validate_Proof;
   begin
      Value := (JSON => Null_Unbounded_String);
      Status := E.Success;
      if not Stores.Is_Open (Item) or else Stores.Is_Read_Only (Item) or else Evidence = "" then
         Refuse ("candidate verification requires an exclusive owner store and exact evidence identity", Status);
         return;
      end if;
      Candidates.Read (Item, Candidates.Identity (Candidate), Sealed, Status);
      if E.Is_Error (Status) then
         return;
      elsif Candidates.Encoded (Sealed) /= Candidates.Encoded (Candidate) then
         Refuse ("candidate verification descriptor differs from the native owner's sealed export", Status);
         return;
      end if;
      Candidates.Validate_Active (Item, Candidate, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Read_Current;
      if E.Is_Error (Status) then
         return;
      end if;
      Workspaces.Read (Item, To_String (Execution.Workspace_Id), Space, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Stores.Read (Item, Verification_Area, Evidence, Proof, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Validate_Proof;
      if E.Is_Error (Status) then
         return;
      end if;
      Candidates.Validate_Active (Item, Candidate, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Read_Current;
      if E.Is_Error (Status) then
         return;
      end if;
      Stores.Read (Item, Verification_Area, Evidence, Repeated, Status);
      if E.Is_Error (Status) then
         return;
      elsif R.Serialize (Repeated) /= R.Serialize (Proof) then
         Refuse ("native verification changed during candidate inspection", Status);
         return;
      end if;
      Value.JSON := To_Unbounded_String
        ("{""schema_version"":1,""contract"":""native-candidate-verification-v1"",""scope"":""workspace"","
         & """candidate_id"":" & Q (Candidates.Identity (Candidate))
         & ",""candidate_descriptor_sha256"":" & Q (GNAT.SHA256.Digest (Candidates.Encoded (Candidate)))
         & ",""project_id"":" & Q (To_String (Execution.Project_Id))
         & ",""task_id"":" & Q (To_String (Execution.Task_Id))
         & ",""generation"":" & Q (To_String (Execution.Generation))
         & ",""workspace_id"":" & Q (To_String (Execution.Workspace_Id))
         & ",""invocation_id"":" & Q (To_String (Execution.Invocation_Id))
         & ",""verification_id"":" & Q (Evidence)
         & ",""verification_sha256"":" & Q (GNAT.SHA256.Digest (R.Serialize (Proof)))
         & ",""profile"":" & Q (R.Get (Proof, "profile"))
         & ",""workspace_fingerprint"":" & Q (R.Get (Proof, "workspace_revision"))
         & ",""checked_source_sha256"":" & Q (To_String (Checked_Source))
         & ",""logs"": [" & To_String (Logs) & "]}");
   end Inspect;
end Model_Runner.Framework.Candidate_Verification;
