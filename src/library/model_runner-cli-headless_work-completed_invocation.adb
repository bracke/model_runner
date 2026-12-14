separate (Model_Runner.CLI.Headless_Work)
function Completed_Invocation
  (Store : S.Store; Task_Id, Invocation : String;
   Generation : String := ""; Workspace : String := "") return Boolean
is
   Call, Agent : Rec.Item;
   Got : E.Error_Info;
   function Valid_Call return Boolean is
     (Rec.Schema_Id (Call) = Model_Runner.Framework.Schemas.Invocation_Schema
      and then Rec.Schema_Version (Call) = 1 and then Rec.Entity_Id (Call) = Invocation
      and then Rec.Get (Call, "state") = "completed" and then Rec.Get (Call, "task") = Task_Id
      and then S.Is_Name (Rec.Get (Call, "agent")) and then Rec.Get (Call, "generation") /= ""
      and then (Generation = "" or else Rec.Get (Call, "generation") = Generation));

   function Valid_Agent return Boolean is
     (Rec.Schema_Id (Agent) = Model_Runner.Framework.Schemas.Agent_Schema
      and then Rec.Schema_Version (Agent) = 1 and then Rec.Entity_Id (Agent) = Rec.Get (Call, "agent")
      and then Rec.Get (Agent, "state") = "completed" and then Rec.Get (Agent, "parent") = ""
      and then Rec.Get (Agent, "task") = Task_Id
      and then Rec.Get (Agent, "generation") = Rec.Get (Call, "generation")
      and then Rec.Get (Agent, "invocation") = Invocation
      and then (Workspace = "" or else Rec.Get (Agent, "workspace") = Workspace));
begin
   if not S.Is_Name (Invocation) then
      return False;
   end if;
   S.Read (Store, Model_Runner.Framework.Invocations_Area, Invocation, Call, Got);
   if E.Is_Error (Got) or else not Valid_Call then
      return False;
   end if;
   S.Read (Store, Model_Runner.Framework.Runtime_Area, "agent." & Rec.Get (Call, "agent"), Agent, Got);
   return E.Is_Ok (Got) and then Valid_Agent;
end Completed_Invocation;
