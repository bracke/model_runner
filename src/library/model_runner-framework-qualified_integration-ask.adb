separate (Model_Runner.Framework.Qualified_Integration)
procedure Ask
  (Item : Stores.Store; Bound : R.Item; Candidate : Candidates.Descriptor;
   Payload : out Unbounded_String; Status : out E.Error_Info)
is
   use type Ada.Directories.File_Size;
   Config : R.Item;
   Request_JSON, Hash : Unbounded_String;
   Arguments : Name_Lists.Vector;
   Outcome : Execution.Outcome;
   Timeout : Positive := 30;

   function Within (Path, Root : String) return Boolean is
     (Path = Root or else
        (Path'Length > Root'Length and then Path (Path'First .. Path'First + Root'Length) = Root & "/"));
begin
   Payload := Null_Unbounded_String;
   Cfg.Read (Item, Config, Status);
   if E.Is_Error (Status) then
      return;
   end if;
   declare
      Project : constant String := R.Get (Bound, "project_directory");
      Program : constant String := R.Get (Config, "scalar.work.qualification_program");
      Database : constant String := R.Get (Config, "scalar.work.qualification_database");
      Home : constant String :=
        Hostkit.Fs.Join (Ada.Directories.Full_Name (Stores.Root (Item)), "runtime/qualified-integration");
      Directory : constant String := Hostkit.Fs.Join (Home, Digest (Bound));
      Request_Path : constant String := Hostkit.Fs.Join (Directory, "request.json");
      Output_Path : constant String := Hostkit.Fs.Join (Directory, "reply.json");
      Source : constant String := Candidates.Source_Root (Item, Candidate);
      Execution_Tree : constant String := R.Get (Bound, "workspace_directory");
      function Outside_Execution (Path : String) return Boolean is
        (not Within (Path, Project) and then not Within (Path, Source) and then not Within (Path, Execution_Tree));

      function Authority_Valid return Boolean is
        (Present (Program) and then Present (Database) and then Database (Database'First) = '/'
         and then SHA256 (R.Get (Bound, "verifier_sha256")) and then Present (R.Get (Bound, "issuer"))
         and then Outside_Execution (Program) and then Outside_Execution (Database)
         and then Safe_Absolute (Database) and then Ada.Directories.Exists (Database));

      procedure Check_Program (Detail : String) is
      begin
         Program_Digest (Program, Hash, Status);
         if E.Is_Ok (Status) and then To_String (Hash) /= R.Get (Bound, "verifier_sha256") then
            Refuse (Detail, Status);
         end if;
      end Check_Program;

      procedure Prepare_Exchange is
      begin
         if not Safe_Absolute (Directory) or else not Safe_Absolute (Request_Path)
           or else not Safe_Absolute (Output_Path)
           or else not Files.Make_Directory (Directory) or else not Hostkit.Fs.Make_Private (Home)
           or else not Hostkit.Fs.Make_Private (Directory)
         then
            Refuse ("independent authority exchange directory could not be kept private", Status);
            return;
         end if;
         Request_JSON := To_Unbounded_String
           ("{""schema_version"":1,""kind"":""qualified-integration-request-v1"",""request_sha256"":"
            & Model_Runner.Text.JSON_Quoted (Digest (Bound)) & ",""binding"":{");
         for I in 1 .. R.Field_Count (Bound) loop
            Append (Request_JSON, (if I = 1 then "" else ",")
                    & Model_Runner.Text.JSON_Quoted (R.Field_Name (Bound, I)) & ":"
                    & Model_Runner.Text.JSON_Quoted (R.Field_Value (Bound, I)));
         end loop;
         Append (Request_JSON, "}}");
         Files.Write_Whole (Request_Path, To_String (Request_JSON), Status);
         if E.Is_Error (Status) then
            return;
         elsif not Hostkit.Fs.Make_Private (Request_Path) then
            Refuse ("independent authority request could not be kept private", Status);
            return;
         end if;
      end Prepare_Exchange;

      procedure Invoke_Authority is
      begin
         Arguments.Append ("authorize-integration");
         Arguments.Append ("--database");
         Arguments.Append (Database);
         Arguments.Append ("--request");
         Arguments.Append (Request_Path);
         Arguments.Append ("--format");
         Arguments.Append ("json");
         --  No store transaction is open across this existing bounded direct-argv
         --  service. The pinned verifier must not recursively open this native store.
         Execution.Run_Harness (Project, Program, Arguments, Directory, Output_Path, Timeout, Outcome);
         if not Outcome.Started or else Outcome.Timed_Out or else Outcome.Cancelled
           or else Outcome.Exit_Status /= 0
         then
            Refuse ("independent integration authority did not return a successful bounded decision", Status);
            return;
         elsif not Ada.Directories.Exists (Output_Path) or else Ada.Directories.Size (Output_Path) > 16_384 then
            Refuse ("independent integration authority reply is missing or exceeds its contract bound", Status);
            return;
         end if;
         Files.Read_Text (Output_Path, Payload, Status);
         if E.Is_Error (Status) then
            return;
         end if;
      end Invoke_Authority;

   begin
      if not Authority_Valid then
         Refuse ("independent verifier and authority store must be pinned outside the governed project", Status);
         return;
      end if;
      Check_Program ("independent verifier bytes differ from the operator's pinned digest");
      if E.Is_Error (Status) then
         return;
      end if;
      if R.Get (Config, "scalar.work.qualification_timeout") /= "" then
         Timeout := Positive'Min (30, Positive'Value (R.Get (Config, "scalar.work.qualification_timeout")));
      end if;
      Prepare_Exchange;
      if E.Is_Error (Status) then
         return;
      end if;
      Invoke_Authority;
      if E.Is_Error (Status) then
         return;
      end if;
      Check_Program ("independent verifier changed during authorization");
   end;
exception
   when Constraint_Error | Ada.Directories.Name_Error | Ada.Directories.Use_Error =>
      Payload := Null_Unbounded_String;
      Refuse ("independent integration authority configuration or exchange is unavailable", Status);
end Ask;
