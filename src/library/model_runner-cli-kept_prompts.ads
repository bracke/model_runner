with Ada.Strings.Unbounded;

with Model_Runner.Agent;
with Model_Runner.Llama;

--  The prefill cache's files for /work sessions. Each /work run, each of
--  its helpers and a resumed run opened an empty session and read its
--  system text and tools again: on Inkling at about 17 tokens a second a
--  quarter of a task's time went to prompts read the same as the run
--  before. A session that starts empty now adopts the kept file whose
--  prompt begins most as its own does, and keeps its first turn for the
--  next, beside the files `run` keeps (Prefill_Slots).
package Model_Runner.CLI.Kept_Prompts is
   --  The prefill cache's files for /work sessions. Each /work run, each of
   --  its helpers and a resumed run opened an empty session and read its
   --  system text and tools again: on Inkling at about 17 tokens a second a
   --  quarter of a task's time went to prompts read the same as the run
   --  before. A session that starts empty now adopts the kept file whose
   --  prompt begins most as its own does, and keeps its first turn for the
   --  next, beside the files `run` keeps (Prefill_Slots).

   --  The files beside Base, the path Prefill_Slots.Base_Of names.
   --  @field Base Base path beside which reusable prefill-cache files are stored.
   type Disk_Store is new Model_Runner.Agent.Prompt_Store with record
      Base   : Ada.Strings.Unbounded.Unbounded_String;
      --  The file the session adopted, or empty.
      Loaded : Ada.Strings.Unbounded.Unbounded_String;
   end record;

   --  Adopt the valid kept prefix with the longest exact match to the new prompt.
   --  @param Self Disk cache and record of the adopted file.
   --  @param Source Prepared model whose identity and geometry the cache must match.
   --  @param Session Empty destination session receiving reusable prefix state.
   --  @param Prompt New prompt used for exact prefix matching.
   overriding procedure Restore
     (Self    : in out Disk_Store;
      Source  : Model_Runner.Llama.Model'Class;
      Session : in out Model_Runner.Llama.Session;
      Prompt  : String);

   --  Persist the reusable first-turn prompt state for a later matching session.
   --  @param Self Disk cache store.
   --  @param Source Prepared model identifying the session state.
   --  @param Session Session whose committed prefix is eligible for reuse.
   --  @param Prompt Exact prompt text associated with the prefix.
   overriding procedure Keep
     (Self    : in out Disk_Store;
      Source  : Model_Runner.Llama.Model'Class;
      Session : in out Model_Runner.Llama.Session;
      Prompt  : String);

end Model_Runner.CLI.Kept_Prompts;
