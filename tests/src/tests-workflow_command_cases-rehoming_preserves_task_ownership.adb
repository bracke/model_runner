separate (Tests.Workflow_Command_Cases)
procedure Rehoming_Preserves_Task_Ownership
  (T : in out AUnit.Test_Cases.Test_Case'Class)
is
   pragma Unreferenced (T);
   use type F.Area;
   Root : constant String := Fresh ("component-task-ownership");
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;

   function Definition (Id : String) return R.Item is
      Value : R.Item;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open rehoming task definition");
      Tk.Definition (Store, Id, Value, Status);
      Check (Status, "read rehoming task definition");
      S.Close (Store);
      return Value;
   end Definition;

   function Snapshot return String is
      Text : Unbounded_String;
      Value : R.Item;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open rehoming authority snapshot");
      for Area in F.Area loop
         if Area not in F.Indexes_Area | F.Derivations_Area | F.Observations_Area then
            for Name of S.Names (Store, Area) loop
               --  Opening a command catches rebuildable event consumers up with
               --  earlier work; their cursor is not authored task authority.
               if Area /= F.Runtime_Area or else Ada.Strings.Fixed.Index (Name, "consumed.") /= Name'First then
                  S.Read (Store, Area, Name, Value, Status);
                  Check (Status, "read rehoming authority record");
                  Append (Text, F.Area'Image (Area) & LF & Name & LF & R.Serialize (Value) & LF);
               end if;
            end loop;
         end if;
      end loop;
      S.Close (Store);
      return To_String (Text);
   end Snapshot;

   procedure Unchanged (Line : String; Refusal : Boolean := False) is
      Before : constant String := Snapshot;
   begin
      Say (Root, Line, (if Refusal then "MR-" else ""));
      declare
         After : constant String := Snapshot;
      begin
         if After /= Before then
            Put (Root & "-snapshot-before.txt", Before);
            Put (Root & "-snapshot-after.txt", After);
         end if;
         Assert (After = Before, "rehoming refusal or no-op changed persistent state: " & Line);
      end;
   end Unchanged;

   procedure New_Task (Title : String; Id : Positive; Accepted : Boolean := False) is
      Name : constant String := "TASK-CORE-00" & Character'Val (Character'Pos ('0') + Id);
   begin
      Say (Root, "/task new " & Title & " kind=analysis component=core", Name);
      if Accepted then
         Say (Root, "/task accept " & Name);
      end if;
   end New_Task;
begin
   D.Create_Path (Root & "/review");
   D.Create_Path (Root & "/third");
   Say (Root, "/reconfigure add set.components review confirm=yes");
   Say (Root, "/reconfigure add set.components third confirm=yes");
   Say (Root, "/reconfigure map.component.review=roots=review/ confirm=yes");
   Say (Root, "/reconfigure map.component.third=roots=third/ confirm=yes");
   S.Open (Store, Root, Recovery, Status);
   Check (Status, "open configured rehoming components");
   Assert (Tk.Components (Store).Contains ("review") and then Tk.Components (Store).Contains ("third"),
           "confirmed fixture configuration did not register the destination components");
   S.Close (Store);
   New_Task ("Unapproved movable review", 1);
   New_Task ("Approved movable review", 2, Accepted => True);
   New_Task ("Explicitly declined review", 3);
   Say (Root, "/task reject TASK-CORE-003 reason=Declined by owner");
   New_Task ("Requirement belongs here", 4, Accepted => True);
   New_Task ("Requirement belongs elsewhere", 5, Accepted => True);
   Say (Root, "/req new First ownership text=Core ownership criteria=Reviewed", "REQ-001");
   Say (Root, "/req new Second ownership text=Third ownership criteria=Reviewed", "REQ-002");
   Say (Root, "/task link TASK-CORE-004 REQ-001");
   Say (Root, "/task link TASK-CORE-005 REQ-002");
   Say (Root, "/req accept REQ-001");
   Say (Root, "/req accept REQ-002");
   Say (Root, "/req link REQ-001 component core");
   Say (Root, "/req link REQ-002 component third");
   Say (Root, "/task new Checked work waiting for integration kind=implementation component=core", "TASK-CORE-006");
   Say (Root, "/task accept TASK-CORE-006");
   Say (Root, "/work TASK-CORE-006");
   Assert (Calls = 1 and then Task_State (Root, "TASK-CORE-006") = "verification",
           "rehoming fixture has no active checked workspace");
   Assert (Read (Root & "/src/hello.adb") = Before_Body,
           "the waiting workspace changed the project before rehoming");
   Unchanged ("/task rehome core core");
   Unchanged ("/task rehome core missing", Refusal => True);
   Unchanged ("/task rehome core review unexpected", Refusal => True);
   declare
      Kept : F.Name_Lists.Vector;
      Before_First : constant R.Item := Definition ("TASK-CORE-001");
      Before_Second : constant R.Item := Definition ("TASK-CORE-002");
      Evidence : Unbounded_String;
      Value, Before_Counters : R.Item;

      procedure Normalize_Journal_Counters (Item : in out R.Item) is
      begin
         --  A successful batch allocates its journal entries and transaction;
         --  all other identity allocators and project fields remain exact.
         R.Remove (Item, "next.EVT");
         R.Remove (Item, "next.TXN");
         R.Set_Revision (Item, 0);
      end Normalize_Journal_Counters;
   begin
      for Id of F.Name_Lists.Vector'(["TASK-CORE-003", "TASK-CORE-004", "TASK-CORE-005", "TASK-CORE-006"]) loop
         Kept.Append (R.Serialize (Definition (Id)));
      end loop;
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open rehoming evidence");
      for Area in F.Area loop
         if Area in F.Project_Area | F.Config_Area | F.Specs_Area | F.Requirements_Area | F.Decisions_Area
                    | F.Results_Area | F.Verification_Area | F.Invocations_Area | F.Workspaces_Area
         then
            for Name of S.Names (Store, Area) loop
               S.Read (Store, Area, Name, Value, Status);
               Check (Status, "read pre-rehoming evidence");
               if Area = F.Project_Area and then Name = "counters" then
                  Before_Counters := Value;
                  Normalize_Journal_Counters (Value);
               end if;
               Append (Evidence, F.Area'Image (Area) & LF & Name & LF & R.Serialize (Value) & LF);
            end loop;
         end if;
      end loop;
      S.Close (Store);
      Say (Root, "/task rehome core review", "TASK-CORE-001");
      Assert (R.Get (Definition ("TASK-CORE-001"), "component") = "review"
              and then R.Get (Definition ("TASK-CORE-002"), "component") = "review",
              "the batch failed to move both eligible tasks");
      Assert (Task_State (Root, "TASK-CORE-001") = "candidate" and then Task_State (Root, "TASK-CORE-002") = "accepted"
              and then R.Get (Definition ("TASK-CORE-001"), "title") = R.Get (Before_First, "title")
              and then R.Get (Definition ("TASK-CORE-002"), "title") = R.Get (Before_Second, "title"),
              "rehoming changed a task's approval or authored title");
      for Id in 3 .. 6 loop
         Assert (R.Serialize (Definition ("TASK-CORE-00" & Character'Val (Character'Pos ('0') + Id))) = Kept (Id - 2),
                 "rehoming rewrote ended, requirement-owned or active work");
      end loop;
      declare
         After_Evidence : Unbounded_String;
      begin
         S.Open (Store, Root, Recovery, Status);
         Check (Status, "reopen rehoming evidence");
         for Area in F.Area loop
            if Area in F.Project_Area | F.Config_Area | F.Specs_Area | F.Requirements_Area | F.Decisions_Area
                       | F.Results_Area | F.Verification_Area | F.Invocations_Area | F.Workspaces_Area
            then
               for Name of S.Names (Store, Area) loop
                  S.Read (Store, Area, Name, Value, Status);
                  Check (Status, "read post-rehoming evidence");
                  if Area = F.Project_Area and then Name = "counters" then
                     Assert (Natural'Value (R.Get (Value, "next.EVT"))
                               = Natural'Value (R.Get (Before_Counters, "next.EVT")) + 2
                             and then Natural'Value (R.Get (Value, "next.TXN"))
                               = Natural'Value (R.Get (Before_Counters, "next.TXN")) + 1,
                             "the two-task batch did not journal both revisions in one transaction");
                     Normalize_Journal_Counters (Value);
                  end if;
                  Append (After_Evidence, F.Area'Image (Area) & LF & Name & LF & R.Serialize (Value) & LF);
               end loop;
            end if;
         end loop;
         S.Close (Store);
         if After_Evidence /= Evidence then
            Put (Root & "-evidence-before.txt", To_String (Evidence));
            Put (Root & "-evidence-after.txt", To_String (After_Evidence));
         end if;
         Assert (After_Evidence = Evidence, "rehoming rewrote configuration, intent, workspace or evidence records");
      end;
   end;
   Unchanged ("/task rehome review review");
   Unchanged ("/task rehome core review", Refusal => True);
   Unchanged ("/task rehome review missing", Refusal => True);
   Assert (Calls = 1 and then Read (Root & "/src/hello.adb") = Before_Body,
           "rehoming ran more work or installed waiting changes");
exception
   when others => S.Close (Store); raise;
end Rehoming_Preserves_Task_Ownership;
