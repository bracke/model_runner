separate (Tests.Framework_Cases.Qualified_Integration_Is_Enforced)
procedure Check_Preimage_Publication is
   Journal_Path : constant String := S.Root (Store) & "/runtime/integrating-" & To_String (Done.Workspace_Id);
   Saved_Journal : constant String := Read_Whole (Journal_Path);
   Header : constant String := "task" & ASCII.HT & To_String (Id) & LF;
   Backup : constant String := Journal_Path & ".before/src/changed.ads";
   Absent_Backup : constant String := Journal_Path & ".before/src/hello.adb";
   Before : constant String := State_Snapshot;
   Original, Rejected, Empty : Ip.Descriptor;
   Scratch : S.Transaction;
   Local : E.Error_Info;
   Closed : S.Store;

   procedure Check_Unchanged is
   begin
      Assert (State_Snapshot = Before
              and then Read_Whole (To_String (Project) & "/src/changed.ads") = Old_Changed
              and then Read_Whole (To_String (Project) & "/src/removed.ads") = Old_Removed
              and then Read_Whole (To_String (Project) & "/src/run.sh") = Old_Script
              and then not Dirs.Exists (To_String (Project) & "/src/hello.adb"),
              "preimage fault injection changed project source or committed native records before integration");
   end Check_Unchanged;

   procedure Capture_Valid is
   begin
      Scratch := S.No_Changes;
      Ip.Capture (Store, Scratch, Permit, Original, Local);
      Assert (E.Is_Ok (Local) and then Ip.Identity (Original)'Length = 64,
              "actual preimage publication could not resume from its own interrupted evidence: "
              & E.Text_Of (Local, "detail"));
      Check_Unchanged;
      --  Simulate a stop before the integration transaction commits, retaining its real physical publication.
      Scratch := S.No_Changes;
   end Capture_Valid;

   procedure Capture_Refused (Detail : String := "") is
   begin
      Scratch := S.No_Changes;
      Ip.Capture (Store, Scratch, Permit, Rejected, Local);
      Assert (E.Is_Error (Local) and then Ip.Encoded (Rejected) = ""
              and then (Detail = "" or else Ada.Strings.Fixed.Index (E.Text_Of (Local, "detail"), Detail) /= 0),
              "unsafe physical preimage evidence was accepted or leaked a partial descriptor: "
              & E.Text_Of (Local, "detail"));
      Check_Unchanged;
      Scratch := S.No_Changes;
   end Capture_Refused;

   procedure Reject_Journal (Text : String) is
   begin
      Put_File (Journal_Path, Text);
      Capture_Refused ("journal");
      Put_File (Journal_Path, Saved_Journal);
   exception
      when others =>
         Put_File (Journal_Path, Saved_Journal);
         raise;
   end Reject_Journal;
begin
   Assert (Saved_Journal'Length > Header'Length and then Saved_Journal (1 .. Header'Length) = Header,
           "preimage fault fixture has no actual native integration journal");
   Reject_Journal ("");
   Reject_Journal (Saved_Journal (1 .. Saved_Journal'Last - 1));
   Reject_Journal ("task" & ASCII.HT & "another-task" & LF
                   & Saved_Journal (Header'Length + 1 .. Saved_Journal'Last));
   Reject_Journal (Header & "../escape" & ASCII.HT & "absent" & LF);
   Reject_Journal (Header & "src/hello.adb" & ASCII.HT & "present" & LF);
   Reject_Journal (Header & "src/hello.adb" & ASCII.HT & "unknown" & LF);
   Reject_Journal (Header & "src/hello.adb" & ASCII.HT & "absent" & ASCII.HT & "extra" & LF);
   Reject_Journal (Header & "src/hello.adb" & ASCII.HT & "absent" & LF
                   & "src/hello.adb" & ASCII.HT & "absent" & LF);
   Dirs.Rename (Journal_Path, Journal_Path & ".held");
   Capture_Refused ("journal");
   Dirs.Rename (Journal_Path & ".held", Journal_Path);
   Put_File (Backup, "changed actual integration backup");
   Capture_Refused ("backups");
   Put_File (Backup, Old_Changed);
   Dirs.Rename (Backup, Backup & ".held");
   Capture_Refused;
   Assert (Hostkit.Fs.Create_Link (To_String (Project) & "/src/changed.ads", Backup),
           "cannot inject a linked original backup in the owned native fixture");
   Capture_Refused ("linked");
   Assert (Hostkit.Fs.Delete_Link (Backup), "cannot remove the fixture's linked backup");
   Dirs.Rename (Backup & ".held", Backup);
   Put_File (Absent_Backup, "unexpected backup for an original absence");
   Capture_Refused ("absence");
   Dirs.Delete_File (Absent_Backup);
   Capture_Valid;
   Assert (Ip.Source_Root (Closed, Original) = "" and then Ip.Source_Root (Store, Empty) = "",
           "closed store or empty descriptor exposed retained original paths");
   declare
      Root : constant String := Dirs.Containing_Directory (Ip.Source_Root (Store, Original));
      Home : constant String := Dirs.Containing_Directory (Root);
      Original_Path : constant String := Root & "/files/src/changed.ads";
      Encoded : constant String := Ip.Encoded (Original);
   begin
      Put_File (Original_Path, "changed actual unpublished originals");
      Capture_Refused;
      Put_File (Original_Path, Old_Changed);
      Capture_Valid;
      Assert (Ip.Encoded (Original) = Encoded, "publication retry changed its exact native descriptor");
      Dirs.Rename (Root, Root & ".held");
      Assert (Hostkit.Fs.Create_Link (Root & ".held", Root), "cannot inject linked preimage publication");
      Capture_Refused ("unsafe");
      Assert (Hostkit.Fs.Delete_Link (Root), "cannot remove the fixture's publication link");
      Dirs.Rename (Root & ".held", Root);
      Dirs.Rename (Root, Root & ".pending");
      Put_File (Root & ".pending-request", "another request owns these pending originals");
      Capture_Refused ("another request");
      Assert (Read_Whole (Root & ".pending/files/src/changed.ads") = Old_Changed
              and then not Dirs.Exists (Root), "foreign pending ownership caused deletion or publication");
      Put_File (Root & ".pending-request", QI.Authorized_Request (Permit));
      Capture_Valid;
      Assert (Ip.Encoded (Original) = Encoded and then not Dirs.Exists (Root & ".pending"),
              "owned pending publication did not resume with exact actual original bytes");
      Dirs.Rename (Home, Home & ".held");
      Put_File (Home, "owned fixture blocks publication storage");
      Capture_Refused;
      Dirs.Delete_File (Home);
      Dirs.Rename (Home & ".held", Home);
      Capture_Valid;
      Assert (Ip.Encoded (Original) = Encoded, "restored physical publication changed original evidence");
   end;
   Ip.Read (Store, To_String (Claim.Integration_Operation), Rejected, Local);
   Assert (E.Is_Error (Local) and then Ip.Encoded (Rejected) = "",
           "an uncommitted preimage transaction manufactured native integration evidence");
   --  Preserve the existing pre-write substitution test; the real integration commits only on its later retry.
   Mutate_Workspace;
end Check_Preimage_Publication;
