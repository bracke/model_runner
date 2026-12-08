separate (Tests.Framework_Cases)
procedure Kept_Commands_Preserve_Files (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Ws renames Model_Runner.Framework.Workspaces;
   Store : S.Store;
   Change : S.Transaction;
   Status : E.Error_Info;
   Recovery : S.Recovery_Report;
   Root, Task_Id, First_Copy, Second_Copy, Before_Restore_Copy : Unbounded_String;
   First_Space, Second_Space : Ws.Workspace;

   procedure Must (What : String) is
   begin
      Assert (E.Is_Ok (Status), What & ": " & Code_Of (Status));
   end Must;

   procedure Commit is
   begin
      Must ("prepare kept-copy fixture");
      S.Commit (Store, Change, Status);
      Must ("commit kept-copy fixture");
   end Commit;

   procedure Open is
   begin
      S.Open (Store, To_String (Root), Recovery, Status);
      Must ("reopen kept-copy fixture");
   end Open;

   function Issue (Line : String; Refused : Boolean := False) return String is
      Said : constant String := Command_Output (To_String (Root), [Line]);
   begin
      Assert (Ada.Strings.Fixed.Index (Said, "MR-INTERNAL-") = 0,
              "kept command raised an internal diagnostic: " & Line & LF & Said);
      Assert ((Ada.Strings.Fixed.Index (Said, "MR-") > 0) = Refused,
              "kept command had the wrong outcome: " & Line & LF & Said);
      return Said;
   end Issue;

   procedure Says (Line, Expected : String; Refused : Boolean := False) is
      Said : constant String := Issue (Line, Refused);
   begin
      Assert (Ada.Strings.Fixed.Index (Said, Expected) > 0,
              "kept command omitted its subject: " & Line & LF & Said);
   end Says;

   procedure Source_Is (Expected : String) is
   begin
      Assert (Read_Whole (To_String (Root) & "/src/original.txt") = Expected,
              "a kept command changed the registered source unexpectedly");
   end Source_Is;

   procedure Copy_Exists (Name : String; Expected : Boolean) is
   begin
      Open;
      Assert (Ws.Kept_Copies (Store).Contains (Name) = Expected,
              "kept-copy inventory disagrees for " & Name);
      S.Close (Store);
   end Copy_Exists;

   procedure Make_Copy (Place : out Ws.Workspace; Name : out Unbounded_String; Generation, Value : String) is
   begin
      Open;
      Ws.Create (Store, Change, To_String (Task_Id), "AG-KEPT", Generation, False, Place, Status);
      Commit;
      Put_File (To_String (Place.Path) & "/src/original.txt", Value);
      Put_File (To_String (Place.Path) & "/src/added.txt", "new source" & LF);
      Name := To_Unbounded_String (Dirs.Simple_Name (Ws.Kept_Copy (Store, To_String (Place.Id))));
      Ws.Abandon (Store, Change, To_String (Place.Id), Status);
      Commit;
      Assert (Ws.Kept_Files (Store, To_String (Name)).Contains ("src/original.txt")
              and then Ws.Kept_Files (Store, To_String (Name)).Contains ("src/added.txt"),
              "abandon failed to retain both changed and added files");
      S.Close (Store);
      Source_Is ("registered source" & LF);
   end Make_Copy;
begin
   Task_Project
     (Store, "kept-command-files",
      "set components = parser" & LF
      & "map component.parser = roots=src/" & LF);
   Root := To_Unbounded_String (Fresh_Root (Store));
   Dirs.Create_Path (To_String (Root) & "/src");
   Put_File (To_String (Root) & "/src/original.txt", "registered source" & LF);
   Tk.Create (Store, Change, Fields ("Kept work", "implementation", "component", "parser"),
              "user", "", Task_Id, Status);
   Commit;
   Tk.Move (Store, Change, To_String (Task_Id), "accepted", "admitted", Status => Status);
   Commit;
   S.Close (Store);

   --  One copy can be addressed by its complete name, task identity, or
   --  short task number. A diff must never restore it as a side effect.
   Make_Copy (First_Space, First_Copy, "1", "first candidate" & LF);
   Says ("/task kept", To_String (First_Copy));
   Says ("/task kept list", "src/original.txt");
   Says ("/task kept diff " & To_String (First_Copy), "first candidate");
   Says ("/task kept diff " & To_String (Task_Id), "src/added.txt");
   Says ("/task kept diff 1", "first candidate");
   Says ("/task kept diff task-001", "src/original.txt");
   declare
      Before : constant String := Issue ("/task kept list");
      Again : constant String := Issue ("/task kept list");
   begin
      Assert (Before = Again, "replaying a kept-copy inventory changed its presentation");
   end;
   Says ("/task kept erase " & To_String (First_Copy), "/task kept", Refused => True);
   Source_Is ("registered source" & LF);
   Copy_Exists (To_String (First_Copy), True);
   Source_Is ("registered source" & LF);
   Assert (not Dirs.Exists (To_String (Root) & "/src/added.txt"),
           "showing a kept diff created the added file");
   Copy_Exists (To_String (First_Copy), True);

   for Action of Model_Runner.Framework.Name_Lists.Vector'
     (["diff", "restore", "drop"])
   loop
      Says ("/task kept " & Action, "which copy", Refused => True);
      Says ("/task kept " & Action & " missing-copy", "missing-copy", Refused => True);
      Source_Is ("registered source" & LF);
      Copy_Exists (To_String (First_Copy), True);
   end loop;

   --  Two generations of one task require an explicit choice for restore
   --  and diff. They may not silently pick the most recently listed one.
   Make_Copy (Second_Space, Second_Copy, "2", "second candidate" & LF);
   Assert (First_Copy /= Second_Copy, "two workspaces shared a kept-copy identity");
   Says ("/task kept list", To_String (First_Copy));
   Says ("/task kept list", To_String (Second_Copy));
   Says ("/task kept diff 1", "several kept copies", Refused => True);
   Says ("/task kept restore " & To_String (Task_Id), "several kept copies", Refused => True);
   Source_Is ("registered source" & LF);
   Copy_Exists (To_String (First_Copy), True);
   Copy_Exists (To_String (Second_Copy), True);

   --  Restoring the exact generation retains what it replaces, marks the
   --  receipt restored, and leaves the other generation available.
   Open;
   Before_Restore_Copy := To_Unbounded_String (Ws.Replaced_Copy (Store, To_String (First_Copy)));
   S.Close (Store);
   Says ("/task kept restore " & To_String (First_Copy), To_String (First_Copy));
   Source_Is ("first candidate" & LF);
   Assert (Read_Whole (To_String (Root) & "/src/added.txt") = "new source" & LF,
           "restoring the copy omitted its added file");
   Open;
   Assert (Ws.Was_Restored (Store, To_String (First_Copy)),
           "the restored generation has no settled restore receipt");
   Assert (not Ws.Was_Restored (Store, To_String (Second_Copy)),
           "restoring one generation marked another restored");
   declare
      Replaced : constant String := To_String (Before_Restore_Copy);
   begin
      Assert (Ws.Kept_Copies (Store).Contains (Replaced),
              "restore failed to retain the source it replaced");
      Assert (Read_Whole (S.Root (Store) & "/runtime/" & Replaced & "/src/original.txt")
                = "registered source" & LF,
              "the replacement copy did not preserve the registered bytes");
   end;
   S.Close (Store);
   Says ("/task kept diff " & To_String (First_Copy), "src/original.txt");
   Source_Is ("first candidate" & LF);
   Says ("/task kept restore " & To_String (Second_Copy), To_String (Second_Copy));
   Source_Is ("second candidate" & LF);
   Copy_Exists (To_String (First_Copy), True);
   Copy_Exists (To_String (Second_Copy), True);

   --  Dropping a copy removes only the named recovery point. It never
   --  undoes bytes already restored into the project.
   Says ("/task kept drop " & To_String (First_Copy), To_String (First_Copy));
   Copy_Exists (To_String (First_Copy), False);
   Copy_Exists (To_String (Second_Copy), True);
   Source_Is ("second candidate" & LF);
   Says ("/task kept diff " & To_String (First_Copy), To_String (First_Copy), Refused => True);
   Says ("/task kept restore " & To_String (First_Copy), To_String (First_Copy), Refused => True);
   Source_Is ("second candidate" & LF);

   --  The task shorthand drops every one of that task's retained copies,
   --  including the before-restore copies, without touching project files.
   Says ("/task kept drop 1", "TASK-001");
   Open;
   for Name of Ws.Kept_Copies (Store) loop
      Assert (Ada.Strings.Fixed.Index (Name, "TASK-001") = 0,
              "dropping a task's copies left one of its generations behind");
   end loop;
   S.Close (Store);
   Source_Is ("second candidate" & LF);
   Says ("/task kept drop all", "kept");
   Open;
   Assert (Ws.Kept_Copies (Store).Is_Empty, "drop all left a retained copy");
   Assert (Tk.State_Of (Store, To_String (Task_Id)) = "accepted",
           "kept-copy management changed the task's approval");
   S.Close (Store);
   Source_Is ("second candidate" & LF);
   Says ("/task kept", "kept");
   Says ("/task kept list", "kept");
   declare
      Said : constant String := Issue ("/task kept diff 999", Refused => True);
   begin
      Assert (Ada.Strings.Fixed.Index (Said, "999") > 0,
              "a missing task-copy lookup failed to identify its operand");
   end;
   Source_Is ("second candidate" & LF);
exception
   when others =>
      S.Close (Store);
      raise;
end Kept_Commands_Preserve_Files;
