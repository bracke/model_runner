--  What the machine is busy with, for figures to carry.
--
--  A timing is a fact about a machine at a moment, and the moment is half of
--  it: the processor side of the comparisons this repository publishes has
--  moved by forty per cent between otherwise identical runs. A figure that
--  carries the load it was taken under can be compared with another; one
--  that does not has to be believed.
--
--  One reader, used by every tool that publishes a timing, because three
--  copies of it would be three things to keep in step and two of them would
--  drift.
--
--  Task safety: reads a file and returns a number; no state.
package Host_Load is

   --  The host's one-minute load average.
   --
   --  Zero where the host keeps no such number, which is honest as far as it
   --  goes and is why a tool that prints it should say where it came from: a
   --  zero means unknown, not quiet.
   --
   --  @return The load average, or zero.
   function Now return Long_Float;

   --  Processor time this program has used, in seconds.
   --
   --  Wall time says how long a run took and processor time says what it
   --  cost, and the two answer different questions: a worker count that
   --  buys six per cent of the wall for seventy per cent more processor
   --  time is a bad bargain that a wall figure alone calls a good one.
   --
   --  Here for the same reason the load is: it is a fact about this machine
   --  and this moment, read the same way, and a tool that publishes a
   --  timing should be able to publish both without binding a host call of
   --  its own. The README said this number was the one the tool could not
   --  produce, and it was right until this.
   --
   --  Zero where the host does not say, which is honest as far as it goes
   --  and is why a tool that prints it should say where it came from.
   --
   --  @return Processor seconds used by this process and its tasks, or zero.
   function Processor_Seconds return Long_Float;

   --  Decode Linux's user and system CPU counters without counting child
   --  faults or child CPU time. The parenthesized process name may itself
   --  contain spaces and closing parentheses.
   --  @param Line Complete /proc/PID/stat line.
   --  @return User plus system seconds, or zero for missing or invalid counters.
   function Processor_Seconds_Of (Line : String) return Long_Float;

   --  How warm the parts that do the work are, in degrees.
   --
   --  The processor and, where the host has one, the device: the highest of
   --  them, because a figure is as slow as whichever part was holding it
   --  up. Negative where the host exposes no such sensor, which is not the
   --  same as cold.
   --
   --  IT IS CARRIED AND NOT REFUSED ON, and that is a measurement rather
   --  than an oversight. The same 1419-token prompt was taken eighteen
   --  times as this part climbed from 50 to 87 degrees: the first reading,
   --  on a cold part, was 4.167 s, and every reading from 78 degrees upward
   --  was 4.50 to 4.61 -- flat, over nine degrees. So there is no
   --  temperature here at which a figure stops being worth publishing, and
   --  inventing one would be a bound with nothing behind it.
   --
   --  What the curve does say is that A COLD PART FLATTERS BY ABOUT EIGHT
   --  PER CENT for one reading. That is an argument for taking a batch warm
   --  or discarding its first reading, not for a gate, and it is why this
   --  is published beside every figure: a reading at 50 degrees and one at
   --  85 are not the same reading, and only one of them can be compared
   --  with the sitting before it.
   --
   --  @return The highest temperature of the parts that matter, in degrees,
   --    or a negative number where the host does not say.
   function Warmth return Long_Float;

   --  How many processors the host has, or zero where it does not say.
   --
   --  @return The processor count.
   function Processors return Natural;

   --  The load above which a figure is not worth publishing.
   --
   --  A TWENTIETH OF THE MACHINE, and it was one and a half until a
   --  measurement said what one and a half admits. A busy processor costs a
   --  parallel figure about its share of the machine: with one spinner on
   --  this eight-core part the 1419-token prompt read 5.08, 5.33 and 5.36
   --  seconds against 4.13, 4.48 and 4.53 alongside it -- NINETEEN PER
   --  CENT -- and the gate's own instrument read 1.05 busy processors,
   --  which is under one and a half. So the old bound let a fifth of a
   --  figure through, and it did: a whole batch of published readings was
   --  taken with a stray `tests check` on the machine and had to be thrown
   --  away.
   --
   --  A twentieth is the error one is willing to publish rather than a
   --  round number. The instrument counts the processors the host lists,
   --  which here is sixteen of eight cores, so a twentieth is 0.80 -- under
   --  the 1.05 one spinner reads, which is the point, and above the 0.07
   --  this machine idles at, which is the other point: a bound that refused
   --  an idle machine would refuse everything. Never less than a quarter of
   --  a processor, because a host with one or two of them would otherwise
   --  be unmeasurable.
   --
   --  Here rather than in one tool, because the rule is about figures and
   --  not about any one measurement: `tests benchmark` refused above this
   --  and `tests speed` did not, so the same machine was too busy for one
   --  set of published numbers and fine for another.
   --
   --  @return The bound, as a share of the machine's processors.
   function Too_Busy return Long_Float;

   --  Whether a figure taken at this load is worth publishing.
   --
   --  @param Load The load average, as Now reports it, where zero means the
   --    host keeps no such number.
   --  @return True when the load is low enough, or unknown.
   function Publishable (Load : Long_Float) return Boolean
   is (Load <= Too_Busy);

   --  Whether the machine is quiet enough to take a figure on, now.
   --
   --  This is the gate every tool asks; Publishable above is one of the two
   --  ways it answers, and is kept as the plain predicate of a number
   --  because a gate that depends on the machine cannot be tested and this
   --  one can.
   --
   --  **A load average lags in both directions**, and this was written
   --  after watching it do both. It is an average over the minute behind,
   --  so a machine that went idle the instant a run finished still reads
   --  two or three for minutes: every figure here is taken in a sitting of
   --  runs back to back, so the number the gate used to read was nearly
   --  always the *previous run's own load* decaying, and what the gate did
   --  was wait for arithmetic rather than for the machine -- a six-group
   --  re-measure spent most of its half hour that way. It lags the other
   --  way too, and that is the half that mattered: with eight spinners
   --  started on this machine the average was still 1.06 three seconds
   --  later, and the gate let the run through.
   --
   --  So the question goes to the processors: what share of them was busy
   --  over a fifth of a second just now. That is what the gate always meant
   --  -- is anything else running -- and it answers about now, in a fifth
   --  of a second, in both directions.
   --
   --  The bound is the same Too_Busy either way, once as an average of
   --  runnable processes and once as a count of busy processors, which is
   --  the same quantity over different windows.
   --
   --  A host that keeps no per-processor times falls back to Publishable of
   --  the load average, and is left exactly where it was before this
   --  existed.
   --
   --  @return True when a figure taken now is worth publishing.
   function Quiet_Enough return Boolean;

   --  The gate's verdict together with the number it reached it on.
   --
   --  Quiet_Enough answers the question; this answers it with its evidence,
   --  because a refusal naming a number the reader cannot square with the
   --  bound is worse than one naming none. The gate decides on the share of
   --  processors busy just now and the refusals used to print the minute's
   --  average beside it, so a machine turned away with one core spinning
   --  was told it was "at a load of 0.62, above the 1.50" -- two instruments
   --  in one sentence, and the one that decided was not the one shown.
   --
   --  One reading rather than two, because the sample behind the processor
   --  share costs a fifth of a second and a second call could disagree with
   --  the first: a message must name the number that actually refused.
   --
   --  @param Quiet True when a figure taken now is worth publishing.
   --  @param Reading The number the verdict was reached on.
   --  @param Processors True when Reading counts busy processors, False when
   --    it is the load average, which is what a host keeping no
   --    per-processor times leaves to decide on.
   procedure Look
     (Quiet      : out Boolean;
      Reading    : out Long_Float;
      Processors : out Boolean);

   --  Wait for the machine to be quiet enough to publish a figure from.
   --
   --  Every figure retaken this week came through a loop that polled the
   --  load and started the tool when it dropped -- a shell script outside
   --  the repository, which is both the wrong language for this project and
   --  the wrong place for a thing every measurement needs. The tools refused
   --  and exited; what a caller wanted was to be told when.
   --
   --  Polled rather than waited on, because there is nothing to wait on: the
   --  load average is a number in a file that other people's work moves.
   --  Once a second is often enough for a number that is an average over a
   --  minute.
   --
   --  @param Minutes How long to keep looking. Zero looks once.
   --  @param Say Called with each load seen, so a caller can show that it is
   --    waiting rather than hung. Not called at all when the first look
   --    succeeds.
   --  @return True when the machine went quiet, False when the time ran out.
   function Wait_For_Quiet
     (Minutes : Natural;
      Say     : access procedure (Load : Long_Float) := null) return Boolean;

   --  The whole gate a tool applies before it measures anything: wait if
   --  told to, refuse if the machine is busy and the caller did not say to
   --  go ahead, and say which of those happened.
   --
   --  Here rather than in each tool because it was in two of them and had
   --  begun to differ, which is what the paragraph at the top of this file
   --  warns about and did not prevent. `speed` waited or refused; `benchmark`
   --  did the same thing in its own words; and llama-bench, the other side
   --  of every comparison this repository publishes, went through no gate at
   --  all -- it is run by hand, and a reading of it taken while the machine
   --  was busy read half what a settled one did. `outside` runs it through
   --  this now, so both sides of a published ratio pass the same bound.
   --
   --  The messages go to standard error, because a caller's own output is
   --  the figure and this is about whether the figure may be taken.
   --
   --  @param Minutes How long to wait for the machine, or zero to look once.
   --  @param Anyway True where the caller wants the shape of an answer
   --    rather than a publishable one, which skips the gate entirely.
   --  @return True when measuring may go ahead.
   function Settle (Minutes : Natural; Anyway : Boolean) return Boolean;

end Host_Load;
