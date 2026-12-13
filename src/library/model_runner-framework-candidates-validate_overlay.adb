separate (Model_Runner.Framework.Candidates)
procedure Validate_Overlay
  (Item : S.Store; Value : Descriptor; Root : String; Paths : Name_Lists.Vector; Status : out E.Error_Info)
is
   Retained : Descriptor;
   Actual : R.Item;
   Expected : Configurations.Value_Maps.Map;
   Previous : Unbounded_String;

   function Facts (Data : R.Item; Prefix : String) return String
   is (R.Get (Data, Prefix & "sha256") & ":" & R.Get (Data, Prefix & "size") & ":"
       & R.Get (Data, Prefix & "executable"));

   procedure Apply_Path (Path : String) is
      Full : constant String := Hostkit.Fs.Join (Root, Path);
      Digest : Unbounded_String;
      Bytes, Executable : Natural;
   begin
      if not Safe_Path (Path) or else not Safe_Root (Full) or else Path <= To_String (Previous) then
         Refuse ("restoration overlay contains an unsafe, linked, duplicate or unsorted path", Status);
         return;
      end if;
      Previous := To_Unbounded_String (Path);
      if D.Exists (Full) then
         File_Hash (Full, Digest, Bytes, Executable, Status);
         if E.Is_Ok (Status) then
            Expected.Include (Path, To_String (Digest) & ":" & Image (Bytes) & ":" & Image (Executable));
         end if;
      else
         Expected.Exclude (Path);
      end if;
   end Apply_Path;

   procedure Compare_Actual is
   begin
      Inventory (D.Full_Name (D.Containing_Directory (S.Root (Item))), Actual, Status);
      if E.Is_Error (Status) then
         return;
      elsif R.Get (Actual, "file_count") /= Image (Natural (Expected.Length)) then
         Refuse ("current project inventory differs from the exact restoration progress", Status);
         return;
      end if;
      for Index in 1 .. Natural (Expected.Length) loop
         declare
            Prefix : constant String := "file." & Image (Index) & ".";
            Path : constant String := R.Get (Actual, Prefix & "path");
         begin
            if not Expected.Contains (Path) or else Expected.Element (Path) /= Facts (Actual, Prefix) then
               Refuse ("current project bytes or executable modes differ from the exact restoration progress", Status);
               return;
            end if;
         end;
      end loop;
   end Compare_Actual;
begin
   Read (Item, Identity (Value), Retained, Status);
   if E.Is_Error (Status) then
      return;
   elsif Encoded (Retained) /= Encoded (Value) or else Paths.Length > Max_Files
     or else not Safe_Root (Root) or else not D.Exists (Root) or else D.Kind (Root) /= D.Directory
   then
      Refuse ("restoration overlay requires exact retained candidate and bounded safe original evidence", Status);
      return;
   end if;
   for Index in 1 .. Natural'Value (R.Get (Retained.Record_Value, "file_count")) loop
      declare
         Prefix : constant String := "file." & Image (Index) & ".";
      begin
         Expected.Insert (R.Get (Retained.Record_Value, Prefix & "path"), Facts (Retained.Record_Value, Prefix));
      end;
   end loop;
   for Path of Paths loop
      Apply_Path (Path);
      if E.Is_Error (Status) then
         return;
      end if;
   end loop;
   Compare_Actual;
exception
   when Constraint_Error | D.Name_Error | D.Use_Error =>
      Refuse ("restoration overlay evidence is unavailable or incompatible", Status);
end Validate_Overlay;
