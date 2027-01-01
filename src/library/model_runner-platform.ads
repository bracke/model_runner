with Interfaces;
--  Host services used by the presentation layer and the model loader.
--
--  This is the only part of the crate that talks to the operating system
--  beyond ordinary file input and output. It is deliberately small so that the
--  rest of the crate stays portable and testable: terminal detection, locale
--  discovery, environment access, executable location and read-only file
--  mapping.
--
--  Nothing here opens a network connection or starts a process.
--
--  Task safety: the operations are stateless queries and may be called from
--  any task.
package Model_Runner.Platform is
   --  Host services used by the presentation layer and the model loader.

   --  Report whether a standard stream is connected to a terminal.
   --
   --  @param Descriptor 0 for standard input, 1 for standard output, 2 for
   --    standard error.
   --  @return True when the descriptor refers to a terminal.
   function Is_Terminal (Descriptor : Natural) return Boolean;

   --  Report whether the NO_COLOR convention is active.
   --
   --  @return True when NO_COLOR is present in the environment.
   function No_Color_Requested return Boolean;

   --  Read an environment variable.
   --
   --  @param Name Variable name.
   --  @return Value, or an empty string when the variable is absent.
   function Environment_Value (Name : String) return String;

   --  Report whether an environment variable is present.
   --
   --  @param Name Variable name.
   --  @return True when the variable exists, even when its value is empty.
   function Environment_Exists (Name : String) return Boolean;

   --  The program search path this process was given (PATH), or "" where
   --  none was: read here, where the environment is read, for the checks
   --  that resolve a program by it.
   --
   --  @return The path as given.
   function Search_Path return String;

   --  The Hugging Face token from the environment, or an empty string when
   --  none is set. Sent to authorize a gated download. Read here, where the
   --  environment is reached, so the hub -- which is not -- need not.
   --
   --  @return The token, or an empty string.
   function Hub_Token return String;

   --  The proxy the environment names for HTTPS -- HTTPS_PROXY, or its
   --  lower-case spelling, or ALL_PROXY -- or an empty string for none.
   --  Read here, where the environment is reached, for the hub.
   --
   --  @return The proxy's URI as given, or an empty string.
   function Hub_Proxy return String;

   --  The hosts the environment says are reached without the proxy --
   --  NO_PROXY, or its lower-case spelling -- as given.
   --
   --  @return The comma-separated list, or an empty string.
   function Proxy_Bypass return String;

   --  Locale reported by the host, derived from LC_ALL then LANG.
   --
   --  @return Locale identifier, or an empty string when none is set.
   function Host_Locale return String;

   --  Whether standing instruction files are enabled. The
   --  MODEL_RUNNER_INSTRUCTIONS value "off" disables them.
   --
   --  @return False only when the environment explicitly disables them.
   function Standing_Instructions_Enabled return Boolean;

   --  Directory containing the running executable.
   --
   --  @return Absolute directory path, or an empty string when it cannot be
   --    determined.
   function Executable_Directory return String;

   --  Path of the message catalog.
   --
   --  Searched relative to the running executable first, so an installed copy
   --  works from any working directory, then relative to the current
   --  directory for a development tree. Once found, the absolute path is kept
   --  for the rest of the process, so a later change of working directory
   --  does not lose it.
   --
   --  @return Catalog path; the conventional relative path when none exists.
   function Catalog_Path return String;

   --  Where a program in Program_Directory finds its catalog: the directory
   --  above it in an installation's, a shared or the repository's layout;
   --  beside it in the same three; then the repository's layout in each
   --  directory further up, for a copy kept below bin/.
   --
   --  @param Program_Directory Directory holding the program.
   --  @return The catalog's path, or empty text where none is found.
   function Catalog_Path_For (Program_Directory : String) return String;

   --  Path of the settings file.
   --
   --  MODEL_RUNNER_CONFIG names it outright; otherwise it is
   --  <XDG_CONFIG_HOME>/model_runner/config where that is set, and
   --  <HOME>/.config/model_runner/config where only HOME is. Empty when no
   --  home is known, and then there is no settings file.
   --
   --  @return The path, or an empty string when none is known.
   function Config_File return String;

   --  Directory the prefill cache is kept in.
   --
   --  <XDG_CACHE_HOME>/model_runner/prefill where that is set, else
   --  <HOME>/.cache/model_runner/prefill. Empty when no home is known,
   --  and then nothing is cached.
   --
   --  @return The directory, or an empty string when none is known.
   function Cache_Directory return String;

   --  A cache file path for a key -- the key hashed, under Cache_Directory.
   --  Empty when there is no cache directory. The same key gives the same
   --  path, so a run keys the file by the model and the settings that must
   --  match for a cache to be reused.
   --
   --  @param Key What the cache is for.
   --  @return The path, or an empty string when there is no directory.
   function Cache_File (Key : String) return String;

   --  Which build of the program is running: the process-cached SHA-256 identity of the
   --  executable's complete contents. A saved state is the engine's arithmetic
   --  as it was, and a cache keyed without this was read back by the next
   --  build -- a fix to how a model is computed went on answering from the
   --  states the broken build had saved. Empty where the file cannot be read.
   --
   --  @return The stamp.
   function Program_Stamp return String;

   --  The same content-derived build stamp for a named executable. Measurement tools use
   --  this to key artifacts for the production program they exercise rather
   --  than for the separate measurement executable.
   --
   --  @param Path Executable file to identify.
   --  @return Its stamp, or empty text when it cannot be inspected.
   function Program_Stamp (Path : String) return String;

   --  Program_Stamp (Path), kept in the cache under the file's identity --
   --  volume, number, size and times -- and computed again only where that
   --  is not found: Program_Stamp hashes it as it does from this one.
   --
   --  @param Path Executable file to identify.
   --  @return Its stamp, or empty text when it cannot be inspected.
   function Kept_Stamp (Path : String) return String;

   --  A panel cache file path for a key: the key hashed, under the cache
   --  home's panels directory beside the prefill one. Empty when no home
   --  is known. The same key gives the same path, so a load keys the file
   --  by the model file and what says it has not changed.
   --
   --  @param Key What the panels are of.
   --  @return The path, or an empty string when there is no directory.
   function Panel_File (Key : String) return String;

   --  A prompt rows cache file path for a key: the key hashed, under the
   --  cache home's prompts directory beside the panels. Empty when no home
   --  is known. What a picture's text encoder made of a prompt, kept so the
   --  encoder need not be read again for it.
   --
   --  @param Key What the rows are of.
   --  @return The path, or an empty string when there is no directory.
   function Prompt_File (Key : String) return String;

   --  The most the prompt rows cache keeps, in bytes: a prompt's rows are a
   --  quarter of a megabyte, so a thousand prompts.
   Prompt_Cache_Most : constant := 256 * 1024 ** 2;

   --  The most the prefill cache and the panel cache each keep, in bytes.
   --  Neither was bounded: a run wrote its context and a load its panels,
   --  each to a file of its own, and on the machine this was built on the
   --  two had grown to 51 and 73 GB.
   Prefill_Cache_Most : constant := 8 * 1024 ** 3;
   --  Maximum byte allowance used for the host weight-panel cache.
   Panel_Cache_Most   : constant := 40 * 1024 ** 3;

   --  Mark a cache file used now, so Trim_Directory keeps it before files
   --  nobody has read for longer. Its modification time is what says so:
   --  a file read through a mapping changes no other time this sees.
   --  Nothing happens where the host will not set it.
   --
   --  @param Path The cache file.
   procedure Mark_Used (Path : String);

   --  Delete the files of Folder named by Pattern that were used longest
   --  ago, until those left hold at most Most bytes, never Keep. Only the
   --  cache's own names, because a panel file may be named into any
   --  directory. A file being written beside its final name ends in
   --  ".part" and is not counted or deleted. A file that will not go is
   --  passed over.
   --
   --  @param Folder The cache directory.
   --  @param Pattern The cache files' names, as Ada.Directories reads one.
   --  @param Most Bytes those files may keep.
   --  @param Keep A file kept whatever its age, or empty.
   --  @param Settled Only files last written at least this long ago go: a
   --    file another run is writing now is no leftover.
   procedure Trim_Directory
     (Folder  : String;
      Pattern : String;
      Most    : Long_Long_Integer;
      Keep    : String := "";
      Settled : Duration := 0.0);

   --  The model store: searched first for a model named without a path,
   --  where a download is written, and what models remove takes from.
   --
   --  MODEL_RUNNER_MODELS overrides it, then the settings file's
   --  models-dir. Otherwise it is ~/models where that folder is, else
   --  <XDG_DATA_HOME>/model_runner/models where that variable is set, and
   --  <HOME>/.local/share/model_runner/models where only HOME is. Empty
   --  when neither the override nor a home directory is known, which is
   --  when nothing is searched.
   --
   --  @return The directory, or an empty string when none is known.
   function Models_Directory return String;

   --  The conventional per-user model folder, ~/models, when it exists.
   --  This is the same platform-resolved directory considered by
   --  Models_Directory and Other_Models_Directory.
   --
   --  @return The directory; empty where no home model folder exists.
   function Home_Models_Directory return String;

   --  The other folder of models, searched after the store: the data
   --  home's models where ~/models is the store -- what was downloaded
   --  before ~/models was made -- and ~/models where the store is named
   --  elsewhere. A model there is found by its bare name, listed and
   --  offered as the store's are, but nothing is downloaded into it or
   --  removed from it.
   --
   --  @return The directory; empty where there is none, or it is the
   --    store itself.
   function Other_Models_Directory return String;

   --  Whether a file or folder is there. A name the host could not bear --
   --  a hub reference such as owner/model:Q4 on Windows, where asking for it
   --  is refused -- is not there.
   --
   --  @param Path The path to ask for.
   --  @return True when it exists.
   function Is_There (Path : String) return Boolean;

   --  Resolve a model name a caller typed to the file to open.
   --
   --  A name that exists as given is returned unchanged, so an absolute
   --  path, a relative path, and a name in the current directory are read
   --  exactly as before. A bare name that the current directory does not
   --  hold is looked for in Models_Directory, then Other_Models_Directory;
   --  found there, that path is returned. When neither has it the name is returned unchanged, so the
   --  failure that follows names what the caller typed.
   --
   --  @param Named The model path or name as given.
   --  @return The path to open.
   function Resolve_Model_Path (Named : String) return String;

   --  A path in the models directory for a file of this name, or an empty
   --  string when no models directory is known -- where a downloaded model
   --  is written so that a later run finds it by name.
   --
   --  @param Name The file name to place.
   --  @return The path, or an empty string when there is no directory.
   function Models_File (Name : String) return String;

   --  Directory a session named without a path is kept in.
   --
   --  MODEL_RUNNER_SESSIONS overrides it, and otherwise it sits beside the
   --  models, under model_runner's data home. Empty when no home is known.
   --
   --  @return The directory, or an empty string when none is known.
   function Sessions_Directory return String;

   --  Directory the conversations are kept in, each written as it goes so
   --  it can be taken up again (--continue, --resume).
   --
   --  MODEL_RUNNER_CONVERSATIONS overrides it, then conversations-dir in the
   --  settings file; otherwise it sits beside the models, under
   --  model_runner's data home. Empty when no home is known.
   --
   --  @return The directory, or an empty string when none is known.
   function Conversations_Directory return String;

   --  Resolve a session name a caller typed to the file to read or write.
   --
   --  As with a model, a name that carries a path is taken as one. A bare
   --  name to load is read from the current directory where it is there,
   --  else from Sessions_Directory. A bare name to save is written into
   --  Sessions_Directory, so a name saved is a name loaded.
   --
   --  @param Named The session path or name as given.
   --  @param For_Saving True to resolve where it will be written, False to
   --    resolve where it is read from.
   --  @return The path to open.
   function Resolve_Session_Path
     (Named : String; For_Saving : Boolean) return String;

   --  Where the project templates installed with the program are: a
   --  templates directory beside the message catalog's, so an installation
   --  keeps them in <prefix>/share/model_runner/templates and a checkout in
   --  resources/templates.
   --
   --  @return The directory, which may not exist.
   function Installed_Templates_Directory return String;

   --  Where the user's own project templates are: a templates directory
   --  beside the settings file.
   --
   --  @return The directory, which may not exist, or the empty string where
   --    there is no settings file's place.
   function User_Templates_Directory return String;

   --  The environment a project's checks are run with: PATH and HOME, and
   --  whichever of the named variables are set, as NAME=VALUE a line. The
   --  rest of this program's environment is not passed on.
   --
   --  @param Names More variables to pass, separated by commas.
   --  @return The assignments.
   function Passed_Environment (Names : String) return String;

   --  Make the directory a path is written into, and its parents, where
   --  they are not there. A path in a directory that exists, and one the
   --  directory cannot be made for, are both left to the write to report.
   --
   --  @param Path The file about to be written.
   procedure Ensure_Parent_Directory (Path : String);

   --  Number of processors usable by this process.
   --
   --  @return Processor count, at least 1.
   function Processor_Count return Positive;

   --  Number of physical cores, where the host says how its processors share
   --  them, and the processor count where it does not.
   --
   --  The two differ on a machine with simultaneous multithreading, where the
   --  operating system reports two processors for each core and they share one
   --  set of execution units. A worker on each of the two runs no faster than
   --  one worker on the core and costs twice the processor time, which is why
   --  the default worker count follows this rather than Processor_Count.
   --
   --  @return Core count, at least 1 and never above Processor_Count.
   function Core_Count return Positive;

   --  Bytes of memory the host has, or zero where it will not say.
   --
   --  What the command bounds a session by when the caller names no
   --  limit: a model's declared context is a training fact and not a
   --  sizing one -- a forty-thousand-token context is eight gigabytes of
   --  cache on a thirty-billion-parameter mixture, held on the host and
   --  again on a device -- and a session that would take most of the
   --  machine is better refused with both numbers than started.
   --
   --  @return Bytes, or 0 when the host cannot be asked.
   function Physical_Memory return Interfaces.Unsigned_64;

   --  Bytes the host could hand out now without swapping, where it will
   --  say: the room a device budget on a part sharing the host's memory has
   --  to stay inside.
   --
   --  @return Bytes, or 0 when the host cannot be asked.
   function Available_Memory return Interfaces.Unsigned_64;

   --  Bytes free on the filesystem that holds a path, or zero where the
   --  host will not say -- what a download checks it has room for before it
   --  starts, rather than discovering halfway that it has not.
   --
   --  The path need not exist; its directory is asked about, so a file
   --  about to be written is sized against the volume it will land on.
   --
   --  @param Path A path on the volume to ask about.
   --  @return Bytes free, or 0 when the host cannot be asked.
   function Free_Disk_Space (Path : String) return Interfaces.Unsigned_64;

   --  Whether this processor offers the wider vector instructions -- the
   --  per-lane variable shift and the gather -- that four of the fifteen
   --  quantized formats decode faster with.
   --
   --  False where the host says no and where it cannot be asked, which are
   --  the same answer to a caller: the baseline decoders run every format
   --  either way, and the four are between a third and four fifths slower
   --  without the instructions rather than wrong.
   --
   --  @return True only where the host says so plainly.
   function Wide_Vectors return Boolean;

   --  Whether this processor offers the byte dot product -- the instruction
   --  that multiplies four eight-bit pairs into one thirty-two bit lane.
   --
   --  A separate question from the one above and a narrower one: every
   --  processor that has this has the wider lanes as well, and the
   --  compilation reaching for it is built for the whole instruction set
   --  that carries it rather than the one instruction.
   --
   --  False where the host says no and where it cannot be asked. The
   --  sixteen-bit path computes the same products to the bound the
   --  conformance sweep states either way.
   --
   --  @return True only where the host says so plainly.
   function Byte_Products return Boolean;

   --  Whether native BF16 conversion/dot instructions and their vector state are available.
   --  @return False on an incomplete CPU or operating-system feature set.
   function Brain_Products return Boolean;

   --  Whether an idle worker may wait at low power on a watched line
   --  (MONITORX and MWAITX), rather than spin. Asked once by the worker
   --  pool; False wherever the host does not say so plainly.
   --
   --  @return True where the processor has the pair.
   function Low_Power_Waits return Boolean;

   --  The host this build targets, as hostkit reports it.
   --
   --  Asked rather than inferred. The engine has one behaviour that differs
   --  by host -- whether the model file can be memory mapped -- and a reader
   --  told only "mapping unavailable" cannot tell a policy from a platform.
   --
   --  @return "linux", "macos", "windows", or "unsupported".
   function Host_Name return String;

end Model_Runner.Platform;
