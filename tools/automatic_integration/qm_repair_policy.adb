with Ada.Command_Line;
with Ada.Exceptions;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada.Text_IO;
with Interfaces;
with Quality_Manager.Config;
with Quality_Manager.Identities;
with Quality_Manager.Policies;
with Quality_Manager.Project_Onboarding;
with Quality_Manager.Results; use Quality_Manager.Results;
with Quality_Manager.Storage;
with Repair_Projects;

--  Operator command. The periodic worker never changes onboarding policy.
procedure QM_Repair_Policy is
   package C renames Ada.Command_Line;
   package Q renames Quality_Manager;
   package S renames Q.Storage;
   package P renames Q.Policies;
   package O renames Q.Project_Onboarding;
   use type Interfaces.Unsigned_64, Q.Config.Project_Mode;
   DB : S.Store;
   Status : Operation_Result;
   procedure Check is
   begin
      if Status.Kind /= Success then raise Program_Error with Message (Status); end if;
   end Check;
begin
   if C.Argument_Count /= 3 or else C.Argument (1) not in "--inspect" | "--enroll" | "--review-protected" then
      raise Program_Error with "expected mode, coordinator and registered path";
   end if;
   declare
      Root : constant String := C.Argument (3);
      Id : constant Positive := Repair_Projects.Project_Number (Root);
      Apply : constant Boolean := C.Argument (1) /= "--inspect";
      Review : constant Boolean := C.Argument (1) = "--review-protected";
      Project : constant Q.Identities.Project_Key :=
        (To_Unbounded_String ("1ecaec9d-6f6d-4322-908e-d5440cc4dda4"), Id, To_Unbounded_String (Root));
      Value : O.Snapshot;
      Policy : P.Policy_Set;
      use type P.Permission;
      procedure Inspect is
      begin
         O.Read (DB, Project, Value, Status);
         Check;
         if not O.Ready (Value) or else O.Mode (Value) /= Q.Config.Supervised
           or else O.Native_Identity (Value) /= Repair_Projects.Native_Id (Root)
         then raise Program_Error with "different onboarding"; end if;
         Policy := O.Effective (Value, Q.Config.Supervised, P.Initial_Maximum);
         Ada.Text_IO.Put_Line (Id'Image & O.Revision (Value)'Image & " " & To_String (Policy.Digest));
         for Action in P.Action_Kind loop
            if Policy.Permissions (Action) /= P.Denied then
               Ada.Text_IO.Put_Line (Action'Image & " " & Policy.Permissions (Action)'Image);
            end if;
         end loop;
      end Inspect;
   begin
      S.Open (DB, C.Argument (2), Apply, Status, Require_Existing => True);
      Check;
      if S.Identity (DB) /= "a6a3cc32-de5e-4dc7-ab31-0839379645c5" then raise Program_Error; end if;
      Inspect;
      if Review then
         if O.Revision (Value) /= 3 or else not
           ((Id = 1 and then Policy.Digest =
                       "4eee1aa34042663ed2983e831bdb388a5c2d9d74c930552af171cda4641adced")
            or else (Id = 2 and then Policy.Digest =
                       "66233ad5201c71f8773091cfd85b0455eb3c4668b021590f7e204b4878559760")
            or else (Id = 4 and then Policy.Digest =
                       "707d44839f6e566056531a8495f2b0880fd5568df9563929da27c92fae06f8f0"))
         then raise Program_Error with "different prior review policy"; end if;
         Policy.Permissions (P.Modify_Public_API) := P.Human_Authorization;
         if Id in 1 | 2 then
            Policy.Permissions (P.Modify_Quality_Infrastructure) := P.Human_Authorization;
         end if;
         O.Update (DB, Project, O.Revision (Value), (Q.Config.Supervised, Policy.Permissions),
                   "review-low-risk-v1:" & Repair_Projects.Native_Id (Root),
                   Q.Config.Supervised, P.Initial_Maximum, Value, Status);
         Check;
         Inspect;
      elsif Apply then
         if not ((Id = 1 and then O.Revision (Value) = 2 and then Policy.Digest =
                    "c25a25c81b3e7f80c2d311b8228f373f8bf3aab120eefb5357244d40e2cf180e")
                 or else (Id = 2 and then O.Revision (Value) = 2 and then Policy.Digest =
                    "431daa37f1152a838282f176ddff6ca2ca710f94274e9c50f128743414d778eb")
                 or else (Id = 4 and then O.Revision (Value) = 2 and then Policy.Digest =
                    "5306108c106aa8c3604fb4ffdc2a4df852dc4ac8650b7e63e4f15526822825fe")
                 or else (Id = 3 and then O.Revision (Value) = 2 and then Policy.Digest =
                    "622c3d4597b857974fa24a75ebfce1dc53e462c7bed42192a008fb4919ce4b09")
                 or else (Id = 5 and then O.Revision (Value) = 3 and then Policy.Digest =
                    "a10884c5d43a28818ab49f130d219292a970d9fcc747710aae2d75fe63849350"))
         then raise Program_Error with "different prior policy"; end if;
         Policy.Permissions (P.Approve_Improve_Plan) := P.Human_Authorization;
         Policy.Permissions (P.Publish_Approved_Remediation) := P.Allowed;
         Policy.Permissions (P.Execute_Isolated_Changes) := P.Human_Authorization;
         Policy.Permissions (P.Integrate_Conflict_Free_Changes) := P.Human_Authorization;
         Policy.Permissions (P.Review_Unknown_Change) := P.Human_Authorization;
         if Id in 3 | 5 then Policy.Permissions (P.Modify_Public_API) := P.Human_Authorization; end if;
         if Id = 5 then Policy.Permissions (P.Modify_Quality_Infrastructure) := P.Human_Authorization; end if;
         O.Update (DB, Project, O.Revision (Value), (Q.Config.Supervised, Policy.Permissions),
                   "enroll-low-risk-v1:" & Repair_Projects.Native_Id (Root),
                   Q.Config.Supervised, P.Initial_Maximum, Value, Status);
         Check;
         Inspect;
      end if;
      S.Close (DB, Status);
      Check;
   end;
exception
   when Ex : others =>
      if S.Is_Open (DB) then S.Close (DB, Status); end if;
      Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, Ada.Exceptions.Exception_Message (Ex));
      C.Set_Exit_Status (C.Failure);
end QM_Repair_Policy;
