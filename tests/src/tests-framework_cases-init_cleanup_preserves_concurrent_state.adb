separate (Tests.Framework_Cases)
procedure Init_Cleanup_Preserves_Concurrent_State
  (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package F renames Model_Runner.Framework;
   package S renames F.Stores;
   package C renames F.Configurations;
   package Tp renames F.Templates;
   package E renames Model_Runner.Errors;
   Root : constant String := Ada.Directories.Full_Name (Fresh ("init-cleanup-concurrent-owner"));
   LF : constant Character := ASCII.LF;
   Template : Tp.Template;
   Registry : Tp.Registry;
   Composition : Tp.Composition;
   Inputs : C.Value_Maps.Map;
   Plan : C.Plan;
   Outcome : C.Outcome;
   Store : S.Store;
   Status : E.Error_Info;
   procedure Must is
   begin
      if E.Is_Error (Status) then
         raise Program_Error with "initialization regression setup was refused";
      end if;
   end Must;
begin
   Ada.Directories.Create_Path (Root);
   Tp.Parse
     ("template = init-race-probe" & LF & "name = Initialization race probe" & LF
      & "description = Preserve a competing initializer's state" & LF & "version = 1" & LF
      & "task_kind analysis = notes?" & LF & "profile checks = check: echo pass" & LF
      & "scalar verification.default = checks" & LF & "set execution.allowed = echo" & LF,
      "isolated-init-race.template", Template, Status);
   Must;
   Tp.Add (Registry, Template);
   Tp.Compose (Registry, "init-race-probe", Composition, Status);
   Must;
   C.Prepare (Composition, Root, Inputs, Plan, Status);
   Must;
   Plan.Directories.Append ("handoff");
   for Index in 1 .. 1_000 loop
      Plan.Files.Include
        ("handoff/" & Ada.Strings.Fixed.Trim (Index'Image, Ada.Strings.Both) & ".txt", "owned probe bytes");
   end loop;
   declare
      task Competitor is
         entry Start;
         entry Finish (Created : out Boolean);
      end Competitor;
      task body Competitor is
         Other : S.Store;
         Result : E.Error_Info;
         Made : Boolean := False;
      begin
         accept Start;
         for Attempt in 1 .. 10_000 loop
            exit when Ada.Directories.Exists (Root & "/handoff");
            delay 0.001;
         end loop;
         if Ada.Directories.Exists (Root & "/handoff") then
            S.Create (Other, Root, "retained competing owner", Result);
            Made := E.Is_Ok (Result);
         end if;
         accept Finish (Created : out Boolean) do
            Created := Made;
         end Finish;
         S.Close (Other);
      end Competitor;
      Created : Boolean;
      Refused, Preserved : Boolean;
   begin
      Competitor.Start;
      C.Initialize (Store, Root, Plan, Outcome, Status);
      Refused := E.Is_Error (Status);
      Preserved := S.Is_Initialized (Root);
      Competitor.Finish (Created);
      S.Close (Store);
      Assert (Created and then Refused,
              "fixture must reach a successful competing create and refused initialization");
      Assert (Preserved, "initialization cleanup deleted state created by the competing owner");
   end;
end Init_Cleanup_Preserves_Concurrent_State;
