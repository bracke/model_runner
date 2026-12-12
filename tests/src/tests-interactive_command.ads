package Tests.Interactive_Command is
   --  Exercise the real interactive command, preserving the suite's settings on every exit.
   --  @param Restore_Settings Restore the caller's saved settings after the interactive session.
   procedure Check (Restore_Settings : not null access procedure);
end Tests.Interactive_Command;
