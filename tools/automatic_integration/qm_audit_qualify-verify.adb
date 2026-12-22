with Quality_Manager.Maintenance;
with Quality_Manager.Integrations.Improve;
with Quality_Manager.Integrations.Quality;

separate (QM_Audit_Qualify)
procedure Verify is
   package Maintenance renames QM.Maintenance;
   Item : Maintenance.Context;
   Planner : QM.Integrations.Improve.Adapter;
   Quality : QM.Integrations.Quality.Adapter;
   Owner : constant String := "verify:" & T (Selected);
   Generation : Seconds := 0;
   Duration : constant Positive := Settings.Maximum_Task_Seconds + 300;
   Held : Boolean := False;
   Local : Operation_Result;
begin
   S.Open (DB, T (Settings.Coordinator_Database), True, Status, Require_Existing => True);
   Check;
   Require (S.Identity (DB) = Issuer, "wrong verification coordinator");
   S.Decoding.Read_Work (DB, T (Selected), Work, Status);
   Check;
   O.Read (DB, Work.Project, Prefs, Status);
   Check;
   Require (Eligible (Work) and then O.Ready (Prefs) and then O.Mode (Prefs) >= QM.Config.Supervised
            and then O.Native_Identity (Prefs) = Repair_Authority.Native_Id (Arg (3))
            and then O.Effective (Prefs, Settings.Production.Global_Mode, P.Initial_Maximum).Permissions
              (P.Run_Quality_Check) = P.Allowed, "registered source verification denied");
   QM.Integrations.Improve.Initialize (Planner, T (Settings.Improve_Executable), T (Settings.Improve_Config),
                                      T (Settings.Quality_Database), T (Settings.Improve_State));
   QM.Integrations.Quality.Initialize
     (Quality, T (Settings.Ada_Quality_Executable), T (Settings.Quality_Database),
      Policy_Path => T (Settings.Quality_Policy), Assessment_Timeout_Seconds => Settings.Maximum_Task_Seconds);
   Maintenance.Initialize (Item, DB'Unchecked_Access, null, Quality, Planner, Runner,
                           Settings.Maximum_Task_Seconds, Settings.Remediation_Attempts);
   S.Acquire_Exclusive_Lease (DB, "active-coordinator", Owner, Clock, Clock + Seconds (Duration), Generation, Status);
   Check;
   Held := True;
   Maintenance.Configure_Coordinator_Lease (Item, Owner, Generation, Duration);
   Maintenance.Verify_Integrated (Item, Arg (3), T (Selected), Status);
   Generation := Maintenance.Coordinator_Lease_Generation (Item);
   Check;
   S.Release_Lease (DB, "active-coordinator", Owner, Generation, Status);
   Check;
   Held := False;
   S.Read (DB, T (Selected), Row, Status);
   Check;
   Ada.Text_IO.Put_Line ("Registered verification " & T (Selected) & " " & T (Row.State));
   Require (Row.State = M.Verified'Image, "integrated work requires independent recovery");
   Close;
exception
   when others =>
      if Held then S.Release_Lease (DB, "active-coordinator", Owner, Generation, Local); end if;
      raise;
end Verify;
