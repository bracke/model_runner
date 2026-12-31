--  Small native programs for exercising process, hook and verification paths.
package Fixture_Programs is
   type Action is
     (Clipboard, Error_Output, Both_Streams, Headers, Say, Diagnostic, Checkout, Quiet, Version_File, Exit_File,
      Pass, Check_Source, Numbered, Append_Source, Make_Report, Workspace, Verbose, Acceptance);
   procedure Install (Path : String; Job : Action; Data : String := "");
   procedure Run;
end Fixture_Programs;
