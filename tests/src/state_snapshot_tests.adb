with Ada.Command_Line;
with Ada.Directories;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with AUnit;
with AUnit.Assertions; use AUnit.Assertions;
with AUnit.Reporter.Text;
with AUnit.Run;
with AUnit.Test_Caller;
with AUnit.Test_Fixtures;
with AUnit.Test_Suites;
with GNAT.SHA256;
with Hostkit;
with Hostkit.Process;
with Model_Runner.Errors;
with Model_Runner.Framework.Invocations;
with Model_Runner.Framework.Leases;
with Model_Runner.Framework.State_Snapshots;
with Model_Runner.Framework.Stores;
with Project_Tools.Files;
with Project_Tools.Test_Fixtures;

--  Synthetic native owner fixtures, never real model or production evidence.
procedure State_Snapshot_Tests is
   package Q renames Model_Runner.Framework.State_Snapshots;
   package S renames Model_Runner.Framework.Stores;
   package I renames Model_Runner.Framework.Invocations;
   package E renames Model_Runner.Errors;
   package T renames Project_Tools.Test_Fixtures;
   use type AUnit.Status;
   use type Ada.Directories.File_Kind;
   type Fixture is new AUnit.Test_Fixtures.Test_Fixture with null record;
   package Caller is new AUnit.Test_Caller (Fixture);

   function Probe (Root : String; Identity : String := "") return Integer is
      Args : Hostkit.String_Vectors.Vector;
      Result : Hostkit.Process.Process_Outcome;
   begin
      Args.Append (To_Unbounded_String (if Identity = "" then "--writer" else "--snapshot"));
      Args.Append (To_Unbounded_String (Root));
      if Identity /= "" then
         Args.Append (To_Unbounded_String (Identity));
      end if;
      Result := Hostkit.Process.Run_Captured
        (Ada.Directories.Full_Name (Ada.Command_Line.Command_Name), Args, Timeout_Ms => 10_000);
      Assert (Result.Started and then not Result.Timed_Out, "actual separate owner process must finish");
      return Result.Exit_Status;
   end Probe;

   procedure Create (Root : String; Identity : out Unbounded_String) is
      Store : S.Store;
      Status : E.Error_Info;
   begin
      S.Create (Store, Root, "snapshot-fixture", Status);
      Assert (E.Is_Ok (Status), "fixture native creation failed");
      Identity := To_Unbounded_String (S.Project_Id (Store));
      S.Close (Store);
   end Create;

   procedure Refuse (Root, Identity : String) is
      Rejected : Boolean := False;
   begin
      begin
         declare
            Guard : constant Q.Guard := Q.Hold (Root, Identity);
         begin
            Assert (Q.Ready (Guard), "returned guard must be ready");
         end;
      exception
         when Q.Refused => Rejected := True;
      end;
      Assert (Rejected, "unproven native quiescence admitted");
   end Refuse;

   function Digest (Root : String) return String is
      Context : GNAT.SHA256.Context := GNAT.SHA256.Initial_Context;
   begin
      for Path of Project_Tools.Files.List_Tree (Root & "/.model_runner", "*") loop
         if Ada.Directories.Kind (To_String (Path)) = Ada.Directories.Ordinary_File then
            GNAT.SHA256.Update (Context, To_String (Path));
            GNAT.SHA256.Update (Context, Project_Tools.Files.Read_Raw_File (To_String (Path)));
         end if;
      end loop;
      return GNAT.SHA256.Digest (Context);
   end Digest;

   procedure Check_Exclusion (Item : in out Fixture) is
      pragma Unreferenced (Item);
      Root : constant String := T.Fresh_Temp_Dir ("native-snapshot-exclusion");
      Identity : Unbounded_String;
      Store, Reader : S.Store;
      Report : S.Recovery_Report;
      Status : E.Error_Info;
   begin
      Assert (Positive'Image (Q.Contract_Version) = " 1", "supported native snapshot contract version");
      Create (Root, Identity);
      S.Open (Store, Root, Report, Status);
      Assert (E.Is_Ok (Status), "existing writer fixture failed");
      Assert (Probe (Root, To_String (Identity)) = 23, "existing writer must exclude separate snapshot guard");
      S.Close (Store);
      declare
         Before : constant String := Digest (Root);
         Guard : Q.Guard := Q.Hold (Root, To_String (Identity));
      begin
         Assert (Q.Ready (Guard) and then Q.Identity (Guard) = To_String (Identity)
                 and then Q.Schema_Version (Guard) = 1 and then Q.Location (Guard) = Ada.Directories.Full_Name (Root)
                 and then Q.Snapshot_Identity (Guard) /= "", "guard must bind authoritative native state");
         Assert (Probe (Root) = 23, "snapshot guard must exclude actual separate writer");
         S.Open_To_Read (Reader, Root, Status);
         Assert (E.Is_Ok (Status), "ordinary native inspection remains available");
         S.Close (Reader);
         Assert (Digest (Root) = Before, "holding snapshot changed native state bytes");
         Q.Release (Guard);
         Q.Release (Guard);
         Assert (not Q.Ready (Guard) and then Q.Identity (Guard) = "" and then Q.Location (Guard) = ""
                 and then Q.Schema_Version (Guard) = 0 and then Q.Generation (Guard) = 0
                 and then Q.Snapshot_Identity (Guard) = "", "released guard retained authoritative descriptors");
      end;
      Assert (Probe (Root) = 0, "explicit release must permit writer");
      declare
         Guard : constant Q.Guard := Q.Hold (Root, To_String (Identity));
      begin
         Assert (Q.Ready (Guard), "scope guard acquisition failed");
      end;
      Assert (Probe (Root) = 0, "scope finalization must permit writer");
      T.Cleanup (Root);
   end Check_Exclusion;

   procedure Check_Shared_Holds (Item : in out Fixture) is
      pragma Unreferenced (Item);
      Root : constant String := T.Fresh_Temp_Dir ("native-snapshot-shared");
      Identity : Unbounded_String;
   begin
      Create (Root, Identity);
      declare
         Before : constant String := Digest (Root);
         First : Q.Guard := Q.Hold (Root, To_String (Identity));
         Second : constant Q.Guard := Q.Hold (Root, To_String (Identity));
      begin
         Assert (Q.Ready (First) and then Q.Ready (Second)
                 and then Q.Generation (First) = Q.Generation (Second)
                 and then Q.Snapshot_Identity (First) = Q.Snapshot_Identity (Second),
                 "overlapping guards must describe the same native revision");
         Assert (Probe (Root, To_String (Identity)) = 0, "another process must be able to share the hold");
         Q.Release (First);
         Refuse (Root, "PROJECT-WRONG");
         Assert (Q.Ready (Second) and then Probe (Root) = 23,
                 "release or failed acquisition dropped another reader's writer exclusion");
         Assert (Digest (Root) = Before, "overlapping snapshot readers changed native state");
      end;
      Assert (Probe (Root) = 0, "last reader finalization must permit a writer");
      T.Cleanup (Root);
   end Check_Shared_Holds;

   procedure Check_Refusals (Item : in out Fixture) is
      pragma Unreferenced (Item);
      Root : constant String := T.Fresh_Temp_Dir ("native-snapshot-refusals");
      Identity : Unbounded_String;
   begin
      Refuse (Root & "/missing", "PROJECT-UNKNOWN");
      Assert (not Ada.Directories.Exists (Root & "/missing"), "missing snapshot acquisition created state");
      Create (Root, Identity);
      declare
         Before : constant String := Digest (Root);
      begin
         Refuse (Root, "");
         Refuse (Root, "PROJECT-WRONG");
         Assert (Digest (Root) = Before, "identity refusal changed state");
      end;
      declare
         Path : constant String := Root & "/.model_runner/format.rec";
         Original : constant String := Project_Tools.Files.Read_Raw_File (Path);
      begin
         T.Write_Text_File (Path, "unsupported native format" & ASCII.LF);
         declare
            Before : constant String := Digest (Root);
         begin
            Refuse (Root, To_String (Identity));
            Assert (Digest (Root) = Before, "schema refusal repaired state");
         end;
         T.Write_Text_File (Path, Original);
      end;
      T.Write_Text_File (Root & "/.model_runner/runtime/journal/unresolved", "unresolved transaction");
      declare
         Before : constant String := Digest (Root);
      begin
         Refuse (Root, To_String (Identity));
         Assert (Digest (Root) = Before, "snapshot acquisition recovered unresolved journal");
      end;
      T.Cleanup (Root);
   end Check_Refusals;

   procedure Check_Active_Invocation (Item : in out Fixture) is
      pragma Unreferenced (Item);
      Root : constant String := T.Fresh_Temp_Dir ("native-snapshot-active");
      Identity, Invocation, Initial_Snapshot : Unbounded_String;
      Initial_Generation : Natural;
      Store : S.Store;
      Change : S.Transaction;
      Report : S.Recovery_Report;
      Status : E.Error_Info;
   begin
      Create (Root, Identity);
      declare
         Guard : constant Q.Guard := Q.Hold (Root, To_String (Identity));
      begin
         Initial_Generation := Q.Generation (Guard);
         Initial_Snapshot := To_Unbounded_String (Q.Snapshot_Identity (Guard));
      end;
      S.Open (Store, Root, Report, Status);
      Assert (E.Is_Ok (Status), "invocation fixture open failed");
      I.Start (Store, Change, "AG-000001", "TASK-000001", "GEN-000001", "synthetic", "manifest", "tools",
               I.Work_Claim, Invocation, Status);
      Assert (E.Is_Ok (Status), "synthetic invocation start failed");
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "synthetic invocation commit failed");
      S.Close (Store);
      declare
         Before : constant String := Digest (Root);
      begin
         Refuse (Root, To_String (Identity));
         Assert (Digest (Root) = Before, "active invocation refusal changed native records");
      end;
      S.Open (Store, Root, Report, Status);
      Assert (E.Is_Ok (Status), "failed acquisition leaked process lock");
      I.Finish (Store, Change, To_String (Invocation), I.Cancelled, (others => <>), "", "synthetic cancellation",
                Status);
      Assert (E.Is_Ok (Status), "synthetic cancellation failed");
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "synthetic cancellation commit failed");
      S.Close (Store);
      declare
         Guard : constant Q.Guard := Q.Hold (Root, To_String (Identity));
      begin
         Assert (Q.Ready (Guard), "terminal native invocation must permit snapshot");
         Assert (Q.Identity (Guard) = To_String (Identity) and then Q.Generation (Guard) > Initial_Generation
                 and then Q.Snapshot_Identity (Guard) /= To_String (Initial_Snapshot),
                 "committed invocation events must advance the snapshot under the same owner");
      end;
      T.Cleanup (Root);
   end Check_Active_Invocation;

   procedure Check_External_State (Item : in out Fixture) is
      pragma Unreferenced (Item);
      Root : constant String := T.Fresh_Temp_Dir ("native-snapshot-external");
      Identity : Unbounded_String;
      Store : S.Store;
      Change : S.Transaction;
      Report : S.Recovery_Report;
      Status : E.Error_Info;
   begin
      Create (Root, Identity);
      for Name of Model_Runner.Framework.Name_Lists.Vector'
        (["integrating-WS-000001", "slots/process-1"])
      loop
         T.Write_Text_File (Root & "/.model_runner/runtime/" & Name, "unresolved external owner evidence");
         declare
            Before : constant String := Digest (Root);
         begin
            Refuse (Root, To_String (Identity));
            Assert (Digest (Root) = Before, "unresolved external evidence was repaired or removed");
         end;
         Ada.Directories.Delete_File (Root & "/.model_runner/runtime/" & Name);
      end loop;
      S.Open (Store, Root, Report, Status);
      Assert (E.Is_Ok (Status), "external refusal leaked process lock");
      Model_Runner.Framework.Leases.Acquire (Store, Change, "snapshot-fixture", "AG-000001", 60, Status);
      Assert (E.Is_Ok (Status), "synthetic execution lease acquisition failed");
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "synthetic execution lease commit failed");
      S.Close (Store);
      Refuse (Root, To_String (Identity));
      S.Open (Store, Root, Report, Status);
      Assert (E.Is_Ok (Status), "held lease refusal leaked process lock");
      Model_Runner.Framework.Leases.Release (Store, Change, "snapshot-fixture", "AG-000001", Status);
      Assert (E.Is_Ok (Status), "synthetic execution lease release failed");
      S.Commit (Store, Change, Status);
      Assert (E.Is_Ok (Status), "synthetic execution lease release commit failed");
      S.Close (Store);
      declare
         Guard : constant Q.Guard := Q.Hold (Root, To_String (Identity));
      begin
         Assert (Q.Ready (Guard), "reconciled external state did not permit a snapshot");
      end;
      T.Cleanup (Root);
   end Check_External_State;

   procedure Check_Missing_Evidence (Item : in out Fixture) is
      pragma Unreferenced (Item);
      package F renames Model_Runner.Framework;
      Root : constant String := T.Fresh_Temp_Dir ("native-snapshot-missing-evidence");
      Identity : Unbounded_String;
      Saved : constant String := Root & "/retained-area";
   begin
      Create (Root, Identity);
      for Where in F.Area loop
         declare
            Path : constant String := Root & "/.model_runner/" & F.Directory_Name (Where);
         begin
            Ada.Directories.Rename (Path, Saved);
            declare
               Before : constant String := Digest (Root);
            begin
               if F.Class_Of (Where) in F.Authored_State | F.Runtime_State | F.Historical_State then
                  Refuse (Root, To_String (Identity));
               else
                  declare
                     Guard : constant Q.Guard := Q.Hold (Root, To_String (Identity));
                  begin
                     Assert (Q.Ready (Guard), "optional derived or observational carrier became mandatory");
                  end;
               end if;
               Assert (not Ada.Directories.Exists (Path) and then Digest (Root) = Before,
                       "snapshot acquisition recreated or repaired a missing carrier");
            end;
            Ada.Directories.Rename (Saved, Path);
         end;
      end loop;
      Ada.Directories.Rename (Root & "/.model_runner/runtime/journal", Saved);
      declare
         Before : constant String := Digest (Root);
      begin
         Refuse (Root, To_String (Identity));
         Assert (Digest (Root) = Before, "missing journal evidence was recovered or repaired");
      end;
      Ada.Directories.Rename (Saved, Root & "/.model_runner/runtime/journal");
      Assert (Probe (Root) = 0, "missing evidence refusal leaked its process hold");
      T.Cleanup (Root);
   end Check_Missing_Evidence;

   function Suite return AUnit.Test_Suites.Access_Test_Suite is
      Result : constant AUnit.Test_Suites.Access_Test_Suite := new AUnit.Test_Suites.Test_Suite;
   begin
      Result.Add_Test (Caller.Create ("native writers excluded for guard lifetime", Check_Exclusion'Access));
      Result.Add_Test
        (Caller.Create ("native shared holds exclude writers until last release", Check_Shared_Holds'Access));
      Result.Add_Test (Caller.Create ("native refusal preserves missing and unresolved state", Check_Refusals'Access));
      Result.Add_Test
        (Caller.Create ("native active invocation refused until reconciled", Check_Active_Invocation'Access));
      Result.Add_Test
        (Caller.Create ("native external evidence requires reconciliation", Check_External_State'Access));
      Result.Add_Test
        (Caller.Create ("native missing mandatory evidence is refused without repair", Check_Missing_Evidence'Access));
      return Result;
   end Suite;
   function Run is new AUnit.Run.Test_Runner_With_Status (Suite);
   Reporter : AUnit.Reporter.Text.Text_Reporter;
   Outcome : AUnit.Status;
begin
   if Ada.Command_Line.Argument_Count >= 2 then
      declare
         Root : constant String := Ada.Command_Line.Argument (2);
      begin
         if Ada.Command_Line.Argument (1) = "--writer" then
            declare
               Store : S.Store;
               Report : S.Recovery_Report;
               Status : E.Error_Info;
            begin
               S.Open (Store, Root, Report, Status);
               Ada.Command_Line.Set_Exit_Status (if E.Is_Ok (Status) then 0 else 23);
            end;
         else
            begin
               declare
                  Guard : constant Q.Guard := Q.Hold (Root, Ada.Command_Line.Argument (3));
               begin
                  Ada.Command_Line.Set_Exit_Status (if Q.Ready (Guard) then 0 else 23);
               end;
            exception
               when Q.Refused => Ada.Command_Line.Set_Exit_Status (23);
            end;
         end if;
      end;
      return;
   end if;
   Outcome := Run (Reporter);
   if Outcome /= AUnit.Success then
      Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
   end if;
end State_Snapshot_Tests;
