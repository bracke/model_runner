with Ada.Text_IO; use Ada.Text_IO;
with Driver_Support; use Driver_Support;

--  Run by the guest's init after dropping privileges and changing to /work/tests.
procedure Guest_Cases is
   Cases : constant Args :=
     [U ("paired agent campaigns : OS isolation protects verifiers"),
      U ("paired agent campaigns : resume binds every attempt"),
      U ("local supervised adapter learning : learning attempts cannot see sibling solutions"),
      U ("local supervised adapter learning : hidden workspaces"),
      U ("the project state : only what the policy"),
      U ("local supervised adapter learning : custom source scopes"),
      U ("the project state : qualified integration requires")];
begin
   Require (D.Current_Directory = "/work/tests" and then Capture ("id", [U ("-u")]) = "1000",
            "expected the unprivileged guest account");
   Run ("/usr/bin/bwrap", Words ("--unshare-all --ro-bind / / -- /usr/bin/true"));
   for I in Cases'Range loop
      Put_Line (Str (Cases (I)));
      if Status ("./bin/tests", Words ("test --only") & Cases (I), "/tmp/result", True) /= 0 then
         Run ("head", Words ("-c 1500 /tmp/result"));
         raise Program_Error with "guest case failed";
      end if;
      Run ("grep", [U ("-E"), U ("^Successful Tests: +1$"), U ("/tmp/result")]);
      if I = 1 then
         Require (not D.Exists ("obj/campaign-tests"), "campaign cleanup failed");
      elsif I = 3 then
         Run ("test", [U ("-f"), U ("obj/learning-tests/attempt-isolation/campaign/" &
                                      "edit-51-adapted/attempts/trial-edit/allowed.txt")]);
      end if;
   end loop;
end Guest_Cases;
