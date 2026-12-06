with Model_Runner.CLI.Options;
with Model_Runner.Generation;
with Model_Runner.Llama;
with Model_Runner.Templates;
with Model_Runner.Trajectories;
with Model_Runner.Agent;
with Model_Runner.Presentation;

--  Machine-readable settings from prepared models, open sessions and fitted requests.
package Model_Runner.CLI.Run_Settings is
   --  Machine-readable settings from prepared models, open sessions and fitted requests.

   --  Line prefix identifying the machine-readable effective-settings JSON record.
   Marker : constant String := "MODEL_RUNNER_SETTINGS ";

   --  Apply the existing draft policy to a request for any native CLI loop.
   --  @param Item User options, including explicit disabling and lookup choice.
   --  @param Prepared Shared prepared target, lightened only by the existing policy.
   --  @param Session The target session that will generate.
   --  @param Request Request whose draft fields are filled; sampling is untouched.
   --  @param Draft_Ready A compatible prepared draft model is available.
   --  @param Auto_Drafted That model was discovered rather than explicitly named.
   --  @param Feature_Draft The prepared drafter is DSpark.
   procedure Set_Drafting
     (Item : Options.Command; Prepared : in out Llama.Model; Session : Llama.Session;
      Request : in out Generation.Request; Draft_Ready : Boolean := False;
      Auto_Drafted : Boolean := False; Feature_Draft : Boolean := False);

   --  Return version-one JSON with explicit effective runtime and sampling settings.
   --  @param Item Resolved native command after backend selection.
   --  @param Prepared Prepared model, including resolved capabilities and attachments.
   --  @param Session Actual session used for this request.
   --  @param Request Generation settings after model defaults and policy fitting.
   --  @param Thinking Effective template thinking choice.
   --  @param Effort Effective template reasoning level.
   --  @param Role Session, root or helper.
   --  @param Round Native policy-fitting round, zero for a session snapshot.
   --  @param Policy Native fitted policy and its value sources, empty for a session snapshot.
   --  @param Steps Actual step allowance for this call.
   --  @param Tokens Actual remaining total-token allowance; zero means unbounded.
   --  @param Seconds Actual remaining work time; zero means unbounded.
   --  @return Version-one JSON with explicit effective runtime and sampling settings.
   function Describe
     (Item : Options.Command; Prepared : Llama.Model'Class; Session : Llama.Session;
      Request : Generation.Request; Thinking : Templates.Thinking_Choice;
      Effort : Templates.Reasoning_Effort; Role : String := "session"; Round : Natural := 0;
      Policy : String := ""; Steps : Natural := 0; Tokens : Natural := 0; Seconds : Duration := 0.0)
      return String;

   --  Opt-in capture provenance, including whole artifact digests and native settings.
   --  Hashing occurs only when MODEL_RUNNER_CAPTURE_DIR is set.
   --  @param Item Resolved command and artifact paths.
   --  @param Prepared Actual model used by the run.
   --  @param Session Actual session.
   --  @param Request Fitted generation request.
   --  @param Thinking Effective thinking choice.
   --  @param Effort Effective reasoning effort.
   --  @param Invocation Native invocation ID, empty outside project work.
   --  @param Task_Id Native task ID, empty outside project work.
   --  @param Project_Revision Revision frozen on the invocation, when known.
   --  @param Parent_Invocation Native parent invocation, when known.
   --  @return Capture options with artifact provenance, or disabled options.
   function Capture
     (Item : Options.Command; Prepared : Llama.Model'Class; Session : Llama.Session;
      Request : Generation.Request; Thinking : Templates.Thinking_Choice;
      Effort : Templates.Reasoning_Effort; Invocation : String := ""; Task_Id : String := "";
      Project_Revision : String := ""; Parent_Invocation : String := "") return Trajectories.Options;

   --  Report trajectory-capture errors without changing the agent outcome grade.
   --  @param Screen Diagnostic destination.
   --  @param Result Agent result; capture errors are reported without changing its grade.
   procedure Report_Capture (Screen : in out Presentation.Console; Result : Agent.Outcome);

   --  Emit optional generation diagnostics on the CLI's standard error stream.
   --  @param Session_Identity Diagnostic identity of the live session.
   --  @param Continued Whether generation continued an existing reply.
   --  @param Prompt Exact rendered generation prompt.
   --  @param Generated Actual generation result and counters.
   procedure Report_Generation
     (Session_Identity : String; Continued : Boolean; Prompt : String; Generated : Generation.Result);

end Model_Runner.CLI.Run_Settings;
