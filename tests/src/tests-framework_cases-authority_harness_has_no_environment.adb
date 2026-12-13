with Model_Runner.Framework.Execution;

separate (Tests.Framework_Cases)
procedure Authority_Harness_Has_No_Environment (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Ex renames Model_Runner.Framework.Execution;
   Root : constant String := Dirs.Full_Name (Fresh ("authority-environment"));
   Output : constant String := Root & "/environment.txt";
   Ran : Ex.Outcome;
   Added : constant F.Name_Lists.Vector := ["AUTHORITY_MUST_NOT_INHERIT=yes", "PATH=/unavailable"];
begin
   if not Dirs.Exists ("/usr/bin/env") then
      Ex.Run_Harness
        ("", "/usr/bin/env", F.Name_Lists.Empty_Vector, Root, Output, 10, Ran, Empty_Environment => True);
      Assert (not Ran.Started or else Ran.Exit_Status /= 0,
              "authority silently used another launcher when the fixed system launcher was unavailable");
      return;
   end if;
   Ex.Run_Harness
     ("", "/usr/bin/env", F.Name_Lists.Empty_Vector, Root, Output, 10, Ran,
      Added => F.Name_Lists.To_Vector ("AUTHORITY_MUST_NOT_INHERIT=yes", 1));
   Assert (Ran.Started and then Ran.Exit_Status = 0 and then
           Ada.Strings.Fixed.Index (Read_Whole (Output), "AUTHORITY_MUST_NOT_INHERIT=yes") > 0,
           "ordinary harness no longer preserves its explicitly added environment");
   Ex.Run_Harness
     ("", "/usr/bin/env", F.Name_Lists.Empty_Vector, Root, Output, 10, Ran,
      Passed => "PATH,HOME", Added => Added, Empty_Environment => True);
   Assert (Ran.Started and then not Ran.Timed_Out and then Ran.Exit_Status = 0 and then Read_Whole (Output) = "",
           "authority harness inherited default or explicitly requested environment variables");
end Authority_Harness_Has_No_Environment;
