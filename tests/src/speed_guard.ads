--  The main models' generation rates held to what they were last recorded
--  at, on demand: `tests speed-guard`. Each entry of the ledger
--  (docs/speed-guard.txt) runs `tests speed` in a process of its own, so
--  it takes exactly the backend and drafting a plain speed run takes and
--  its model's memory goes with the process. A rate more than Tolerance
--  below the recorded one fails: the CPU pool's spin-budget change cost
--  every CPU model 9-11% and no test noticed.
package Speed_Guard is

   --  How far below the recorded rate a measured one may fall: this
   --  machine's background load moves a rate by about 5%.
   Tolerance : constant := 0.07;

   --  Run the ledger's entries.
   --
   --  @param Program This tests program, which runs each entry's speed.
   --  @param Ledger Path of the ledger.
   --  @param Only An entry's name, or "" for every one.
   --  @param Record_Them True to write the measured rates into the ledger.
   --  @param Anyway True to measure on a busy machine.
   --  @param Ok False where an entry fell below its recorded rate or failed to run.
   procedure Run
     (Program, Ledger, Only : String; Record_Them, Anyway : Boolean; Ok : out Boolean);

   --  The generation rate a speed run reported, from its summary line.
   --
   --  @param Said What the speed run printed.
   --  @return The tokens a second it gave as "generating (R t/s)", or a negative number where it gave none.
   function Generation_Rate (Said : String) return Long_Float;

end Speed_Guard;
