with Model_Runner.CLI.Project_Requests;
with Model_Runner.CLI.Tasks;
with Model_Runner.Text;

separate (Tests.Workflow_Command_Cases)
procedure Task_Derivation_Is_Idempotent_And_Explicit
  (T : in out AUnit.Test_Cases.Test_Case'Class)
is
   pragma Unreferenced (T);
   Root     : constant String := Fresh ("task-derivation", Apart => False);
   Store    : S.Store;
   Change   : S.Transaction;
   Recovery : S.Recovery_Report;
   Status   : E.Error_Info;
   Req      : Unbounded_String;

   function Direct_Derive return String is
      Catalog     : aliased Model_Runner.Localization.Catalog;
      Screen      : Model_Runner.Presentation.Console;
      Item        : Model_Runner.CLI.Project_Requests.Request;
      Exit_Status : Natural;
      Previous    : constant String := D.Current_Directory;
      Output      : Ada.Text_IO.File_Type;
      Output_Path : constant String := Root & "-derive-said.txt";
   begin
      Model_Runner.Localization.Open (Catalog, Model_Runner.Platform.Catalog_Path, "en");
      Model_Runner.Presentation.Open
        (Screen, Catalog'Unchecked_Access, Model_Runner.CLI.Options.Color_Never,
         (Output_Is_Terminal => False, Error_Is_Terminal => False,
          Input_Is_Terminal => False, Colour_Suppressed => True), Model_Runner.CLI.Options.Normal);
      Item.Project_Directory := Model_Runner.Text.To_Bounded (Root);
      Item.Action := Model_Runner.Text.To_Bounded ("derive");
      D.Set_Directory (Root);
      Ada.Text_IO.Create (Output, Ada.Text_IO.Out_File, Output_Path);
      Ada.Text_IO.Set_Output (Output);
      Ada.Text_IO.Set_Error (Output);
      Model_Runner.CLI.Tasks.Run (Item, Screen, Exit_Status);
      Ada.Text_IO.Set_Output (Ada.Text_IO.Standard_Output);
      Ada.Text_IO.Set_Error (Ada.Text_IO.Standard_Error);
      Ada.Text_IO.Close (Output);
      D.Set_Directory (Previous);
      Assert (Exit_Status = 0, "direct task derivation failed");
      return Read (Output_Path);
   exception
      when others =>
         Ada.Text_IO.Set_Output (Ada.Text_IO.Standard_Output);
         Ada.Text_IO.Set_Error (Ada.Text_IO.Standard_Error);
         if Ada.Text_IO.Is_Open (Output) then
            Ada.Text_IO.Close (Output);
         end if;
         D.Set_Directory (Previous);
         raise;
   end Direct_Derive;

   procedure Assert_One_Task (Context : String) is
      Names : F.Name_Lists.Vector;
      Value : R.Item;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open derivation fixture");
      Names := Tk.List (Store);
      Assert (Natural (Names.Length) = 1, Context & " changed the derived task inventory");
      Tk.Definition (Store, "TASK-001", Value, Status);
      Check (Status, "read derived task");
      Assert (R.Get (Value, "requirements") = "REQ-001"
              and then R.Get (Value, "created_by") = "requirement_derivation",
              "derived work lost its requirement or provenance");
      S.Close (Store);
   exception
      when others =>
         S.Close (Store);
         raise;
   end Assert_One_Task;
begin
   S.Open (Store, Root, Recovery, Status);
   Check (Status, "open derivation setup");
   Nt.Propose (Store, Change, Nt.Requirement, "", "Bounded input", "Keep every input bounded", "", "user",
               "", "core", Req, Status);
   Check (Status, "propose derivation requirement");
   Nt.Move (Store, Change, Nt.Requirement, To_String (Req), "accepted", Tr.Ordinary_Only, Status);
   Check (Status, "accept derivation requirement");
   S.Commit (Store, Change, Status);
   Check (Status, "commit derivation requirement");
   S.Close (Store);
   Assert (To_String (Req) = "REQ-001", "derivation fixture did not receive the expected requirement identity");
   Assert (Ada.Strings.Fixed.Index (Direct_Derive, "TASK-001") > 0,
           "direct task derivation did not report the work it created");
   Assert (Task_State (Root) = "candidate", "derived work was implicitly approved");
   Assert_One_Task ("first derivation");

   Say (Root, "/task derive", "nothing");
   Assert_One_Task ("repeated derivation");

   Say (Root, "/task reject TASK-001");
   Say (Root, "/task derive", "/task reconsider TASK-001");
   Assert (Task_State (Root) = "rejected", "derivation silently revived rejected work");
   Assert_One_Task ("ended-work guidance");

   Say (Root, "/task reconsider TASK-001");
   Say (Root, "/task derive", "nothing");
   Assert (Task_State (Root) = "candidate", "derivation changed explicitly reconsidered standing");
   Assert_One_Task ("live-work guidance");

   Say (Root, "/req new Replacement bound text=Keep every replacement input bounded", "REQ-002");
   Say (Root, "/req accept REQ-002");
   Say (Root, "/task new REQ-001: Implement bounded input kind=analysis requirements=REQ-001", "TASK-003");
   Say (Root, "/task edit TASK-001 requirements=REQ-002");
   S.Open (Store, Root, Recovery, Status);
   Check (Status, "open retitled derived task");
   declare
      Value : R.Item;
   begin
      Tk.Definition (Store, "TASK-001", Value, Status);
      Check (Status, "read retitled derived task");
      Assert (R.Get (Value, "requirements") = "REQ-002"
              and then R.Get (Value, "title") = "Bounded input (REQ-002)",
              "changing a derived task's sole requirement left its old requirement title");
   end;
   S.Close (Store);

   Say (Root, "/task edit TASK-003 requirements=REQ-002");
   S.Open (Store, Root, Recovery, Status);
   Check (Status, "open parenthesized retitled task");
   declare
      Value : R.Item;
   begin
      Tk.Definition (Store, "TASK-003", Value, Status);
      Check (Status, "read parenthesized retitled task");
      Assert (R.Get (Value, "requirements") = "REQ-002"
              and then R.Get (Value, "title") = "REQ-002: Replacement bound",
              "changing a prefixed requirement link left its old identity in the title");
   end;
   S.Close (Store);
exception
   when others =>
      S.Close (Store);
      raise;
end Task_Derivation_Is_Idempotent_And_Explicit;
