separate (Tests.Framework_Cases.Qualified_Integration_Is_Enforced)
procedure Check_Preimages is
   Original, Refused : Ip.Descriptor;
   Metadata : R.Item;
   Saved : Unbounded_String;
   Known : Boolean;
   Historical : Unbounded_String;

   procedure Recheck is
   begin
      Ip.Read (Store, To_String (Claim.Integration_Operation), Original, Status);
      Assert (E.Is_Ok (Status) and then Ip.Encoded (Original) = To_String (Saved),
              "qualified original-byte evidence cannot be read consistently: " & E.Text_Of (Status, "detail"));
   end Recheck;

   procedure Expect_Corrupt is
   begin
      Ip.Read (Store, To_String (Claim.Integration_Operation), Refused, Status);
      Assert (E.Is_Error (Status) and then Ip.Encoded (Refused) = "",
              "changed original-byte evidence produced a partial trusted recovery descriptor");
   end Expect_Corrupt;
begin
   Assert (Cn.Safe_Path ("src/changed.ads") and then not Cn.Safe_Path ("../outside.ads")
           and then not Cn.Safe_Path ("/absolute.ads") and then not Cn.Safe_Path ("src/../outside.ads"),
           "native preimage paths accepted a root escape or refused an ordinary retained source entry");
   S.Open_To_Read (Store, To_String (Project), Status);
   Assert (E.Is_Ok (Status), "qualified originals cannot be inspected without writer authority");
   QI.Read_Authorization (Store, To_String (Claim.Integration_Operation), Historical, Status);
   Assert (E.Is_Ok (Status) and then To_String (Historical) = QI.Authorized_Request (Permit),
           "read-only history did not resolve the actual exact original native authorization");
   QI.Read_Authorization (Store, "missing-integration", Historical, Status);
   Assert (E.Is_Error (Status) and then Length (Historical) = 0,
           "missing original authorization leaked a historical request");
   Cn.Validate_Integrated (Store, Candidate, Status);
   Assert (E.Is_Ok (Status), "complete integrated source does not match its sealed SHA-256 candidate inventory");
   Ip.Read (Store, To_String (Claim.Integration_Operation), Original, Status);
   Assert (E.Is_Ok (Status) and then Ip.Identity (Original)'Length = 64,
           "qualified integration did not retain original files before settling its temporary journal: "
           & E.Text_Of (Status, "detail"));
   Saved := To_Unbounded_String (Ip.Encoded (Original));
   R.Parse (To_String (Saved), "public original-byte descriptor", Metadata, Status);
   Assert (E.Is_Ok (Status) and then R.Get (Metadata, "file_count") = "4",
           "qualified preimage omitted part of the complete applied file inventory");
   Assert (R.Get (Metadata, "file.1.path") = "src/changed.ads"
           and then R.Get (Metadata, "file.1.sha256") = GNAT.SHA256.Digest (Old_Changed)
           and then R.Get (Metadata, "file.2.path") = "src/hello.adb"
           and then R.Get (Metadata, "file.2.present") = "false"
           and then R.Get (Metadata, "file.3.path") = "src/removed.ads"
           and then R.Get (Metadata, "file.3.sha256") = GNAT.SHA256.Digest (Old_Removed)
           and then R.Get (Metadata, "file.4.path") = "src/run.dat"
           and then R.Get (Metadata, "file.4.sha256") = GNAT.SHA256.Digest (Old_Data)
           and then (R.Get (Metadata, "file.4.mode") = "488" or else not Hostkit.Metadata.Mode_Bits_Are_Native)
           and then (R.Get (Metadata, "file.4.applied_mode") = "448"
                     or else not Hostkit.Metadata.Mode_Bits_Are_Native)
           and then R.Get (Metadata, "file.3.applied_mode") = "absent",
           "original bytes, removals, additions or exact executable permissions were not retained");
   declare
      Root : constant String := Ip.Source_Root (Store, Original);
      Path : constant String := Root & "/src/changed.ads";
      Mode : constant Natural := Hostkit.Metadata.File_Permission_Bits (Path, Known);
   begin
      Assert (Root /= "" and then Known and then Read_Whole (Path) = Old_Changed,
              "validated native preimage has no exact readable original source");
      Put_File (Path, "corrupt original bytes");
      Expect_Corrupt;
      Put_File (Path, Old_Changed);
      Recheck;
      Assert (Hostkit.Metadata.Set_Permissions (Path, 8#604#), "cannot vary retained original permissions");
      Expect_Corrupt;
      Assert (Hostkit.Metadata.Set_Permissions (Path, Mode), "cannot restore retained original permissions");
      Recheck;
      Put_File (Root & "/src/hello.adb", "forged original for a candidate addition");
      Expect_Corrupt;
      Dirs.Delete_File (Root & "/src/hello.adb");
      Recheck;
   end;
   Assert (Read_Whole (To_String (Project) & "/src/hello.adb") /= ""
           and then not Dirs.Exists (To_String (Project) & "/src/removed.ads")
           and then Read_Whole (To_String (Project) & "/src/run.dat") = "modified mode fixture" & LF,
           "reading or corrupting private recovery evidence changed the integrated project");
   Put_File (To_String (Project) & "/src/shared.ads", "a later unrelated developer edit");
   Cn.Validate_Integrated (Store, Candidate, Status);
   Assert (E.Is_Error (Status), "integrated source check omitted an unrelated developer change");
   Put_File (To_String (Project) & "/src/shared.ads", "package Shared is end Shared;" & LF);
   Cn.Validate_Integrated (Store, Candidate, Status);
   Assert (E.Is_Ok (Status), "exact integrated source did not revalidate after the test restored its own fixture");
   S.Close (Store);
end Check_Preimages;
