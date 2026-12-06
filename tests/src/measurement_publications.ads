--  Consistency of current published timings and their active evidence ledger.
package Measurement_Publications is

   --  @param Table Current README text, with historical observations kept elsewhere.
   --  @param Ledger Active measurement records; archived records do not qualify current claims.
   --  @return True when the device section either publishes no timings and has no active group,
   --    or publishes timings backed by exactly one device group and matching recorded numbers.
   function Device_Table_Consistent (Table, Ledger : String) return Boolean;

   --  Whether the no-adapter CPU figures held their floor: the figures are
   --  measured again whenever the engine's sources change, and a campaign
   --  passes against the frozen baseline even when it has fallen a sixth
   --  below the last one (the CPU pool's 9-11% generation regression did).
   --  The ledger's "# floor no_adapter: prefill P decode D" line is the
   --  floor; a regression has to be seen and the floor moved knowingly.
   --
   --  @param Table Current README text.
   --  @param Ledger The active measurement ledger (docs/measured-figures.txt).
   --  @return True when the floor line is there and every row of the README's no-adapter table
   --    publishes a current prefill and a current decode rate of at least 95% of the floor's;
   --    False when the floor or the table is missing or a figure cannot be read.
   function No_Adapter_Floor_Held (Table, Ledger : String) return Boolean;

end Measurement_Publications;
