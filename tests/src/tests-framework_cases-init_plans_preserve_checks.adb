separate (Tests.Framework_Cases)
procedure Init_Plans_Preserve_Checks (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   Home : constant String := Dirs.Full_Name (Fresh ("init-check-plan-home"));
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;
   Original_Setting : constant String :=
     (if Ada.Environment_Variables.Exists ("MODEL_RUNNER_CONFIG")
      then Ada.Environment_Variables.Value ("MODEL_RUNNER_CONFIG") else "");
   Had_Setting : constant Boolean := Ada.Environment_Variables.Exists ("MODEL_RUNNER_CONFIG");

   procedure Restore is
   begin
      S.Close (Store);
      if Had_Setting then
         Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Original_Setting);
      else
         Ada.Environment_Variables.Clear ("MODEL_RUNNER_CONFIG");
      end if;
   end Restore;

   procedure Template (Name, Profile, Allowed : String) is
      Admissions : Unbounded_String;
      Start : Positive := Allowed'First;
   begin
      for Index in Allowed'First .. Allowed'Last + 1 loop
         if Index > Allowed'Last or else Allowed (Index) = ',' then
            Append (Admissions, "set execution.allowed = "
                    & Ada.Strings.Fixed.Trim (Allowed (Start .. Index - 1), Ada.Strings.Both) & LF);
            Start := Index + 1;
         end if;
      end loop;
      Put_File
        (Home & "/templates/" & Name & ".template",
         "template = " & Name & LF & "name = Check plan" & LF
         & "description = Inspect command admission before initialization" & LF
         & "version = 1" & LF
         & "task_kind analysis = notes?" & LF
         & "profile checks = " & Profile & LF
         & "scalar verification.default = checks" & LF & To_String (Admissions));
   end Template;

   function Initialize (Root, Name : String) return String is
      Said : constant String := Command_Output (Root, ["/init " & Name & " confirm=yes"]);
   begin
      Assert (Ada.Strings.Fixed.Index (Said, "MR-INTERNAL-") = 0,
              "initialization raised an internal diagnostic: " & Said);
      Assert (S.Is_Initialized (Root), "a valid initialization plan was not applied: " & Said);
      return Said;
   end Initialize;

   procedure Has (Said, Expected : String) is
   begin
      Assert (Ada.Strings.Fixed.Index (Said, Expected) > 0,
              "initialization did not explain " & Expected & LF & Said);
   end Has;

   procedure Profile_Is (Root, Expected : String) is
   begin
      S.Open (Store, Root, Recovery, Status);
      Assert (E.Is_Ok (Status), "initialized check plan did not reopen: " & Code_Of (Status));
      Assert (R.Get (Cf.Required (Store), "profile.checks") = Expected,
              "initialization silently replaced an authored verification profile");
      S.Close (Store);
   end Profile_Is;

   procedure Untouched (Root : String) is
   begin
      Assert (Read_Whole (Root & "/authored.txt") = "authored bytes" & LF,
              "an initialization warning changed an existing authored file");
      Assert (not Dirs.Exists (Root & "/executed.marker"),
              "planning a check executed it");
   end Untouched;

   procedure Prepare (Root : String) is
   begin
      Dirs.Create_Path (Root & "/src");
      Dirs.Create_Path (Root & "/tests");
      Put_File (Root & "/authored.txt", "authored bytes" & LF);
   end Prepare;
begin
   Dirs.Create_Path (Home & "/templates");
   Put_File (Home & "/settings.conf", "");
   Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Home & "/settings.conf");

   --  An Alire action in a directory with no crate would run its parent.
   --  The plan must retain the other checks while explaining that action.
   declare
      Root : constant String := Fresh ("init-check-no-crate");
      Profile : constant String := "root: echo root; nested in tests: alr build; other: echo other";
   begin
      Prepare (Root);
      Template ("no-crate", Profile, "alr, echo");
      declare
         Said : constant String := Initialize (Root, "no-crate");
      begin
         Has (Said, "alr build");
         Has (Said, "tests");
         Has (Said, "profile.checks");
      end;
      Profile_Is (Root, Profile);
      Untouched (Root);
      Assert (not Dirs.Exists (Root & "/tests/alire.toml"),
              "a warning manufactured a test crate to conceal the missing prerequisite");
   end;

   --  A real nested crate removes the missing-crate warning; its manifest
   --  remains byte-identical after native state initialization.
   declare
      Root : constant String := Fresh ("init-check-existing-crate");
      Profile : constant String := "nested in tests: alr build";
      Manifest : constant String := "name = ""owned_tests""" & LF & "version = ""1.0.0""" & LF;
   begin
      Prepare (Root);
      Put_File (Root & "/tests/alire.toml", Manifest);
      Template ("existing-crate", Profile, "alr");
      declare
         Said : constant String := Initialize (Root, "existing-crate");
      begin
         Assert (Ada.Strings.Fixed.Index (Said, "tests: COMMAND") = 0,
                 "a genuine test crate was reported as missing");
      end;
      Profile_Is (Root, Profile);
      Untouched (Root);
      Assert (Read_Whole (Root & "/tests/alire.toml") = Manifest,
              "initialization rewrote the nested crate's manifest");
   end;

   --  Missing programs are explained at planning time, with the original
   --  profile retained. No check is run to discover that it is absent.
   declare
      Root : constant String := Fresh ("init-check-missing-program");
      Program : constant String := "phase12-definitely-missing-check-7f38c9";
      Profile : constant String := "missing: " & Program & " tests";
   begin
      Prepare (Root);
      Assert (Hostkit.Process.Locate (Program) = "", "the missing-program fixture unexpectedly exists");
      Template ("missing-program", Profile, Program);
      declare
         Said : constant String := Initialize (Root, "missing-program");
      begin
         Has (Said, Program);
         Has (Said, "profile.checks");
      end;
      Profile_Is (Root, Profile);
      Untouched (Root);
   end;

   --  A shell expression needs shell authority even when its first
   --  executable is admitted. Printing a suggested repair grants nothing.
   declare
      Root : constant String := Fresh ("init-check-shell-authority");
      Profile : constant String := "compound: echo tests && echo executed.marker";
   begin
      Prepare (Root);
      Template ("shell-authority", Profile, "echo");
      declare
         Said : constant String := Initialize (Root, "shell-authority");
      begin
         Has (Said, "shell");
         Has (Said, "echo tests");
      end;
      Profile_Is (Root, Profile);
      S.Open (Store, Root, Recovery, Status);
      Assert (E.Is_Ok (Status), "shell-authority fixture did not reopen");
      Assert (R.Get (Cf.Required (Store), "scalar.execution.shell") /= "allowed",
              "displaying a repair suggestion enabled shell execution");
      S.Close (Store);
      Untouched (Root);
   end;

   --  Source documents and independently built packages are reported
   --  after initialization, without creating components or accepting work.
   declare
      Root : constant String := Fresh ("init-check-nested-documents");
      Profile : constant String := "inspect: echo tests";
      Document : constant String := "# Existing package" & LF & "This content belongs to its owner." & LF;
   begin
      Prepare (Root);
      Dirs.Create_Path (Root & "/packages/leaf");
      Put_File (Root & "/packages/leaf/package.json", "{""name"":""leaf""}" & LF);
      Put_File (Root & "/packages/leaf/README.md", Document);
      Put_File (Root & "/README.md", "# Existing project" & LF);
      Template ("nested-documents", Profile, "echo");
      declare
         Said : constant String := Initialize (Root, "nested-documents");
      begin
         Has (Said, "leaf");
         Has (Said, "reconfigure");
      end;
      Untouched (Root);
      Assert (Read_Whole (Root & "/packages/leaf/README.md") = Document,
              "initialization rewrote a nested package's document");
      S.Open (Store, Root, Recovery, Status);
      Assert (E.Is_Ok (Status) and then Tk.List (Store).Is_Empty,
              "an initialization advisory created or accepted a task");
      Assert (not Tk.Components (Store).Contains ("leaf"),
              "an initialization advisory silently adopted a nested package");
      Assert (S.Names (Store, F.Invocations_Area).Is_Empty,
              "planning initialization recorded an agent invocation");
      S.Close (Store);
   end;
   Restore;
exception
   when others =>
      Restore;
      raise;
end Init_Plans_Preserve_Checks;
