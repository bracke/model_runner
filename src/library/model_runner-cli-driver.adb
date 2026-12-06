with Ada.Characters.Handling;
with Ada.Containers.Indefinite_Vectors;
with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded;
with Ada.Text_IO;

with Hostkit.Parent_Watch;
with Model_Runner.Framework.Repository;
with Model_Runner.Platform.Signals;
with Hostkit.Signals;
with Model_Runner.CLI.Execute;
with Model_Runner.Config;
with Model_Runner.Errors;
with Model_Runner.Localization;
with Model_Runner.Platform;
with Model_Runner.Presentation;
with Model_Runner.Text;

package body Model_Runner.CLI.Driver is

   use type Model_Runner.CLI.Options.Command_Kind;
   use type Model_Runner.CLI.Options.Prompt_Source;
   use type Model_Runner.CLI.Options.Verbosity;

   package E renames Model_Runner.Errors;
   package Loc renames Model_Runner.Localization;
   package Opt renames Model_Runner.CLI.Options;
   package Pres renames Model_Runner.Presentation;

   --  The settings file's values become options for a command that takes
   --  them, so this composes them ahead of the command line's own -- an
   --  argument source of the command word, then the file's options a flag
   --  did not already give, then the rest of the arguments as typed.
   package Token_Vectors is
     new Ada.Containers.Indefinite_Vectors (Positive, String);

   type Composed_Arguments
     (Store : access constant Token_Vectors.Vector) is
     new Opt.Arguments with null record;

   overriding function Count (Self : Composed_Arguments) return Natural
   is (Natural (Self.Store.Length));

   overriding function Value
     (Self : Composed_Arguments; Index : Positive) return String
   is (Self.Store.Element (Index));

   --  Environment variables. Names are protocol and are never localized.
   Locale_Variable : constant String := "MODEL_RUNNER_LOCALE";
   Color_Variable  : constant String := "MODEL_RUNNER_COLOR";

   --  A process normally runs one command, while embedded callers and the
   --  validation suite may run many.  The installed catalog is immutable;
   --  retain its parse while the resolution inputs are unchanged.  A failed
   --  load is retried, and any locale-input change reopens it.
   Driver_Catalog : aliased Loc.Catalog;
   Catalog_Key    : Ada.Strings.Unbounded.Unbounded_String;

   procedure Open_Catalog
     (Requested, Environment, Platform : String)
   is
      use Ada.Strings.Unbounded;
      Key : constant String :=
        Requested & ASCII.NUL & Environment & ASCII.NUL & Platform;
   begin
      if not Loc.Is_Ready (Driver_Catalog)
        or else To_String (Catalog_Key) /= Key
      then
         Loc.Open
           (Driver_Catalog, Model_Runner.Platform.Catalog_Path,
            Requested, Environment, Platform);
         Catalog_Key := To_Unbounded_String (Key);
      end if;
   end Open_Catalog;

   ---------
   -- Run --
   ---------

   procedure Run
     (Source : Opt.Arguments'Class;
      Status : out Natural)
   is
      Catalog : Loc.Catalog renames Driver_Catalog;
      Screen  : Pres.Console;
      Item    : Opt.Command;
      Parsed  : E.Error_Info;

      --  The command line's own arguments composed with the settings file's.
      Tokens : aliased Token_Vectors.Vector;

      --  Whether a setting's key was given on the command line, so the file
      --  does not override a flag the caller typed.
      function On_Command_Line (Name : String) return Boolean is
      begin
         for Index in 2 .. Source.Count loop
            declare
               Arg  : constant String := Source.Value (Index);
               Mark : constant Natural := Ada.Strings.Fixed.Index (Arg, "=");
               Head : constant String :=
                 (if Mark = 0 then Arg else Arg (Arg'First .. Mark - 1));
            begin
               if Head = "--" & Name or else Head = "--no-" & Name then
                  return True;
               end if;
            end;
         end loop;
         return False;
      end On_Command_Line;

      --  Fill Tokens with the command word, the settings the command takes
      --  and the command line did not give (a true/false setting as its
      --  --flag or --no-flag), and the arguments as typed. Left empty when
      --  there is no command word, so the parser sees the source unchanged;
      --  run when there is none at a terminal or a model is named first.
      procedure Compose is
         Kind : Opt.Command_Kind;
         function Lower (Item : String) return String
           renames Ada.Characters.Handling.To_Lower;
         function Truthy (V : String) return Boolean
           is (V = "true" or else V = "yes" or else V = "on");
         function Falsy (V : String) return Boolean
           is (V = "false" or else V = "no" or else V = "off");
         --  What a word names: a model -- an alias the settings give, a
         --  file here or in the models directory, a .gguf name, a path or a
         --  hub reference -- rather than a mistyped command.
         function Names_A_Model (Word : String) return Boolean is
            Path : constant String := Model_Runner.Platform.Resolve_Model_Path (Word);
         begin
            return Model_Runner.Config.Has ("alias." & Word)
              or else Ada.Strings.Fixed.Index (Word, "/") > 0
              or else (Word'Length > 5
                       and then Lower (Word (Word'Last - 4 .. Word'Last)) = ".gguf")
              or else (Ada.Directories.Exists (Path)
                       and then Ada.Directories."=" (Ada.Directories.Kind (Path),
                                                     Ada.Directories.Ordinary_File));
         exception
            when others =>
               return False;
         end Names_A_Model;

         --  A session is the default: nothing typed at a terminal is run,
         --  choosing the model, and a model named first is run with it.
         Session : constant Boolean :=
           (if Source.Count = 0
            then Model_Runner.Platform.Is_Terminal (0) and then Model_Runner.Platform.Is_Terminal (1)
            else Opt.Command_Of (Source.Value (1)) = Opt.Command_None
                 and then Ada.Strings.Fixed.Head (Source.Value (1), 1) /= "-"
                 and then Names_A_Model (Source.Value (1)));
      begin
         if Session then
            Tokens.Append ("run");
            Kind := Opt.Command_Run;
         elsif Source.Count = 0 then
            return;
         else
            Tokens.Append (Source.Value (1));
            Kind := Opt.Command_Of (Source.Value (1));
         end if;

         for Index in 1 .. Model_Runner.Config.Count loop
            declare
               Key : constant String := Model_Runner.Config.Key_At (Index);
               Val : constant String := Model_Runner.Config.Value_At (Index);
               Low : constant String := Lower (Val);
            begin
               if On_Command_Line (Key) then
                  null;
               elsif Falsy (Low) then
                  if Opt.Accepts (Kind, "--no-" & Key) then
                     Tokens.Append ("--no-" & Key);
                  end if;
               elsif Truthy (Low) then
                  if Opt.Accepts (Kind, "--" & Key) then
                     Tokens.Append ("--" & Key);
                  end if;
               elsif Opt.Accepts (Kind, "--" & Key) then
                  Tokens.Append ("--" & Key);
                  Tokens.Append (Val);
               end if;
            end;
         end loop;

         for Index in (if Session then 1 else 2) .. Source.Count loop
            Tokens.Append (Source.Value (Index));
         end loop;
      end Compose;

      --  Terminal capabilities are read once. Automatic styling is then
      --  decided per destination, so a piped standard output and a terminal
      --  standard error behave correctly at the same time.
      Capabilities : constant Pres.Terminal_Capabilities :=
        (Input_Is_Terminal  => Model_Runner.Platform.Is_Terminal (0),
         Output_Is_Terminal => Model_Runner.Platform.Is_Terminal (1),
         Error_Is_Terminal  => Model_Runner.Platform.Is_Terminal (2),
         Colour_Suppressed  => Model_Runner.Platform.No_Color_Requested);

      --  Report whether the environment asked for a styling this program does
      --  not have a name for.
      --
      --  An unset variable is not an answer and the automatic policy applies.
      --  A variable set to something else is the same mistake as writing
      --  --color=bogus, which is refused, and it was accepted here only
      --  because nothing looked: the value fell through to the automatic
      --  policy and the reader was left believing it had been applied.
      function Environment_Colour_Is_Usable return Boolean is
         Value : constant String :=
           Model_Runner.Platform.Environment_Value (Color_Variable);
      begin
         return Value = "" or else Value = "always" or else Value = "never";
      end Environment_Colour_Is_Usable;

      --  Styling, resolved from the same narrow scan as the locale so that a
      --  usage error is reported in the requested style.
      function Early_Color return Opt.Color_Mode is
         Found : Boolean;
         Mode  : constant Opt.Color_Mode := Opt.Preliminary_Color (Source, Found);
         From_Environment : constant String :=
           Model_Runner.Platform.Environment_Value (Color_Variable);
      begin
         if Found then
            return Mode;
         elsif From_Environment = "always" then
            return Opt.Color_Always;
         elsif From_Environment = "never" then
            return Opt.Color_Never;
         else
            return Opt.Color_Auto;
         end if;
      end Early_Color;

   begin
      --  Locale first: an ordinary usage error has to be renderable, so the
      --  catalog is resolved before the argument vector is fully parsed.
      Open_Catalog
        (Opt.Preliminary_Locale (Source),
         Model_Runner.Platform.Environment_Value (Locale_Variable),
         Model_Runner.Platform.Host_Locale);

      Pres.Open (Screen, Catalog'Unchecked_Access, Early_Color, Capabilities,
                 Opt.Normal);

      if not Environment_Colour_Is_Usable then
         declare
            Condition : E.Error_Info :=
              E.Make (E.CLI_Invalid_Environment_Value);
         begin
            E.Add_Text
              (Condition, "option", Color_Variable, E.Param_Identifier);
            E.Add_Text
              (Condition, "value",
               Model_Runner.Text.Escape_Controls
                 (Model_Runner.Platform.Environment_Value (Color_Variable)),
               E.Param_Text);
            Pres.Report (Screen, Condition);
            Status := E.Exit_Status (Condition);
            return;
         end;
      end if;

      Compose;
      if Tokens.Is_Empty then
         Opt.Parse (Source, Item, Parsed);
      else
         declare
            Composed : Composed_Arguments (Tokens'Access);
         begin
            Opt.Parse (Composed, Item, Parsed);
         end;
      end if;

      if E.Is_Error (Parsed) then
         --  The hint comes from the diagnostic's own recovery class now,
         --  inside Report. Printed here as well it appeared twice.
         Pres.Report (Screen, Parsed);
         Opt.Release (Item);
         Status := E.Exit_Status (Parsed);
         return;
      end if;

      --  Re-open with the fully parsed presentation settings, and with the
      --  locale the command asked for when it differs from the early scan.
      if not Model_Runner.Text.Is_Empty (Item.Locale) then
         Open_Catalog
           (Model_Runner.Text.To_String (Item.Locale),
            Model_Runner.Platform.Environment_Value (Locale_Variable),
            Model_Runner.Platform.Host_Locale);
      end if;

      Pres.Open
        (Screen, Catalog'Unchecked_Access, Item.Color, Capabilities, Item.Level);

      if not Loc.Is_Ready (Catalog) then
         --  The emergency path: said once, in plain words -- the catalog is
         --  what a message would be read from, so a message key said it to
         --  nobody -- with where it was looked for; and on, with message
         --  identifiers instead of text. A copy of the program run from
         --  elsewhere found none, and said nothing a reader could follow.
         Ada.Text_IO.Put_Line
           (Ada.Text_IO.Standard_Error,
            Model_Runner.Program_Name & ": warning: the message catalog could not be read -- looked for "
            & Model_Runner.Platform.Catalog_Path & ", beside the program in "
            & Model_Runner.Platform.Executable_Directory
            & " -- so messages are shown by their names; run the program from where it was built"
            & " or installed");
      elsif Loc.Used_Fallback (Catalog)
        and then (Model_Runner.Text.To_String (Item.Locale) /= ""
                  or else Item.Level = Opt.Verbose)
      then
         --  Said whenever the caller named the locale, at any verbosity. A
         --  locale taken from the environment falling back is ordinary and
         --  only worth a word in verbose mode; a locale asked for on the
         --  command line and not honoured is the caller being told their
         --  request was not carried out, and --locale zz said nothing at all.
         Pres.Warn
           (Screen, "warning.locale_fallback",
            [Loc.Named ("value",
                        (if Model_Runner.Text.To_String (Item.Locale) = ""
                         then Loc.Locale (Catalog)
                         else Model_Runner.Text.To_String (Item.Locale))),
             Loc.Named ("detail", Loc.Answering_Locale (Catalog))]);
      end if;

      --  When no prompt source was given, interactive mode is used only when
      --  both standard input and standard output are terminals; otherwise the
      --  prompt is read from standard input.
      if Item.Kind = Opt.Command_Run
        and then Item.Prompt_Kind = Opt.Prompt_Unset
      then
         if Pres.Supports_Interaction (Capabilities) then
            Item.Prompt_Kind := Opt.Prompt_Interactive;
         else
            Item.Prompt_Kind := Opt.Prompt_Standard_Input;
         end if;
      end if;

      --  Interactive mode asked for by name needs the same terminals it would
      --  have been chosen for. Chosen implicitly it was already conditional on
      --  them; asked for explicitly it was not checked at all, so a redirected
      --  session drew prompts nobody saw and read a file as though someone
      --  were typing it.
      if Item.Kind = Opt.Command_Run
        and then Item.Prompt_Kind = Opt.Prompt_Interactive
        and then not Pres.Supports_Interaction (Capabilities)
      then
         declare
            Condition : constant E.Error_Info :=
              E.Make (E.CLI_Interactive_Unavailable);
         begin
            Pres.Report (Screen, Condition);
            Opt.Release (Item);
            Status := E.Exit_Status (Condition);
            return;
         end;
      end if;

      --  A blank line first, at a terminal: what the program says stands
      --  apart from the command line that started it.
      Pres.Put_Blank_Line (Screen);
      Model_Runner.CLI.Execute.Dispatch (Item, Screen, Catalog, Status);

      Opt.Release (Item);
   exception
      --  The outermost boundary. An unexpected exception becomes one concise
      --  internal-failure diagnostic; no traceback reaches the user.
      when Failure : others =>
         Opt.Release (Item);
         Pres.Report (Screen, E.Unexpected (Failure, "command line"));
         Status := E.Exit_Internal;
   end Run;

   -----------------
   -- Run_Process --
   -----------------

   procedure Run_Process (Status : out Natural) is
      Source : Opt.Process_Arguments;
   begin
      --  Started by a harness that asks it to end with the harness:
      --  agent-trial's copies, which hold a loaded model for minutes and
      --  ran on, adopted, when the trial was stopped. Asked, never assumed:
      --  a person's run outlives the program it was started from.
      if Ada.Environment_Variables.Exists ("MODEL_RUNNER_END_WITH_PARENT")
        and then Ada.Environment_Variables.Value ("MODEL_RUNNER_END_WITH_PARENT") = "1"
      then
         declare
            Arranged : constant Boolean := Hostkit.Parent_Watch.End_With_Parent;
            pragma Unreferenced (Arranged);
         begin
            null;
         end;
      end if;
      --  A reader gone -- `| head` -- is told by EPIPE, which the output
      --  sink turns into an ordinary end (Output_Closed), and not by a
      --  signal that ends the process mid-token with caches unsaved.
      --  Children get the default back as they start (Hostkit.Native).
      declare
         Ignored : constant Boolean :=
           Hostkit.Signals.Set_Disposition
             (Hostkit.Signals.Signal_Pipe, Hostkit.Signals.Disposition_Ignore);
         pragma Unreferenced (Ignored);
      begin
         null;
      end;
      --  Told to end, or interrupted, for the whole of the process and not
      --  only a run's: a chooser holding the terminal raw before any run
      --  was killed where it stood by SIGTERM, the terminal left raw and on
      --  its other screen. Bound to no token here; a run binds its own.
      declare
         Attached : Boolean;
      begin
         Model_Runner.Platform.Signals.Install (null, Attached);
         Run (Source, Status);
         --  A graph still being read in the background is let go: the
         --  program does not wait seconds for it to end.
         Model_Runner.Framework.Repository.Stop_Warm_Up;
         if Attached then
            Model_Runner.Platform.Signals.Remove;
         end if;
      exception
         when others =>
            Model_Runner.Framework.Repository.Stop_Warm_Up;
            if Attached then
               Model_Runner.Platform.Signals.Remove;
            end if;
            raise;
      end;
   end Run_Process;

end Model_Runner.CLI.Driver;
