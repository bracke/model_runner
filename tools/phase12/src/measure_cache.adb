with Ada.Environment_Variables;
with Driver_Support; use Driver_Support;
with Private_Build; use Private_Build;

procedure Measure_Cache is
   package Env renames Ada.Environment_Variables;
   Mode : constant String := Arg (1, "smoke");
   Tools : constant String := "/tmp/alire-settings/cache/toolchains";
   Cache : constant String := "/tmp/measurement-cache";
begin
   Prepare;
   Require (Mode in "smoke" | "release" and then Arg (2) = "" and then
            Env.Value ("ALIRE_SETTINGS_DIR") = "/tmp/alire-settings" and then
            Status ("test", [U ("!"), U ("-w"), U (Tools)]) = 0, "private settings required");
   Run ("alr", Words ("settings --global --set toolchain.dir") & U (Tools));
   Run ("alr", Words ("settings --global --set cache.dir") & U (Cache));
   D.Create_Path (Cache & "/releases");
   Copy ("/tmp/alire-settings/cache/releases/aunit_26.0.0_b882e96a", Cache & "/releases");
   Stage (2);
   D.Set_Directory ("/tmp/ada_quality_summary/tests");
   Run ("alr", Words ("-n update"));
   if Mode = "smoke" then
      Run ("alr", Words ("-n exec -- gprbuild -P ada_quality_summary_tests.gpr -p -q -j4 -c -u aqs_suite.adb"));
   else
      D.Create_Path ("/tmp/i18n/cldr/regen_tool");
      for Ext of Split ("adb gpr") loop
         Copy (Source & "/../i18n/cldr/regen_tool/regenerate." & Ext, "/tmp/i18n/cldr/regen_tool");
      end loop;
      Env.Clear ("GPR_PROJECT_PATH");
      Run ("alr", Words ("-n exec -- gprbuild -q -j8 -p -P ada_quality_summary_tests.gpr"));
      D.Set_Directory ("..");
      Run ("./tests/bin/aqs_coverage", []);
      Run ("grep", Words ("-Fxq complete=true coverage/gcov-summary.txt"));
      Run ("./tests/bin/check_all", []);
   end if;
end Measure_Cache;
