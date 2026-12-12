separate (Tests.Interactive_Command)
procedure Native_Project
  (Root, Authority, Program : String;
   Ready, Candidate, Pending, Workspace : out Ada.Strings.Unbounded.Unbounded_String)
is
   package U renames Ada.Strings.Unbounded;
   package E renames Model_Runner.Errors;
   package S renames Model_Runner.Framework.Stores;
   package C renames Model_Runner.Framework.Configurations;
   package T renames Model_Runner.Framework.Templates;
   package Tasks renames Model_Runner.Framework.Tasks;
   package W renames Model_Runner.Framework.Work;
   Store : aliased S.Store;
   Change : S.Transaction;
   Definition : T.Template;
   Registry : T.Registry;
   Composed : T.Composition;
   Given : C.Value_Maps.Map;
   Plan : C.Plan;
   Initialized : C.Outcome;
   Status : E.Error_Info;
   Id : U.Unbounded_String;
   Report : W.Report;
   LF : constant Character := ASCII.LF;

   function Program_Hash return String is
      package IO renames Ada.Streams.Stream_IO;
      Input : IO.File_Type;
      Buffer : Ada.Streams.Stream_Element_Array (1 .. 32_768);
      Last : Ada.Streams.Stream_Element_Offset;
      Hash : GNAT.SHA256.Context := GNAT.SHA256.Initial_Context;
   begin
      IO.Open (Input, IO.In_File, Program);
      while not IO.End_Of_File (Input) loop
         IO.Read (Input, Buffer, Last);
         GNAT.SHA256.Update (Hash, Buffer (Buffer'First .. Last));
      end loop;
      IO.Close (Input);
      return GNAT.SHA256.Digest (Hash);
   exception
      when others =>
         if IO.Is_Open (Input) then
            IO.Close (Input);
         end if;
         raise;
   end Program_Hash;

   --  Explicit simulation creates a waiting native workspace; it certifies no model result or qualification.
   type Fixture_Agent is new W.Agent_Runner with null record;
   overriding procedure Run
     (Self : Fixture_Agent; Prompt_Path, Project : String;
      Answer : out U.Unbounded_String; Status : out E.Error_Info);

   overriding procedure Run
     (Self : Fixture_Agent; Prompt_Path, Project : String;
      Answer : out U.Unbounded_String; Status : out E.Error_Info)
   is
      pragma Unreferenced (Self, Prompt_Path);
   begin
      Project_Tools.Files.Write_Text_File
        (Project & "/src/waiting.ads", "package Waiting is end Waiting;");
      Answer := U.To_Unbounded_String ("status: done" & LF & "summary: explicitly simulated workspace");
      Status := E.Success;
   end Run;

   procedure Must (Action : String) is
   begin
      Assert (E.Is_Ok (Status), Action & ": " & E.Text_Of (Status, "detail"));
   end Must;

   procedure Make_Task (Title : String; Accepted : Boolean; Value : out U.Unbounded_String) is
      Fields : Tasks.Field_Map;
   begin
      Fields.Include ("title", Title);
      Fields.Include ("kind", "analysis");
      Tasks.Create (Store, Change, Fields, "test operator", "", Value, Status);
      Must ("create a native terminal task");
      S.Commit (Store, Change, Status);
      Must ("retain a native terminal task");
      if Accepted then
         Tasks.Move (Store, Change, U.To_String (Value), "accepted", "", Status => Status);
         Must ("accept a native terminal task");
         S.Commit (Store, Change, Status);
         Must ("retain native task acceptance");
      end if;
   end Make_Task;
begin
   Version.Init.Init (Root);
   T.Parse
     ("template = terminal" & LF & "name = Native terminal fixture" & LF
      & "description = Explicitly simulated guarded project" & LF & "version = 1" & LF
      & "task_kind analysis = estimate?" & LF & "map task_field.estimate = text" & LF
      & "scalar work.integrate = qualified" & LF & "scalar work.isolation = workspace" & LF
      & "scalar task.isolation.analysis = workspace" & LF & "scalar work.backend = copy" & LF
      & "scalar execution.confine_writes = true" & LF
      & "scalar work.qualification_program = " & Program & LF
      & "scalar work.qualification_program_sha256 = " & Program_Hash & LF
      & "scalar work.qualification_database = " & Authority & LF
      & "scalar work.qualification_issuer = simulated-terminal-authority" & LF,
      "native terminal fixture", Definition, Status);
   Must ("parse the explicit qualified terminal policy");
   T.Add (Registry, Definition);
   T.Compose (Registry, "terminal", Composed, Status);
   Must ("compose the qualified terminal policy");
   C.Prepare (Composed, Root, Given, Plan, Status);
   Must ("prepare the qualified terminal policy");
   C.Initialize (Store, Root, Plan, Initialized, Status);
   Must ("initialize the native terminal project");
   Make_Task ("Keep on declined cancellation", True, Ready);
   Make_Task ("Candidate must be rejected explicitly", False, Candidate);
   Make_Task ("Waiting candidate must not integrate", True, Pending);
   Id := Pending;
   W.Execute
     (Store, U.To_String (Id), Fixture_Agent'(null record),
      Model_Runner.Framework.Context.Profile (Store, ""), Report, Status);
   Must ("create a simulated waiting native workspace");
   Workspace := Report.Workspace_Id;
   Assert (U.Length (Workspace) > 0 and then not Ada.Directories.Exists (Root & "/src/waiting.ads"),
           "qualified terminal fixture escaped its workspace before authorization");
   S.Close (Store);
exception
   when others =>
      S.Close (Store);
      raise;
end Native_Project;
