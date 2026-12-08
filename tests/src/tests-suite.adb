with Tests.Backend_Cases;
with Tests.Bootstrap_Format_Cases;
with Tests.Adapter_Cases;
with Tests.Catalog_Cases;
with Tests.Campaign_Cases;
with Tests.CLI_Cases;
with Tests.Code_Health_Cases;
with Tests.Framework_Cases;
with Tests.Coverage_Cases;
with Tests.Workflow_Command_Cases;
with Tests.Gate_Cases;
with Tests.GGUF_Cases;
with Tests.Grammar_Cases;
with Tests.Image_Cases;
with Tests.Inference_Cases;
with Tests.Execution_Schedule_Cases;
with Tests.Inkling_Cases;
with Tests.Platform_Cases;
with Tests.Accounting_Cases;
with Tests.Agent_Loop_Cases;
with Tests.Trajectory_Cases;
with Tests.Reference_Edit_Cases;
with Tests.Learning_Cases;
with Tests.Sampling_Cases;
with Tests.Speech_Cases;
with Tests.Template_Cases;
with Tests.Tools_Cases;
with Tests.Vision_Cases;

package body Tests.Suite is

   Result : aliased AUnit.Test_Suites.Test_Suite;

   GGUF_Case      : aliased Tests.GGUF_Cases.Case_Type;
   Bootstrap_Format_Case : aliased Tests.Bootstrap_Format_Cases.Case_Type;
   Inference_Case : aliased Tests.Inference_Cases.Case_Type;
   Execution_Schedule_Case : aliased Tests.Execution_Schedule_Cases.Case_Type;
   Inkling_Case : aliased Tests.Inkling_Cases.Case_Type;
   Sampling_Case  : aliased Tests.Sampling_Cases.Case_Type;
   Accounting_Case : aliased Tests.Accounting_Cases.Case_Type;
   CLI_Case       : aliased Tests.CLI_Cases.Case_Type;
   Code_Health_Case : aliased Tests.Code_Health_Cases.Case_Type;
   Catalog_Case   : aliased Tests.Catalog_Cases.Case_Type;
   Campaign_Case  : aliased Tests.Campaign_Cases.Case_Type;
   Backend_Case   : aliased Tests.Backend_Cases.Case_Type;
   Adapter_Case   : aliased Tests.Adapter_Cases.Case_Type;
   Template_Case  : aliased Tests.Template_Cases.Case_Type;
   Grammar_Case   : aliased Tests.Grammar_Cases.Case_Type;
   Tools_Case     : aliased Tests.Tools_Cases.Case_Type;
   Vision_Case    : aliased Tests.Vision_Cases.Case_Type;
   Image_Case     : aliased Tests.Image_Cases.Case_Type;
   Gate_Case      : aliased Tests.Gate_Cases.Case_Type;
   Framework_Case : aliased Tests.Framework_Cases.Case_Type;
   Coverage_Case : aliased Tests.Coverage_Cases.Case_Type;
   Workflow_Command_Case : aliased Tests.Workflow_Command_Cases.Case_Type;
   Agent_Loop_Case : aliased Tests.Agent_Loop_Cases.Case_Type;
   Trajectory_Case : aliased Tests.Trajectory_Cases.Case_Type;
   Reference_Edit_Case : aliased Tests.Reference_Edit_Cases.Case_Type;
   Learning_Case : aliased Tests.Learning_Cases.Case_Type;
   Platform_Case  : aliased Tests.Platform_Cases.Case_Type;
   Speech_Case    : aliased Tests.Speech_Cases.Case_Type;

   -----------
   -- Suite --
   -----------

   function Suite return AUnit.Test_Suites.Access_Test_Suite is
   begin
      AUnit.Test_Suites.Add_Test (Result'Access, GGUF_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Inference_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Inkling_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Execution_Schedule_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Sampling_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, CLI_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Code_Health_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Catalog_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Campaign_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Trajectory_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Reference_Edit_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Learning_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Backend_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Adapter_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Accounting_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Template_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Grammar_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Tools_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Agent_Loop_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Vision_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Image_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Gate_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Framework_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Coverage_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Workflow_Command_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Bootstrap_Format_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Platform_Case'Access);
      AUnit.Test_Suites.Add_Test (Result'Access, Speech_Case'Access);
      return Result'Access;
   end Suite;

end Tests.Suite;
