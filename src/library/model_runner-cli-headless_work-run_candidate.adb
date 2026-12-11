separate (Model_Runner.CLI.Headless_Work)
function Run_Candidate
  (Project_Directory : String; Expected : Cn.Execution; Candidate_Id : String;
   Read_Only : Boolean; Status : out E.Error_Info) return String
is
   Store : S.Store;
   Value : Cn.Descriptor;
   Item : Request := (others => <>);
begin
   Item.Project := To_Unbounded_String (Project_Directory);
   if Read_Only then
      Open_Read (Item, Store, Status);
   else
      Open_Write (Item, Store, Status);
   end if;
   if E.Is_Error (Status) then
      S.Close (Store);
      return Error_JSON (Status);
   end if;
   if Read_Only then
      Cn.Read (Store, Candidate_Id, Value, Status);
   else
      Cn.Export (Store, Expected, Value, Status);
   end if;
   if E.Is_Error (Status) then
      S.Close (Store);
      return Error_JSON (Status);
   end if;
   declare
      Answer : constant String := Cn.JSON (Store, Value);
   begin
      S.Close (Store);
      return Answer;
   end;
exception
   when others =>
      S.Close (Store);
      raise;
end Run_Candidate;
