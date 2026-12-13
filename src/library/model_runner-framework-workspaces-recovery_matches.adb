separate (Model_Runner.Framework.Workspaces)
function Recovery_Matches
  (Value : Recovery_Context; Index : Positive; Path : String; Before : Boolean) return Boolean
is
   Name : constant String := Records.Get (Value.Originals, Recovery_Key (Index, "path"));
   Mode : constant String :=
     (if Before then Records.Get (Value.Originals, Recovery_Key (Index, "applied_mode"))
      elsif Records.Get (Value.Originals, Recovery_Key (Index, "present")) = "true"
      then Records.Get (Value.Originals, Recovery_Key (Index, "mode")) else "absent");
   Digest : Unbounded_String;
   Bytes, Executable, Bits : Natural;
   Known : Boolean;
   Status : E.Error_Info;
   Expected_SHA, Expected_Size : Unbounded_String;
begin
   if Mode = "absent" then
      return Hostkit.Fs.Entry_Is_Absent (Path);
   end if;
   if Before then
      declare
         Prefix : constant String := Value.Candidate_Index.Element (Name);
      begin
         Expected_SHA := To_Unbounded_String (Records.Get (Value.Candidate, Prefix & "sha256"));
         Expected_Size := To_Unbounded_String (Records.Get (Value.Candidate, Prefix & "size"));
      end;
   else
      Expected_SHA := To_Unbounded_String (Records.Get (Value.Originals, Recovery_Key (Index, "sha256")));
      Expected_Size := To_Unbounded_String (Records.Get (Value.Originals, Recovery_Key (Index, "size")));
   end if;
   Model_Runner.Framework.Candidates.File_Hash (Path, Digest, Bytes, Executable, Status);
   if E.Is_Error (Status) then
      return False;
   end if;
   Bits := Hostkit.Metadata.File_Permission_Bits (Path, Known);
   return Known and then Digest = Expected_SHA and then Image (Bytes) = To_String (Expected_Size)
     and then Image (Bits) = Mode;
exception
   when Constraint_Error | Dirs.Name_Error | Dirs.Use_Error =>
      return False;
end Recovery_Matches;
