with Hostkit.Path_Text;
with Ada.Calendar;
with Ada.Calendar.Formatting;
with Ada.Strings.Fixed;
with GNAT.OS_Lib;
with Ada.Strings.Unbounded;
with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Streams;
with Ada.Streams.Stream_IO;
with System.Multiprocessors;

with CryptoLib.Hashes;

with Hostkit.Fs;
with Hostkit.Host;
with Hostkit.Metadata;
with Hostkit.System_Memory;

with Model_Runner.Platform.Instructions;
with Model_Runner.Platform.Topology;
with Model_Runner.Race_Points;
with Model_Runner.Text;

with Ada.Containers;
with Ada.Containers.Vectors;
with Ada.Strings.Hash;

with Model_Runner.Config;

package body Model_Runner.Platform is

   use type Hostkit.Host.Kind;

   --  A native Windows process inherits a semicolon-separated PATH even
   --  though GNAT's MinGW tools expose ':' as their path-list separator.
   Native_Path_Separator : constant Character :=
     (if Hostkit.Host.Current = Hostkit.Host.Windows then ';'
      else GNAT.OS_Lib.Path_Separator);

   -----------------
   -- Is_Terminal --
   -----------------

   --  Asked through hostkit rather than by importing isatty here. The C name
   --  is spelled _isatty on Windows and the console is asked about through
   --  GetConsoleMode instead, so an import by that name is a POSIX assumption
   --  wearing a portable-looking coat. hostkit keeps one body per host.
   function Is_Terminal (Descriptor : Natural) return Boolean is
   begin
      return Hostkit.Host.Is_Terminal
        (case Descriptor is
            when 0 => Hostkit.Host.Standard_Input,
            when 1 => Hostkit.Host.Standard_Output,
            when others => Hostkit.Host.Standard_Error);
   end Is_Terminal;

   ---------------------------
   -- No_Color_Requested --
   ---------------------------

   function No_Color_Requested return Boolean
   is (Environment_Exists ("NO_COLOR"));

   -------------------------
   -- Environment_Value --
   -------------------------

   function Environment_Value (Name : String) return String is
   begin
      if Ada.Environment_Variables.Exists (Name) then
         return Ada.Environment_Variables.Value (Name);
      else
         return "";
      end if;
   exception
      when others =>
         return "";
   end Environment_Value;

   --  One of the base directories the XDG specification names, as it says
   --  to read it: a relative value is invalid and is ignored, so that the
   --  default under HOME is used -- one relative to wherever the program
   --  happened to start put a cache there, and a trim that compared names
   --  never found the file it was keeping.
   function XDG_Value (Name : String) return String is
      Value : constant String := Environment_Value (Name);
   begin
      return (if Value /= "" and then GNAT.OS_Lib.Is_Absolute_Path (Value)
              then Value else "");
   end XDG_Value;

   --------------------------
   -- Environment_Exists --
   --------------------------

   function Search_Path return String
   is (if Environment_Exists ("PATH") then Environment_Value ("PATH") else "");

   function Environment_Exists (Name : String) return Boolean is
   begin
      return Ada.Environment_Variables.Exists (Name);
   exception
      when others =>
         return False;
   end Environment_Exists;

   --  Native Windows processes are not required to receive HOME;
   --  USERPROFILE is their corresponding per-user directory.
   function Home_Directory return String is
     (if Environment_Value ("HOME") /= "" then Environment_Value ("HOME")
      elsif Hostkit.Host.Current = Hostkit.Host.Windows
        then Environment_Value ("USERPROFILE")
      else "");

   ---------------
   -- Hub_Token --
   ---------------

   function Hub_Token return String is
   begin
      return Environment_Value ("HF_TOKEN");
   end Hub_Token;

   ---------------
   -- Hub_Proxy --
   ---------------

   function Hub_Proxy return String is
      Upper_Name : constant String := Environment_Value ("HTTPS_PROXY");
      Lower_Name : constant String := Environment_Value ("https_proxy");
      Every      : constant String := Environment_Value ("ALL_PROXY");
   begin
      return (if Upper_Name /= "" then Upper_Name
              elsif Lower_Name /= "" then Lower_Name
              else Every);
   end Hub_Proxy;

   ------------------
   -- Proxy_Bypass --
   ------------------

   function Proxy_Bypass return String is
      Upper_Name : constant String := Environment_Value ("NO_PROXY");
   begin
      return (if Upper_Name /= "" then Upper_Name
              else Environment_Value ("no_proxy"));
   end Proxy_Bypass;

   -----------------
   -- Host_Locale --
   -----------------

   function Host_Locale return String is
      All_Locales : constant String := Environment_Value ("LC_ALL");
      Language    : constant String := Environment_Value ("LANG");
   begin
      --  The environment first, because a variable somebody set is a
      --  statement about what they want, and on POSIX it is the only answer
      --  there is.
      if All_Locales /= "" then
         return All_Locales;
      elsif Language /= "" then
         return Language;
      end if;

      --  Then the host itself. Windows keeps a user locale and answers it;
      --  POSIX has no such call and hostkit says so with an empty string,
      --  meaning "ask the environment" rather than "no locale" -- which is
      --  what was just done. Reading only LC_ALL and LANG meant this crate
      --  never found a Windows user's locale at all: neither is set there, so
      --  it fell through to the default and their own language was never
      --  looked for.
      return Hostkit.Host.Native_Locale;
   exception
      when others =>
         return "";
   end Host_Locale;

   -----------------------------------
   -- Standing_Instructions_Enabled --
   -----------------------------------

   function Standing_Instructions_Enabled return Boolean
   is (Environment_Value ("MODEL_RUNNER_INSTRUCTIONS") /= "off");

   ---------------
   -- Host_Name --
   ---------------

   function Host_Name return String
   is (Model_Runner.Text.To_Lower
         (Hostkit.Host.Kind'Image (Hostkit.Host.Current)));

   ---------------------------
   -- Executable_Directory --
   ---------------------------

   function Executable_Directory return String is
   begin
      --  Asked of hostkit, which knows both where each host keeps the answer
      --  -- /proc/self/exe, _NSGetExecutablePath, GetModuleFileName -- and
      --  how to take the directory off it. Taking it off here would be this
      --  crate deciding what a path looks like, which is the question hostkit
      --  exists to answer.
      --
      --  Empty is hostkit declining to guess rather than an error; the caller
      --  falls back to looking beside the working directory.
      return Hostkit.Fs.Own_Executable_Directory;
   exception
      when others =>
         return "";
   end Executable_Directory;

   --  Where the catalog was found, as an absolute path, once it was: the
   --  installation does not move while the program runs, and the working
   --  directory does -- a session started below a project's top moves to
   --  it, and a catalog found beside the directory the program was started
   --  from was then looked for beside the top instead and not found, and
   --  /init offered no templates. Found once, it is where it was found.
   protected Found_Catalog is
      function Value return String;
      procedure Keep (Path : String);
   private
      Held : Ada.Strings.Unbounded.Unbounded_String;
   end Found_Catalog;

   protected body Found_Catalog is
      function Value return String is (Ada.Strings.Unbounded.To_String (Held));

      procedure Keep (Path : String) is
      begin
         Held := Ada.Strings.Unbounded.To_Unbounded_String (Path);
      end Keep;
   end Found_Catalog;

   function Searched_Catalog_Path return String;

   function Catalog_Path_For (Program_Directory : String) return String is
      function Under (Base : String; Part : String) return String
        renames Hostkit.Fs.Join;

      function Existing (Path : String) return String is
        (if Path /= "" and then Ada.Directories.Exists (Path) then Path else "");

      Conventional : constant String :=
        Under (Under ("resources", "messages"), "catalog.txt");
      Installed_Tail : constant String :=
        Under (Under (Under ("share", Model_Runner.Program_Name), "messages"), "catalog.txt");
      Shared_Tail : constant String :=
        Under (Under ("share", Model_Runner.Program_Name), Conventional);

      --  One directory's three layouts: an installation's, a shared one's,
      --  and the repository's.
      function In_Layouts (Prefix : String) return String is
         Installed : constant String := Existing (Under (Prefix, Installed_Tail));
         Shared    : constant String := Existing (Under (Prefix, Shared_Tail));
      begin
         return (if Installed /= "" then Installed
                 elsif Shared /= "" then Shared
                 else Existing (Under (Prefix, Conventional)));
      end In_Layouts;

      Prefix : Ada.Strings.Unbounded.Unbounded_String;
   begin
      if Program_Directory = "" then
         return "";
      end if;

      --  The directory above the program's first, as an installation or
      --  the repository has it (bin/ beside share/ or resources/).
      Prefix := Ada.Strings.Unbounded.To_Unbounded_String
        (Ada.Directories.Containing_Directory (Program_Directory));
      declare
         Found : constant String := In_Layouts (Ada.Strings.Unbounded.To_String (Prefix));
      begin
         if Found /= "" then
            return Found;
         end if;
      end;

      --  Then beside the program itself: a copy carried with its catalog.
      declare
         Found : constant String := In_Layouts (Program_Directory);
      begin
         if Found /= "" then
            return Found;
         end if;
      end;

      --  Then each directory further up, for a copy kept below the
      --  program's own bin/ (bin/runner-N/model_runner): it found nothing
      --  and printed every message by its name.
      for Level in 1 .. 16 loop
         declare
            Here : constant String := Ada.Strings.Unbounded.To_String (Prefix);
            Up   : constant String := Ada.Directories.Containing_Directory (Here);
         begin
            exit when Up = Here or else Up = "";
            Prefix := Ada.Strings.Unbounded.To_Unbounded_String (Up);
            declare
               Found : constant String := Existing (Under (Up, Conventional));
            begin
               if Found /= "" then
                  return Found;
               end if;
            end;
         end;
      end loop;
      return "";
   exception
      when others =>
         return "";
   end Catalog_Path_For;

   function Catalog_Path return String is
      Known : constant String := Found_Catalog.Value;
   begin
      if Known /= "" then
         return Known;
      end if;
      declare
         Searched : constant String := Searched_Catalog_Path;
      begin
         if Ada.Directories.Exists (Searched) then
            declare
               Absolute : constant String := Ada.Directories.Full_Name (Searched);
            begin
               Found_Catalog.Keep (Absolute);
               return Absolute;
            end;
         end if;
         return Searched;
      end;
   exception
      when others =>
         return Searched_Catalog_Path;
   end Catalog_Path;

   --  The search Catalog_Path makes when it has not found the catalog yet.
   function Searched_Catalog_Path return String is
      Directory : constant String := Executable_Directory;

      --  Joined by hostkit, which writes the separator this host writes.
      --  Concatenating one here worked on the hosts it was tried on and was
      --  still this crate deciding what a path looks like.
      function Under (Base : String; Part : String) return String
        renames Hostkit.Fs.Join;

      function Existing (Path : String) return String is
      begin
         if Path /= "" and then Ada.Directories.Exists (Path) then
            return Path;
         else
            return "";
         end if;
      end Existing;

      --  Where the repository keeps the catalog, looked for from the
      --  current directory when nothing near the program has it.
      Conventional : constant String :=
        Under (Under ("resources", "messages"), "catalog.txt");
   begin
      if Directory /= "" then
         declare
            Found : constant String := Catalog_Path_For (Directory);
         begin
            if Found /= "" then
               return Found;
            end if;
         end;
      end if;

      declare
         Local : constant String := Existing (Conventional);
         Above : constant String :=
           Existing
             (Under (Ada.Directories.Containing_Directory
                       (Ada.Directories.Current_Directory),
                     Conventional));
      begin
         if Local /= "" then
            return Local;
         elsif Above /= "" then
            return Above;
         end if;
      end;

      return Conventional;
   exception
      when others =>
         return Conventional;
   end Searched_Catalog_Path;

   ------------------------
   -- Passed_Environment --
   ------------------------

   function Passed_Environment (Names : String) return String is
      Result : Ada.Strings.Unbounded.Unbounded_String;
      Start  : Natural := Names'First;

      --  The search path's absolute directories alone: an empty entry or
      --  a relative one is wherever the check runs, which is the work's.
      function Absolute_Only (Search : String) return String is
         Kept : Ada.Strings.Unbounded.Unbounded_String;
         From : Positive := Search'First;

         --  The policy runner starts programs through Git's MSYS env.exe on
         --  native Windows.  env and the sh it starts expect a POSIX path
         --  list; handing them the native semicolon-separated value lets the
         --  first program start by its resolved absolute name, but leaves its
         --  children (grep, touch, git, ...) impossible to find.
         function For_Environment (Folder : String) return String is
            Result : String := Folder;
         begin
            if Hostkit.Host.Current /= Hostkit.Host.Windows then
               return Folder;
            end if;
            for C of Result loop
               if C = '\' then
                  C := '/';
               end if;
            end loop;
            if Result'Length >= 3 and then Result (Result'First + 1) = ':'
              and then Result (Result'First + 2) = '/'
            then
               return "/" & Result (Result'First) & Result (Result'First + 2 .. Result'Last);
            end if;
            return Result;
         end For_Environment;

         Passed_Separator : constant Character :=
           (if Hostkit.Host.Current = Hostkit.Host.Windows then ':'
            else Native_Path_Separator);
      begin
         for Index in Search'First .. Search'Last + 1 loop
            if Index > Search'Last or else Search (Index) = Native_Path_Separator then
               declare
                  Folder : constant String := Search (From .. Index - 1);
               begin
                  if Folder /= ""
                    and then (GNAT.OS_Lib.Is_Absolute_Path (Folder)
                              or else (Hostkit.Host.Current = Hostkit.Host.Windows
                                       and then Folder'Length >= 3
                                       and then Folder (Folder'First + 1) = ':'
                                       and then Folder (Folder'First + 2) in '/' | '\'))
                  then
                     if Ada.Strings.Unbounded.Length (Kept) > 0 then
                        Ada.Strings.Unbounded.Append (Kept, Passed_Separator);
                     end if;
                     Ada.Strings.Unbounded.Append (Kept, For_Environment (Folder));
                  end if;
               end;
               From := Index + 1;
            end if;
         end loop;
         return Ada.Strings.Unbounded.To_String (Kept);
      end Absolute_Only;

      procedure Pass (Name : String) is
      begin
         if Name /= "" and then Environment_Exists (Name) then
            Ada.Strings.Unbounded.Append
              (Result, Name & "="
                 & (if Name = "PATH" then Absolute_Only (Environment_Value (Name))
                    else Environment_Value (Name))
                 & ASCII.LF);
         end if;
      end Pass;
   begin
      Pass ("PATH");
      Pass ("HOME");
      for Index in Names'First .. Names'Last + 1 loop
         if Index > Names'Last or else Names (Index) = ',' then
            declare
               Name : constant String :=
                 Ada.Strings.Fixed.Trim (Names (Start .. Index - 1), Ada.Strings.Both);
            begin
               if Name not in "PATH" | "HOME" then
                  Pass (Name);
               end if;
            end;
            Start := Index + 1;
         end if;
      end loop;
      return Ada.Strings.Unbounded.To_String (Result);
   end Passed_Environment;

   -----------------------------------
   -- Installed_Templates_Directory --
   -----------------------------------

   function Installed_Templates_Directory return String is
      Messages : constant String :=
        Ada.Directories.Containing_Directory (Catalog_Path);
   begin
      return Hostkit.Fs.Join
               (Ada.Directories.Containing_Directory (Messages), "templates");
   exception
      when others =>
         return Hostkit.Fs.Join ("resources", "templates");
   end Installed_Templates_Directory;

   ------------------------------
   -- User_Templates_Directory --
   ------------------------------

   function User_Templates_Directory return String is
      Settings : constant String := Config_File;
   begin
      if Settings = "" then
         return "";
      end if;
      return Hostkit.Fs.Join
               (Ada.Directories.Containing_Directory (Settings), "templates");
   exception
      when others =>
         return "";
   end User_Templates_Directory;

   -----------------
   -- Config_File --
   -----------------

   function Config_File return String is
      function Under (Base : String; Part : String) return String
        renames Hostkit.Fs.Join;

      Override    : constant String := Environment_Value ("MODEL_RUNNER_CONFIG");
      Config_Home : constant String := XDG_Value ("XDG_CONFIG_HOME");
      Home        : constant String := Home_Directory;
   begin
      if Override /= "" then
         return Override;
      elsif Config_Home /= "" then
         return Under (Under (Config_Home, Model_Runner.Program_Name), "config");
      elsif Home /= "" then
         return Under
                  (Under (Under (Home, ".config"), Model_Runner.Program_Name),
                   "config");
      else
         return "";
      end if;
   exception
      when others =>
         return "";
   end Config_File;

   ---------------------
   -- Cache_Directory --
   ---------------------

   function Cache_Directory return String is
      function Under (Base : String; Part : String) return String
        renames Hostkit.Fs.Join;

      Cache_Home : constant String := XDG_Value ("XDG_CACHE_HOME");
      Home       : constant String := Home_Directory;
   begin
      if Cache_Home /= "" then
         return Under (Under (Cache_Home, Model_Runner.Program_Name), "prefill");
      elsif Home /= "" then
         return Under
                  (Under (Under (Home, ".cache"), Model_Runner.Program_Name),
                   "prefill");
      else
         return "";
      end if;
   exception
      when others =>
         return "";
   end Cache_Directory;

   ----------------
   -- Cache_File --
   ----------------

   function Cache_File (Key : String) return String is
      Dir : constant String := Cache_Directory;
   begin
      if Dir = "" then
         return "";
      end if;
      declare
         Image : constant String :=
           Ada.Containers.Hash_Type'Image (Ada.Strings.Hash (Key));
      begin
         return Hostkit.Fs.Join
                  (Dir, Image (Image'First + 1 .. Image'Last) & ".kv");
      end;
   exception
      when others =>
         return "";
   end Cache_File;

   ----------------
   -- Panel_File --
   ----------------

   function Panel_File (Key : String) return String is
      Prefill : constant String := Cache_Directory;
   begin
      if Prefill = "" then
         return "";
      end if;
      declare
         Image : constant String :=
           Ada.Containers.Hash_Type'Image (Ada.Strings.Hash (Key));
      begin
         return Hostkit.Fs.Join
                  (Hostkit.Fs.Join
                     (Ada.Directories.Containing_Directory (Prefill),
                      "panels"),
                   Image (Image'First + 1 .. Image'Last) & ".panels");
      end;
   exception
      when others =>
         return "";
   end Panel_File;

   -----------------
   -- Prompt_File --
   -----------------

   function Prompt_File (Key : String) return String is
      Prefill : constant String := Cache_Directory;
   begin
      if Prefill = "" then
         return "";
      end if;
      declare
         Image : constant String :=
           Ada.Containers.Hash_Type'Image (Ada.Strings.Hash (Key));
      begin
         return Hostkit.Fs.Join
                  (Hostkit.Fs.Join
                     (Ada.Directories.Containing_Directory (Prefill),
                      "prompts"),
                   Image (Image'First + 1 .. Image'Last) & ".rows");
      end;
   exception
      when others =>
         return "";
   end Prompt_File;

   ---------------
   -- Mark_Used --
   ---------------

   procedure Mark_Used (Path : String) is
      use type Ada.Calendar.Time;

      Now : constant Long_Long_Integer :=
        Long_Long_Integer
          (Ada.Calendar.Clock
           - Ada.Calendar.Formatting.Time_Of
               (1970, 1, 1, 0, 0, 0, Time_Zone => 0));
   begin
      --  Not set is no worse than before: the file is merely trimmed as
      --  if it had not been used.
      if Path /= ""
        and then not Hostkit.Metadata.Set_File_Times (Path, Now, Now)
      then
         return;
      end if;
   exception
      when others =>
         null;
   end Mark_Used;

   --------------------
   -- Trim_Directory --
   --------------------

   procedure Trim_Directory
     (Folder  : String;
      Pattern : String;
      Most    : Long_Long_Integer;
      Keep    : String := "";
      Settled : Duration := 0.0)
   is
      use Ada.Directories;
      Now : constant Ada.Calendar.Time := Ada.Calendar.Clock;
      use type Ada.Calendar.Time;

      type Found is record
         Name : Ada.Strings.Unbounded.Unbounded_String;
         Used : Ada.Calendar.Time;
         Size : Long_Long_Integer;
      end record;

      --  Every file, however many: held to the first 4,096 found, a
      --  prefill cache of 9,421 counted a third of its bytes and grew
      --  to 12 GB past its 8.
      package Found_Lists is new Ada.Containers.Vectors (Positive, Found);
      function Older (Left, Right : Found) return Boolean
      is (Left.Used < Right.Used);
      package By_Use is new Found_Lists.Generic_Sorting (Older);
      List  : Found_Lists.Vector;
      Total : Long_Long_Integer := 0;
      Look  : Search_Type;
      Item  : Directory_Entry_Type;

      --  The file kept, and each the search finds, named in full, every
      --  doubled separator and dot gone. Compared as given, a cache under a
      --  relative folder, or one with a doubled separator, never matched
      --  what it was, and the file just written was the first to go.
      function Full (Path : String) return String is
      begin
         return (if Path = "" then "" else Full_Name (Path));
      exception
         when others =>
            return Path;
      end Full;
      Kept : constant String := Full (Keep);
   begin
      if Folder = "" or else not Exists (Folder) then
         return;
      end if;

      Start_Search
        (Look, Folder, Pattern, [Ordinary_File => True, others => False]);
      while More_Entries (Look) loop
         Get_Next_Entry (Look, Item);
         declare
            Name : constant String := Full_Name (Item);
         begin
            if Name'Length < 5
              or else Name (Name'Last - 4 .. Name'Last) /= ".part"
            then
               List.Append
                 (Found'(Ada.Strings.Unbounded.To_Unbounded_String (Name),
                   Modification_Time (Item),
                   Long_Long_Integer (Size (Item))));
               Total := Total + List.Last_Element.Size;
            end if;
         end;
      end loop;
      End_Search (Look);

      --  Used longest ago first.
      By_Use.Sort (List);
      for Each of List loop
         exit when Total <= Most;
         declare
            Name : constant String :=
              Ada.Strings.Unbounded.To_String (Each.Name);
         begin
            --  Aged only where an age was asked: Mark_Used stamps a whole
            --  second, which can be half of one ahead of the clock.
            if Full (Name) /= Kept
              and then (Settled = 0.0 or else Now - Each.Used >= Settled)
            then
               Delete_File (Name);
               Total := Total - Each.Size;
            end if;
         exception
            when others =>
               null;
         end;
      end loop;
   exception
      when others =>
         null;
   end Trim_Directory;

   ---------------------
   -- Data_Directory --
   ---------------------

   --  A directory under model_runner's data home, named by an override
   --  variable when it is set, else <XDG_DATA_HOME or ~/.local/share>/
   --  model_runner/<Leaf>. Empty when neither the override nor a home is
   --  known.
   function Data_Directory
     (Override_Var : String; Config_Key : String; Leaf : String)
      return String
   is
      function Under (Base : String; Part : String) return String
        renames Hostkit.Fs.Join;

      Override   : constant String := Environment_Value (Override_Var);
      From_Config : constant String := Model_Runner.Config.Value (Config_Key);
      Data       : constant String := XDG_Value ("XDG_DATA_HOME");
      Home       : constant String := Home_Directory;
   begin
      if Override /= "" then
         return Override;
      elsif From_Config /= "" then
         return From_Config;
      elsif Data /= "" then
         return Under (Under (Data, Model_Runner.Program_Name), Leaf);
      elsif Home /= "" then
         return Under
                  (Under
                     (Under (Under (Home, ".local"), "share"),
                      Model_Runner.Program_Name),
                   Leaf);
      else
         return "";
      end if;
   exception
      when others =>
         return "";
   end Data_Directory;

   --------------
   -- Is_There --
   --------------

   function Is_There (Path : String) return Boolean is
   begin
      return Ada.Directories.Exists (Path);
   exception
      when Ada.Directories.Name_Error =>
         return False;
   end Is_There;

   --  A name to read: itself where it exists as given, else a bare name
   --  found in Directory, else itself so the failure names it.
   function Resolve_In (Named : String; Directory : String) return String is
   begin
      if Named = "" or else Is_There (Named) then
         return Named;
      end if;

      if Directory /= ""
        and then Ada.Directories.Simple_Name (Named) = Named
      then
         declare
            Candidate : constant String := Hostkit.Fs.Join (Directory, Named);
         begin
            if Is_There (Candidate) then
               return Candidate;
            end if;
         end;
      end if;

      return Named;
   exception
      when others =>
         return Named;
   end Resolve_In;

   -----------------------
   -- Models_Directory --
   -----------------------

   --  The folder of models kept by hand, where the home has one.
   function Home_Models_Directory return String is
      use type Ada.Directories.File_Kind;
      Home : constant String := Home_Directory;
   begin
      if Home /= "" and then Is_There (Hostkit.Fs.Join (Home, "models"))
        and then Ada.Directories.Kind (Hostkit.Fs.Join (Home, "models")) = Ada.Directories.Directory
      then
         return Hostkit.Fs.Join (Home, "models");
      end if;
      return "";
   exception
      when others =>
         return "";
   end Home_Models_Directory;

   --  The data home's models, as the store was before ~/models was taken.
   function Data_Models return String is (Data_Directory ("", "", "models"));

   function Models_Directory return String is
      Named : constant String := Environment_Value ("MODEL_RUNNER_MODELS");
      Set   : constant String := Model_Runner.Config.Value ("models-dir");
   begin
      return (if Named /= "" then Named
              elsif Set /= "" then Set
              elsif Home_Models_Directory /= "" then Home_Models_Directory
              else Data_Models);
   end Models_Directory;

   ----------------------------
   -- Other_Models_Directory --
   ----------------------------

   function Other_Models_Directory return String is
      use type Ada.Directories.File_Kind;
      Store : constant String := Models_Directory;
      Other : constant String :=
        (if Store /= "" and then Store = Home_Models_Directory
         then Data_Models
         else Home_Models_Directory);
   begin
      if Other = "" or else not Is_There (Other)
        or else Ada.Directories.Kind (Other) /= Ada.Directories.Directory
        or else (Store /= "" and then Is_There (Store)
                 and then Ada.Directories.Full_Name (Store) = Ada.Directories.Full_Name (Other))
      then
         return "";
      end if;
      return Other;
   exception
      when others =>
         return "";
   end Other_Models_Directory;

   -------------------------
   -- Sessions_Directory --
   -------------------------

   function Conversations_Directory return String
   is (Data_Directory ("MODEL_RUNNER_CONVERSATIONS", "conversations-dir", "conversations"));

   function Sessions_Directory return String
   is (Data_Directory ("MODEL_RUNNER_SESSIONS", "sessions-dir", "sessions"));

   -------------------------
   -- Resolve_Model_Path --
   -------------------------

   function Resolve_Model_Path (Named : String) return String is
      --  ~/ as the shell takes it: the home directory.
      Expanded : constant String :=
        (if Named'Length > 2 and then Named (Named'First .. Named'First + 1) = "~/"
           and then Home_Directory /= ""
         then Hostkit.Fs.Join (Home_Directory, Named (Named'First + 2 .. Named'Last))
         else Named);
      --  In the store, then in the other folder of models.
      function Look (Name : String) return String is
         In_Store : constant String := Resolve_In (Name, Models_Directory);
      begin
         return (if Is_There (In_Store) or else Other_Models_Directory = "" then In_Store
                 else Resolve_In (Name, Other_Models_Directory));
      end Look;

      Found    : constant String := Look (Expanded);
   begin
      --  A model named without its .gguf, as the models are listed.
      if not Is_There (Found) and then Expanded'Length > 0
        and then Is_There (Look (Expanded & ".gguf"))
      then
         return Look (Expanded & ".gguf");
      end if;
      --  A path into one folder of models whose file has since moved to
      --  the other -- a settings file naming the data home's models after
      --  they were moved into ~/models: the same name where it is now.
      if not Is_There (Found) and then Hostkit.Path_Text.Root_Length (Expanded) > 0 then
         declare
            Folder : constant String := Ada.Directories.Containing_Directory (Expanded);
            Simple : constant String := Ada.Directories.Simple_Name (Expanded);
         begin
            if Folder in Models_Directory | Other_Models_Directory and then Folder /= "" then
               declare
                  Moved : constant String := Look (Simple);
               begin
                  if Is_There (Moved) then
                     return Moved;
                  end if;
               end;
            end if;
         end;
      end if;
      return Found;
   exception
      when others =>
         return Named;
   end Resolve_Model_Path;

   ------------------
   -- Models_File --
   ------------------

   function Models_File (Name : String) return String is
      Directory : constant String := Models_Directory;
   begin
      if Directory = "" then
         return "";
      else
         return Hostkit.Fs.Join (Directory, Name);
      end if;
   exception
      when others =>
         return "";
   end Models_File;

   ---------------------------
   -- Resolve_Session_Path --
   ---------------------------

   function Resolve_Session_Path
     (Named : String; For_Saving : Boolean) return String is
   begin
      --  Loading: a bare name is read from the sessions directory first,
      --  where saving by that name wrote it -- a file of the name in the
      --  current directory was read instead, and the session just saved
      --  was not the one loaded.
      if not For_Saving then
         if Named /= ""
           and then Ada.Directories.Simple_Name (Named) = Named
           and then Sessions_Directory /= ""
           and then Ada.Directories.Exists (Hostkit.Fs.Join (Sessions_Directory, Named))
         then
            return Hostkit.Fs.Join (Sessions_Directory, Named);
         end if;
         return Resolve_In (Named, Sessions_Directory);
      end if;

      --  Saving: a bare name is written into the sessions directory, so
      --  what is saved by name is loaded by the same name. A name that
      --  carries a path is written where it says.
      if Named /= ""
        and then Ada.Directories.Simple_Name (Named) = Named
      then
         declare
            Directory : constant String := Sessions_Directory;
         begin
            if Directory /= "" then
               return Hostkit.Fs.Join (Directory, Named);
            end if;
         end;
      end if;

      return Named;
   exception
      when others =>
         return Named;
   end Resolve_Session_Path;

   -------------------------------
   -- Ensure_Parent_Directory --
   -------------------------------

   procedure Ensure_Parent_Directory (Path : String) is
      Parent : constant String := Ada.Directories.Containing_Directory (Path);
   begin
      if Parent /= "" and then not Ada.Directories.Exists (Parent) then
         Ada.Directories.Create_Path (Parent);
      end if;
   exception
      when others =>
         null;
   end Ensure_Parent_Directory;

   ---------------------
   -- Processor_Count --
   ---------------------

   function Processor_Count return Positive is
      use type System.Multiprocessors.CPU_Range;
      Count : constant System.Multiprocessors.CPU_Range :=
        System.Multiprocessors.Number_Of_CPUs;
      Online : constant Positive := (if Count < 1 then 1 else Positive (Count));

      --  Fewer where the process is held to fewer -- `taskset`, a cpuset, a
      --  container: the processors online counted eight to sixteen workers
      --  spinning on four, every product waiting for one descheduled.
      Usable : Hostkit.Host.Processor_Set;
      Held   : Natural := 0;
   begin
      if Hostkit.Host.Usable_Processors (Usable) then
         for May of Usable loop
            if May then
               Held := Held + 1;
            end if;
         end loop;
      end if;
      return (if Held in 1 .. Online then Held else Online);
   exception
      when others =>
         return 1;
   end Processor_Count;

   -------------------
   -- Wide_Vectors --
   -------------------

   function Wide_Vectors return Boolean is
   begin
      return Model_Runner.Platform.Instructions.Wide_Vectors;
   exception
      when others =>
         return False;
   end Wide_Vectors;

   ---------------------
   -- Byte_Products --
   ---------------------

   function Byte_Products return Boolean is
   begin
      return Model_Runner.Platform.Instructions.Byte_Products;
   exception
      when others =>
         return False;
   end Byte_Products;

   function Brain_Products return Boolean is
   begin
      return Model_Runner.Platform.Instructions.Brain_Products;
   exception
      when others => return False;
   end Brain_Products;

   ---------------------
   -- Low_Power_Waits --
   ---------------------

   function Low_Power_Waits return Boolean is
   begin
      return Model_Runner.Platform.Instructions.Low_Power_Waits;
   exception
      when others =>
         return False;
   end Low_Power_Waits;

   ---------------------
   -- Physical_Memory --
   ---------------------

   function Physical_Memory return Interfaces.Unsigned_64 is
      Bytes : Hostkit.System_Memory.Amount;
   begin
      return (if Hostkit.System_Memory.Physical (Bytes) then Bytes else 0);
   exception
      when others =>
         return 0;
   end Physical_Memory;

   ----------------------
   -- Available_Memory --
   ----------------------

   function Available_Memory return Interfaces.Unsigned_64 is
      Bytes : Hostkit.System_Memory.Amount;
   begin
      return (if Hostkit.System_Memory.Available (Bytes) then Bytes else 0);
   end Available_Memory;

   ---------------------
   -- Free_Disk_Space --
   ---------------------

   function Free_Disk_Space (Path : String) return Interfaces.Unsigned_64 is

      --  The host answers about a path that exists. A file about to be
      --  written does not yet, and its directory may not either on a first
      --  download, so the query walks up to the nearest ancestor that does
      --  -- the same volume -- and gives up where a path has none above it.
      function Ascend (Location : String) return Interfaces.Unsigned_64 is
         Capacity : constant Hostkit.Metadata.Volume_Capacity :=
           Hostkit.Metadata.Volume_Capacity_Of (Location);
      begin
         if Capacity.Available and then Capacity.Free_Bytes > 0 then
            return Interfaces.Unsigned_64 (Capacity.Free_Bytes);
         end if;

         declare
            Parent : constant String :=
              Ada.Directories.Containing_Directory (Location);
         begin
            if Parent'Length = 0 or else Parent = Location then
               return 0;
            end if;
            return Ascend (Parent);
         end;
      exception
         when others =>
            return 0;
      end Ascend;

   begin
      if Path = "" then
         return 0;
      end if;
      return Ascend (Path);
   end Free_Disk_Space;

   ----------------
   -- Core_Count --
   ----------------

   function Core_Count return Positive is
      Processors : constant Positive := Processor_Count;
      Cores      : constant Natural :=
        Model_Runner.Platform.Topology.Physical_Cores (Processors);
   begin
      --  Zero is what a host body returns when it cannot say, and the
      --  processor count is the answer this gave before any host was asked.
      --  The range is checked here as well as there, because a body that is
      --  wrong about its host should not be able to set a worker count.
      return (if Cores in 1 .. Processors then Cores else Processors);
   exception
      when others =>
         return Processor_Count;
   end Core_Count;

   -------------------
   -- Program_Stamp --
   -------------------

   function Program_Stamp (Path : String) return String is
      package Stream_IO renames Ada.Streams.Stream_IO;
      use Ada.Streams;
      Context : CryptoLib.Hashes.SHA256_Context;
      File    : Stream_IO.File_Type;
      Buffer  : Stream_Element_Array (1 .. 64 * 1_024);
      Last    : Stream_Element_Offset;
      Digest  : CryptoLib.Hashes.SHA256_Digest;
      Hex     : constant String := "0123456789abcdef";
      Result  : String (1 .. 64);

      procedure Close_Quietly is
      begin
         if Stream_IO.Is_Open (File) then
            Stream_IO.Close (File);
         end if;
      exception
         when others =>
            null;
      end Close_Quietly;
   begin
      if Path = "" or else not Ada.Directories.Exists (Path) then
         return "";
      end if;
      CryptoLib.Hashes.Initialize_SHA256 (Context);
      Stream_IO.Open (File, Stream_IO.In_File, Path, Form => "shared=no");
      while not Stream_IO.End_Of_File (File) loop
         Stream_IO.Read (File, Buffer, Last);
         if Last >= Buffer'First then
            CryptoLib.Hashes.Update
              (Context, Buffer (Buffer'First .. Last));
         end if;
      end loop;
      Stream_IO.Close (File);
      Digest := CryptoLib.Hashes.Finalize (Context);
      for Index in Digest'Range loop
         Result (2 * Index - 1) :=
           Hex (Natural (Digest (Index)) / 16 + 1);
         Result (2 * Index) := Hex (Natural (Digest (Index)) mod 16 + 1);
      end loop;
      return Result;
   exception
      when others =>
         Close_Quietly;
         return "";
   end Program_Stamp;

   --  Development executables are hundreds of megabytes. The running image
   --  has one identity for this process, so reading all of it for every cache
   --  key and device open is both unnecessary and observably expensive.
   subtype Stamp_Buffer is String (1 .. 64);
   type Stamp_State is (Stamp_Empty, Stamp_Computing, Stamp_Ready);

   protected Running_Stamp is
      procedure Claim
        (Compute : out Boolean;
         Value   : out Stamp_Buffer;
         Last    : out Natural);
      procedure Publish (Value : String);
   private
      State : Stamp_State := Stamp_Empty;
      Held  : Stamp_Buffer := [others => ' '];
      Used  : Natural range 0 .. Stamp_Buffer'Length := 0;
   end Running_Stamp;

   protected body Running_Stamp is
      procedure Claim
        (Compute : out Boolean;
         Value   : out Stamp_Buffer;
         Last    : out Natural) is
      begin
         --  A caller arriving while another task computes also computes.
         --  Hashing the executable twice during this rare race is cheaper
         --  than leaving every future caller blocked if the first task is
         --  aborted outside this protected object.
         Compute := State /= Stamp_Ready;
         if Compute then
            State := Stamp_Computing;
         end if;
         Value := Held;
         Last := Used;
      end Claim;

      procedure Publish (Value : String) is
      begin
         if State = Stamp_Ready then
            return;
         end if;
         if Value'Length = 0 then
            State := Stamp_Empty;
            return;
         end if;
         Used := Natural'Min (Value'Length, Held'Length);
         Held := [others => ' '];
         if Used > 0 then
            Held (1 .. Used) := Value (Value'First .. Value'First + Used - 1);
         end if;
         State := Stamp_Ready;
      end Publish;
   end Running_Stamp;

   --  The program's stamp, kept beside the prefill cache under the file's
   --  identity -- its volume, number, size and times -- and hashed again
   --  only where that is not found: hashing the 218 MB program was 0.66 s
   --  of every start, the same file every time.
   function Kept_Stamp (Path : String) return String is
      use Hostkit.Metadata;
      use type Identity_Field;
      Identity : constant Entry_Identity := Entry_Identity_Of (Path);
      Revision : constant Entry_Revision := Entry_Revision_Of (Path);
      function Img (Field : Identity_Field) return String is
         Text : constant String := Identity_Field'Image (Field);
      begin
         return Text (Text'First + 1 .. Text'Last);
      end Img;
      Key  : constant String :=
        "program-stamp|" & Path & "|" & Img (Identity.Volume) & "|" & Img (Identity.File_Number)
        & "|" & Img (Identity.Generation_High) & "|" & Img (Identity.Generation_Low)
        & "|" & Img (Revision.Size) & "|" & Img (Revision.Modified_Seconds)
        & "|" & Img (Revision.Modified_Nanoseconds) & "|" & Img (Revision.Changed_Seconds)
        & "|" & Img (Revision.Changed_Nanoseconds);
      Kept : constant String :=
        (if Identity.Available and then Revision.Available then Cache_File (Key) else "");
      function Is_Stamp (Text : String) return Boolean
      is (Text'Length = 64 and then (for all C of Text => C in '0' .. '9' | 'a' .. 'f'));
   begin
      if Kept /= "" and then Ada.Directories.Exists (Kept) then
         declare
            package Stream_IO renames Ada.Streams.Stream_IO;
            File : Stream_IO.File_Type;
            Held : String (1 .. 64);
         begin
            Stream_IO.Open (File, Stream_IO.In_File, Kept, Form => "shared=no");
            if Stream_IO."=" (Stream_IO.Size (File), 64) then
               String'Read (Stream_IO.Stream (File), Held);
               Stream_IO.Close (File);
               if Is_Stamp (Held) then
                  return Held;
               end if;
            else
               Stream_IO.Close (File);
            end if;
         exception
            when others =>
               if Stream_IO.Is_Open (File) then
                  Stream_IO.Close (File);
               end if;
         end;
      end if;
      --  Written whole under a name of this process's, then moved into
      --  place: a second start reads the stamp or nothing, never part. The
      --  file is made before the program is hashed, for its time: a host's
      --  file times move in steps, and a program written twice within one
      --  has one identity and two contents. So its stamp is kept only where
      --  the hashing began in a later step than the program's last write.
      if Kept = "" then
         return Program_Stamp (Path);
      end if;
      declare
         package Stream_IO renames Ada.Streams.Stream_IO;
         File    : Stream_IO.File_Type;
         Pid     : constant String :=
           Integer'Image (GNAT.OS_Lib.Pid_To_Integer (GNAT.OS_Lib.Current_Process_Id));
         Part    : constant String := Kept & "." & Pid (Pid'First + 1 .. Pid'Last);
         Begun   : Entry_Revision;
         Found   : Ada.Strings.Unbounded.Unbounded_String;
         Settled : Boolean := False;
         Moved   : Boolean;
      begin
         begin
            Ada.Directories.Create_Path (Ada.Directories.Containing_Directory (Kept));
            Stream_IO.Create (File, Stream_IO.Out_File, Part, Form => "shared=no");
            Begun := Entry_Revision_Of (Part);
            Settled := Begun.Available
              and then (Begun.Changed_Seconds > Revision.Changed_Seconds
                        or else (Begun.Changed_Seconds = Revision.Changed_Seconds
                                 and then Begun.Changed_Nanoseconds > Revision.Changed_Nanoseconds));
         exception
            when others =>
               null;
         end;
         Found := Ada.Strings.Unbounded.To_Unbounded_String (Program_Stamp (Path));
         if Stream_IO.Is_Open (File) then
            begin
               Settled := Settled and then Is_Stamp (Ada.Strings.Unbounded.To_String (Found));
               if Settled then
                  String'Write (Stream_IO.Stream (File), Ada.Strings.Unbounded.To_String (Found));
               end if;
               Stream_IO.Close (File);
               Moved := False;
               if Settled then
                  GNAT.OS_Lib.Rename_File (Part, Kept, Moved);
               end if;
               if not Moved then
                  GNAT.OS_Lib.Delete_File (Part, Moved);
               end if;
            exception
               when others =>
                  if Stream_IO.Is_Open (File) then
                     Stream_IO.Close (File);
                  end if;
            end;
         end if;
         return Ada.Strings.Unbounded.To_String (Found);
      end;
   end Kept_Stamp;

   function Program_Stamp return String is
      Compute : Boolean;
      Value   : Stamp_Buffer;
      Last    : Natural;
   begin
      Running_Stamp.Claim (Compute, Value, Last);
      if Compute then
         --  A test may stop the claiming task here.  In use nobody arms the
         --  point and the inline null check is the whole cost.
         Model_Runner.Race_Points.Here
           (Model_Runner.Race_Points.Program_Stamp_Claimed);
         declare
            Found : constant String := Kept_Stamp (Hostkit.Fs.Own_Executable);
         begin
            Running_Stamp.Publish (Found);
            return Found;
         exception
            when others =>
               Running_Stamp.Publish ("");
               return "";
         end;
      end if;
      return Value (1 .. Last);
   end Program_Stamp;

end Model_Runner.Platform;
