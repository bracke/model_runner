separate (Model_Runner.Framework.Candidates)
procedure Decode (Text : String; Value : out Descriptor; Status : out E.Error_Info) is
   Parsed, Binding, File_List : R.Item;
   Names : constant Name_Lists.Vector :=
     Name_Lists.Empty_Vector & "project" & "task" & "generation" & "workspace" & "invocation" & "agent"
     & "base" & "context" & "context_sha256" & "source_fingerprint" & "configuration_fingerprint" & "selection"
     & "invocation_sha256" & "answer_sha256";
   Count : Natural;

   function Valid_Header return Boolean is
     (R.Schema_Id (Parsed) = Schema and then R.Schema_Version (Parsed) = 1
      and then R.Entity_Id (Parsed) = "candidate" and then R.Revision (Parsed) = 1
      and then R.Get (Parsed, "selection") = Selection
      and then Is_SHA256 (R.Get (Parsed, "id"))
      and then Is_SHA256 (R.Get (Parsed, "binding_sha256"))
      and then Is_SHA256 (R.Get (Parsed, "context_sha256"))
      and then Is_SHA256 (R.Get (Parsed, "invocation_sha256"))
      and then Is_SHA256 (R.Get (Parsed, "answer_sha256")));

   procedure Copy_Entry (I : Positive) is
      Prefix : constant String := "file." & Image (I) & ".";
      Path : constant String := R.Get (Parsed, Prefix & "path");
      Bytes : constant Natural := Natural'Value (R.Get (Parsed, Prefix & "size"));
      Executable : constant Natural := Natural'Value (R.Get (Parsed, Prefix & "executable"));
      Fields : constant Name_Lists.Vector := Name_Lists.Empty_Vector & "path" & "size" & "sha256" & "executable";
   begin
      if not Safe_Path (Path) or else not Is_SHA256 (R.Get (Parsed, Prefix & "sha256"))
        or else Bytes > Max_File_Bytes or else R.Get (Parsed, Prefix & "size") /= Image (Bytes)
        or else Executable > 8#111#
        or else (Interfaces.Unsigned_64 (Executable) and not 8#111#) /= 0
        or else R.Get (Parsed, Prefix & "executable") /= Image (Executable)
        or else (I > 1 and then Path <= R.Get (Parsed, "file." & Image (I - 1) & ".path"))
      then
         Refuse ("candidate manifest has an unsafe, unsorted or malformed file entry", Status);
         return;
      end if;
      for Field of Fields loop
         R.Set (File_List, Prefix & Field, R.Get (Parsed, Prefix & Field));
      end loop;
   end Copy_Entry;
begin
   Value := (others => <>);
   if Text'Length > Max_Descriptor_Bytes then
      Refuse ("candidate descriptor exceeds its contract bound", Status);
      return;
   end if;
   R.Parse (Text, "candidate descriptor", Parsed, Status);
   if E.Is_Error (Status) then
      return;
   elsif not Valid_Header then
      Refuse ("unsupported or malformed candidate descriptor", Status);
      return;
   end if;
   Count := Natural'Value (R.Get (Parsed, "file_count"));
   if Count > Max_Files or else R.Get (Parsed, "file_count") /= Image (Count) then
      Refuse ("candidate file count is not canonical or bounded", Status);
      return;
   end if;
   Binding := R.Create ("model_runner.candidate-binding", 1, "execution", 1);
   File_List := R.Create ("model_runner.candidate-files", 1, "files", 1);
   for Name of Names loop
      if R.Get (Parsed, Name) = "" then
         Refuse ("candidate is missing a native binding: " & Name, Status);
         return;
      end if;
      R.Set (Binding, Name, R.Get (Parsed, Name));
   end loop;
   R.Set (File_List, "file_count", Image (Count));
   for I in 1 .. Count loop
      Copy_Entry (I);
      if E.Is_Error (Status) then
         return;
      end if;
   end loop;
   Value := With_Files (Binding, File_List);
   if Encoded (Value) /= Text then
      Value := (others => <>);
      Refuse ("candidate descriptor has unknown fields, noncanonical data or a mismatched SHA-256", Status);
   end if;
exception
   when Constraint_Error =>
      Value := (others => <>);
      Refuse ("candidate descriptor contains an invalid bounded integer", Status);
end Decode;
