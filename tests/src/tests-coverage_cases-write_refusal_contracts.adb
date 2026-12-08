with Model_Runner.Framework.Permissions;
with Model_Runner.Framework.Workspaces;

separate (Tests.Coverage_Cases)
procedure Write_Refusal_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Pm renames F.Permissions;
   package Ws renames F.Workspaces;
   Root : constant String := Fresh ("write-refusal-contracts");
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;
   Counter : Natural := 0;
   First_Receipt : Unbounded_String;
   First_Receipt_Name : Unbounded_String;

   procedure Open is
   begin
      S.Open (Store, Root, Recovery, Status);
      Must (Status, "open write-refusal fixture");
   end Open;

   procedure Attempt (Path : String; Expected : String) is
      Id : Unbounded_String;
      Before_Config : Unbounded_String;
      Before : constant String := Read (Root & "/" & Path);
   begin
      Counter := Counter + 1;
      Id := To_Unbounded_String ("TASK-00" & Ada.Strings.Fixed.Trim (Counter'Image, Ada.Strings.Both));
      Issue (Root, "/task new Refused write " & Counter'Image & " kind=implementation component=parser");
      Issue (Root, "/task accept " & To_String (Id));
      Open;
      Before_Config := To_Unbounded_String (R.Serialize (Cf.Required (Store)));
      S.Close (Store);
      declare
         Output : constant String := Command
           (Root, "/work " & To_String (Id),
            "status: done" & LF & "summary: wrote an unapproved path" & LF & "changed_files: " & Path,
            Path, "unauthorized candidate" & LF);
      begin
         Says (Output, Expected);
         Assert (Ada.Strings.Fixed.Index (Output, "MR-INTERNAL-") = 0,
                 "a write refusal escaped as an internal error");
      end;
      Open;
      Assert (Tk.State_Of (Store, To_String (Id)) /= "complete", "unapproved writes completed a task");
      Assert (R.Serialize (Cf.Required (Store)) = To_String (Before_Config),
              "write refusal silently widened configured authority");
      Assert (Read (Root & "/" & Path) = Before, "unapproved write was not restored to its exact original bytes");
      Assert (Read (Root & "/src/allowed/owned.txt") = "allowed original" & LF,
              "refusing an unrelated write changed authorized source");
      for Name of S.Names (Store, F.Invocations_Area) loop
         if Ada.Strings.Fixed.Index (Name, "INV-") = Name'First then
            declare
               Value : R.Item;
            begin
               S.Read (Store, F.Invocations_Area, Name, Value, Status);
               Must (Status, "read refused native write invocation");
               if First_Receipt_Name = Null_Unbounded_String then
                  First_Receipt_Name := To_Unbounded_String (Name);
                  First_Receipt := To_Unbounded_String (R.Serialize (Value));
               elsif Name = To_String (First_Receipt_Name) then
                  Assert (R.Serialize (Value) = To_String (First_Receipt),
                          "a later refusal rewrote the first invocation's evidence");
               end if;
            end;
         end if;
      end loop;
      S.Close (Store);
   end Attempt;
begin
   Initialize
     (Store, Root,
      "set components = parser" & LF & "map component.parser = roots=src/" & LF
      & "set execution.allowed = test" & LF
      & "profile checks = present: test -f tests/ready" & LF
      & "scalar task.profile.implementation = checks" & LF
      & "scalar verification.default = checks" & LF
      & "map permission.project.write_source = roots=src/allowed/" & LF);
   S.Close (Store);
   Dirs.Create_Path (Root & "/src/allowed");
   Dirs.Create_Path (Root & "/src/forbidden");
   Dirs.Create_Path (Root & "/tests");
   Put (Root & "/src/allowed/owned.txt", "allowed original" & LF);
   Put (Root & "/src/forbidden/denied.txt", "denied original" & LF);
   Put (Root & "/tests/ready", "independent check fixture" & LF);
   Attempt ("src/forbidden/denied.txt", "files it may not write");

   --  The native next-step advice names the level that actually refused
   --  the write. A kind cannot be widened by a task's claimed completion.
   Issue (Root, "/reconfigure map.permission.project.write_source=on confirm=yes");
   Issue (Root, "/reconfigure map.permission.kind.implementation.write_source=roots=src/allowed/ confirm=yes");
   Attempt ("src/forbidden/denied.txt", "files it may not write");
   Open;
   Assert (Pm.Path_Refusal (Root, "src/forbidden/denied.txt", Writing => True,
                           Allowed => Pm.Effective (Store, "implementation", "worker")) /= "",
           "refused work widened its kind's effective grant");
   S.Close (Store);

   --  Checks are protected inputs even under an unrestricted source grant.
   Issue (Root, "/reconfigure map.permission.kind.implementation.write_source=on confirm=yes");
   Attempt ("tests/ready", "files it may not write");
   Assert (Read (Root & "/tests/ready") = "independent check fixture" & LF,
           "a task rewrote its own acceptance check");

   --  Read-only recovery views preserve the failed attempt's bytes while
   --  keeping the restored registered source separate from those bytes.
   Open;
   declare
      Copies : constant F.Name_Lists.Vector := Ws.Kept_Copies (Store);
   begin
      for Copy of Copies loop
         declare
            Before : constant String := R.Serialize (Cf.Required (Store));
         begin
            S.Close (Store);
            Says (Command (Root, "/task kept diff " & Copy), Copy);
            Open;
            Assert (R.Serialize (Cf.Required (Store)) = Before, "presenting refused work changed its grants");
         end;
      end loop;
   end;
   S.Close (Store);
   Assert (Read (Root & "/src/forbidden/denied.txt") = "denied original" & LF,
           "refusal history presentation changed restored source");
exception
   when others =>
      S.Close (Store);
      raise;
end Write_Refusal_Contracts;
