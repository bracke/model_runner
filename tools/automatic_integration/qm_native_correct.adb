with Ada.Calendar.Conversions;
with Ada.Command_Line;
with Ada.Exceptions;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada.Text_IO;
with Interfaces;
with Model_Runner.Errors;
with Model_Runner.Framework.Candidates;
with Model_Runner.Framework.Records;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Tasks;
with Model_Runner.Framework.Workspaces;

--  Only the native owner can set aside the exact exported workspace. No
--  command in this adapter writes to a registered source file or integrates.
procedure QM_Native_Correct is
   package CLI renames Ada.Command_Line;
   package F renames Model_Runner.Framework;
   package S renames F.Stores;
   package C renames F.Candidates;
   package R renames F.Records;
   package E renames Model_Runner.Errors;
   use type C.Execution, Interfaces.Unsigned_64;
   function Arg (N : Positive) return String renames CLI.Argument;
   function B (V : String) return Unbounded_String renames To_Unbounded_String;
   Store : S.Store;
   Info : S.Recovery_Report;
   Status : E.Error_Info;

   procedure Require (OK : Boolean; Detail : String) is
   begin
      if not OK then raise Constraint_Error with Detail; end if;
   end Require;

   procedure Check is
   begin
      Require (E.Is_Ok (Status), "native owner refused correction " & Status.Code'Image);
   end Check;

   procedure Apply is
      Id : constant String := Arg (4);
      Key : constant String := Id & ".state";
      Expected : constant C.Execution := (B (Arg (3)), B (Id), B (Arg (5)), B (Arg (6)), B (Arg (7)));
      Why : constant String :=
        (if Arg (8) = "MISSED_TARGET" then "Improve found that the original acceptance criteria still fail."
         elsif Arg (8) = "INTRODUCED_REGRESSION" then "Ada Quality found a regression against the original baseline."
         elsif Arg (8) = "COMPILATION" then "The original unit compiled. The candidate failed GNAT checks."
         elsif Arg (8) = "AUDIT_OUTPUT" then "The audit output differed from the required exact documentary result."
         else raise Constraint_Error with "unknown correction");
      Hint : constant String := Why & (if CLI.Argument_Count = 11 then " " & Arg (11) else "")
        & " Correct the failure within the original task scope. Preserve all checks."
        & " Rejected candidate " & Arg (2) & ". Correction " & Arg (9);
      Value : C.Descriptor;
      State : R.Item;
      Found : Boolean;
      Tx : S.Transaction;
      procedure Current is
      begin
         Require (Interfaces.Unsigned_64 (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock))
                  < Interfaces.Unsigned_64'Value (Arg (10)), "native correction expired");
      end Current;
   begin
      Current;
      C.Read (Store, Arg (2), Value, Status);
      Check;
      Require (C.Execution_Of (Value) = Expected, "candidate provenance differs");
      S.Read (Store, F.Tasks_Area, Key, State, Status);
      Check;
      Require (R.Get (State, "generation") = Arg (5), "generation differs");
      if R.Get (State, "state") = "accepted" then
         Require (R.Get (State, "current_failure") = Hint and then F.Workspaces.Active_For (Store, Id) = "",
                  "no matching reset");
         return;
      end if;
      Require (R.Get (State, "state") = "verification", "candidate no longer awaiting integration");
      C.Validate_Active (Store, Value, Status);
      Check;
      Current;
      F.Tasks.Move (Store, Tx, Id, "failed", Hint, Status => Status, Actor => "quality-manager");
      Check;
      F.Tasks.Move (Store, Tx, Id, "accepted", "Retry the same approved task after independent rejection",
                    Status => Status, Actor => "quality-manager");
      Check;
      S.Pending (Tx, F.Tasks_Area, Key, State, Found);
      Require (Found and then R.Get (State, "state") = "accepted", "reset was not staged");
      --  Context budgets the last answer, verification diagnostics and
      --  current_failure as one block. The discarded workspace's answer
      --  and checks remain in history, but must not crowd out the reason
      --  for starting a fresh attempt.
      R.Remove (State, "last_result");
      R.Remove (State, "current_verification");
      R.Set (State, "current_failure", Hint);
      S.Put (Tx, F.Tasks_Area, Key, State);
      S.Commit (Store, Tx, Status);
      Check;
   end Apply;
begin
   Require ((if CLI.Argument_Count = 10 then Arg (8) = "AUDIT_OUTPUT"
             elsif CLI.Argument_Count = 11 then Arg (8) in "MISSED_TARGET" | "INTRODUCED_REGRESSION" | "COMPILATION"
               and then Arg (11)'Length in 1 .. 1900
               and then (for all Ch of Arg (11) => Ch in ' ' .. '~')
             else False) and then Arg (9)'Length = 64
            and then (for all Ch of Arg (9) => Ch in '0' .. '9' | 'a' .. 'f'), "invalid correction arguments");
   S.Open (Store, Arg (1), Info, Status);
   Check;
   Apply;
   S.Close (Store);
   Ada.Text_IO.Put_Line ("correction-v1 " & Arg (9));
exception
   when Error : others =>
      if S.Is_Open (Store) then S.Close (Store); end if;
      CLI.Set_Exit_Status (CLI.Failure);
      Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, Ada.Exceptions.Exception_Message (Error));
end QM_Native_Correct;
