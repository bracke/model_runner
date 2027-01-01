--  Small native programs for exercising process, hook and verification paths.
package Fixture_Programs is
   type Action is
     (Clipboard, Error_Output, Both_Streams, Headers, Say, Diagnostic, Checkout, Quiet, Version_File, Exit_File,
      Pass, Check_Source, Numbered, Append_Source, Make_Report, Workspace, Verbose, Acceptance);
   --  What Install calls the program it is asked to put at Path: Path, with
   --  the host's .exe where a program needs one to be started by that name.
   --  @param Path Where the program is asked for.
   --  @return The file's path.
   function Installed (Path : String) return String;
   --  Put a copy of the fixture program at Installed (Path), which does Job.
   --  @param Path Where the program is asked for.
   --  @param Job What the copy does when it is run.
   --  @param Data What it prints, writes or looks for, as Job has it.
   --  @param As_Named The file is called exactly Path, as a git hook is.
   procedure Install (Path : String; Job : Action; Data : String := ""; As_Named : Boolean := False);
   --  Do the job this copy was installed for.
   procedure Run;
end Fixture_Programs;
